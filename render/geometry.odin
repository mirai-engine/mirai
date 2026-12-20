package mirai_render

import "core:math/linalg"
import "core:mem"
import "core:slice"
import "mirai:asset"
import "mirai:rhi"
import mm "mirai:std/math"
import "mirai:render/abi"

// The meshes of the scene in the two word pools (gpu_types.odin): of each
// one, a block of the vertex pool with the blocks of the levels of its root
// (levels.odin), and one of the index pool with the rows of its clusters,
// chains and levels and the material word of each slot. A cluster is read
// through its level, on the GPU (geometry.slang) as on the CPU
// (pooled_cluster), which keeps a copy of both pools and decodes a level out
// of them from the compressed block a streamed mesh keeps.

// A cut of a mesh rays trace (Gpu_Mesh_Ray): its software tree, the table of
// the triangles of its native BLAS in the index pool, the BLAS, and where
// its positions and indices are while the BLAS is built.
Mesh_Ray_Record :: struct {
	bvh_root, bvh_node_count:        u32, // none (no nodes) until rays are traced by software
	triangle_offset, triangle_count: u32,
	table_word, table_count:         u32, // a word a triangle: its cluster << 7 | its triangle; none until rays are traced by hardware
	table_opaque:                    u32, // the triangles that lead the table, those of the slots its mesh does not test, as its BLAS inputs ordered them
	blas:                            rhi.Accel,
	input_vertex, input_vertices:    u32, // f32 positions in the vertex pool, while its BLAS waits to be built
	input_index, input_indices:      u32, // u32 indices in the index pool
	posed_index_word, posed_index_count: u32, // shared u32 vertex indices in index pool for posed BLASes (first_vertex == 0)
	error:                           f32, // what a cut at it takes of each chain: the coarsest level within it (ray_cut_level)
	wanted:                          u64, // the last frame + 1 an instance wanted the cut or traced it (ray_cuts_update); 0: never
	traced:                          u64, // the last frame + 1 an instance traced it: its levels stay in the pools
}

Mesh_Record :: struct {
	primitive_revision:              u64,
	vertex_word, vertex_span:        u32, // its block of the vertex pool: the blocks of its root
	index_word, index_span:          u32, // and of the index pool
	cluster_word, cluster_count:     u32,
	chain_word, chain_count:         u32,
	level_word, level_count:         u32,
	vertex_count:                    u32, // the numbers of the vertices of all its levels
	number_count:                    u32, // of them, those of its finest levels
	finest_clusters:                 u32, // the clusters of its finest levels, first of its clusters
	slot_word, slot_count:           u32,
	tested:                          u32, // the slots whose own rows rays ask, a bit each: the BLASes of its cuts hold their triangles apart (mesh_tested)
	flags:                           u32, // MESH_FLAG_*
	pose_refs:                       u32,  // active Pose_Slots referencing this source mesh
	blas_retry:                      u64, // released bytes needed before retrying a refused cut
	retired:                         bool, // mesh_remove called while pose_refs > 0; freed when last Pose_Slot goes
	streams:                         asset.Mesh_Flags, // of the blocks of its levels (asset.mesh_level_layout)
	bounds_min, bounds_max:          Vec3,
	slab_axes:                       u32,
	triangle_count:                  u32, // of its finest levels
	rays:                            [MESH_RAY_LEVELS]Mesh_Ray_Record,
	ray_count:                       u32,
	first_instance:                  i32,
	skin_binding:                    ^Skin_Binding,
	tangent_weld_first:              u32,
	tangent_weld_count:              u32,
	tangent_normal_count:            u32,
	tangent_tangent_count:           u32,
	stream:                          ^Mesh_Stream, // of a mesh whose levels out of its root come and go (levels.odin)
	whole:                           u64, // the frame + 1 an extension last drew all of its finest levels (frame_mesh_whole); 0: none
	draw_first:                      u32,  // where its clusters start in the indices of the meshes drawn whole this frame (mesh_draws_plan), CLUSTER_DRAW_VERTICES each
	draw_listed:                     bool, // they are there this frame
	draw_written:                    bool, // and written: a mesh whose levels stream is written again each frame
	draw_moved:                      bool, // its place changed since its row of the mesh table went to the GPU
	draw_asked:                      u64,  // the frame + 1 an instance drawn whole asked for them
}

// The streams of the blocks of the levels of a mesh of flags.
@(private)
mesh_streams_of :: proc "contextless" (flags: asset.Mesh_Flags) -> asset.Mesh_Flags {
	return flags & {.Has_Colors, .Has_Uv1, .Has_Surface, .Wide_Uvs, .Exact_Places}
}

// A mesh as the pools hold it: the rows of its chains, levels and clusters,
// and the vertex pool the bases of its levels count from. Slices of the
// pools, valid until they change. A level out of the pools of a streamed
// mesh is decoded from its compressed block into scratch.
@(private)
Pooled_Mesh :: struct {
	chains:   []Gpu_Chain,
	levels:   []Gpu_Level,
	clusters: []Gpu_Cluster,
	vertices: []u32,
	streams:  asset.Mesh_Flags,
	source:   ^asset.Mesh_Geometry, // the compressed blocks of its levels; nil: every level is in vertices
	scratch:  ^Level_Scratch,
}

@(private)
record_pooled :: proc(s: ^Scene_State, m: Mesh_Record) -> (p: Pooled_Mesh) {
	if m.chain_count == 0 {return}
	p.chains = mem.slice_data_cast([]Gpu_Chain, s.indices[m.chain_word:][:m.chain_count * CHAIN_WORDS])
	p.levels = mem.slice_data_cast([]Gpu_Level, s.indices[m.level_word:][:m.level_count * LEVEL_WORDS])
	p.clusters = mem.slice_data_cast([]Gpu_Cluster, s.indices[m.cluster_word:][:m.cluster_count * CLUSTER_WORDS])
	p.vertices = s.vertices[:]
	p.streams = m.streams
	if m.stream != nil {p.source = &m.stream.geometry}
	p.scratch = &s.levels.scratch
	return
}

// A mesh about to register, read as the pools will hold it: its root from
// made.root, the other levels decoded from g into scratch.
@(private)
made_pooled :: proc(made: ^Mesh_Made, g: ^asset.Mesh_Geometry, scratch: ^Level_Scratch) -> Pooled_Mesh {
	return {
		chains = made.chains, levels = made.levels, clusters = made.clusters, vertices = made.root,
		streams = mesh_streams_of(g.flags), source = g if made.streamed else nil, scratch = scratch,
	}
}

// The words of the block of a level as the pools hold it.
@(private)
pooled_level_words :: proc "contextless" (p: Pooled_Mesh, level: u32) -> u32 {
	l := p.levels[level]
	if l.cluster_count == 0 {return u32(asset.mesh_level_layout(p.streams, l.vertex_count, 0).indices) / 4}
	last := p.clusters[l.first_cluster + l.cluster_count - 1]
	_, triangles := cluster_words(last)
	return last.triangles + triangles
}

