// Ray tracing provider. Both implementations return the same Hit:
//  - software: two-level BVH (instance TLAS + per-mesh BLAS) walked in compute,
//    works on every GPU (and on CPU rasterizers like lavapipe);
//  - MIRAI_HW_RT: inline ray queries against native acceleration structures.
// A future SDF or surface-cache tracer plugs in behind the same interface.
#ifndef MIRAI_TRACE_SLANG
#define MIRAI_TRACE_SLANG
#include "scene.slang"
#include "points.slang"

// What a ray does with the blended surfaces it meets: rays never meet glass,
// they pass it as if it were not there, as the maps of the shadows do.
#define BLEND_PASSES  0u
// With it: each thin surface that lets light through (diffuse
// transmission) multiplies ray_through by ray_through_each and lets the ray
// on, until nothing is left of it (trace_through).
#define BLEND_THIN 4u
static float3 ray_through = float3(1.0);
static float3 ray_through_each = float3(1.0);
static uint ray_through_crossed = 0u;
// The instance and the distance of the surface a ray crossed last.
static uint ray_through_instance = INVALID;
static float ray_through_t = 0.0;

// Whether a ray of trace_through goes on through a covered surface of
// material m, which it meets at distance t in an instance: a thin surface
// that lets light through leaves it ray_through_each of what reaches it,
// once. A ray along an edge two triangles share meets both, and a tracer may
// give a triangle again, one after the other at one distance: the ray
// crosses that surface once.
bool thin_passes(Material m, uint instance_index, float t) {
    if ((m.layers & MATERIAL_LAYER_DIFFUSE_TRANSMISSION) == 0u || (m.layers & MATERIAL_LAYER_UNLIT) != 0u) return false;
    if (instance_index == ray_through_instance && abs(t - ray_through_t) <= 1e-5 * t) return true;
    ray_through_instance = instance_index;
    ray_through_t = t;
    ray_through *= ray_through_each;
    ray_through_crossed++;
    return max(ray_through.r, max(ray_through.g, ray_through.b)) >= 1e-3;
}

// Whether a ray along `direction`, in the space of an instance that fades out
// by `fade`, goes through it: a share of the directions as large as the fade,
// by a fixed hash of the direction, so a ray meets the same at every face it
// crosses and a ray traced again the same way meets the same.
bool ray_fade_left(uint instance_index, float3 direction, float fade) {
    uint2 cell = uint2((oct_encode(direction) * 0.5 + 0.5) * 127.0 + 0.5);
    return fade_left(float(hash_u32(hash_u32(instance_index) ^ (cell.x | cell.y << 7u)) >> 8u) * (1.0 / 16777216.0), fade);
}

// What a ray that finds this triangle at distance t, along `direction` in
// the space of the instance, does: stop, or go through a hole of a masked
// material, a blended one or what its fade leaves out (ray_fade_left), or
// with BLEND_THIN a thin surface that lets light through (thin_passes). Only
// the triangles of the slots an instance tests ask (Instance.tested).
bool hit_covers(uint instance_index, uint primitive, float2 bary, float t, float3 direction, uint blend) {
    bool thin = (blend & BLEND_THIN) != 0u;
    Instance inst = scene_instance(instance_index);
    Mesh mesh = meshes[instance_mesh(inst)];
    Material m = material_row(material_of(instance_row(instance_index), inst, mesh_primitive_material(mesh, primitive)), inst.material_values);
    if (material_apart(m)) return false;
    float fade = material_values_fade(inst.material_values);
    if (fade != 0.0 && ray_fade_left(instance_index, direction, fade)) return false;
    if (m.alpha_mode != ALPHA_OPAQUE) {
        Mesh_Triangle tri = mesh_triangle(inst, mesh, primitive);
        float3 weights = float3(1.0 - bary.x - bary.y, bary.x, bary.y);
        float3 edge1 = transform_vector(inst.world, tri.b.position - tri.a.position);
        float3 edge2 = transform_vector(inst.world, tri.c.position - tri.a.position);
        float2 lod = float2(hit_lod(edge1, edge2, tri.b.uv - tri.a.uv, tri.c.uv - tri.a.uv, t * 0.004), hit_lod(edge1, edge2, tri.b.uv1 - tri.a.uv1, tri.c.uv1 - tri.a.uv1, t * 0.004));
        float2 uv = tri.a.uv * weights.x + tri.b.uv * weights.y + tri.c.uv * weights.z;
        float2 uv1 = tri.a.uv1 * weights.x + tri.b.uv1 * weights.y + tri.c.uv1 * weights.z;
        if (!material_covers(m, material_mask(m, uv, uv1, lod, true))) return false;
    }
    return !thin || !thin_passes(m, instance_index, t);
}


