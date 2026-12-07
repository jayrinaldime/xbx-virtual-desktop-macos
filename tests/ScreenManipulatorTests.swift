import Foundation
import simd

private final class MockPoseProvider: PoseProviding {
    var pose: svd_pose_snapshot_t

    init(
        headEulerDeg: SIMD3<Float> = .zero,
        headPos: SIMD3<Float> = .zero,
        anchorYawDeg: Float = 0.0,
        anchorPos: SIMD3<Float> = .zero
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

    func setHeadOrientation(eulerDeg: SIMD3<Float>) {
        let hq = simd_quatf(SpatialMath.rotationMatrix(eulerDeg: eulerDeg))
        pose.qw = hq.real
        pose.qx = hq.imag.x
        pose.qy = hq.imag.y
        pose.qz = hq.imag.z
    }

    func currentPoseSnapshot() -> svd_pose_snapshot_t {
        pose
    }
}

private final class MockGazeRenderer: GazeRaycasting {
    var nextHit: RayHit?
    var lastProfile: WorkspaceProfile?
    var lastHighlightSpecID: String?
    var lastHighlightActive: Bool = false

    func raycastCurrentGaze() -> RayHit? {
        nextHit
    }

    func updateProfile(_ profile: WorkspaceProfile) {
        lastProfile = profile
    }

    func setArrangeHighlight(selectedSpecID: String?, active: Bool) {
        lastHighlightSpecID = selectedSpecID
        lastHighlightActive = active
    }
}

enum ScreenManipulatorTests {
    private static func check(_ condition: Bool, _ message: String) {
        if !condition {
            fputs("FAIL [ScreenManipulatorTests]: \(message)\n", stderr)
            exit(1)
        }
    }

    static func runAll() {
        testAnchorLockedRefusal()
        testHeadCarryAndAnchorRoundTrip()
        testScrollBoundsClamping()
        testAutoFaceNormalAlignment()
        testEdgeSnapThresholdBehavior()
        testMouseDragAndPlaceAtGaze()
        print(
            "[PASS] ScreenManipulatorTests (head-carry, scroll clamps, anchor_locked, auto-face, edge snap, gaze place)"
        )
    }

    private static func testAnchorLockedRefusal() {
        let pose = MockPoseProvider()
        let renderer = MockGazeRenderer()
        let lockedSpec = VirtualScreenSpec(
            id: "locked_screen",
            label: "Locked",
            anchorPosM: [0.0, 0.0, -1.6],
            anchorLocked: true
        )
        let profile = WorkspaceProfile(name: "lock_test", displays: [lockedSpec])
        renderer.nextHit = RayHit(
            specID: "locked_screen",
            worldPoint: SIMD3<Float>(0, 0, -1.6),
            uv: SIMD2<Float>(0.5, 0.5),
            distanceM: 1.6
        )

        let manipulator = ScreenManipulator(poseProvider: pose, renderer: renderer)
        manipulator.setArrangeMode(true, profile: profile)
        check(
            manipulator.beginGrabGazedScreen() == nil,
            "anchor_locked screen must refuse grab"
        )
        check(manipulator.grabbedSpecID == nil, "grabbedSpecID remains nil when locked")
    }

    private static func testHeadCarryAndAnchorRoundTrip() {
        let pose = MockPoseProvider(anchorYawDeg: 20.0, anchorPos: SIMD3<Float>(0.1, 0.0, 0.05))
        let renderer = MockGazeRenderer()
        let spec = VirtualScreenSpec(
            id: "carry_screen",
            label: "Carry",
            widthM: 1.4,
            anchorPosM: [0.0, 0.0, -1.8],
            anchorEulerDeg: [0.0, 0.0, 0.0],
            autoFaceUser: false,
            anchorLocked: false
        )
        let profile = WorkspaceProfile(name: "carry_test", displays: [spec])
        renderer.nextHit = RayHit(
            specID: "carry_screen",
            worldPoint: SIMD3<Float>(0, 0, -1.8),
            uv: SIMD2<Float>(0.5, 0.5),
            distanceM: 1.8
        )

        let manipulator = ScreenManipulator(poseProvider: pose, renderer: renderer)
        manipulator.edgeSnapEnabled = false
        var anchoredProfile: WorkspaceProfile?
        manipulator.onScreenAnchored = { anchoredProfile = $0 }

        manipulator.setArrangeMode(true, profile: profile)
        check(manipulator.beginGrabGazedScreen() == "carry_screen", "grabbed unlocked screen")
        check(renderer.lastHighlightSpecID == "carry_screen", "highlight set to grabbed screen")

        // Rotate head +30 deg left around Y; screen should carry with head while preserving 1.8m distance.
        pose.setHeadOrientation(eulerDeg: SIMD3<Float>(30.0, 0.0, 0.0))
        manipulator.updateHeadCarryTick()

        guard let previewSpec = renderer.lastProfile?.displays.first else {
            check(false, "head-carry preview profile missing")
            return
        }
        let distAfterCarry = simd_length(previewSpec.anchorPositionSIMD)
        check(
            abs(distAfterCarry - 1.8) < 0.05,
            "head-carry preserves approximate distance: \(distAfterCarry)"
        )
        check(previewSpec.anchorPositionSIMD.x < -0.5, "turning left carries screen to -X")

        manipulator.endGrabAndAnchor()
        check(manipulator.grabbedSpecID == nil, "grab cleared on drop")
        check(anchoredProfile != nil, "onScreenAnchored fired on drop")
        check(renderer.lastHighlightSpecID == nil, "highlight cleared on drop")
    }