// The block of a level of a mesh: in the vertex pool, or, out of it,
// decoded into the scratch, which holds it until another level is read. nil
// for a level that is not there and cannot be decoded.
@(private)
pooled_level_block :: proc(p: Pooled_Mesh, level: u32) -> []u32 {
	l := p.levels[level]
	words := pooled_level_words(p, level)
	if l.base != GPU_NONE {return p.vertices[l.base:][:words]}
	sc := p.scratch
	if p.source == nil || sc == nil {return nil}
	key := rawptr(raw_data(p.source.levels))
	if sc.source != key || sc.level != level {
		sc.source = nil
		g := p.source^
		if resize(&sc.block, int(g.levels[level].block_bytes)) != nil || resize(&sc.words, int(words)) != nil {return nil}
		if !asset.mesh_level_block(g, int(level), sc.block[:], &sc.decoder) {return nil}
		if !level_block_write(g, p.chains[l.chain], l.chain, level, sc.block[:], sc.words[:]) {return nil}
		sc.source, sc.level = key, level
	}
	return sc.words[:words]
}

// A cluster of a mesh and the block of its level, which its vertices and
// triangles are read from.
@(private)
Pooled_Cluster :: struct {
	cluster: Gpu_Cluster,
	chain:   Gpu_Chain,
	level:   Gpu_Level,
	block:   []u32,
	layout:  asset.Mesh_Level_Layout, // of the streams of the block, in bytes
	streams: asset.Mesh_Flags,
}

// ok false when its level cannot be read (pooled_level_block).
@(private)
pooled_cluster :: proc(p: Pooled_Mesh, ordinal: u32) -> (pc: Pooled_Cluster, ok: bool) {
	pc.cluster = p.clusters[ordinal]
	pc.level = p.levels[pc.cluster.level]
	pc.chain = p.chains[pc.level.chain]
	if pc.block = pooled_level_block(p, pc.cluster.level); pc.block == nil {return}
	pc.layout = asset.mesh_level_layout(p.streams, pc.level.vertex_count, 0)
	pc.streams = p.streams
	return pc, true
}

pc_vertex_count :: #force_inline proc "contextless" (pc: Pooled_Cluster) -> u32 {return cluster_vertex_count(pc.cluster)}
pc_triangle_count :: #force_inline proc "contextless" (pc: Pooled_Cluster) -> u32 {return cluster_triangle_count(pc.cluster)}

// The vertex of its level a vertex of a cluster is.
pc_local :: #force_inline proc "contextless" (pc: Pooled_Cluster, v: u32) -> u32 {
	return (pc.block[pc.cluster.vertices + v / 2] >> (16 * (v & 1))) & 0xffff
}

// Its number among the vertices of its mesh.
pc_number :: #force_inline proc "contextless" (pc: Pooled_Cluster, v: u32) -> u32 {return pc.level.first_number + pc_local(pc, v)}

// The vertices of the cluster a triangle of it has.
pc_triangle :: proc "contextless" (pc: Pooled_Cluster, t: u32) -> (corners: [3]u32) {
	for k in 0 ..< u32(3) {
		at := 3 * t + k
		corners[k] = (pc.block[pc.cluster.triangles + at / 4] >> (8 * (at & 3))) & 0xff
	}
	return
}

// Where a vertex of a cluster is in the space of its mesh.
pc_position :: proc "contextless" (pc: Pooled_Cluster, v: u32) -> Vec3 {
	here, _ := level_places(pc.chain, pc.streams, mem.slice_to_bytes(pc.block)[:pc.layout.attributes], int(pc_local(pc, v)))
	return here
}

// A vertex of a cluster as asset decodes it, of the slot of the cluster.
pc_vertex :: proc "contextless" (pc: Pooled_Cluster, v: u32) -> asset.Vertex {
	out := level_vertex(pc.chain, pc.streams, pc.block, pc.layout, int(pc_local(pc, v)))
	out.material = cluster_slot(pc.cluster)
	return out
}

// The surface of a vertex of a cluster of a far mesh.
pc_surface :: proc "contextless" (pc: Pooled_Cluster, v: u32) -> asset.Surface_Vertex {
	bytes := mem.slice_to_bytes(pc.block)
	return mem.slice_data_cast([]asset.Surface_Vertex, bytes[pc.layout.surfaces:pc.layout.indices])[pc_local(pc, v)]
}

// Vertex v of the block of a level as asset decodes it, without its slot.
@(private)
level_vertex :: proc "contextless" (chain: Gpu_Chain, streams: asset.Mesh_Flags, block: []u32, layout: asset.Mesh_Level_Layout, v: int) -> (out: asset.Vertex) {
	bytes := mem.slice_to_bytes(block)
	out.position, _ = level_places(chain, streams, bytes[:layout.attributes], v)
	next_tangent: u32
	if .Wide_Uvs in streams {
		a := mem.slice_data_cast([]asset.Vertex_Attributes_Wide, bytes[layout.attributes:layout.uv1s])[v]
		out.normal, next_tangent, out.uv = a.normal, a.next_tangent, a.uv
	} else {
		a := mem.slice_data_cast([]asset.Vertex_Attributes, bytes[layout.attributes:layout.uv1s])[v]
		out.normal, next_tangent, out.uv = a.normal, a.next_tangent, uv_in_box(a.uv, chain.uv)
	}
	tangent, sign := mm.tangent_angle_unpack(out.normal, u16(next_tangent >> 16))
	out.tangent = mm.tangent_pack(tangent, sign)
	out.uv1 = out.uv
	if .Has_Uv1 in streams {
		if .Wide_Uvs in streams {
			out.uv1 = mem.slice_data_cast([]asset.Vertex_Uv1_Wide, bytes[layout.uv1s:layout.colors])[v].uv
		} else {
			out.uv1 = uv_in_box(mem.slice_data_cast([]asset.Vertex_Uv1, bytes[layout.uv1s:layout.colors])[v].uv, chain.uv1)
		}
	}
	out.color = mem.slice_data_cast([]u32, bytes[layout.colors:layout.surfaces])[v] if .Has_Colors in streams else 0xffffffff
	return
}

@(private = "file")
uv_in_box :: #force_inline proc "contextless" (uv: [2]u16, box: [4]f32) -> [2]f32 {
	return box.xy + box.zw * [2]f32{f32(uv.x), f32(uv.y)} / 65535
}

// The corners of a triangle of a cluster, in the space of the mesh.
cluster_triangle_positions :: proc "contextless" (pc: Pooled_Cluster, t: u32) -> (a, b, c: Vec3) {
	corners := pc_triangle(pc, t)
	return pc_position(pc, corners[0]), pc_position(pc, corners[1]), pc_position(pc, corners[2])
}

// The corners of the triangle a primitive names, in the space of the mesh;
// zero while its level cannot be read.
@(private)
pooled_primitive_positions :: proc(p: Pooled_Mesh, primitive: u32) -> (a, b, c: Vec3) {
	pc, ok := pooled_cluster(p, primitive >> PRIMITIVE_TRIANGLE_BITS)
	if !ok {return}
	return cluster_triangle_positions(pc, primitive & (1 << PRIMITIVE_TRIANGLE_BITS - 1))
}

