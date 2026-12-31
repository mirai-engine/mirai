#include "native.slang"
// Starts clock births (0), queued events (1), channel births (2) and late events (4).
// Mode 3 prepares an emitter’s program and asks it for its births.
//! variant hw MIRAI_HW_RT=1
//! per vfx program
#define PARTICLES_WRITABLE
#define PARTICLE_SCENE_READ
#include "trace.slang"
#include "particle_programs.slang"
#include "particle_work.slang"
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

struct Params_Block { uint mode; uint emitters; uint count; uint parity; uint step; uint last; uint pad0; uint pad1; uint program; uint first; uint emitter_first; uint fields; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);

// How fast the emitter at slot moves in the frame.
float3 emitter_velocity(uint slot, float frame_dt) {
    float4 w[3] = particle_emitters[slot].world, b[3] = particle_emitters[slot].previous;
    return (float3(w[0].w, w[1].w, w[2].w) - float3(b[0].w, b[1].w, b[2].w)) / max(frame_dt, 1e-5);
}

// What a particle takes of the velocity of what starts it (inherit_velocity):
// of an emitter whose particles move with it, what goes faster than it, since
// they already go with it.
float3 particle_inherited(uint slot, float3 velocity, float3 emitter) {
    bool local = (particle_emitters[slot].range.w & PARTICLE_FLAG_LOCAL) != 0u;
    return (local ? velocity - emitter : velocity) * particle_emitters[slot].spin.w;
}

// A turn of the world as the pose of a particle of the emitter: of its space when its particles move with it.
float4 particle_pose_of_world(uint slot, float4 q) {
    if ((particle_emitters[slot].range.w & PARTICLE_FLAG_LOCAL) == 0u) return q;
    float4 turn = particle_turn_of(particle_emitters[slot].world);
    float4 a = float4(-turn.xyz, turn.w);
    return normalize(float4(a.w * q.xyz + q.w * a.xyz + cross(a.xyz, q.xyz), a.w * q.w - dot(a.xyz, q.xyz)));
}

