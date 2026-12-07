import CoreGraphics
import Foundation
import simd

private final class FixedPoseProvider: PoseProviding {
    var pose: svd_pose_snapshot_t

    init(
        headEulerDeg: SIMD3<Float>,
        headPos: SIMD3<Float>,
        anchorYawDeg: Float,
        anchorPos: SIMD3<Float>
    ) {
        var snap = svd_pose_snapshot_t()
        let hq = simd_quatf(SpatialMath.rotationMatrix(eulerDeg: headEulerDeg))
        snap.qw = hq.real
        snap.qx = hq.imag.x
        snap.qy = hq.imag.y
        snap.qz = hq.imag.z
        snap.pos_x_m = headPos.x
        snap.pos_y_m = headPos.y
        snap.pos_z_m = headPos.z

        let aq = simd_quatf(
            angle: SpatialMath.degreesToRadians(anchorYawDeg),
            axis: SIMD3<Float>(0, 1, 0)
        )
        snap.anchor_qw = aq.real
        snap.anchor_qx = aq.imag.x
        snap.anchor_qy = aq.imag.y
        snap.anchor_qz = aq.imag.z
        snap.anchor_x_m = anchorPos.x
        snap.anchor_y_m = anchorPos.y
        snap.anchor_z_m = anchorPos.z
        self.pose = snap
    }

    func currentPoseSnapshot() -> svd_pose_snapshot_t {
        pose
    }
}

private final class StubRenderer: GazeRaycasting {
    var lastProfile: WorkspaceProfile?

    func raycastCurrentGaze() -> RayHit? { nil }
    func updateProfile(_ profile: WorkspaceProfile) { lastProfile = profile }
    func setArrangeHighlight(selectedSpecID: String?, active: Bool) {}
}

enum ErgonomicsAndControlsTests {
    private static func check(_ condition: Bool, _ message: String) {
        if !condition {
            fputs("FAIL [ErgonomicsAndControlsTests]: \(message)\n", stderr)
            exit(1)
        }
    }

    static func runAll() {
        testXrealButtonDispatchNormalAndArrange()
        testCoordinatorButtonZoomPersistence()
        testPlaceAtGazeWithNonIdentityAnchor()
        testGazeCursorWarpLandscapeAndPortrait()
        testExtendedGlobalHotKeyRegistration()
        print(
            "[PASS] ErgonomicsAndControlsTests (XREAL +/- zoom & cycle, place-at-gaze, gaze cursor warp, global hotkeys)"
        )
    }

