package mirai_render

import "core:math"
import "core:math/linalg"
import "core:mem"
import "mirai:asset"
import "mirai:render/abi"
import "mirai:rhi"
import "mirai:std/base"
import mm "mirai:std/math"

// Unified GPU pose slots, persistent skinning/morph pools, single-dispatch
// batched compute skinning and cluster bounds/cones, coarse ray-LOD, and
// composable post-skin deformers (Deform_Stack).
//
// A Pose_Slot shares topology, clusters, page tables, indices, UVs, and
// streaming with its source Mesh_Record. It allocates ONLY its posed vertex
// streams + per-cluster posed bounds/cones in s.vertices, its Gpu_Pose header
// (POSE_WORDS) in s.indices, and its ray structure (coarse SW BVH or HW BLAS).

// Per-vertex joint bindings: eight joint indices and eight weights that sum to 255.
Skin_Influence :: asset.Skin_Vertex

// The morph targets of a skinned mesh, in the order of its vertices: each
// vertex names a slice of deltas (count 0 when none moves it), each delta a
// target 0..<count and its packed offsets (asset.Morph_Cluster_Delta).
Morph_Range :: struct {
	first, count: u32,
}
Morph_Delta :: struct {
	target:           u32,
	position, normal: [3]i16,
	tangent:          u32,
}
#assert(size_of(Morph_Delta) == size_of(asset.Morph_Cluster_Delta) && offset_of(Morph_Delta, tangent) == offset_of(asset.Morph_Cluster_Delta, tangent))

Morph_Data :: struct {
	ranges: []Morph_Range,
	deltas: []Morph_Delta,
	count:  u32,
	step:   f32, // of the quantized positions in deltas
}
MORPH_MAX_TARGETS :: 256
POSED_BOUNDS_WORDS :: abi.POSED_BOUNDS_WORDS

// A part of a skinned mesh whose palette is posed alongside the whole one
// with the part collapsed: a view that does not draw any of `layers` draws
// those vertices instead.
Skin_Part_Pose :: struct {
	palette: []Mat4,
	layers:  u32, // bitmask over the 16 view layers
}

// Persistent GPU-mirrored pool for skinning data (joints, influences, morphs)
// with free-list reuse and dirty-range uploads.
@(private)
Skin_Pool :: struct($T: typeid) {
	data:      [dynamic]T,
	free:      [dynamic]Pool_Range,
	dirty:     [dynamic]Pool_Range,
	buffer:    rhi.Buffer,
	capacity:  u32,
	dirty_all: bool,
}

@(private)
skin_pool_init :: proc(p: ^Skin_Pool($T), a: mem.Allocator) {
	p.data = make([dynamic]T, a)
	p.free = make([dynamic]Pool_Range, a)
	p.dirty = make([dynamic]Pool_Range, a)
}

@(private)
skin_pool_clear :: proc(p: ^Skin_Pool($T)) {
	clear(&p.data)
	clear(&p.free)
	clear(&p.dirty)
	p.dirty_all = true
}

@(private)
skin_pool_destroy :: proc(d: ^rhi.Device, p: ^Skin_Pool($T)) {
	if d != nil && p.buffer != 0 {rhi.buffer_destroy(d, p.buffer)}
	delete(p.data)
	delete(p.free)
	delete(p.dirty)
	p^ = {}
}

@(private)
skin_pool_alloc :: proc(p: ^Skin_Pool($T), count: u32) -> (first: u32, ok: bool) {
	return pool_take(&p.data, &p.free, count)
}

@(private)
skin_pool_free :: proc(p: ^Skin_Pool($T), first, count: u32) {
	if count == 0 {return}
	pool_release(&p.data, &p.free, first, count)
	// Free rows go to no buffer: left dirty, those the pool ends without would
	// join the ranges of the rows taken next and reach past the pool.
	range_remove(&p.dirty, {first, count})
}

@(private)
skin_pool_mark :: proc(p: ^Skin_Pool($T), first, count: u32) {
	if count == 0 {return}
	range_add(&p.dirty, {first, count})
}

@(private)
skin_pool_ensure :: proc(r: ^Renderer, p: ^Skin_Pool($T), name: string) -> bool {
	if r.device == nil {return true}
	needed := u64(max(len(p.data), 1)) * size_of(T)
	ok, recreated := ensure_buffer(r, &p.buffer, needed, {.Storage}, name)
	if !ok {
		set_error(r, "%s: %s", name, rhi.device_error(r.device))
		return false
	}
	if recreated {
		p.capacity = u32(rhi.buffer_size(r.device, p.buffer) / size_of(T))
		p.dirty_all = true
	}
	return true
}

@(private)
skin_pool_upload :: proc(r: ^Renderer, cmd: ^rhi.Command_List, p: ^Skin_Pool($T), name: string) -> bool {
	if !skin_pool_ensure(r, p, name) {return false}
	if len(p.data) == 0 {
		p.dirty_all = false
		clear(&p.dirty)
		return true
	}
	if p.dirty_all {
		if !upload_transient(r, cmd, p.data[:], p.buffer) {return false}
		p.dirty_all = false
		clear(&p.dirty)
		return true
	}
	if len(p.dirty) > 0 {
		if !upload_ranges(r, cmd, p.data[:], p.dirty[:], p.buffer) {return false}
		clear(&p.dirty)
	}
	return true
}

@(private)
skin_pool_copies_add :: proc(r: ^Renderer, copies: ^[dynamic]Geometry_Copy, p: ^Skin_Pool($T), name: string) -> bool {
	if !skin_pool_ensure(r, p, name) {return false}
	if len(p.data) == 0 {
		p.dirty_all = false
		clear(&p.dirty)
		return true
	}
	if p.dirty_all {
		all := [1]Pool_Range{{0, u32(len(p.data))}}
		if !geometry_copies_add(r, copies, p.buffer, p.data[:], all[:]) {return false}
		p.dirty_all = false
		clear(&p.dirty)
		return true
	}
	if len(p.dirty) > 0 {
		if !geometry_copies_add(r, copies, p.buffer, p.data[:], p.dirty[:]) {return false}
		clear(&p.dirty)
	}
	return true
}

@(private) Skin_Joint :: struct {current, previous: [3]Vec4}
#assert(size_of(Skin_Joint) == 96)

@(private) Skin_Dispatch_Params :: struct {count, total_groups, pad0, pad1: u32}
#assert(size_of(Skin_Dispatch_Params) == 16)

@(private)
Skin_Dispatch_Job :: struct {
	start_group:       u32,
	cluster_first:     u32,
	cluster_count:     u32,
	mesh:              u32,
	output:            u32,
	previous:          u32,
	first_vertex:      u32,
	joint_base:        u32,
	influence_base:    u32,
	morph_range_base:  u32,
	morph_delta_base:  u32,
	morph_weight_base: u32,
	morph_count:       u32,
	morph_step:        f32,
	pad0, pad1:        u32,
}
#assert(size_of(Skin_Dispatch_Job) == 64)

@(private) Pose_Bounds_Params :: struct {count, total_groups, pad0, pad1: u32}
#assert(size_of(Pose_Bounds_Params) == 16)

@(private)
Pose_Bounds_Job :: struct {
	start_group:   u32,
	cluster_first: u32,
	mesh:          u32,
	posed_word:    u32,
	first_vertex:  u32,
	bounds_word:   u32,
	reach:         f32,
	rest:          u32, // 1: the boxes of where its vertices rest, grown by reach; 0: of where they are posed
}
#assert(size_of(Pose_Bounds_Job) == 32)

@(private) Pose_Tangent_Params :: struct {count, total_groups, pad0, pad1: u32}
#assert(size_of(Pose_Tangent_Params) == 16)

@(private)
Pose_Tangent_Job :: struct {
	start_group:        u32,
	cluster_first:      u32,
	mesh:               u32,
	posed_word:         u32,
	first_vertex:       u32,
	weld_base:          u32,
	normal_accum_base:  u32,
	tangent_accum_base: u32,
}
#assert(size_of(Pose_Tangent_Job) == 32)

@(private) Skin_Job_Params :: struct {first, count, total, pad: u32}
@(private) Skin_Job :: struct {x, y, z, start: u32}
@(private) Skin_Level :: struct {first, count: u32}
@(private) Skin_Joint_Bounds :: struct {min, max: Vec3, valid: bool}

// Maximum depth of a pose's software BVH for bottom-up level refit.
@(private) SKIN_REFIT_DEPTH :: 64
// Refits between full hardware BLAS rebuilds to keep SAH quality healthy.
@(private) SKIN_REBUILD_INTERVAL :: 120
// Cap on periodic full BLAS rebuilds per frame (fresh BLASes always build).
@(private) SKIN_REBUILDS_PER_FRAME :: 4
// Minimum projected sphere height fraction below which off-reach poses skip GPU skinning.
@(private) SKIN_MIN_SCREEN_SIZE :: f32(0.002)

// Shared skinning binding attached to a source Mesh_Record. Multiple Pose_Slots
// of the same source mesh share one Skin_Binding and its GPU influence/morph slices.
@(private)
Skin_Binding :: struct {
	allocator:         mem.Allocator,
	references:        int,
	influence_first:   u32,
	influence_count:   u32,
	morph_range_first: u32,
	morph_range_count: u32,
	morph_delta_first: u32,
	morph_delta_count: u32,
	morph_count:       u32,
	morph_step:        f32,
	bounds:            []Skin_Joint_Bounds,
	morph_reach:       []f32,
}

// One live posed instance slot sharing its source mesh's topology/clusters/DAG.
@(private)
Pose_Slot :: struct {
	allocator:          mem.Allocator,
	alive:              bool,
	generation:         u32, // odd while alive: what its Pose_Handle holds
	source:             Mesh_Handle,
	header_word:        u32, // Gpu_Pose word offset in s.indices (POSE_WORDS)
	posed_word:         u32, // current posed vertices in s.vertices
	previous_word:      u32, // previous posed vertices in s.vertices
	bounds_word:        u32, // per-cluster posed AABB + normal cone in s.vertices
	vertex_span:        u32, // total words owned at posed_word
	part_word:          u32, // collapsed part current+previous in s.vertices; GPU_NONE if none
	part_span:          u32,
	rest_word:          u32, // rest vertices in s.vertices for external-only deformers; GPU_NONE if none
	rest_span:          u32,
	first_level:        u32,
	first_cluster:      u32,
	cluster_count:      u32,
	first_vertex:       u32,
	vertices_posed:     u32,
	flags:              u32, // POSE_FLAG_LEVEL0 | POSE_FLAG_SWAYS | (first_level << POSE_LEVEL_SHIFT)
	// Skinning
	has_skin:           bool,
	binding:            ^Skin_Binding,
	joint_first:        u32,
	joint_count:        u32,
	part_joint_first:   u32,
	part_layers:        u32,
	morph_weight_first: u32,
	morph_weight_count: u32,
	has_part:           bool,
	// Composable deformers & surface vertex hooks
	has_external:       bool,
	external_written:   bool,
	recompute_tangents: bool,
	tangents_pending:   bool, // opted in while clusters were non-resident; retry once resident
	displaced_owned:    bool,
	displaced_pending:  bool,
	moves:              bool,
	sways:              bool, // displaced_owned, and its programs read the time (pose_sway)
	swayed:             f32,  // the time its sway was last moved to
	wind_on:            bool, // ambient wind when the hook last ran
	reach:              f32,
	inputs:             u64,
	// Dirty / motion / bounds
	dirty:              bool,
	settle:             bool,
	fresh:              bool,
	active_frame:       bool, // passed visibility/distance gating for the current frame
	gated:              bool, // skipped at least one dirty/settle frame while hidden or out of reach
	external_read:      bool, // kept active this frame via pose_mark_external_read (non-instance GPU consumers like VFX)
	bounds_dirty:       bool,
	bounds_min:         Vec3,
	bounds_max:         Vec3,
	skin_bounds_min:    Vec3, // what its skin last gave, before what deforms it reaches past them
	skin_bounds_max:    Vec3,
	lod_reach:          f32,
	has_bounds:         bool,
	has_skin_bounds:    bool,
	// Per-pose coarse ray-LOD structure
	ray_cut:            u32,
	ray_cut_pinned:     bool,
	bvh_root:           u32,
	bvh_node_count:     u32,
	triangle_offset:    u32,
	triangle_count:     u32,
	levels:             [SKIN_REFIT_DEPTH]Skin_Level,
	blas:               rhi.Accel,
	blas_buffers:       [2]rhi.Buffer, // inputs retained by the native refit descriptor
	blas_index_word:    u32, // pose-private index range only when first_vertex > 0
	blas_index_count:   u32,
	refits:             int,
	trace:              bool,
	retrace:            bool,
	deferred_retrace:   bool,       // forced refit whose raster bounds are already current
	behind:             bool,       // vertices moved since last ray refit
	traced:             [][3]Vec4,  // joint transforms at last ray refit (for pose_traced error skipping)
	traced_morph:       []f32,      // morph weights at last ray refit
	// Intrusive list of instances referencing this Pose_Slot
	first_instance:     i32,
}

@(private)
pose_get :: proc "contextless" (s: ^Scene_State, handle: Pose_Handle) -> ^Pose_Slot {
	index := base.handle_index(base.Handle(handle))
	if int(index) >= len(s.poses) {return nil}
	p := &s.poses[index]
	return p if p.alive && p.generation == base.handle_generation(base.Handle(handle)) else nil
}

pose_valid :: proc(r: ^Renderer, handle: Pose_Handle) -> bool {
	return r != nil && pose_get(&r.scene, handle) != nil
}

pose_dirty :: proc(r: ^Renderer, handle: Pose_Handle) -> bool {
	if r == nil {return false}
	p := pose_get(&r.scene, handle)
	return p != nil && p.dirty
}

pose_source :: proc(r: ^Renderer, handle: Pose_Handle) -> Mesh_Handle {
	if r == nil {return 0}
	p := pose_get(&r.scene, handle)
	return p.source if p != nil else 0
}

pose_active_frame :: proc(r: ^Renderer, handle: Pose_Handle) -> bool {
	if r == nil {return false}
	p := pose_get(&r.scene, handle)
	return p != nil && p.active_frame
}