struct Hit {
    float t;
    uint instance;
    uint primitive;
    float2 bary;
};

#define TRACE_STACK 32
// The steps (a node, or a triangle or a reference of a leaf) the walks of the
// trees by software take at most for a ray of trace_ray_impl, or for a call
// of trace_blas after trace_steps is set to 0: a tree that is circular or
// stale while a frame reads it ends the ray instead of spinning until the
// device resets. A ray of a sound tree takes far fewer.
#define TRACE_STEPS_MAX 16384u
static uint trace_steps = 0u;
// Whether a walk of this invocation stopped at TRACE_STEPS_MAX: the nearest
// hit it found until then is that of its ray.
static bool trace_cut_short = false;
// Takes a step of a walk, or stops it once the steps of the ray are spent.
bool trace_step() {
    if (trace_steps >= TRACE_STEPS_MAX) {
        trace_cut_short = true;
        return false;
    }
    trace_steps++;
    return true;
}

// The classes of instances a ray can meet. Those whose every material is
// blended are a class apart, so a ray that goes through glass never visits
// them (RAY_SOLID, RAY_GLASS and RAY_SMALL, the mask of an instance).
// The solid instances a ray meets: every one, or, in the passes of the probe
// volume (MIRAI_TRACE_PROBES), all but the small ones.
#ifdef MIRAI_TRACE_PROBES
#define RAY_OPAQUE RAY_SOLID
#else
#define RAY_OPAQUE (RAY_SOLID | RAY_SMALL)
#endif
// The instances of a batch that casts shadows and that no other ray sees,
// and those of one rays see and that casts none (render.Batch_Flags):
// RAY_SHADOW_ONLY and RAY_UNSHADOWED.
// What the shadow rays of lights meet, and what the rays that see surfaces meet.
#define RAY_SHADOWS (RAY_OPAQUE | RAY_SHADOW_ONLY)
#define RAY_SEEN (RAY_OPAQUE | RAY_UNSHADOWED)

#ifdef MIRAI_HW_RT
[[vk::binding(SLOT_TLAS, 0)]] RaytracingAccelerationStructure scene_tlas : register(MIRAI_REGISTER(t, SLOT_TLAS), space0);

// The cluster and the triangle of a primitive of a geometry of the BLAS of
// the cut an instance is traced with: the BLAS lists the triangles of the
// cut, the opaque ones and then the masked ones, and its table in the index
// pool names where each comes from.
uint hw_primitive(uint instance_index, uint geometry, uint primitive) {
    uint mesh_word = scene_mesh_word(instance_index);
    Mesh_Ray ray = meshes[mesh_word & INSTANCE_MESH_MASK].rays[(mesh_word >> INSTANCE_RAY_SHIFT) & 3u];
    return indices[ray.table_word + (geometry != 0u ? ray.table_opaque : 0u) + primitive];
}

Hit trace_ray_impl(float3 origin, float3 direction, float t_min, float t_max, bool any_hit, uint blend, uint classes) {
    RayQuery<RAY_FLAG_NONE> query;
    uint flags = any_hit ? RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH : 0u;
    RayDesc ray_desc; ray_desc.Origin = origin; ray_desc.TMin = t_min; ray_desc.Direction = direction; ray_desc.TMax = t_max; query.TraceRayInline(scene_tlas, flags, classes, ray_desc);
    // Opaque triangles commit their hits by themselves; the masked ones of
    // an instance that tests the slots of its mesh, and all those of one that
    // tests others, come here as candidates.
    while (query.Proceed()) {
        if (query.CandidateType() != CANDIDATE_NON_OPAQUE_TRIANGLE) continue;
        uint instance = uint(query.CandidateInstanceID());
        if (hit_covers(instance, hw_primitive(instance, uint(query.CandidateGeometryIndex()), uint(query.CandidatePrimitiveIndex())),
                query.CandidateTriangleBarycentrics(), query.CandidateTriangleRayT(), query.CandidateObjectRayDirection(), blend)) {
            query.CommitNonOpaqueTriangleHit();
        }
    }
    Hit hit;
    hit.t = -1.0;
    hit.instance = INVALID;
    hit.primitive = INVALID;
    hit.bary = float2(0.0);
    if (query.CommittedStatus() == COMMITTED_TRIANGLE_HIT) {
        hit.t = query.CommittedRayT();
        hit.instance = uint(query.CommittedInstanceID());
        hit.primitive = hw_primitive(hit.instance, uint(query.CommittedGeometryIndex()), uint(query.CommittedPrimitiveIndex()));
        hit.bary = query.CommittedTriangleBarycentrics();
    }
    return hit;
}

