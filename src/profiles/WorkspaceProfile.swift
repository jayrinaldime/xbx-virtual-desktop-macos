import CoreGraphics
import Foundation
import simd

public enum DisplayMode: String, Codable, Sendable {
    case mixed
    case virtualOnly = "virtual_only"
}

public enum TrackingMode: String, Codable, Sendable {
    case threeDoF = "3dof"
    case hybridSixDoF = "hybrid_6dof"
}

public struct Layout2DHint: Codable, Equatable, Sendable {
    public var relation: String
    public var target: String

    public init(relation: String, target: String) {
        self.relation = relation
        self.target = target
    }
}

public struct VirtualScreenSpec: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var label: String
    public var logicalWidth: UInt32
    public var logicalHeight: UInt32
    public var hiDPI: Bool
    public var refreshHz: Double
    public var widthM: Float
    public var curveRadiusM: Float
    public var anchorPosM: [Float]
    public var anchorEulerDeg: [Float]
    public var autoFaceUser: Bool
    public var anchorLocked: Bool
    public var layout2DHint: Layout2DHint?

    enum CodingKeys: String, CodingKey {
        case id
        case label
        case logicalWidth = "logical_width"
        case logicalHeight = "logical_height"
        case hiDPI = "hidpi"
        case refreshHz = "refresh_hz"
        case widthM = "width_m"
        case curveRadiusM = "curve_radius_m"
        case anchorPosM = "anchor_pos_m"
        case anchorEulerDeg = "anchor_euler_deg"
        case autoFaceUser = "auto_face_user"
        case anchorLocked = "anchor_locked"
        case layout2DHint = "layout_2d_hint"
    }

    public init(
        id: String,
        label: String,
        logicalWidth: UInt32 = 1920,
        logicalHeight: UInt32 = 1080,
        hiDPI: Bool = true,
        refreshHz: Double = 60.0,
        widthM: Float = 1.25,
        curveRadiusM: Float = 0.0,
        anchorPosM: [Float] = [0.0, 0.20, -1.60],
        anchorEulerDeg: [Float] = [0.0, 0.0, 0.0],
        autoFaceUser: Bool = true,
        anchorLocked: Bool = false,
        layout2DHint: Layout2DHint? = nil
    ) {
        self.id = id
        self.label = label
        self.logicalWidth = logicalWidth
        self.logicalHeight = logicalHeight
        self.hiDPI = hiDPI
        self.refreshHz = refreshHz
        self.widthM = widthM
        self.curveRadiusM = curveRadiusM
        self.anchorPosM = anchorPosM
        self.anchorEulerDeg = anchorEulerDeg
        self.autoFaceUser = autoFaceUser
        self.anchorLocked = anchorLocked
        self.layout2DHint = layout2DHint
    }

    public var aspectRatio: Float {
        let h = max(Float(logicalHeight), 1.0)
        return Float(logicalWidth) / h
    }

    public var heightM: Float {
        widthM / max(aspectRatio, 0.1)
    }

    public var anchorPositionSIMD: SIMD3<Float> {
        let x = anchorPosM.count > 0 ? anchorPosM[0] : 0.0
        let y = anchorPosM.count > 1 ? anchorPosM[1] : 0.0
        let z = anchorPosM.count > 2 ? anchorPosM[2] : -1.6
        return SIMD3<Float>(x, y, z)
    }

    public var anchorEulerDegSIMD: SIMD3<Float> {
        let yaw = anchorEulerDeg.count > 0 ? anchorEulerDeg[0] : 0.0
        let pitch = anchorEulerDeg.count > 1 ? anchorEulerDeg[1] : 0.0
        let roll = anchorEulerDeg.count > 2 ? anchorEulerDeg[2] : 0.0
        return SIMD3<Float>(yaw, pitch, roll)
    }
}

public struct WorkspaceProfile: Codable, Equatable, Sendable {
    public var name: String
    public var displayMode: DisplayMode
    public var trackingMode: TrackingMode
    public var primaryVirtualDisplayID: String?
    public var workspaceZoomScale: Float
    public var displays: [VirtualScreenSpec]

    enum CodingKeys: String, CodingKey {
        case name
        case displayMode = "display_mode"
        case trackingMode = "tracking_mode"
        case primaryVirtualDisplayID = "primary_virtual_display_id"
        case workspaceZoomScale = "workspace_zoom_scale"
        case displays
    }

