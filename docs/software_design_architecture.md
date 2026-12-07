# Software Design & Architecture: Spatial Virtual Desktop (`virtual_desktop`)

This document defines the technical architecture, module interfaces, threading model, coordinate math, and data schemas for the **Spatial Virtual Desktop** macOS Apple Silicon (`arm64`) application described in [prd.md](./prd.md). For the detailed file-by-file module breakdown, public function signatures, and end-to-end interaction flows, see [module_design.md](./module_design.md).

---

## 1. High-Level System Architecture

```mermaid
flowchart TB
    subgraph Hardware["Hardware Inputs"]
        XREAL_HID["XREAL xbx a01+ (USB HID)\n1 kHz IMU + Buttons"]
        TIR5_USB["TrackIR 5 (USB Bulk)\n120 Hz IR Blobs (Optional)"]
    end

    subgraph NativeCore["Existing C++17 Static Libraries"]
        LIB_XREAL["libxreal_xbx.a\n(IOKit HID + Mahony 3DoF AHRS)"]
        LIB_TIR5["libtrackir5.a + P3P Solver\n(libusb + 6DoF Position)"]
    end

    subgraph App["SpatialVirtualDesktop.app (Swift + Obj-C++ / Metal)"]
        TRACK["TrackingEngine\n3DoF / Hybrid 6DoF + Workspace Anchor"]
        PROFILES["ProfileStore\nJSON CRUD + Active State"]
        VDM["VirtualDisplayManager\nCGVirtualDisplay + CGConfigureDisplayOrigin"]
        CAPTURE["CaptureManager\nScreenCaptureKit (IOSurface -> MTLTexture)"]
        MOUSE["MouseRouter\nCGEventTap Guard + Edge Mapping + Gaze Warp"]
        RENDER["SpatialRenderer\n90/120 Hz Metal AR (Pure Black #000000)"]
        UI["MenuBarApp & Placement HUD\nLive Add/Delete/Edit UI + Hotkeys"]
    end

    subgraph macOS["macOS WindowServer & Display Output"]
        VDISPS["Virtual Displays (1..N)\nHost Real macOS Apps"]
        XREAL_DP["XREAL DisplayPort Output\n1920x1080 @ 90-120 Hz"]
    end

    XREAL_HID --> LIB_XREAL --> TRACK
    TIR5_USB --> LIB_TIR5 --> TRACK

    UI <--> PROFILES
    PROFILES --> VDM
    PROFILES --> RENDER
    PROFILES --> MOUSE

    VDM --> VDISPS
    VDISPS --> CAPTURE
    CAPTURE -->|"Zero-copy MTLTexture"| RENDER
    TRACK -->|"Lock-free Atomic Pose + Buttons"| RENDER
    TRACK -->|"Head Ray"| MOUSE
    TRACK -->|"Button Actions"| UI

    RENDER -->|"Non-activating Fullscreen Metal Panel"| XREAL_DP
```

---

## 2. Technology Stack & Build Strategy
Honoring `D-008` (zero new host Homebrew packages) and reusing our verified native drivers:

- **Application Shell & UI:** **Swift 5.9+ (`AppKit` + `SwiftUI`)** — clean macOS menu bar app (`NSStatusItem`), reactive profile/display editor window, native `ScreenCaptureKit` async/await APIs, and `Metal` / `MetalKit`.
- **Private CoreGraphics & C++ Interop Layer:** **Objective-C++ (`.mm`)** bridging header exposing:
  - Private `CGVirtualDisplay` Objective-C classes (`CGVirtualDisplayDescriptor`, `CGVirtualDisplaySettings`, `CGVirtualDisplayMode`, `CGVirtualDisplay`).
  - Existing C++17 static libraries:
    - `../xreal_driver/build/libxreal_xbx.a` (`xreal_driver/include/xreal_xbx/c_api.h` & `device.hpp`)
    - `../driver/build/libtrackir5.a` (`driver/include/trackir5/c_api.h`)
    - Shared C++17 6DoF P3P solver (reused/factored from `../xplane_plugin/src/p3p_tracker.cpp`).
