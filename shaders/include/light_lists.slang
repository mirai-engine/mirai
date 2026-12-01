// The local lights of a view (render/local_lights.odin), words of one buffer:
// a header, the groups (a sphere around LIGHT_GROUP rows each, near one
// another), the rows, how far their faces shade, what the view may read of each level of the sun, the clusters of the view, the tiles of the view and the threshold of each tile.
//
// A row is a light, or a cluster of lights near one another that a place far
// from them takes as one as wide as they spread (render.Light_Cluster). Every
// place takes each light once: from its row, or from that of one of the
// clusters that hold it, or of two of them in shares, by how far it is from
// them in the world (light_row_share), so nothing of it changes with the view.
#ifndef MIRAI_LIGHT_LISTS_SLANG
#define MIRAI_LIGHT_LISTS_SLANG

#include <shared_constants.slang>
#define LIGHT_ROWS (LIGHT_GROUP * LIGHT_GROUPS)
#define LIGHT_WORDS_ROWS (LIGHT_WORDS_GROUPS + LIGHT_GROUPS * 4u)
#define LIGHT_WORDS_FAR (LIGHT_WORDS_ROWS + LIGHT_ROWS * LIGHT_ROW_WORDS)
#define LIGHT_WORDS_SHOWN (LIGHT_WORDS_FAR + LIGHT_ROWS * 6u)
#define LIGHT_WORDS_CLUSTERS (LIGHT_WORDS_SHOWN + SUN_LEVELS * SUN_SHOWN)
#define LIGHT_WORDS_TILES (LIGHT_WORDS_CLUSTERS + LIGHT_CLUSTERS.x * LIGHT_CLUSTERS.y * LIGHT_CLUSTERS.z * (LIGHT_CLUSTER_LIGHTS / 2u + 1u))
static const uint3 LIGHT_CLUSTERS = uint3(LIGHT_CLUSTERS_X, LIGHT_CLUSTERS_Y, LIGHT_CLUSTERS_Z);
static const float2 LIGHT_CLUSTERS_REACH = float2(0.5, 1200.0); // how far along the view the second slice begins and the last one ends

// A row: the light; the place and the reach of the cluster it is in (w: 0, in
// none), and its own (0, a light); the faces of its maps: in the low half the
// mask of those of the cube, in the other the first; how far past its middle it
// is (light_extent); two halves, how much of its light and of its shadow shows.
struct Light_Row {
    Light light;
    float4 cluster;
    float reach;
    uint faces;
    float extent;
    uint fades;
};

#ifdef LIGHT_LISTS_WRITES
[[vk::binding(LIGHT_LISTS_SLOT, 0)]] RWStructuredBuffer<uint> light_words : register(MIRAI_REGISTER(u, LIGHT_LISTS_SLOT), space0);
#else
[[vk::binding(LIGHT_LISTS_SLOT, 0)]] StructuredBuffer<uint> light_words : register(MIRAI_REGISTER(t, LIGHT_LISTS_SLOT), space0);
#endif

float4 light_words4(uint at) { return asfloat(uint4(light_words[at], light_words[at + 1u], light_words[at + 2u], light_words[at + 3u])); }
uint light_row_faces(uint r) { return light_words[LIGHT_WORDS_ROWS + r * LIGHT_ROW_WORDS + 25u]; }
float light_row_extent(uint r) { return asfloat(light_words[LIGHT_WORDS_ROWS + r * LIGHT_ROW_WORDS + 26u]); }
uint light_groups() { return light_words[1]; }
bool light_medium() { return (light_words[7] & 1u) != 0u; } // something between the eye and what it sees is lit
bool light_blends() { return (light_words[7] & 2u) != 0u; } // how far the nearest of what blends is is drawn
// The box of all of them.
bool lights_meet(float3 low, float3 high) { return all(high >= light_words4(8u).xyz) && all(low <= light_words4(12u).xyz); }
float4 light_group_sphere(uint group) { return light_words4(LIGHT_WORDS_GROUPS + group * 4u); }
// Of a row, its sphere alone.
float4 light_row_sphere(uint r) { return light_words4(LIGHT_WORDS_ROWS + r * LIGHT_ROW_WORDS); }
float4 light_row_cluster(uint r) { return light_words4(LIGHT_WORDS_ROWS + r * LIGHT_ROW_WORDS + 20u); }
float light_row_reach(uint r) { return asfloat(light_words[LIGHT_WORDS_ROWS + r * LIGHT_ROW_WORDS + 24u]); }

Light_Row light_row(uint r) {
    uint at = LIGHT_WORDS_ROWS + r * LIGHT_ROW_WORDS;
    Light_Row row;
    row.light.position_range = light_words4(at);
    row.light.color_intensity = light_words4(at + 4u);
    row.light.direction_cone = light_words4(at + 8u);
    row.light.size = light_words4(at + 12u);
    row.light.axis = light_words4(at + 16u);
    row.cluster = light_words4(at + 20u);
    row.reach = asfloat(light_words[at + 24u]);
    row.faces = light_words[at + 25u];
    row.extent = asfloat(light_words[at + 26u]);
    row.fades = light_words[at + 27u];
    return row;
}