    private static func testScrollBoundsClamping() {
        let pose = MockPoseProvider()
        let renderer = MockGazeRenderer()
        let spec = VirtualScreenSpec(
            id: "scroll_screen",
            label: "Scroll",
            widthM: 1.2,
            curveRadiusM: 0.0,
            anchorPosM: [0.0, 0.0, -1.5]
        )
        let profile = WorkspaceProfile(name: "scroll_test", displays: [spec])
        renderer.nextHit = RayHit(
            specID: "scroll_screen",
            worldPoint: SIMD3<Float>(0, 0, -1.5),
            uv: SIMD2<Float>(0.5, 0.5),
            distanceM: 1.5
        )

        let manipulator = ScreenManipulator(poseProvider: pose, renderer: renderer)
        manipulator.setArrangeMode(true, profile: profile)
        check(manipulator.beginGrabGazedScreen() == "scroll_screen", "grab for scroll test")

        // Push far beyond maxDistanceM -> clamps to maxDistanceM.
        manipulator.handleScroll(deltaY: -100.0, shift: false, option: false)
        let maxDist = simd_length(renderer.lastProfile?.displays[0].anchorPositionSIMD ?? .zero)
        check(
            abs(maxDist - ScreenManipulationMath.maxDistanceM) < 1e-3,
            "scroll distance clamps to maxDistanceM: \(maxDist)"
        )

        // Pull far below minDistanceM -> clamps to minDistanceM.
        manipulator.handleScroll(deltaY: 200.0, shift: false, option: false)
        let minDist = simd_length(renderer.lastProfile?.displays[0].anchorPositionSIMD ?? .zero)
        check(
            abs(minDist - ScreenManipulationMath.minDistanceM) < 1e-3,
            "scroll distance clamps to minDistanceM: \(minDist)"
        )

        // Shift + Scroll: width clamps to maxWidthM and minWidthM.
        manipulator.handleScroll(deltaY: 200.0, shift: true, option: false)
        check(
            abs((renderer.lastProfile?.displays[0].widthM ?? 0) - ScreenManipulationMath.maxWidthM)
                < 1e-4,
            "shift+scroll clamps width to maxWidthM"
        )
        manipulator.handleScroll(deltaY: -200.0, shift: true, option: false)
        check(
            abs((renderer.lastProfile?.displays[0].widthM ?? 0) - ScreenManipulationMath.minWidthM)
                < 1e-4,
            "shift+scroll clamps width to minWidthM"
        )

        // Option + Scroll: curvature activates from flat (0), clamps to minCurveRadiusM, then flattens back to 0.
        manipulator.handleScroll(deltaY: 5.0, shift: false, option: true)
        let curvedR = renderer.lastProfile?.displays[0].curveRadiusM ?? 0
        check(
            curvedR >= ScreenManipulationMath.minCurveRadiusM
                && curvedR <= ScreenManipulationMath.maxCurveRadiusM,
            "option+scroll activates valid curvature radius: \(curvedR)"
        )
        manipulator.handleScroll(deltaY: 200.0, shift: false, option: true)
        check(
            abs(
                (renderer.lastProfile?.displays[0].curveRadiusM ?? 0)
                    - ScreenManipulationMath.minCurveRadiusM
            ) < 1e-4,
            "option+scroll clamps curvature to minCurveRadiusM"
        )
        manipulator.handleScroll(deltaY: -200.0, shift: false, option: true)
        check(
            (renderer.lastProfile?.displays[0].curveRadiusM ?? -1) == 0.0,
            "option+scroll past maxCurveRadiusM flattens to 0.0"
        )
    }