// Marks a Pose_Slot as read this frame by an external GPU consumer that lacks
// a rendered scene instance (such as a VFX surface or bone emitter), keeping
// skinning active for the next frame even when no instance draws the pose.
pose_mark_external_read :: proc(r: ^Renderer, handle: Pose_Handle) {
	if r == nil {return}
	if p := pose_get(&r.scene, handle); p != nil {p.external_read = true}
}

pose_header_word :: proc(r: ^Renderer, handle: Pose_Handle) -> u32 {
	if r == nil {return GPU_NONE}
	p := pose_get(&r.scene, handle)
	if p == nil {return GPU_NONE}
	return p.header_word
}

pose_recompute_tangents :: proc(r: ^Renderer, handle: Pose_Handle) -> bool {
	if r == nil {return false}
	p := pose_get(&r.scene, handle)
	return p != nil && p.recompute_tangents
}

// Lazily computes per-vertex (normal_weld, tangent_weld) indices for a source
// mesh so GPU recompute tangents welds cluster and UV seams seamlessly while
// keeping hard edges crisp per LOD level. Vertices whose normal weld group has
// multiplicity 1 (all incident triangles reside in their own cluster: interior
// closed fans and unshared borders) get {GPU_NONE, GPU_NONE} and resolve in LDS
// with zero global atomics; only shared seam/boundary weld groups receive
// compact global accumulator slots.
@(private)
mesh_tangent_welds_ensure :: proc(r: ^Renderer, source: Mesh_Handle) -> bool {
	s := &r.scene
	if int(source) >= len(s.meshes) {return false}
	m := &s.meshes[source]
	if m.vertex_count == 0 || m.retired {return false}
	if m.tangent_weld_count == m.vertex_count {return true}
	mesh_filled(s, u32(source))
	pm := record_pooled(s, m^)
	// Vertices weld where they are the same step of the grids of the mesh: no rounding of floats.
	// Opposing faces sharing a quantized position and authored normal (thin double-sided shells)
	// split into separate weld slots so front and back normals do not cancel each other.
	Normal_Key :: struct {level: u32, pos: [3]i64, normal: u32}
	Normal_Slot :: struct {front_idx: u32, back_idx: u32, front_dir: Vec3, has_back: bool}
	Tangent_Key :: struct {level: u32, pos: [3]i64, normal: u32, uv: [2]i64, side: u8}
	// Check cluster residency before allocating temporary vertex maps so retries do zero work.
	for level in u32(0) ..< max(m.level_count, 1) {
		first_c, count_c := record_level(s, m^, level)
		for ordinal in first_c ..< first_c + count_c {
			_, _, resident := pooled_cluster(pm, ordinal)
			if !resident {return false}
		}
	}
	vc := int(m.vertex_count)
	geo_n, g_err := make([]Vec3, vc, context.temp_allocator)
	nmap, n_err := make(map[Normal_Key]Normal_Slot, vc, context.temp_allocator)
	tmap, t_err := make(map[Tangent_Key]u32, vc, context.temp_allocator)
	welds, w_err := make([][2]u32, vc, context.temp_allocator)
	n_refs, nr_err := make([]u32, vc, context.temp_allocator)
	if g_err != nil || n_err != nil || t_err != nil || w_err != nil || nr_err != nil {return false}
	for &w in welds {w = {GPU_NONE, GPU_NONE}}
	n_next, t_next: u32
	for level in u32(0) ..< max(m.level_count, 1) {
		first_c, count_c := record_level(s, m^, level)
		for ordinal in first_c ..< first_c + count_c {
			g, c, _ := pooled_cluster(pm, ordinal)
			whole := pm.clusters[ordinal]
			for t in 0 ..< asset.cluster_triangle_count(c) {
				corners := asset.cluster_triangle(g.triangles, c, t)
				p0 := asset.cluster_position(g, c, corners[0])
				p1 := asset.cluster_position(g, c, corners[1])
				p2 := asset.cluster_position(g, c, corners[2])
				fn := linalg.cross(p1 - p0, p2 - p0)
				fn2 := linalg.dot(fn, fn)
				if !(fn2 > 1e-24) {continue}
				unit_fn := fn / math.sqrt(fn2)
				for k in 0 ..< 3 {
					v_idx := whole.vertex_first + corners[k]
					if v_idx < m.vertex_count {geo_n[v_idx] += unit_fn}
				}
			}
		}
		for ordinal in first_c ..< first_c + count_c {
			g, c, _ := pooled_cluster(pm, ordinal)
			whole := pm.clusters[ordinal]
			for local in 0 ..< asset.cluster_vertex_count(c) {
				v_idx := whole.vertex_first + local
				if v_idx >= m.vertex_count {continue}
				v := g.vertices[c.vertex_first + local]
				dir := geo_n[v_idx]
				dir2 := linalg.dot(dir, dir)
				dir = dir / math.sqrt(dir2) if dir2 > 1e-24 else mm.frame_normal(v.frame)
				qpos := [3]i64{i64(c.position.x) + i64(v.xy & 0xffff), i64(c.position.y) + i64(v.xy >> 16), i64(c.position.z) + i64(v.z_u & 0xffff)}
				quv := [2]i64{i64(c.uv.x) + i64(v.z_u >> 16), i64(c.uv.y) + i64(v.v)}
				nk := Normal_Key{level = level, pos = qpos, normal = v.frame & 0x3fffff}
				slot, n_found := nmap[nk]
				ni: u32
				side: u8
				if !n_found {
					ni = n_next
					n_next += 1
					nmap[nk] = {front_idx = ni, front_dir = dir}
				} else if linalg.dot(dir, slot.front_dir) < -0.25 {
					side = 1
					if !slot.has_back {
						slot.back_idx = n_next
						n_next += 1
						slot.has_back = true
						nmap[nk] = slot
					}
					ni = slot.back_idx
				} else {
					ni = slot.front_idx
				}
				tk := Tangent_Key{level = level, pos = qpos, normal = v.frame & 0x3fffff, uv = quv, side = side}
				ti, t_found := tmap[tk]
				if !t_found {ti = t_next; t_next += 1; tmap[tk] = ti}
				welds[v_idx] = {ni, ti}
				n_refs[ni] += 1
			}
		}
	}
	// Assign compact global accumulator indices only to weld groups shared by 2+ vertices.
	n_compact, nc_err := make([]u32, int(n_next), context.temp_allocator)
	t_compact, tc_err := make([]u32, int(t_next), context.temp_allocator)
	if nc_err != nil || tc_err != nil {return false}
	for &v in n_compact {v = GPU_NONE}
	for &v in t_compact {v = GPU_NONE}
	global_n, global_t: u32
	for &w in welds {
		if w.x == GPU_NONE {continue}
		ni, ti := w.x, w.y
		if n_refs[ni] <= 1 {
			w = {GPU_NONE, GPU_NONE}
			continue
		}
		gn := n_compact[ni]
		if gn == GPU_NONE {
			gn = global_n
			global_n += 1
			n_compact[ni] = gn
		}
		gt := t_compact[ti]
		if gt == GPU_NONE {
			gt = global_t
			global_t += 1
			t_compact[ti] = gt
		}
		w = {gn, gt}
	}
	first, ok := skin_pool_alloc(&s.tangent_welds, m.vertex_count)
	if !ok {return false}
	copy(s.tangent_welds.data[first:][:m.vertex_count], welds)
	skin_pool_mark(&s.tangent_welds, first, m.vertex_count)
	m.tangent_weld_first = first
	m.tangent_weld_count = m.vertex_count
	m.tangent_normal_count = global_n
	m.tangent_tangent_count = global_t
	s.geometry_dirty = true
	return true
}

// Opts a Pose_Slot into batched GPU normal + MikkTSpace tangent recomputation
// after skinning and external Deform_Stack passes, before pose_bounds & ray refit.
// If the mesh has non-resident clusters, keeps the opt-in armed and builds the
// weld table automatically once clusters arrive.
pose_recompute_tangents_set :: proc(r: ^Renderer, handle: Pose_Handle, enabled: bool) -> bool {
	if r == nil {return false}
	s := &r.scene
	p := pose_get(s, handle)
	if p == nil || int(p.source) >= len(s.meshes) {return false}
	m := &s.meshes[p.source]
	if m.vertex_count == 0 || m.retired {return false}
	if enabled {
		ready := mesh_tangent_welds_ensure(r, p.source)
		if !p.recompute_tangents || !ready {p.dirty = true}
		p.recompute_tangents = true
		p.tangents_pending = !ready
		return true
	}
	p.recompute_tangents = false
	p.tangents_pending = false
	return true
}

// Extracts rest positions and vertex colors in exact Pose_Slot vertex order
// [0 ..< vertices_posed), plus triangle indices of the pose's base LOD level.
// Returns false if any required cluster is non-resident so callers wait cleanly.
pose_topology :: proc(r: ^Renderer, handle: Pose_Handle, positions: ^[dynamic]Vec3, colors: ^[dynamic]u32, indices: ^[dynamic]u32) -> bool {
	if r == nil || positions == nil || indices == nil {return false}
	s := &r.scene
	p := pose_get(s, handle)
	if p == nil || int(p.source) >= len(s.meshes) {return false}
	m := s.meshes[p.source]
	if m.vertex_count == 0 {return false}
	mesh_filled(s, u32(p.source))
	pm := record_pooled(s, m)
	n := int(p.vertices_posed)
	if resize(positions, n) != nil {return false}
	if colors != nil {
		if resize(colors, n) != nil {return false}
		for &c in colors^ {c = 0xffffffff}
	}
	clear(indices)
	first_c, base_count := record_level(s, m, p.first_level)
	base_end := first_c + base_count
	for ordinal in p.first_cluster ..< p.first_cluster + p.cluster_count {
		g, c, resident := pooled_cluster(pm, ordinal)
		if !resident {
			clear(positions)
			if colors != nil {clear(colors)}
			clear(indices)
			return false
		}
		whole := pm.clusters[ordinal]
		base_v := whole.vertex_first - p.first_vertex
		for local in 0 ..< asset.cluster_vertex_count(c) {
			idx := int(base_v + local)
			if idx >= n {continue}
			v := asset.cluster_vertex(g, c, local)
			positions[idx] = v.position
			if colors != nil {colors[idx] = v.color}
		}
		if ordinal >= first_c && ordinal < base_end {
			for t in 0 ..< asset.cluster_triangle_count(c) {
				corners := asset.cluster_triangle(g.triangles, c, t)
				append(indices, base_v + corners[0], base_v + corners[1], base_v + corners[2])
			}
		}
	}
	return true
}

// Extracts level-0 positions, optional unpacked normals & vertex colors, triangle
// indices, and per-triangle packed primitive IDs ((cluster << PRIMITIVE_TRIANGLE_BITS) | local_tri)
// for GPU barycentric triangle binding via mesh_triangle_positions_posed or cloth proxies.
// Returns false if any level-0 cluster is non-resident so callers wait cleanly.
mesh_level0_primitives :: proc(r: ^Renderer, handle: Mesh_Handle, positions: ^[dynamic]Vec3, normals: ^[dynamic]Vec3, indices: ^[dynamic]u32, primitives: ^[dynamic]u32, colors: ^[dynamic]u32 = nil) -> bool {
	if r == nil || positions == nil || indices == nil || primitives == nil {return false}
	s := &r.scene
	if int(handle) >= len(s.meshes) || s.meshes[handle].vertex_count == 0 {return false}
	mesh_filled(s, u32(handle))
	m := s.meshes[handle]
	pm := record_pooled(s, m)
	_, level0 := record_level(s, m, 0)
	clear(positions)
	if normals != nil {clear(normals)}
	if colors != nil {clear(colors)}
	clear(indices)
	clear(primitives)
	for ordinal in u32(0) ..< level0 {
		g, c, resident := pooled_cluster(pm, ordinal)
		if !resident {
			clear(positions)
			if normals != nil {clear(normals)}
			if colors != nil {clear(colors)}
			clear(indices)
			clear(primitives)
			return false
		}
		first := u32(len(positions))
		for local in 0 ..< asset.cluster_vertex_count(c) {
			v := asset.cluster_vertex(g, c, local)
			append(positions, v.position)
			if normals != nil {append(normals, mm.normal_unpack(v.normal))}
			if colors != nil {append(colors, v.color)}
		}
		for t in 0 ..< asset.cluster_triangle_count(c) {
			corners := asset.cluster_triangle(g.triangles, c, t)
			append(indices, first + corners[0], first + corners[1], first + corners[2])
			append(primitives, (ordinal << PRIMITIVE_TRIANGLE_BITS) | t)
		}
	}
	return true
}

// Non-mutating read handle to the persistent GPU bone transform buffer for VFX
// and extensions: returns the first Skin_Joint index and joint count of a posed
// skinned mesh without overriding visibility gating.
skin_bones_range :: proc(r: ^Renderer, handle: Pose_Handle) -> (first, count: u32, ok: bool) {
	if r == nil {return 0, 0, false}
	p := pose_get(&r.scene, handle)
	if p == nil || !p.has_skin || p.joint_count == 0 {return 0, 0, false}
	return p.joint_first, p.joint_count, true
}

skin_bones_buffer :: proc(r: ^Renderer) -> rhi.Buffer {
	if r == nil {return 0}
	return r.scene.skin_joints.buffer
}

@(private)
gpu_pose :: proc(p: Pose_Slot) -> Gpu_Pose {
	return Gpu_Pose{
		posed_word = p.posed_word,
		previous_word = p.previous_word,
		part_word = p.part_word,
		part_layers = p.part_layers,
		bounds_word = p.bounds_word,
		vertices_posed = p.vertices_posed,
		first_vertex = p.first_vertex,
		first_cluster = p.first_cluster,
		flags = p.flags,
		lod_reach = p.lod_reach,
		bvh_root = p.bvh_root if p.bvh_node_count > 0 else GPU_NONE,
		triangle_offset = p.triangle_offset,
	}
}

@(private)
pose_header_write :: proc(s: ^Scene_State, p: ^Pose_Slot) {
	if p.header_word == GPU_NONE {return}
	header := gpu_pose(p^)
	words := transmute([POSE_WORDS]u32)header
	copy(s.indices[p.header_word:][:POSE_WORDS], words[:])
	range_add(&s.pool_dirty[.Index], {p.header_word, POSE_WORDS})
	s.geometry_dirty = true
}

