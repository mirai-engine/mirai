#include "native.slang"
// The light of what surrounds the eye (around.slang, render/around.odin).
// take: a face as the resolve left it, into its square. Without a variant, the
// light of each texel of the faces drawn this frame: of the sun and the sky, as
// much as their maps let through, of the local lights, and of what surrounds
// it, as the frame before left its mean. half: a smaller level of the atlas
// from the one before. mean: the light of all of it, and how it leans.
//! variant take MIRAI_AROUND_TAKE=1
//! variant half MIRAI_AROUND_HALF=1
//! variant mean MIRAI_AROUND_MEAN=1
#define MIRAI_AROUND_WRITES
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1
struct Params_Block { uint level; uint face; uint pad0; uint pad1; };
#ifdef MIRAI_AROUND_TAKE
#define GBUFFER_ALBEDO SLOT_PASS0
#define GBUFFER_NORMAL SLOT_PASS1
#define GBUFFER_SURFACE SLOT_PASS2
#include "gbuffer.slang"
#include "around.slang"
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS3, 0)]] Texture2D<float4> g_depth : register(MIRAI_REGISTER(t, SLOT_PASS3), space0);
[[vk::binding(SLOT_PASS4, 0)]] Texture2D<float4> image : register(MIRAI_REGISTER(t, SLOT_PASS4), space0);
[[vk::binding(SLOT_PASS5, 0)]] [[vk::image_format("rgba8")]] RWTexture2D<float4> colors : register(MIRAI_REGISTER(u, SLOT_PASS5), space0);      // what of the light it sends, as square roots, and in alpha the share of it from its front
[[vk::binding(SLOT_PASS6, 0)]] [[vk::image_format("rg16")]] RWTexture2D<float2> normals : register(MIRAI_REGISTER(u, SLOT_PASS6), space0);
[[vk::binding(SLOT_PASS7, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> emissions : register(MIRAI_REGISTER(u, SLOT_PASS7), space0); // alpha 1: it sends nothing else
[[vk::binding(SLOT_PASS8, 0)]] [[vk::image_format("r16f")]] RWTexture2D<float> nearness : register(MIRAI_REGISTER(u, SLOT_PASS8), space0);

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    if (any(id.xy >= AROUND_SIDE)) return;
    int2 p = int2(id.xy);
    uint2 to = id.xy + uint2(params.face % AROUND_FACES.x, params.face / AROUND_FACES.x) * AROUND_SIDE;
    float depth = g_depth.Load(int3(p, 0)).r;
    if (depth_empty(depth)) {
        nearness[to] = 0.0;
        return;
    }
    Gbuffer_Pixel g = gbuffer_read(p);
    float through = (g.bits & MATERIAL_LAYER_DIFFUSE_TRANSMISSION) != 0u ? g.layers.diffuse_transmission : 0.0;
    // What of its specular lobe a rough place sends goes with its color.
    colors[to] = float4(sqrt(saturate(g.base_color * (1.0 - g.metallic) + g.f0)), 1.0 - 0.5 * saturate(through));
    normals[to] = gbuffer_normal_pack(g.normal);
    emissions[to] = float4(image.Load(int3(p, 0)).rgb, (g.bits & MATERIAL_LAYER_UNLIT) != 0u ? 1.0 : 0.0);
    nearness[to] = 1.0 / max(length(around_direction(to, 0u)) * depth_distance(depth), 1e-3);
}
#else
#include "gbuffer.slang"
#include "light.slang"
#include "local_lights.slang"
#include "around.slang"
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS0, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> atlas : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);
#ifdef MIRAI_AROUND_HALF
[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    uint level = params.level;
    if (any(id.xy >= AROUND_FACES * (AROUND_SIDE >> level))) return;
    float4 sum = float4(0.0);
    for (uint i = 0u; i < 4u; i++) sum += atlas[around_corner(level - 1u) + id.xy * 2u + uint2(i & 1u, i >> 1u)];
    atlas[around_corner(level) + id.xy] = sum * 0.25;
}
#elif defined(MIRAI_AROUND_MEAN)
static const uint MEAN_LEVEL = 3u;
[[vk::binding(SLOT_PASS1, 0)]] RWStructuredBuffer<float4> rows : register(MIRAI_REGISTER(u, SLOT_PASS1), space0); // light.slang, sky_light_rows
[[vk::binding(SLOT_PASS2, 0)]] Texture2D<float4> colors : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS3, 0)]] Texture2D<float> nearness : register(MIRAI_REGISTER(t, SLOT_PASS3), space0);
static const float4 GROUND_NONE = float4(0.18, 0.18, 0.18, 1.0) * 0.02; // the color of what is below where nothing is, and how much it counts
groupshared float4x4 parts[64];
groupshared float4 grounds[64];

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint local : SV_GroupIndex) {
    uint2 size = AROUND_FACES * (AROUND_SIDE >> MEAN_LEVEL);
    float4x4 part = (float4x4)0;
    float4 ground = float4(0.0);
    for (uint i = local; i < size.x * size.y; i += 64u) {
        uint2 texel = uint2(i % size.x, i / size.x);
        float3 d = around_direction(texel, MEAN_LEVEL);
        float long = length(d);
        float side = 2.0 / float(AROUND_SIDE >> MEAN_LEVEL);
        float angle = side * side / (long * long * long) / PI; // of the sphere it covers, over pi
        float4 c = atlas[around_corner(MEAN_LEVEL) + texel] * angle;
        float4 lean = float4(0.25, 0.5 * d / long);
        part += float4x4(c.r * lean, c.g * lean, c.b * lean, c.a * lean);
        int3 middle = int3(int2(texel << MEAN_LEVEL) + int(1u << (MEAN_LEVEL - 1u)), 0);
        float4 below = colors.Load(middle);
        if (nearness.Load(middle) > 0.0) ground += float4(below.rgb * below.rgb, 1.0) * (angle * saturate(-d.y / long));
    }
    parts[local] = part;
    grounds[local] = ground;
    GroupMemoryBarrierWithGroupSync();
    if (local != 0u) return;
    for (uint j = 1u; j < 64u; j++) {
        part += parts[j];
        ground += grounds[j];
    }
    ground += GROUND_NONE;
    rows[SKY_LIGHT_GROUND] = float4(ground.rgb / ground.a, 0.0);
    for (uint k = 0u; k < 4u; k++) rows[SKY_LIGHT_AROUND + k] = part[k];
}
#else
[[vk::binding(SLOT_PASS1, 0)]] Texture2D<float4> colors : register(MIRAI_REGISTER(t, SLOT_PASS1), space0);
[[vk::binding(SLOT_PASS2, 0)]] Texture2D<float4> normals : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS3, 0)]] Texture2D<float4> emissions : register(MIRAI_REGISTER(t, SLOT_PASS3), space0);
[[vk::binding(SLOT_PASS4, 0)]] Texture2D<float> nearness : register(MIRAI_REGISTER(t, SLOT_PASS4), space0);
static const uint AROUND_SUN = 4u;   // the finest level of the sun it reads: those hold its casters whichever way the view looks (SUN_WHOLE of cull.slang)
static const uint AROUND_ROWS = 64u;     // of the local lights a texel takes

