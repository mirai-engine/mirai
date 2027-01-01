// Direct lighting of opaque receivers. Only lights requiring rays have points.
// Sun-map lookups always use the final shading normal at the visible pixel.
#ifndef MIRAI_VIS_LIGHT_SLANG
#define MIRAI_VIS_LIGHT_SLANG
#include "direct_samples.slang"

[[vk::binding(SLOT_PASS7, 0)]] Texture2D<float4> points_in : register(MIRAI_REGISTER(t, SLOT_PASS7), space0);
#define CONTACT_SLOT SLOT_DIRECT_BLOCKERS
#define CONTACT_BACK_SLOT SLOT_GLASS_DEPTH
#include "light_points.slang"

// Short-range screen-space raymarch toward the sun in linear depth so fine
// geometry absent from the shadow maps and TLAS (such as GPU-scattered grass)
// grounds itself onto terrain and self-shadows. It reads the full depth, not
// the depth pyramid, whose texels keep the farthest of what they cover and so
// lose the blades that ground it.
static const uint CONTACT_SHADOW_STEPS = 5u;
static const float CONTACT_SHADOW_PIXELS = 24.0;
static const float CONTACT_SHADOW_MAX_LEN = 0.25; // metres
static const float CONTACT_SHADOW_STRENGTH = 0.75;
static const float CONTACT_SHADOW_FADE_START = 22.0; // metres
static const float CONTACT_SHADOW_FADE_END = 35.0; // metres

float sun_contact_shadow(int2 p, Pixel pixel, float depth, float3 normal) {
    float d = depth_distance(depth);
    float dist_fade = 1.0 - smoothstep(CONTACT_SHADOW_FADE_START, CONTACT_SHADOW_FADE_END, d);
    if (dist_fade <= 0.0) return 1.0;
    float pixel_size = frame.footprint.x + frame.footprint.y * d;
    float ray_length = min(pixel_size * CONTACT_SHADOW_PIXELS, CONTACT_SHADOW_MAX_LEN);
    // Below two pixels of screen span, discrete stepping cannot resolve blockers cleanly.
    if (ray_length < 2.0 * pixel_size) return 1.0;

    float3 sun_dir = frame.sun_direction.xyz;
    float3 origin = pixel.position + normal * (pixel_size * 1.5);
    float4 start_clip = view_clip(origin);
    float4 dir_clip = mul(frame.view_proj, float4(sun_dir * ray_length, 0.0));
    float start_depth = view_depth(origin);
    float delta_depth = dot(frame.depth_plane.xyz, sun_dir * ray_length);

    float step_t = 1.0 / float(CONTACT_SHADOW_STEPS);
    float sample_t = (0.5 + fade_threshold(uint2(p))) * step_t;
    float min_bias = max(pixel_size * 0.75, 1e-4 * d);
    float thickness = max(ray_length * 0.35, pixel_size * 3.0);
    int2 res = int2(frame.resolution);
    mhalf occlusion = mhalf(0.0);

    [loop]
    for (uint i = 0u; i < CONTACT_SHADOW_STEPS; i++) {
        float4 clip = start_clip + dir_clip * sample_t;
        if (clip.w <= 0.0) break;
        float2 ndc = clip.xy / clip.w;
        if (any(abs(ndc) >= 1.0)) break;
        float2 uv = float2(ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5);
        int2 sp = clamp(int2(uv * frame.resolution), int2(0), res - 1);
        if (any(sp != p)) {
            float sample_raw = opaque_depth_at(g_depth, sp);
            if (!depth_empty(sample_raw) && depth_same_side(sample_raw, depth)) {
                float diff = (start_depth + delta_depth * sample_t) - depth_distance(sample_raw);
                if (diff > min_bias && diff < thickness) {
                    float edge = saturate(min(1.0 - abs(ndc.x), 1.0 - abs(ndc.y)) * 20.0);
                    float tail = 1.0 - smoothstep(0.65, 1.0, sample_t);
                    float depth_fade = 1.0 - smoothstep(thickness * 0.6, thickness, diff);
                    occlusion = max(occlusion, mhalf(edge * tail * depth_fade));
                }
            }
        }
        // What hides it whole leaves the steps after it nothing to add.
        if (occlusion >= 1.0) break;
        sample_t += step_t;
    }
    return 1.0 - float(occlusion) * dist_fade * CONTACT_SHADOW_STRENGTH;
}

