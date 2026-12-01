// Global scene table. Unused declarations are stripped by the optimizer, so
// each pipeline only requires the slots it actually reads.
#ifndef MIRAI_SCENE_SLANG
#define MIRAI_SCENE_SLANG
#include "common.slang"
#include "mirai_material.slang"
#include "batch_instance.slang"
// The Surface program a stage evaluates: none in a stage of the engine (the
// include of the generation), its own in the stages of a program
// (`//! per surface program`), whose include comes first.
#include <surface_programs.slang>

[[vk::binding(SLOT_FRAME, 0)]] ConstantBuffer<Frame_Data> frame : register(MIRAI_REGISTER(b, SLOT_FRAME), space0);

// Whether an instance, by its flags (Instance.meta.w), is of the own body of the view (frame.own).
bool view_owns(uint flags) {
    uint slot = frame.own & 0xffu;
    return slot != 0u && (flags & INSTANCE_FLAG_OWNED) != 0u && ((flags >> INSTANCE_OWNER_SHIFT) & 3u) == slot - 1u;
}

// How much of an instance the view fades out: of its own body, 1 all of it; of another, 0.
float view_body_fade(uint flags) {
    return view_owns(flags) ? float(frame.own >> 16u) / 65535.0 : 0.0;
}

// Whether the view draws what is in these layers (16 bits), of an instance with these flags:
// it draws its layers, and of its own body, not those it leaves out (bits 16-31 of frame.layers).
bool view_draws_layers(uint layers, uint flags) {
    return (layers & frame.layers & 0xffffu) != 0u && !(view_owns(flags) && (layers & (frame.layers >> 16u)) != 0u);
}

// Whether the view draws an instance of those words (Instance.meta.x and w):
// what its layers hold, and the viewmodel of its own body, which is in none.
bool view_draws(uint word, uint flags) {
    if ((word & INSTANCE_VIEWMODEL) != 0u) return (frame.own & FRAME_OWN_VIEWMODEL) != 0u && ((flags >> INSTANCE_OWNER_SHIFT) & 3u) + 1u == (frame.own & 0xffu);
    return view_draws_layers(flags >> INSTANCE_LAYERS_SHIFT, flags);
}

// The threshold of a cell of a 4x4, 0 to 1, in an order that keeps the
// cells below any threshold far apart (Bayer): what fades out by `fade`
// leaves out the cells whose threshold is below it.
static const uint FADE_ORDER[16] = {0u, 8u, 2u, 10u, 12u, 4u, 14u, 6u, 3u, 11u, 1u, 9u, 15u, 7u, 13u, 5u};
float fade_threshold(uint2 cell) {
    return (float(FADE_ORDER[(cell.y & 3u) * 4u + (cell.x & 3u)]) + 0.5) / 16.0;
}
// Whether a pixel of what fades out by `fade` (0 to 1) is left out. The
// thresholds move each frame of the view by the bits of its turn reversed
// (van der Corput): from a cut, every 2, 4, 8 or 16 frames give each pixel
// thresholds spaced evenly over the whole range, so the frames the TAA
// blends, from the first ones after a cut to its still history, hold as much
// of the fade at every pixel and no pattern stays.
bool fade_pixel_left(uint2 pixel, float fade) {
    float turn = float(reversebits(frame.frame_index) >> 8u) * (1.0 / 16777216.0);
    return frac(fade_threshold(pixel) + turn) < fade;
}
[[vk::binding(SLOT_LINEAR_SAMPLER, 0)]] SamplerState linear_sampler : register(MIRAI_REGISTER(s, SLOT_LINEAR_SAMPLER), space0);
[[vk::binding(SLOT_POINT_SAMPLER, 0)]] SamplerState point_sampler : register(MIRAI_REGISTER(s, SLOT_POINT_SAMPLER), space0);
[[vk::binding(SLOT_MATERIAL_SAMPLER, 0)]] SamplerState material_sampler : register(MIRAI_REGISTER(s, SLOT_MATERIAL_SAMPLER), space0); // trilinear, anisotropic, repeating
[[vk::binding(MATERIAL_TEXTURE_SLOT, 1)]] Texture2D<float4> material_textures[] : register(MIRAI_REGISTER(t, MATERIAL_TEXTURE_SLOT), space1);
#ifdef INSTANCES_WRITABLE
[[vk::binding(SLOT_INSTANCES, 0)]] RWStructuredBuffer<Instance> instances : register(MIRAI_REGISTER(u, SLOT_INSTANCES), space0);
#else
[[vk::binding(SLOT_INSTANCES, 0)]] StructuredBuffer<Instance> instances : register(MIRAI_REGISTER(t, SLOT_INSTANCES), space0);
#endif
[[vk::binding(SLOT_MESHES, 0)]] StructuredBuffer<Mesh> meshes : register(MIRAI_REGISTER(t, SLOT_MESHES), space0);
// The words of the geometry (geometry.slang).
#ifdef VERTICES_WRITABLE
[[vk::binding(SLOT_VERTICES, 0)]] RWStructuredBuffer<uint> vertex_words : register(MIRAI_REGISTER(u, SLOT_VERTICES), space0);
#else
[[vk::binding(SLOT_VERTICES, 0)]] StructuredBuffer<uint> vertex_words : register(MIRAI_REGISTER(t, SLOT_VERTICES), space0);
#endif
// The words of the scene: the instances of the batches and their groups, what
// an instance alone shows, the material words of the slots of the meshes.
[[vk::binding(SLOT_VALUES, 0)]] ByteAddressBuffer values : register(MIRAI_REGISTER(t, SLOT_VALUES), space0);
uint value_word(uint at) { return values.Load(at * 4u); }
#include "geometry.slang"
// Of the words of a mesh in the pool (render.mesh_add_geometry): the material
// of a slot, the row of the table and its source slot << 24; and the run of a
// slot in a level, its first index among those of the level and how many.
uint mesh_material(Mesh mesh, uint slot) { return value_word(mesh.slot_word + slot); }
uint2 mesh_run(Mesh mesh, uint level, uint slot) {
    uint at = mesh.slot_word + mesh.slot_count + ((level - chains[mesh.chain_first].first_level) * mesh.slot_count + slot) * 2u;
    return uint2(value_word(at), value_word(at + 1u));
}
[[vk::binding(SLOT_MATERIALS, 0)]] StructuredBuffer<Material_Row> materials : register(MIRAI_REGISTER(t, SLOT_MATERIALS), space0);
[[vk::binding(SLOT_LIGHTS, 0)]] StructuredBuffer<Light> lights : register(MIRAI_REGISTER(t, SLOT_LIGHTS), space0);
// The views target of the view while it has nested views (FRAME_FLAG_NESTED):
// 1 + the nested view of each pixel, 0 for the view itself (pixel_view).
[[vk::binding(SLOT_VIEWS, 0)]] [[vk::image_format("r8ui")]] Texture2D<uint> pixel_views : register(MIRAI_REGISTER(t, SLOT_VIEWS), space0);
#include "brdf.slang"
#include "air.slang"

// ---------------------------------------------------------------- the view
// The ray of the pixel at uv, for any projection: where it is at linear depth
// 0, and what a unit of linear depth moves a point along it (not a unit vector).
float3 view_origin(float2 uv) { return frame.eye_origin.xyz + frame.eye_du.xyz * uv.x + frame.eye_dv.xyz * uv.y; }
float3 view_ray(float2 uv) { return frame.ray_origin.xyz + frame.ray_du.xyz * uv.x + frame.ray_dv.xyz * uv.y; }
// A point of the view itself from its linear depth (G-buffer R32F), and the
// direction the eye sees it in. For a pixel that may be of a nested view, pixel_at.
float3 position_from_depth(float2 uv, float linear_depth) { return view_origin(uv) + view_ray(uv) * linear_depth; }
float3 view_direction(float2 uv) { return normalize(view_ray(uv)); }
float view_depth(float3 world) { return dot(frame.depth_plane.xyz, world) + frame.depth_plane.w; }
// The unit vector from a point towards the eye, and how far the eye is from it.
float3 to_eye(float3 world) { return normalize(frame.eye.xyz - world * frame.eye.w); }
float eye_distance(float3 world) { return frame.eye.w > 0.5 ? length(frame.eye.xyz - world) : view_depth(world); }
// The clip position of a place for the camera of the view, jittered, without
// the jitter, and for the camera of the frame before: the matrices take it
// from the eye, so a place near the eye keeps what f32 holds of it however far
// from the origin the view is.
float4 view_clip(float3 world) { return mul(frame.view_proj, float4(world - frame.camera_position.xyz, 1.0)); }
float4 view_clip_unjittered(float3 world) { return mul(frame.view_proj_unjittered, float4(world - frame.camera_position.xyz, 1.0)); }
float4 view_clip_previous(float3 world) { return mul(frame.prev_view_proj, float4(world - frame.prev_eye.xyz, 1.0)); }
float2 project_uv(float3 world) {
    float4 clip = view_clip(world);
    float2 ndc = clip.xy / clip.w;
    return float2(ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5);
}

// A pixel of the G-buffer in the world: where it is, the direction the eye
// that drew it sees it in and how far from that eye. pixel_at
// (pixel.slang) finds it.
struct Pixel {
    float3 position;
    float3 view;     // unit, from the eye towards the pixel
    float distance;  // from the eye, along view
};

// The levels of the image of the sky left out of what a ray that gathers
// reads: it takes the sky from a few texels across, without the noise of its detail.
static const float SKY_GATHER_LEVELS = 5.0;

// Render units per nit (Scene.light_scale).
float light_scale() { return frame.sky_color.w; }

// A luminance in nits in render units: emission enters the light of the frame here.
float3 render_units(float3 nits) { return nits * light_scale(); }

// A direction of the world as one of the sky, which turns with its entity.
float3 sky_direction(float3 dir) {
    float3 u = -frame.sky_orientation.xyz;
    return dir + 2.0 * cross(u, cross(u, dir) + frame.sky_orientation.w * dir);
}

