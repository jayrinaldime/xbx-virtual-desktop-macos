# Spatial Virtual Desktop — User Manual

**Spatial Virtual Desktop** turns your **XREAL `xbx a01+`** glasses on Apple Silicon macOS into a floating, multi-monitor AR workspace using native macOS virtual displays (`CGVirtualDisplay`), zero-copy `ScreenCaptureKit` capture, 90/120 Hz pure-black (`#000000`) Metal AR rendering, and 1 kHz 3DoF head tracking.

---

## 1. Prerequisites & One-Time macOS Setup

Before starting your first session:

1. **Connect XREAL in Extended Display Mode:**
   - Plug in your XREAL glasses via USB-C DisplayPort Alt Mode.
   - Open **System Settings → Displays** and make sure the XREAL display is set to **Extend Display** (not Mirror).
2. **Enable "Displays have separate Spaces" (macOS default):**
   - **System Settings → Desktop & Dock → Mission Control → Displays have separate Spaces = ON**.
   - Keeping this ON ensures maximizing or fullscreening an app on one virtual monitor never blanks your other screens.
3. **Grant macOS Permissions:**
   - **Screen Recording (Required):** Captures your virtual monitors into the AR view.
   - **Accessibility (Recommended):** Enables `MouseRouter` so your cursor never gets trapped on the XREAL display and glides smoothly across mismatched screen heights (e.g., Widescreen ↔ Portrait).
   - If either permission is missing, the Menu Bar dropdown shows a warning item that opens the exact System Settings pane.

---

## 2. Building & Launching

### Build from Source
```bash
cd virtual_desktop
make build
```
This builds and ad-hoc signs `virtual_desktop/build/SpatialVirtualDesktop.app`.

### Launch the Menu Bar App
```bash
cd virtual_desktop
./build/SpatialVirtualDesktop.app/Contents/MacOS/SpatialVirtualDesktop --menubar
```
An **eyeglasses icon** appears in the macOS top menu bar.

### Optional CLI Modes
| Flag | Description |
| :--- | :--- |
| `--menubar` *(default)* | Launches the macOS Menu Bar app & Workspace Editor. |
| `--multi` | Direct CLI session with the Mixed Curved Widescreen + Portrait layout. |
| `--virtual-only` | Direct CLI session in Virtual-Only Mode (dims built-in MacBook display). |
| `--prototype` | Direct CLI session with a single 1080p flat virtual display. |
| `--ar-brightness <0.1..1.0>` | Sets initial AR screen brightness in CLI session modes. |
| `--physical-brightness <0.0..1.0>` | Temporarily adjusts MacBook screen brightness (auto-restores on exit). |
| `--probe-hardware` | Prints detected displays, permissions, and runs a 2 s live XREAL 1 kHz IMU check. |
| `--smoke` | Quick non-GUI startup check. |

---

## 3. Menu Bar Controls

Click the **eyeglasses icon** in the top menu bar:

- **Start / Stop Virtual Desktop:** Creates your virtual monitors, starts 1 kHz tracking and AR rendering, or cleanly tears everything down and restores your physical display.
- **Recenter Workspace (`Cmd+Opt+R`):** Snaps the entire virtual monitor constellation directly in front of your current heading while keeping the horizon strictly level (`pitch = 0, roll = 0`).
- **Enter / Exit Arrange Mode (`Cmd+Opt+G`):** Enables direct 3D Grab, Move & Anchor (see Section 5).
- **Warp Cursor to Gaze (`Cmd+Opt+W`):** Instantly warps your mouse pointer to the exact spot you are looking at on any virtual monitor.
- **Workspace Profile:** Instantly switch between saved profiles without restarting.
- **Display Mode:**
  - **Mixed (Physical + Virtual):** Keeps your physical MacBook display active at `(0, 0)` with virtual monitors floating above/beside it.
  - **Virtual-Only:** Promotes your primary virtual display to `(0, 0)` (moving macOS Menu Bar & Dock into AR) and dims/excludes the physical MacBook screen.
- **Tracking Mode:** Switch between **3DoF (XREAL IMU)** and **Hybrid 6DoF** (TrackIR 5 + XREAL, Epic 4).
- **Open Workspace Editor... (`Cmd+,`):** Opens the live SwiftUI Profile & Monitor Editor.
- **Emergency Restore:** Immediately tears down all virtual displays, releases mouse interception, and restores your physical MacBook display & brightness.
- **Quit Spatial Virtual Desktop (`Cmd+Q`):** Safely runs Emergency Restore and exits.

---

## 4. Workspace Profiles & Live Editor (`Cmd+,`)