// The triangles of a cut rays trace and what makes their trees: for every
// triangle, its cluster << 7 | its triangle, in the order of the clusters.
Mesh_Ray_Cut :: struct {
	primitives: []u32,
	nodes:      []Gpu_Bvh_Node,     // the software tree, with software
	triangles:  []Gpu_Bvh_Triangle,
	error:      f32,
}
// The cuts a mesh is traced with, its finest levels first: made on any
// thread ahead of mesh_add_geometry, or by it.
Mesh_Rays :: struct {
	cuts:       [MESH_RAY_LEVELS]Mesh_Ray_Cut,
	count:      int,
	software:   bool, // the cuts have their trees
	allocator:  mem.Allocator,
}

mesh_rays_destroy :: proc(rays: ^Mesh_Rays) {
	for cut in rays.cuts[:rays.count] {
		delete(cut.primitives, rays.allocator)
		delete(cut.nodes, rays.allocator)
		delete(cut.triangles, rays.allocator)
	}
	rays^ = {}
}

// What a job makes of a mesh ahead of mesh_add_geometry (mesh_ahead_make),
// so that the frame that registers it walks none of its geometry: its rows
// and root, its cuts, the check of its geometry with its slots, what the
// record derives from its vertices, and the stream of a mesh whose levels
// stream.
Mesh_Ahead :: struct {
	made:      Mesh_Made,
	rays:      Mesh_Rays,
	stream:    ^Mesh_Stream, // the renderer takes it, and leaves nil
	slots:     int,          // the slots it was checked with; 0: not checked, nor is slab_axes its own
	slab_axes: u32,
}

// The rows, root and cuts of a mesh (mesh_made_build, mesh_rays_build), in
// allocator, and the rest of what registering it with slots slots derives
// from its geometry, with the stream of its levels in keep, where it lives
// until the mesh goes: one any thread frees in. Any thread. False without
// memory or for geometry that does not hold together, with what it made
// kept: the renderer makes the rest or refuses it.
mesh_ahead_make :: proc(g: asset.Mesh_Geometry, slots: int, software: bool, keep: mem.Allocator, allocator := context.allocator) -> (ahead: Mesh_Ahead, ok: bool) {
	g := g
	if slots < 1 || !mesh_geometry_check(g, slots) {return}
	ahead.made = mesh_made_build(g, allocator) or_return
	scratch: Level_Scratch
	if !level_scratch_init(&scratch, context.temp_allocator) {return}
	defer level_scratch_destroy(&scratch)
	p := made_pooled(&ahead.made, &g, &scratch)
	errors, count := ray_errors_choose(p, ahead.made.roots if ahead.made.streamed else nil)
	ahead.rays = mesh_rays_build(p, errors[:count], software, allocator) or_return
	if ahead.made.streamed {
		if ahead.stream = mesh_stream_build(g, &ahead.made, &ahead.rays, keep); ahead.stream == nil {return}
	}
	ahead.slots, ahead.slab_axes = slots, mesh_slab_axes(p, g.bounds_min, g.bounds_max)
	return ahead, true
}

mesh_ahead_destroy :: proc(ahead: ^Mesh_Ahead) {
	mesh_made_destroy(&ahead.made)
	mesh_rays_destroy(&ahead.rays)
	mesh_stream_free(ahead.stream)
	ahead^ = {}
}

// Whether the geometry of a mesh holds together as the renderer reads it,
// with slots slots: its skin and morphs come apart (skin_create), and the
// rig was checked with the whole mesh. Linear in its size.
@(private)
mesh_geometry_check :: proc(g: asset.Mesh_Geometry, slots: int) -> bool {
	if len(g.chains) == 0 || slots > asset.MESH_MAX_SLOTS {return false}
	flags := g.flags - {.Skinned}
	info := asset.Mesh_Info{
		vertex_count = g.vertex_count, index_count = g.index_count, triangle_count = g.triangle_count,
		bounds_min = g.bounds_min, bounds_max = g.bounds_max, flags = flags, position_step = g.position_step,
	}
	view := asset.Mesh_View{info = &info, geometry = g}
	view.skin, view.next, view.morphs, view.morph_deltas, view.morph_step, view.flags = nil, nil, nil, nil, 0, flags
	ids := make([]asset.Material_Slot, slots, context.temp_allocator)
	for &slot, at in ids {slot.id = u32(at)}
	view.slots = ids
	return asset.mesh_check(view) && asset.mesh_check_indices(view)
}

// The level of a chain a cut at error takes: the coarsest with triangles
// whose error is within it.
@(private)
ray_cut_level :: proc "contextless" (levels: []Gpu_Level, chain: Gpu_Chain, error: f32) -> (local: u32) {
	for j in 1 ..< chain.level_count - 1 {
		if levels[chain.first_level + j].error > error {break}
		local = j
	}
	return
}

// The triangles of each level of a mesh.
@(private = "file")
level_triangles :: proc(p: Pooled_Mesh) -> []u32 {
	triangles := make([]u32, len(p.levels), context.temp_allocator)
	for l, k in p.levels {
		for c in p.clusters[l.first_cluster:][:l.cluster_count] {triangles[k] += cluster_triangle_count(c)}
	}
	return triangles
}

// The errors of the cuts rays trace far away: the first whose triangles
// drop to a quarter of those of the finest levels, then to a sixteenth and a
// sixty-fourth; none for a small mesh. Of a mesh with levels out of its root
// (roots: the finest level of each chain there), the coarsest cut takes the
// root alone, which is always there: when the cuts fall short of it, one
// more is added there, or the last is raised to it.
@(private)
ray_errors_choose :: proc(p: Pooled_Mesh, roots: []u32) -> (errors: [MESH_RAY_LEVELS - 1]f32, count: int) {
	triangles := level_triangles(p)
	taken :: proc(p: Pooled_Mesh, triangles: []u32, error: f32) -> (count: u32) {
		for chain in p.chains {count += triangles[chain.first_level + ray_cut_level(p.levels, chain, error)]}
		return
	}
	whole := u32(0)
	for chain in p.chains {whole += triangles[chain.first_level]}
	if whole >= 4 * CLUSTER_TRIANGLES {
		candidates := make([dynamic]f32, 0, len(p.levels), context.temp_allocator)
		for chain in p.chains {
			for j in 1 ..< chain.level_count - 1 {append(&candidates, p.levels[chain.first_level + j].error)}
		}
		slice.sort(candidates[:])
		share := f32(0.25)
		for e in candidates {
			if count == len(errors) {break}
			if e <= 0 || count > 0 && e <= errors[count - 1] {continue}
			if f32(taken(p, triangles, e)) > share * f32(whole) {continue}
			errors[count] = e
			count += 1
			share *= 0.25
		}
	}
	if roots == nil {return}
	need := f32(0)
	for chain, k in p.chains {need = max(need, p.levels[chain.first_level + roots[k]].error)}
	if count > 0 && errors[count - 1] >= need {return}
	at := min(count, len(errors) - 1)
	errors[at] = need
	count = at + 1
	return
}

