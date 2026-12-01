package mirai_render

import "core:slice"
import "mirai:asset"
import "mirai:render/abi"
import "mirai:rhi"

// What a view draws in an order of its own (entry.slang): the decals of the
// scene with the layers its instances show over their own surfaces
// (decals.odin), and what its highlight outlines (highlight.odin). An entry is
// the triangles of one slot of one chain of an instance, or of an instance of
// a batch. The lists are made when the scene changes what is in them; a frame
// looks at none of their entries: entry_draws.comp gives each its level and
// its draw in the view, and those of one pipeline in a row are one draw of many.

@(private)
Entry_List :: struct {
	sorted:    [dynamic]Entry_Order, // in their order
	runs:      [dynamic]Entry_Run,
	entries:   rhi.Buffer, // Gpu_Entry
	shapes:    rhi.Buffer, // of each entry, its level in the view being drawn
	arguments: rhi.Buffer, // and its draw
	stale:     bool, // the entries go to the GPU with the next frame
}

// An entry and what orders it.
@(private)
Entry_Order :: struct {
	order:      i32, // of its decal; that of a layer, past every decal, its place
	program:    u32,
	multiplies: bool, // a layer that multiplies what is under it
	at:         u32,  // the place it was made at
	row:        Gpu_Entry,
}

// Entries in a row drawn by one pipeline.
@(private)
Entry_Run :: struct {
	program, first, count: u32,
	multiplies:            bool,
	plain:                 bool, // of what blends: its materials have no layer but those of MATERIAL_LAYERS_PLAIN
}

@(private)
Entries :: struct {
	decals, outlines: Entry_List,
	emission:         bool, // a decal emits
	filter:           bool, // a layer multiplies
}

// A slot of a chain of the mesh of an instance: the row it shows there, with its values.
@(private)
Entry_Slot :: struct {
	chain, slot, row: u32,
	shown:            Gpu_Material,
}

@(private)
entries_init :: proc(r: ^Renderer) {
	e := &r.scene.entries
	for list in ([]^Entry_List{&e.decals, &e.outlines}) {
		list.sorted = make([dynamic]Entry_Order, r.allocator)
		list.runs = make([dynamic]Entry_Run, r.allocator)
	}
}

@(private)
entries_destroy :: proc(r: ^Renderer) {
	e := &r.scene.entries
	for list in ([]^Entry_List{&e.decals, &e.outlines}) {
		for b in ([]rhi.Buffer{list.entries, list.shapes, list.arguments}) {if b != 0 {rhi.buffer_destroy(r.device, b)}}
		delete(list.sorted)
		delete(list.runs)
	}
	e^ = {}
}

// The lists of the entries, again once the scene changed what is in them, and
// what the GPU reads of them. False without memory for them.
@(private)
entries_settle :: proc(r: ^Renderer, cmd: ^rhi.Command_List) -> bool {
	s := &r.scene
	e := &s.entries
	if s.entries_stale {
		if !entries_make(r) {
			set_error(r, "decals and outlines of the scene: out of memory")
			return false
		}
		s.entries_stale = false
	}
	return entries_upload(r, cmd, &e.decals, "decals of the scene") && entries_upload(r, cmd, &e.outlines, "outlined surfaces")
}

@(private = "file")
entries_make :: proc(r: ^Renderer) -> bool {
	s := &r.scene
	e := &s.entries
	for list in ([]^Entry_List{&e.decals, &e.outlines}) {
		clear(&list.sorted)
		clear(&list.runs)
		list.stale = true
	}
	e.emission, e.filter = false, false
	clear(&s.blend.entries)
	slots: [dynamic]Entry_Slot
	slots.allocator = context.temp_allocator
	for &inst, index in s.instances {
		blends := int(inst.meta.x & INSTANCE_MESH_MASK) < len(s.meshes) && instance_alpha(s, s.meshes[inst.meta.x & INSTANCE_MESH_MASK], inst.meta.y, inst.material_values).blended
		decals, layers, outlined := inst.meta.x & INSTANCE_FLAG_DECAL != 0, s.overlays[index].count > 0, inst.meta.w & INSTANCE_HIGHLIGHT_MASK != 0
		if !decals && !layers && !outlined && !blends {continue}
		entry_slots(s, &inst, &slots) or_return
		if decals {decal_entries(r, &inst, u32(index), 1, slots[:]) or_return}
		if layers {layer_entries(r, &inst, u32(index), &s.overlays[index], slots[:]) or_return}
		if outlined {outline_entries(r, &inst, u32(index), slots[:]) or_return}
		if blends {blend_entries(r, &inst, u32(index), 1, -1, slots[:]) or_return}
	}
	for &row, drawn in s.batch.rows {
		mesh := row.meta.x & INSTANCE_MESH_MASK
		if int(mesh) >= len(s.meshes) {continue}
		alpha := instance_alpha(s, s.meshes[mesh], row.meta.y, row.material_values)
		if alpha.decals == 0 && !alpha.blended {continue}
		record := &s.batch.records[s.batch.drawn[drawn]]
		entry_slots(s, &row, &slots) or_return
		if alpha.decals != 0 {decal_entries(r, &row, u32(len(s.instances)) + record.slot, record.count, slots[:]) or_return}
		if alpha.blended {blend_entries(r, &row, u32(len(s.instances)) + record.slot, record.count, i32(drawn), slots[:]) or_return}
	}
	return entries_sort(&e.decals) && entries_sort(&e.outlines)
}