// An image of the sky (map as Frame.sky_map) at a level of its mip chain,
// times its luminance. The image has the whole turn across and the zenith at
// its top, twice as wide as tall; its rows do not wrap: the top one is not
// next to the bottom one, though the sampler repeats. A read keeps to the
// middle of the top and bottom rows of the coarser level it blends, which at
// the levels of an irradiance are a few rows in all.
float3 sky_image(float4 map, float3 color, float3 dir, float level) {
    float edge = 0.5 / exp2(max(map.z - 1.0 - ceil(level), 0.0));
    float2 uv = float2(atan2(dir.z, dir.x) / (2.0 * PI) + 0.5, clamp(acos(clamp(dir.y, -1.0, 1.0)) / PI, edge, 1.0 - edge));
    return color * material_textures[mirai_nonuniform(uint(map.x))].SampleLevel(material_sampler, uv, level).rgb;
}

// Without an image, a gradient: the horizon slightly brighter, the ground darker.
float3 sky_gradient(float3 color, float3 dir) {
    float up = clamp(dir.y * 0.5 + 0.5, 0.0, 1.0);
    return lerp(color * 0.35, color, smoothstep(0.2, 0.8, up));
}

// The light of the sun at a place: above the air of an atmosphere, what of
// it crosses the air to the altitude of the place.
float3 sun_light(float3 position) {
    if (frame.sky_map.y < 0.5) return frame.sun_color.rgb;
    float r = max(air_eye_radius(frame.air) + position.y - frame.camera_position.y, frame.air.planet.x + AIR_GROUND_MARGIN);
    return frame.sun_color.rgb * air_sun(frame.air, r, frame.sun_direction.y);
}

// What the sun sends from a surface towards its eye with nothing in its way, share of
// it (the light a pass takes of the sun); a surface without a normal takes it whole.
float3 sun_radiance(Shading s, float share = 1.0) {
    if (frame.sun_direction.w < 0.5 || !(share > 0.0)) return float3(0.0);
    float cosine = dot(s.normal, s.normal) > 0.5 ? dot(s.normal, frame.sun_direction.xyz) : 1.0;
    if (cosine <= 0.0) return float3(0.0);
    return sun_light(s.position) * (cosine * share) * shading_response(s, frame.sun_direction.xyz);
}

// The illuminance of the sun above the air, render units: sun_color is the
// light that reaches the ground with the sun overhead unless the sky on is
// the atmosphere (a change from one).
float3 sun_above_air() { return frame.sun_color.rgb * PI * (frame.sky_map.y > 0.5 ? float3(1.0) : frame.air.rows.yzw); }

// The light of the air in a direction of the world, seen from the eye of the
// frame (air_sky); without a sun, none.
float3 sky_atmosphere(float3 dir) {
    if (frame.sun_direction.w < 0.5) return float3(0.0);
    return air_sky(frame.air, dir, frame.sun_direction.xyz) * sun_above_air();
}

// Directions about a normal whose mean is what the hemisphere gives a white
// Lambert surface: concentric rings of equal share of the cosine, always the same ones.
#define SKY_IRRADIANCE_DIRECTIONS 8u

// What the light of the air gives a surface with that normal, as the
// luminance of the white Lambert surface it lights.
float3 sky_atmosphere_irradiance(float3 normal) {
    if (frame.sun_direction.w < 0.5) return float3(0.0);
    float3 across, up;
    make_basis(normal, across, up);
    float3 sum = float3(0.0);
    for (uint i = 0u; i < SKY_IRRADIANCE_DIRECTIONS; i++) {
        float radius = sqrt((float(i) + 0.5) / float(SKY_IRRADIANCE_DIRECTIONS));
        float angle = float(i) * 2.39996323;
        float2 disc = radius * float2(cos(angle), sin(angle));
        float3 dir = normalize(across * disc.x + up * disc.y + normal * sqrt(saturate(1.0 - dot(disc, disc))));
        sum += air_sky(frame.air, dir, frame.sun_direction.xyz);
    }
    return sum / float(SKY_IRRADIANCE_DIRECTIONS) * sun_above_air();
}

// One look of the sky: its atmosphere in the direction of the world (what it
// gives a surface of that normal, for an irradiance: below_last not
// negative), or in the direction of the sky its image at the level that
// spread picks (or below_last levels under its last one), or its gradient.
float3 sky_look(float4 map, float3 color, float3 world_dir, float3 dir, float spread, float below_last) {
    if (map.y > 0.5) return below_last >= 0.0 ? sky_atmosphere_irradiance(world_dir) : sky_atmosphere(world_dir);
    if (map.w < 0.5) return sky_gradient(color, dir);
    float level = below_last >= 0.0 ? max(map.z - below_last, 0.0) : saturate(spread) * max(map.z - SKY_GATHER_LEVELS, 0.0);
    return sky_image(map, color, dir, level);
}

// The sky now in a direction of the world, mixed with the one it changes
// from while a change is on its way.
float3 sky_mixed(float3 dir, float spread, float below_last) {
    float3 d = sky_direction(dir);
    float3 now = sky_look(frame.sky_map, frame.sky_color.rgb, dir, d, spread, below_last);
    if (frame.sky_from.w <= 0.0) return now;
    float3 was = sky_look(frame.sky_from_map, frame.sky_from.rgb, dir, d, spread, below_last);
    return lerp(now, was, frame.sky_from.w);
}

// The light of the sky from a direction. `spread` is how much of the sky the
// ray stands for: 0 a pixel that looks at it, 1 a ray that gathers light.
float3 sky_radiance(float3 dir, float spread = 1.0) {
    return sky_mixed(dir, spread, -1.0);
}

// What the sky gives a surface with that normal, as the luminance of the
// white Lambert surface it lights: the gradient at the normal, the image
// read from a level a few texels across, about what a hemisphere gathers, or
// the hemisphere of the air.
float3 sky_irradiance(float3 normal) {
    return sky_mixed(normal, 1.0, 2.0);
}

// What a white surface shows of the sun and the sky, whichever way it faces.
float3 light_around() { return frame.sun_color.rgb * (frame.sun_direction.w > 0.5 ? 0.5 : 0.0) + sky_irradiance(float3(0.0, 1.0, 0.0)); }

// No pixel of the sun is brighter than this many times its light: the disc is
// a few pixels wide, and what filters the image has to hold it.
static const float SUN_DISC_MAX = 400.0;

// The sky as the eye sees it: with the disc of the sun and the glow around
// it. Rays that gather light take sky_radiance: the sun reaches what they hit
// as the light it is.
float3 sky_seen(float3 dir) {
    float3 sky = sky_radiance(dir, 0.0);
    float radius = frame.sun_color.w;
    if (frame.sun_direction.w < 0.5 || radius <= 0.0) return sky;
    float angle = acos(clamp(dot(dir, frame.sun_direction.xyz), -1.0, 1.0));
    if (angle > 0.5) return sky;
    // The disc sends the light of the sun: what reaches a surface over the solid angle it comes from.
    float disc = min(1.0 / (PI * radius * radius), SUN_DISC_MAX) * smoothstep(radius, radius * 0.8, angle);
    float glow = 2.0 * exp(-angle / (3.0 * radius)) + 0.2 * exp(-angle / 0.07);
    return sky + sun_light(frame.camera_position.xyz) * (disc + glow);
}

// The background in a direction of the world: its image (Frame.background_map),
// turned as the sky, at the level spread picks, times its color; or its color.
float3 background_look(float3 dir, float spread) {
    float4 map = frame.background_map;
    if (map.w < 0.5) return frame.background.rgb;
    return sky_image(map, frame.background.rgb, sky_direction(dir), saturate(spread) * max(map.z - SKY_GATHER_LEVELS, 0.0));
}

// What the eye sees past the scene: the background when the frame shows one,
// else the sky with the sun.
float3 sky_shown(float3 dir) {
    return frame.background.w > 0.5 ? background_look(dir, 0.0) : sky_seen(dir);
}

// What a reflection of that roughness (spread) sees of the sky: the sky as
// what gathers light sees it (sky_radiance), never its detail; where the frame
// shows the background there, a mirror sees it as a camera would, and a
// rougher lobe less of it, none when fully rough.
float3 sky_reflected(float3 dir, float spread) {
    float3 light = sky_radiance(dir);
    return frame.background_map.y > 0.5 ? lerp(background_look(dir, spread), light, saturate(spread)) : light;
}

// ---------------------------------------------------------------- instances of batches
// Below frame.instance_count an instance index names an instance of the
// scene; from it on, an instance of a batch (render/batch.odin): its slot
// among those of the batches drawn, BATCH_GROUP slots a group. The group
// table, a word per group in the u32 pool from frame.batches.y, names the
// batch of each group, whose row follows the instances in the instance table.
// A row keeps in its transforms, which none of its instances has, where they
// are and how they are drawn. An instance is BATCH_WORDS words of the pool:
// its position, its rotation (quat_pack of std/math, 10 bits) and its scale
// along x, y and z, half floats; a batch with colors has a word more of
// each in the pool (render.batch_color).

bool instance_batched(uint index) { return index >= frame.instance_count; }
uint batch_of(uint index) { return value_word(frame.batches.y + (index - frame.instance_count) / BATCH_GROUP); }
Instance batch_row(uint batch) { return instances[frame.instance_count + batch]; }
uint batch_records(Instance row) { return asuint(row.world[0].x); }  // the first word of its instances in the pool
// Its instances: of one the GPU fills (render.batch_reserve), those its
// Instances stage wrote in the view, whose count is the word before them, up
// to its room.
uint batch_count(Instance row) {
    uint filled = asuint(row.world_inv[2].z);
    return filled != 0u ? min(value_word(filled - 1u), asuint(row.world[0].y)) : asuint(row.world[0].y);
}
uint batch_first(Instance row) { return asuint(row.world[0].z); }    // the slot of its first instance
float batch_fade(Instance row) { return row.world[1].y; }            // metres from the eye where it starts to fade out
float batch_cull(Instance row) { return row.world[1].z; }            // metres from the eye where it is gone; 0: never
float batch_sway(Instance row) { return row.world[1].w; }            // metres of the space of its mesh the hook sways a point in its wind at most
float4 batch_vertex(Instance row) { return row.world_inv[0]; }       // what the vertex hook of the generation reads of it
float3 batch_anchor(Instance row) { return row.world_inv[1].xyz; }   // what its instances in the pool and its box are relative to, relative to the origin
float batch_reach(Instance row) { return row.world_inv[1].w; }       // metres the vertex hook moves a point of its instances at most
uint batch_colors(Instance row) { return asuint(row.world_inv[2].x); } // 1 + the word of the color of its first instance in the pool; 0: none
float batch_widest(Instance row) { return row.world_inv[2].w; }      // metres of the world the box of its largest instance spans from corner to corner
float batch_swayed(Instance row) { return row.world_inv[2].y; }      // metres of the world its largest instance sways as its wind blows now (render.batch_swayed)
// Its world_inv[2].z: of one the GPU fills, the first word of its instances, past its count; 0 otherwise.
// Its prev_world: the basis its instances take (batch_basis_placement), zero without one.