// The cuts of a mesh rays trace: its finest levels, and a coarser one at
// each of errors, with their software trees when software is set. Any
// thread; what it returns is in allocator. False without memory or with a
// level that cannot be read.
@(private)
mesh_rays_build :: proc(p: Pooled_Mesh, errors: []f32, software: bool, allocator := context.allocator) -> (rays: Mesh_Rays, ok: bool) {
	rays.allocator, rays.software = allocator, software
	defer if !ok {mesh_rays_destroy(&rays)}
	for k in 0 ..< 1 + min(len(errors), MESH_RAY_LEVELS - 1) {
		e := errors[k - 1] if k > 0 else 0
		cut := &rays.cuts[k]
		cut.error = e
		rays.count = k + 1
		count := 0
		for chain in p.chains {
			l := p.levels[chain.first_level + (ray_cut_level(p.levels, chain, e) if k > 0 else 0)]
			for c in p.clusters[l.first_cluster:][:l.cluster_count] {count += int(cluster_triangle_count(c))}
		}
		error: mem.Allocator_Error
		if cut.primitives, error = make([]u32, count, allocator); error != nil {return}
		at := 0
		for chain in p.chains {
			l := p.levels[chain.first_level + (ray_cut_level(p.levels, chain, e) if k > 0 else 0)]
			for ordinal in l.first_cluster ..< l.first_cluster + l.cluster_count {
				for t in 0 ..< cluster_triangle_count(p.clusters[ordinal]) {
					cut.primitives[at] = ordinal << PRIMITIVE_TRIANGLE_BITS | t
					at += 1
				}
			}
		}
		if software && !cut_tree(p, cut, allocator) {return}
	}
	return rays, true
}

// A primitive a ray meets: its cluster among those of the mesh, then its triangle.
PRIMITIVE_TRIANGLE_BITS :: abi.PRIMITIVE_TRIANGLE_BITS
#assert(1 << PRIMITIVE_TRIANGLE_BITS >= CLUSTER_TRIANGLES)

// The software tree of a cut over its triangles at rest.
@(private = "file")
cut_tree :: proc(p: Pooled_Mesh, cut: ^Mesh_Ray_Cut, allocator: mem.Allocator) -> bool {
	items, items_error := make([]mm.Aabb, len(cut.primitives), allocator)
	if items_error != nil {return false}
	defer delete(items, allocator)
	corners, corners_error := make([][3]Vec3, len(cut.primitives), allocator)
	if corners_error != nil {return false}
	defer delete(corners, allocator)
	// The clusters of a level follow one another: each level decodes once.
	last := GPU_NONE
	pc: Pooled_Cluster
	for primitive, t in cut.primitives {
		ordinal := primitive >> PRIMITIVE_TRIANGLE_BITS
		if ordinal != last {
			ok: bool
			if pc, ok = pooled_cluster(p, ordinal); !ok {return false}
			last = ordinal
		}
		a, b, c := cluster_triangle_positions(pc, primitive & (1 << PRIMITIVE_TRIANGLE_BITS - 1))
		corners[t] = {a, b, c}
		items[t] = {linalg.min(linalg.min(a, b), c), linalg.max(linalg.max(a, b), c)}
	}
	nodes := make([dynamic]Gpu_Bvh_Node, 0, 0, allocator)
	order := make([dynamic]u32, 0, 0, allocator)
	defer delete(order)
	if !bvh_build(items, 4, &nodes, &order) {delete(nodes); return false}
	cut.nodes = nodes[:]
	error: mem.Allocator_Error
	cut.triangles, error = make([]Gpu_Bvh_Triangle, len(order), allocator)
	if error != nil {return false}
	for index, at in order {
		primitive := cut.primitives[index]
		q := corners[index]
		slot := cluster_slot(p.clusters[primitive >> PRIMITIVE_TRIANGLE_BITS])
		cut.triangles[at] = {v0 = q[0], primitive = primitive, v1 = q[1], slot = slot, v2 = {q[2].x, q[2].y, q[2].z, 0}}
	}
	return true
}

// Registers the geometry of a mesh, as asset.mesh_chains_make made it or a
// file holds it: the rows of its chains, levels and clusters and the blocks
// of its root are copied into the pools once, and its levels out of the root
// come and go (levels.odin). given_words is the material word of each slot
// (the row of the material table, and its source slot << 24); none is one
// slot of row 0. ahead: what a job made of it (mesh_ahead_make), whose
// stream it takes; nil, or without cuts, makes it here. A load transaction:
// the GPU takes it with the next frame or renderer_commit_geometry. False
// for geometry that does not hold together or more than asset.MESH_MAX_SLOTS
// slots.
mesh_add_geometry :: proc(r: ^Renderer, g: asset.Mesh_Geometry, given_words: []u32, ahead: ^Mesh_Ahead = nil, caller := #caller_location) -> (Mesh_Handle, bool) {
	render_zone(r, "mesh register")
	handle, ok := mesh_register(r, g, given_words, ahead, nil)
	if ok && r.transfers != nil {
		e := upload_make(&r.scene, handle)
		transfer_event(r, .Mesh, u32(handle), upload_bytes(&e), caller = caller)
	}
	return handle, ok
}

