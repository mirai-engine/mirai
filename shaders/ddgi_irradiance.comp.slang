#include "native.slang"
// The irradiance of each probe chosen this frame from its rays, into its
// octahedral tile (6x6 interior and a border of one texel that wraps for
// bilinear filtering). Its rays are the same every update. The rays and the
// tiles hold the light encoded (probe_light_encode); this pass weighs,
// filters and blends it decoded. The alpha of a texel is the share of its
// light that comes from the sky, which a smooth lobe sees as the background a
// frame shows (probe_specular).
//
// Each texel takes, with what its rays give, what the probes next to it along
// the grid hold in the same direction, where they see what this probe would:
// the point their rays meet there (their mean distance) lies within
// PROBE_FILTER_ANGLE of that direction from this probe, and this probe's own
// distance that way ends there too; a wall
// between them, or a corner, leaves the neighbor out. A neighbor moved out of
// a wall thinner than the spacing, to its other side, sees the light beyond
// it the same way, behind what this probe meets. The
// neighbors are read from the atlas ddgi_keep.comp copies each probe into
// after its trace, never from the one being written: what each held after its
// last trace. A probe a change keeps awake filters as a settled one does: with
// its own rays alone its light strayed from that of the settled probes around,
// and a change that woke the coarse cascades over a view (a thrown cube that
// glows) moved the light of the whole volume, and of the fog it lights, until
// they settled again.
//
// A probe follows a change of its light whole. Its light moves between traces
// also by the noise of the bounces its rays read from the volume: it measures how much
// (Probe.frames.w, as shares of its light: how far it moves, and which way on
// the whole). What goes one way is light still arriving, not noise: only the
// rest counts, else a probe that comes to its light by even steps takes them for
// noise and stops short of it. A change within the noise moves the
// probe by PROBE_BLEND only, so that it comes to the mean of that noise
// instead of keeping the noise of its last trace. A probe whose light moved
// by more than its noise, or PROBE_SETTLED, is traced again next frame with
// the probes beside it, which read it, unless what moved adds up to nothing
// a view shows (PROBE_ASLEEP): what its rays meet is still settling,
// and a probe new to its cell is traced twice. One whose light stays is left
// alone until a change reaches it, or one beside it moves. One whose light
// moved by no more than half of PROBE_SETTLED, or by less than the view can
// show (PROBE_UNSEEN, exposed), and no change keeps awake, says so to
// ddgi_relocate.comp (CHOSEN_STILL), as one buried does: a turn by time that
// leaves it there lets it wait longer for the next. Measured against what it
// would take, not against what the blend wrote, a probe still approaching
// its light keeps its turns. What moves one whose rays meet what changes by
// itself (CHOSEN_PASSING) is followed by its turns: it wakes neither itself,
// unless a change keeps it awake or it is new, nor the probes beside it that
// take turns of their own, so that the time does not keep waking the volume.
// A probe that sees the inside of geometry with
// more than a quarter of its rays keeps what it held, if it held the light of
// this cell: something moved over it.
#define PROBES_WRITABLE
#define CHOSEN_WRITABLE
#include "probe_update.slang"
#include "probe_tile.slang"
#define MIRAI_GROUP_X IRRADIANCE_TILE
#define MIRAI_GROUP_Y IRRADIANCE_TILE
#define MIRAI_GROUP_Z 1
#define PROBE_SETTLED 0.01
// A move of the light of a probe, in exposed scene-linear units, below what
// the view shows: a third of the smallest step of an 8-bit display.
#define PROBE_UNSEEN 1e-4
// The same of a move too small to add up to one the view shows: light that
// fades out in a closed room moves by the same share of itself for good.
#define PROBE_ASLEEP (0.01 * PROBE_UNSEEN)
// How many times its noise the light of a probe must move to be a change, the
// share of the new light a move within it takes, and how fast the noise
// follows what the probe measures.
#define PROBE_NOISE_CHANGE 2.0
#define PROBE_BLEND 0.25
#define PROBE_NOISE_RATE 0.25
// The cosine of the angle a neighbor's point may lie off a direction, the
// weight of a neighbor against the probe's own rays, how far, in spacings,
// the point a neighbor sees may lie from where this probe's own distance that
// way ends, and the share of the distance limit from which a distance is
// open: the probe meets nothing as far as it looks.
#define PROBE_FILTER_ANGLE 0.97
#define PROBE_FILTER_WEIGHT 0.5
#define PROBE_FILTER_REACH 0.5
#define PROBE_FILTER_OPEN 0.9

