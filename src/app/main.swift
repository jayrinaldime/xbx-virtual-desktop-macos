import AppKit
import CoreGraphics
import Foundation
import Metal

private func activeDisplayIDs() -> [CGDirectDisplayID] {
    var count: UInt32 = 0
    CGGetActiveDisplayList(0, nil, &count)
    guard count > 0 else { return [] }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    CGGetActiveDisplayList(count, &ids, &count)
    return Array(ids.prefix(Int(count)))
}

private func screenName(for displayID: CGDirectDisplayID) -> String {
    for screen in NSScreen.screens {
        if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
            as? NSNumber,
            CGDirectDisplayID(num.uint32Value) == displayID
        {
            return screen.localizedName
        }
    }
    return "Unknown"
}

private func detectXrealDisplayID() -> CGDirectDisplayID? {
    let ids = activeDisplayIDs()
    for id in ids {
        let name = screenName(for: id).lowercased()
        if name.contains("xbx") || name.contains("xreal") || name.contains("nreal") {
            return id
        }
    }
    for id in ids {
        if CGDisplayVendorNumber(id) == 0x3318 {
            return id
        }
    }
    return nil
}

private func runHardwareProbe() {
    print("=== Display Topology ===")
    for id in activeDisplayIDs() {
        let name = screenName(for: id)
        let vendor = String(format: "0x%04X", CGDisplayVendorNumber(id))
        let model = String(format: "0x%04X", CGDisplayModelNumber(id))
        let bounds = CGDisplayBounds(id)
        let mode = CGDisplayCopyDisplayMode(id)
        let hz = mode?.refreshRate ?? 0.0
        let mirrored = CGDisplayIsInMirrorSet(id) != 0
        let builtin = CGDisplayIsBuiltin(id) != 0
        print(
            "  id=\(id) name=\"\(name)\" vendor=\(vendor) model=\(model) "
                + "bounds=\(Int(bounds.origin.x)),\(Int(bounds.origin.y)) "
                + "\(Int(bounds.width))x\(Int(bounds.height)) @ \(String(format: "%.1f", hz))Hz "
                + "builtin=\(builtin) mirrored=\(mirrored)"
        )
    }
    let detected = detectXrealDisplayID()
    print("Detected XREAL displayID: \(detected.map(String.init) ?? "nil")")
    print("Screen Recording permission: \(CaptureManager.hasScreenRecordingPermission())")
    print(
        "Separate Spaces enabled: \(SVDCGVirtualDisplayBridge.isDisplaysHaveSeparateSpacesEnabled())"
    )

    print("\n=== Live TrackingBridge 1 kHz 3DoF Probe (2.0s) ===")
    guard let tracker = svd_tracker_create() else {
        fputs("FAIL: svd_tracker_create failed\n", stderr)
        exit(1)
    }
    defer { svd_tracker_destroy(tracker) }

    let rc = svd_tracker_start(tracker, SVD_TRACK_3DOF_XREAL, nil)
    guard rc == 0 else {
        fputs("FAIL: svd_tracker_start returned \(rc)\n", stderr)
        exit(1)
    }

    Thread.sleep(forTimeInterval: 1.0)
    var poseBefore = svd_pose_snapshot_t()
    svd_tracker_get_pose(tracker, &poseBefore)
    print(
        String(
            format: "  t=1.0s connected=%u rate=%.1f Hz q=(%.4f, %.4f, %.4f, %.4f) bias_locked=%u",
            poseBefore.xreal_connected,
            poseBefore.xreal_hz,
            poseBefore.qw,
            poseBefore.qx,
            poseBefore.qy,
            poseBefore.qz,
            poseBefore.bias_locked
        )
    )

    svd_tracker_recenter_anchor(tracker)
    Thread.sleep(forTimeInterval: 1.0)
    var poseAfter = svd_pose_snapshot_t()
    svd_tracker_get_pose(tracker, &poseAfter)
    print(
        String(
            format:
                "  t=2.0s (post-recenter) rate=%.1f Hz anchor_q=(%.4f, %.4f, %.4f, %.4f)",
            poseAfter.xreal_hz,
            poseAfter.anchor_qw,
            poseAfter.anchor_qx,
            poseAfter.anchor_qy,
            poseAfter.anchor_qz
        )
    )

    svd_tracker_stop(tracker)
    var poseStopped = svd_pose_snapshot_t()
    svd_tracker_get_pose(tracker, &poseStopped)

    guard poseAfter.xreal_connected == 1, poseAfter.xreal_hz > 500.0 else {
        fputs("FAIL: XREAL IMU rate too low (\(poseAfter.xreal_hz) Hz)\n", stderr)
        exit(1)
    }
    guard abs(poseAfter.anchor_qx) < 1e-5 && abs(poseAfter.anchor_qz) < 1e-5 else {
        fputs("FAIL: Recenter anchor not level-horizon\n", stderr)
        exit(1)
    }
    guard poseStopped.xreal_connected == 0 else {
        fputs("FAIL: Tracker did not disconnect cleanly on stop\n", stderr)
        exit(1)
    }
    print("[PASS] Live XREAL 1 kHz 3DoF, level-horizon recenter & clean HID shutdown verified!")
}

