#include "native.slang"
// The exposure value of a view for this frame. Metered: the geometric mean of
// what its histogram counts, each pixel of sky as a middle gray card under the
// open sky and sun (sky_card), between the darkest EXPOSURE_LOW and the
// brightest EXPOSURE_HIGH of its pixels, and none above a white card in the
// light it meters (exposure_metered), is made middle gray (a light meter of
// K = 12.5 gives EV100 = log2(L * 100 / K)) and kept to the range of the camera. The view comes to it exponentially, as in
// Unity and Godot: whatever the change, 95 % of the way in params.adaptation
// seconds when the light falls and in EXPOSURE_UP of that when it grows. The
// first frame of a view that meters something, and the first after a
// discontinuity (a camera cut, another world: params.generation), take it at
// once: a view adapts only from what it metered. Until then it is exposed for
// a middle gray card under the sun and the sky (exposure_estimate). Manual:
// the EV100 of the camera. It clears the histogram for the next frame.
#include "scene.slang"
#include "exposure.slang"
#define MIRAI_GROUP_X 128
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1
// The shares of the pixels, darkest first, between which the meter reads.
#define EXPOSURE_LOW 0.1
#define EXPOSURE_HIGH 0.9
// Stops of a white card over a middle gray one: the most any pixel counts
// over what the meter reads.
#define EXPOSURE_WHITE (-log2(MIDDLE_GRAY))
// The share of params.adaptation the view takes to come to more light.
#define EXPOSURE_UP 0.5
// Time constants in params.adaptation: exp(-3) leaves 5 % of a change.
#define EXPOSURE_SETTLE 3.0

struct Params_Block {
    uint manual;
    float ev100;        // manual
    float compensation; // EV added
    float adaptation;   // seconds to come 95 % of the way to less light; 0: at once
    float2 range;       // EV100 the meter keeps to
    float dt;
    float light_scale;  // render units per nit
    uint generation;    // of the discontinuities of the view
    float eye_depth;    // m of the water the eye is in over it (render.frame_eye_medium); 0 in the air
    uint pad0, pad1;
};
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS0, 0)]] RWStructuredBuffer<uint> histogram : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] RWStructuredBuffer<Exposure_State> state : register(MIRAI_REGISTER(u, SLOT_PASS1), space0);

groupshared uint counts[EXPOSURE_BINS];

// What a middle gray card facing up shows under the sky and the sun at the
// eye, nothing in their way but the medium the eye is in: the light the sky
// gives the scene there. A pixel of sky counts as this whichever way it looks,
// so that looking up or down in one place meters the same light.
float sky_card() {
    float3 light = sky_irradiance(float3(0.0, 1.0, 0.0));
    if (frame.sun_direction.w > 0.5) light += sun_light(frame.camera_position.xyz) * max(frame.sun_direction.y, 0.0);
    float3 eye = frame.camera_position.xyz;
    int body = params.eye_depth > 0.0 ? media_body_at(eye) : MEDIA_AIR;
    if (body >= 0) light *= exp(-params.eye_depth * media_loss_at(body, eye, true).rgb);
    return MIDDLE_GRAY * luminance(light) / params.light_scale;
}

// The EV100 of a view that has metered nothing in its generation: a middle
// gray card under the sun and the sky, or, without them, under the strongest
// light, which the light scale brings near one.
float exposure_estimate() {
    float card = sky_card();
    if (card > 0.0) return clamp(log2(card * (100.0 / 12.5)), params.range.x, params.range.y);
    return exposure_first(params.light_scale, params.range);
}

// Log2 in nits of the bin `i` of the histogram.
float exposure_bin_log(uint i) {
    return lerp(EXPOSURE_LOG_MIN, EXPOSURE_LOG_MAX, (float(i) + 0.5) / float(EXPOSURE_BINS));
}

// Log2 in nits of the card the counts meter, or false without any: the mean
// over the pixels between the shares EXPOSURE_LOW and EXPOSURE_HIGH, each
// counted at most EXPOSURE_WHITE over the mean itself. Without the image
// telling light from what glows, a glow, relative to the exposure or in nits,
// a lamp or a glint weighs no more than a white card in the light metered, and
// a whole view of one value makes it middle gray. The mean m solves
// m = (below + (m + EXPOSURE_WHITE) * above) / weight over the bins under the
// ceiling m + EXPOSURE_WHITE: one root, as the right side grows slower than m
// while any bin lies under the ceiling, found exactly at the first bin after
// which the next lies over it.
bool exposure_metered(out float metered) {
    metered = 0.0;
    float total = 0.0;
    for (uint i = 0u; i < EXPOSURE_BINS; i++) total += float(counts[i]);
    float low = total * EXPOSURE_LOW;
    float high = total * EXPOSURE_HIGH;
    float weight = high - low;
    if (!(weight > 0.0)) return false;
    float before = 0.0, under = 0.0, sum = 0.0;
    for (uint i = 0u; i < EXPOSURE_BINS; i++) {
        float count = float(counts[i]);
        float kept = clamp(before + count, low, high) - clamp(before, low, high);
        under += kept;
        sum += kept * exposure_bin_log(i);
        before += count;
        if (!(under > 0.0)) continue;
        float m = (sum + EXPOSURE_WHITE * (weight - under)) / under;
        if (i + 1u == EXPOSURE_BINS || m + EXPOSURE_WHITE < exposure_bin_log(i + 1u)) {
            metered = m;
            return true;
        }
    }
    return false;
}

// From `current` toward `target`, EV100, over dt seconds.
float exposure_adapt(float current, float target, float dt) {
    float apart = target - current;
    float time = params.adaptation * (apart > 0.0 ? EXPOSURE_UP : 1.0);
    return target - apart * exp(-EXPOSURE_SETTLE * dt / time);
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint index : SV_GroupIndex) {
    counts[index] = histogram[index];
    histogram[index] = 0u;
    GroupMemoryBarrierWithGroupSync();
    if (index != 0u) return;
    uint sky = histogram[EXPOSURE_SKY];
    histogram[EXPOSURE_SKY] = 0u;
    if (sky != 0u) {
        float nits = sky_card();
        if (nits > 0.0) counts[exposure_bin(nits)] += sky;
    }
    Exposure_State s = state[0];
    bool held = s.source == EXPOSURE_METERED && s.generation == params.generation;
    float ev100 = params.ev100;
    float target = ev100;
    uint source = EXPOSURE_METERED;
    if (params.manual == 0u) {
        float metered;
        if (exposure_metered(metered)) {
            target = clamp(metered + log2(100.0 / 12.5), params.range.x, params.range.y);
            ev100 = held && params.adaptation > 0.0 ? exposure_adapt(s.ev100, target, params.dt) : target;
        } else if (!held) {
            // Nothing to meter (a backdrop, or nothing shown) and nothing
            // metered yet: the next frame that meters takes its value at once.
            ev100 = exposure_estimate();
            target = ev100;
            source = EXPOSURE_ESTIMATED;
        } else {
            ev100 = s.ev100;
            target = ev100;
        }
    }
    s.ev100 = ev100;
    s.target = target;
    s.exposure = MIDDLE_GRAY * (100.0 / 12.5) * exp2(EXPOSURE_BIAS + params.compensation - ev100) / params.light_scale;
    s.source = source;
    s.generation = params.generation;
    state[0] = s;
}