float3 vis_direct(int2 p, Pixel pixel, float depth, Shading s, inout Light_Points points,
                  bool scatter, out float3 lambert, out float visible) {
    visible = 0.0;
    float open = points.local.x;
    float part = saturate(points.local.y);
    float3 light = float3(0.0);
    lambert = float3(0.0);
    // The light that got there, which the lights without shadows err against.
    float known = open * part;
    float cosine = dot(s.normal, frame.sun_direction.xyz);
    bool hair = !MIRAI_VIS_SINGLE_WALK && (s.layers & MATERIAL_LAYER_HAIR) != 0u;
    bool sun_on = frame.sun_direction.w > 0.5;
    float3 sunlight = sun_on ? sun_light(pixel.position) : float3(0.0);
    bool through = !MIRAI_VIS_SINGLE_WALK && shading_transmits(s);
    bool wrapped = !MIRAI_VIS_SINGLE_WALK && !hair && cosine <= 0.0 && any(float3(s.wrap.xyz) > -cosine);
    bool facing = sun_on && (cosine > 0.0 || wrapped || hair) && luminance(sunlight) > 0.0;
    float sun = 1.0;
    bool shadows = sun_on && frame.sun_direction.w < SUN_UNSHADOWED;
#ifdef MIRAI_VIS_UNSHADOWED
    shadows = shadows && !MIRAI_VIS_UNSHADOWED;
#endif
    if (shadows && (facing || through)) {
        bool mapped = sun_mapped();
        if (points.sun >= 0.0 && (!mapped || through)) {
            sun = points.sun;
        } else if (mapped) {
            uint taps = clamp((params.samples + 1u) / 2u, 4u, 12u);
            mhalf3 side = cosine > 0.0 ? s.normal : -s.normal;
            float width = frame.footprint.x + frame.footprint.y * depth_distance(depth);
            sun = sun_shadow_seen(pixel.position, float3(side), true, taps,
                                  shadow_spin(p), params.sun_radius, width * float(params.scale));
            if (params.marks != 0u && frame.moved.x > 0u && !points.changed)
                points.changed = occluder_changed_in_cone(pixel.position, frame.sun_direction.xyz, 1e5, params.sun_radius);
        }
    }
    if (facing) {
        visible = sun;
        if (shadows && sun > 0.0 && params.contact != 0u)
            visible *= sun_contact_shadow(p, pixel, depth, s.normal);
    }
    // What reaches the pixel of the sun through the bodies of media: of its beam, and what water scatters
    // ahead of it that comes down around the pixel, which no shadow takes (on a surface facing up).
    Sun_Through through_media = (Sun_Through)0;
    if (sun_on) {
        bool beam = visible > 0.0 || through;
        through_media = sun_through(pixel.position, true, true, beam, s.normal.y);
    }
    float3 down = sunlight * (max(frame.sun_direction.y, 0.0) * through_media.down);
    light += s.diffuse * down;
    lambert += down;
    if (facing && wrapped) {
        // Past the terminator only diffuse light can reach the viewer.
        light += sunlight * through_media.beam * visible * subsurface_cosine(s, cosine)
               * s.diffuse * subsurface_kept(s);
    } else if (facing) {
        float3 irradiance = sunlight * through_media.beam * (hair ? 1.0 : cosine);
        if (luminance(irradiance) > 0.0) {
            irradiance *= visible;
            if (visible > 0.0) light += irradiance * shading_response(s, frame.sun_direction.xyz);
            lambert += irradiance;
            known += luminance(irradiance);
        } else {
            visible = 0.0;
        }
    }
    if (through && sun_on) {
        float3 transmit = sunlight * through_media.beam * shading_transmission(s, frame.sun_direction.xyz);
        if (luminance(transmit) > light_cutoff()) light += transmit * sun;
    }
    uint list = !MIRAI_NO_LOCAL_LIGHTS && frame.shadowless_lights != 0u ?
        grid_lights(pixel.position) : LIGHT_GRID_LIST_EMPTY;
    bool listed = list != LIGHT_GRID_LIST_EMPTY || frame.dynamic_lights.x != 0u;
    bool sampled = !MIRAI_VIS_UNSAMPLED && part > 0.0 && open > 0.0;
    uint split = frame.shadowless_lights != 0u ? frame.shadowless_lights : frame.light_nodes;
    // A cell without room has no list: its lights come from their tree.
    bool crowded = list == LIGHT_GRID_LIST_WALK;
    light_pool_least = frame.cut.y * (frame.footprint.x + frame.footprint.y * depth_distance(depth));
    if (!MIRAI_NO_LOCAL_LIGHTS && (sampled || listed)) {
        // One walk in the source, run again for the reflector and for the
        // other side, keeps the driver to one copy of it.
        uint walks = through ? 2u : 1u;
        if (scatter) walks++;
        [loop]
        for (uint walk = 0u; walk < walks; walk++) {
            Shading lit = walk == 1u && through ? shading_back(s) : s;
            bool reflector = scatter && walk + 1u == walks;
            if (reflector) lit = shading_lambert(s);
            float3 local = float3(0.0);
            if (sampled) {
                // A filtered point supplies only visibility. The cosine, lobe
                // and terminator are those of this pixel, including custom graphs.
#ifdef MIRAI_HOOK_LIGHTS
                local = direct_lighting(lit, view_bias(pixel.distance), 0u, LIGHTS_EXTENSION,
                                        float2(-1.0, 0.0), pixel_rest(p, depth)) * part;
#endif
            }
            // The walk of the lights with shadows, then of a cell without a list.
            [loop]
            for (uint tree = 0u; !MIRAI_VIS_LISTED && tree < 2u; tree++) {
                bool shadowed = tree == 0u;
                if (shadowed ? !sampled || frame.light_cells.w == 0u : !crowded) continue;
                uint root = shadowed ? 0u : split;
                float total = shadowed ? open
                    : max(known, 0.0) + lights_estimate(lit.position, light_normal(lit), root);
                local += local_lighting_of(lit, total, root, LIGHT_SHARE_ALL) * (shadowed ? part : 1.0);
            }
            local += lights_each(lit, MIRAI_VIS_LISTED, false, sampled ? 0u : split, crowded ? frame.light_nodes : split, split, part, list);
            if (!MIRAI_VIS_DIRECTIONAL) local += dynamic_lights_lighting(lit, LIGHT_SHARE_ALL);
            if (reflector) {
                lambert += local;
                continue;
            }
            light += local;
        }
    }
    lambert = finite_or_zero(lambert);
    return finite_or_zero(light);
}
#endif