// How many times the scene's vertex pool buffer was rebuilt (extensions watch this to rewrite their vertices).
vertices_made :: proc(r: ^Renderer) -> u64 {return r.scene.vertices_made}

@(private)
frame_eyes :: proc(frame: Frame_Desc, eyes: ^[VIEW_CAPACITY + TEXTURE_VIEW_CAPACITY + 2]Vec3) -> []Vec3 {
	count := 0
	window := false
	for view in frame.views {
		if view.disabled || count >= len(eyes) - 2 {continue}
		eyes[count] = view.camera.position; count += 1
		window ||= view.texture == 0
	}
	if !window && !frame_views_only(frame) {eyes[count] = frame.camera.position; count += 1}
	if frame.detail.on {eyes[count] = frame.detail.camera.position; count += 1}
	return eyes[:count]
}

@(private)
pose_bounds_of :: proc "contextless" (s: ^Scene_State, mesh: Mesh_Record, handle: Pose_Handle) -> (low, high: Vec3) {
	p := pose_get(s, handle)
	if p != nil && p.has_bounds {
		return p.bounds_min - p.reach, p.bounds_max + p.reach
	}
	reach := p.reach if p != nil else 0
	return mesh.bounds_min - reach, mesh.bounds_max + reach
}

@(private)
pose_unlink_instance :: proc(s: ^Scene_State, index: u32) {
	if int(index) >= len(s.instance_pose) {return}
	handle := s.instance_pose[index]
	if handle == 0 {return}
	p := pose_get(s, handle)
	before, after := s.instance_pose_prev[index], s.instance_pose_next[index]
	if before >= 0 {s.instance_pose_next[before] = after} else if p != nil && p.first_instance == i32(index) {p.first_instance = after}
	if after >= 0 {s.instance_pose_prev[after] = before}
	s.instance_pose[index] = 0
	s.instance_pose_prev[index], s.instance_pose_next[index] = -1, -1
}

@(private)
pose_link_instance :: proc(s: ^Scene_State, index: u32, handle: Pose_Handle) {
	if int(index) < len(s.instance_pose) && (s.instance_pose[index] == 0) != (handle == 0) {
		s.active_programs_dirty = true
	}
	pose_unlink_instance(s, index)
	p := pose_get(s, handle)
	if p == nil {return}
	head := p.first_instance
	s.instance_pose[index] = handle
	s.instance_pose_next[index], s.instance_pose_prev[index] = head, -1
	if head >= 0 {s.instance_pose_prev[head] = i32(index)}
	p.first_instance = i32(index)
}

@(private)
skin_binding_release :: proc(r: ^Renderer, binding: ^Skin_Binding) {
	if binding == nil {return}
	binding.references -= 1
	if binding.references > 0 {return}
	s := &r.scene
	skin_pool_free(&s.skin_influences, binding.influence_first, binding.influence_count)
	skin_pool_free(&s.morph_ranges, binding.morph_range_first, binding.morph_range_count)
	skin_pool_free(&s.morph_deltas, binding.morph_delta_first, binding.morph_delta_count)
	delete(binding.bounds, binding.allocator)
	delete(binding.morph_reach, binding.allocator)
	free(binding, binding.allocator)
}

@(private)
skin_influences_valid :: proc(influences: []Skin_Influence, joint_count: u32) -> bool {
	if joint_count == 0 {return false}
	for inf in influences {
		sum: u32
		for w, i in inf.weights {
			if w == 0 {continue}
			if u32(inf.joints[i]) >= joint_count {return false}
			sum += u32(w)
		}
		if sum == 0 {return false}
	}
	return true
}

@(private)
skin_palette_valid :: proc(palette: []Mat4) -> bool {
	for transform in palette {
		for row in 0 ..< 3 {
			for col in 0 ..< 4 {
				v := transform[row, col]
				if !(abs(v) <= max(f32)) {return false}
			}
		}
		if transform[3, 0] != 0 || transform[3, 1] != 0 || transform[3, 2] != 0 || transform[3, 3] != 1 {return false}
	}
	return true
}

@(private)
skin_morph_valid :: proc(morph: Morph_Data, vertex_count: int) -> bool {
	if morph.count == 0 {return len(morph.ranges) == 0 && len(morph.deltas) == 0}
	if morph.count > MORPH_MAX_TARGETS || len(morph.ranges) != vertex_count {return false}
	if len(morph.deltas) > 0 && !(morph.step > 0 && morph.step <= max(f32)) {return false}
	if len(morph.deltas) == 0 && !(morph.step >= 0 && morph.step <= max(f32)) {return false}
	for r in morph.ranges {
		if u64(r.first) + u64(r.count) > u64(len(morph.deltas)) {return false}
	}
	for d in morph.deltas {
		if d.target >= morph.count {return false}
	}
	return true
}

@(private)
skin_morph_equal :: proc(s: ^Scene_State, binding: ^Skin_Binding, morph: Morph_Data) -> bool {
	if binding.morph_count != morph.count {return false}
	if morph.count == 0 {return true}
	if binding.morph_step != morph.step || int(binding.morph_range_count) != len(morph.ranges) || int(binding.morph_delta_count) != len(morph.deltas) {return false}
	held_ranges := s.morph_ranges.data[binding.morph_range_first:][:binding.morph_range_count]
	held_deltas := s.morph_deltas.data[binding.morph_delta_first:][:binding.morph_delta_count]
	return mem.compare(slice_bytes(held_ranges), slice_bytes(morph.ranges)) == 0 && mem.compare(slice_bytes(held_deltas), slice_bytes(morph.deltas)) == 0
}

@(private)
skin_binding_create :: proc(r: ^Renderer, original: Mesh_Record, influences: []Skin_Influence, joint_count: u32, morph: Morph_Data) -> ^Skin_Binding {
	s := &r.scene
	binding, alloc_err := new(Skin_Binding, r.allocator)
	if alloc_err != nil {return nil}
	binding.allocator, binding.references = r.allocator, 1
	success := false
	defer if !success {skin_binding_release(r, binding)}
	inf_first, inf_ok := skin_pool_alloc(&s.skin_influences, u32(len(influences)))
	if !inf_ok {return nil}
	copy(s.skin_influences.data[inf_first:][:len(influences)], influences)
	skin_pool_mark(&s.skin_influences, inf_first, u32(len(influences)))
	binding.influence_first, binding.influence_count = inf_first, u32(len(influences))
	if morph.count > 0 {
		r_first, r_ok := skin_pool_alloc(&s.morph_ranges, u32(len(morph.ranges)))
		if !r_ok {return nil}
		copy(s.morph_ranges.data[r_first:][:len(morph.ranges)], morph.ranges)
		skin_pool_mark(&s.morph_ranges, r_first, u32(len(morph.ranges)))
		binding.morph_range_first, binding.morph_range_count = r_first, u32(len(morph.ranges))
		if len(morph.deltas) > 0 {
			d_first, d_ok := skin_pool_alloc(&s.morph_deltas, u32(len(morph.deltas)))
			if !d_ok {return nil}
			copy(s.morph_deltas.data[d_first:][:len(morph.deltas)], morph.deltas)
			skin_pool_mark(&s.morph_deltas, d_first, u32(len(morph.deltas)))
			binding.morph_delta_first, binding.morph_delta_count = d_first, u32(len(morph.deltas))
		}
		binding.morph_count, binding.morph_step = morph.count, morph.step
	}
	if binding.bounds, alloc_err = make([]Skin_Joint_Bounds, joint_count, r.allocator); alloc_err != nil {return nil}
	p := record_pooled(s, original)
	for whole, ordinal in p.clusters {
		g, c, resident := pooled_cluster(p, u32(ordinal))
		if !resident {continue}
		for local in 0 ..< asset.cluster_vertex_count(c) {
			v_idx := int(whole.vertex_first + local)
			if v_idx >= len(influences) {continue}
			pos := asset.cluster_position(g, c, local)
			inf := influences[v_idx]
			for w, i in inf.weights {
				if w == 0 {continue}
				b := &binding.bounds[inf.joints[i]]
				if !b.valid {b^ = {pos, pos, true}} else {b.min = linalg.min(b.min, pos); b.max = linalg.max(b.max, pos)}
			}
		}
	}
	if morph.count > 0 {
		if binding.morph_reach, alloc_err = make([]f32, morph.count, r.allocator); alloc_err != nil {return nil}
		for delta in morph.deltas {
			binding.morph_reach[delta.target] = max(binding.morph_reach[delta.target], linalg.length(asset.morph_position(delta.position, morph.step)))
		}
	}
	s.geometry_dirty = true
	success = true
	return binding
}

// The vertices of level 0 of a mesh: what a pose locked to level 0 holds.
@(private)
level0_vertices :: proc(s: ^Scene_State, m: Mesh_Record) -> (count, clusters: u32) {
	first, cluster_count := record_level(s, m, 0)
	clusters = cluster_count
	for ordinal in first ..< first + cluster_count {
		c := mem.slice_data_cast([]asset.Cluster, s.indices[m.cluster_word + ordinal * CLUSTER_WORDS:][:CLUSTER_WORDS])[0]
		count = max(count, c.vertex_first + asset.cluster_vertex_count(c))
	}
	return
}

// The vertex and cluster range posed by a Pose_Slot on source mesh m.
@(private)
pose_range_compute :: proc(s: ^Scene_State, m: Mesh_Record, first_level: u32, level0_only: bool) -> (level, first_cluster, cluster_count, first_vertex, vertices_posed, flags: u32) {
	if level0_only {
		count, clusters := level0_vertices(s, m)
		return 0, 0, clusters, 0, count, POSE_FLAG_LEVEL0
	}
	level = min(first_level, max(m.level_count, 1) - 1)
	first_cluster, _ = record_level(s, m, level)
	cluster_count = m.cluster_count - first_cluster
	if cluster_count == 0 {return 0, 0, 0, 0, 0, 0}
	clusters := mem.slice_data_cast([]asset.Cluster, s.indices[m.cluster_word:][:m.cluster_count * CLUSTER_WORDS])
	first_vertex = clusters[first_cluster].vertex_first
	vertices_posed = m.vertex_count - first_vertex
	flags = level << POSE_LEVEL_SHIFT
	return
}

// Reorders the software BVH nodes of a pose breadth-first so skin_refit.comp
// can refit every level bottom-up in parallel. Preserves BVH_UNUSED_NODE.
@(private)
pose_tree_breadth_first :: proc(r: ^Renderer, p: ^Pose_Slot) -> bool {
	s := &r.scene
	if p.bvh_node_count == 0 {return true}
	n := int(p.bvh_node_count)
	nodes := s.blas_nodes[p.bvh_root:][:n]
	out, err := make([]Gpu_Bvh_Node, n, context.temp_allocator)
	if err != nil {return false}
	p.levels = {}
	first := 1
	if n > BVH_UNUSED_NODE {out[BVH_UNUSED_NODE], first = {}, BVH_UNUSED_NODE + 1}
	out[0] = nodes[0]
	head, end, next := 0, 1, first
	for &level in p.levels {
		level = {u32(head), u32(end - head)}
		for &node in out[head:end] {
			if node.count != 0 {continue}
			if int(node.left_first) + 1 >= n || next + 1 >= n {return false}
			out[next], out[next + 1] = nodes[node.left_first], nodes[node.left_first + 1]
			node.left_first = u32(next)
			next += 2
		}
		head, end = max(end, first), next
	}
	if head != end || next != n {return false}
	copy(nodes, out)
	range_add(&s.pool_dirty[.Node], {p.bvh_root, p.bvh_node_count})
	return true
}

// Whether ray cut k on source mesh m only references clusters >= first_cluster.
@(private)
pose_ray_cut_valid :: proc(s: ^Scene_State, m: Mesh_Record, first_cluster: u32, cut: u32) -> bool {
	if cut >= m.ray_count {return false}
	if first_cluster == 0 {return true}
	ray := m.rays[cut]
	if ray.table_count > 0 {
		for primitive in s.indices[ray.table_word:][:ray.table_count] {
			if primitive >> PRIMITIVE_TRIANGLE_BITS < first_cluster {return false}
		}
		return true
	}
	if ray.triangle_count > 0 {
		for tri in s.blas_triangles[ray.triangle_offset:][:ray.triangle_count] {
			if tri.primitive >> PRIMITIVE_TRIANGLE_BITS < first_cluster {return false}
		}
		return true
	}
	return false
}

// The finest ray cut a pose can trace: cut 0, or of one that starts above level 0 the
// first of the clusters it holds. A new pose starts there, as an unposed instance does.
@(private)
pose_ray_cut_finest :: proc(s: ^Scene_State, m: Mesh_Record, first_cluster: u32) -> u32 {
	for k in 0 ..< m.ray_count {
		if pose_ray_cut_valid(s, m, first_cluster, k) {return k}
	}
	return 0
}

// Releases a pose's software BVH and/or hardware BLAS.
@(private)
pose_ray_release :: proc(r: ^Renderer, p: ^Pose_Slot) {
	s := &r.scene
	if p.blas != 0 {
		if r.device != nil {rhi.accel_destroy(r.device, p.blas)}
		p.blas = 0
		geometry_released(s, u64(p.triangle_count) * BLAS_TRIANGLE_BYTES)
	}
	if p.blas_index_count > 0 {
		pool_release(&s.indices, &s.pool_free[.Index], p.blas_index_word, p.blas_index_count)
		p.blas_index_word, p.blas_index_count = 0, 0
	}
	if p.bvh_node_count > 0 {
		pool_release(&s.blas_nodes, &s.pool_free[.Node], p.bvh_root, p.bvh_node_count)
		pool_release(&s.blas_triangles, &s.pool_free[.Triangle], p.triangle_offset, p.triangle_count)
		p.bvh_root, p.bvh_node_count = 0, 0
		p.triangle_offset, p.triangle_count = 0, 0
		p.levels = {}
	}
}

