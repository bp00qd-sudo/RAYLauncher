#include <metal_stdlib>
using namespace metal;

struct EnhancementUniforms {
    float4x4 worldToClip;
    float4x4 clipToWorld;
    float4x4 clipToPreviousClip;
    float4 sunAndHistory;
};

struct EnhancementSample {
    uint color;
    float visibility;
    float reactive;
    float motion;
};

float3 linearColor(float3 value)
{
    return select(value / 12.92f, powr((value + 0.055f) / 1.055f, float3(2.4f)), value > 0.04045f);
}

bool inViewport(float2 uv)
{
    return all(uv >= 0.0f) && all(uv < 1.0f);
}

float contactVisibility(depth2d<float, access::read> depth, uint2 fullSize, uint2 receiver, float3 world,
                        constant EnhancementUniforms &uniforms)
{
    if (uniforms.sunAndHistory.y <= 0.0f) return 1.0f;
    float occlusion = 0.0f;
    for (uint step = 1; step <= 8; ++step) {
        const float distance = 0.125f * float(step);
        const float3 ray = world + distance * uniforms.sunAndHistory.xyz;
        const float4 clip = uniforms.worldToClip * float4(ray, 1.0f);
        if (clip.w <= 0.0f) break;
        const float3 ndc = clip.xyz / clip.w;
        const float2 uv = ndc.xy * 0.5f + 0.5f;
        if (!inViewport(uv) || ndc.z <= 0.0f || ndc.z > 1.0f) break;
        const uint2 point = min(uint2(uv * float2(fullSize)), fullSize - 1);
        if (all(point == receiver)) continue;
        const float hit = depth.read(point);
        if (hit <= ndc.z) continue;
        const float2 hitNdc = (float2(point) + 0.5f) / float2(fullSize) * 2.0f - 1.0f;
        const float4 occluder = uniforms.clipToWorld * float4(hitNdc, hit, 1.0f);
        const float separation = length(ray - occluder.xyz / occluder.w);
        const float coverage = 1.0f - smoothstep(0.08f, 0.24f, separation);
        occlusion = max(occlusion, coverage * (1.0f - 0.6f * distance));
    }
    return 1.0f - occlusion;
}

kernel void rayPrepareEnhancement(texture2d<float, access::read> source [[texture(0)]],
                                  depth2d<float, access::read> solidDepth [[texture(1)]],
                                  texture2d<half, access::read> previousHistory [[texture(2)]],
                                  texture2d<half, access::write> currentHistory [[texture(3)]],
                                  texture2d<half, access::write> color [[texture(4)]],
                                  texture2d<half, access::write> motion [[texture(5)]],
                                  texture2d<half, access::write> reactive [[texture(6)]],
                                  texture2d<half, access::write> visibility [[texture(7)]],
                                  constant EnhancementUniforms &uniforms [[buffer(0)]],
                                  uint2 pixel [[thread_position_in_grid]])
{
    const uint2 size = uint2(color.get_width(), color.get_height());
    if (any(pixel >= size)) return;
    const uint2 fullSize = uint2(source.get_width(), source.get_height());
    const float2 fullPoint = (float2(pixel) + 0.5f) * float2(fullSize) / float2(size);
    const uint2 center = min(uint2(fullPoint), fullSize - 1);
    const uint2 corner = min(uint2(max(fullPoint - 0.5f, 0.0f)), fullSize - 1);
    const uint2 next = min(corner + 1, fullSize - 1);
    const float4 topLeft = source.read(corner);
    const float4 topRight = source.read(uint2(next.x, corner.y));
    const float4 bottomLeft = source.read(uint2(corner.x, next.y));
    const float4 bottomRight = source.read(next);
    const float3 input = (linearColor(topLeft.rgb) + linearColor(topRight.rgb) +
                          linearColor(bottomLeft.rgb) + linearColor(bottomRight.rgb)) * 0.25f;
    const float alpha = (topLeft.a + topRight.a + bottomLeft.a + bottomRight.a) * 0.25f;
    const float depth = solidDepth.read(center);
    const float2 uv = (float2(center) + 0.5f) / float2(fullSize);
    const float4 clip = float4(uv * 2.0f - 1.0f, depth, 1.0f);
    float shadow = 1.0f;
    float2 velocity = 0.0f;
    float reject = 1.0f;

    if (depth > 0.0f) {
        const float4 world = uniforms.clipToWorld * clip;
        if (world.w > 0.0f) {
            shadow = contactVisibility(solidDepth, fullSize, center, world.xyz / world.w, uniforms);
        }
        if (uniforms.sunAndHistory.w > 0.0f) {
            const float4 previous = uniforms.clipToPreviousClip * clip;
            if (previous.w > 0.0f) {
                const float3 previousNdc = previous.xyz / previous.w;
                const float2 previousUV = previousNdc.xy * 0.5f + 0.5f;
                if (inViewport(previousUV) && previousNdc.z > 0.0f && previousNdc.z <= 1.0f) {
                    const float4 old = float4(previousHistory.read(uint2(previousUV * float2(size))));
                    const float depthTolerance = max(0.00002f, previousNdc.z * 0.05f);
                    if (old.w > 0.0f && abs(old.w - previousNdc.z) <= depthTolerance) {
                        const float3 difference = abs(old.xyz - input);
                        reject = smoothstep(0.06f, 0.24f, max(difference.x, max(difference.y, difference.z)));
                        velocity = (previousUV - uv) * float2(size);
                    }
                }
            }
        }
    }

    currentHistory.write(half4(half3(input), half(depth)), pixel);
    color.write(half4(half3(input * mix(1.0f, shadow, 0.45f)), half(alpha)), pixel);
    motion.write(half4(half2(velocity), 0.0h, 0.0h), pixel);
    reactive.write(half4(half(reject)), pixel);
    visibility.write(half4(half(shadow)), pixel);
}

kernel void raySampleEnhancement(texture2d<float, access::read> output [[texture(0)]],
                                 texture2d<float, access::read> visibility [[texture(1)]],
                                 texture2d<float, access::read> reactive [[texture(2)]],
                                 texture2d<float, access::read> motion [[texture(3)]],
                                 device EnhancementSample *samples [[buffer(0)]],
                                 uint2 pixel [[thread_position_in_grid]],
                                 uint2 grid [[threads_per_grid]])
{
    const uint2 colorPoint = (2 * pixel + 1) * uint2(output.get_width(), output.get_height()) / (2 * grid);
    const uint2 mapPoint = (2 * pixel + 1) * uint2(visibility.get_width(), visibility.get_height()) / (2 * grid);
    const float4 color = output.read(colorPoint);
    if (!all(isfinite(color))) {
        samples[pixel.y * grid.x + pixel.x] = {0, -1.0f, 0.0f, 0.0f};
        return;
    }
    const uint4 rgba = uint4(round(saturate(color) * 255.0f));
    samples[pixel.y * grid.x + pixel.x] = {rgba.x | (rgba.y << 8) | (rgba.z << 16) | (rgba.w << 24),
        visibility.read(mapPoint).r, reactive.read(mapPoint).r, length(motion.read(mapPoint).rg)};
}