// The transform of the instance of a batch whose words start at `words`,
// moved by the anchor of its batch, and its inverse.
void batch_placement(uint words, float3 anchor, out float4 world[3], out float4 inverse[3]) {
    float3 p = asfloat(uint3(value_word(words), value_word(words + 1u), value_word(words + 2u))) + anchor;
    batch_instance_placement(p, value_word(words + 3u), uint2(value_word(words + 4u), value_word(words + 5u)), world, inverse);
}

// The box in the world of a box of its own space under a transform.
void box_transformed(float4 world[3], float3 bounds_min, float3 bounds_max, out float3 low, out float3 high) {
    float3 center = transform_point(world, (bounds_min + bounds_max) * 0.5);
    float3 half_size = (bounds_max - bounds_min) * 0.5;
    float3 extent = float3(dot(abs(world[0].xyz), half_size), dot(abs(world[1].xyz), half_size), dot(abs(world[2].xyz), half_size));
    low = center - extent;
    high = center + extent;
}

// The box in the world of a mesh under a transform.
void transformed_bounds(float4 world[3], Mesh mesh, out float3 low, out float3 high) {
    box_transformed(world, mesh.bounds_min.xyz, mesh.bounds_max.xyz, low, high);
}

// The instance an index names, of the scene or of a batch: that of a batch
// is the row of its batch with its own transforms and box, at rest, and its
// own wetness when its batch has colors (its tint: instance_tint).
Instance scene_instance(uint index) {
    if (!instance_batched(index)) return instances[index];
    Instance inst = batch_row(batch_of(index));
    uint k = index - frame.instance_count - batch_first(inst);
    uint colors = batch_colors(inst);
    if (colors != 0u) inst.wet = float(value_word(colors - 1u + k) >> 24u) / 255.0;
    float4 basis[3] = inst.prev_world;
    batch_placement(batch_records(inst) + k * BATCH_WORDS, batch_anchor(inst), inst.world, inst.world_inv);
    batch_basis_placement(float3(inst.world[0].w, inst.world[1].w, inst.world[2].w), basis, inst.world, inst.world_inv);
    inst.prev_world = inst.world;
    float3 low, high;
    transformed_bounds(inst.world, meshes[instance_mesh(inst)], low, high);
    inst.bounds_min.xyz = low;
    inst.bounds_max.xyz = high;
    return inst;
}

// How much of what has that box fades out between `fade` and `cull` metres
// from the eye (cull 0: never): 1 where it is gone.
float box_faded(float3 low, float3 high, float fade, float cull) {
    if (cull <= 0.0) return 0.0;
    float3 eye = frame.camera_position.xyz;
    float start = min(fade, cull);
    return saturate((length(eye - clamp(eye, low, high)) - start) / max(cull - start, 1e-4));
}

// ---------------------------------------------------------------- materials

// A material evaluated at one point of a surface.
struct Material_Sample {
    float3 base_color;
    float alpha;
    float metallic;
    float roughness;
    float occlusion;
    float3 emission;
    bool emission_relative;  // the emission is the exposed value (EMISSION_RELATIVE), not nits
    float3 f0;
    float f90;
    Material_Layers layers;
};

// The row of the table a material word of a mesh names in an instance: the
// one the instance gives the slot of the word, else the material it shows in
// place of those of its mesh, else the row of the word. An instance of a
// batch gives what the row of its batch does.
uint material_of(Instance inst, uint vertex_material) {
    uint slot = vertex_material >> 24;
#ifndef MIRAI_NO_INSTANCES
    uint block = inst.material_values;
    if (slot > 0u && block != 0u && slot <= value_word(block - 1u) >> INSTANCE_SLOTS_SHIFT) {
        uint given = value_word(block - 1u + INSTANCE_VALUES_HEADER + slot - 1u);
        if (given != 0u) return given - 1u;
    }
#endif
    return inst.meta.y != INVALID ? inst.meta.y : (vertex_material & 0xffffffu);
}

Material material_row(uint row) {
    Material m = materials[row].shared;
    m.row = row;
    return m;
}

bool material_has(uint texture_index) { return texture_index != INVALID; }

// What an instance gives over the rows of its materials
// (render.Instance_Material_Values): `block` is Instance.material_values. A
// stage that draws no instance of a scene (MIRAI_NO_INSTANCES: the previews)
// reads none, and does not bind the pool they are in.
// Those the instance at an index gives; INVALID (a surface an extension
// draws) gives none.
uint material_values_of(uint instance_index) {
#ifdef MIRAI_NO_INSTANCES
    return 0u;
#else
    return instance_index == INVALID ? 0u : scene_instance(instance_index).material_values;
#endif
}
// Where the words of row `row` as an instance shows it start in the pool: 0
// for a row it shows as the table holds it. The CPU makes them whole when
// the instance is given what it gives (render.instance_material_values_give).
uint material_given(uint block, uint row) {
#ifndef MIRAI_NO_INSTANCES
    if (block != 0u) {
        uint head = value_word(block - 1u);
        uint rows = min(head & ((1u << INSTANCE_SLOTS_SHIFT) - 1u), INSTANCE_VALUES_MAX);
        uint first = block - 1u + INSTANCE_VALUES_HEADER + (head >> INSTANCE_SLOTS_SHIFT);
        for (uint i = 0u; i < rows; i++) {
            uint at = first + i * INSTANCE_ROW_WORDS;
            if ((value_word(at) & ~INSTANCE_ROW_SHARED) == row) return at + 1u;
        }
    }
#endif
    return 0u;
}
// Three floats of what an instance alone shows (block: Instance.material_values), from a word of its header.
float3 material_values_color(uint block, uint word) {
#ifdef MIRAI_NO_INSTANCES
    return float3(0.0);
#else
    return asfloat(uint3(value_word(block - 1u + word), value_word(block + word), value_word(block + 1u + word)));
#endif
}
// What multiplies the base color of an instance: its own tint and, of an
// instance of a batch with colors, the color its batch gives it.
float3 instance_tint(uint index, Instance inst) {
    float3 tint = inst.material_values != 0u ? material_values_color(inst.material_values, INSTANCE_TINT_WORD) : float3(1.0);
#ifndef MIRAI_NO_INSTANCES
    if (instance_batched(index)) {
        Instance row = batch_row(batch_of(index));
        uint colors = batch_colors(row);
        if (colors != 0u) {
            uint c = value_word(colors - 1u + index - frame.instance_count - batch_first(row));
            tint *= float3(float(c & 255u), float((c >> 8u) & 255u), float((c >> 16u) & 255u)) / 255.0;
        }
    }
#endif
    return tint;
}
// The radiance an instance adds to that of its materials (block: Instance.material_values).
float3 material_values_emission(uint block) { return block != 0u ? material_values_color(block, INSTANCE_EMISSION_WORD) : float3(0.0); }
float3 instance_emission(Instance inst) { return material_values_emission(inst.material_values); }
// What the pool holds from word `at`, as a T: a stage loads the fields it reads.
T material_words<T>(uint at) { return values.Load<T>(at * 4u); }
// How much an instance fades out by what it gives its rows (block:
// Instance.material_values), 0 none to 1 all: its blended rows by their
// opacity, the others by pixels (instance_fade).
float material_values_fade(uint block) {
#ifdef MIRAI_NO_INSTANCES
    return 0.0;
#else
    return block != 0u ? asfloat(value_word(block)) : 0.0;
#endif
}
// A row as its words at `at` (material_given) say.
Material material_row_given(uint row, uint at) {
    Material m;
    if (at == 0u) m = material_row(row);
    else m = material_words<Material>(at);
    m.row = row;
    return m;
}
// A row as an instance shows it: its own of it, and the fade of a blended one.
Material material_row(uint row, uint block) {
    Material m = material_row_given(row, material_given(block, row));
    if (material_apart(m)) m.opacity *= 1.0 - material_values_fade(block);
    return m;
}
// Where the words of the row of a point are as its instance shows it
// (material_given): what its stage says, or what the values of its instance do.
#ifdef MIRAI_GIVEN
#define MATERIAL_GIVEN(ctx, row) MIRAI_GIVEN
#else
#define MATERIAL_GIVEN(ctx, row) material_given(ctx.material_values, row)
#endif
// Whether those words change more of the row than the parameters of its program.
bool material_given_shared(uint at) { return at != 0u && (value_word(at - 1u) & INSTANCE_ROW_SHARED) != 0u; }
// The parameters the program of a row reads at a point of an instance: those
// of the row, or the instance's own of it (at: material_given).
void material_parameters(uint row, uint at, out float4 parameters[16]) {
    if (at == 0u) parameters = materials[row].custom_params;
    else parameters = material_words<float4[16]>(at + MATERIAL_WORDS + MATERIAL_BLOCK_WORDS);
}
#ifdef MIRAI_TEXTURE_FEEDBACK
// The finest level a stage that shades surfaces samples of each texture, for
// its residency (render/texture_residency.odin): the first word says how
// many textures it may write, then one per texture past the reserved entries
// of the table. Any pass, in any order: an atomic minimum.
[[vk::binding(TEXTURE_FEEDBACK_SLOT, 0)]] RWStructuredBuffer<uint> texture_feedback_words : register(MIRAI_REGISTER(u, TEXTURE_FEEDBACK_SLOT), space0);
#endif

