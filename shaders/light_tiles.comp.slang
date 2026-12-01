#include "native.slang"
// Of each tile of LIGHT_TILE pixels of the view, what it may read of the maps of
// the sun (sun_shown), and the rows of the local lights (light_lists.slang) that
// reach what it shows, a row a lane: of its near and of its far places where
// they are apart, a list each, of all of them in the near one where they are
// not: those whose sphere meets their box, but those every place of the tile
// faces away from, clusters
// every place of it is too near to take, and what they hold where every place
// takes them whole. Of a half with more than it takes, those that may give the
// most, and the least of what the others may (local_lights.slang). The faces of
// each keep how far they shade (light_far_at).
#include "pixel.slang"
#include "light.slang"
#define LIGHT_LISTS_SLOT SLOT_LIGHT_LISTS
#define LIGHT_LISTS_WRITES
#include "light_lists.slang"
#define MIRAI_GROUP_X 16
#define MIRAI_GROUP_Y 16
#define MIRAI_GROUP_Z 1

[[vk::binding(SLOT_PASS0, 0)]] Texture2D<float4> g_depth : register(MIRAI_REGISTER(t, SLOT_PASS0), space0);
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<float4> g_normal : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] Texture2D<float4> g_blend : register(MIRAI_REGISTER(t, SLOT_PASS2), space0); // how far the nearest of what blends is (blend_depth.frag)

#define HELD 256u
#define STEPS 64u // of the gives of the rows held, a quarter of an octave each
groupshared uint near_bits;          // of what the tile shows, the nearest and the farthest
groupshared uint far_bits;
groupshared uint low_bits[9];        // the boxes of what is nearer than between them, of the rest and of the nearest of what blends
groupshared uint high_bits[9];
groupshared uint shown[3];
groupshared float3 facing[256 / 4]; // of the waves of the group, the sum of the normals
groupshared uint waves;
groupshared uint apart_bits;         // the least cosine of a normal to their middle
groupshared uint held[2];             // of each half
groupshared uint held_rows[2u * HELD];
groupshared float held_gives[2u * HELD];
groupshared uint steps[2u * STEPS];
groupshared uint listed[2];
groupshared uint words[LIGHT_TILE_LIGHTS];

// A float as a word that orders as it does.
uint ordered(float value) {
    uint bits = asuint(value);
    return (bits & 0x80000000u) != 0u ? ~bits : bits | 0x80000000u;
}
float unordered(uint order) { return asfloat((order & 0x80000000u) != 0u ? order & 0x7fffffffu : ~order); }

uint step_of(float gives) { return uint(clamp(log2(max(gives, 1e-30)) * 4.0 + 48.0, 0.0, float(STEPS - 1u))); }
float step_gives(uint step) { return exp2((float(step) - 48.0) * 0.25); }

void hold(uint h, uint entry, float gives) {
    uint at;
    InterlockedAdd(held[h], 1u, at);
    if (at >= HELD) return;
    held_rows[h * HELD + at] = entry;
    held_gives[h * HELD + at] = gives;
}

static const float SUN_REACH = 26.0; // texels about a place its penumbra reads