Profiles are stored as human-editable JSON files in `virtual_desktop/config/desktop_profiles/<name>.json`, with `_active.json` remembering your active profile across restarts.

### Built-In Default Presets
1. **`coding_and_media_mixed`** *(Mixed Mode):* 21:9 Curved Widescreen (`2560×1080` HiDPI) floating above your MacBook + 9:16 Portrait (`900×1600` HiDPI) to the right.
2. **`deep_focus_virtual_only`** *(Virtual-Only):* Single panoramic 21:9 Curved Ultrawide (`2560×1080` HiDPI) centered at eye level.
3. **`triple_cockpit_virtual_only`** *(Virtual-Only):* Center 16:9 curved primary + angled Left 16:9 wing + Right 9:16 Portrait.

### Using the Workspace Editor
- **Left Sidebar:** Switch profiles, create **New**, **Duplicate**, **Rename**, or **Delete** profiles, and inspect live permission & XREAL IMU Hz badges.
- **Add Monitor Toolbar:** Click **1080p 16:9**, **1440p 16:9**, **21:9 Curved Ultrawide**, or **9:16 Portrait** to add a real macOS virtual display live without restarting.
- **Per-Monitor Controls:**
  - Sliders for **Distance (m)**, **Height Y (m)**, **Yaw (°)**, **Pitch (°)**, **Width (m)**, and **Curve R (m, 0 = Flat)** update the 3D AR view and macOS 2D display layout immediately.
  - **Auto-Face User:** Automatically tilts/angles the screen to face you as you reposition it.
  - **Anchor Locked:** Prevents accidental grabbing in Arrange Mode.
  - **Place Where I'm Looking:** Moves that monitor directly in front of your current head gaze.

---

## 5. Direct 3D Arrange Mode (`Cmd+Opt+G`)

Arrange Mode lets you grab and place virtual monitors naturally in 3D space:

1. Press **`Cmd+Opt+G`** (or click **Enter Arrange Mode** in the Menu Bar).
2. **Look at a monitor and hold Left-Click** to grab it (locked monitors ignore grabs).
3. **Move your head (Head-Carry)** to carry the monitor in 3D space, or **drag the mouse** for fine horizontal/vertical positioning.
4. While holding the monitor, use the scroll wheel:
   - **Scroll:** Push farther / pull closer (distance `0.6–4.5 m`).
   - **`Shift` + Scroll:** Resize physical width (`0.4–3.2 m`).
   - **`Option` + Scroll:** Adjust cylindrical curvature (`0.8–5.0 m`, or scroll past `5.0 m` to flatten).
5. **Release Left-Click** to drop & anchor:
   - Nearby monitor edges automatically **snap flush** (within `6 cm`).
   - The new 3D pose is saved to your profile JSON and macOS's 2D display arrangement is re-synced so your mouse crosses edges naturally.
6. Press **`Cmd+Opt+G`** again to exit Arrange Mode and return normal mouse control to your apps.

---

## 6. Quick Reference: Hotkeys & XREAL Buttons

| Input | Action |
| :--- | :--- |
| **`0`** or **`Cmd+Opt+Ctrl+Esc`** | **Emergency Restore** (works from any app/screen, no Accessibility needed) |
| **`Cmd+Opt+R`** or **XREAL Menu/X click** | Recenter Workspace Anchor (level horizon) |
| **`Cmd+Opt+G`** | Toggle 3D Arrange Mode |
| **`Cmd+Opt+W`** | Head-Gaze Cursor Warp (jump cursor to gazed point) |
| **XREAL `+` / `-` short click** | Zoom workspace closer / farther *(or pull/push grabbed screen in Arrange Mode)* |
| **XREAL `+` / `-` long press** | Cycle to next / previous Workspace Profile |

---

## 7. Safety & Troubleshooting

- **Unplugging XREAL Glasses:** Disconnecting the USB-C cable automatically stops rendering, removes all virtual displays, and restores your physical MacBook display as primary `(0, 0)` with its original brightness.
- **Cursor Stuck or Screen Dimmed?** Press **`0`** or **`Cmd+Opt+Ctrl+Esc`** from any screen to immediately restore your MacBook display.
- **Recalibrating Gyro Bias (if you ever notice slow yaw drift):**
  1. Quit Spatial Virtual Desktop.
  2. Delete the cached bias file:
     ```bash
     rm -f ~/Library/Application\ Support/SpatialVirtualDesktop/xreal_gyro_bias.txt
     ```
  3. Place the XREAL glasses completely still on your desk for ~2 seconds while starting Virtual Desktop so a fresh stationary bias locks and saves.
