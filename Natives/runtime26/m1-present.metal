#include <metal_stdlib>
using namespace metal;

struct PresentationVertex {
    float4 position [[position]];
    float2 uv;
};

vertex PresentationVertex rayM1PresentVertex(uint index [[vertex_id]]) {
    const float2 corners[] = {float2(0, 0), float2(2, 0), float2(0, 2)};
    const float2 uv = corners[index];
    return {float4(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f, 0.0f, 1.0f), uv};
}

fragment float4 rayM1PresentFragment(PresentationVertex input [[stage_in]],
                                    constant float2 &visibleFraction [[buffer(0)]],
                                    texture2d<float> color [[texture(0)]]) {
    constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    // RenderPearl stores row zero at the bottom of its world and GUI textures.
    const float2 uv = float2(input.uv.x, 1.0f - input.uv.y);
    return float4(color.sample(linearSampler, (uv - 0.5f) * visibleFraction + 0.5f).rgb, 1.0f);
}
