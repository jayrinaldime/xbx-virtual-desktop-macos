import Foundation
import simd

public protocol PoseProviding: AnyObject {
    func currentPoseSnapshot() -> svd_pose_snapshot_t
}

public protocol GazeRaycasting: AnyObject {
    func raycastCurrentGaze() -> RayHit?
    func updateProfile(_ profile: WorkspaceProfile)
    func setArrangeHighlight(selectedSpecID: String?, active: Bool)
}

public final class TrackerPoseProvider: PoseProviding {
    private let tracker: OpaquePointer

    public init(tracker: OpaquePointer) {
        self.tracker = tracker
    }

    public func currentPoseSnapshot() -> svd_pose_snapshot_t {
        var pose = svd_pose_snapshot_t()
        svd_tracker_get_pose(tracker, &pose)
        return pose
    }
}

/// Pure deterministic 3D manipulation math for Arrange Mode (offline unit-testable).
public enum ScreenManipulationMath {
    public static let minDistanceM: Float = 0.60
    public static let maxDistanceM: Float = 4.50
    public static let minWidthM: Float = 0.40
    public static let maxWidthM: Float = 3.20
    public static let minCurveRadiusM: Float = 0.80
    public static let maxCurveRadiusM: Float = 5.00
    public static let defaultEdgeSnapThresholdM: Float = 0.06

    public static func headWorldMatrix(from pose: svd_pose_snapshot_t) -> simd_float4x4 {
        let q = simd_normalize(simd_quatf(ix: pose.qx, iy: pose.qy, iz: pose.qz, r: pose.qw))
        let pos = SIMD3<Float>(pose.pos_x_m, pose.pos_y_m, pose.pos_z_m)
        return SpatialMath.translationMatrix(pos) * simd_float4x4(q)
    }

    /// Computes Euler angles `(yaw, pitch, 0)` in degrees so the screen's `+Z` front normal
    /// points directly toward the Workspace Anchor origin `(0, 0, 0)`.
    public static func autoFaceEulerDeg(anchorPos: SIMD3<Float>) -> SIMD3<Float> {
        let toUser = -anchorPos
        let horiz = sqrt(toUser.x * toUser.x + toUser.z * toUser.z)
        guard horiz > 1e-5 || abs(toUser.y) > 1e-5 else {
            return SIMD3<Float>(0, 0, 0)
        }
        let yawRad = atan2(toUser.x, toUser.z)
        let pitchRad = atan2(-toUser.y, max(horiz, 1e-5))
        return SIMD3<Float>(
            SpatialMath.radiansToDegrees(yawRad),
            SpatialMath.radiansToDegrees(pitchRad),
            0.0
        )
    }

    /// Clamps radial distance from anchor origin while preserving direction.
    public static func clampAnchorDistance(_ pos: SIMD3<Float>) -> SIMD3<Float> {
        let dist = simd_length(pos)
        if dist < 1e-5 {
            return SIMD3<Float>(0, 0, -minDistanceM)
        }
        let clamped = min(max(dist, minDistanceM), maxDistanceM)
        return (pos / dist) * clamped
    }

    /// Adjusts radial distance by `deltaM` (positive = farther, negative = closer).
    public static func adjustDistance(_ pos: SIMD3<Float>, deltaM: Float) -> SIMD3<Float> {
        let dist = simd_length(pos)
        let dir = dist > 1e-5 ? (pos / dist) : SIMD3<Float>(0, 0, -1)
        let nextDist = min(max(dist + deltaM, minDistanceM), maxDistanceM)
        return dir * nextDist
    }

    /// Adjusts physical screen width in meters within safe bounds.
    public static func adjustWidth(_ widthM: Float, deltaM: Float) -> Float {
        min(max(widthM + deltaM, minWidthM), maxWidthM)
    }

