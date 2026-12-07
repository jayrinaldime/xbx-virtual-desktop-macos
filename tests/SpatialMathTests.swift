import Foundation
import simd

enum SpatialMathTests {
    private static func check(_ condition: Bool, _ message: String) {
        if !condition {
            fputs("FAIL [SpatialMathTests]: \(message)\n", stderr)
            exit(1)
        }
    }

    static func runAll() {
        testAnchorWorldRoundTrip()
        testLevelHorizonRecentering()
        testViewMatrixAndLeadPrediction()
        testRaycastFlatScreenHitsAndMisses()
        testRaycastCurvedScreenHitsAndMisses()
        print("[PASS] SpatialMathTests (round-trip, level-horizon, view, flat & curved raycast)")
    }

    private static func testAnchorWorldRoundTrip() {
        let anchorQuat = simd_quatf(
            angle: SpatialMath.degreesToRadians(37.5),
            axis: SIMD3<Float>(0, 1, 0)
        )
        let anchorPos = SIMD3<Float>(0.18, -0.07, 0.25)
        let anchor = SpatialMath.translationMatrix(anchorPos) * simd_float4x4(anchorQuat)

        let testCases: [(pos: SIMD3<Float>, euler: SIMD3<Float>, zoom: Float)] = [
            (SIMD3<Float>(0.0, 0.28, -1.65), SIMD3<Float>(0.0, -5.0, 0.0), 1.0),
            (SIMD3<Float>(1.12, 0.25, -1.45), SIMD3<Float>(-24.0, -4.0, 3.5), 1.0),
            (SIMD3<Float>(-0.85, -0.15, -1.90), SIMD3<Float>(32.0, 12.0, -8.0), 1.25),
            (SIMD3<Float>(0.40, 0.10, -1.20), SIMD3<Float>(-110.0, 18.0, 15.0), 0.75),
        ]

        for (index, tc) in testCases.enumerated() {
            let spec = VirtualScreenSpec(
                id: "rt_\(index)",
                label: "RoundTrip \(index)",
                anchorPosM: [tc.pos.x, tc.pos.y, tc.pos.z],
                anchorEulerDeg: [tc.euler.x, tc.euler.y, tc.euler.z]
            )
            let worldMatrix = SpatialMath.screenModelMatrix(
                spec: spec,
                anchor: anchor,
                zoomScale: tc.zoom
            )
            let recovered = SpatialMath.worldPoseToAnchorRelative(
                worldMatrix: worldMatrix,
                anchor: anchor,
                zoomScale: tc.zoom
            )
            check(
                simd_length(recovered.pos - tc.pos) < 1e-4,
                "case \(index) pos round-trip mismatch: \(recovered.pos) vs \(tc.pos)"
            )
            check(
                simd_length(recovered.eulerDeg - tc.euler) < 1e-3,
                "case \(index) euler round-trip mismatch: \(recovered.eulerDeg) vs \(tc.euler)"
            )
        }
    }

