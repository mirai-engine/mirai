// The Vfx programs of the emitters, in the data buffer of the pool: the
// parameters of the program of each emitter, then the Attributes of the
// particles, those of the range of each emitter where its row says.
#ifndef MIRAI_PARTICLE_PROGRAMS_SLANG
#define MIRAI_PARTICLE_PROGRAMS_SLANG
#include "particles.slang"
#include "mirai_vfx.slang"
#ifdef PARTICLES_WRITABLE
[[vk::binding(SLOT_PASS9, 0)]] RWByteAddressBuffer particle_data : register(MIRAI_REGISTER(u, SLOT_PASS9), space0);
#else
[[vk::binding(SLOT_PASS9, 0)]] ByteAddressBuffer particle_data : register(MIRAI_REGISTER(t, SLOT_PASS9), space0);
#endif
// The passes that start and move particles read the depth and the normal of
// the first view of the window.
#ifdef PARTICLE_SCENE_READ
[[vk::binding(SLOT_PASS7, 0)]] Texture2D<float4> g_depth : register(MIRAI_REGISTER(t, SLOT_PASS7), space0);
#define GBUFFER_NORMAL SLOT_PASS8
#include "gbuffer.slang"
#include "depth.slang"
#endif
float4 mirai_vfx_texture(uint index, float2 uv, float level) {
    if (index == INVALID) return float4(1.0);
    return material_textures[mirai_nonuniform(index)].SampleLevel(material_sampler, uv, level);
}

// The point of a triangle of a surface at barycentrics (of its second and
// third corners), as it is this frame, and how fast it moves since the frame
// before over dt seconds.
Mirai_Vfx_Surface particle_surface_at(Particle_Resource r, uint triangle, float2 barycentric, float dt) {
    Mirai_Vfx_Surface s = (Mirai_Vfx_Surface)0;
    if (r.kind != PARTICLE_RESOURCE_SURFACE || triangle >= r.count) return s;
    Mesh m = meshes[r.mesh];
    Cluster cluster = mesh_cluster(m, primitive_cluster(triangle));
    if (primitive_triangle(triangle) >= cluster_triangle_count(cluster) || !cluster_resident(m, cluster)) return s;
    Cluster_Block block = cluster_block(m, cluster);
    uint3 corner = block_triangle(block, primitive_triangle(triangle));
    uint posed_word = INVALID, previous_word = INVALID, first_vertex = 0u;
    if (r.pose_slot != INVALID) {
        Pose_Slot p = pose_at(r.pose_slot);
        if (pose_holds(p, block)) {
            posed_word = p.posed_word;
            previous_word = p.previous_word;
            first_vertex = p.first_vertex;
        }
    }
    Mesh_Point a = block_point_at(m, cluster, block, corner.x, posed_word, first_vertex);
    Mesh_Point b = block_point_at(m, cluster, block, corner.y, posed_word, first_vertex);
    Mesh_Point c = block_point_at(m, cluster, block, corner.z, posed_word, first_vertex);
    float w = 1.0 - barycentric.x - barycentric.y;
    float3 local = a.position * w + b.position * barycentric.x + c.position * barycentric.y;
    float3 before = block_position_previous(m, cluster, block, corner.x, previous_word, first_vertex) * w + block_position_previous(m, cluster, block, corner.y, previous_word, first_vertex) * barycentric.x
        + block_position_previous(m, cluster, block, corner.z, previous_word, first_vertex) * barycentric.y;
    float3 normal = a.normal * w + b.normal * barycentric.x + c.normal * barycentric.y;
    s.position = transform_point(r.world, local);
    s.velocity = dt > 0.0 ? (s.position - transform_point(r.previous, before)) / dt : float3(0.0);
    float3 turned = transform_vector(r.world, normal);
    s.normal = dot(turned, turned) > 1e-12 ? normalize(turned) : float3(0.0, 1.0, 0.0);
    s.uv = a.uv * w + b.uv * barycentric.x + c.uv * barycentric.y;
    s.triangle = triangle;
    s.barycentric = barycentric;
    s.valid = true;
    return s;
}

// High half of the product, without requiring GPU 64-bit integers.
uint particle_surface_mul_high(uint a, uint b) {
    uint al = a & 0xffffu, ah = a >> 16u;
    uint bl = b & 0xffffu, bh = b >> 16u;
    uint middle = ah * bl + ((al * bl) >> 16u);
    return ah * bh + (middle >> 16u) + (((middle & 0xffffu) + al * bh) >> 16u);
}

