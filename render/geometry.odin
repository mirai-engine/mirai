package mirai_render

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:slice"
import "mirai:asset"
import "mirai:render/abi"
import "mirai:rhi"
import "mirai:std/base"
import "mirai:std/jobs"

// The geometry of the meshes on the GPU: the words of the vertices of their
// levels and their indices (geometry.slang), and the rows that say where each
// level is. The CPU keeps the blocks of the levels compressed, as the asset
// does, and nothing else of them.
//
// The coarsest levels of a mesh, up to GEOMETRY_ROOT_BYTES of them, are always
// there. The finer ones load a level at a time, those the views ask for: the
// cull leaves in `wanted` the finest level a copy asked of each chain, read
// back some frames later. What loads goes up within GEOMETRY_FRAME_BYTES a
// frame, and within Settings.geometry_memory in all; past it, the finest levels
// nobody asked for in GEOMETRY_KEEP frames go. A level that arrives shows
// little by little: a chain draws no finer than its `detail`, a number that
// comes down from the level before it in GEOMETRY_ARRIVAL seconds, so nothing
// changes shape of a sudden. A level goes when no copy is drawn at it, so its
// chain steps back at once.

GEOMETRY_ROOT_BYTES :: 64 << 10
GEOMETRY_FRAME_BYTES :: 8 << 20
GEOMETRY_LOADS :: 64 // levels a frame loads at most
GEOMETRY_KEEP :: u64(90)
GEOMETRY_ARRIVAL :: f32(0.33)
GEOMETRY_MEMORY_LEAST :: u64(256) << 20
GEOMETRY_MEMORY_SHARE :: f64(0.08) // of the memory of the device
INDEX_UNIT :: 6 // indices of the elements of the index pool: a range starts at a triangle and at a word
WANTED_NONE :: max(u32)

@(private)
Chain_State :: struct {
	mesh:    u32,    // whose chain it is; GPU_NONE: a free row
	chain:   u32,    // of those of its mesh
	finest:  u32,    // the finest level that is there; its last one while none is
	root:    u32,    // the finest of those always there
	wanted:  u32,    // the finest level asked for, as of the last frame read back
	asked:   u64,    // the last frame + 1 a copy asked for its finest level or a finer one
	arrives: bool,   // its detail is on its way to its finest level
}

@(private)
Level_State :: struct {
	words, indices: Pool_Range, // of the pools, while it is there
}

@(private)
Level_Load :: struct {
	chain, level: u32, // rows
	mesh:         u32,
	at, bytes:    u32, // of its block in the scratch
	words, units: Pool_Range,
	ok:           bool,
}

@(private)
Geometry_State :: struct {
	words:          Range_Pool, // u32
	indices:        Range_Pool, // INDEX_UNIT of u16
	chains:         Table(Gpu_Chain),
	levels:         Table(Gpu_Level),
	chain_states:   [dynamic]Chain_State, // by row of chains
	level_states:   [dynamic]Level_State, // by row of levels
	arriving:       [dynamic]u32, // chains whose detail moves
	jobs:           ^jobs.Job_System,
	scratch:        []u8, // the blocks of the loads of a frame
	decoders:       []asset.Stream_Decoder,
	loads:          [GEOMETRY_LOADS]Level_Load,
	load_count:     int,
	load_bytes:     u32,
	requests:       [dynamic]Level_Request,
	wanted_buffer:  rhi.Buffer,
	wanted_rows:    u32,
	wanted_readback: [rhi.MAX_FRAMES_IN_FLIGHT]rhi.Buffer,
	wanted_frame:   [rhi.MAX_FRAMES_IN_FLIGHT]u64, // frame + 1 of what each holds; 0: nothing
	cpu_wanted:     [dynamic]u32, // what the CPU asked for this frame, by row of chains
	writes:         [dynamic]Words_Write, // of words an owner took, with the next frame
	pending:        int, // levels asked for that did not fit in the last frame
	short:          bool, // the memory of the geometry is short of what the views ask for
	parted:         int,  // levels that are there with parts
	problem:        [256]u8,
}

