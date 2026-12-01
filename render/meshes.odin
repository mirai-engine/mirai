package mirai_render

import "core:mem"
import "core:slice"
import "mirai:asset"
import "mirai:render/abi"
import "mirai:rhi"
import "mirai:std/base"
import mm "mirai:std/math"

// The meshes of the scene. A mesh holds its geometry compressed (geometry.odin)
// and the rows of the GPU that name it; a pose is a mesh of its own that draws
// the chains of another with its vertices where it puts them (skin.odin,
// displace.odin). Geometry changes are load transactions: the GPU takes them
// with the next frame, and a mesh shows once its coarsest levels are there.

Mesh_Handle :: distinct u32

Mesh_Vertex :: struct {
	position: Vec3,
	normal:   Vec3,
	uv:       Vec2, // UV0, origin at the top left of the image, v downwards
	uv1:      Vec2, // UV1; importers copy UV0 when the second set is absent
	color:    Vec3, // multiplies the base color of the material; a program reads it instead (ctx.vertex_color)
	material: Material_Handle,
	slot: u32, // source slot 1..32; zero means no slot
	tangent:  Vec4, // MikkTSpace: xyz along u, w the sign of the bitangent sign * cross(normal, tangent)
}

// The draws of one slot of one chain of a mesh by one class of pipeline: one
// for each of its levels but the last, one after another.
@(private)
Mesh_Draws :: struct {
	chain, slot, draw_class: u32,
	first, count:            u32, // rows of the draws
}

@(private)
Mesh_Record :: struct {
	live:           bool,
	geometry:       asset.Mesh_Geometry, // kept in the allocator of the renderer; of a pose, of its source
	source:         Mesh_Handle,         // of a pose: the mesh whose chains it draws; GPU_NONE: not a pose
	chain_first, chain_count: u32, // rows of the chains
	level_first, level_count: u32, // rows of the levels, of all its chains
	slot_word, slot_count:    u32,
	word_count:     u32, // of the pool of words from slot_word: the word of each slot, then the runs of the slots in each level (mesh_run of scene.slang)
	posed:          Pool_Range, // of the words: where it is posed, then where it was; none: not posed
	part:           Pool_Range, // posed with its part collapsed, then where that was
	rest:           Pool_Range, // what an extension deforms from
	posed_turn:     bool,       // the second half of posed is where it is now
	posed_level:    u32,
	posed_morph:    f32,
	part_layers:    u32,
	flags:          asset.Mesh_Flags,
	bounds_min, bounds_max: Vec3,
	vertex_count:   u32, // of every level: the numbers
	number_count:   u32, // of its finest levels
	triangle_count: u32,
	first_instance: i32,
	skin:           ^Skin_State,
	skin_binding:   ^Skin_Binding,
	whole:          u64, // the frame + 1 an extension last drew all of its finest levels (frame_mesh_whole); 0: none
	draws:          [dynamic]Mesh_Draws,
}

@(private)
gpu_mesh :: proc(m: Mesh_Record) -> Gpu_Mesh {
	row := Gpu_Mesh{
		chain_first = m.chain_first, chain_count = m.chain_count, slot_word = m.slot_word, slot_count = m.slot_count,
		posed_word = GPU_NONE, previous_word = GPU_NONE, part_word = GPU_NONE, part_layers = m.part_layers,
		bounds_min = m.bounds_min, bounds_max = m.bounds_max, posed_level = m.posed_level, number_count = m.number_count,
	}
	if m.posed.count > 0 {
		half := m.posed.count / 2
		row.posed_word, row.previous_word = m.posed.first, m.posed.first + half
		if m.posed_turn {row.posed_word, row.previous_word = row.previous_word, row.posed_word}
	}
	if m.part.count > 0 {row.part_word = m.part.first}
	return row
}

// The row of a mesh of the table changed.
@(private)
mesh_touch :: proc(s: ^Scene_State, handle: u32) {
	s.mesh_rows.rows[handle] = gpu_mesh(s.meshes[handle])
	table_touch(&s.mesh_rows, handle, 1)
}