private func runVirtualDisplaySmoke() {
    let separateSpaces = SVDCGVirtualDisplayBridge.isDisplaysHaveSeparateSpacesEnabled()
    let before = activeDisplayIDs()
    print("Separate Spaces enabled: \(separateSpaces)")
    print("Active displays before: \(before)")

    do {
        let handle = try SVDCGVirtualDisplayBridge.createDisplay(
            withName: "SVD Smoke 1080p",
            serialID: 1001,
            logicalWidth: 1920,
            logicalHeight: 1080,
            hiDPI: true,
            refreshHz: 60.0
        )
        Thread.sleep(forTimeInterval: 0.4)
        let during = activeDisplayIDs()
        let mode = CGDisplayCopyDisplayMode(handle.displayID)
        let w = mode?.width ?? 0
        let h = mode?.height ?? 0
        let pw = mode?.pixelWidth ?? 0
        let ph = mode?.pixelHeight ?? 0
        print(
            "Created virtual display id=\(handle.displayID) logical=\(w)x\(h) backing=\(pw)x\(ph)"
        )
        print("Active displays during: \(during)")
        let present = during.contains(handle.displayID)

        handle.invalidate()
        Thread.sleep(forTimeInterval: 0.4)
        let after = activeDisplayIDs()
        print("Active displays after invalidate: \(after)")
        let removed = !after.contains(handle.displayID)

        if !present || !removed {
            fputs("FAIL: present=\(present), removed=\(removed)\n", stderr)
            exit(1)
        }
        print("[PASS] Live CGVirtualDisplay create/verify/invalidate smoke test")
    } catch {
        fputs("FAIL: createDisplay threw \(error)\n", stderr)
        exit(1)
    }
}

private func floatArgument(_ flag: String) -> Float? {
    let args = CommandLine.arguments
    guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else {
        return nil
    }
    return Float(args[idx + 1])
}

private func detectBuiltInDisplayID() -> CGDirectDisplayID? {
    for id in activeDisplayIDs() {
        if CGDisplayIsBuiltin(id) != 0 {
            return id
        }
    }
    return nil
}

