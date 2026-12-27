#include "native.slang"
// Advances the step's living particles and keeps survivors for the next step.
// After late births, mode 1 writes the frame’s draw records.
//! variant hw MIRAI_HW_RT=1
//! per vfx program
#define PARTICLES_WRITABLE
#define PARTICLE_SCENE_READ
#include "lighting.slang"
#include "particle_programs.slang"
#include "particle_work.slang"
#include <extension_hooks.slang>
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

struct Params_Block { uint mode; uint emitters; uint count; uint parity; uint step; uint last; uint pad0; uint pad1; uint program; uint first; uint emitter_first; uint fields; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);

void event_push(uint slot, uint trigger, float3 position, float3 velocity, uint color, uint seed, uint leader = 0u) {
    uint2 target = particle_emitters[slot].random.yz;
    if (target.x == 0u || particle_emitters[slot].kinds.w != trigger || target.y == 0u) return;
    uint at;
    InterlockedAdd(particle_queue[params.parity], 1u, at);
    if (at >= PARTICLE_EVENT_CAPACITY) return;
    Particle_Event ev;
    ev.position = position;
    ev.velocity = velocity;
    ev.target = (target.x - 1u) | (target.y << 16u) | leader;
    ev.color = color;
    ev.ribbon = particle_own_ribbon(seed);
    particle_event_store(params.parity, at, ev);
}

void release(uint index, uint slot, uint2 range) {
    particles[index].lifetime = 0.0;
    uint at;
    InterlockedAdd(particle_states[slot].dead, 1u, at);
    if (at < range.y) particle_lists[range.x + at] = index - range.x;
}

// Speed into a surface (m/s) below which a particle stays on it instead of bouncing.
#define PARTICLE_REST_SPEED 0.5

// A particle that goes into a surface of normal n faster than the rest speed, or
// than twice what the acceleration a gives it in the step h, bounces (collide.x
// of its normal speed) and it is a hit: true. Slower, it stays on the surface
// without a hit. Both lose tangent speed by friction (collide.y) times the normal
// speed stopped (Coulomb): one at rest slows by friction times its weight each
// second, whatever the step.
bool respond(inout float3 velocity, float3 n, float3 a, float h, float2 collide) {
    float into = -dot(velocity, n);
    if (into <= 0.0) return false;
    bool hit = into > max(PARTICLE_REST_SPEED, 2.0 * max(-dot(a, n), 0.0) * h);
    float kept = hit ? into * collide.x : 0.0;
    float3 tangent = velocity + n * into;
    velocity = tangent * max(1.0 - collide.y * (into + kept) / max(length(tangent), 1e-6), 0.0) + n * kept;
    return hit;
}

