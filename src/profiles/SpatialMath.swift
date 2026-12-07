import Foundation
import simd

public struct RayHit: Equatable, Sendable {
    public let specID: String
    public let worldPoint: SIMD3<Float>
    public let uv: SIMD2<Float>
    public let distanceM: Float

    public init(specID: String, worldPoint: SIMD3<Float>, uv: SIMD2<Float>, distanceM: Float) {
        self.specID = specID
        self.worldPoint = worldPoint
        self.uv = uv
        self.distanceM = distanceM
    }
}

public enum SpatialMath {
    public static func degreesToRadians(_ deg: Float) -> Float {
        deg * (.pi / 180.0)
    }

    public static func radiansToDegrees(_ rad: Float) -> Float {
        rad * (180.0 / .pi)
    }

    public static func translationMatrix(_ t: SIMD3<Float>) -> simd_float4x4 {
        var m = matrix_identity_float4x4
        m.columns.3 = SIMD4<Float>(t.x, t.y, t.z, 1.0)
        return m
    }

    public static func rotationMatrix(eulerDeg: SIMD3<Float>) -> simd_float4x4 {
        let yaw = degreesToRadians(eulerDeg.x)
        let pitch = degreesToRadians(eulerDeg.y)
        let roll = degreesToRadians(eulerDeg.z)
        let qY = simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0))
        let qX = simd_quatf(angle: pitch, axis: SIMD3<Float>(1, 0, 0))
        let qZ = simd_quatf(angle: roll, axis: SIMD3<Float>(0, 0, 1))
        return simd_float4x4(qY * qX * qZ)
    }

    /// Extracts `(yaw, pitch, roll)` in degrees matching `rotationMatrix(eulerDeg:)` (`Ry * Rx * Rz`).
    public static func eulerDeg(from matrix: simd_float4x4) -> SIMD3<Float> {
        let sinPitch = min(max(-matrix.columns.2.y, -1.0), 1.0)
        let pitch = asin(sinPitch)
        let cosPitch = cos(pitch)

        let yaw: Float
        let roll: Float
        if abs(cosPitch) > 1e-5 {
            yaw = atan2(matrix.columns.2.x, matrix.columns.2.z)
            roll = atan2(matrix.columns.0.y, matrix.columns.1.y)
        } else {
            yaw = atan2(-matrix.columns.0.z, matrix.columns.0.x)
            roll = 0.0
        }

        return SIMD3<Float>(
            radiansToDegrees(yaw),
            radiansToDegrees(pitch),
            radiansToDegrees(roll)
        )
    }

    /// Extracts a level-horizon yaw-only quaternion around world `+Y`, discarding pitch and roll.
    public static func yawOnly(_ quat: simd_quatf) -> simd_quatf {
        let normalized = simd_normalize(quat)
        let fwd = normalized.act(SIMD3<Float>(0, 0, -1))
        let horizLenSq = fwd.x * fwd.x + fwd.z * fwd.z
        let yawRad: Float
        if horizLenSq > 1e-8 {
            yawRad = atan2(-fwd.x, -fwd.z)
        } else {
            let right = normalized.act(SIMD3<Float>(1, 0, 0))
            yawRad = atan2(-right.z, right.x)
        }
        return simd_normalize(simd_quatf(angle: yawRad, axis: SIMD3<Float>(0, 1, 0)))
    }

    /// Builds a level-horizon Workspace Anchor matrix from head orientation & optional 6DoF position.
    public static func levelHorizonAnchorMatrix(
        headQuat: simd_quatf,
        headPos: SIMD3<Float>,
        usePosition: Bool
    ) -> simd_float4x4 {
        let anchorQuat = yawOnly(headQuat)
        let anchorPos = usePosition ? headPos : SIMD3<Float>(0, 0, 0)
        return translationMatrix(anchorPos) * simd_float4x4(anchorQuat)
    }

    /// Builds a level-horizon Workspace Anchor matrix directly from a pose snapshot.
    public static func levelHorizonAnchorMatrix(
        from pose: svd_pose_snapshot_t,
        usePosition: Bool
    ) -> simd_float4x4 {
        let headQuat = simd_quatf(ix: pose.qx, iy: pose.qy, iz: pose.qz, r: pose.qw)
        let headPos = SIMD3<Float>(pose.pos_x_m, pose.pos_y_m, pose.pos_z_m)
        return levelHorizonAnchorMatrix(
            headQuat: headQuat,
            headPos: headPos,
            usePosition: usePosition
        )
    }

    /// Short gyro-lead quaternion prediction: q_pred = q * exp(0.5 * omega * dt).
    public static func predictOrientation(
        quat: simd_quatf,
        gyroDps: SIMD3<Float>,
        leadSec: Float
    ) -> simd_quatf {
        guard leadSec > 0.0 else {
            return simd_normalize(quat)
        }
        let omegaRad = gyroDps * (.pi / 180.0)
        let angle = simd_length(omegaRad) * leadSec
        guard angle > 1e-6 else {
            return simd_normalize(quat)
        }
        let axis = omegaRad / simd_length(omegaRad)
        let delta = simd_quatf(angle: angle, axis: axis)
        return simd_normalize(quat * delta)
    }

    /// Right-handed perspective projection for Metal NDC depth [0, 1] looking down -Z.
    public static func perspectiveMatrix(
        diagonalFovDeg: Float,
        aspect: Float,
        nearZ: Float,
        farZ: Float
    ) -> simd_float4x4 {
        let safeAspect = max(aspect, 0.1)
        let safeDiag = min(max(diagonalFovDeg, 10.0), 150.0)
        let tanHalfDiag = tan(degreesToRadians(safeDiag) * 0.5)
        let tanHalfVert = tanHalfDiag / sqrt(1.0 + safeAspect * safeAspect)
        let yScale = 1.0 / max(tanHalfVert, 1e-5)
        let xScale = yScale / safeAspect
        let zRange = max(farZ - nearZ, 1e-4)
        let zScale = -(farZ / zRange)
        let wzScale = -(farZ * nearZ) / zRange

        return simd_float4x4(
            columns: (
                SIMD4<Float>(xScale, 0, 0, 0),
                SIMD4<Float>(0, yScale, 0, 0),
                SIMD4<Float>(0, 0, zScale, -1),
                SIMD4<Float>(0, 0, wzScale, 0)
            )
        )
    }

    public static func anchorMatrix(from pose: svd_pose_snapshot_t) -> simd_float4x4 {
        let q = simd_normalize(
            simd_quatf(
                ix: pose.anchor_qx,
                iy: pose.anchor_qy,
                iz: pose.anchor_qz,
                r: pose.anchor_qw
            )
        )
        let rot = simd_float4x4(q)
        let trans = translationMatrix(
            SIMD3<Float>(pose.anchor_x_m, pose.anchor_y_m, pose.anchor_z_m))
        return trans * rot
    }

    public static func viewMatrix(
        from pose: svd_pose_snapshot_t,
        leadSec: Float
    ) -> simd_float4x4 {
        let rawQ = simd_quatf(ix: pose.qx, iy: pose.qy, iz: pose.qz, r: pose.qw)
        let gyro = SIMD3<Float>(pose.gyro_x_dps, pose.gyro_y_dps, pose.gyro_z_dps)
        let q = predictOrientation(quat: rawQ, gyroDps: gyro, leadSec: leadSec)
        let headPos = SIMD3<Float>(pose.pos_x_m, pose.pos_y_m, pose.pos_z_m)
        let invRot = simd_float4x4(q.inverse)
        let invTrans = translationMatrix(-headPos)
        return invRot * invTrans
    }

    public static func screenModelMatrix(
        spec: VirtualScreenSpec,
        anchor: simd_float4x4,
        zoomScale: Float
    ) -> simd_float4x4 {
        let clampedZoom = min(max(zoomScale, 0.35), 2.5)
        let scaledPos = spec.anchorPositionSIMD * clampedZoom
        let localTrans = translationMatrix(scaledPos)
        let localRot = rotationMatrix(eulerDeg: spec.anchorEulerDegSIMD)
        return anchor * localTrans * localRot
    }

    /// Converts a screen's world-space transform back into Workspace Anchor-relative position & Euler angles.
    public static func worldPoseToAnchorRelative(
        worldMatrix: simd_float4x4,
        anchor: simd_float4x4,
        zoomScale: Float = 1.0
    ) -> (pos: SIMD3<Float>, eulerDeg: SIMD3<Float>) {
        let clampedZoom = min(max(zoomScale, 0.35), 2.5)
        let localMatrix = anchor.inverse * worldMatrix
        let scaledPos = SIMD3<Float>(
            localMatrix.columns.3.x,
            localMatrix.columns.3.y,
            localMatrix.columns.3.z
        )
        let pos = scaledPos / clampedZoom
        let euler = eulerDeg(from: localMatrix)
        return (pos: pos, eulerDeg: euler)
    }

    /// Ray intersection against a flat (`curveRadiusM <= 0`) or cylindrical curved screen mesh.
    public static func raycastScreen(
        rayOrigin: SIMD3<Float>,
        rayDir: SIMD3<Float>,
        spec: VirtualScreenSpec,
        modelMatrix: simd_float4x4
    ) -> RayHit? {
        let invModel = modelMatrix.inverse
        let localOrigin4 = invModel * SIMD4<Float>(rayOrigin, 1.0)
        let localDir4 = invModel * SIMD4<Float>(rayDir, 0.0)
        let o = SIMD3<Float>(localOrigin4.x, localOrigin4.y, localOrigin4.z)
        let d = SIMD3<Float>(localDir4.x, localDir4.y, localDir4.z)

        let safeWidth = max(spec.widthM, 0.05)
        let safeHeight = max(spec.heightM, 0.05)
        let halfH = safeHeight * 0.5

        if spec.curveRadiusM > 0.0 {
            let minRadius = safeWidth / (1.8 * .pi)
            let radius = max(spec.curveRadiusM, minRadius)
            let halfTheta = 0.5 * (safeWidth / radius)

            // Cylinder axis at (0, y, +radius). Solve (ox + t*dx)^2 + (oz - R + t*dz)^2 = R^2.
            let oz = o.z - radius
            let a = d.x * d.x + d.z * d.z
            guard a > 1e-8 else { return nil }
            let b = 2.0 * (o.x * d.x + oz * d.z)
            let c = o.x * o.x + oz * oz - radius * radius
            let disc = b * b - 4.0 * a * c
            guard disc >= 0.0 else { return nil }

            let sqrtDisc = sqrt(disc)
            let candidates = [(-b - sqrtDisc) / (2.0 * a), (-b + sqrtDisc) / (2.0 * a)]
            var bestHit: RayHit?
            for t in candidates where t > 1e-4 {
                let hitLocal = o + d * t
                guard abs(hitLocal.y) <= halfH else { continue }
                let theta = atan2(hitLocal.x, radius - hitLocal.z)
                guard abs(theta) <= halfTheta else { continue }

                let u = (theta / (2.0 * halfTheta)) + 0.5
                let v = 0.5 - (hitLocal.y / safeHeight)
                let worldPt4 = modelMatrix * SIMD4<Float>(hitLocal, 1.0)
                let worldPt = SIMD3<Float>(worldPt4.x, worldPt4.y, worldPt4.z)
                let dist = simd_length(worldPt - rayOrigin)
                if bestHit == nil || dist < (bestHit?.distanceM ?? .greatestFiniteMagnitude) {
                    bestHit = RayHit(
                        specID: spec.id,
                        worldPoint: worldPt,
                        uv: SIMD2<Float>(u, v),
                        distanceM: dist
                    )
                }
            }
            return bestHit
        }

        guard abs(d.z) > 1e-6 else { return nil }
        let t = -o.z / d.z
        guard t > 0.0 else { return nil }

        let hitLocal = o + d * t
        let halfW = safeWidth * 0.5
        guard abs(hitLocal.x) <= halfW && abs(hitLocal.y) <= halfH else {
            return nil
        }

        let u = (hitLocal.x / safeWidth) + 0.5
        let v = 0.5 - (hitLocal.y / safeHeight)
        let worldPt4 = modelMatrix * SIMD4<Float>(hitLocal, 1.0)
        let worldPt = SIMD3<Float>(worldPt4.x, worldPt4.y, worldPt4.z)
        return RayHit(
            specID: spec.id,
            worldPoint: worldPt,
            uv: SIMD2<Float>(u, v),
            distanceM: simd_length(worldPt - rayOrigin)
        )
    }
}