// While true, samples record nothing: a pixel of a quad that evaluates its
// material for the derivatives of another, or one that is not of the pattern
// of its frame (resolve.frag).
static bool texture_feedback_quiet = false;
// Whether this is a helper of a quad of a fragment stage, which runs only for
// the derivatives of the others: what it does to memory is dropped.
bool texture_feedback_helper() {
    __stage_switch {
    case fragment: return IsHelperLane();
    default: return false;
    }
}
#ifndef MIRAI_TEXTURE_FEEDBACK_QUIET
#define MIRAI_TEXTURE_FEEDBACK_QUIET false
#endif
// Whether what this invocation samples is recorded: never in a pipeline made
// without the recording (a constant), nor by a helper or while quiet.
bool texture_feedback_on() {
#ifdef MIRAI_TEXTURE_FEEDBACK
    return !MIRAI_TEXTURE_FEEDBACK_QUIET && !texture_feedback_quiet && !texture_feedback_helper();
#else
    return false;
#endif
}
// That a texture was sampled at `level`: log2 of the texels across its width
// a sample spans at the level it reads, less log2 of that width, which no
// level held changes; -FLT_MAX for every level. The lanes of a wave that
// sample one texture write once, the finest level of them.
void texture_feedback(uint texture_index, float level) {
#ifdef MIRAI_TEXTURE_FEEDBACK
    if (!texture_feedback_on()) return;
    uint entry = texture_index - TEXTURE_TABLE_RESERVED;
    if (entry >= texture_feedback_words[0] || isnan(level)) return;
    uint code = uint(clamp(floor((level - TEXTURE_FEEDBACK_LOW) * TEXTURE_FEEDBACK_STEPS), 0.0, float(TEXTURE_FEEDBACK_CODES - 1u)));
    for (;;) {
        uint first = WaveReadLaneFirst(entry);
        if (first != entry) continue;
        uint least = WaveActiveMin(code);
        uint at = TEXTURE_FEEDBACK_FIRST + entry;
        if (WaveIsFirstLane() && least < texture_feedback_words[at]) InterlockedMin(texture_feedback_words[at], least);
        return;
    }
#endif
}

// Without screen-space derivatives: `lod` is the level of a texture of one
// texel, which the size of the texture then shifts.
float4 material_texel_at(uint texture_index, float2 uv, float lod) {
    float2 size = float2(texture_size(material_textures[mirai_nonuniform(texture_index)], 0));
    texture_feedback(texture_index, lod + 0.5 * log2(size.y / size.x));
    return material_textures[mirai_nonuniform(texture_index)].SampleLevel(material_sampler, uv, lod + 0.5 * log2(size.x * size.y));
}
#ifdef MATERIAL_GRADIENTS
// A surface resolved from the visibility target (vis_resolve.frag) is a
// triangle rebuilt at a pixel: the exact screen gradients of its inputs are
// set before its material runs, per uv set (xy along x, zw along y), and of
// its place and its interpolated normal (along x, then along y). steady:
// along each axis, the neighbor of the quad continues its surface, so a
// difference across the quad is a derivative there.
static float4 material_uv_gradients[2];
static float3 material_world_gradients[2];
static float3 material_normal_gradients[2];
static bool2 material_steady;
#endif
// That a sample of a rasterized surface reads where uv changes by dx and dy
// (uv units) along the pixel: the level anisotropic filtering reads, over the
// shorter axis of the footprint or the longer one over its samples, each axis
// the shortest a device may take of it (the larger of its two steps in texels).
void material_texel_feedback(uint texture_index, float2 dx, float2 dy, float lod) {
#ifdef MIRAI_TEXTURE_FEEDBACK
    if (!texture_feedback_on()) return;
    float2 size = float2(texture_size(material_textures[mirai_nonuniform(texture_index)], 0));
    float2 x = abs(dx * size), y = abs(dy * size);
    float across = max(x.x, x.y), down = max(y.x, y.y);
    float longer = max(across, down);
    // Where the uv do not change no level is asked.
    if (longer > 0.0) texture_feedback(texture_index, log2(max(min(across, down), longer / MATERIAL_ANISOTROPY)) + lod - log2(size.x));
#endif
}
// Rasterized surfaces (MATERIAL_RASTER, fragment shaders only) filter with the
// screen-space derivatives of uv, and `lod` is a bias.
float4 material_texel(uint texture_index, float2 uv, float lod) {
#ifdef MATERIAL_RASTER
    material_texel_feedback(texture_index, ddx(uv), ddy(uv), lod);
    return material_textures[mirai_nonuniform(texture_index)].SampleBias(material_sampler, uv, lod);
#else
    return material_texel_at(texture_index, uv, lod);
#endif
}

