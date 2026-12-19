// The lists of the lights that cast no shadows of the cells of the grid of
// the lights (render/light_grid.odin, light_grid.comp, light_cells.slang):
// what the walks of their tree (lighting.slang) visit for the points of a
// cell, decided once for the cell when a light changes, so that each point
// sums a short list with no walk. A list holds the nodes either walk, the
// estimate or the light, takes anything from at some point of the cell, in
// the order of the tree: a light, a group that stands for its lights at every
// point of the cell, or a group that may open at some of them, with what lies
// under it after it. A point weighs each as its own walk would, so what it
// sums is what the walk gives it, the same on both sides of the border of a
// cell. The lights the GPU writes come from their own grid.
//
// The lists are words of the texture of the lists, LIGHT_GRID_LIST_WIDTH a
// row: the empty list, the count of a list that walks, a word for each cell
// that names where its list starts, then the lists one after another. A list:
// how many entries, then the entries. An entry: the node from bit
// LIGHT_ENTRY_NODE, then a field for the estimate (from LIGHT_ENTRY_ROUGH) and
// one for the light (from 0): LIGHT_ENTRY_IN, the sum takes the node;
// LIGHT_ENTRY_STANDS, a light, or a group that stands for its lights whatever
// a point makes of it; and in LIGHT_ENTRY_UNDER how many groups listed before
// it that may open lie over it, the last of which hands it the share it opens
// by.
//
// A list keeps up to LIGHT_LIST_ROUGH nodes of the estimate and
// LIGHT_LIST_FINE of the light, and only while each cell walk visits at most
// LIGHT_WALK_MAX nodes (a tree with 64 leaves visits 127), so no cell lists a
// walk that would cut short at a point of it. A cell past either limit has no
// list: its count is LIGHT_LIST_WALK, and each of its points walks the tree.
#ifndef MIRAI_LIGHT_LISTS_SLANG
#define MIRAI_LIGHT_LISTS_SLANG
#include "lighting.slang"

#define LIGHT_ENTRY_NODE 14u
#define LIGHT_ENTRY_ROUGH 7u
#define LIGHT_ENTRY_IN 64u
#define LIGHT_ENTRY_STANDS 32u
#define LIGHT_ENTRY_UNDER 31u
#define LIGHT_LIST_DEPTH 32
#define LIGHT_LIST_ROUGH 63
#define LIGHT_LIST_FINE 64
#define LIGHT_LIST_WALK 0xFFFFFFFFu
#define LIGHT_GRID_LIST_EMPTY 0u
#define LIGHT_GRID_LIST_WALK 1u

// The texel of word `at` of the lists.
int2 light_grid_texel(uint at) { return int2(int(at % LIGHT_GRID_LIST_WIDTH), int(at / LIGHT_GRID_LIST_WIDTH)); }

#ifndef LIGHT_LISTS_WRITTEN
[[vk::binding(SLOT_LIGHT_LISTS, 0)]] Texture2D<uint> light_lists : register(MIRAI_REGISTER(t, SLOT_LIGHT_LISTS), space0);

uint light_grid_word(uint at) { return light_lists.Load(int3(light_grid_texel(at), 0)); }

// The first word of the list of the cell of the grid of the lights that holds
// a point, of a grid whose first cell has its lowest corner at origin.xyz,
// origin.w metres a side and size cells along each axis; outside it, or
// without it, the empty list.
uint grid_lights(float3 position, float4 origin, uint3 size) {
    if (any(size == 0u) || !(origin.w > 0.0)) return LIGHT_GRID_LIST_EMPTY;
    float3 at = floor((position - origin.xyz) / origin.w);
    if (!all(at >= 0.0 && at < float3(size))) return LIGHT_GRID_LIST_WALK;
    uint3 c = uint3(at);
    return light_grid_word(LIGHT_GRID_LIST_HEADERS + c.x + size.x * (c.y + size.y * c.z));
}

