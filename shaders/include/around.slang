// What surrounds the eye (render/around.odin): the scene drawn from it into the
// six faces of a cube, squares of one atlas, each texel lit, with its smaller
// levels under them, and how far each is. What a ray that leaves the view
// meets, and the light that comes back from what hides the sky.
#ifndef MIRAI_AROUND_SLANG
#define MIRAI_AROUND_SLANG
#include "scene.slang"

static const uint2 AROUND_FACES = uint2(3u, 2u); // of the atlas, across and down
static const float2 AROUND_ATLAS = float2(AROUND_FACES * AROUND_SIDE) * float2(1.0, 1.5);

uint around_face_of(float3 d) {
    float3 a = abs(d);
    if (a.x >= a.y && a.x >= a.z) return d.x >= 0.0 ? 0u : 1u;
    if (a.y >= a.z) return d.y >= 0.0 ? 2u : 3u;
    return d.z >= 0.0 ? 4u : 5u;
}
// The axes of the view of a face.
void around_axes(uint face, out float3 right, out float3 up, out float3 forward) {
    float sign = (face & 1u) != 0u ? -1.0 : 1.0;
    uint axis = face >> 1u;
    forward = float3(axis == 0u ? sign : 0.0, axis == 1u ? sign : 0.0, axis == 2u ? sign : 0.0);
    up = axis == 1u ? float3(0.0, 0.0, 1.0) : float3(0.0, 1.0, 0.0);
    right = cross(forward, up);
    up = cross(right, forward);
}
// The corner of a level of the atlas: the first above the others, which are one beside the other.
uint2 around_corner(uint level) { return level == 0u ? uint2(0u, 0u) : uint2(AROUND_FACES.x * AROUND_SIDE - (2u * AROUND_FACES.x * AROUND_SIDE >> level), AROUND_FACES.y * AROUND_SIDE); }
uint around_face_at(uint2 texel, uint level) { return texel.x / (AROUND_SIDE >> level) + AROUND_FACES.x * (texel.y / (AROUND_SIDE >> level)); }
// Of a texel of a level, its direction, one of its face along it.
float3 around_direction(uint2 texel, uint level) {
    uint side = AROUND_SIDE >> level;
    float2 p = (float2(texel % side) + 0.5) / float(side) * 2.0 - 1.0;
    float3 right, up, forward;
    around_axes(around_face_at(texel, level), right, up, forward);
    return forward + right * p.x - up * p.y;
}
// Where a direction is in the square of its face, 0 to 1.
float2 around_place(float3 d, out uint face) {
    face = around_face_of(d);
    float3 right, up, forward;
    around_axes(face, right, up, forward);
    float along = max(dot(d, forward), 1e-6);
    return float2(dot(d, right), -dot(d, up)) / along * 0.5 + 0.5;
}

#ifndef MIRAI_AROUND_WRITES
[[vk::binding(SLOT_AROUND, 0)]] Texture2D<float4> around_atlas : register(MIRAI_REGISTER(t, SLOT_AROUND), space0);      // its light, and in alpha whether something is there
[[vk::binding(SLOT_AROUND_NEAR, 0)]] Texture2D<float> around_nearness : register(MIRAI_REGISTER(t, SLOT_AROUND_NEAR), space0); // one over how far it is; 0: the sky

float4 around_color(float3 d, float level) {
    uint face;
    float2 at = around_place(d, face);
    float4 sum = float4(0.0);
    uint low = min(uint(level), AROUND_LEVELS - 1u);
    float share = min(level, float(AROUND_LEVELS - 1u)) - float(low);
    for (uint k = 0u; k < 2u; k++) {
        float weight = k == 0u ? 1.0 - share : share;
        if (!(weight > 0.0)) continue;
        uint l = min(low + k, AROUND_LEVELS - 1u);
        float side = float(AROUND_SIDE >> l);
        float2 texel = clamp(at * side, 0.5, side - 0.5) + float2(around_corner(l)) + float2(face % AROUND_FACES.x, face / AROUND_FACES.x) * side;
        sum += around_atlas.SampleLevel(linear_sampler, texel / AROUND_ATLAS, 0.0) * weight;
    }
    return sum;
}
static const float AROUND_LEAST_LEVEL = 2.0; // of the atlas, the finest a reflection reads: under it a texel is a leaf or the sky behind it, and what shows would boil

// What surrounds the eye shows about a ray from a place, as wide as a lobe of
// that roughness; a, how much of it is not sky: of the direction from the eye
// of a place along it as far as what is seen there.
float4 around_met(float3 world, float3 r, float roughness) {
    uint face;
    float2 at = clamp(around_place(r, face) * float(AROUND_SIDE), 0.5, float(AROUND_SIDE) - 0.5) + float2(face % AROUND_FACES.x, face / AROUND_FACES.x) * float(AROUND_SIDE);
    float nearness = around_nearness.SampleLevel(linear_sampler, at / (float2(AROUND_FACES) * float(AROUND_SIDE)), 0.0);
    return around_color(world - frame.camera_position.xyz + r / max(nearness, 1e-4), max(sqrt(saturate(roughness)) * float(AROUND_LEVELS - 1u), AROUND_LEAST_LEVEL));
}
#endif
#endif