float2 material_map_uv(Material_Map_Transform transform, float2 uv0, float2 uv1) {
    float2 uv = transform.uv_set == 1u ? uv1 : uv0;
    return float2(dot(transform.linear.xy, uv), dot(transform.linear.zw, uv)) + transform.offset;
}
float2 material_map_uv(Material m, uint map, float2 uv0, float2 uv1) { return material_map_uv(materials[m.row].map_transforms[map], uv0, uv1); }
float4 material_map_texel(Material m, uint map, uint texture_index, float2 uv0, float2 uv1, float2 lod) {
    Material_Map_Transform transform = materials[m.row].map_transforms[map];
    float2 uv = material_map_uv(transform, uv0, uv1);
    float level = transform.uv_set == 1u ? lod.y : lod.x;
#ifdef MATERIAL_GRADIENTS
    // The gradients of its uv set, through the linear part of its transform, `level` a bias.
    float4 g = material_uv_gradients[transform.uv_set == 1u ? 1 : 0];
    float2 dx = float2(dot(transform.linear.xy, g.xy), dot(transform.linear.zw, g.xy));
    float2 dy = float2(dot(transform.linear.xy, g.zw), dot(transform.linear.zw, g.zw));
    material_texel_feedback(texture_index, dx, dy, level);
    float scale = exp2(level);
    return material_textures[mirai_nonuniform(texture_index)].SampleGrad(material_sampler, uv, dx * scale, dy * scale);
#else
    return material_texel(texture_index, uv, level);
#endif
}
// A direction of the tangent space of a map (xy, along its texture), in the
// axes of the mesh UVs the tangents of the surface follow (u, and v
// upwards): the transform of the map turns, and may mirror, the texture
// against them. A slope turns with the transpose of the transform; its
// scale is taken out, so a map that tiles more does not get steeper.
float2 material_map_axes(Material m, uint map, float2 xy) {
    float4 l = materials[m.row].map_transforms[map].linear;
    return float2(l.x * xy.x - l.z * xy.y, l.w * xy.y - l.y * xy.x) * rsqrt(max(abs(l.x * l.w - l.y * l.z), 1e-12));
}
// The tangent-space normal a normal map gives, scaled.
float3 material_map_normal(Material m, uint map, float scale, float2 uv0, float2 uv1, float2 lod) {
    float2 xy = material_map_texel(m, map, m.textures[map], uv0, uv1, lod).xy * 2.0 - 1.0;
    float z = sqrt(max(1.0 - dot(xy, xy), 0.0));
    return float3(material_map_axes(m, map, xy) * scale, z);
}
float3 material_map_normal(Material m, float2 uv0, float2 uv1, float2 lod) {
    return material_map_normal(m, MATERIAL_MAP_NORMAL, m.normal_scale, uv0, uv1, lod);
}
// A tangent-space normal in the MikkTSpace frame of a surface (mikktspace.h):
// the interpolated normal and tangent as they come, not normalized, and the
// bitangent sign * cross(normal, tangent). It is the frame the bakers of
// normal maps write in: any other shows their seams.
float3 tangent_frame_normal(float3 normal, float4 tangent, float3 tangent_normal) {
    float3 bitangent = tangent.w * cross(normal, tangent.xyz);
    return normalize(tangent_normal.x * tangent.xyz + tangent_normal.y * bitangent + tangent_normal.z * normal);
}
// Whether the transform of an instance turns the winding of its triangles around.
bool transform_mirrored(float4 m[3]) { return dot(m[0].xyz, cross(m[1].xyz, m[2].xyz)) < 0.0; }
bool instance_mirrored(Instance inst) { return transform_mirrored(inst.world); }
// Whether the view turns the winding of what it draws around: the nested view of a mirror.
bool view_mirrored() { return dot(frame.view[0].xyz, cross(frame.view[1].xyz, frame.view[2].xyz)) < 0.0; }
// A tangent of an instance in the world: a unit direction along its surface,
// as long as the normal it is interpolated with (MikkTSpace), and the side
// its bitangent is on, which a reflection turns around.
// mirrored: instance_mirrored of the instance.
float4 instance_tangent(Instance inst, bool mirrored, float4 tangent) {
    return float4(normalize(transform_vector(inst.world, tangent.xyz)), mirrored ? -tangent.w : tangent.w);
}
// A sample of a program
// reports the level it reads, from its uv and its bias or gradients, as a
// map does; one that names a level, or asks for the size, keeps every level
// of the texture: the levels it names count from the largest one held.
float4 mirai_sample_texture_at(uint index, float2 uv, float lod) {
    if (!material_has(index)) return float4(1.0);
    return material_texel(index, uv, lod);
}
Mirai_Surface mirai_surface_default(Mirai_Surface_Context ctx) {
    Mirai_Surface s;
    s.base_color = MATERIAL_DEFAULT_BASE_COLOR; s.alpha = MATERIAL_DEFAULT_OPACITY; s.normal = ctx.normal;
    s.metallic = MATERIAL_DEFAULT_METALLIC; s.roughness = MATERIAL_DEFAULT_ROUGHNESS; s.occlusion = 1.0;
    s.emission = MATERIAL_DEFAULT_EMISSION; s.specular_color = MATERIAL_DEFAULT_SPECULAR_COLOR;
    s.specular_factor = MATERIAL_DEFAULT_SPECULAR_FACTOR; s.specular_ior = MATERIAL_DEFAULT_IOR;
    s.coat_weight = 0.0; s.coat_roughness = MATERIAL_DEFAULT_COAT_ROUGHNESS; s.coat_color = MATERIAL_DEFAULT_COAT_COLOR;
    s.coat_ior = MATERIAL_DEFAULT_COAT_IOR; s.coat_normal = ctx.vertex_normal;
    s.fuzz_weight = 0.0; s.fuzz_color = MATERIAL_DEFAULT_FUZZ_COLOR; s.fuzz_roughness = MATERIAL_DEFAULT_FUZZ_ROUGHNESS;
    s.diffuse_transmission_weight = 0.0; s.diffuse_transmission_color = MATERIAL_DEFAULT_DIFFUSE_TRANSMISSION_COLOR;
    s.subsurface_weight = 0.0; s.subsurface_color = MATERIAL_DEFAULT_SUBSURFACE_COLOR; s.subsurface_radius = MATERIAL_DEFAULT_SUBSURFACE_RADIUS;
    s.stylized = false; s.stylized_softness = MATERIAL_DEFAULT_STYLIZED_SOFTNESS; s.stylized_shade = MATERIAL_DEFAULT_STYLIZED_SHADE;
    s.specular_anisotropy = 0.0; s.specular_tangent = ctx.tangent.xyz; s.unlit = false;
    return s;
}
float4 mirai_sample_texture(Mirai_Surface_Context ctx, uint index, float2 uv, float lod) {
    return mirai_sample_texture_at(index, uv, lod);
}
float4 mirai_sample_texture(Mirai_PostProcess_Context ctx, uint index, float2 uv, float lod) {
    return mirai_sample_texture_at(index, uv, lod);
}
float4 mirai_sample_texture_level(uint index, float2 uv, float level) {
    if (!material_has(index)) return float4(1);
    texture_feedback(index, -FLT_MAX);
    return material_textures[mirai_nonuniform(index)].SampleLevel(material_sampler, uv, level);
}
float4 mirai_sample_texture_grad(uint index, float2 uv, float2 dx, float2 dy) {
    if (!material_has(index)) return float4(1);
#ifdef MIRAI_TEXTURE_FEEDBACK
    // As material_texel: the level anisotropic filtering reads of these gradients.
    if (texture_feedback_on()) {
        float2 size = float2(texture_size(material_textures[mirai_nonuniform(index)], 0));
        float2 across2 = abs(dx * size), down2 = abs(dy * size);
        float across = max(across2.x, across2.y), down = max(down2.x, down2.y);
        float longer = max(across, down);
        if (longer > 0.0) texture_feedback(index, log2(max(min(across, down), longer / MATERIAL_ANISOTROPY)) - log2(size.x));
    }
#endif
    return material_textures[mirai_nonuniform(index)].SampleGrad(material_sampler, uv, dx, dy);
}
// A uv set at a point with its derivatives: of the triangle where the
// visibility target is resolved (MATERIAL_GRADIENTS), across the quad in
// another raster stage.
Mirai_Dual2 material_uv_dual(float2 uv, int set) {
#ifdef MATERIAL_GRADIENTS
    float4 g = material_uv_gradients[set];
    return mirai_dual(uv, g.xy, g.zw);
#elif defined(MATERIAL_RASTER)
    return mirai_dual(uv, ddx(uv), ddy(uv));
#else
    return mirai_dual(uv);
#endif
}
Mirai_Dual2 mirai_uv0(Mirai_Surface_Context ctx) { return material_uv_dual(ctx.uv0, 0); }
Mirai_Dual2 mirai_uv1(Mirai_Surface_Context ctx) { return material_uv_dual(ctx.uv1, 1); }
Mirai_Dual3 mirai_vertex_normal(Mirai_Surface_Context ctx) {
#ifdef MATERIAL_GRADIENTS
    return mirai_dual(ctx.vertex_normal, material_normal_gradients[0], material_normal_gradients[1]);
#elif defined(MATERIAL_RASTER)
    return mirai_dual(ctx.vertex_normal, ddx(ctx.vertex_normal), ddy(ctx.vertex_normal));
#else
    return mirai_dual(ctx.vertex_normal);
#endif
}
float4 mirai_sample_texture(Mirai_Surface_Context ctx, uint index, Mirai_Dual2 uv) {
    if (!material_has(index)) return float4(1.0);
    // A raster lod is the bias of the view.
    float scale = exp2(ctx.lod);
    return mirai_sample_texture_grad(index, uv.value, uv.dx * scale, uv.dy * scale);
}
float4 mirai_load_texture(uint index, int2 texel) {
    if (!material_has(index)) return float4(1);
    return material_textures[mirai_nonuniform(index)].Load(int3(texel, 0));
}
float2 mirai_texture_size(uint index) {
    if (!material_has(index)) return float2(1);
    texture_feedback(index, -FLT_MAX);
    return float2(texture_size(material_textures[mirai_nonuniform(index)], 0));
}
// The table of the chunks (render/ground.odin) names the texture of the chunk
// of the place: its samples are the centers of its texels, so the read stays
// in the chunk and meets its neighbor's at the edge they share. The texels
// hold their color times what they cover.
float4 mirai_ground_color(Mirai_Surface_Context ctx, float3 world_position, float4 fallback) {
    if (frame.ground_table == 0u) return fallback;
    float2 at = (world_position.xz - frame.ground.xy) * frame.ground.z;
    int2 chunk = int2(floor(at));
    if (any(chunk < 0) || any(chunk >= int(GROUND_TABLE))) return fallback;
    float4 entry = material_textures[mirai_nonuniform(frame.ground_table)].Load(int3(chunk, 0));
    uint index = uint(round(entry.r * 255.0)) | (uint(round(entry.g * 255.0)) << 8u);
    if (index == 0u) return fallback;
    float span = float(GROUND_TEXELS - 1u) / float(GROUND_TEXELS);
    float2 uv = (at - float2(chunk)) * span + 0.5 / float(GROUND_TEXELS);
    float widen = frame.ground.z * span;
    float4 color = material_textures[mirai_nonuniform(index)].SampleGrad(linear_sampler, uv, ctx.position_dx.xz * widen, ctx.position_dy.xz * widen);
    return float4(fallback.rgb * (1.0 - color.a) + color.rgb, color.a + fallback.a * (1.0 - color.a));
}
float4 mirai_sample_texture_projected(Mirai_Surface_Context ctx, uint index, float3 u, float3 v, float metres) {
    float scale = 1.0 / max(metres, 1e-6);
    // On the grid of the world: what the origin adds to the turns of the texture.
    float2 shift = float2(origin_phase(ctx.origin, u * scale), origin_phase(ctx.origin, v * scale));
    float2 uv = shift + float2(dot(ctx.world_position, u), dot(ctx.world_position, v)) * scale;
    float widen = scale * exp2(ctx.lod);
    float2 dx = float2(dot(ctx.position_dx, u), dot(ctx.position_dx, v)) * widen;
    float2 dy = float2(dot(ctx.position_dy, u), dot(ctx.position_dy, v)) * widen;
    return mirai_sample_texture_grad(index, uv, dx, dy);
}
float4 material_base_color(Material m, float2 uv0, float2 uv1, float2 lod, float3 tint) {
    float4 base = float4(m.base_color * tint, m.opacity);
    if (material_has(m.textures[MATERIAL_MAP_BASE_COLOR])) base *= material_map_texel(m, MATERIAL_MAP_BASE_COLOR, m.textures[MATERIAL_MAP_BASE_COLOR], uv0, uv1, lod);
    return base;
}

// The coverage of a masked material at a point: its opacity times the alpha
// of its mask map, which the row holds as the base color map when the
// material has no mask of its own. No program runs: visibility and the shadow
// maps cut by it alike. A stage that has only the uv the map reads
// (mask_uv_set) gives it as both.
float material_mask(Material m, float2 uv0, float2 uv1, float2 lod) {
    float alpha = m.opacity;
    uint texture_index = m.textures[MATERIAL_MAP_MASK];
    if (material_has(texture_index)) alpha *= material_map_texel(m, MATERIAL_MAP_MASK, texture_index, uv0, uv1, lod).a;
    return alpha;
}
// The uv set the mask map of a material row reads.
uint mask_uv_set(uint row) { return materials[row].map_transforms[MATERIAL_MAP_MASK].uv_set; }

