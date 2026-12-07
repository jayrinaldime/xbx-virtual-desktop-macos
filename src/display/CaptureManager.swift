import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import Metal
import ScreenCaptureKit

public enum CaptureManagerError: Error, CustomStringConvertible {
    case screenRecordingDenied
    case displayNotFound(CGDirectDisplayID)
    case textureCacheCreationFailed(CVReturn)

    public var description: String {
        switch self {
        case .screenRecordingDenied:
            return "Screen Recording permission is not granted."
        case .displayNotFound(let displayID):
            return "SCDisplay not found for CGDirectDisplayID \(displayID)."
        case .textureCacheCreationFailed(let status):
            return "Failed to create CVMetalTextureCache (CVReturn \(status))."
        }
    }
}

/// Lock-free triple-buffered texture ring for a single virtual display.
/// Writer (SCK capture queue) writes into `(active + 1) % 3` and publishes via atomic release.
/// Reader (90/120 Hz Metal render thread) reads `active` via atomic acquire with zero locks.
public final class AtomicTextureSlot: @unchecked Sendable {
    public let specID: String
    private var ring: [MTLTexture?] = [nil, nil, nil]
    private let activeIndexPtr: UnsafeMutablePointer<Int32>
    private var writeIndex: Int = 0

    public init(specID: String) {
        self.specID = specID
        self.activeIndexPtr = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        self.activeIndexPtr.initialize(to: -1)
    }

    deinit {
        activeIndexPtr.deinitialize(count: 1)
        activeIndexPtr.deallocate()
    }

    /// Returns a reusable mipmapped destination texture for the next write slot,
    /// reallocating only when frame dimensions change.
    public func nextWritableTexture(
        device: MTLDevice,
        width: Int,
        height: Int
    ) -> (texture: MTLTexture, slotIndex: Int)? {
        let nextIdx = (writeIndex + 1) % ring.count
        if let existing = ring[nextIdx],
            existing.width == width,
            existing.height == height
        {
            return (existing, nextIdx)
        }

        let maxDim = max(width, height)
        let mipLevels = max(1, Int(floor(log2(Double(maxDim)))) + 1)
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: mipLevels > 1
        )
        desc.mipmapLevelCount = mipLevels
        desc.storageMode = .private
        desc.usage = [.shaderRead, .renderTarget]

        guard let created = device.makeTexture(descriptor: desc) else {
            return nil
        }
        ring[nextIdx] = created
        return (created, nextIdx)
    }

    /// Publishes `slotIndex` as the latest texture (or stores a directly provided texture).
    public func publish(slotIndex: Int) {
        writeIndex = slotIndex
        svd_atomic_store_i32_release(activeIndexPtr, Int32(slotIndex))
    }

    /// Directly publishes an external texture into the next ring slot (useful for unit tests).
    public func publish(texture: MTLTexture) {
        let nextIdx = (writeIndex + 1) % ring.count
        ring[nextIdx] = texture
        writeIndex = nextIdx
        svd_atomic_store_i32_release(activeIndexPtr, Int32(nextIdx))
    }

    /// Lock-free read for the Metal render hot path.
    public func latestTexture() -> MTLTexture? {
        let idx = Int(svd_atomic_load_i32_acquire(activeIndexPtr))
        guard idx >= 0 && idx < ring.count else {
            return nil
        }
        return ring[idx]
    }
}

/// Manages a fixed-capacity table of `AtomicTextureSlot`s so the render thread performs
/// lock-free reads with zero heap allocations.
public final class TextureSlotStore: @unchecked Sendable {
    private static let maxSlots = 16
    private var slots: [AtomicTextureSlot?]
    private let countPtr: UnsafeMutablePointer<Int32>
    private let mutationLock = NSLock()

    public init() {
        self.slots = Array(repeating: nil, count: Self.maxSlots)
        self.countPtr = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        self.countPtr.initialize(to: 0)
    }

    deinit {
        countPtr.deinitialize(count: 1)
        countPtr.deallocate()
    }

