#pragma once

#include "TrackingBridge.h"

#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <type_traits>

namespace svd {

/// Lock-free single-writer, multi-reader seqlock for trivially copyable snapshots.
template <typename T>
class SeqLock {
    static_assert(std::is_trivially_copyable_v<T>, "SeqLock requires trivially copyable T");

public:
    SeqLock() {
        std::memset(&data_, 0, sizeof(T));
    }

    explicit SeqLock(const T& initial) : data_(initial) {}

    void store(const T& value) noexcept {
        uint64_t s = seq_.load(std::memory_order_relaxed);
        seq_.store(s + 1, std::memory_order_release);
        std::atomic_thread_fence(std::memory_order_release);
        std::memcpy(&data_, &value, sizeof(T));
        seq_.store(s + 2, std::memory_order_release);
    }

    T load() const noexcept {
        T copy;
        for (;;) {
            uint64_t s1 = seq_.load(std::memory_order_acquire);
            if ((s1 & 1ULL) != 0ULL) {
                continue;
            }
            std::memcpy(&copy, &data_, sizeof(T));
            std::atomic_thread_fence(std::memory_order_acquire);
            uint64_t s2 = seq_.load(std::memory_order_relaxed);
            if (s1 == s2) {
                return copy;
            }
        }
    }

private:
    std::atomic<uint64_t> seq_{0};
    T data_;
};

/// Level-horizon yaw-only quaternion around world +Y (+X Right, +Y Up, -Z Forward).
inline void quat_yaw_only(float qw,
                          float qx,
                          float qy,
                          float qz,
                          float& out_qw,
                          float& out_qx,
                          float& out_qy,
                          float& out_qz) noexcept {
    const double n = std::sqrt(double(qw) * qw + double(qx) * qx + double(qy) * qy + double(qz) * qz);
    if (n < 1e-8) {
        out_qw = 1.0f;
        out_qx = 0.0f;
        out_qy = 0.0f;
        out_qz = 0.0f;
        return;
    }
    const double w = qw / n;
    const double x = qx / n;
    const double y = qy / n;
    const double z = qz / n;

    // Rotate local forward (0, 0, -1) into world space.
    const double fx = -2.0 * (x * z + w * y);
    const double fz = 2.0 * (x * x + y * y) - 1.0;
    const double horiz = std::hypot(fx, fz);

    if (horiz > 1e-5) {
        const double yaw = std::atan2(-fx, -fz);
        const double half = 0.5 * yaw;
        out_qw = static_cast<float>(std::cos(half));
        out_qx = 0.0f;
        out_qy = static_cast<float>(std::sin(half));
        out_qz = 0.0f;
        return;
    }

    // Fallback near straight up/down pitch singularity: twist about +Y.
    const double yn = std::hypot(w, y);
    if (yn > 1e-8) {
        out_qw = static_cast<float>(w / yn);
        out_qx = 0.0f;
        out_qy = static_cast<float>(y / yn);
        out_qz = 0.0f;
    } else {
        out_qw = 1.0f;
        out_qx = 0.0f;
        out_qy = 0.0f;
        out_qz = 0.0f;
    }
}

/// Debounces XREAL hardware button events with a 600 ms post-connect guard (D-018).
class ButtonDebounceState {
public:
    static constexpr uint64_t kPostConnectDebounceNs = 600ULL * 1000ULL * 1000ULL;

    void reset(uint64_t connect_time_ns) noexcept {
        connect_time_ns_ = connect_time_ns;
    }

    svd_button_event_t process(uint8_t button, uint8_t event, uint64_t now_ns) const noexcept {
        if (now_ns < connect_time_ns_ || (now_ns - connect_time_ns_) < kPostConnectDebounceNs) {
            return SVD_BTN_NONE;
        }
        // xreal_xbx: button 1=menu, 2=vol+, 3=vol-; event 1=click, 3=long press.
        if (button == 1 && event == 1) {
            return SVD_BTN_MENU_CLICK;
        }
        if (button == 2 && event == 1) {
            return SVD_BTN_PLUS_CLICK;
        }
        if (button == 3 && event == 1) {
            return SVD_BTN_MINUS_CLICK;
        }
        if (button == 2 && event == 3) {
            return SVD_BTN_PLUS_HOLD;
        }
        if (button == 3 && event == 3) {
            return SVD_BTN_MINUS_HOLD;
        }
        return SVD_BTN_NONE;
    }

private:
    uint64_t connect_time_ns_ = 0;
};

}  // namespace svd
