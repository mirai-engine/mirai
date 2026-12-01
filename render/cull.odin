package mirai_render

import "mirai:asset"
import "mirai:render/abi"
import "mirai:rhi"

// The cull of a view (cull.slang). The scene gives it items, the copies of one
// slot of one chain of an instance or of a batch, and draws, a run of
// triangles of one level drawn by one class of pipeline; both change only
// where the scene does. What a view makes of them is in buffers the views of a
// frame share, one after another: the copies it shows, the lists of its draws
// and their arguments, which the raster, the program tiles and the resolve of
// that view read. Their room follows what the views before showed.

CLASSES :: abi.CLASSES
PROGRAM_CAPACITY :: abi.PROGRAM_CAPACITY

@(private)
CULL_COPIES_LEAST :: u32(1) << 16
@(private)
CULL_COPIES_MOST :: u32(1) << 22
// Of those a frame culls, the views whose counts come back.
@(private)
CULL_VIEWS :: 32

// What a cull makes: of a view, or of the maps of one (maps.odin).
@(private)
Cull_Buffers :: struct {
	state:       rhi.Buffer, // Gpu_Cull_State
	singles:     rhi.Buffer, // an item and its copy (CULL_SINGLE_COPY) each; of the maps, with what may hold it
	chunks:      rhi.Buffer, // an item and its first copy; the same
	copies:      rhi.Buffer, // Gpu_Copy
	moved:       rhi.Buffer, // of each copy, what the vertex hook makes of its batch
	picks:       rhi.Buffer, // a copy and its draw; of the maps, of those of their targets, with its shape and its face
	candidates:  rhi.Buffer, // of a view
	larges:      rhi.Buffer, // of the maps, the picks of copies of many triangles
	lists:       rhi.Buffer, // Gpu_Listed
	draw_counts: rhi.Buffer,
	draw_starts: rhi.Buffer,
	arguments:   rhi.Buffer,
	capacity:    u32, // picks, candidates and entries of the lists
	wanted:      u32, // the capacity the views before asked for
	copies_capacity, copies_wanted: u32,
	readback:    [rhi.MAX_FRAMES_IN_FLIGHT]rhi.Buffer, // Gpu_Cull_State of each view of its frame
}

@(private)
Cull_State :: struct {
	using buffers: Cull_Buffers,
	singles_most, chunks_most: u32, // of the items of the scene, all in sight
	first_draw:  [CLASSES]u32, // of each class, where its arguments start
	counted:     [rhi.MAX_FRAMES_IN_FLIGHT]int, // the views there
	shown:       [rhi.MAX_FRAMES_IN_FLIGHT]int, // of them, the first view of the window; -1: none
	views:       int, // culled so far by the frame
}

// What an item draws: the mesh of an instance, or that of a batch, with what
// they show of it.
@(private)
Item_Source :: struct {
	mesh:     u32,
	material: u32, // the row in place of those of the mesh; GPU_NONE: theirs
	values:   u32, // what it alone shows
	base:     u32, // the instance, or the first instance slot of a batch
	count:    u32,
	turned:   bool, // it turns its triangles around
	owned:    bool, // a view may fade it out
	flags:    u32, // ITEM_*
}

// The class of pipelines that draws the triangles of a row.
@(private)
draw_class :: proc "contextless" (m: ^Gpu_Material, turned, posed, faded: bool) -> (class: u32) {
	if m.two_sided & 1 != 0 {class = abi.CLASS_BOTH} else if turned {class = abi.CLASS_FRONT}
	if faded || m.alpha_mode == u32(asset.Alpha_Mode.Mask) {class |= abi.CLASS_TESTED}
	if posed {class |= abi.CLASS_POSED}
	return
}

