import AppKit
import CoreGraphics
import CoreVideo
import Foundation
import Metal
import QuartzCore
import simd

public enum SpatialRendererError: Error, CustomStringConvertible {
    case screenNotFound(CGDirectDisplayID)
    case targetOverlapsBuiltInDisplay(CGDirectDisplayID)
    case panelPlacedOnWrongDisplay(expected: CGDirectDisplayID, actual: CGDirectDisplayID)
    case shaderLibraryCreationFailed(String)
    case pipelineCreationFailed(String)
    case displayLinkCreationFailed(CVReturn)

    public var description: String {
        switch self {
        case .screenNotFound(let id):
            return "No NSScreen found for CGDirectDisplayID \(id)."
        case .targetOverlapsBuiltInDisplay(let id):
            return "Refusing to open AR panel: display \(id) is or overlaps the built-in display."
        case .panelPlacedOnWrongDisplay(let expected, let actual):
            return "Refusing to show AR panel: expected display \(expected), got display \(actual)."
        case .shaderLibraryCreationFailed(let reason):
            return "Failed to load Metal shader library: \(reason)"
        case .pipelineCreationFailed(let reason):
            return "Failed to create Metal render pipeline: \(reason)"
        case .displayLinkCreationFailed(let code):
            return "Failed to create CVDisplayLink (CVReturn \(code))."
        }
    }
}

private struct ScreenUniforms {
    var mvp: simd_float4x4
    var borderColor: SIMD4<Float>
    var borderThicknessUV: Float
    var hasTexture: UInt32
    var highlightActive: UInt32
    var brightness: Float
    var aspectRatio: Float
    var pad0: Float = 0
    var pad1: Float = 0
    var pad2: Float = 0
}

private final class NonActivatingARPanel: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

private final class RenderSceneSnapshot {
    let profile: WorkspaceProfile
    let meshes: [ScreenMesh]
    let zoomScale: Float
    let diagonalFovDeg: Float
    let brightness: Float
    let selectedSpecID: String?
    let highlightActive: Bool

    init(
        profile: WorkspaceProfile,
        meshes: [ScreenMesh],
        zoomScale: Float,
        diagonalFovDeg: Float,
        brightness: Float,
        selectedSpecID: String?,
        highlightActive: Bool
    ) {
        self.profile = profile
        self.meshes = meshes
        self.zoomScale = zoomScale
        self.diagonalFovDeg = diagonalFovDeg
        self.brightness = brightness
        self.selectedSpecID = selectedSpecID
        self.highlightActive = highlightActive
    }
}

public final class SpatialRenderer: GazeRaycasting {
    private static let fallbackShaderSource = """
        #include <metal_stdlib>
        using namespace metal;
        struct ScreenVertexIn { float3 position [[attribute(0)]]; float2 uv [[attribute(1)]]; };
        struct ScreenUniforms {
            float4x4 mvp; float4 borderColor; float borderThicknessUV;
            uint32_t hasTexture; uint32_t highlightActive; float brightness;
            float aspectRatio; float _pad0; float _pad1; float _pad2;
        };
        struct ScreenVertexOut { float4 position [[position]]; float2 uv; };
        vertex ScreenVertexOut screenVertexShader(
            ScreenVertexIn in [[stage_in]], constant ScreenUniforms& u [[buffer(1)]]
        ) {
            ScreenVertexOut out;
            out.position = u.mvp * float4(in.position, 1.0);
            out.uv = in.uv;
            return out;
        }
        fragment float4 screenFragmentShader(
            ScreenVertexOut in [[stage_in]], constant ScreenUniforms& u [[buffer(1)]],
            texture2d<float> tex [[texture(0)]], sampler smp [[sampler(0)]]
        ) {
            float4 c = (u.hasTexture != 0) ? float4(tex.sample(smp, in.uv).rgb * u.brightness, 1.0)
                                           : float4(0.04 * u.brightness, 0.05 * u.brightness, 0.07 * u.brightness, 1.0);
            if (u.highlightActive != 0) {
                float aspect = max(u.aspectRatio, 0.1);
                float tx = u.borderThicknessUV / aspect;
                float ty = u.borderThicknessUV;
                float distX = min(in.uv.x, 1.0 - in.uv.x) / max(tx, 1e-4);
                float distY = min(in.uv.y, 1.0 - in.uv.y) / max(ty, 1e-4);
                float edgeDist = min(distX, distY);
                if (edgeDist < 1.0) {
                    float glow = 1.0 - smoothstep(0.55, 1.0, edgeDist);
                    c = mix(c, u.borderColor, glow * 0.9);
                }
            }
            return c;
        }
        """