    public init(
        name: String,
        displayMode: DisplayMode = .mixed,
        trackingMode: TrackingMode = .threeDoF,
        primaryVirtualDisplayID: String? = nil,
        workspaceZoomScale: Float = 1.0,
        displays: [VirtualScreenSpec]
    ) {
        self.name = name
        self.displayMode = displayMode
        self.trackingMode = trackingMode
        self.primaryVirtualDisplayID = primaryVirtualDisplayID
        self.workspaceZoomScale = workspaceZoomScale
        self.displays = displays
    }

    public static func prototypeSingleScreen() -> WorkspaceProfile {
        WorkspaceProfile(
            name: "prototype_single",
            displayMode: .mixed,
            trackingMode: .threeDoF,
            primaryVirtualDisplayID: nil,
            workspaceZoomScale: 1.0,
            displays: [
                VirtualScreenSpec(
                    id: "virtual_main",
                    label: "Virtual 1080p",
                    logicalWidth: 1920,
                    logicalHeight: 1080,
                    hiDPI: true,
                    refreshHz: 60.0,
                    widthM: 1.25,
                    curveRadiusM: 0.0,
                    anchorPosM: [0.0, 0.22, -1.60],
                    anchorEulerDeg: [0.0, -4.0, 0.0],
                    autoFaceUser: true,
                    anchorLocked: false,
                    layout2DHint: Layout2DHint(relation: "above", target: "physical_main")
                )
            ]
        )
    }

    /// Mixed Mode preset: 21:9 Curved Widescreen above MacBook + 9:16 Portrait to the right.
    public static func mixedCurvedAndPortrait() -> WorkspaceProfile {
        WorkspaceProfile(
            name: "mixed_curved_portrait",
            displayMode: .mixed,
            trackingMode: .threeDoF,
            primaryVirtualDisplayID: nil,
            workspaceZoomScale: 1.0,
            displays: [
                VirtualScreenSpec(
                    id: "curved_main",
                    label: "Curved Widescreen",
                    logicalWidth: 2560,
                    logicalHeight: 1080,
                    hiDPI: true,
                    refreshHz: 60.0,
                    widthM: 1.65,
                    curveRadiusM: 2.0,
                    anchorPosM: [0.0, 0.30, -1.75],
                    anchorEulerDeg: [0.0, -4.0, 0.0],
                    autoFaceUser: true,
                    anchorLocked: false,
                    layout2DHint: Layout2DHint(relation: "above", target: "physical_main")
                ),
                VirtualScreenSpec(
                    id: "portrait_right",
                    label: "Portrait Docs",
                    logicalWidth: 900,
                    logicalHeight: 1600,
                    hiDPI: true,
                    refreshHz: 60.0,
                    widthM: 0.62,
                    curveRadiusM: 0.0,
                    anchorPosM: [1.18, 0.25, -1.55],
                    anchorEulerDeg: [-24.0, -2.0, 0.0],
                    autoFaceUser: true,
                    anchorLocked: false,
                    layout2DHint: Layout2DHint(relation: "right_of", target: "curved_main")
                ),
            ]
        )
    }

    /// Virtual-Only Mode preset: Curved Widescreen as primary (0,0) + Portrait to the right.
    public static func virtualOnlyCurvedAndPortrait() -> WorkspaceProfile {
        var profile = mixedCurvedAndPortrait()
        profile.name = "virtual_only_curved_portrait"
        profile.displayMode = .virtualOnly
        profile.primaryVirtualDisplayID = "curved_main"
        return profile
    }

    /// Default Preset 1: Coding + Media Mixed (21:9 Curved Widescreen above MacBook + 9:16 Portrait right).
    public static func codingAndMediaMixed() -> WorkspaceProfile {
        WorkspaceProfile(
            name: "coding_and_media_mixed",
            displayMode: .mixed,
            trackingMode: .threeDoF,
            primaryVirtualDisplayID: nil,
            workspaceZoomScale: 1.0,
            displays: [
                VirtualScreenSpec(
                    id: "main_curved",
                    label: "Curved Widescreen",
                    logicalWidth: 2560,
                    logicalHeight: 1080,
                    hiDPI: true,
                    refreshHz: 60.0,
                    widthM: 1.50,
                    curveRadiusM: 2.0,
                    anchorPosM: [0.0, 0.28, -1.65],
                    anchorEulerDeg: [0.0, -5.0, 0.0],
                    autoFaceUser: true,
                    anchorLocked: false,
                    layout2DHint: Layout2DHint(relation: "above", target: "physical_main")
                ),
                VirtualScreenSpec(
                    id: "side_portrait",
                    label: "Portrait Docs",
                    logicalWidth: 900,
                    logicalHeight: 1600,
                    hiDPI: true,
                    refreshHz: 60.0,
                    widthM: 0.56,
                    curveRadiusM: 0.0,
                    anchorPosM: [1.08, 0.25, -1.48],
                    anchorEulerDeg: [-24.0, -4.0, 0.0],
                    autoFaceUser: true,
                    anchorLocked: false,
                    layout2DHint: Layout2DHint(relation: "right_of", target: "main_curved")
                ),
            ]
        )
    }

