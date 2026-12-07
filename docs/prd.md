# Product Requirements Document (PRD): Spatial Virtual Desktop for macOS

## 1. Overview
**Spatial Virtual Desktop** is a native Apple Silicon (`arm64`) macOS application that turns **XREAL `xbx a01+`** AR glasses (and optionally **NaturalPoint TrackIR 5**) into a low-latency, multi-monitor 3D workspace.

Instead of rendering an opaque VR room, it leverages the XREAL glasses' Micro-OLED birdbath optics with a **pure black (`#000000`) skybox-free background** so virtual monitors float cleanly in the real world as transparent AR fixtures—either **above/around your physical MacBook display (Mixed Mode)** or as a **standalone multi-monitor setup with no physical screen (Virtual-Only Mode)**.

---

## 2. Problem Statement
- Wearing 0DoF display-mirroring AR glasses (like XREAL `xbx a01+`) normally locks a single 1080p screen to your face, making multi-window workflows cramped and uncomfortable.
- Existing commercial AR desktop apps for macOS are often heavy, closed-source, lack support for `xbx a01+` native HID IMU + TrackIR 5 hybrid 6DoF, or struggle with seamless mixed physical + virtual mouse navigation.
- We already have proven, zero-dependency native C++17 drivers for **XREAL `xbx a01+`** (`libxreal_xbx`, ~1 kHz 3DoF IMU + hardware buttons) and **TrackIR 5** (`libtrackir5`, 120 Hz 6DoF optical tracking). We want to build a clean, fast, native macOS spatial desktop directly on top of them.

---

## 3. Target Platform & Hardware
- **OS & Architecture:** macOS on **Apple Silicon (`arm64`)** (macOS 13+ / `ScreenCaptureKit` + `Metal`).
- **Primary Display & 3DoF Tracker:** **XREAL `xbx a01+`** (1920×1080, 90–120 Hz DisplayPort Alt Mode + USB HID 1 kHz IMU & hardware buttons).
- **Optional 6DoF Position Tracker:** **NaturalPoint TrackIR 5** (passive reflective TrackClip, 120 Hz optical tracking via `libtrackir5`).
- **Host Constraints:** Zero new Homebrew/host package installs (`D-008`); build exclusively with Apple Xcode/Command Line Tools (`clang++`, `swiftc`, native Apple frameworks) and existing repo static libraries.

---

## 4. Core User Workflows

### Workflow A: Mixed Mode (Physical MacBook + Floating AR Virtual Displays)
Default daily coding & media workflow:
```text
  ┌───────────────────────────┐  ┌──────────┐
  │   Curved Widescreen       │  │ Portrait │
  │   (Virtual 1 — YouTube)   │  │ (Virt 2  │
  │                           │  │ AGY Chat)│
  └───────────────────────────┘  └──────────┘
         ┌─────────────────────┐
         │   MacBook Laptop    │
         │ (Physical — AGY IDE)│
         └─────────────────────┘
```
- **Floating Virtual 1 (Curved Widescreen):** Positioned above the laptop for YouTube / browser / docs.
- **Floating Virtual 2 (Portrait):** Positioned beside Virtual 1 for tall vertical content (e.g., Antigravity chat pop-out, terminal, logs).
- **Physical MacBook (Below):** Viewed directly through the clear lower field of view of the glasses (not re-rendered in 3D).
- **Seamless Mouse Flow:** Moving the mouse up from the MacBook enters the floating Curved Widescreen; moving right enters the Portrait display; the XREAL renderer screen itself is completely unreachable by the mouse.

### Workflow B: Virtual-Only Mode (No Physical Display)
Portable / focused / clamshell workflow:
- Works with **MacBook lid closed (clamshell)**, on a **headless Mac**, or with the **lid open** (using keyboard/trackpad while the built-in display is ignored or dimmed).
- One designated virtual display automatically becomes the macOS **Primary Display (`(0, 0)`)** so the Menu Bar, Dock, Spotlight, and new app windows appear directly inside the virtual workspace.
- Mouse navigation is restricted strictly to the active virtual monitors.

---

## 5. Functional Requirements

### FR-1: Virtual Display Management
- Create and destroy genuine hardware-accelerated macOS virtual displays (`CGVirtualDisplay`) dynamically at runtime.
- Support custom resolutions, 2× HiDPI scaling, and both **Landscape** and **Portrait** orientations.
- Normal macOS applications, Mission Control, Cmd+Tab, and window dragging must work natively on all virtual displays.
- **Full-Display Maximize & Fullscreen:** Maximizing or fullscreening any app (via macOS green button, `Option + Green Button` Fill/Zoom, or in-app fullscreen such as YouTube video fullscreen) on a virtual monitor must occupy **100% of that virtual monitor's space** without blacking out or disturbing other virtual monitors or the physical MacBook display.