// Clones source.rays[cut]'s software BVH into the pose slot (reordered breadth-first).
@(private)
pose_sw_bvh_init :: proc(r: ^Renderer, p: ^Pose_Slot) -> bool {
	s := &r.scene
	if int(p.source) >= len(s.meshes) {return false}
	m := s.meshes[p.source]
	if p.ray_cut >= m.ray_count {return false}
	ray := m.rays[p.ray_cut]
	if ray.bvh_node_count == 0 || ray.triangle_count == 0 {return true}
	if !pool_room(r, .Node, int(ray.bvh_node_count)) || !pool_room(r, .Triangle, int(ray.triangle_count)) {return false}
	node_first, node_ok := pool_take(&s.blas_nodes, &s.pool_free[.Node], ray.bvh_node_count)
	if !node_ok {return false}
	tri_first, tri_ok := pool_take(&s.blas_triangles, &s.pool_free[.Triangle], ray.triangle_count)
	if !tri_ok {
		pool_release(&s.blas_nodes, &s.pool_free[.Node], node_first, ray.bvh_node_count)
		return false
	}
	copy(s.blas_nodes[node_first:][:ray.bvh_node_count], s.blas_nodes[ray.bvh_root:][:ray.bvh_node_count])
	copy(s.blas_triangles[tri_first:][:ray.triangle_count], s.blas_triangles[ray.triangle_offset:][:ray.triangle_count])
	range_add(&s.pool_dirty[.Node], {node_first, ray.bvh_node_count})
	range_add(&s.pool_dirty[.Triangle], {tri_first, ray.triangle_count})
	p.bvh_root, p.bvh_node_count = node_first, ray.bvh_node_count
	p.triangle_offset, p.triangle_count = tri_first, ray.triangle_count
	if !pose_tree_breadth_first(r, p) {
		pose_ray_release(r, p)
		return false
	}
	pose_header_write(s, p)
	return true
}

// Ensures the index buffer for a pose's HW BLAS is populated in s.indices.
// When first_vertex == 0, shares source.rays[cut].posed_index_word across all
// poses of source at that cut.
@(private)
pose_hw_indices_ensure :: proc(r: ^Renderer, p: ^Pose_Slot) -> (index_word, index_count: u32, ok: bool) {
	s := &r.scene
	if int(p.source) >= len(s.meshes) {return 0, 0, false}
	m := &s.meshes[p.source]
	if p.ray_cut >= m.ray_count {return 0, 0, false}
	ray := &m.rays[p.ray_cut]
	if ray.table_count == 0 {return 0, 0, false}
	if p.first_vertex == 0 && ray.posed_index_count == ray.table_count * 3 {
		return ray.posed_index_word, ray.posed_index_count, true
	}
	if p.first_vertex > 0 && p.blas_index_count == ray.table_count * 3 {
		return p.blas_index_word, p.blas_index_count, true
	}
	need := ray.table_count * 3
	if !pool_room(r, .Index, int(need)) {return 0, 0, false}
	if reserve(&s.indices, len(s.indices) + int(need)) != nil {return 0, 0, false}
	mesh_filled(s, u32(p.source))
	pm := record_pooled(s, m^)
	// Ensure table_opaque matches current m.tested before reading primitives.
	if ray.blas == 0 && ray.input_indices == 0 {
		ray.table_opaque = table_partition(pm, m.tested, s.indices[ray.table_word:][:ray.table_count])
		range_add(&s.pool_dirty[.Index], {ray.table_word, ray.table_count})
		range_add(&s.mesh_dirty, {u32(p.source), 1})
	}
	first, taken := pool_take(&s.indices, &s.pool_free[.Index], need)
	if !taken {return 0, 0, false}
	primitives := s.indices[ray.table_word:][:ray.table_count]
	for primitive, t in primitives {
		posed_input_indices(pm, primitive, p.first_vertex, s.indices[first + u32(t) * 3:][:3])
	}
	range_add(&s.pool_dirty[.Index], {first, need})
	s.geometry_dirty = true
	if p.first_vertex == 0 {
		ray.posed_index_word, ray.posed_index_count = first, need
	} else {
		p.blas_index_word, p.blas_index_count = first, need
	}
	return first, need, true
}

@(private)
pose_blas_desc :: proc(r: ^Renderer, p: ^Pose_Slot) -> (desc: rhi.Blas_Desc, ok: bool) {
	s := &r.scene
	if int(p.source) >= len(s.meshes) {return}
	m := s.meshes[p.source]
	if p.ray_cut >= m.ray_count {return}
	ray := m.rays[p.ray_cut]
	index_word, index_count: u32
	if p.first_vertex == 0 {
		index_word, index_count = ray.posed_index_word, ray.posed_index_count
	} else {
		index_word, index_count = p.blas_index_word, p.blas_index_count
	}
	if index_count == 0 || ray.table_count == 0 {return}
	desc = rhi.Blas_Desc{
		vertex_buffer = s.vertex_buffer,
		vertex_offset = u64(p.posed_word) * 4,
		vertex_stride = size_of(Gpu_Posed_Vertex),
		vertex_count = p.vertices_posed,
		index_buffer = s.index_buffer,
		index_offset = u64(index_word) * 4,
		triangle_count = index_count / 3,
		masked_count = (index_count / 3) - min(ray.table_opaque, index_count / 3),
		name = "pose blas",
		deformable = true,
		compact = false,
	}
	return desc, true
}

// Called inside renderer_commit_geometry before pool_dirty copies are recorded
// so posed HW BLAS index buffers and Gpu_Pose headers are uploaded in time.
@(private)
poses_blas_inputs_ensure :: proc(r: ^Renderer) {
	if !r.hardware_rt {return}
	s := &r.scene
	for handle in s.pose_active {
		p := pose_get(s, handle)
		if p == nil || p.blas != 0 || mesh_pending(s, u32(p.source)) {continue}
		pose_hw_indices_ensure(r, p)
	}
}

// Called when mesh_rays_complete builds SW trees or HW tables for a source mesh.
@(private)
poses_source_rays_completed :: proc(r: ^Renderer, source: Mesh_Handle) {
	s := &r.scene
	for handle in s.pose_active {
		p := pose_get(s, handle)
		if p == nil || p.source != source {continue}
		if !r.hardware_rt && p.bvh_node_count == 0 {
			pose_sw_bvh_init(r, p)
		}
		p.dirty, p.retrace = true, true
	}
}

// Called when meshes_tested_update changes m.tested on a source mesh.
@(private)
poses_source_tested_changed :: proc(r: ^Renderer, source: Mesh_Handle) {
	s := &r.scene
	for handle in s.pose_active {
		p := pose_get(s, handle)
		if p == nil || p.source != source {continue}
		if p.blas != 0 && r.device != nil {
			rhi.accel_destroy(r.device, p.blas)
			p.blas = 0
		}
		if p.blas_index_count > 0 {
			pool_release(&s.indices, &s.pool_free[.Index], p.blas_index_word, p.blas_index_count)
			p.blas_index_word, p.blas_index_count = 0, 0
		}
		p.retrace = true
		s.tlas_dirty = true
	}
}

// Updates the coarse ray-LOD cut of a pose, rebuilding/swapping its SW BVH or HW BLAS.
pose_ray_cut_set :: proc(r: ^Renderer, handle: Pose_Handle, cut: u32, pinned := true) -> bool {
	if r == nil {return false}
	s := &r.scene
	p := pose_get(s, handle)
	if p == nil || int(p.source) >= len(s.meshes) {return false}
	m := s.meshes[p.source]
	if cut >= m.ray_count {return false}
	if p.flags & POSE_FLAG_LEVEL0 != 0 && cut != 0 {return false}
	if !pose_ray_cut_valid(s, m, p.first_cluster, cut) {return false}
	p.ray_cut_pinned = pinned
	if cut == p.ray_cut {return true}
	pose_ray_release(r, p)
	p.ray_cut = cut
	if !r.hardware_rt {
		if !pose_sw_bvh_init(r, p) {return false}
	} else {
		pose_hw_indices_ensure(r, p)
		pose_header_write(s, p)
	}
	// Its new structure holds no pose yet: out of every view it is posed in this frame all the same.
	p.retrace, p.external_read = true, true
	for index := p.first_instance; index >= 0; index = s.instance_pose_next[index] {
		inst := &s.instances[index]
		mesh_id := inst.meta.x & INSTANCE_MESH_MASK
		inst.meta.x = mesh_id | cut << INSTANCE_RAY_SHIFT | inst.meta.x & (INSTANCE_UNSHADOWED | INSTANCE_VIEWMODEL | INSTANCE_FLAG_GLASS)
		instance_touch(s, u32(index))
	}
	s.tlas_dirty = true
	return true
}

// Fills dst_word (vertices_posed * POSED_WORDS u32s) with rest vertices from source.
@(private)
pose_fill_rest :: proc(s: ^Scene_State, m: Mesh_Record, p: ^Pose_Slot, dst_word: u32) {
	span := p.vertices_posed * POSED_WORDS
	dst := mem.slice_data_cast([]Gpu_Posed_Vertex, s.vertices[dst_word:][:span])
	pm := record_pooled(s, m)
	for ordinal in p.first_cluster ..< p.first_cluster + p.cluster_count {
		g, c, resident := pooled_cluster(pm, ordinal)
		if !resident {continue}
		whole := pm.clusters[ordinal]
		for local in 0 ..< asset.cluster_vertex_count(c) {
			v := asset.cluster_vertex(g, c, local)
			dst[whole.vertex_first + local - p.first_vertex] = {
				position = v.position,
				normal = v.normal,
				tangent = v.tangent,
			}
		}
	}
}

// Allocates a Pose_Slot's rest vertex buffer in s.vertices and fills it from source.
@(private)
pose_rest_ensure :: proc(r: ^Renderer, p: ^Pose_Slot) -> bool {
	if p.rest_word != GPU_NONE {return true}
	s := &r.scene
	if int(p.source) >= len(s.meshes) {return false}
	m := s.meshes[p.source]
	mesh_filled(s, u32(p.source))
	span := p.vertices_posed * POSED_WORDS
	if !pool_room(r, .Vertex, int(span)) {return false}
	word, ok := pool_take(&s.vertices, &s.pool_free[.Vertex], span)
	if !ok {return false}
	pose_fill_rest(s, m, p, word)
	range_add(&s.pool_dirty[.Vertex], {word, span})
	p.rest_word, p.rest_span = word, span
	s.geometry_dirty = true
	return true
}

@(private)
pose_part_ensure :: proc(r: ^Renderer, p: ^Pose_Slot) -> bool {
	if p.part_word != GPU_NONE {return true}
	s := &r.scene
	single := p.vertices_posed * POSED_WORDS
	span := 2 * single
	if !pool_room(r, .Vertex, int(span)) {return false}
	word, ok := pool_take(&s.vertices, &s.pool_free[.Vertex], span)
	if !ok {return false}
	copy(s.vertices[word:][:single], s.vertices[p.posed_word:][:single])
	copy(s.vertices[word + single:][:single], s.vertices[p.posed_word:][:single])
	range_add(&s.pool_dirty[.Vertex], {word, span})
	p.part_word, p.part_span = word, span
	pose_header_write(s, p)
	return true
}

// Core Pose_Slot allocator shared by skin_create, deformable_create, and displaced_create.
@(private)
pose_slot_alloc :: proc(r: ^Renderer, source: Mesh_Handle, first_level: u32, with_rest: bool, with_part: bool, level0_only := false) -> (handle: Pose_Handle, ok: bool) {
	s := &r.scene
	if int(source) >= len(s.meshes) {return 0, false}
	original := s.meshes[source]
	if original.vertex_count == 0 || original.retired {return 0, false}
	mesh_filled(s, u32(source))
	level, first_cluster, cluster_count, first_vertex, vertices_posed, flags := pose_range_compute(s, original, first_level, level0_only)
	if vertices_posed == 0 || cluster_count == 0 {return 0, false}
	vertex_span := 2 * vertices_posed * POSED_WORDS + cluster_count * POSED_BOUNDS_WORDS
	part_span := 2 * vertices_posed * POSED_WORDS if with_part else u32(0)
	rest_span := vertices_posed * POSED_WORDS if with_rest else u32(0)
	if !pool_room(r, .Vertex, int(vertex_span + part_span + rest_span)) || !pool_room(r, .Index, POSE_WORDS) {return 0, false}
	if len(s.free_poses) == 0 && reserve(&s.poses, len(s.poses) + 1) != nil {return 0, false}
	if reserve(&s.pose_active, len(s.pose_active) + 1) != nil {return 0, false}
	posed_word, took_v := pool_take(&s.vertices, &s.pool_free[.Vertex], vertex_span)
	if !took_v {return 0, false}
	header_word, took_i := pool_take(&s.indices, &s.pool_free[.Index], POSE_WORDS)
	if !took_i {
		pool_release(&s.vertices, &s.pool_free[.Vertex], posed_word, vertex_span)
		return 0, false
	}
	mem.zero_slice(s.vertices[posed_word:][:vertex_span])
	range_add(&s.pool_dirty[.Vertex], {posed_word, vertex_span})
	slot_idx: u32
	if len(s.free_poses) > 0 {
		slot_idx = pop(&s.free_poses)
	} else {
		slot_idx = u32(len(s.poses))
		append(&s.poses, Pose_Slot{})
	}
	p := &s.poses[slot_idx]
	generation := p.generation + 1
	handle = Pose_Handle(base.handle_make(slot_idx, generation))
	p^ = {
		allocator = r.allocator,
		alive = true,
		generation = generation,
		source = source,
		header_word = header_word,
		posed_word = posed_word,
		previous_word = posed_word + vertices_posed * POSED_WORDS,
		bounds_word = posed_word + 2 * vertices_posed * POSED_WORDS,
		vertex_span = vertex_span,
		part_word = GPU_NONE,
		rest_word = GPU_NONE,
		part_joint_first = GPU_NONE,
		first_level = level,
		first_cluster = first_cluster,
		cluster_count = cluster_count,
		first_vertex = first_vertex,
		vertices_posed = vertices_posed,
		flags = flags,
		bounds_min = original.bounds_min,
		bounds_max = original.bounds_max,
		lod_reach = original.lod_reach,
		first_instance = -1,
		refits = int(slot_idx) % SKIN_REBUILD_INTERVAL,
		fresh = true,
		dirty = true,
		retrace = false,
	}
	p.source = source
	// Fill current and previous posed streams with rest vertices so an un-updated pose stays at rest.
	single_span := vertices_posed * POSED_WORDS
	pose_fill_rest(s, original, p, posed_word)
	copy(s.vertices[posed_word + single_span:][:single_span], s.vertices[posed_word:][:single_span])
	s.meshes[source].pose_refs += 1
	append(&s.pose_active, handle)
	success := false
	defer if !success {pose_remove(r, handle)}
	if with_part && !pose_part_ensure(r, p) {return 0, false}
	if with_rest && !pose_rest_ensure(r, p) {return 0, false}
	p.ray_cut = pose_ray_cut_finest(s, s.meshes[source], first_cluster)
	if !r.hardware_rt {
		if !pose_sw_bvh_init(r, p) {return 0, false}
	} else {
		pose_hw_indices_ensure(r, p)
	}
	pose_header_write(s, p)
	s.geometry_dirty = true
	success = true
	return handle, true
}

