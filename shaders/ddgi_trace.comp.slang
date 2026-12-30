#include "native.slang"
//! variant hw MIRAI_HW_RT=1
// Trace selected Fibonacci rays and evaluate their materials. A hit that
// needs a Surface program writes its work entry on resume, after points.slang.
// Sky and back faces finish here. ddgi_light shades the remaining hits.
#define MIRAI_DIFFUSE_HITS
#define POINTS_SLOT SLOT_POINTS
#include "probe_work.slang"

#ifdef MIRAI_HOOK_LIGHTS
// Whether a light of an extension reaches a hit: nothing says when one changes.
bool extension_lights_reach(float3 position, float3 normal, float t) {
    float3 from = offset_origin(position, normal, hit_bias(t));
    for (uint i = 0u; i < mirai_extension_light_count(); i++) {
        Extension_Light reaching;
        if (mirai_extension_light(i, from, normal, float2(-1.0, 0.0), reaching)) return true;
    }
    return false;
}
#endif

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
    float3 origin = float3(0.0), direction = float3(0.0, 1.0, 0.0);
    Probe_Kept kept = (Probe_Kept)0;
    if (active) {
        kept = probe_kept(probe);
        origin = probe_world_position(probe);
        direction = probe_ray_direction(probe, ray, params.rays_per_probe);
    }
    uint at = kept.slot != INVALID ? probe_hit_at(kept.slot, ray) : INVALID;

    // What is kept of the ray, and what the changes since ask of it.
    Probe_Hit hit = (Probe_Hit)0;
    Probe_Hit_Words packed = (Probe_Hit_Words)0;
    bool trace = active && !resume;
    bool light = false;
    bool reached = false; // by a light of an extension
    uint traced = CHOSEN_TRACED;
    if (trace && kept.stands) {
        packed = probe_hit_load(at);
        hit = probe_hit_unpack(packed);
        uint kind = hit.flags & HIT_KIND;
        uint asked = probe_hit_asked(hit, origin, direction, kept.checked);
        if ((asked & HIT_ASKS_TRACE) != 0u) traced |= CHOSEN_CROSSED;
        light = kind == HIT_SURFACE && (kept.unlit || (asked & HIT_ASKS_LIGHT) != 0u);
        trace = kind == HIT_NONE || (hit.flags & HIT_PASSING) != 0u || (asked & HIT_ASKS_TRACE) != 0u;
#ifdef MIRAI_HOOK_RAY
        // A gate of an extension may have come on its way: nothing says so.
        float gate_at;
        if (!trace) trace = ray_gated(origin, direction, kind == HIT_SKY ? params.max_distance : hit.t, gate_at);
#endif
#ifdef MIRAI_HOOK_LIGHTS
        // Nor when a light of an extension changes: a hit one reaches takes its light every update.
        if (!trace && kind == HIT_SURFACE) {
            reached = extension_lights_reach(origin + direction * hit.t, hit.normal, hit.t);
            light = light || reached;
        }
#endif
        if (light && (hit.flags & HIT_FIXED) != 0u) trace = true;
        if (trace) light = false;
    }
    count(chosen_rays(), trace);
    if (trace) InterlockedOr(chosen[chosen_traced(slot)], traced);

    // The surface a traced ray met, or the one a program gave the resume.
    Surface s = (Surface)0;
    Material material = (Material)0;
    bool surface = false;
    bool passing = false;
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
    } else if (trace) {
        Ray_Path path;
        Hit found = trace_ray(origin, direction, 0.0, params.max_distance, false, path);
        count(chosen_cut_short(), trace_cut_short);
        // What a ray finds beyond a gate of an extension lights the probe, and for
        // its visibility is as far as the gate: what is behind it is another place.
        gate = path.gate;
        segment = path.origin;
        arrived = path.direction;
        hit = (Probe_Hit)0;
        if (found.instance == INVALID) {
            hit.flags = HIT_SKY;
        } else {
            // Each ray stands for an equal share of the sphere around the probe.
            float spread = 2.0 * sqrt(4.0 / float(params.rays_per_probe));
            t = found.t;
            instance = found.instance;
            bool custom_gi;
            s = ddgi_hit_evaluate(found.instance, found.primitive, found.bary, found.t * spread,
                                  arrived, material, custom_gi);
            if (custom_gi && !hit_inside(material, s.geometric_normal, arrived)) {
                point = {found.instance, found.primitive, found.bary, found.t * spread, material.program_id, 0u, INVALID};
                uint index = point_append(point);
                if (index != INVALID) {
                    Point_Head waiting = point_head(index, INVALID, slot * params.rays_per_probe + ray);
                    waiting.aux[0] = record_oct(arrived);
                    waiting.aux[1] = asuint(t);
                    waiting.aux[2] = asuint(gate);
                    if (head_append(waiting)) return;
                }
                // Without room for its program it shows its row, this update.
                passing = true;
            }
            surface = true;
        }
    }
    if (!active) return;

    if (resume || passing) {
        Hit_Point met = hit_point(point.instance, point.primitive, point.bary, point.footprint);
        Mirai_Surface result = (Mirai_Surface)0;
        bool given = resume && point_record_given(head.point);
        if (given) result = point_record_load(head.point);
        s = surface_from_hit(met, arrived, given, result);
        material = met.m;
    }

    // The direct light of a new surface is filled in by ddgi_light.
    float3 albedo = hit.albedo, through = hit.through, emission = float3(0.0);
    if (surface) {
        hit = (Probe_Hit)0;
        hit.t = t;
        if (hit_inside(material, s.geometric_normal, arrived)) {
            hit.flags = HIT_BACK;
        } else {
            // To a ray the globe of a light is that light, which what it reaches
            // takes already: it brings back nothing.
            bool globe = hit_on_light(s, instance);
            albedo = globe ? float3(0.0) : s.albedo;
            through = globe ? float3(0.0) : surface_transmit(s);
            emission = globe || any(s.emission > float3(0.0)) && small_instance(instance) ? float3(0.0) : s.emission;
            hit.normal = hit_normal(s, arrived);
            hit.albedo = albedo;
            hit.through = through;
            hit.flags = HIT_SURFACE;
            if (any(s.emission > float3(0.0))) hit.flags |= HIT_FIXED;
            light = !globe;
            // The inside of a surface takes nothing of its program.
            if (passing || (material_gi_program(material) && material_changing(material))) hit.flags |= HIT_PASSING;
        }
    }
    bool gated = gate >= 0.0;
    if (gated) hit.flags |= HIT_PASSING;
    bool fresh = surface || trace;
    // What a later update reads of it, which this one gives too.
    if (fresh) packed = probe_hit_pack(hit);
    Probe_Hit seen = fresh ? probe_hit_unpack(packed) : hit;
    uint kind = seen.flags & HIT_KIND;
    float3 position = gated ? s.position : origin + direction * seen.t;