// Choose a triangle by area and a point uniformly within it.
Mirai_Vfx_Surface particle_surface_sample(Particle_Resource r, inout uint seed, float dt) {
    if (r.kind != PARTICLE_RESOURCE_SURFACE || r.count == 0u) return (Mirai_Vfx_Surface)0;
    uint triangle = 0u;
    if (r.pose_slot == INVALID) {
        seed = hash_u32(seed);
        uint column = particle_surface_mul_high(seed, r.count);
        uint2 entry = particle_world_bytes.Load2((r.first + 2u * column) * 4u);
        seed = hash_u32(seed);
        triangle = seed < entry.x ? column : entry.y;
    } else {
        float total = particle_surface_area(r.first + r.count - 1u);
        if (!(total > 0.0)) return (Mirai_Vfx_Surface)0;
        float wanted = min(random01(seed) * total, asfloat(asuint(total) - 1u));
        uint high = r.count - 1u;
        while (triangle < high) {
            uint middle = (triangle + high) / 2u;
            if (particle_surface_area(r.first + middle) <= wanted) triangle = middle + 1u; else high = middle;
        }
    }
    float along = sqrt(random01(seed)), across = random01(seed);
    return particle_surface_at(r, triangle, float2(along * (1.0 - across), along * across), dt);
}

Mirai_Vfx_Surface mirai_vfx_surface_sample(Mirai_Vfx_Context ctx, uint resource, inout uint seed) {
    return particle_surface_sample(particle_resource(ctx.emitter, 1u + resource), seed, particle_frame_step().x);
}

Mirai_Vfx_Surface mirai_vfx_surface_at(Mirai_Vfx_Context ctx, uint resource, uint triangle, float2 barycentric) {
    return particle_surface_at(particle_resource(ctx.emitter, 1u + resource), triangle, barycentric, particle_frame_step().x);
}

// Where a cell of the world is among those of a grid, which wrap in place; false outside
// its region. An axis of one cell takes every index.
bool particle_grid_cell(Particle_Grid_Row g, int3 index, out uint at) {
    uint3 local = uint3(0u);
    at = 0u;
    for (uint axis = 0u; axis < 3u; axis++) {
        int cells = int(g.cells[axis]);
        if (cells <= 1) continue;
        int along = index[axis] - g.first[axis];
        if (along < 0 || along >= cells) return false;
        // phase < cells (grid_phase): one wrap at most, without the cost of a remainder.
        uint wrapped = uint(along) + g.phase[axis];
        local[axis] = wrapped >= uint(cells) ? wrapped - uint(cells) : wrapped;
    }
    at = local.x + g.cells.x * (local.y + g.cells.y * local.z);
    return true;
}

// The copy of a grid that holds what the stage before left.
uint particle_grid_copy(Particle_Grid_Row g) { return particle_world_bytes.Load(g.parity) & 1u; }

uint particle_grid_address(Particle_Grid_Row g, uint copy, uint at, uint layer) {
    return g.offset + ((copy * g.cells.x * g.cells.y * g.cells.z + at) * g.layers + layer) * 16u;
}

float4 particle_grid_read(Particle_Grid_Row g, uint copy, int3 index, uint layer) {
    uint at;
    if (layer >= g.layers || !particle_grid_cell(g, index, at)) return float4(0.0);
    return asfloat(particle_world_bytes.Load4(particle_grid_address(g, copy, at, layer)));
}

// The cell of the world of a point (relative to the origin of the frame), and how far into
// it the point is, from the middle of the cell before; an axis of one cell takes its cell.
void particle_grid_corner(Particle_Grid_Row g, float3 position, out int3 low, out float3 along) {
    float3 u = (position - g.corner) / max(g.cell_size, 1e-6) - 0.5;
    float3 below = floor(u);
    low = g.first + int3(below);
    along = u - below;
    for (uint axis = 0u; axis < 3u; axis++) {
        if (g.cells[axis] <= 1u) { low[axis] = g.first[axis]; along[axis] = 0.0; }
    }
}

Mirai_Vfx_Grid mirai_vfx_grid(Mirai_Vfx_Context ctx, uint resource) {
    Mirai_Vfx_Grid info = (Mirai_Vfx_Grid)0;
    Particle_Grid_Row g;
    if (!particle_grid_of(ctx.emitter, resource, g)) return info;
    info.cells = int3(g.cells); info.cell_size = g.cell_size; info.first = g.first; info.layers = g.layers; info.corner = g.corner; info.valid = true;
    return info;
}

float4 mirai_vfx_grid_load(Mirai_Vfx_Context ctx, uint resource, int3 index, uint layer) {
    Particle_Grid_Row g;
    if (!particle_grid_of(ctx.emitter, resource, g)) return float4(0.0);
    return particle_grid_read(g, particle_grid_copy(g), index, layer);
}