#else

[[vk::binding(SLOT_BLAS_NODES, 0)]] StructuredBuffer<Bvh_Node> blas_nodes : register(MIRAI_REGISTER(t, SLOT_BLAS_NODES), space0);
[[vk::binding(SLOT_BLAS_TRIANGLES, 0)]] StructuredBuffer<Bvh_Triangle> blas_triangles : register(MIRAI_REGISTER(t, SLOT_BLAS_TRIANGLES), space0);
[[vk::binding(SLOT_TLAS_NODES, 0)]] StructuredBuffer<Bvh_Node> tlas_nodes : register(MIRAI_REGISTER(t, SLOT_TLAS_NODES), space0);
// An instance index; TLAS_REF_GLASS marks the RAY_GLASS class, so a ray that
// goes through glass leaves the instance without reading it.
[[vk::binding(SLOT_TLAS_REFS, 0)]] StructuredBuffer<uint> tlas_refs : register(MIRAI_REGISTER(t, SLOT_TLAS_REFS), space0);

// Slab test returning the entry distance, or FLT_MAX on a miss.
float ray_box(float3 origin, float3 inv_dir, float3 bmin, float3 bmax, float t_min, float t_max) {
    float3 t0 = (bmin - origin) * inv_dir;
    float3 t1 = (bmax - origin) * inv_dir;
    float3 lo = min(t0, t1);
    float3 hi = max(t0, t1);
    float enter = max(max(lo.x, lo.y), max(lo.z, t_min));
    float exit = min(min(hi.x, hi.y), min(hi.z, t_max));
    return enter <= exit ? enter : FLT_MAX;
}

float3 safe_inverse(float3 d) {
    const float eps = 1e-12;
    return float3(1.0 / (abs(d.x) > eps ? d.x : (d.x >= 0.0 ? eps : -eps)),
                1.0 / (abs(d.y) > eps ? d.y : (d.y >= 0.0 ? eps : -eps)),
                1.0 / (abs(d.z) > eps ? d.z : (d.z >= 0.0 ? eps : -eps)));
}

// The axes of v turned so that the largest of dir (axis kz) is the last.
float3 ray_axes(float3 v, uint kz) { return kz == 0u ? v.yzx : (kz == 1u ? v.zxy : v); }

// Watertight and double sided (Woop, Benthin and Wald 2013, as pbrt-v4 has
// it): the corners move into a space where the ray runs along +z, and an edge
// two triangles share gives both the same value with opposite signs, so a ray
// through it or through a corner meets one of them. precise keeps the products
// of the edge values unfused, or the two would round apart. Barycentrics
// follow the ray query convention.
bool ray_triangle(float3 origin, float3 dir, Bvh_Triangle tri, float t_min, float t_max, out float t, out float2 bary) {
    t = 0.0;
    bary = float2(0.0);
    float3 m = abs(dir);
    uint kz = m.x > m.y ? (m.x > m.z ? 0u : 2u) : (m.y > m.z ? 1u : 2u);
    float3 d = ray_axes(dir, kz);
    float3 shear = float3(-d.x, -d.y, 1.0) / d.z;
    float3 a = ray_axes(tri.v0 - origin, kz);
    float3 b = ray_axes(tri.v1.xyz - origin, kz);
    float3 c = ray_axes(tri.v2.xyz - origin, kz);
    a.xy += shear.xy * a.z;
    b.xy += shear.xy * b.z;
    c.xy += shear.xy * c.z;
    precise float e0 = b.x * c.y - b.y * c.x;
    precise float e1 = c.x * a.y - c.y * a.x;
    precise float e2 = a.x * b.y - a.y * b.x;
    if ((e0 < 0.0 || e1 < 0.0 || e2 < 0.0) && (e0 > 0.0 || e1 > 0.0 || e2 > 0.0)) return false;
    float det = e0 + e1 + e2;
    if (det == 0.0) return false;
    t = (e0 * a.z + e1 * b.z + e2 * c.z) * shear.z / det;
    bary = float2(e1, e2) / det;
    return t > t_min && t < t_max;
}