// Words of the geometry to write at the start of the next frame.
@(private)
Words_Write :: struct {
	first: u32,
	bytes: []u8, // of the allocator of the renderer
}

// Queues words the CPU gives: the colors of an instance, the rest of a deformable.
@(private)
words_write :: proc(r: ^Renderer, first: u32, bytes: []u8) -> bool {
	kept, error := slice.clone(bytes, r.allocator)
	if error != nil {return false}
	if _, e := append(&r.scene.geometry.writes, Words_Write{first, kept}); e != nil {
		delete(kept, r.allocator)
		return false
	}
	return true
}

// A level to load: the next finer one of a chain, by how many levels finer it is asked for.
@(private)
Level_Request :: struct {
	chain:    u32,
	priority: u32,
	bytes:    u32,
}

@(private)
geometry_init :: proc(r: ^Renderer) {
	g := &r.scene.geometry
	a := r.allocator
	pool_init(&g.words, 4, {}, "geometry words", a)
	pool_init(&g.indices, INDEX_UNIT * 2, {.Index}, "geometry indices", a)
	table_init(&g.chains, a)
	table_init(&g.levels, a)
	g.chain_states = make([dynamic]Chain_State, a)
	g.level_states = make([dynamic]Level_State, a)
	g.arriving = make([dynamic]u32, a)
	g.requests = make([dynamic]Level_Request, a)
	g.cpu_wanted = make([dynamic]u32, a)
	g.writes = make([dynamic]Words_Write, a)
}

@(private)
geometry_destroy :: proc(r: ^Renderer) {
	g := &r.scene.geometry
	pool_destroy(r, &g.words)
	pool_destroy(r, &g.indices)
	table_destroy(r, &g.chains)
	table_destroy(r, &g.levels)
	if g.wanted_buffer != 0 {rhi.buffer_destroy(r.device, g.wanted_buffer)}
	for b in g.wanted_readback {if b != 0 {rhi.buffer_destroy(r.device, b)}}
	geometry_decoders_destroy(r)
	delete(g.scratch, r.allocator)
	for write in g.writes {delete(write.bytes, r.allocator)}
	delete(g.writes); delete(g.chain_states); delete(g.level_states); delete(g.arriving); delete(g.requests); delete(g.cpu_wanted)
	g^ = {}
}

// The bytes the levels of the meshes may take.
geometry_memory :: proc(r: ^Renderer) -> u64 {
	if r.settings.geometry_memory > 0 {return r.settings.geometry_memory}
	info := rhi.device_info(r.device)
	return max(u64(f64(info.memory) * GEOMETRY_MEMORY_SHARE), GEOMETRY_MEMORY_LEAST)
}

// The bytes they take now.
geometry_bytes :: proc(r: ^Renderer) -> u64 {
	g := &r.scene.geometry
	return u64(g.words.held) * 4 + u64(g.indices.held) * INDEX_UNIT * 2
}

@(private)
chain_flags :: proc "contextless" (flags: asset.Mesh_Flags) -> (bits: u32) {
	if .Has_Colors in flags {bits |= abi.CHAIN_FLAG_COLORS}
	if .Has_Uv1 in flags {bits |= abi.CHAIN_FLAG_UV1}
	if .Has_Surface in flags {bits |= abi.CHAIN_FLAG_SURFACE}
	if .Wide_Uvs in flags {bits |= abi.CHAIN_FLAG_WIDE}
	return
}

// The parts of a level, boxes of the cull of the maps (cull_map_parts.comp).
@(private)
level_parts :: proc "contextless" (l: asset.Mesh_Level) -> u32 {
	triangles := l.index_count / 3
	return groups(triangles, abi.PART_TRIANGLES) if triangles >= abi.PARTS_LEAST else 0
}

// The words of a level: its streams, then its parts.
@(private)
level_words :: proc "contextless" (g: asset.Mesh_Geometry, l: asset.Mesh_Level) -> u32 {
	return u32(asset.mesh_level_layout(g.flags, l.vertex_count, l.index_count).indices) / 4 + level_parts(l) * abi.PART_WORDS
}