[[vk::binding(SLOT_PASS0, 0)]] Texture2D<float4> ray_data : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> irradiance : register(MIRAI_REGISTER(u, SLOT_PASS1), space0);
// What each probe held after its last trace (ddgi_keep.comp).
[[vk::binding(SLOT_PASS3, 0)]] Texture2D<float4> kept : register(MIRAI_REGISTER(t, SLOT_PASS3), space0);

groupshared float4 tile_values[IRRADIANCE_TILE][IRRADIANCE_TILE];
// The tile of the light around the narrow lobes: more texels than threads, so a
// thread takes every one a group of threads apart, by its index.
#define GLOSS int(PROBE_GLOSS_TILE)
#define THREADS (MIRAI_GROUP_X * MIRAI_GROUP_Y)
groupshared float4 gloss_values[GLOSS * GLOSS];
#define MAX_RAYS 256
groupshared float4 ray_values[MAX_RAYS];
groupshared float3 ray_dirs[MAX_RAYS];
groupshared uint backfaces;
// The light of the tile, before or after, how much it moved, in thousandths
// of its brightest texel, and that texel.
groupshared uint tile_light;
groupshared uint tile_moved;
groupshared uint tile_peak;
groupshared int tile_drift;

float max3(float3 v) { return max(v.x, max(v.y, v.z)); }
float min3(float3 v) { return min(v.x, min(v.y, v.z)); }
float2 unpack_halves(uint bits) { return float2(half_value(bits & 0xffffu), half_value(bits >> 16u)); }

// The alpha of each decoded ray is its share of sky.
float4 probe_lobe<let NARROW : bool>(float3 dir, uint rays) {
    float4 sum = float4(0.0);
    float weight = 0.0;
    for (uint r = 0u; r < rays; r++) {
        float w = dot(dir, ray_dirs[r]);
        if (NARROW ? w < 0.8 : !(w > 0.0)) continue;
        if (NARROW) w = pow(w, PROBE_GLOSS_POWER);
        sum += ray_values[r] * w;
        weight += w;
    }
    return weight > (NARROW ? 1e-6 : 1e-4) ?
        float4(finite_or_zero(sum.rgb / weight), sum.a / weight) : float4(0.0);
}

// The light a texel takes: `blend` of the way from what it held (`stored`,
// as the atlas keeps it, and decoded) to `fresh`, or all the way in each
// channel where that step is less than the half float of the atlas holds:
// there the probe would stay short of its light for good.
float4 probe_blend(float4 stored, float4 before, float4 fresh, float blend) {
    float4 blended = lerp(before, fresh, blend);
    return float4(select(probe_light_encode(blended.rgb) == stored.rgb, fresh.rgb, blended.rgb), blended.a);
}

