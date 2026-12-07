#import "TrackingBridge.h"
#import "TrackingCore.hpp"

#include "xreal_xbx/ahrs.hpp"
#include "xreal_xbx/device.hpp"

#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <sys/stat.h>

namespace {

std::string bias_cache_path() {
    const char* home = std::getenv("HOME");
    if (!home || home[0] == '\0') {
        return "";
    }
    return std::string(home) + "/Library/Application Support/SpatialVirtualDesktop/xreal_gyro_bias.txt";
}

bool load_cached_gyro_bias(float& bx, float& by, float& bz) {
    const std::string path = bias_cache_path();
    if (path.empty()) {
        return false;
    }
    FILE* f = std::fopen(path.c_str(), "r");
    if (!f) {
        return false;
    }
    float x = 0.0f, y = 0.0f, z = 0.0f;
    const int n = std::fscanf(f, "%f %f %f", &x, &y, &z);
    std::fclose(f);
    if (n != 3) {
        return false;
    }
    bx = x;
    by = y;
    bz = z;
    return true;
}

void save_cached_gyro_bias(float bx, float by, float bz) {
    const char* home = std::getenv("HOME");
    if (!home || home[0] == '\0') {
        return;
    }
    std::string dir = std::string(home) + "/Library/Application Support/SpatialVirtualDesktop";
    mkdir(dir.c_str(), 0755);
    const std::string path = dir + "/xreal_gyro_bias.txt";
    FILE* f = std::fopen(path.c_str(), "w");
    if (!f) {
        return;
    }
    std::fprintf(f, "%.6f %.6f %.6f\n", bx, by, bz);
    std::fclose(f);
}

}  // namespace

struct svd_tracker {
    xreal_xbx::Device xreal_device;
    xreal_xbx::Ahrs3DoF ahrs;
    svd::SeqLock<svd_pose_snapshot_t> snapshot_lock;
    svd::ButtonDebounceState button_debounce;

    std::atomic<int> mode{SVD_TRACK_3DOF_XREAL};
    std::atomic<bool> running{false};
    std::atomic<bool> recenter_requested{false};
    bool bias_persisted_this_session = false;

    // Anchor state (written on IMU thread or under control_mutex when idle).
    float anchor_qw = 1.0f;
    float anchor_qx = 0.0f;
    float anchor_qy = 0.0f;
    float anchor_qz = 0.0f;
    float anchor_x_m = 0.0f;
    float anchor_y_m = 0.0f;
    float anchor_z_m = 0.0f;

    // Sample rate estimator (IMU thread only).
    uint64_t rate_window_start_ns = 0;
    uint64_t rate_window_samples = 0;
    float xreal_hz = 0.0f;

    std::mutex cb_mutex;
    svd_button_callback_t button_cb = nullptr;
    void* button_ctx = nullptr;

    std::mutex control_mutex;

    svd_tracker() {
        svd_pose_snapshot_t init{};
        init.qw = 1.0f;
        init.anchor_qw = 1.0f;
        snapshot_lock.store(init);
    }
};

