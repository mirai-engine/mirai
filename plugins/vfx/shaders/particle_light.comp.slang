#include "native.slang"
//! variant hw MIRAI_HW_RT=1
// All programs share the lighting of the last step's surviving particles.
// Late births enter the draw list after this dispatch.
#define MIRAI_LAMBERT_LIGHTING
#define PARTICLES_WRITABLE
#include "lighting.slang"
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
    // the indirect irradiance around it.
    bool shaded = particle_shaded(slot);
    p.flags &= ~(1u << SUN_SHIFT);
    if (frame.sun_direction.w > 0.5) {
        float3 from = point.xyz + frame.sun_direction.xyz * (radius + 0.02);
        bool reached = !near_view || trace_visible(from, frame.sun_direction.xyz, sun_reach(from, frame.sun_direction.xyz), false);
        if (shaded) p.flags |= reached ? 1u << SUN_SHIFT : 0u;
        else light += sun_light(point.xyz) * 0.8 * float(reached);
    }
    if (!shaded) {
        Shading around = shading_diffuse(point.xyz, float3(0.0), float3(1.0));
        light += local_lighting(around, 0.0) + shadowless_lighting(around, 0.0);
    }
    light += indirect_irradiance(point.xyz, ambient_axis, ambient_axis, false);
    light = finite_or_zero(light);
    p.light = pack_rgbe(light);
    p.flags |= 1u;
    particles[index].flags = p.flags;
    particles[index].light = p.light;
}
