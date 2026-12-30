#include "native.slang"
// What the receivers of a view read of the levels of the sun this frame
// (abi.SHADOW_RECEIVER_*), so that the cull of the maps (shadow_cull.slang)
// draws into a level only the casters whose footprint covers a square of it
// some receiver reads, and none into a level no receiver reads. Nothing is
// kept from the frame before: the depth of this frame tells.
//
// params.phase 0, a thread a pixel of the depth target: the point of its
// surface marks the squares the taps around it read (shadow_filter_reach) on
// the level it takes and, in its band, the next one (sun_pick).
// params.phase 1, with something lit through the air in the view (params.air:
// media, particles), a thread a texel of the depth pyramid (params.level):
// the cone of its pixels, as far as the farthest depth of it and of those
// around it and a slice past that (RECEIVER_AIR_PAST), and below the top of
// what casts (params.top) where the sun is above, gives each turn around the
// eye it covers on the axes of the light the farthest it reaches across them.
// params.phase 2, a thread a square of each level: a square a ray reaches
// within the ring of its level is read.
#include "shadow_maps.slang"
#include "pixel.slang"
#define MIRAI_GROUP_X 16
#define MIRAI_GROUP_Y 16
#define MIRAI_GROUP_Z 1

// view: whose pixels are read, 1 + a nested view, 0 the view itself.
// top: metres the casters reach up to, relative to the origin; FLT_MAX: no top.
struct Params_Block { uint phase; uint air; uint level; uint view; float top; float pad1; float pad2; float pad3; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
// The depth target as the raster of the view left it (reverse Z, 0 where nothing is), or with its nested views, negative in their pixels.
[[vk::binding(SLOT_PASS0, 0)]] Texture2D<float4> depth : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] RWStructuredBuffer<uint> receivers : register(MIRAI_REGISTER(u, SLOT_PASS1), space0);
// Level params.level of the depth pyramid of this frame (hiz.comp).
[[vk::binding(SLOT_PASS2, 0)]] Texture2D<float4> pyramid : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);

// How much farther than the farthest depth around it a ray of the air is read:
// a slice of the media past it, which their filter reaches.
#define RECEIVER_AIR_PAST 1.25

groupshared uint marks[SHADOW_RECEIVER_RAYS];

// A point of the view from the eye at a place of the target, pixels, and a raw depth.
float3 receiver_from_eye(float2 at, float raw) {
    float2 ndc = float2(at.x * frame.inv_resolution.x * 2.0 - 1.0, 1.0 - at.y * frame.inv_resolution.y * 2.0);
    float4 h = mul(frame.inv_view_proj, float4(ndc, raw, 1.0));
    return h.xyz / h.w;
}

// Across the light, on the axes of the levels, and how far that is (sun_across).
float2 receiver_across(float3 v) {
    Shadow_Map first = sun_level(0u);
    return float2(dot(v, first.right), dot(v, first.up));
}
float chebyshev(float2 v) { return max(abs(v.x), abs(v.y)); }

// The turn of a direction across the light, of SHADOW_RECEIVER_BINS.
float receiver_turn(float2 v) { return (atan2(v.y, v.x) + PI) * (float(SHADOW_RECEIVER_BINS) / (2.0 * PI)); }

// The squares of level k the taps of a point of a surface read.
void receiver_mark(uint k, float3 position) {
    Shadow_Map m = sun_level(k);
    float2 at = shadow_map_local(m, position).xy;
    float reach = shadow_filter_reach(m) + shadow_map_texel(m);
    int2 first, last;
    if (!shadow_receiver_tiles(m, at - reach, at + reach, first, last)) return;
    for (int y = first.y; y <= last.y; y++) InterlockedOr(marks[shadow_receiver_word(k, y)], shadow_receiver_row(first, last, y));
}

