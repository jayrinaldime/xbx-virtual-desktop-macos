#include <metal_stdlib>
using namespace metal;

struct ScreenVertexIn {
    float3 position [[attribute(0)]];
    float2 uv [[attribute(1)]];
};

struct ScreenUniforms {
    float4x4 mvp;
    float4 borderColor;
    float borderThicknessUV;
    uint32_t hasTexture;
    uint32_t highlightActive;
    float brightness;
    float aspectRatio;
    float _pad0;
    float _pad1;
    float _pad2;
};

struct ScreenVertexOut {
    float4 position [[position]];
    float2 uv;
};

vertex ScreenVertexOut screenVertexShader(
    ScreenVertexIn in [[stage_in]],
    constant ScreenUniforms& uniforms [[buffer(1)]]
) {
    ScreenVertexOut out;
    out.position = uniforms.mvp * float4(in.position, 1.0);
    out.uv = in.uv;
    return out;
}

fragment float4 screenFragmentShader(
    ScreenVertexOut in [[stage_in]],
    constant ScreenUniforms& uniforms [[buffer(1)]],
    texture2d<float> screenTex [[texture(0)]],
    sampler screenSampler [[sampler(0)]]
) {
    float4 color;
    if (uniforms.hasTexture != 0) {
        color = screenTex.sample(screenSampler, in.uv);
        color.rgb *= uniforms.brightness;
        color.a = 1.0;
    } else {
        // Subtle dark slate placeholder until first ScreenCaptureKit frame arrives.
        color = float4(0.04 * uniforms.brightness, 0.05 * uniforms.brightness, 0.07 * uniforms.brightness, 1.0);
    }

    if (uniforms.highlightActive != 0) {
        float aspect = max(uniforms.aspectRatio, 0.1);
        float tx = uniforms.borderThicknessUV / aspect;
        float ty = uniforms.borderThicknessUV;
        float distX = min(in.uv.x, 1.0 - in.uv.x) / max(tx, 1e-4);
        float distY = min(in.uv.y, 1.0 - in.uv.y) / max(ty, 1e-4);
        float edgeDist = min(distX, distY);
        if (edgeDist < 1.0) {
            float glow = 1.0 - smoothstep(0.55, 1.0, edgeDist);
            color = mix(color, uniforms.borderColor, glow * 0.9);
        }
    }

    return color;
}
