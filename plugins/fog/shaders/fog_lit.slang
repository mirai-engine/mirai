// The light of the cells of the grid (fog.fog_record), after their medium and
// the blocks the eye sees (fog_medium.comp, fog_blocks.comp), neither tracing
// a ray. fog_lit_cut.comp, with FOG_LIT_CUT, runs first, in the blocks a light
// with shadows reaches: the cut of their tree at a cell as if nothing stood in
// their way, times what of them fog_rays.comp found reaches the cells around
// it. fog_lit.comp then lights every block the eye sees, adding that; the
// others fog_blocks.comp gave none. A cell takes, for each metre of what its medium
// scatters, the light of the sun at one of eight places of it over eight
// frames, by the maps of the view (where the view drew none, by the rays of
// fog_rays.comp); the light around between the corners of each 2 x 2 x 1 of
// them (fog_around.comp);
// the local lights without shadows from the lists of the grid of the lights
// and those an extension writes from their own grid. It keeps FOG_HISTORY_WEIGHT of
// what the frame before found where it was, and nothing in a block where what
// lights it changed, which takes four places of the sun as a miss does. Wisps
// take its light as they drift, with no trail: their medium is of this frame
// (fog_integrate).
#define SUN_SHADOW_SLOT SLOT_PASS5
#define MIRAI_NO_SHADOW_RAYS
#define MIRAI_FROXEL_PATTERN
#include "media.slang"
#include <extension_hooks.slang>
#include "light_lists.slang"
#define FOG_VOLUMES_SLOT SLOT_PASS2
#define FOG_DEPTH
#define FOG_HISTORY
#ifdef FOG_LIT_CUT
#define FOG_FIELD_SLOT SLOT_PASS7
#else
#define FOG_FIELD_SLOT SLOT_PASS4
#define FOG_FIELD_SUN
#endif
[[vk::binding(SLOT_PASS1, 0)]] Texture3D<float4> light_before : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS6, 0)]] Texture2D<float4> linear_depth : register(MIRAI_REGISTER(t, SLOT_PASS6), space0);
[[vk::binding(SLOT_PASS9, 0)]] Texture2D<float> depth_before : register(MIRAI_REGISTER(t, SLOT_PASS9), space0);
#include "fog_cells.slang"
#define MIRAI_GROUP_X 4
#define MIRAI_GROUP_Y 4
#define MIRAI_GROUP_Z 4

// rgb the light towards the eye for each unit of fog_amount of the medium
// there, times a: 1 where there is a medium the eye sees, 0 elsewhere.
// fog_lit_cut leaves in rgb, for fog_lit, the light of the lights with
// shadows in the cells of a block one reaches.
[[vk::binding(SLOT_PASS0, 0)]] [[vk::image_format("rgba16f")]] RWTexture3D<float4> light_now : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS3, 0)]] Texture3D<uint> blocks : register(MIRAI_REGISTER(t, SLOT_PASS3), space0);
// fog_rays.comp, at a cell for each 2 x 2 x 1 of these.
#ifdef FOG_LIT_CUT
[[vk::binding(SLOT_PASS4, 0)]] Texture3D<float4> rays : register(MIRAI_REGISTER(t, SLOT_PASS4), space0);
#else
[[vk::binding(SLOT_PASS7, 0)]] Texture3D<float2> sun_rays : register(MIRAI_REGISTER(t, SLOT_PASS7), space0);
#endif
// fog_around.comp, at the corners of each 2 x 2 x 1 of these.
[[vk::binding(SLOT_PASS8, 0)]] Texture3D<float4> around : register(MIRAI_REGISTER(t, SLOT_PASS8), space0);

// Where a cell of these falls on those of fog_rays.
float3 fog_rays_place(uint3 id) { return (float3(id) + 0.5) / float3(float2((fog.grid.xy + 1u) / 2u) * 2.0, float(fog.grid.z)); }

#ifdef FOG_LIT_CUT
// The light of the lights with shadows of a cell, `lamps` with nothing in
// their way, by what fog_rays found around it: of its luminance, the share
// their rays let through, of the colour of the lights they reach.
float3 fog_rays_lamps(uint3 id, float3 lamps) {
    float4 r = rays.SampleLevel(linear_sampler, fog_rays_place(id), 0.0);
    return r.a > 1e-12 ? luminance(lamps) * r.rgb / r.a : lamps;
}

#else
// What of the sun fog_rays found reaches a cell; 1 where it took none.
float fog_rays_sun(uint3 id) {
    float2 r = sun_rays.SampleLevel(linear_sampler, fog_rays_place(id), 0.0);
    return r.y > 1e-6 ? saturate(r.x / r.y) : 1.0;
}