// A layer of a copy of a grid at a point of the world, between its cells.
// The cells of the world around a point and their trilinear weights, a weight 0 where a cell is
// out of the grid: worked out once for every layer and buffer a point reads.
struct Particle_Grid_Corners { uint at[8]; float weight[8]; };

Particle_Grid_Corners particle_grid_corners(Particle_Grid_Row g, float3 position) {
    Particle_Grid_Corners c;
    int3 low;
    float3 along;
    particle_grid_corner(g, position, low, along);
    for (uint corner = 0u; corner < 8u; corner++) {
        uint3 side = uint3(corner & 1u, (corner >> 1u) & 1u, corner >> 2u);
        float3 weights = lerp(1.0 - along, along, float3(side));
        c.weight[corner] = weights.x * weights.y * weights.z;
        if (!(c.weight[corner] > 0.0) || !particle_grid_cell(g, low + int3(side), c.at[corner])) { c.weight[corner] = 0.0; c.at[corner] = 0u; }
    }
    return c;
}

float4 particle_grid_sample_corners(Particle_Grid_Row g, uint copy, Particle_Grid_Corners c, uint layer) {
    if (layer >= g.layers) return float4(0.0);
    float4 sum = float4(0.0);
    for (uint corner = 0u; corner < 8u; corner++) {
        if (c.weight[corner] > 0.0) sum += c.weight[corner] * asfloat(particle_world_bytes.Load4(particle_grid_address(g, copy, c.at[corner], layer)));
    }
    return sum;
}

float4 particle_grid_sample_row(Particle_Grid_Row g, uint copy, float3 position, uint layer) {
    return particle_grid_sample_corners(g, copy, particle_grid_corners(g, position), layer);
}

float4 mirai_vfx_grid_sample(Mirai_Vfx_Context ctx, uint resource, float3 position, uint layer) {
    Particle_Grid_Row g;
    if (!particle_grid_of(ctx.emitter, resource, g)) return float4(0.0);
    return particle_grid_sample_row(g, particle_grid_copy(g), position, layer);
}

// What the cells of a volume around a point receive, between them: rgb from around and
// the local lights, a from the sun.
float4 particle_volume_light(Particle_Volume_Row v, Particle_Grid_Corners c) {
    float4 sum = float4(0.0);
    for (uint corner = 0u; corner < 8u; corner++) {
        if (c.weight[corner] > 0.0) sum += c.weight[corner] * asfloat(particle_world_bytes.Load4(v.light + c.at[corner] * 16u));
    }
    return sum;
}

float4 mirai_vfx_grid_splatted(Mirai_Vfx_Context ctx, uint resource, int3 index, uint layer) {
    Particle_Grid_Row g;
    uint at;
    if (!particle_grid_of(ctx.emitter, resource, g) || layer >= g.layers || !particle_grid_cell(g, index, at)) return float4(0.0);
    return asfloat(particle_world_bytes.Load4(g.splat + (at * g.layers + layer) * 16u));
}

void mirai_vfx_grid_store(Mirai_Vfx_Cell cell, uint layer, float4 value) {
#ifdef PARTICLES_WRITABLE
    Particle_Grid_Row g;
    uint at;
    if (!particle_grid_of(cell.ctx.emitter, cell.grid, g) || layer >= g.layers || !particle_grid_cell(g, cell.index, at)) return;
    particle_world_bytes.Store4(particle_grid_address(g, particle_grid_copy(g) ^ 1u, at, layer), asuint(value));
#endif
}

#ifdef PARTICLES_WRITABLE
// Adds to a float of the world buffer that other threads add to.
void particle_world_add(uint address, float value) {
    if (value == 0.0) return;
    uint before = particle_world_bytes.Load(address);
    for (uint tries = 0u; tries < 64u; tries++) {
        uint seen;
        particle_world_bytes.InterlockedCompareExchange(address, before, asuint(asfloat(before) + value), seen);
        if (seen == before) return;
        before = seen;
    }
}
#endif

void mirai_vfx_grid_splat(Mirai_Vfx_Context ctx, uint resource, float3 position, uint layer, float4 value) {
#ifdef PARTICLES_WRITABLE
    Particle_Grid_Row g;
    if (!particle_grid_of(ctx.emitter, resource, g) || layer >= g.layers) return;
    int3 low;
    float3 along;
    particle_grid_corner(g, position, low, along);
    for (uint corner = 0u; corner < 8u; corner++) {
        uint3 side = uint3(corner & 1u, (corner >> 1u) & 1u, corner >> 2u);
        float3 weights = lerp(1.0 - along, along, float3(side));
        float weight = weights.x * weights.y * weights.z;
        uint at;
        if (!(weight > 0.0) || !particle_grid_cell(g, low + int3(side), at)) continue;
        uint address = g.splat + (at * g.layers + layer) * 16u;
        for (uint c = 0u; c < 4u; c++) particle_world_add(address + c * 4u, value[c] * weight);
    }
#endif
}