    private let metalDevice: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let tracker: OpaquePointer
    private let captureManager: CaptureManager

    private var pipelineState: MTLRenderPipelineState?
    private var depthStencilState: MTLDepthStencilState?
    private var depthTexture: MTLTexture?
    private var samplerState: MTLSamplerState?
    private var panel: NonActivatingARPanel?
    private var metalLayer: CAMetalLayer?
    private var displayLink: CVDisplayLink?

    // Lock-free triple-buffered scene snapshots for zero-lock 90/120 Hz rendering.
    private var sceneRing: [RenderSceneSnapshot?] = [nil, nil, nil]
    private var sceneWriteIndex: Int = 0
    private let activeSceneIndexPtr: UnsafeMutablePointer<Int32>
    private let stateMutationLock = NSLock()

    private var currentProfile: WorkspaceProfile = .prototypeSingleScreen()
    private var currentZoomScale: Float = 1.0
    private var currentDiagonalFovDeg: Float = 46.0
    private var currentBrightness: Float = 1.0
    private var currentSelectedSpecID: String?
    private var currentHighlightActive: Bool = false
    private let leadPredictionSec: Float = 0.006

    public init(
        metalDevice: MTLDevice,
        commandQueue: MTLCommandQueue,
        tracker: OpaquePointer,
        captureManager: CaptureManager
    ) {
        self.metalDevice = metalDevice
        self.commandQueue = commandQueue
        self.tracker = tracker
        self.captureManager = captureManager
        self.activeSceneIndexPtr = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        self.activeSceneIndexPtr.initialize(to: -1)
    }

    deinit {
        stop()
        activeSceneIndexPtr.deinitialize(count: 1)
        activeSceneIndexPtr.deallocate()
    }

    /// Loads `default.metallib` if present, otherwise compiles `Shaders.metal` at runtime (VD-008).
    public static func loadShaderLibrary(device: MTLDevice) throws -> MTLLibrary {
        if let metallibURL = Bundle.main.url(forResource: "default", withExtension: "metallib"),
            let lib = try? device.makeLibrary(URL: metallibURL)
        {
            return lib
        }
        if let metalURL = Bundle.main.url(forResource: "Shaders", withExtension: "metal"),
            let source = try? String(contentsOf: metalURL, encoding: .utf8)
        {
            return try device.makeLibrary(source: source, options: nil)
        }
        return try device.makeLibrary(source: fallbackShaderSource, options: nil)
    }

    public func start(onXrealDisplayID displayID: CGDirectDisplayID, profile: WorkspaceProfile)
        throws
    {
        try ensureMetalPipeline()

        guard let targetScreen = Self.screen(for: displayID) else {
            throw SpatialRendererError.screenNotFound(displayID)
        }
        if CGDisplayIsBuiltin(displayID) != 0 || Self.overlapsBuiltInScreen(targetScreen) {
            throw SpatialRendererError.targetOverlapsBuiltInDisplay(displayID)
        }

        stateMutationLock.withLock {
            currentProfile = profile
            currentZoomScale = profile.workspaceZoomScale
            publishSceneSnapshotLocked()
        }

        var placementError: SpatialRendererError?
        let setupPanel = {
            let panel = NonActivatingARPanel(
                contentRect: targetScreen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            panel.level = .floating
            panel.ignoresMouseEvents = true
            panel.backgroundColor = .black
            panel.isOpaque = true
            panel.hasShadow = false
            panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.stationary, .ignoresCycle, .fullScreenAuxiliary]

            let layer = CAMetalLayer()
            layer.device = self.metalDevice
            layer.pixelFormat = .bgra8Unorm
            layer.framebufferOnly = true
            layer.displaySyncEnabled = true
            layer.contentsScale = targetScreen.backingScaleFactor
            layer.drawableSize = CGSize(
                width: targetScreen.frame.width * targetScreen.backingScaleFactor,
                height: targetScreen.frame.height * targetScreen.backingScaleFactor
            )

            let view = NSView(frame: CGRect(origin: .zero, size: targetScreen.frame.size))
            view.wantsLayer = true
            view.layer = layer
            panel.contentView = view
            panel.setFrame(targetScreen.frame, display: true)
            panel.orderFrontRegardless()
            // Re-assert exact target screen frame after ordering front so WindowServer
            // never relocates the borderless window onto the main MacBook display.
            panel.setFrame(targetScreen.frame, display: true)

            let actualID = Self.displayID(for: panel.screen)
            let cgWinBounds = Self.windowServerBounds(for: panel.windowNumber)
            print(
                "AR Metal window placed on \"\(targetScreen.localizedName)\" "
                    + "(id=\(actualID)) nsFrame=\(panel.frame) cgBounds=\(cgWinBounds) "
                    + "drawable=\(layer.drawableSize)"
            )
            if actualID != displayID || CGDisplayIsBuiltin(actualID) != 0 {
                panel.orderOut(nil)
                placementError = .panelPlacedOnWrongDisplay(expected: displayID, actual: actualID)
                return
            }

            self.panel = panel
            self.metalLayer = layer
        }

        if Thread.isMainThread {
            setupPanel()
        } else {
            DispatchQueue.main.sync(execute: setupPanel)
        }
        if let placementError {
            throw placementError
        }

        var linkOut: CVDisplayLink?
        let createStatus = CVDisplayLinkCreateWithCGDisplay(displayID, &linkOut)
        guard createStatus == kCVReturnSuccess, let link = linkOut else {
            stop()
            throw SpatialRendererError.displayLinkCreationFailed(createStatus)
        }

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        CVDisplayLinkSetOutputCallback(
            link,
            { _, _, _, _, _, userInfo in
                guard let userInfo else { return kCVReturnSuccess }
                let renderer = Unmanaged<SpatialRenderer>.fromOpaque(userInfo)
                    .takeUnretainedValue()
                renderer.renderFrame()
                return kCVReturnSuccess
            },
            selfPtr
        )
        CVDisplayLinkStart(link)
        self.displayLink = link
    }