// The items of a source: one for each slot of each chain of its mesh but
// those that blend or are decals, which other passes draw. None without
// memory.
@(private)
items_make :: proc(r: ^Renderer, source: Item_Source) -> (made: Pool_Range) {
	s := &r.scene
	if int(source.mesh) >= len(s.meshes) || source.count == 0 {return}
	m := &s.meshes[source.mesh]
	if !m.live || m.chain_count == 0 {return}
	g := m.geometry
	// Nothing here adds to the pool of words these are in.
	words := s.values.rows[m.slot_word:][:m.slot_count]
	palette := instance_slots(s, source.values)
	faded := source.owned || instance_values_fade(s, source.values) > 0
	row_of :: proc(s: ^Scene_State, source: Item_Source, word: u32, palette: []u32) -> (row: u32, shown: Gpu_Material, drawn: bool) {
		row = instance_row(word, source.material, palette)
		if int(row) >= len(s.materials) {return row, {}, false}
		shown = instance_material(s, source.values, row)
		return row, shown, !alpha_apart(shown.alpha_mode)
	}
	count: u32
	for c in g.chains {
		finest := g.levels[c.first_level]
		for run in g.runs[finest.first_run:][:finest.run_count] {
			if _, _, drawn := row_of(s, source, words[run.slot], palette); drawn {count += 1}
		}
	}
	first, ok := table_take(&s.items, count)
	if count == 0 || !ok {return}
	made = {first, count}
	at := first
	for c, chain in g.chains {
		finest := g.levels[c.first_level]
		for run in g.runs[finest.first_run:][:finest.run_count] {
			row, shown, drawn := row_of(s, source, words[run.slot], palette)
			if !drawn {continue}
			draw := mesh_draws(r, source.mesh, u32(chain), run.slot, draw_class(&shown, source.turned, m.skin != nil, faded))
			s.items.rows[at] = {
				base = source.base, count = source.count if draw != GPU_NONE else 0, chain = m.chain_first + u32(chain),
				draw = draw, material = row,
				flags = source.flags | (abi.ITEM_POSED if m.skin != nil else 0) | (abi.ITEM_MASKED if shown.alpha_mode == u32(asset.Alpha_Mode.Mask) else 0),
			}
			at += 1
		}
	}
	table_touch(&s.items, first, count)
	singles, chunks := items_rooms(s, made)
	s.cull.singles_most += singles
	s.cull.chunks_most += chunks
	return
}

// What a range of items asks of the lists of a cull, all of them in sight.
@(private = "file")
items_rooms :: proc(s: ^Scene_State, range: Pool_Range) -> (singles, chunks: u32) {
	for item in s.items.rows[range.first:][:range.count] {
		if item.count > abi.CULL_FEW {chunks += groups(item.count, abi.CULL_GROUP)} else {singles += item.count}
	}
	return
}

@(private)
items_release :: proc(s: ^Scene_State, range: ^Pool_Range) {
	if range.count == 0 {return}
	singles, chunks := items_rooms(s, range^)
	s.cull.singles_most -= singles
	s.cull.chunks_most -= chunks
	first, count := range.first, range.count
	range^ = {}
	table_release(&s.items, first, count)
	table_touch(&s.items, first, count)
}

// The items of an instance, in place of those it had.
@(private)
instance_items_write :: proc(r: ^Renderer, index: u32) {
	s := &r.scene
	for len(s.instance_items) <= int(index) {
		if _, error := append(&s.instance_items, Pool_Range{}); error != nil {return}
	}
	items_release(s, &s.instance_items[index])
	inst := &s.instances[index]
	s.instance_items[index] = items_make(r, {
		mesh = inst.meta.x & INSTANCE_MESH_MASK, material = inst.meta.y, values = inst.material_values, base = index, count = 1,
		turned = world_mirrored(inst.world), owned = inst.meta.w & INSTANCE_FLAG_OWNED != 0,
		flags = 0 if inst.meta.x & INSTANCE_UNSHADOWED != 0 else abi.ITEM_SHADOW,
	})
}

@(private)
instance_items_drop :: proc(s: ^Scene_State, index: u32) {
	if int(index) < len(s.instance_items) {items_release(s, &s.instance_items[index])}
}

