# Spatial Virtual Desktop Decisions Log (`virtual_desktop/decisions.md`)

A chronological record of all architectural, technical, and UX decisions for the **`virtual_desktop/`** subproject and **why** each choice was made.

---

## Summary Table

| ID | Date | Decision | Status |
| --- | --- | --- | --- |
| [VD-001](#vd-001-zero-skybox-pure-black-000000-ar-transparency-for-xreal-oled) | 2026-11-28 | Zero-skybox pure black (`#000000`) AR rendering so virtual monitors float over the real world | Active |
| [VD-002](#vd-002-native-swift--obj-c--metal-stack-reusing-libxreal_xbxa--libtrackir5a) | 2026-11-28 | Native Apple Silicon stack (`Swift` + `Obj-C++` + `Metal` + `ScreenCaptureKit` + `CGVirtualDisplay`), zero host installs | Active |
| [VD-003](#vd-003-5-layer-downward-module-architecture--lock-free-90120-hz-render-path) | 2026-11-28 | 5-layer strict downward module architecture with lock-free 90/120 Hz Metal render hot path | Active |
| [VD-004](#vd-004-support-both-mixed-mode-and-virtual-only-mode-with-mandatory-safety-restore) | 2026-11-28 | Support per-profile Mixed Mode (physical + virtual) and Virtual-Only Mode (no physical screen) with auto-restore | Active |
| [VD-005](#vd-005-dual-3dof--hybrid-6dof-tracking-with-level-horizon-workspace-anchor) | 2026-11-28 | Selectable 3DoF (XREAL-only) and Hybrid 6DoF (TrackIR 5 position + XREAL 1 kHz rotation) with level-horizon anchoring | Active |
| [VD-006](#vd-006-interactive-json-profiles-direct-3d-grabanchor--cgeventtap-mouse-router) | 2026-11-28 | Interactive JSON workspace profiles, direct 3D Grab/Move/Anchor (Arrange Mode), and `CGEventTap` mouse guard | Active |
| [VD-007](#vd-007-auto-formatting--linting-with-bundled-xcrun-swift-format--strict-clang-warnings) | 2026-11-28 | Auto-formatting & linting with Xcode-bundled `xcrun swift-format` (`.swift-format`) + strict `clang++` warnings (`.clang-format`) | Active |
| [VD-008](#vd-008-runtime-metal-shader-compilation-fallback-when-xcrun-metal-cli-is-absent) | 2026-11-28 | Bundle `Shaders.metal` and compile via `MTLDevice.makeLibrary(source:)` when optional Xcode `MetalToolchain` CLI is not installed | Active |
| [VD-009](#vd-009-dual-display-brightness-control-ar-shader-gain--physical-display-dimming) | 2026-11-28 | Dual display brightness control: Metal shader brightness multiplier (`0.1..1.0`) for AR virtual screens + `DisplayServices` dimming/restore for built-in MacBook display | Active |
| [VD-010](#vd-010-non-activating-nswindow-in-applicationdidfinishlaunching--carbon-emergency-exit-hotkey) | 2026-11-28 | Create AR overlay as non-activating `.stationary` `NSWindow` inside `applicationDidFinishLaunching` with built-in-display overlap guard and Carbon global emergency exit (`0` / `Cmd+Opt+Ctrl+Esc`) | Active |
| [VD-011](#vd-011-jitter-based-gyro-bias-lock--persistent-bias-cache-for-zero-drift-3dof) | 2026-11-28 | Upgrade `Ahrs3DoF` to EMA-jitter stationarity detection (handles offsets > `2.5 deg/s`) and persist locked gyro bias across launches in `TrackingBridge` | Active |

---

## Decision Details

### VD-001: Zero-skybox pure black (`#000000`) AR transparency for XREAL OLED
- **Date:** 2026-11-28
- **Context:** The user wants virtual monitors (e.g., Curved Widescreen + Portrait) to float as real-world AR fixtures above their physical MacBook without an opaque VR background.
- **Decision:** Clear the Metal framebuffer to pure black (`#000000`) on the XREAL Micro-OLED display and render only virtual monitor meshes (leaving the physical MacBook unrendered and visible directly through the glasses).
- **Why:** On Micro-OLED birdbath optics, `#000000` is physically transparent, giving true AR see-through, zero double-vision on the laptop, and lower GPU work.

### VD-002: Native Swift + Obj-C++ + Metal stack reusing `libxreal_xbx.a` & `libtrackir5.a`
- **Date:** 2026-11-28
- **Context:** Need 90–120 Hz zero-copy screen capture, real macOS virtual displays, private `CGVirtualDisplay` interop, and direct access to our existing C++17 drivers without installing host Homebrew packages (`D-008`).
- **Decision:** Build `SpatialVirtualDesktop.app` in **Swift** (`AppKit`, `SwiftUI`, `Metal`, `ScreenCaptureKit`) with thin **Objective-C / Objective-C++** bridges for `CGVirtualDisplay` and our static C++17 libraries (`../xreal_driver/build/libxreal_xbx.a`, `../driver/build/libtrackir5.a`).
- **Why:** Native zero-copy `IOSurface` → `MTLTexture` performance, clean Swift UI/async APIs, safe Obj-C isolation of private CoreGraphics selectors, and zero external dependencies.

### VD-003: 5-layer downward module architecture & lock-free 90/120 Hz render path
- **Date:** 2026-11-28
- **Context:** Mixing USB/HID I/O, ScreenCaptureKit queues, `CGEventTap`, and a 90/120 Hz Metal render loop risks deadlocks, dropped frames, or focus bugs.
- **Decision:** Enforce the 5-layer downward dependency architecture documented in [`module_design.md`](./module_design.md) with single ownership per OS resource, a non-activating fullscreen Metal `NSPanel`, and lock-free atomic reads for head pose and `MTLTexture` pointers on the render thread.
- **Why:** Keeps head-tracking motion-to-photon latency minimal and prevents `ScreenCaptureKit` or USB stalls from causing visual judder.

### VD-004: Support both Mixed Mode and Virtual-Only Mode with mandatory safety restore
- **Date:** 2026-11-28
- **Context:** Users want to work both with floating virtual screens above their physical MacBook (Mixed Mode) and with zero physical displays (clamshell, headless, or dimmed laptop in Virtual-Only Mode).
- **Decision:** Make display mode (`mixed` vs. `virtual_only`) configurable per profile. Virtual-Only Mode promotes a chosen virtual display to macOS primary `(0, 0)` (moving Menu Bar & Dock into the virtual space) and guards against stranding via `Cmd+Opt+Ctrl+Esc` emergency restore and automatic restore on XREAL unplug.
- **Why:** Delivers full portability and focus while ensuring the user can never be locked out of their Mac display.

### VD-005: Dual 3DoF & Hybrid 6DoF tracking with level-horizon Workspace Anchor
- **Date:** 2026-11-28
- **Context:** Portable use requires zero-camera 3DoF, while desk use benefits from 6DoF physical lean-in without losing rotation tracking when looking far left/right at side monitors.
- **Decision:** Support selectable **3DoF** (XREAL `xbx` 1 kHz IMU) and **Hybrid 6DoF** (TrackIR 5 120 Hz position + XREAL `xbx` 1 kHz rotation, holding position cleanly on brief optical occlusion). Parent all virtual screens to a single **Workspace Anchor** that recenters to current head XYZ and yaw-only (`pitch = 0, roll = 0`).
- **Why:** Combines ultra-low-latency, wide-FOV rotation with natural desk lean-in while keeping screens strictly level and preserving relative spacing on recenter.

### VD-006: Interactive JSON profiles, direct 3D Grab/Anchor & `CGEventTap` mouse router
- **Date:** 2026-11-28
- **Context:** Different workflows require different monitor setups, sliders alone are slow for 3D placement, and macOS's mouse cursor can get trapped on the XREAL renderer screen or snagged on mismatched portrait/widescreen edges.
- **Decision:** Persist workspace profiles in `config/desktop_profiles/<name>.json`, provide live **Arrange Mode** (`ScreenManipulator`: 3D head-carry grab, mouse drag, scroll depth/size/curve, edge snap & anchor with auto 2D sync), and run `MouseRouter` (`CGEventTap`) to exclude the XREAL display, smooth mismatched-height seams, and support head-gaze cursor warp.
- **Why:** Makes arranging monitors feel natural in AR and keeps mouse navigation consistent across mixed physical and virtual displays.

### VD-007: Auto-formatting & linting with bundled `xcrun swift-format` + strict `clang++` warnings
- **Date:** 2026-11-28
- **Context:** Needed consistent Swift/C++/Obj-C++ formatting and automated lint guardrails (e.g., banning `!` force-unwraps) without violating `D-008` (no new Homebrew installs).
- **Decision:** Use Xcode's already-bundled `xcrun swift-format` (Swift 6.4) configured via [`virtual_desktop/.swift-format`](./.swift-format) for both `make format` and `make lint`, plus [`virtual_desktop/.clang-format`](./.clang-format) and `-Wall -Wextra -Wshadow` compiler flags for C++17/Obj-C++.
- **Why:** Zero host dependency footprint, catches force-unwraps and style drift automatically, and integrates cleanly into `Makefile` targets.

### VD-008: Runtime Metal shader compilation fallback when `xcrun metal` CLI is absent
- **Date:** 2026-11-28
- **Context:** On macOS 27 / Xcode without the optional `MetalToolchain` component downloaded, `xcrun metal` CLI fails, whereas `Metal.framework`'s runtime compiler (`MTLDevice.makeLibrary(source:options:)`) is always present on macOS.
- **Decision:** `Makefile` builds `default.metallib` if `xcrun metal` is installed, and always copies `src/render/Shaders.metal` into `Contents/Resources/Shaders.metal`. `SpatialRenderer` loads `default.metallib` first and falls back seamlessly to `makeLibrary(source:options:)` from the bundled `.metal` source.
- **Why:** Keeps builds self-contained with zero extra downloads (`D-008`) while preserving full AOT `.metallib` support when the toolchain is present.

### VD-009: Dual display brightness control (AR shader gain + physical display dimming)
- **Date:** 2026-11-28
- **Context:** Users wearing XREAL glasses need to adjust floating AR screen brightness independently of (or alongside) dimming the physical MacBook screen.
- **Decision:** Add lock-free `SpatialRenderer.setBrightness(_:)` (`0.1..1.0` RGB multiplier in `Shaders.metal`, preserving `#000000` AR transparency) plus CLI/runtime physical display brightness control (`--ar-brightness`, `--physical-brightness` with automatic restore on exit, and `--set-physical-brightness`) backed by `SVDCGVirtualDisplayBridge`.
- **Why:** Gives instant, zero-latency 90/120 Hz AR dimming while safely dimming and restoring the physical MacBook display without ever stranding the user.

### VD-010: Non-activating `NSWindow` in `applicationDidFinishLaunching` + Carbon emergency exit hotkey
- **Date:** 2026-11-28
- **Context:** Creating an `NSPanel` before `NSApplication.run()` / `finishLaunching()` caused macOS WindowServer to place the AR overlay onto the built-in MacBook display using stale `NSScreen` frames (`x=1440` instead of `x=3360` after `CGVirtualDisplay` insertion).
- **Decision:** Use a non-activating borderless `NSWindow` (`canBecomeKey = false`, `ignoresMouseEvents = true`, `level = .floating`, `collectionBehavior = [.stationary, .ignoresCycle, .fullScreenAuxiliary]`) created inside `applicationDidFinishLaunching` after virtual display registration, guard against built-in display overlap, and register Carbon `RegisterEventHotKey` (`0` and `Cmd+Opt+Ctrl+Esc`) before opening any window.
- **Why:** Guarantees the AR Metal window lands strictly on the XREAL display and ensures the user can always exit immediately from any screen without Accessibility permissions.

### VD-011: Jitter-based gyro-bias lock & persistent bias cache for zero-drift 3DoF
- **Date:** 2026-11-28
- **Context:** During live Epic 2 multi-screen AR testing on XREAL `xbx a01+`, `bias_locked` stayed `0` and the virtual workspace drifted steadily to the right because `Ahrs3DoF` checked raw `|g - 0| < 2.5 deg/s` for 1.5 continuous seconds (which fails whenever factory/thermal gyro bias exceeds `2.5 deg/s` or when the user launches while already wearing the glasses).
- **Decision:** Upgraded `xreal_xbx::Ahrs3DoF` to detect stationarity via deviation from a 2 Hz gyro EMA (`|g - g_ema| < 2.2 deg/s`, plausible bias cap `±15 deg/s`) with leaky stillness decay and faster initial lock (`0.75 s`), added `set_initial_bias(...)`, and persisted the locked gyro bias in `TrackingBridge.mm` (`~/Library/Application Support/SpatialVirtualDesktop/xreal_gyro_bias.txt`).
- **Why:** Eliminates constant yaw drift both on first launch (even with large factory/thermal offsets) and immediately from frame 1 on subsequent launches while already wearing the glasses.
