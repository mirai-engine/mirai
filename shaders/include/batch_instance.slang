// An instance of a batch as the pool holds it (render.Batch_Instance),
// BATCH_WORDS words: its position, its rotation (quat_pack of std/math, 10
// bits), its scale along its x, y and z, half floats in two words, and in the
// high half of the last 5 more bits of each component of the rotation.
// Decoded here alone: by the scene, and by the instances of the native TLAS;
// encoded on the GPU here alone, by the extensions that fill a batch
// (batch_instance_write), as render.batch_instance encodes it on the CPU.
#ifndef MIRAI_BATCH_INSTANCE_SLANG
#define MIRAI_BATCH_INSTANCE_SLANG
#include "halves.slang"
#include <shared_constants.slang>

// A rotation of quat_pack (std/math) with 10 bits a component: the index of
// the largest one, and the other three in order. fine: what those leave out,
// in 32nds of a level (render.batch_rotation_fine); 0: nothing.
float4 batch_rotation(uint packed, uint fine) {
    float3 levels = float3(float((packed >> 20u) & 1023u), float((packed >> 10u) & 1023u), float(packed & 1023u)) - 511.0;
    levels += float3(int3(int(fine << 17u), int(fine << 22u), int(fine << 27u)) >> 27) / 32.0;
    float3 three = levels * (0.70710678 / 511.0);
    float sum = dot(three, three);
    float largest = sqrt(max(1.0 - sum, 0.0));
    uint at = packed >> 30u;
    float4 q = at == 0u ? float4(largest, three) : at == 1u ? float4(three.x, largest, three.yz) : at == 2u ? float4(three.xy, largest, three.z) : float4(three, largest);
    return sum > 1.0 ? normalize(q) : q;
}

// The axes of an instance, turned by its packed rotation, and its packed
// scales along them (x | y << 16, then z, under the rest of the rotation).
struct Batch_Axes {
    float3 x, y, z;
    float3 scale;
};

[ForceInline]
Batch_Axes batch_instance_axes(uint rotation, uint2 packed) {
    float4 q = batch_rotation(rotation, packed.y >> 16u);
    Batch_Axes a;
    // Positive half floats, without the 16-bit types a device may lack: the
    // bits of the half moved into those of a float, times 2^112.
    a.scale = float3(asfloat((packed.x & 0x7fffu) << 13u), asfloat(((packed.x >> 16u) & 0x7fffu) << 13u), asfloat((packed.y & 0x7fffu) << 13u)) * asfloat(0x77800000u);
    a.x = float3(1.0 - 2.0 * (q.y * q.y + q.z * q.z), 2.0 * (q.x * q.y + q.w * q.z), 2.0 * (q.x * q.z - q.w * q.y));
    a.y = float3(2.0 * (q.x * q.y - q.w * q.z), 1.0 - 2.0 * (q.x * q.x + q.z * q.z), 2.0 * (q.y * q.z + q.w * q.x));
    a.z = float3(2.0 * (q.x * q.z + q.w * q.y), 2.0 * (q.y * q.z - q.w * q.x), 1.0 - 2.0 * (q.x * q.x + q.y * q.y));
    return a;
}

// The transform at p of an instance of those axes.
[ForceInline]
void batch_axes_world(Batch_Axes a, float3 p, out float4 world[3]) {
    world[0] = float4(a.x.x * a.scale.x, a.y.x * a.scale.y, a.z.x * a.scale.z, p.x);
    world[1] = float4(a.x.y * a.scale.x, a.y.y * a.scale.y, a.z.y * a.scale.z, p.y);
    world[2] = float4(a.x.z * a.scale.x, a.y.z * a.scale.y, a.z.z * a.scale.z, p.z);
}