// Attaches skinning (joints, influences, optional morph targets and collapsed part)
// to an existing Pose_Slot (e.g. one that already has an external deformer).
pose_skin_attach :: proc(r: ^Renderer, handle: Pose_Handle, influences: []Skin_Influence, joint_count: u32, morph := Morph_Data{}, part := false) -> bool {
	if r == nil {return false}
	s := &r.scene
	p := pose_get(s, handle)
	if p == nil || p.has_skin {return false}
	original := &s.meshes[p.source]
	valid_len := len(influences) == int(original.vertex_count) || (p.flags & POSE_FLAG_LEVEL0 != 0 && len(influences) == int(p.vertices_posed))
	if !valid_len || !skin_influences_valid(influences, joint_count) || !skin_morph_valid(morph, len(influences)) {return false}
	if original.skin_binding != nil {
		b := original.skin_binding
		held := s.skin_influences.data[b.influence_first:][:b.influence_count]
		if int(b.influence_count) != len(influences) || len(b.bounds) != int(joint_count) || mem.compare(slice_bytes(influences), slice_bytes(held)) != 0 || !skin_morph_equal(s, b, morph) {return false}
	}
	binding := original.skin_binding
	if binding != nil {
		binding.references += 1
	} else {
		binding = skin_binding_create(r, original^, influences, joint_count, morph)
		if binding == nil {return false}
		original.skin_binding = binding
		binding.references += 1
	}
	joint_first, j_ok := skin_pool_alloc(&s.skin_joints, joint_count)
	if !j_ok {
		skin_binding_release(r, binding)
		return false
	}
	identity := rows_3x4(Mat4(1))
	for i in 0 ..< joint_count {s.skin_joints.data[joint_first + i] = {identity, identity}}
	skin_pool_mark(&s.skin_joints, joint_first, joint_count)
	part_joint_first := GPU_NONE
	if part {
		if !pose_part_ensure(r, p) {
			skin_pool_free(&s.skin_joints, joint_first, joint_count)
			skin_binding_release(r, binding)
			return false
		}
		pj_ok: bool
		part_joint_first, pj_ok = skin_pool_alloc(&s.skin_joints, joint_count)
		if !pj_ok {
			skin_pool_free(&s.skin_joints, joint_first, joint_count)
			skin_binding_release(r, binding)
			return false
		}
		for i in 0 ..< joint_count {s.skin_joints.data[part_joint_first + i] = {identity, identity}}
		skin_pool_mark(&s.skin_joints, part_joint_first, joint_count)
	}
	mw_first := u32(0)
	if morph.count > 0 {
		mw_ok: bool
		mw_first, mw_ok = skin_pool_alloc(&s.morph_weights, morph.count)
		if !mw_ok {
			if part_joint_first != GPU_NONE {skin_pool_free(&s.skin_joints, part_joint_first, joint_count)}
			skin_pool_free(&s.skin_joints, joint_first, joint_count)
			skin_binding_release(r, binding)
			return false
		}
		mem.zero_slice(s.morph_weights.data[mw_first:][:morph.count])
		skin_pool_mark(&s.morph_weights, mw_first, morph.count)
	}
	p.has_skin = true
	p.binding = binding
	p.joint_first = joint_first
	p.joint_count = joint_count
	p.part_joint_first = part_joint_first
	p.has_part = part
	p.morph_weight_first = mw_first
	p.morph_weight_count = morph.count
	traced, tr_err := make([][3]Vec4, joint_count, r.allocator)
	if tr_err == nil {
		for &rows in traced {rows = identity}
		p.traced = traced
	}
	if morph.count > 0 {
		tm, tm_err := make([]f32, morph.count, r.allocator)
		if tm_err == nil {p.traced_morph = tm}
	}
	p.dirty = true
	pose_header_write(s, p)
	return true
}

// Detaches skinning from a Pose_Slot without destroying external deformers.
pose_skin_detach :: proc(r: ^Renderer, handle: Pose_Handle) -> bool {
	if r == nil {return false}
	s := &r.scene
	p := pose_get(s, handle)
	if p == nil || !p.has_skin {return false}
	skin_pool_free(&s.skin_joints, p.joint_first, p.joint_count)
	if p.part_joint_first != GPU_NONE {
		skin_pool_free(&s.skin_joints, p.part_joint_first, p.joint_count)
		p.part_joint_first = GPU_NONE
	}
	if p.morph_weight_count > 0 {
		skin_pool_free(&s.morph_weights, p.morph_weight_first, p.morph_weight_count)
		p.morph_weight_first, p.morph_weight_count = 0, 0
	}
	if p.part_span > 0 {
		pool_release(&s.vertices, &s.pool_free[.Vertex], p.part_word, p.part_span)
		p.part_word, p.part_span = GPU_NONE, 0
	}
	delete(p.traced, p.allocator); p.traced = nil
	delete(p.traced_morph, p.allocator); p.traced_morph = nil
	skin_binding_release(r, p.binding)
	p.binding = nil
	p.has_skin = false
	p.has_part = false
	p.part_layers = 0
	p.joint_first, p.joint_count = 0, 0
	if p.has_external {
		pose_rest_ensure(r, p)
	}
	p.dirty, p.retrace = true, true
	pose_header_write(s, p)
	return true
}

// Attaches an external GPU deformer onto an existing Pose_Slot (including an
// already-skinned Pose_Slot for composable skin -> deform -> //! vertex).
pose_deform_attach :: proc(r: ^Renderer, handle: Pose_Handle) -> bool {
	if r == nil {return false}
	s := &r.scene
	p := pose_get(s, handle)
	if p == nil {return false}
	if p.has_external {return true}
	if !p.has_skin {
		if !pose_rest_ensure(r, p) {return false}
	}
	p.has_external = true
	p.dirty, p.retrace = true, true
	return true
}

// Detaches an external GPU deformer from a Pose_Slot.
pose_deform_detach :: proc(r: ^Renderer, handle: Pose_Handle) -> bool {
	if r == nil {return false}
	s := &r.scene
	p := pose_get(s, handle)
	if p == nil || !p.has_external {return false}
	p.has_external = false
	if p.has_skin {
		p.dirty, p.retrace = true, true
	}
	return true
}

// Creates a skinned Pose_Slot over source without cloning source's mesh data.
skin_create :: proc(r: ^Renderer, source: Mesh_Handle, influences: []Skin_Influence, joint_count: u32, morph := Morph_Data{}, part := false, first_level: u32 = 0) -> (Pose_Handle, bool) {
	if r == nil {return 0, false}
	s := &r.scene
	if int(source) >= len(s.meshes) || s.meshes[source].vertex_count == 0 || s.meshes[source].retired {return 0, false}
	original := s.meshes[source]
	level0_only := false
	if len(influences) != int(original.vertex_count) {
		level0, _ := level0_vertices(s, original)
		if first_level != 0 || len(influences) != int(level0) {return 0, false}
		level0_only = true
	}
	if !skin_influences_valid(influences, joint_count) || !skin_morph_valid(morph, len(influences)) {return 0, false}
	if first_level >= max(original.level_count, 1) {return 0, false}
	handle, ok := pose_slot_alloc(r, source, first_level, false, part, level0_only)
	if !ok {return 0, false}
	if !pose_skin_attach(r, handle, influences, joint_count, morph, part) {
		pose_remove(r, handle)
		return 0, false
	}
	return handle, true
}

// Returns the rest object-space bounds of a mesh.
mesh_bounds :: proc(r: ^Renderer, handle: Mesh_Handle) -> (bounds_min, bounds_max: Vec3, ok: bool) {
	if r == nil {return}
	s := &r.scene
	if int(handle) >= len(s.meshes) || s.meshes[handle].vertex_count == 0 {return}
	return s.meshes[handle].bounds_min, s.meshes[handle].bounds_max, true
}

// Creates an external-deformer Pose_Slot over source without cloning source's mesh data.
// level0_only: the pose holds the vertices of level 0 alone and its cut stays there, for a
// deformer driven by the topology of level 0 (cloth), which the coarser levels do not share.
deformable_create :: proc(r: ^Renderer, source: Mesh_Handle, first_level: u32 = 0, level0_only := false) -> (Pose_Handle, bool) {
	if r == nil {return 0, false}
	s := &r.scene
	if int(source) >= len(s.meshes) || s.meshes[source].vertex_count == 0 || s.meshes[source].retired {return 0, false}
	original := s.meshes[source]
	if first_level >= max(original.level_count, 1) || level0_only && first_level != 0 {return 0, false}
	handle, ok := pose_slot_alloc(r, source, first_level, true, false, level0_only)
	if !ok {return 0, false}
	p := pose_get(s, handle)
	p.has_external = true
	return handle, true
}

// Locks a live pose to level 0 of its mesh, as deformable_create makes one with level0_only: it
// holds the vertices of level 0 alone from then on, in the words it already owns, and its cut
// stays there. For a deformer of level 0 that joins a pose skinned over every level. False for a
// pose that starts above level 0.
pose_level0_lock :: proc(r: ^Renderer, handle: Pose_Handle) -> bool {
	if r == nil {return false}
	s := &r.scene
	p := pose_get(s, handle)
	if p == nil || int(p.source) >= len(s.meshes) {return false}
	if p.flags & POSE_FLAG_LEVEL0 != 0 {return true}
	if p.first_level != 0 || p.first_vertex != 0 || mesh_pending(s, u32(p.source)) {return false}
	count, clusters := level0_vertices(s, s.meshes[p.source])
	if count == 0 || clusters == 0 || count > p.vertices_posed || clusters > p.cluster_count {return false}
	if p.ray_cut != 0 && !pose_ray_cut_set(r, handle, 0) {return false}
	p.ray_cut_pinned = true
	if p.blas != 0 {
		if r.device != nil {rhi.accel_destroy(r.device, p.blas)}
		p.blas = 0
		s.tlas_dirty = true
	}
	p.cluster_count, p.vertices_posed = clusters, count
	p.flags |= POSE_FLAG_LEVEL0
	// The previous stream of its collapsed part follows the shorter current one: both are written again.
	p.fresh, p.dirty, p.retrace = true, true, true
	pose_header_write(s, p)
	return true
}

// Releases a Pose_Slot and all GPU pool ranges it owns. If its source mesh was
// previously retired by mesh_remove while poses still referenced it, releases
// the source mesh once the last pose goes.
pose_remove :: proc(r: ^Renderer, handle: Pose_Handle) -> bool {
	if r == nil {return false}
	s := &r.scene
	p := pose_get(s, handle)
	if p == nil {return false}
	// Unlink every scene instance referencing this pose.
	for index := p.first_instance; index >= 0; {
		next := s.instance_pose_next[index]
		s.instance_pose[index] = 0
		s.instance_pose_prev[index], s.instance_pose_next[index] = -1, -1
		if int(index) < len(s.instances) {
			s.instances[index].pose_slot = GPU_NONE
			s.active_programs_dirty = true
			instance_touch(s, u32(index))
		}
		index = next
	}
	p.first_instance = -1
	pose_ray_release(r, p)
	if p.has_skin {
		skin_pool_free(&s.skin_joints, p.joint_first, p.joint_count)
		if p.part_joint_first != GPU_NONE {skin_pool_free(&s.skin_joints, p.part_joint_first, p.joint_count)}
		if p.morph_weight_count > 0 {skin_pool_free(&s.morph_weights, p.morph_weight_first, p.morph_weight_count)}
		delete(p.traced, p.allocator)
		delete(p.traced_morph, p.allocator)
		skin_binding_release(r, p.binding)
	}
	if p.vertex_span > 0 {pool_release(&s.vertices, &s.pool_free[.Vertex], p.posed_word, p.vertex_span)}
	if p.part_span > 0 {pool_release(&s.vertices, &s.pool_free[.Vertex], p.part_word, p.part_span)}
	if p.rest_span > 0 {pool_release(&s.vertices, &s.pool_free[.Vertex], p.rest_word, p.rest_span)}
	if p.header_word != GPU_NONE {pool_release(&s.indices, &s.pool_free[.Index], p.header_word, POSE_WORDS)}
	source := p.source
	p^ = {first_instance = -1, generation = p.generation + 1}
	append(&s.free_poses, base.handle_index(base.Handle(handle)))
	for active, i in s.pose_active {
		if active == handle {unordered_remove(&s.pose_active, i); break}
	}
	s.tlas_dirty = true
	if int(source) < len(s.meshes) && s.meshes[source].pose_refs > 0 {
		s.meshes[source].pose_refs -= 1
		if s.meshes[source].retired && s.meshes[source].pose_refs == 0 {
			mesh_release_final(r, source)
		}
	}
	return true
}