// A particle of the emitter at slot `slot`: where it starts in the world,
// with what velocity, how far into the step (age: the seconds the step does
// not move it, as a negative age), how much of its life it already lived and
// the pose it is born with (particle_birth_pose).
// False when its emitter has no free slot or it would be dead already.
bool particle_start(uint slot, uint seed, uint birth, float3 world_position, float3 world_velocity, float age, float lived, float time, float4 pose, float4 tint = float4(1.0), float scale = 1.0, float4 values = float4(0.0), uint ribbon = 0u, bool leader = false, bool drawn = false) {
    float lifetime = lerp(particle_emitters[slot].lifetime_speed.x, particle_emitters[slot].lifetime_speed.y, random01(seed));
    // A leader lives until the next step.
    if (leader) lifetime = min(lifetime, 1e-6);
    if (lived >= lifetime) return false;
    if (particle_medium_reject(slot, params.fields, world_position)) return false;
    uint previous;
    InterlockedAdd(particle_states[slot].dead, 0xFFFFFFFFu, previous);
    if (previous == 0u || previous > particle_emitters[slot].range.y) {
        InterlockedAdd(particle_states[slot].dead, 1u);
        return false;
    }
    uint index = particle_emitters[slot].range.x + particle_lists[particle_emitters[slot].range.x + previous - 1u];
    Mirai_Vfx_Particle v;
    v.lifetime = lifetime;
    v.size = lerp(particle_emitters[slot].size_rotation.x, particle_emitters[slot].size_rotation.y, random01(seed)) * scale;
    v.rotation = lerp(particle_emitters[slot].size_rotation.z, particle_emitters[slot].size_rotation.w, random01(seed));
    v.spin = lerp(particle_emitters[slot].spin.x, particle_emitters[slot].spin.y, random01(seed));
    v.color = lerp(particle_emitters[slot].color_a, particle_emitters[slot].color_b, random01(seed)) * tint;
    v.seed = birth != INVALID ? particle_birth_seed(slot, birth) : hash_u32(seed);
    v.velocity = world_velocity;
    v.position = world_position;
    v.age = age + lived;
    v.ribbon = ribbon;
    v.mesh = particle_emitters[slot].kinds.y == PARTICLE_RENDER_MESH ? particle_mesh_pick(slot, random01(seed)) : 0u;
    if (lived > 0.0) {
        float3 acceleration = particle_emitters[slot].acceleration.xyz + particle_fields(slot, params.fields, v.position);
        acceleration += particle_vortex(slot, v.position);
        particle_integrate(slot, v.seed, lived, lived, acceleration, v.position, v.velocity, v.rotation, v.spin);
    }
    particle_program_initialize(slot, index, birth, time, values, v);
    Particle p;
    p.light = 0u;
    p.emitter = slot;
    p.flags = 0u;
    particle_program_store(slot, v, true, p);
    particles[index] = p;
    particle_pose_store(slot, index, pose);
    particle_alive_append(slot, drawn ? params.parity ^ 1u : params.parity, index);
    return true;
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 id : SV_DispatchThreadID, uint3 group : SV_GroupID, uint3 local : SV_GroupThreadID) {
    uint ordinal = id.x;
    uint emitter = 0u;
    if (params.mode == 0u || params.mode == 2u || params.mode == 3u) {
        Particle_Work work = particle_work(group, local.x, params.emitter_first);
        if (work.slot == INVALID) return;
        emitter = work.slot;
        ordinal = work.item;
    }
    float4 frame_step = particle_frame_step();
    if (params.mode == 3u) {
        if (ordinal != 0u) return;
        uint slot = emitter;
        if (slot >= params.emitters) return;

        if (particle_emitters[slot].program.x != params.program || (particle_emitters[slot].range.w & (PARTICLE_FLAG_BIRTHS | PARTICLE_FLAG_PREPARE)) == 0u) return;
        if ((particle_emitters[slot].range.w & PARTICLE_FLAG_ACTIVE) == 0u || (particle_emitters[slot].range.w & PARTICLE_FLAG_PAUSED) != 0u) return;
        float4 packed[16];
        particle_parameters(slot, packed);
        // A range that starts gives the births since the clock of its emitter started.
        float dt = (particle_emitters[slot].range.w & PARTICLE_FLAG_RESET) != 0u ? max(asfloat(particle_emitters[slot].data.z), frame_step.x) : frame_step.x;
        Mirai_Vfx_Context ctx = particle_program_context(slot, frame_step.w, dt);
        ctx.born = particle_states[slot].born;
        // What the program keeps of the frame first: its births may read it.
        if ((particle_emitters[slot].range.w & PARTICLE_FLAG_PREPARE) != 0u) mirai_vfx_prepare(particle_emitters[slot].program.x, packed, ctx);
        if ((particle_emitters[slot].range.w & PARTICLE_FLAG_BIRTHS) == 0u) return;
        float2 window = particle_birth_window(slot, frame_step.x);
        if (window.y <= 0.0 && particle_emitters[slot].birth_limit < FLT_MAX) return;
        ctx.delta_time = window.y;
        float ended = max(ctx.emitter_age - particle_emitters[slot].birth_limit, 0.0);
        ctx.emitter_age -= ended;
        ctx.time -= ended;
        uint count = min(mirai_vfx_births(particle_emitters[slot].program.x, packed, ctx), particle_emitters[slot].range.y);
        particle_states[slot].births = count;
        particle_states[slot].born += count;
        return;
    }
    if (params.mode == 0u) {
        uint slot = emitter;

        if (particle_emitters[slot].program.x != params.program) return;
        if ((particle_emitters[slot].range.w & (PARTICLE_FLAG_ACTIVE | FLAG_DRAIN | FLAG_STATELESS)) != PARTICLE_FLAG_ACTIVE) return;
        uint birth, ribbon;
        float age;
        if (!particle_spawn(slot, params.step, ordinal, birth, age, ribbon)) return;
        float frame_dt = frame_step.x, h = frame_step.y;
        float born = frame_dt - age;
        bool local_space = (particle_emitters[slot].range.w & PARTICLE_FLAG_LOCAL) != 0u;
        float since_birth = local_space ? 0.0 : clamp(frame_dt - born, 0.0, frame_dt);
        uint seed = hash_u32(particle_emitters[slot].random.x * 9781u + birth * 26699u);
        float3 moved = emitter_velocity(slot, frame_dt);
        float t = frame_dt > 0.0 ? saturate(born / frame_dt) : 1.0;
        float3 center = particle_center(slot) - moved * since_birth;
        float4 pose = particle_birth_pose(slot, t);
        float3 position, velocity;
        if (particle_emitters[slot].kinds.x == PARTICLE_SHAPE_SURFACE) {
            Mirai_Vfx_Surface s = particle_surface_sample(particle_resource(slot, 0u), seed, frame_dt);
            if (!s.valid) return;
            position = s.position - s.velocity * since_birth;
            float3 radial = position - center;
            position += transform_vector(particle_emitters[slot].world, particle_emitters[slot].shape_offset.xyz);
            velocity = particle_launch(slot, seed, position - center, radial, s.normal,
                                       particle_inherited(slot, s.velocity, moved), position);
        } else {
            velocity = particle_shape_launch(slot, seed, position, t, particle_inherited(slot, moved, moved), pose);
            position = local_space ? particle_world(slot, position) : center + position;
            velocity = particle_world_vector(slot, velocity);
        }
        // Born at `born` in the frame: the rest of its step moves it. Born before the frame, it lived the time before.
        float start = float(params.step) * h;
        particle_start(slot, seed, birth, position, velocity, born >= 0.0 ? start - born : 0.0, max(-born, 0.0), frame_step.w - age, pose, float4(1.0), 1.0, float4(0.0), ribbon);
        return;
    }
    if (params.mode == 2u) {
        uint slot = emitter;

        if (particle_emitters[slot].program.x != params.program) return;
        uint2 channel = particle_channel_span(slot, params.step);
        if (ordinal >= channel.y) return;
        Particle_Birth b = particle_channel_item(slot, channel.x + ordinal);
        float frame_dt = frame_step.x, h = frame_step.y;
        float born = frame_dt - b.age;
        float start = float(params.step) * h;
        uint seed = hash_u32(particle_emitters[slot].random.x * 7919u + b.number * 104729u);
        // Each birth of a channel starts a ribbon of its own.
        uint ribbon = particle_own_ribbon(seed);
        for (uint k = 0u; k < b.count; k++) {
            float3 local, direction, around;
            shape_sample(slot, seed, local, direction, around);
            float3 offset = transform_vector(particle_emitters[slot].world, local);
            float3 radial = transform_vector(particle_emitters[slot].world, around);
            float3 along = transform_vector(particle_emitters[slot].world, direction);
            float normal_scale = max(abs(b.normal.x), max(abs(b.normal.y), abs(b.normal.z)));
            float4 pose = particle_birth_pose(slot, 1.0);
            if (particle_emitters[slot].kinds.x == PARTICLE_SHAPE_CONE && normal_scale > 0.0 && all(isfinite(b.normal))) {
                float3 up = normalize(b.normal / normal_scale);
                float3 side = normalize(cross(up, abs(up.z) < 0.99 ? float3(0, 0, 1) : float3(1, 0, 0)));
                float3 front = cross(side, up);
                along = direction.x * side + direction.y * up + direction.z * front;
                offset = local.x * side + local.y * up + local.z * front;
                radial = around.x * side + around.y * up + around.z * front;
                // Turned as the cone it leaves: its +Y along the normal of the birth.
                pose = particle_pose_of_world(slot, particle_quat_of(side, up, front));
            }
            float3 position = b.position + offset;
            along = particle_unit(along, direction);
            float3 velocity = particle_launch(slot, seed, offset, radial, along, b.velocity, position);
            if (!particle_start(slot, seed, INVALID, position, velocity, born >= 0.0 ? start - born : 0.0, max(-born, 0.0), frame_step.w - b.age, pose, b.color, b.size, b.values, ribbon)) break;
        }
        return;
    }
    // Mode 1 takes the events of the step before; mode 4, after the last step, those of it.
    bool late = params.mode == 4u;
    uint half_read = late ? params.parity : 1u - params.parity;
    if (id.x >= min(particle_queue[half_read], PARTICLE_EVENT_CAPACITY)) return;
    Particle_Event ev = particle_event_load(half_read, id.x);
    uint slot = ev.target & 0xFFFFu;
    uint count = (ev.target >> 16u) & 0x7FFFu;
    bool leader = (ev.target & PARTICLE_EVENT_LEADER) != 0u;
    if (slot >= params.emitters) return;

    if (particle_emitters[slot].program.x != params.program) return;
    if ((particle_emitters[slot].range.w & (PARTICLE_FLAG_ACTIVE | FLAG_DRAIN | FLAG_STATELESS)) != PARTICLE_FLAG_ACTIVE) return;
    // The frame too: the events of one step are numbered from 0 in every frame.
    uint seed = hash_u32(particle_emitters[slot].random.x * 7907u + (params.step + (late ? 1u : 0u)) * 3203u + id.x * 104729u + ev.color + frame.frame_index * 2654435761u);
    for (uint k = 0u; k < count; k++) {
        float3 local, direction, around;
        shape_sample(slot, seed, local, direction, around);
        float3 offset = transform_vector(particle_emitters[slot].world, local);
        float3 radial = transform_vector(particle_emitters[slot].world, around);
        float3 position = ev.position + offset;
        float3 along = particle_unit(transform_vector(particle_emitters[slot].world, direction), direction);
        float3 inherited = particle_inherited(slot, ev.velocity, emitter_velocity(slot, frame_step.x));
        float3 velocity = particle_launch(slot, seed, offset, radial, along, inherited, position);
        if (!particle_start(slot, seed, INVALID, position, velocity, 0.0, 0.0, late ? frame_step.w : frame_step.w - frame_step.x + float(params.step) * frame_step.y, particle_birth_pose(slot, 1.0), float4(1.0), 1.0, float4(0.0), ev.ribbon, leader, late)) break;
    }
}