    private static func testXrealButtonDispatchNormalAndArrange() {
        // Normal mode: + zooms closer (smaller zoomScale), - zooms farther (larger zoomScale).
        let zoomIn = XrealButtonDispatcher.decide(
            event: SVD_BTN_PLUS_CLICK,
            currentZoomScale: 1.0,
            isArrangingAndGrabbing: false
        )
        check(
            zoomIn == .setZoomScale(1.0 - XrealButtonDispatcher.zoomStep),
            "normal + click zooms closer: \(zoomIn)"
        )

        let zoomOut = XrealButtonDispatcher.decide(
            event: SVD_BTN_MINUS_CLICK,
            currentZoomScale: 1.0,
            isArrangingAndGrabbing: false
        )
        check(
            zoomOut == .setZoomScale(1.0 + XrealButtonDispatcher.zoomStep),
            "normal - click zooms farther: \(zoomOut)"
        )

        // Clamping at min/max bounds.
        let clampedMin = XrealButtonDispatcher.decide(
            event: SVD_BTN_PLUS_CLICK,
            currentZoomScale: XrealButtonDispatcher.minZoomScale,
            isArrangingAndGrabbing: false
        )
        check(
            clampedMin == .setZoomScale(XrealButtonDispatcher.minZoomScale),
            "zoom clamps at minZoomScale"
        )
        let clampedMax = XrealButtonDispatcher.decide(
            event: SVD_BTN_MINUS_CLICK,
            currentZoomScale: XrealButtonDispatcher.maxZoomScale,
            isArrangingAndGrabbing: false
        )
        check(
            clampedMax == .setZoomScale(XrealButtonDispatcher.maxZoomScale),
            "zoom clamps at maxZoomScale"
        )

        // Arrange Mode while grabbing: +/- push/pull distance instead of global zoom.
        let arrangePull = XrealButtonDispatcher.decide(
            event: SVD_BTN_PLUS_CLICK,
            currentZoomScale: 1.0,
            isArrangingAndGrabbing: true
        )
        check(
            arrangePull == .adjustGrabbedDistance(-XrealButtonDispatcher.arrangeDistanceStepM),
            "arrange + click pulls grabbed screen closer"
        )
        let arrangePush = XrealButtonDispatcher.decide(
            event: SVD_BTN_MINUS_CLICK,
            currentZoomScale: 1.0,
            isArrangingAndGrabbing: true
        )
        check(
            arrangePush == .adjustGrabbedDistance(XrealButtonDispatcher.arrangeDistanceStepM),
            "arrange - click pushes grabbed screen farther"
        )

        // Long holds cycle profiles; Menu click recenters.
        check(
            XrealButtonDispatcher.decide(
                event: SVD_BTN_PLUS_HOLD,
                currentZoomScale: 1.0,
                isArrangingAndGrabbing: false
            ) == .cycleProfile(1),
            "+ hold cycles to next profile"
        )
        check(
            XrealButtonDispatcher.decide(
                event: SVD_BTN_MINUS_HOLD,
                currentZoomScale: 1.0,
                isArrangingAndGrabbing: false
            ) == .cycleProfile(-1),
            "- hold cycles to previous profile"
        )
        check(
            XrealButtonDispatcher.decide(
                event: SVD_BTN_MENU_CLICK,
                currentZoomScale: 1.0,
                isArrangingAndGrabbing: false
            ) == .recenter,
            "Menu click triggers recenter"
        )
    }

    private static func testCoordinatorButtonZoomPersistence() {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("svd_btn_test_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        MainActor.assumeIsolated {
            let store = ProfileStore(directoryURL: tempDir)
            let coordinator = AppCoordinator(profileStore: store)
            let startZoom = coordinator.activeProfile.workspaceZoomScale

            coordinator.handleXrealButtonEvent(SVD_BTN_PLUS_CLICK)
            check(
                abs(
                    coordinator.activeProfile.workspaceZoomScale
                        - (startZoom - XrealButtonDispatcher.zoomStep)
                ) < 1e-5,
                "AppCoordinator + click updated activeProfile.workspaceZoomScale"
            )

            // Reload from disk to verify persistence.
            let reloaded = ProfileStore(directoryURL: tempDir).loadActiveProfile()
            check(
                abs(reloaded.workspaceZoomScale - coordinator.activeProfile.workspaceZoomScale)
                    < 1e-5,
                "zoom scale persisted to ProfileStore"
            )
        }
    }

