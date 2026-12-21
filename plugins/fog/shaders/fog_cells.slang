// What the passes of the cells of the grid share (fog.fog_record): where a
// cell is and what a lighting sample of it takes, its block of 4 x 4 x 4 and
// what the blocks texture says of it, the medium the volumes hold there, and
// what the frame before left where it was. The stage that includes this
// declares, before it, linear_depth for FOG_DEPTH, light_before and
// depth_before for FOG_HISTORY and column_reach for FOG_REACH; it binds the
// noise at FOG_NOISE_SLOT.
#ifndef FOG_CELLS_SLANG
#define FOG_CELLS_SLANG
#include "fog_volumes.slang"
#include "depth.slang"

// A block: the cells of a group of the passes of the cells.
#define FOG_BLOCK 4u
// fog.BLOCK_*: the bits of the word of a block in the blocks texture, and
// from FOG_BLOCK_VOLUMES up the volumes that reach it.
#define FOG_BLOCK_MEDIUM 1u   // some cell of it holds a medium that no wall hides
#define FOG_BLOCK_SHADOWED 2u // a light with shadows may reach it (fog_rays, fog_lit_cut)
#define FOG_BLOCK_LOCAL 4u    // a local light may reach it
#define FOG_BLOCK_GLOWS 8u    // some cell of it glows
#define FOG_BLOCK_CHANGED 16u // what lights it changed since the frame before: it keeps nothing of it
#define FOG_BLOCK_SEEN 32u    // the eye sees it through what lies before it (fog_blocks.comp)
#define FOG_BLOCK_FIELD 64u   // a field can change the source from one frame to the next
#define FOG_BLOCK_VOLUMES 16u

// The weight of what the frames before found, in each frame.
static const float FOG_HISTORY_WEIGHT = 0.9;

// The block of a cell, and how many blocks hold a number of cells.
uint3 fog_block_of(uint3 id) { return id / FOG_BLOCK; }
uint fog_blocks_along(uint cells) { return (cells + FOG_BLOCK - 1u) / FOG_BLOCK; }

// The blocks fog_lit_cut and fog_lit light, listed by fog_blocks.comp in
// the blocks texture past the words of the slices beyond the grid: list
// FOG_LIST_LIT those the eye sees with a medium, FOG_LIST_CUT those of them
// a light with shadows reaches. Each takes as many places as the grid has
// blocks, the index of a block in each, FOG_LIST_NONE where fog_medium.comp
// left none. Its groups go FOG_LIST_ROW to a row of the dispatch
// (fog.fog_record), whose counts follow the lists in the dispatch buffer.
#define FOG_LIST_LIT 0u
#define FOG_LIST_CUT 1u
#define FOG_LIST_NONE 0xFFFFFFFFu
#define FOG_LIST_ROW 4096u
// fog.Gpu_Dispatch, in words: the group counts of each list, then how many
// blocks each holds.
#define FOG_DISPATCH_COUNT 6u

uint3 fog_grid_blocks() { return uint3(fog_blocks_along(fog.grid.x), fog_blocks_along(fog.grid.y), fog_blocks_along(fog.grid.z)); }
uint fog_block_index(uint3 b) { uint3 n = fog_grid_blocks(); return b.x + n.x * (b.y + n.y * b.z); }
uint3 fog_block_at(uint i) { uint3 n = fog_grid_blocks(); return uint3(i % n.x, (i / n.x) % n.y, i / (n.x * n.y)); }
// Where place i of a list is in the blocks texture.
uint3 fog_list_at(uint list, uint i) {
    uint3 b = fog_block_at(i);
    return uint3(b.xy, fog_blocks_along(fog.grid.z) + fog_blocks_along(fog.far) + list * fog_grid_blocks().z + b.z);
}
// The spans of cells fog_around.comp takes the light around at the corners
// of: 2 x 2 across the view, 1 along it, where it changes most over a cell.
uint3 fog_around_cells() { return uint3((fog.grid.xy + 1u) / 2u, fog.grid.z); }

bool fog_sun_lights() { return frame.sun_direction.w > 0.5 && frame.sun_shares.y > 0.0; }

// The sun reaches the cells through rays at 2 x 2 x 1 of them (fog_rays):
// a view that drew no level of its maps.
bool fog_sun_traced() { return fog_sun_lights() && frame.sun_maps.x == 0u; }

#ifdef FOG_NOISE_SLOT
// The noise the wisps of the variable volumes are made of (fog_noise.comp).
[[vk::binding(FOG_NOISE_SLOT, 0)]] Texture3D<float> fog_noise_texture : register(MIRAI_REGISTER(t, FOG_NOISE_SLOT), space0);
#endif