@(private)
level_units :: proc "contextless" (l: asset.Mesh_Level) -> u32 {return (l.index_count + INDEX_UNIT - 1) / INDEX_UNIT}

@(private)
level_bytes :: proc "contextless" (g: asset.Mesh_Geometry, l: asset.Mesh_Level) -> u32 {
	return level_words(g, l) * 4 + level_units(l) * INDEX_UNIT * 2
}

// The bits an axis of the cells the triangles of a level with parts are
// sorted by, PART_RUN of them one after the other at once, which keeps what
// they share with those beside them.
PART_CELL_BITS :: 5
PART_RUN :: 32
@(private = "file")
Part_Sort :: struct {
	starts: [1 << (3 * PART_CELL_BITS) + 1]u32,
}

// The parts of a level from its block, whose triangles are put one after
// another by where they are: each part is the box of where its vertices are and
// where they go in the next level. False without memory.
@(private = "file")
parts_make :: proc(g: asset.Mesh_Geometry, l: asset.Mesh_Level, block: []u8, parts: [][2][3]u16) -> bool {
	if len(parts) == 0 {return true}
	layout := asset.mesh_level_layout(g.flags, l.vertex_count, l.index_count)
	places := ([^]asset.Vertex_Place)(raw_data(block))[:l.vertex_count]
	indices := ([^]u16)(raw_data(block[layout.indices:]))[:l.index_count]
	for index in indices {if int(index) >= len(places) {return false}}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	sort, e1 := new(Part_Sort, context.temp_allocator)
	codes, e2 := make([]u16, len(indices) / (3 * PART_RUN) + 1, context.temp_allocator)
	sorted, e3 := make([]u16, len(indices), context.temp_allocator)
	if e1 != nil || e2 != nil || e3 != nil {return false}
	bits: u32 = 1
	for bits < PART_CELL_BITS && u32(len(indices) / 3) > 2 * PART_RUN << (2 * bits) {bits += 1}
	for run in g.runs[l.first_run:][:l.run_count] {
		of := indices[run.first_index:][:run.index_count]
		// What is past the last whole PART_RUN of them stays at the end.
		units := len(of) / (3 * PART_RUN)
		cells := sort.starts[:1 << (3 * bits) + 1]
		for &c in cells {c = 0}
		for t in 0 ..< units {
			sum: [3]u32
			for index in of[t * 3 * PART_RUN:][:3 * PART_RUN] {
				for axis in 0 ..< 3 {sum[axis] += u32(places[index].place[axis])}
			}
			code: u32
			for axis in u32(0) ..< 3 {
				at := sum[axis] / (3 * PART_RUN) >> (16 - bits)
				for bit in 0 ..< bits {code |= (at >> bit & 1) << (3 * bit + axis)}
			}
			codes[t] = u16(code)
			cells[code + 1] += 1
		}
		for k in 1 ..< len(cells) {cells[k] += cells[k - 1]}
		for code, t in codes[:units] {
			to := cells[code] * 3 * PART_RUN
			cells[code] += 1
			copy(sorted[to:][:3 * PART_RUN], of[t * 3 * PART_RUN:][:3 * PART_RUN])
		}
		copy(of, sorted[:units * 3 * PART_RUN])
	}
	for &part, k in parts {
		low, high: [3]u16 = max(u16), 0
		for index in indices[k * 3 * abi.PART_TRIANGLES:min((k + 1) * 3 * abi.PART_TRIANGLES, len(indices))] {
			v := places[index]
			for a in 0 ..< 3 {low[a], high[a] = min(low[a], v.place[a], v.next[a]), max(high[a], v.place[a], v.next[a])}
		}
		part = {low, high}
	}
	return true
}