private func runSession(profile: WorkspaceProfile) {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)

    guard
        let device = MTLCreateSystemDefaultDevice(),
        let queue = device.makeCommandQueue(),
        let tracker = svd_tracker_create()
    else {
        fputs("FAIL: Could not initialize Metal or TrackingBridge\n", stderr)
        exit(1)
    }

    let displayManager = VirtualDisplayManager()
    displayManager.dimPhysicalDisplayInVirtualOnly = !CommandLine.arguments.contains(
        "--no-dim-physical")
    let mouseRouter = MouseRouter()

    guard let xrealID = displayManager.detectXrealDisplayID() else {
        print("No XREAL display detected. Plug in XREAL xbx a01+ to run live AR.")
        svd_tracker_destroy(tracker)
        return
    }

    if CGDisplayIsInMirrorSet(xrealID) != 0 {
        fputs(
            "ERROR: XREAL display (\(screenName(for: xrealID))) is currently in Mirror mode.\n"
                + "Switch XREAL to 'Extended Display' in System Settings -> Displays before running\n"
                + "so the fullscreen AR Metal panel does not mirror onto your MacBook screen.\n",
            stderr
        )
        svd_tracker_destroy(tracker)
        exit(1)
    }

    if !SVDCGVirtualDisplayBridge.isDisplaysHaveSeparateSpacesEnabled() {
        fputs(
            "WARN: macOS 'Displays have separate Spaces' is DISABLED.\n"
                + "Fullscreening an app on one virtual monitor will blank sibling screens.\n"
                + "Enable it in System Settings -> Desktop & Dock -> Displays have separate Spaces.\n",
            stderr
        )
    }

    if !CaptureManager.hasScreenRecordingPermission() {
        print("Screen Recording permission not granted yet.")
        print("Requesting permission and opening System Settings -> Screen Recording...")
        CaptureManager.requestScreenRecordingPermission()
        if let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        ) {
            NSWorkspace.shared.open(url)
        }
        print("Enable Screen Recording, then re-run.")
        svd_tracker_destroy(tracker)
        return
    }

    let trackerStatus = svd_tracker_start(tracker, SVD_TRACK_3DOF_XREAL, nil)
    if trackerStatus != 0 {
        fputs(
            "WARN: svd_tracker_start returned \(trackerStatus) (continuing with identity pose)\n",
            stderr
        )
    }

    let captureManager = CaptureManager(metalDevice: device, commandQueue: queue)
    let renderer = SpatialRenderer(
        metalDevice: device,
        commandQueue: queue,
        tracker: tracker,
        captureManager: captureManager
    )

    let arBrightness: Float = SpatialRenderer.clampBrightness(
        floatArgument("--ar-brightness") ?? 1.0)
    renderer.setBrightness(arBrightness)

    let builtInID = detectBuiltInDisplayID()
    var savedManualPhysicalBrightness: Float?
    if let targetPhysical = floatArgument("--physical-brightness"), let builtInID {
        let current = SVDCGVirtualDisplayBridge.getDisplayBrightness(builtInID)
        if current >= 0.0 {
            savedManualPhysicalBrightness = current
        }
        let ok = SVDCGVirtualDisplayBridge.setDisplayBrightness(
            builtInID, brightness: targetPhysical)
        print(
            String(
                format: "Physical display %u brightness -> %.2f (saved=%.2f, ok=%@)",
                builtInID,
                targetPhysical,
                current,
                ok ? "true" : "false"
            )
        )
    }

    // Allow XREAL + / - clicks to adjust AR brightness live.
    final class SessionButtonContext {
        let renderer: SpatialRenderer
        var brightness: Float
        init(renderer: SpatialRenderer, brightness: Float) {
            self.renderer = renderer
            self.brightness = brightness
        }
    }
    let btnCtx = SessionButtonContext(renderer: renderer, brightness: arBrightness)
    let btnCtxPtr = Unmanaged.passRetained(btnCtx).toOpaque()
    svd_tracker_set_button_callback(
        tracker,
        { event, rawCtx in
            guard let rawCtx else { return }
            let ctx = Unmanaged<SessionButtonContext>.fromOpaque(rawCtx).takeUnretainedValue()
            if event == SVD_BTN_PLUS_CLICK {
                ctx.brightness = SpatialRenderer.clampBrightness(ctx.brightness + 0.1)
                ctx.renderer.setBrightness(ctx.brightness)
                print(String(format: "AR brightness: %.0f%%", ctx.brightness * 100.0))
            } else if event == SVD_BTN_MINUS_CLICK {
                ctx.brightness = SpatialRenderer.clampBrightness(ctx.brightness - 0.1)
                ctx.renderer.setBrightness(ctx.brightness)
                print(String(format: "AR brightness: %.0f%%", ctx.brightness * 100.0))
            }
        },
        btnCtxPtr
    )

    let shutdownLock = NSLock()
    var cleanedUp = false
    var emergencyMonitor: EmergencyHotKeyMonitor?
    let emergencyRestoreAndExit: (String) -> Void = { reason in
        let shouldRun: Bool = shutdownLock.withLock {
            guard !cleanedUp else { return false }
            cleanedUp = true
            return true
        }
        guard shouldRun else { return }

        print("Emergency restore / exit (\(reason))...")
        mouseRouter.stop()
        emergencyMonitor?.stop()
        svd_tracker_set_button_callback(tracker, nil, nil)
        Unmanaged<SessionButtonContext>.fromOpaque(btnCtxPtr).release()
        renderer.stop()
        displayManager.teardownAndRestorePhysical()
        if let saved = savedManualPhysicalBrightness, let builtInID {
            _ = SVDCGVirtualDisplayBridge.setDisplayBrightness(builtInID, brightness: saved)
        }
        svd_tracker_destroy(tracker)
        exit(0)
    }

    displayManager.onXrealDisconnected = {
        emergencyRestoreAndExit("XREAL display unplugged")
    }

    // Register global "0" (top-row & numpad) and Cmd+Opt+Ctrl+Esc emergency exit BEFORE opening any window.
    let hotKeyMonitor = EmergencyHotKeyMonitor {
        emergencyRestoreAndExit("emergency hotkey pressed")
    }
    let hotKeyOK = hotKeyMonitor.start()
    emergencyMonitor = hotKeyMonitor
    print(
        "Emergency restore hotkey registered (press '0' or Cmd+Opt+Ctrl+Esc from any screen): \(hotKeyOK)"
    )

    if let timeoutSec = floatArgument("--timeout"), timeoutSec > 0 {
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(timeoutSec)) {
            emergencyRestoreAndExit("timeout \(timeoutSec)s reached")
        }
    }

    let sigIntSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    signal(SIGINT, SIG_IGN)
    sigIntSource.setEventHandler {
        emergencyRestoreAndExit("SIGINT")
    }
    sigIntSource.resume()

    let sigTermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    signal(SIGTERM, SIG_IGN)
    sigTermSource.setEventHandler {
        emergencyRestoreAndExit("SIGTERM")
    }
    sigTermSource.resume()

    final class SessionAppDelegate: NSObject, NSApplicationDelegate {
        private let onLaunch: () -> Void
        init(onLaunch: @escaping () -> Void) {
            self.onLaunch = onLaunch
        }
        func applicationDidFinishLaunching(_ notification: Notification) {
            onLaunch()
        }
    }

    let delegate = SessionAppDelegate {
        do {
            let managed = try displayManager.applyProfile(profile, xrealDisplayID: xrealID)

            // Let WindowServer finish publishing updated NSScreen frames after 2D origin sync.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                do {
                    try renderer.start(onXrealDisplayID: xrealID, profile: profile)
                    let bounds = displayManager.mouseRoutingBounds(
                        for: profile,
                        xrealDisplayID: xrealID
                    )
                    if MouseRouter.hasAccessibilityPermission() {
                        do {
                            try mouseRouter.start(
                                allowedDisplays: bounds.allowed,
                                blockedDisplays: bounds.blocked
                            )
                            print("MouseRouter CGEventTap active (XREAL screen blocked).")
                        } catch {
                            fputs("WARN: MouseRouter start failed: \(error)\n", stderr)
                        }
                    } else {
                        print(
                            "INFO: Accessibility permission not granted; MouseRouter guard inactive."
                        )
                    }

                    Task {
                        do {
                            try await captureManager.startCapturing(
                                displays: managed,
                                specs: profile.displays
                            )
                            print(
                                "ScreenCaptureKit streaming active for \(managed.count) virtual display(s)."
                            )
                        } catch {
                            fputs("WARN: ScreenCaptureKit start failed: \(error)\n", stderr)
                        }
                    }
                    print(
                        "SpatialVirtualDesktop [\(profile.name) / \(profile.displayMode.rawValue)] running on XREAL \(xrealID). "
                            + "Press '0' or Cmd+Opt+Ctrl+Esc to restore & quit, Menu/X to recenter."
                    )
                } catch {
                    fputs("FAIL: Renderer startup failed: \(error)\n", stderr)
                    emergencyRestoreAndExit("renderer startup error")
                }
            }
        } catch {
            fputs("FAIL: Virtual display setup failed: \(error)\n", stderr)
            emergencyRestoreAndExit("virtual display error")
        }
    }

    app.delegate = delegate
    app.run()
}