// Where the Attributes of the particle at index of the pool are.
uint particle_attributes(uint slot, uint index) {
    uint2 data = particle_emitters[slot].data.xy;
    return data.x + (index - particle_emitters[slot].range.x) * data.y;
}

// What the program of an emitter keeps of it between its prepare and the rest of the frame.
uint mirai_vfx_state_load(Mirai_Vfx_Context ctx, uint word) {
    return word * 4u < PARTICLE_STATE_BYTES ? particle_data.Load(PARTICLE_STATES_AT + ctx.emitter * PARTICLE_STATE_BYTES + word * 4u) : 0u;
}
#ifdef PARTICLES_WRITABLE
void mirai_vfx_state_store(Mirai_Vfx_Context ctx, uint word, uint value) {
    if (word * 4u < PARTICLE_STATE_BYTES) particle_data.Store(PARTICLE_STATES_AT + ctx.emitter * PARTICLE_STATE_BYTES + word * 4u, value);
}
#else
void mirai_vfx_state_store(Mirai_Vfx_Context ctx, uint word, uint value) {}
#endif

uint2 mirai_vfx_particle_id(Mirai_Vfx_Context ctx) {
    if (ctx.particle == INVALID) return uint2(INVALID, 0u);
    return uint2(ctx.particle - particle_emitters[ctx.emitter].range.x, particles[ctx.particle].seed);
}

// The address of a word of a cell of a grid resource in the copy that the
// stage leaves; false outside its region.
bool particle_grid_word(Mirai_Vfx_Context ctx, uint resource, int3 index, uint word, bool written, out uint address) {
    Particle_Grid_Row g;
    uint at;
    address = 0u;
    if (!particle_grid_of(ctx.emitter, resource, g) || word >= g.layers * 4u || !particle_grid_cell(g, index, at)) return false;
    uint copy = particle_grid_copy(g) ^ (written ? 1u : 0u);
    address = particle_grid_address(g, copy, at, word / 4u) + (word % 4u) * 4u;
    return true;
}

float4 mirai_vfx_grid_load_written(Mirai_Vfx_Context ctx, uint resource, int3 index, uint layer) {
    uint address;
    if (!particle_grid_word(ctx, resource, index, layer * 4u, true, address)) return float4(0.0);
    return asfloat(particle_world_bytes.Load4(address));
}

uint mirai_vfx_grid_word_load(Mirai_Vfx_Context ctx, uint resource, int3 index, uint word, bool written) {
    uint address;
    if (!particle_grid_word(ctx, resource, index, word, written, address)) return 0u;
    return particle_world_bytes.Load(address);
}

void mirai_vfx_grid_write(Mirai_Vfx_Context ctx, uint resource, int3 index, uint layer, float4 value) {
#ifdef PARTICLES_WRITABLE
    uint address;
    if (particle_grid_word(ctx, resource, index, layer * 4u, true, address)) particle_world_bytes.Store4(address, asuint(value));
#endif
}

void mirai_vfx_grid_word_store(Mirai_Vfx_Context ctx, uint resource, int3 index, uint word, uint value) {
#ifdef PARTICLES_WRITABLE
    uint address;
    if (particle_grid_word(ctx, resource, index, word, true, address)) particle_world_bytes.Store(address, value);
#endif
}

uint mirai_vfx_grid_word_add(Mirai_Vfx_Context ctx, uint resource, int3 index, uint word, uint value) {
    uint before = 0u;
#ifdef PARTICLES_WRITABLE
    uint address;
    if (particle_grid_word(ctx, resource, index, word, true, address)) particle_world_bytes.InterlockedAdd(address, value, before);
#endif
    return before;
}

Mirai_Vfx_View mirai_vfx_view() {
    Mirai_Vfx_View v;
    v.position = frame.camera_position.xyz;
    v.forward = frame.camera_forward.xyz;
    // The matrices of the frame take a point from the eye; those of the view, a place.
    float4x4 from_eye = float4x4(float4(1, 0, 0, -v.position.x), float4(0, 1, 0, -v.position.y), float4(0, 0, 1, -v.position.z), float4(0, 0, 0, 1));
    float4x4 to_eye = float4x4(float4(1, 0, 0, v.position.x), float4(0, 1, 0, v.position.y), float4(0, 0, 1, v.position.z), float4(0, 0, 0, 1));
    v.view = mul(frame.view, from_eye);
    v.projection = frame.proj;
    v.view_projection = mul(frame.view_proj, from_eye);
    v.inverse_view_projection = mul(to_eye, frame.inv_view_proj);
    v.resolution = frame.resolution;
    v.near = frame.camera_position.w;
    v.far = frame.camera_forward.w;
    return v;
}

