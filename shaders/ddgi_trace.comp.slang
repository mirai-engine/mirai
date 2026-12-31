#include "native.slang"
//! variant hw MIRAI_HW_RT=1
// Traces the Fibonacci rays of the probes chosen this frame and lights what
// they meet: its direct light, by the share of each light that bounces, and
// the bounces the volume itself holds there, one more every update. A hit that
// needs a Surface program is lit on resume, after points.slang. Both sides use
// Lambert reflectance, including the transmitted light of thin sheets.
#define MIRAI_DIFFUSE_HITS
#define MIRAI_LAMBERT_LIGHTING
#define MIRAI_POINT_LISTS
#define POINTS_SLOT SLOT_POINTS
// Both primary and shadow rays skip small instances and report mask texture levels.
#define MIRAI_TEXTURE_FEEDBACK
#define MIRAI_TRACE_PROBES
#define CHOSEN_WRITABLE
#include "lighting.slang"
#include "probe_update.slang"
#include "light_lists.slang"
#include <extension_hooks.slang>
#define MIRAI_GROUP_X 32
#define MIRAI_GROUP_Y 1
#define MIRAI_GROUP_Z 1

[[vk::binding(SLOT_PASS0, 0)]] [[vk::image_format("rgba16f")]] RWTexture2D<float4> ray_data : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);

// Whether a ray along `arrived` met the inside of something: the back of a
// surface. A two-sided sheet that lets light through (a leaf) has no inside:
// from behind it is a surface like any other, as its light comes through it.
bool hit_inside(Material m, float3 geometric_normal, float3 arrived) {
    bool sheet = m.two_sided != 0u && (m.layers & MATERIAL_LAYER_DIFFUSE_TRANSMISSION) != 0u;
    return !sheet && dot(geometric_normal, arrived) > 0.0;
}

// Whether an instance is within SMALL_INSTANCE_REACH of its centre, moved or
// not (render.instance_small). It blocks and reflects light as any other, but
// its glow is left to the light inside it: the few fixed rays of a probe meet
// a small bright thing or miss it, and it would go out as it first moves.
bool small_instance(uint instance) {
    Instance inst = scene_instance(instance);
    Mesh mesh = meshes[instance_mesh(inst)];
    float3 half_size = (mesh.bounds_max.xyz - mesh.bounds_min.xyz) * 0.5;
    float3 x = float3(inst.world[0].x, inst.world[1].x, inst.world[2].x) * half_size.x;
    float3 y = float3(inst.world[0].y, inst.world[1].y, inst.world[2].y) * half_size.y;
    float3 z = float3(inst.world[0].z, inst.world[1].z, inst.world[2].z) * half_size.z;
    return dot(x, x) + dot(y, y) + dot(z, z) <= SMALL_INSTANCE_REACH * SMALL_INSTANCE_REACH;
}

// Adds the lanes of the wave that count to a word of the list of the chosen, once a wave.
void count(uint word, bool counts) {
    uint lanes = WaveActiveCountBits(counts);
    if (lanes != 0u && WaveIsFirstLane()) InterlockedAdd(chosen[word], lanes);
}

