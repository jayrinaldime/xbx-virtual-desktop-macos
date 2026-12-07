# Module, File, API & Interaction Design (`virtual_desktop`)

> **Role:** Senior Software Architecture Blueprint  
> **Companion Docs:** [prd.md](./prd.md) | [software_design_architecture.md](./software_design_architecture.md)

This document defines the exact **module boundaries, file layout, programming languages, public APIs, dependency rules, and runtime interaction flows** for `SpatialVirtualDesktop.app` on macOS Apple Silicon (`arm64`).

---

## 1. Architectural Layering & Dependency Rules

To prevent spaghetti coupling between real-time graphics, USB/HID threads, and macOS UI, the codebase enforces **strict downward dependencies** (higher layers may call lower layers; lower layers communicate upward only via callbacks, closures, or lock-free snapshots):

```mermaid
flowchart TD
    L4["Layer 4: App & UI (Swift / AppKit / SwiftUI)\nAppCoordinator, MenuBarController, ProfileEditorView"]
    L3["Layer 3: Spatial Interaction & Input (Swift)\nScreenManipulator, MouseRouter"]
    L2["Layer 2: Rendering, Capture & Displays (Swift / Metal)\nSpatialRenderer, CaptureManager, VirtualDisplayManager"]
    L1["Layer 1: Domain & Persistence (Swift)\nProfileStore, WorkspaceProfile, SpatialMath"]
    L0["Layer 0: Native Hardware & Private OS Bridges (C++17 / Obj-C++)\nTrackingBridge, CGVirtualDisplayBridge"]

    L4 --> L3
    L4 --> L2
    L4 --> L1
    L4 --> L0
    L3 --> L2
    L3 --> L1
    L3 --> L0
    L2 --> L1
    L2 --> L0
```

**Hard Architectural Invariants:**
1. **Zero locks on the 90/120 Hz Metal render thread** — pose (`TrackingBridge`) and textures (`CaptureManager`) are read via lock-free atomic snapshots.
2. **Single Owner per OS Resource** — only `VirtualDisplayManager` mutates macOS display topology; only `MouseRouter` owns `CGEventTap`; only `TrackingBridge` opens USB/HID devices.
3. **Zero Circular Dependencies** — `SpatialRenderer` never imports `AppCoordinator` or `ProfileStore`; `AppCoordinator` wires modules together at startup.

---

## 2. Module Specifications (Scope, Language, Files & Public APIs)

---

### Module 1: `TrackingBridge` (Layer 0 — Hardware & Sensor Fusion)
- **Scope:** Owns `libxreal_xbx.a` (1 kHz 3DoF IMU + hardware buttons) and `libtrackir5.a` + C++ P3P solver (120 Hz 6DoF X/Y/Z). Performs 3DoF / Hybrid 6DoF fusion, hold-on-occlusion (`D-013`), optional optical yaw-drift anchoring, and level-horizon Workspace Anchor recentering. Publishes lock-free pose snapshots for the render thread.
- **Language:** **C++17 + Objective-C++ (`.hpp`, `.mm`)** with a clean **C ABI header (`.h`)** imported directly into Swift via the Bridging Header. *(Why: directly links `libxreal_xbx.a` and `libtrackir5.a` with zero runtime overhead and deterministic atomic memory ordering.)*
- **Files:**
  - `src/bridge/TrackingBridge.h` — Public C ABI structs & functions exposed to Swift
  - `src/bridge/TrackingBridge.mm` — Implementation wrapping `xreal_xbx::Device`, `xreal_xbx::Ahrs3DoF`, `tir5_device_t`, and C++ P3P solver
  - `src/bridge/P3PPositionTracker.hpp` / `.cpp` — Reusable C++17 3-dot P3P position solver (factored from `xplane_plugin/src/p3p_tracker.cpp`)