float mirai_vfx_scene_depth(float2 uv) {
#ifdef PARTICLE_SCENE_READ
    if (any(uv < float2(0.0)) || any(uv >= float2(1.0))) return 0.0;
    return g_depth.Load(int3(int2(uv * frame.resolution), 0)).r;
#else
    return 0.0;
#endif
}

// Where nothing is drawn, the G-buffer holds no surface: no normal, rough.
float3 mirai_vfx_scene_normal(float2 uv) {
#ifdef PARTICLE_SCENE_READ
    if (depth_empty(mirai_vfx_scene_depth(uv))) return float3(0.0);
    return normalize(gbuffer_normal(int2(uv * frame.resolution)));
#else
    return float3(0.0);
#endif
}

float mirai_vfx_scene_roughness(float2 uv) {
#ifdef PARTICLE_SCENE_READ
    if (depth_empty(mirai_vfx_scene_depth(uv))) return 1.0;
    return gbuffer_normal_roughness(int2(uv * frame.resolution)).w;
#else
    return 1.0;
#endif
}

// The scene, for the shaders that trace it (trace.slang before this file): the
// sprite and mesh vertices do not, and their render meets nothing.
#ifdef MIRAI_TRACE_SLANG
// A collision needs the mapped row normal, never the rest of a surface
// or its program. Keep the face winding for the inside test.
float3 particle_hit_normal(Hit found, float3 direction, out bool inside) {
    Hit_Point point = hit_point(found.instance, found.primitive, found.bary, 1e-4);
    float3 a, b, c;
    uint material;
    mesh_triangle_positions(point.inst, meshes[instance_mesh(point.inst)], found.primitive,
                            a, b, c, material);
    float3 face = transform_normal(point.inst.world_inv, cross(b - a, c - a));
    inside = dot(face, direction) > 0.0;
    return hit_normal_turned(face, point.normal, direction);
}

Mirai_Vfx_Hit mirai_vfx_trace(Mirai_Vfx_Context ctx, float3 origin, float3 direction, float distance) {
    Mirai_Vfx_Hit h = (Mirai_Vfx_Hit)0;
    float length_of = length(direction);
    if (!(length_of > 1e-8) || !(distance > 0.0)) return h;
    float3 d = direction / length_of;
    Hit found = trace_ray_impl(origin, d, 0.0, distance, false, BLEND_PASSES, RAY_OPAQUE);
    if (found.instance == INVALID) return h;
    h.hit = true;
    h.distance = found.t;
    h.normal = particle_hit_normal(found, d, h.inside);
    return h;
}
#else
Mirai_Vfx_Hit mirai_vfx_trace(Mirai_Vfx_Context ctx, float3 origin, float3 direction, float distance) { return (Mirai_Vfx_Hit)0; }
#endif

uint mirai_vfx_bones_count(Mirai_Vfx_Context ctx, uint resource) {
    Particle_Resource r = particle_resource(ctx.emitter, 1u + resource);
    return r.kind == PARTICLE_RESOURCE_BONES ? r.count : 0u;
}

Mirai_Vfx_Bone mirai_vfx_bone(Mirai_Vfx_Context ctx, uint resource, uint index) {
    Particle_Resource r = particle_resource(ctx.emitter, 1u + resource);
    Mirai_Vfx_Bone bone = (Mirai_Vfx_Bone)0;
    bone.parent = INVALID;
    if (r.kind != PARTICLE_RESOURCE_BONES || index >= r.count) return bone;
    uint at = r.mesh + index * PARTICLE_BONE_BYTES;
    float4 pos_parent = asfloat(particle_world_bytes.Load4(at));
    float4 rot = asfloat(particle_world_bytes.Load4(at + 16u));
    float4 scl = asfloat(particle_world_bytes.Load4(at + 32u));
    float4 vel = asfloat(particle_world_bytes.Load4(at + 48u));
    float4 angular = asfloat(particle_world_bytes.Load4(at + 64u));
    bone.position = pos_parent.xyz;
    bone.rotation = rot;
    bone.scale = scl.xyz;
    bone.velocity = vel.xyz;
    bone.angular_velocity = angular.xyz;
    bone.parent = asuint(pos_parent.w);
    bone.valid = true;
    return bone;
}