    private static func testLevelHorizonRecentering() {
        let yawAngles: [Float] = [-135.0, -42.0, 0.0, 28.5, 118.0]
        for yawDeg in yawAngles {
            let headRot = SpatialMath.rotationMatrix(eulerDeg: SIMD3<Float>(yawDeg, 23.0, -14.0))
            let headQuat = simd_quatf(headRot)
            let yawQuat = SpatialMath.yawOnly(headQuat)

            // Up vector must remain strictly world +Y (zero pitch, zero roll).
            let up = yawQuat.act(SIMD3<Float>(0, 1, 0))
            check(
                simd_length(up - SIMD3<Float>(0, 1, 0)) < 1e-5,
                "yawOnly keeps world +Y level for yaw=\(yawDeg): \(up)"
            )

            // Extracted yaw angle matches original yaw.
            let recoveredEuler = SpatialMath.eulerDeg(from: simd_float4x4(yawQuat))
            check(
                abs(recoveredEuler.x - yawDeg) < 0.05,
                "yawOnly preserves yaw=\(yawDeg), got \(recoveredEuler.x)"
            )
            check(
                abs(recoveredEuler.y) < 1e-3 && abs(recoveredEuler.z) < 1e-3,
                "yawOnly strips pitch & roll: \(recoveredEuler)"
            )
        }

        // Verify 3DoF vs Hybrid 6DoF anchor translation and inter-screen relative distance invariance.
        let headPos = SIMD3<Float>(0.25, 0.12, -0.30)
        let headQuat = simd_quatf(
            SpatialMath.rotationMatrix(eulerDeg: SIMD3<Float>(55.0, -18.0, 9.0))
        )
        let anchor3DoF = SpatialMath.levelHorizonAnchorMatrix(
            headQuat: headQuat,
            headPos: headPos,
            usePosition: false
        )
        let anchor6DoF = SpatialMath.levelHorizonAnchorMatrix(
            headQuat: headQuat,
            headPos: headPos,
            usePosition: true
        )
        let pos3DoF = SIMD3<Float>(
            anchor3DoF.columns.3.x,
            anchor3DoF.columns.3.y,
            anchor3DoF.columns.3.z
        )
        let pos6DoF = SIMD3<Float>(
            anchor6DoF.columns.3.x,
            anchor6DoF.columns.3.y,
            anchor6DoF.columns.3.z
        )
        check(simd_length(pos3DoF) < 1e-6, "3DoF anchor origin stays at (0,0,0)")
        check(simd_length(pos6DoF - headPos) < 1e-6, "Hybrid 6DoF anchor captures headPos")

        let preset = WorkspaceProfile.codingAndMediaMixed()
        let m0Before = SpatialMath.screenModelMatrix(
            spec: preset.displays[0],
            anchor: matrix_identity_float4x4,
            zoomScale: 1.0
        )
        let m1Before = SpatialMath.screenModelMatrix(
            spec: preset.displays[1],
            anchor: matrix_identity_float4x4,
            zoomScale: 1.0
        )
        let m0After = SpatialMath.screenModelMatrix(
            spec: preset.displays[0],
            anchor: anchor6DoF,
            zoomScale: 1.0
        )
        let m1After = SpatialMath.screenModelMatrix(
            spec: preset.displays[1],
            anchor: anchor6DoF,
            zoomScale: 1.0
        )
        let distBefore = simd_length(
            SIMD3<Float>(m1Before.columns.3.x, m1Before.columns.3.y, m1Before.columns.3.z)
                - SIMD3<Float>(m0Before.columns.3.x, m0Before.columns.3.y, m0Before.columns.3.z)
        )
        let distAfter = simd_length(
            SIMD3<Float>(m1After.columns.3.x, m1After.columns.3.y, m1After.columns.3.z)
                - SIMD3<Float>(m0After.columns.3.x, m0After.columns.3.y, m0After.columns.3.z)
        )
        check(
            abs(distBefore - distAfter) < 1e-5,
            "recentering preserves inter-screen distance (\(distBefore) vs \(distAfter))"
        )
    }

    private static func testViewMatrixAndLeadPrediction() {
        var pose = svd_pose_snapshot_t()
        let yawQ = simd_quatf(
            angle: SpatialMath.degreesToRadians(90.0), axis: SIMD3<Float>(0, 1, 0))
        pose.qw = yawQ.real
        pose.qx = yawQ.imag.x
        pose.qy = yawQ.imag.y
        pose.qz = yawQ.imag.z
        pose.pos_x_m = 1.0
        pose.pos_y_m = 0.2
        pose.pos_z_m = -0.5
        pose.gyro_y_dps = 50.0

        // World point at head position must transform to camera origin (0, 0, 0).
        let viewNoLead = SpatialMath.viewMatrix(from: pose, leadSec: 0.0)
        let headInView = viewNoLead * SIMD4<Float>(1.0, 0.2, -0.5, 1.0)
        check(
            simd_length(SIMD3<Float>(headInView.x, headInView.y, headInView.z)) < 1e-5,
            "head position maps to camera origin in viewMatrix"
        )

        // With +90 deg yaw (facing -X), a point 2 m along -X from head maps to (0, 0, -2) in view space.
        let forwardPt = viewNoLead * SIMD4<Float>(-1.0, 0.2, -0.5, 1.0)
        check(
            simd_length(
                SIMD3<Float>(forwardPt.x, forwardPt.y, forwardPt.z) - SIMD3<Float>(0, 0, -2))
                < 1e-4,
            "forward point maps to (0, 0, -2) in viewMatrix, got \(forwardPt)"
        )

        // Lead prediction shifts view rotation slightly compared to leadSec == 0.
        let viewWithLead = SpatialMath.viewMatrix(from: pose, leadSec: 0.01)
        let leadPt = viewWithLead * SIMD4<Float>(-1.0, 0.2, -0.5, 1.0)
        check(
            abs(leadPt.x) > 0.01,
            "lead prediction rotates viewMatrix forward point off X=0: \(leadPt)"
        )
    }

