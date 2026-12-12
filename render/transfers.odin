package mirai_render

import "core:time"
import "mirai:std/base"

// A recording lends the renderer one span per host frame, across all its submissions.
// The caller can be a library that goes away before the recording is read.
Transfer_Event :: struct {
	kind:       Transfer_Kind,
	caller:     [48]u8 `mirai:"text"`,
	handle:     u32,
	serial:     u64, // upload serial or texture stamp
	bytes:      u64,
	frames:     u64,
	elapsed_ms: f32,
	prepare_ms: f32, // producer time, potentially concurrent with the frame
}

Transfer_Kind :: enum {
	Mesh, Mesh_Queued, Mesh_Ready, Mesh_Cancelled,
	Inputs, Prepared_Inputs, Inputs_Queued, Inputs_Ready, Blas,
	Texture, Levels_Queued, Levels_Ready, Levels_Cancelled,
	Growth, Queue_Full, Queue_Admitted,
}

Transfer_Report :: struct {
	geometry_bytes: u64, // includes deferred and BLAS input ranges
	deferred_bytes, levels_bytes: u64, // charged to the shared budget
	texture_bytes, write_bytes: u64, // initial levels and dynamic writes
	moved_bytes, retained_bytes: u64, // device copies of grown pools and retained mips
	growth_bytes, staging_growth: u64,
	committed_bytes: u64,
	geometry_copies, level_copies, moves, blases, input_triangles: int,
	texture_uploads, write_copies, retained_copies: int,
	events: []Transfer_Event,
	count, lost: int,
}

Transfer_Start :: struct {
	tick: time.Tick,
	frame: u64,
}

transfer_start :: proc(r: ^Renderer) -> Transfer_Start {return {time.tick_now(), r.frame}}

transfer_event :: proc(r: ^Renderer, kind: Transfer_Kind, handle: u32, bytes: u64,
	serial: u64 = 0, since: Transfer_Start = {}, caller := #caller_location, prepare_ms: f32 = 0) {
	t := r.transfers
	if t == nil {return}
	if t.count == len(t.events) {t.lost += 1;return}
	at := t.count
	t.count += 1
	e := &t.events[at]
	e^ = {kind = kind, handle = handle, bytes = bytes, serial = serial, prepare_ms = prepare_ms}
	base.text_set(e.caller[:], caller.procedure)
	if since.tick != {} {
		e.frames = r.frame - since.frame
		e.elapsed_ms = f32(time.duration_milliseconds(time.tick_since(since.tick)))
	}
}

@(private)
texture_uploaded :: proc(r: ^Renderer, handle: Texture_Handle, bytes: u64, caller := #caller_location) {
	if t := r.transfers; t != nil {
		t.texture_bytes += bytes
		t.texture_uploads += 1
		transfer_event(r, .Texture, u32(handle), bytes, caller = caller)
	}
}