// Updates a skinned Pose_Slot's bone palette, optional morph weights, and optional
// collapsed part palette. Only dirty ranges in the persistent GPU bone/morph
// buffers are uploaded.
skin_update :: proc(r: ^Renderer, handle: Pose_Handle, palette: []Mat4, reset_motion := false, morph_weights: []f32 = nil, part := Skin_Part_Pose{}) -> bool {
	if r == nil {return false}
	s := &r.scene
	p := pose_get(s, handle)
	if p == nil || !p.has_skin || p.binding == nil || len(palette) != int(p.joint_count) || !skin_palette_valid(palette) {return false}
	if len(morph_weights) > 0 && len(morph_weights) != int(p.morph_weight_count) {return false}
	for w in morph_weights {if !(abs(w) <= max(f32)) {return false}}
	if len(part.palette) > 0 {
		if !p.has_part || p.part_joint_first == GPU_NONE || len(part.palette) != int(p.joint_count) || !skin_palette_valid(part.palette) {return false}
	}
	// A teleport is a pose made again: nothing of it, its part or what deforms it keeps the frame before.
	if reset_motion {p.fresh = true}
	joints := s.skin_joints.data[p.joint_first:][:p.joint_count]
	moved := false
	for transform, i in palette {
		rows := rows_3x4(transform)
		prev := rows if p.fresh else joints[i].previous
		if joints[i].current != rows || joints[i].previous != prev {
			joints[i] = {rows, prev}
			moved = true
		}
	}
	if moved && !p.gated {skin_pool_mark(&s.skin_joints, p.joint_first, p.joint_count)}
	if p.morph_weight_count > 0 {
		mw := s.morph_weights.data[p.morph_weight_first:][:p.morph_weight_count]
		mw_moved := false
		for i in 0 ..< int(p.morph_weight_count) {
			w := morph_weights[i] if i < len(morph_weights) else 0
			prev := w if p.fresh else mw[i].y
			if mw[i].x != w || mw[i].y != prev {
				mw[i] = {w, prev}
				mw_moved = true
			}
		}
		if mw_moved {
			if !p.gated {skin_pool_mark(&s.morph_weights, p.morph_weight_first, p.morph_weight_count)}
			moved = true
		}
	}
	if p.has_part && p.part_joint_first != GPU_NONE {
		pjoints := s.skin_joints.data[p.part_joint_first:][:p.joint_count]
		part_pal := part.palette if len(part.palette) > 0 else palette
		p_moved := false
		for transform, i in part_pal {
			rows := rows_3x4(transform)
			prev := rows if p.fresh else pjoints[i].previous
			if pjoints[i].current != rows || pjoints[i].previous != prev {
				pjoints[i] = {rows, prev}
				p_moved = true
			}
		}
		if p_moved {
			if !p.gated {skin_pool_mark(&s.skin_joints, p.part_joint_first, p.joint_count)}
			moved = true
		}
		layers := part.layers & LAYERS_ALL
		if layers != p.part_layers {
			p.part_layers = layers
			pose_header_write(s, p)
			moved = true
		}
	}
	if !moved && !p.fresh && p.has_skin_bounds && !p.has_external {return true}
	// Compute conservative posed object-space AABB from per-joint bind bounds + morph reach.
	low, high := Vec3{max(f32), max(f32), max(f32)}, Vec3{-max(f32), -max(f32), -max(f32)}
	any_bound := false
	for b, i in p.binding.bounds {
		if !b.valid {continue}
		lo, hi := transform_bounds(palette[i], b.min, b.max)
		if !any_bound {low, high, any_bound = lo, hi, true} else {low = linalg.min(low, lo); high = linalg.max(high, hi)}
	}
	if any_bound {
		morph_pad: f32
		for reach, i in p.binding.morph_reach {
			if i < len(morph_weights) {morph_pad += abs(morph_weights[i]) * reach}
		}
		low -= morph_pad
		high += morph_pad
		p.skin_bounds_min, p.skin_bounds_max, p.has_skin_bounds = low, high, true
		if low != p.bounds_min || high != p.bounds_max || !p.has_bounds {
			p.bounds_min, p.bounds_max, p.has_bounds = low, high, true
			p.bounds_dirty = true
			// Update lod_reach conservatively so DAG instance_levels covers moved limbs.
			orig := s.meshes[p.source]
			drift := linalg.length(linalg.max(linalg.max(orig.bounds_min - low, high - orig.bounds_max), 0))
			reach := orig.lod_reach + drift
			if reach != p.lod_reach {
				p.lod_reach = reach
				pose_header_write(s, p)
			}
		}
	}
	if moved || p.fresh {
		p.dirty = true
		p.settle = !p.fresh
		p.behind = true
	}
	return true
}

// Updates an external deformer's posed object-space bounds and marks the Pose_Slot dirty.
deformable_update :: proc(r: ^Renderer, handle: Pose_Handle, bounds_min, bounds_max: Vec3, reach: f32 = 0) -> bool {
	if r == nil {return false}
	s := &r.scene
	p := pose_get(s, handle)
	if p == nil || !p.has_external {return false}
	for a in 0 ..< 3 {
		if !(abs(bounds_min[a]) <= max(f32)) || !(abs(bounds_max[a]) <= max(f32)) || bounds_min[a] > bounds_max[a] {return false}
	}
	if !(reach >= 0 && reach <= max(f32)) {return false}
	// With what its skin last gave alone: bounds that took their own union in would grow every frame.
	low, high := bounds_min, bounds_max
	if p.has_skin && p.has_skin_bounds {
		low = linalg.min(low, p.skin_bounds_min - reach)
		high = linalg.max(high, p.skin_bounds_max + reach)
	}
	if low != p.bounds_min || high != p.bounds_max || !p.has_bounds {
		p.bounds_min, p.bounds_max, p.has_bounds = low, high, true
		p.bounds_dirty = true
		orig := s.meshes[p.source]
		drift := linalg.length(linalg.max(linalg.max(orig.bounds_min - low, high - orig.bounds_max), 0))
		lod_r := orig.lod_reach + drift
		if lod_r != p.lod_reach {
			p.lod_reach = lod_r
			pose_header_write(s, p)
		}
	}
	p.dirty = true
	p.settle = !p.fresh
	p.retrace = true
	return true
}

// Vertex-pool words for an external GPU deformer writing a Pose_Slot:
// written = posed_word; input = posed_word when skinning or an earlier deformer
// already wrote this pose, else rest_word; count = vertices_posed; source = source mesh.
deformable_vertices :: proc(r: ^Renderer, handle: Pose_Handle) -> (written, input, count, source_mesh: u32, ok: bool) {
	if r == nil {return 0, 0, 0, 0, false}
	s := &r.scene
	p := pose_get(s, handle)
	if p == nil || !p.has_external || mesh_pending(s, u32(p.source)) {return 0, 0, 0, 0, false}
	src := p.posed_word if (p.has_skin || p.external_written) else p.rest_word
	if src == GPU_NONE {return 0, 0, 0, 0, false}
	return p.posed_word, src, p.vertices_posed, u32(p.source), true
}

// Updates world-space AABBs of instances whose poses changed bounds.
@(private)
skins_bounds :: proc(r: ^Renderer) {
	s := &r.scene
	changed := false
	for handle in s.pose_active {
		p := pose_get(s, handle)
		if p == nil || !p.bounds_dirty {continue}
		p.bounds_dirty = false
		for index := p.first_instance; index >= 0; index = s.instance_pose_next[index] {
			if pose_instance_box(s, u32(index)) {changed = true}
		}
	}
	if changed {
		s.tlas_moved = true
		s.bounds_stale = true
	}
}

@(private)
pose_instance_box :: proc(s: ^Scene_State, index: u32) -> bool {
	inst := &s.instances[index]
	mesh := s.meshes[inst.meta.x & INSTANCE_MESH_MASK]
	handle := s.instance_pose[index] if int(index) < len(s.instance_pose) else 0
	low, high := pose_bounds_of(s, mesh, handle)
	world := Mat4(1)
	for row in 0 ..< 3 {for col in 0 ..< 4 {world[row, col] = inst.world[row][col]}}
	bmin, bmax := transform_bounds(world, low, high)
	if bmin == inst.bounds_min && bmax == inst.bounds_max.xyz {return false}
	before := inst^
	inst.bounds_min = bmin
	inst.bounds_max.xyz = bmax
	s.tlas_items[index] = {bmin, bmax}
	instance_changed_near(s, inst)
	occluder_moved(s, index, before, inst^)
	instance_touch(s, index)
	return true
}

// Pad the sides by one pixel for jitter. Keep the view depth for the sun
// extrusion, except the placeholder far plane of an unbounded orthographic view.
@(private)
pose_frustum :: proc(cam: Camera, t: ^Targets) -> mm.Frustum {
	if cam.projection == .Custom || t == nil || t.full_width == 0 || t.full_height == 0 {return {}}
	view, proj, _ := camera_matrices(cam, f32(t.full_width) / f32(t.full_height))
	for axis, i in ([2]u32{t.width, t.height}) {
		proj[i, i] *= f32(axis) / (f32(axis) + 2)
	}
	f := transmute(mm.Frustum)frustum_from_eye(proj * matrix_from_eye(view), cam.position)
	if cam.far <= 0 {f.planes[.Far] = {}}
	return f
}

// A Mask node can add eyes anywhere after the poses are drawn. An empty
// list keeps every visible pose in range until those eyes are known.
@(private)
frame_cameras :: proc(r: ^Renderer, frame: Frame_Desc, cams: ^[VIEW_CAPACITY + TEXTURE_VIEW_CAPACITY + 2]Camera, sides: []mm.Frustum) -> []Camera {
	if nested_requested(r) {return nil}
	count, slot := 0, 0
	window := false
	for view in frame.views {
		if view.texture == 0 {slot += 1}
		if view.disabled || count >= len(cams) - 2 {continue}
		if len(sides) > 0 {
			if view.texture == 0 {
				target := &r.main.targets if r.view_count == 0 else &r.views[slot-1].targets
				sides[count] = pose_frustum(view.camera, target)
			} else if state := texture_view_find(r, view.texture); state != nil {
				sides[count] = pose_frustum(view.camera, &state.targets)
			}
		}
		cams[count] = view.camera; count += 1
		window ||= view.texture == 0
	}
	if !window && !frame_views_only(frame) {
		if len(sides) > 0 {sides[count] = pose_frustum(frame.camera, &r.main.targets)}
		cams[count] = frame.camera; count += 1
	}
	if frame.detail.on {cams[count] = frame.detail.camera; count += 1}
	return cams[:count]
}

// Whether a Pose_Slot is needed by any visible instance within conservative
// camera screen-size, shadow, or GI probe-volume reach for the current frame.
// A skin outside the views and the reach of their shadows holds its last pose
// for indirect rays. Its CPU joint bounds still follow the latest palette.
@(private)
pose_active_in_frame :: proc(r: ^Renderer, p: ^Pose_Slot, frame: Frame_Desc, cams: []Camera, sides: []mm.Frustum, casters: [][2]mm.Frustum = nil, local_shadows := false) -> bool {
	if frame.ui_only {return false}
	if p.external_read {return true}
	if p.first_instance < 0 {return false}
	s := &r.scene
	foci: u32
	ddgi_min, ddgi_max: [2]Vec3
	if !p.has_skin && r.settings.gi_enabled && r.ddgi.valid {
		foci = r.ddgi.cascades / r.ddgi.levels
		for i in 0 ..< foci {ddgi_min[i], ddgi_max[i] = ddgi_bounds(&r.ddgi, i)}
	}
	sun_reach := r.settings.sun_distance if sun_maps_needed(r) else f32(0)

	for index := p.first_instance; index >= 0; index = s.instance_pose_next[index] {
		inst := s.instances[index]
		if inst.meta.w & INSTANCE_FLAG_COLLAPSED != 0 {continue}
		if inst.meta.w & INSTANCE_FLAG_HIDDEN != 0 && inst.meta.w & INSTANCE_FLAG_OUTLINE_ONLY == 0 {continue}
		if len(cams) == 0 || inst.meta.x & INSTANCE_VIEWMODEL != 0 {return true}
		low, high := inst.bounds_min.xyz, inst.bounds_max.xyz
		for i in 0 ..< foci {
			a, b := ddgi_min[i], ddgi_max[i]
			if low.x <= b.x && high.x >= a.x && low.y <= b.y && high.y >= a.y &&
			   low.z <= b.z && high.z >= a.z {return true}
		}
		radius := 0.5 * linalg.length(high - low)
		casts := instance_casts(inst)
		in_reach := false
		for cam, k in cams {
			dist := linalg.length(cam.position - linalg.clamp(cam.position, low, high))
			if p.has_skin && r.settings.deformation_distance > 0 && dist > r.settings.deformation_distance {continue}
			in_reach = true
			if k < len(casters) && casts &&
			   mm.frustum_overlaps_aabb(casters[k][0], {low, high}) &&
			   mm.frustum_overlaps_aabb(casters[k][1], {low, high}) {return true}
			if k < len(sides) && !mm.frustum_overlaps_aabb(sides[k], {low, high}) {continue}
			if !p.has_skin && casts && sun_reach > 0 && dist <= sun_reach {return true}
			if p.has_skin && cam.layers & LAYERS_ALL != 0 && cam.layers & (inst.meta.w >> INSTANCE_LAYERS_SHIFT) == 0 {continue}
			far_limit := cam.far if cam.far > 0 else max(f32)
			switch cam.projection {
			case .Custom:
				if dist <= far_limit {return true}
			case .Orthographic:
				if (2.0 * radius) / max(cam.height, 1e-4) >= SKIN_MIN_SCREEN_SIZE {return true}
			case .Perspective:
				if dist <= far_limit {
					fov := clamp(cam.fov_y if cam.fov_y > 0 else f32(60), f32(1), f32(175)) * mm.RAD_PER_DEG
					proj_scale := 1.0 / math.tan(fov * 0.5)
					if radius * proj_scale >= SKIN_MIN_SCREEN_SIZE * max(dist, cam.near, 1e-3) {return true}
				}
			}
		}
		// Local rays can cross a caster behind the eye or outside its drawing layers.
		if local_shadows && casts && in_reach &&
		   (r.frame_layout.light_hooks || shadowed_lights_reach(s.light_tree[:], mm.Aabb{low, high})) {
			return true
		}
	}
	return false
}

// A timed hook can combine wind and other motion. Turning wind off reevaluates
// even a distant frozen pose once. Other motion keeps its own detail radius.
@(private)
pose_sway :: proc(r: ^Renderer, p: ^Pose_Slot, cams: []Camera) {
	if !p.sways {return}
	wind := wind_distance(&r.settings) > 0
	if p.wind_on == wind && p.swayed == r.time {return}
	if !p.dirty && !(p.wind_on && !wind) && !pose_in_reach(r, p, cams) {return}
	p.wind_on = wind
	p.swayed = r.time
	p.dirty = true
	p.settle = !p.fresh
}