// mesh_add_geometry, or, with later, the blocks of its root, its clusters
// and the tables and trees of the cuts of ahead are taken in the pools
// without being written: later is the upload that writes them as it sends
// them (Upload_Fill), and reads ahead until then.
@(private)
mesh_register :: proc(r: ^Renderer, g: asset.Mesh_Geometry, given_words: []u32, ahead: ^Mesh_Ahead, later: ^Geometry_Upload) -> (Mesh_Handle, bool) {
	s := &r.scene
	if len(g.chains) == 0 || len(given_words) > asset.MESH_MAX_SLOTS {return 0, false}
	g := g
	default_word := [1]u32{0}
	slot_words := given_words if len(given_words) > 0 else default_word[:]
	ready := ahead != nil && ahead.rays.count > 0 && len(ahead.made.chains) > 0
	checked := ready && ahead.slots == len(slot_words)
	if !checked && !mesh_geometry_check(g, len(slot_words)) {return 0, false}
	for word in slot_words {
		if !materials_reach(r, word & 0xffffff) {return 0, false}
	}
	built: Mesh_Made
	made := &ahead.made if ready else &built
	if !ready {
		ok: bool
		if built, ok = mesh_made_build(g, r.allocator); !ok {return 0, false}
	}
	defer if made == &built {mesh_made_destroy(&built)}
	scratch: Level_Scratch
	if !level_scratch_init(&scratch, r.allocator) {return 0, false}
	defer level_scratch_destroy(&scratch)
	pooled := made_pooled(made, &g, &scratch)
	own: Mesh_Rays
	given := &ahead.rays if ready else nil
	if given == nil || !r.hardware_rt && !given.software {
		errors, count := ray_errors_choose(pooled, made.roots if made.streamed else nil)
		ok: bool
		if own, ok = mesh_rays_build(pooled, errors[:count], !r.hardware_rt, r.allocator); !ok {return 0, false}
		given = &own
	}
	defer if given == &own {mesh_rays_destroy(&own)}
	if !mesh_room(r, made^, len(slot_words), given) {
		s.refused.meshes += 1
		s.refused.triangles += u64(g.triangle_count)
		set_error(r, "the GPU has no memory for a mesh of %d triangles (renderer_stats().problem)", g.triangle_count)
		return 0, false
	}

	record := Mesh_Record{
		vertex_count = made.vertex_count, number_count = made.number_count, finest_clusters = made.finest_clusters, streams = mesh_streams_of(g.flags),
		bounds_min = g.bounds_min, bounds_max = g.bounds_max, triangle_count = g.triangle_count,
	}
	record.flags = MESH_FLAG_CLOSED if .Closed in g.flags else 0
	started := false
	drop :: proc(r: ^Renderer, stream: ^Mesh_Stream, started: bool) {
		if stream == nil {return}
		if started {range_add(&r.scene.levels.chain_free, {stream.chain_first, u32(len(stream.geometry.chains))})}
		mesh_stream_free(stream)
	}
	if made.streamed {
		record.flags |= MESH_FLAG_STREAMED
		if ready && ahead.stream != nil {
			record.stream, ahead.stream = ahead.stream, nil
		} else if record.stream = mesh_stream_build(g, made, given, r.allocator); record.stream == nil {return 0, false}
		if !mesh_stream_start(r, record.stream) {
			mesh_stream_free(record.stream)
			return 0, false
		}
		started = true
	}
	record.cluster_count, record.chain_count, record.level_count, record.slot_count = u32(len(made.clusters)), u32(len(made.chains)), u32(len(made.levels)), u32(len(slot_words))
	record.ray_count = u32(given.count)
	for cut, k in given.cuts[:given.count] {record.rays[k].error = cut.error}
	handle: Mesh_Handle
	// Room first for its record and for its place among the streamed: the mesh is not left without them.
	if len(s.free_meshes) == 0 && !pool_reserve(&s.meshes, 1) || record.stream != nil && !pool_reserve(&s.levels.streamed, 1) {
		drop(r, record.stream, started)
		return 0, false
	}
	// What ahead holds is there until the upload went; what was made here goes now.
	deferred := later != nil && made == &ahead.made
	if later != nil {
		if !mesh_reserve(s, made^, slot_words, &record, !deferred) {
			drop(r, record.stream, started)
			return 0, false
		}
		handle = mesh_place(r, record)
	} else {
		// And in the pools for its blocks, its tables and its trees: they are written whole or not at all.
		vertices, indices, nodes, triangles := mesh_pool_counts(made^, len(slot_words), given, r.hardware_rt)
		if !pool_reserve(&s.vertices, vertices) || !pool_reserve(&s.indices, indices) || !pool_reserve(&s.blas_nodes, nodes) || !pool_reserve(&s.blas_triangles, triangles) {
			drop(r, record.stream, started)
			return 0, false
		}
		vertex_start, index_start := u32(len(s.vertices)), u32(len(s.indices))
		append(&s.vertices, ..made.root)
		append(&s.indices, ..mem.slice_data_cast([]u32, made.clusters))
		record.chain_word = u32(len(s.indices)) - index_start
		append(&s.indices, ..mem.slice_data_cast([]u32, made.chains))
		record.level_word = u32(len(s.indices)) - index_start
		append(&s.indices, ..mem.slice_data_cast([]u32, made.levels))
		record.slot_word = u32(len(s.indices)) - index_start
		append(&s.indices, ..slot_words)
		record.cluster_word = 0
		handle = mesh_store(r, record, vertex_start, index_start)
	}
	m := &s.meshes[handle]
	if m.stream != nil {
		m.stream.mesh = u32(handle)
		append(&s.levels.streamed, u32(handle))
	}
	m.slab_axes = ahead.slab_axes if checked else mesh_slab_axes(pooled, m.bounds_min, m.bounds_max)
	m.tested = mesh_tested(s, m^)
	// Cuts made here go now: nothing keeps them for the upload.
	rays_deferred := later != nil && given != &own
	if given.software && !mesh_rays_publish(r, m, given^, rays_deferred) ||
	   r.hardware_rt && !mesh_tables_publish(r, m, given^, rays_deferred) {
		mesh_release_final(r, handle)
		return 0, false
	}
	if later != nil {
		from := Upload_From{rays = given if rays_deferred else nil}
		if deferred {from.root, from.clusters = made.root, made.clusters}
		later^ = upload_make(s, handle, &from)
	}
	return handle, true
}

// Takes the blocks of a mesh in the pools for record and writes the rows of
// its chains and levels and its slots, and, with write, its clusters and the
// blocks of its root, which are otherwise its upload's to write. False
// without memory, with nothing taken.
@(private = "file")
mesh_reserve :: proc(s: ^Scene_State, made: Mesh_Made, slot_words: []u32, record: ^Mesh_Record, write: bool) -> bool {
	clusters := u32(len(made.clusters)) * CLUSTER_WORDS
	chains := u32(len(made.chains)) * CHAIN_WORDS
	levels := u32(len(made.levels)) * LEVEL_WORDS
	index_words := clusters + chains + levels + u32(len(slot_words))
	vertex_words := u32(len(made.root))
	vertex_word, taken := pool_take(&s.vertices, &s.pool_free[.Vertex], vertex_words)
	if !taken {return false}
	index_word: u32
	if index_word, taken = pool_take(&s.indices, &s.pool_free[.Index], index_words); !taken {
		pool_release(&s.vertices, &s.pool_free[.Vertex], vertex_word, vertex_words)
		return false
	}
	block := s.indices[index_word:][:index_words]
	copy(block[clusters:], mem.slice_data_cast([]u32, made.chains))
	copy(block[clusters + chains:], mem.slice_data_cast([]u32, made.levels))
	copy(block[clusters + chains + levels:], slot_words)
	if write {
		copy(block, mem.slice_data_cast([]u32, made.clusters))
		copy(s.vertices[vertex_word:][:vertex_words], made.root)
	}
	record.vertex_word, record.vertex_span = vertex_word, vertex_words
	record.index_word, record.index_span = index_word, index_words
	record.cluster_word, record.chain_word = index_word, index_word + clusters
	record.level_word, record.slot_word = index_word + clusters + chains, index_word + clusters + chains + levels
	mesh_rows_place(s, record^)
	return true
}

// The rows of the levels and chains of a mesh whose blocks are in place say
// where: the bases of the levels of its root count from its block of the
// vertex pool, and its chains have their entries among those the views ask for.
@(private = "file")
mesh_rows_place :: proc(s: ^Scene_State, m: Mesh_Record) {
	for &l in mem.slice_data_cast([]Gpu_Level, s.indices[m.level_word:][:m.level_count * LEVEL_WORDS]) {
		if l.base != GPU_NONE {l.base += m.vertex_word}
	}
	if m.stream == nil {return}
	for &c, k in mem.slice_data_cast([]Gpu_Chain, s.indices[m.chain_word:][:m.chain_count * CHAIN_WORDS]) {
		c.wanted = m.stream.chain_first + u32(k)
	}
}