// The rows of the chains and the levels of a mesh, none of its levels there
// yet. False without memory, with nothing taken.
@(private)
geometry_register :: proc(r: ^Renderer, handle: u32, m: ^Mesh_Record) -> bool {
	s := &r.scene.geometry
	g := m.geometry
	chains, chains_ok := table_take(&s.chains, u32(len(g.chains)))
	if !chains_ok {return false}
	levels, levels_ok := table_take(&s.levels, u32(len(g.levels)))
	if !levels_ok || resize(&s.chain_states, len(s.chains.rows)) != nil || resize(&s.level_states, len(s.levels.rows)) != nil || resize(&s.cpu_wanted, len(s.chains.rows)) != nil {
		if levels_ok {table_release(&s.levels, levels, u32(len(g.levels)))}
		table_release(&s.chains, chains, u32(len(g.chains)))
		return false
	}
	m.chain_first, m.chain_count = chains, u32(len(g.chains))
	m.level_first, m.level_count = levels, u32(len(g.levels))
	flags := chain_flags(g.flags)
	for l, k in g.levels {
		s.levels.rows[levels + u32(k)] = {vertex_count = l.vertex_count, index_count = l.index_count, error = l.error, spread = l.spread, first_number = l.first_vertex}
		s.level_states[levels + u32(k)] = {}
	}
	// The coarsest levels of all its chains, a level of each at a time.
	root: [dynamic]u32
	root.allocator = context.temp_allocator
	for c in g.chains {append(&root, c.level_count - 2)}
	bytes: u32
	for c, k in g.chains {bytes += level_bytes(g, g.levels[c.first_level + root[k]])}
	for grown := true; grown; {
		grown = false
		for c, k in g.chains {
			if root[k] == 0 {continue}
			more := level_bytes(g, g.levels[c.first_level + root[k] - 1])
			if bytes + more > GEOMETRY_ROOT_BYTES {continue}
			bytes += more
			root[k] -= 1
			grown = true
		}
	}
	for c, k in g.chains {
		row := chains + u32(k)
		corner := Vec3{f32(c.corner.x), f32(c.corner.y), f32(c.corner.z)} * g.position_step
		s.chains.rows[row] = {
			corner = corner, span = g.position_step * asset.MESH_GRID,
			bounds_min = c.bounds_min, bounds_max = c.bounds_max,
			first_level = levels + c.first_level, level_count = c.level_count,
			uv = {c.uv_min.x, c.uv_min.y, c.uv_size.x, c.uv_size.y}, uv1 = {c.uv1_min.x, c.uv1_min.y, c.uv1_size.x, c.uv1_size.y},
			flags = flags, first_number = g.levels[c.first_level].first_vertex,
			detail = f32(c.level_count - 1),
		}
		s.chain_states[row] = {mesh = handle, chain = u32(k), finest = c.level_count - 1, root = root[k], wanted = WANTED_NONE}
		s.cpu_wanted[row] = WANTED_NONE
	}
	table_touch(&s.chains, chains, m.chain_count)
	table_touch(&s.levels, levels, m.level_count)
	return true
}

@(private)
geometry_unregister :: proc(r: ^Renderer, m: ^Mesh_Record) {
	s := &r.scene.geometry
	for row in m.level_first ..< m.level_first + m.level_count {level_free(s, row)}
	for row in m.chain_first ..< m.chain_first + m.chain_count {
		s.chain_states[row] = {mesh = GPU_NONE, wanted = WANTED_NONE}
		for k := len(s.arriving) - 1; k >= 0; k -= 1 {if s.arriving[k] == row {unordered_remove(&s.arriving, k)}}
	}
	for k := s.load_count - 1; k >= 0; k -= 1 {
		if s.loads[k].chain < m.chain_first || s.loads[k].chain >= m.chain_first + m.chain_count {continue}
		pool_release(&s.words, s.loads[k].words)
		pool_release(&s.indices, s.loads[k].units)
		s.load_count -= 1
		s.loads[k] = s.loads[s.load_count]
	}
	table_release(&s.levels, m.level_first, m.level_count)
	table_release(&s.chains, m.chain_first, m.chain_count)
}

@(private)
level_free :: proc(s: ^Geometry_State, row: u32) {
	state := &s.level_states[row]
	level := &s.levels.rows[row]
	s.parted -= 1 if level.parts != 0 else 0
	level.parts = 0
	pool_release(&s.words, state.words)
	pool_release(&s.indices, state.indices)
	state^ = {}
}

