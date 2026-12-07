# XBX Virtual Desktop for Mac

Native Apple Silicon (`arm64`) macOS **Swift + Metal** spatial AR virtual desktop (`SpatialVirtualDesktop.app`) for **XREAL `xbx a01+`** glasses.

Renders multiple floating flat, curved widescreen, and portrait macOS virtual displays (`CGVirtualDisplay` + `ScreenCaptureKit`) over pure black (`#000000`) for true optical see-through AR, powered by the native 1 kHz `IOKit` IMU driver ([`xbx-driver-macos`](https://github.com/jayrinaldime/xbx-driver-macos)).

## Features
- **Mixed Mode** (floating AR monitors above your physical MacBook) & **Virtual-Only Mode** (moves Menu Bar & Dock into AR and dims the physical screen)
- Smooth 1 kHz 3DoF head tracking with level-horizon recentering and glasses button shortcuts
- Multi-screen workspaces, 3D curved/portrait arrangements, per-workspace JSON profiles
- Emergency restore hotkey (`0` or `Cmd+Opt+Ctrl+Esc`) and automatic unplug recovery
- Zero third-party dependencies

## Requirements
- macOS 13.0+ on Apple Silicon (`arm64`)
- Xcode Command Line Tools (`clang`, `swiftc`, `make`)

## Install from Release (`.dmg`)
1. Download `SpatialVirtualDesktop-macos-arm64.dmg` from Releases, open it, and drag `SpatialVirtualDesktop.app` to `Applications`.
2. Clear macOS Gatekeeper quarantine (ad-hoc signed):
   ```bash
   xattr -cr /Applications/SpatialVirtualDesktop.app
   ```
3. See [USER_MANUAL.md](./USER_MANUAL.md) for setup, permissions, and controls.

## Build & Test from Source
```bash
git clone --recursive https://github.com/jayrinaldime/xbx-virtual-desktop-macos.git
cd xbx-virtual-desktop-macos
make build     # builds build/SpatialVirtualDesktop.app
make test      # runs C++ and Swift unit tests
make package   # builds dist/SpatialVirtualDesktop-macos-arm64.dmg & .zip
```

## License
[MIT](./LICENSE). XREAL is a trademark of XREAL, Inc. This project is an independent clean-room open-source implementation.
