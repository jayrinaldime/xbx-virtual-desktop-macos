import AppKit
import Combine
import CoreGraphics
import Foundation
import Metal
import simd

public enum AppLifecycleState: String, Equatable, Sendable {
    case idle
    case starting
    case running
    case arranging
    case restoring
}

public enum AppLifecycleEvent: Equatable, Sendable {
    case beginStart
    case startSucceeded
    case startFailed
    case enterArrange
    case exitArrange
    case beginRestore
    case finishRestore
}

/// Pure deterministic lifecycle state machine for `AppCoordinator`.
public struct AppLifecycleStateMachine: Equatable, Sendable {
    public private(set) var state: AppLifecycleState

    public init(initialState: AppLifecycleState = .idle) {
        self.state = initialState
    }

    @discardableResult
    public mutating func transition(on event: AppLifecycleEvent) -> Bool {
        switch (state, event) {
        case (.idle, .beginStart):
            state = .starting
            return true
        case (.starting, .startSucceeded):
            state = .running
            return true
        case (.starting, .startFailed):
            state = .restoring
            return true
        case (.running, .enterArrange):
            state = .arranging
            return true
        case (.arranging, .exitArrange):
            state = .running
            return true
        case (.starting, .beginRestore),
            (.running, .beginRestore),
            (.arranging, .beginRestore):
            state = .restoring
            return true
        case (.restoring, .finishRestore):
            state = .idle
            return true
        default:
            return false
        }
    }
}

/// Quick virtual monitor presets for live add-monitor UI buttons.
public enum ScreenTemplate: String, CaseIterable, Identifiable, Sendable {
    case standard1080p = "1080p 16:9"
    case qhd1440p = "1440p 16:9"
    case ultrawide21x9 = "21:9 Curved Ultrawide"
    case portrait9x16 = "9:16 Portrait"

    public var id: String { rawValue }

    public func makeSpec(id: String, existingCount: Int) -> VirtualScreenSpec {
        let offsetX = Float(existingCount) * 0.65
        switch self {
        case .standard1080p:
            return VirtualScreenSpec(
                id: id,
                label: "Virtual 1080p",
                logicalWidth: 1920,
                logicalHeight: 1080,
                hiDPI: true,
                refreshHz: 60.0,
                widthM: 1.25,
                curveRadiusM: 0.0,
                anchorPosM: [offsetX, 0.22, -1.60],
                anchorEulerDeg: [0.0, -4.0, 0.0],
                autoFaceUser: true,
                anchorLocked: false
            )
        case .qhd1440p:
            return VirtualScreenSpec(
                id: id,
                label: "Virtual 1440p",
                logicalWidth: 2560,
                logicalHeight: 1440,
                hiDPI: true,
                refreshHz: 60.0,
                widthM: 1.40,
                curveRadiusM: 0.0,
                anchorPosM: [offsetX, 0.24, -1.65],
                anchorEulerDeg: [0.0, -4.0, 0.0],
                autoFaceUser: true,
                anchorLocked: false
            )
        case .ultrawide21x9:
            return VirtualScreenSpec(
                id: id,
                label: "Curved Ultrawide 21:9",
                logicalWidth: 2560,
                logicalHeight: 1080,
                hiDPI: true,
                refreshHz: 60.0,
                widthM: 1.65,
                curveRadiusM: 2.0,
                anchorPosM: [offsetX, 0.28, -1.70],
                anchorEulerDeg: [0.0, -4.0, 0.0],
                autoFaceUser: true,
                anchorLocked: false
            )
        case .portrait9x16:
            return VirtualScreenSpec(
                id: id,
                label: "Portrait 9:16",
                logicalWidth: 900,
                logicalHeight: 1600,
                hiDPI: true,
                refreshHz: 60.0,
                widthM: 0.58,
                curveRadiusM: 0.0,
                anchorPosM: [max(offsetX, 0.95), 0.25, -1.50],
                anchorEulerDeg: [-22.0, -3.0, 0.0],
                autoFaceUser: true,
                anchorLocked: false
            )
        }
    }
}