// Walks the BVH of the cut of a mesh an instance is traced with in object
// space: mesh_word is the meta.x of the instance, its mesh and its cut. hit.t
// is groupshared with the caller, so the world-space closest hit shrinks every
// subsequent box test. A primitive is its cluster and its triangle. tested:
// the slots whose triangles ask their material (Instance.tested).
bool trace_blas(uint mesh_word, float3 origin, float3 dir, float t_min, inout Hit hit, uint instance_index, bool any_hit, uint tested, uint blend) {
    Mesh_Ray ray = meshes[mesh_word & INSTANCE_MESH_MASK].rays[(mesh_word >> INSTANCE_RAY_SHIFT) & 3u];
    float3 inv_dir = safe_inverse(dir);
    uint stack[TRACE_STACK];
    uint top = 0u;
    uint node_index = ray.bvh_root;
    bool found = false;
    while (trace_step()) {
        Bvh_Node node = blas_nodes[node_index];
        if (node.count > 0u) {
            for (uint i = 0u; i < node.count && trace_step(); i++) {
                Bvh_Triangle tri = blas_triangles[ray.triangle_offset + node.left_first + i];
                float t;
                float2 bary;
                if (ray_triangle(origin, dir, tri, t_min, hit.t, t, bary)) {
                    if (((tested >> tri.slot) & 1u) != 0u && !hit_covers(instance_index, tri.primitive, bary, t, dir, blend)) continue;
                    hit.t = t;
                    hit.bary = bary;
                    hit.primitive = tri.primitive;
                    hit.instance = instance_index;
                    found = true;
                    if (any_hit) return true;
                }
            }
            if (top == 0u) break;
            node_index = stack[--top];
            continue;
        }
        uint left = ray.bvh_root + node.left_first;
        uint right = left + 1u;
        Bvh_Node l = blas_nodes[left];
        Bvh_Node r = blas_nodes[right];
        float tl = ray_box(origin, inv_dir, l.bounds_min, l.bounds_max, t_min, hit.t);
        float tr = ray_box(origin, inv_dir, r.bounds_min, r.bounds_max, t_min, hit.t);
        if (tl > tr) {
            float tt = tl; tl = tr; tr = tt;
            uint ti = left; left = right; right = ti;
        }
        if (tl == FLT_MAX) {
            if (top == 0u) break;
            node_index = stack[--top];
            continue;
        }
        node_index = left;
        if (tr != FLT_MAX && top < TRACE_STACK) stack[top++] = right;
    }
    return found;
}