    private static func testRaycastFlatScreenHitsAndMisses() {
        let spec = VirtualScreenSpec(
            id: "flat_screen",
            label: "Flat 16:9",
            logicalWidth: 1920,
            logicalHeight: 1080,
            widthM: 1.6,
            curveRadiusM: 0.0,
            anchorPosM: [0.0, 0.0, -2.0],
            anchorEulerDeg: [0.0, 0.0, 0.0]
        )
        let model = SpatialMath.screenModelMatrix(
            spec: spec,
            anchor: matrix_identity_float4x4,
            zoomScale: 1.0
        )

        // 1. Center hit.
        let centerHit = SpatialMath.raycastScreen(
            rayOrigin: SIMD3<Float>(0, 0, 0),
            rayDir: SIMD3<Float>(0, 0, -1),
            spec: spec,
            modelMatrix: model
        )
        check(centerHit != nil, "flat center hit expected")
        if let centerHit {
            check(centerHit.specID == "flat_screen", "flat hit specID")
            check(
                abs(centerHit.uv.x - 0.5) < 1e-5 && abs(centerHit.uv.y - 0.5) < 1e-5,
                "flat center UV == (0.5, 0.5)"
            )
            check(abs(centerHit.distanceM - 2.0) < 1e-5, "flat center distance == 2.0 m")
        }

        // 2. Top-left quadrant hit (x = -0.4 -> u = 0.25, y = +0.225 -> v = 0.25).
        let targetPt = SIMD3<Float>(-0.4, 0.225, -2.0)
        let qHit = SpatialMath.raycastScreen(
            rayOrigin: SIMD3<Float>(0, 0, 0),
            rayDir: simd_normalize(targetPt),
            spec: spec,
            modelMatrix: model
        )
        check(qHit != nil, "flat quadrant hit expected")
        if let qHit {
            check(
                abs(qHit.uv.x - 0.25) < 1e-4 && abs(qHit.uv.y - 0.25) < 1e-4,
                "flat quadrant UV == (0.25, 0.25), got \(qHit.uv)"
            )
            check(
                simd_length(qHit.worldPoint - targetPt) < 1e-4,
                "flat quadrant worldPoint matches target"
            )
        }

        // 3. Misses: outside X, outside Y, behind ray, parallel ray, zero direction.
        check(
            SpatialMath.raycastScreen(
                rayOrigin: .zero,
                rayDir: simd_normalize(SIMD3<Float>(1.2, 0, -2.0)),
                spec: spec,
                modelMatrix: model
            ) == nil,
            "flat miss outside +X"
        )
        check(
            SpatialMath.raycastScreen(
                rayOrigin: .zero,
                rayDir: simd_normalize(SIMD3<Float>(0, 0.6, -2.0)),
                spec: spec,
                modelMatrix: model
            ) == nil,
            "flat miss outside +Y"
        )
        check(
            SpatialMath.raycastScreen(
                rayOrigin: .zero,
                rayDir: SIMD3<Float>(0, 0, 1),
                spec: spec,
                modelMatrix: model
            ) == nil,
            "flat miss pointing away (+Z)"
        )
        check(
            SpatialMath.raycastScreen(
                rayOrigin: .zero,
                rayDir: SIMD3<Float>(1, 0, 0),
                spec: spec,
                modelMatrix: model
            ) == nil,
            "flat miss parallel to plane"
        )
        check(
            SpatialMath.raycastScreen(
                rayOrigin: .zero,
                rayDir: .zero,
                spec: spec,
                modelMatrix: model
            ) == nil,
            "flat miss with zero direction"
        )
    }