**Public Types & Functions (`TrackingBridge.h`):**
```c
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
    float qw, qx, qy, qz;           // Head orientation in world frame (right-handed +X Right, +Y Up, -Z Fwd)
    float gyro_x_dps, gyro_y_dps, gyro_z_dps; // For short lead prediction
    float pos_x_m, pos_y_m, pos_z_m;// Head position in meters (0,0,0 in 3DoF)
    float anchor_qw, anchor_qx, anchor_qy, anchor_qz; // Level-horizon Workspace Anchor rotation
    float anchor_x_m, anchor_y_m, anchor_z_m;         // Workspace Anchor origin
    uint64_t timestamp_ns;
    uint8_t xreal_connected;
    uint8_t tir5_connected;
    uint8_t tir5_position_locked;   // 1 = live 6DoF, 0 = holding last position
    uint8_t bias_locked;
    float xreal_hz;
    float tir5_hz;
} svd_pose_snapshot_t;

typedef void (*svd_button_callback_t)(svd_button_event_t event, void* ctx);

typedef struct svd_tracker svd_tracker_t;

svd_tracker_t* svd_tracker_create(void);
void           svd_tracker_destroy(svd_tracker_t* t);
int            svd_tracker_start(svd_tracker_t* t, svd_tracking_mode_t mode, const char* tir5_firmware_path);
void           svd_tracker_stop(svd_tracker_t* t);  // Cleanly turns off TrackIR IR LEDs & closes HID
void           svd_tracker_set_mode(svd_tracker_t* t, svd_tracking_mode_t mode);
void           svd_tracker_recenter_anchor(svd_tracker_t* t); // Level-horizon yaw-only + current XYZ
void           svd_tracker_set_button_callback(svd_tracker_t* t, svd_button_callback_t cb, void* ctx);
void           svd_tracker_get_pose(const svd_tracker_t* t, svd_pose_snapshot_t* out_pose); // Lock-free
```

---

### Module 2: `CGVirtualDisplayBridge` (Layer 0 — Private macOS Display Bridge)
- **Scope:** Isolates all private CoreGraphics (`CGVirtualDisplay`) Objective-C runtime calls and physical display brightness/power helpers behind a safe, typed Objective-C interface so no private selectors leak into Swift.
- **Language:** **Objective-C (`.h`, `.m`)**. *(Why: `CGVirtualDisplay*` are Objective-C classes in `CoreGraphics.framework`; calling them from Obj-C avoids fragile Swift `NSClassFromString`/`performSelector` hacks.)*
- **Files:**
  - `src/bridge/CGVirtualDisplayBridge.h`
  - `src/bridge/CGVirtualDisplayBridge.m`
  - `src/bridge/Bridging-Header.h` — Imports both `TrackingBridge.h` and `CGVirtualDisplayBridge.h` into Swift

**Public Types & Functions (`CGVirtualDisplayBridge.h`):**
```objc
@interface SVDVirtualDisplayHandle : NSObject
@property (nonatomic, readonly) CGDirectDisplayID displayID;
@property (nonatomic, readonly) uint32_t logicalWidth;
@property (nonatomic, readonly) uint32_t logicalHeight;
@property (nonatomic, readonly) BOOL hiDPI;
- (void)invalidate; // Destroys the CGVirtualDisplay cleanly
@end

@interface SVDCGVirtualDisplayBridge : NSObject
+ (nullable SVDVirtualDisplayHandle *)createDisplayWithName:(NSString *)name
                                                   serialID:(uint32_t)serialID
                                               logicalWidth:(uint32_t)width
                                              logicalHeight:(uint32_t)height
                                                      hiDPI:(BOOL)hiDPI
                                                  refreshHz:(double)refreshHz
                                                      error:(NSError **)error;

+ (BOOL)applyModeToHandle:(SVDVirtualDisplayHandle *)handle
             logicalWidth:(uint32_t)width
            logicalHeight:(uint32_t)height
                    hiDPI:(BOOL)hiDPI
                refreshHz:(double)refreshHz;

+ (BOOL)isDisplaysHaveSeparateSpacesEnabled; // Reads com.apple.spaces spans-displays
+ (float)getDisplayBrightness:(CGDirectDisplayID)displayID;
+ (BOOL)setDisplayBrightness:(CGDirectDisplayID)displayID brightness:(float)value; // 0.0..1.0
@end
```

---

### Module 3: `ProfileStore` & Domain Models (Layer 1 — State & Persistence)
- **Scope:** Defines all immutable/Codable domain models (`WorkspaceProfile`, `VirtualScreenSpec`, `DisplayMode`, `TrackingMode`), 3D/2D transform math helpers (`SpatialMath`), and atomic JSON persistence in `config/desktop_profiles/`. Owns built-in default profiles (including the Mixed Curved Widescreen + Portrait preset and Virtual-Only presets).
- **Language:** **Swift** (`Foundation`, `simd`).
- **Files:**
  - `src/profiles/WorkspaceProfile.swift` — Codable structs & enums
  - `src/profiles/ProfileStore.swift` — JSON CRUD, `_active.json` pointer, default profile seeding
  - `src/profiles/SpatialMath.swift` — `simd_float4x4` builders, `yawOnly(quat)`, ray-plane & ray-cylinder intersection, world↔anchor conversions