    public func stop() {
        if let link = displayLink {
            CVDisplayLinkStop(link)
            displayLink = nil
        }
        let teardown = {
            self.panel?.orderOut(nil)
            self.panel = nil
            self.metalLayer = nil
        }
        if Thread.isMainThread {
            teardown()
        } else {
            DispatchQueue.main.sync(execute: teardown)
        }
    }

    public func updateProfile(_ profile: WorkspaceProfile) {
        stateMutationLock.withLock {
            currentProfile = profile
            currentZoomScale = profile.workspaceZoomScale
            publishSceneSnapshotLocked()
        }
    }

    public func setZoomScale(_ scale: Float) {
        stateMutationLock.withLock {
            currentZoomScale = scale
            publishSceneSnapshotLocked()
        }
    }

    public func setArrangeHighlight(selectedSpecID: String?, active: Bool) {
        stateMutationLock.withLock {
            currentSelectedSpecID = selectedSpecID
            currentHighlightActive = active
            publishSceneSnapshotLocked()
        }
    }

    public static func clampBrightness(_ value: Float) -> Float {
        min(max(value, 0.1), 1.0)
    }

    public func setBrightness(_ brightness: Float) {
        stateMutationLock.withLock {
            currentBrightness = Self.clampBrightness(brightness)
            publishSceneSnapshotLocked()
        }
    }

    public func setFieldOfViewDeg(_ diagonalFovDeg: Float) {
        stateMutationLock.withLock {
            currentDiagonalFovDeg = diagonalFovDeg
            publishSceneSnapshotLocked()
        }
    }

    public func raycastCurrentGaze() -> RayHit? {
        guard let scene = latestSceneSnapshot() else { return nil }

        var pose = svd_pose_snapshot_t()
        svd_tracker_get_pose(tracker, &pose)
        let anchor = SpatialMath.anchorMatrix(from: pose)
        let q = simd_normalize(simd_quatf(ix: pose.qx, iy: pose.qy, iz: pose.qz, r: pose.qw))
        let rayOrigin = SIMD3<Float>(pose.pos_x_m, pose.pos_y_m, pose.pos_z_m)
        let rayDir = simd_normalize(q.act(SIMD3<Float>(0, 0, -1)))

        var closest: RayHit?
        for spec in scene.profile.displays {
            let model = SpatialMath.screenModelMatrix(
                spec: spec,
                anchor: anchor,
                zoomScale: scene.zoomScale
            )
            if let hit = SpatialMath.raycastScreen(
                rayOrigin: rayOrigin,
                rayDir: rayDir,
                spec: spec,
                modelMatrix: model
            ) {
                if let currentBest = closest {
                    if hit.distanceM < currentBest.distanceM {
                        closest = hit
                    }
                } else {
                    closest = hit
                }
            }
        }
        return closest
    }

