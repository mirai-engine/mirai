package mirai_render

import "mirai:render/abi"
import "mirai:rhi"

// The passes that draw instances by themselves, out of the raster of a view
// (glass and its filter, the forward blends and the instances of batches that
// blend, decals, overlays, the highlight), draw the clusters
// cluster_draws.comp lists for them: a group an entry, the clusters of its
// instance the pass takes (Cluster_Pick) that show, in the order of its mesh,
// into a run of Scene_State.draw_clusters with room for every cluster of its
// mesh, and its draw into Scene_State.draws, an rhi.Draw_Indirect of
// CLUSTER_DRAW_VERTICES vertices a cluster whose first instance is the
// instance (gbuffer_draw.slang). An entry draws the materials of one Surface
// program, with the stage of that program. A view takes the runs and the draws of its
// passes from the start of the lists, one pass after the other: a pass that
// does not fit draws nothing, and the lists grow to what the view asked for,
// for the frames after.

// What a pass takes of the clusters of its entries.
Cluster_Pick :: enum u32 {
	Blended = abi.CLUSTER_PICK_BLENDED, // the cut of the view, of its blended materials
	Decal   = abi.CLUSTER_PICK_DECAL,   // the cut of the view, of the slot of the entry, of an instance the view draws
	Cut     = abi.CLUSTER_PICK_CUT,     // the cut of the view, of every material
	Finest  = abi.CLUSTER_PICK_FINEST,  // the finest levels of its chains the pools hold, whole, unculled
}

// An entry of a pass (cluster_draws.comp): its instance; the slot of its mesh
// a decal draws, else the Surface program of the materials it draws (0 those
// without one, GPU_NONE all); the room of its run of the list, and the first
// of the run, which cluster_entry_add gives.
Cluster_Entry :: struct {
	instance, filter, first, room: u32,
}

// The entries of a pass, written once in order (cluster_entry_add) into the
// memory of the frame, which the CPU may only write (write-combined): count
// of them, whose runs end at at.
@(private)
Cluster_Rows :: struct {
	rows:      rhi.Transient,
	entries:   []Cluster_Entry,
	count, at: u32,
}

// Rows for at most room entries of a pass of the view, from its runs so far.
@(private)
cluster_rows :: proc(p: ^Pass, room: int) -> (c: Cluster_Rows) {
	c.at = p.cluster_cursor
	if room > 0 {c.entries, c.rows = rhi.frame_alloc_typed(p.r.device, Cluster_Entry, room)}
	return
}

// Writes the next entry, its run after those before. Past the rows it counts
// the entry alone, for what the lists are asked to hold.
@(private)
cluster_entry_add :: proc "contextless" (c: ^Cluster_Rows, instance, filter, room: u32) {
	if int(c.count) < len(c.entries) {c.entries[c.count] = {instance = instance, filter = filter, first = c.at, room = room}}
	c.count += 1
	c.at += room
}

// The room an entry of an instance of a mesh takes: every cluster of the
// mesh; none for one whose geometry is not in the pools.
@(private)
cluster_room :: proc "contextless" (s: ^Scene_State, mesh: u32) -> u32 {
	if int(mesh) >= len(s.meshes) || s.meshes[mesh].vertex_count == 0 || mesh_pending(s, mesh) {return 0}
	return s.meshes[mesh].cluster_count
}

// Lists the clusters of the entries of c for a pass of the view, made by
// cluster_rows just before, and writes their draws, outside a render pass;
// their draws are those from first. occlusion: the depth pyramid of this
// frame leaves out what it hides. False where the lists or the rows have no
// room this frame.
@(private)
cluster_draws_record :: proc(p: ^Pass, c: Cluster_Rows, pick: Cluster_Pick, occlusion: bool) -> (first: u32, ok: bool) {
	r, cmd, t := p.r, p.cmd, p.t
	s := &r.scene
	count := c.count
	if count == 0 {return p.draw_cursor, true}
	s.draws_wanted = max(s.draws_wanted, p.draw_cursor + count)
	s.draw_clusters_wanted = max(s.draw_clusters_wanted, min(c.at, DRAW_CLUSTERS_MAX))
	if p.draw_cursor + count > s.draws_capacity || c.at > s.draw_clusters_capacity || int(count) > len(c.entries) {return}
	rows := c.rows
	rows.size = u64(count) * size_of(Cluster_Entry)
	Params :: struct {count, hiz_levels, occlusion, pick, draw_first, pad0, pad1, pad2: u32}
	occluded := occlusion && p.pyramid
	params := Params{count = count, hiz_levels = t.hiz_levels, occlusion = 1 if occluded else 0, pick = u32(pick), draw_first = p.draw_cursor}
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Cluster_Draws])
	set_params(cmd, &params)
	rhi.cmd_bind_transient(cmd, SLOT_PASS0, rows)
	rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.hiz[p.current] if occluded else r.dummy_texture)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS2, s.draws)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS3, s.draw_clusters)
	rhi.cmd_dispatch(cmd, min(count, CLUSTER_DRAWS_ROW), groups(count, CLUSTER_DRAWS_ROW))
	first = p.draw_cursor
	p.draw_cursor += count
	p.cluster_cursor = c.at
	return first, true
}

// Groups of cluster_draws.comp in a row: a dispatch takes its entries in rows.
CLUSTER_DRAWS_ROW :: abi.CLUSTER_DRAWS_ROW

// Binds the clusters of the draws, before a render pass that draws them.
@(private)
cluster_draws_bind :: proc(r: ^Renderer, cmd: ^rhi.Command_List) {
	rhi.cmd_bind_buffer(cmd, SLOT_DRAW_CLUSTERS, or_dummy(r, r.scene.draw_clusters))
}

// The draws of count entries from draw, in a render pass.
@(private)
cluster_draws_draw :: proc(r: ^Renderer, cmd: ^rhi.Command_List, draw, count: u32) {
	rhi.cmd_draw_indirect(cmd, r.scene.draws, u64(draw) * size_of(rhi.Draw_Indirect), count, size_of(rhi.Draw_Indirect))
}

// The lists hold what the views asked for, with room to grow; what they held
// goes with them, as the passes write it again each view.
@(private)
cluster_draws_ensure :: proc(r: ^Renderer) -> bool {
	s, d := &r.scene, r.device
	asked := u32(len(s.translucent) + s.batch.blended + len(s.decals) + s.overlay_count + s.highlighted)
	if wanted := max(asked, s.draws_wanted); s.draws == 0 || wanted > s.draws_capacity {
		capacity := max(wanted + wanted / 2, 128)
		if s.draws != 0 {rhi.buffer_destroy(d, s.draws)}
		s.draws = rhi.buffer_create(d, {size = u64(capacity) * size_of(rhi.Draw_Indirect), usage = {.Storage, .Indirect}, name = "draws of the instances drawn by themselves"})
		s.draws_capacity = capacity if s.draws != 0 else 0
	}
	if s.draw_clusters == 0 || s.draw_clusters_wanted > s.draw_clusters_capacity {
		capacity := min(max(s.draw_clusters_wanted + s.draw_clusters_wanted / 2, DRAW_CLUSTERS_START, s.draw_clusters_capacity), DRAW_CLUSTERS_MAX)
		if s.draw_clusters != 0 {rhi.buffer_destroy(d, s.draw_clusters)}
		s.draw_clusters = rhi.buffer_create(d, {size = u64(capacity) * size_of(u32), usage = {.Storage}, name = "clusters of the instances drawn by themselves"})
		s.draw_clusters_capacity = capacity if s.draw_clusters != 0 else 0
	}
	return s.draws != 0 && s.draw_clusters != 0
}