    /// Adjusts cylindrical curvature radius. `0` represents a flat display; scrolling past
    /// `maxCurveRadiusM` flattens back to `0`, and scrolling inward from `0` starts at `maxCurveRadiusM`.
    public static func adjustCurveRadius(_ radiusM: Float, deltaM: Float) -> Float {
        if abs(deltaM) < 1e-6 {
            return radiusM
        }
        if radiusM <= 0.0 {
            if deltaM < 0.0 {
                return min(max(maxCurveRadiusM + deltaM, minCurveRadiusM), maxCurveRadiusM)
            }
            return 0.0
        }
        let candidate = radiusM + deltaM
        if candidate > maxCurveRadiusM {
            return 0.0
        }
        return max(candidate, minCurveRadiusM)
    }

    /// Snaps a screen's bounding edges flush against nearby sibling screens within `thresholdM`.
    public static func applyEdgeSnap(
        spec: VirtualScreenSpec,
        siblings: [VirtualScreenSpec],
        thresholdM: Float = defaultEdgeSnapThresholdM
    ) -> SIMD3<Float> {
        var pos = spec.anchorPositionSIMD
        let halfW = spec.widthM * 0.5
        let halfH = spec.heightM * 0.5
        let depthTolerance: Float = 0.35

        var snappedX = false
        var snappedY = false

        for other in siblings where other.id != spec.id {
            let op = other.anchorPositionSIMD
            let oHalfW = other.widthM * 0.5
            let oHalfH = other.heightM * 0.5
            guard abs(pos.z - op.z) <= depthTolerance else { continue }

            // Horizontal edge snap (left/right flush) when vertically overlapping.
            if !snappedX && abs(pos.y - op.y) <= (halfH + oHalfH + thresholdM) {
                let rightToLeft = (pos.x + halfW) - (op.x - oHalfW)
                let leftToRight = (pos.x - halfW) - (op.x + oHalfW)

                if abs(rightToLeft) <= thresholdM {
                    pos.x = op.x - (oHalfW + halfW)
                    snappedX = true
                } else if abs(leftToRight) <= thresholdM {
                    pos.x = op.x + (oHalfW + halfW)
                    snappedX = true
                }

                if snappedX {
                    if abs(pos.y - op.y) <= thresholdM {
                        pos.y = op.y
                        snappedY = true
                    }
                    if abs(pos.z - op.z) <= thresholdM {
                        pos.z = op.z
                    }
                }
            }

            // Vertical edge snap (top/bottom flush) when horizontally overlapping.
            if !snappedY && abs(pos.x - op.x) <= (halfW + oHalfW + thresholdM) {
                let bottomToTop = (pos.y - halfH) - (op.y + oHalfH)
                let topToBottom = (pos.y + halfH) - (op.y - oHalfH)

                if abs(bottomToTop) <= thresholdM {
                    pos.y = op.y + (oHalfH + halfH)
                    snappedY = true
                } else if abs(topToBottom) <= thresholdM {
                    pos.y = op.y - (oHalfH + halfH)
                    snappedY = true
                }

                if snappedY {
                    if !snappedX && abs(pos.x - op.x) <= thresholdM {
                        pos.x = op.x
                        snappedX = true
                    }
                    if abs(pos.z - op.z) <= thresholdM {
                        pos.z = op.z
                    }
                }
            }
        }

        return pos
    }
}

/// Layer 3 interactive Arrange Mode controller: 3D Grab (Head-Carry), Mouse Drag,
/// Scroll modifiers (distance/width/curvature), Auto-Face, 3D Edge Snap, and Drop/Anchor.
public final class ScreenManipulator {
    public private(set) var isArrangeModeActive: Bool = false
    public private(set) var grabbedSpecID: String?
    public private(set) var currentProfile: WorkspaceProfile?

    public var edgeSnapEnabled: Bool = true
    public var edgeSnapThresholdM: Float = ScreenManipulationMath.defaultEdgeSnapThresholdM

    public var onScreenPosePreview: ((WorkspaceProfile) -> Void)?
    public var onScreenAnchored: ((WorkspaceProfile) -> Void)?

    private let poseProvider: PoseProviding
    private let renderer: GazeRaycasting
    private var headToScreenMatrix: simd_float4x4?

