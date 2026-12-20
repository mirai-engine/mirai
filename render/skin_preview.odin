package mirai_render

import "core:mem"
import "mirai:asset"
import "mirai:rhi"

// The skinning of the scene (skin.comp) over pools of its own: a mesh row,
// the clusters of one mesh and room for its posed vertices, read back between
// frames. Editor sampling stays independent of scene geometry and motion history.
Skin_Preview_GPU :: struct {
	source, palette, jobs, morph_ranges, morph_deltas, morph_weights, meshes, vertices, indices, readback, params: rhi.Buffer,
	vertex_count, joint_count, clusters, posed_word:                                                              u32,
}

skin_preview_destroy :: proc(device: ^rhi.Device, state: ^Skin_Preview_GPU) {
	if device != nil {
		for buffer in ([11]rhi.Buffer{state.source, state.palette, state.jobs, state.morph_ranges, state.morph_deltas, state.morph_weights, state.meshes, state.vertices, state.indices, state.readback, state.params}) {
			if buffer != 0 {rhi.buffer_destroy(device, buffer)}
		}
	}
	state^ = {}
}

// The geometry of a mesh as asset.mesh_chains_make or its file gives it, with the influences of
// the vertices of its finest levels, which number first, or of every one of its vertices. The
// preview poses its finest levels.
skin_preview_init :: proc(r: ^Renderer, state: ^Skin_Preview_GPU, g: asset.Mesh_Geometry, influences: []Skin_Influence, joint_count: u32) -> bool {
	if r == nil || r.device == nil || len(g.chains) == 0 || !skin_influences_valid(influences, joint_count) {return false}
	made, built := mesh_made_build(g, context.temp_allocator, whole = true)
	if !built {return false}
	defer mesh_made_destroy(&made)
	count := made.number_count
	if count == 0 || made.finest_clusters == 0 || count > max(u32) / 16 || len(influences) != int(count) && len(influences) != int(made.vertex_count) {return false}
	device := r.device
	next := Skin_Preview_GPU{vertex_count = count, joint_count = joint_count, clusters = made.finest_clusters}
	success := false
	defer if !success {skin_preview_destroy(device, &next)}
	vertex_words := make([dynamic]u32, 0, len(made.root) + 2 * int(count) * POSED_WORDS, context.temp_allocator)
	index_words := make([dynamic]u32, 0, len(made.clusters) * CLUSTER_WORDS + len(made.chains) * CHAIN_WORDS + len(made.levels) * LEVEL_WORDS + 1, context.temp_allocator)
	append(&vertex_words, ..made.root)
	row := Gpu_Mesh{
		cluster_count = u32(len(made.clusters)), level_count = u32(len(made.levels)), chain_count = u32(len(made.chains)),
		vertex_count = made.vertex_count, number_count = count, finest_clusters = made.finest_clusters, flags = MESH_FLAG_CLOSED if .Closed in g.flags else 0,
	}
	append(&index_words, ..mem.slice_data_cast([]u32, made.clusters))
	row.chain_word = u32(len(index_words))
	append(&index_words, ..mem.slice_data_cast([]u32, made.chains))
	row.level_word = u32(len(index_words))
	append(&index_words, ..mem.slice_data_cast([]u32, made.levels))
	row.slot_word = u32(len(index_words))
	append(&index_words, 0)
	next.posed_word = u32(len(vertex_words))
	resize(&vertex_words, len(vertex_words) + 2 * int(count) * POSED_WORDS)
	next.source = rhi.buffer_create(device, {size = u64(len(influences)) * size_of(Skin_Influence), usage = {.Storage}, memory = .Upload, name = "preview skin influences"})
	next.palette = rhi.buffer_create(device, {size = u64(joint_count) * size_of(Skin_Joint), usage = {.Storage}, memory = .Upload, name = "preview skin palette"})
	next.jobs = rhi.buffer_create(device, {size = size_of(Skin_Dispatch_Job), usage = {.Storage}, memory = .Upload, name = "preview skin jobs"})
	next.morph_ranges = rhi.buffer_create(device, {size = size_of(Morph_Range), usage = {.Storage}, memory = .Upload, name = "preview skin morph ranges"})
	next.morph_deltas = rhi.buffer_create(device, {size = size_of(Morph_Delta), usage = {.Storage}, memory = .Upload, name = "preview skin morph deltas"})
	next.morph_weights = rhi.buffer_create(device, {size = size_of(Vec2), usage = {.Storage}, memory = .Upload, name = "preview skin morph weights"})
	next.meshes = rhi.buffer_create(device, {size = size_of(Gpu_Mesh), usage = {.Storage}, memory = .Upload, name = "preview skin mesh"})
	next.vertices = rhi.buffer_create(device, {size = u64(len(vertex_words)) * 4, usage = {.Storage, .Transfer_Src}, memory = .Upload, name = "preview skin vertices"})
	next.indices = rhi.buffer_create(device, {size = u64(len(index_words)) * 4, usage = {.Storage}, memory = .Upload, name = "preview skin clusters"})
	next.readback = rhi.buffer_create(device, {size = u64(count) * size_of(Gpu_Posed_Vertex), usage = {.Transfer_Dst}, memory = .Readback, name = "preview skin readback"})
	next.params = rhi.buffer_create(device, {size = size_of(Skin_Dispatch_Params), usage = {.Uniform}, memory = .Upload, name = "preview skin params"})
	if next.source == 0 || next.palette == 0 || next.jobs == 0 || next.morph_ranges == 0 || next.morph_deltas == 0 || next.morph_weights == 0 ||
	   next.meshes == 0 || next.vertices == 0 || next.indices == 0 || next.readback == 0 || next.params == 0 {return false}
	mem.copy(rhi.buffer_mapped(device, next.source), raw_data(influences), len(influences) * size_of(Skin_Influence))
	(cast(^Gpu_Mesh)rhi.buffer_mapped(device, next.meshes))^ = row
	mem.copy(rhi.buffer_mapped(device, next.vertices), raw_data(vertex_words), len(vertex_words) * 4)
	mem.copy(rhi.buffer_mapped(device, next.indices), raw_data(index_words), len(index_words) * 4)
	(cast(^Skin_Dispatch_Job)rhi.buffer_mapped(device, next.jobs))^ = {
		cluster_count = next.clusters,
		output = next.posed_word,
		previous = next.posed_word + count * POSED_WORDS,
	}
	(cast(^Skin_Dispatch_Params)rhi.buffer_mapped(device, next.params))^ = {count = 1, total_groups = next.clusters}
	skin_preview_destroy(device, state)
	state^ = next
	success = true
	return true
}