extern "C" {

void svd_quat_yaw_only(float qw,
                       float qx,
                       float qy,
                       float qz,
                       float* out_qw,
                       float* out_qx,
                       float* out_qy,
                       float* out_qz) {
    float rw = 1.0f;
    float rx = 0.0f;
    float ry = 0.0f;
    float rz = 0.0f;
    svd::quat_yaw_only(qw, qx, qy, qz, rw, rx, ry, rz);
    if (out_qw) {
        *out_qw = rw;
    }
    if (out_qx) {
        *out_qx = rx;
    }
    if (out_qy) {
        *out_qy = ry;
    }
    if (out_qz) {
        *out_qz = rz;
    }
}

svd_tracker_t* svd_tracker_create(void) {
    return new svd_tracker();
}

void svd_tracker_destroy(svd_tracker_t* t) {
    if (!t) {
        return;
    }
    svd_tracker_stop(t);
    delete t;
}

int svd_tracker_start(svd_tracker_t* t,
                      svd_tracking_mode_t mode,
                      const char* tir5_firmware_path) {
    (void)tir5_firmware_path;  // TrackIR 5 Hybrid 6DoF linked in Epic 4.
    if (!t) {
        return -1;
    }
    std::lock_guard<std::mutex> lock(t->control_mutex);
    if (t->running.load(std::memory_order_relaxed)) {
        t->mode.store(static_cast<int>(mode), std::memory_order_relaxed);
        return 0;
    }

    t->mode.store(static_cast<int>(mode), std::memory_order_relaxed);
    t->ahrs.reset();
    t->bias_persisted_this_session = false;
    float cached_bx = 0.0f, cached_by = 0.0f, cached_bz = 0.0f;
    if (load_cached_gyro_bias(cached_bx, cached_by, cached_bz)) {
        t->ahrs.set_initial_bias(cached_bx, cached_by, cached_bz);
    }
    t->anchor_qw = 1.0f;
    t->anchor_qx = 0.0f;
    t->anchor_qy = 0.0f;
    t->anchor_qz = 0.0f;
    t->anchor_x_m = 0.0f;
    t->anchor_y_m = 0.0f;
    t->anchor_z_m = 0.0f;
    t->rate_window_start_ns = 0;
    t->rate_window_samples = 0;
    t->xreal_hz = 0.0f;
    t->recenter_requested.store(false, std::memory_order_relaxed);

    if (!t->xreal_device.open_mcu(true)) {
        svd_pose_snapshot_t snap = t->snapshot_lock.load();
        snap.xreal_connected = 0;
        snap.xreal_hz = 0.0f;
        t->snapshot_lock.store(snap);
        return -2;
    }

    t->button_debounce.reset(xreal_xbx::monotonic_time_ns());

    t->xreal_device.set_button_callback([t](const xreal_xbx::ButtonEvent& ev) {
        svd_button_event_t mapped =
            t->button_debounce.process(ev.button, ev.event, ev.host_monotonic_ns);
        if (mapped == SVD_BTN_NONE) {
            return;
        }
        if (mapped == SVD_BTN_MENU_CLICK) {
            t->recenter_requested.store(true, std::memory_order_release);
        }
        svd_button_callback_t cb = nullptr;
        void* ctx = nullptr;
        {
            std::lock_guard<std::mutex> cblock(t->cb_mutex);
            cb = t->button_cb;
            ctx = t->button_ctx;
        }
        if (cb) {
            cb(mapped, ctx);
        }
    });

    bool imu_ok = t->xreal_device.start_imu([t](const xreal_xbx::ImuSample& sample) {
        t->ahrs.update(sample);

        const uint64_t now_ns = sample.host_monotonic_ns;
        if (t->rate_window_start_ns == 0) {
            t->rate_window_start_ns = now_ns;
            t->rate_window_samples = 1;
        } else {
            t->rate_window_samples += 1;
            const uint64_t elapsed_ns =
                (now_ns > t->rate_window_start_ns) ? (now_ns - t->rate_window_start_ns) : 0;
            if (elapsed_ns >= 500ULL * 1000ULL * 1000ULL) {
                t->xreal_hz = static_cast<float>(
                    static_cast<double>(t->rate_window_samples) * 1e9 /
                    static_cast<double>(elapsed_ns));
                t->rate_window_start_ns = now_ns;
                t->rate_window_samples = 0;
            }
        }

        if (t->recenter_requested.exchange(false, std::memory_order_acq_rel)) {
            t->ahrs.recenter();
            t->anchor_qw = 1.0f;
            t->anchor_qx = 0.0f;
            t->anchor_qy = 0.0f;
            t->anchor_qz = 0.0f;
            t->anchor_x_m = 0.0f;
            t->anchor_y_m = 0.0f;
            t->anchor_z_m = 0.0f;
        }

        const xreal_xbx::Pose3DoF p_out = t->ahrs.pose();
        svd_pose_snapshot_t snap{};
        snap.qw = p_out.qw;
        snap.qx = p_out.qx;
        snap.qy = p_out.qy;
        snap.qz = p_out.qz;
        snap.gyro_x_dps = p_out.gyro_x_dps;
        snap.gyro_y_dps = p_out.gyro_y_dps;
        snap.gyro_z_dps = p_out.gyro_z_dps;
        snap.pos_x_m = 0.0f;
        snap.pos_y_m = 0.0f;
        snap.pos_z_m = 0.0f;
        snap.anchor_qw = t->anchor_qw;
        snap.anchor_qx = t->anchor_qx;
        snap.anchor_qy = t->anchor_qy;
        snap.anchor_qz = t->anchor_qz;
        snap.anchor_x_m = t->anchor_x_m;
        snap.anchor_y_m = t->anchor_y_m;
        snap.anchor_z_m = t->anchor_z_m;
        snap.timestamp_ns = now_ns;
        snap.xreal_connected = 1;
        snap.tir5_connected = 0;
        snap.tir5_position_locked = 0;
        snap.bias_locked = p_out.bias_locked ? 1 : 0;
        snap.xreal_hz = t->xreal_hz;
        snap.tir5_hz = 0.0f;

        if (p_out.bias_locked && !t->bias_persisted_this_session) {
            t->bias_persisted_this_session = true;
            save_cached_gyro_bias(p_out.bias_x_dps, p_out.bias_y_dps, p_out.bias_z_dps);
        }

        t->snapshot_lock.store(snap);
    });

    if (!imu_ok) {
        t->xreal_device.close();
        return -3;
    }

    t->running.store(true, std::memory_order_release);
    return 0;
}

void svd_tracker_stop(svd_tracker_t* t) {
    if (!t) {
        return;
    }
    std::lock_guard<std::mutex> lock(t->control_mutex);
    t->xreal_device.close();
    const xreal_xbx::Pose3DoF final_pose = t->ahrs.pose();
    if (final_pose.bias_locked) {
        save_cached_gyro_bias(
            final_pose.bias_x_dps, final_pose.bias_y_dps, final_pose.bias_z_dps);
    }
    t->running.store(false, std::memory_order_release);

    svd_pose_snapshot_t snap = t->snapshot_lock.load();
    snap.xreal_connected = 0;
    snap.xreal_hz = 0.0f;
    t->snapshot_lock.store(snap);
}

void svd_tracker_set_mode(svd_tracker_t* t, svd_tracking_mode_t mode) {
    if (!t) {
        return;
    }
    t->mode.store(static_cast<int>(mode), std::memory_order_relaxed);
}

void svd_tracker_recenter_anchor(svd_tracker_t* t) {
    if (!t) {
        return;
    }
    if (t->running.load(std::memory_order_acquire)) {
        t->recenter_requested.store(true, std::memory_order_release);
        return;
    }
    std::lock_guard<std::mutex> lock(t->control_mutex);
    svd_pose_snapshot_t snap = t->snapshot_lock.load();
    svd::quat_yaw_only(snap.qw,
                       snap.qx,
                       snap.qy,
                       snap.qz,
                       t->anchor_qw,
                       t->anchor_qx,
                       t->anchor_qy,
                       t->anchor_qz);
    snap.anchor_qw = t->anchor_qw;
    snap.anchor_qx = t->anchor_qx;
    snap.anchor_qy = t->anchor_qy;
    snap.anchor_qz = t->anchor_qz;
    snap.anchor_x_m = snap.pos_x_m;
    snap.anchor_y_m = snap.pos_y_m;
    snap.anchor_z_m = snap.pos_z_m;
    t->snapshot_lock.store(snap);
}

void svd_tracker_set_button_callback(svd_tracker_t* t, svd_button_callback_t cb, void* ctx) {
    if (!t) {
        return;
    }
    std::lock_guard<std::mutex> lock(t->cb_mutex);
    t->button_cb = cb;
    t->button_ctx = ctx;
}

void svd_tracker_get_pose(const svd_tracker_t* t, svd_pose_snapshot_t* out_pose) {
    if (!out_pose) {
        return;
    }
    if (!t) {
        std::memset(out_pose, 0, sizeof(*out_pose));
        out_pose->qw = 1.0f;
        out_pose->anchor_qw = 1.0f;
        return;
    }
    *out_pose = t->snapshot_lock.load();
}

}  // extern "C"