**Public Functions (`ProfileStore.swift` & `SpatialMath.swift`):**
```swift
public final class ProfileStore {
    public init(directoryURL: URL)
    public func listProfiles() -> [WorkspaceProfile]
    public func loadActiveProfile() -> WorkspaceProfile
    public func saveProfile(_ profile: WorkspaceProfile) throws
    public func deleteProfile(name: String) throws
    public func duplicateProfile(named source: String, as newName: String) throws -> WorkspaceProfile
    public func setActiveProfile(name: String) throws -> WorkspaceProfile
    public func cycleProfile(delta: Int) throws -> WorkspaceProfile // For XREAL +/- long press
}

public enum SpatialMath {
    public static func anchorMatrix(from pose: svd_pose_snapshot_t) -> simd_float4x4
    public static func viewMatrix(from pose: svd_pose_snapshot_t, leadSec: Float) -> simd_float4x4
    public static func screenModelMatrix(spec: VirtualScreenSpec, anchor: simd_float4x4, zoomScale: Float) -> simd_float4x4
    public static func worldPoseToAnchorRelative(worldMatrix: simd_float4x4, anchor: simd_float4x4) -> (pos: SIMD3<Float>, eulerDeg: SIMD3<Float>)
    public static func raycastScreen(rayOrigin: SIMD3<Float>, rayDir: SIMD3<Float>, spec: VirtualScreenSpec, modelMatrix: simd_float4x4) -> RayHit?
}
```

---

### Module 4: `VirtualDisplayManager` (Layer 2 — macOS Display Orchestration)
- **Scope:** Manages live `CGVirtualDisplay` instances, detects the XREAL DisplayPort screen (`NSScreen` / EDID) and physical MacBook screen, computes & applies contiguous 2D macOS display arrangements (`CGConfigureDisplayOrigin`) matching 3D screen positions, handles Mixed vs. Virtual-Only primary display promotion, executes create-before-destroy profile switching, and guarantees safe restoration on XREAL unplug or app exit.
- **Language:** **Swift** (`CoreGraphics`, `AppKit`, calls `CGVirtualDisplayBridge`).
- **Files:**
  - `src/display/VirtualDisplayManager.swift`

**Public Types & Functions:**
```swift
public struct ManagedDisplay {
    public let specID: String
    public let displayID: CGDirectDisplayID
    public let frame2D: CGRect
}

public final class VirtualDisplayManager {
    public var onXrealDisconnected: (() -> Void)?
    public var onDisplaysChanged: (([ManagedDisplay]) -> Void)?

    public func detectXrealDisplayID() -> CGDirectDisplayID?
    public func detectPhysicalMainDisplayID() -> CGDirectDisplayID?

    /// Applies a full WorkspaceProfile (create-before-destroy to minimize window scattering).
    public func applyProfile(_ profile: WorkspaceProfile, xrealDisplayID: CGDirectDisplayID) throws -> [ManagedDisplay]

    /// Live single-monitor mutations without tearing down sibling displays.
    public func addDisplay(_ spec: VirtualScreenSpec, in profile: WorkspaceProfile) throws -> ManagedDisplay
    public func removeDisplay(specID: String, in profile: WorkspaceProfile) throws
    public func updateDisplayMode(specID: String, spec: VirtualScreenSpec) throws

    /// Re-syncs macOS 2D origins from current 3D anchor coordinates (e.g., after Arrange Mode drop).
    public func syncLayout2D(profile: WorkspaceProfile, xrealDisplayID: CGDirectDisplayID) throws

    /// Tears down all virtual displays and restores physical display as primary (0,0) + original brightness.
    public func teardownAndRestorePhysical()
}
```

---

### Module 5: `CaptureManager` (Layer 2 — Zero-Copy Screen Capture)
- **Scope:** Manages one `ScreenCaptureKit` (`SCStream`) per active virtual display. Converts incoming `IOSurface` frames into GPU `MTLTexture`s via `CVMetalTextureCache`, generates mipmaps via a lightweight `MTLBlitCommandEncoder`, and atomically publishes the latest texture per `specID` for lock-free reading by `SpatialRenderer`.
- **Language:** **Swift** (`ScreenCaptureKit`, `CoreVideo`, `Metal`).
- **Files:**
  - `src/display/CaptureManager.swift`