// Room in the pools for the root of a mesh, its rows and its trees.
@(private = "file")
mesh_room :: proc(r: ^Renderer, made: Mesh_Made, slots: int, rays: ^Mesh_Rays) -> bool {
	vertices, indices, nodes, triangles := mesh_pool_counts(made, slots, rays, r.hardware_rt)
	return pool_room(r, .Vertex, vertices) && pool_room(r, .Index, indices) && pool_room(r, .Node, nodes) && pool_room(r, .Triangle, triangles)
}

// What the pools take of a mesh: words of the vertex and index pools, nodes and triangles of the trees.
@(private = "file")
mesh_pool_counts :: proc(made: Mesh_Made, slots: int, rays: ^Mesh_Rays, hardware: bool) -> (vertices, indices, nodes, triangles: int) {
	vertices = len(made.root)
	indices = len(made.clusters) * CLUSTER_WORDS + len(made.chains) * CHAIN_WORDS + len(made.levels) * LEVEL_WORDS + slots
	if rays == nil {return}
	for cut in rays.cuts[:rays.count] {
		if hardware {indices += len(cut.primitives)}
		if rays.software {nodes += len(cut.nodes); triangles += len(cut.triangles)}
	}
	return
}

// Cost of an immediate mesh of what a job made of it (mesh_ahead_make),
// including the inputs of the native BLAS of the cut it always has. Its
// other levels and optional cuts follow demand.
mesh_add_bytes :: proc(ahead: ^Mesh_Ahead, slots: int, hardware: bool) -> int {
	if ahead == nil || len(ahead.made.chains) == 0 {return 0}
	rays := &ahead.rays
	vertices, indices, nodes, triangles := mesh_pool_counts(ahead.made, max(slots, 1), rays, hardware)
	if hardware && rays.count > 0 && rays.count <= len(rays.cuts) {
		always := rays.count - 1 if ahead.made.streamed else 0
		vertices += 9 * len(rays.cuts[always].primitives)
		indices += 3 * len(rays.cuts[always].primitives)
	}
	return (vertices + indices) * size_of(u32) + nodes * size_of(Gpu_Bvh_Node) + triangles * size_of(Gpu_Bvh_Triangle)
}

// The trees of the cuts of a mesh into the pools of the software BVH; taken
// alone, for its upload to write (mesh_register).
@(private)
mesh_rays_publish :: proc(r: ^Renderer, m: ^Mesh_Record, rays: Mesh_Rays, taken := false) -> bool {
	s := &r.scene
	for k in 0 ..< rays.count {
		cut := rays.cuts[k]
		ray := &m.rays[k]
		if ray.bvh_node_count > 0 || len(cut.nodes) == 0 {continue}
		if !pool_room(r, .Node, len(cut.nodes)) || !pool_room(r, .Triangle, len(cut.triangles)) {return false}
		nodes, triangles := u32(len(cut.nodes)), u32(len(cut.triangles))
		if taken {
			first_node, first_triangle: u32
			ok: bool
			if first_node, ok = pool_take(&s.blas_nodes, &s.pool_free[.Node], nodes); !ok {return false}
			if first_triangle, ok = pool_take(&s.blas_triangles, &s.pool_free[.Triangle], triangles); !ok {
				pool_release(&s.blas_nodes, &s.pool_free[.Node], first_node, nodes)
				return false
			}
			ray.bvh_root, ray.triangle_offset = first_node, first_triangle
		} else {
			first_node, first_triangle := u32(len(s.blas_nodes)), u32(len(s.blas_triangles))
			append(&s.blas_nodes, ..cut.nodes)
			append(&s.blas_triangles, ..cut.triangles)
			ray.bvh_root = pool_store(&s.blas_nodes, &s.pool_free[.Node], &s.pool_dirty[.Node], first_node)
			ray.triangle_offset = pool_store(&s.blas_triangles, &s.pool_free[.Triangle], &s.pool_dirty[.Triangle], first_triangle)
		}
		ray.bvh_node_count, ray.triangle_count = nodes, triangles
	}
	s.geometry_dirty = true
	return true
}

// The tables of the triangles of the cuts of a mesh, which name where each
// primitive of their native BLAS comes from; taken alone, for its upload to
// write (mesh_register).
@(private)
mesh_tables_publish :: proc(r: ^Renderer, m: ^Mesh_Record, rays: Mesh_Rays, taken := false) -> bool {
	s := &r.scene
	for k in 0 ..< rays.count {
		cut := rays.cuts[k]
		ray := &m.rays[k]
		if ray.table_count > 0 || len(cut.primitives) == 0 {continue}
		if !pool_room(r, .Index, len(cut.primitives)) {return false}
		count := u32(len(cut.primitives))
		if taken {
			first, ok := pool_take(&s.indices, &s.pool_free[.Index], count)
			if !ok {return false}
			ray.table_word = first
		} else {
			first := u32(len(s.indices))
			append(&s.indices, ..cut.primitives)
			ray.table_word = pool_store(&s.indices, &s.pool_free[.Index], &s.pool_dirty[.Index], first)
		}
		ray.table_count = count
	}
	s.geometry_dirty = true
	return true
}

// The cuts of a mesh registered while rays were traced the other way: its
// trees by software, or its tables by hardware, from the pools.
@(private)
mesh_rays_complete :: proc(r: ^Renderer, handle: u32, software := true) -> bool {
	s := &r.scene
	m := &s.meshes[handle]
	if m.vertex_count == 0 {return true}
	if software && m.rays[0].bvh_node_count > 0 || !software && m.rays[0].table_count > 0 {return true}
	mesh_filled(s, handle)
	errors: [MESH_RAY_LEVELS - 1]f32
	for ray, k in m.rays[1:max(m.ray_count, 1)] {errors[k] = ray.error}
	rays, ok := mesh_rays_build(record_pooled(s, m^), errors[:max(m.ray_count, 1) - 1], software, r.allocator)
	if !ok {return false}
	defer mesh_rays_destroy(&rays)
	if software {
		if !mesh_rays_publish(r, m, rays) {return false}
	} else {
		words := 0
		for cut in rays.cuts[:rays.count] {words += len(cut.primitives)}
		if !pool_room(r, .Index, words) || !pool_reserve(&s.indices, words) ||
		   !mesh_tables_publish(r, m, rays) {return false}
	}
	poses_source_rays_completed(r, Mesh_Handle(handle))
	range_add(&s.mesh_dirty, {handle, 1})
	return true
}

