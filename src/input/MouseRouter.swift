import ApplicationServices
import CoreGraphics
import Foundation

public enum MouseRouterError: Error, CustomStringConvertible {
    case accessibilityPermissionDenied
    case eventTapCreationFailed

    public var description: String {
        switch self {
        case .accessibilityPermissionDenied:
            return "Accessibility permission is required to run MouseRouter CGEventTap."
        case .eventTapCreationFailed:
            return "Failed to create CGEventTap for MouseRouter."
        }
    }
}

public struct MouseRoutingDecision: Equatable, Sendable {
    public let targetPoint: CGPoint
    public let didRedirect: Bool

    public init(targetPoint: CGPoint, didRedirect: Bool) {
        self.targetPoint = targetPoint
        self.didRedirect = didRedirect
    }
}

/// Pure, offline-testable cursor routing engine:
/// 1. Smoothly maps Y coordinates proportionally across vertical seams between displays of
///    different heights (e.g., Curved Widescreen 1080p <-> Portrait 1600p) so corners never snag.
/// 2. Strictly blocks the cursor from entering `blockedDisplays` (XREAL renderer display, plus
///    physical MacBook in Virtual-Only Mode) and clamps to `allowedDisplays`.
public enum MouseRoutingEngine {
    private static let seamTolerance: CGFloat = 2.0

    public static func routeCursor(
        from prevPoint: CGPoint?,
        to candidatePoint: CGPoint,
        allowedDisplays: [CGRect],
        blockedDisplays: [CGRect]
    ) -> MouseRoutingDecision {
        guard !allowedDisplays.isEmpty else {
            return MouseRoutingDecision(targetPoint: candidatePoint, didRedirect: false)
        }

        // 1. Check for a vertical seam crossing between two allowed displays of different heights.
        if let prev = prevPoint, let srcRect = containingRect(prev, in: allowedDisplays) {
            if let mapped = mapMismatchedVerticalSeam(
                prev: prev,
                candidate: candidatePoint,
                srcRect: srcRect,
                allowedDisplays: allowedDisplays
            ) {
                return MouseRoutingDecision(targetPoint: mapped, didRedirect: true)
            }
        }

        // 2. Allow normal motion if inside an allowed display and not inside any blocked display.
        let inBlocked = blockedDisplays.contains { containsInclusive($0, point: candidatePoint) }
        if !inBlocked, containingRect(candidatePoint, in: allowedDisplays) != nil {
            return MouseRoutingDecision(targetPoint: candidatePoint, didRedirect: false)
        }

        // 3. Clamp strictly back to the nearest allowed display.
        let preferredRect = prevPoint.flatMap { containingRect($0, in: allowedDisplays) }
        let clamped = clampToNearestAllowed(
            point: candidatePoint,
            allowedDisplays: allowedDisplays,
            preferredRect: preferredRect
        )
        return MouseRoutingDecision(targetPoint: clamped, didRedirect: true)
    }

    /// Computes the exact 2D macOS screen coordinate for a 3D `RayHit` on a virtual display.
    public static func cursorPoint(
        for hit: RayHit,
        managedDisplays: [ManagedDisplay]
    ) -> CGPoint? {
        guard let target = managedDisplays.first(where: { $0.specID == hit.specID }) else {
            return nil
        }
        let u = CGFloat(min(max(hit.uv.x, 0.0), 1.0))
        let v = CGFloat(min(max(hit.uv.y, 0.0), 1.0))
        let x = target.frame2D.minX + u * max(target.frame2D.width - 1.0, 0.0)
        let y = target.frame2D.minY + v * max(target.frame2D.height - 1.0, 0.0)
        return CGPoint(x: x, y: y)
    }

