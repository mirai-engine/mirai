package mirai_render

import "core:fmt"
import "mirai:rhi"
import "mirai:render/abi"

// Material points (shaders/include/points.slang): where a pass needs a
// Surface program evaluated. A pass starts a batch (points_begin); its
// threads append the points they need and a head for what they resume;
// points_resolve counts and lists the points by program and runs the stage
// of each program in use over its own (surface_points__<program>.comp); the
// pass then resumes over the heads (points_resume), which may append points
// for another round. No other stage of the engine runs a program. The points
// of a program whose stage has no pipeline yet (pipeline_thread.odin) are
// read as the rows of their materials.

POINTS_START :: 1 << 16 // points the buffer holds at first; it grows to what a frame asked for
POINTS_MAX :: 1 << 21 // the most points it holds: past them a pass does without the programs
POINTS_PROGRAM_CAPACITY :: abi.POINTS_PROGRAM_CAPACITY
PROGRAM_ROWS_LAYERED :: abi.PROGRAM_ROWS_LAYERED
POINTS_PROGRAM_WORDS :: POINTS_PROGRAM_CAPACITY / 64
@(private) POINTS_HEADER :: abi.POINTS_HEADER
@(private) POINT_WORDS :: abi.POINT_WORDS
@(private) RECORD_WORDS :: abi.RECORD_WORDS
@(private) HEAD_WORDS :: abi.HEAD_WORDS
// Words of the header and indirect args buffer.
@(private) POINTS_WANTED :: abi.POINTS_WANTED
@(private) POINTS_ARGS :: abi.POINTS_ARGS
@(private) POINTS_HEAD_ARGS :: abi.POINTS_HEAD_ARGS
@(private) POINTS_ARGS_PREFIX :: abi.POINTS_ARGS_PREFIX
@(private) POINTS_ARGS_BINS :: abi.POINTS_ARGS_BINS

// Which subset of active opaque Surface programs a points batch may append.
Points_Scope :: enum u8 {
	All,  // every opaque/masked Surface program referenced by live instances or batches
	Gi,   // only those that override diffuse albedo, emission or transmission for GI probes
	Mask, // explicit per-program bitmask (e.g. a single terrain instance in ground_bake)
}

Material_Points :: struct {
	buffer:           rhi.Buffer,
	args:             rhi.Buffer, // indirect dispatch arguments, separate from buffer to avoid Draw_Indirect <-> Shader_Write stalls
	capacity:         u32, // points a batch holds at once
	programs:         u32, // bins: the largest Surface program id of the catalog, plus one
	wanted:           u32, // the most points a batch asked for since the marks were set (renderer_capacity_marks_set), read back: the buffer grows to it
	readback:         [rhi.MAX_FRAMES_IN_FLIGHT]rhi.Buffer,
	using stages:     Program_Computes, // of surface_points__<program>.comp
	started:          bool, // a batch started this frame: the next one keeps what it asked for
	frame_dispatches: u32, // surface_points program dispatches recorded in the last frame
}

// The pipelines of a compute stage of the engine compiled for each Surface
// program (<stem>__<program>.comp), by id, asked for when first needed.
Program_Computes :: struct {
	pipelines: [POINTS_PROGRAM_CAPACITY]rhi.Pipeline, // 0 until made, or when the shaders have no such stage
	codes:     [POINTS_PROGRAM_CAPACITY]^rhi.Shader_Code, // and the code it was made with
	asked:     [POINTS_PROGRAM_CAPACITY]bool,
}