// Asks for a level of a chain, or the next coarser there is, as a copy of it does.
@(private)
chain_ask :: proc "contextless" (s: ^Geometry_State, row, level: u32) {
	if int(row) < len(s.cpu_wanted) {s.cpu_wanted[row] = min(s.cpu_wanted[row], level)}
}

// Whether what a mesh always has is there.
@(private)
mesh_resident :: proc "contextless" (s: ^Scene_State, m: ^Mesh_Record) -> bool {
	for row in m.chain_first ..< m.chain_first + m.chain_count {
		c := s.geometry.chain_states[row]
		if c.finest > c.root {return false}
	}
	return true
}

// The finest level of every chain of it is there.
@(private)
mesh_whole :: proc "contextless" (s: ^Scene_State, m: ^Mesh_Record) -> bool {
	for row in m.chain_first ..< m.chain_first + m.chain_count {if s.geometry.chain_states[row].finest > 0 {return false}}
	return true
}

// The levels a frame loads: at its start, before anything is recorded. What
// the last frame with this slot asked for is in its readback.
@(private)
geometry_update :: proc(r: ^Renderer, slot: int, dt: f32) {
	s := &r.scene.geometry
	if held := s.wanted_frame[slot]; held > 0 {
		if mapped := rhi.buffer_mapped(r.device, s.wanted_readback[slot]); mapped != nil {
			words := ([^]u32)(mapped)[:rhi.buffer_size(r.device, s.wanted_readback[slot]) / 4]
			for &state, row in s.chain_states {
				if row >= len(words) {break}
				state.wanted = words[row]
			}
		}
	}
	clear(&s.requests)
	s.pending = 0
	for &state, row in s.chain_states {
		if state.mesh == GPU_NONE {continue}
		wanted := min(state.wanted, s.cpu_wanted[row])
		s.cpu_wanted[row] = WANTED_NONE
		state.wanted = wanted
		if wanted <= state.finest {state.asked = r.frame + 1}
		target := min(wanted, state.root)
		if target >= state.finest {continue}
		m := &r.scene.meshes[state.mesh]
		c := m.geometry.chains[state.chain]
		// What it always has goes first, and all at once.
		priority := state.finest - target
		if state.finest > state.root {priority += 1000}
		bytes := level_bytes(m.geometry, m.geometry.levels[c.first_level + state.finest - 1])
		append(&s.requests, Level_Request{u32(row), priority, bytes})
	}
	slice.sort_by(s.requests[:], proc(a, b: Level_Request) -> bool {
		if a.priority != b.priority {return a.priority > b.priority}
		if a.bytes != b.bytes {return a.bytes < b.bytes}
		return a.chain < b.chain
	})
	budget := geometry_memory(r)
	s.short = false
	for request in s.requests {
		state := &s.chain_states[request.chain]
		needed := state.finest > state.root
		// All the levels of the root of a chain, then one at a time.
		for {
			loads, waits := level_load(r, request.chain, state.finest - 1 - loads_of(s, request.chain), budget, needed)
			if waits {s.pending += 1}
			if !loads {break}
			if state.finest - loads_of(s, request.chain) <= state.root || !needed {break}
		}
	}
	geometry_decode(r)
	// The detail of the chains that arrive.
	for k := len(s.arriving) - 1; k >= 0; k -= 1 {
		row := s.arriving[k]
		chain := &s.chains.rows[row]
		state := &s.chain_states[row]
		target := f32(state.finest)
		chain.detail = max(chain.detail - dt / GEOMETRY_ARRIVAL, target)
		table_touch(&s.chains, row, 1)
		if chain.detail > target {continue}
		state.arrives = false
		unordered_remove(&s.arriving, k)
	}
}

@(private = "file")
loads_of :: proc "contextless" (s: ^Geometry_State, chain: u32) -> (count: u32) {
	for load in s.loads[:s.load_count] {if load.chain == chain {count += 1}}
	return
}