// Whether an instance of a pose is within the deformation radius of an eye.
@(private)
pose_in_reach :: proc(r: ^Renderer, p: ^Pose_Slot, cams: []Camera) -> bool {
	reach := r.settings.deformation_distance
	if !(reach > 0) {return false}
	if len(cams) == 0 {return true}
	s := &r.scene
	for index := p.first_instance; index >= 0; index = s.instance_pose_next[index] {
		low, high := s.instances[index].bounds_min.xyz, s.instances[index].bounds_max.xyz
		for cam in cams {
			if linalg.length(cam.position - linalg.clamp(cam.position, low, high)) <= reach {return true}
		}
	}
	return false
}

// Select before uploading joints. A potential sun caster can be outside
// the view, but must lie in its extrusion toward the sun.
@(private)
poses_prepare :: proc(r: ^Renderer, frame: Frame_Desc, trace: bool) -> (job_count: int) {
	s := &r.scene
	if len(s.pose_active) == 0 {return}
	cams_buf: [VIEW_CAPACITY + TEXTURE_VIEW_CAPACITY + 2]Camera
	sides: [len(cams_buf)]mm.Frustum
	shadows: [len(cams_buf)][2]mm.Frustum
	cams := frame_cameras(r, frame, &cams_buf, sides[:])
	views := cams
	if frame.detail.on && len(views) > 0 {views = views[:len(views)-1]}
	casters: [][2]mm.Frustum
	if sun_maps_needed(r) {
		casters = shadows[:len(views)]
		for &pair, i in casters {
			planes: [12]Vec4
			shadow_caster_planes(transmute([6]Vec4)sides[i], s.sun.direction, &planes)
			pair = transmute([2]mm.Frustum)planes
		}
	}
	// Gate visibility/distance per pose before uploading joint pools so newly
	// awakened poses snap previous = current to avoid stale motion vectors.
	for handle in s.pose_active {
		p := pose_get(s, handle)
		if p == nil {continue}
		p.trace, p.active_frame, p.external_written = false, false, false
		if mesh_pending(s, u32(p.source)) {continue}
		if p.has_skin {
			p.active_frame = pose_active_in_frame(r, p, frame, views, sides[:], casters, trace)
		} else {
			reject := p.sways && p.reach > 0 && !p.fresh && !p.dirty &&
			          !trace && !r.settings.gi_enabled && !r.settings.sun_shadows
			p.active_frame = pose_active_in_frame(r, p, frame, cams, sides[:] if reject else nil)
		}
		p.external_read = false
		if !p.active_frame {
			if p.dirty || p.settle || p.sways {
				p.gated = true
				if p.dirty {p.behind = true}
			}
			continue
		}
		if p.gated {
			p.gated = false
			p.fresh = true
			p.dirty ||= p.has_skin && p.settle
			p.settle = false
			if p.dirty || p.behind {p.retrace = true}
			if p.has_skin {skin_settle(s, p, true)}
		}
		pose_sway(r, p, cams)
		if p.has_skin && p.binding != nil && (p.dirty || p.settle) {
			job_count += int(p.dirty || !pose_preserve_previous(p)) + int(p.has_part)
		}
	}
	return
}

@(private)
pose_preserve_previous :: proc "contextless" (p: ^Pose_Slot) -> bool {
	return (p.has_external || p.displaced_owned || p.moves) && !p.fresh
}

// While asleep only the CPU palette advances. Upload even equal rows on wake.
@(private)
skin_settle :: proc(s: ^Scene_State, p: ^Pose_Slot, wake: bool) {
	for first in ([2]u32{p.joint_first, p.part_joint_first}) {
		if first == GPU_NONE {continue}
		changed := wake
		for &j in s.skin_joints.data[first:][:p.joint_count] {
			if j.previous != j.current {j.previous = j.current; changed = true}
		}
		if changed {skin_pool_mark(&s.skin_joints, first, p.joint_count)}
	}
	if p.morph_weight_count == 0 {return}
	changed := wake
	for &w in s.morph_weights.data[p.morph_weight_first:][:p.morph_weight_count] {
		if w.y != w.x {w.y = w.x; changed = true}
	}
	if changed {skin_pool_mark(&s.morph_weights, p.morph_weight_first, p.morph_weight_count)}
}

@(private)
skin_dispatch_job :: proc(p: ^Pose_Slot, start: u32, part: bool) -> Skin_Dispatch_Job {
	b := p.binding
	previous := GPU_NONE if pose_preserve_previous(p) else p.previous_word
	if part {previous = p.part_word + p.vertices_posed * POSED_WORDS}
	return {
		start_group = start, cluster_first = p.first_cluster, cluster_count = p.cluster_count,
		mesh = u32(p.source), first_vertex = p.first_vertex,
		output = p.part_word if part else p.posed_word, previous = previous,
		joint_base = p.part_joint_first if part else p.joint_first,
		influence_base = b.influence_first, morph_range_base = b.morph_range_first,
		morph_delta_base = b.morph_delta_first, morph_weight_base = p.morph_weight_first,
		morph_count = b.morph_count, morph_step = b.morph_step,
	}
}

// Single batched compute dispatch across all dirty/settling active poses.
@(private)
poses_record :: proc(r: ^Renderer, cmd: ^rhi.Command_List, frame: Frame_Desc, trace: bool) -> bool {
	s := &r.scene
	job_count := poses_prepare(r, frame, trace)
	// Always sync persistent bone/morph buffers (only dirty ranges upload!).
	if !skin_pool_upload(r, cmd, &s.skin_joints, "skin joints") {return false}
	if !skin_pool_upload(r, cmd, &s.morph_weights, "morph weights") {return false}
	if !skin_pool_ensure(r, &s.skin_influences, "skin influences") {return false}
	if !skin_pool_ensure(r, &s.morph_ranges, "morph ranges") {return false}
	if !skin_pool_ensure(r, &s.morph_deltas, "morph deltas") {return false}

	jobs: []Skin_Dispatch_Job
	job_mem: rhi.Transient
	if job_count > 0 {
		jobs, job_mem = rhi.frame_alloc_typed(r.device, Skin_Dispatch_Job, job_count)
		if jobs == nil {return false}
	}
	written := 0
	total_groups: u32
	copied_prev := false

	for handle in s.pose_active {
		p := pose_get(s, handle)
		if p == nil || !p.active_frame || mesh_pending(s, u32(p.source)) {continue}
		if !(p.dirty || p.settle) {continue}
		// Poses with external deformers or //! vertex hooks preserve last frame's
		// final posed vertices into previous_word before this frame overwrites posed_word.
		preserve_prev := pose_preserve_previous(p)
		if preserve_prev {
			bytes := u64(p.vertices_posed) * POSED_WORDS * 4
			rhi.cmd_copy_buffer(cmd, s.vertex_buffer, u64(p.posed_word) * 4, s.vertex_buffer, u64(p.previous_word) * 4, bytes)
			copied_prev = true
		}
		if !p.has_skin || p.binding == nil {continue}
		for part in 0 ..= int(p.has_part) {
			if part == 0 && !p.dirty && preserve_prev {continue}
			jobs[written] = skin_dispatch_job(p, total_groups, part != 0)
			written += 1
			total_groups += p.cluster_count
		}
	}

	if copied_prev {
		rhi.cmd_barrier_buffer(cmd, s.vertex_buffer, .Transfer_Write)
	}
	if written == 0 {return true}

	rhi.cmd_timestamp(cmd, "skin")
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Skin])
	rhi.cmd_bind_transient(cmd, SLOT_PASS0, job_mem)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS1, s.skin_joints.buffer)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS2, s.skin_influences.buffer)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS3, s.morph_ranges.buffer)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS4, s.morph_deltas.buffer)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS5, s.morph_weights.buffer)
	rhi.cmd_bind_buffer(cmd, SLOT_MESHES, s.mesh_buffer)
	rhi.cmd_bind_buffer(cmd, SLOT_VERTICES, s.vertex_buffer)
	rhi.cmd_bind_buffer(cmd, SLOT_INDICES, s.index_buffer)
	params := Skin_Dispatch_Params{count = u32(written), total_groups = total_groups}
	set_params(cmd, &params)
	dx := min(total_groups, SKIN_DISPATCH_X)
	dy := (total_groups + SKIN_DISPATCH_X - 1) / SKIN_DISPATCH_X
	rhi.cmd_dispatch(cmd, dx, dy)
	rhi.cmd_barrier_buffer(cmd, s.vertex_buffer, .Shader_Write)
	return true
}

// Whether a pose's ray structure needs refitting for the current camera positions
// (preserving error-based refit skipping when joint displacement is below the
// ray error threshold at the camera distance).
@(private)
pose_traced :: proc(r: ^Renderer, p: ^Pose_Slot, eyes: []Vec3, trace := true) -> bool {
	// A forced refit also refreshes raster bounds and tangents. Hold only
	// the refit across frames without rays, including a sway at rest.
	if !trace {
		p.deferred_retrace ||= p.retrace
		p.retrace = false
		return false
	}
	if p.deferred_retrace {p.retrace, p.deferred_retrace = true, false}
	s := &r.scene
	if !(p.dirty || p.behind || p.retrace) || mesh_pending(s, u32(p.source)) {return false}
	distance, scale := max(f32), f32(0)
	met, solid := false, false
	for index := p.first_instance; index >= 0; index = s.instance_pose_next[index] {
		inst := s.instances[index]
		// Rays meet no hidden instance.
		if inst.meta.w & (INSTANCE_FLAG_HIDDEN | INSTANCE_FLAG_COLLAPSED) != 0 {continue}
		met = true
		solid ||= inst.meta.w & INSTANCE_FLAG_BLENDED == 0
		low, high := inst.bounds_min.xyz, inst.bounds_max.xyz
		for eye in eyes {distance = min(distance, linalg.length(eye - linalg.clamp(eye, low, high)))}
		for k in 0 ..< 3 {scale = max(scale, linalg.length(Vec3{inst.world[0][k], inst.world[1][k], inst.world[2][k]}))}
	}
	if !met {return false}
	// Rays meet a sway as it was when what else it reads last changed.
	if p.sways {return p.retrace}
	// Fully blended surfaces need fresh raster bounds but no ray geometry. A batch
	// can share the vertices without appearing in the list of individual users.
	if !solid && !p.has_skin {
		for &row in s.batch.rows {
			if row.pose_slot == p.header_word {return true}
		}
		p.behind, p.retrace = true, false
		return false
	}
	if p.retrace || p.has_external || p.displaced_owned || p.moves || !p.has_skin || p.binding == nil || len(p.traced) != int(p.joint_count) {return true}
	if len(eyes) == 0 {return true}
	moved: f32
	morph_pad: f32
	if p.morph_weight_count > 0 && len(p.traced_morph) == int(p.morph_weight_count) {
		mw := s.morph_weights.data[p.morph_weight_first:][:p.morph_weight_count]
		for reach, i in p.binding.morph_reach {
			morph_pad += abs(mw[i].x - p.traced_morph[i]) * reach
		}
	}
	joints := s.skin_joints.data[p.joint_first:][:p.joint_count]
	for joint, i in joints {
		box := p.binding.bounds[i]
		if !box.valid {continue}
		d := [3]Vec4{joint.current[0] - p.traced[i][0], joint.current[1] - p.traced[i][1], joint.current[2] - p.traced[i][2]}
		center, half := (box.min + box.max) * 0.5, (box.max - box.min) * 0.5
		at := Vec3{linalg.dot(d[0].xyz, center) + d[0].w, linalg.dot(d[1].xyz, center) + d[1].w, linalg.dot(d[2].xyz, center) + d[2].w}
		reach := linalg.length(at)
		for k in 0 ..< 3 {reach += linalg.length(Vec3{d[0][k], d[1][k], d[2][k]}) * half[k]}
		moved = max(moved, reach)
	}
	moved += morph_pad
	return ray_cut_distance(r.settings, moved * scale) > distance
}

