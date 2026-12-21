// The shadows the cells of the grid take through rays (fog.fog_record), at
// a cell of these for each 2 x 2 across and 1 along the view of the grid, of
// the blocks the eye sees that a light with shadows reaches, or that the sun
// lights in a view that drew no level of its maps: at one of its cells in
// each frame, the four over four frames, kept over frames by FOG_HISTORY_WEIGHT where it was,
// what the lights with shadows give it through their rays and what they would give it
// with nothing in their way, and what of the sun reaches it. fog_lit_cut
// weighs the light of those lights at each cell of the grid by the first
// over the second, read between these cells, so that each cell keeps the
// shape of their light and the shadows come from a ray for four cells:
// along the view, where a cell is deepest, each keeps its own.
// Where what casts their shadows or the lights changed, a cell keeps nothing
// and takes two places.
#define SUN_SHADOW_SLOT SLOT_PASS5
#include "media.slang"
#include <extension_hooks.slang>
#define FOG_VOLUMES_SLOT SLOT_PASS2
#define FOG_DEPTH
#define FOG_FIELD_SLOT SLOT_PASS8
[[vk::binding(SLOT_PASS6, 0)]] Texture2D<float4> linear_depth : register(MIRAI_REGISTER(t, SLOT_PASS6), space0);
#include "fog_cells.slang"
#define MIRAI_GROUP_X 4
#define MIRAI_GROUP_Y 4
#define MIRAI_GROUP_Z 4

// rgb what the lights with shadows give a point of the cell through their
// rays, of the colour of those they reach, a the luminance of the same with
// nothing in their way; sun_rays: x what of the sun reaches it, y
// 1 where these hold it. All 0 where none is taken, and all twice that where
// what lights them changed this frame (fog_lit keeps nothing there). What is
// read between these cells is over y.
[[vk::binding(SLOT_PASS0, 0)]] [[vk::image_format("rgba16f")]] RWTexture3D<float4> rays_now : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture3D<float4> rays_before : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS4, 0)]] [[vk::image_format("rg16f")]] RWTexture3D<float2> sun_rays_now : register(MIRAI_REGISTER(u, SLOT_PASS4), space0);
[[vk::binding(SLOT_PASS7, 0)]] Texture3D<float2> sun_rays_before : register(MIRAI_REGISTER(t, SLOT_PASS7), space0);
[[vk::binding(SLOT_PASS3, 0)]] Texture3D<uint> blocks : register(MIRAI_REGISTER(t, SLOT_PASS3), space0);

// The cells of these: one for each 2 x 2 x 1 of the grid.
uint3 fog_rays_size() { return uint3((fog.grid.xy + 1u) / 2u, fog.grid.z); }

// What the frame before left where the middle of a cell of these was then;
// false when the view keeps none or it was outside them.
bool fog_rays_before(uint3 c, out float4 before, out float sun) {
    before = float4(0.0);
    sun = 0.0;
    if (fog.kept == 0u) return false;
    float3 cells = float3(fog_rays_size()) * float3(2.0, 2.0, 1.0);
    float2 uv = (float2(c.xy) * 2.0 + 1.0) / float2(fog.grid.xy);
    float3 middle = position_from_depth(uv, fog_slice_depth(float(c.z) + 0.5));
    float4 clip = view_clip_previous(middle);
    if (!(clip.w > 1e-6)) return false;
    float depth = dot(frame.prev_depth_plane.xyz, middle) + frame.prev_depth_plane.w;
    float s = media_depth_slice(fog_grid(), depth);
    float2 at_uv = float2(clip.x / clip.w * 0.5 + 0.5, 0.5 - clip.y / clip.w * 0.5);
    float3 at = float3(at_uv * float2(fog.grid.xy) / cells.xy, s / cells.z);
    if (any(at < 0.0) || any(at > 1.0)) return false;
    float2 held = sun_rays_before.SampleLevel(linear_sampler, at, 0.0);
    if (!(held.y >= 0.99)) return false;
    before = rays_before.SampleLevel(linear_sampler, at, 0.0) / held.y;
    sun = held.x / held.y;
    return true;
}

