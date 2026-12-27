package mirai_render

import "core:slice"
import "mirai:asset"
import "mirai:render/abi"
import "mirai:rhi"

// Draw scene and extension decals against final depth. Premultiplied slices
// blend in material order. Visibility shading and explicit surface exports
// sample them before lighting. Only emitting decals need the fourth slice.
// Those projected into a box take none of this (projected_decals.odin).
//
// The decals of the scene are a list of its instances, and of the instances
// of the batches drawn, and the slots of their meshes that are decals,
// ordered once, when it changes, by the order of
// their materials (asset.Material_Decal.order), their program, their
// instance and their slot: the same in every view. Each view lists the
// clusters of each that it draws (cluster_draws.odin, Cluster_Pick.Decal), and
// the entries of one program in a row are one draw of many.

// An entry of the decals of the scene, in the order they are drawn.
@(private)
Decal_Entry :: struct {
	order:    i16,
	program:  u32,
	instance: u32, // of the scene, or past them the slot of an instance of a batch (scene_instance)
	slot:     u32,
	mesh:     u32,
}

// Entries in a row of one Surface program: one draw of many.
@(private)
Decal_Run :: struct {
	program, first, count: u32,
}

@(private)
decal_emits :: proc "contextless" (flags: u32) -> bool {
	writes := transmute(asset.Decal_Writes)u8(flags >> abi.MATERIAL_DECAL_SHIFT & u32(transmute(u8)asset.DECAL_WRITES_ALL))
	if writes == {} {writes = asset.MATERIAL_DEFAULTS.decal.writes}
	return .Emission in writes
}

// The decals of the scene in their order and their runs, and what the GPU
// reads of them, again once they changed.
@(private)
decals_order :: proc(r: ^Renderer, cmd: ^rhi.Command_List) -> bool {
	s := &r.scene
	// The slots of the instances of batches move when their tables are built again.
	if !s.decals_stale && s.decal_batch_tables == s.batch.tables {return true}
	s.decal_batch_tables = s.batch.tables
	clear(&s.decals)
	clear(&s.decal_runs)
	s.decal_emission = false
	// The decal slots of an instance into the list, those of first to first + count - 1 of a batch.
	add :: proc(r: ^Renderer, inst: ^Gpu_Instance, first, count: u32) -> bool {
		s := &r.scene
		mesh_handle := inst.meta.x & INSTANCE_MESH_MASK
		mesh := s.meshes[mesh_handle]
		for packed, k in s.indices[mesh.slot_word:][:mesh.slot_count] {
			row := instance_row(packed, inst.meta.y, instance_slots(s, inst.material_values))
			if int(row) >= len(s.materials) {continue}
			values := instance_material(s, inst.material_values, row)
			if values.alpha_mode != u32(asset.Alpha_Mode.Decal) {continue}
			flags := s.materials[row].volume.flags
			s.decal_emission ||= decal_emits(flags)
			entry := Decal_Entry{order = i16(u16(flags >> abi.MATERIAL_DECAL_ORDER_SHIFT)), program = values.program_id, slot = u32(k), mesh = mesh_handle}
			for instance in first ..< first + count {
				entry.instance = instance
				if _, error := append(&s.decals, entry); error != nil {
					set_error(r, "decals of the scene: out of memory")
					return false
				}
			}
		}
		return true
	}
	for &inst, index in s.instances {
		if inst.meta.x & INSTANCE_FLAG_DECAL == 0 || int(inst.meta.x & INSTANCE_MESH_MASK) >= len(s.meshes) {continue}
		if !add(r, &inst, u32(index), 1) {return false}
	}
	// A batch in no layer (Rays_Only) is drawn by no view.
	for &row, drawn in s.batch.rows {
		if row.meta.w >> INSTANCE_LAYERS_SHIFT == 0 || int(row.meta.x & INSTANCE_MESH_MASK) >= len(s.meshes) {continue}
		record := &s.batch.records[s.batch.drawn[drawn]]
		mesh := s.meshes[row.meta.x & INSTANCE_MESH_MASK]
		if instance_alpha(s, mesh, row.meta.y, row.material_values).decals == 0 {continue}
		if !add(r, &row, u32(len(s.instances)) + transmute(u32)row.world[0].z, record.count) {return false}
	}
	slice.sort_by(s.decals[:], proc(a, b: Decal_Entry) -> bool {
		if a.order != b.order {return a.order < b.order}
		if a.program != b.program {return a.program < b.program}
		if a.instance != b.instance {return a.instance < b.instance}
		return a.slot < b.slot
	})
	for entry, k in s.decals {
		if n := len(s.decal_runs); n > 0 && s.decal_runs[n - 1].program == entry.program {
			s.decal_runs[n - 1].count += 1
			continue
		}
		if _, error := append(&s.decal_runs, Decal_Run{entry.program, u32(k), 1}); error != nil {
			set_error(r, "decals of the scene: out of memory")
			return false
		}
	}
	s.decals_stale = false
	return true
}

// The format of every slice, as one binding holds them all: bytes, whose
// sRGB curve keeps the dark base colors that linear ones lose, or halves for
// the emission of a view that has it.
@(private)
decal_format :: proc "contextless" (emission: bool) -> rhi.Format {return .RGBA16_Float if emission else .RGBA8_Srgb}

// One array binding, with independent blending into each slice. The first pass of the view clears them.
@(private)
decal_pass :: proc(p: ^Pass, name: string) -> (pass: rhi.Render_Pass_Desc) {
	pass = {name = name, area = {p.t.width, p.t.height}, color_count = 3 + int(p.decal_emission)}
	for &color, i in pass.colors[:pass.color_count] {
		color = {texture = p.t.decals, layer = u32(i), load = .Load if p.decal_cleared else .Clear, store = .Store}
	}
	p.decal_cleared = true
	return
}

// The pass of the decals of a view, against the depth its raster left: the
// draws of the decals of the scene, culled, a draw of many for each run of
// one program, then the Decal stage of extensions over them. Where neither
// drew, the view shades without decal targets.
@(private)
pass_decals :: proc(p: ^Pass) {
	r, cmd, t := p.r, p.cmd, p.t
	s := &r.scene
	render_zone(r, "decals")
	rhi.cmd_timestamp(cmd, "decals")
	first, listed := u32(0), false
	if p.draw && .Decals in p.surface_needs && len(s.decals) > 0 {
		rows := cluster_rows(p, len(s.decals))
		for entry in s.decals {cluster_entry_add(&rows, entry.instance, entry.slot, cluster_room(s, entry.mesh))}
		first, listed = cluster_draws_record(p, rows, .Decal, true)
	}
	if listed {
		pass := decal_pass(p, "decals")
		pass.depth = {texture = t.depth, load = .Load, store = .Store}
		id := Pipeline_Id.Decal_Emissive if p.decal_emission else .Decal
		target := &r.pipelines[id]
		quiet := pipeline_of(r, id, {DECAL_FRAG_QUIET}, optional = {DECAL_FRAG_QUIET})
		textures_feedback_bind(r, cmd)
		cluster_draws_bind(r, cmd)
		rhi.cmd_begin_render_pass(cmd, &pass)
		for run in s.decal_runs {
			spared := target if textures_feedback_turn(r, run.program) else quiet
			rhi.cmd_bind_pipeline(cmd, program_spared(r, target, spared, run.program))
			cluster_draws_draw(r, cmd, first + run.first, run.count)
		}
		rhi.cmd_end_render_pass(cmd)
	}
	if stage_asked(r, .Decal) {stage_run(p, .Decal)}
	p.decals = p.decal_cleared
}