// Registers the geometry of a mesh of an asset (asset.Mesh_View.geometry) or
// asset.mesh_chains_make; it is copied. given_words is the material word of
// each slot (the row of the material table, and its source slot << 24); none is
// one slot of row 0. False for geometry that does not hold together, more than
// asset.MESH_MAX_SLOTS slots, or without memory.
mesh_add_geometry :: proc(r: ^Renderer, g: asset.Mesh_Geometry, given_words: []u32) -> (Mesh_Handle, bool) {
	s := &r.scene
	if len(given_words) > asset.MESH_MAX_SLOTS || !mesh_geometry_check(g, max(len(given_words), 1)) {return 0, false}
	default_word := [1]u32{0}
	slot_words := given_words if len(given_words) > 0 else default_word[:]
	for word in slot_words {
		if !materials_reach(r, word & 0xffffff) {return 0, false}
	}
	kept, kept_ok := geometry_keep(g, r.allocator)
	if !kept_ok {
		set_error(r, "a mesh of %d triangles: out of memory", g.triangle_count)
		return 0, false
	}
	record := Mesh_Record{
		live = true, geometry = kept, source = Mesh_Handle(GPU_NONE), slot_count = u32(len(slot_words)), flags = g.flags,
		bounds_min = g.bounds_min, bounds_max = g.bounds_max, vertex_count = g.vertex_count, triangle_count = g.triangle_count, first_instance = -1,
	}
	for c in g.chains {record.number_count += g.levels[c.first_level].vertex_count}
	handle, placed := mesh_place(s)
	if !placed {
		asset.mesh_geometry_delete(&kept, r.allocator)
		return 0, false
	}
	record.word_count = record.slot_count * (1 + 2 * u32(len(g.levels)))
	words, words_ok := table_take(&s.values, record.word_count)
	if !words_ok || !geometry_register(r, u32(handle), &record) {
		if words_ok {table_release(&s.values, words, record.word_count)}
		asset.mesh_geometry_delete(&kept, r.allocator)
		mesh_unplace(s, handle)
		return 0, false
	}
	record.slot_word = words
	copy(s.values.rows[words:], slot_words)
	runs := s.values.rows[words + record.slot_count:][:record.word_count - record.slot_count]
	slice.zero(runs)
	for l, k in g.levels {
		for run in g.runs[l.first_run:][:l.run_count] {
			at := (u32(k) * record.slot_count + run.slot) * 2
			runs[at], runs[at + 1] = run.first_index, run.index_count
		}
	}
	table_touch(&s.values, words, record.word_count)
	record.draws = make([dynamic]Mesh_Draws, r.allocator)
	s.meshes[handle] = record
	s.triangle_total += u64(record.triangle_count)
	mesh_touch(s, u32(handle))
	return handle, true
}

// A row for a mesh, with room for it among the free ones once it goes. False without memory.
@(private)
mesh_place :: proc(s: ^Scene_State) -> (Mesh_Handle, bool) {
	if len(s.free_meshes) > 0 {return Mesh_Handle(pop(&s.free_meshes)), true}
	if len(s.meshes) > int(INSTANCE_MESH_MASK) || reserve(&s.free_meshes, len(s.meshes) + 1) != nil || resize(&s.meshes, len(s.meshes) + 1) != nil {return 0, false}
	if _, ok := table_take(&s.mesh_rows, 1); !ok {
		pop(&s.meshes)
		return 0, false
	}
	s.meshes[len(s.meshes) - 1] = {first_instance = -1}
	return Mesh_Handle(len(s.meshes) - 1), true
}

@(private)
mesh_unplace :: proc(s: ^Scene_State, handle: Mesh_Handle) {
	s.meshes[handle] = {first_instance = -1}
	append(&s.free_meshes, u32(handle))
}