- **Apple Frameworks Only:** `Metal`, `MetalKit`, `QuartzCore`, `ScreenCaptureKit`, `CoreGraphics`, `CoreVideo`, `IOKit`, `CoreFoundation`, `AppKit`, `SwiftUI`, `Security`.
- **Build System:** `Makefile` (or SwiftPM + `Makefile` wrapper) using host Apple `clang++` and `swiftc`, producing a self-contained `SpatialVirtualDesktop.app` bundle (`arm64`) with `Info.plist` usage descriptions for Screen Recording & Accessibility.

---

## 3. Module Breakdown

### 3.1 `TrackingEngine` (Obj-C++ / C++17)
Owns hardware connections, sensor fusion, and the Workspace Anchor transform.

- **Inputs:**
  - `libxreal_xbx` (~1,000 Hz IMU callback + button events: `Menu/X`, `+`, `-`, short click vs. long hold, with 600 ms post-connect debounce per `D-018`).
  - `libtrackir5` (120 Hz IR blob stream → P3P 6DoF solver for `X, Y, Z` position and optional forward yaw reference).
- **Tracking Modes:**
  - `mode == .threeDoF`: Rotation from `xreal_xbx::Ahrs3DoF` (`qw, qx, qy, qz`); translation = `(0, 0, 0)`.
  - `mode == .hybridSixDoF`:
    - **Rotation:** Directly from `libxreal_xbx` (1 kHz) — zero optical FOV cutoff when turning toward side monitors.
    - **Translation (`X, Y, Z`):** From `libtrackir5` P3P solver (in meters, smoothed with One-Euro filter and linearly interpolated between 120 Hz frames).
    - **Occlusion / Disconnect Behavior:** Holds last valid `X, Y, Z` indefinitely with configurable re-acquire confirmation (`D-013`), or smoothly blends back to `(0, 0, 0)` if user toggles back to 3DoF.
    - **Optional Optical Yaw Drift Correction:** When TrackIR 5 has a clean 3-dot lock within ±25° forward yaw, apply a very gentle complementary correction (e.g., `tau ~ 15–30 s`) to eliminate long-session IMU yaw drift without introducing optical jitter.
- **Lock-Free Pose Publication:**
  - Publishes latest `HeadPoseSnapshot { quat, pos_m, gyro_dps, timestamp_ns, tracking_state }` via a lock-free atomic double-buffer (seqlock) so the 90/120 Hz Metal render thread never blocks on USB/HID threads.