// fog.slang fog_wisps, from the noise.
float fog_wisps_read(Fog_Volume v, float3 position, float footprint) {
    if (!(v.params.x > 0.0)) return 1.0;
    float n = 0.0;
    for (uint k = 0u; k < FOG_WISP_OCTAVES; k++) {
        float size = FOG_WISP_SIZES[k] / v.params.x;
        float shown = saturate(2.0 - 2.0 * footprint / size);
        float value = 0.5;
#ifdef FOG_NOISE_SLOT
        if (shown > 0.0) {
            float3 at = position / size + v.within[k].xyz;
            float3 whole = floor(at);
            uint3 cell = (uint3(v.cells[k].xyz + int3(whole)) + FOG_NOISE_LAYER * k) & (FOG_NOISE_PERIOD - 1u);
            float3 lattice = float3(cell) + (at - whole);
            value = fog_noise_texture.SampleLevel(linear_sampler, (1.5 + FOG_NOISE_STEP * lattice) / FOG_NOISE_SIDE, 0.0);
        }
#endif
        n += FOG_WISP_SHARES[k] * lerp(0.5, value, shown);
    }
    return 2.0 * saturate(0.5 + (n - 0.5) * FOG_WISP_CONTRAST);
}

#ifdef FOG_FIELDS
[[vk::binding(FOG_FIELD_SLOT, 0)]] ByteAddressBuffer fog_field_bytes : register(MIRAI_REGISTER(t, FOG_FIELD_SLOT), space0);
#define MEDIA_FIELD_BYTES fog_field_bytes
#include "media_field.slang"
#undef MEDIA_FIELD_BYTES

// field_gpu. The index is local to the box, with the phase of the first
// cell carrying its place in the world.
Field_Grid fog_field(Fog_Volume v) {
    Field_Grid g = (Field_Grid)0;
    g.cells = uint3(v.cells[0].xyz);
    g.layers = uint(v.cells[0].w);
    g.phase = uint3(v.cells[1].xyz);
    g.parity = uint(v.cells[1].w);
    g.offset = uint(v.cells[2].x);
    g.corner = v.within[0].xyz;
    g.cell_size = v.within[0].w;
    return g;
}
#endif