// Whether what lights a cell of fog_rays that a cell reads between
// changed this frame: what casts the shadows of the lights or of the sun it
// traces.
bool fog_rays_changed(uint3 id) {
    // A neighbour can contribute even outside this block. With no traced sun
    // and no scattering at the shadowed root, fog_rays writes zero everywhere.
    if (!fog_sun_traced()) {
        if (frame.light_nodes == 0u) return false;
        if (!(light_nodes[0].scattering > 0.0)) return false;
    }
    int3 last = int3(int2((fog.grid.xy + 1u) / 2u), int(fog.grid.z)) - 1;
    int3 low = int3((int2(id.xy) - 1) >> 1, int(id.z));
    [unroll]
    for (uint k = 0u; k < 8u; k++) {
        int3 at = clamp(low + int3(int(k & 1u), int((k >> 1u) & 1u), int(k >> 2u)), int3(0), last);
        float flag = sun_rays.Load(int4(at, 0)).y;
        if (flag > 1.5 || (flag > 0.0 && flag < 0.99)) return true;
    }
    return false;
}

#endif

// A cell of a block the eye sees: where it is, how wide, and its medium
// without wisps (fog_medium).
struct Fog_Lit_Cell {
    float3 center;
    float2 uv;
    float3 eye_ray;
    float width;
    float4 mean;
    float3 shafts, local_shafts, glow;
    float4 field_loss;
    float g;
    float2 dims;  // what the light of the sun and the light around are times there
    float amount; // fog_amount of what it scatters: 0 without a medium
};

Fog_Lit_Cell fog_lit_cell_of(uint3 id) {
    Fog_Lit_Cell c;
    uint3 block = fog_block_of(id);
    uint2 volumes = uint2(blocks.Load(int4(int3(fog_mask_at(0u, block)), 0)), blocks.Load(int4(int3(fog_mask_at(1u, block)), 0)));
    float depth, visible_far;
    c.center = fog_cell_center(id, c.uv, depth, visible_far);
    c.eye_ray = view_direction(c.uv);
    float radius, footprint;
    fog_cell_size(id, c.uv, depth, c.center, c.width, radius, footprint);
    media_across = c.width;
    media_set_froxel_filter(radius, c.width);
    float near = fog_slice_depth(float(id.z)), far = fog_slice_depth(float(id.z + 1u));
    media_segment_start = position_from_depth(c.uv, near);
    media_segment = view_ray(c.uv) * max(visible_far - near, 0.0);
    // Average the fine caustic filaments over at least half a metre of water.
    media_pattern_cell = float4(media_segment, max(c.width, 0.5));
    float4 medium = fog_medium(c.center, footprint, position_from_depth(c.uv, near),
               view_ray(c.uv) * (far - near), volumes, false, c.mean, c.shafts, c.local_shafts, c.glow, c.g, c.field_loss, c.dims);
    c.amount = fog_amount(medium);
    return c;
}

// Where in a cell its local lights are taken, the same each frame, as a
// point of its medium.
Shading fog_lit_lamps_at(uint3 id, Fog_Lit_Cell c) {
    float2 at_uv;
    float3 at = fog_cell_sample(id, fog_steady_offset(), at_uv);
    return shading_medium(at, -view_direction(at_uv), c.g, c.width);
}

#ifdef FOG_LIT_CUT
// The light of the lights with shadows of a cell for each unit of fog_amount
// of its medium.
float3 fog_cut_cell(uint3 id) {
    Fog_Lit_Cell c = fog_lit_cell_of(id);
    float3 local = c.mean.rgb + c.local_shafts;
    if (!(c.amount > 0.0) || !any(local > 0.0)) return float3(0.0);
    float3 lamps = direct_lighting(fog_lit_lamps_at(id, c), 0.0, MEDIA_LIGHT_BUDGET, LIGHTS_LOCAL | LIGHTS_SCATTERED | LIGHTS_SHADOWED);
    return finite_or_zero(fog_rays_lamps(id, lamps) * local / c.amount);
}
#else
// The light of the sun a point of a medium scatters towards the eye: through
// the bodies of media, by the maps of the view, or `traced` where the view
// drew none, with the phase of the way it goes there.
float3 fog_sun_at(float3 at, float3 eye_ray, float g, float traced) {
    Sun_Through media = media_sun_media(at);
    float seen = sun_shadow_seen(at, float3(0.0));
    if (seen < 0.0) seen = traced;
    return sun_light(at) * frame.sun_shares.y * media.beam * seen * media_phase(dot(eye_ray, media.toward), g);
}