### 3.2 Coordinate Systems & Workspace Anchor Math
All 3D math uses a single right-handed coordinate frame matching both `xreal_xbx::Ahrs3DoF` and Metal's standard camera convention:
- **`+X`:** Right
- **`+Y`:** Up (gravity-aligned)
- **`-Z`:** Forward (user's view direction)

#### Anchoring & Level-Horizon Recenter
Each virtual screen $i$ in a profile stores its pose $T_{\text{anchor} \leftarrow \text{screen}_i}$ relative to a single **Workspace Anchor**.

When the user triggers **Recenter** at head pose $(q_{\text{head}}, p_{\text{head}})$:
1. Extract **yaw-only** rotation around world `+Y`:
   $$q_{\text{anchor}} = \text{yaw\_only}(q_{\text{head}})$$
   *(Discards head pitch and roll so screens remain strictly horizon-level.)*
2. Record anchor translation:
   $$p_{\text{anchor}} = \begin{cases} p_{\text{head}} & \text{in Hybrid 6DoF} \\ (0, 0, 0) & \text{in 3DoF} \end{cases}$$
3. Every render frame, compute the camera view matrix $V$ from current $(q_{\text{head}}, p_{\text{head}})$ (with optional ~5–8 ms gyro lead prediction: $q_{\text{pred}} = q_{\text{head}} \otimes \exp(\frac{1}{2} \omega \Delta t)$), and transform each screen $i$ into world space via:
   $$M_{\text{screen}_i} = T_{\text{world} \leftarrow \text{anchor}} \cdot T_{\text{anchor} \leftarrow \text{screen}_i}$$

Because every screen is parented to $T_{\text{world} \leftarrow \text{anchor}}$, recentering snaps the entire multi-screen constellation cleanly to the user's new seated position and heading while preserving exact inter-screen geometry.

### 3.3 `VirtualDisplayManager` (Objective-C++ + Swift)
Manages the lifecycle and macOS display topology of `CGVirtualDisplay` instances.

- **Display Creation:**
  - Instantiates `CGVirtualDisplay` with custom `CGVirtualDisplayDescriptor` (name, unique serial, physical size in mm, max pixel dimensions) and `CGVirtualDisplaySettings` (`hiDPI = 1` for 2× sharp text, plus `CGVirtualDisplayMode` for target width/height/refresh).
  - Portrait displays are configured natively with `height > width` (e.g., logical `1080×1920` or `900×1600` HiDPI) so macOS apps automatically lay out in portrait without needing rotation hacks.
- **2D ↔ 3D Arrangement Sync (`CGConfigureDisplayOrigin`):**
  - Projects each virtual screen's 3D anchor coordinates `(azimuth, elevation)` into a contiguous 2D macOS display arrangement:
    - **Mixed Mode:** Keeps the physical MacBook display at `(0, 0)` (or centered below), places virtual displays directly above/beside it in matching left-to-right order, and parks the XREAL display far off-corner (e.g. `(+20000, +20000)`).
    - **Virtual-Only Mode:** Promotes the profile's designated primary virtual display to `(0, 0)` (moving macOS Menu Bar & Dock into the virtual workspace), arranges sibling virtual displays contiguously around it, and parks both the XREAL display and any physical display off-corner.
- **Safe Profile Switching (Anti-Scatter):**
  - When switching profiles, creates the new profile's `CGVirtualDisplay` objects *before* releasing the previous profile's displays, and optionally restores saved per-profile window bounds via `AXUIElement`.
- **Emergency & Unplug Recovery:**
  - Listens for `CGDisplayRegisterReconfigurationCallback` (detecting XREAL DisplayPort disconnect). On unplug, emergency hotkey, or app termination (`applicationWillTerminate` / `SIGINT` / `SIGTERM`), destroys all virtual displays and restores the physical display to `(0, 0)` + original brightness.

### 3.4 `CaptureManager` (Swift + `ScreenCaptureKit`)
Streams live pixels from each virtual display into Metal textures with zero CPU copies.

- One `SCStream` per active `CGVirtualDisplay` (`SCContentFilter(display:excludingWindows:[])`).
  - **Seamless Fullscreen & Maximize Capture:** Display-level `SCContentFilter` follows macOS Spaces automatically on that virtual display, so entering native macOS Fullscreen (green button or YouTube fullscreen) or Maximize/Fill occupies 100% of that virtual monitor's texture without interruption or blacking out other displays.
  - **macOS Spaces Preflight Check:** At startup, check `com.apple.spaces` (`spans-displays == false`, i.e. *"Displays have separate Spaces"* enabled — macOS default). If disabled, surface a clear warning in the Menu Bar UI because disabling separate Spaces causes macOS native fullscreen to blank sibling displays.
- `SCStreamConfiguration`:
  - `width` / `height` matched to the virtual display's backing pixel size (2× HiDPI).
  - `pixelFormat = kCVPixelFormatType_32BGRA`.
  - `minimumFrameInterval = CMTime(value: 1, timescale: 60)` (or `90`/`120` configurable per display).
  - `showsCursor = true` (native macOS cursor baked in with zero sync lag).
  - `queueDepth = 3` on a dedicated high-priority `DispatchQueue`.
- On each `CMSampleBuffer`, extracts the underlying `IOSurface` via `CVMetalTextureCacheCreateTextureFromImage` and atomically swaps the `MTLTexture` pointer read by `SpatialRenderer`.
- Generates mipmaps on a lightweight `MTLBlitCommandEncoder` pass whenever a new frame arrives so the fragment shader gets artifact-free text downsampling.

### 3.5 `SpatialRenderer` (Swift + Metal)
Renders the floating virtual screens onto the XREAL display at native refresh rate.

- **Window Setup (Non-Focus-Stealing):**
  - Borderless `NSPanel` covering `NSScreen` matching the XREAL DisplayPort display (`VID 0x3318` / EDID match or user-selected target display).
  - `styleMask = [.borderless, .nonactivatingPanel]`
  - `level = .screenSaver` (or `.floating` above menu bar), `ignoresMouseEvents = true`, `canBecomeKey = false`, `canBecomeMain = false`, `collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]`.
- **AR Transparency & Render Loop:**
  - `CAMetalLayer` synchronized to the XREAL display's `CVDisplayLink` (90 Hz or 120 Hz).
  - Clear color: `MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)` — pure black = physically transparent on XREAL Micro-OLED optics.
  - Camera intrinsics matched to XREAL `xbx a01+` (~46° diagonal FOV, 16:9 aspect, tunable in settings for exact 1:1 angular match).
- **Mesh & Sampling:**
  - **Flat Quad:** 2 triangles with UV `(0,0)..(1,1)`.
  - **Cylindrical Curved Mesh:** Configurable subdivision (e.g., 48 horizontal segments) bent around a vertical cylinder of radius `curve_radius_m` centered behind/around the user.
  - **Text-Sharp Sampler:** `MTLSamplerState` with `minFilter = .linear`, `magFilter = .linear`, `mipFilter = .linear`, `maxAnisotropy = 16`.
  - **Visual Polish:** Optional subtle thin active-screen border glow (e.g. 2 px dim cyan) when in Placement/Edit Mode or when using Head-Gaze Cursor Warp.
- **3D Gaze Raycasting & Interactive Arrange Mode (Grab, Move & Anchor):**
  - Intersects the user's forward head ray `(p_head, forward_dir)` against each screen's curved/flat mesh to power:
    - **Head-Gaze Cursor Warp** (maps hit `(u, v)` directly to macOS screen pixel coordinates on that virtual display).
    - **Direct 3D Grab & Move (Arrange Mode):** When Arrange Mode is active, `MouseRouter` temporarily intercepts mouse click/drag/scroll events and routes them to a `ScreenManipulator` controller instead of the underlying apps:
      1. **Grab (Head-Carry):** Raycast selects the gazed monitor (`screen_i`) and stores its offset in head space ($T_{\text{head} \leftarrow \text{screen}_i}$). As the user looks around, the monitor moves smoothly in real time.
      2. **Scroll Modifiers:** Plain scroll (or XREAL `+`/`-`) updates radial distance $d$; `Shift + Scroll` updates `width_m`; `Opt + Scroll` updates `curve_radius_m`.
      3. **Mouse 3D Drag:** Drag deltas adjust azimuth/elevation around the Workspace Anchor for fine positioning without moving the head.
      4. **Auto-Face & Edge Snap:** Optional auto-orientation aligns screen normal toward the Workspace Anchor origin; edge snapping checks bounding edges of neighboring screens within a snap threshold (e.g., 5 cm).
      5. **Anchor (Drop):** Converts the screen's final world pose back into anchor-relative coordinates:
         $$T_{\text{anchor} \leftarrow \text{screen}_i} = T_{\text{world} \leftarrow \text{anchor}}^{-1} \cdot T_{\text{world} \leftarrow \text{screen}_i}$$
         persists the updated pose to `ProfileStore`, and triggers `VirtualDisplayManager` to re-sync macOS's 2D display arrangement (`CGConfigureDisplayOrigin`) to match the new 3D positions.

### 3.6 `MouseRouter` (Swift / CoreGraphics `CGEventTap`)
Guarantees consistent, trap-free mouse navigation across mixed physical and virtual displays.

- Runs a passive/active `CGEventTap` on `.mouseMoved`, `.leftMouseDragged`, `.rightMouseDragged`, `.otherMouseDragged`.
- **Display Exclusion Guard:**
  - Maintains a list of **allowed display rects** (virtual displays + physical display in Mixed Mode; virtual displays only in Virtual-Only Mode).
  - If a mouse event's target coordinate falls inside the XREAL display (or an excluded physical display), clamps/projects the cursor back onto the nearest valid edge of the last allowed display.
- **Mismatched-Height Edge Mapping:**
  - When crossing a shared vertical boundary between two screens of different heights (e.g., Widescreen height `900` ↔ Portrait height `1600`), optionally maps normalized $y \in [0, 1]$ smoothly across the seam so the cursor never hits an invisible wall at the top/bottom corner.
- **Head-Gaze Cursor Warp:**
  - On hotkey press, queries `SpatialRenderer` for the currently gazed virtual screen and hit `(u, v)` (or screen center) and calls `CGWarpMouseCursorPosition`.

### 3.7 `ProfileStore` & JSON Schema
Workspace profiles live in `config/desktop_profiles/<name>.json` with `config/desktop_profiles/_active.json` recording the active profile name.

```json
{
  "name": "coding_and_media",
  "display_mode": "mixed",
  "tracking_mode": "hybrid_6dof",
  "primary_virtual_display_id": null,
  "workspace_zoom_scale": 1.0,
  "displays": [
    {
      "id": "main_curved",
      "label": "Curved Widescreen",
      "logical_width": 2560,
      "logical_height": 1080,
      "hidpi": true,
      "refresh_hz": 60,
      "width_m": 1.35,
      "curve_radius_m": 1.8,
      "anchor_pos_m": [ -0.25, 0.28, -1.60 ],
      "anchor_euler_deg": [ 0.0, -5.0, 0.0 ],
      "auto_face_user": true,
      "anchor_locked": false,
      "layout_2d_hint": { "relation": "above", "target": "physical_main" }
    },
    {
      "id": "side_portrait",
      "label": "Portrait (AGY Chat)",
      "logical_width": 900,
      "logical_height": 1600,
      "hidpi": true,
      "refresh_hz": 60,
      "width_m": 0.52,
      "curve_radius_m": 0.0,
      "anchor_pos_m": [ 0.72, 0.25, -1.45 ],
      "anchor_euler_deg": [ -24.0, -4.0, 0.0 ],
      "auto_face_user": true,
      "anchor_locked": false,
      "layout_2d_hint": { "relation": "right_of", "target": "main_curved" }
    }
  ]
}
```

### 3.8 `MenuBarApp` & Interactive Placement UI (SwiftUI + AppKit)
- **Menu Bar (`NSStatusItem`):**
  - Start / Stop Virtual Desktop
  - Profile switcher (instant switch between saved profiles)
  - Tracking mode toggle (`3DoF XREAL` / `Hybrid 6DoF` / `Recenter`)
  - Display mode toggle (`Mixed` / `Virtual-Only`)
  - Live hardware status badges (XREAL IMU Hz, TrackIR 5 lock status, permissions status)
- **Workspace Editor Window:**
  - Create / Duplicate / Rename / Delete profiles.
  - Add / Delete virtual displays live (with quick templates: *1080p*, *1440p*, *Ultrawide 21:9*, *Portrait 9:16*).
  - Per-screen live sliders: Distance, Height (`Y`), Horizontal Angle (`Yaw`), Tilt (`Pitch`), Physical Width, Curvature Radius, and **"Place Where I'm Looking"** button.

---

## 4. Threading Model & Real-Time Data Flow

```mermaid
sequenceDiagram
    participant IMU as XREAL HID Thread (~1000 Hz)
    participant TIR as TrackIR5 Thread (~120 Hz)
    participant SCK as ScreenCaptureKit Queue (60-120 Hz)
    participant MTL as Metal Render Thread (90/120 Hz CVDisplayLink)
    participant UI as Main Thread (AppKit + CGEventTap)

    IMU->>IMU: Mahony AHRS update + button debounce
    IMU-->>MTL: Atomic write (quat, gyro, ts)

    TIR->>TIR: USB read -> IR blobs -> P3P (X, Y, Z)
    TIR-->>MTL: Atomic write (pos_m, valid_lock)

    SCK->>SCK: IOSurface -> CVMetalTexture + mipmap blit
    SCK-->>MTL: Atomic swap latest MTLTexture[i]

    MTL->>MTL: Wait XREAL CVDisplayLink vsync
    MTL->>MTL: Read latest atomic Pose + short gyro lead
    MTL->>MTL: Clear #000000 + Draw curved/flat screen meshes
    MTL->>MTL: Present CAMetalDrawable

    UI->>UI: CGEventTap clamps cursor + maps mismatched edges
    UI-->>MTL: Profile / Anchor / Zoom updates
```

**Key Real-Time Invariants:**
- **Zero locks on the Metal render hot path:** Pose and latest `MTLTexture` pointers are read lock-free so `ScreenCaptureKit` hiccups or USB stalls can never drop a head-tracking render frame.
- **Decoupled rates:** Virtual screen content can run at 60 Hz while head-tracking reprojection runs smoothly at 90/120 Hz.

---

## 5. Failure Modes, Safety & Lifecycle

| Failure / Event | System Behavior |
| --- | --- |
| **XREAL glasses unplugged** | `CGDisplayRegisterReconfigurationCallback` detects disconnect → immediately stops Metal renderer, destroys virtual displays, restores physical display as primary `(0,0)` and restores brightness. |
| **TrackIR 5 unplugged or occluded** | Hybrid 6DoF holds last valid `(X, Y, Z)` cleanly (`D-013`) while 1 kHz XREAL rotation continues uninterrupted; status badge shows `Position Held` / `3DoF Fallback`. |
| **Emergency Hotkey (`Cmd+Opt+Ctrl+Esc`)** | Immediately tears down virtual displays, disables `CGEventTap` guard, restores physical display, and shows the control window. |
| **Missing macOS Permissions** | App starts cleanly in setup mode, displays clear status for Screen Recording & Accessibility with one-click deep links to System Settings, and blocks enabling Virtual Desktop until granted. |
| **App Quit / `SIGINT` / `SIGTERM`** | Cleanly shuts down `SCStream`s, releases `CGVirtualDisplay` objects, disables `CGEventTap`, stops `libxreal_xbx`, and turns off TrackIR 5 IR LEDs (`tir5_stop_and_shutdown`). |

---

## 6. Proposed Directory Layout (`virtual_desktop/`)

```text
virtual_desktop/
├── prd.md
├── software_design_architecture.md
├── Makefile                          # Builds SpatialVirtualDesktop.app (arm64, zero Homebrew deps)
├── Info.plist                        # Bundle metadata + Screen Recording / Accessibility descriptions
├── src/
│   ├── app/
│   │   ├── main.swift
│   │   ├── MenuBarController.swift   # NSStatusItem + global hotkeys + emergency restore
│   │   └── ProfileEditorView.swift   # SwiftUI interactive profile & live screen placement UI
│   ├── bridge/
│   │   ├── Bridging-Header.h
│   │   ├── CGVirtualDisplayBridge.h  # Private CoreGraphics virtual display declarations
│   │   ├── CGVirtualDisplayBridge.mm # Obj-C++ wrapper for creating/configuring virtual displays
│   │   ├── TrackingBridge.h          # Clean C/Obj-C interface to TrackingEngine
│   │   └── TrackingBridge.mm         # Links libxreal_xbx.a + libtrackir5.a + P3P fusion
│   ├── display/
│   │   ├── VirtualDisplayManager.swift
│   │   └── CaptureManager.swift      # ScreenCaptureKit -> CVMetalTextureCache + mipmaps
│   ├── input/
│   │   └── MouseRouter.swift         # CGEventTap guard + mismatched-height seam + gaze warp
│   ├── profiles/
│   │   ├── WorkspaceProfile.swift    # Codable models + validation
│   │   └── ProfileStore.swift        # JSON CRUD in config/desktop_profiles/
│   └── render/
│       ├── SpatialRenderer.swift     # Non-activating Metal NSPanel + CVDisplayLink + raycasting
│       ├── ScreenManipulator.swift   # Arrange Mode: 3D grab/head-carry, drag, scroll depth/size/curve, edge snap & anchor
│       ├── ScreenMesh.swift          # Flat & cylindrical curved quad mesh builder
│       └── Shaders.metal             # Vertex/fragment shaders + anisotropic text sampling
└── tests/
    └── ...                           # Unit tests for anchor math, raycast, 2D layout sync, JSON schema
```