// The buffer of the frame, as large as the frames before asked for. Without a
// Surface program in the catalog it is a header that takes no point.
@(private)
points_prepare :: proc(r: ^Renderer) -> bool {
	m := &r.points
	m.frame_dispatches = 0
	programs: u32
	for program in renderer_programs(r) {
		if program.domain == .Surface {programs = max(programs, program.id + 1)}
	}
	capacity: u32
	if programs > 0 {
		wanted := min(max(u32(POINTS_START), m.wanted), POINTS_MAX)
		capacity = m.capacity if wanted <= m.capacity else min(wanted + wanted / 2, POINTS_MAX)
	}
	if m.buffer != 0 && m.args != 0 && capacity == m.capacity && programs == m.programs {return true}
	if m.buffer != 0 {rhi.buffer_destroy(r.device, m.buffer)}
	if m.args != 0 {rhi.buffer_destroy(r.device, m.args)}
	words := u64(POINTS_HEADER) + 3 * u64(programs) + u64(capacity) * (POINT_WORDS + RECORD_WORDS + 1 + HEAD_WORDS)
	m.buffer = rhi.buffer_create(r.device, {size = words * size_of(u32), usage = {.Storage}, name = "material points"})
	m.args = rhi.buffer_create(r.device, {size = u64(POINTS_ARGS_BINS + 3 * max(programs, 1)) * size_of(u32), usage = {.Storage, .Indirect}, name = "material points args"})
	for &b in m.readback {
		if b == 0 {b = rhi.buffer_create(r.device, {size = size_of(u32), memory = .Readback, name = "material points readback"})}
	}
	m.capacity, m.programs = capacity, programs
	made := m.buffer != 0 && m.args != 0
	for b in m.readback {made &&= b != 0}
	if !made {
		set_error(r, "material points: %s", rhi.device_error(r.device))
		return false
	}
	// The header of a buffer no batch has started takes no point.
	header: [POINTS_HEADER]u32
	if !rhi.buffer_upload_slice(r.device, m.buffer, 0, header[:]) {
		set_error(r, "material points: %s", rhi.device_error(r.device))
		return false
	}
	return true
}

@(private)
points_destroy :: proc(r: ^Renderer) {
	m := &r.points
	points_pipelines_destroy(r)
	if m.buffer != 0 {rhi.buffer_destroy(r.device, m.buffer)}
	if m.args != 0 {rhi.buffer_destroy(r.device, m.args)}
	for b in m.readback {if b != 0 {rhi.buffer_destroy(r.device, b)}}
	m^ = {}
}

// With the GPU idle: when the shaders they were made from go.
@(private)
points_pipelines_destroy :: proc(r: ^Renderer) {
	program_computes_destroy(r, &r.points.stages)
	program_computes_destroy(r, &r.vertex_stages)
	for &table in r.raster_stages {program_computes_destroy(r, &table)}
}

@(private)
program_computes_destroy :: proc(r: ^Renderer, table: ^Program_Computes) {
	for &pipeline, id in table.pipelines {
		if pipeline != 0 {rhi.pipeline_destroy(r.device, pipeline)}
		pipeline, table.asked[id], table.codes[id] = 0, false, nil
	}
}

// With the GPU idle, before the renderer takes the stages of programs of
// another generation, next: the pipelines whose code is the same stay, under
// the id their program has there (moved, program_stages_publish).
@(private)
program_computes_publish :: proc(r: ^Renderer, table: ^Program_Computes, next: []rhi.Shader_Code, moved: []u32) {
	kept, error := new(Program_Computes, context.temp_allocator)
	if error != nil {program_computes_destroy(r, table); return}
	for pipeline, id in table.pipelines {
		if pipeline == 0 {continue}
		to := program_id_moved(moved, u32(id))
		if code := program_code_same(next, table.codes[id]); code != nil && to != 0 && int(to) < len(kept.pipelines) {
			kept.pipelines[to], kept.codes[to], kept.asked[to] = pipeline, code, true
			continue
		}
		rhi.pipeline_destroy(r.device, pipeline)
	}
	table^ = kept^
}

// The stage <stem>__<program>[_<variant>].comp of a Surface program, made
// with the constants of the table; 0 until it is made (pipeline_thread.odin),
// or when the shaders have none. early: as program_graphics.
@(private)
program_compute :: proc(r: ^Renderer, table: ^Program_Computes, program: Program, stem: string, early := false, variant := "", constants := rhi.Shader_Constants{}) -> rhi.Pipeline {
	if !table.asked[program.id] {
		table.asked[program.id] = true
		name: [192]u8
		if code := program_shader(r, program_compute_name(name[:], stem, program.name, variant)); code != nil {
			table.codes[program.id] = code
			table.asked[program.id] = pipeline_make(r, &table.pipelines[program.id], compute = {shader = code, constants = constants, name = code.name}, early = early)
		} else {
			program_missing(r, fmt.bprintf(name[:], "%s%s%s.comp", stem, "_" if variant != "" else "", variant), program.id)
		}
	} else if table.pipelines[program.id] == 0 && table.codes[program.id] != nil && !early {
		pipeline_asked(r, &table.pipelines[program.id], needed = true)
	}
	return table.pipelines[program.id]
}