// The slots of the chains of the mesh of an instance.
@(private = "file")
entry_slots :: proc(s: ^Scene_State, inst: ^Gpu_Instance, slots: ^[dynamic]Entry_Slot) -> bool {
	clear(slots)
	mesh := inst.meta.x & INSTANCE_MESH_MASK
	if int(mesh) >= len(s.meshes) {return true}
	m := &s.meshes[mesh]
	if !m.live || m.chain_count == 0 {return true}
	palette := instance_slots(s, inst.material_values)
	for c, chain in m.geometry.chains {
		finest := m.geometry.levels[c.first_level]
		for run in m.geometry.runs[finest.first_run:][:finest.run_count] {
			row := instance_row(s.values.rows[m.slot_word + run.slot], inst.meta.y, palette)
			if int(row) >= len(s.materials) {continue}
			if _, error := append(slots, Entry_Slot{u32(chain), run.slot, row, instance_material(s, inst.material_values, row)}); error != nil {return false}
		}
	}
	return true
}

// An entry of a slot of an instance at the end of a list. False without memory.
@(private)
entry_add :: proc(r: ^Renderer, list: ^Entry_List, inst: ^Gpu_Instance, instance: u32, slot: Entry_Slot, entry: Entry_Order) -> bool {
	entry := entry
	mesh := inst.meta.x & INSTANCE_MESH_MASK
	draw := mesh_draws(r, mesh, slot.chain, slot.slot, 0)
	if draw == GPU_NONE {return false}
	entry.at = u32(len(list.sorted))
	entry.row.instance, entry.row.chain, entry.row.draw = instance, r.scene.meshes[mesh].chain_first + slot.chain, draw
	entry.row.base = slot.row
	if slot.shown.alpha_mode == u32(asset.Alpha_Mode.Mask) {entry.row.flags |= abi.ENTRY_MASKED}
	_, error := append(&list.sorted, entry)
	return error == nil
}

// The entries of a list in their order, and their runs.
@(private = "file")
entries_sort :: proc(list: ^Entry_List) -> bool {
	slice.sort_by(list.sorted[:], proc(a, b: Entry_Order) -> bool {
		if a.order != b.order {return a.order < b.order}
		if a.program != b.program {return a.program < b.program}
		if a.multiplies != b.multiplies {return b.multiplies}
		return a.at < b.at
	})
	for entry, k in list.sorted {
		if n := len(list.runs); n > 0 && list.runs[n - 1].program == entry.program && list.runs[n - 1].multiplies == entry.multiplies {
			list.runs[n - 1].count += 1
			continue
		}
		if _, error := append(&list.runs, Entry_Run{entry.program, u32(k), 1, entry.multiplies, false}); error != nil {return false}
	}
	return true
}

@(private = "file")
entries_upload :: proc(r: ^Renderer, cmd: ^rhi.Command_List, list: ^Entry_List, name: string) -> bool {
	count := len(list.sorted)
	if !list.stale || count == 0 {return true}
	ok, _ := ensure_buffer(r, &list.entries, u64(count) * size_of(Gpu_Entry), {.Storage, .Transfer_Dst}, name)
	if ok {ok, _ = ensure_buffer(r, &list.shapes, u64(count) * size_of(u32), {.Storage}, "levels of the entries")}
	if ok {ok, _ = ensure_buffer(r, &list.arguments, u64(count) * abi.DRAW_WORDS * size_of(u32), {.Storage, .Indirect}, "draws of the entries")}
	if !ok {set_error(r, "%s: %s", name, rhi.device_error(r.device)); return false}
	rows := rhi.frame_alloc(r.device, u64(count) * size_of(Gpu_Entry), 16)
	if rows.ptr == nil {set_error(r, "%s: no transient memory for %d entries", name, count); return false}
	placed := ([^]Gpu_Entry)(rows.ptr)[:count]
	for entry, k in list.sorted {placed[k] = entry.row}
	rhi.cmd_copy_buffer(cmd, rows.buffer, rows.offset, list.entries, 0, u64(count) * size_of(Gpu_Entry))
	list.stale = false
	return true
}