    private static func mapMismatchedVerticalSeam(
        prev: CGPoint,
        candidate: CGPoint,
        srcRect: CGRect,
        allowedDisplays: [CGRect]
    ) -> CGPoint? {
        let crossingRight = candidate.x >= srcRect.maxX
        let crossingLeft = candidate.x < srcRect.minX
        guard crossingRight || crossingLeft else {
            return nil
        }

        let neighbor: CGRect? = allowedDisplays.first { dst in
            guard dst != srcRect else { return false }
            guard abs(srcRect.height - dst.height) > 1.0 else { return false }
            if crossingRight {
                return abs(dst.minX - srcRect.maxX) <= seamTolerance
            } else {
                return abs(dst.maxX - srcRect.minX) <= seamTolerance
            }
        }
        guard let dstRect = neighbor else {
            return nil
        }

        // Map source normalized Y [0..1] proportionally onto destination Y [minY .. maxY-1].
        let srcSpan = max(srcRect.height - 1.0, 1.0)
        let refY = min(max(prev.y, srcRect.minY), srcRect.maxY - 1.0)
        let normY = min(max((refY - srcRect.minY) / srcSpan, 0.0), 1.0)
        let dstSpan = max(dstRect.height - 1.0, 0.0)
        let mappedY = dstRect.minY + normY * dstSpan

        let mappedX: CGFloat
        if crossingRight {
            let overshoot = max(candidate.x - srcRect.maxX, 1.0)
            mappedX = min(dstRect.minX + overshoot, dstRect.maxX - 1.0)
        } else {
            let overshoot = max(srcRect.minX - candidate.x, 1.0)
            mappedX = max(dstRect.maxX - overshoot, dstRect.minX)
        }

        return CGPoint(x: mappedX, y: mappedY)
    }

    private static func containingRect(_ point: CGPoint, in rects: [CGRect]) -> CGRect? {
        rects.first { containsInclusive($0, point: point) }
    }

    private static func containsInclusive(_ rect: CGRect, point: CGPoint) -> Bool {
        point.x >= rect.minX && point.x < rect.maxX && point.y >= rect.minY && point.y < rect.maxY
    }

    private static func clamp(_ point: CGPoint, to rect: CGRect) -> CGPoint {
        let maxX = max(rect.minX, rect.maxX - 1.0)
        let maxY = max(rect.minY, rect.maxY - 1.0)
        return CGPoint(
            x: min(max(point.x, rect.minX), maxX),
            y: min(max(point.y, rect.minY), maxY)
        )
    }

    private static func squaredDistance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = a.x - b.x
        let dy = a.y - b.y
        return dx * dx + dy * dy
    }

    private static func clampToNearestAllowed(
        point: CGPoint,
        allowedDisplays: [CGRect],
        preferredRect: CGRect?
    ) -> CGPoint {
        var bestPoint = clamp(point, to: allowedDisplays[0])
        var bestDist = squaredDistance(point, bestPoint)

        for rect in allowedDisplays.dropFirst() {
            let candidate = clamp(point, to: rect)
            let dist = squaredDistance(point, candidate)
            let isTiePreferringCurrent =
                abs(dist - bestDist) < 1e-3 && (preferredRect == rect)
            if dist < bestDist || isTiePreferringCurrent {
                bestDist = dist
                bestPoint = candidate
            }
        }
        return bestPoint
    }
}

/// Layer 3 Single Owner of the global `CGEventTap` cursor guard & seam router.
public final class MouseRouter {
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var allowedDisplays: [CGRect] = []
    private var blockedDisplays: [CGRect] = []
    private var lastAllowedPoint: CGPoint?
    private var isWarping: Bool = false
    private var arrangeInterceptActive: Bool = false
    private weak var arrangeManipulator: ScreenManipulator?
    private let stateLock = NSLock()

    public init() {}

    deinit {
        stop()
    }

    public static func hasAccessibilityPermission() -> Bool {
        AXIsProcessTrusted()
    }