// The name of the stage <stem>__<program>[_<variant>].comp, in buffer.
@(private)
program_compute_name :: proc(buffer: []u8, stem, program, variant: string) -> string {
	return fmt.bprintf(buffer, "%s__%s%s%s.comp", stem, program, "_" if variant != "" else "", variant)
}

// The stages of raster_vertices.comp of a Surface program with a function
// vertex (raster_vertices__<program>[_<variant>].comp): of the view and of the
// maps of the shadows, and the same with their constant cost, which count the
// cost of a frame.
Raster_Program :: enum u8 {View, Shadow, Cost, Shadow_Cost}

@(private)
RASTER_PROGRAM_VARIANTS :: [Raster_Program]string{.View = "", .Shadow = "shadow", .Cost = "", .Shadow_Cost = "shadow"}

// The stage of a program that places the vertices of the batches its
// function vertex moves (raster_vertices.comp); 0 until it is made.
@(private)
raster_program :: proc(r: ^Renderer, program: Program, stage: Raster_Program, early := false) -> rhi.Pipeline {
	variants := RASTER_PROGRAM_VARIANTS
	counts := rhi.Shader_Constants{RASTER_VERTICES_COMP_COST} if stage == .Cost || stage == .Shadow_Cost else {}
	return program_compute(r, &r.raster_stages[stage], program, "raster_vertices", early, variants[stage], counts)
}

// The stage of a Surface program over its points.
@(private)
points_pipeline :: proc(r: ^Renderer, program: Program, early := false) -> rhi.Pipeline {
	return program_compute(r, &r.points.stages, program, "surface_points", early)
}

@(private = "file")
points_scope_bits :: proc "contextless" (r: ^Renderer, scope: Points_Scope, mask: ^[POINTS_PROGRAM_WORDS]u64) -> (bits: ^[POINTS_PROGRAM_WORDS]u64, count: u32) {
	switch scope {
	case .All:  return &r.scene.active_opaque_programs, r.scene.active_opaque_count
	case .Gi:   return &r.scene.active_gi_programs, r.scene.active_gi_count
	case .Mask: return mask, program_mask_count(mask)
	}
	return nil, 0
}

// Whether a pass needs a points batch for the active programs in `scope`.
@(private)
points_needed :: proc(r: ^Renderer, scope: Points_Scope = .All, mask: ^[POINTS_PROGRAM_WORDS]u64 = nil) -> bool {
	if r.points.capacity == 0 {return false}
	_, count := points_scope_bits(r, scope, mask)
	return count > 0
}

// Binds the buffer where the passes find it.
@(private)
points_bind :: proc(p: ^Pass) {
	rhi.cmd_bind_buffer(p.cmd, SLOT_POINTS, p.r.points.buffer if p.r.points.buffer != 0 else p.r.dummy_buffer)
}

@(private)
points_dispatch :: proc(p: ^Pass, mode: u32, x: u32 = 1, indirect: bool = false, args_word: u64 = 0) {
	r, cmd := p.r, p.cmd
	m := &r.points
	Params :: struct {mode, capacity, programs, frame_start: u32}
	params := Params{mode = mode, capacity = m.capacity, programs = m.programs}
	if mode == 0 && !m.started {params.frame_start = 1}
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Points])
	set_params(cmd, &params)
	points_bind(p)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS9, m.args)
	if indirect {
		rhi.cmd_dispatch_indirect(cmd, m.args, args_word * size_of(u32))
	} else {
		rhi.cmd_dispatch(cmd, x, 1)
	}
}

// Starts the batch of a pass: its threads after it append their points and
// heads. False when the frame needs none for `scope`: the pass runs without rounds.
@(private)
points_begin :: proc(p: ^Pass, scope: Points_Scope = .All, mask: ^[POINTS_PROGRAM_WORDS]u64 = nil) -> bool {
	m := &p.r.points
	if !points_needed(p.r, scope, mask) {return false}
	points_dispatch(p, 0)
	m.started = true
	return true
}