// What the local lights give a surface of that normal, as the white Lambert surface they light.
float3 local_gives(float3 world, float3 n) {
    float3 sum = float3(0.0);
    uint groups = light_groups(), rows = light_rows(), taken = 0u;
    for (uint g = 0u; g < groups && taken < AROUND_ROWS; g++) {
        float4 sphere = light_group_sphere(g);
        float3 to = sphere.xyz - world;
        if (dot(to, to) >= sphere.w * sphere.w) continue;
        uint end = min((g + 1u) * LIGHT_GROUP, rows);
        for (uint r = g * LIGHT_GROUP; r < end && taken < AROUND_ROWS; r++) {
            float4 reach = light_row_sphere(r);
            float3 away = reach.xyz - world;
            if (dot(away, away) >= reach.w * reach.w || dot(away, n) <= 0.0) continue;
            Light_Row row = light_row(r);
            float share = light_row_share(row, world) * f16tof32(row.fades & 0xffffu);
            if (!(share > 0.0)) continue;
            taken++;
            float3 direction;
            float distance;
            float3 sent = light_contribution(row.light, world, n, direction, distance) * (share * light_shares(row.light).x);
            if (!(luminance(sent) > 0.0)) continue;
            float shaded = f16tof32(row.fades >> 16u);
            sum += sent * (shaded > 0.0 ? lerp(1.0, light_shadow(r, row, world, n, 0.0, 0.0), shaded) : 1.0);
        }
    }
    return sum;
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    if (any(id.xy >= AROUND_SIDE)) return;
    uint2 texel = id.xy + uint2(params.face % AROUND_FACES.x, params.face / AROUND_FACES.x) * AROUND_SIDE;
    float near = nearness.Load(int3(int2(texel), 0));
    if (near <= 0.0) {
        atlas[texel] = float4(0.0);
        return;
    }
    float3 d = normalize(around_direction(texel, 0u));
    float away = 1.0 / near;
    float3 world = light.around_eyes[params.face >> 1u].xyz + d * away;
    float4 emission = emissions.Load(int3(int2(texel), 0));
    float3 sent = emission.rgb;
    if (emission.a <= 0.5) {
        float4 color = colors.Load(int3(int2(texel), 0));
        float3 n = gbuffer_normal_unpack(normals.Load(int3(int2(texel), 0)).xy);
        if (dot(n, d) > 0.0) n = -n;
        float3 lit = local_gives(world, n);
        if (frame.sun_direction.w > 0.5) {
            float facing = dot(n, light.sun.xyz);
            float3 side = facing < 0.0 ? -n : n;
            lit += sun_at_eye() * ((saturate(facing) * color.a + saturate(-facing) * (1.0 - color.a)) * sun_reaches(world, side, 0.0, false, AROUND_SUN) * frame.sun_shares.x);
        }
        float open = sky_open(world, n, away);
        lit += lerp(sky_gives(-n), sky_gives(n), color.a) * open;
        lit += around_gives(n) * ((1.0 - open) * frame.indirect) + ground_gives(n, open, 1.0);
        sent += color.rgb * color.rgb * lit;
    }
    atlas[texel] = float4(finite_or_zero(sent), 1.0);
}
#endif
#endif