Mirai_Vfx_Bone mirai_vfx_bone_sample(Mirai_Vfx_Context ctx, uint resource, inout uint seed) {
    uint count = mirai_vfx_bones_count(ctx, resource);
    if (count == 0u) return mirai_vfx_bone(ctx, resource, INVALID);
    return mirai_vfx_bone(ctx, resource, min(uint(random01(seed) * float(count)), count - 1u));
}

Mirai_Vfx_Transform mirai_vfx_transform(Mirai_Vfx_Context ctx, uint resource) {
    Particle_Resource r = particle_resource(ctx.emitter, 1u + resource);
    Mirai_Vfx_Transform tr = (Mirai_Vfx_Transform)0;
    if (r.kind != PARTICLE_RESOURCE_TRANSFORM) return tr;
    tr.position = float3(r.world[0].w, r.world[1].w, r.world[2].w);
    tr.rotation = particle_turn_of(r.world);
    tr.scale = particle_scale_of(r.world);
    tr.previous_position = float3(r.previous[0].w, r.previous[1].w, r.previous[2].w);
    tr.previous_rotation = particle_turn_of(r.previous);
    tr.previous_scale = particle_scale_of(r.previous);
    tr.valid = true;
    return tr;
}

Mirai_Vfx_Transform mirai_vfx_transform_at(Mirai_Vfx_Context ctx, uint resource, float t) {
    Mirai_Vfx_Transform tr = mirai_vfx_transform(ctx, resource);
    if (!tr.valid) return tr;
    float u = saturate(t);
    float4 prev_r = dot(tr.previous_rotation, tr.rotation) < 0.0 ? -tr.previous_rotation : tr.previous_rotation;
    tr.position = lerp(tr.previous_position, tr.position, u);
    tr.scale = lerp(tr.previous_scale, tr.scale, u);
    float4 q = lerp(prev_r, tr.rotation, u);
    float q2 = dot(q, q);
    tr.rotation = q2 > 1e-12 ? q * rsqrt(q2) : tr.rotation;
    return tr;
}

uint mirai_vfx_channel_count(Mirai_Vfx_Context ctx, uint resource) {
    Particle_Resource r = particle_resource(ctx.emitter, 1u + resource);
    return r.kind == PARTICLE_RESOURCE_CHANNEL ? r.count : 0u;
}

Mirai_Vfx_Birth mirai_vfx_channel_birth(Mirai_Vfx_Context ctx, uint resource, uint index) {
    Particle_Resource r = particle_resource(ctx.emitter, 1u + resource);
    Mirai_Vfx_Birth birth = (Mirai_Vfx_Birth)0;
    if (r.kind != PARTICLE_RESOURCE_CHANNEL || index >= r.count) return birth;
    Particle_Birth b = particle_birth_at(particle_frame_births() + (r.first + index) * PARTICLE_BIRTH_BYTES);
    birth.position = b.position; birth.velocity = b.velocity; birth.color = b.color;
    birth.size = b.size; birth.count = b.count; birth.values = b.values;
    return birth;
}
#include <vfx_programs.slang>

void particle_parameters(uint slot, out float4 packed[16]) {
    uint at = slot * PROGRAM_PARAMETER_BYTES;
    for (uint i = 0u; i < 16u; i++) packed[i] = asfloat(particle_data.Load4(at + i * 16u));
}

Mirai_Vfx_Context particle_program_context(uint slot, float time, float dt) {
    Mirai_Vfx_Context ctx;
    ctx.emitter = slot;
    ctx.particle = INVALID;
    ctx.values = float4(0.0);
    ctx.time = time;
    ctx.delta_time = dt;
    ctx.world = particle_emitters[slot].world;
    ctx.origin = float3(ctx.world[0].w, ctx.world[1].w, ctx.world[2].w);
    ctx.axis = particle_unit(transform_vector(ctx.world, float3(0.0, 1.0, 0.0)), float3(0.0, 1.0, 0.0));
    ctx.emitter_age = asfloat(particle_emitters[slot].data.z);
    ctx.born = particle_emitters[slot].data.w;
#ifdef PARTICLES_WRITABLE
    if ((particle_emitters[slot].range.w & PARTICLE_FLAG_BIRTHS) != 0u) ctx.born = particle_states[slot].born - particle_states[slot].births;
#endif
    ctx.birth = INVALID;
    ctx.spawned = 0u;
    ctx.iteration = 0u;
    return ctx;
}