// Evaluates the points appended since the last resolve, and readies the
// dispatch of a resume over the heads appended since. Only active programs in
// `scope` are considered; when at most one program is eligible its stage goes
// over the whole window without binning, and when no points were appended in a
// binned pass modes 2, 3 and 4 all execute zero GPU groups.
@(private)
points_resolve :: proc(p: ^Pass, scope: Points_Scope = .All, mask: ^[POINTS_PROGRAM_WORDS]u64 = nil) {
	r, cmd := p.r, p.cmd
	m := &r.points
	bits, scope_count := points_scope_bits(r, scope, mask)
	Entry :: struct {id: u32, pipeline: rhi.Pipeline}
	active: [POINTS_PROGRAM_CAPACITY]Entry
	active_count := 0
	if bits != nil && scope_count > 0 {
		for program in renderer_programs(r) {
			if program.domain != .Surface || program.id >= m.programs || !program_bit_has(bits, program.id) {continue}
			pipeline := points_pipeline(r, program)
			if pipeline == 0 {continue}
			active[active_count] = {program.id, pipeline}
			active_count += 1
		}
	}
	// When only one program is eligible in the scope, skip binning (modes 2-4)
	// and evaluate the whole window directly. If another unready program in the
	// scope may still have appended points, keep binning so each stage reads only
	// its own bin.
	whole := scope_count == 1 && active_count == 1
	points_dispatch(p, 1, groups(max(m.programs, 1), 64))
	if active_count == 0 {return}
	if !whole {
		points_dispatch(p, 2, indirect = true, args_word = 0)
		points_dispatch(p, 3, indirect = true, args_word = POINTS_ARGS_PREFIX)
		points_dispatch(p, 4, indirect = true, args_word = 0)
	}
	// Indirect args live in m.args so dispatching each program does not stall Draw_Indirect on m.buffer.
	points_bind(p)
	textures_feedback_bind(r, cmd)
	Params :: struct {program, whole, pad0, pad1: u32}
	for entry in active[:active_count] {
		rhi.cmd_bind_pipeline(cmd, entry.pipeline)
		params := Params{program = entry.id, whole = u32(whole)}
		set_params(cmd, &params)
		args := u64(0) if whole else u64(POINTS_ARGS_BINS + 3 * entry.id)
		rhi.cmd_dispatch_indirect(cmd, m.args, args * size_of(u32))
		m.frame_dispatches += 1
	}
}

// A dispatch of the pipeline bound over the heads of the round, a group of
// 32 threads or more (POINTS_HEAD_GROUP) for each 32 of them along x.
@(private)
points_resume :: proc(p: ^Pass) {
	points_bind(p)
	rhi.cmd_dispatch_indirect(p.cmd, p.r.points.args, 3 * size_of(u32))
}

// The rounds of a pass that started a batch (batch, from points_begin) and
// ran once: each evaluates what its threads appended and runs the pipeline
// again over the heads they left, with params.resume set.
@(private)
points_rounds :: proc(p: ^Pass, batch: bool, pipeline: rhi.Pipeline, params: ^$T, rounds: int, scope: Points_Scope = .All, mask: ^[POINTS_PROGRAM_WORDS]u64 = nil) {
	if !batch {return}
	params.resume = 1
	for _ in 0 ..< rounds {
		points_resolve(p, scope, mask)
		rhi.cmd_bind_pipeline(p.cmd, pipeline)
		set_params(p.cmd, params)
		points_resume(p)
	}
	params.resume = 0
}

// At the end of the frame: what its batches asked for, to grow the buffer.
@(private)
points_end :: proc(r: ^Renderer, cmd: ^rhi.Command_List, slot: int) {
	m := &r.points
	if m.buffer == 0 || !m.started {return}
	m.started = false
	rhi.cmd_copy_buffer(cmd, m.buffer, POINTS_WANTED * size_of(u32), m.readback[slot], 0, size_of(u32))
	rhi.cmd_barrier_buffer(cmd, m.readback[slot], .Host_Read)
}

@(private)
points_read :: proc(r: ^Renderer, slot: int) {
	m := &r.points
	if m.readback[slot] == 0 {return}
	if ptr := rhi.buffer_mapped(r.device, m.readback[slot]); ptr != nil {
		wanted := (cast(^u32)ptr)^
		if wanted > m.capacity {m.wanted = max(m.wanted, wanted)}
	}
}