// What a probe next to this one along the grid, `step` away, holds in
// direction `dir` (interior texel `local` of its tile), with its share of the
// sky, where it sees what this probe, slot `self_index` at `self`, would; a
// below 0 where it does not.
float4 probe_neighbor(int3 cell, uint cascade, int3 step, uint self_index, float3 self, float3 dir, int2 local) {
    int3 other_cell = cell + step;
    int3 corner = probe_corner_cell(cascade);
    if (any(other_cell < corner) || any(other_cell >= corner + int3(frame.volume_counts.xyz))) return float4(0.0, 0.0, 0.0, -1.0);
    uint other = probe_slot(cascade, other_cell);
    int4 probe = probes[other].cell;
    if (!probe_holds(probe, other_cell) || (probe.w & PROBE_BURIED) != 0) return float4(0.0, 0.0, 0.0, -1.0);
    uint per_row = frame.volume_atlas.x;
    int2 tile = int2(int(other % per_row), int(other / per_row));
    float2 oct = oct_encode(dir) * 0.5 + 0.5;
    int2 inside = 1 + min(int2(oct * float(DISTANCE_TILE - 2)), int2(DISTANCE_TILE - 3));
    float limit = probe_distance_limit(cascade);
    float reach = distance_atlas.Load(int3(tile * DISTANCE_TILE + inside, 0)).r * limit;
    float3 seen = probe_world_position(other) + dir * reach;
    if (dot(normalize(seen - self), dir) < PROBE_FILTER_ANGLE) return float4(0.0, 0.0, 0.0, -1.0);
    // Where its own distance ends short of that point, something stands
    // between; where it ends beyond the point the neighbor meets, the
    // neighbor sees a surface this probe looks past. An open distance says
    // neither.
    int2 self_tile = int2(int(self_index % per_row), int(self_index / per_row));
    float own = distance_atlas.Load(int3(self_tile * DISTANCE_TILE + inside, 0)).r * limit;
    float apart = length(seen - self);
    float slack = PROBE_FILTER_REACH * probe_spacing(cascade);
    bool own_open = own >= PROBE_FILTER_OPEN * limit;
    bool seen_open = reach >= PROBE_FILTER_OPEN * limit;
    if ((!own_open && own < apart - slack) || (!seen_open && own > apart + slack)) return float4(0.0, 0.0, 0.0, -1.0);
    float4 held = kept.Load(int3(tile * IRRADIANCE_TILE + local, 0));
    return float4(probe_light_decode(held.rgb), held.a);
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group_id : SV_GroupID, uint3 local_id : SV_GroupThreadID, uint local_index : SV_GroupIndex) {
    uint slot = group_id.x;
    if (slot >= chosen[0]) return;
    uint probe = chosen[1u + slot];
    uint rays = min(params.rays_per_probe, uint(MAX_RAYS));
    if (local_index == 0u) { backfaces = 0u; tile_light = 0u; tile_moved = 0u; tile_peak = 0u; tile_drift = 0; }
    GroupMemoryBarrierWithGroupSync();
    for (uint r = local_index; r < rays; r += (MIRAI_GROUP_X * MIRAI_GROUP_Y)) {
        float4 ray_value = ray_data.Load(int3(int2(r, slot), 0));
        float sky = ray_value.a >= params.max_distance ? 1.0 : 0.0;
        ray_values[r] = float4(probe_light_decode(ray_value.rgb), sky);
        // A ray that met the inside of geometry has no direction: no texel weighs it.
        ray_dirs[r] = ray_value.a < 0.0 ? float3(0.0) : probe_ray_direction(probe, r, params.rays_per_probe);
        if (ray_value.a < 0.0) InterlockedAdd(backfaces, 1u);
    }
    GroupMemoryBarrierWithGroupSync();
    uint cascade;
    int3 cell = probe_slot_cell(probe, cascade);
    int4 state = probes[probe].cell;
    bool held = probe_holds(state, cell);
    bool buried = backfaces * 4u > rays;
    // Buried, it keeps what it had.
    if (buried && local_index == 0u) chosen[chosen_traced(slot)] |= CHOSEN_STILL;
    if (buried && held) return;
    int2 local = int2(local_id.xy);
    uint per_row = frame.volume_atlas.x;
    int2 origin = int2(int(probe % per_row), int(probe / per_row)) * IRRADIANCE_TILE;
    bool interior = all(local >= int2(1)) && all(local < int2(IRRADIANCE_TILE - 1));
    float light = 0.0, moved = 0.0, drift = 0.0;
    float4 stored = interior ? kept.Load(int3(origin + local, 0)) : float4(0.0);
    float4 before = float4(probe_light_decode(stored.rgb), stored.a);
    if (interior) {
        float2 oct = ((float2(local - 1) + 0.5) / float(IRRADIANCE_TILE - 2)) * 2.0 - 1.0;
        float3 texel_dir = oct_decode(oct);
        float4 value = probe_lobe<false>(texel_dir, rays);
        float3 self = probe_world_position(probe);
        float filter_weight = 1.0;
        int3 steps[6] = {int3(1, 0, 0), int3(-1, 0, 0), int3(0, 1, 0), int3(0, -1, 0), int3(0, 0, 1), int3(0, 0, -1)};
        for (int k = 0; k < 6; k++) {
            float4 there = probe_neighbor(cell, cascade, steps[k], probe, self, texel_dir, local);
            if (there.a < 0.0) continue;
            value += there * PROBE_FILTER_WEIGHT;
            filter_weight += PROBE_FILTER_WEIGHT;
        }
        value /= filter_weight;
        tile_values[local.y][local.x] = value;
        // By channel: a change of hue may leave the luminance where it was.
        float3 step = value.rgb - before.rgb;
        light = max3(max(value.rgb, before.rgb));
        moved = max3(abs(step));
        drift = max3(step) > -min3(step) ? moved : -moved;
        InterlockedMax(tile_peak, asuint(light));
    }
    GroupMemoryBarrierWithGroupSync();
    float peak = asfloat(tile_peak);
    if (interior && peak > 0.0) {
        InterlockedAdd(tile_light, uint(light / peak * 1000.0 + 0.5));
        InterlockedAdd(tile_moved, uint(min(moved / peak, 1.0) * 1000.0 + 0.5));
        InterlockedAdd(tile_drift, int(round(clamp(drift / peak, -1.0, 1.0) * 1000.0)));
    }
    GroupMemoryBarrierWithGroupSync();
    float share = float(tile_moved) / max(float(tile_light), 1.0);
    float2 usual = held ? unpack_halves(probes[probe].hits.w) : float2(0.0);
    float noise = max(usual.x - abs(usual.y), 0.0);
    bool marked = (state.w & PROBE_MARKED) != 0;
    bool change = !held || marked || share > max(PROBE_SETTLED, PROBE_NOISE_CHANGE * noise);
    if (interior && !change) tile_values[local.y][local.x] = probe_blend(stored, before, tile_values[local.y][local.x], PROBE_BLEND);
    int2 gloss_origin = int2(probe_gloss_origin(float2(origin / IRRADIANCE_TILE), probe_gloss_under()));
    int across = GLOSS - 2;
    for (int j = int(local_index); j < across * across; j += THREADS) {
        int2 inside = int2(j % across, j / across);
        int2 at = inside + 1;
        float3 dir = oct_decode(((float2(inside) + 0.5) / float(across)) * 2.0 - 1.0);
        float4 fresh = probe_lobe<true>(dir, rays);
        if (!change) {
            float4 old = irradiance[gloss_origin + at];
            fresh = probe_blend(old, float4(probe_light_decode(old.rgb), old.a), fresh, PROBE_BLEND);
        }
        gloss_values[at.y * GLOSS + at.x] = fresh;
    }
    GroupMemoryBarrierWithGroupSync();
    int2 source = interior ? local : probe_tile_interior(local, IRRADIANCE_TILE);
    float4 value = tile_values[source.y][source.x];
    irradiance[origin + local] = float4(probe_light_encode(value.rgb), value.a);
    for (int k = int(local_index); k < GLOSS * GLOSS; k += THREADS) {
        int2 at = int2(k % GLOSS, k / GLOSS);
        int2 from = probe_tile_interior(at, GLOSS);
        float4 gloss = gloss_values[from.y * GLOSS + from.x];
        irradiance[gloss_origin + at] = float4(probe_light_encode(gloss.rgb), gloss.a);
    }
    if (local_index != 0u || buried) return;
    if (!marked) {
        float turned = held ? float(tile_drift) / max(float(tile_light), 1.0) : 0.0;
        usual = lerp(usual, float2(held ? share : 0.0, turned), PROBE_NOISE_RATE);
        probes[probe].frames.w = half_bits(usual.x) | (half_bits(usual.y) << 16u);
    }
    // The mean move of a texel, exposed.
    float seen = float(tile_moved) * 0.001 * peak / float((IRRADIANCE_TILE - 2) * (IRRADIANCE_TILE - 2)) * frame.exposure;
    if (held && !marked && (share <= 0.5 * PROBE_SETTLED || seen <= PROBE_UNSEEN)) chosen[chosen_traced(slot)] |= CHOSEN_STILL;
    // A first fill has no previous light to compare. Visible first fills are counted at selection.
    else if (held) InterlockedAdd(chosen[5u + 2u * params.room], 1u);
    if (held && (share <= max(PROBE_SETTLED, PROBE_NOISE_CHANGE * noise) || (!marked && seen <= PROBE_ASLEEP))) return;
    bool passing = (chosen[chosen_traced(slot)] & CHOSEN_PASSING) != 0u;
    if (!passing || !held || marked) InterlockedMax(probes[probe].frames.z, params.frame_number + 1u);
    // What the probes beside it read of it moved: they are traced again next
    // frame, and a change spreads through the volume while it moves them.
    int3 corner = probe_corner_cell(cascade);
    int3 steps[6] = {int3(1, 0, 0), int3(-1, 0, 0), int3(0, 1, 0), int3(0, -1, 0), int3(0, 0, 1), int3(0, 0, -1)};
    for (int k = 0; k < 6; k++) {
        int3 other_cell = cell + steps[k];
        if (any(other_cell < corner) || any(other_cell >= corner + int3(frame.volume_counts.xyz))) continue;
        uint other = probe_slot(cascade, other_cell);
        int4 beside = probes[other].cell;
        if (!probe_holds(beside, other_cell) || (passing && (beside.w & PROBE_PASSING) != 0)) continue;
        InterlockedMax(probes[other].frames.z, params.frame_number + 1u);
    }
}
