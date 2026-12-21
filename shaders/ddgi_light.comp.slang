#include "native.slang"
//! variant hw MIRAI_HW_RT=1
// Shade surfaces after all material programs have resumed. Both sides use
// Lambert reflectance, including the transmitted light of thin sheets.
#define MIRAI_LAMBERT_LIGHTING
#define MIRAI_POINT_LISTS
#include "probe_work.slang"
#include "light_lists.slang"

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    uint ray = id.x, slot = id.y;
    if (ray >= params.rays_per_probe || slot >= chosen[0]) return;
    uint i = slot * params.rays_per_probe + ray;
    uint action = work[i].action;
    if (action == PROBE_DONE) return;
    Probe_Hit_Words packed;
    packed.w = work[i].words;
    Probe_Hit seen = probe_hit_unpack(packed);
    float3 position = work[i].position;
    float3 arrived = work[i].arrived;
    float gate = work[i].gate;
    bool gated = gate >= 0.0;
    if (action == PROBE_LIGHT) {
        bool fixed_hit = (seen.flags & HIT_FIXED) != 0u;
        float3 albedo = fixed_hit ? work[i].albedo : seen.albedo;
        float3 through = fixed_hit ? work[i].through : seen.through;
        float3 direct = work[i].emission;
        uint sides = any(through > 0.0) ? 2u : 1u;
        [loop]
        for (uint side = 0u; side < sides; side++) {
            uint which = LIGHTS_ALL | LIGHTS_BOUNCED | (side == 0u ? 0u : LIGHTS_THROUGH);
            Shading s = shading_diffuse(position, side == 0u ? seen.normal : -seen.normal,
                                        side == 0u ? albedo : through);
            direct += direct_lighting(s, hit_bias(seen.t), params.light_budget, which);
        }
        seen.direct = direct;
        packed = probe_hit_pack(seen);
        if (work[i].at != INVALID) probe_hit_store(work[i].at, packed);
        seen = probe_hit_unpack(packed);
    }

    uint probe = chosen[1u + slot];
    float3 origin = probe_world_position(probe);
    float3 direction = probe_ray_direction(probe, ray, params.rays_per_probe);
    // The bounces of the volume itself where it hits: each update adds one.
    float3 radiance = seen.direct;
    uint sides = any(seen.through > 0.0) ? 2u : 1u;
    [loop]
    for (uint side = 0u; side < sides; side++) {
        float3 normal = side == 0u ? seen.normal : -seen.normal;
        float3 tint = side == 0u ? seen.albedo : seen.through;
        radiance += tint * sample_probes(position, normal, -arrived, seen.t);
    }
    // Keep the hit reusable when a medium moves through the ray.
    radiance *= medium_through(origin, direction, gated ? gate : seen.t);
    if (gated) radiance *= medium_through(position, -arrived, max(seen.t - gate, 0.0));
    ray_data[int2(ray, slot)] = float4(probe_light_encode(radiance), gated ? gate : seen.t);
}