// Walks the tree of the instances of a batch (render.batch_tree: in the BLAS
// nodes, its leaves naming instances through the order the pool keeps after
// them) and the mesh of each instance it reaches. hit.t shrinks as in
// trace_blas. The tree and the instances are relative to the anchor of the
// batch, and so is the ray that walks them.
bool trace_batch(uint batch, float3 origin, float3 direction, float t_min, inout Hit hit, bool any_hit, uint blend, uint classes) {
    Instance row = batch_row(batch);
    if ((batch_classes(row) & classes) == 0u) return false;
    origin -= batch_anchor(row);
    uint root = batch_tree(row);
    uint words = batch_records(row);
    uint order = batch_order(row);
    uint first = frame.instance_count + batch_first(row);
    float3 inv_dir = safe_inverse(direction);
    uint stack[TRACE_STACK];
    uint top = 0u;
    uint node_index = root;
    bool found = false;
    Bvh_Node top_node = blas_nodes[root];
    if (ray_box(origin, inv_dir, top_node.bounds_min, top_node.bounds_max, t_min, hit.t) == FLT_MAX) return false;
    while (trace_step()) {
        Bvh_Node node = blas_nodes[node_index];
        if (node.count > 0u) {
            for (uint i = 0u; i < node.count && trace_step(); i++) {
                uint local = indices[order + node.left_first + i];
                float4 world[3], inverse[3];
                batch_placement(words + local * BATCH_WORDS, float3(0.0), world, inverse);
                batch_basis_placement(float3(world[0].w, world[1].w, world[2].w), row.prev_world, world, inverse);
                if (trace_blas(row.meta.x, transform_point(inverse, origin), transform_vector(inverse, direction), t_min, hit, first + local, any_hit, row.tested, blend)) {
                    found = true;
                    if (any_hit) return true;
                }
            }
            if (top == 0u) break;
            node_index = stack[--top];
            continue;
        }
        uint left = root + node.left_first;
        uint right = left + 1u;
        Bvh_Node l = blas_nodes[left];
        Bvh_Node r = blas_nodes[right];
        float tl = ray_box(origin, inv_dir, l.bounds_min, l.bounds_max, t_min, hit.t);
        float tr = ray_box(origin, inv_dir, r.bounds_min, r.bounds_max, t_min, hit.t);
        if (tl > tr) {
            float tt = tl; tl = tr; tr = tt;
            uint ti = left; left = right; right = ti;
        }
        if (tl == FLT_MAX) {
            if (top == 0u) break;
            node_index = stack[--top];
            continue;
        }
        node_index = left;
        if (tr != FLT_MAX && top < TRACE_STACK) stack[top++] = right;
    }
    return found;
}

Hit trace_ray_impl(float3 origin, float3 direction, float t_min, float t_max, bool any_hit, uint blend, uint classes) {
    Hit hit;
    hit.t = t_max;
    hit.instance = INVALID;
    hit.primitive = INVALID;
    hit.bary = float2(0.0);
    trace_steps = 0u;
    if (frame.instance_count == 0u && frame.batches.w == 0u) { hit.t = -1.0; return hit; }
    float3 inv_dir = safe_inverse(direction);
    uint stack[TRACE_STACK];
    uint top = 0u;
    uint node_index = 0u;
    Bvh_Node root = tlas_nodes[0];
    if (ray_box(origin, inv_dir, root.bounds_min, root.bounds_max, t_min, t_max) == FLT_MAX) { hit.t = -1.0; return hit; }
    // What rules a reference out: the glass bit for a ray that does not meet
    // glass, its absence for one that meets nothing else.
    uint unseen = (classes & RAY_GLASS) != 0u ? 0u : TLAS_REF_GLASS;
    uint wanted = (classes & RAY_SOLID) != 0u ? 0u : TLAS_REF_GLASS;
    while (trace_step()) {
        Bvh_Node node = tlas_nodes[node_index];
        if (node.count > 0u) {
            for (uint i = 0u; i < node.count && trace_step(); i++) {
                uint ref = tlas_refs[node.left_first + i];
                if ((ref & unseen) != 0u || (~ref & wanted) != 0u) continue;
                uint instance_index = ref & ~TLAS_REF_GLASS;
                // A reference past the instances is a batch, which has a tree of its own.
                if (instance_batched(instance_index)) {
                    if (trace_batch(instance_index - frame.instance_count, origin, direction, t_min, hit, any_hit, blend, classes) && any_hit) return hit;
                    continue;
                }
                Instance inst = instances[instance_index];
                if ((inst.meta.w & INSTANCE_FLAG_HIDDEN) != 0u) continue;
                // Its class, as render.ray_class gives it: one of glass the reference let in.
                bool unshadowed = (inst.meta.x & INSTANCE_UNSHADOWED) != 0u && (ref & TLAS_REF_GLASS) == 0u;
                if (unshadowed ? (classes & RAY_UNSHADOWED) == 0u : ((inst.meta.w & INSTANCE_FLAG_SMALL) != 0u && (classes & RAY_SMALL) == 0u)) continue;
                // The object-space direction is not renormalized, so t stays in
                // world units across instances.
                float3 o = transform_point(inst.world_inv, origin);
                float3 d = transform_vector(inst.world_inv, direction);
                if (trace_blas(inst.meta.x, o, d, t_min, hit, instance_index, any_hit, inst.tested, blend) && any_hit) return hit;
            }
            if (top == 0u) break;
            node_index = stack[--top];
            continue;
        }
        uint left = node.left_first;
        uint right = left + 1u;
        Bvh_Node l = tlas_nodes[left];
        Bvh_Node r = tlas_nodes[right];
        float tl = ray_box(origin, inv_dir, l.bounds_min, l.bounds_max, t_min, hit.t);
        float tr = ray_box(origin, inv_dir, r.bounds_min, r.bounds_max, t_min, hit.t);
        if (tl > tr) {
            float tt = tl; tl = tr; tr = tt;
            uint ti = left; left = right; right = ti;
        }
        if (tl == FLT_MAX) {
            if (top == 0u) break;
            node_index = stack[--top];
            continue;
        }
        node_index = left;
        if (tr != FLT_MAX && top < TRACE_STACK) stack[top++] = right;
    }
    if (hit.instance == INVALID) hit.t = -1.0;
    return hit;
}
#endif