// What a cell takes of the light around between the corners around it
// (fog_around.comp).
float3 fog_around_read(uint3 id) {
    float3 corners = float3(fog_around_cells() + 1u);
    return around.SampleLevel(linear_sampler, ((float3(id) + 0.5) / float3(2.0, 2.0, 1.0) + 0.5) / corners, 0.0).rgb;
}

// The light of a cell of a block the eye sees, for each unit of fog_amount
// of its medium, times 1; none without a medium. cut: fog_lit_cut left the
// light of the lights with shadows there.
float4 fog_lit_cell(uint3 id, uint word, bool cut) {
    Fog_Lit_Cell c = fog_lit_cell_of(id);
    if (!(c.amount > 0.0)) return float4(0.0);
    float3 scattered = max(c.mean.rgb + c.shafts - c.field_loss.rgb, 0.0);
    float4 before = float4(0.0);
    bool held = (word & FOG_BLOCK_CHANGED) == 0u && fog_before(id, before)
        && before.a >= 0.99 && !fog_rays_changed(id);
    float3 light = render_units(c.glow);
    if (fog_sun_lights() && c.dims.x > 0.0 && any(scattered > 0.0)) {
        float traced = 1.0;
        if (fog_sun_traced()) traced = fog_rays_sun(id);
        // The mip already integrates the cell. Jitter would move the focus every frame.
        bool stable = frame.media.counts.y != 0u && (frame.media.counts.w & MEDIA_SHAFTS_EVEN) == 0u;
        uint count = held || stable ? 1u : FOG_SUN_POINTS;
        float3 sun = float3(0.0);
        [loop]
        for (uint k = 0u; k < count; k++) {
            float2 at_uv = c.uv;
            float3 at = c.center;
            if (!stable) at = fog_cell_sample(id, fog_sun_offset(k, count), at_uv);
            sun += fog_sun_at(at, view_direction(at_uv), c.g, traced);
        }
        light += sun / float(count) * scattered * c.dims.x;
    }
    if (any(c.mean.rgb > 0.0)) light += c.mean.rgb * fog_around_read(id) * c.dims.y;
    float3 local = c.mean.rgb + c.local_shafts;
    if ((word & FOG_BLOCK_LOCAL) != 0u && any(local > 0.0)) {
        Shading s = fog_lit_lamps_at(id, c);
        light += grid_lights_lighting(s, 0.0, grid_lights(s.position), LIGHT_SHARE_SCATTERED) * local;
    }
    float4 now = float4(light / c.amount, 1.0);
    if (cut) now.rgb += light_now[id].rgb;
    // Animated sunlight moves independently of the scene. Keep its normalized
    // light in fog_tent but deny it to the next frame, even as the pattern leaves.
    if (media_pattern_sampled) now *= 0.5;
    else if (held) now = lerp(now, before, FOG_HISTORY_WEIGHT);
#ifdef FOG_FIELDS
    // Keep the same normalized source in fog_tent, but deny this history
    // next frame even if the field moves away or leaves the view.
    if ((word & FOG_BLOCK_FIELD) != 0u) now *= 0.5;
#endif
    return float4(finite_or_zero(now.rgb), saturate(now.a));
}
#endif

// A group for each block of its list (fog_cells.slang FOG_LIST_*): every
// block of FOG_LIST_LIT is lit and fog_blocks.comp left no light in the others.
[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint3 thread : SV_GroupThreadID) {
#ifdef FOG_LIT_CUT
    uint list = FOG_LIST_CUT;
#else
    uint list = FOG_LIST_LIT;
#endif
    uint3 n = fog_grid_blocks();
    uint place = group.x + FOG_LIST_ROW * group.y;
    if (place >= n.x * n.y * n.z) return;
    uint listed = blocks.Load(int4(int3(fog_list_at(list, place)), 0));
    if (listed == FOG_LIST_NONE) return;
    uint3 block = fog_block_at(listed);
    uint3 id = block * FOG_BLOCK + thread;
    uint word = blocks.Load(int4(int3(block), 0));
    bool cut = (word & FOG_BLOCK_SHADOWED) != 0u && frame.light_nodes != 0u;
    if (any(id.xy >= fog.grid.xy) || id.z >= fog.grid.z) return;
#ifdef FOG_LIT_CUT
    light_now[id] = float4(fog_cut_cell(id), 0.0);
#else
    light_now[id] = fog_lit_cell(id, word, cut);
#endif
}