// shadowless_tree_lighting from the list that starts at word `first`, of a
// cell that holds the point and its normal: the same light, with no walk. The
// estimate takes every node in one pass, which also takes the light of each
// node whose share does not wait for the estimate: one that stands with no
// group that may open over it. A second pass takes the others, where there
// are any.
float3 light_list_lighting(Shading s, float known, uint first, uint share = LIGHT_SHARE_ALL) {
    if (frame.shadowless_lights == 0u) return float3(0.0);
    uint count = light_grid_word(first);
    if (count == LIGHT_LIST_WALK) return shadowless_tree_lighting(s, known, share);
    count = min(count, LIGHT_LIST_WORDS - 1u);
    // What each group that may open, of those over the entry at hand, leaves to what lies under it.
    float shares[LIGHT_LIST_DEPTH];
    float total = max(known, 0.0);
    float3 result = float3(0.0);
    uint waiting = 0u;
    const uint SETTLED = LIGHT_ENTRY_IN | LIGHT_ENTRY_STANDS;
    [loop]
    for (uint i = 0u; i < count; i++) {
        uint entry = light_grid_word(first + 1u + i);
        uint rough = entry >> LIGHT_ENTRY_ROUGH;
        bool settled = (entry & (SETTLED | LIGHT_ENTRY_UNDER)) == SETTLED;
        if ((entry & LIGHT_ENTRY_IN) != 0u && !settled) waiting++;
        bool estimated = (rough & LIGHT_ENTRY_IN) != 0u;
        uint under = rough & LIGHT_ENTRY_UNDER;
        float weight = !estimated ? 0.0 : under > 0u ? shares[under - 1u] : 1.0;
        float opened = 0.0;
        uint at = entry >> LIGHT_ENTRY_NODE;
        if ((weight > 0.0 || settled) && at < frame.light_nodes) {
            Light_Node node = light_nodes[at];
            float distance_squared;
            if (node_reaches(node, s.position, s.normal, distance_squared, share)) {
                float shared = node_share(node, share);
                float3 direction;
                float distance;
                if ((node.flags & LIGHT_NODE_LEAF) != 0u) {
                    Light light = lights[node.child];
                    // A point of a medium takes a light near it as light_lobes does.
                    float bias_sqr = s.medium ? media_distance_bias_sqr : 0.0;
                    float soft_fade = s.medium ? media_soft_fade : 0.0;
                    float3 irradiance = light_contribution(light, s.position, s.normal, direction, distance, shading_footprint(s), bias_sqr, soft_fade);
                    // The estimate of the walks takes the image of a light at its finest level.
                    float3 estimated = light_projects(light) ? light_contribution(light, s.position, s.normal, direction, distance) : irradiance;
                    total += luminance(estimated) * (weight * shared);
                    if (settled) {
                        float3 diffuse, specular;
                        light_lobes_of(light, s, irradiance, direction, distance, diffuse, specular);
                        result += (diffuse + specular) * shared;
                    }
                } else {
                    if ((rough & LIGHT_ENTRY_STANDS) == 0u) opened = estimate_opened(node, distance_squared);
                    if (opened < 1.0 || settled) {
                        float doubt;
                        float3 irradiance = group_contribution(node, s.position, s.normal, direction, distance, doubt);
                        total += luminance(irradiance) * (weight * (1.0 - opened) * shared);
                        if (settled) result += group_radiance_of(node, s, irradiance, direction, distance) * shared;
                    }
                }
            }
        }
        if (estimated) shares[under] = weight * opened;
    }
    if (waiting == 0u) return result;
    total = max(total, 1e-8);
    for (uint i = 0u; i < count; i++) {
        uint entry = light_grid_word(first + 1u + i);
        if ((entry & LIGHT_ENTRY_IN) == 0u || (entry & (SETTLED | LIGHT_ENTRY_UNDER)) == SETTLED) continue;
        uint under = entry & LIGHT_ENTRY_UNDER;
        float weight = under > 0u ? shares[under - 1u] : 1.0;
        float opened = 0.0;
        uint at = entry >> LIGHT_ENTRY_NODE;
        if (weight > 0.0 && at < frame.light_nodes) {
            float distance_squared;
            result += weight * local_node(light_nodes[at], s, total, share, (entry & LIGHT_ENTRY_STANDS) != 0u, opened, distance_squared);
        }
        shares[under] = weight * opened;
    }
    return result;
}

// The lights without shadows at a point: those of the scene from the list
// that starts at word `first` (grid_lights), and those the GPU wrote from
// their own grid (dynamic_lights_lighting).
float3 grid_lights_lighting(Shading s, float known, uint first, uint share = LIGHT_SHARE_ALL) {
    return dynamic_lights_lighting(s, share) + light_list_lighting(s, known, first, share);
}
#endif
#endif
