#include "native.slang"
// The tiles of 8 by 8 pixels of the view in lists, with the dispatch of each:
// those that show a surface and need no layer but what a thin one lets through
// nor have local lights, the others that show one, those with a pixel nothing is drawn in, and of the
// others those with a pixel of a subsurface (shade.comp, subsurface.comp), and
// those that need local lights and no layer.
#include "gbuffer.slang"
#include "light.slang"
#define LIGHT_LISTS_SLOT SLOT_LIGHT_LISTS
#include "light_lists.slang"
#include "extension_lights.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

struct Params_Block { uint columns; uint room; uint pad0; uint pad1; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS0, 0)]] Texture2D<float4> g_depth : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
// Of each list, its dispatch and how many tiles; from word SHADE_TILES_HEAD, the tiles of each, x | y << 16, params.room of them.
[[vk::binding(SLOT_PASS1, 0)]] RWStructuredBuffer<uint> tiles : register(MIRAI_REGISTER(u, SLOT_PASS1), space0);

groupshared uint shown;
groupshared uint layered;
groupshared uint empty;
groupshared uint scatters;

void list_tile(uint list, uint2 tile) {
    uint place;
    InterlockedAdd(tiles[list * 4u + 3u], 1u, place);
    InterlockedMax(tiles[list * 4u], min(place + 1u, params.columns));
    InterlockedMax(tiles[list * 4u + 1u], place / params.columns + 1u);
    tiles[SHADE_TILES_HEAD + list * params.room + place] = tile.x | (tile.y << 16u);
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint3 id : SV_DispatchThreadID, uint index : SV_GroupIndex) {
    if (index == 0u) {
        shown = 0u;
        layered = 0u;
        empty = 0u;
        scatters = 0u;
    }
    GroupMemoryBarrierWithGroupSync();
    if (all(id.xy < uint2(frame.resolution))) {
        if (depth_empty(g_depth.Load(int3(int2(id.xy), 0)).r)) {
            InterlockedOr(empty, 1u);
        } else {
            InterlockedOr(shown, 1u);
            uint bits = gbuffer_extra_target.Load(int3(int2(id.xy), 0)).x & (MATERIAL_LAYERS_HELD | MATERIAL_LAYER_UNLIT);
            if ((bits & ~MATERIAL_LAYERS_PLAIN) != 0u) InterlockedOr(layered, 1u);
            if ((bits & MATERIAL_LAYER_SUBSURFACE) != 0u) InterlockedOr(scatters, 1u);
        }
    }
    GroupMemoryBarrierWithGroupSync();
    if (index != 0u) return;
    if (empty != 0u) list_tile(2u, group.xy);
    uint tile = light_tile_at(group.xy * 8u / LIGHT_TILE);
    bool lights = ((light_words[light_half_at(tile, 0u)] | light_words[light_half_at(tile, 1u)]) & 0xffffu) != 0u;
#ifdef MIRAI_HOOK_LIGHTS
    lights = lights || mirai_extension_light_count() > 0u;
#endif
    if (shown != 0u) list_tile(scatters != 0u ? 3u : layered != 0u ? 1u : lights ? 4u : 0u, group.xy);
}