// The row of the mesh table of a record.
@(private)
gpu_mesh :: proc(m: Mesh_Record) -> Gpu_Mesh {
	row := Gpu_Mesh{
		cluster_word = m.cluster_word, cluster_count = m.cluster_count, level_word = m.level_word, level_count = m.level_count,
		chain_word = m.chain_word, chain_count = m.chain_count, vertex_count = m.vertex_count, slot_word = m.slot_word,
		flags = m.flags, slab_axes = m.slab_axes, number_count = m.number_count, finest_clusters = m.finest_clusters,
		bounds_min = {m.bounds_min.x, m.bounds_min.y, m.bounds_min.z, 0}, bounds_max = {m.bounds_max.x, m.bounds_max.y, m.bounds_max.z, 0},
		draw_first = m.draw_first if m.draw_listed else GPU_NONE,
	}
	for ray, k in m.rays {row.rays[k] = {ray.bvh_root, ray.triangle_offset, ray.table_word, ray.table_opaque}}
	// A mesh traces its finest levels where it has no coarser cut.
	for k in m.ray_count ..< MESH_RAY_LEVELS {row.rays[k] = row.rays[0]}
	return row
}

// Gives a mesh its blocks of the pools, appended from vertex_start and
// index_start with every word of the record and the base of every level of
// its root relative to them, and its handle: the slot a removed mesh left,
// or a new one.
@(private)
mesh_store :: proc(r: ^Renderer, record: Mesh_Record, vertex_start, index_start: u32) -> Mesh_Handle {
	s := &r.scene
	record := record
	record.vertex_span = u32(len(s.vertices)) - vertex_start
	record.index_span = u32(len(s.indices)) - index_start
	record.vertex_word = pool_store(&s.vertices, &s.pool_free[.Vertex], &s.pool_dirty[.Vertex], vertex_start)
	record.index_word = pool_store(&s.indices, &s.pool_free[.Index], &s.pool_dirty[.Index], index_start)
	for word in ([]^u32{&record.cluster_word, &record.chain_word, &record.level_word, &record.slot_word}) {word^ += record.index_word}
	mesh_rows_place(s, record)
	return mesh_place(r, record)
}

// Gives a mesh whose blocks are in place its handle: the slot a removed mesh
// left, or a new one.
@(private)
mesh_place :: proc(r: ^Renderer, record: Mesh_Record) -> Mesh_Handle {
	s := &r.scene
	record := record
	s.primitive_revision += 1
	record.primitive_revision = s.primitive_revision
	record.first_instance = -1
	// No instance shows it yet: those that come mark the light around them.
	s.geometry_dirty = true
	s.triangle_total += u64(record.triangle_count)
	if len(s.free_meshes) > 0 {
		at := pop(&s.free_meshes)
		s.meshes[at] = record
		range_add(&s.mesh_dirty, {at, 1})
		return Mesh_Handle(at)
	}
	append(&s.meshes, record)
	range_add(&s.mesh_dirty, {u32(len(s.meshes) - 1), 1})
	return Mesh_Handle(len(s.meshes) - 1)
}

// Bit per object axis across which every vertex of the finest levels lies on
// one of the two faces of the box: across it the mesh is a slab between two
// parallel planes. None when a level cannot be read.
@(private)
mesh_slab_axes :: proc(p: Pooled_Mesh, bounds_min, bounds_max: Vec3) -> u32 {
	size := bounds_max - bounds_min
	tolerance := 1e-4 * max(size.x, size.y, size.z)
	axes := u32(0b111)
	for chain in p.chains {
		l := p.levels[chain.first_level]
		block := pooled_level_block(p, chain.first_level)
		if block == nil {return 0}
		places := mem.slice_to_bytes(block)[:asset.mesh_level_layout(p.streams, l.vertex_count, 0).attributes]
		for v in 0 ..< int(l.vertex_count) {
			position, _ := level_places(chain, p.streams, places, v)
			for a in 0 ..< 3 {
				if min(position[a] - bounds_min[a], bounds_max[a] - position[a]) > tolerance {axes &~= 1 << u32(a)}
			}
			if axes == 0 {return 0}
		}
	}
	return axes
}

BLAS_INPUT_BYTES :: 3 * (size_of(Vec3) + size_of(u32)) // per decoded triangle

// The triangles of the cuts of a mesh blas_inputs_add would take now.
@(private)
blas_inputs_cost :: proc(r: ^Renderer, m: ^Mesh_Record) -> (triangles: int) {
	for ray, k in m.rays[:m.ray_count] {
		if ray.blas != 0 || ray.table_count == 0 || ray.input_indices > 0 || !ray_cut_wanted(r, m^, k) {continue}
		triangles += int(ray.table_count)
	}
	return
}

// The positions and indices of each cut of a mesh that lacks its native BLAS,
// in the pools for the build, in the order table_partition gives its table:
// decoded from the clusters at rest, or the posed vertices of a pose, whose
// indices stay while it is refit. The inputs of a mesh at rest go back to
// the pools at the next publication, once the GPU took them. The clusters
// and the tables it reads are in the pools it grows: it makes room for all it
// adds before it reads them, so that no append moves them. later: their room
// is taken without being written, for the uploads of the frames to decode
// them as they go (blas_inputs_queue). The words it added; false without
// memory, with nothing taken.
@(private)
blas_inputs_add :: proc(r: ^Renderer, m: ^Mesh_Record, later := false, mandatory := false) -> (words: int, ok: bool) {
	s := &r.scene
	vertices, indices := 0, 0
	for ray, k in m.rays[:m.ray_count] {
		if mandatory && k != ray_cut_always(m^) {continue}
		if ray.blas != 0 || ray.table_count == 0 || ray.input_indices > 0 || !ray_cut_wanted(r, m^, k) {continue}
		vertices += int(ray.table_count) * 9
		indices += int(ray.table_count) * 3
	}
	if !pool_room(r, .Vertex, vertices) || !pool_room(r, .Index, indices) {return 0, false}
	if !pool_reserve(&s.vertices, vertices) || !pool_reserve(&s.indices, indices) {return 0, false}
	p := record_pooled(s, m^)
	for &ray, k in m.rays[:m.ray_count] {
		if mandatory && k != ray_cut_always(m^) {continue}
		if ray.blas != 0 || ray.table_count == 0 || ray.input_indices > 0 || !ray_cut_wanted(r, m^, k) {continue}
		// Reservation above covers both takes even when the free lists are empty.
		ray.input_vertices, ray.input_indices = ray.table_count * 9, ray.table_count * 3
		ray.input_vertex, _ = pool_take(&s.vertices, &s.pool_free[.Vertex], ray.input_vertices)
		ray.input_index, _ = pool_take(&s.indices, &s.pool_free[.Index], ray.input_indices)
		primitives := s.indices[ray.table_word:][:ray.table_count]
		ray.table_opaque = table_partition(p, m.tested, primitives)
		if !later && m.tested != 0 {range_add(&s.pool_dirty[.Index], {ray.table_word, ray.table_count})}
		if later {continue}
		blas_input_positions(p, primitives, s.vertices[ray.input_vertex:][:ray.input_vertices])
		blas_input_indices(s.indices[ray.input_index:][:ray.input_indices], 0)
		range_add(&s.pool_dirty[.Vertex], {ray.input_vertex, ray.input_vertices})
		range_add(&s.pool_dirty[.Index], {ray.input_index, ray.input_indices})
	}
	return vertices + indices, true
}

