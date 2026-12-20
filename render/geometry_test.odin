package mirai_render

import "core:math/linalg"
import "core:mem"
import "core:testing"
import "mirai:asset"
import "mirai:rhi"
import "mirai:std/geom"
import mm "mirai:std/math"

// The geometry asset.mesh_chains_make makes of vertices and indices, with its coarser levels when
// levels is set, the slot words of their materials, and the vertex of `vertices` each vertex of
// it is, by number: what lays out data by vertex (influences, the ranges of morph targets) in the
// order of its numbers (test_by_cluster).
@(private)
test_geometry :: proc(vertices: []Mesh_Vertex, indices: []u32, levels := false) -> (g: asset.Mesh_Geometry, origins, slot_words: []u32, ok: bool) {
	source := make([]asset.Vertex, len(vertices), context.temp_allocator)
	slots := make([dynamic]u32, 0, asset.MESH_MAX_SLOTS, context.temp_allocator)
	if !mesh_vertices_source(vertices, source, &slots) {return}
	flags: asset.Mesh_Flags
	for v in vertices {
		if v.color != {1, 1, 1} {flags += {.Has_Colors}}
		if v.uv1 != v.uv {flags += {.Has_Uv1}}
	}
	numbered := make([dynamic]u32, context.temp_allocator)
	if !asset.mesh_chains_make({vertices = source, flags = flags}, indices, levels, &g, context.temp_allocator, &numbered) {return}
	return g, numbered[:], slots[:], true
}

// Registers a mesh as mesh_add does, with its coarser levels when levels is set, with what
// test_geometry gives.
@(private)
test_mesh_add :: proc(r: ^Renderer, vertices: []Mesh_Vertex, indices: []u32, levels := false) -> (handle: Mesh_Handle, origins: []u32, ok: bool) {
	slot_words: []u32
	geometry: asset.Mesh_Geometry
	geometry, origins, slot_words, ok = test_geometry(vertices, indices, levels)
	if !ok {return}
	handle, ok = mesh_add_geometry(r, geometry, slot_words)
	return
}

// The vertices of a mesh by number as its pools hold them at rest, decoded.
@(private)
test_rest :: proc(r: ^Renderer, handle: Mesh_Handle) -> []Mesh_Vertex {
	m := r.scene.meshes[handle]
	pm := record_pooled(&r.scene, m)
	out := make([]Mesh_Vertex, m.vertex_count, context.temp_allocator)
	for ordinal in 0 ..< m.cluster_count {
		pc, readable := pooled_cluster(pm, ordinal)
		if !readable {continue}
		for local in 0 ..< pc_vertex_count(pc) {
			v := pc_vertex(pc, local)
			tangent, sign := mm.tangent_unpack(v.tangent)
			out[pc_number(pc, local)] = {position = v.position, normal = mm.normal_unpack(v.normal), uv = v.uv, uv1 = v.uv1, color = {1, 1, 1}, tangent = {tangent.x, tangent.y, tangent.z, sign}}
		}
	}
	return out
}

// The rows of the clusters of a mesh in the index pool.
@(private)
test_cluster_rows :: proc(s: ^Scene_State, m: Mesh_Record) -> []Gpu_Cluster {
	return mem.slice_data_cast([]Gpu_Cluster, s.indices[m.cluster_word:][:m.cluster_count * CLUSTER_WORDS])
}

// Data by vertex of a mesh as given, in the order of its numbers.
@(private)
test_by_cluster :: proc(origins: []u32, given: []$T) -> []T {
	out := make([]T, len(origins), context.temp_allocator)
	for origin, v in origins {out[v] = given[origin]}
	return out
}

// The ranges of morph targets of the vertices as given, for those of the clusters.
@(private)
test_morph_by_cluster :: proc(origins: []u32, morph: Morph_Data) -> Morph_Data {
	if morph.count == 0 {return morph}
	ranges := make([]Morph_Range, len(origins), context.temp_allocator)
	deltas := make([dynamic]Morph_Delta, 0, len(morph.deltas), context.temp_allocator)
	for origin, v in origins {
		given := morph.ranges[origin]
		ranges[v] = {u32(len(deltas)), given.count}
		append(&deltas, ..morph.deltas[given.first:][:given.count])
	}
	return {ranges = ranges, deltas = deltas[:], count = morph.count, step = morph.step}
}

// A delta of a target quantized on step, as a mesh stores it.
@(private)
test_morph_delta :: proc(target: u32, position: Vec3, normal: Vec3 = {}, tangent: Vec3 = {}, step: f32 = TEST_MORPH_STEP) -> Morph_Delta {
	q := asset.morph_quantize({position = position, normal = normal, tangent = tangent}, step)
	return {target = target, position = q.position, normal = q.normal, tangent = q.tangent}
}
TEST_MORPH_STEP :: 1.0 / 4096

// Influences of two joints at weights 1 - w and w.
@(private)
test_two_joints :: proc(w: f32) -> Skin_Influence {
	return {joints = {0, 1, 0, 0, 0, 0, 0, 0}, weights = asset.skin_weights_quantize({1 - w, w, 0, 0, 0, 0, 0, 0})}
}