// Every instance has its items made again, where what they are made of changed for many.
@(private)
items_settle :: proc(r: ^Renderer) {
	s := &r.scene
	if !s.items_stale {return}
	s.items_stale = false
	for _, index in s.instances {instance_items_write(r, u32(index))}
}

@(private)
cull_buffers_destroy :: proc(r: ^Renderer, c: ^Cull_Buffers) {
	for b in ([]rhi.Buffer{c.state, c.singles, c.chunks, c.copies, c.moved, c.picks, c.candidates, c.larges, c.lists, c.draw_counts, c.draw_starts, c.arguments}) {
		if b != 0 {rhi.buffer_destroy(r.device, b)}
	}
	for b in c.readback {if b != 0 {rhi.buffer_destroy(r.device, b)}}
	c^ = {}
}

@(private)
cull_destroy :: proc(r: ^Renderer) {
	cull_buffers_destroy(r, &r.scene.cull)
	r.scene.cull = {}
}

// Whether the shaders in use move the vertices of batches (the vertex hook).
@(private)
vertex_hooked :: proc(r: ^Renderer) -> bool {
	for binding in r.shader_codes[.Cull_Copies_Comp].bindings {if binding.slot == SLOT_PASS8 {return true}}
	return false
}

// The buffers of a cull, large enough for the scene and for what the views
// before showed, once a frame. targets: of the maps, what they draw into; 0: a
// view, whose draws have two phases.
@(private)
cull_buffers_prepare :: proc(r: ^Renderer, cmd: ^rhi.Command_List, c: ^Cull_Buffers, targets: int, name: string) -> bool {
	s := &r.scene
	maps := targets > 0
	remake :: proc(r: ^Renderer, capacity: ^u32, wanted: u32, buffers: ..^rhi.Buffer) {
		room := clamp(wanted, CULL_COPIES_LEAST, CULL_COPIES_MOST)
		if room <= capacity^ {return}
		for b in buffers {
			if b^ != 0 {rhi.buffer_destroy(r.device, b^)}
			b^ = 0
		}
		capacity^ = room
	}
	remake(r, &c.capacity, c.wanted, &c.picks, &c.candidates, &c.larges, &c.lists)
	remake(r, &c.copies_capacity, c.copies_wanted, &c.copies, &c.moved)
	buffer :: proc(r: ^Renderer, b: ^rhi.Buffer, size: u64, usage: rhi.Buffer_Usage, name: string) -> bool {
		if b^ == 0 {b^ = rhi.buffer_create(r.device, {size = size, usage = usage, name = name})}
		return b^ != 0
	}
	n, copies := u64(c.capacity), u64(c.copies_capacity)
	ok := buffer(r, &c.state, size_of(Gpu_Cull_State), {.Storage, .Indirect, .Transfer_Src, .Transfer_Dst}, "cull state")
	ok &&= buffer(r, &c.copies, copies * size_of(Gpu_Copy), {.Storage, .Transfer_Src}, "copies")
	ok &&= buffer(r, &c.moved, copies * size_of([3]Vec4) if vertex_hooked(r) else 256, {.Storage}, "moved copies")
	ok &&= buffer(r, &c.picks, n * (size_of([4]u32) if maps else size_of([2]u32)), {.Storage}, "picks")
	if maps {
		ok &&= buffer(r, &c.larges, n * size_of([6]u32), {.Storage}, "large picks")
	} else {
		ok &&= buffer(r, &c.candidates, n * size_of([2]u32), {.Storage}, "cull candidates")
	}
	ok &&= buffer(r, &c.lists, n * size_of(Gpu_Listed), {.Storage, .Transfer_Src}, "draw lists")
	grown :: proc(r: ^Renderer, b: ^rhi.Buffer, size: u64, usage: rhi.Buffer_Usage, name: string) -> bool {
		made, _ := ensure_buffer(r, b, size, usage, name)
		return made
	}
	draws := u64(len(s.draws.rows))
	phases, counts := u64(max(targets, 2)), u64(max(targets, 1))
	parts := u64(abi.MAP_TARGET_AROUND * (CLASSES + abi.CLASS_POSED * abi.PART_DRAWS * abi.DRAW_WORDS)) if maps else 0
	ok &&= grown(r, &c.singles, u64(s.cull.singles_most) * (size_of([2]u32) if maps else size_of(u32)), {.Storage}, "cull singles")
	ok &&= grown(r, &c.chunks, u64(s.cull.chunks_most) * (size_of([3]u32) if maps else size_of([2]u32)), {.Storage}, "cull chunks")
	ok &&= grown(r, &c.draw_starts, counts * draws * size_of(u32), {.Storage}, "draw starts")
	ok &&= grown(r, &c.arguments, (phases * CLASSES + phases * draws * abi.DRAW_WORDS + parts) * size_of(u32), {.Storage, .Indirect, .Transfer_Src, .Transfer_Dst}, "draw arguments")
	if ok {
		made: bool
		ok, made = ensure_buffer(r, &c.draw_counts, counts * draws * size_of(u32), {.Storage, .Transfer_Dst}, "draw counts")
		if made && ok {rhi.cmd_fill_buffer(cmd, c.draw_counts, 0, rhi.buffer_size(r.device, c.draw_counts), 0)}
	}
	for &b in c.readback {
		if b == 0 {b = rhi.buffer_create(r.device, {size = (1 if maps else CULL_VIEWS) * size_of(Gpu_Cull_State), memory = .Readback, name = "cull readback"})}
		ok &&= b != 0
	}
	if !ok {set_error(r, "%s cull buffers: %s", name, rhi.device_error(r.device))}
	return ok
}

