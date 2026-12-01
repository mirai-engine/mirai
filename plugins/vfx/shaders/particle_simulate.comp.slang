#include "native.slang"
// Advances the step's living particles and keeps survivors for the next step.
// After late births, mode 1 writes the frame’s draw records.
//! per vfx program
#define PARTICLES_WRITABLE
#define PARTICLE_SCENE_READ
#include "particle_programs.slang"
#include "particle_work.slang"
#define MIRAI_GROUP_X 64
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

struct Params_Block { uint mode; uint emitters; uint count; uint parity; uint step; uint last; uint pad0; uint pad1; uint program; uint first; uint emitter_first; uint fields; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Params_Block> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);

float lattice(int3 i) {
    uint h = hash_u32(uint(i.x) * 73856093u ^ uint(i.y) * 19349663u ^ uint(i.z) * 83492791u);
    return float(h >> 8) * (2.0 / 16777216.0) - 1.0;
}

// Value noise and its gradient at base + x, base a lattice point: x value, yzw
// derivatives.
float4 noise_gradient(int3 base, float3 x) {
    int3 i = base + int3(floor(x));
    float3 w = frac(x);
    float3 u = w * w * w * (w * (w * 6.0 - 15.0) + 10.0);
    float3 du = 30.0 * w * w * (w * (w - 2.0) + 1.0);
    float a = lattice(i), b = lattice(i + int3(1, 0, 0)), c = lattice(i + int3(0, 1, 0)), d = lattice(i + int3(1, 1, 0));
    float e = lattice(i + int3(0, 0, 1)), f = lattice(i + int3(1, 0, 1)), g = lattice(i + int3(0, 1, 1)), h = lattice(i + int3(1, 1, 1));
    float k1 = b - a, k2 = c - a, k3 = e - a, k4 = a - b - c + d, k5 = a - c - e + g, k6 = a - b - e + f, k7 = -a + b + c - d + e - f - g + h;
    float value = a + k1 * u.x + k2 * u.y + k3 * u.z + k4 * u.x * u.y + k5 * u.y * u.z + k6 * u.z * u.x + k7 * u.x * u.y * u.z;
    float3 gradient = du * float3(k1 + k4 * u.y + k6 * u.z + k7 * u.y * u.z, k2 + k5 * u.z + k4 * u.x + k7 * u.z * u.x, k3 + k6 * u.x + k5 * u.y + k7 * u.x * u.y);
    return float4(value, gradient);
}

// A flow without sources or sinks: the curl of three noise fields, at base + p.
float3 curl_noise(int3 base, float3 p) {
    float3 x = noise_gradient(base, p).yzw;
    float3 y = noise_gradient(base, p + float3(31.416, -47.853, 12.679)).yzw;
    float3 z = noise_gradient(base, p + float3(-233.145, 113.29, 71.27)).yzw;
    return float3(z.y - y.z, x.z - z.x, y.x - x.y);
}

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

// How far along the view from what it shows a particle may touch it (m): farther behind, it went past it.
#define PARTICLE_COLLISION_DEPTH 0.25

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

// A word that orders as the float does: the box of the lights of the frame
// grows by atomic minima and maxima (render.frame_dynamic_lights).
uint dynamic_light_order(float value) {
    uint bits = asuint(value);
    return (bits & 0x80000000u) != 0u ? ~bits : bits | 0x80000000u;
}