#ifdef MIRAI_HOOK_RAY
// The ray hook of the generation (extension_hooks.slang): whether a ray leaves
// through a gate of an extension before t_max, how far along it, and the ray
// it goes on as beyond the gate. It traces nothing.
bool mirai_ray_gate(float3 origin, float3 direction, float t_max, out float t, out float3 next_origin, out float3 next_direction);
// Light does not come back along a ray that leaves through a gate: what is
// beyond it is another place.
bool ray_gated(float3 origin, float3 direction, float t_max, out float t) {
    float3 next_origin, next_direction;
    return mirai_ray_gate(origin, direction, t_max, t, next_origin, next_direction);
}
#endif

// How a ray reached what trace_ray found.
struct Ray_Path {
    float3 origin;    // of the stretch it arrived along: beyond the gate it went through, if any
    float3 direction; // it arrived with
    float gate;       // how far along it the gate of an extension it went through was; negative: none
};

// The nearest surface along a ray, which goes on beyond a gate of an extension
// it meets first: hit.t is the whole way. Glass it goes through. The segments
// share one traversal in the source, since a second call would be a second
// copy of it in every stage.
Hit trace_ray(float3 origin, float3 direction, float t_min, float t_max, bool any_hit, out Ray_Path path, uint blend = BLEND_PASSES) {
    path.origin = origin;
    path.direction = direction;
    path.gate = -1.0;
#ifdef MIRAI_HOOK_RAY
    Hit hit;
    float3 from = origin;
    float travelled = 0.0;
    for (uint segment = 0u; segment < 2u; segment++) {
        hit = trace_ray_impl(from, path.direction, t_min, t_max - travelled, any_hit, blend, RAY_SEEN);
        if (segment != 0u) break;
        float t;
        float3 next_origin, next_direction;
        if (!mirai_ray_gate(from, path.direction, hit.instance != INVALID ? hit.t : t_max, t, next_origin, next_direction)) break;
        from = next_origin;
        path.origin = next_origin;
        path.direction = next_direction;
        path.gate = t;
        travelled = t;
        t_min = 0.0;
    }
    if (hit.instance != INVALID) hit.t += travelled;
    return hit;
#else
    return trace_ray_impl(origin, direction, t_min, t_max, any_hit, blend, RAY_SEEN);
#endif
}
Hit trace_ray(float3 origin, float3 direction, float t_min, float t_max, bool any_hit) {
    Ray_Path path;
    return trace_ray(origin, direction, t_min, t_max, any_hit, path);
}

// A surface along a ray that is not a thin surface that lets light through,
// which it goes past as trace_through does, losing nothing.
Hit trace_past_thin(float3 origin, float3 direction, float t_max, out Ray_Path path) {
    ray_through = float3(1.0);
    ray_through_each = float3(1.0);
    ray_through_instance = INVALID;
    return trace_ray(origin, direction, 0.0, t_max, true, path, BLEND_PASSES | BLEND_THIN);
}

