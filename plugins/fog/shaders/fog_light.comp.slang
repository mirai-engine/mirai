#include "native.slang"
// The light the fog of each cell of the view turns toward the eye per metre, and
// how much of what crosses it it stops (fog.fog_record): the volumes of fog
// there, lit at two depths of its slice by the sun through its maps, by what is
// around and by the local lights of its cluster (media.slang). The same in every
// frame, with nothing of those before.
#include "media.slang"
#define FOG_VOLUMES_SLOT SLOT_PASS1
#include "fog_volumes.slang"
#define MIRAI_GROUP_X 8
#define MIRAI_GROUP_Y 8
#define MIRAI_GROUP_Z 1

[[vk::binding(SLOT_PASS0, 0)]] [[vk::image_format("rgba16f")]] RWTexture3D<float4> fog_light : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);

// The media of the volumes at a point, without what dry boxes take out (taken,
// fog_dry_at), for a cell footprint metres across: rgb what they scatter in a
// metre, a what they stop. sun_only, what of it the volumes the sun alone lights
// scatter; glow, what it gives off on its own in a metre; g, their anisotropy.
float4 fog_medium(float3 position, float taken, float footprint, out float3 sun_only, out float3 glow, out float g) {
    float4 sum = float4(0.0), given = float4(0.0);
    float turned = 0.0;
    sun_only = float3(0.0);
    for (uint i = 0u; i < fog.cells.w; i++) {
        Fog_Volume v = fog_volumes[i];
        if (fog_taken(v, taken)) continue;
        Fog_Outlines outlines;
        float w = volume_weight(v.volume, position, outlines) * fog_start_share(v, position, footprint);
        if (!(w > 0.0)) continue;
        float4 medium = v.medium * exp(-v.params.z * max(position.y - v.params.w, 0.0)) * fog_wisps(v, position, footprint);
        float t = v.params.y * luminance(medium.rgb);
        if (fog_carve(v, FOG_CARVE_SUN_ONLY)) {
            // A medium the sun alone lights adds to what is there. One whose glass takes what it stops of
            // the view sends its light dimmed by its way to the eye in it and stops nothing, but where the
            // eye is in it and looks through no glass.
            float seen = 1.0;
            if (fog_carve(v, FOG_CARVE_GLASS) && !(fog_volume_share(v, frame.camera_position.xyz) > 0.0)) {
                float3 toward = frame.camera_position.xyz - position;
                float to_eye = length(toward);
                seen = exp(-medium.a * min(fog_volume_exit(v, position, toward / max(to_eye, 1e-6)), to_eye));
            } else {
                sum.a += medium.a * w;
            }
            sun_only += medium.rgb * (w * seen);
            turned += t * w;
            continue;
        }
        sum = volume_mix(sum, medium, w, v.volume);
        given = volume_mix(given, float4(v.glow.rgb * medium.a, 0.0), w, v.volume);
        turned = v.volume.kind.y != 0u ? turned + t * w : lerp(turned, t, w);
    }
    g = turned / max(luminance(sum.rgb + sun_only), 1e-8);
    glow = given.rgb;
    return sum;
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID) {
    if (any(id >= fog.cells.xyz)) return;
    float2 uv = (float2(id.xy) + 0.5) / float2(fog.cells.xy);
    float3 lit = float3(0.0);
    float stops = 0.0;
    for (uint s = 0u; s < 2u; s++) {
        float depth = fog_depth(float(id.z) + 0.25 + 0.5 * float(s));
        float3 world = view_origin(uv) + view_ray(uv) * depth;
        float footprint = length(frame.ray_dv.xyz) * depth / float(fog.cells.y);
        float taken = fog_dry_at(world);
        float3 sun_only, glow;
        float g;
        float4 medium = fog_medium(world, taken, footprint, sun_only, glow, g);
        if (!(medium.a > 1e-7) && !any(sun_only > 0.0)) continue;
        float3 eye_ray = normalize(world - frame.camera_position.xyz);
        float3 sun = media_sun(world, eye_ray, g, footprint) * fog_shade(world, light.sun.xyz, taken);
        lit += (medium.rgb + sun_only) * sun + render_units(glow);
        if (any(medium.rgb > 0.0)) lit += medium.rgb * (media_ambient(world) * fog_shade(world, float3(0.0, 1.0, 0.0), taken) + media_local(world, eye_ray, g, footprint, uv, depth));
        stops += medium.a;
    }
    fog_light[id] = float4(finite_or_zero(lit) * 0.5, stops * 0.5);
}