    public convenience init(tracker: OpaquePointer, renderer: SpatialRenderer) {
        self.init(poseProvider: TrackerPoseProvider(tracker: tracker), renderer: renderer)
    }

    public init(poseProvider: PoseProviding, renderer: GazeRaycasting) {
        self.poseProvider = poseProvider
        self.renderer = renderer
    }

    public func setArrangeMode(_ enabled: Bool, profile: WorkspaceProfile) {
        isArrangeModeActive = enabled
        currentProfile = profile
        if !enabled {
            grabbedSpecID = nil
            headToScreenMatrix = nil
        }
        renderer.setArrangeHighlight(selectedSpecID: grabbedSpecID, active: enabled)
    }

    /// Grabs the currently gazed virtual monitor if Arrange Mode is active and it is not locked.
    @discardableResult
    public func beginGrabGazedScreen() -> String? {
        guard isArrangeModeActive, let profile = currentProfile else { return nil }
        guard let hit = renderer.raycastCurrentGaze() else { return nil }
        guard let spec = profile.displays.first(where: { $0.id == hit.specID }) else { return nil }
        guard !spec.anchorLocked else { return nil }

        let pose = poseProvider.currentPoseSnapshot()
        let anchor = SpatialMath.anchorMatrix(from: pose)
        let headWorld = ScreenManipulationMath.headWorldMatrix(from: pose)
        let screenWorld = SpatialMath.screenModelMatrix(
            spec: spec,
            anchor: anchor,
            zoomScale: profile.workspaceZoomScale
        )

        headToScreenMatrix = headWorld.inverse * screenWorld
        grabbedSpecID = spec.id
        renderer.setArrangeHighlight(selectedSpecID: spec.id, active: true)
        return spec.id
    }

    /// Updates the grabbed screen's pose smoothly in head space during Head-Carry.
    public func updateHeadCarryTick() {
        guard isArrangeModeActive,
            let specID = grabbedSpecID,
            let headToScreen = headToScreenMatrix,
            var profile = currentProfile,
            let index = profile.displays.firstIndex(where: { $0.id == specID })
        else {
            return
        }

        let pose = poseProvider.currentPoseSnapshot()
        let anchor = SpatialMath.anchorMatrix(from: pose)
        let headWorld = ScreenManipulationMath.headWorldMatrix(from: pose)
        let newWorld = headWorld * headToScreen

        let relative = SpatialMath.worldPoseToAnchorRelative(
            worldMatrix: newWorld,
            anchor: anchor,
            zoomScale: profile.workspaceZoomScale
        )
        var spec = profile.displays[index]
        let clampedPos = ScreenManipulationMath.clampAnchorDistance(relative.pos)
        spec.anchorPosM = [clampedPos.x, clampedPos.y, clampedPos.z]

        if spec.autoFaceUser {
            let faceEuler = ScreenManipulationMath.autoFaceEulerDeg(anchorPos: clampedPos)
            spec.anchorEulerDeg = [faceEuler.x, faceEuler.y, faceEuler.z]
        } else {
            spec.anchorEulerDeg = [relative.eulerDeg.x, relative.eulerDeg.y, relative.eulerDeg.z]
        }

        if edgeSnapEnabled {
            let snapped = ScreenManipulationMath.applyEdgeSnap(
                spec: spec,
                siblings: profile.displays,
                thresholdM: edgeSnapThresholdM
            )
            spec.anchorPosM = [snapped.x, snapped.y, snapped.z]
            if spec.autoFaceUser {
                let faceEuler = ScreenManipulationMath.autoFaceEulerDeg(anchorPos: snapped)
                spec.anchorEulerDeg = [faceEuler.x, faceEuler.y, faceEuler.z]
            }
        }

        profile.displays[index] = spec
        currentProfile = profile
        renderer.updateProfile(profile)
        onScreenPosePreview?(profile)
    }

