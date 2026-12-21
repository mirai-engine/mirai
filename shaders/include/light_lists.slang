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