// The cells of the levels of the sun what is in a box of the world may read: the
// levels the places of it take, by the width of a pixel there (sun_reaches),
// from `least` on.
void sun_mark(float3 low, float3 high, uint least) {
    float3 center = (low + high) * 0.5, half_size = (high - low) * 0.5;
    float2 at = float2(dot(center, light.sun_right.xyz), dot(center, light.sun_above.xyz));
    float2 spread = float2(dot(half_size, abs(light.sun_right.xyz)), dot(half_size, abs(light.sun_above.xyz)));
    float3 eye = frame.camera_position.xyz;
    float nearest = length(max(max(low - eye, eye - high), float3(0.0))), farthest = length(max(abs(low - eye), abs(high - eye)));
    float first = max(log2(max(view_width(nearest), 1e-6) / light.sun_right.w), 0.0), last = max(log2(max(view_width(farthest), 1e-6) / light.sun_right.w), 0.0);
    for (uint k = max(uint(first), least); k < light.quality.w; k++) {
        float texel = light.sun_right.w * float(1u << k), scale = 1.0 / (texel * light.sun_above.w);
        float2 plane = (at - light.sun_levels[k].xy) * scale + 0.5, wide = (spread + SUN_REACH * texel) * scale;
        float2 from = (plane - wide) * float(SUN_SHOWN), to = (plane + wide) * float(SUN_SHOWN);
        if (all(to >= 0.0) && all(from < float(SUN_SHOWN))) {
            uint2 a = uint2(max(from, float2(0.0))), b = uint2(min(to, float2(float(SUN_SHOWN) - 1.0)));
            uint bits = ((2u << (b.x - a.x)) - 1u) << a.x;
            for (uint y = a.y; y <= b.y; y++) {
                uint word = LIGHT_WORDS_SHOWN + k * SUN_SHOWN + y;
                if ((light_words[word] & bits) != bits) InterlockedOr(light_words[word], bits);
            }
        }
        // None of its places takes more than this.
        if (float(k) >= last && all(abs(plane - 0.5) + spread * scale < 0.5 - SUN_MARGIN - SUN_BAND)) break;
    }
}