// Whether the geometry holds together for that many slots: what the shaders
// rely on, as asset.mesh_check asks of a file.
@(private)
mesh_geometry_check :: proc(g: asset.Mesh_Geometry, slots: int) -> bool {
	if len(g.chains) == 0 || g.triangle_count == 0 {return false}
	for c in g.chains {
		if c.level_count < 2 || c.level_count > asset.MESH_MAX_LEVELS || u64(c.first_level) + u64(c.level_count) > u64(len(g.levels)) {return false}
	}
	for l in g.levels {
		if u64(l.first_run) + u64(l.run_count) > u64(len(g.runs)) {return false}
		for run in g.runs[l.first_run:][:l.run_count] {
			if int(run.slot) >= slots || u64(run.first_index) + u64(run.index_count) > u64(l.index_count) {return false}
		}
		if u64(l.data_offset) + u64(l.data_bytes) > u64(len(g.level_data)) {return false}
	}
	return len(g.skin) == 0 || len(g.next) == len(g.skin) && len(g.skin) == int(g.vertex_count)
}

// Registers a mesh given as vertices and indices: the constructor of asset
// (asset.mesh_chains_make) encodes it, in its one level, and mesh_add_geometry
// takes it. The vertices that name the same material and source slot make a
// slot. Scratch from the temporary allocator.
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

// The vertices of a mesh, every triangle of the slot of its first vertex: the
// vertices that name the same row and source slot share a slot.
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
			position = v.position, normal = mm.normal_pack(v.normal), uv = v.uv, uv1 = v.uv1, material = u32(slot),
			color = mm.rgba8_pack({v.color.x, v.color.y, v.color.z, 1}), tangent = mm.tangent_pack(v.tangent.xyz, v.tangent.w),
		}
	}
	return true
}

// The first of the draws of a slot of a chain of a mesh by a class of
// pipelines, one for each of its levels, which are made when first asked for.
// GPU_NONE without memory.
@(private)
mesh_draws :: proc(r: ^Renderer, handle: u32, chain, slot, draw_class: u32) -> u32 {
	s := &r.scene
	owner := handle
	if source := s.meshes[handle].source; source != Mesh_Handle(GPU_NONE) {owner = u32(source)}
	m := &s.meshes[owner]
	for d in m.draws {if d.chain == chain && d.slot == slot && d.draw_class == draw_class {return d.first}}
	g := m.geometry
	c := g.chains[chain]
	count := c.level_count - 1
	first, ok := table_take(&s.draws, count)
	if !ok {return GPU_NONE}
	for k in 0 ..< count {
		row := Gpu_Cull_Draw{level = m.level_first + c.first_level + k, draw_class = draw_class}
		l := g.levels[c.first_level + k]
		for run in g.runs[l.first_run:][:l.run_count] {if run.slot == slot {row.first, row.index_count = run.first_index, run.index_count}}
		s.draws.rows[first + k] = row
	}
	table_touch(&s.draws, first, count)
	s.class_draws[draw_class] += count
	append(&m.draws, Mesh_Draws{chain, slot, draw_class, first, count})
	return first
}

// Whether the coarsest levels of a mesh are still on their way to the GPU:
// nothing of it shows yet.
mesh_uploading :: proc(r: ^Renderer, mesh: Mesh_Handle) -> bool {
	s := &r.scene
	if int(mesh) >= len(s.meshes) || !s.meshes[mesh].live {return false}
	m := &s.meshes[mesh]
	if m.source != Mesh_Handle(GPU_NONE) {m = &s.meshes[m.source]}
	return !mesh_resident(s, m)
}

mesh_count :: proc(r: ^Renderer) -> int {return len(r.scene.meshes) - len(r.scene.free_meshes)}