**Public Functions:**
```swift
public final class CaptureManager {
    public init(metalDevice: MTLDevice, commandQueue: MTLCommandQueue)

    public static func hasScreenRecordingPermission() -> Bool
    public static func requestScreenRecordingPermission()

    public func startCapturing(displays: [ManagedDisplay], specs: [VirtualScreenSpec]) async throws
    public func addCapture(display: ManagedDisplay, spec: VirtualScreenSpec) async throws
    public func stopCapture(specID: String) async
    public func stopAll() async

    /// Lock-free read called by SpatialRenderer at 90/120 Hz.
    public func latestTexture(for specID: String) -> MTLTexture?
}
```

---

### Module 6: `SpatialRenderer` (Layer 2 — 90/120 Hz Metal AR Renderer)
- **Scope:** Owns the non-activating, mouse-transparent borderless fullscreen `NSPanel` on the XREAL display (`#000000` pure black OLED transparency), the `CVDisplayLink`-driven 90/120 Hz Metal render loop, flat & cylindrical curved quad mesh generation, 16× anisotropic text sampling, Arrange Mode highlight overlays, and 3D gaze raycasting.
- **Language:** **Swift + Metal Shading Language (`.swift`, `.metal`)**.
- **Files:**
  - `src/render/SpatialRenderer.swift` — `NSPanel`, `CAMetalLayer`, `CVDisplayLink`, draw loop, raycasting
  - `src/render/ScreenMesh.swift` — Procedural flat & cylindrical curved vertex/index buffers
  - `src/render/Shaders.metal` — Vertex transform, anisotropic mipmapped texture sampling, Arrange Mode border glow

**Public Functions:**
```swift
public struct RayHit {
    public let specID: String
    public let worldPoint: SIMD3<Float>
    public let uv: SIMD2<Float>        // Normalized [0..1] screen coords for gaze cursor warp
    public let distanceM: Float
}

public final class SpatialRenderer {
    public init(metalDevice: MTLDevice,
                commandQueue: MTLCommandQueue,
                tracker: OpaquePointer, // svd_tracker_t*
                captureManager: CaptureManager)

    public func start(onXrealDisplayID displayID: CGDirectDisplayID, profile: WorkspaceProfile) throws
    public func stop()

    public func updateProfile(_ profile: WorkspaceProfile)          // Thread-safe atomic swap
    public func setZoomScale(_ scale: Float)
    public func setBrightness(_ brightness: Float)                  // AR screen brightness [0.1..1.0]
    public func setArrangeHighlight(selectedSpecID: String?, active: Bool)
    public func setFieldOfViewDeg(_ diagonalFovDeg: Float)

    /// Raycasts current head gaze against active 3D screen meshes.
    public func raycastCurrentGaze() -> RayHit?
}
```

---

### Module 7: `ScreenManipulator` (Layer 3 — 3D Grab, Move & Anchor)
- **Scope:** Implements **Arrange Mode**: grabs the gazed virtual monitor (Head-Carry), handles mouse 3D drag and scroll modifiers (distance `Z`, physical width, curvature), applies optional Auto-Face User and 3D Edge Snap, converts the dropped world pose back to anchor-relative coordinates, and notifies `AppCoordinator` to persist and re-sync 2D layout.
- **Language:** **Swift** (`simd`).
- **Files:**
  - `src/render/ScreenManipulator.swift`

**Public Functions:**
```swift
public final class ScreenManipulator {
    public var isArrangeModeActive: Bool { get }
    public var onScreenPosePreview: ((WorkspaceProfile) -> Void)?
    public var onScreenAnchored: ((WorkspaceProfile) -> Void)? // Fires on drop -> save + sync 2D

    public init(tracker: OpaquePointer, renderer: SpatialRenderer)

    public func setArrangeMode(_ enabled: Bool, profile: WorkspaceProfile)
    public func beginGrabGazedScreen() -> String?              // Returns grabbed specID (nil if locked/miss)
    public func updateHeadCarryTick()                          // Called on frame tick while grabbing
    public func handleMouseDrag(dx: Float, dy: Float)          // Fine 3D azimuth/elevation drag
    public func handleScroll(deltaY: Float, shift: Bool, option: Bool) // Distance / Size / Curve
    public func endGrabAndAnchor()                             // Drops screen & fires onScreenAnchored
    public func placeScreenAtCurrentGaze(specID: String)       // "Place Where I'm Looking"
}
```