// The buffers of the cull of the views of a frame.
@(private)
cull_prepare :: proc(r: ^Renderer, cmd: ^rhi.Command_List) -> bool {
	s := &r.scene
	c := &s.cull
	c.views = 0
	if !cull_buffers_prepare(r, cmd, c, 0, "view") {return false}
	next: u32
	for &first, class in c.first_draw {
		first = next
		next += s.class_draws[class]
	}
	return true
}

// What a view or the maps of one asked of the room of their cull.
@(private)
cull_wanted :: proc "contextless" (c: ^Cull_Buffers, state: Gpu_Cull_State) {
	if state.copies > c.copies_capacity {c.copies_wanted = max(c.copies_wanted, min(state.copies + state.copies / 4, CULL_COPIES_MOST))}
	listed := max(state.picks + state.late_picks, state.copies, state.listed, state.larges)
	if listed > c.capacity {c.wanted = max(c.wanted, min(listed + listed / 4, CULL_COPIES_MOST))}
}

// What the views of the frame of a slot counted, once the GPU is done with it.
@(private)
cull_read :: proc(r: ^Renderer, slot: int) {
	c := &r.scene.cull
	if m := &r.scene.maps; m.counted[slot] {
		if state := cast(^Gpu_Cull_State)rhi.buffer_mapped(r.device, m.cull.readback[slot]); state != nil {cull_wanted(&m.cull, state^)}
		m.counted[slot] = false
	}
	states := cast([^]Gpu_Cull_State)rhi.buffer_mapped(r.device, c.readback[slot])
	if states == nil || c.counted[slot] == 0 {return}
	for state in states[:c.counted[slot]] {
		cull_wanted(c, state)
	}
	if shown := c.shown[slot]; shown >= 0 {
		state := states[shown]
		r.stats.copies, r.stats.draws, r.stats.copies_drawn, r.stats.triangles_drawn = min(state.copies, c.copies_capacity), state.draws, state.drawn, state.triangles
		r.probe.found = {state.probe, state.probe_level}
	}
}