public enum XrealButtonAction: Equatable, Sendable {
    case none
    case recenter
    case setZoomScale(Float)
    case adjustGrabbedDistance(Float)
    case cycleProfile(Int)
}

/// Pure offline-testable dispatcher for XREAL glasses hardware button events.
public enum XrealButtonDispatcher {
    public static let minZoomScale: Float = 0.50
    public static let maxZoomScale: Float = 1.80
    public static let zoomStep: Float = 0.08
    public static let arrangeDistanceStepM: Float = 0.12

    public static func clampZoomScale(_ value: Float) -> Float {
        min(max(value, minZoomScale), maxZoomScale)
    }

    public static func decide(
        event: svd_button_event_t,
        currentZoomScale: Float,
        isArrangingAndGrabbing: Bool
    ) -> XrealButtonAction {
        switch event {
        case SVD_BTN_MENU_CLICK:
            return .recenter
        case SVD_BTN_PLUS_CLICK:
            if isArrangingAndGrabbing {
                return .adjustGrabbedDistance(-arrangeDistanceStepM)
            }
            return .setZoomScale(clampZoomScale(currentZoomScale - zoomStep))
        case SVD_BTN_MINUS_CLICK:
            if isArrangingAndGrabbing {
                return .adjustGrabbedDistance(arrangeDistanceStepM)
            }
            return .setZoomScale(clampZoomScale(currentZoomScale + zoomStep))
        case SVD_BTN_PLUS_HOLD:
            return .cycleProfile(1)
        case SVD_BTN_MINUS_HOLD:
            return .cycleProfile(-1)
        default:
            return .none
        }
    }
}

/// Layer 4 top-level orchestrator wiring Profiles, Displays, Capture, Renderer, Manipulator & MouseRouter.
@MainActor
public final class AppCoordinator: ObservableObject {
    @Published public private(set) var state: AppLifecycleState = .idle
    @Published public private(set) var profiles: [WorkspaceProfile] = []
    @Published public var activeProfile: WorkspaceProfile
    @Published public private(set) var managedDisplays: [ManagedDisplay] = []
    @Published public private(set) var statusMessage: String = "Idle"
    @Published public private(set) var lastError: String?
    @Published public private(set) var xrealConnected: Bool = false
    @Published public private(set) var xrealHz: Float = 0.0
    @Published public private(set) var tir5Connected: Bool = false
    @Published public private(set) var tir5Locked: Bool = false
    @Published public private(set) var hasScreenRecording: Bool = false
    @Published public private(set) var hasAccessibility: Bool = false
    @Published public private(set) var hasSeparateSpaces: Bool = true
    @Published public var arBrightness: Float = 1.0

    public let profileStore: ProfileStore

    private var stateMachine = AppLifecycleStateMachine()
    private let displayManager = VirtualDisplayManager()
    private let mouseRouter = MouseRouter()
    private var captureManager: CaptureManager?
    private var renderer: SpatialRenderer?
    private var manipulator: ScreenManipulator?
    private var tracker: OpaquePointer?
    private var activeXrealDisplayID: CGDirectDisplayID?
    private var emergencyHotKey: EmergencyHotKeyMonitor?
    private var statusTimer: Timer?
    private var headCarryTimer: Timer?

    public init(profileStore: ProfileStore = ProfileStore()) {
        self.profileStore = profileStore
        self.profiles = profileStore.listProfiles()
        self.activeProfile = profileStore.loadActiveProfile()
        refreshEnvironmentStatus()
    }

    public func refreshEnvironmentStatus() {
        hasScreenRecording = CaptureManager.hasScreenRecordingPermission()
        hasAccessibility = MouseRouter.hasAccessibilityPermission()
        hasSeparateSpaces = SVDCGVirtualDisplayBridge.isDisplaysHaveSeparateSpacesEnabled()
        profiles = profileStore.listProfiles()
    }