// The media of the volumes at a point, without what dry boxes take out
// (fog_dry_at), for a cell footprint metres across: rgb what they
// scatter in a metre, a what they stop, with the wisps of the variable ones
// when wisps. mean: the same by the mean density of each. shafts: what the
// sun alone or the glass of a surface lights (fog.Medium), local_shafts those
// of it the local lights light too; glow what they give off; g their phase.
// field_loss: rgb the scattering lost to self-shadowing, a the extinction
// of the fields alone, for their coverage in the temporal resolve.
float4 fog_medium(float3 position, float footprint, float3 a, float3 span, uint volumes, bool wisps,
                  out float4 mean, out float3 shafts, out float3 local_shafts, out float3 glow, out float g,
                  out float4 field_loss) {
    float4 sum = float4(0.0);
    float4 given = float4(0.0);
    float3 field_glow = float3(0.0);
    field_loss = float4(0.0);
    float turned = 0.0;
    float sun_turned = 0.0;
    float taken = DRY_NONE;
    bool tested = false;
    mean = float4(0.0);
    shafts = local_shafts = float3(0.0);
    for (uint mask = volumes & ~fog.dry; mask != 0u; mask &= mask - 1u) {
        uint i = firstbitlow(mask);
        Fog_Volume v = fog_volumes[i];
#ifdef FOG_FIELDS
        if ((fog.fields & (1u << i)) != 0u) {
            Field_Grid grid = fog_field(v);
            if (any(position < grid.corner) || any(position > grid.corner + float3(grid.cells) * grid.cell_size)) continue;
            uint copy = field_grid_copy(grid);
            float2 cell = max(field_grid_sample_row(grid, copy, position, 0u).xy, 0.0);
            float4 field = v.medium * cell.x;
            mean += field;
            sum += field;
            field_loss.a += field.a;
            turned += v.params.y * luminance(field.rgb);
            field_glow += v.glow.rgb * cell.y;
#ifdef FOG_FIELD_SUN
            if (fog_sun_lights() && any(field.rgb > 0.0)) {
                float through = field_sun_through(grid, copy, position, frame.sun_direction.xyz, v.medium.a);
                field_loss.rgb += field.rgb * (1.0 - through);
            }
#endif
            continue;
        }
#endif
        float w;
        if (fog_carve(v, FOG_CARVE_GLASS)) {
            // The surface and dry rooms can cross a slice. A point test
            // would switch its entire shaft on or off as the view moves.
            w = wet_length(wet_path(i, a, span, 1.0, volumes), 1.0, a, span);
        } else {
            // Glass carves the segment above. Only other carved media need
            // the dry priority at the centre, shared by all of them.
            if (fog_carve(v, FOG_CARVE_CARVED)) {
                if (!tested) taken = fog_dry_at(position, volumes);
                tested = true;
                if (dry_takes(taken, v.carve.x)) continue;
            }
            Fog_Outlines outlines;
            w = volume_weight(v.volume, position, outlines) * fog_start_share(v, position, footprint);
        }
        if (!(w > 0.0)) continue;
        float4 medium = v.medium * exp(-v.params.z * max(position.y - v.params.w, 0.0));
        float4 varied = wisps ? medium * fog_wisps_read(v, position, footprint) : medium;
        float t = v.params.y * luminance(medium.rgb);
        bool sun_only = fog_carve(v, FOG_CARVE_SUN_ONLY);
        if (sun_only || fog_carve(v, FOG_CARVE_GLASS)) {
            // The column integrator applies glass extinction to every source
            // on the path, including lights of overlapping authored media.
            if (!fog_carve(v, FOG_CARVE_GLASS)) {
                sum.a += varied.a * w;
                mean.a += medium.a * w;
            }
            float3 direct = medium.rgb * w;
            shafts += direct;
            if (!sun_only) local_shafts += direct;
            // Its phase must carry the same weight as the light that reaches
            // the eye. Otherwise g can exceed one, making the phase negative.
            sun_turned += t * w;
            continue;
        }
        sum = volume_mix(sum, varied, w, v.volume);
        mean = volume_mix(mean, medium, w, v.volume);
        given = volume_mix(given, float4(v.glow.rgb * medium.a, 0.0), w, v.volume);
        turned = v.volume.kind.y != 0u ? turned + t * w : lerp(turned, t, w);
    }
    g = (turned + sun_turned) / max(luminance(mean.rgb + shafts), 1e-8);
    glow = given.rgb + field_glow;
    // A field can glow in a cell without density. Carry its emission in
    // the weight used by fog_amount, never in what scatters or stops light.
    return float4(sum.rgb + shafts + field_glow, sum.a);
}

#ifdef FOG_DEPTH
// The middle of a cell for its medium, kept on the visible side of a wall.
float3 fog_cell_center(uint3 id, out float2 uv, out float depth) {
    uv = (float2(id.xy) + 0.5) / float2(fog.grid.xy);
    depth = fog_slice_depth(float(id.z) + 0.5);
    int2 p = clamp(int2(uv * frame.resolution), int2(0), int2(frame.resolution) - 1);
    float raw = linear_depth.Load(int3(p, 0)).r;
    if (!depth_empty(raw)) {
        float near = fog_slice_depth(float(id.z));
        float wall = depth_distance(raw);
        if (wall > near && wall < fog_slice_depth(float(id.z + 1u))) depth = lerp(near, wall, 0.5);
    }
    return position_from_depth(uv, depth);
}

// A lighting sample inside a cell at an offset of it, kept against the depth
// of the scene, so that no light leaks from behind what is drawn and no
// sample lies inside a wall.
// depth: of the sample along the view, metres.
float3 fog_cell_sample(uint3 id, float3 offset, out float2 uv, out float depth) {
    uv = (float2(id.xy) + offset.xy) / float2(fog.grid.xy);
    float sample_slice = float(id.z) + offset.z;
    depth = fog_slice_depth(sample_slice);
    int2 p = clamp(int2(uv * frame.resolution), int2(0), int2(frame.resolution) - 1);
    float raw = linear_depth.Load(int3(p, 0)).r;
    if (!depth_empty(raw)) {
        float wall = depth_distance(raw);
        float far_guard = fog_slice_depth(float(id.z) + 2.5);
        if (wall < far_guard) {
            float target_slice = media_depth_slice(fog_grid(), wall) - 0.5;
            float delta = target_slice - sample_slice;
            if (delta < 0.0 && -delta < 1.0) {
                depth = fog_slice_depth(max(sample_slice + delta, 0.0));
            }
            float near = fog_slice_depth(float(id.z));
            if (wall > near && wall < fog_slice_depth(float(id.z + 1u))) {
                depth = min(depth, lerp(near, wall, offset.z));
            }
        }
    }
    return position_from_depth(uv, depth);
}
float3 fog_cell_sample(uint3 id, float3 offset, out float2 uv) {
    float depth;
    return fog_cell_sample(id, offset, uv, depth);
}