// Blocking transaction between frames; capacities are retained for subsequent
// samples. out: where each vertex of the mesh is under the palette.
skin_preview_sample :: proc(r: ^Renderer, state: ^Skin_Preview_GPU, palette: []Mat4, out: []Gpu_Posed_Vertex) -> bool {
	if r == nil || r.device == nil || state.source == 0 || len(palette) != int(state.joint_count) ||
	   len(out) != int(state.vertex_count) || !skin_palette_valid(palette) {return false}
	device := r.device
	joints := cast([^]Skin_Joint)rhi.buffer_mapped(device, state.palette)
	for transform, i in palette {rows := rows_3x4(transform); joints[i] = {rows, rows}}
	cmd := rhi.immediate_begin(device)
	if cmd == nil {return false}
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Skin])
	rhi.cmd_bind_buffer(cmd, SLOT_PARAMS, state.params)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS0, state.jobs)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS1, state.palette)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS2, state.source)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS3, state.morph_ranges)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS4, state.morph_deltas)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS5, state.morph_weights)
	rhi.cmd_bind_buffer(cmd, SLOT_MESHES, state.meshes)
	rhi.cmd_bind_buffer(cmd, SLOT_VERTICES, state.vertices)
	rhi.cmd_bind_buffer(cmd, SLOT_INDICES, state.indices)
	dx := min(state.clusters, SKIN_DISPATCH_X)
	dy := (state.clusters + SKIN_DISPATCH_X - 1) / SKIN_DISPATCH_X
	rhi.cmd_dispatch(cmd, dx, dy)
	rhi.cmd_barrier_buffer(cmd, state.vertices, .Shader_Write)
	rhi.cmd_copy_buffer(cmd, state.vertices, u64(state.posed_word) * 4, state.readback, 0, u64(len(out)) * size_of(Gpu_Posed_Vertex))
	rhi.cmd_barrier_buffer(cmd, state.readback, .Host_Read)
	if !rhi.immediate_end(device, cmd) {return false}
	mem.copy(raw_data(out), rhi.buffer_mapped(device, state.readback), len(out) * size_of(Gpu_Posed_Vertex))
	return true
}