// What the lights with shadows give a point through their rays (rgb) and
// the luminance of it with nothing in their way (a), towards the eye by the
// phase g of its medium as fog_lit_cut takes them.
float4 fog_rays_at(float3 at, float3 eye_ray, float g, float width, inout bool changed) {
    Shading s = shading_medium(at, -eye_ray, g, width);
    return medium_lamps(s, MEDIA_LIGHT_BUDGET, LIGHTS_SCATTERED | LIGHTS_CHANGES, changed);
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 c : SV_DispatchThreadID) {
    if (any(c >= fog_rays_size())) return;
    uint word = blocks.Load(int4(int3(c / uint3(2u, 2u, 4u)), 0));
    bool lit = (word & (FOG_BLOCK_MEDIUM | FOG_BLOCK_SEEN)) == (FOG_BLOCK_MEDIUM | FOG_BLOCK_SEEN);
    bool shadowed = lit && (word & FOG_BLOCK_SHADOWED) != 0u && frame.light_nodes != 0u;
    bool sun = lit && fog_sun_traced();
    if (!shadowed && !sun) {
        rays_now[c] = float4(0.0);
        sun_rays_now[c] = float2(0.0);
        return;
    }
    float4 before;
    float sun_before;
    bool held = fog_rays_before(c, before, sun_before);
    bool changed = (word & FOG_BLOCK_FIELD) != 0u;
    float4 sum = float4(0.0);
    float sun_sum = 0.0;
    uint count = 1u;
    uint stratum = frame.frame_index & 3u;
    // The cells of the four whose sample the eye may see: one behind what is
    // drawn would take the shadow of what hides it to those around it.
    uint seen = 0u;
    [unroll]
    for (uint k = 0u; k < 4u; k++) {
        uint3 id = min(c * uint3(2u, 2u, 1u) + uint3(k & 1u, k >> 1u, 0u), fog.grid.xyz - 1u);
        if (fog_sample_seen(id, fog_steady_offset())) seen |= 1u << k;
    }
    if (seen == 0u) {
        rays_now[c] = float4(0.0);
        sun_rays_now[c] = float2(0.0);
        return;
    }
    [loop]
    for (uint k = 0u; k < count; k++) {
        // The cell of the four this frame, and on a miss the one across from
        // it: the next the eye may see from there.
        uint s = k == 0u ? stratum : 3u - stratum;
        while ((seen & (1u << s)) == 0u) s = (s + 1u) & 3u;
        uint3 id = min(c * uint3(2u, 2u, 1u) + uint3(s & 1u, s >> 1u, 0u), fog.grid.xyz - 1u);
        float2 uv;
        float3 at = fog_cell_sample(id, fog_steady_offset(), uv);
        float2 middle_uv;
        float depth;
        float3 middle = fog_cell_center(id, middle_uv, depth);
        float width, radius, footprint;
        fog_cell_size(id, middle_uv, depth, middle, width, radius, footprint);
        media_across = width;
        media_set_froxel_filter(radius, width);
        if (shadowed) {
            float g;
            uint volumes = word >> FOG_BLOCK_VOLUMES;
            float near = fog_slice_depth(float(id.z)), far = fog_slice_depth(float(id.z + 1u));
            float4 mean, field_loss;
            float3 shafts, local_shafts, glow;
            fog_medium(middle, footprint, position_from_depth(middle_uv, near),
                       view_ray(middle_uv) * (far - near), volumes, false, mean, shafts, local_shafts, glow, g, field_loss);
            sum += fog_rays_at(at, view_direction(uv), g, width, changed);
        }
        sun_sum += sun ? media_sun_through(at, changed) : 1.0;
        if (k == 0u && (changed || !held)) count = 2u;
    }
    float4 now = sum / float(count);
    float sun_now = sun_sum / float(count);
    if (held && !changed) {
        now = lerp(now, before, FOG_HISTORY_WEIGHT);
        sun_now = lerp(sun_now, sun_before, FOG_HISTORY_WEIGHT);
    }
    float flag = changed ? 2.0 : 1.0;
#ifdef FOG_FIELDS
    // The phase of a moving field belongs to this frame alone, including
    // when the next frame has no field here to invalidate the old sample.
    if ((word & FOG_BLOCK_FIELD) != 0u) flag = 0.5;
#endif
    rays_now[c] = float4(finite_or_zero(now.rgb), isfinite(now.a) ? now.a : 0.0) * flag;
    sun_rays_now[c] = float2(isfinite(sun_now) ? sun_now : 0.0, 1.0) * flag;
}