// The layers a pass shades of those a material holds: all of them, or the
// plain ones alone in a pass that only sees surfaces without the others
// (MIRAI_MATERIAL_PLAIN: true, or a constant of the stage).
#define MATERIAL_LAYERS_PLAIN (MATERIAL_LAYER_UNLIT | MATERIAL_LAYER_DIFFUSE_TRANSMISSION)
uint material_layers_allowed(uint layers) {
#ifdef MIRAI_MATERIAL_PLAIN
    if (MIRAI_MATERIAL_PLAIN) return layers & MATERIAL_LAYERS_PLAIN;
#endif
    return layers;
}
// A subsurface takes the place of a diffuse transmission, as a solid that of
// a thin surface; neither is held with a weight of 0.
void material_layers_settle(inout Material_Layers l) {
    if (!(l.subsurface > 0.0)) l.bits &= ~MATERIAL_LAYER_SUBSURFACE;
    if ((l.bits & MATERIAL_LAYER_SUBSURFACE) == 0u) return;
    l.bits &= ~MATERIAL_LAYER_DIFFUSE_TRANSMISSION;
    l.diffuse_transmission = 0.0;
}
// Whether a material reads the tangent of its surface: by its normal map, the
// normal map of its coat, an anisotropic lobe or a program.
bool material_tangents(Material m) {
    uint layers = material_layers_allowed(m.layers);
    return m.program_id != 0u || material_has(m.textures[MATERIAL_MAP_NORMAL]) || (layers & MATERIAL_LAYER_ANISOTROPY) != 0u
        || ((layers & MATERIAL_LAYER_COAT) != 0u && material_has(m.textures[MATERIAL_MAP_COAT_NORMAL]));
}
// The layers a material holds at a point (MATERIAL_LAYER_* of its row): the
// blocks of the row, under the values of the instance, by their maps. The coat follows the surface under the
// normal map of the base, or its own map; the tangent of an anisotropic lobe
// is that of the surface turned by its rotation and its map, across the
// shading normal.
Material_Layers material_layers(Material m, Mirai_Surface_Context ctx) {
    Material_Layers l = material_layers_none();
    uint bits = material_layers_allowed(m.layers);
    l.bits = bits;
    if (bits == 0u || (bits & MATERIAL_LAYER_UNLIT) != 0u) return l;
    float2 lod = float2(ctx.lod, ctx.lod1);
    uint given = MATERIAL_GIVEN(ctx, m.row);
    Material_Blocks blocks;
    if (given == 0u) blocks = materials[m.row].blocks;
    else blocks = material_words<Material_Blocks>(given + MATERIAL_WORDS);
    Material_Coat coat = blocks.coat;
    Material_Fuzz fuzz = blocks.fuzz;
    Material_Diffuse_Transmission transmission = blocks.diffuse_transmission;
    Material_Anisotropy anisotropy = blocks.anisotropy;
    Material_Subsurface subsurface = blocks.subsurface;
    if ((bits & MATERIAL_LAYER_STYLIZED) != 0u) {
        l.stylized_softness = blocks.stylized.softness;
        l.stylized_shade = blocks.stylized.shade;
        return l;
    }
    if ((bits & MATERIAL_LAYER_COAT) != 0u) {
        l.coat = coat.weight;
        l.coat_roughness = coat.roughness;
        if (material_has(m.textures[MATERIAL_MAP_COAT])) l.coat *= material_map_texel(m, MATERIAL_MAP_COAT, m.textures[MATERIAL_MAP_COAT], ctx.uv0, ctx.uv1, lod).r;
        if (material_has(m.textures[MATERIAL_MAP_COAT_ROUGHNESS])) l.coat_roughness *= material_map_texel(m, MATERIAL_MAP_COAT_ROUGHNESS, m.textures[MATERIAL_MAP_COAT_ROUGHNESS], ctx.uv0, ctx.uv1, lod).g;
        l.coat_ior = coat.ior;
        l.coat_color = coat.color;
        l.coat_normal = ctx.vertex_normal;
        if (material_has(m.textures[MATERIAL_MAP_COAT_NORMAL])) {
            float3 mapped = tangent_frame_normal(ctx.vertex_normal, ctx.tangent, material_map_normal(m, MATERIAL_MAP_COAT_NORMAL, coat.normal_scale, ctx.uv0, ctx.uv1, lod));
            l.coat_normal = dot(mapped, ctx.normal) > 0.0 ? mapped : ctx.vertex_normal;
        }
    }
    if ((bits & MATERIAL_LAYER_FUZZ) != 0u) {
        l.fuzz = fuzz.weight;
        l.fuzz_color = fuzz.color;
        l.fuzz_roughness = fuzz.roughness;
        if (material_has(m.textures[MATERIAL_MAP_FUZZ_COLOR])) l.fuzz_color *= material_map_texel(m, MATERIAL_MAP_FUZZ_COLOR, m.textures[MATERIAL_MAP_FUZZ_COLOR], ctx.uv0, ctx.uv1, lod).rgb;
        if (material_has(m.textures[MATERIAL_MAP_FUZZ_ROUGHNESS])) l.fuzz_roughness *= material_map_texel(m, MATERIAL_MAP_FUZZ_ROUGHNESS, m.textures[MATERIAL_MAP_FUZZ_ROUGHNESS], ctx.uv0, ctx.uv1, lod).a;
    }
    if ((bits & MATERIAL_LAYER_DIFFUSE_TRANSMISSION) != 0u) {
        l.diffuse_transmission = transmission.weight;
        l.diffuse_transmission_color = transmission.color;
        if (material_has(m.textures[MATERIAL_MAP_DIFFUSE_TRANSMISSION])) l.diffuse_transmission *= material_map_texel(m, MATERIAL_MAP_DIFFUSE_TRANSMISSION, m.textures[MATERIAL_MAP_DIFFUSE_TRANSMISSION], ctx.uv0, ctx.uv1, lod).a;
        if (material_has(m.textures[MATERIAL_MAP_DIFFUSE_TRANSMISSION_COLOR])) l.diffuse_transmission_color *= material_map_texel(m, MATERIAL_MAP_DIFFUSE_TRANSMISSION_COLOR, m.textures[MATERIAL_MAP_DIFFUSE_TRANSMISSION_COLOR], ctx.uv0, ctx.uv1, lod).rgb;
    }
    if ((bits & MATERIAL_LAYER_SUBSURFACE) != 0u) {
        l.subsurface = subsurface.weight;
        l.subsurface_color = subsurface.color;
        l.subsurface_radius = subsurface.radius;
        if (material_has(m.textures[MATERIAL_MAP_SUBSURFACE])) l.subsurface *= material_map_texel(m, MATERIAL_MAP_SUBSURFACE, m.textures[MATERIAL_MAP_SUBSURFACE], ctx.uv0, ctx.uv1, lod).a;
        if (material_has(m.textures[MATERIAL_MAP_SUBSURFACE_RADIUS])) l.subsurface_radius *= material_map_texel(m, MATERIAL_MAP_SUBSURFACE_RADIUS, m.textures[MATERIAL_MAP_SUBSURFACE_RADIUS], ctx.uv0, ctx.uv1, lod).r;
    }
    material_layers_settle(l);
    if ((bits & MATERIAL_LAYER_ANISOTROPY) != 0u) {
        float2 direction = float2(1.0, 0.0);
        l.anisotropy = anisotropy.amount;
        if (material_has(m.textures[MATERIAL_MAP_ANISOTROPY])) {
            float3 texel = material_map_texel(m, MATERIAL_MAP_ANISOTROPY, m.textures[MATERIAL_MAP_ANISOTROPY], ctx.uv0, ctx.uv1, lod).rgb;
            float2 along = texel.rg * 2.0 - 1.0;
            if (dot(along, along) > 1e-8) direction = normalize(material_map_axes(m, MATERIAL_MAP_ANISOTROPY, along));
            l.anisotropy *= texel.b;
        }
        float2 r = anisotropy.rotation;
        direction = float2(r.x * direction.x - r.y * direction.y, r.y * direction.x + r.x * direction.y);
        float3 bitangent = ctx.tangent.w * cross(ctx.vertex_normal, ctx.tangent.xyz);
        l.tangent = direction.x * ctx.tangent.xyz + direction.y * bitangent;
    }
    return l;
}