    public func startVirtualDesktop() async {
        guard stateMachine.transition(on: .beginStart) else { return }
        syncPublishedState()
        lastError = nil
        statusMessage = "Starting Virtual Desktop..."
        refreshEnvironmentStatus()

        if !hasScreenRecording {
            hasScreenRecording = await CaptureManager.verifyScreenRecordingAccess()
        }

        guard hasScreenRecording else {
            lastError =
                "Screen Recording permission required — enable SpatialVirtualDesktop in System Settings and relaunch."
            statusMessage = "Missing Screen Recording permission"
            CaptureManager.requestScreenRecordingPermission()
            if let url = URL(
                string:
                    "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
            ) {
                NSWorkspace.shared.open(url)
            }
            _ = stateMachine.transition(on: .startFailed)
            _ = stateMachine.transition(on: .finishRestore)
            syncPublishedState()
            return
        }

        guard let xrealID = displayManager.detectXrealDisplayID() else {
            lastError = "No XREAL display detected. Connect XREAL glasses in Extended mode."
            statusMessage = "XREAL display not detected"
            _ = stateMachine.transition(on: .startFailed)
            _ = stateMachine.transition(on: .finishRestore)
            syncPublishedState()
            return
        }

        if CGDisplayIsInMirrorSet(xrealID) != 0 {
            lastError = "XREAL display is in Mirror mode. Switch to Extended Display first."
            statusMessage = "XREAL in Mirror mode"
            _ = stateMachine.transition(on: .startFailed)
            _ = stateMachine.transition(on: .finishRestore)
            syncPublishedState()
            return
        }

        guard
            let device = MTLCreateSystemDefaultDevice(),
            let queue = device.makeCommandQueue(),
            let newTracker = svd_tracker_create()
        else {
            lastError = "Failed to initialize Metal device or TrackingBridge."
            emergencyRestore()
            return
        }

        tracker = newTracker
        activeXrealDisplayID = xrealID

        let mode: svd_tracking_mode_t =
            activeProfile.trackingMode == .hybridSixDoF
            ? SVD_TRACK_HYBRID_6DOF
            : SVD_TRACK_3DOF_XREAL
        _ = svd_tracker_start(newTracker, mode, nil)
        installTrackerButtonCallback(on: newTracker)

        let cap = CaptureManager(metalDevice: device, commandQueue: queue)
        let rend = SpatialRenderer(
            metalDevice: device,
            commandQueue: queue,
            tracker: newTracker,
            captureManager: cap
        )
        rend.setBrightness(arBrightness)
        let manip = ScreenManipulator(tracker: newTracker, renderer: rend)
        manip.onScreenAnchored = { [weak self] updated in
            Task { @MainActor [weak self] in
                await self?.handleAnchoredProfileUpdate(updated)
            }
        }

        captureManager = cap
        renderer = rend
        manipulator = manip

        displayManager.onXrealDisconnected = { [weak self] in
            Task { @MainActor [weak self] in
                self?.emergencyRestore()
            }
        }

        let hotKey = EmergencyHotKeyMonitor(registerExtendedActions: true) { [weak self] action in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch action {
                case .emergencyRestore:
                    self.emergencyRestore()
                case .warpCursorToGaze:
                    self.warpCursorToGaze()
                case .toggleArrangeMode:
                    self.toggleArrangeMode()
                case .recenterWorkspace:
                    self.recenterWorkspace()
                }
            }
        }
        _ = hotKey.start()
        emergencyHotKey = hotKey

