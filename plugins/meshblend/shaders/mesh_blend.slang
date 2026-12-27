//! mirai constant TILE uint ../runtime/meshblend.odin
//! mirai constant SEARCH_ROW uint ../runtime/meshblend.odin
//! mirai constant ARGS_WORDS uint ../runtime/meshblend.odin
#include <constants/plugins/meshblend.slang>
#include "visibility.slang"
#include "pixel.slang"

struct Mesh_Blend_Params {
    float noise, noise_scale, min_pixels, max_widen;
    uint values, tiles_x, tiles_y, capacity;
    uint step;
    float widest; // search bound on the unmarked side of a seam, in metres
};
struct Blend_Value {
    float width;
    uint group;
};
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Mesh_Blend_Params> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS0, 0)]] StructuredBuffer<Visible_Cluster> visible : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<uint> visibility : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] Texture2D<float4> opaque_depth : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS5, 0)]] StructuredBuffer<Blend_Value> values : register(MIRAI_REGISTER(t, SLOT_PASS5), space0);

static const uint TILES_MARK = 0u;
static const uint TILES_ROWS = 1u;
static const int TILE_REACH_MAX = 32;

// Shared indirect dispatch (SEARCH_ROW, rows, 1), active count, then three tile arrays.
static const uint ARGS_ROWS = 1u;
static const uint ARGS_TILES = 3u;
uint reach_word(uint tile) { return ARGS_WORDS + tile; }
uint rows_word(uint tile) { return ARGS_WORDS + params.capacity + tile; }
uint list_word(uint slot) { return ARGS_WORDS + 2u * params.capacity + slot; }
uint tile_slot(uint2 group) { return group.y * SEARCH_ROW + group.x; }
int2 tile_pixel(uint tile, uint2 local) {
    return int2(uint2(tile & 0xffffu, tile >> 16u) * TILE + local);
}
uint surface_slot(uint slot, uint2 local) { return slot * TILE * TILE + local.y * TILE + local.x; }
static const uint UNCHANGED = 0xffffffffu; // two NaNs, never a pair of finite half floats

struct Sample {
    uint id; // instance + 1, zero for background and nested views
    Blend_Value data;
    float depth;
    float3 position;
};

Blend_Value instance_data(uint id) {
    Blend_Value none = {0.0, 0u};
    if (id == 0u) return none;
    uint index = id - 1u;
    uint object = instance_batched(index) ? batch_row(batch_of(index)).meta.z : instances[index].meta.z;
    if (object < params.values) {
        Blend_Value value = values[object];
        if (value.group != 0u) return value;
    }
    none.group = object;
    return none;
}

bool same_group(Blend_Value a, Blend_Value b) { return a.group == b.group; }
float pair_width(Blend_Value a, Blend_Value b) {
    return min(a.width, b.width) > 0.0 ? min(a.width, b.width) : max(a.width, b.width);
}
bool inside(int2 p) { return all(p >= int2(0)) && all(p < int2(frame.resolution)); }

// Only the main view's cluster list is bound. A nested id indexes a different list.
uint instance_at(int2 p, float depth) {
    if (depth <= 0.0 || pixel_view(p) != 0u) return 0u;
    uint id = visibility.Load(int3(p, 0));
    if (id == 0u) return 0u;
    return visible[visibility_entry(id)].instance + 1u;
}
uint id_drawn(int2 p) {
    if (!inside(p)) return 0u;
    return instance_at(p, opaque_depth_at(opaque_depth, p));
}
Sample sample_at(int2 p) {
    Sample s;
    s.depth = opaque_depth_at(opaque_depth, p);
    s.id = instance_at(p, s.depth);
    s.data = instance_data(s.id);
    s.position = position_from_depth((float2(p) + 0.5) * frame.inv_resolution, s.depth);
    return s;
}

float projected(float width, float depth) {
    return width / max(frame.footprint.x + frame.footprint.y * depth, 1e-6);
}
float wanted_pixels() { return params.min_pixels * frame.resolution.y / 1080.0; }
float seam_width(float width, float depth) {
    return width * clamp(wanted_pixels() / max(projected(width, depth), 1e-6), 1.0, params.max_widen);
}
float seam_radius(float width, float depth) {
    return min(projected(width, depth), min(frame.resolution.y * 0.2, float(TILE_REACH_MAX * TILE)));
}