---

### Module 8: `MouseRouter` (Layer 3 — Consistent Mouse Navigation)
- **Scope:** Owns the global `CGEventTap`. Blocks the cursor from ever entering the XREAL display (and physical display in Virtual-Only mode), applies smooth proportional Y-edge mapping across mismatched-height boundaries (e.g., Widescreen ↔ Portrait), routes mouse drag/scroll events to `ScreenManipulator` when Arrange Mode is active, and executes Head-Gaze Cursor Warp (`CGWarpMouseCursorPosition`).
- **Language:** **Swift** (`CoreGraphics`, `ApplicationServices`).
- **Files:**
  - `src/input/MouseRouter.swift`

**Public Functions:**
```swift
public final class MouseRouter {
    public static func hasAccessibilityPermission() -> Bool
    public static func requestAccessibilityPermission()

    public func start(allowedDisplays: [CGRect], blockedDisplays: [CGRect]) throws
    public func stop()
    public func updateTopology(allowedDisplays: [CGRect], blockedDisplays: [CGRect])
    public func setArrangeIntercept(active: Bool, manipulator: ScreenManipulator?)

    /// Warps macOS cursor to the exact point (or center) of the screen hit by head gaze.
    public func warpCursorToRayHit(_ hit: RayHit, managedDisplays: [ManagedDisplay])
}
```

---

### Module 9: `AppCoordinator` & UI (Layer 4 — App Lifecycle, Menu Bar & Editor)
- **Scope:** Top-level orchestrator that wires all modules together, handles global hotkeys (`Recenter`, `Arrange Mode`, `Gaze Warp`, `Emergency Restore`), dispatches XREAL hardware button events, and drives the macOS Menu Bar popover (`MenuBarController`) and SwiftUI Workspace Profile Editor (`ProfileEditorView`).
- **Language:** **Swift** (`AppKit`, `SwiftUI`).
- **Files:**
  - `src/app/main.swift` — Entry point + `SIGINT`/`SIGTERM` signal hooks
  - `src/app/AppCoordinator.swift` — Lifecycle state machine (`idle`, `starting`, `running`, `arranging`, `restoring`)
  - `src/app/MenuBarController.swift` — `NSStatusItem`, quick toggles, status badges, Spaces/permission warnings
  - `src/app/ProfileEditorView.swift` — SwiftUI interactive CRUD UI for profiles & live screen controls

**Public Functions (`AppCoordinator.swift`):**
```swift
@MainActor
public final class AppCoordinator: ObservableObject {
    public func startVirtualDesktop() async
    public func stopVirtualDesktop() async
    public func emergencyRestore()                      // Synchronous, safe from hotkey/unplug/signal

    public func switchProfile(named name: String) async
    public func addVirtualScreen(template: ScreenTemplate) async
    public func removeVirtualScreen(specID: String) async
    public func updateScreenSpec(_ spec: VirtualScreenSpec) async

    public func setDisplayMode(_ mode: DisplayMode) async
    public func setTrackingMode(_ mode: TrackingMode)
    public func recenterWorkspace()
    public func toggleArrangeMode()
    public func warpCursorToGaze()
}
```

---

## 3. End-to-End System Interaction Flows

### Flow 1: Startup & Preflight Sequence
```mermaid
sequenceDiagram
    actor User
    participant App as AppCoordinator
    participant Store as ProfileStore
    participant VDM as VirtualDisplayManager
    participant Track as TrackingBridge
    participant Cap as CaptureManager
    participant Rend as SpatialRenderer
    participant Mouse as MouseRouter

    User->>App: Click "Start Virtual Desktop"
    App->>App: Check Screen Recording, Accessibility & Separate Spaces
    App->>Store: loadActiveProfile()
    App->>VDM: detectXrealDisplayID()
    App->>Track: svd_tracker_start(profile.trackingMode, fwPath)
    App->>VDM: applyProfile(profile, xrealID)
    VDM-->>App: [ManagedDisplay] (CGVirtualDisplay + 2D origins synced)
    App->>Cap: startCapturing(managedDisplays, profile.displays)
    App->>Rend: start(onXrealDisplayID: xrealID, profile: profile)
    App->>Mouse: start(allowedDisplays, blockedDisplays)
```

