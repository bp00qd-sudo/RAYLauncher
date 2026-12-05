#if defined(AMETHYST_REQUIRE_MSL_4_1) && (!defined(__METAL_VERSION__) || __METAL_VERSION__ != 410)
#error The bundled solar shadow library requires MSL 4.1.
#endif

#include <metal_stdlib>
using namespace metal;

// The producer binds linear base and sunDirect, plus the original single-sample reverse-Z solid
// depth. The three inputs and linear output share the effective viewport and pixel coordinates.
// The input has a zero origin, Y down, and [0, 1] clip depth. The depth clear value denotes sky.
// clipToVoxel is the inverse of the actual, jittered projection and view into a voxel coordinate
// system translated by a 16-block-aligned world origin. Directions use the same world axes.
//
// Buffers 1 and 2 use uint32 words. The section table is X-major over sectionExtent and contains
// 0xffffffff for an empty or unavailable section, or an index into the compact voxel payload.
// A resident section uses 256 words, 16 voxels per word and 2 bits per voxel. Section-local cell
// order is x + 16*y + 256*z, least significant bits first. Values are air, solid, leaf, translucent.
// The producer retains this snapshot through GPU completion. All coordinates are relative to the
// aligned origin and sectionMin is signed. The grid bounds exclude unloaded sections. The producer
// supplies sectionExtent.x * sectionExtent.y * sectionExtent.z table words and slotCount * 256
// payload words, both fitting in uint32 indices. SunShadowParams uses 16-byte alignment.
struct SunShadowParams {
    float4x4 clipToVoxel;
    float4 sunDirectionAndRadius;      // xyz normalized toward sun, w tangent of angular radius
    int4 sectionMin;                   // xyz in sections
    uint4 sectionExtentAndSlotCount;   // xyz section-table dimensions, w resident payload count
    float4 shadow;                     // ray distance, leaf transmission, translucent transmission, bias
    float clearDepth;
    uint frameIndex;
    uint2 reserved;
};
static_assert(sizeof(SunShadowParams) == 144, "Unexpected SunShadowParams layout");

constant uint sectionSize = 16u;
constant uint wordsPerSection = 256u;
constant uint emptySection = 0xffffffffu;
constant float farBoundary = 1.0e12f;

struct VoxelRay {
    float3 origin;
    float3 direction;
    float3 inverseDirection;
    int3 step;
};

uint sampleHash(uint value)
{
    value ^= value >> 16;
    value *= 0x7feb352du;
    value ^= value >> 15;
    value *= 0x846ca68bu;
    return value ^ (value >> 16);
}

float3 sampleSun(float4 sun, uint2 pixel, uint frameIndex)
{
    const uint seed = sampleHash(pixel.x ^ sampleHash(pixel.y) ^ sampleHash(frameIndex));
    const float angle = float(seed & 0xffffu) * (6.28318530718f / 65536.0f);
    const float radius = sqrt(float(seed >> 16) / 65536.0f) * sun.w;
    const float3 axis = abs(sun.y) < 0.99f ? float3(0, 1, 0) : float3(1, 0, 0);
    const float3 tangent = normalize(cross(sun.xyz, axis));
    const float3 bitangent = cross(sun.xyz, tangent);
    return normalize(sun.xyz + radius * (cos(angle) * tangent + sin(angle) * bitangent));
}

// Intersect the finite ray with the half-open loaded AABB. A ray parallel to a face on the
// excluded side stays outside. This also skips directly to the loaded region for outside origins.
bool clipRay(VoxelRay ray, float3 lo, float3 hi, thread float &start, thread float &end)
{
    for (uint axis = 0; axis < 3; ++axis) {
        if (ray.step[axis] == 0) {
            if (ray.origin[axis] < lo[axis] || ray.origin[axis] >= hi[axis]) return false;
            continue;
        }
        const float a = (lo[axis] - ray.origin[axis]) * ray.inverseDirection[axis];
        const float b = (hi[axis] - ray.origin[axis]) * ray.inverseDirection[axis];
        start = max(start, min(a, b));
        end = min(end, max(a, b));
    }
    return start < end;
}

int3 firstCell(VoxelRay ray, float start, float cellSize, int3 lo, int3 hi)
{
    const float3 position = fma(ray.direction, start, ray.origin) / cellSize;
    const float3 lower = floor(position);
    // A ray exactly on a grid plane enters the lower cell when traveling toward negative space.
    const bool3 entersLower = (ray.step < int3(0)) & (position == lower);
    return clamp(int3(lower) - select(int3(0), int3(1), entersLower), lo, hi - 1);
}

float3 nextPlanes(VoxelRay ray, int3 cell, float cellSize)
{
    const int3 edge = cell + select(int3(0), int3(1), ray.step > int3(0));
    const float3 crossing = (float3(edge) * cellSize - ray.origin) * ray.inverseDirection;
    return select(crossing, float3(farBoundary), ray.step == int3(0));
}

int3 advanceCell(VoxelRay ray, int3 cell, float3 plane, float boundary)
{
    // Advance all tied axes, excluding zero-length intervals at an edge or a corner.
    return cell + select(int3(0), ray.step, plane <= float3(boundary));
}

