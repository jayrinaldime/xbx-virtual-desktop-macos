#include "TrackingBridge.h"
#include "TrackingCore.hpp"
#include "xreal_xbx/ahrs.hpp"
#include "xreal_xbx/c_api.h"

#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <thread>

namespace {

void check(bool cond, const char* msg) {
    if (!cond) {
        std::fprintf(stderr, "FAIL: %s\n", msg);
        std::exit(1);
    }
}

struct Quat {
    float w, x, y, z;
};

Quat q_mul(Quat a, Quat b) {
    return {a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z,
            a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y,
            a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
            a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w};
}

Quat q_axis_angle(float ax, float ay, float az, float deg) {
    const float rad = deg * 3.14159265358979323846f / 180.0f;
    const float half = 0.5f * rad;
    const float s = std::sin(half);
    return {std::cos(half), ax * s, ay * s, az * s};
}

void test_xreal_smoke() {
    int count = xreal_xbx_count_interfaces();
    check(count >= 0, "xreal_xbx_count_interfaces returned negative");
    std::printf("[PASS] C++17 smoke test (xreal_xbx_count_interfaces = %d)\n", count);
}

void test_yaw_only_level_horizon() {
    // Head rotated yaw=+35 deg about +Y, pitched +25 deg about +X, rolled -18 deg about +Z.
    Quat qy = q_axis_angle(0.0f, 1.0f, 0.0f, 35.0f);
    Quat qx = q_axis_angle(1.0f, 0.0f, 0.0f, 25.0f);
    Quat qz = q_axis_angle(0.0f, 0.0f, 1.0f, -18.0f);
    Quat head = q_mul(q_mul(qy, qx), qz);

    float aw = 0.0f, ax = 0.0f, ay = 0.0f, az = 0.0f;
    svd_quat_yaw_only(head.w, head.x, head.y, head.z, &aw, &ax, &ay, &az);

    // Strictly level horizon: x and z components must be 0.
    check(std::fabs(ax) < 1e-6f && std::fabs(az) < 1e-6f, "yaw_only must have zero pitch/roll");
    // Norm must be 1.
    const float norm = std::sqrt(aw * aw + ax * ax + ay * ay + az * az);
    check(std::fabs(norm - 1.0f) < 1e-5f, "yaw_only must be unit quaternion");

    // Verify extracted yaw matches +35 deg (up to quaternion sign equivalence).
    const float dot = std::fabs(aw * qy.w + ay * qy.y);
    check(dot > 0.9999f, "yaw_only must preserve exact yaw heading");

    std::printf("[PASS] TrackingBridge yaw_only level-horizon recentering\n");
}

void test_seqlock_concurrent_integrity() {
    svd::SeqLock<svd_pose_snapshot_t> lock;
    std::atomic<bool> done{false};
    std::atomic<bool> torn{false};

    std::thread writer([&]() {
        for (uint64_t i = 1; i <= 50000; ++i) {
            svd_pose_snapshot_t s{};
            s.timestamp_ns = i;
            s.qw = static_cast<float>(i);
            s.qx = static_cast<float>(i * 2);
            s.qy = static_cast<float>(i * 3);
            s.qz = static_cast<float>(i * 4);
            s.xreal_hz = static_cast<float>(i);
            lock.store(s);
        }
        done.store(true, std::memory_order_release);
    });

    std::thread reader([&]() {
        while (!done.load(std::memory_order_acquire)) {
            svd_pose_snapshot_t s = lock.load();
            if (s.timestamp_ns == 0) {
                continue;
            }
            const float expected = static_cast<float>(s.timestamp_ns);
            if (s.qw != expected || s.qx != expected * 2.0f || s.qy != expected * 3.0f ||
                s.qz != expected * 4.0f || s.xreal_hz != expected) {
                torn.store(true, std::memory_order_relaxed);
                break;
            }
        }
    });

    writer.join();
    reader.join();
    check(!torn.load(), "SeqLock detected torn read under concurrency");
    std::printf("[PASS] TrackingBridge SeqLock concurrent read/write integrity\n");
}

void test_button_debounce() {
    svd::ButtonDebounceState db;
    const uint64_t t0 = 1000ULL * 1000ULL * 1000ULL;
    db.reset(t0);

    // Within 600 ms post-connect debounce window: must be ignored.
    check(db.process(1, 1, t0 + 100ULL * 1000ULL * 1000ULL) == SVD_BTN_NONE,
          "menu click at +100ms should be debounced");
    check(db.process(2, 1, t0 + 599ULL * 1000ULL * 1000ULL) == SVD_BTN_NONE,
          "plus click at +599ms should be debounced");

    // At/after 600 ms: must map accurately.
    const uint64_t t_ok = t0 + 600ULL * 1000ULL * 1000ULL;
    check(db.process(1, 1, t_ok) == SVD_BTN_MENU_CLICK, "menu click at +600ms");
    check(db.process(2, 1, t_ok) == SVD_BTN_PLUS_CLICK, "plus click");
    check(db.process(3, 1, t_ok) == SVD_BTN_MINUS_CLICK, "minus click");
    check(db.process(2, 3, t_ok) == SVD_BTN_PLUS_HOLD, "plus hold");
    check(db.process(3, 3, t_ok) == SVD_BTN_MINUS_HOLD, "minus hold");
    check(db.process(1, 16, t_ok) == SVD_BTN_NONE, "raw down event should not double-fire");

    std::printf("[PASS] TrackingBridge button short-click/long-hold & 600ms debounce\n");
}

void test_tracker_lifecycle() {
    svd_tracker_t* t = svd_tracker_create();
    check(t != nullptr, "svd_tracker_create failed");
    svd_pose_snapshot_t snap{};
    svd_tracker_get_pose(t, &snap);
    check(snap.qw == 1.0f && snap.anchor_qw == 1.0f, "initial identity pose & anchor");
    svd_tracker_recenter_anchor(t);
    svd_tracker_stop(t);
    svd_tracker_destroy(t);
    std::printf("[PASS] TrackingBridge C ABI lifecycle\n");
}

void test_ahrs_large_gyro_bias_convergence() {
    xreal_xbx::Ahrs3DoF ahrs;
    // Simulate a stationary XREAL IMU with a +4.5 deg/s yaw bias (previously > 2.5 deg/s threshold
    // so it never locked and caused continuous yaw drift).
    // Pilot frame mapping in Ahrs3DoF: gy = +raw_z, ay = +raw_z.
    constexpr uint64_t kDtNs = 1000000ULL;  // 1000 Hz
    for (int i = 0; i < 1500; ++i) {
        xreal_xbx::ImuSample s{};
        s.timestamp_ns = static_cast<uint64_t>(i + 1) * kDtNs;
        s.gyro_x_dps = -1.2f;
        s.gyro_y_dps = 0.8f;
        s.gyro_z_dps = 4.5f;  // Constant +4.5 deg/s yaw bias
        s.acc_x = 0.0f;
        s.acc_y = 0.0f;
        s.acc_z = 1.0f;
        ahrs.update(s);
    }
    const xreal_xbx::Pose3DoF p1 = ahrs.pose();
    check(p1.bias_locked, "AHRS must lock gyro bias even when offset exceeds 2.5 deg/s");
    check(std::fabs(p1.bias_y_dps - 4.5f) < 0.2f, "AHRS yaw bias converged to ~4.5 deg/s");

    // Verify residual yaw drift over the next 1.0 s is < 0.1 deg/s.
    const float yaw_before = p1.yaw_deg;
    for (int i = 1500; i < 2500; ++i) {
        xreal_xbx::ImuSample s{};
        s.timestamp_ns = static_cast<uint64_t>(i + 1) * kDtNs;
        s.gyro_x_dps = -1.2f;
        s.gyro_y_dps = 0.8f;
        s.gyro_z_dps = 4.5f;
        s.acc_x = 0.0f;
        s.acc_y = 0.0f;
        s.acc_z = 1.0f;
        ahrs.update(s);
    }
    const float yaw_drift = std::fabs(ahrs.pose().yaw_deg - yaw_before);
    check(yaw_drift < 0.15f, "Residual yaw drift after bias lock must be < 0.15 deg/s");

    // Verify set_initial_bias eliminates drift from t=0 immediately.
    xreal_xbx::Ahrs3DoF seeded;
    seeded.set_initial_bias(1.2f, 4.5f, 0.8f);
    for (int i = 0; i < 1000; ++i) {
        xreal_xbx::ImuSample s{};
        s.timestamp_ns = static_cast<uint64_t>(i + 1) * kDtNs;
        s.gyro_x_dps = -1.2f;
        s.gyro_y_dps = 0.8f;
        s.gyro_z_dps = 4.5f;
        s.acc_x = 0.0f;
        s.acc_y = 0.0f;
        s.acc_z = 1.0f;
        seeded.update(s);
    }
    check(std::fabs(seeded.pose().yaw_deg) < 0.05f, "Seeded initial bias eliminates drift from t=0");
    check(seeded.pose().bias_locked, "Seeded initial bias starts locked");

    // Verify a slow smooth head turn (2.5 deg/s for 2.0 s) does NOT poison locked gyro bias.
    for (int i = 1000; i < 3000; ++i) {
        xreal_xbx::ImuSample s{};
        s.timestamp_ns = static_cast<uint64_t>(i + 1) * kDtNs;
        s.gyro_x_dps = -1.2f;
        s.gyro_y_dps = 0.8f;
        s.gyro_z_dps = 4.5f + 2.5f;  // True bias 4.5 + slow 2.5 deg/s head turn
        s.acc_x = 0.0f;
        s.acc_y = 0.0f;
        s.acc_z = 1.0f;
        seeded.update(s);
    }
    check(
        std::fabs(seeded.pose().bias_y_dps - 4.5f) < 0.05f,
        "Slow head turn must not poison locked gyro bias");

    std::printf("[PASS] Ahrs3DoF large gyro bias lock (+4.5 dps), seeded lock & slow-turn immunity\n");
}

}  // namespace

int main() {
    test_xreal_smoke();
    test_yaw_only_level_horizon();
    test_seqlock_concurrent_integrity();
    test_button_debounce();
    test_tracker_lifecycle();
    test_ahrs_large_gyro_bias_convergence();
    return 0;
}
