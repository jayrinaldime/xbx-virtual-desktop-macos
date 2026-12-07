import AppKit
import CoreGraphics
import Foundation

public enum VirtualDisplayManagerError: Error, CustomStringConvertible {
    case displayCreationFailed(specID: String, underlying: Error)
    case displayNotFound(specID: String)
    case displayModeUpdateFailed(specID: String)
    case displayConfigBeginFailed(CGError)
    case displayConfigCompleteFailed(CGError)

    public var description: String {
        switch self {
        case .displayCreationFailed(let specID, let underlying):
            return "Failed to create virtual display '\(specID)': \(underlying)"
        case .displayNotFound(let specID):
            return "Managed virtual display '\(specID)' not found."
        case .displayModeUpdateFailed(let specID):
            return "Failed to update display mode for '\(specID)'."
        case .displayConfigBeginFailed(let err):
            return "CGBeginDisplayConfiguration failed (CGError \(err.rawValue))."
        case .displayConfigCompleteFailed(let err):
            return "CGCompleteDisplayConfiguration failed (CGError \(err.rawValue))."
        }
    }
}

/// Output of the pure 3D -> 2D macOS display layout solver.
public struct DisplayLayout2DResult: Equatable, Sendable {
    public let virtualFrames: [String: CGRect]
    public let physicalFrame: CGRect?
    public let xrealFrame: CGRect
    public let primaryTargetID: String

    public init(
        virtualFrames: [String: CGRect],
        physicalFrame: CGRect?,
        xrealFrame: CGRect,
        primaryTargetID: String
    ) {
        self.virtualFrames = virtualFrames
        self.physicalFrame = physicalFrame
        self.xrealFrame = xrealFrame
        self.primaryTargetID = primaryTargetID
    }
}

/// Pure, offline-testable 3D -> 2D macOS display origin solver.
/// CoreGraphics 2D coordinates have (0, 0) at the top-left of the primary display,
/// +X right, and +Y down (so displays above the primary have negative Y).
public enum DisplayLayout2DSolver {
    public static let physicalMainKey = "physical_main"

