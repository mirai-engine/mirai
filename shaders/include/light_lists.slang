// Shadowless lights of each world cell. A header per cell names the first
// word of a count followed by light indices. Empty and overflowing cells
// share the two special counts at the start of the texture.
#ifndef MIRAI_LIGHT_LISTS_SLANG
#define MIRAI_LIGHT_LISTS_SLANG
#include "lighting.slang"

#define LIGHT_LIST_WALK 0xFFFFFFFFu
#define LIGHT_GRID_LIST_EMPTY 0u
#define LIGHT_GRID_LIST_WALK 1u

// The texel of word `at` of the lists.
int2 light_grid_texel(uint at) { return int2(int(at % LIGHT_GRID_LIST_WIDTH), int(at / LIGHT_GRID_LIST_WIDTH)); }

#ifndef LIGHT_LISTS_WRITTEN
[[vk::binding(SLOT_LIGHT_LISTS, 0)]] Texture2D<uint> light_lists : register(MIRAI_REGISTER(t, SLOT_LIGHT_LISTS), space0);

uint light_grid_word(uint at) { return light_lists.Load(int3(light_grid_texel(at), 0)); }

// Empty outside the grid, otherwise the header names the list of this cell.
uint grid_lights(float3 position) {
    uint cell = world_light_cell(position);
    if (cell == INVALID) return LIGHT_GRID_LIST_EMPTY;
    return light_grid_word(LIGHT_GRID_LIST_HEADERS + cell);
}

// The lights that reach the point, each by itself: with `trees`, those of the
// nodes from `at` to `end`; then those of the list of its cell; then, with
// `dynamic`, those extensions write (dynamic_walk_next). Both trees are
// in preorder, those with shadows first: a group out of reach is skipped whole
// and none is held, so no thread keeps a stack (light_walk). `split`: the first
// node of the lights without shadows. `part`: what of the light of the others
// gets there. `share`: as for local_lighting. Every light goes through one
// call, as each is a copy of all the lobes, and the lanes look for their next
// light together before they take it.
float3 lights_each(Shading s, bool trees, bool dynamic, uint at, uint end, uint split, float part, uint list, uint share = LIGHT_SHARE_ALL) {
    // Where the entire scene fits (compact_lights), a cell without room takes
    // all its lamps, whose IDs are simply 0 through n - 1.
    bool whole = MIRAI_LIGHTS_COMPACT && list == LIGHT_GRID_LIST_WALK;
    uint count = whole ? frame.light_nodes / 2u : list > LIGHT_GRID_LIST_WALK ? light_grid_word(list) : 0u;
    Dynamic_Walk walk = (Dynamic_Walk)0;
    if (dynamic) walk = dynamic_walk_begin();
    float3 result = float3(0.0);
    [loop]
    while (true) {
        uint light = INVALID;
        float kept = 1.0;
        [loop]
        while (trees && light == INVALID && at < end) {
            Light_Node node = light_nodes[at];
            float distance_squared;
            if (!node_reaches(node, s.position, light_normal(s), distance_squared, share)) {
                at += 2u * max(node.flags >> LIGHT_NODE_COUNT_SHIFT, 1u) - 1u;
                continue;
            }
            if ((node.flags & LIGHT_NODE_LEAF) != 0u) {
                light = node.child;
                if (at < split) kept = part;
            }
            at++;
        }
        if (light == INVALID && count != 0u) {
            light = whole ? count - 1u : light_grid_word(list + count);
            count--;
        }
        if (dynamic && light == INVALID) light = dynamic_walk_next(walk, s.position);
        if (light == INVALID) break;
        result += lamp_lighting(lights[light], s, share) * kept;
    }
    return result;
}

#ifdef MIRAI_LIGHTS_EACH
// The lights without shadows of a surface that blends, a point of glass or a
// forward fragment, each by itself through one
// copy of the lobes. A cell without room takes those of their tree, not the walk
// of its groups, which is most of what the fragment would ask of a driver.
float3 grid_lights_lighting(Shading s, float known, uint first, uint share = LIGHT_SHARE_ALL) {
    uint split = frame.shadowless_lights;
    uint list = split != 0u ? first : LIGHT_GRID_LIST_EMPTY;
    uint end = list == LIGHT_GRID_LIST_WALK ? frame.light_nodes : split;
    return lights_each(s, !MIRAI_LIGHTS_COMPACT, !MIRAI_LIGHTS_COMPACT, split, end, split, 1.0, list, share);
}
#else
// A cell without room takes the bounded walk. Where the entire scene fits
// (compact_lights), all its lamp IDs are simply 0 through n - 1.
float3 light_list_lighting(Shading s, float known, uint first, uint share) {
    if (frame.shadowless_lights == 0u) return float3(0.0);
    uint count = light_grid_word(first);
    bool whole = count >= LIGHT_LIST_WORDS;
    if (whole) {
        if (!MIRAI_LIGHTS_COMPACT) return shadowless_tree_lighting(s, known, share);
        count = frame.light_nodes / 2u;
    }
    float3 result = float3(0.0);
    [loop]
    for (uint i = 0u; i < count; i++) {
        uint id = whole ? i : light_grid_word(first + 1u + i);
        result += lamp_lighting(lights[id], s, share);
    }
    return result;
}

// The lights without shadows at a point: those of the scene from the list
// that starts at word `first` (grid_lights), and those the GPU wrote from
// their own grid (dynamic_lights_lighting).
float3 grid_lights_lighting(Shading s, float known, uint first, uint share = LIGHT_SHARE_ALL) {
    float3 gpu = MIRAI_LIGHTS_COMPACT ? float3(0.0) : dynamic_lights_lighting(s, share);
    return gpu + light_list_lighting(s, known, first, share);
}
#endif
#endif
#endif