[shader("compute")]
[numthreads(MIRAI_GROUP_X, MIRAI_GROUP_Y, MIRAI_GROUP_Z)]
void main(uint3 dispatch_id : SV_DispatchThreadID, uint3 group : SV_GroupID, uint local : SV_GroupIndex) {
    bool resume = params.resume != 0u;
    uint ray = dispatch_id.x;
    uint slot = dispatch_id.y;
    Point_Head head = (Point_Head)0;
    bool active = resume ? head_of_round(group.x * MIRAI_GROUP_X + local, head) : ray < params.rays_per_probe && slot < chosen[0];
    if (resume && active) {
        ray = head.owner % params.rays_per_probe;
        slot = head.owner / params.rays_per_probe;
    }
    uint probe = active ? chosen[1u + slot] : 0u;
    count(chosen_rays(), active && !resume);
    float3 origin = float3(0.0), direction = float3(0.0, 1.0, 0.0);
    if (active) {
        origin = probe_world_position(probe);
        direction = probe_ray_direction(probe, ray, params.rays_per_probe);
    }

    // The surface the ray met, or the one a program gave the resume.
    Surface s = (Surface)0;
    Material material = (Material)0;
    bool surface = false, given_up = false;
    uint instance = INVALID;
    float3 arrived = direction;
    float3 segment = origin;
    float gate = -1.0;
    float t = 0.0;
    Material_Point point = (Material_Point)0;
    if (resume && active) {
        point = point_load(head.point);
        surface = true;
        instance = point.instance;
        arrived = unpack_normal(head.aux[0]);
        t = asfloat(head.aux[1]);
        gate = asfloat(head.aux[2]);
    } else if (active) {
        Ray_Path path;
        Hit found = trace_ray(origin, direction, 0.0, params.max_distance, false, path);
        count(chosen_cut_short(), trace_cut_short);
        // What a ray finds beyond a gate of an extension lights the probe, and for
        // its visibility is as far as the gate: what is behind it is another place.
        gate = path.gate;
        segment = path.origin;
        arrived = path.direction;
        if (found.instance != INVALID) {
            // Each ray stands for an equal share of the sphere around the probe.
            float spread = 2.0 * sqrt(4.0 / float(params.rays_per_probe));
            // A probe on a surface will move away. Do not stream tiny texels
            // through a footprint that collapses to zero before relocation.
            float clearance = PROBE_CLEARANCE * probe_spacing(probe / probe_cascade_size());
            float footprint = max(found.t, clearance) * spread;
            t = found.t;
            instance = found.instance;
            bool custom_gi;
            s = ddgi_hit_evaluate(found.instance, found.primitive, found.bary, footprint,
                                  arrived, material, custom_gi);
            if (custom_gi && !hit_inside(material, s.geometric_normal, arrived)) {
                point = {found.instance, found.primitive, found.bary, footprint, material.program_id, 0u, INVALID};
                uint index = point_append(point);
                if (index != INVALID) {
                    Point_Head waiting = point_head(index, INVALID, slot * params.rays_per_probe + ray);
                    waiting.aux[0] = record_oct(arrived);
                    waiting.aux[1] = asuint(t);
                    waiting.aux[2] = asuint(gate);
                    if (head_append(waiting)) return;
                }
                // Without room for its program it shows its row, this update.
                given_up = true;
            }
            surface = true;
        }
    }
    if (!active) return;

    if (resume || given_up) {
        Hit_Point met = hit_point(point.instance, point.primitive, point.bary, point.footprint);
        Mirai_Surface result = (Mirai_Surface)0;
        bool given = resume && point_record_given(head.point);
        if (given) result = point_record_load(head.point);
        s = surface_from_hit(met, arrived, given, result);
        material = met.m;
    }

    bool gated = gate >= 0.0;
    int2 texel = int2(ray, slot);
    if (!surface) {
        // A ray that meets the sky stores the whole distance, which no hit reaches.
        float3 sky = sky_radiance(arrived) * medium_through(segment, arrived);
        if (gated) sky *= medium_through(origin, direction, gate);
        ray_data[texel] = float4(probe_light_encode(sky), gated ? gate : params.max_distance);
        return;
    }
    if (hit_inside(material, s.geometric_normal, arrived)) {
        ray_data[texel] = float4(0.0, 0.0, 0.0, gated ? gate : -t * 0.2);
        return;
    }

    // To a ray the globe of a light is that light, which what it reaches
    // takes already: it brings back nothing.
    bool globe = hit_on_light(s, instance);
    float3 radiance = float3(0.0);
    if (!globe) {
        count(chosen_lit(), true);
        float3 position = gated ? s.position : origin + direction * t;
        float3 normal = hit_normal(s, arrived);
        float3 through = surface_transmit(s);
        if (!small_instance(instance)) radiance = s.emission;
        uint sides = any(through > 0.0) ? 2u : 1u;
        [loop]
        for (uint side = 0u; side < sides; side++) {
            float3 facing = side == 0u ? normal : -normal;
            float3 tint = side == 0u ? s.albedo : through;
            uint which = LIGHTS_ALL | LIGHTS_BOUNCED | (side == 0u ? 0u : LIGHTS_THROUGH);
            radiance += direct_lighting(shading_diffuse(position, facing, tint), hit_bias(t), params.light_budget, which);
            radiance += tint * sample_probes(position, facing, -arrived, t);
        }
        radiance = finite_or_zero(radiance) * medium_through(origin, direction, gated ? gate : t);
        if (gated) radiance *= medium_through(position, -arrived, max(t - gate, 0.0));
    }
    ray_data[texel] = float4(probe_light_encode(radiance), gated ? gate : t);
}