    public func registerSlot(for specID: String) -> AtomicTextureSlot {
        mutationLock.lock()
        defer { mutationLock.unlock() }

        let currentCount = Int(svd_atomic_load_i32_acquire(countPtr))
        for i in 0..<currentCount {
            if let existing = slots[i], existing.specID == specID {
                return existing
            }
        }

        let slot = AtomicTextureSlot(specID: specID)
        if currentCount < Self.maxSlots {
            slots[currentCount] = slot
            svd_atomic_store_i32_release(countPtr, Int32(currentCount + 1))
        }
        return slot
    }

    public func removeSlot(for specID: String) {
        mutationLock.lock()
        defer { mutationLock.unlock() }

        let currentCount = Int(svd_atomic_load_i32_acquire(countPtr))
        var remaining: [AtomicTextureSlot] = []
        remaining.reserveCapacity(currentCount)
        for i in 0..<currentCount {
            if let slot = slots[i], slot.specID != specID {
                remaining.append(slot)
            }
        }
        svd_atomic_store_i32_release(countPtr, 0)
        for i in 0..<Self.maxSlots {
            slots[i] = i < remaining.count ? remaining[i] : nil
        }
        svd_atomic_store_i32_release(countPtr, Int32(remaining.count))
    }

    public func removeAll() {
        mutationLock.lock()
        defer { mutationLock.unlock() }

        svd_atomic_store_i32_release(countPtr, 0)
        for i in 0..<Self.maxSlots {
            slots[i] = nil
        }
    }

    /// Lock-free lookup called at 90/120 Hz on the Metal render thread.
    public func latestTexture(for specID: String) -> MTLTexture? {
        let count = Int(svd_atomic_load_i32_acquire(countPtr))
        for i in 0..<count {
            if let slot = slots[i], slot.specID == specID {
                return slot.latestTexture()
            }
        }
        return nil
    }
}

private final class DisplayStreamOutput: NSObject, SCStreamOutput, SCStreamDelegate {
    private let metalDevice: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let textureCache: CVMetalTextureCache
    private let slot: AtomicTextureSlot

    init(
        metalDevice: MTLDevice,
        commandQueue: MTLCommandQueue,
        textureCache: CVMetalTextureCache,
        slot: AtomicTextureSlot
    ) {
        self.metalDevice = metalDevice
        self.commandQueue = commandQueue
        self.textureCache = textureCache
        self.slot = slot
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of outputType: SCStreamOutputType
    ) {
        guard outputType == .screen, CMSampleBufferIsValid(sampleBuffer) else {
            return
        }
        guard let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        let width = CVPixelBufferGetWidth(imageBuffer)
        let height = CVPixelBufferGetHeight(imageBuffer)
        guard width > 0 && height > 0 else {
            return
        }

        var cvTextureOut: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            textureCache,
            imageBuffer,
            nil,
            .bgra8Unorm,
            width,
            height,
            0,
            &cvTextureOut
        )
        guard status == kCVReturnSuccess,
            let cvTexture = cvTextureOut,
            let srcTexture = CVMetalTextureGetTexture(cvTexture)
        else {
            return
        }

        guard
            let target = slot.nextWritableTexture(
                device: metalDevice,
                width: width,
                height: height
            ),
            let commandBuffer = commandQueue.makeCommandBuffer(),
            let blit = commandBuffer.makeBlitCommandEncoder()
        else {
            return
        }

        blit.copy(
            from: srcTexture,
            sourceSlice: 0,
            sourceLevel: 0,
            sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
            sourceSize: MTLSize(width: width, height: height, depth: 1),
            to: target.texture,
            destinationSlice: 0,
            destinationLevel: 0,
            destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
        )
        if target.texture.mipmapLevelCount > 1 {
            blit.generateMipmaps(for: target.texture)
        }
        blit.endEncoding()
        commandBuffer.commit()

        // Publish immediately on the same serial MTLCommandQueue so the render thread's
        // subsequent command buffer reads the completed mipmapped texture with zero CPU stall.
        slot.publish(slotIndex: target.slotIndex)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        // Stream teardown or display disconnect; handled at lifecycle level.
    }
}

public final class CaptureManager {
    private struct ActiveCapture {
        let stream: SCStream
        let output: DisplayStreamOutput
        let queue: DispatchQueue
    }

    private let metalDevice: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let textureCache: CVMetalTextureCache?
    private let slotStore = TextureSlotStore()
    private var activeCaptures: [String: ActiveCapture] = [:]
    private let stateLock = NSLock()