    private static func testPlaceAtGazeWithNonIdentityAnchor() {
        // Anchor is rotated +30 deg yaw and shifted by (0.2, 0.1, -0.1).
        // Head is at (0.3, 0.15, -0.05) looking at yaw -15 deg, pitch +8 deg.
        let headPos = SIMD3<Float>(0.3, 0.15, -0.05)
        let headEuler = SIMD3<Float>(-15.0, 8.0, 0.0)
        let poseProvider = FixedPoseProvider(
            headEulerDeg: headEuler,
            headPos: headPos,
            anchorYawDeg: 30.0,
            anchorPos: SIMD3<Float>(0.2, 0.1, -0.1)
        )
        let renderer = StubRenderer()
        let spec = VirtualScreenSpec(
            id: "main_curved",
            label: "Main",
            anchorPosM: [0.0, 0.2, -1.6],
            autoFaceUser: true
        )
        let profile = WorkspaceProfile(name: "gaze_anchor_test", displays: [spec])

        let manipulator = ScreenManipulator(poseProvider: poseProvider, renderer: renderer)
        var updatedProfile: WorkspaceProfile?
        manipulator.onScreenAnchored = { updatedProfile = $0 }
        manipulator.setArrangeMode(false, profile: profile)
        manipulator.placeScreenAtCurrentGaze(specID: "main_curved", distanceM: 2.0)

        guard let placed = updatedProfile?.displays.first else {
            check(false, "placeScreenAtCurrentGaze did not emit updated profile")
            return
        }

        // Transform the anchor-relative result back into world space and confirm it lies on the gaze ray!
        let pose = poseProvider.currentPoseSnapshot()
        let anchor = SpatialMath.anchorMatrix(from: pose)
        let worldModel = SpatialMath.screenModelMatrix(
            spec: placed,
            anchor: anchor,
            zoomScale: profile.workspaceZoomScale
        )
        let worldCenter = SIMD3<Float>(
            worldModel.columns.3.x,
            worldModel.columns.3.y,
            worldModel.columns.3.z
        )
        let headQuat = simd_quatf(SpatialMath.rotationMatrix(eulerDeg: headEuler))
        let gazeDir = simd_normalize(headQuat.act(SIMD3<Float>(0, 0, -1)))
        let expectedWorldCenter = headPos + gazeDir * 2.0

        check(
            simd_length(worldCenter - expectedWorldCenter) < 1e-3,
            "placed world center \(worldCenter) should match gaze target \(expectedWorldCenter)"
        )
    }

    private static func testGazeCursorWarpLandscapeAndPortrait() {
        let landscape = ManagedDisplay(
            specID: "curved_21_9",
            displayID: 101,
            frame2D: CGRect(x: 0, y: -1080, width: 2560, height: 1080)
        )
        let portrait = ManagedDisplay(
            specID: "portrait_9_16",
            displayID: 102,
            frame2D: CGRect(x: 2560, y: -1600, width: 900, height: 1600)
        )
        let displays = [landscape, portrait]

        // Landscape top-left (0, 0) -> (0, -1080).
        let landTL = MouseRoutingEngine.cursorPoint(
            for: RayHit(
                specID: "curved_21_9", worldPoint: .zero, uv: SIMD2<Float>(0, 0), distanceM: 1.6),
            managedDisplays: displays
        )
        check(landTL == CGPoint(x: 0, y: -1080), "landscape (0,0) -> (0, -1080)")

        // Landscape bottom-right (1, 1) -> (2559, -1).
        let landBR = MouseRoutingEngine.cursorPoint(
            for: RayHit(
                specID: "curved_21_9", worldPoint: .zero, uv: SIMD2<Float>(1, 1), distanceM: 1.6),
            managedDisplays: displays
        )
        check(landBR == CGPoint(x: 2559, y: -1), "landscape (1,1) -> (2559, -1)")

        // Portrait arbitrary (0.25, 0.75) -> (2560 + 0.25*899, -1600 + 0.75*1599).
        let portMid = MouseRoutingEngine.cursorPoint(
            for: RayHit(
                specID: "portrait_9_16",
                worldPoint: .zero,
                uv: SIMD2<Float>(0.25, 0.75),
                distanceM: 1.5
            ),
            managedDisplays: displays
        )
        if let portMid {
            check(
                abs(portMid.x - (2560.0 + 0.25 * 899.0)) < 0.5
                    && abs(portMid.y - (-1600.0 + 0.75 * 1599.0)) < 0.5,
                "portrait (0.25, 0.75) exact pixel mapping: \(portMid)"
            )
        } else {
            check(false, "portrait cursorPoint returned nil")
        }

        // Unknown specID returns nil.
        let unknown = MouseRoutingEngine.cursorPoint(
            for: RayHit(
                specID: "missing", worldPoint: .zero, uv: SIMD2<Float>(0.5, 0.5), distanceM: 1.5),
            managedDisplays: displays
        )
        check(unknown == nil, "unknown specID returns nil")
    }

    private static func testExtendedGlobalHotKeyRegistration() {
        let monitor = EmergencyHotKeyMonitor(registerExtendedActions: true) { _ in }
        check(
            monitor.start(),
            "extended global hotkeys (emergency + Cmd+Opt+W/G/R) register cleanly"
        )
        monitor.stop()
    }
}