// The point light a particle gives, after the look of its program: one of
// the fraction of its emitter by its seed, while its emitter gives fewer than
// its most and the frame fewer than it shows; each one more counts in the
// header, also past those (particle_finish).
void light_give(uint slot, Particle p, Particle_Look look) {
    float range = look.light_range > 0.0 ? look.light_range : min(sqrt(max(look.light_intensity, 0.0) / LIGHT_END), LIGHT_RANGE_MAX);
    float power = look.light_intensity * INV_PI * light_scale();
    if (!(power > 0.0) || !(range > 0.0) || !(luminance(look.light_color) > 0.0) || !(power < 1e30) || !(range < 1e30)) return;
    float fraction = particle_emitters[slot].light_reach.z;
    uint most = particle_emitters[slot].light_limit.x;
    if (fraction < 0.0) {
        // All where they fit, else its share of those of the world.
        float each = particle_frame_lights_each();
        fraction = each >= min(-fraction, most != 0u ? float(most) : 1e30) ? 1.0 : each / -fraction;
    }
    if (float(hash_u32(p.seed ^ 0x6C696768u) >> 8) * (1.0 / 16777216.0) >= fraction) return;
    uint mine;
    InterlockedAdd(particle_states[slot].lights, 1u, mine);
    if (most != 0u && mine >= most) return;
    uint at;
    InterlockedAdd(particle_queue[PARTICLE_LIGHTS_WORD], 1u, at);
    if (at >= min(particle_frame_lights(), DYNAMIC_LIGHTS_MAX)) return;
    float3 position = particle_world(slot, p.position);
    float3 color = min(look.light_color, float3(65504.0));
    uint word = PARTICLE_LIGHTS_WORD + (1u + at) * PARTICLE_LIGHT_WORDS;
    uint radius = asuint(max(look.light_radius, LIGHT_RADIUS_MIN));
    uint4 rows[5] = {
        uint4(asuint(position), asuint(range)),
        uint4(asuint(color), asuint(power)),
        uint4(0u, 0u, 0u, asuint(LIGHT_POINT)),
        uint4(radius, 0u, 0u, 0u),
        uint4(0u, 0u, 0u, asuint(particle_emitters[slot].light_reach.w)),
    };
    for (uint r = 0u; r < 5u; r++) {
        for (uint c = 0u; c < 4u; c++) particle_queue[word + r * 4u + c] = rows[r][c];
    }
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
    uint4 range = particle_emitters[slot].range;
    uint2 program = particle_emitters[slot].program.xy;
    if (params.mode == 1u) {
        Particle_Look look = particle_program_look(slot, index, p);
        particle_draw_look_store(slot, index, look);
        particle_lists[program.y + range.x + work.item] = index;
        if ((range.w & FLAG_LIGHT) != 0u) light_give(slot, p, look);
        return;
    }
    if (!(p.lifetime > 0.0)) { release(index, slot, range.xy); return; }
    float4 clock = particle_frame_step();
    bool paused = (range.w & PARTICLE_FLAG_PAUSED) != 0u;
    float step = paused ? 0.0 : clock.y;
    // The seconds of the step it lived: one born in it, less.
    float h = max(step + min(p.age, 0.0), 0.0);
    float time = clock.w - clock.x + float(params.step + 1u) * clock.y;
    float drain_age = p.age + step;
    bool moved = (range.w & PARTICLE_FLAG_MOVED) != 0u;
    if (!moved) p.age += step;
    Mirai_Vfx_Particle v = particle_program_value(slot, p);
    if (h > 0.0) particle_program_update(slot, index, time, h, v);
    if ((range.w & FLAG_DRAIN) != 0u) v.age = max(v.age, drain_age);
    if (v.age >= v.lifetime) {
        event_push(slot, PARTICLE_EVENT_DEATH, v.position, v.velocity, p.color, v.seed);
        release(index, slot, range.xy);
        return;
    }
    // Its age before a hit takes life from it: what its trail counts.
    float lived = v.age;
    if (h > 0.0 && !moved) {
        float3 acceleration = particle_emitters[slot].acceleration.xyz + particle_fields(slot, params.fields, v.position);
        acceleration += particle_vortex(slot, v.position);
        float4 attractor = particle_emitters[slot].attractor;
        if (attractor.w != 0.0) {
            float3 toward = transform_point(particle_emitters[slot].world, attractor.xyz) - v.position;
            float distance = length(toward);
            if (distance > 1e-4) acceleration += toward / distance * attractor.w * min(distance, 1.0);
        }
        float3 next = v.position, velocity = v.velocity;
        particle_integrate(slot, v.seed, v.age, h, acceleration, next, velocity, v.rotation, v.spin);
        float radius = v.size * 0.5;
        bool hit = false;
        float3 normal = float3(0.0, 1.0, 0.0);
        uint collision = particle_emitters[slot].kinds.z;
        if (collision == PARTICLE_COLLISION_WORLD) {
            float3 travel = next - v.position;
            float distance = length(travel);
            if (distance > 1e-5) {
                float3 direction = travel / distance;
                Hit found = trace_ray_impl(v.position, direction, 0.0, distance + radius, false, BLEND_PASSES, RAY_OPAQUE);
                if (found.instance != INVALID) {
                    bool inside;
                    normal = particle_hit_normal(found, direction, inside);
                    hit = true;
                    // Out of the plane of the triangle along its normal: what it travels along the surface stays.
                    float3 at = v.position + direction * found.t;
                    next += normal * max(radius + 1e-3 - dot(next - at, normal), 0.0);
                }
            }
        }
        float4 collide = particle_emitters[slot].collide;
        if (hit && respond(velocity, normal, acceleration, h, collide.xy)) {
            v.age += collide.z * v.lifetime;
            event_push(slot, PARTICLE_EVENT_COLLISION, next, velocity, p.color, v.seed);
        }
        v.position = next;
        v.velocity = velocity;
    }
    if (particle_medium_reject(slot, params.fields, v.position)) {
        if (particle_emitters[slot].program.z == PARTICLE_MEDIUM_AIR) {
            event_push(slot, PARTICLE_EVENT_COLLISION, v.position, v.velocity, p.color, v.seed);
        }
        event_push(slot, PARTICLE_EVENT_DEATH, v.position, v.velocity, p.color, v.seed);
        release(index, slot, range.xy);
        return;
    }
    particle_program_store(slot, v, program.x != 0u, p);
    if (particle_emitters[slot].kinds.y == PARTICLE_RENDER_MESH && particle_emitters[slot].mesh.y == PARTICLE_FACING_VELOCITY) {
        float3 heading = particle_world_vector(slot, particle_draw_velocity(slot, p));
        if (length(heading) > PARTICLE_MESH_FACING_SPEED)
            p.flags = (p.flags & ((1u << RIBBON_SHIFT) - 1u)) | particle_heading_pack(normalize(heading));
    }
    // A trail: an event each time its age passes a period, where it is now, and
    // at the end of the frame one whose point leads it to where its head is.
    if (h > 0.0 && floor(lived * float(TRAILS_PER_SECOND)) != floor((lived - h) * float(TRAILS_PER_SECOND))) event_push(slot, PARTICLE_EVENT_TRAIL, v.position, v.velocity, p.color, v.seed);
    else if (params.last != 0u) event_push(slot, PARTICLE_EVENT_TRAIL, v.position, v.velocity, p.color, v.seed, PARTICLE_EVENT_LEADER);
    // Before the draw record is built, its first four words carry the exact
    // world position and size, including for local-space particles.
    if (params.last != 0u && (range.w & PARTICLE_FLAG_LIT) != 0u && particle_light_due(index, p)) {
        particle_data.Store4(particle_draw_look_at(slot, index), asuint(float4(v.position, v.size)));
    }
    particles[index] = p;
    particle_alive_append(slot, params.parity ^ 1u, index);
}
