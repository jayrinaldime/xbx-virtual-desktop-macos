#pragma once

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    SVD_TRACK_3DOF_XREAL = 0,
    SVD_TRACK_HYBRID_6DOF = 1
} svd_tracking_mode_t;

typedef enum {
    SVD_BTN_NONE = 0,
    SVD_BTN_MENU_CLICK = 1,   // Recenter Workspace Anchor
    SVD_BTN_PLUS_CLICK = 2,   // Zoom workspace closer (or push/pull in Arrange Mode)
    SVD_BTN_MINUS_CLICK = 3,  // Zoom workspace farther
    SVD_BTN_PLUS_HOLD = 4,    // Next workspace profile
    SVD_BTN_MINUS_HOLD = 5    // Previous workspace profile
} svd_button_event_t;

typedef struct {
    float qw, qx, qy, qz;  // Head orientation in world frame (+X Right, +Y Up, -Z Fwd)
    float gyro_x_dps, gyro_y_dps, gyro_z_dps;  // For short lead prediction
    float pos_x_m, pos_y_m, pos_z_m;           // Head position in meters (0,0,0 in 3DoF)
    float anchor_qw, anchor_qx, anchor_qy, anchor_qz;  // Level-horizon Workspace Anchor rotation
    float anchor_x_m, anchor_y_m, anchor_z_m;          // Workspace Anchor origin
    uint64_t timestamp_ns;
    uint8_t xreal_connected;
    uint8_t tir5_connected;
    uint8_t tir5_position_locked;  // 1 = live 6DoF, 0 = holding last position
    uint8_t bias_locked;
    float xreal_hz;
    float tir5_hz;
} svd_pose_snapshot_t;

typedef void (*svd_button_callback_t)(svd_button_event_t event, void* ctx);

typedef struct svd_tracker svd_tracker_t;

svd_tracker_t* svd_tracker_create(void);
void svd_tracker_destroy(svd_tracker_t* t);
int svd_tracker_start(svd_tracker_t* t, svd_tracking_mode_t mode, const char* tir5_firmware_path);
void svd_tracker_stop(svd_tracker_t* t);
void svd_tracker_set_mode(svd_tracker_t* t, svd_tracking_mode_t mode);
void svd_tracker_recenter_anchor(svd_tracker_t* t);
void svd_tracker_set_button_callback(svd_tracker_t* t, svd_button_callback_t cb, void* ctx);
void svd_tracker_get_pose(const svd_tracker_t* t, svd_pose_snapshot_t* out_pose);

/// Extracts the level-horizon yaw-only quaternion around world +Y (pitch=0, roll=0).
void svd_quat_yaw_only(float qw,
                       float qx,
                       float qy,
                       float qz,
                       float* out_qw,
                       float* out_qx,
                       float* out_qy,
                       float* out_qz);

#ifdef __cplusplus
}
#endif