void surfaces(uint2 p, uint index) {
    for (uint i = index; i < SHADOW_RECEIVER_RAYS; i += MIRAI_GROUP_X * MIRAI_GROUP_Y) marks[i] = 0u;
    GroupMemoryBarrierWithGroupSync();
    if (all(float2(p) < frame.resolution) && pixel_view(int2(p)) == params.view) {
        float raw = abs(depth.Load(int3(p, 0)).r);
        Sun_Pick pick;
        if (raw > 0.0) {
            float3 position = frame.camera_position.xyz + receiver_from_eye(float2(p) + 0.5, raw);
            if (sun_pick(position, pick)) {
                receiver_mark(pick.level, position);
                if (pick.blend > 0.0 && pick.level + 1u < sun_levels()) receiver_mark(pick.level + 1u, position);
            }
        }
    }
    GroupMemoryBarrierWithGroupSync();
    // Most groups find their squares marked already: a read spares the atomic.
    for (uint i = index; i < SHADOW_RECEIVER_RAYS; i += MIRAI_GROUP_X * MIRAI_GROUP_Y) {
        uint bits = marks[i];
        if (bits != 0u && (receivers[i] & bits) != bits) InterlockedOr(receivers[i], bits);
    }
}

// A ray of the air reaches `across` in turn `bin`: above 0, so that a turn
// no ray took (0) tells from one along the light.
void reach_turn(uint bin, float across) {
    uint at = SHADOW_RECEIVER_RAYS + bin % SHADOW_RECEIVER_BINS;
    across = max(across, 1e-30);
    if (asfloat(receivers[at]) < across) InterlockedMax(receivers[at], asuint(across));
}

void air(uint2 b) {
    uint width, height;
    pyramid.GetDimensions(width, height);
    float side = float(2u << params.level);
    if (any(float2(b) * side >= frame.resolution)) return;
    // The farthest depth of the texel and of those around it (reverse Z: the least).
    float farthest = 1.0;
    for (int y = -1; y <= 1; y++) {
        for (int x = -1; x <= 1; x++) {
            int2 at = clamp(int2(b) + int2(x, y), int2(0, 0), int2(width, height) - 1);
            farthest = min(farthest, pyramid.Load(int3(at, 0)).r);
        }
    }
    float3 eye = frame.camera_position.xyz;
    float3 toward = frame.sun_direction.xyz;
    float2 low = float2(b) * side, high = min(low + side, frame.resolution);
    float3 rays[4];
    rays[0] = receiver_from_eye(low, 1.0);
    rays[1] = receiver_from_eye(float2(high.x, low.y), 1.0);
    rays[2] = receiver_from_eye(high, 1.0);
    rays[3] = receiver_from_eye(float2(low.x, high.y), 1.0);
    // What lies above the top of the casters under a sun above sees it whole.
    bool topped = toward.y > 0.0 && params.top < FLT_MAX;
    bool rising = true;
    float most_far = 0.0, most_top = 0.0;
    float2 across[4];
    for (uint i = 0u; i < 4u; i++) {
        across[i] = receiver_across(rays[i]);
        rising = rising && rays[i].y > 0.0;
        if (farthest > 0.0) {
            float2 at = low + float2(i == 1u || i == 2u ? high.x - low.x : 0.0, i >= 2u ? high.y - low.y : 0.0);
            most_far = max(most_far, chebyshev(receiver_across(receiver_from_eye(at, farthest))));
        }
        if (rays[i].y > 0.0) most_top = max(most_top, chebyshev(across[i]) / rays[i].y);
    }
    if (topped && rising && eye.y >= params.top) return;
    float far = farthest > 0.0 ? RECEIVER_AIR_PAST * most_far : FLT_MAX;
    // The farthest across the light of a cone below a plane is at a corner.
    if (topped && rising) far = min(far, (params.top - eye.y) * most_top);
    // A cone around the light covers every turn; else the turns of its corners.
    bool around = true, away = true;
    for (uint i = 0u; i < 4u; i++) {
        float3 side_normal = cross(rays[i], rays[(i + 1u) % 4u]);
        float s = dot(side_normal, toward);
        around = around && s >= 0.0;
        away = away && s <= 0.0;
    }
    if (around || away) {
        for (uint bin = 0u; bin < SHADOW_RECEIVER_BINS; bin++) reach_turn(bin, far);
        return;
    }
    float first = receiver_turn(across[0]), lowest = 0.0, highest = 0.0;
    for (uint i = 1u; i < 4u; i++) {
        float turn = receiver_turn(across[i]) - first;
        turn -= round(turn / float(SHADOW_RECEIVER_BINS)) * float(SHADOW_RECEIVER_BINS);
        lowest = min(lowest, turn);
        highest = max(highest, turn);
    }
    int from = int(floor(first + lowest)) - 1, to = int(floor(first + highest)) + 1;
    for (int bin = from; bin <= to; bin++) reach_turn(uint(bin + int(SHADOW_RECEIVER_BINS)), far);
}