// The level of a chain the cut takes only grows coarser farther away, from its finest at its
// side to its coarsest with triangles, never the empty last one; without detail, the finest.
@(test)
the_cut_of_a_chain_coarsens_with_distance_alone :: proc(t: ^testing.T) {
	levels := [4]Gpu_Level{{error = 0}, {error = 0.01}, {error = 0.04}, {error = 0.2}}
	chain := Gpu_Chain{first_level = 0, level_count = 4}
	previous := f32(0)
	for step in 0 ..< 400 {
		level, along := chain_detail_near(levels[:], chain, 0.05 * f32(step) * f32(step), 0.008, false)
		wanted := f32(level) + along
		testing.expectf(t, level <= 2 && wanted >= previous, "step %d: level %d along %v after %v", step, level, along, previous)
		previous = wanted
	}
	testing.expect_value(t, previous, f32(2))
	near, along := chain_detail_near(levels[:], chain, 0, 0.008, false)
	testing.expect(t, near == 0 && along < 1e-6, "at its side, the finest")
	none, _ := chain_detail_near(levels[:], chain, 1e6, 0, false)
	testing.expect_value(t, none, u32(0))
}

// Where the vertices a pose moves are now on the GPU, or where they were in the frame before.
@(private)
test_posed :: proc(device: ^rhi.Device, r: ^Renderer, handle: Pose_Handle, previous := false) -> (posed: []Gpu_Posed_Vertex, ok: bool) {
	p := pose_get(&r.scene, handle)
	if p == nil {return}
	posed = make([]Gpu_Posed_Vertex, p.vertices_posed, context.temp_allocator)
	word := p.previous_word if previous else p.posed_word
	return posed, rhi.buffer_read_slice(device, r.scene.vertex_buffer, u64(word) * 4, posed)
}

// An allocator that fills what it frees with ones, and what a resize moves
// away from: reading memory a pool left reads them.
@(private = "file")
poison_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	parent := (^mem.Allocator)(data)^
	#partial switch mode {
	case .Free:
		if old_memory != nil && old_size > 0 {mem.set(old_memory, 0xff, old_size)}
	case .Resize, .Resize_Non_Zeroed:
		bytes, error := parent.procedure(parent.data, .Alloc if mode == .Resize else .Alloc_Non_Zeroed, size, alignment, nil, 0, loc)
		if error != nil {return nil, error}
		if old_memory != nil {
			mem.copy(raw_data(bytes), old_memory, min(old_size, size))
			mem.set(old_memory, 0xff, old_size)
			parent.procedure(parent.data, .Free, 0, 0, old_memory, old_size, loc)
		}
		return bytes, nil
	}
	return parent.procedure(parent.data, mode, size, alignment, old_memory, old_size, loc)
}

// The inputs of a native BLAS are the triangles of its cut, though the pools
// they are added to move while the clusters they come from are in them.
@(test)
blas_inputs_take_the_triangles_of_their_cut_while_the_pools_move :: proc(t: ^testing.T) {
	parent := context.allocator
	r:=new(Renderer);defer free(r)
	r.allocator = {poison_proc, &parent}
	scene_init(r)
	defer scene_destroy(r)
	r.hardware_rt = true
	vertices, indices, influences := skin_test_grid(24)
	defer delete(vertices);defer delete(indices);defer delete(influences)
	handle, added := mesh_add(r, vertices, indices)
	if !testing.expect(t, added) {return}
	s := &r.scene
	m := &s.meshes[handle]
	if !testing.expect(t, m.rays[0].table_count > 0, "traced by hardware, a cut has its table") {return}
	// The pools are full: what is added next moves them.
	shrink(&s.vertices)
	shrink(&s.indices)
	if _, ok := blas_inputs_add(r, m); !testing.expect(t, ok) {return}
	ray := m.rays[0]
	testing.expect_value(t, ray.input_vertices, ray.table_count * 9)
	p := record_pooled(s, m^)
	positions := s.vertices[ray.input_vertex:][:ray.input_vertices]
	for primitive, k in s.indices[ray.table_word:][:ray.table_count] {
		a, b, c := pooled_primitive_positions(p, primitive)
		for want, corner in ([3]Vec3{a, b, c}) {
			at := k * 9 + corner * 3
			got := transmute(Vec3)[3]u32{positions[at], positions[at + 1], positions[at + 2]}
			if got != want {testing.expectf(t, false, "corner %d of primitive %d is %v, not %v", corner, k, got, want);return}
		}
	}
}

// Tested slots reorder the triangle table, and the inputs of the native BLAS follow it.
@(test)
blas_input_indices_follow_the_partition_of_the_ray_table :: proc(t: ^testing.T) {
	r := uploads_renderer()
	defer uploads_free(r)
	r.hardware_rt = true
	g, built := uploads_grid(32)
	ahead, ready := mesh_ahead_make(g, 1, false, context.allocator)
	defer mesh_ahead_destroy(&ahead)
	if !testing.expect(t, built && ready) {return}
	mesh, added := mesh_add_geometry(r, g, nil, &ahead)
	if !testing.expect(t, added) {return}
	s := &r.scene
	// Its one slot tested: the partition turns the table around, and the inputs follow it.
	s.meshes[mesh].tested = 1
	geometry_blas_inputs(r, false)
	m := s.meshes[mesh]
	p := record_pooled(s, m)
	ray := m.rays[0]
	if !testing.expect(t, ray.input_indices == 3 * ray.table_count && ray.table_count > 1) {return}
	testing.expect_value(t, ray.table_opaque, u32(0))
	positions := mem.slice_data_cast([]Vec3, s.vertices[ray.input_vertex:][:ray.input_vertices])
	indices := s.indices[ray.input_index:][:ray.input_indices]
	table := s.indices[ray.table_word:][:ray.table_count]
	for primitive, i in table {
		a, b, c := pooled_primitive_positions(p, primitive)
		for want, j in ([3]Vec3{a, b, c}) {
			if !testing.expect_value(t, positions[indices[3*i+j]], want) {return}
		}
	}
}