float traceSection(VoxelRay ray, int3 section, uint slot, float start, float end,
                   float2 transmission, device const uint *voxels)
{
    const int3 lo = section * int(sectionSize);
    const int3 hi = lo + int(sectionSize);
    int3 cell = firstCell(ray, start, 1.0f, lo, hi);
    float visibility = 1.0f;
    // Each axis crosses at most 16 voxel planes in this clipped section interval.
    for (uint i = 0; i < 48u && all(cell >= lo) && all(cell < hi); ++i) {
        const float3 plane = nextPlanes(ray, cell, 1.0f);
        const float boundary = min(plane.x, min(plane.y, plane.z));
        if (min(boundary, end) > start) {
            const uint3 local = uint3(cell - lo);
            const uint voxel = local.x + sectionSize * (local.y + sectionSize * local.z);
            const uint word = voxels[slot * wordsPerSection + voxel / 16u];
            const uint material = (word >> (2u * (voxel % 16u))) & 3u;
            if (material == 1u) return 0.0f;
            if (material == 2u) visibility *= transmission.x;
            if (material == 3u) visibility *= transmission.y;
        }
        if (boundary >= end) break;
        cell = advanceCell(ray, cell, plane, boundary);
        start = max(start, boundary);
    }
    return visibility;
}

float sunVisibility(VoxelRay ray, constant SunShadowParams &params,
                    device const uint *sections, device const uint *voxels)
{
    const uint3 extent = params.sectionExtentAndSlotCount.xyz;
    if (any(extent == uint3(0))) return 1.0f;
    const int3 lo = params.sectionMin.xyz;
    const int3 hi = lo + int3(extent);
    float start = 0.0f;
    // The outer bound covers 256 blocks, at most 29 section intervals along a normalized ray.
    float end = clamp(params.shadow.x, 0.0f, 256.0f);
    if (!clipRay(ray, float3(lo) * float(sectionSize), float3(hi) * float(sectionSize), start, end)) {
        return 1.0f;
    }

    int3 section = firstCell(ray, start, float(sectionSize), lo, hi);
    float visibility = 1.0f;
    for (uint i = 0; i < 32u && all(section >= lo) && all(section < hi); ++i) {
        const float3 plane = nextPlanes(ray, section, float(sectionSize));
        const float boundary = min(plane.x, min(plane.y, plane.z));
        const float sectionEnd = min(boundary, end);
        if (sectionEnd > start) {
            const uint3 local = uint3(section - lo);
            const uint index = local.x + extent.x * (local.y + extent.y * local.z);
            const uint slot = sections[index];
            if (slot != emptySection && slot < params.sectionExtentAndSlotCount.w) {
                visibility *= traceSection(ray, section, slot, start, sectionEnd,
                                           clamp(params.shadow.yz, 0.0f, 1.0f), voxels);
                if (visibility == 0.0f) return 0.0f;
            }
        }
        if (boundary >= end) break;
        section = advanceCell(ray, section, plane, boundary);
        start = max(start, boundary);
    }
    return visibility;
}

kernel void amethystSunShadow(texture2d<half, access::read> base [[texture(0)]],
                             texture2d<half, access::read> sunDirect [[texture(1)]],
                             depth2d<float, access::read> solidDepth [[texture(2)]],
                             texture2d<half, access::write> output [[texture(3)]],
                             constant SunShadowParams &params [[buffer(0)]],
                             device const uint *sections [[buffer(1)]],
                             device const uint *voxels [[buffer(2)]],
                             uint2 pixel [[thread_position_in_grid]])
{
    const uint2 size = uint2(output.get_width(), output.get_height());
    if (any(pixel >= size)) return;
    const half4 indirect = base.read(pixel);
    const float depth = solidDepth.read(pixel);
    const half3 direct = sunDirect.read(pixel).rgb;
    if (depth == params.clearDepth || all(direct == half3(0))) {
        output.write(indirect, pixel);
        return;
    }

    const float2 uv = (float2(pixel) + 0.5f) / float2(size);
    const float4 receiver = params.clipToVoxel * float4(2.0f * uv.x - 1.0f, 1.0f - 2.0f * uv.y, depth, 1.0f);
    const float3 sampledSun = sampleSun(params.sunDirectionAndRadius, pixel, params.frameIndex);
    const float3 direction = select(sampledSun, float3(0.0f), abs(sampledSun) <= 1.0e-8f);
    const int3 step = select(int3(0), int3(1), direction > 0.0f) -
                     select(int3(0), int3(1), direction < 0.0f);
    const float3 inverseDirection = 1.0f / select(direction, float3(1.0f), step == int3(0));
    const float3 bias = direction * max(params.shadow.w, 0.0f);
    const VoxelRay ray = {receiver.xyz / receiver.w + bias, direction, inverseDirection, step};
    const float visibility = sunVisibility(ray, params, sections, voxels);
    output.write(half4(indirect.rgb + direct * half(visibility), indirect.a), pixel);
}