#ifdef MIRAI_HOOK_LIGHTS
    if (fresh && kind == HIT_SURFACE) reached = extension_lights_reach(position, seen.normal, seen.t);
#endif
    // What changes with nothing that says so keeps its probe traced by turns.
    if ((seen.flags & HIT_PASSING) != 0u || reached) InterlockedOr(chosen[chosen_traced(slot)], CHOSEN_PASSING);

    count(chosen_lit(), light);
    uint i = slot * params.rays_per_probe + ray;
    if (fresh && !light && at != INVALID) probe_hit_store(at, packed);
    if (kind == HIT_SURFACE) {
        work[i].action = light ? PROBE_LIGHT : PROBE_BOUNCE;
        work[i].words = packed.w;
        work[i].position = position;
        work[i].arrived = arrived;
        work[i].gate = gate;
        if (light) {
            work[i].at = at;
            work[i].emission = emission;
            if ((seen.flags & HIT_FIXED) != 0u) {
                work[i].albedo = albedo;
                work[i].through = through;
            }
        }
        return;
    }
    work[i].action = PROBE_DONE;
    if (kind == HIT_SKY) {
        // A ray that meets the sky stores the whole distance, which no hit reaches.
        float3 sky = sky_radiance(arrived) * medium_through(segment, arrived);
        if (gated) sky *= medium_through(origin, direction, gate);
        ray_data[int2(ray, slot)] = float4(probe_light_encode(sky), gated ? gate : params.max_distance);
        return;
    }
    if (kind == HIT_BACK) {
        ray_data[int2(ray, slot)] = float4(0.0, 0.0, 0.0, gated ? gate : -seen.t * 0.2);
        return;
    }
}