    private static func testRaycastCurvedScreenHitsAndMisses() {
        let radius: Float = 2.0
        let widthM: Float = 1.6
        let spec = VirtualScreenSpec(
            id: "curved_screen",
            label: "Curved 21:9",
            logicalWidth: 2560,
            logicalHeight: 1080,
            widthM: widthM,
            curveRadiusM: radius,
            anchorPosM: [0.0, 0.20, -2.0],
            anchorEulerDeg: [0.0, 0.0, 0.0]
        )
        let model = SpatialMath.screenModelMatrix(
            spec: spec,
            anchor: matrix_identity_float4x4,
            zoomScale: 1.0
        )

        // 1. Center hit at (0, 0.20, -2.0).
        let centerHit = SpatialMath.raycastScreen(
            rayOrigin: SIMD3<Float>(0, 0.20, 0),
            rayDir: SIMD3<Float>(0, 0, -1),
            spec: spec,
            modelMatrix: model
        )
        check(centerHit != nil, "curved center hit expected")
        if let centerHit {
            check(
                abs(centerHit.uv.x - 0.5) < 1e-4 && abs(centerHit.uv.y - 0.5) < 1e-4,
                "curved center UV == (0.5, 0.5), got \(centerHit.uv)"
            )
            check(abs(centerHit.distanceM - 2.0) < 1e-4, "curved center distance == 2.0 m")
        }

        // 2. Analytical cylinder point at theta = +halfTheta * 0.5 -> u = 0.75, y = -height/4 -> v = 0.75.
        let halfTheta = 0.5 * (widthM / radius)
        let targetTheta = halfTheta * 0.5
        let localX = radius * sin(targetTheta)
        let localZ = radius * (1.0 - cos(targetTheta))
        let localY = -spec.heightM * 0.25
        let worldTarget4 = model * SIMD4<Float>(localX, localY, localZ, 1.0)
        let worldTarget = SIMD3<Float>(worldTarget4.x, worldTarget4.y, worldTarget4.z)
        let rayOrigin = SIMD3<Float>(0, 0.20, 0)
        let rayDir = simd_normalize(worldTarget - rayOrigin)

        let arcHit = SpatialMath.raycastScreen(
            rayOrigin: rayOrigin,
            rayDir: rayDir,
            spec: spec,
            modelMatrix: model
        )
        check(arcHit != nil, "curved analytical arc hit expected")
        if let arcHit {
            check(
                abs(arcHit.uv.x - 0.75) < 1e-3 && abs(arcHit.uv.y - 0.75) < 1e-3,
                "curved analytical UV == (0.75, 0.75), got \(arcHit.uv)"
            )
            check(
                simd_length(arcHit.worldPoint - worldTarget) < 1e-3,
                "curved analytical worldPoint matches cylinder point"
            )
            check(
                abs(arcHit.distanceM - simd_length(worldTarget - rayOrigin)) < 1e-3,
                "curved analytical distance matches"
            )
        }

        // 3. Misses: outside arc angle, above height, pointing away, and parallel to cylinder axis (+Y).
        let beyondTheta = halfTheta * 1.4
        let missArcPt = SIMD3<Float>(
            radius * sin(beyondTheta),
            0.20,
            -2.0 + radius * (1.0 - cos(beyondTheta))
        )
        check(
            SpatialMath.raycastScreen(
                rayOrigin: rayOrigin,
                rayDir: simd_normalize(missArcPt - rayOrigin),
                spec: spec,
                modelMatrix: model
            ) == nil,
            "curved miss outside horizontal arc"
        )
        check(
            SpatialMath.raycastScreen(
                rayOrigin: rayOrigin,
                rayDir: simd_normalize(SIMD3<Float>(0, 1.0, -2.0)),
                spec: spec,
                modelMatrix: model
            ) == nil,
            "curved miss above vertical bounds"
        )
        check(
            SpatialMath.raycastScreen(
                rayOrigin: rayOrigin,
                rayDir: SIMD3<Float>(0, 0, 1),
                spec: spec,
                modelMatrix: model
            ) == nil,
            "curved miss pointing away (+Z)"
        )
        check(
            SpatialMath.raycastScreen(
                rayOrigin: rayOrigin,
                rayDir: SIMD3<Float>(0, 1, 0),
                spec: spec,
                modelMatrix: model
            ) == nil,
            "curved miss parallel to cylinder axis"
        )
    }
}