// Takes the room of a level and queues it to load; waits: another frame
// does. One the memory of the levels has no room for neither loads nor waits,
// but one always needed passes it.
@(private = "file")
level_load :: proc(r: ^Renderer, chain_row, level: u32, budget: u64, needed: bool) -> (loads, waits: bool) {
	s := &r.scene.geometry
	if s.load_count >= GEOMETRY_LOADS {return false, true}
	state := s.chain_states[chain_row]
	m := &r.scene.meshes[state.mesh]
	g := m.geometry
	index := g.chains[state.chain].first_level + level
	l := g.levels[index]
	if s.load_bytes > 0 && s.load_bytes + l.block_bytes > GEOMETRY_FRAME_BYTES {return false, true}
	bytes := u64(level_bytes(g, l))
	if !needed && geometry_bytes(r) + bytes > budget && !geometry_evict(r, geometry_bytes(r) + bytes - budget) {
		s.short = true
		return false, false
	}
	words, words_ok := pool_take(r, &s.words, level_words(g, l))
	if !words_ok {return false, true}
	units, units_ok := pool_take(r, &s.indices, level_units(l))
	if !units_ok {
		pool_release(&s.words, {words, level_words(g, l)})
		return false, true
	}
	s.loads[s.load_count] = {
		chain = chain_row, level = m.level_first + index, mesh = state.mesh, at = s.load_bytes, bytes = l.block_bytes,
		words = {words, level_words(g, l)}, units = {units, level_units(l)},
	}
	s.load_count += 1
	s.load_bytes += (l.block_bytes + 15) &~ 15 + level_parts(l) * abi.PART_WORDS * 4
	return true, false
}

// Lets the finest levels nobody asked for go until `bytes` are free. False
// when there are not that many.
@(private = "file")
geometry_evict :: proc(r: ^Renderer, bytes: u64) -> bool {
	s := &r.scene.geometry
	freed: u64
	for &state, row in s.chain_states {
		if freed >= bytes {break}
		if state.mesh == GPU_NONE || state.finest >= state.root || state.wanted <= state.finest || state.asked + GEOMETRY_KEEP > r.frame || loads_of(s, u32(row)) > 0 {continue}
		m := &r.scene.meshes[state.mesh]
		if m.whole + GEOMETRY_KEEP > r.frame + 1 {continue}
		index := m.geometry.chains[state.chain].first_level + state.finest
		freed += u64(level_bytes(m.geometry, m.geometry.levels[index]))
		state.finest += 1
		chain := &s.chains.rows[row]
		chain.detail = max(chain.detail, f32(state.finest))
		table_touch(&s.chains, u32(row), 1)
		level_free(s, m.level_first + index)
	}
	return freed >= bytes
}

// The loads of a frame that has no memory to decode them give back their room.
@(private = "file")
loads_drop :: proc(s: ^Geometry_State) {
	for load in s.loads[:s.load_count] {
		pool_release(&s.words, load.words)
		pool_release(&s.indices, load.units)
	}
	s.load_count, s.load_bytes = 0, 0
}

@(private = "file")
geometry_decoders_destroy :: proc(r: ^Renderer) {
	s := &r.scene.geometry
	for &d in s.decoders {asset.stream_decoder_destroy(&d)}
	delete(s.decoders, r.allocator)
	s.decoders = nil
}

// The parts of a load, past its block in the scratch.
@(private = "file")
level_parts_of :: proc(s: ^Geometry_State, load: Level_Load, l: asset.Mesh_Level) -> [][2][3]u16 {
	return slice.reinterpret([][2][3]u16, s.scratch[load.at + (load.bytes + 15) &~ 15:][:level_parts(l) * abi.PART_WORDS * 4])
}