// Whether the eye may see the sample of a cell at an offset of it: it lies in
// front of what is drawn there.
bool fog_sample_seen(uint3 id, float3 offset) {
    float2 uv;
    float depth;
    fog_cell_sample(id, offset, uv, depth);
    int2 p = clamp(int2(uv * frame.resolution), int2(0), int2(frame.resolution) - 1);
    float raw = linear_depth.Load(int3(p, 0)).r;
    return depth_empty(raw) || depth <= depth_distance(raw);
}
#endif

// How wide a cell is across the view and about how far its corners lie from
// its middle, metres, for the media of its lights (media_set_froxel_filter),
// and how deep it is along the view.
void fog_cell_size(uint3 id, float2 uv, float depth, float3 center, out float width, out float radius, out float footprint) {
    // Advance one log slice from the actual centre, including wall clipping.
    float advance = (depth + fog.scale) * (fog_slice_depth(1.0) / fog.scale);
    float2 next_uv = uv + 1.0 / float2(fog.grid.xy);
    width = length(position_from_depth(next_uv, depth) - center);
    radius = length(position_from_depth(next_uv, depth + advance) - center);
    footprint = max(fog_slice_depth(float(id.z + 1u)) - fog_slice_depth(float(id.z)), width);
}

// The places of a cell a sample takes on a miss of its history, and that
// over frames: four antithetic pairs cover eight stratified places with zero
// first-order bias around the 2-point Gauss-Legendre nodes (0.5 +- 0.289 in
// depth). Across, they stay within the column whose neighbours the
// integration blends.
#define FOG_SUN_POINTS 4u
static const float3 FOG_JITTER_PAIRS[4][2] = {
    { float3(0.5 - 0.080, 0.5 - 0.033, 0.38),
      float3(0.5 + 0.080, 0.5 + 0.033, 0.62) },
    { float3(0.5 - 0.033, 0.5 + 0.080, 0.43),
      float3(0.5 + 0.033, 0.5 - 0.080, 0.57) },
    { float3(0.5 - 0.080, 0.5 + 0.033, 0.40),
      float3(0.5 + 0.080, 0.5 - 0.033, 0.60) },
    { float3(0.5 + 0.033, 0.5 + 0.080, 0.41),
      float3(0.5 - 0.033, 0.5 - 0.080, 0.59) },
};

// Place k of `count` of a cell this frame: one goes through the eight places
// over eight frames, four take both pairs of this frame and the next.
float3 fog_sun_offset(uint k, uint count) {
    if (count == 1u) {
        uint s = frame.frame_index & 7u;
        return FOG_JITTER_PAIRS[s >> 1u][s & 1u];
    }
    uint base = frame.frame_index & 3u;
    uint pair = k < 2u ? base : (base ^ 1u);
    return FOG_JITTER_PAIRS[pair][k & 1u];
}

// The place of a cell the local lights take: about its middle, four places
// close to it over frames, so that a cell near a lamp holds still.
static const float3 FOG_STEADY_JITTER[4] = {
    float3(0.5 - 0.008, 0.5 - 0.004, 0.494),
    float3(0.5 + 0.008, 0.5 + 0.004, 0.506),
    float3(0.5 - 0.004, 0.5 + 0.008, 0.497),
    float3(0.5 + 0.004, 0.5 - 0.008, 0.503),
};
float3 fog_steady_offset() { return FOG_STEADY_JITTER[frame.frame_index & 3u]; }

// The block of a cell, from its first cell to past its last, as a box: the
// extrema of the view frustum lie at its corners, and depth constraints can
// pull a sample one slice nearer.
void fog_group_bounds(uint3 id, out float3 center, out float3 extent) {
    uint3 first = id / FOG_BLOCK * FOG_BLOCK;
    float2 half_uv = 0.5 * float2(FOG_BLOCK, FOG_BLOCK) / float2(fog.grid.xy);
    float2 uv = float2(first.xy) / float2(fog.grid.xy) + half_uv;
    float a = fog_slice_depth(max(float(first.z) - 1.0, 0.0));
    float b = fog_slice_depth(float(min(first.z + FOG_BLOCK, fog.grid.z)));
    float3 near = position_from_depth(uv, a), far = position_from_depth(uv, b);
    center = (near + far) * 0.5;
    extent = abs(far - near) * 0.5
        + (abs(frame.eye_du.xyz) + b * abs(frame.ray_du.xyz)) * half_uv.x
        + (abs(frame.eye_dv.xyz) + b * abs(frame.ray_dv.xyz)) * half_uv.y
        + 1e-4 * (1.0 + abs(center) + b);
}