// The views of a frame are culled: what they counted comes back with its slot.
@(private)
cull_end :: proc(r: ^Renderer, cmd: ^rhi.Command_List, slot: int) {
	c := &r.scene.cull
	c.counted[slot] = min(c.views, CULL_VIEWS)
	if r.scene.maps.counted[slot] {rhi.cmd_barrier_buffer(cmd, r.scene.maps.cull.readback[slot], .Host_Read)}
	if c.views > 0 {rhi.cmd_barrier_buffer(cmd, c.readback[slot], .Host_Read)}
}

// A view, or a nested view of one, is culled: its counts go to the readback.
@(private)
cull_count :: proc(p: ^Pass) {
	c := &p.r.scene.cull
	if c.views < CULL_VIEWS {
		rhi.cmd_copy_buffer(p.cmd, c.state, 0, c.readback[p.slot], u64(c.views) * size_of(Gpu_Cull_State), size_of(Gpu_Cull_State))
	}
	c.views += 1
}

// Params_Block of cull.slang.
@(private)
Cull_Params :: struct {
	items, draws, capacity, chunks: u32,
	late, pyramid_levels, probe, only: u32,
	first_draw: [CLASSES]u32,
}

@(private)
cull_params_of :: proc(p: ^Pass, c: ^Cull_Buffers) -> Cull_Params {
	s := &p.r.scene
	return {items = u32(len(s.items.rows)), draws = u32(len(s.draws.rows)), capacity = c.capacity, chunks = s.cull.chunks_most, first_draw = s.cull.first_draw}
}

@(private = "file")
cull_params :: proc(p: ^Pass, late: bool, pyramid: rhi.Texture) -> (params: Cull_Params) {
	params = cull_params_of(p, &p.r.scene.cull)
	params.late, params.pyramid_levels, params.probe, params.only = 1 if late else 0, p.t.hiz_levels if pyramid != 0 else 0, p.r.probe.instance, p.only
	return
}

// The groups of a dispatch of count threads, 64 a group, in the rows of cull.slang.
@(private)
cull_dispatch :: proc(cmd: ^rhi.Command_List, count: u32) {
	total := groups(count, abi.CULL_GROUP)
	rhi.cmd_dispatch(cmd, min(total, abi.CULL_DISPATCH_X), groups(total, abi.CULL_DISPATCH_X))
}

// The cull of a view: what it shows but for what the pyramid of the frame
// before hides (pyramid 0: there is none), in the lists of its early draws.
@(private)
cull_record :: proc(p: ^Pass, pyramid: rhi.Texture) {
	r, cmd := p.r, p.cmd
	s := &r.scene
	c := &s.cull
	rhi.cmd_fill_buffer(cmd, c.state, 0, size_of(Gpu_Cull_State), 0)
	// Where the device reads no count, the draws past it have to be none.
	head := u64(abi.DRAWS_FIRST) * size_of(u32)
	rhi.cmd_fill_buffer(cmd, c.arguments, 0, head if rhi.DRAWS_COUNTED else rhi.buffer_size(r.device, c.arguments), 0)
	if !p.draw {return}
	params := cull_params(p, false, pyramid)
	set_params(cmd, &params)
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Cull_Items])
	rhi.cmd_bind_buffer(cmd, SLOT_PASS0, c.state)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS1, s.items.buffer)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS2, c.singles)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS3, c.chunks)
	cull_dispatch(cmd, params.items)
	for chunks in ([]bool{false, true}) {
		rhi.cmd_bind_pipeline(cmd, r.pipelines[.Cull_Chunks if chunks else .Cull_Copies])
		set_params(cmd, &params)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS0, c.state)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS1, s.items.buffer)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS2, c.chunks if chunks else c.singles)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS3, c.picks)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS4, c.candidates)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS5, c.draw_counts)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS6, s.geometry.wanted_buffer)
		rhi.cmd_bind_texture(cmd, SLOT_PASS7, texture_or_dummy(r, pyramid))
		rhi.cmd_bind_buffer(cmd, SLOT_PASS8, c.moved)
		rhi.cmd_bind_buffer(cmd, SLOT_COPIES, c.copies)
		rhi.cmd_dispatch_indirect(cmd, c.state, (abi.CULL_CHUNK_DISPATCH if chunks else abi.CULL_SINGLE_DISPATCH) * size_of(u32))
	}
	cull_lists(p, &params, c.picks, abi.CULL_PICK_DISPATCH)
}