    /// Fine 3D azimuth / elevation positioning via mouse drag deltas (pixels).
    public func handleMouseDrag(dx: Float, dy: Float) {
        guard isArrangeModeActive,
            let specID = grabbedSpecID,
            var profile = currentProfile,
            let index = profile.displays.firstIndex(where: { $0.id == specID })
        else {
            return
        }

        var spec = profile.displays[index]
        let sensitivityDegPerPx: Float = 0.15
        let yawRad = SpatialMath.degreesToRadians(-dx * sensitivityDegPerPx)
        let pitchRad = SpatialMath.degreesToRadians(-dy * sensitivityDegPerPx)

        let qYaw = simd_quatf(angle: yawRad, axis: SIMD3<Float>(0, 1, 0))
        let qPitch = simd_quatf(angle: pitchRad, axis: SIMD3<Float>(1, 0, 0))
        let rotatedPos = (qYaw * qPitch).act(spec.anchorPositionSIMD)
        let clampedPos = ScreenManipulationMath.clampAnchorDistance(rotatedPos)

        spec.anchorPosM = [clampedPos.x, clampedPos.y, clampedPos.z]
        if spec.autoFaceUser {
            let faceEuler = ScreenManipulationMath.autoFaceEulerDeg(anchorPos: clampedPos)
            spec.anchorEulerDeg = [faceEuler.x, faceEuler.y, faceEuler.z]
        }

        profile.displays[index] = spec
        currentProfile = profile
        syncHeadCarryOffset(for: spec, in: profile)
        renderer.updateProfile(profile)
        onScreenPosePreview?(profile)
    }

    /// Scroll modifiers while grabbing a screen:
    /// - Plain scroll: radial distance `Z`
    /// - Shift + Scroll: physical width (`widthM`)
    /// - Option + Scroll: cylindrical curvature radius (`curveRadiusM`)
    public func handleScroll(deltaY: Float, shift: Bool, option: Bool) {
        guard isArrangeModeActive,
            let specID = grabbedSpecID,
            var profile = currentProfile,
            let index = profile.displays.firstIndex(where: { $0.id == specID })
        else {
            return
        }

        var spec = profile.displays[index]
        if shift {
            spec.widthM = ScreenManipulationMath.adjustWidth(spec.widthM, deltaM: deltaY * 0.04)
        } else if option {
            spec.curveRadiusM = ScreenManipulationMath.adjustCurveRadius(
                spec.curveRadiusM,
                deltaM: -deltaY * 0.12
            )
        } else {
            let nextPos = ScreenManipulationMath.adjustDistance(
                spec.anchorPositionSIMD,
                deltaM: -deltaY * 0.06
            )
            spec.anchorPosM = [nextPos.x, nextPos.y, nextPos.z]
        }

        profile.displays[index] = spec
        currentProfile = profile
        syncHeadCarryOffset(for: spec, in: profile)
        renderer.updateProfile(profile)
        onScreenPosePreview?(profile)
    }

    /// Pushes/pulls the currently grabbed screen along its radial axis (used by XREAL +/- click in Arrange Mode).
    public func adjustGrabbedDistance(deltaM: Float) {
        guard isArrangeModeActive,
            let specID = grabbedSpecID,
            var profile = currentProfile,
            let index = profile.displays.firstIndex(where: { $0.id == specID })
        else {
            return
        }

        var spec = profile.displays[index]
        let nextPos = ScreenManipulationMath.adjustDistance(spec.anchorPositionSIMD, deltaM: deltaM)
        spec.anchorPosM = [nextPos.x, nextPos.y, nextPos.z]
        profile.displays[index] = spec
        currentProfile = profile
        syncHeadCarryOffset(for: spec, in: profile)
        renderer.updateProfile(profile)
        onScreenPosePreview?(profile)
    }

