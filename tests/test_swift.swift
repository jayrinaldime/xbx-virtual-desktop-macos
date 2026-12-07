import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import Metal
import ScreenCaptureKit
import simd

private func check(_ condition: Bool, _ message: String) {
    if !condition {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private func testXrealSmoke() {
    let count = xreal_xbx_count_interfaces()
    check(count >= 0, "xreal_xbx_count_interfaces returned negative: \(count)")
    print("[PASS] Swift smoke test (xreal_xbx_count_interfaces = \(count))")
}

private func testVirtualDisplayModeValidation() {
    let landscape = SVDValidateDisplayMode(1920, 1080, true, 60.0)
    check(landscape.logicalWidth == 1920, "landscape logicalWidth")
    check(landscape.logicalHeight == 1080, "landscape logicalHeight")
    check(landscape.backingWidth == 3840, "landscape 2x HiDPI backingWidth")
    check(landscape.backingHeight == 2160, "landscape 2x HiDPI backingHeight")
    check(landscape.hiDPI.boolValue, "landscape hiDPI")
    check(!landscape.isPortrait.boolValue, "landscape isPortrait should be false")
    check(landscape.refreshHz == 60.0, "landscape refreshHz")

    let portrait = SVDValidateDisplayMode(900, 1600, true, 90.0)
    check(portrait.logicalWidth == 900, "portrait logicalWidth")
    check(portrait.logicalHeight == 1600, "portrait logicalHeight")
    check(portrait.backingWidth == 1800, "portrait 2x HiDPI backingWidth")
    check(portrait.backingHeight == 3200, "portrait 2x HiDPI backingHeight")
    check(portrait.isPortrait.boolValue, "portrait isPortrait should be true")

    let clampedZero = SVDValidateDisplayMode(0, 0, false, 0.0)
    check(clampedZero.logicalWidth == 320, "clamped min logicalWidth")
    check(clampedZero.logicalHeight == 320, "clamped min logicalHeight")
    check(clampedZero.backingWidth == 320, "non-HiDPI backingWidth")
    check(clampedZero.refreshHz == 60.0, "zero refresh defaults to 60 Hz")

    let clampedHuge = SVDValidateDisplayMode(99_999, 99_999, true, 500.0)
    check(clampedHuge.logicalWidth == 3840, "clamped max HiDPI logicalWidth")
    check(clampedHuge.backingWidth == 7680, "clamped max HiDPI backingWidth")
    check(clampedHuge.refreshHz == 120.0, "clamped max refreshHz")

    print("[PASS] CGVirtualDisplay mode validation (landscape, portrait, HiDPI, clamping)")
}

private func testSeparateSpacesParser() {
    check(SVDParseSeparateSpacesPreference(nil), "nil defaults to separate spaces ON")
    check(
        SVDParseSeparateSpacesPreference(NSNumber(value: false)),
        "spans-displays=false means separate spaces ON"
    )
    check(
        !SVDParseSeparateSpacesPreference(NSNumber(value: true)),
        "spans-displays=true means separate spaces OFF"
    )
    print("[PASS] Separate Spaces preference parser")
}

private func testCaptureManagerConfigAndSlotStore() {
    let spec = VirtualScreenSpec(
        id: "curved_main",
        label: "Curved",
        logicalWidth: 2560,
        logicalHeight: 1080,
        hiDPI: true,
        refreshHz: 90.0
    )
    let cfg = CaptureManager.makeStreamConfiguration(for: spec)
    check(cfg.width == 5120, "SCStreamConfiguration 2x HiDPI width")
    check(cfg.height == 2160, "SCStreamConfiguration 2x HiDPI height")
    check(cfg.pixelFormat == kCVPixelFormatType_32BGRA, "SCStreamConfiguration 32BGRA format")
    check(cfg.showsCursor, "SCStreamConfiguration showsCursor must be true")
    check(
        cfg.minimumFrameInterval.value == 1 && cfg.minimumFrameInterval.timescale == 90,
        "SCStreamConfiguration 90 Hz frame interval"
    )

    guard let device = MTLCreateSystemDefaultDevice() else {
        fputs("FAIL: MTLCreateSystemDefaultDevice returned nil\n", stderr)
        exit(1)
    }
    let store = TextureSlotStore()
    check(store.latestTexture(for: "curved_main") == nil, "empty store returns nil")

    let slot = store.registerSlot(for: "curved_main")
    check(slot.latestTexture() == nil, "fresh slot returns nil before publish")

    guard let target1 = slot.nextWritableTexture(device: device, width: 64, height: 64) else {
        fputs("FAIL: nextWritableTexture returned nil\n", stderr)
        exit(1)
    }
    check(target1.texture.mipmapLevelCount > 1, "writable texture should be mipmapped")
    slot.publish(slotIndex: target1.slotIndex)
    check(
        store.latestTexture(for: "curved_main")?.width == 64,
        "published texture visible via lock-free lookup"
    )

    guard let target2 = slot.nextWritableTexture(device: device, width: 128, height: 64) else {
        fputs("FAIL: nextWritableTexture resize returned nil\n", stderr)
        exit(1)
    }
    slot.publish(slotIndex: target2.slotIndex)
    check(
        store.latestTexture(for: "curved_main")?.width == 128,
        "resized texture replaces published texture"
    )

    store.removeSlot(for: "curved_main")
    check(store.latestTexture(for: "curved_main") == nil, "removed slot returns nil")

    print("[PASS] CaptureManager SCStreamConfiguration builder & lock-free TextureSlotStore")
}

private func testScreenMeshAndSpatialMath() {
    let geom = ScreenMesh.buildFlatQuad(widthM: 1.6, heightM: 0.9)
    check(geom.vertices.count == 4, "flat quad has 4 vertices")
    check(geom.indices == [0, 1, 2, 0, 2, 3], "flat quad has 2 CCW triangles")
    check(abs(geom.vertices[0].position.x - (-0.8)) < 1e-5, "top-left X")
    check(abs(geom.vertices[0].position.y - 0.45) < 1e-5, "top-left Y")
    check(geom.vertices[0].uv == SIMD2<Float>(0, 0), "top-left UV (0,0)")
    check(geom.vertices[2].uv == SIMD2<Float>(1, 1), "bottom-right UV (1,1)")

    // Perspective projection (~46 deg diagonal FOV, 16:9).
    let aspect: Float = 16.0 / 9.0
    let proj = SpatialMath.perspectiveMatrix(
        diagonalFovDeg: 46.0,
        aspect: aspect,
        nearZ: 0.1,
        farZ: 20.0
    )
    let tanHalfV = 1.0 / proj.columns.1.y
    let tanHalfH = 1.0 / proj.columns.0.x
    let diagFovDeg = SpatialMath.radiansToDegrees(
        2.0 * atan(sqrt(tanHalfV * tanHalfV + tanHalfH * tanHalfH)))
    check(abs(diagFovDeg - 46.0) < 0.05, "perspective diagonal FOV matches 46 deg")
    // Point at (0, 0, -0.1) maps to NDC z = 0; (0, 0, -20.0) maps to NDC z = 1.
    let nearClip = proj * SIMD4<Float>(0, 0, -0.1, 1)
    let farClip = proj * SIMD4<Float>(0, 0, -20.0, 1)
    check(abs(nearClip.z / nearClip.w) < 1e-4, "Metal NDC nearZ == 0")
    check(abs((farClip.z / farClip.w) - 1.0) < 1e-4, "Metal NDC farZ == 1")

    // Gyro-lead quaternion prediction: 100 deg/s around +Y for 0.01 s -> +1.0 deg yaw.
    let identity = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    let pred = SpatialMath.predictOrientation(
        quat: identity,
        gyroDps: SIMD3<Float>(0, 100.0, 0),
        leadSec: 0.01
    )
    let expected = simd_quatf(
        angle: SpatialMath.degreesToRadians(1.0),
        axis: SIMD3<Float>(0, 1, 0)
    )
    check(abs(simd_dot(pred, expected)) > 0.99999, "gyro lead prediction accuracy")

    // Raycast hit center of flat screen at z = -1.6 m.
    let spec = VirtualScreenSpec(
        id: "flat_test",
        label: "Flat",
        logicalWidth: 1920,
        logicalHeight: 1080,
        widthM: 1.6,
        anchorPosM: [0.0, 0.0, -1.6],
        anchorEulerDeg: [0.0, 0.0, 0.0]
    )
    let model = SpatialMath.screenModelMatrix(
        spec: spec,
        anchor: matrix_identity_float4x4,
        zoomScale: 1.0
    )
    let hit = SpatialMath.raycastScreen(
        rayOrigin: SIMD3<Float>(0, 0, 0),
        rayDir: SIMD3<Float>(0, 0, -1),
        spec: spec,
        modelMatrix: model
    )
    check(hit != nil, "center ray hits flat screen")
    if let hit {
        check(
            abs(hit.uv.x - 0.5) < 1e-4 && abs(hit.uv.y - 0.5) < 1e-4, "center hit UV == (0.5, 0.5)")
        check(abs(hit.distanceM - 1.6) < 1e-4, "center hit distance == 1.6 m")
    }

    // Verify runtime Metal shader compilation works cleanly on this host (VD-008).
    guard let device = MTLCreateSystemDefaultDevice() else {
        fputs("FAIL: MTLCreateSystemDefaultDevice returned nil\n", stderr)
        exit(1)
    }
    do {
        let lib = try SpatialRenderer.loadShaderLibrary(device: device)
        check(lib.makeFunction(name: "screenVertexShader") != nil, "screenVertexShader compiled")
        check(
            lib.makeFunction(name: "screenFragmentShader") != nil, "screenFragmentShader compiled")
    } catch {
        fputs("FAIL: loadShaderLibrary threw \(error)\n", stderr)
        exit(1)
    }

    check(abs(SpatialRenderer.clampBrightness(-0.5) - 0.1) < 1e-5, "brightness clamps min to 0.1")
    check(abs(SpatialRenderer.clampBrightness(0.65) - 0.65) < 1e-5, "brightness preserves in-range")
    check(abs(SpatialRenderer.clampBrightness(2.5) - 1.0) < 1e-5, "brightness clamps max to 1.0")

    print(
        "[PASS] ScreenMesh flat quad, 46-deg perspective, gyro-lead, raycast, brightness & Metal shader compile"
    )
}

private func testEmergencyHotKeyMonitor() {
    let monitor = EmergencyHotKeyMonitor {}
    check(
        monitor.start(), "EmergencyHotKeyMonitor registers global '0' and Cmd+Opt+Ctrl+Esc hotkeys")
    monitor.stop()
    print("[PASS] EmergencyHotKeyMonitor global '0' & Cmd+Opt+Ctrl+Esc registration")
}

private func testCurvedAndPortraitMeshes() {
    let curvedSpec = VirtualScreenSpec(
        id: "curved_21_9",
        label: "Curved Widescreen",
        logicalWidth: 2560,
        logicalHeight: 1080,
        hiDPI: true,
        refreshHz: 60.0,
        widthM: 1.65,
        curveRadiusM: 2.0,
        anchorPosM: [0.0, 0.30, -1.75],
        anchorEulerDeg: [0.0, 0.0, 0.0]
    )
    let curvedGeom = ScreenMesh.buildGeometry(for: curvedSpec)
    let expectedSegs = ScreenMesh.defaultCurvedSegments
    check(
        curvedGeom.vertices.count == (expectedSegs + 1) * 2,
        "curved mesh has (48+1)*2 = 98 vertices"
    )
    check(curvedGeom.indices.count == expectedSegs * 6, "curved mesh has 48*6 = 288 indices")

    // Verify arc length along top edge matches widthM within 0.1%.
    var arcLength: Float = 0.0
    for i in 0..<expectedSegs {
        let p0 = curvedGeom.vertices[i * 2].position
        let p1 = curvedGeom.vertices[(i + 1) * 2].position
        arcLength += simd_length(p1 - p0)
    }
    check(
        abs(arcLength - curvedSpec.widthM) < 0.002,
        "curved arc length \(arcLength) matches widthM \(curvedSpec.widthM)"
    )

    // Verify symmetry, concave curvature (+Z at edges, 0 at center), and UV continuity [0..1].
    let midTop = curvedGeom.vertices[(expectedSegs / 2) * 2]
    check(abs(midTop.position.x) < 1e-5, "center vertex X == 0")
    check(abs(midTop.position.z) < 1e-5, "center vertex Z == 0")
    check(abs(midTop.uv.x - 0.5) < 1e-5 && midTop.uv.y == 0.0, "center top UV == (0.5, 0)")

    for i in 0...expectedSegs {
        let leftTop = curvedGeom.vertices[i * 2]
        let leftBot = curvedGeom.vertices[i * 2 + 1]
        let rightTop = curvedGeom.vertices[(expectedSegs - i) * 2]

        check(abs(leftTop.position.x + rightTop.position.x) < 1e-5, "X symmetry at segment \(i)")
        check(abs(leftTop.position.z - rightTop.position.z) < 1e-5, "Z symmetry at segment \(i)")
        check(leftTop.position.z >= -1e-6, "concave curve Z >= 0 toward viewer")
        check(
            abs(leftTop.position.y - curvedSpec.heightM * 0.5) < 1e-5,
            "top Y matches +heightM/2"
        )
        check(
            abs(leftBot.position.y + curvedSpec.heightM * 0.5) < 1e-5,
            "bottom Y matches -heightM/2"
        )
        check(
            leftTop.uv.x >= 0.0 && leftTop.uv.x <= 1.0 && leftTop.uv.y == 0.0
                && leftBot.uv.y == 1.0,
            "UV bounds valid at segment \(i)"
        )
        if i > 0 {
            let prevTop = curvedGeom.vertices[(i - 1) * 2]
            check(leftTop.uv.x > prevTop.uv.x, "UV.x strictly increasing")
        }
    }
    check(curvedGeom.vertices[0].position.z > 0.05, "curved edges bend toward viewer (+Z)")
    check(curvedGeom.vertices[0].uv == SIMD2<Float>(0, 0), "first top UV == (0,0)")
    check(curvedGeom.vertices.last?.uv == SIMD2<Float>(1, 1), "last bottom UV == (1,1)")

    // Verify flat fallback when curveRadiusM == 0 and portrait aspect ratio (height > width).
    let portraitSpec = VirtualScreenSpec(
        id: "portrait_9_16",
        label: "Portrait",
        logicalWidth: 900,
        logicalHeight: 1600,
        hiDPI: true,
        widthM: 0.62,
        curveRadiusM: 0.0
    )
    check(portraitSpec.heightM > portraitSpec.widthM, "portrait heightM > widthM")
    let portraitGeom = ScreenMesh.buildGeometry(for: portraitSpec)
    check(portraitGeom.vertices.count == 4, "flat fallback has 4 vertices")
    check(portraitGeom.indices.count == 6, "flat fallback has 6 indices")
    check(
        abs(portraitGeom.vertices[0].position.y - portraitSpec.heightM * 0.5) < 1e-5,
        "portrait top Y matches tall heightM/2"
    )

    // Verify raycast against curved screen hits center and off-center angles accurately.
    let model = SpatialMath.screenModelMatrix(
        spec: curvedSpec,
        anchor: matrix_identity_float4x4,
        zoomScale: 1.0
    )
    let centerHit = SpatialMath.raycastScreen(
        rayOrigin: SIMD3<Float>(0, 0.30, 0),
        rayDir: SIMD3<Float>(0, 0, -1),
        spec: curvedSpec,
        modelMatrix: model
    )
    check(centerHit != nil, "center ray hits curved screen")
    if let centerHit {
        check(
            abs(centerHit.uv.x - 0.5) < 1e-3 && abs(centerHit.uv.y - 0.5) < 1e-3,
            "curved center hit UV == (0.5, 0.5)"
        )
        check(abs(centerHit.distanceM - 1.75) < 1e-3, "curved center hit distance == 1.75 m")
    }

    // Off-center ray pointing right (+X, -Z) hits curved screen with u > 0.5.
    let rightHit = SpatialMath.raycastScreen(
        rayOrigin: SIMD3<Float>(0, 0.30, 0),
        rayDir: simd_normalize(SIMD3<Float>(0.3, 0, -1)),
        spec: curvedSpec,
        modelMatrix: model
    )
    check(rightHit != nil, "off-center ray hits curved screen")
    if let rightHit {
        check(rightHit.uv.x > 0.55 && rightHit.uv.x < 1.0, "rightward ray hits u > 0.55")
    }

    // Verify multi-screen preset builds Metal meshes cleanly.
    let preset = WorkspaceProfile.mixedCurvedAndPortrait()
    check(preset.displays.count == 2, "mixedCurvedAndPortrait has 2 displays")
    if let device = MTLCreateSystemDefaultDevice() {
        let meshes = preset.displays.compactMap { ScreenMesh(device: device, spec: $0) }
        check(meshes.count == 2, "both curved and portrait Metal meshes created")
        check(meshes[0].indexCount == 288, "curved mesh GPU indexCount == 288")
        check(meshes[1].indexCount == 6, "portrait flat mesh GPU indexCount == 6")
    }

    print("[PASS] Curved 48-seg ScreenMesh, portrait aspect, flat fallback & curved raycast")
}

private func testDisplayLayout2DSolver() {
    let physSize = CGSize(width: 1440, height: 900)
    let xrealSize = CGSize(width: 1920, height: 1080)

    // 1. Mixed Mode: Curved Widescreen above MacBook (0,0) + Portrait contiguously to the right.
    let mixed = WorkspaceProfile.mixedCurvedAndPortrait()
    let mixedLayout = DisplayLayout2DSolver.computeLayout(
        profile: mixed,
        physicalDisplaySize: physSize,
        xrealDisplaySize: xrealSize
    )
    check(
        mixedLayout.primaryTargetID == DisplayLayout2DSolver.physicalMainKey,
        "Mixed Mode keeps physical_main as primary"
    )
    check(
        mixedLayout.physicalFrame == CGRect(x: 0, y: 0, width: 1440, height: 900),
        "Mixed Mode physical frame at (0,0)"
    )
    guard
        let curvedRect = mixedLayout.virtualFrames["curved_main"],
        let portraitRect = mixedLayout.virtualFrames["portrait_right"]
    else {
        fputs("FAIL: Mixed Mode missing virtualFrames\n", stderr)
        exit(1)
    }
    check(curvedRect.maxY == 0.0, "Mixed Mode curved screen bottom touches MacBook top (y=0)")
    check(
        abs(curvedRect.midX - 720.0) <= 1.0,
        "Mixed Mode curved screen centered above MacBook"
    )
    check(
        portraitRect.minX == curvedRect.maxX,
        "Portrait screen is contiguously flush to the right of Curved Widescreen"
    )
    check(
        portraitRect.maxY == 0.0,
        "Portrait screen bottom sits at y=0 without overlapping MacBook"
    )
    check(
        !curvedRect.intersects(portraitRect),
        "Curved and Portrait rects do not overlap"
    )
    if let pf = mixedLayout.physicalFrame {
        check(!curvedRect.intersects(pf), "Curved does not overlap MacBook")
        check(!portraitRect.intersects(pf), "Portrait does not overlap MacBook")
        check(!mixedLayout.xrealFrame.intersects(pf), "XREAL parked outside MacBook")
    }
    check(
        mixedLayout.xrealFrame.minX >= portraitRect.maxX
            && mixedLayout.xrealFrame.minY >= 900.0,
        "XREAL parked at far bottom-right corner"
    )

    // 2. Virtual-Only Mode: Designated primary virtual at (0,0), physical parked off-corner.
    let vOnly = WorkspaceProfile.virtualOnlyCurvedAndPortrait()
    let vOnlyLayout = DisplayLayout2DSolver.computeLayout(
        profile: vOnly,
        physicalDisplaySize: physSize,
        xrealDisplaySize: xrealSize
    )
    check(
        vOnlyLayout.primaryTargetID == "curved_main",
        "Virtual-Only Mode promotes curved_main to primary"
    )
    guard
        let vCurved = vOnlyLayout.virtualFrames["curved_main"],
        let vPortrait = vOnlyLayout.virtualFrames["portrait_right"]
    else {
        fputs("FAIL: Virtual-Only Mode missing virtualFrames\n", stderr)
        exit(1)
    }
    check(
        vCurved == CGRect(x: 0, y: 0, width: 2560, height: 1080),
        "Virtual-Only primary virtual sits at (0,0)"
    )
    check(vPortrait.minX == 2560.0, "Virtual-Only Portrait sits flush at x=2560")
    check(abs(vPortrait.midY - vCurved.midY) <= 1.0, "Virtual-Only Portrait vertically centered")
    check(!vCurved.intersects(vPortrait), "Virtual-Only virtual screens do not overlap")
    if let parkedPhys = vOnlyLayout.physicalFrame {
        check(!parkedPhys.intersects(vCurved), "Parked physical does not overlap primary virtual")
        check(!parkedPhys.intersects(vPortrait), "Parked physical does not overlap portrait")
        check(
            parkedPhys.maxX <= vCurved.minX && parkedPhys.minY >= max(vCurved.maxY, vPortrait.maxY),
            "Parked physical sits at far bottom-left corner"
        )
    }
    check(
        !vOnlyLayout.xrealFrame.intersects(vCurved)
            && !vOnlyLayout.xrealFrame.intersects(vPortrait),
        "XREAL parked cleanly outside virtual displays"
    )

    print("[PASS] DisplayLayout2DSolver (Mixed Mode, Virtual-Only Mode, contiguous & XREAL park)")
}

private func testMouseRoutingEngine() {
    let widescreen = CGRect(x: 0, y: 0, width: 2560, height: 1080)
    let portrait = CGRect(x: 2560, y: -260, width: 900, height: 1600)
    let xreal = CGRect(x: 3460, y: 1340, width: 1920, height: 1080)
    let parkedPhysical = CGRect(x: -1440, y: 1340, width: 1440, height: 900)
    let allowed = [widescreen, portrait]
    let blocked = [xreal, parkedPhysical]

    // 1. Normal movement inside allowed display passes through unredirected.
    let normal = MouseRoutingEngine.routeCursor(
        from: CGPoint(x: 500, y: 500),
        to: CGPoint(x: 520, y: 510),
        allowedDisplays: allowed,
        blockedDisplays: blocked
    )
    check(!normal.didRedirect, "normal movement inside allowed display is not redirected")
    check(normal.targetPoint == CGPoint(x: 520, y: 510), "normal movement preserves point")

    // 2. Entering blocked XREAL display clamps strictly back into allowed displays.
    let intoXreal = MouseRoutingEngine.routeCursor(
        from: CGPoint(x: 3450, y: 1300),
        to: CGPoint(x: 3500, y: 1400),
        allowedDisplays: allowed,
        blockedDisplays: blocked
    )
    check(intoXreal.didRedirect, "entering blocked XREAL triggers clamp redirect")
    check(!xreal.contains(intoXreal.targetPoint), "clamped cursor is outside XREAL display")
    check(portrait.contains(intoXreal.targetPoint), "clamped cursor stays inside portrait display")

    // 3. Entering excluded physical display in Virtual-Only Mode clamps back into widescreen.
    let intoPhysical = MouseRoutingEngine.routeCursor(
        from: CGPoint(x: 10, y: 1070),
        to: CGPoint(x: -200, y: 1400),
        allowedDisplays: allowed,
        blockedDisplays: blocked
    )
    check(intoPhysical.didRedirect, "entering excluded physical display triggers clamp redirect")
    check(
        !parkedPhysical.contains(intoPhysical.targetPoint),
        "clamped cursor is outside blocked physical display"
    )
    check(widescreen.contains(intoPhysical.targetPoint), "clamped cursor stays inside widescreen")

    // 4. Proportional Y-seam mapping: Widescreen (1080) -> Portrait (1600) at top, mid, bottom.
    let crossRightTop = MouseRoutingEngine.routeCursor(
        from: CGPoint(x: 2558, y: 0),
        to: CGPoint(x: 2562, y: 0),
        allowedDisplays: allowed,
        blockedDisplays: blocked
    )
    check(crossRightTop.didRedirect, "crossing Widescreen->Portrait top triggers seam mapping")
    check(
        abs(crossRightTop.targetPoint.y - portrait.minY) < 1.5,
        "top of widescreen maps to top of portrait (\(crossRightTop.targetPoint.y) vs \(portrait.minY))"
    )
    check(portrait.contains(crossRightTop.targetPoint), "mapped top point inside portrait")

    let crossRightMid = MouseRoutingEngine.routeCursor(
        from: CGPoint(x: 2558, y: 539.5),
        to: CGPoint(x: 2562, y: 539.5),
        allowedDisplays: allowed,
        blockedDisplays: blocked
    )
    check(crossRightMid.didRedirect, "crossing Widescreen->Portrait mid triggers seam mapping")
    check(
        abs(crossRightMid.targetPoint.y - (portrait.minY + (portrait.height - 1.0) * 0.5)) < 1.5,
        "mid of widescreen maps to mid of portrait"
    )

    let crossRightBot = MouseRoutingEngine.routeCursor(
        from: CGPoint(x: 2558, y: 1079),
        to: CGPoint(x: 2562, y: 1079),
        allowedDisplays: allowed,
        blockedDisplays: blocked
    )
    check(crossRightBot.didRedirect, "crossing Widescreen->Portrait bottom triggers seam mapping")
    check(
        abs(crossRightBot.targetPoint.y - (portrait.maxY - 1.0)) < 1.5,
        "bottom of widescreen maps to bottom of portrait"
    )

    // 5. Reverse crossing from overhanging top of Portrait (y = -250) -> Widescreen (never snags).
    let crossLeftOverhang = MouseRoutingEngine.routeCursor(
        from: CGPoint(x: 2561, y: -250),
        to: CGPoint(x: 2558, y: -250),
        allowedDisplays: allowed,
        blockedDisplays: blocked
    )
    check(crossLeftOverhang.didRedirect, "crossing Portrait overhang->Widescreen maps smoothly")
    check(
        widescreen.contains(crossLeftOverhang.targetPoint),
        "overhang crossing lands inside widescreen near top"
    )
    check(crossLeftOverhang.targetPoint.y < 20.0, "near-top portrait maps near-top widescreen")

    // 6. RayHit -> 2D cursor warp coordinate mapping.
    let managed = [ManagedDisplay(specID: "curved_main", displayID: 10, frame2D: widescreen)]
    let hit = RayHit(
        specID: "curved_main",
        worldPoint: SIMD3<Float>(0, 0, -1.75),
        uv: SIMD2<Float>(0.5, 0.5),
        distanceM: 1.75
    )
    let warpPt = MouseRoutingEngine.cursorPoint(for: hit, managedDisplays: managed)
    check(warpPt != nil, "RayHit maps to valid 2D cursor warp point")
    if let warpPt {
        check(
            abs(warpPt.x - 1279.5) < 1.0 && abs(warpPt.y - 539.5) < 1.0,
            "center UV maps to center of 2560x1080 display"
        )
    }

    print("[PASS] MouseRoutingEngine (XREAL/physical clamp, mismatched-height seam & gaze warp)")
}

private func testDisplaySafetyStateIdempotency() {
    let safety = DisplaySafetyState()
    check(!safety.isActive, "fresh DisplaySafetyState is inactive")

    // Calling restore before ever becoming active is a safe no-op.
    var restoreInvocations = 0
    let ranBeforeActive = safety.runIdempotentRestore { _, _ in
        restoreInvocations += 1
    }
    check(!ranBeforeActive && restoreInvocations == 0, "restore before active is no-op")

    // Activate session with saved physical display ID & brightness.
    safety.markActive(physicalDisplayID: 1, brightness: 0.72)
    // Subsequent markActive (e.g., profile switch) preserves the original pre-session brightness.
    safety.markActive(physicalDisplayID: 1, brightness: 0.0)
    check(safety.isActive, "safety state is active")
    check(
        abs((safety.savedPhysicalBrightness ?? -1) - 0.72) < 1e-5,
        "original saved physical brightness preserved across profile switch"
    )

    // Simulate simultaneous unplug + emergency hotkey + SIGTERM triggers.
    var restoredID: CGDirectDisplayID?
    var restoredBrightness: Float?
    let first = safety.runIdempotentRestore { physID, brightness in
        restoreInvocations += 1
        restoredID = physID
        restoredBrightness = brightness
    }
    let second = safety.runIdempotentRestore { _, _ in
        restoreInvocations += 1
    }
    let third = safety.runIdempotentRestore { _, _ in
        restoreInvocations += 1
    }

    check(first, "first restore executes")
    check(!second && !third, "subsequent simultaneous restores are idempotent no-ops")
    check(restoreInvocations == 1 && safety.restoreCount == 1, "restore ran exactly once")
    check(restoredID == 1, "restored saved physical display ID")
    check(
        abs((restoredBrightness ?? -1) - 0.72) < 1e-5,
        "restored saved original physical brightness"
    )
    check(!safety.isActive, "safety state returns to inactive after restore")

    // Re-arming for a second session restores cleanly again.
    safety.markActive(physicalDisplayID: 1, brightness: 0.55)
    let secondSession = safety.runIdempotentRestore { _, brightness in
        restoreInvocations += 1
        restoredBrightness = brightness
    }
    check(secondSession && restoreInvocations == 2, "re-armed session restores cleanly")
    check(abs((restoredBrightness ?? -1) - 0.55) < 1e-5, "second session restores new brightness")

    print("[PASS] DisplaySafetyState idempotent unplug/hotkey/signal teardown & brightness restore")
}

@main
struct SwiftTestRunner {
    static func main() {
        testXrealSmoke()
        testVirtualDisplayModeValidation()
        testSeparateSpacesParser()
        testCaptureManagerConfigAndSlotStore()
        testScreenMeshAndSpatialMath()
        testEmergencyHotKeyMonitor()
        testCurvedAndPortraitMeshes()
        testDisplayLayout2DSolver()
        testMouseRoutingEngine()
        testDisplaySafetyStateIdempotency()
        SpatialMathTests.runAll()
        ProfileStoreTests.runAll()
        ScreenManipulatorTests.runAll()
        AppCoordinatorTests.runAll()
        ErgonomicsAndControlsTests.runAll()
    }
}