// The volumes whose box the block box meets, against the local axes of each
// volume: a sphere and an outline fit inside their boxes, and blending only
// reaches inward. Each lane of a wave tests some, so the wave runs it whole.
uint fog_group_volumes(float3 center, float3 extent) {
    uint bits = 0u;
    uint stride = WaveActiveCountBits(true);
    uint count = fog.grid.w;
#ifdef FOG_FIELDS
    count += countbits(fog.fields);
#endif
    for (uint i = WavePrefixCountBits(true); i < count; i += stride) {
        Gpu_Volume v = fog_volumes[i].volume;
        bool reaches = true;
        if (v.kind.x != 0u) {
            float3 half_size = v.kind.x == 2u ? v.shape.xxx : v.shape.xyz;
            float3 distance;
            [unroll]
            for (uint k = 0u; k < 3u; k++) {
                float4 row = v.to_local[k];
                float at = dot(row.xyz, center) + row.w;
                distance[k] = (v.kind.x == 3u ? at : abs(at)) - dot(abs(row.xyz), extent);
            }
            reaches = v.kind.x == 3u ? distance.y <= 0.0 : all(distance <= half_size);
        }
        if (reaches) bits |= 1u << i;
    }
    return WaveActiveBitOr(bits);
}

// The light trees can approximate a group before reaching its leaves, so
// bound the roots by their own reach.
bool fog_root_reaches(uint root, float3 center, float radius) {
    Light_Node node = light_nodes[root];
    float3 delta = node.center_radius.xyz - center;
    float reach = node.power_reach.w + radius;
    return node.scattering > 0.0 && dot(delta, delta) < reach * reach;
}

#ifdef FOG_REACH
// Whether the cell lies behind everything its column and those around it see,
// with a slice to spare for the slices the grid is read between.
bool fog_hidden(uint3 id) {
    return fog_cell_depth(float(id.z) - 1.0) > column_reach.Load(int3(id.xy, 0)).r;
}
#endif

#ifdef FOG_HISTORY
// The light the frame before left where the middle of the cell was then;
// false when the view keeps none or when it was outside the grid then.
bool fog_before(uint3 id, out float4 before) {
    before = float4(0.0);
    if (fog.kept == 0u) return false;
    float3 middle = position_from_depth((float2(id.xy) + 0.5) / float2(fog.grid.xy), fog_cell_depth(float(id.z) + 0.5));
    float4 clip = view_clip_previous(middle);
    if (!(clip.w > 1e-6)) return false;
    float depth = dot(frame.prev_depth_plane.xyz, middle) + frame.prev_depth_plane.w;
    // A cell of the grid and one past it hold different things: neither takes what the other had.
    bool past = id.z >= fog.grid.z;
    float s = media_seen_slice(fog_grid(), depth, false);
    if (past != (s >= float(fog.grid.z))) return false;
    s = past ? max(s, float(fog.grid.z) + 0.5) : min(s, float(fog.grid.z) - 0.5);
    float3 at = float3(clip.x / clip.w * 0.5 + 0.5, 0.5 - clip.y / clip.w * 0.5, s / float(fog.grid.z + fog.far));
    if (any(at < 0.0) || any(at > 1.0)) return false;
    // Use only history on the visible side of the old wall. The last
    // partial cell was lit at a depth clipped to that wall. Re-evaluate it
    // too when uncovered. Gather order is lower left, lower right, TR, TL.
    float2 size = float2(fog.grid.xy);
    float2 centre = floor(at.xy * size - 0.5) + 1.0;
    float4 reach = depth_before.GatherRed(point_sampler, centre / size);
    bool4 clear = reach >= fog_cell_depth(s + 0.5);
    if (!all(clear)) {
        bool left = at.x * size.x < centre.x, top = at.y * size.y < centre.y;
        if (!(top ? (left ? clear.w : clear.z) : (left ? clear.x : clear.y))) return false;
        float2 closest = (floor(at.xy * size) + 0.5) / size;
        if (top ? all(clear.wz) : all(clear.xy)) at.y = closest.y;
        else if (left ? all(clear.wx) : all(clear.zy)) at.x = closest.x;
        else at.xy = closest;
    }
    before = light_before.SampleLevel(linear_sampler, at, 0.0);
    return true;
}
#endif

#endif