    private static func testAutoFaceNormalAlignment() {
        let testPositions: [SIMD3<Float>] = [
            SIMD3<Float>(0.0, 0.35, -1.65),
            SIMD3<Float>(1.15, 0.20, -1.40),
            SIMD3<Float>(-1.30, -0.25, -1.20),
            SIMD3<Float>(0.80, 0.0, 0.80),
        ]
        for pos in testPositions {
            let euler = ScreenManipulationMath.autoFaceEulerDeg(anchorPos: pos)
            check(abs(euler.z) < 1e-5, "auto-face keeps roll == 0")
            let rot = SpatialMath.rotationMatrix(eulerDeg: euler)
            let normal4 = rot * SIMD4<Float>(0, 0, 1, 0)
            let normal = simd_normalize(SIMD3<Float>(normal4.x, normal4.y, normal4.z))
            let expected = simd_normalize(-pos)
            check(
                simd_dot(normal, expected) > 0.9999,
                "auto-face normal \(normal) should align with \(expected) for pos \(pos)"
            )
        }
    }

    private static func testEdgeSnapThresholdBehavior() {
        let center = VirtualScreenSpec(
            id: "center",
            label: "Center",
            logicalWidth: 1920,
            logicalHeight: 1080,
            widthM: 1.6,
            anchorPosM: [0.0, 0.20, -1.60]
        )
        // Expected flush X for right sibling of width 0.8 is 0.0 + (1.6 + 0.8)/2 = 1.20.
        let nearRight = VirtualScreenSpec(
            id: "right",
            label: "Right",
            logicalWidth: 900,
            logicalHeight: 1600,
            widthM: 0.8,
            anchorPosM: [1.23, 0.22, -1.58]
        )
        let snapped = ScreenManipulationMath.applyEdgeSnap(
            spec: nearRight,
            siblings: [center, nearRight],
            thresholdM: 0.06
        )
        check(abs(snapped.x - 1.20) < 1e-4, "edge snap aligns left/right edges flush: \(snapped.x)")
        check(abs(snapped.y - 0.20) < 1e-4, "edge snap aligns Y within threshold: \(snapped.y)")
        check(abs(snapped.z - (-1.60)) < 1e-4, "edge snap aligns Z within threshold: \(snapped.z)")

        // Outside threshold (gap = 0.15 m > 0.06 m) must NOT snap.
        let farRight = VirtualScreenSpec(
            id: "far_right",
            label: "Far Right",
            logicalWidth: 900,
            logicalHeight: 1600,
            widthM: 0.8,
            anchorPosM: [1.35, 0.22, -1.58]
        )
        let unsnapped = ScreenManipulationMath.applyEdgeSnap(
            spec: farRight,
            siblings: [center, farRight],
            thresholdM: 0.06
        )
        check(
            simd_length(unsnapped - farRight.anchorPositionSIMD) < 1e-5,
            "outside threshold does not snap"
        )
    }

    private static func testMouseDragAndPlaceAtGaze() {
        let pose = MockPoseProvider(headEulerDeg: SIMD3<Float>(-35.0, 10.0, 0.0))
        let renderer = MockGazeRenderer()
        let spec = VirtualScreenSpec(
            id: "gaze_screen",
            label: "Gaze",
            widthM: 1.3,
            anchorPosM: [0.0, 0.0, -1.6],
            autoFaceUser: true
        )
        let profile = WorkspaceProfile(name: "gaze_test", displays: [spec])
        let manipulator = ScreenManipulator(poseProvider: pose, renderer: renderer)
        var anchored: WorkspaceProfile?
        manipulator.onScreenAnchored = { anchored = $0 }
        manipulator.setArrangeMode(true, profile: profile)

        manipulator.placeScreenAtCurrentGaze(specID: "gaze_screen", distanceM: 2.0)
        guard let placed = anchored?.displays.first else {
            check(false, "placeScreenAtCurrentGaze must fire onScreenAnchored")
            return
        }
        let placedPos = placed.anchorPositionSIMD
        check(abs(simd_length(placedPos) - 2.0) < 1e-3, "placed at requested 2.0 m distance")
        // Yaw = -35 deg looks right (+X), pitch = +10 deg looks up (+Y).
        check(placedPos.x > 0.8 && placedPos.y > 0.2, "placed along gaze direction: \(placedPos)")
    }
}