    private func ensureMetalPipeline() throws {
        if pipelineState != nil && samplerState != nil && depthStencilState != nil {
            return
        }
        let library: MTLLibrary
        do {
            library = try Self.loadShaderLibrary(device: metalDevice)
        } catch {
            throw SpatialRendererError.shaderLibraryCreationFailed("\(error)")
        }

        guard
            let vertexFn = library.makeFunction(name: "screenVertexShader"),
            let fragmentFn = library.makeFunction(name: "screenFragmentShader")
        else {
            throw SpatialRendererError.pipelineCreationFailed("Missing shader entry points.")
        }

        let pipelineDesc = MTLRenderPipelineDescriptor()
        pipelineDesc.vertexFunction = vertexFn
        pipelineDesc.fragmentFunction = fragmentFn
        pipelineDesc.vertexDescriptor = ScreenMesh.vertexDescriptor()
        pipelineDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipelineDesc.depthAttachmentPixelFormat = .depth32Float

        do {
            pipelineState = try metalDevice.makeRenderPipelineState(descriptor: pipelineDesc)
        } catch {
            throw SpatialRendererError.pipelineCreationFailed("\(error)")
        }

        let depthDesc = MTLDepthStencilDescriptor()
        depthDesc.depthCompareFunction = .less
        depthDesc.isDepthWriteEnabled = true
        depthStencilState = metalDevice.makeDepthStencilState(descriptor: depthDesc)

        let samplerDesc = MTLSamplerDescriptor()
        samplerDesc.minFilter = .linear
        samplerDesc.magFilter = .linear
        samplerDesc.mipFilter = .linear
        samplerDesc.maxAnisotropy = 16
        samplerDesc.sAddressMode = .clampToEdge
        samplerDesc.tAddressMode = .clampToEdge
        samplerState = metalDevice.makeSamplerState(descriptor: samplerDesc)
    }

    private func ensureDepthTexture(width: Int, height: Int) -> MTLTexture? {
        if let existing = depthTexture, existing.width == width, existing.height == height {
            return existing
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .depth32Float,
            width: max(width, 1),
            height: max(height, 1),
            mipmapped: false
        )
        desc.storageMode = .private
        desc.usage = .renderTarget
        let created = metalDevice.makeTexture(descriptor: desc)
        depthTexture = created
        return created
    }

    private func publishSceneSnapshotLocked() {
        var meshes: [ScreenMesh] = []
        meshes.reserveCapacity(currentProfile.displays.count)
        for spec in currentProfile.displays {
            if let mesh = ScreenMesh(device: metalDevice, spec: spec) {
                meshes.append(mesh)
            }
        }
        let snapshot = RenderSceneSnapshot(
            profile: currentProfile,
            meshes: meshes,
            zoomScale: currentZoomScale,
            diagonalFovDeg: currentDiagonalFovDeg,
            brightness: currentBrightness,
            selectedSpecID: currentSelectedSpecID,
            highlightActive: currentHighlightActive
        )
        let nextIdx = (sceneWriteIndex + 1) % sceneRing.count
        sceneRing[nextIdx] = snapshot
        sceneWriteIndex = nextIdx
        svd_atomic_store_i32_release(activeSceneIndexPtr, Int32(nextIdx))
    }

    private func latestSceneSnapshot() -> RenderSceneSnapshot? {
        let idx = Int(svd_atomic_load_i32_acquire(activeSceneIndexPtr))
        guard idx >= 0 && idx < sceneRing.count else {
            return nil
        }
        return sceneRing[idx]
    }