// Batched GPU normal & UV-derived tangent recomputation for poses that opted in
// via pose_recompute_tangents_set. Runs after skinning, external Deform_Stack
// passes, and //! vertex hooks, and before pose_bounds.comp & ray refit.
@(private)
poses_recompute_tangents :: proc(r: ^Renderer, cmd: ^rhi.Command_List) -> bool {
	s := &r.scene
	jobs := make([dynamic]Pose_Tangent_Job, context.temp_allocator)
	resolve_jobs := make([dynamic]Pose_Tangent_Job, context.temp_allocator)
	total_groups: u32
	resolve_groups: u32
	total_accum_words: u32
	for handle in s.pose_active {
		p := pose_get(s, handle)
		if p == nil || !p.active_frame || !p.recompute_tangents || mesh_pending(s, u32(p.source)) {continue}
		if !(p.dirty || p.retrace || p.external_written || p.tangents_pending) || p.cluster_count == 0 {continue}
		if !mesh_tangent_welds_ensure(r, p.source) {
			p.tangents_pending = true
			continue
		}
		p.tangents_pending = false
		m := s.meshes[p.source]
		// The collapsed part is a stream of its own: the views that draw it shade the same normals.
		streams := [2]u32{p.posed_word, p.part_word if p.has_part else GPU_NONE}
		for posed_word in streams {
			if posed_word == GPU_NONE {continue}
			n_base := total_accum_words
			t_base := n_base + m.tangent_normal_count * 6
			total_accum_words = t_base + m.tangent_tangent_count * 4
			job := Pose_Tangent_Job{
				start_group = total_groups,
				cluster_first = p.first_cluster,
				mesh = u32(p.source),
				posed_word = posed_word,
				first_vertex = p.first_vertex,
				weld_base = m.tangent_weld_first,
				normal_accum_base = n_base,
				tangent_accum_base = t_base,
			}
			append(&jobs, job)
			total_groups += p.cluster_count
			if m.tangent_normal_count > 0 {
				rjob := job
				rjob.start_group = resolve_groups
				append(&resolve_jobs, rjob)
				resolve_groups += p.cluster_count
			}
		}
	}
	if len(jobs) == 0 {return true}
	if !skin_pool_upload(r, cmd, &s.tangent_welds, "tangent welds") {return false}
	accum_bytes := u64(max(total_accum_words, 1)) * 4
	ok, _ := ensure_buffer(r, &s.tangent_accum, accum_bytes, {.Storage}, "pose tangent accum")
	if !ok {
		set_error(r, "pose tangent accum: %s", rhi.device_error(r.device))
		return false
	}
	job_mem := rhi.frame_alloc(r.device, u64(len(jobs)) * size_of(Pose_Tangent_Job), 16)
	if job_mem.ptr == nil {return false}
	mem.copy(job_mem.ptr, raw_data(jobs), len(jobs) * size_of(Pose_Tangent_Job))

	rhi.cmd_timestamp(cmd, "pose tangents")
	if total_accum_words > 0 {
		rhi.cmd_fill_buffer(cmd, s.tangent_accum, 0, u64(total_accum_words) * 4, 0)
		rhi.cmd_barrier_buffer(cmd, s.tangent_accum, .Transfer_Write)
	}

	params := Pose_Tangent_Params{count = u32(len(jobs)), total_groups = total_groups}
	dx := min(total_groups, SKIN_DISPATCH_X)
	dy := (total_groups + SKIN_DISPATCH_X - 1) / SKIN_DISPATCH_X

	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Pose_Tangents_Accum])
	rhi.cmd_bind_transient(cmd, SLOT_PASS0, job_mem)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS1, s.tangent_welds.buffer)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS2, s.tangent_accum)
	rhi.cmd_bind_buffer(cmd, SLOT_MESHES, s.mesh_buffer)
	rhi.cmd_bind_buffer(cmd, SLOT_VERTICES, s.vertex_buffer)
	rhi.cmd_bind_buffer(cmd, SLOT_INDICES, s.index_buffer)
	set_params(cmd, &params)
	rhi.cmd_dispatch(cmd, dx, dy)
	rhi.cmd_barrier_buffer(cmd, s.vertex_buffer, .Shader_Write)

	if len(resolve_jobs) > 0 {
		rhi.cmd_barrier_buffer(cmd, s.tangent_accum, .Shader_Write)
		rmem := job_mem
		rparams := params
		rdx, rdy := dx, dy
		if len(resolve_jobs) != len(jobs) {
			rmem = rhi.frame_alloc(r.device, u64(len(resolve_jobs)) * size_of(Pose_Tangent_Job), 16)
			if rmem.ptr == nil {return false}
			mem.copy(rmem.ptr, raw_data(resolve_jobs), len(resolve_jobs) * size_of(Pose_Tangent_Job))
			rparams = Pose_Tangent_Params{count = u32(len(resolve_jobs)), total_groups = resolve_groups}
			rdx = min(resolve_groups, SKIN_DISPATCH_X)
			rdy = (resolve_groups + SKIN_DISPATCH_X - 1) / SKIN_DISPATCH_X
		}
		rhi.cmd_bind_pipeline(cmd, r.pipelines[.Pose_Tangents_Resolve])
		rhi.cmd_bind_transient(cmd, SLOT_PASS0, rmem)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS1, s.tangent_welds.buffer)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS2, s.tangent_accum)
		rhi.cmd_bind_buffer(cmd, SLOT_MESHES, s.mesh_buffer)
		rhi.cmd_bind_buffer(cmd, SLOT_VERTICES, s.vertex_buffer)
		rhi.cmd_bind_buffer(cmd, SLOT_INDICES, s.index_buffer)
		set_params(cmd, &rparams)
		rhi.cmd_dispatch(cmd, rdx, rdy)
		rhi.cmd_barrier_buffer(cmd, s.vertex_buffer, .Shader_Write)
	}
	return true
}

// Growth copies the old pool at identical offsets. A built BLAS is still
// traceable, but its next refit must use the current buffer handles.
@(private)
pose_blas_needs_create :: proc(s: ^Scene_State, p: ^Pose_Slot) -> bool {
	return p.blas == 0 || p.blas_buffers != [2]rhi.Buffer{s.vertex_buffer, s.index_buffer}
}

// What a pose traced by hardware asks of its BLAS: its first build, a build
// again after SKIN_REBUILD_INTERVAL refits while the frame has rebuilds left,
// else a refit.
@(private)
pose_blas_select :: proc(p: ^Pose_Slot, fresh, rebuilds_left: bool) -> Pose_Blas {
	periodic := !fresh && p.refits >= SKIN_REBUILD_INTERVAL && rebuilds_left
	p.refits = 0 if periodic else p.refits + 1
	return Pose_Blas.New if fresh else Pose_Blas.Rebuilt if periodic else Pose_Blas.Refit
}

// The boxes pose_bounds.comp measures for a pose this frame, if any: where its
// vertices are, each time they move. A sway of a declared reach keeps the boxes
// of where they rest grown by it, measured again only with its rays
// (pose_traced), never for the time alone.
@(private)
pose_bounds_job :: proc(p: ^Pose_Slot, start_group: u32) -> (job: Pose_Bounds_Job, queued: bool) {
	rests := p.sways && p.reach > 0
	if !(p.retrace || p.dirty && !rests) || p.bounds_word == GPU_NONE || p.cluster_count == 0 {return}
	return {
		start_group = start_group,
		cluster_first = p.first_cluster,
		mesh = u32(p.source),
		posed_word = p.posed_word,
		first_vertex = p.first_vertex,
		bounds_word = p.bounds_word,
		reach = p.reach if rests || p.displaced_pending else 0,
		rest = u32(rests),
	}, true
}

// After skinning, external GPU deformers, and //! vertex surface hooks have all
// written final posed vertices: recomputes normals & tangents where requested,
// computes exact per-cluster bounds/cones in one batched dispatch, refits SW
// BVH or HW BLAS on each pose's coarse ray cut, and settles pose motion state.
@(private)
poses_refit :: proc(r: ^Renderer, cmd: ^rhi.Command_List, eyes: []Vec3, trace: bool) -> bool {
	if !poses_recompute_tangents(r, cmd) {return false}
	s := &r.scene
	fresh_copied := false
	bounds_jobs := make([dynamic]Pose_Bounds_Job, context.temp_allocator)
	bounds_groups: u32

	for handle in s.pose_active {
		p := pose_get(s, handle)
		if p == nil || !p.active_frame || mesh_pending(s, u32(p.source)) {continue}
		if !(p.dirty || p.settle || p.retrace) {continue}
		if p.fresh && (p.has_external || p.displaced_owned || p.moves) && p.dirty {
			bytes := u64(p.vertices_posed) * POSED_WORDS * 4
			rhi.cmd_copy_buffer(cmd, s.vertex_buffer, u64(p.posed_word) * 4, s.vertex_buffer, u64(p.previous_word) * 4, bytes)
			fresh_copied = true
		}
		if job, queued := pose_bounds_job(p, bounds_groups); queued {
			append(&bounds_jobs, job)
			bounds_groups += p.cluster_count
		}
	}
	if fresh_copied {
		rhi.cmd_barrier_buffer(cmd, s.vertex_buffer, .Transfer_Write)
	}
	if len(bounds_jobs) > 0 {
		job_mem := rhi.frame_alloc(r.device, u64(len(bounds_jobs)) * size_of(Pose_Bounds_Job), 16)
		if job_mem.ptr == nil {return false}
		mem.copy(job_mem.ptr, raw_data(bounds_jobs), len(bounds_jobs) * size_of(Pose_Bounds_Job))
		rhi.cmd_timestamp(cmd, "pose bounds")
		rhi.cmd_bind_pipeline(cmd, r.pipelines[.Pose_Bounds])
		rhi.cmd_bind_transient(cmd, SLOT_PASS0, job_mem)
		rhi.cmd_bind_buffer(cmd, SLOT_MESHES, s.mesh_buffer)
		rhi.cmd_bind_buffer(cmd, SLOT_VERTICES, s.vertex_buffer)
		rhi.cmd_bind_buffer(cmd, SLOT_INDICES, s.index_buffer)
		params := Pose_Bounds_Params{count = u32(len(bounds_jobs)), total_groups = bounds_groups}
		set_params(cmd, &params)
		dx := min(bounds_groups, SKIN_DISPATCH_X)
		dy := (bounds_groups + SKIN_DISPATCH_X - 1) / SKIN_DISPATCH_X
		rhi.cmd_dispatch(cmd, dx, dy)
		rhi.cmd_barrier_buffer(cmd, s.vertex_buffer, .Shader_Write)
	}

	// Determine which poses need ray-structure updates.
	sw_jobs := make([dynamic]Skin_Job, context.temp_allocator)
	sw_total: u32
	hw_builds := make([dynamic]rhi.Blas_Build, context.temp_allocator)
	selected: [Pose_Blas]u32
	for handle in s.pose_active {
		p := pose_get(s, handle)
		if p == nil || !p.active_frame || mesh_pending(s, u32(p.source)) {continue}
		if !pose_traced(r, p, eyes, trace) {
			if p.dirty && !p.sways {p.behind = true}
			continue
		}
		p.trace = true
		if r.hardware_rt {
			fresh_blas := pose_blas_needs_create(s, p)
			if fresh_blas {
				if p.blas != 0 {
					rhi.accel_destroy(r.device, p.blas)
					p.blas, s.tlas_dirty = 0, true
				}
				if desc, ok := pose_blas_desc(r, p); ok {
					p.blas = rhi.blas_create(r.device, desc)
					p.blas_buffers = {desc.vertex_buffer, desc.index_buffer}
				}
			}
			if p.blas != 0 {
				op := pose_blas_select(p, fresh_blas, selected[.Rebuilt] < SKIN_REBUILDS_PER_FRAME)
				selected[op] += 1
				append(&hw_builds, rhi.Blas_Build{accel = p.blas, rebuild = op != .Refit})
				s.tlas_dirty = true
			}
		} else if p.bvh_node_count > 0 && p.triangle_count > 0 {
			append(&sw_jobs, Skin_Job{start = sw_total, x = u32(p.source), y = p.header_word, z = p.triangle_offset})
			sw_total += p.triangle_count
		}
	}
	if len(hw_builds) > 0 {
		rhi.cmd_timestamp(cmd, "pose blas")
		rhi.cmd_build_blases(cmd, hw_builds[:])
		s.ray_builds.pose_blas += selected
	}

	// Software RT: batched triangle update + bottom-up breadth-first BVH refit.
	if len(sw_jobs) > 0 {
		tri_mem := rhi.frame_alloc(r.device, u64(len(sw_jobs)) * size_of(Skin_Job), 16)
		if tri_mem.ptr == nil {return false}
		mem.copy(tri_mem.ptr, raw_data(sw_jobs), len(sw_jobs) * size_of(Skin_Job))
		rhi.cmd_timestamp(cmd, "skin triangles")
		rhi.cmd_bind_pipeline(cmd, r.pipelines[.Skin_Triangles])
		rhi.cmd_bind_transient(cmd, SLOT_PASS0, tri_mem)
		rhi.cmd_bind_buffer(cmd, SLOT_MESHES, s.mesh_buffer)
		rhi.cmd_bind_buffer(cmd, SLOT_VERTICES, s.vertex_buffer)
		rhi.cmd_bind_buffer(cmd, SLOT_INDICES, s.index_buffer)
		rhi.cmd_bind_buffer(cmd, SLOT_BLAS_TRIANGLES, s.blas_triangle_buffer)
		tparams := Skin_Job_Params{count = u32(len(sw_jobs)), total = sw_total}
		set_params(cmd, &tparams)
		rhi.cmd_dispatch(cmd, groups(sw_total, 64), 1)
		rhi.cmd_barrier_buffer(cmd, s.blas_triangle_buffer, .Shader_Write)

		max_depth := 0
		for handle in s.pose_active {
			p := pose_get(s, handle)
			if p == nil || !p.trace || p.bvh_node_count == 0 {continue}
			for level, d in p.levels {if level.count > 0 && d > max_depth {max_depth = d}}
		}
		refit_jobs := make([dynamic]Skin_Job, context.temp_allocator)
		rhi.cmd_timestamp(cmd, "skin refit")
		for depth := max_depth; depth >= 0; depth -= 1 {
			clear(&refit_jobs)
			total: u32
			for handle in s.pose_active {
				p := pose_get(s, handle)
				if p == nil || !p.trace || p.bvh_node_count == 0 {continue}
				level := p.levels[depth]
				if level.count == 0 {continue}
				append(&refit_jobs, Skin_Job{x = p.bvh_root, y = p.triangle_offset, z = level.first, start = total})
				total += level.count
			}
			if len(refit_jobs) == 0 {continue}
			rmem := rhi.frame_alloc(r.device, u64(len(refit_jobs)) * size_of(Skin_Job), 16)
			if rmem.ptr == nil {return false}
			mem.copy(rmem.ptr, raw_data(refit_jobs), len(refit_jobs) * size_of(Skin_Job))
			rhi.cmd_bind_pipeline(cmd, r.pipelines[.Skin_Refit])
			rhi.cmd_bind_transient(cmd, SLOT_PASS0, rmem)
			rhi.cmd_bind_buffer(cmd, SLOT_BLAS_NODES, s.blas_node_buffer)
			rhi.cmd_bind_buffer(cmd, SLOT_BLAS_TRIANGLES, s.blas_triangle_buffer)
			rparams := Skin_Job_Params{count = u32(len(refit_jobs)), total = total}
			set_params(cmd, &rparams)
			rhi.cmd_dispatch(cmd, groups(total, 64), 1)
			rhi.cmd_barrier_buffer(cmd, s.blas_node_buffer, .Shader_Write)
		}
	}

	// Settle motion state and roll previous = current in persistent joint/morph pools.
	for handle in s.pose_active {
		p := pose_get(s, handle)
		if p == nil || !p.active_frame || mesh_pending(s, u32(p.source)) {continue}
		if !(p.dirty || p.settle || p.trace) {continue}
		if p.has_skin && (p.dirty || p.settle) {skin_settle(s, p, false)}
		if p.trace {
			p.retrace = false
			p.behind = false
			if p.has_skin && len(p.traced) == int(p.joint_count) {
				for j, i in s.skin_joints.data[p.joint_first:][:p.joint_count] {p.traced[i] = j.current}
			}
			if p.has_skin && p.morph_weight_count > 0 && len(p.traced_morph) == int(p.morph_weight_count) {
				for w, i in s.morph_weights.data[p.morph_weight_first:][:p.morph_weight_count] {p.traced_morph[i] = w.x}
			}
		}
		if !p.displaced_pending {p.fresh = false}
		p.settle = p.dirty && p.settle
		p.dirty = false
	}
	return true
}
