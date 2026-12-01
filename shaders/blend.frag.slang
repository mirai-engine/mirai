#include "native.slang"
//! per surface program blend
// A fragment of a material that blends over the lit image of a view (water,
// glass; render/blend.odin): its material with the depth of what is behind it,
// lit by the sun, the sky, the local lights of its cluster and those of
// extensions, reflecting what the copy of the image shows where its reflected
// ray meets it (reflect.slang), else what surrounds the eye and the sky, over
// what it lets through: of the image, filtered by the material, where its
// refraction or its normal bends it, and over that what the surfaces behind it
// changed of the image, the farthest first. It writes its depth, its motion and
// its linear depth; what it barely covers it leaves alone. A sheet (a cloud,
// mist), or what shows its color without light, blends instead, in the media
// before it, and writes none of those.
// sheets: it draws those, and not the surfaces.
//! constant sheets MIRAI_BLEND_SHEETS
// plain: of materials without the layers a surface that blends seldom has.
//! constant plain MIRAI_BLEND_PLAIN
#define MIRAI_MATERIAL_PLAIN MIRAI_BLEND_PLAIN
#include "raster.slang"
#include "aerial.slang"
#include "light.slang"
#include "local_lights.slang"
#include "extension_lights.slang"
#include "around.slang"
#include "reflect.slang"
#include "medium.slang"

[[vk::binding(SLOT_PASS2, 0)]] Texture2D<float4> g_depth : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS9, 0)]] Texture2D<float4> g_first : register(MIRAI_REGISTER(t, SLOT_PASS9), space0); // how far the nearest of what blends is

struct Params_Block { float4 medium; }; // medium_before
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);

struct Stage_Output {
    [[vk::location(0)]] float4 out_color : SV_Target0;
    [[vk::location(1)]] float4 out_reactive : SV_Target1;
    [[vk::location(2)]] float2 out_motion : SV_Target2;
    [[vk::location(3)]] float out_depth : SV_Target3;
};

static const float BLEND_LEAST = 0.004;        // of the cover of a fragment, what it needs to be drawn
static const float SHEET_ROUGH = 0.5;          // the roughness from which what blends is a sheet
static const float BLEND_BEND = 0.035;         // of the view, how far a normal across it moves what shows through
static const uint BLUR_TAPS = 16u;             // of what shows through rough glass
static const float BLUR_MOST = 0.06;           // of the view, how far the widest of them is
static const float REFLECT_WAVES = 0.5;        // of how the normal map leans the normal, what the reflected ray follows
static const float REFLECT_GRAZING = 4.0;      // and less of it the more the surface is seen along it, where a pixel spans many waves: all from one over this of the cosine
static const float SCATTERED = 0.25;           // of the light that comes down into a solid, what of it it turns toward the eye
static const uint BLEND_SHADOWS = 4u;          // local lights of its cluster that cast shadows on it

// The copy of the image at a pixel: its light, and in alpha how far along the view it is (0: the sky).
float4 behind_at(int2 p) { return scene_copy.Load(int3(p, 0)); }