// The draws of a list in a view (entry_draws.comp), before the pass that
// draws them. pyramid: that of the depths of the view, 0 to test nothing
// against. False where there is nothing to draw.
@(private)
entries_record :: proc(p: ^Pass, list: ^Entry_List, pyramid: rhi.Texture, outlined := false) -> bool {
	count := u32(len(list.sorted))
	if count == 0 || !p.draw || list.stale {return false}
	entries_dispatch(p, list, count, pyramid, outlined)
	return true
}

// The levels and the draws of count entries of a list in the view whose constants are bound.
@(private)
entries_dispatch :: proc(p: ^Pass, list: ^Entry_List, count: u32, pyramid: rhi.Texture, outlined: bool) {
	r, cmd := p.r, p.cmd
	Params :: struct {count, pyramid_levels, outlined, pad: u32}
	params := Params{count = count, pyramid_levels = p.t.hiz_levels if pyramid != 0 else 0, outlined = 1 if outlined else 0}
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Entry_Draws])
	set_params(cmd, &params)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS0, list.entries)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS1, r.scene.draws.buffer)
	rhi.cmd_bind_texture(cmd, SLOT_PASS2, texture_or_dummy(r, pyramid))
	rhi.cmd_bind_buffer(cmd, SLOT_PASS3, list.arguments)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS4, list.shapes)
	rhi.cmd_dispatch(cmd, groups(count, 64))
	// What the pass that draws them reads.
	rhi.cmd_bind_buffer(cmd, SLOT_PASS0, list.entries)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS1, list.shapes)
	rhi.cmd_bind_index_buffer(cmd, r.scene.geometry.indices.buffer, 0, short = true)
}

@(private)
entry_run_draw :: proc(cmd: ^rhi.Command_List, list: ^Entry_List, run: Entry_Run) {
	rhi.cmd_draw_indexed_indirect(cmd, list.arguments, u64(run.first) * abi.DRAW_WORDS * size_of(u32), run.count, abi.DRAW_WORDS * size_of(u32))
}

// The slots of an outlined instance. The mask of the highlight takes the
// coverage of a program only where it blends.
@(private = "file")
outline_entries :: proc(r: ^Renderer, inst: ^Gpu_Instance, instance: u32, slots: []Entry_Slot) -> bool {
	for slot in slots {
		program := slot.shown.program_id if alpha_blended(slot.shown.alpha_mode) else 0
		entry_add(r, &r.scene.entries.outlines, inst, instance, slot, {program = program, row = {material = slot.row}}) or_return
	}
	return true
}

// The slots of an instance that are decals, of each of count instances from
// the one at `instance`.
@(private = "file")
decal_entries :: proc(r: ^Renderer, inst: ^Gpu_Instance, instance, count: u32, slots: []Entry_Slot) -> bool {
	s := &r.scene
	for slot in slots {
		if slot.shown.alpha_mode != u32(asset.Alpha_Mode.Decal) {continue}
		flags := s.materials[slot.row].volume.flags
		writes := transmute(asset.Decal_Writes)u8(flags >> abi.MATERIAL_DECAL_SHIFT & u32(transmute(u8)asset.DECAL_WRITES_ALL))
		if writes == {} {writes = asset.MATERIAL_DEFAULTS.decal.writes}
		s.entries.emission ||= .Emission in writes
		order := i32(i16(u16(flags >> abi.MATERIAL_DECAL_ORDER_SHIFT)))
		for at in instance ..< instance + count {
			entry_add(r, &s.entries.decals, inst, at, slot, {order = order, program = slot.shown.program_id, row = {material = slot.row}}) or_return
		}
	}
	return true
}

// The layers an instance shows over its own surface, in their order, over
// every decal. What of it blends has no surface to show them over.
@(private = "file")
layer_entries :: proc(r: ^Renderer, inst: ^Gpu_Instance, instance: u32, layers: ^Instance_Overlays, slots: []Entry_Slot) -> bool {
	s := &r.scene
	for layer, place in layers.entries[:min(int(layers.count), len(layers.entries))] {
		if !layer.enabled || int(layer.material) >= len(s.materials) || int(layer.blend) > int(max(asset.Overlay_Blend)) {continue}
		flags := u32(abi.ENTRY_LAYER) | (abi.ENTRY_ADDS if layer.blend == .Additive else 0)
		s.entries.emission = true
		s.entries.filter ||= layer.blend == .Multiply
		for slot in slots {
			if alpha_apart(slot.shown.alpha_mode) {continue}
			entry_add(r, &s.entries.decals, inst, instance, slot, {
				order = i32(max(i16)) + 1 + i32(place), program = s.materials[layer.material].program_id, multiplies = layer.blend == .Multiply,
				row = {material = u32(layer.material), flags = flags},
			}) or_return
		}
	}
	return true
}
