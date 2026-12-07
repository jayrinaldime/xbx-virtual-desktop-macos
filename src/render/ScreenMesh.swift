import Foundation
import Metal
import simd

public struct ScreenVertex: Equatable, Sendable {
    public var position: SIMD3<Float>
    public var uv: SIMD2<Float>

    public init(position: SIMD3<Float>, uv: SIMD2<Float>) {
        self.position = position
        self.uv = uv
    }
}

public struct ScreenGeometry: Equatable, Sendable {
    public let vertices: [ScreenVertex]
    public let indices: [UInt16]

    public init(vertices: [ScreenVertex], indices: [UInt16]) {
        self.vertices = vertices
        self.indices = indices
    }
}

public final class ScreenMesh {
    public static let defaultCurvedSegments = 48

    public let specID: String
    public let vertexBuffer: MTLBuffer
    public let indexBuffer: MTLBuffer
    public let indexCount: Int

    public init?(device: MTLDevice, spec: VirtualScreenSpec) {
        let geometry = Self.buildGeometry(for: spec)
        guard
            let vb = device.makeBuffer(
                bytes: geometry.vertices,
                length: MemoryLayout<ScreenVertex>.stride * geometry.vertices.count,
                options: .storageModeShared
            ),
            let ib = device.makeBuffer(
                bytes: geometry.indices,
                length: MemoryLayout<UInt16>.stride * geometry.indices.count,
                options: .storageModeShared
            )
        else {
            return nil
        }
        self.specID = spec.id
        self.vertexBuffer = vb
        self.indexBuffer = ib
        self.indexCount = geometry.indices.count
    }

    /// Builds either a flat quad (`curveRadiusM <= 0`) or a 48-segment cylindrical curved quad.
    public static func buildGeometry(
        for spec: VirtualScreenSpec,
        segments: Int = defaultCurvedSegments
    ) -> ScreenGeometry {
        if spec.curveRadiusM > 0.0 {
            return buildCurvedQuad(
                widthM: spec.widthM,
                heightM: spec.heightM,
                curveRadiusM: spec.curveRadiusM,
                segments: segments
            )
        }
        return buildFlatQuad(widthM: spec.widthM, heightM: spec.heightM)
    }

    /// Builds a flat quad centered at (0, 0, 0) facing +Z with top-left UV (0, 0).
    public static func buildFlatQuad(widthM: Float, heightM: Float) -> ScreenGeometry {
        let hw = max(widthM, 0.05) * 0.5
        let hh = max(heightM, 0.05) * 0.5

        let vertices: [ScreenVertex] = [
            // Top-Left
            ScreenVertex(position: SIMD3<Float>(-hw, hh, 0), uv: SIMD2<Float>(0, 0)),
            // Bottom-Left
            ScreenVertex(position: SIMD3<Float>(-hw, -hh, 0), uv: SIMD2<Float>(0, 1)),
            // Bottom-Right
            ScreenVertex(position: SIMD3<Float>(hw, -hh, 0), uv: SIMD2<Float>(1, 1)),
            // Top-Right
            ScreenVertex(position: SIMD3<Float>(hw, hh, 0), uv: SIMD2<Float>(1, 0)),
        ]
        let indices: [UInt16] = [0, 1, 2, 0, 2, 3]
        return ScreenGeometry(vertices: vertices, indices: indices)
    }

    /// Builds a concave cylindrical quad centered at (0, 0, 0) facing +Z whose edges curve toward
    /// the viewer (+Z) around a vertical axis at (0, y, +R). Arc length along XZ equals `widthM`.
    public static func buildCurvedQuad(
        widthM: Float,
        heightM: Float,
        curveRadiusM: Float,
        segments: Int = defaultCurvedSegments
    ) -> ScreenGeometry {
        guard curveRadiusM > 0.0 else {
            return buildFlatQuad(widthM: widthM, heightM: heightM)
        }
        let safeWidth = max(widthM, 0.05)
        let hh = max(heightM, 0.05) * 0.5
        let segs = max(segments, 4)
        // Prevent self-intersection by clamping total arc to <= 1.8 * pi radians.
        let minRadius = safeWidth / (1.8 * .pi)
        let radius = max(curveRadiusM, minRadius)
        let halfTheta = 0.5 * (safeWidth / radius)

        var vertices: [ScreenVertex] = []
        vertices.reserveCapacity((segs + 1) * 2)
        var indices: [UInt16] = []
        indices.reserveCapacity(segs * 6)

        for i in 0...segs {
            let u = Float(i) / Float(segs)
            let theta = -halfTheta + u * (2.0 * halfTheta)
            let x = radius * sin(theta)
            let z = radius * (1.0 - cos(theta))

            // Top vertex, then Bottom vertex (CCW winding facing +Z).
            vertices.append(ScreenVertex(position: SIMD3<Float>(x, hh, z), uv: SIMD2<Float>(u, 0)))
            vertices.append(
                ScreenVertex(position: SIMD3<Float>(x, -hh, z), uv: SIMD2<Float>(u, 1)))
        }

        for i in 0..<segs {
            let tl = UInt16(i * 2)
            let bl = UInt16(i * 2 + 1)
            let tr = UInt16((i + 1) * 2)
            let br = UInt16((i + 1) * 2 + 1)
            indices.append(contentsOf: [tl, bl, br, tl, br, tr])
        }

        return ScreenGeometry(vertices: vertices, indices: indices)
    }

    public static func vertexDescriptor() -> MTLVertexDescriptor {
        let desc = MTLVertexDescriptor()
        desc.attributes[0].format = .float3
        desc.attributes[0].offset = MemoryLayout<ScreenVertex>.offset(of: \.position) ?? 0
        desc.attributes[0].bufferIndex = 0

        desc.attributes[1].format = .float2
        desc.attributes[1].offset = MemoryLayout<ScreenVertex>.offset(of: \.uv) ?? 16
        desc.attributes[1].bufferIndex = 0

        desc.layouts[0].stride = MemoryLayout<ScreenVertex>.stride
        desc.layouts[0].stepRate = 1
        desc.layouts[0].stepFunction = .perVertex
        return desc
    }
}