### FR-2: Interactive Workspace Profiles (CRUD)
- Persist named workspace profiles as human-readable JSON files (`config/desktop_profiles/<name>.json` + `_active.json`).
- Allow the user to **create, switch, duplicate, edit, and delete** profiles interactively from a macOS menu bar app / control panel.
- Allow **live editing** inside any active profile without restarting:
  - Add or delete virtual screens on the fly.
  - Adjust each screen's resolution, HiDPI scale, orientation, physical width/size, curvature radius (flat to curved), distance, and 3D offset/angle.
  - Provide a **"Place Where I'm Looking"** helper to snap a screen to the user's current gaze direction.
- Support per-profile selection of **Mixed Mode** vs. **Virtual-Only Mode**.
- Minimize window scattering when switching profiles (create new virtual displays before tearing down old ones; optionally save/restore window placements).

### FR-3: Interactive 3D Monitor Manipulation, World Anchoring & Recentering
- **Direct 3D Grab, Move & Anchor (Arrange Mode):**
  - Enter **Arrange Mode** via global hotkey or menu bar toggle; the currently gazed/selected virtual monitor highlights with a subtle 3D border and overlay label.
  - **Head-Carry ("Grab & Look"):** Grab a monitor so it smoothly follows your head gaze, then release to **anchor** it at that exact 3D position in space.
  - **Live Depth, Size & Curve While Moving:** While a monitor is grabbed, scroll wheel / trackpad scroll (or XREAL `+`/`-`) pushes/pulls distance (`Z`), `Shift + Scroll` scales physical size, and `Opt + Scroll` adjusts curvature (flat ↔ curved).
  - **Mouse 3D Drag:** Fine-tune a monitor's 3D azimuth, elevation, and distance directly with mouse/trackpad drag without needing to turn your head.
  - **Smart Alignment Helpers:** Optional **Auto-Face User** (keeps the screen perpendicular to your eyes along the arc) and **3D Edge Snap** (cleanly snaps adjacent monitors edge-to-edge and automatically re-syncs macOS's 2D display layout on drop).
  - **Per-Screen Anchor Lock:** Optional lock flag per monitor to prevent accidental moves once positioned, with automatic save to the active profile JSON on drop.
- **User-Relative Workspace Anchor & Recentering:**
  - Store every virtual monitor's 3D pose `(x, y, z, yaw, pitch, roll)` relative to a single **Workspace Anchor** (the user's neutral seated position and forward heading).
  - Triggering **Recenter** (XREAL `Menu/X` click or global hotkey) updates the Workspace Anchor to the user's current head position and forward yaw while keeping the horizon strictly level (`pitch = 0`, `roll = 0`).
  - All anchored virtual displays move together as a rigid constellation, preserving their exact relative spacing and height above the physical laptop.

### FR-4: 3DoF & Hybrid 6DoF Tracking Modes
- **3DoF Mode (Portable — XREAL `xbx` only):**
  - Rotation (Yaw, Pitch, Roll) driven by `libxreal_xbx` at ~1 kHz.
  - Position fixed at `(0, 0, 0)`. Zero external camera required.
- **Hybrid 6DoF Mode (Desk — TrackIR 5 Position + XREAL `xbx` Rotation):**
  - **Rotation:** Driven by `libxreal_xbx` at **1 kHz** for ultra-low latency and uninterrupted rotation even when looking far left/right outside TrackIR 5's optical FOV.
  - **Position (X, Y, Z):** Driven by `libtrackir5` at **120 Hz** (smoothed/interpolated to display refresh) for natural physical lean-in and parallax.
  - **Optional Optical Yaw Anchor:** Gently correct slow IMU yaw drift when TrackIR 5 has a clean forward lock.
  - **Graceful Fallback:** If TrackIR 5 is unplugged or temporarily occluded (e.g., glancing down at the laptop), hold the last valid X/Y/Z cleanly (`D-013`) or fall back to 3DoF with zero visual jump.

### FR-5: Consistent Mouse Navigation (Physical & Virtual)
- **XREAL Display Exclusion:** Park the XREAL renderer display outside the active workspace and enforce a `CGEventTap` cursor guard so the mouse can **never** enter or get lost on the XREAL display (and also exclude the physical display when in Virtual-Only Mode).
- **Automatic 2D↔3D Arrangement Sync:** Whenever a profile loads or screens are rearranged, automatically call macOS CoreGraphics (`CGConfigureDisplayOrigin`) so macOS's 2D display layout matches the 3D spatial layout.
- **Smooth Mismatched-Height Edge Crossing:** Support proportional Y-coordinate mapping across shared edges between displays of different heights (e.g., Curved Widescreen ↔ Portrait) so the cursor never snags on corners.
- **Native Cursor Rendering:** Render macOS's real cursor directly in captured virtual display textures (`ScreenCaptureKit` `showsCursor = true`).
- **Optional Head-Gaze Cursor Warp:** Provide a hotkey to warp the cursor (`CGWarpMouseCursorPosition`) straight to the center of whichever virtual screen the user's head ray is pointing at.