    /// Default Preset 2: Deep Focus Virtual-Only (single panoramic 21:9 curved ultrawide as primary).
    public static func deepFocusVirtualOnly() -> WorkspaceProfile {
        WorkspaceProfile(
            name: "deep_focus_virtual_only",
            displayMode: .virtualOnly,
            trackingMode: .threeDoF,
            primaryVirtualDisplayID: "main_ultrawide",
            workspaceZoomScale: 1.0,
            displays: [
                VirtualScreenSpec(
                    id: "main_ultrawide",
                    label: "Ultrawide Focus",
                    logicalWidth: 2560,
                    logicalHeight: 1080,
                    hiDPI: true,
                    refreshHz: 60.0,
                    widthM: 1.75,
                    curveRadiusM: 1.9,
                    anchorPosM: [0.0, 0.05, -1.65],
                    anchorEulerDeg: [0.0, 0.0, 0.0],
                    autoFaceUser: true,
                    anchorLocked: false,
                    layout2DHint: nil
                )
            ]
        )
    }

    /// Default Preset 3: Triple Cockpit Virtual-Only (Center 16:9 primary + Left 16:9 + Right 9:16 Portrait).
    public static func tripleCockpitVirtualOnly() -> WorkspaceProfile {
        WorkspaceProfile(
            name: "triple_cockpit_virtual_only",
            displayMode: .virtualOnly,
            trackingMode: .threeDoF,
            primaryVirtualDisplayID: "center_main",
            workspaceZoomScale: 1.0,
            displays: [
                VirtualScreenSpec(
                    id: "center_main",
                    label: "Center Main",
                    logicalWidth: 1920,
                    logicalHeight: 1080,
                    hiDPI: true,
                    refreshHz: 60.0,
                    widthM: 1.35,
                    curveRadiusM: 2.2,
                    anchorPosM: [0.0, 0.05, -1.65],
                    anchorEulerDeg: [0.0, 0.0, 0.0],
                    autoFaceUser: true,
                    anchorLocked: false,
                    layout2DHint: nil
                ),
                VirtualScreenSpec(
                    id: "left_wing",
                    label: "Left Wing",
                    logicalWidth: 1920,
                    logicalHeight: 1080,
                    hiDPI: true,
                    refreshHz: 60.0,
                    widthM: 1.25,
                    curveRadiusM: 0.0,
                    anchorPosM: [-1.25, 0.05, -1.35],
                    anchorEulerDeg: [34.0, 0.0, 0.0],
                    autoFaceUser: true,
                    anchorLocked: false,
                    layout2DHint: Layout2DHint(relation: "left_of", target: "center_main")
                ),
                VirtualScreenSpec(
                    id: "right_portrait",
                    label: "Right Portrait",
                    logicalWidth: 900,
                    logicalHeight: 1600,
                    hiDPI: true,
                    refreshHz: 60.0,
                    widthM: 0.58,
                    curveRadiusM: 0.0,
                    anchorPosM: [1.12, 0.05, -1.35],
                    anchorEulerDeg: [-30.0, 0.0, 0.0],
                    autoFaceUser: true,
                    anchorLocked: false,
                    layout2DHint: Layout2DHint(relation: "right_of", target: "center_main")
                ),
            ]
        )
    }

    /// Built-in presets seeded by `ProfileStore` when the profiles directory is empty.
    public static func defaultProfiles() -> [WorkspaceProfile] {
        [
            codingAndMediaMixed(),
            deepFocusVirtualOnly(),
            tripleCockpitVirtualOnly(),
        ]
    }
}

public struct ManagedDisplay: Equatable, Sendable {
    public let specID: String
    public let displayID: CGDirectDisplayID
    public let frame2D: CGRect

    public init(specID: String, displayID: CGDirectDisplayID, frame2D: CGRect) {
        self.specID = specID
        self.displayID = displayID
        self.frame2D = frame2D
    }
}
