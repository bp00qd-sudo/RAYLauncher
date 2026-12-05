#include <metal_stdlib>
using namespace metal;

vertex float4 m0bDepthTriangle(uint index [[vertex_id]]) {
    const float2 corners[] = {float2(-1.0f, -1.0f), float2(3.0f, -1.0f), float2(-1.0f, 3.0f)};
    return float4(corners[index], 0.0f, 1.0f);
}

struct M0bReducedDepth {
    float depth [[depth(any)]];
};

fragment M0bReducedDepth m0bReduceDepth(float4 position [[position]],
                                        depth2d<float, access::read> source [[texture(0)]],
                                        constant uint2 &inputSize [[buffer(0)]]) {
    const uint2 sourceSize = uint2(source.get_width(), source.get_height());
    // Use the pixel center used by the temporal color and motion preparation shader.
    const uint2 pixel = min(uint2(position.xy * float2(sourceSize) / float2(inputSize)), sourceSize - 1);
    return {source.read(pixel)};
}