### FR-6: Zero-Skybox AR Metal Renderer
- Render a borderless fullscreen Metal view on the XREAL display clearing to pure black (`#000000`) for physical OLED transparency.
- Render only the active virtual displays onto flat or cylindrically curved 3D meshes (do not render the physical MacBook screen).
- Never steal keyboard focus from user applications (`nonactivatingPanel`, `ignoresMouseEvents = true`, `canBecomeKey = false`).
- Use HiDPI backing textures with Metal mipmapping and anisotropic filtering (8×/16×) for crisp text legibility on 1080p ~46° FOV optics.

### FR-7: Hardware Controls & Safety
- **XREAL Glasses Buttons:**
  - `Menu/X` short click: Recenter Workspace Anchor.
  - `+` / `-` short click: Bring workspace closer / push farther (instant readability zoom).
  - `+` / `-` long press: Cycle active Workspace Profiles.
- **Emergency Restore & Unplug Safety:**
  - Global emergency hotkey (e.g., `Cmd+Opt+Ctrl+Esc`) immediately exits Virtual Desktop mode, destroys virtual displays, and restores the physical display as primary.
  - Automatically restores physical display and cleanly shuts down TrackIR IR LEDs if the XREAL glasses are unplugged or the app quits.

---

## 6. Non-Functional Requirements
- **Frame Rate & Motion-to-Photon Latency:** Lock Metal rendering to the XREAL display's native **90 Hz / 120 Hz** refresh rate, sampling the latest 1 kHz IMU pose immediately before draw submission (target < 15 ms head-rotation motion-to-photon latency).
- **Low Overhead:** Zero-copy `IOSurface` → `MTLTexture` capture via `ScreenCaptureKit` so CPU usage stays low while coding and playing 1080p/4K video.
- **Permissions Transparency:** Clearly prompt/check for **Screen Recording** and **Accessibility** permissions with actionable status indicators in the menu bar UI.
- **Clean Hardware Lifecycle:** Properly close `IOHIDManager` / `libusb` handles and turn off TrackIR 5 IR LEDs on exit, sleep, or crash recovery.

---

## 7. Non-Goals & Deferred Scope
- **Mac App Store Distribution:** `CGVirtualDisplay` is a private CoreGraphics API; this is a direct local/open-source macOS app.
- **Hands-Free Voice AI Loop (TTS + Whisper STT):** Captured separately in [../ideas/antigravity-voice-loop.md](../ideas/antigravity-voice-loop.md) for future implementation after the virtual desktop is solid.
- **Hardware-DRM Capture Bypass:** Standard YouTube (Chrome/Brave/Arc) works natively; macOS HDCP-protected streams (Safari Netflix/Apple TV+) are out of scope.
- **Windows / Linux / Intel `x86_64` Support:** Primary target is Apple Silicon (`arm64`) macOS.

---

## 8. Phased Delivery Roadmap
1. **Phase 1 — Core AR Prototype (Single Virtual Display + 3DoF):**
   - Create 1 `CGVirtualDisplay`, capture via `ScreenCaptureKit` → `MTLTexture`, render on a pure-black fullscreen non-activating Metal window on the XREAL display driven by `libxreal_xbx` (1 kHz 3DoF) with `Menu/X` recenter.
2. **Phase 2 — Multi-Screen, Mixed/Virtual-Only Modes & Mouse Guard:**
   - Support multiple flat/curved/portrait displays, automatic `CGConfigureDisplayOrigin` 2D↔3D sync, `CGEventTap` cursor guard + mismatched-height edge crossing, Virtual-Only primary display promotion, and unplug/hotkey safety restore.
3. **Phase 3 — Interactive Workspace Profiles & Live Placement UI:**
   - Menu bar app + interactive profile CRUD (`config/desktop_profiles/*.json`), live add/delete/resize/curve/place controls, *"Place Where I'm Looking"*, XREAL `+`/`-` zoom & profile cycling, and optional gaze-to-cursor warp.
4. **Phase 4 — Hybrid 6DoF (TrackIR 5 + XREAL) & Polish:**
   - Integrate `libtrackir5` + C++ P3P position solver (120 Hz X/Y/Z) fused with 1 kHz XREAL rotation, smooth hold-on-occlusion (`D-013`), optional optical yaw-drift anchoring, and performance/sharpness tuning.

---

## 9. Success Criteria
1. Floating Curved Widescreen + Portrait virtual displays render smoothly at **90–120 Hz** on a pure-black AR background above the physical MacBook with crisp, readable code and video.
2. Mouse movement across the physical MacBook, Curved Widescreen, and Portrait displays feels completely consistent and never gets trapped on the XREAL renderer screen.
3. Switching between **Mixed Mode** and **Virtual-Only Mode** (and between custom profiles) works reliably without stranding the user or losing keyboard focus.
4. Both **3DoF (XREAL-only)** and **Hybrid 6DoF (TrackIR 5 position + XREAL rotation)** recenter cleanly to the user's seated position with a level horizon.