[shader("fragment")]
Stage_Output main(Raster_Input input, float4 pixel : SV_Position, bool front_facing : SV_IsFrontFace) {
    input = raster_facing(input, front_facing);
    Instance inst = scene_instance(input.in_instance);
    Material m = material_row(input.in_material, inst.material_values);
    if (raster_back(input) && (m.two_sided & 1u) == 0u) discard;
    int2 here = int2(pixel.xy);
    float2 uv = pixel.xy * frame.inv_resolution;
    Fragment f = fragment_evaluate(input, m, inst, g_depth.Load(int3(here, 0)).r);
    m = f.material;
    bool unlit = (f.values.layers.bits & MATERIAL_LAYER_UNLIT) != 0u;
    const bool sheet = MIRAI_BLEND_SHEETS;
    float shown = 1.0 - max(view_body_fade(inst.meta.w), material_values_fade(inst.material_values));
    float alpha = saturate(f.values.alpha) * shown;
    if (alpha < BLEND_LEAST || sheet != (unlit || (f.values.roughness >= SHEET_ROUGH && m.transmission <= 0.0))) discard;
    float3 world = input.in_world;
    float own = view_depth(world), width = view_width(own);
    float3 surface = float3(0.0);
    float3 reflected = float3(0.0);
    float3 filter = float3(0.0); // of what is behind it, where it covers
    float3 comes = float3(0.0);  // the light that comes down into what is under it
    if (!unlit) {
        Shading s = shading_surface(world, f.normal, f.to_camera, f.values.base_color, f.values.metallic, f.values.roughness, f.values.f0, f.values.f90);
        s.diffuse *= 1.0 - m.transmission;
        s.footprint = width;
        shading_layers(s, f.values.layers, f.values.metallic);
        filter = surface_through(m, f.values.base_color, environment_reflectance(s), shading_through(s));
        float3 flat = normalize(input.in_normal);
        if (dot(flat, f.to_camera) < 0.0) flat = -flat;
        float3 sun = float3(0.0);
        float facing = 0.0;
        if (frame.sun_direction.w > 0.5) {
            facing = saturate(dot(f.normal, light.sun.xyz));
            // The maps hold the finest levels where the nearest of what blends is (light_tiles.comp).
            bool nearest = !sheet && own <= g_first.Load(int3(here, 0)).r * 1.0005;
            float reaches = sun_reaches(world, dot(flat, light.sun.xyz) < 0.0 ? -flat : flat, nearest ? width : max(width, sun_texel(SUN_MEDIUM)), !sheet);
            sun = sun_light(world) * reaches;
            if (reaches > 0.0) sun *= sun_tinted(world + light.sun.xyz * 0.1);
        }
        // The media of the view scatter the sun in it.
        comes = sky_gives(float3(0.0, 1.0, 0.0)) + (params.medium.z > 0.0 ? float3(0.0) : sun * max(light.sun.y, 0.0));
        surface = shading_response(s, light.sun.xyz) * sun * facing + sky_gives(f.normal) * s.diffuse;
        surface += local_lights_cluster(s, flat, light_cluster_of(uv, own), BLEND_SHADOWS);
#ifdef MIRAI_HOOK_LIGHTS
        surface += extension_lights_send(s);
#endif
        float transmits = saturate(f.values.layers.diffuse_transmission);
        if (transmits > 0.0) {
            float behind_sun = saturate(-dot(f.normal, light.sun.xyz));
            float3 color = f.values.base_color * saturate(f.values.layers.diffuse_transmission_color);
            surface = surface * (1.0 - transmits) + color * (sun * behind_sun + sky_gives(-f.normal)) * transmits;
        }
        float3 r = reflect(-f.to_camera, normalize(lerp(flat, f.normal, REFLECT_WAVES * saturate(dot(flat, f.to_camera) * REFLECT_GRAZING))));
        float3 env = sky_reflected(r, f.values.roughness);
        if (!sheet) {
            float4 hit = reflect_image(world, r, frame.view_proj, frame.camera_position.xyz, frame.depth_plane);
            float4 met = light_draws(QUALITY_AROUND) ? around_met(world, r, f.values.roughness) : float4(0.0);
            env = lerp(env * (1.0 - met.a) + met.rgb, hit.rgb, hit.a);
        }
        reflected = env * specular_albedo(s);
    }
    Air_Between air = air_between(uv, eye_distance(world));
    float3 lit = (surface + reflected + f.values.emission) * air.kept + air.sent;
    Stage_Output output;
    output.out_motion = float2(0.0);
    output.out_depth = 0.0;
    output.out_reactive = sheet ? float4(alpha, 0.0, 0.0, alpha) : float4(0.0);
    if (sheet) {
        float4 medium = medium_before(params.medium, uv, own);
        output.out_color = float4(finite_or_zero(lit * medium.a + medium.rgb) * alpha, alpha);
        return output;
    }
    float4 behind = behind_at(here);
    // What shows through: of a solid, where the ray it bends leaves it; of a sheet, bent by the normal across the view
    // where there is depth behind to bend.
    uint2 size;
    scene_copy.GetDimensions(size.x, size.y);
    float deep = behind.a > 0.0 ? behind.a - own : 8.0;
    float3 flat = normalize(input.in_normal);
    if (dot(flat, f.to_camera) < 0.0) flat = -flat;
    float3 lean = f.normal - flat;
    float3 across = lean - f.to_camera * dot(lean, f.to_camera);
    float2 bend = float2(dot(across, normalize(frame.ray_du.xyz)), dot(across, normalize(frame.ray_dv.xyz)));
    float2 bent = uv + normalize(bend + 1e-6) * length(across) * BLEND_BEND * saturate(deep * 0.3);
    if (material_solid(m)) {
        float3 left = world + refract(-f.to_camera, f.normal, 1.0 / max(m.ior, 1.0)) * m.thickness;
        float4 clip = view_clip(left);
        bent = clip.xy / max(clip.w, 1e-4) * float2(0.5, -0.5) + 0.5;
    }
    bool bends = light_draws(QUALITY_REFRACT);
    if (!bends) bent = uv;
    float4 through = behind_at(int2(saturate(bent) * float2(size - 1u)));
    if (through.a > 0.0 && through.a < own) through = behind;
    // Of rough glass, spread over the lobe it lets through.
    float spread = bends && m.transmission > 0.0 ? min(f.values.roughness * f.values.roughness * saturate(deep / max(own, 1e-3)), BLUR_MOST) : 0.0;
    if (spread * float(size.y) > 1.0) {
        float4 sum = float4(through.rgb, 1.0);
        for (uint i = 1u; i < BLUR_TAPS; i++) {
            float turn = float(i) * 2.39996323, out_to = sqrt(float(i) / float(BLUR_TAPS)) * spread;
            float2 at = bent + float2(cos(turn) * float(size.y) / float(size.x), sin(turn)) * out_to;
            float4 tap = scene_copy.SampleLevel(linear_sampler, saturate(at), 0.0);
            if (tap.a <= 0.0 || tap.a >= own) sum += float4(tap.rgb, 1.0);
        }
        through.rgb = sum.rgb / sum.a;
    }
    // What a solid takes of the way to what is behind it, as far as it goes, and what it scatters of that toward the eye.
    if (material_solid(m)) {
        float crossed = through.a > 0.0 ? min((through.a - own) * length(view_ray(uv)), m.thickness) : m.thickness;
        float3 kept = material_absorption(m, crossed);
        lit += materials[m.row].volume.scatter * comes * (1.0 - kept) * (SCATTERED * air.kept);
        filter *= kept;
    }
    // The target holds the image and what the surfaces behind changed of it: of the first, what shows through takes
    // its place; of the rest the filter lets its mean through.
    filter = lerp(float3(1.0), filter, alpha);
    float passes = dot(filter, float3(1.0 / 3.0));
    output.out_color = float4(finite_or_zero(lit * alpha + through.rgb * filter - behind.rgb * passes), 1.0 - passes);
    float4 before = view_clip_previous(world), now = view_clip_unjittered(world);
    output.out_motion = (before.xy / max(before.w, 1e-6) - now.xy / max(now.w, 1e-6)) * float2(0.5, -0.5);
    output.out_depth = own;
    return output;
}