    public init(metalDevice: MTLDevice, commandQueue: MTLCommandQueue) {
        self.metalDevice = metalDevice
        self.commandQueue = commandQueue
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, metalDevice, nil, &cache)
        self.textureCache = cache
    }

    public static func hasScreenRecordingPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    public static func requestScreenRecordingPermission() {
        _ = CGRequestScreenCaptureAccess()
    }

    /// Authoritative async ScreenCaptureKit check. On newer macOS releases,
    /// `CGPreflightScreenCaptureAccess()` can return false negatives for ad-hoc signed
    /// bundles even when ScreenCaptureKit access is granted in System Settings.
    public static func verifyScreenRecordingAccess() async -> Bool {
        if CGPreflightScreenCaptureAccess() {
            return true
        }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: false
            )
            return !content.displays.isEmpty
        } catch {
            return false
        }
    }

    /// Pure offline-testable builder for `SCStreamConfiguration`.
    public static func makeStreamConfiguration(for spec: VirtualScreenSpec) -> SCStreamConfiguration
    {
        let validated = SVDValidateDisplayMode(
            spec.logicalWidth,
            spec.logicalHeight,
            spec.hiDPI,
            spec.refreshHz
        )
        let config = SCStreamConfiguration()
        config.width = Int(validated.backingWidth)
        config.height = Int(validated.backingHeight)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(
            value: 1,
            timescale: CMTimeScale(max(24, Int32(validated.refreshHz.rounded())))
        )
        config.showsCursor = true
        config.queueDepth = 3
        config.scalesToFit = false
        config.colorSpaceName = CGColorSpace.sRGB
        return config
    }

    public func startCapturing(displays: [ManagedDisplay], specs: [VirtualScreenSpec]) async throws
    {
        let specByID = Dictionary(uniqueKeysWithValues: specs.map { ($0.id, $0) })
        for display in displays {
            guard let spec = specByID[display.specID] else { continue }
            try await addCapture(display: display, spec: spec)
        }
    }

    public func addCapture(display: ManagedDisplay, spec: VirtualScreenSpec) async throws {
        guard Self.hasScreenRecordingPermission() else {
            throw CaptureManagerError.screenRecordingDenied
        }
        guard let cache = textureCache else {
            throw CaptureManagerError.textureCacheCreationFailed(kCVReturnError)
        }

        let shareable = try await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: false
        )
        guard let scDisplay = shareable.displays.first(where: { $0.displayID == display.displayID })
        else {
            throw CaptureManagerError.displayNotFound(display.displayID)
        }

        let filter = SCContentFilter(display: scDisplay, excludingWindows: [])
        let config = Self.makeStreamConfiguration(for: spec)
        let slot = slotStore.registerSlot(for: spec.id)
        let output = DisplayStreamOutput(
            metalDevice: metalDevice,
            commandQueue: commandQueue,
            textureCache: cache,
            slot: slot
        )
        let queue = DispatchQueue(
            label: "com.jayrinaldime.SpatialVirtualDesktop.capture.\(spec.id)",
            qos: .userInteractive
        )

        let stream = SCStream(filter: filter, configuration: config, delegate: output)
        try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()

        let previous: ActiveCapture? = stateLock.withLock {
            let old = activeCaptures[spec.id]
            activeCaptures[spec.id] = ActiveCapture(stream: stream, output: output, queue: queue)
            return old
        }

        if let previous {
            try? await previous.stream.stopCapture()
        }
    }

    public func stopCapture(specID: String) async {
        let capture: ActiveCapture? = stateLock.withLock {
            activeCaptures.removeValue(forKey: specID)
        }

        if let capture {
            try? await capture.stream.stopCapture()
        }
        slotStore.removeSlot(for: specID)
    }

    public func stopAll() async {
        let captures: [ActiveCapture] = stateLock.withLock {
            let current = Array(activeCaptures.values)
            activeCaptures.removeAll()
            return current
        }

        for capture in captures {
            try? await capture.stream.stopCapture()
        }
        slotStore.removeAll()
    }

    /// Lock-free read called by `SpatialRenderer` at 90/120 Hz.
    public func latestTexture(for specID: String) -> MTLTexture? {
        slotStore.latestTexture(for: specID)
    }
}