        do {
            let managed = try displayManager.applyProfile(activeProfile, xrealDisplayID: xrealID)
            managedDisplays = managed
            try await Task.sleep(nanoseconds: 350_000_000)

            try rend.start(onXrealDisplayID: xrealID, profile: activeProfile)
            try await cap.startCapturing(displays: managed, specs: activeProfile.displays)

            if MouseRouter.hasAccessibilityPermission() {
                let bounds = displayManager.mouseRoutingBounds(
                    for: activeProfile,
                    xrealDisplayID: xrealID
                )
                try? mouseRouter.start(
                    allowedDisplays: bounds.allowed,
                    blockedDisplays: bounds.blocked
                )
            }

            startStatusPollingTimer()
            _ = stateMachine.transition(on: .startSucceeded)
            syncPublishedState()
            statusMessage = "Running (\(activeProfile.name))"
        } catch {
            lastError = "\(error)"
            emergencyRestore()
        }
    }

    public func stopVirtualDesktop() async {
        emergencyRestore()
    }

    /// Synchronous, idempotent safety teardown safe from hotkeys, unplug callbacks, and signals.
    public func emergencyRestore() {
        _ = stateMachine.transition(on: .beginRestore)
        syncPublishedState()

        statusTimer?.invalidate()
        statusTimer = nil
        headCarryTimer?.invalidate()
        headCarryTimer = nil

        mouseRouter.stop()
        emergencyHotKey?.stop()
        emergencyHotKey = nil

        manipulator?.setArrangeMode(false, profile: activeProfile)
        manipulator = nil

        renderer?.stop()
        renderer = nil

        if let cap = captureManager {
            captureManager = nil
            Task { await cap.stopAll() }
        }

        displayManager.teardownAndRestorePhysical()
        managedDisplays = []
        activeXrealDisplayID = nil

        if let existingTracker = tracker {
            svd_tracker_set_button_callback(existingTracker, nil, nil)
            svd_tracker_destroy(existingTracker)
            tracker = nil
        }

        xrealConnected = false
        xrealHz = 0.0
        tir5Connected = false
        tir5Locked = false

        _ = stateMachine.transition(on: .finishRestore)
        syncPublishedState()
        statusMessage = "Idle"
    }

    // MARK: - Profile & Screen Mutations

    public func switchProfile(named name: String) async {
        do {
            let next = try profileStore.setActiveProfile(name: name)
            activeProfile = next
            profiles = profileStore.listProfiles()
            await applyActiveProfileLiveIfRunning()
        } catch {
            lastError = "\(error)"
        }
    }

    public func cycleProfile(delta: Int) async {
        do {
            let next = try profileStore.cycleProfile(delta: delta)
            activeProfile = next
            profiles = profileStore.listProfiles()
            await applyActiveProfileLiveIfRunning()
        } catch {
            lastError = "\(error)"
        }
    }

    public func createProfile(named name: String) throws {
        var newProfile = WorkspaceProfile.codingAndMediaMixed()
        newProfile.name = name
        try profileStore.saveProfile(newProfile)
        _ = try profileStore.setActiveProfile(name: name)
        activeProfile = newProfile
        profiles = profileStore.listProfiles()
    }

    public func duplicateProfile(named source: String, as newName: String) throws {
        let copy = try profileStore.duplicateProfile(named: source, as: newName)
        _ = try profileStore.setActiveProfile(name: copy.name)
        activeProfile = copy
        profiles = profileStore.listProfiles()
    }

    public func renameProfile(from oldName: String, to newName: String) throws {
        let copy = try profileStore.duplicateProfile(named: oldName, as: newName)
        _ = try profileStore.setActiveProfile(name: copy.name)
        try profileStore.deleteProfile(name: oldName)
        activeProfile = copy
        profiles = profileStore.listProfiles()
    }

    public func deleteProfile(named name: String) throws {
        try profileStore.deleteProfile(name: name)
        profiles = profileStore.listProfiles()
        activeProfile = profileStore.loadActiveProfile()
    }

    public func addVirtualScreen(template: ScreenTemplate) async {
        let specID = "screen_\(UUID().uuidString.prefix(8).lowercased())"
        let spec = template.makeSpec(id: specID, existingCount: activeProfile.displays.count)
        var updated = activeProfile
        updated.displays.append(spec)
        activeProfile = updated
        persistProfile(updated)

        if state == .running || state == .arranging {
            do {
                let managed = try displayManager.addDisplay(spec, in: updated)
                managedDisplays = displayManager.managedDisplays()
                try await captureManager?.addCapture(display: managed, spec: spec)
                renderer?.updateProfile(updated)
                updateMouseTopology()
            } catch {
                lastError = "\(error)"
            }
        }
    }

    public func removeVirtualScreen(specID: String) async {
        var updated = activeProfile
        updated.displays.removeAll { $0.id == specID }
        if updated.primaryVirtualDisplayID == specID {
            updated.primaryVirtualDisplayID = updated.displays.first?.id
        }
        activeProfile = updated
        persistProfile(updated)

        if state == .running || state == .arranging {
            await captureManager?.stopCapture(specID: specID)
            try? displayManager.removeDisplay(specID: specID, in: updated)
            managedDisplays = displayManager.managedDisplays()
            renderer?.updateProfile(updated)
            updateMouseTopology()
        }
    }

    public func updateScreenSpec(_ spec: VirtualScreenSpec) async {
        guard let idx = activeProfile.displays.firstIndex(where: { $0.id == spec.id }) else {
            return
        }
        let previous = activeProfile.displays[idx]
        var updated = activeProfile
        updated.displays[idx] = spec
        activeProfile = updated
        persistProfile(updated)

        if state == .running || state == .arranging {
            renderer?.updateProfile(updated)
            let modeChanged =
                previous.logicalWidth != spec.logicalWidth
                || previous.logicalHeight != spec.logicalHeight
                || previous.hiDPI != spec.hiDPI
                || previous.refreshHz != spec.refreshHz
            if modeChanged {
                try? displayManager.updateDisplayMode(specID: spec.id, spec: spec)
            }
            if let xrealID = activeXrealDisplayID {
                try? displayManager.syncLayout2D(profile: updated, xrealDisplayID: xrealID)
                managedDisplays = displayManager.managedDisplays()
                updateMouseTopology()
            }
        }
    }

    // MARK: - Live Controls & Ergonomics

    public func setDisplayMode(_ mode: DisplayMode) async {
        var updated = activeProfile
        updated.displayMode = mode
        if mode == .virtualOnly && updated.primaryVirtualDisplayID == nil {
            updated.primaryVirtualDisplayID = updated.displays.first?.id
        }
        activeProfile = updated
        persistProfile(updated)
        await applyActiveProfileLiveIfRunning()
    }

    public func setTrackingMode(_ mode: TrackingMode) {
        var updated = activeProfile
        updated.trackingMode = mode
        activeProfile = updated
        persistProfile(updated)

        if let existingTracker = tracker {
            let cMode: svd_tracking_mode_t =
                mode == .hybridSixDoF ? SVD_TRACK_HYBRID_6DOF : SVD_TRACK_3DOF_XREAL
            svd_tracker_set_mode(existingTracker, cMode)
        }
    }

    public func setWorkspaceZoomScale(_ scale: Float) {
        let clamped = XrealButtonDispatcher.clampZoomScale(scale)
        var updated = activeProfile
        updated.workspaceZoomScale = clamped
        activeProfile = updated
        persistProfile(updated)
        renderer?.setZoomScale(clamped)
    }

    public func setARBrightness(_ value: Float) {
        let clamped = SpatialRenderer.clampBrightness(value)
        arBrightness = clamped
        renderer?.setBrightness(clamped)
    }

    public func recenterWorkspace() {
        if let existingTracker = tracker {
            svd_tracker_recenter_anchor(existingTracker)
        }
    }

    public func toggleArrangeMode() {
        if state == .running {
            guard stateMachine.transition(on: .enterArrange) else { return }
            syncPublishedState()
            manipulator?.setArrangeMode(true, profile: activeProfile)
            mouseRouter.setArrangeIntercept(active: true, manipulator: manipulator)
            startHeadCarryTimer()
            statusMessage = "Arrange Mode (Click & drag to move, scroll for depth/size/curve)"
        } else if state == .arranging {
            guard stateMachine.transition(on: .exitArrange) else { return }
            syncPublishedState()
            headCarryTimer?.invalidate()
            headCarryTimer = nil
            mouseRouter.setArrangeIntercept(active: false, manipulator: nil)
            manipulator?.setArrangeMode(false, profile: activeProfile)
            statusMessage = "Running (\(activeProfile.name))"
        }
    }

    public func placeScreenAtCurrentGaze(specID: String) {
        guard let manipulator else { return }
        manipulator.setArrangeMode(state == .arranging, profile: activeProfile)
        manipulator.placeScreenAtCurrentGaze(specID: specID)
    }

    public func warpCursorToGaze() {
        guard let hit = renderer?.raycastCurrentGaze() else { return }
        mouseRouter.warpCursorToRayHit(hit, managedDisplays: managedDisplays)
    }

    public func handleXrealButtonEvent(_ event: svd_button_event_t) {
        let isGrabbing = (state == .arranging) && (manipulator?.grabbedSpecID != nil)
        let action = XrealButtonDispatcher.decide(
            event: event,
            currentZoomScale: activeProfile.workspaceZoomScale,
            isArrangingAndGrabbing: isGrabbing
        )
        switch action {
        case .none:
            break
        case .recenter:
            recenterWorkspace()
        case .setZoomScale(let nextZoom):
            setWorkspaceZoomScale(nextZoom)
        case .adjustGrabbedDistance(let deltaM):
            manipulator?.adjustGrabbedDistance(deltaM: deltaM)
        case .cycleProfile(let delta):
            Task { await cycleProfile(delta: delta) }
        }
    }

    // MARK: - Private Helpers

    private func syncPublishedState() {
        state = stateMachine.state
    }

    private func persistProfile(_ profile: WorkspaceProfile) {
        do {
            try profileStore.saveProfile(profile)
            profiles = profileStore.listProfiles()
        } catch {
            lastError = "\(error)"
        }
    }

    private func applyActiveProfileLiveIfRunning() async {
        guard state == .running || state == .arranging, let xrealID = activeXrealDisplayID else {
            return
        }
        do {
            let managed = try displayManager.applyProfile(activeProfile, xrealDisplayID: xrealID)
            managedDisplays = managed
            await captureManager?.stopAll()
            try await captureManager?.startCapturing(
                displays: managed,
                specs: activeProfile.displays
            )
            renderer?.updateProfile(activeProfile)
            updateMouseTopology()
            if state == .arranging {
                manipulator?.setArrangeMode(true, profile: activeProfile)
            }
            statusMessage = "Running (\(activeProfile.name))"
        } catch {
            lastError = "\(error)"
        }
    }

    private func handleAnchoredProfileUpdate(_ updated: WorkspaceProfile) async {
        activeProfile = updated
        persistProfile(updated)
        if let xrealID = activeXrealDisplayID {
            try? displayManager.syncLayout2D(profile: updated, xrealDisplayID: xrealID)
            managedDisplays = displayManager.managedDisplays()
            updateMouseTopology()
        }
    }

    private func updateMouseTopology() {
        guard let xrealID = activeXrealDisplayID else { return }
        let bounds = displayManager.mouseRoutingBounds(for: activeProfile, xrealDisplayID: xrealID)
        mouseRouter.updateTopology(allowedDisplays: bounds.allowed, blockedDisplays: bounds.blocked)
    }

    private func installTrackerButtonCallback(on trackerPtr: OpaquePointer) {
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        svd_tracker_set_button_callback(
            trackerPtr,
            { event, rawCtx in
                guard let rawCtx else { return }
                let coordinator = Unmanaged<AppCoordinator>.fromOpaque(rawCtx)
                    .takeUnretainedValue()
                Task { @MainActor in
                    coordinator.handleXrealButtonEvent(event)
                }
            },
            selfPtr
        )
    }

    private func startStatusPollingTimer() {
        statusTimer?.invalidate()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let trackerPtr = self.tracker else { return }
                var pose = svd_pose_snapshot_t()
                svd_tracker_get_pose(trackerPtr, &pose)
                self.xrealConnected = pose.xreal_connected != 0
                self.xrealHz = pose.xreal_hz
                self.tir5Connected = pose.tir5_connected != 0
                self.tir5Locked = pose.tir5_position_locked != 0
            }
        }
    }

    private func startHeadCarryTimer() {
        headCarryTimer?.invalidate()
        headCarryTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) {
            [weak self] _ in
            Task { @MainActor [weak self] in
                self?.manipulator?.updateHeadCarryTick()
            }
        }
    }
}