// How far along each of its faces a row shades, with what a box of the world shows.
void far_keep(uint r, float3 low, float3 high) {
    float4 sphere = light_row_sphere(r);
    uint mask = light_row_faces(r) & 511u;
    bool one = (mask & LIGHT_ONE_FACE) != 0u;
    for (uint bits = one ? 1u : mask & 63u; bits != 0u; bits &= bits - 1u) {
        uint face = firstbitlow(bits);
        float far = min(one ? length(max(abs(low - sphere.xyz), abs(high - sphere.xyz))) : light_face_reach(face, low - sphere.xyz, high - sphere.xyz), sphere.w);
        if (far > asfloat(light_words[light_far_at(r, face)])) InterlockedMax(light_words[light_far_at(r, face)], asuint(far));
    }
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint3 id : SV_DispatchThreadID, uint lane : SV_GroupIndex) {
    if (lane < 9u) {
        low_bits[lane] = 0xffffffffu;
        high_bits[lane] = 0u;
    }
    if (lane < 3u) shown[lane] = 0u;
    if (lane < 2u * STEPS) steps[lane] = 0u;
    if (lane < LIGHT_TILE_LIGHTS) words[lane] = 0u;
    if (lane < 2u) held[lane] = listed[lane] = 0u;
    if (lane == 0u) {
        near_bits = asuint(FLT_MAX);
        far_bits = 0u;
        waves = 0u;
        apart_bits = 0xffffffffu;
    }
    GroupMemoryBarrierWithGroupSync();
    bool here = false, over = false;
    float3 normal = float3(0.0), at = float3(0.0), before = float3(0.0);
    float away = 0.0;
    if (all(id.xy < uint2(frame.resolution))) {
        float depth = g_depth.Load(int3(int2(id.xy), 0)).r, blend = light_blends() ? g_blend.Load(int3(int2(id.xy), 0)).r : 0.0;
        over = blend > 0.0;
        if (over) before = pixel_at(int2(id.xy), (float2(id.xy) + 0.5) * frame.inv_resolution, blend).position;
        if (!depth_empty(depth)) {
            here = true;
            at = pixel_at(int2(id.xy), (float2(id.xy) + 0.5) * frame.inv_resolution, depth).position;
            away = length(at - frame.camera_position.xyz);
            normal = oct_decode(g_normal.Load(int3(int2(id.xy), 0)).xy * 2.0 - 1.0);
            uint nearest = asuint(WaveActiveMin(away)), farthest = asuint(WaveActiveMax(away));
            float3 sum = WaveActiveSum(normal);
            if (WaveIsFirstLane()) {
                InterlockedMin(near_bits, nearest);
                InterlockedMax(far_bits, farthest);
                uint wave;
                InterlockedAdd(waves, 1u, wave);
                facing[min(wave, 63u)] = sum;
            }
        }
    }
    GroupMemoryBarrierWithGroupSync();
    // Between the nearest and the farthest, where they are apart.
    float nearest = asfloat(near_bits), farthest = asfloat(far_bits);
    uint own = here && farthest > 1.25 * nearest && away > sqrt(nearest * farthest) ? 1u : 0u;
    for (uint h = 0u; h < 3u; h++) {
        bool mine = h < 2u ? here && own == h : over;
        if (!WaveActiveAnyTrue(mine)) continue;
        float3 place = h < 2u ? at : before;
        float3 low = WaveActiveMin(mine ? place : float3(FLT_MAX)), high = WaveActiveMax(mine ? place : float3(-FLT_MAX));
        if (WaveIsFirstLane()) {
            for (uint axis = 0u; axis < 3u; axis++) {
                InterlockedMin(low_bits[3u * h + axis], ordered(low[axis]));
                InterlockedMax(high_bits[3u * h + axis], ordered(high[axis]));
            }
            InterlockedOr(shown[h], 1u);
        }
    }
    GroupMemoryBarrierWithGroupSync();
    float3 middle = float3(0.0);
    for (uint w = 0u; w < min(waves, 64u); w++) middle += facing[w];
    middle = normalize(middle + float3(0.0, 1e-6, 0.0));
    if (here) InterlockedMin(apart_bits, ordered(dot(normal, middle)));
    GroupMemoryBarrierWithGroupSync();
    uint tile = light_tile_at(group.xy);
    float3 lows[3], highs[3];
    float3 low = float3(FLT_MAX), high = float3(-FLT_MAX);
    [unroll] for (uint h = 0u; h < 3u; h++) {
        bool any_of = shown[h] != 0u;
        lows[h] = any_of ? float3(unordered(low_bits[3u * h]), unordered(low_bits[3u * h + 1u]), unordered(low_bits[3u * h + 2u])) : float3(FLT_MAX);
        highs[h] = any_of ? float3(unordered(high_bits[3u * h]), unordered(high_bits[3u * h + 1u]), unordered(high_bits[3u * h + 2u])) : float3(-FLT_MAX);
        if (lane == h && any_of && light.sun_right.w > 0.0) {
            sun_mark(lows[h], highs[h], 0u);
            // What lies between the eye and it, where a medium or a particle may.
            if (light_medium() && (h < 2u || (shown[0] | shown[1]) == 0u)) sun_mark(min(lows[h], frame.camera_position.xyz), max(highs[h], frame.camera_position.xyz), SUN_MEDIUM);
        }
        if (h == 2u) continue;
        low = min(low, lows[h]);
        high = max(high, highs[h]);
    }
    bool some = shown[0] + shown[1] != 0u;
    if (some) {
        float3 center = (low + high) * 0.5;
        float wide = length(high - low) * 0.5;
        float cosine = clamp(unordered(apart_bits), -1.0, 1.0), sine = sqrt(1.0 - cosine * cosine);
        uint rows = light_rows();
        if (rows > 0u && lights_meet(low, high)) {
            for (uint r = lane; r < rows; r += 256u) {
                float4 sphere = light_row_sphere(r);
                bool meets[2];
                [unroll] for (uint h = 0u; h < 2u; h++) meets[h] = shown[h] != 0u && light_row_meets(r, lows[h], highs[h]);
                if (!meets[0] && !meets[1]) continue;
                // How far in front of the plane of any of its places, past its middle, its light can be.
                float radius = asfloat(light_words[LIGHT_WORDS_ROWS + r * LIGHT_ROW_WORDS + 12u]);
                float3 to = sphere.xyz - center;
                float along = dot(to, middle), across = sqrt(max(dot(to, to) - along * along, 0.0));
                if (cosine > 0.0 && along * cosine + across * sine + wide + light_row_extent(r) < 0.0) continue;
                float4 color = light_words4(LIGHT_WORDS_ROWS + r * LIGHT_ROW_WORDS + 4u);
                [unroll] for (uint h = 0u; h < 2u; h++) {
                    if (!meets[h]) continue;
                    float3 off = max(max(lows[h] - sphere.xyz, sphere.xyz - highs[h]), float3(0.0));
                    float near2 = dot(off, off);
                    float window = saturate(1.0 - near2 * near2 / pow(sphere.w, 4.0));
                    hold(h, r, luminance(color.rgb) * color.w * window * window / max(near2, max(radius * radius, 1e-4)));
                }
            }
        }
        uint dynamic = frame.dynamic_lights.x == 0u ? 0u : min(asuint(lights[frame.dynamic_lights.x].position_range.x), frame.dynamic_lights.y);
        for (uint k = lane; k < dynamic; k += 256u) {
            float4 sphere = lights[frame.dynamic_lights.z + k].position_range;
            [unroll] for (uint h = 0u; h < 2u; h++) {
                float3 to = max(max(lows[h] - sphere.xyz, sphere.xyz - highs[h]), float3(0.0));
                if (shown[h] != 0u && dot(to, to) <= sphere.w * sphere.w) hold(h, k | LIGHT_DYNAMIC, 1e30);
            }
        }
    }
    GroupMemoryBarrierWithGroupSync();
    [unroll] for (uint h = 0u; h < 2u; h++) {
        if (held[h] > LIGHT_TILE_LIGHTS && lane < min(held[h], HELD)) InterlockedAdd(steps[h * STEPS + step_of(held_gives[h * HELD + lane])], 1u);
    }
    GroupMemoryBarrierWithGroupSync();
    uint firsts[2];
    [unroll] for (uint h = 0u; h < 2u; h++) {
        uint count = min(held[h], HELD), first = 0u;
        // The steps from the one that gives the most down that fit whole.
        if (count > LIGHT_TILE_LIGHTS) {
            uint sum = 0u;
            first = STEPS;
            while (first > 0u && sum + steps[h * STEPS + first - 1u] <= LIGHT_TILE_LIGHTS) {
                first--;
                sum += steps[h * STEPS + first];
            }
            first = min(first, STEPS - 1u);
        }
        firsts[h] = first;
        if (lane >= count || count > LIGHT_TILE_LIGHTS && step_of(held_gives[h * HELD + lane]) < first) continue;
        uint entry = held_rows[h * HELD + lane], at;
        InterlockedAdd(listed[h], 1u, at);
        if (at < LIGHT_TILE_LIGHTS) InterlockedOr(words[(h * LIGHT_TILE_LIGHTS + at) >> 1u], entry << ((at & 1u) * 16u));
        if ((entry & LIGHT_DYNAMIC) == 0u) far_keep(entry, lows[h], highs[h]);
    }
    GroupMemoryBarrierWithGroupSync();
    const uint WORDS = LIGHT_TILE_LIGHTS / 2u;
    if (lane < LIGHT_TILE_LIGHTS) light_words[light_half_at(tile, lane / WORDS) + 1u + lane % WORDS] = words[lane];
    // Past the farthest where they are not apart: the half there lists nothing.
    if (lane == 0u) light_words[tile] = asuint(farthest > 1.25 * nearest ? sqrt(nearest * farthest) : 1.25 * farthest);
    if (lane < 2u) light_words[light_half_at(tile, lane)] = min(listed[lane], LIGHT_TILE_LIGHTS) | (firsts[lane] > 0u ? half_bits(step_gives(firsts[lane])) << 16u : 0u);
}