void squares(uint k, uint square) {
    if (k >= sun_levels()) return;
    Shadow_Map m = sun_level(k), first = sun_level(0u);
    float reach = shadow_filter_reach(m) + shadow_map_texel(m);
    float2 eye = shadow_map_local(m, frame.camera_position.xyz).xy;
    float2 size = (m.span.zw - m.span.xy) / float(SHADOW_RECEIVER_TILES);
    float2 low = m.span.xy + float2(square % SHADOW_RECEIVER_TILES, square / SHADOW_RECEIVER_TILES) * size - reach - eye;
    float2 high = low + size + 2.0 * reach;
    // The ring of the level: nearer than this a point takes a finer level, past its band (sun_pick).
    float held = 0.5 * (first.span.z - first.span.x) * (1.0 - SHADOW_LEVEL_EDGE);
    float inner = k == 0u ? 0.0 : (1.0 - SHADOW_LEVEL_BAND) * held * float(1u << (k - 1u));
    float2 outer = max(abs(low), abs(high));
    if (max(outer.x, outer.y) < inner) return;
    float2 gap = max(max(low, -high), float2(0.0));
    float need = max(inner, max(gap.x, gap.y));
    uint from = 0u, count = SHADOW_RECEIVER_BINS;
    if (gap.x > 0.0 || gap.y > 0.0) {
        float2 corners[4] = { low, float2(high.x, low.y), high, float2(low.x, high.y) };
        float middle = receiver_turn(0.5 * (low + high)), lowest = 0.0, highest = 0.0;
        for (uint i = 0u; i < 4u; i++) {
            float turn = receiver_turn(corners[i]) - middle;
            turn -= round(turn / float(SHADOW_RECEIVER_BINS)) * float(SHADOW_RECEIVER_BINS);
            lowest = min(lowest, turn);
            highest = max(highest, turn);
        }
        int start = int(floor(middle + lowest)) - 1;
        from = uint(start + int(SHADOW_RECEIVER_BINS));
        count = min(uint(int(floor(middle + highest)) + 1 - start + 1), SHADOW_RECEIVER_BINS);
    }
    for (uint i = 0u; i < count; i++) {
        float across = asfloat(receivers[SHADOW_RECEIVER_RAYS + (from + i) % SHADOW_RECEIVER_BINS]);
        if (across > 0.0 && across >= need) {
            int y = int(square / SHADOW_RECEIVER_TILES), x = int(square % SHADOW_RECEIVER_TILES);
            InterlockedOr(receivers[shadow_receiver_word(k, y)], shadow_receiver_row(int2(x, y), int2(x, y), y));
            return;
        }
    }
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID, uint3 group : SV_GroupID, uint index : SV_GroupIndex) {
    if (params.phase == 0u) surfaces(id.xy, index);
    else if (params.phase == 1u) air(id.xy);
    else squares(group.x, index);
}