// Puts first in the table of a cut the triangles of the slots tested leaves
// out, the opaque geometry of its BLAS, and after them those of the slots it
// has: how many lead.
@(private)
table_partition :: proc(p: Pooled_Mesh, tested: u32, table: []u32) -> u32 {
	if tested == 0 {return u32(len(table))}
	lead, rest := 0, len(table)
	for lead < rest {
		if tested >> cluster_slot(p.clusters[table[lead] >> PRIMITIVE_TRIANGLE_BITS]) & 1 == 0 {lead += 1;continue}
		rest -= 1
		table[lead], table[rest] = table[rest], table[lead]
	}
	return u32(lead)
}

// A cut names consecutive triangles of the same cluster. Decode its level
// and vertices once per run, including a run split between two frames.
@(private)
blas_input_positions :: proc(p: Pooled_Mesh, primitives: []u32, out: []u32) {
	vertices: [CLUSTER_VERTICES]Vec3
	positions := mem.slice_data_cast([]Vec3, out)
	last := GPU_NONE
	pc: Pooled_Cluster
	for primitive, i in primitives {
		ordinal := primitive >> PRIMITIVE_TRIANGLE_BITS
		if ordinal != last {
			ok: bool
			if pc, ok = pooled_cluster(p, ordinal); !ok {last = GPU_NONE;positions[3*i], positions[3*i+1], positions[3*i+2] = {}, {}, {};continue}
			for v in 0 ..< pc_vertex_count(pc) {vertices[v] = pc_position(pc, v)}
			last = ordinal
		}
		for v, k in pc_triangle(pc, primitive & (1 << PRIMITIVE_TRIANGLE_BITS - 1)) {positions[3*i+k] = vertices[v]}
	}
}

@(private)
blas_input_indices :: proc(out: []u32, first: u32) {
	for &index, i in out {index = first + u32(i)}
}

// The indices of a primitive of a pose are the numbers of its vertices less
// the first a pose holds.
@(private)
posed_input_indices :: proc(p: Pooled_Mesh, primitive, vertex_base: u32, out: []u32) {
	pc, ok := pooled_cluster(p, primitive >> PRIMITIVE_TRIANGLE_BITS)
	if !ok {out[0], out[1], out[2] = 0, 0, 0;return}
	for v, k in pc_triangle(pc, primitive & (1 << PRIMITIVE_TRIANGLE_BITS - 1)) {out[k] = pc_number(pc, v) - vertex_base}
}

// The inputs of the BLAS of meshes at rest built by the publication before.
@(private)
blas_inputs_release :: proc(r: ^Renderer) {
	s := &r.scene
	for &m in s.meshes {
		for &ray in m.rays[:m.ray_count] {
			if ray.blas != 0 {blas_input_free(s, &ray)}
		}
	}
}

@(private)
blas_input_free :: proc(s: ^Scene_State, ray: ^Mesh_Ray_Record) {
	if ray.input_indices == 0 {return}
	pool_release(&s.vertices, &s.pool_free[.Vertex], ray.input_vertex, ray.input_vertices)
	pool_release(&s.indices, &s.pool_free[.Index], ray.input_index, ray.input_indices)
	ray.input_vertex, ray.input_vertices, ray.input_index, ray.input_indices = 0, 0, 0, 0
}

// The native BLAS of a static mesh cut whose inputs are in the pools.
@(private)
blas_desc :: proc(r: ^Renderer, m: Mesh_Record, ray: Mesh_Ray_Record) -> rhi.Blas_Desc {
	s := &r.scene
	desc := rhi.Blas_Desc{
		vertex_buffer = s.vertex_buffer, index_buffer = s.index_buffer, index_offset = u64(ray.input_index) * 4,
		vertex_offset = u64(ray.input_vertex) * 4, vertex_stride = size_of(Vec3), vertex_count = ray.input_vertices / 3,
		triangle_count = ray.input_indices / 3, name = "mesh blas", deformable = false, compact = true,
	}
	desc.masked_count = desc.triangle_count - min(ray.table_opaque, desc.triangle_count)
	return desc
}

// The vertices and indices of a mesh, every triangle of the slot of its first
// vertex, as asset.mesh_chains_make takes them: the vertices that name the
// same row and source slot share a slot.
@(private)
mesh_vertices_source :: proc(vertices: []Mesh_Vertex, out: []asset.Vertex, slot_words: ^[dynamic]u32) -> bool {
	for v, at in vertices {
		word := u32(v.material) | v.slot << 24
		slot := -1
		for known, k in slot_words {if known == word {slot = k}}
		if slot < 0 {
			if len(slot_words) == asset.MESH_MAX_SLOTS {return false}
			append(slot_words, word)
			slot = len(slot_words) - 1
		}
		out[at] = {
			position = v.position, normal = packed_normal(v.normal), uv = v.uv, uv1 = v.uv1, material = u32(slot),
			color = packed_color(v.color), tangent = packed_tangent(v.tangent),
		}
	}
	return true
}

@(private = "file")
packed_normal :: #force_inline proc "contextless" (n: Vec3) -> u32 {return mm.normal_pack(n)}
@(private = "file")
packed_color :: #force_inline proc "contextless" (c: Vec3) -> u32 {return mm.rgba8_pack({c.x, c.y, c.z, 1})}
@(private = "file")
packed_tangent :: #force_inline proc "contextless" (t: Vec4) -> u32 {return mm.tangent_pack(t.xyz, t.w)}

// Registers a mesh given as vertices and indices: asset.mesh_chains_make
// encodes it, its finest level alone, and mesh_add_geometry takes it. The
// vertices that name the same material and source slot make a slot. Scratch
// from the temporary allocator.
mesh_add :: proc(r: ^Renderer, vertices: []Mesh_Vertex, indices: []u32) -> (Mesh_Handle, bool) {
	if len(vertices) == 0 || len(indices) < 3 || len(indices) % 3 != 0 {return 0, false}
	for index in indices {if int(index) >= len(vertices) {return 0, false}}
	for v in vertices {if v.slot > 32 || u32(v.material) > 0xffffff {return 0, false}}
	source := make([]asset.Vertex, len(vertices), context.temp_allocator)
	slot_words := make([dynamic]u32, 0, asset.MESH_MAX_SLOTS, context.temp_allocator)
	if source == nil || !mesh_vertices_source(vertices, source, &slot_words) {return 0, false}
	flags: asset.Mesh_Flags
	for v in vertices {
		if v.color != {1, 1, 1} {flags += {.Has_Colors}}
		if v.uv1 != v.uv {flags += {.Has_Uv1}}
	}
	g: asset.Mesh_Geometry
	if !asset.mesh_chains_make({vertices = source, flags = flags}, indices, false, &g, context.temp_allocator) {return 0, false}
	return mesh_add_geometry(r, g, slot_words[:])
}