// The transform of an instance as a Batch_Instance holds it: its place, its
// packed rotation and its packed scales (x | y << 16, then z); and its inverse,
// 0 along an axis of a scale of 0: a hidden instance (render.batch_instance_hidden)
// is a point of finite transforms that covers no pixel and meets no ray.
void batch_instance_placement(float3 p, uint rotation, uint2 packed, out float4 world[3], out float4 inverse[3]) {
    // Instances distributed by position alone (identity quaternion, three half ones).
    const uint identity = (3u << 30u) | (511u << 20u) | (511u << 10u) | 511u;
    if (rotation == identity && packed.x == 0x3c003c00u && packed.y == 0x3c00u) {
        world[0] = float4(1.0, 0.0, 0.0, p.x);
        world[1] = float4(0.0, 1.0, 0.0, p.y);
        world[2] = float4(0.0, 0.0, 1.0, p.z);
        inverse[0] = float4(1.0, 0.0, 0.0, -p.x);
        inverse[1] = float4(0.0, 1.0, 0.0, -p.y);
        inverse[2] = float4(0.0, 0.0, 1.0, -p.z);
        return;
    }
    Batch_Axes a = batch_instance_axes(rotation, packed);
    batch_axes_world(a, p, world);
    float3 s = max(a.scale, float3(1e-30));
    inverse[0] = a.scale.x > 0.0 ? float4(a.x / s.x, -dot(a.x, p) / s.x) : float4(0.0);
    inverse[1] = a.scale.y > 0.0 ? float4(a.y / s.y, -dot(a.y, p) / s.y) : float4(0.0);
    inverse[2] = a.scale.z > 0.0 ? float4(a.z / s.z, -dot(a.z, p) / s.z) : float4(0.0);
}

// The transform of an instance at p with a basis of its batch in place of
// its own rotation and scale (render.Batch_Desc.basis): the rows of the
// basis, w of the first 1 while the batch has one, and its inverse.
void batch_basis_placement(float3 p, float4 basis[3], inout float4 world[3], inout float4 inverse[3]) {
    if (basis[0].w == 0.0) return;
    float3 a = basis[0].xyz, b = basis[1].xyz, c = basis[2].xyz;
    float3 x = cross(b, c), y = cross(c, a), z = cross(a, b);
    float inv = 1.0 / dot(a, x);
    // The columns of the inverse are the cross products of the rows over the determinant.
    float3 r0 = float3(x.x, y.x, z.x) * inv, r1 = float3(x.y, y.y, z.y) * inv, r2 = float3(x.z, y.z, z.z) * inv;
    world[0] = float4(a, p.x);
    world[1] = float4(b, p.y);
    world[2] = float4(c, p.z);
    inverse[0] = float4(r0, -dot(r0, p));
    inverse[1] = float4(r1, -dot(r1, p));
    inverse[2] = float4(r2, -dot(r2, p));
}
// A unit rotation (x, y, z, w) as quat_pack of std/math packs it with 10
// bits a component: the index of the largest one, the first of those as
// large, and the other three in order, as that one makes them positive.
uint batch_rotation_pack(float4 q) {
    float4 a = abs(q);
    uint at = a.x >= a.y && a.x >= a.z && a.x >= a.w ? 0u : a.y >= a.z && a.y >= a.w ? 1u : a.z >= a.w ? 2u : 3u;
    float largest = at == 0u ? q.x : at == 1u ? q.y : at == 2u ? q.z : q.w;
    float3 three = at == 0u ? q.yzw : at == 1u ? q.xzw : at == 2u ? q.xyw : q.xyz;
    uint3 level = uint3(round(clamp(three * (largest < 0.0 ? -1.0 : 1.0) * 1.41421356, -1.0, 1.0) * 511.0) + 511.0);
    return at << 30u | level.x << 20u | level.y << 10u | level.z;
}

// Writes the BATCH_WORDS words of an instance from `at` of the u32 pool: at
// p from the anchor of its batch, turned by the unit rotation q and scaled
// along its x, y and z by scale, above 0 and below 65504.
void batch_instance_write(RWStructuredBuffer<uint> pool, uint at, float3 p, float4 q, float3 scale) {
    pool[at] = asuint(p.x);
    pool[at + 1u] = asuint(p.y);
    pool[at + 2u] = asuint(p.z);
    pool[at + 3u] = batch_rotation_pack(q);
    pool[at + 4u] = half_nearest(scale.x) | half_nearest(scale.y) << 16u;
    pool[at + 5u] = half_nearest(scale.z);
}

// Writes instance k of a batch that moves (render.Batch_Flag.Moving), whose
// target (render.Batch_Target) starts at first and previous: at p turned by q
// and scaled by scale now, and by those of before in the frame before, from
// the same anchor. A scale_before of 0: it grows from a point.
void batch_instance_write_moving(RWStructuredBuffer<uint> pool, uint first, uint previous, uint k, float3 p, float4 q, float3 scale, float3 p_before, float4 q_before, float3 scale_before) {
    batch_instance_write(pool, first + k * BATCH_WORDS, p, q, scale);
    batch_instance_write(pool, previous + k * BATCH_WORDS, p_before, q_before, scale_before);
}
#endif