private func runMenuBarApp() {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)

    final class MenuBarAppDelegate: NSObject, NSApplicationDelegate {
        var coordinator: AppCoordinator?
        var menuBarController: MenuBarController?
        var sigIntSource: DispatchSourceSignal?
        var sigTermSource: DispatchSourceSignal?

        func applicationDidFinishLaunching(_ notification: Notification) {
            Task { @MainActor in
                let coord = AppCoordinator()
                let controller = MenuBarController(coordinator: coord)
                self.coordinator = coord
                self.menuBarController = controller

                let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
                signal(SIGINT, SIG_IGN)
                intSrc.setEventHandler {
                    coord.emergencyRestore()
                    NSApp.terminate(nil)
                }
                intSrc.resume()
                self.sigIntSource = intSrc

                let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
                signal(SIGTERM, SIG_IGN)
                termSrc.setEventHandler {
                    coord.emergencyRestore()
                    NSApp.terminate(nil)
                }
                termSrc.resume()
                self.sigTermSource = termSrc
            }
        }

        func applicationWillTerminate(_ notification: Notification) {
            MainActor.assumeIsolated {
                coordinator?.emergencyRestore()
            }
        }
    }

    let delegate = MenuBarAppDelegate()
    app.delegate = delegate
    app.run()
}