// Decodes the blocks of the loads into the scratch.
@(private = "file")
geometry_decode :: proc(r: ^Renderer) {
	s := &r.scene.geometry
	if s.load_count == 0 {return}
	if u32(len(s.scratch)) < s.load_bytes {
		delete(s.scratch, r.allocator)
		error: mem.Allocator_Error
		s.scratch, error = make([]u8, max(int(s.load_bytes), GEOMETRY_FRAME_BYTES), r.allocator)
		if error != nil {
			loads_drop(s)
			return
		}
	}
	if len(s.decoders) == 0 {
		workers := jobs.worker_count(s.jobs) if s.jobs != nil else 1
		error: mem.Allocator_Error
		s.decoders, error = make([]asset.Stream_Decoder, workers, r.allocator)
		if error != nil {
			loads_drop(s)
			return
		}
		for &d in s.decoders {
			if asset.stream_decoder_init(&d, r.allocator) != .None {
				geometry_decoders_destroy(r)
				loads_drop(s)
				return
			}
		}
	}
	run :: proc(r: ^Renderer, first, last: int, worker: int) {
		s := &r.scene.geometry
		for &load in s.loads[first:last] {
			m := &r.scene.meshes[load.mesh]
			out := s.scratch[load.at:][:load.bytes]
			load.ok = worker < len(s.decoders) && asset.mesh_level_block(m.geometry, int(load.level - m.level_first), out, &s.decoders[worker])
			l := m.geometry.levels[load.level - m.level_first]
			load.ok &&= parts_make(m.geometry, l, out, level_parts_of(s, load, l))
		}
	}
	if s.jobs != nil && jobs.worker_count(s.jobs) > 1 && s.load_count > 1 {
		jobs.parallel_for(s.jobs, jobs.OWNER, s.load_count, 1, run, r)
	} else {
		run(r, 0, s.load_count, jobs.OWNER)
	}
}

// Uploads what loaded, and the rows that say it is there, at the start of the
// list of a frame. What the transient memory has no room for waits.
@(private)
geometry_record :: proc(r: ^Renderer, cmd: ^rhi.Command_List) -> bool {
	s := &r.scene.geometry
	pool_record(r, cmd, &s.words)
	pool_record(r, cmd, &s.indices)
	for len(s.writes) > 0 {
		write := s.writes[0]
		if !upload_transient(r, cmd, write.bytes, s.words.buffer, u64(write.first) * 4) {return false}
		delete(write.bytes, r.allocator)
		ordered_remove(&s.writes, 0)
	}
	for load in s.loads[:s.load_count] {
		m := &r.scene.meshes[load.mesh]
		g := m.geometry
		l := g.levels[load.level - m.level_first]
		layout := asset.mesh_level_layout(g.flags, l.vertex_count, l.index_count)
		bytes := u64(load.words.count) * 4 + u64(load.units.count) * INDEX_UNIT * 2
		state := &s.chain_states[load.chain]
		chain := &s.chains.rows[load.chain]
		// A level goes after the one before it.
		follows := load.ok && chain.first_level + state.finest - 1 == load.level
		t := rhi.frame_alloc(r.device, bytes, 16) if follows else {}
		if t.ptr == nil {
			pool_release(&s.words, load.words)
			pool_release(&s.indices, load.units)
			continue
		}
		block := s.scratch[load.at:][:load.bytes]
		out := ([^]u8)(t.ptr)[:bytes]
		copy(out, block[:layout.indices])
		copy(out[layout.indices:], slice.to_bytes(level_parts_of(s, load, l)))
		indices := u64(load.words.count) * 4
		copy(out[indices:], block[layout.indices:layout.size])
		rhi.cmd_copy_buffer(cmd, t.buffer, t.offset, s.words.buffer, u64(load.words.first) * 4, indices)
		rhi.cmd_copy_buffer(cmd, t.buffer, t.offset + indices, s.indices.buffer, u64(load.units.first) * INDEX_UNIT * 2, u64(load.units.count) * INDEX_UNIT * 2)
		s.level_states[load.level] = {load.words, load.units}
		row := &s.levels.rows[load.level]
		row.word, row.first_index = load.words.first, load.units.first * INDEX_UNIT
		row.parts = load.words.first + u32(layout.indices) / 4 if level_parts(l) > 0 else 0
		s.parted += 1 if row.parts != 0 else 0
		table_touch(&s.levels, load.level, 1)
		appears := chain.detail >= f32(chain.level_count - 1)
		state.finest -= 1
		if appears && state.finest >= state.root {
			// It was nothing: it shows as it is.
			chain.detail = f32(state.finest) if state.finest == state.root else chain.detail
		} else if !state.arrives {
			state.arrives = true
			append(&s.arriving, load.chain)
		}
		table_touch(&s.chains, load.chain, 1)
	}
	s.load_count, s.load_bytes = 0, 0
	if !table_upload(r, cmd, &s.levels, "levels") || !table_upload(r, cmd, &s.chains, "chains") {return false}
	rows := u32(max(len(s.chains.rows), 1))
	if rows > s.wanted_rows {
		for b in s.wanted_readback {if b != 0 {rhi.buffer_destroy(r.device, b)}}
		if s.wanted_buffer != 0 {rhi.buffer_destroy(r.device, s.wanted_buffer)}
		s.wanted_rows = rows + rows / 2
		size := u64(s.wanted_rows) * 4
		s.wanted_buffer = rhi.buffer_create(r.device, {size = size, usage = {.Storage, .Transfer_Src, .Transfer_Dst}, name = "levels wanted"})
		for &b in s.wanted_readback {b = rhi.buffer_create(r.device, {size = size, usage = {.Transfer_Dst}, memory = .Readback, name = "levels wanted readback"})}
		s.wanted_frame = {}
	}
	if s.wanted_buffer == 0 {
		s.wanted_rows = 0
		set_error(r, "levels wanted: %s", rhi.device_error(r.device))
		return false
	}
	rhi.cmd_fill_buffer(cmd, s.wanted_buffer, 0, u64(s.wanted_rows) * 4, 0xff)
	return true
}