// The candidates the pyramid of this frame does not hide, in the lists of its late draws.
@(private)
cull_late_record :: proc(p: ^Pass, pyramid: rhi.Texture) {
	r, cmd := p.r, p.cmd
	c := &r.scene.cull
	params := cull_params(p, true, pyramid)
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Cull_Late])
	set_params(cmd, &params)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS0, c.state)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS1, c.candidates)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS2, c.picks)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS3, c.draw_counts)
	rhi.cmd_bind_texture(cmd, SLOT_PASS4, pyramid)
	rhi.cmd_bind_buffer(cmd, SLOT_COPIES, c.copies)
	rhi.cmd_dispatch_indirect(cmd, c.state, abi.CULL_CANDIDATE_DISPATCH * size_of(u32))
	cull_lists(p, &params, c.picks, abi.CULL_LATE_DISPATCH)
}

// The draws of the picks of a phase and their lists.
@(private = "file")
cull_lists :: proc(p: ^Pass, params: ^Cull_Params, picks: rhi.Buffer, dispatch: u32) {
	r, cmd := p.r, p.cmd
	s := &r.scene
	c := &s.cull
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Cull_Draws])
	set_params(cmd, params)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS0, c.state)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS1, s.draws.buffer)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS2, c.draw_counts)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS3, c.draw_starts)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS4, c.arguments)
	cull_dispatch(cmd, params.draws)
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Cull_Lists])
	set_params(cmd, params)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS0, c.state)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS1, s.draws.buffer)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS2, picks)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS3, c.draw_starts)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS4, c.lists)
	rhi.cmd_bind_buffer(cmd, SLOT_COPIES, c.copies)
	rhi.cmd_dispatch_indirect(cmd, c.state, u64(dispatch) * size_of(u32))
}

// Farthest-depth mip chain of a depth target, as it holds it (reverse Z),
// up to DEPTH_PYRAMID_BATCH levels a dispatch (hiz.comp), each from the last
// level of the one before.
@(private)
build_depth_pyramid :: proc(p: ^Pass, pyramid: rhi.Texture) {
	r, cmd, t := p.r, p.cmd, p.t
	Params :: struct {source_size: [2]i32, levels, pad: u32, inv_extent, pad1: [2]f32}
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Hiz])
	source := [2]u32{t.width, t.height}
	side := rhi.texture_desc(r.device, pyramid)
	for first: u32 = 0; first < t.hiz_levels; first += DEPTH_PYRAMID_BATCH {
		count := min(DEPTH_PYRAMID_BATCH, t.hiz_levels - first)
		extent := source if first == 0 else [2]u32{max(side.width >> (first - 1), 1), max(side.height >> (first - 1), 1)}
		params := Params{source_size = {i32(source.x), i32(source.y)}, levels = count, inv_extent = 1 / [2]f32{f32(extent.x), f32(extent.y)}}
		set_params(cmd, &params)
		if first == 0 {rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.depth)} else {rhi.cmd_bind_texture(cmd, SLOT_PASS0, pyramid, i32(first - 1))}
		// The targets past the last level are bound to it, and not written.
		for k in 0 ..< u32(DEPTH_PYRAMID_BATCH) {rhi.cmd_bind_texture(cmd, SLOT_PASS1 + k, pyramid, i32(first + min(k, count - 1)))}
		top := [2]u32{(source.x + 1) / 2, (source.y + 1) / 2}
		rhi.cmd_dispatch(cmd, groups(top.x, 8), groups(top.y, 8))
		for &extent in source {extent = (extent + (1 << count) - 1) >> count}
	}
}