// Removes a mesh and hides the instances that named it.
mesh_remove :: proc(r: ^Renderer, handle: Mesh_Handle) -> bool {
	s := &r.scene
	if int(handle) >= len(s.meshes) || !s.meshes[handle].live {return false}
	mesh_ray_release(r, handle)
	removed := s.meshes[handle]
	// A pose of it that no instance shows goes with it; the others are hidden with their instances.
	skin_free(r, removed.skin)
	skin_binding_release(r, removed.skin_binding)
	if removed.skin != nil {for skin, index in s.skinned {if skin == handle {unordered_remove(&s.skinned, index); break}}}
	for _, pose in s.displaced {if pose != handle && mesh_displaced(s, u32(pose)) && s.meshes[pose].source == handle {s.meshes[pose].skin.source = Mesh_Handle(GPU_NONE)}}
	// Its instances leave its list: they are in none until written again.
	for index := removed.first_instance; index >= 0; {
		inst := &s.instances[index]
		next := s.instance_next[index]
		s.instance_next[index], s.instance_prev[index] = -1, -1
		if inst.meta.w & INSTANCE_FLAG_HIDDEN == 0 {inst.meta.w |= INSTANCE_FLAG_HIDDEN; s.hidden_count += 1}
		// Hidden for good: no move shows it with the mesh that takes the handle.
		inst.meta.w &~= INSTANCE_FLAG_COLLAPSED
		s.overlays[index] = {}
		instance_items_drop(s, u32(index))
		instance_touch(s, u32(index))
		index = next
	}
	s.entries_stale = true
	batches_mesh_removed(s, handle)
	s.triangle_total -= u64(removed.triangle_count)
	pool_release(&s.geometry.words, removed.posed)
	pool_release(&s.geometry.words, removed.part)
	pool_release(&s.geometry.words, removed.rest)
	table_release(&s.values, removed.slot_word, removed.word_count)
	if removed.source == Mesh_Handle(GPU_NONE) {
		for d in removed.draws {
			s.class_draws[d.draw_class] -= d.count
			table_release(&s.draws, d.first, d.count)
		}
		// A pose of it draws nothing from here on.
		for &m in s.meshes {if m.live && m.source == handle {m.chain_count = 0}}
		geometry_unregister(r, &removed)
		asset.mesh_geometry_delete(&removed.geometry, r.allocator)
	}
	delete(removed.draws)
	s.meshes[handle] = {first_instance = -1}
	append(&s.free_meshes, u32(handle))
	mesh_touch(s, u32(handle))
	return true
}

// Drops every mesh (scene reload). Instances referencing old handles must be
// replaced with scene_update before the next frame.
meshes_clear :: proc(r: ^Renderer) {
	s := &r.scene
	for &tree in r.ui_offscreen.trees {mesh_ray_tree_destroy(&tree)}
	for &m in s.meshes {
		skin_free(r, m.skin)
		skin_binding_release(r, m.skin_binding)
		pool_release(&s.geometry.words, m.posed)
		pool_release(&s.geometry.words, m.part)
		pool_release(&s.geometry.words, m.rest)
		if m.live && m.source == Mesh_Handle(GPU_NONE) {
			geometry_unregister(r, &m)
			asset.mesh_geometry_delete(&m.geometry, r.allocator)
		}
		delete(m.draws)
	}
	clear(&s.meshes)
	clear(&s.skinned)
	clear(&s.displaced)
	s.scatters_own = false
	clear(&s.free_meshes)
	clear(&s.colors)
	table_clear(&s.mesh_rows)
	table_clear(&s.draws)
	s.class_draws = {}
	scene_instances_clear(s)
	batches_clear(s)
	table_clear(&s.values)
	s.triangle_total = 0
	s.instances_dirty = true
}

// The triangles of the finest levels of a mesh and their vertices in its own
// space, decoded from its blocks, in allocator.
@(private)
mesh_decoded :: proc(s: ^Scene_State, m: ^Mesh_Record, allocator: mem.Allocator) -> (vertices: [dynamic]asset.Vertex, indices: [dynamic]u32, ok: bool) {
	vertices = make([dynamic]asset.Vertex, allocator)
	indices = make([dynamic]u32, allocator)
	if !asset.mesh_decode(m.geometry, &vertices, &indices) {return vertices, indices, false}
	return vertices, indices, true
}

// The rows the views read of the meshes, with the next frame.
@(private)
meshes_upload :: proc(r: ^Renderer, cmd: ^rhi.Command_List) -> bool {
	s := &r.scene
	return table_upload(r, cmd, &s.mesh_rows, "meshes") && table_upload(r, cmd, &s.draws, "draws") && table_upload(r, cmd, &s.values, "values")
}