    /// Drops the grabbed monitor, applies final Auto-Face + Edge Snap, and fires `onScreenAnchored`.
    public func endGrabAndAnchor() {
        guard let specID = grabbedSpecID,
            var profile = currentProfile,
            let index = profile.displays.firstIndex(where: { $0.id == specID })
        else {
            grabbedSpecID = nil
            headToScreenMatrix = nil
            renderer.setArrangeHighlight(selectedSpecID: nil, active: isArrangeModeActive)
            return
        }

        var spec = profile.displays[index]
        if edgeSnapEnabled {
            let snapped = ScreenManipulationMath.applyEdgeSnap(
                spec: spec,
                siblings: profile.displays,
                thresholdM: edgeSnapThresholdM
            )
            spec.anchorPosM = [snapped.x, snapped.y, snapped.z]
        }
        if spec.autoFaceUser {
            let faceEuler = ScreenManipulationMath.autoFaceEulerDeg(
                anchorPos: spec.anchorPositionSIMD
            )
            spec.anchorEulerDeg = [faceEuler.x, faceEuler.y, faceEuler.z]
        }

        profile.displays[index] = spec
        currentProfile = profile
        grabbedSpecID = nil
        headToScreenMatrix = nil

        renderer.updateProfile(profile)
        renderer.setArrangeHighlight(selectedSpecID: nil, active: isArrangeModeActive)
        onScreenAnchored?(profile)
    }

    /// Moves a screen directly in front of the user's current head gaze ray ("Place Where I'm Looking").
    public func placeScreenAtCurrentGaze(specID: String, distanceM: Float? = nil) {
        guard var profile = currentProfile,
            let index = profile.displays.firstIndex(where: { $0.id == specID })
        else {
            return
        }

        var spec = profile.displays[index]
        let pose = poseProvider.currentPoseSnapshot()
        let anchor = SpatialMath.anchorMatrix(from: pose)
        let headQuat = simd_normalize(
            simd_quatf(ix: pose.qx, iy: pose.qy, iz: pose.qz, r: pose.qw)
        )
        let headPos = SIMD3<Float>(pose.pos_x_m, pose.pos_y_m, pose.pos_z_m)
        let gazeDir = simd_normalize(headQuat.act(SIMD3<Float>(0, 0, -1)))

        let currentDist = simd_length(spec.anchorPositionSIMD)
        let targetDist = min(
            max(
                distanceM ?? (currentDist > 0.1 ? currentDist : 1.65),
                ScreenManipulationMath.minDistanceM),
            ScreenManipulationMath.maxDistanceM
        )
        let worldPos = headPos + gazeDir * targetDist
        let levelHeadQuat = SpatialMath.yawOnly(headQuat)
        let worldMatrix = SpatialMath.translationMatrix(worldPos) * simd_float4x4(levelHeadQuat)

        let relative = SpatialMath.worldPoseToAnchorRelative(
            worldMatrix: worldMatrix,
            anchor: anchor,
            zoomScale: profile.workspaceZoomScale
        )
        let clampedPos = ScreenManipulationMath.clampAnchorDistance(relative.pos)
        spec.anchorPosM = [clampedPos.x, clampedPos.y, clampedPos.z]

        if spec.autoFaceUser {
            let faceEuler = ScreenManipulationMath.autoFaceEulerDeg(anchorPos: clampedPos)
            spec.anchorEulerDeg = [faceEuler.x, faceEuler.y, faceEuler.z]
        } else {
            spec.anchorEulerDeg = [relative.eulerDeg.x, relative.eulerDeg.y, relative.eulerDeg.z]
        }

        profile.displays[index] = spec
        currentProfile = profile
        renderer.updateProfile(profile)
        onScreenAnchored?(profile)
    }

    private func syncHeadCarryOffset(for spec: VirtualScreenSpec, in profile: WorkspaceProfile) {
        let pose = poseProvider.currentPoseSnapshot()
        let anchor = SpatialMath.anchorMatrix(from: pose)
        let headWorld = ScreenManipulationMath.headWorldMatrix(from: pose)
        let screenWorld = SpatialMath.screenModelMatrix(
            spec: spec,
            anchor: anchor,
            zoomScale: profile.workspaceZoomScale
        )
        headToScreenMatrix = headWorld.inverse * screenWorld
    }
}