    public static func requestAccessibilityPermission() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    public func start(allowedDisplays: [CGRect], blockedDisplays: [CGRect]) throws {
        guard Self.hasAccessibilityPermission() else {
            throw MouseRouterError.accessibilityPermissionDenied
        }
        stop()

        stateLock.withLock {
            self.allowedDisplays = allowedDisplays
            self.blockedDisplays = blockedDisplays
            self.lastAllowedPoint = nil
        }

        let eventMask: CGEventMask =
            (1 << CGEventType.mouseMoved.rawValue)
            | (1 << CGEventType.leftMouseDown.rawValue)
            | (1 << CGEventType.leftMouseUp.rawValue)
            | (1 << CGEventType.leftMouseDragged.rawValue)
            | (1 << CGEventType.rightMouseDragged.rawValue)
            | (1 << CGEventType.otherMouseDragged.rawValue)
            | (1 << CGEventType.scrollWheel.rawValue)

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        guard
            let tap = CGEvent.tapCreate(
                tap: .cghidEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: eventMask,
                callback: Self.eventTapCallback,
                userInfo: selfPtr
            )
        else {
            throw MouseRouterError.eventTapCreationFailed
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        stateLock.withLock {
            self.eventTap = tap
            self.runLoopSource = source
        }
    }

    public func stop() {
        let (tap, source): (CFMachPort?, CFRunLoopSource?) = stateLock.withLock {
            let t = eventTap
            let s = runLoopSource
            eventTap = nil
            runLoopSource = nil
            lastAllowedPoint = nil
            isWarping = false
            arrangeInterceptActive = false
            arrangeManipulator = nil
            return (t, s)
        }
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
    }

    public func updateTopology(allowedDisplays: [CGRect], blockedDisplays: [CGRect]) {
        stateLock.withLock {
            self.allowedDisplays = allowedDisplays
            self.blockedDisplays = blockedDisplays
        }
    }

    public func setArrangeIntercept(active: Bool, manipulator: ScreenManipulator?) {
        stateLock.withLock {
            self.arrangeInterceptActive = active
            self.arrangeManipulator = active ? manipulator : nil
        }
    }

    /// Warps macOS cursor to the exact point hit by head gaze on a virtual display.
    public func warpCursorToRayHit(_ hit: RayHit, managedDisplays: [ManagedDisplay]) {
        guard let pt = MouseRoutingEngine.cursorPoint(for: hit, managedDisplays: managedDisplays)
        else {
            return
        }
        stateLock.withLock {
            lastAllowedPoint = pt
            isWarping = true
        }
        CGWarpMouseCursorPosition(pt)
        stateLock.withLock {
            isWarping = false
        }
    }

    private static let eventTapCallback: CGEventTapCallBack = { _, type, event, userInfo in
        guard let userInfo else {
            return Unmanaged.passUnretained(event)
        }
        let router = Unmanaged<MouseRouter>.fromOpaque(userInfo).takeUnretainedValue()
        return router.handleEvent(type: type, event: event)
    }

    private func handleEvent(
        type: CGEventType,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let tap = stateLock.withLock { eventTap }
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        let (arrangeActive, manipulator): (Bool, ScreenManipulator?) = stateLock.withLock {
            (arrangeInterceptActive, arrangeManipulator)
        }
        if arrangeActive, let manipulator {
            switch type {
            case .leftMouseDown:
                _ = manipulator.beginGrabGazedScreen()
                return nil
            case .leftMouseDragged:
                let dx = Float(event.getDoubleValueField(.mouseEventDeltaX))
                let dy = Float(event.getDoubleValueField(.mouseEventDeltaY))
                manipulator.handleMouseDrag(dx: dx, dy: dy)
                return nil
            case .leftMouseUp:
                manipulator.endGrabAndAnchor()
                return nil
            case .scrollWheel:
                var deltaY = Float(event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1))
                if abs(deltaY) < 1e-4 {
                    deltaY = Float(event.getDoubleValueField(.scrollWheelEventDeltaAxis1))
                }
                let shift = event.flags.contains(.maskShift)
                let option = event.flags.contains(.maskAlternate)
                manipulator.handleScroll(deltaY: deltaY, shift: shift, option: option)
                return nil
            default:
                break
            }
        } else if type == .leftMouseDown || type == .leftMouseUp || type == .scrollWheel {
            return Unmanaged.passUnretained(event)
        }

        let (allowed, blocked, prev, warping): ([CGRect], [CGRect], CGPoint?, Bool) =
            stateLock.withLock {
                (allowedDisplays, blockedDisplays, lastAllowedPoint, isWarping)
            }
        guard !warping, !allowed.isEmpty else {
            return Unmanaged.passUnretained(event)
        }

        let candidate = event.location
        let decision = MouseRoutingEngine.routeCursor(
            from: prev,
            to: candidate,
            allowedDisplays: allowed,
            blockedDisplays: blocked
        )

        stateLock.withLock {
            lastAllowedPoint = decision.targetPoint
        }

        if decision.didRedirect {
            event.location = decision.targetPoint
            stateLock.withLock { isWarping = true }
            CGWarpMouseCursorPosition(decision.targetPoint)
            stateLock.withLock { isWarping = false }
        }
        return Unmanaged.passUnretained(event)
    }
}
