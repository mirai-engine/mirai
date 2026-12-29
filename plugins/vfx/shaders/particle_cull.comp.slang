#include "native.slang"
// Lists the sprites of a sorted emitter that reach the view, in no order, for
// its sort and its draw. It reads the list of the living, which the other views
// of the frame read too.
#define PARTICLES_WRITABLE
#include "particle_programs.slang"
#include "particle_work.slang"
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

struct Params_Block { uint mode; uint emitters; uint count; uint parity; uint step; uint last; uint pad0; uint pad1; uint program; uint first; uint emitter_first; uint fields; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);

// Whether the circle its quad turns in (particle_sprite.vert) reaches inside
// the four sides of the view. One whose place is not finite is kept.
bool sprite_seen(uint slot, uint index) {
    Particle p = particles[index];
    Particle_Look look = particle_draw_look(slot, index);
    float3 center = particle_world(slot, p.position);
    float2 extent = abs(look.size * 0.5 * particle_look_scale(slot, look).xy);
    float align = particle_emitters[slot].kinds.y == PARTICLE_RENDER_VELOCITY ? 1.0 : particle_emitters[slot].style.z;
    if (align > 0.0) {
        float3 velocity = particle_world_vector(slot, particle_draw_velocity(slot, p));
        extent.y += abs(align * length(velocity) * particle_emitters[slot].look.x * 0.5);
    }
    float2 reach = 1.0 + abs(particle_emitters[slot].beam.xy);
    float radius = length(reach * max(extent, float2(particle_sprite_least(center))));
    float4 clip = view_clip(center);
    for (uint axis = 0u; axis < 2u; axis++) {
        float4 side = frame.view_proj[axis], w = frame.view_proj[3];
        if (clip.w + clip[axis] < -radius * length(w.xyz + side.xyz)) return false;
        if (clip.w - clip[axis] < -radius * length(w.xyz - side.xyz)) return false;
    }
    return true;
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 group : SV_GroupID, uint3 local : SV_GroupThreadID) {
    Particle_Work work = particle_work(group, local.x, params.emitter_first);
    if (work.slot == INVALID) return;
    uint slot = work.slot;
    uint index = INVALID;
    bool seen = false;
    if (work.item < particle_states[slot].live_count[params.parity]) {
        index = particle_lists[particle_alive_at(slot, params.parity) + work.item];
        seen = sprite_seen(slot, index);
    }
    // A group holds particles of one emitter.
    uint count = WaveActiveCountBits(seen), offset = 0u;
    if (WaveIsFirstLane()) {
        InterlockedAdd(particle_states[slot].instance_count, count, offset);
        InterlockedAdd(particle_queue[particle_draw_words(slot, 0u) + 1u], count);
    }
    offset = WaveReadLaneFirst(offset) + WavePrefixCountBits(seen);
    if (seen) particle_lists[particle_emitters[slot].program.y + particle_emitters[slot].range.x + offset] = index;
}