// The point light a particle gives, after the look of its program: one of
// the fraction of its emitter by its seed, while its emitter gives fewer than
// its most and the frame fewer than it shows; each one more counts in the
// header, also past those (particle_finish).
void light_give(uint slot, Particle p, Particle_Look look) {
    float range = look.light_range;
    float power = look.light_intensity * INV_PI * light_scale();
    if (!(power > 0.0) || !(range > 0.0) || !(luminance(look.light_color) > 0.0) || !(power < 1e30) || !(range < 1e30)) return;
    float fraction = particle_emitters[slot].light_reach.z;
    if (fraction > 0.0 && float(hash_u32(p.seed ^ 0x6C696768u) >> 8) * (1.0 / 16777216.0) >= fraction) return;
    uint mine;
    InterlockedAdd(particle_states[slot].lights, 1u, mine);
    uint most = particle_emitters[slot].light_limit.x;
    if (most != 0u && mine >= most) return;
    uint at;
    InterlockedAdd(particle_queue[PARTICLE_LIGHTS_WORD], 1u, at);
    if (at >= min(particle_frame_lights(), DYNAMIC_LIGHTS_MAX)) return;
    float3 position = particle_world(slot, p.position);
    float3 color = min(look.light_color, float3(65504.0));
    for (uint i = 0u; i < 3u; i++) {
        InterlockedMin(particle_queue[PARTICLE_LIGHTS_WORD + 1u + i], dynamic_light_order(position[i] - range));
        InterlockedMax(particle_queue[PARTICLE_LIGHTS_WORD + 4u + i], dynamic_light_order(position[i] + range));
    }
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
        float4 drag = particle_emitters[slot].acceleration;
        float3 acceleration = drag.xyz + particle_fields(slot, params.fields, v.position);
        float4 noise = particle_emitters[slot].noise;
        if (noise.x != 0.0) {
            // On the lattice of the world: where the origin is on it.
            int3 whole;
            float3 part;
            origin_lattice(particle_origin(slot), float3(noise.y), whole, part);
            acceleration += curl_noise(whole, part + v.position * noise.y + float3(0.0, time * noise.z, 0.0)) * noise.x;
        }
        float4 attractor = particle_emitters[slot].attractor;
        if (attractor.w != 0.0) {
            float3 toward = transform_point(particle_emitters[slot].world, attractor.xyz) - v.position;
            float distance = length(toward);
            if (distance > 1e-4) acceleration += toward / distance * attractor.w * min(distance, 1.0);
        }
        float3 velocity = (v.velocity + acceleration * h) / (1.0 + drag.w * h);
        float3 next = v.position + velocity * h;
        float radius = v.size * 0.5;
        bool hit = false;
        float3 normal = float3(0.0, 1.0, 0.0);
        uint collision = particle_emitters[slot].kinds.z;
        if (collision == PARTICLE_COLLISION_WORLD) {
            // Against what the view shows: the plane of the surface of the pixel where it goes, while
            // that surface is about as near it as it travels in the step and its size.
            float4 clip = view_clip(next);
            float2 uv = clip.xy / max(clip.w, 1e-6) * float2(0.5, -0.5) + 0.5;
            float scene = clip.w > 0.0 ? mirai_vfx_scene_depth(uv) : 0.0;
            float behind = view_depth(next) - depth_distance(scene);
            if (!depth_empty(scene) && abs(behind) < 2.0 * radius + length(next - v.position) + PARTICLE_COLLISION_DEPTH) {
                int2 pixel = int2(uv * frame.resolution);
                normal = gbuffer_face(pixel);
                // Out of the plane of the surface along its normal: what it travels along it stays.
                float3 on_surface = position_from_depth((float2(pixel) + 0.5) * frame.inv_resolution, depth_distance(scene));
                float in_surface = radius + 1e-3 - dot(next - on_surface, normal);
                hit = in_surface > 0.0;
                next += normal * max(in_surface, 0.0);
            }
        }
        float4 collide = particle_emitters[slot].collide;
        if (hit && respond(velocity, normal, acceleration, h, collide.xy)) {
            v.age += collide.z * v.lifetime;
            event_push(slot, PARTICLE_EVENT_COLLISION, next, velocity, p.color, v.seed);
        }
        v.rotation += v.spin * h;
        v.position = next;
        v.velocity = velocity;
    }
    particle_program_store(slot, v, program.x != 0u, p);
    if (particle_emitters[slot].kinds.y == PARTICLE_RENDER_MESH && particle_emitters[slot].mesh.y == PARTICLE_FACING_VELOCITY && length(v.velocity) > PARTICLE_MESH_FACING_SPEED) {
        p.flags = (p.flags & ((1u << RIBBON_SHIFT) - 1u)) | particle_heading_pack(normalize(v.velocity));
    }
    // A trail: an event each time its age passes a period, where it is now, and
    // at the end of the frame one whose point leads it to where its head is.
    if (h > 0.0 && floor(lived * float(TRAILS_PER_SECOND)) != floor((lived - h) * float(TRAILS_PER_SECOND))) event_push(slot, PARTICLE_EVENT_TRAIL, v.position, v.velocity, p.color, v.seed);
    else if (params.last != 0u) event_push(slot, PARTICLE_EVENT_TRAIL, v.position, v.velocity, p.color, v.seed, PARTICLE_EVENT_LEADER);
    particles[index] = p;
    particle_alive_append(slot, params.parity ^ 1u, index);
}