// What the views of the frame asked for goes back to the CPU.
@(private)
geometry_record_end :: proc(r: ^Renderer, cmd: ^rhi.Command_List, slot: int) {
	s := &r.scene.geometry
	if s.wanted_buffer == 0 || s.wanted_readback[slot] == 0 {return}
	rhi.cmd_copy_buffer(cmd, s.wanted_buffer, 0, s.wanted_readback[slot], 0, u64(s.wanted_rows) * 4)
	rhi.cmd_barrier_buffer(cmd, s.wanted_readback[slot], .Host_Read)
	s.wanted_frame[slot] = r.frame + 1
}

// What the geometry could not do, and how to avoid it; "" when nothing.
@(private)
geometry_problem :: proc(r: ^Renderer) -> string {
	s := &r.scene.geometry
	if !s.short {return ""}
	MB :: f64(1 << 20)
	return fmt.bprintf(s.problem[:], "the %.0f MB of the levels of the meshes are short of what the views ask for: meshes near the eye stay coarser. A larger geometry_memory, or a larger geometry_detail, avoids it", f64(geometry_memory(r)) / MB)
}

// Whether levels the views asked for are still on their way.
geometry_loading :: proc "contextless" (r: ^Renderer) -> bool {
	s := &r.scene.geometry
	return s.load_count > 0 || s.pending > 0 || len(s.arriving) > 0
}

// A copy of a geometry whose slices are of allocator: the renderer keeps the
// blocks of the levels of a mesh while it is registered.
@(private)
geometry_keep :: proc(g: asset.Mesh_Geometry, allocator: mem.Allocator) -> (kept: asset.Mesh_Geometry, ok: bool) {
	keep :: proc(data: []$T, allocator: mem.Allocator) -> (out: []T, ok: bool) {
		if len(data) == 0 {return nil, true}
		error: mem.Allocator_Error
		out, error = slice.clone(data, allocator)
		return out, error == nil
	}
	kept = g
	done: [8]bool
	kept.chains, done[0] = keep(g.chains, allocator)
	kept.levels, done[1] = keep(g.levels, allocator)
	kept.runs, done[2] = keep(g.runs, allocator)
	kept.level_data, done[3] = keep(g.level_data, allocator)
	kept.skin, done[4] = keep(g.skin, allocator)
	kept.next, done[5] = keep(g.next, allocator)
	kept.morphs, done[6] = keep(g.morphs, allocator)
	kept.morph_deltas, done[7] = keep(g.morph_deltas, allocator)
	for each in done {
		if !each {
			asset.mesh_geometry_delete(&kept, allocator)
			return {}, false
		}
	}
	return kept, true
}