    public static func computeLayout(
        profile: WorkspaceProfile,
        physicalDisplaySize: CGSize?,
        xrealDisplaySize: CGSize
    ) -> DisplayLayout2DResult {
        let xrealW = max(xrealDisplaySize.width, 640.0)
        let xrealH = max(xrealDisplaySize.height, 480.0)

        guard !profile.displays.isEmpty else {
            let physRect = physicalDisplaySize.map {
                CGRect(x: 0, y: 0, width: max($0.width, 1), height: max($0.height, 1))
            }
            let xrealOrigin = CGPoint(x: physRect?.maxX ?? 0, y: physRect?.maxY ?? 0)
            return DisplayLayout2DResult(
                virtualFrames: [:],
                physicalFrame: physRect,
                xrealFrame: CGRect(
                    origin: xrealOrigin, size: CGSize(width: xrealW, height: xrealH)),
                primaryTargetID: physicalMainKey
            )
        }

        // Sort virtual displays left-to-right by 3D anchor X (tie-break by id).
        let sorted = profile.displays.sorted { lhs, rhs in
            if abs(lhs.anchorPositionSIMD.x - rhs.anchorPositionSIMD.x) > 1e-4 {
                return lhs.anchorPositionSIMD.x < rhs.anchorPositionSIMD.x
            }
            return lhs.id < rhs.id
        }

        // Determine the center/anchor virtual display index.
        let anchorIndex = selectAnchorIndex(sorted: sorted, profile: profile)
        let anchorSpec = sorted[anchorIndex]
        let anchorSize = CGSize(
            width: CGFloat(anchorSpec.logicalWidth),
            height: CGFloat(anchorSpec.logicalHeight)
        )

        var virtualFrames: [String: CGRect] = [:]
        var physicalFrame: CGRect?
        let primaryTargetID: String

        switch profile.displayMode {
        case .mixed:
            if let phys = physicalDisplaySize {
                let physW = max(phys.width, 1)
                let physH = max(phys.height, 1)
                physicalFrame = CGRect(x: 0, y: 0, width: physW, height: physH)
                primaryTargetID = physicalMainKey

                // Center anchor virtual display horizontally above physical MacBook (y = -height).
                let anchorX = ((physW - anchorSize.width) * 0.5).rounded()
                let anchorY = -anchorSize.height
                virtualFrames[anchorSpec.id] = CGRect(
                    origin: CGPoint(x: anchorX, y: anchorY),
                    size: anchorSize
                )
            } else {
                // Headless fallback in mixed mode: anchor virtual becomes primary (0, 0).
                primaryTargetID = anchorSpec.id
                virtualFrames[anchorSpec.id] = CGRect(origin: .zero, size: anchorSize)
            }

        case .virtualOnly:
            primaryTargetID = anchorSpec.id
            virtualFrames[anchorSpec.id] = CGRect(origin: .zero, size: anchorSize)
        }

        let anchorRect = virtualFrames[anchorSpec.id] ?? CGRect(origin: .zero, size: anchorSize)

        // Place right siblings contiguously to the right of anchor.
        var cursorRightX = anchorRect.maxX
        for idx in (anchorIndex + 1)..<sorted.count {
            let spec = sorted[idx]
            let size = CGSize(
                width: CGFloat(spec.logicalWidth), height: CGFloat(spec.logicalHeight))
            let y = siblingOriginY(
                height: size.height,
                anchorRect: anchorRect,
                displayMode: profile.displayMode,
                hasPhysicalBelow: physicalFrame != nil
            )
            let rect = CGRect(origin: CGPoint(x: cursorRightX, y: y), size: size)
            virtualFrames[spec.id] = rect
            cursorRightX = rect.maxX
        }

        // Place left siblings contiguously to the left of anchor.
        var cursorLeftX = anchorRect.minX
        if anchorIndex > 0 {
            for idx in stride(from: anchorIndex - 1, through: 0, by: -1) {
                let spec = sorted[idx]
                let size = CGSize(
                    width: CGFloat(spec.logicalWidth),
                    height: CGFloat(spec.logicalHeight)
                )
                let y = siblingOriginY(
                    height: size.height,
                    anchorRect: anchorRect,
                    displayMode: profile.displayMode,
                    hasPhysicalBelow: physicalFrame != nil
                )
                let rect = CGRect(origin: CGPoint(x: cursorLeftX - size.width, y: y), size: size)
                virtualFrames[spec.id] = rect
                cursorLeftX = rect.minX
            }
        }

        // Compute bounding box of all active (virtual + optional physical in mixed mode) displays.
        var activeRects = Array(virtualFrames.values)
        if let pf = physicalFrame {
            activeRects.append(pf)
        }
        let bounds = unionRect(activeRects)

        // In Virtual-Only Mode, park physical display at the far bottom-left corner (zero shared edge).
        if profile.displayMode == .virtualOnly, let phys = physicalDisplaySize {
            let physW = max(phys.width, 1)
            let physH = max(phys.height, 1)
            physicalFrame = CGRect(
                x: bounds.minX - physW,
                y: bounds.maxY,
                width: physW,
                height: physH
            )
        }

        // Always park the XREAL renderer display at the far bottom-right corner (zero shared edge).
        let xrealFrame = CGRect(
            x: bounds.maxX,
            y: bounds.maxY,
            width: xrealW,
            height: xrealH
        )

        return DisplayLayout2DResult(
            virtualFrames: virtualFrames,
            physicalFrame: physicalFrame,
            xrealFrame: xrealFrame,
            primaryTargetID: primaryTargetID
        )
    }

    private static func selectAnchorIndex(
        sorted: [VirtualScreenSpec],
        profile: WorkspaceProfile
    ) -> Int {
        if profile.displayMode == .virtualOnly,
            let primaryID = profile.primaryVirtualDisplayID,
            let idx = sorted.firstIndex(where: { $0.id == primaryID })
        {
            return idx
        }
        if profile.displayMode == .mixed,
            let idx = sorted.firstIndex(where: {
                $0.layout2DHint?.relation == "above"
                    && $0.layout2DHint?.target == physicalMainKey
            })
        {
            return idx
        }
        var bestIdx = 0
        var bestAbsX = Float.greatestFiniteMagnitude
        for (idx, spec) in sorted.enumerated() {
            let ax = abs(spec.anchorPositionSIMD.x)
            if ax < bestAbsX {
                bestAbsX = ax
                bestIdx = idx
            }
        }
        return bestIdx
    }

