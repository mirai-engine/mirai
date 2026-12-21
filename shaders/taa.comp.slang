#include "native.slang"
// Temporal anti-aliasing and upscaling (TAAU). Each output pixel reconstructs
// the current frame from the jittered render-resolution samples around it
// (Gaussian-weighted), reprojects the output-resolution history with an
// anti-ringed Catmull-Rom filter in luminance-compressed space and clips it to
// the YCoCg neighborhood box. Blending happens in a luminance-compressed space
// of exposed light so outliers bright on screen do not ghost, whatever the
// light scale; the history stays in render units, with the depth of each pixel
// in its alpha: where it shows something nearer than everything around the
// pixel now, and wider than a pixel, what stood in front moved away, and the
// pixel starts again from this frame.
//
// History accumulation transitions smoothly with screen-space motion speed: a
// still pixel averages up to TAA_STILL_FRAMES (four rounds of the sixteen
// jitter points), while faster motion tapers the frame cap down to keep
// translating surfaces crisp, with contrast-adaptive sharpening offsetting
// subpixel resampling blur on mid-contrast detail. High-contrast flickering
// edges whose history remains inside the local neighborhood damp their blend
// rate so thin foliage and shadow borders stay stable while moving. A pixel
// whose shadow changed because its caster moved (direct_marks) suppresses
// extra accumulation so moving shadows leave no trail.
#include "scene.slang"
#include "grid.slang"
#include "pixel.slang"
#include "gbuffer.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

