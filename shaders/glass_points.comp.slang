#include "native.slang"
//! variant hw MIRAI_HW_RT=1
// front: while no glass in sight may transmit diffusely (Translucent.transmits), the back of none is lit.
//! constant front MIRAI_GLASS_LIGHT_FRONT
//! constant compact MIRAI_LIGHTS_COMPACT
// The light of the local lights and those of extensions on a layer of glass
// at one point of each 2x2 pixels, over the reflectance of the point
// (glass_point_reflectance), which glass_light.comp takes to each pixel by
// its own; and the light of the probe volume that arrives there
// (glass_probes_read), which each pixel reflects by its own lobes. The
// point is the first pixel of its 2x2 that the layer lights,
// in the order of glass_point_pixel. Its lobes widen by the spread of the
// normal over the pixels it stands for, as those of the points of the direct
// light of the opaque scene do, or a highlight
// narrower than a point would come and go as the jitter moves what it sees.
#define GLASS_LIGHT
#define GLASS_POINTS
#define MIRAI_POINT_LISTS
#define MIRAI_LIGHTS_EACH
#define MIRAI_NO_SUN_LIGHT
#include "glass_pass.slang"
#include "light_lists.slang"
// From GLASS_DISPATCH_THROUGH, four words per dispatch, zeroed by the view, then the list of tiles.
[[vk::binding(SLOT_PASS6, 0)]] RWStructuredBuffer<uint> layer_through : register(MIRAI_REGISTER(u, SLOT_PASS6), space0);
[[vk::binding(SLOT_PASS8, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> out_probes : register(MIRAI_REGISTER(u, SLOT_PASS8), space0); // glass_probes_texel
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

// The points of a group stand for 2x2 tiles of 8x8 pixels. One append lists
// those the layer covers, and glass_light.comp shades them alone.
groupshared uint covered[MIRAI_GROUP_X * MIRAI_GROUP_Y];

void tiles_append(uint2 group) {
    uint2 found[4];
    uint count = 0u;
    for (uint i = 0u; i < 4u; i++) {
        uint2 tile = uint2(i & 1u, i >> 1u);
        uint any_covered = 0u;
        for (uint j = 0u; j < 16u; j++)
            any_covered |= covered[(4u * tile.y + (j >> 2u)) * MIRAI_GROUP_X + 4u * tile.x + (j & 3u)];
        if (any_covered != 0u) found[count++] = 2u * group + tile;
    }
    if (count == 0u) return;
    uint word = params.tile_word, first;
    InterlockedAdd(layer_through[word + 3u], count, first);
    uint groups = first + count;
    InterlockedMax(layer_through[word], min(groups, 65535u));
    InterlockedMax(layer_through[word + 1u], (groups + 65534u) / 65535u);
    if (first == 0u) InterlockedMax(layer_through[word + 2u], 1u);
    for (uint i = 0u; i < count; i++) layer_through[params.tile_list + first + i] = found[i].x | (found[i].y << 16u);
}

// Each copy and mip batch has a pair of indirect commands. An entering
// wet sheet reads the first snapshot for both blends and shading. Only
// another covered surface can change the filtered result after the blend.
static const uint BLUR = 1u;
static const uint WET_SHEET = 2u;
static const uint CHANGED = 4u;

void mark_copy(uint word, uint2 groups, bool start, bool extend) {
    if (start) {
        InterlockedMax(layer_through[word], groups.x);
        InterlockedMax(layer_through[word + 2u], 1u);
    }
    if (start || extend) InterlockedMax(layer_through[word + 1u], groups.y);
}

void glass_dispatch(uint rows, uint needs) {
    uint through = 4u * params.layer;
    uint previous = 0u, marked = 0u;
    if (rows != 0u) InterlockedMax(layer_through[through + 1u], rows, previous);
    if (needs != 0u) InterlockedOr(layer_through[through + 3u], needs, marked);
    bool start = rows != 0u && previous == 0u;
    bool wet = (needs & ~marked & WET_SHEET) != 0u;
    // The rough and changed pixels may belong to different waves.
    uint both = BLUR | CHANGED;
    bool blur = ((needs | marked) & both) == both && (marked & both) != both;
    bool deeper = params.medium != 0u && params.layer + 1u < params.layers;
    if (!start && !wet && !blur && !(deeper && rows > previous)) return;

    uint2 extent = uint2(frame.resolution);
    uint2 groups = (extent + 7u) / 8u;
    if (start) {
        InterlockedMax(layer_through[through], groups.x);
        InterlockedMax(layer_through[through + 2u], 1u);
    }
    // Beyond the occupied rows the deeper copy is still exact, but its
    // mips exist only if the deeper layer itself needed blur. Grow Y
    // independently of X/Z so the last row may be smooth.
    bool reuse = deeper && layer_through[through + 5u] != 0u;
    bool grow = reuse && rows > previous;
    if (reuse) groups.y = rows;
    uint word = params.copy_word;
    mark_copy(word, groups, start, grow);
    if (params.wet_blend != 0u) mark_copy(word + 4u, groups, wet, grow);
    reuse = reuse && (layer_through[through + 7u] & BLUR) != 0u;
    if (!blur && !wet && !(reuse && grow)) return;
    for (uint level = 1u; level < params.copy_levels; level += DEPTH_PYRAMID_BATCH) {
        word += 8u;
        // The last full 8x8 tile folds in any partial tile at the edge.
        groups = max(extent >> (level + 3u), uint2(1u));
        if (reuse) groups.y = min(groups.y, ((rows - 1u) >> level) + 1u);
        mark_copy(word, groups, blur, reuse && grow);
        if (params.wet_blend != 0u) mark_copy(word + 4u, groups, wet, reuse && grow);
    }
}

// The square of the change of the normal of the layer from pixel p to `beside` on its surface.
float normal_step(float3 normal, int2 beside) {
    beside = min(beside, int2(frame.resolution) - 1);
    if (!(layer_depth.Load(int3(beside, 0)).r > 0.0)) return 0.0;
    float3 there = glass_normal(beside);
    float3 step = dot(there, normal) >= 0.9 ? there - normal : float3(0.0);
    return dot(step, step);
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 dispatch_id : SV_DispatchThreadID, uint3 group : SV_GroupID, uint local : SV_GroupIndex) {
    int2 q = int2(dispatch_id.xy);
    bool inside = all(q < glass_points_size());
    float depth = 0.0;
    uint place = 0u, needs = 0u;
    int2 p = int2(0);
    uint4 surface = 0u;
    bool copy = false, occupied = false;
    for (uint i = 0u; inside && i < 4u; i++) {
        int2 at = min(q * 2 + glass_point_pixel(i), int2(frame.resolution) - 1);
        float d = layer_depth.Load(int3(at, 0)).r;
        if (!(d > 0.0)) continue;
        occupied = true;
        uint4 candidate = layer_surface.Load(int3(at, 0));
        uint bits = glass_bits(candidate);
        bool leaving = (bits & GBUFFER_GLASS_EXIT) != 0u;
        if (place == 0u && !leaving) {
            place = i + 1u;
            p = at;
            depth = d;
            surface = candidate;
        }
        if (params.copy_levels == 0u) break;
        bool through = (bits & GBUFFER_GLASS_THROUGH) != 0u;
        copy = copy || params.medium != 0u || through;
        // A sheet can scatter even below the mirror cutoff. Exits use
        // ordinary scene_through, including its roughness cutoff.
        bool sheet = !leaving && (bits & GBUFFER_GLASS_SHEET) != 0u;
        if (sheet || (through && glass_roughness(candidate) > MIRROR_ROUGHNESS)) needs |= BLUR;
        if (params.wet_blend != 0u && sheet) needs |= WET_SHEET;
        else needs |= CHANGED;
        if (place != 0u && (needs & BLUR) != 0u &&
            (params.wet_blend == 0u || (needs & (WET_SHEET | CHANGED)) == (WET_SHEET | CHANGED))) break;
    }
    if (params.copy_levels != 0u) {
        uint rows = WaveActiveMax(copy ? dispatch_id.y / 4u + 1u : 0u);
        uint flags = WaveActiveBitOr(needs);
        if ((rows | flags) != 0u && WaveIsFirstLane()) glass_dispatch(rows, flags);
    }
    covered[local] = occupied ? 1u : 0u;
    GroupMemoryBarrierWithGroupSync();
    if (local == 0u) tiles_append(group.xy);
    if (params.points == 0u || !inside) return;
    if (place == 0u) {
        out_color[q] = float4(0.0);
        return;
    }
    float2 uv = (float2(p) + 0.5) * frame.inv_resolution;
    uint4 meta = layer_meta.Load(int3(p, 0));
    Material m = material_row(meta.x, material_values_of(meta.y));
    Glass g = glass_of(p, uv, depth, surface, meta);
    // What it sends where it covers: each pixel weighs it by its own cover.
    float roughness = g.roughness;
    float variance = 0.75 * (normal_step(g.normal, p + int2(1, 0)) + normal_step(g.normal, p + int2(0, 1)));
    g.roughness = roughness_widened(g.roughness, variance);
    if (g.layers.coat > 0.0) g.layers.coat_roughness = roughness_widened(g.layers.coat_roughness, variance);
    Shading s = glass_shading(m, g);
    bool lit = (s.layers & MATERIAL_LAYER_UNLIT) == 0u;
    float3 light = lit ? glass_direct(s, params.light_budget, LIGHTS_LOCAL | LIGHTS_EXTENSION, MIRAI_GLASS_LIGHT_FRONT) : 0.0;
    out_color[q] = float4(finite_or_zero(light / glass_point_reflectance(s)), float(place));
    // A share of the sky below 0: the point read nothing, and its pixels read the volume themselves.
    float3 diffuse = float3(0.0);
    float4 specular = float4(0.0, 0.0, 0.0, -1.0);
    if (lit && indirect_cached()) {
        glass_probes_read(g, s, roughness, diffuse, specular);
        specular.a = isnan(specular.a) ? 0.0 : saturate(specular.a);
    }
    out_probes[glass_probes_texel(q, 0u)] = float4(min(finite_or_zero(diffuse), 65000.0), specular.a);
    out_probes[glass_probes_texel(q, 1u)] = float4(min(finite_or_zero(specular.rgb), 65000.0), 0.0);
}