    private static func siblingOriginY(
        height: CGFloat,
        anchorRect: CGRect,
        displayMode: DisplayMode,
        hasPhysicalBelow: Bool
    ) -> CGFloat {
        if displayMode == .mixed && hasPhysicalBelow {
            // Bottom-align virtual screens to y = 0 so tall portrait screens never overlap the MacBook below.
            return anchorRect.maxY - height
        }
        // In Virtual-Only Mode, vertically center siblings relative to the primary virtual monitor.
        return (anchorRect.midY - height * 0.5).rounded()
    }

    private static func unionRect(_ rects: [CGRect]) -> CGRect {
        guard var acc = rects.first else { return .zero }
        for r in rects.dropFirst() {
            acc = acc.union(r)
        }
        return acc
    }
}

/// Pure, offline-testable idempotent teardown/restore state machine used by `VirtualDisplayManager`.
public final class DisplaySafetyState {
    public private(set) var isActive: Bool = false
    public private(set) var restoreCount: Int = 0
    public private(set) var savedPhysicalDisplayID: CGDirectDisplayID?
    public private(set) var savedPhysicalBrightness: Float?

    private let lock = NSLock()

    public init() {}

    public func markActive(physicalDisplayID: CGDirectDisplayID?, brightness: Float?) {
        lock.withLock {
            isActive = true
            if savedPhysicalDisplayID == nil {
                savedPhysicalDisplayID = physicalDisplayID
            }
            if savedPhysicalBrightness == nil, let brightness, brightness >= 0.0 {
                savedPhysicalBrightness = brightness
            }
        }
    }

    /// Executes `performRestore` at most once per active session, returning true if restore ran.
    @discardableResult
    public func runIdempotentRestore(
        _ performRestore: (_ physicalID: CGDirectDisplayID?, _ savedBrightness: Float?) -> Void
    ) -> Bool {
        let payload: (CGDirectDisplayID?, Float?)? = lock.withLock {
            guard isActive || savedPhysicalBrightness != nil else {
                return nil
            }
            isActive = false
            let id = savedPhysicalDisplayID
            let brightness = savedPhysicalBrightness
            savedPhysicalBrightness = nil
            restoreCount += 1
            return (id, brightness)
        }
        guard let (physID, brightness) = payload else {
            return false
        }
        performRestore(physID, brightness)
        return true
    }
}

/// Layer 2 Single Owner of macOS virtual display lifecycle and `CGConfigureDisplayOrigin` topology.
public final class VirtualDisplayManager {
    public var onXrealDisconnected: (() -> Void)?
    public var onDisplaysChanged: (([ManagedDisplay]) -> Void)?

    public var dimPhysicalDisplayInVirtualOnly: Bool = true

    private var handlesBySpecID: [String: SVDVirtualDisplayHandle] = [:]
    private var managedBySpecID: [String: ManagedDisplay] = [:]
    private var nextSerialID: UInt32 = 2001
    private var watchedXrealDisplayID: CGDirectDisplayID?
    private var reconfigurationRegistered: Bool = false
    private let stateLock = NSLock()
    private let safetyState = DisplaySafetyState()

    public init() {}

    deinit {
        unregisterDisplayReconfigurationCallback()
        teardownAndRestorePhysical()
    }