// Whether light gets from origin to t_max along direction: the shadow ray of
// both tracing providers, the terminating query, which never visits glass.
// gated: a gate of an extension the ray would leave through stops it; false
// for the ray of a light that comes through one.
bool trace_visible(float3 origin, float3 direction, float t_max, bool gated = true) {
    if (t_max <= 0.0) return true;
#ifdef MIRAI_HOOK_RAY
    float gate;
    if (gated && ray_gated(origin, direction, t_max, gate)) return false;
#endif
    return trace_ray_impl(origin, direction, 0.0, t_max, true, BLEND_PASSES, RAY_SHADOWS).instance == INVALID;
}

// What of the light along the shadow ray of trace_visible gets to origin when
// each thin surface that lets light through (diffuse transmission) leaves
// `each` of what reaches it: 1 where nothing is in the way, 0 where anything
// else is, and how many of them it crossed. Light that went through a leaf
// leaves it diffuse; under a canopy the leaves above cover the sky of a point
// and send it about that share. Only the slots an instance tests (masked,
// fading) are crossed: the others stop the ray.
float3 trace_through(float3 origin, float3 direction, float t_max, float3 each, out uint crossed) {
    crossed = 0u;
    if (t_max <= 0.0) return float3(1.0);
#ifdef MIRAI_HOOK_RAY
    float gate;
    if (ray_gated(origin, direction, t_max, gate)) return float3(0.0);
#endif
    ray_through = float3(1.0);
    ray_through_each = each;
    ray_through_crossed = 0u;
    ray_through_instance = INVALID;
    bool stopped = trace_ray_impl(origin, direction, 0.0, t_max, true, BLEND_PASSES | BLEND_THIN, RAY_SHADOWS).instance != INVALID;
    crossed = ray_through_crossed;
    return stopped ? float3(0.0) : ray_through;
}

// Whether a shadow ray from origin, `reach` along direction, met what casts
// shadows and changed since the frame before (render.Occluder_Changes, in
// frame.moved): stopped by an instance that changed, or where one of a box
// that stands for several is; not stopped, through a box where one was or is,
// where its shadow left or came. stopper: the instance that stopped it at
// `stopped`; INVALID for one that went through, or of which that is not
// known. Without changes it reads nothing else.
bool occluder_changed(float3 origin, float3 direction, float reach, uint stopper, float stopped) {
    uint count = frame.moved.x;
    if (count == 0u) return false;
    float3 inverse = 1.0 / select(abs(direction) > float3(1e-12), direction, float3(1e-12));
    float3 stop = origin + direction * stopped;
    for (uint i = 0u; i < count; i++) {
        float4 low = frame.moved_boxes[2u * i];
        float3 high = frame.moved_boxes[2u * i + 1u].xyz;
        uint instance = asuint(low.w);
        if (stopper != INVALID) {
            if (instance == stopper || (instance == OCCLUDERS_MANY && all(stop >= low.xyz) && all(stop <= high))) return true;
            continue;
        }
        float3 t0 = (low.xyz - origin) * inverse;
        float3 t1 = (high - origin) * inverse;
        float3 near = min(t0, t1);
        float3 far = max(t0, t1);
        if (max(max(near.x, near.y), max(near.z, 0.0)) <= min(min(far.x, far.y), min(far.z, reach))) return true;
    }
    return false;
}

// Whether a box of what changed since the frame before (frame.moved) reaches
// into the cone from o along `axis` (unit), `far` metres long and `spread`
// wider over each metre: what any shadow ray inside it may have met of it, at
// one test a box for all of them (occluder_changed).
bool occluder_changed_in_cone(float3 o, float3 axis, float far, float spread) {
    uint count = frame.moved.x;
    for (uint i = 0u; i < count; i++) {
        float3 low = frame.moved_boxes[2u * i].xyz;
        float3 high = frame.moved_boxes[2u * i + 1u].xyz;
        float3 to = 0.5 * (low + high) - o;
        float t = clamp(dot(to, axis), 0.0, far);
        float3 off = to - axis * t;
        float room = 0.5 * length(high - low) + spread * t;
        if (dot(off, off) <= room * room) return true;
    }
    return false;
}

// Whether light `index` of the lights of the scene moved or changed its shape
// since the frame before.
bool light_moved(uint index) {
    if ((frame.moved.z & MOVED_LIGHTS_ALL) != 0u) return true;
    for (uint i = 0u; i < frame.moved.y; i++) {
        if (frame.moved_lights[i / 4u][i % 4u] == index) return true;
    }
    return false;
}

#endif
