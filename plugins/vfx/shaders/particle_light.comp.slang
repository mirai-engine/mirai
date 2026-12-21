#include "native.slang"
//! variant hw MIRAI_HW_RT=1
// All programs share the lighting of the last step's surviving particles.
// Late births enter the draw list after this dispatch.
#define MIRAI_LAMBERT_LIGHTING
#define PARTICLES_WRITABLE
// The maps of the sun of the view (particles_simulate binds them over the depth for this pass).
#define SUN_SHADOW_SLOT SLOT_PASS7
#include "lighting.slang"
#include "particle_lamps.slang"
#include "shadow_maps.slang"
#include "particles.slang"
#include "particle_work.slang"
#include <extension_hooks.slang>
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

struct Params_Block { uint mode; uint emitters; uint count; uint parity; uint step; uint last; uint pad0; uint pad1; uint program; uint first; uint emitter_first; uint fields; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);

[[vk::binding(SLOT_PASS9, 0)]]
ByteAddressBuffer particle_data : register(MIRAI_REGISTER(t, SLOT_PASS9), space0);

// The lights with shadows a particle takes a ray for each of, as one of a
// medium: those of the cut while they fit, and groups for the rest.
#define PARTICLE_LAMPS_BUDGET 8u

// Of the light of the lights with shadows at a point, the share their rays
// find reaches it, by the same cut as if nothing stood in their way, as the
// fog weighs them (fog_rays).
float particle_lamps_through(Shading s) {
    bool changed = false;
    float4 taken = medium_lamps(s, PARTICLE_LAMPS_BUDGET, 0u, changed);
    return taken.a > 0.0 ? saturate(luminance(taken.rgb) / taken.a) : 1.0;
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint3 local : SV_GroupThreadID) {
    Particle_Work work = particle_work(group, local.x, params.emitter_first);
    if (work.slot == INVALID) return;
    uint slot = work.slot;
    if (work.item >= particle_states[slot].live_count[params.parity]) return;
    uint index = particle_lists[particle_alive_at(slot, params.parity) + work.item];
    Particle p = particles[index];
    if (!particle_light_due(index, p)) return;
    float4 point = asfloat(particle_data.Load4(particle_draw_look_at(slot, index)));
    float3 ambient_axis = float3(0.0, 1.0, 0.0);
    float4 clip = view_clip(point.xyz);
    bool near_view = clip.w > 0.0 && all(abs(clip.xy) <= 1.2 * clip.w)
        && view_depth(point.xyz) < min(frame.camera_forward.w, 100.0);
    float radius = point.w * 0.5;
    float3 light = float3(0.0);
    // One shaded where it is drawn takes directional sun and local lights
    // per fragment by its normal (particle_sprite.frag): p.light keeps only
    // the indirect irradiance around it, and its flags whether the sun and
    // what of the lights with shadows reach it.
    bool shaded = particle_shaded(slot);
    p.flags &= ~((1u << SUN_SHIFT) | (PARTICLE_LAMPS_MASK << LAMPS_SHIFT));
    if (frame.sun_direction.w > 0.5) {
        float3 from = point.xyz + frame.sun_direction.xyz * (radius + 0.02);
        // The maps of the view tell as a point of a medium, past the particle;
        // a view that drew none traces a ray.
        float seen = near_view ? sun_shadow_seen(from, float3(0.0)) : 1.0;
        if (seen < 0.0) seen = trace_visible(from, frame.sun_direction.xyz, sun_reach(from, frame.sun_direction.xyz), false) ? 1.0 : 0.0;
        if (shaded) p.flags |= seen >= 0.5 ? 1u << SUN_SHIFT : 0u;
        else light += sun_light(point.xyz) * sun_through(point.xyz).beam * 0.8 * seen;
    }
    // The lights with shadows, by what of them reaches its centre: a shaded
    // one keeps the share for its fragments.
    Shading around = shading_diffuse(point.xyz, float3(0.0), float3(1.0));
    bool shadowed = particle_shadowed_lamps();
    float lamps = 1.0;
    if (shadowed && near_view) lamps = particle_lamps_through(around);
    if (shaded) p.flags |= particle_lamps_pack(lamps);
    else light += particle_local_lighting(around, shadowed, lamps);
    light += indirect_irradiance(point.xyz, ambient_axis, ambient_axis, false);
    light = finite_or_zero(light);
    p.light = pack_rgbe(light);
    p.flags |= 1u;
    particles[index].flags = p.flags;
    particles[index].light = p.light;
}