// A particle in the world, as programs see it. Its color only for an emitter with a program:
// nothing else reads it.
Mirai_Vfx_Particle particle_program_value(uint slot, Particle p) {
    Mirai_Vfx_Particle v;
    v.position = particle_world(slot, p.position);
    v.velocity = particle_world_vector(slot, p.velocity);
    v.age = p.age; v.lifetime = p.lifetime;
    v.size = p.size; v.rotation = p.rotation; v.spin = p.spin; v.seed = p.seed;
    v.color = particle_emitters[slot].program.x != 0u ? particle_color(p) : float4(0.0);
    bool mesh = particle_emitters[slot].kinds.y == PARTICLE_RENDER_MESH;
    v.ribbon = mesh ? 0u : particle_ribbon(p);
    v.mesh = (p.flags >> MESH_CHOICE_SHIFT) & (PARTICLE_MESHES - 1u);
    return v;
}

#ifdef PARTICLES_WRITABLE
// A particle of the world back into the pool, in the space of its emitter; its color when
// color says it may have changed.
void particle_program_store(uint slot, Mirai_Vfx_Particle v, bool color, inout Particle p) {
    if ((particle_emitters[slot].range.w & PARTICLE_FLAG_LOCAL) != 0u) {
        p.position = transform_point(particle_emitters[slot].from_world, v.position);
        p.velocity = transform_vector(particle_emitters[slot].from_world, v.velocity);
    } else {
        p.position = v.position;
        p.velocity = v.velocity;
    }
    p.age = v.age; p.lifetime = v.lifetime;
    p.size = max(v.size, 0.0); p.rotation = v.rotation; p.spin = v.spin; p.seed = v.seed;
    // A Mesh particle keeps where it faces in the bits of a ribbon.
    uint mesh_bits = (PARTICLE_MESHES - 1u) << MESH_CHOICE_SHIFT;
    bool mesh = particle_emitters[slot].kinds.y == PARTICLE_RENDER_MESH;
    uint kept = (mesh ? 0xFFFFFFFFu : (1u << RIBBON_SHIFT) - 1u) & ~mesh_bits;
    p.flags = (p.flags & kept) | ((v.mesh << MESH_CHOICE_SHIFT) & mesh_bits) | (mesh ? 0u : (v.ribbon & PARTICLE_RIBBON_MASK) << RIBBON_SHIFT);
    if (color) p.color = particle_color_pack(v.color);
}

// The program of the emitter starts a particle: its Attributes from zero.
// values: those of the birth of a channel that started it.
void particle_program_initialize(uint slot, uint index, uint birth, float time, float4 values, inout Mirai_Vfx_Particle v) {
    uint program = particle_emitters[slot].program.x;
    if (program == 0u) return;
    float4 packed[16];
    particle_parameters(slot, packed);
    Mirai_Vfx_Context ctx = particle_program_context(slot, time, 0.0);
    ctx.values = values;
    ctx.particle = index;
    ctx.birth = birth;
    // The births of the frame: those its program gave, else those of its effect.
    uint4 range = particle_emitters[slot].range;
    ctx.spawned = (range.w & PARTICLE_FLAG_BIRTHS) != 0u ? particle_states[slot].births : range.z;
    mirai_vfx_initialize(program, packed, particle_attributes(slot, index), ctx, v);
}

void particle_program_update(uint slot, uint index, float time, float dt, inout Mirai_Vfx_Particle v) {
    uint program = particle_emitters[slot].program.x;
    if (program == 0u) return;
    float4 packed[16];
    particle_parameters(slot, packed);
    Mirai_Vfx_Context ctx = particle_program_context(slot, time, dt);
    ctx.particle = index;
    mirai_vfx_update(program, packed, particle_attributes(slot, index), ctx, v);
}
#endif

// The pose a particle was born with (particle_pose_at), and of a ribbon the metres from its
// head to it and its whole length.
float4 particle_pose(uint slot, uint index) { return particle_pose_unpack(particle_data.Load2(particle_pose_at(slot, index))); }
float2 particle_trail(uint slot, uint index) { return asfloat(particle_data.Load2(particle_pose_at(slot, index) + PARTICLE_TRAIL_AT)); }
#ifdef PARTICLES_WRITABLE
void particle_pose_store(uint slot, uint index, float4 pose) {
    particle_data.Store4(particle_pose_at(slot, index), uint4(particle_pose_pack(pose), 0u, 0u));
}
#endif