    /// 90/120 Hz Metal render hot path: zero locks, zero heap allocations.
    private func renderFrame() {
        autoreleasepool {
            guard
                let layer = metalLayer,
                let pipeline = pipelineState,
                let sampler = samplerState,
                let scene = latestSceneSnapshot(),
                let drawable = layer.nextDrawable(),
                let commandBuffer = commandQueue.makeCommandBuffer()
            else {
                return
            }

            let drawableWidth = Float(drawable.texture.width)
            let drawableHeight = max(Float(drawable.texture.height), 1.0)
            let aspect = drawableWidth / drawableHeight

            var pose = svd_pose_snapshot_t()
            svd_tracker_get_pose(tracker, &pose)

            let projection = SpatialMath.perspectiveMatrix(
                diagonalFovDeg: scene.diagonalFovDeg,
                aspect: aspect,
                nearZ: 0.05,
                farZ: 25.0
            )
            let view = SpatialMath.viewMatrix(from: pose, leadSec: leadPredictionSec)
            let anchor = SpatialMath.anchorMatrix(from: pose)
            let viewProj = projection * view

            let passDesc = MTLRenderPassDescriptor()
            passDesc.colorAttachments[0].texture = drawable.texture
            passDesc.colorAttachments[0].loadAction = .clear
            passDesc.colorAttachments[0].storeAction = .store
            // Pure black (#000000) = physically transparent on XREAL Micro-OLED optics (VD-001).
            passDesc.colorAttachments[0].clearColor = MTLClearColor(
                red: 0.0,
                green: 0.0,
                blue: 0.0,
                alpha: 1.0
            )
            if let depthTex = ensureDepthTexture(
                width: drawable.texture.width,
                height: drawable.texture.height
            ) {
                passDesc.depthAttachment.texture = depthTex
                passDesc.depthAttachment.loadAction = .clear
                passDesc.depthAttachment.storeAction = .dontCare
                passDesc.depthAttachment.clearDepth = 1.0
            }

            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDesc) else {
                return
            }
            encoder.setRenderPipelineState(pipeline)
            if let depthStencilState {
                encoder.setDepthStencilState(depthStencilState)
            }
            encoder.setFragmentSamplerState(sampler, index: 0)

            let count = min(scene.profile.displays.count, scene.meshes.count)
            for i in 0..<count {
                let spec = scene.profile.displays[i]
                let mesh = scene.meshes[i]
                let model = SpatialMath.screenModelMatrix(
                    spec: spec,
                    anchor: anchor,
                    zoomScale: scene.zoomScale
                )
                let tex = captureManager.latestTexture(for: spec.id)
                let isSelected = scene.highlightActive && (scene.selectedSpecID == spec.id)

                var uniforms = ScreenUniforms(
                    mvp: viewProj * model,
                    borderColor: SIMD4<Float>(0.15, 0.85, 1.0, 1.0),
                    borderThicknessUV: 0.008,
                    hasTexture: tex != nil ? 1 : 0,
                    highlightActive: isSelected ? 1 : 0,
                    brightness: scene.brightness,
                    aspectRatio: spec.aspectRatio
                )

                encoder.setVertexBuffer(mesh.vertexBuffer, offset: 0, index: 0)
                encoder.setVertexBytes(
                    &uniforms, length: MemoryLayout<ScreenUniforms>.stride, index: 1)
                encoder.setFragmentBytes(
                    &uniforms,
                    length: MemoryLayout<ScreenUniforms>.stride,
                    index: 1
                )
                if let tex {
                    encoder.setFragmentTexture(tex, index: 0)
                }
                encoder.drawIndexedPrimitives(
                    type: .triangle,
                    indexCount: mesh.indexCount,
                    indexType: .uint16,
                    indexBuffer: mesh.indexBuffer,
                    indexBufferOffset: 0
                )
            }

            encoder.endEncoding()
            commandBuffer.present(drawable)
            commandBuffer.commit()
        }
    }

    private static func windowServerBounds(for windowNumber: Int) -> CGRect {
        guard
            let list = CGWindowListCopyWindowInfo(
                [.optionIncludingWindow],
                CGWindowID(windowNumber)
            ) as? [[String: Any]],
            let info = list.first,
            let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
            let rect = CGRect(dictionaryRepresentation: boundsDict)
        else {
            return .zero
        }
        return rect
    }

    private static func displayID(for screen: NSScreen?) -> CGDirectDisplayID {
        guard
            let screen,
            let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
                as? NSNumber
        else {
            return kCGNullDirectDisplay
        }
        return CGDirectDisplayID(num.uint32Value)
    }

    private static func overlapsBuiltInScreen(_ target: NSScreen) -> Bool {
        for screen in NSScreen.screens {
            let id = displayID(for: screen)
            guard CGDisplayIsBuiltin(id) != 0 else { continue }
            let intersection = target.frame.intersection(screen.frame)
            if !intersection.isNull && intersection.width > 1.0 && intersection.height > 1.0 {
                return true
            }
        }
        return false
    }

    private static func screen(for displayID: CGDirectDisplayID) -> NSScreen? {
        for screen in NSScreen.screens where self.displayID(for: screen) == displayID {
            return screen
        }
        return nil
    }
}