### Flow 2: Real-Time 90/120 Hz AR Render Loop (Hot Path)
1. XREAL `CVDisplayLink` fires on the Metal render thread at 90 Hz / 120 Hz.
2. `SpatialRenderer` calls `svd_tracker_get_pose(tracker, &pose)` (**lock-free** atomic read of latest 1 kHz XREAL quaternion + 120 Hz TrackIR position + Workspace Anchor).
3. `SpatialRenderer` computes `viewMatrix(pose, leadSec: 0.006)` and `anchorMatrix(pose)`.
4. For each `VirtualScreenSpec`:
   - Calls `CaptureManager.latestTexture(for: spec.id)` (**lock-free** `MTLTexture` read).
   - Binds `ScreenMesh` (flat or curved) and draws with 16× anisotropic mipmapped sampler onto pure-black `#000000` framebuffer.
5. Presents `CAMetalDrawable` to the XREAL DisplayPort output.

### Flow 3: Direct 3D Grab, Move & Anchor (Arrange Mode)
```mermaid
sequenceDiagram
    actor User
    participant App as AppCoordinator
    participant Mouse as MouseRouter
    participant Manip as ScreenManipulator
    participant Rend as SpatialRenderer
    participant Store as ProfileStore
    participant VDM as VirtualDisplayManager

    User->>App: Press Arrange Hotkey (Cmd+Opt+G)
    App->>Manip: setArrangeMode(true, profile)
    App->>Mouse: setArrangeIntercept(true, manipulator)
    User->>Mouse: Mouse Down (Grab)
    Mouse->>Manip: beginGrabGazedScreen()
    Manip->>Rend: raycastCurrentGaze() -> RayHit(specID)
    loop While Holding / Looking / Scrolling
        Manip->>Manip: updateHeadCarryTick() + handleScroll(depth/size/curve)
        Manip-->>Rend: updateProfile(previewProfile)
    end
    User->>Mouse: Mouse Up (Drop & Anchor)
    Mouse->>Manip: endGrabAndAnchor()
    Manip->>Manip: Compute anchor-relative pose + Edge Snap
    Manip-->>App: onScreenAnchored(updatedProfile)
    App->>Store: saveProfile(updatedProfile)
    App->>VDM: syncLayout2D(updatedProfile, xrealID)
    App->>Mouse: updateTopology(allowed, blocked)
```

### Flow 4: Profile Switch (Anti-Scatter)
1. User picks a new profile in Menu Bar (or long-presses XREAL `+`/`-` → `TrackingBridge` fires `SVD_BTN_PLUS_HOLD` → `AppCoordinator.switchProfile`).
2. `VirtualDisplayManager.applyProfile` creates the new profile's `CGVirtualDisplay`s **first**, syncs 2D origins, then invalidates old `CGVirtualDisplay` handles.
3. `CaptureManager` starts `SCStream`s for new displays and stops old streams.
4. `SpatialRenderer.updateProfile` atomically swaps screen meshes & specs.
5. `MouseRouter.updateTopology` updates allowed/blocked display bounds.

### Flow 5: Unplug & Emergency Restore (Safety Path)
1. XREAL DisplayPort disconnects (`VirtualDisplayManager.onXrealDisconnected`) **or** user presses `Cmd+Opt+Ctrl+Esc` **or** app quits:
2. `AppCoordinator.emergencyRestore()` runs synchronously:
   - `MouseRouter.stop()` (releases `CGEventTap` immediately so cursor is never stuck)
   - `SpatialRenderer.stop()` (closes Metal `NSPanel`)
   - `CaptureManager.stopAll()`
   - `VirtualDisplayManager.teardownAndRestorePhysical()` (destroys virtual displays, restores physical display at `(0,0)` + original brightness)
   - `svd_tracker_stop(tracker)` (closes HID, turns off TrackIR 5 IR LEDs)

---

## 4. Build & Packaging Plan (`virtual_desktop/Makefile`)
- Compiles C++17 / Obj-C++ bridges (`clang++ -arch arm64 -std=c++17`) against `../xreal_driver/build/libxreal_xbx.a` and `../driver/build/libtrackir5.a`.
- Compiles Metal shaders (`xcrun metal` → `xcrun metallib`) into `default.metallib`.
- Compiles Swift sources (`swiftc -target arm64-apple-macos13.0 -import-objc-header src/bridge/Bridging-Header.h`) and links Apple frameworks + static `.a` libs.
- Bundles `SpatialVirtualDesktop.app` with `Info.plist` and ad-hoc codesigns (`codesign --force --deep --sign -`) so macOS Screen Recording & Accessibility permissions persist cleanly across rebuilds.