Particle_Look particle_draw_look(uint slot, uint index) {
    uint at = particle_draw_look_at(slot, index);
    Particle_Look look;
    look.color = asfloat(particle_data.Load4(at));
    float4 w = asfloat(particle_data.Load4(at + 16u));
    look.size = w.x; look.frame = w.y; look.random = w.z; look.given = asuint(w.w);
    for (uint i = 0u; i < 4u; i++) look.data[i] = (look.given & (1u << i)) != 0u ? asfloat(particle_data.Load4(at + 32u + i * 16u)) : float4(0.0);
    uint4 placed = particle_data.Load4(at + TURN_AT);
    look.orientation = any(placed.xy != uint2(0u)) ? particle_pose_unpack(placed.xy) : float4(0.0);
    look.scale = float3(particle_halves_unpack(placed.z), particle_halves_unpack(placed.w).x);
    look.light_color = float3(0.0); look.light_intensity = 0.0; look.light_range = 0.0; look.light_radius = 0.0;
    return look;
}
// Whether the program of a particle gives the turn of its mesh, and the scale
// of the particle along each axis: that of its effect by that of its program.
bool particle_look_turned(Particle_Look look) { return dot(look.orientation, look.orientation) > 0.0; }
float3 particle_look_scale(uint slot, Particle_Look look) { return particle_scale(slot) * look.scale; }
// Every vertex path consumes the same particle and draw look.
bool particle_vertex(uint slot, uint instance, out Particle p, out Particle_Look look,
                     out float4 pose, out Particle launch) {
    launch = (Particle)0;
    if ((particle_emitters[slot].range.w & FLAG_STATELESS) != 0u)
        return particle_stateless_eval(slot, instance, p, look, pose, launch);
    uint index = particle_drawn(slot, instance);
    p = particles[index];
    p.velocity = particle_draw_velocity(slot, p);
    look = particle_draw_look(slot, index);
    pose = particle_pose(slot, index);
    return true;
}

bool particle_mesh_vertex(uint slot, uint instance, out Particle p, out Particle_Look look,
                          out float3x3 rotation, out Particle launch) {
    rotation = (float3x3)0;
    float4 pose;
    if (!particle_vertex(slot, instance, p, look, pose, launch)) return false;
    rotation = particle_look_turned(look) ? particle_quat_matrix(look.orientation)
                                         : particle_mesh_rotation(slot, p, pose);
    return true;
}
#ifdef PARTICLES_WRITABLE
void particle_draw_look_store(uint slot, uint index, Particle_Look look) {
    uint at = particle_draw_look_at(slot, index);
    particle_data.Store4(at, asuint(look.color));
    particle_data.Store4(at + 16u, uint4(asuint(look.size), asuint(look.frame), asuint(look.random), look.given));
    for (uint i = 0u; i < 4u; i++) if ((look.given & (1u << i)) != 0u) particle_data.Store4(at + 32u + i * 16u, asuint(look.data[i]));
    // A turn that is no rotation (zero, not finite) is none.
    float turn = dot(look.orientation, look.orientation);
    uint2 turned = turn > 1e-12 && turn < 1e12 ? particle_pose_pack(look.orientation * rsqrt(turn)) : uint2(0u);
    particle_data.Store4(at + TURN_AT, uint4(turned, particle_halves_pack(look.scale.xy), particle_halves_pack(float2(look.scale.z, 0.0))));
}
#endif

// What a particle shows, after the program of its emitter.
Particle_Look particle_program_look(uint slot, uint index, Particle p) {
    Particle_Look look = particle_look(slot, p);
    uint program = particle_emitters[slot].program.x;
    if (program == 0u) return look;
    float4 packed[16];
    particle_parameters(slot, packed);
    Mirai_Vfx_Visual visual;
    visual.color = look.color; visual.size = look.size; visual.frame = look.frame; visual.data = look.data; visual.given = look.given; visual.random = look.random;
    visual.scale = look.scale; visual.orientation = look.orientation;
    visual.light_color = look.light_color; visual.light_intensity = look.light_intensity; visual.light_range = look.light_range; visual.light_radius = look.light_radius;
    Mirai_Vfx_Context ctx = particle_program_context(slot, particle_frame_step().w, 0.0);
    ctx.particle = index;
    if (mirai_vfx_render(program, packed, particle_attributes(slot, index), ctx, particle_program_value(slot, p), visual)) {
        look.color = visual.color; look.size = max(visual.size, 0.0); look.frame = visual.frame; look.data = visual.data; look.given = visual.given; look.random = saturate(visual.random);
        look.scale = max(visual.scale, float3(0.0)); look.orientation = visual.orientation;
        look.light_color = max(visual.light_color, float3(0.0)); look.light_intensity = visual.light_intensity; look.light_range = visual.light_range; look.light_radius = visual.light_radius;
    }
    return look;
}
#endif