struct Params_Block {
    float history_valid;
    float feedback;      // base weight of the current frame at full sample coverage
    float clip_gamma;    // base variance box size in standard deviations
    float reactive;      // 1: reactive holds where the Blend stage drew this frame
    float shadows;       // 1: direct_marks holds the marks of the direct light of this frame
    uint glass;          // the nearest glass layer was drawn this frame
    uint composed;       // at least one transparent surface in the view
    float pad2;
};
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS0, 0)]] Texture2D<float4> current_color : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<float4> g_motion : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] Texture2D<float4> g_depth : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS3, 0)]] Texture2D<float4> history : register(MIRAI_REGISTER(t, SLOT_PASS3), space0);
[[vk::binding(SLOT_PASS4, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> out_color : register(MIRAI_REGISTER(u, SLOT_PASS4), space0);
// The share of each render pixel the Blend stage covered: it moves with no motion vectors, so the history keeps less of it.
[[vk::binding(SLOT_PASS5, 0)]] Texture2D<float4> reactive : register(MIRAI_REGISTER(t, SLOT_PASS5), space0);
// The frames the history of each pixel holds: of the last frame, and of this one.
[[vk::binding(SLOT_PASS6, 0)]] Texture2D<float> previous_frames : register(MIRAI_REGISTER(t, SLOT_PASS6), space0);
[[vk::binding(SLOT_PASS7, 0)]] [[vk::image_format("r16f")]] RWTexture2D<float> out_frames : register(MIRAI_REGISTER(u, SLOT_PASS7), space0);
// 1 where a sample of the direct light of the pixel met what changed.
[[vk::binding(SLOT_PASS8, 0)]] Texture2D<float4> direct_marks : register(MIRAI_REGISTER(t, SLOT_PASS8), space0);
[[vk::binding(SLOT_DIRECT_BLOCKERS, 0)]] Texture2D<float4> composition : register(MIRAI_REGISTER(t, SLOT_DIRECT_BLOCKERS), space0);
[[vk::binding(SLOT_GLASS_DEPTH, 0)]] Texture2D<float4> glass_depth : register(MIRAI_REGISTER(t, SLOT_GLASS_DEPTH), space0);

// Output-pixel speed range over which accumulation transitions from still to fast motion.
static const float TAA_MOTION_START = 0.02;
static const float TAA_MOTION_END = 3.0;
static const float TAA_STILL_FRAMES = 64.0;
// Frame cap raised smoothly for in-box high-contrast edges that flicker while moving.
static const float TAA_FLICKER_FRAMES = 28.0;
// Variance box size a still pixel widens to as its history fills (TAA_STILL_WIDEN frames),
// preventing jitter-induced clipping jumps on sharp subpixel edges.
static const float TAA_STILL_GAMMA = 3.0;
static const float TAA_STILL_WIDEN = 16.0;
// Maximum negative neighbor weight for contrast-adaptive sharpening during motion.
static const float TAA_SHARPEN = 0.14;

float3 compress(float3 c) { c = max(c, float3(0.0)) * frame.exposure; return c / (1.0 + luminance(c)); }
float3 expand(float3 c) { return c / (max(1.0 - luminance(c), 1e-4) * frame.exposure); }

// Five bilinear taps approximating a 4x4 Catmull-Rom filter in compressed space,
// clamped to the local tap range to prevent dark and bright ringing halos.
float3 sample_catmull_rom(float2 uv, float2 size, out float2 past) {
    float2 position = uv * size;
    float2 center = floor(position - 0.5) + 0.5;
    float2 f = position - center;
    float2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f));
    float2 w1 = 1.0 + f * f * (-2.5 + 1.5 * f);
    float2 w2 = f * (0.5 + f * (2.0 - 1.5 * f));
    float2 w3 = f * f * (-0.5 + 0.5 * f);
    float2 w12 = w1 + w2;
    float2 half_texel = 0.5 / size;
    float2 tc12 = clamp((center + w2 / w12) / size, half_texel, 1.0 - half_texel);
    float2 tc0 = clamp((center - 1.0) / size, half_texel, 1.0 - half_texel);
    float2 tc3 = clamp((center + 2.0) / size, half_texel, 1.0 - half_texel);
    float3 s0 = compress(history.SampleLevel(linear_sampler, float2(tc12.x, tc0.y), 0.0).rgb);
    float3 s1 = compress(history.SampleLevel(linear_sampler, float2(tc0.x, tc12.y), 0.0).rgb);
    float3 s2 = compress(history.SampleLevel(linear_sampler, float2(tc12.x, tc12.y), 0.0).rgb);
    float3 s3 = compress(history.SampleLevel(linear_sampler, float2(tc3.x, tc12.y), 0.0).rgb);
    float3 s4 = compress(history.SampleLevel(linear_sampler, float2(tc12.x, tc3.y), 0.0).rgb);
    float k0 = w12.x * w0.y;
    float k1 = w0.x * w12.y;
    float k2 = w12.x * w12.y;
    float k3 = w3.x * w12.y;
    float k4 = w12.x * w3.y;
    float3 filtered = (s0 * k0 + s1 * k1 + s2 * k2 + s3 * k3 + s4 * k4) / (k0 + k1 + k2 + k3 + k4);
    float3 tap_min = min(min(min(s0, s1), min(s3, s4)), s2);
    float3 tap_max = max(max(max(s0, s1), max(s3, s4)), s2);
    past = float2(to_ycocg(tap_min).x, to_ycocg(tap_max).x);
    return clamp(filtered, tap_min, tap_max);
}

float3 clip_to_box(float3 history_value, float3 box_min, float3 box_max) {
    float3 center = 0.5 * (box_max + box_min);
    float3 extent = 0.5 * (box_max - box_min) + 1e-5;
    float3 offset = history_value - center;
    float3 units = abs(offset / extent);
    float largest = max(units.x, max(units.y, units.z));
    return largest > 1.0 ? center + offset / largest : history_value;
}

// The samples about the pixels of a group, read once for all of them: their
// colors compressed and their depth. The output is never smaller than the
// render grid, so the samples nearest the pixels of a group span at most as
// many as the group has pixels across, and one more on each side.
static const int TAA_HELD = int(MIRAI_GROUP_X) + 2;
groupshared float4 held_samples[TAA_HELD * TAA_HELD];
// Keep signed depth with motion for the winning sample. The nine taps only compare distances.
groupshared float4 held_motion[TAA_HELD * TAA_HELD];

#include "temporal.slang"

float3 temporal_motion(int3 q, inout float depth) {
    if (params.glass != 0u) {
        float sheet;
        float2 motion;
        if (temporal_sheet(q, sheet, motion)) {
            depth = sheet;
            return float3(motion, 1.0);
        }
    }
    return float3(g_motion.Load(q).rg, 0.0);
}

// Continuous position of an output pixel in the render grid. The jittered
// projection moves content by +jitter, so sample i shows the unjittered point
// i + 0.5 - jitter.
float2 render_place(int2 p, int2 out_size) { return (float2(p) + 0.5) / float2(out_size) * frame.resolution - 0.5 + frame.jitter.xy; }

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 dispatch_id : SV_DispatchThreadID, uint3 group : SV_GroupID, uint lane : SV_GroupIndex) {
    int2 p = int2(dispatch_id.xy);
    int2 out_size = texture_size(out_color);
    int2 in_size = int2(frame.resolution);
    int2 first = int2(floor(render_place(int2(group.xy) * int2(MIRAI_GROUP_X, MIRAI_GROUP_Y), out_size) + 0.5)) - 1;
    for (int i = int(lane); i < TAA_HELD * TAA_HELD; i += int(MIRAI_GROUP_X * MIRAI_GROUP_Y)) {
        int3 q = int3(clamp(first + int2(i % TAA_HELD, i / TAA_HELD), int2(0), in_size - 1), 0);
        float depth = g_depth.Load(q).r;
        float3 motion = temporal_motion(q, depth);
        held_motion[i] = float4(motion, depth);
        float distance = depth_empty(depth) ? 1e29 : depth_distance(depth);
        held_samples[i] = float4(compress(current_color.Load(q).rgb), distance);
    }
    GroupMemoryBarrierWithGroupSync();
    if (any(((p) >= (out_size)))) return;
    float2 uv = (float2(p) + 0.5) / float2(out_size);
    float2 ip = render_place(p, out_size);
    int2 base = int2(floor(ip + 0.5));
    int2 from = clamp(base - first, int2(1), int2(TAA_HELD - 2));
    float3 sum = float3(0.0);
    float weight_sum = 0.0;
    float peak = 0.0;
    float3 m1 = float3(0.0), m2 = float3(0.0);
    float3 y_min_3x3 = float3(1e30), y_max_3x3 = float3(-1e30);
    float3 y_min_cross = float3(1e30), y_max_cross = float3(-1e30);
    float3 cardinal_sum = float3(0.0);
    float cardinal_luma_min = 1e30;
    float cardinal_luma_max = 0.0;
    float closest = 1e30;
    int middle = from.y * TAA_HELD + from.x;
    int nearest = middle;
    for (int dy = -1; dy <= 1; dy++) {
        for (int dx = -1; dx <= 1; dx++) {
            int2 q = clamp(base + int2(dx, dy), int2(0), in_size - 1);
            int slot = middle + dy * TAA_HELD + dx;
            float4 taken = held_samples[slot];
            float3 c = taken.rgb;
            float2 d = float2(q) - ip;
            float w = exp(-2.29 * dot(d, d));
            sum += c * w;
            weight_sum += w;
            peak = max(peak, w);
            float3 y = to_ycocg(c);
            m1 += y;
            m2 += y * y;
            y_min_3x3 = min(y_min_3x3, y);
            y_max_3x3 = max(y_max_3x3, y);
            int manhattan = abs(dx) + abs(dy);
            if (manhattan <= 1) {
                y_min_cross = min(y_min_cross, y);
                y_max_cross = max(y_max_cross, y);
            }
            if (taken.a < closest) { closest = taken.a; nearest = slot; }
            if (manhattan == 1) {
                cardinal_sum += c;
                float l = luminance(c);
                cardinal_luma_min = min(cardinal_luma_min, l);
                cardinal_luma_max = max(cardinal_luma_max, l);
            }
        }
    }
    float3 current = sum / max(weight_sum, 1e-6);
    float3 result = current;
    float2 motion = held_motion[nearest].xy;
    float2 previous_uv = uv + motion;
    // Empty G-buffer samples have no object motion. The reference plane has a
    // finite world position, so reproject it with the previous camera instead
    // of retaining lines at their old screen position during translation.
    if (closest >= 1e28) {
        float3 point;
        float distance;
        if (ground_grid_point(uv + frame.jitter.xy * frame.inv_resolution, point, distance)) {
            float4 previous_clip = view_clip_previous(point);
            previous_uv = previous_clip.w > 1e-4 ? previous_clip.xy / previous_clip.w * float2(0.5, -0.5) + 0.5 : float2(-1.0);
        }
    }
    bool inside = all(((previous_uv) >= (float2(0.0)))) && all(((previous_uv) <= (float2(1.0))));
    // The depth the history holds: that of the sample at the pixel, 0 for
    // nothing drawn; half floats end at 65504. It is compared with the nearest
    // of the samples around, so that the jitter of a still edge rejects nothing.
    // A pixel that follows a nearer neighbour which moves another way takes the
    // history of that neighbour, and its depth with it: it starts again once the
    // neighbour is gone.
    int2 at = clamp(base, int2(0), in_size - 1);
    float3 own = held_motion[middle].xyz;
    float2 own_motion = own.xy;
    bool follows = dot((motion - own_motion) * float2(out_size), (motion - own_motion) * float2(out_size)) > 0.25;
    float held = follows ? closest : held_samples[middle].a;
    float seen = held >= 1e28 ? 0.0 : min(held, 6e4);
    float frames = 1.0;
    if (params.history_valid > 0.5 && inside) {
        float2 moved = motion * float2(out_size);
        float speed = length(moved);
        float motion_t = smoothstep(TAA_MOTION_START, TAA_MOTION_END, speed);
        bool shadow_changed = params.shadows > 0.5 && direct_marks.Load(int3(min(at, texture_size(direct_marks, 0) - 1), 0)).r >= 0.5;
        float stillness = shadow_changed ? 0.0 : (1.0 - motion_t);
        float clamp_tight = shadow_changed ? 1.0 : motion_t;

        float before_frames = max(previous_frames.SampleLevel(linear_sampler, previous_uv, 0.0), 0.0);
        float gamma = lerp(params.clip_gamma, TAA_STILL_GAMMA, stillness * saturate(before_frames / TAA_STILL_WIDEN));
        float3 mean = m1 / 9.0;
        float3 sigma = sqrt(max(m2 / 9.0 - mean * mean, float3(0.0)));
        float3 var_min = mean - gamma * sigma;
        float3 var_max = mean + gamma * sigma;
        float3 round_min = 0.5 * (y_min_3x3 + y_min_cross);
        float3 round_max = 0.5 * (y_max_3x3 + y_max_cross);
        float3 bound_min = lerp(y_min_3x3, round_min, clamp_tight);
        float3 bound_max = lerp(y_max_3x3, round_max, clamp_tight);
        float3 tight_min = min(max(var_min, bound_min), bound_max);
        float3 tight_max = max(min(var_max, bound_max), tight_min);
        float3 box_min = lerp(var_min, tight_min, clamp_tight);
        float3 box_max = lerp(var_max, tight_max, clamp_tight);

        float2 past;
        float3 previous_raw = sample_catmull_rom(previous_uv, float2(out_size), past);
        float3 prev_ycocg = to_ycocg(previous_raw);
        float3 clipped_ycocg = clip_to_box(prev_ycocg, box_min, box_max);
        float3 previous = from_ycocg(clipped_ycocg);

        // Confidence that reprojected history matches the current neighborhood.
        float clip_dist = length(prev_ycocg - clipped_ycocg) / max(length(sigma) + 0.02, 0.02);
        float in_box = exp(-2.0 * clip_dist * clip_dist);
        before_frames *= lerp(1.0, lerp(0.2, 1.0, in_box), motion_t);

        // Dampen temporal flicker on high-contrast moving edges whose history
        // stays consistent with the neighborhood (foliage, static shadow borders).
        float cur_luma = to_ycocg(current).x;
        float prev_luma = clipped_ycocg.x;
        float luma_diff = abs(cur_luma - prev_luma) / max(max(cur_luma, prev_luma), 0.05);
        float flicker_damp = smoothstep(0.08, 0.55, luma_diff) * in_box * (shadow_changed ? 0.0 : 1.0);

        float base_feedback = max(params.feedback, 1e-4);
        float fast_feedback = max(base_feedback * 1.5, 0.15);
        float target_frames = 1.0 / lerp(1.0 / TAA_STILL_FRAMES, fast_feedback, motion_t);
        if (shadow_changed) target_frames = min(target_frames, 1.0 / base_feedback);
        float max_frames = max(target_frames, lerp(target_frames, TAA_FLICKER_FRAMES, flicker_damp));

        // Upscaling: output pixels far from any new sample keep more history.
        frames = min(before_frames + 1.0, max_frames);
        float alpha = clamp(peak / max(frames, 1.0), 0.01, 1.0);
        // Reject only a luma gap unsupported by any of the five history taps.
        // RGB extrema give conservative bounds even across a hue change.
        float gap = max(y_min_3x3.x - past.y, past.x - y_max_3x3.x);
        float outside = max(y_min_3x3.x - prev_luma, prev_luma - y_max_3x3.x);
        alpha = max(alpha, saturate((min(gap, outside) - 0.02) / max(abs(cur_luma - prev_luma), 0.05)));

        float reactive_weight = params.reactive > 0.5 ? saturate(reactive.Load(int3(at, 0)).r) : 0.0;
        // Moving waves and changing reflections can disagree even when the
        // reprojection is exact. Respond only where history leaves the box.
        float covered = params.composed != 0u ? composition.Load(int3(at, 0)).r : 0.0;
        reactive_weight = max(reactive_weight, 0.5 * max(own.z, covered) * (1.0 - in_box));
        if (reactive_weight > 0.0) alpha = max(alpha, 0.85 * reactive_weight);

        bool disoccluded = false;
        // A negative depth remembers one missed observation of a thin surface.
        // Only a measured depth can vouch for a neighbor or start another such hold.
        float observed = history.SampleLevel(point_sampler, previous_uv, 0.0).a;
        float kept = abs(observed);
        if (kept > 0.0) {
            // How deep what is seen now was for the previous camera.
            float before = 1e30;
            if (closest < 1e28) {
                int2 offset = int2(nearest % TAA_HELD, nearest / TAA_HELD);
                int2 closest_pixel = clamp(first + offset, int2(0), in_size - 1);
                float closest_depth = held_motion[nearest].w;
                float2 depth_uv = (float2(closest_pixel) + 0.5) * frame.inv_resolution;
                before = previous_depth(closest_pixel, closest_depth, pixel_at(closest_pixel, depth_uv, closest_depth).position);
            }
            float limit = 0.9 * before;
            if (kept < limit) {
                // What stood in front was wider than a pixel both ways. A wire
                // thinner than that, which the samples of this frame missed, is
                // still there: the history is all that holds it.
                // At fractional scales two adjacent outputs can share one input sample.
                float2 step = ceil(float2(out_size) / frame.resolution) / float2(out_size);
                float left = history.SampleLevel(point_sampler, previous_uv - float2(step.x, 0.0), 0.0).a;
                float right = history.SampleLevel(point_sampler, previous_uv + float2(step.x, 0.0), 0.0).a;
                float up = history.SampleLevel(point_sampler, previous_uv - float2(0.0, step.y), 0.0).a;
                float down = history.SampleLevel(point_sampler, previous_uv + float2(0.0, step.y), 0.0).a;
                bool across = (left > 0.0 && left < limit) || (right > 0.0 && right < limit);
                bool along = (up > 0.0 && up < limit) || (down > 0.0 && down < limit);
                if (across && along) {
                    alpha = 1.0;
                    disoccluded = true;
                } else if (any(out_size > in_size) && stillness == 1.0 &&
                           !follows && reactive_weight == 0.0) {
                    // A flat background gives a missed wire a zero-width color box.
                    // Keep blending the fresh sample. A third miss clips as usual.
                    previous = previous_raw;
                    if (observed > 0.0) seen = -kept;
                }
            }
        }

        // Subtle contrast-adaptive sharpening of fresh samples during motion,
        // suppressed on high-contrast edges, flickering borders, reactive pixels,
        // shadow-change marks, and disocclusions.
        float3 c_center = held_samples[middle].rgb;
        float l_center = luminance(c_center);
        float l_min = min(l_center, cardinal_luma_min);
        float l_max = max(l_center, cardinal_luma_max);
        float cas_amp = sqrt(saturate(min(l_min, 1.0 - l_max) / max(l_max, 1e-4)));
        float edge_guard = 1.0 - smoothstep(0.25, 0.65, l_max - l_min);
        float sharpen_mask = motion_t * edge_guard * (1.0 - flicker_damp) * (1.0 - reactive_weight) * (shadow_changed || disoccluded ? 0.0 : 1.0);
        float cas_w = -cas_amp * TAA_SHARPEN * sharpen_mask;
        float3 c_sharp = (c_center + cas_w * cardinal_sum) / max(1.0 + 4.0 * cas_w, 0.25);
        float3 sharpened_current = max(current + (c_sharp - c_center), float3(0.0));
        float l_sharp = luminance(sharpened_current);
        float l_cap = max(luminance(current), l_max);
        if (l_sharp > l_cap && l_sharp > 1e-5) {
            sharpened_current *= min(l_sharp, 0.5 * (l_cap + 1.0)) / l_sharp;
        }

        result = lerp(previous, sharpened_current, alpha);
        frames = min(frames, 1.0 / alpha);
    }
    out_color[p] = float4(finite_or_zero(expand(result)), seen);
    out_frames[p] = frames;
}