// The specular reflectance of a sample (OpenPBR): the dielectric F0 of its
// IOR, specular color and factor, and the base color of a metal. Under a
// coat the base meets the coat instead of the air, so its IOR is relative to
// the coat where the coat covers it, and the coat roughens it. A stylized
// point has no specular lobe and reflects its base color whole: it is no metal.
void material_specular(inout Material_Sample s, float3 color, float ior, float factor) {
    if ((s.layers.bits & MATERIAL_LAYER_STYLIZED) != 0u) s.metallic = 0.0;
    float eta = ior;
    if (s.layers.coat > 0.0) {
        eta = lerp(ior, ior / max(s.layers.coat_ior, 1.0), saturate(s.layers.coat));
        float base = s.roughness * s.roughness, coat = s.layers.coat_roughness * s.layers.coat_roughness;
        s.roughness = lerp(s.roughness, min(1.0, sqrt(sqrt(base * base + 2.0 * coat * coat))), saturate(s.layers.coat));
    }
    float ratio = (max(eta, 1.0) - 1.0) / (max(eta, 1.0) + 1.0);
    float3 f0 = saturate(color * (ratio * ratio)) * saturate(factor);
    s.f0 = lerp(f0, saturate(s.base_color), s.metallic);
    s.f90 = lerp(saturate(factor), 1.0, s.metallic);
}
// The standard model of a row at a point, its maps read: what the engine
// makes a sample from (material_evaluate), and what a program builds on
// (mirai_surface_standard). layers: those of the row there.
Mirai_Surface material_standard(Material m, Mirai_Surface_Context ctx, float3 tint, out Material_Layers layers) {
    Mirai_Surface s = mirai_surface_default(ctx);
    float2 uv0 = ctx.uv0, uv1 = ctx.uv1, lod = float2(ctx.lod, ctx.lod1);
    float4 base = material_base_color(m, uv0, uv1, lod, tint);
    s.base_color = base.rgb;
    s.alpha = base.a;
    s.roughness = m.roughness;
    s.metallic = m.metallic;
    s.occlusion = 1.0;
    float3 orm = float3(1.0);
    if (material_has(m.textures[MATERIAL_MAP_METALLIC_ROUGHNESS])) {
        orm = material_map_texel(m, MATERIAL_MAP_METALLIC_ROUGHNESS, m.textures[MATERIAL_MAP_METALLIC_ROUGHNESS], uv0, uv1, lod).rgb;
        s.roughness *= orm.g;
        s.metallic *= orm.b;
    }
    if (m.textures[MATERIAL_MAP_OCCLUSION] == MATERIAL_OCCLUSION_PACKED) {
        s.occlusion = lerp(1.0, orm.r, m.occlusion_strength);
    } else if (material_has(m.textures[MATERIAL_MAP_OCCLUSION])) {
        float occlusion = material_map_texel(m, MATERIAL_MAP_OCCLUSION, m.textures[MATERIAL_MAP_OCCLUSION], uv0, uv1, lod).r;
        s.occlusion = lerp(1.0, occlusion, m.occlusion_strength);
    }
    s.roughness = clamp(s.roughness, MIN_ROUGHNESS, 1.0);
    s.metallic = saturate(s.metallic);
    s.emission = m.emission;
    if (material_has(m.textures[MATERIAL_MAP_EMISSION])) s.emission *= material_map_texel(m, MATERIAL_MAP_EMISSION, m.textures[MATERIAL_MAP_EMISSION], uv0, uv1, lod).rgb;
    layers = material_layers(m, ctx);
    s.specular_color = m.specular_color;
    s.specular_factor = m.specular_factor;
    if (material_has(m.textures[MATERIAL_MAP_SPECULAR])) s.specular_factor *= material_map_texel(m, MATERIAL_MAP_SPECULAR, m.textures[MATERIAL_MAP_SPECULAR], uv0, uv1, lod).a;
    if (material_has(m.textures[MATERIAL_MAP_SPECULAR_COLOR])) s.specular_color *= material_map_texel(m, MATERIAL_MAP_SPECULAR_COLOR, m.textures[MATERIAL_MAP_SPECULAR_COLOR], uv0, uv1, lod).rgb;
    s.specular_ior = m.ior;
    // The layers the row holds there, as a program gives them.
    s.unlit = (layers.bits & MATERIAL_LAYER_UNLIT) != 0u;
    if ((layers.bits & MATERIAL_LAYER_STYLIZED) != 0u) {
        s.stylized = true; s.stylized_softness = layers.stylized_softness; s.stylized_shade = layers.stylized_shade;
    }
    if ((layers.bits & MATERIAL_LAYER_COAT) != 0u) {
        s.coat_weight = layers.coat; s.coat_roughness = layers.coat_roughness; s.coat_color = layers.coat_color; s.coat_ior = layers.coat_ior; s.coat_normal = layers.coat_normal;
    }
    if ((layers.bits & MATERIAL_LAYER_FUZZ) != 0u) {
        s.fuzz_weight = layers.fuzz; s.fuzz_color = layers.fuzz_color; s.fuzz_roughness = layers.fuzz_roughness;
    }
    if ((layers.bits & MATERIAL_LAYER_ANISOTROPY) != 0u) {
        s.specular_anisotropy = layers.anisotropy; s.specular_tangent = layers.tangent;
    }
    if ((layers.bits & MATERIAL_LAYER_DIFFUSE_TRANSMISSION) != 0u) {
        s.diffuse_transmission_weight = layers.diffuse_transmission; s.diffuse_transmission_color = layers.diffuse_transmission_color;
    }
    if ((layers.bits & MATERIAL_LAYER_SUBSURFACE) != 0u) {
        s.subsurface_weight = layers.subsurface; s.subsurface_color = layers.subsurface_color; s.subsurface_radius = layers.subsurface_radius;
    }
    return s;
}
Material_Sample material_evaluate(Material m, Mirai_Surface_Context ctx, float3 tint, float3 added_emission) {
    Material_Sample s;
    Material_Layers layers;
    Mirai_Surface standard = material_standard(m, ctx, tint, layers);
    s.base_color = standard.base_color;
    s.alpha = standard.alpha;
    s.roughness = standard.roughness;
    s.metallic = standard.metallic;
    s.occlusion = standard.occlusion;
    s.emission = standard.emission + added_emission;
    s.layers = layers;
    material_specular(s, standard.specular_color, m.ior, standard.specular_factor);
    return s;
}
Mirai_Surface mirai_surface_standard(Mirai_Surface_Context ctx) {
    if (ctx.material == INVALID) return mirai_surface_default(ctx);
    Material_Layers layers;
    return material_standard(material_row(ctx.material, ctx.material_values), ctx, float3(1.0), layers);
}
// The context of a point for its material. vertex_normal: the interpolated
// normal of the surface, facing like `normal`; tangent: its MikkTSpace
// tangent in the world, w the side of its bitangent.
Mirai_Surface_Context material_context(float3 position, float3 normal, float3 vertex_normal, float4 tangent, float2 uv0, float2 uv1, float2 lod) {
    Mirai_Surface_Context ctx;
    ctx.world_position = position; ctx.view_direction = to_eye(position); ctx.eye_distance = eye_distance(position); ctx.origin = frame.origin.xyz; ctx.normal = normal; ctx.vertex_normal = vertex_normal; ctx.tangent = tangent; ctx.uv0 = uv0; ctx.uv1 = uv1;
    ctx.time = frame.time.x; ctx.previous_time = frame.time.y; ctx.lod = lod.x; ctx.lod1 = lod.y;
    ctx.position_dx = float3(0.0); ctx.position_dy = float3(0.0);
    ctx.vertex_color = float4(1.0);
    ctx.object_position = float3(0.0); ctx.object_x = float3(1.0, 0.0, 0.0); ctx.object_y = float3(0.0, 1.0, 0.0); ctx.object_z = float3(0.0, 0.0, 1.0);
    ctx.object_center = float3(0.0); ctx.object_radius = 0.0; ctx.object_low = float3(0.0); ctx.object_high = float3(0.0); ctx.wet = 0.0;
    ctx.material_values = 0u; ctx.material = INVALID;
    ctx.particle_data[0] = float4(0.0); ctx.particle_data[1] = float4(0.0); ctx.particle_data[2] = float4(0.0); ctx.particle_data[3] = float4(0.0); ctx.particle_given = 0u; ctx.particle_random = 0.0; ctx.particle_radius = 0.0;
    ctx.particle_color = float4(1.0); ctx.particle_life = 0.0; ctx.particle_frame = 0.0;
    float4 clip = view_clip(position);
    float2 ndc = clip.xy / max(clip.w, 1e-6);
    ctx.screen = float2(ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5); ctx.screen_size = frame.resolution;
    ctx.depth = view_depth(position); ctx.scene_depth = frame.camera_forward.w;
    return ctx;
}
// The context of a point of an instance, whose mesh has that color there.
Mirai_Surface_Context material_context_instance(Mirai_Surface_Context ctx, Instance inst, float4 vertex_color) {
    ctx.vertex_color = vertex_color;
    ctx.object_position = float3(inst.world[0].w, inst.world[1].w, inst.world[2].w);
    ctx.object_x = float3(inst.world[0].x, inst.world[1].x, inst.world[2].x);
    ctx.object_y = float3(inst.world[0].y, inst.world[1].y, inst.world[2].y);
    ctx.object_z = float3(inst.world[0].z, inst.world[1].z, inst.world[2].z);
    Mesh mesh = meshes[instance_mesh(inst)];
    float3 half_size = (mesh.bounds_max.xyz - mesh.bounds_min.xyz) * 0.5;
    ctx.object_center = transform_point(inst.world, (mesh.bounds_min.xyz + mesh.bounds_max.xyz) * 0.5);
    ctx.object_radius = length(float3(length(ctx.object_x) * half_size.x, length(ctx.object_y) * half_size.y, length(ctx.object_z) * half_size.z));
    ctx.object_low = mesh.bounds_min.xyz; ctx.object_high = mesh.bounds_max.xyz;
    ctx.wet = saturate(inst.wet);
    ctx.material_values = inst.material_values;
    return ctx;
}
// The same for an instance an index names; INVALID (a surface an extension
// draws) has none.
Mirai_Surface_Context material_context_instance(Mirai_Surface_Context ctx, uint instance_index, float4 vertex_color) {
    if (instance_index == INVALID) {
        ctx.vertex_color = vertex_color;
        return ctx;
    }
    return material_context_instance(ctx, scene_instance(instance_index), vertex_color);
}
// A context without a tangent frame of its own: for coverage, and for points
// whose layers do not matter.
Mirai_Surface_Context material_context(float3 position, float3 normal, float2 uv0, float2 uv1, float2 lod) {
    float3 tangent, bitangent;
    make_basis(normal, tangent, bitangent);
    return material_context(position, normal, normal, float4(tangent, 1.0), uv0, uv1, lod);
}
// What a material with a program gives from what its program gave at a point.
void material_program_apply(Material m, Mirai_Surface result, float3 tint, float3 added_emission, out Material_Sample values, inout float3 normal) {
    values = (Material_Sample)0;
    values.base_color = result.base_color * tint; values.alpha = result.alpha;
    values.metallic = saturate(result.metallic); values.roughness = clamp(result.roughness, MIN_ROUGHNESS, 1.0);
    values.occlusion = saturate(result.occlusion); values.emission = result.emission + added_emission;
    normal = normalize(result.normal);
    // The layers a program gives, where the row says it may give them.
    Material_Layers l = material_layers_none();
    l.bits = result.unlit ? MATERIAL_LAYER_UNLIT : 0u;
    if (!result.unlit && result.stylized && (m.layers & MATERIAL_LAYER_STYLIZED) != 0u) {
        l.bits = MATERIAL_LAYER_STYLIZED;
        l.stylized_softness = saturate(result.stylized_softness);
        l.stylized_shade = saturate(result.stylized_shade);
    } else if (!result.unlit) {
        l.coat = saturate(result.coat_weight); l.coat_roughness = saturate(result.coat_roughness); l.coat_color = saturate(result.coat_color);
        l.coat_ior = max(result.coat_ior, 1.0); l.coat_normal = normalize(result.coat_normal);
        l.fuzz = saturate(result.fuzz_weight); l.fuzz_color = saturate(result.fuzz_color); l.fuzz_roughness = saturate(result.fuzz_roughness);
        l.anisotropy = saturate(result.specular_anisotropy); l.tangent = result.specular_tangent;
        l.diffuse_transmission = saturate(result.diffuse_transmission_weight); l.diffuse_transmission_color = saturate(result.diffuse_transmission_color);
        l.subsurface = saturate(result.subsurface_weight); l.subsurface_color = saturate(result.subsurface_color);
        l.subsurface_radius = clamp(result.subsurface_radius, 0.0, MATERIAL_SUBSURFACE_RADIUS_MAX);
        l.bits = (l.coat > 0.0 ? MATERIAL_LAYER_COAT : 0u) | (l.fuzz > 0.0 ? MATERIAL_LAYER_FUZZ : 0u) | (l.anisotropy > 0.0 ? MATERIAL_LAYER_ANISOTROPY : 0u)
            | (l.diffuse_transmission > 0.0 ? MATERIAL_LAYER_DIFFUSE_TRANSMISSION : 0u) | (l.subsurface > 0.0 ? MATERIAL_LAYER_SUBSURFACE : 0u);
    }
    l.bits &= material_layers_allowed(m.layers);
    material_layers_settle(l);
    if ((l.bits & MATERIAL_LAYER_COAT) == 0u) l.coat = 0.0;
    if ((l.bits & MATERIAL_LAYER_FUZZ) == 0u) l.fuzz = 0.0;
    if ((l.bits & MATERIAL_LAYER_ANISOTROPY) == 0u) l.anisotropy = 0.0;
    if ((l.bits & MATERIAL_LAYER_DIFFUSE_TRANSMISSION) == 0u) l.diffuse_transmission = 0.0;
    if ((l.bits & MATERIAL_LAYER_SUBSURFACE) == 0u) l.subsurface = 0.0;
    values.layers = l;
    material_specular(values, result.specular_color, max(result.specular_ior, 1.0), result.specular_factor);
}
// The program of a material at a point; false without one, or in a stage that
// runs none (it includes the empty surface_programs.slang).
bool material_program(Material m, Mirai_Surface_Context ctx, float3 tint, float3 added_emission, out Material_Sample values, inout float3 normal) {
    values = (Material_Sample)0;
#ifndef MIRAI_ONE_PROGRAM
    if (m.program_id == 0u) return false;
#endif
    ctx.material = m.row;
    Mirai_Surface result = mirai_surface_default(ctx);
    float4 parameters[16];
    material_parameters(m.row, MATERIAL_GIVEN(ctx, m.row), parameters);
    if (!mirai_evaluate_program(m.program_id, parameters, ctx, result)) return false;
    material_program_apply(m, result, tint, added_emission, values, normal);
    return true;
}