    public func activeDisplayIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        guard count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        return Array(ids.prefix(Int(count)))
    }

    public func detectXrealDisplayID() -> CGDirectDisplayID? {
        let ids = activeDisplayIDs()
        for id in ids {
            let name = Self.screenName(for: id).lowercased()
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

    public func detectPhysicalMainDisplayID() -> CGDirectDisplayID? {
        let virtualIDs = stateLock.withLock {
            Set(handlesBySpecID.values.map { $0.displayID })
        }
        let xrealID = detectXrealDisplayID()
        let ids = activeDisplayIDs()
        for id in ids where CGDisplayIsBuiltin(id) != 0 {
            return id
        }
        for id in ids where !virtualIDs.contains(id) && id != xrealID {
            return id
        }
        return nil
    }

    public func managedDisplays() -> [ManagedDisplay] {
        stateLock.withLock {
            Array(managedBySpecID.values)
        }
    }

    /// Applies a full `WorkspaceProfile` using create-before-destroy to avoid window scattering.
    public func applyProfile(
        _ profile: WorkspaceProfile,
        xrealDisplayID: CGDirectDisplayID
    ) throws -> [ManagedDisplay] {
        let physicalID = detectPhysicalMainDisplayID()
        let currentBrightness: Float? = physicalID.map {
            SVDCGVirtualDisplayBridge.getDisplayBrightness($0)
        }
        safetyState.markActive(physicalDisplayID: physicalID, brightness: currentBrightness)

        watchedXrealDisplayID = xrealDisplayID
        registerDisplayReconfigurationCallback()

        let existingHandles = stateLock.withLock { handlesBySpecID }
        var newHandles: [String: SVDVirtualDisplayHandle] = [:]
        var handlesToInvalidate: [SVDVirtualDisplayHandle] = []

        // 1. Create or reuse handles for all displays in the new profile FIRST.
        for spec in profile.displays {
            if let existing = existingHandles[spec.id], existing.isValid {
                if existing.logicalWidth != spec.logicalWidth
                    || existing.logicalHeight != spec.logicalHeight
                    || existing.hiDPI != spec.hiDPI
                {
                    _ = SVDCGVirtualDisplayBridge.applyMode(
                        to: existing,
                        logicalWidth: spec.logicalWidth,
                        logicalHeight: spec.logicalHeight,
                        hiDPI: spec.hiDPI,
                        refreshHz: spec.refreshHz
                    )
                }
                newHandles[spec.id] = existing
            } else {
                let serial = nextSerialID
                nextSerialID &+= 1
                do {
                    let handle = try SVDCGVirtualDisplayBridge.createDisplay(
                        withName: spec.label,
                        serialID: serial,
                        logicalWidth: spec.logicalWidth,
                        logicalHeight: spec.logicalHeight,
                        hiDPI: spec.hiDPI,
                        refreshHz: spec.refreshHz
                    )
                    newHandles[spec.id] = handle
                } catch {
                    // Roll back only newly created handles on failure.
                    for (id, handle) in newHandles where existingHandles[id] == nil {
                        handle.invalidate()
                    }
                    throw VirtualDisplayManagerError.displayCreationFailed(
                        specID: spec.id,
                        underlying: error
                    )
                }
            }
        }

        // Identify obsolete handles to tear down AFTER new displays are positioned.
        for (oldID, oldHandle) in existingHandles where newHandles[oldID] == nil {
            handlesToInvalidate.append(oldHandle)
        }

        stateLock.withLock {
            handlesBySpecID = newHandles
        }

        // Allow WindowServer a brief moment to register newly created CGVirtualDisplays.
        if !newHandles.isEmpty {
            Thread.sleep(forTimeInterval: 0.25)
        }

        // 2. Apply 2D layout origins & primary display promotion.
        try syncLayout2D(profile: profile, xrealDisplayID: xrealDisplayID)

        // 3. Apply or restore physical display brightness depending on Mixed vs Virtual-Only mode.
        if let physicalID {
            if profile.displayMode == .virtualOnly && dimPhysicalDisplayInVirtualOnly {
                _ = SVDCGVirtualDisplayBridge.setDisplayBrightness(physicalID, brightness: 0.0)
            } else if profile.displayMode == .mixed,
                let saved = safetyState.savedPhysicalBrightness
            {
                _ = SVDCGVirtualDisplayBridge.setDisplayBrightness(physicalID, brightness: saved)
            }
        }

        // 4. Destroy old handles last (create-before-destroy).
        for oldHandle in handlesToInvalidate {
            oldHandle.invalidate()
        }

        let result = managedDisplays()
        onDisplaysChanged?(result)
        return result
    }

    public func addDisplay(
        _ spec: VirtualScreenSpec,
        in profile: WorkspaceProfile
    ) throws -> ManagedDisplay {
        let serial = nextSerialID
        nextSerialID &+= 1
        let handle: SVDVirtualDisplayHandle
        do {
            handle = try SVDCGVirtualDisplayBridge.createDisplay(
                withName: spec.label,
                serialID: serial,
                logicalWidth: spec.logicalWidth,
                logicalHeight: spec.logicalHeight,
                hiDPI: spec.hiDPI,
                refreshHz: spec.refreshHz
            )
        } catch {
            throw VirtualDisplayManagerError.displayCreationFailed(
                specID: spec.id,
                underlying: error
            )
        }

        stateLock.withLock {
            handlesBySpecID[spec.id] = handle
        }
        Thread.sleep(forTimeInterval: 0.25)

        if let xrealID = watchedXrealDisplayID ?? detectXrealDisplayID() {
            try syncLayout2D(profile: profile, xrealDisplayID: xrealID)
        }

        let managed =
            stateLock.withLock { managedBySpecID[spec.id] }
            ?? ManagedDisplay(
                specID: spec.id,
                displayID: handle.displayID,
                frame2D: CGDisplayBounds(handle.displayID)
            )
        onDisplaysChanged?(managedDisplays())
        return managed
    }

    public func removeDisplay(specID: String, in profile: WorkspaceProfile) throws {
        let removed: SVDVirtualDisplayHandle? = stateLock.withLock {
            managedBySpecID.removeValue(forKey: specID)
            return handlesBySpecID.removeValue(forKey: specID)
        }
        guard let removed else {
            throw VirtualDisplayManagerError.displayNotFound(specID: specID)
        }
        removed.invalidate()

        if let xrealID = watchedXrealDisplayID ?? detectXrealDisplayID() {
            try? syncLayout2D(profile: profile, xrealDisplayID: xrealID)
        }
        onDisplaysChanged?(managedDisplays())
    }

    public func updateDisplayMode(specID: String, spec: VirtualScreenSpec) throws {
        let handle: SVDVirtualDisplayHandle? = stateLock.withLock {
            handlesBySpecID[specID]
        }
        guard let handle else {
            throw VirtualDisplayManagerError.displayNotFound(specID: specID)
        }
        let ok = SVDCGVirtualDisplayBridge.applyMode(
            to: handle,
            logicalWidth: spec.logicalWidth,
            logicalHeight: spec.logicalHeight,
            hiDPI: spec.hiDPI,
            refreshHz: spec.refreshHz
        )
        guard ok else {
            throw VirtualDisplayManagerError.displayModeUpdateFailed(specID: specID)
        }
        let updated = ManagedDisplay(
            specID: specID,
            displayID: handle.displayID,
            frame2D: CGDisplayBounds(handle.displayID)
        )
        stateLock.withLock {
            managedBySpecID[specID] = updated
        }
        onDisplaysChanged?(managedDisplays())
    }

    /// Computes contiguous 2D origins from 3D anchor specs and applies them via CoreGraphics.
    public func syncLayout2D(
        profile: WorkspaceProfile,
        xrealDisplayID: CGDirectDisplayID
    ) throws {
        let physicalID = detectPhysicalMainDisplayID()
        let physSize: CGSize? = physicalID.map { CGDisplayBounds($0).size }
        let xrealSize = CGDisplayBounds(xrealDisplayID).size

        let layout = DisplayLayout2DSolver.computeLayout(
            profile: profile,
            physicalDisplaySize: physSize,
            xrealDisplaySize: xrealSize
        )

        var configRef: CGDisplayConfigRef?
        let beginErr = CGBeginDisplayConfiguration(&configRef)
        guard beginErr == .success, let config = configRef else {
            throw VirtualDisplayManagerError.displayConfigBeginFailed(beginErr)
        }

        let handles = stateLock.withLock { handlesBySpecID }
        for (specID, frame) in layout.virtualFrames {
            guard let handle = handles[specID], handle.isValid else { continue }
            CGConfigureDisplayOrigin(
                config,
                handle.displayID,
                Int32(frame.origin.x.rounded()),
                Int32(frame.origin.y.rounded())
            )
        }
        if let physicalID, let physFrame = layout.physicalFrame {
            CGConfigureDisplayOrigin(
                config,
                physicalID,
                Int32(physFrame.origin.x.rounded()),
                Int32(physFrame.origin.y.rounded())
            )
        }
        CGConfigureDisplayOrigin(
            config,
            xrealDisplayID,
            Int32(layout.xrealFrame.origin.x.rounded()),
            Int32(layout.xrealFrame.origin.y.rounded())
        )

        let completeErr = CGCompleteDisplayConfiguration(config, .forSession)
        guard completeErr == .success else {
            CGCancelDisplayConfiguration(config)
            throw VirtualDisplayManagerError.displayConfigCompleteFailed(completeErr)
        }

        var updatedManaged: [String: ManagedDisplay] = [:]
        for spec in profile.displays {
            guard let handle = handles[spec.id], handle.isValid else { continue }
            let actualFrame = CGDisplayBounds(handle.displayID)
            let frame =
                actualFrame.width > 0 ? actualFrame : (layout.virtualFrames[spec.id] ?? .zero)
            updatedManaged[spec.id] = ManagedDisplay(
                specID: spec.id,
                displayID: handle.displayID,
                frame2D: frame
            )
        }
        stateLock.withLock {
            managedBySpecID = updatedManaged
        }
    }

    /// Computes allowed and blocked display bounds for `MouseRouter`.
    public func mouseRoutingBounds(
        for profile: WorkspaceProfile,
        xrealDisplayID: CGDirectDisplayID
    ) -> (allowed: [CGRect], blocked: [CGRect]) {
        var allowed: [CGRect] = []
        var blocked: [CGRect] = []

        let managed = managedDisplays()
        for item in managed {
            let bounds = CGDisplayBounds(item.displayID)
            allowed.append(bounds.width > 0 ? bounds : item.frame2D)
        }

        if let physicalID = detectPhysicalMainDisplayID() {
            let physBounds = CGDisplayBounds(physicalID)
            if profile.displayMode == .mixed {
                allowed.append(physBounds)
            } else {
                blocked.append(physBounds)
            }
        }

        let xrealBounds = CGDisplayBounds(xrealDisplayID)
        if xrealBounds.width > 0 && xrealBounds.height > 0 {
            blocked.append(xrealBounds)
        }
        return (allowed, blocked)
    }

    /// Idempotent safety teardown: destroys all virtual displays and restores physical display
    /// to primary `(0, 0)` with its saved original brightness.
    public func teardownAndRestorePhysical() {
        unregisterDisplayReconfigurationCallback()

        let handlesToDestroy: [SVDVirtualDisplayHandle] = stateLock.withLock {
            let all = Array(handlesBySpecID.values)
            handlesBySpecID.removeAll()
            managedBySpecID.removeAll()
            watchedXrealDisplayID = nil
            return all
        }

        for handle in handlesToDestroy {
            handle.invalidate()
        }

        safetyState.runIdempotentRestore { savedPhysID, savedBrightness in
            let physID = savedPhysID ?? self.detectPhysicalMainDisplayID()
            if let physID {
                var configRef: CGDisplayConfigRef?
                if CGBeginDisplayConfiguration(&configRef) == .success, let config = configRef {
                    CGConfigureDisplayOrigin(config, physID, 0, 0)
                    CGCompleteDisplayConfiguration(config, .forSession)
                }
                if let savedBrightness {
                    _ = SVDCGVirtualDisplayBridge.setDisplayBrightness(
                        physID,
                        brightness: savedBrightness
                    )
                }
            }
        }
    }

    // MARK: - Display Reconfiguration (Unplug Detection)

    private func registerDisplayReconfigurationCallback() {
        guard !reconfigurationRegistered else { return }
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let err = CGDisplayRegisterReconfigurationCallback(
            Self.displayReconfigurationCallback,
            selfPtr
        )
        if err == .success {
            reconfigurationRegistered = true
        }
    }

    private func unregisterDisplayReconfigurationCallback() {
        guard reconfigurationRegistered else { return }
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        CGDisplayRemoveReconfigurationCallback(Self.displayReconfigurationCallback, selfPtr)
        reconfigurationRegistered = false
    }

    private static let displayReconfigurationCallback: CGDisplayReconfigurationCallBack = {
        displayID, flags, userInfo in
        guard let userInfo else { return }
        let manager = Unmanaged<VirtualDisplayManager>.fromOpaque(userInfo).takeUnretainedValue()
        manager.handleDisplayReconfiguration(displayID: displayID, flags: flags)
    }

    private func handleDisplayReconfiguration(
        displayID: CGDirectDisplayID,
        flags: CGDisplayChangeSummaryFlags
    ) {
        guard let watched = watchedXrealDisplayID, watched == displayID else { return }
        if flags.contains(.removeFlag) || flags.contains(.disabledFlag) {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.teardownAndRestorePhysical()
                self.onXrealDisconnected?()
            }
        }
    }

    private static func screenName(for displayID: CGDirectDisplayID) -> String {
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
}