setvbuf(stdout, nil, _IONBF, 0)
setvbuf(stderr, nil, _IONBF, 0)

let args = CommandLine.arguments
if args.contains("--probe-hardware") {
    runHardwareProbe()
} else if let targetBrightness = floatArgument("--set-physical-brightness") {
    guard let builtInID = detectBuiltInDisplayID() else {
        fputs("FAIL: No built-in physical display found\n", stderr)
        exit(1)
    }
    let before = SVDCGVirtualDisplayBridge.getDisplayBrightness(builtInID)
    let ok = SVDCGVirtualDisplayBridge.setDisplayBrightness(builtInID, brightness: targetBrightness)
    let after = SVDCGVirtualDisplayBridge.getDisplayBrightness(builtInID)
    print(
        String(
            format: "Built-in display %u brightness: %.2f -> %.2f (ok=%@)",
            builtInID,
            before,
            after,
            ok ? "true" : "false"
        )
    )
} else if args.contains("--smoke-virtual-display") {
    runVirtualDisplaySmoke()
} else if args.contains("--multi") {
    runSession(profile: .mixedCurvedAndPortrait())
} else if args.contains("--virtual-only") {
    runSession(profile: .virtualOnlyCurvedAndPortrait())
} else if args.contains("--prototype") {
    runSession(profile: .prototypeSingleScreen())
} else if args.contains("--menubar") {
    runMenuBarApp()
} else if args.contains("--smoke") {
    let interfaceCount = xreal_xbx_count_interfaces()
    print(
        "SpatialVirtualDesktop smoke boot OK (XREAL HID interfaces detected: \(interfaceCount))"
    )
} else {
    runMenuBarApp()
}