// A wet surface (Lagarde, "Water drop 3b - Physically based wet surfaces"):
// what is rough, and so porous, and not metal drinks the water and darkens;
// the film of water over it smooths it, which also covers WET_FILM_COVER of a
// surface that drinks none. Its reflectance at normal incidence stays: the
// film is thin. Glass, what light crosses and what is unlit stay as they are.
#define WET_DARKEST 0.2        // of the base color of a porous dielectric soaked
#define WET_FILM_ROUGHNESS 0.05
#define WET_FILM_COVER 0.3
void surface_wet(inout float3 base_color, inout float roughness, float metallic, float wet) {
    if (!(wet > 0.0)) return;
    float porosity = saturate((roughness - 0.5) / 0.4);
    float factor = lerp(1.0, WET_DARKEST, (1.0 - metallic) * porosity);
    base_color *= lerp(1.0, factor, wet);
    float film = wet * max(0.5 * (1.0 - factor), WET_FILM_COVER);
    roughness = clamp(lerp(roughness, min(roughness, WET_FILM_ROUGHNESS), film), MIN_ROUGHNESS, 1.0);
}
void material_wet_apply(inout Material_Sample s, Material m, float wet) {
    if (m.transmission > 0.0 || (s.layers.bits & MATERIAL_LAYER_UNLIT) != 0u) return;
    surface_wet(s.base_color, s.roughness, s.metallic, wet);
}

// A Surface program replaces the shared PBR values. Resolve it before sampling
// the shared maps; the normal supplied by the caller remains its input.
Material_Sample material_sample_finish(Material_Sample values, Material m, Mirai_Surface_Context ctx) {
    material_wet_apply(values, m, ctx.wet);
    // A masked material covers by its mask map, whatever its program or standard model give. A
    // surface resolved from the visibility target (MATERIAL_GRADIENTS) was cut by it there
    // (visibility.frag), and nothing reads its alpha.
#ifndef MATERIAL_GRADIENTS
    if (m.alpha_mode == ALPHA_MASK) values.alpha = material_mask(m, ctx.uv0, ctx.uv1, float2(ctx.lod, ctx.lod1));
#endif
    // The emission of the instance takes the mode of the material's.
    values.emission_relative = m.emission_mode == EMISSION_RELATIVE;
    return values;
}
Material_Sample material_sample(Material m, Mirai_Surface_Context ctx, float3 tint, float3 added_emission, inout float3 normal) {
    Material_Sample values;
#ifdef MIRAI_ONE_PROGRAM
    // Its pixels are all of the program the stage is compiled with, or of none.
    if (mirai_surface_program) material_program(m, ctx, tint, added_emission, values, normal);
    else values = material_evaluate(m, ctx, tint, added_emission);
#else
    if (!material_program(m, ctx, tint, added_emission, values, normal)) values = material_evaluate(m, ctx, tint, added_emission);
#endif
    return material_sample_finish(values, m, ctx);
}
// The same where the program's stage gave what the program gives (given).
Material_Sample material_sample_given(Material m, Mirai_Surface_Context ctx, float3 tint, float3 added_emission, inout float3 normal, bool given, Mirai_Surface program) {
    if (!given) return material_sample(m, ctx, tint, added_emission, normal);
    Material_Sample values;
    material_program_apply(m, program, tint, added_emission, values, normal);
    return material_sample_finish(values, m, ctx);
}

// The roughness and metallic a far mesh gives a point (Mesh_Point.surface.x)
// in place of those of its material, and the specular that follows them.
void material_surface_apply(inout Material_Sample s, Material m, uint surface) {
    if ((surface & MESH_SURFACE_SET) == 0u) return;
    s.roughness = clamp(float(surface & 0xffu) / 255.0, MIN_ROUGHNESS, 1.0);
    s.metallic = float((surface >> 8u) & 0xffu) / 255.0;
    material_specular(s, m.specular_color, m.ior, m.specular_factor);
}

// The emission of a sample in render units: nits by the light scale, or the
// exposed value it asks for over the exposure the view had (one frame late,
// as frame.exposure is).
float3 emission_render_units(float3 emission, bool relative) {
    return relative ? emission / max(frame.exposure, 1e-30) : render_units(emission);
}

// The alpha of a blended surface: its opacity, or what its program gives
// from the same context; the other maps have no effect on it.
float material_alpha(Material m, Mirai_Surface_Context ctx, float3 tint, float3 added_emission) {
    float3 normal = ctx.normal;
    Material_Sample values;
    if (material_program(m, ctx, tint, added_emission, values, normal)) return values.alpha;
    return material_base_color(m, ctx.uv0, ctx.uv1, float2(ctx.lod, ctx.lod1), tint).a;
}

// Whether a point of a material with this alpha is there at all, for the
// G-buffer: a masked one has holes and a blended one lets both
// through (it is drawn on its own, and casts no shadow).
bool material_covers(Material m, float alpha) {
    uint mode = m.alpha_mode;
    return mode == ALPHA_OPAQUE || (mode == ALPHA_MASK && alpha >= m.alpha_cutoff);
}

// A blended material with transmission and thickness is the boundary of a
// solid: its front faces are where light enters it.

bool material_solid(Material m) { return m.transmission > 0.0 && m.thickness > 0.0; }

// What a blended surface lets through of the light that reaches it from
// behind where it covers: its transmission of what it does not reflect, by
// its base color, under what the layers of its material leave
// (shading_through). Without transmission it is a coat that hides it. Where
// it does not cover (alpha) there is no surface and the light goes on whole.
float3 surface_through(Material m, float3 base_color, float3 reflectance, float3 layers = float3(1.0)) {
    return m.transmission * (1.0 - reflectance) * layers * base_color;
}

// What a solid leaves of the light that crosses `path` of it.
float3 material_absorption(Material m, float path) {
    return m.attenuation_distance > 0.0 ? pow(max(m.attenuation_color, float3(1e-4)), float3(path / m.attenuation_distance)) : float3(1.0);
}

// How far into a solid of the material its clearest color still lets
// SOLID_CLEAR of the light through: what lies farther in does not show.
#define SOLID_CLEAR 0.002
// How far into a solid of the material its clearest color lets `share` of the light through.
float material_reach(Material m, float share) {
    float clearest = max(m.attenuation_color.r, max(m.attenuation_color.g, m.attenuation_color.b));
    if (!(m.attenuation_distance > 0.0) || clearest >= 0.999) return FLT_MAX;
    return m.attenuation_distance * log(share) / log(max(clearest, 1e-4));
}

float material_clear_reach(Material m) {
    float clearest = max(m.attenuation_color.r, max(m.attenuation_color.g, m.attenuation_color.b));
    if (!(m.attenuation_distance > 0.0) || clearest >= 0.999) return FLT_MAX;
    return m.attenuation_distance * log(SOLID_CLEAR) / log(max(clearest, 1e-4));
}

// What a point reflects as a diffuse reflector, for the bounces behind the
// first hit: its base with its specular lobe folded into its albedo (seen
// face on, bounce_albedo) under its layers, as the layers take their share
// of light from everywhere.
float3 sample_albedo(Material_Sample m, float3 normal) {
    float3 base = min(diffuse_reflectance(m.base_color, m.metallic) * diffuse_remaining(m.f0) + m.f0, float3(1.0));
    if (m.layers.bits == 0u) return base;
    Shading s = shading_surface(float3(0.0), normal, normal, m.base_color, m.metallic, m.roughness, m.f0, m.f90);
    shading_layers(s, m.layers, m.metallic);
    if ((s.layers & MATERIAL_LAYER_UNLIT) != 0u) return float3(0.0);
    // A stylized point reflects its diffuse light alone, by its shade.
    if ((s.layers & MATERIAL_LAYER_STYLIZED) != 0u) return s.diffuse * s.shade;
    // What a thin base lets through leaves on the other side: it reflects the rest.
    if ((s.layers & MATERIAL_LAYER_DIFFUSE_TRANSMISSION) != 0u) base = min(s.diffuse * diffuse_remaining(m.f0) + m.f0, float3(1.0));
    if (s.coat > 0.0) base = base * ((1.0 - s.coat) + s.below_coat * s.coat_through) + coat_reflectance(s);
    if (s.fuzz > 0.0) base = base * (1.0 - s.fuzz) + s.fuzz_color;
    return min(base, float3(1.0));
}

// The emission of a sample seen at cosine `mu` of its coat (OpenPBR): the
// coat filters what the base emits where it covers it.
float3 sample_emission(Material_Sample m, float mu) {
    if (m.layers.coat <= 0.0 || (m.layers.bits & MATERIAL_LAYER_COAT) == 0u) return m.emission;
    return m.emission * lerp(float3(1.0), coat_transmission(saturate(m.layers.coat_color), saturate(mu), max(m.layers.coat_ior, 1.0 + 1e-3)), saturate(m.layers.coat));
}

// What multiplies the base color of a material at a vertex of that color: the
// color, but for a program, which reads it in its context.
float3 material_vertex_tint(Material m, float3 vertex_color) {
    return m.program_id != 0u ? float3(1.0) : vertex_color;
}
// The same color override applies to every surface.
float3 instance_color(Instance inst, float3 tint, Material m, float3 vertex_color) {
    return ((inst.meta.w & INSTANCE_FLAG_UNIFORM_COLOR) != 0u ? float3(1.0) : material_vertex_tint(m, vertex_color)) * tint;
}

// What a decal writes (DECAL_WRITE_*): those of its row, or those a decal
// writes by default where an instance shows a row of another mode as one.
uint material_decal_writes(Material m) {
    uint writes = (materials[m.row].volume.flags >> MATERIAL_DECAL_SHIFT) & DECAL_WRITES_ALL;
    return writes != 0u ? writes : DECAL_WRITES_DEFAULT;
}
#endif