// How much a place takes a cluster whole, from none at LIGHT_WHOLE of its reach to all of it at it.
static const float LIGHT_WHOLE = 0.8; // render.LIGHT_WHOLE
float light_whole(float distance, float reach) { return reach > 0.0 ? smoothstep(LIGHT_WHOLE * reach, reach, distance) : 1.0; }
// The share a place takes of a row: as much as it takes its cluster whole,
// less what it takes the cluster that one is in (which is never more).
float light_share_at(float3 middle, float reach, float4 cluster, float3 world) {
    float own = light_whole(length(world - middle), reach);
    float over = cluster.w > 0.0 ? light_whole(length(world - cluster.xyz), cluster.w) : 0.0;
    return max(own - over, 0.0);
}
float light_row_share(Light_Row row, float3 world) { return light_share_at(row.light.position_range.xyz, row.reach, row.cluster, world); }

// The face of a cube through which a direction goes: x, -x, y, -y, z, -z.
uint light_face_of(float3 d) {
    float3 a = abs(d);
    if (a.x >= a.y && a.x >= a.z) return d.x >= 0.0 ? 0u : 1u;
    if (a.y >= a.z) return d.y >= 0.0 ? 2u : 3u;
    return d.z >= 0.0 ? 4u : 5u;
}
// Of a face of a row (the first one of a row of one), how far along it what it
// shades of the view is, metres, as the bits of a float; 0: nothing, and its map
// holds nothing.
uint light_far_at(uint r, uint face) { return LIGHT_WORDS_FAR + r * 6u + face; }
// How far along a face of the cube about a light a box reaches into its pyramid; 0 or less: it does not. low, high: from the light.
float light_face_reach(uint face, float3 low, float3 high) {
    float3 least = max(max(low, -high), float3(0.0));
    uint axis = face >> 1u;
    float along = (face & 1u) != 0u ? -low[axis] : high[axis];
    return least[(axis + 1u) % 3u] <= along && least[(axis + 2u) % 3u] <= along ? along : 0.0;
}
// Whether a row lights something in a box of the world: its sphere reaches it,
// and what of it takes the row for its cluster, or for what it holds.
bool light_row_meets(uint r, float3 low, float3 high) {
    float4 sphere = light_row_sphere(r);
    float3 to = max(max(low - sphere.xyz, sphere.xyz - high), float3(0.0));
    if (dot(to, to) > sphere.w * sphere.w) return false;
    float reach = light_row_reach(r);
    float3 past = max(abs(low - sphere.xyz), abs(high - sphere.xyz));
    if (dot(past, past) < LIGHT_WHOLE * LIGHT_WHOLE * reach * reach) return false;
    float4 cluster = light_row_cluster(r);
    float3 off = max(max(low - cluster.xyz, cluster.xyz - high), float3(0.0));
    return cluster.w <= 0.0 || dot(off, off) <= cluster.w * cluster.w;
}
// The clusters of the view: the first depth of a slice, the cluster of a place by where it is in the view and its depth, and its words.
float light_cluster_depth(float slice) { return LIGHT_CLUSTERS_REACH.x * pow(LIGHT_CLUSTERS_REACH.y / LIGHT_CLUSTERS_REACH.x, slice / float(LIGHT_CLUSTERS.z)); }
uint light_cluster_of(float2 uv, float depth) {
    uint2 at = min(uint2(saturate(uv) * float2(LIGHT_CLUSTERS.xy)), LIGHT_CLUSTERS.xy - 1u);
    float slice = log(max(depth, LIGHT_CLUSTERS_REACH.x) / LIGHT_CLUSTERS_REACH.x) / log(LIGHT_CLUSTERS_REACH.y / LIGHT_CLUSTERS_REACH.x) * float(LIGHT_CLUSTERS.z);
    return (min(uint(slice), LIGHT_CLUSTERS.z - 1u) * LIGHT_CLUSTERS.y + at.y) * LIGHT_CLUSTERS.x + at.x;
}
uint light_cluster_at(uint cluster) { return LIGHT_WORDS_CLUSTERS + cluster * (LIGHT_CLUSTER_LIGHTS / 2u + 1u); }
// Whether the view may read of a level of the sun what casts where a box of it is (0 to 1 over the level).
bool sun_shown(uint k, float2 low, float2 high) {
    if (any(high < 0.0) || any(low > 1.0)) return false;
    uint2 from = uint2(clamp(low * float(SUN_SHOWN), 0.0, float(SUN_SHOWN) - 1.0)), to = uint2(clamp(high * float(SUN_SHOWN), 0.0, float(SUN_SHOWN) - 1.0));
    uint bits = ((2u << (to.x - from.x)) - 1u) << from.x;
    for (uint y = from.y; y <= to.y; y++) {
        if ((light_words[LIGHT_WORDS_SHOWN + k * SUN_SHOWN + y] & bits) != 0u) return true;
    }
    return false;
}
// A tile: how far from the eye its far half begins, and the list of a half of it (how many it lists, and what gives at least where it leaves some out).
#ifdef MIRAI_LIGHT_SLANG
uint light_tile_at(uint2 tile) { return LIGHT_WORDS_TILES + (tile.y * light.local.y + tile.x) * LIGHT_TILE_WORDS; }
uint light_half_at(uint tile, uint half_of) { return tile + 1u + half_of * (LIGHT_TILE_LIGHTS / 2u + 1u); }
uint light_half_of(uint tile, float away) { return light_half_at(tile, away > asfloat(light_words[tile]) ? 1u : 0u); }
#endif
#endif
