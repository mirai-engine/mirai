package mirai_render

import "core:hash"
import "core:math"
import "core:slice"
import "mirai:asset"
import "mirai:render/abi"
import "mirai:rhi"

// Residency of the levels of a texture by what the GPU samples. A texture
// whose levels its loader can read again (Texture_Data.source) is streamed: it
// holds the levels of its source from the one the frames sample. The passes
// that shade surfaces (the visibility pass, the glass layer, the probe rays, the
// material points of programs) and UI write, for each texture they sample, the finest
// minimum (texture_feedback in scene.slang), which comes back to the CPU as
// the page requests do. What a pass samples without reporting it (the image of
// the sky, the maps of a water) whoever binds it asks for by its level
// (texture_demand), every frame it does. A raster sample reports the level its footprint and
// bias read; a ray the level its cone at the hit reads; a program, every
// level. A texture asks for a finer level as soon as a frame reads it and
// lets one go only when TEXTURE_FEEDBACK_FRAMES frames read it
// TEXTURE_KEEP_LEVELS coarser; one no frame reads keeps the levels it has,
// and a frame that draws UI over a scene it leaves as it was (Frame_Desc.ui_only)
// counts as none of those frames, since it reads nothing of the scene;
// and while the pool of textures has no room those give levels up first
// (texture_targets). Its loader reads only the levels it lacks
// (texture_requests, texture_levels_queue); the levels it keeps are copied
// on the GPU, and fewer levels need no read (textures_shrink). Giving a range
// of levels is a transaction: a texture of its own replaces the entry, whose
// handle stays.

// Normal lower bound on the side of a streamed texture, in texels:
// what a load brings first (assets of a section). A .tex stores them so that
// they decode alone.
TEXTURE_TAIL :: asset.TEXTURE_TAIL
// log2(1.25): a level stays until the frames read it 1.25 times coarser.
TEXTURE_KEEP_LEVELS :: f32(0.32192809)
// Frames whose feedback a texture takes the coarsest level of before it lets
// levels go, and after which one no frame read is unseen.
TEXTURE_FEEDBACK_FRAMES :: 60
// Frames of which the resolve of each Surface program records what it samples one (textures_feedback_turn).
TEXTURE_FEEDBACK_TURNS :: 8
#assert(TEXTURE_FEEDBACK_FRAMES >= TEXTURE_FEEDBACK_TURNS, "a window holds a turn of every program")
TEXTURE_FEEDBACK_FIRST :: abi.TEXTURE_FEEDBACK_FIRST
TEXTURE_FEEDBACK_SLOT :: abi.TEXTURE_FEEDBACK_SLOT
TEXTURE_FEEDBACK_LOW :: f32(abi.TEXTURE_FEEDBACK_LOW)
TEXTURE_FEEDBACK_STEPS :: f32(abi.TEXTURE_FEEDBACK_STEPS)
// A texture no pass sampled in the frame.
TEXTURE_FEEDBACK_NONE :: max(u32)

// A texture whose levels follow what the GPU samples of it.
Texture_Stream :: struct {
	chain:  [rhi.MAX_TEXTURE_MIPS]u64, // bytes of the levels of its source from each one to its last
	size:   [2]u32,                    // of the level 0 of its source
	format: rhi.Format,
	levels: u8,   // its source has; 0: not streamed, it keeps the levels it was given
	top:    u8,   // the level of its source its first resident level is
	target: u8,   // the one it should have (texture_targets)
	shown:  bool, // a frame of the last TEXTURE_FEEDBACK_FRAMES sampled it
	width:  f32,  // log2 of the width of its source
	lod:    f32,  // the finest level of its source the frames sample
	window: f32,  // the finest level sampled in the frames of the window under way; max(f32): none
	missed: u32,  // read opportunities since the last request
	stamp:  u32,  // grows with each texture that takes its entry and each range of levels it gets
	pin_turn: u64, // Texture_Residency.pin_turn of its last texture_demand, zero if none
}

// A promotion needs the levels of the source in [level,held).
Texture_Request :: struct {
	handle: Texture_Handle,
	level:  int,
	held:   int, // first level already resident when the request was made
	stamp:  u32, // texture_levels_queue refuses a request whose texture changed since
}

Texture_Residency :: struct {
	streams:   [dynamic]Texture_Stream, // by handle - 1, as long as the textures of Texture_State
	stream_end: int, // one past the last texture whose mip can change, or zero
	retarget:  bool, // what the textures should have is chosen again before the next requests
	pending:   int,  // streamed textures whose levels are not their target
	reduced:   int,  // shown streamed textures held coarser than the frames sample by the pool
	minimum:   u64,  // fixed textures and normal streaming tails at the last retarget
	frames:    int,  // feedback of frames that sampled the scene taken in the window under way
	next:      int, // first upload to give rows in the next frame
	uploads:   [TEXTURE_UPLOADS]Texture_Upload,
	bc_scratch: rhi.Buffer,
	bc_order:  []u32, // the block order of a batch, made with bc_scratch: scattered here, then copied to upload memory
	// The buffer the passes write (TEXTURE_FEEDBACK_FIRST words, then one per
	// texture of room) and where each frame in flight copies it.
	feedback:  rhi.Buffer,
	room:      int,
	readbacks: [rhi.MAX_FRAMES_IN_FLIGHT]rhi.Buffer,
	written:   [rhi.MAX_FRAMES_IN_FLIGHT]int, // textures each readback holds; 0: none
	recording: bool, // the frame being recorded writes feedback
	whole:     bool, // and every program records it (textures_feedback_turn)
	covered:   bool, // and it draws UI alone over a scene it does not sample (feedback_covered)
	ui:        bool, // and it draws the UI of the screen or leaves it empty (feedback_screen_ui)
	pin_turn:  u64,  // those of them that say what UI shows: a capture without the UI of the screen is none
	ui_read:   bool, // the window under way took the feedback of one of them
	turn:      u64,  // frames that wrote feedback, the one being recorded among them
	scenes:    u64,  // those of them that sampled the scene: whose turn among the programs it is
	added:     bool, // a streamed texture came since the last frame that wrote feedback
	views:     u64,  // key of the views of the last frame that wrote feedback (feedback_views)
	changed:   u64,  // the turn of the last frame whose feedback other views or another texture wait for
	read:      u64,  // the turn of the last feedback taken
	read_from: [rhi.MAX_FRAMES_IN_FLIGHT]u64,
	read_covered: [rhi.MAX_FRAMES_IN_FLIGHT]bool, // Texture_Residency.covered of the frame of each readback
	read_ui:   [rhi.MAX_FRAMES_IN_FLIGHT]bool, // and its Texture_Residency.ui
}

TEXTURE_UPLOADS :: 8 // streamed textures that take their levels over frames at once

// A streamed texture that takes the levels a request asked for over frames
// (texture_levels_queue): the rows of those it did not hold go to the GPU in
// the list of the frame, those of all of them the part of UPLOAD_FRAME_BYTES
// textures_upload_budget gives; once all of them are there it copies the
// others from the texture it replaces and takes its entry of the table. The
// caller keeps the levels until texture_upload_pending says they went.
@(private)
Texture_Upload :: struct {
	request: Texture_Request,
	start:   Transfer_Start,
	bytes:   u64, // full replacement alongside the installed texture
	growth:  u64, // additional pool bytes when installed
	texture: rhi.Texture,
	levels:  [][]u8, // new levels; the others come from the texture it replaces
	planes:  []Texture_Plane_Mip,
	mip:     int,
	row:     u32, // of rows of blocks, or of texels, of its mip
	active:  bool,
	done:    bool, // its rows went in a frame: it takes its entry before the next (texture_uploads_install)
}

// Room in the feedback for `room` textures: a buffer and its readbacks of
// that size, made when the table grows (textures_room).
@(private)
textures_feedback_reserve :: proc(r: ^Renderer, room: int) -> bool {
	t := &r.textures.residency
	if r.device == nil || room <= t.room {return true}
	bytes := u64(TEXTURE_FEEDBACK_FIRST + room) * 4
	feedback := rhi.buffer_create(r.device, {size = bytes, usage = {.Storage}, name = "texture feedback"})
	if feedback == 0 {return false}
	readbacks: [rhi.MAX_FRAMES_IN_FLIGHT]rhi.Buffer
	for &readback in readbacks {
		readback = rhi.buffer_create(r.device, {size = u64(room) * 4, memory = .Readback, name = "texture feedback readback"})
		if readback != 0 {continue}
		rhi.buffer_destroy(r.device, feedback)
		for made in readbacks {if made != 0 {rhi.buffer_destroy(r.device, made)}}
		return false
	}
	textures_feedback_release(r)
	t.feedback, t.readbacks, t.room = feedback, readbacks, room
	return true
}

@(private)
textures_feedback_release :: proc(r: ^Renderer) {
	t := &r.textures.residency
	if r.device == nil {return}
	if t.feedback != 0 {rhi.buffer_destroy(r.device, t.feedback)}
	for readback in t.readbacks {if readback != 0 {rhi.buffer_destroy(r.device, readback)}}
	t.feedback, t.readbacks, t.room, t.written = 0, {}, 0, {}
}

// The feedback of a frame starts empty, before any pass samples a texture:
// its first word says how many textures the passes may write, none in a
// frame the window does not show (a preview of another world) unless it
// waits for its textures (Frame_Desc.streamed).
@(private)
textures_feedback_begin :: proc(r: ^Renderer, cmd: ^rhi.Command_List, frame: Frame_Desc) -> bool {
	t := &r.textures.residency
	if t.feedback == 0 {return true}
	room := min(t.stream_end, t.room)
	t.recording = (!frame.offscreen || frame.streamed) && room > 0
	count := [1]u32{u32(room) if t.recording else 0}
	if !upload_transient(r, cmd, count[:], t.feedback) {return false}
	if t.recording {
		rhi.cmd_fill_buffer(cmd, t.feedback, TEXTURE_FEEDBACK_FIRST * 4, u64(room) * 4, 0xff)
		textures_feedback_frame(t, frame, feedback_covered(r, frame))
	}
	rhi.cmd_barrier_buffer(cmd, t.feedback, .Shader_Write)
	return true
}

// Whether a frame draws UI alone over a scene it leaves as it was (a frame
// that only composes, or one something covers): the textures of the scene
// are still shown, though none of its passes reports them. A renderer of UI
// alone has no such scene: its frames are whole.
@(private)
feedback_covered :: proc "contextless" (r: ^Renderer, frame: Frame_Desc) -> bool {
	return frame.ui_only && !r.ui_only
}

// Whether a frame says which images the UI of the screen shows: one of the
// window always, a capture only when it draws that UI. The images a capture
// without it shows elsewhere (panels, meshes) count with those of the screen.
@(private = "file")
feedback_screen_ui :: proc "contextless" (frame: Frame_Desc) -> bool {
	if !frame.offscreen {return true}
	for layer in frame.ui {if len(layer.vertices) > 0 {return true}}
	return false
}

@(private)
textures_feedback_frame :: proc(t: ^Texture_Residency, frame: Frame_Desc, covered := false) {
	t.turn += 1
	t.whole = frame.offscreen || frame.ui_only
	t.covered = covered
	t.ui = feedback_screen_ui(frame)
	if t.ui || t.pin_turn == 0 {t.pin_turn += 1}
	if covered {
		// It gives no program its turn: the turns a change waits for come a frame later.
		if t.changed >= t.turn {t.changed += 1}
	} else {
		t.scenes += 1
	}
	views := feedback_views(frame)
	if views != t.views || t.added {
		wait := t.turn + (0 if t.whole else TEXTURE_FEEDBACK_TURNS - 1)
		t.changed = max(t.changed, wait) if covered else wait
	}
	// A capture samples every program, even midway through a window's rotation.
	if frame.offscreen {t.changed = min(t.changed, t.turn)}
	t.views, t.added = views, false
}

// A key of the cameras a frame sees the scene from: another one is another
// view whose feedback has not come back.
@(private = "file")
feedback_views :: proc(frame: Frame_Desc) -> u64 {
	frame := frame
	key := hash.fnv64a(([^]u8)(&frame.camera)[:size_of(Camera)])
	if frame.detail.on {key = hash.fnv64a(([^]u8)(&frame.detail.camera)[:size_of(Camera)], key)}
	for &view in frame.views {
		if view.disabled {continue}
		key = hash.fnv64a(([^]u8)(&view.camera)[:size_of(Camera)], key)
		key = hash.fnv64a(([^]u8)(&view.rect)[:size_of(view.rect)], key)
	}
	return key
}

// The feedback where the stages that report what they sample write it
// (MIRAI_TEXTURE_FEEDBACK in scene.slang).
@(private)
textures_feedback_bind :: proc(r: ^Renderer, cmd: ^rhi.Command_List) {
	rhi.cmd_bind_buffer(cmd, TEXTURE_FEEDBACK_SLOT, or_dummy(r, r.textures.residency.feedback),
	                    atomic = true)
}

// What the passes of the frame sampled goes back to the CPU.
@(private)
textures_feedback_end :: proc(r: ^Renderer, cmd: ^rhi.Command_List, slot: int) {
	t := &r.textures.residency
	if !t.recording {return}
	count := min(t.stream_end, t.room)
	rhi.cmd_barrier_buffer(cmd, t.feedback, .Transfer_Read)
	rhi.cmd_copy_buffer(cmd, t.feedback, TEXTURE_FEEDBACK_FIRST * 4, t.readbacks[slot], 0, u64(count) * 4)
	rhi.cmd_barrier_buffer(cmd, t.readbacks[slot], .Host_Read)
	t.written[slot], t.read_from[slot] = count, t.turn
	t.read_covered[slot], t.read_ui[slot] = t.covered, t.ui
}

// Whether the per-pixel resolve of a Surface program (0: of the rows without
// one) records what it samples in the frame being recorded: every program in
// a frame that waits for its textures, else each one frame of
// TEXTURE_FEEDBACK_TURNS that sample the scene, in turns by program; off its
// turn its pipeline is made without the recording.
@(private)
textures_feedback_turn :: proc(r: ^Renderer, program: u32) -> bool {
	t := &r.textures.residency
	return t.recording && (t.whole || (t.scenes + u64(program)) % TEXTURE_FEEDBACK_TURNS == 0)
}

// Takes what the frame that used slot last sampled of each texture.
@(private)
textures_feedback_read :: proc(r: ^Renderer, slot: int) {
	t := &r.textures.residency
	count := t.written[slot]
	if count == 0 || r.device == nil {return}
	t.written[slot] = 0
	mapped := rhi.buffer_mapped(r.device, t.readbacks[slot])
	if mapped == nil {return}
	window := texture_feedback_window(r)
	textures_feedback_take(t, ([^]u32)(mapped)[:count], t.read_covered[slot], t.read_ui[slot], window)
	t.read = t.read_from[slot]
}

// A probe may be the only reader of a fine mip. Give the reserved turns a
// sweep before evicting it, bounded for custom grids with tiny budgets.
@(private)
texture_feedback_window :: proc "contextless" (r: ^Renderer) -> int {
	g := &r.ddgi
	if !r.settings.gi_enabled || !g.valid {return TEXTURE_FEEDBACK_FRAMES}
	turns := ddgi_turn_budget(g.budget)
	return clamp(int((g.total + turns - 1) / turns), TEXTURE_FEEDBACK_FRAMES, 512)
}

// What one frame sampled of each texture, by handle - 1 (texture_feedback in
// scene.slang): log2 of the texels across the width of a texture a sample
// spans at the level it reads, less log2 of that width, in steps of
// 1/TEXTURE_FEEDBACK_STEPS from TEXTURE_FEEDBACK_LOW, or TEXTURE_FEEDBACK_NONE.
// A finer level is taken at once; the coarsest of a window of
// TEXTURE_FEEDBACK_FRAMES frames at its end, and a texture none of them
// sampled is unseen. covered: the frame drew UI alone over a scene it did not
// sample (feedback_covered): what it sampled is taken, and the window waits
// for the frames that sample the scene, so nothing of it goes unseen meanwhile.
// ui: the frame says what the UI of the screen shows (Texture_Residency.ui); a
// window without one says nothing of the images that UI shows.
textures_feedback_take :: proc(t: ^Texture_Residency, codes: []u32, covered := false, ui := true, window := TEXTURE_FEEDBACK_FRAMES) {
	t.ui_read ||= ui
	for code, index in codes[:min(len(codes), len(t.streams))] {
		stream := &t.streams[index]
		// The last frame did not demand it, even if another pass still samples it.
		if t.reduced > 0 && t.ui && stream.pin_turn != 0 && stream.pin_turn + 1 == t.pin_turn {t.retarget = true}
		if stream.levels == 0 || code == TEXTURE_FEEDBACK_NONE {continue}
		texture_sampled(t, stream, f32(code) / TEXTURE_FEEDBACK_STEPS + TEXTURE_FEEDBACK_LOW + stream.width)
	}
	if covered {return}
	t.frames += 1
	if t.frames < window {return}
	t.frames = 0
	for &stream in t.streams {
		if stream.levels == 0 {continue}
		seen := stream.window < max(f32)
		if !seen && !t.ui_read && texture_pinned(&stream, t.pin_turn) {continue}
		if seen != stream.shown || seen && stream.window != stream.lod {t.retarget = true}
		stream.shown = seen
		if seen {stream.lod = stream.window}
		stream.window = max(f32)
	}
	t.ui_read = false
}

// A frame samples a level of the source of a texture: a finer one is taken at once.
@(private = "file")
texture_sampled :: proc "contextless" (t: ^Texture_Residency, stream: ^Texture_Stream, lod: f32) {
	stream.window = min(stream.window, lod)
	if stream.shown && lod >= stream.lod {return}
	stream.shown, stream.lod = true, lod
	t.retarget = true
}

// The level of a texture_demand whose shader reports the one it samples.
TEXTURE_REPORTED :: max(u8)

// The frame, or between frames the next one, binds a texture: until one does
// not, it is the last to give its tail up. mip: the finest level of its source
// it samples, for a pass that reports none; it goes unseen as any other does,
// TEXTURE_FEEDBACK_FRAMES after the last demand.
texture_demand :: proc(r: ^Renderer, handle: Texture_Handle, mip := u8(0)) {
	t := &r.textures.residency
	index := int(handle) - 1
	if index < 0 || index >= len(t.streams) || t.streams[index].levels == 0 {return}
	stream := &t.streams[index]
	between := !t.recording || slice.contains(t.read_from[:], t.turn) // textures_feedback_end
	turn := t.pin_turn + u64(between)
	if stream.pin_turn == 0 || stream.pin_turn + 1 < turn {
		t.changed = max(t.changed, t.turn)
		if t.reduced > 0 && stream.shown {t.retarget = true}
	}
	stream.pin_turn = turn
	if mip != TEXTURE_REPORTED {texture_sampled(t, stream, f32(mip))}
}

@(private)
texture_pinned :: proc "contextless" (stream: ^Texture_Stream, turn: u64) -> bool {
	return stream.pin_turn != 0 && stream.pin_turn >= turn
}

// Looks again, between frames, at the levels each streamed texture should
// have, if what the frames sample or the pool changed since. The streamed
// textures whose levels are not their target, and one more while the
// feedback of a frame that saw other views or textures has not come back.
textures_update :: proc(r: ^Renderer) -> int {
	residency_refresh(r)
	t := &r.textures.residency
	if len(t.streams) == 0 {return 0}
	if t.retarget {
		t.retarget = false
		streams := t.streams[:r.textures.count]
		max_size := texture_limits(r).max_size
		streamed, tails: u64
		for &stream, index in streams {
			if stream.levels == 0 {continue}
			streamed += r.textures.stored[index]
			_, tail := texture_level_range(&stream, max_size)
			tails += stream.chain[tail]
		}
		fixed := r.textures.bytes - min(streamed, r.textures.bytes)
		t.minimum = fixed + tails
		room := max(u64)
		if pool, limited := texture_pool_room(r); limited {
			room = pool - min(fixed, pool)
		}
		t.reduced, t.pending = texture_targets(streams, max_size, room, t.pin_turn)
	}
	if t.pending > 0 && r.device != nil {textures_shrink(r)}
	return t.pending + int(textures_feedback_pending(r))
}

// Whether the feedback of a frame that saw other views or textures has not
// come back: what the textures should hold is not known yet, though none of
// them waits for levels.
textures_feedback_pending :: proc "contextless" (r: ^Renderer) -> bool {
	t := &r.textures.residency
	return t.read < t.changed || t.added
}

// Apply the least common mip bias that fits, first to unseen textures, then
// to sampled ones. Only when even normal tails overflow can a stream go past
// its tail. In that case what the frame demands gives up its tail last.
texture_targets :: proc(streams: []Texture_Stream, max_size: int, room: u64, pin_turn := max(u64)) -> (reduced, pending: int) {
	Class :: enum {Unseen, Shown, Pinned}
	Bias :: struct {
		levels: [Class]f32,
		emergency: bool,
		pin_turn: u64,
	}
	target :: proc(stream: ^Texture_Stream, max_size: int, bias: Bias) -> u8 {
		group := Class.Shown if stream.shown else Class.Unseen
		if bias.emergency && stream.shown && texture_pinned(stream, bias.pin_turn) {
			// Protect only the tail, even for a full-screen image.
			_, tail := texture_level_range(stream, max_size)
			return u8(min(tail + int(bias.levels[.Pinned]), int(stream.levels) - 1))
		}
		return texture_target(stream, max_size, bias.levels[group], bias.emergency)
	}
	total :: proc(streams: []Texture_Stream, max_size: int, bias: Bias) -> (bytes: u64) {
		for &stream in streams {
			if stream.levels > 0 {bytes += stream.chain[target(&stream, max_size, bias)]}
		}
		return
	}
	bias := Bias{pin_turn = pin_turn}
	if total(streams, max_size, bias) > room {
		MAX_BIAS :: f32(rhi.MAX_TEXTURE_MIPS + 2)
		tails := Bias{levels = {.Unseen = MAX_BIAS, .Shown = MAX_BIAS, .Pinned = 0}}
		bias.emergency = total(streams, max_size, tails) > room
		for group in Class {
			bias.levels[group] = MAX_BIAS
			if total(streams, max_size, bias) > room {continue}
			low, high := f32(0), MAX_BIAS
			for _ in 0 ..< 16 {
				middle := (low + high) * 0.5
				bias.levels[group] = middle
				if total(streams, max_size, bias) > room {low = middle} else {high = middle}
			}
			bias.levels[group] = high
			break
		}
	}
	for &stream in streams {
		if stream.levels == 0 {continue}
		stream.target = target(&stream, max_size, bias)
		if stream.target != stream.top {pending += 1}
		if stream.shown && (bias.levels[.Shown] > 0 || bias.emergency) &&
		   stream.target > texture_target(&stream, max_size, 0) {reduced += 1}
	}
	return
}

// The first level a streamed texture should have, with a bias of levels.
texture_target :: proc "contextless" (stream: ^Texture_Stream, max_size: int, bias: f32, emergency := false) -> u8 {
	first, last := texture_level_range(stream, max_size)
	if emergency {last = int(stream.levels) - 1}
	if !stream.shown {last = max(last, int(stream.top))}
	asked := clamp(stream.lod, -1, 64) if stream.shown else f32(stream.top)
	level := int(stream.top)
	if grow := int(math.floor(asked + bias)); grow < level {
		level = grow
	} else if shrink := int(math.floor(asked + bias - TEXTURE_KEEP_LEVELS)); shrink > level {
		level = shrink
	}
	return u8(clamp(level, first, last))
}

// The levels a streamed texture can start at: from the largest whose side
// max_size takes to the one of side TEXTURE_TAIL, or its last.
texture_level_range :: proc "contextless" (stream: ^Texture_Stream, max_size: int) -> (first, last: int) {
	if stream.levels == 0 {return}
	side := max(int(stream.size.x), int(stream.size.y))
	for first + 1 < int(stream.levels) && side >> uint(first) > max(max_size, 1) {first += 1}
	last = first
	for last + 1 < int(stream.levels) && side >> uint(last) > TEXTURE_TAIL {last += 1}
	return
}

@(private)
texture_growth :: proc "contextless" (stream: ^Texture_Stream, level: int) -> u64 {
	if level >= int(stream.top) {return 0}
	return stream.chain[level] - stream.chain[stream.top]
}

// One replacement can make progress even when the device reserve is exhausted.
@(private)
texture_fits :: proc "contextless" (room: Texture_Room, growth, bytes: u64) -> bool {
	return growth <= room.pool && (room.idle || bytes <= room.device)
}

// Read what the frame demands first. Within each class prefer the farthest from target,
// crediting one level per TEXTURE_UPLOADS missed opportunities.
// None while the textures take more than the pool, until the renderer
// gave levels up (textures_shrink). busy: textures whose levels are being
// read. Between frames, after textures_update.
texture_requests :: proc(r: ^Renderer, out: []Texture_Request, busy: []Texture_Handle) -> int {
	t := &r.textures.residency
	if t.pending == 0 || len(out) == 0 {return 0}
	room := texture_room(r)
	if len(busy) > 0 {room.idle = false}
	if room.pool == 0 {return 0}
	priority :: proc "contextless" (stream: ^Texture_Stream, pin_turn: u64) -> u64 {
		score := u32(stream.top - stream.target) + stream.missed / TEXTURE_UPLOADS
		return u64(texture_pinned(stream, pin_turn)) << 32 | u64(score)
	}
	count := 0
	each: for &stream, index in t.streams[:r.textures.count] {
		if stream.levels == 0 || stream.target >= stream.top {stream.missed = 0;continue}
		growth := texture_growth(&stream, int(stream.target))
		if !texture_fits(room, growth, stream.chain[stream.target]) {continue}
		handle := Texture_Handle(index + 1)
		for held in busy {if held == handle {continue each}}
		stream.missed = min(max(u32) - 1, stream.missed) + 1
		at := count
		score := priority(&stream, t.pin_turn)
		for at > 0 && priority(&t.streams[out[at - 1].handle - 1], t.pin_turn) < score {at -= 1}
		if at >= len(out) {continue}
		if count < len(out) {count += 1}
		copy(out[at + 1:count], out[at:count - 1])
		out[at] = {handle = handle, level = int(stream.target),
			held = int(stream.top), stamp = stream.stamp}
	}
	kept := 0
	for request in out[:count] {
		stream := &t.streams[request.handle - 1]
		growth, bytes := texture_growth(stream, request.level), stream.chain[request.level]
		if !texture_fits(room, growth, bytes) {continue}
		room.pool -= growth
		room.device -= min(room.device, bytes)
		room.idle = false
		stream.missed = 0
		out[kept] = request
		kept += 1
	}
	return kept
}

// The streamed textures that should hold fewer levels take them over the
// frames that follow from the levels they hold, on the GPU, as many at once
// as there is room for uploads: their loader reads nothing. Between frames,
// after textures_update.
@(private)
textures_shrink :: proc(r: ^Renderer) {
	t := &r.textures.residency
	for &stream, index in t.streams[:r.textures.count] {
		if stream.levels == 0 || stream.target <= stream.top {continue}
		request := Texture_Request{handle = Texture_Handle(index + 1), level = int(stream.target),
			held = int(stream.top), stamp = stream.stamp}
		if texture_levels_queue(r, request, {}) == .Busy && !texture_upload_room(r) {return}
	}
}

Texture_Levels_Result :: enum u8 {
	Set,
	Stale,    // the texture changed since the request: it was removed, replaced or given other levels
	Mismatch, // the data is not the levels of its source the request asked for
	Failed,   // the device did not take them: Renderer.error says why
	Busy,     // TEXTURE_UPLOADS textures take levels already: ask again later
}

// The texture with the levels of a request takes its entry of the table.
@(private = "file")
texture_levels_install :: proc(r: ^Renderer, request: Texture_Request, texture: rhi.Texture) -> Texture_Levels_Result {
	state := &r.textures
	index := int(request.handle) - 1
	if index < 0 || index >= state.count || state.textures[index] == 0 || state.residency.streams[index].stamp != request.stamp {
		rhi.texture_destroy(r.device, texture)
		return .Stale
	}
	stream := &state.residency.streams[index]
	if !rhi.texture_table_set(r.device, texture_entry(index), texture) {
		set_error(r, "texture levels: %s", rhi.device_error(r.device))
		rhi.texture_destroy(r.device, texture)
		return .Failed
	}
	rhi.texture_destroy(r.device, state.textures[index])
	bytes := stream.chain[request.level]
	state.textures[index] = texture
	state.bytes = state.bytes - state.stored[index] + bytes
	state.stored[index] = bytes
	was := stream.target != stream.top
	stream.top = u8(request.level)
	stream.stamp += 1
	state.residency.pending = max(state.residency.pending + int(stream.target != stream.top) - int(was), 0)
	return .Set
}

// Gives a streamed texture the levels of its source from the one a request
// asked for, over the frames that follow (texture_uploads_record): those
// data brings before the first it holds, which data begins with, and the
// others from the levels it holds, on the GPU. Set when they will go, and
// data is to stay as it is until texture_upload_pending is false.
texture_levels_queue :: proc(r: ^Renderer, request: Texture_Request, data: Texture_Data, caller := #caller_location) -> Texture_Levels_Result {
	render_zone(r, "texture reserve")
	t := &r.textures.residency
	slot := -1
	for &upload, i in t.uploads {
		if upload.active && upload.request.handle == request.handle {return .Busy}
		if !upload.active && slot < 0 {slot = i}
	}
	if slot < 0 {return .Busy}
	state := &r.textures
	index := int(request.handle) - 1
	if index < 0 || index >= state.count || state.textures[index] == 0 {return .Stale}
	stream := &t.streams[index]
	if stream.levels == 0 || stream.stamp != request.stamp || int(stream.top) != request.held {
		return .Stale
	}
	if request.level < 0 || request.level >= int(stream.levels) {return .Mismatch}
	fresh := max(request.held - request.level, 0)
	width, height := max(stream.size.x >> uint(request.level), 1), max(stream.size.y >> uint(request.level), 1)
	if fresh > 0 {
		if data.level != request.level || data.source != {int(stream.size.x), int(stream.size.y)} ||
			data.format != stream.format || len(data.levels) < fresh {return .Mismatch}
		if !data.fields {
			for level, mip in data.levels[:fresh] {
				row, rows := rhi.format_rows(stream.format, max(width >> uint(mip), 1),
					max(height >> uint(mip), 1))
				if u64(len(level)) != row * rows {return .Mismatch}
			}
		}
	}
	growth, bytes := texture_growth(stream, request.level), stream.chain[request.level]
	if !texture_fits(texture_room(r), growth, bytes) {return .Stale}
	texture: rhi.Texture
	if r.device != nil {
		texture = rhi.texture_create(r.device, {width = width, height = height,
			mip_levels = u32(int(stream.levels) - request.level), format = stream.format,
			usage = {.Sampled}, name = "streamed texture"})
		if texture == 0 {
			set_error(r, "texture levels: %s", rhi.device_error(r.device))
			return .Failed
		}
	}
	planes: []Texture_Plane_Mip
	if fresh > 0 && data.fields {
		ok: bool
		planes, ok = texture_plane_mips(r, texture_field_format(stream.format), width,
			height, data.levels[:fresh])
		if !ok || r.device != nil && !texture_bc_scratch(r) {
			set_error(r, "texture fields: invalid mip planes or no upload memory")
			texture_plane_mips_free(r, planes)
			if texture != 0 {rhi.texture_destroy(r.device, texture)}
			return .Failed
		}
	}
	t.uploads[slot] = {request = request, texture = texture, levels = data.levels[:fresh],
		planes = planes, active = true, bytes = bytes, growth = growth,
		start = transfer_start(r)}
	transfer_event(r, .Levels_Queued, u32(request.handle), bytes, u64(request.stamp), caller = caller)
	return .Set
}

// Whether texture_levels_queue has room for another texture now.
texture_upload_room :: proc(r: ^Renderer) -> bool {
	for upload in r.textures.residency.uploads {if !upload.active {return true}}
	return false
}

// The first of the levels of data a texture added over frames
// (texture_add_over_frames) gets at once: the largest of side TEXTURE_TAIL
// or less. 0 when no level is larger, or when its loader cannot read the
// levels again (no source): then it goes whole.
texture_tail_first :: proc "contextless" (data: Texture_Data) -> int {
	if !texture_streamable(data) {return 0}
	for level in 0 ..< len(data.levels) {
		if max(data.width >> uint(level), data.height >> uint(level)) <= TEXTURE_TAIL {return level}
	}
	return 0
}

// Adds a streamed texture with the levels of data from texture_tail_first
// on, at once, and gives it the larger ones over the frames that follow, as
// texture_levels_queue does: until every row of them went it is sampled with
// its small levels, never with a level half there. The levels are borrowed;
// first the largest ones the pool has no room for are left out of data.
// - Set: the larger levels go; data stays as it is while
//   texture_upload_pending(request).
// - Busy: TEXTURE_UPLOADS textures take levels already; nothing was added.
// - Mismatch: data has no larger level to give later; nothing was added.
// - Failed with no handle: the texture was not added (Renderer.error).
// Any other result with a handle leaves the texture with its small levels,
// which what the frames sample can widen.
texture_add_over_frames :: proc(r: ^Renderer, data: ^Texture_Data, name: string, caller := #caller_location) -> (handle: Texture_Handle, request: Texture_Request, result: Texture_Levels_Result) {
	if !texture_upload_room(r) {return 0, {}, .Busy}
	skip, _ := texture_pool_first(r, data^)
	if skip > 0 {
		remove_range(&data.levels, 0, skip)
		data.width, data.height, data.level = max(data.width >> uint(skip), 1), max(data.height >> uint(skip), 1), data.level + skip
	}
	now := texture_tail_first(data^)
	if now == 0 {return 0, {}, .Mismatch}
	w, h := max(data.width >> uint(now), 1), max(data.height >> uint(now), 1)
	small := Texture_Data{format = data.format, width = w, height = h,
		level = data.level + now, source = data.source, fields = data.fields}
	small.levels = make([dynamic][]u8, 0, len(data.levels) - now, context.temp_allocator)
	append(&small.levels, ..data.levels[now:])
	added: bool
	if handle, added = texture_add_data(r, small, name, caller = caller); !added {return 0, {}, .Failed}
	index := int(handle) - 1
	if index >= len(r.textures.residency.streams) {return handle, {}, .Stale}
	stream := &r.textures.residency.streams[index]
	request = {handle = handle, level = data.level, held = int(stream.top), stamp = stream.stamp}
	return handle, request, texture_levels_queue(r, request, data^, caller)
}

// Whether the levels of a request still go to the GPU, which reads them from
// the data texture_levels_queue was given.
texture_upload_pending :: proc(r: ^Renderer, request: Texture_Request) -> bool {
	for upload in r.textures.residency.uploads {if upload.active && upload.request == request {return true}}
	return false
}

// Drops the levels that still go: before what they are read from goes.
texture_uploads_cancel :: proc(r: ^Renderer) {
	for &upload in r.textures.residency.uploads {
		if upload.active {texture_upload_drop(r, &upload)}
	}
}

@(private)
texture_upload_drop :: proc(r: ^Renderer, upload: ^Texture_Upload) {
	transfer_event(r, .Levels_Cancelled, u32(upload.request.handle), 0, u64(upload.request.stamp), upload.start)
	if upload.texture != 0 {rhi.texture_destroy(r.device, upload.texture)}
	texture_plane_mips_free(r, upload.planes)
	upload^ = {}
	r.budget.frame = 0
}

// Rows of the levels that go, their part of UPLOAD_FRAME_BYTES
// (textures_upload_budget), through the ring of the frame into the list of
// the frame; once all of them went, the levels the texture holds past them
// are copied from the one it replaces, and it takes its entry of the table
// before the next frame. One whose request is stale goes.
@(private)
texture_uploads_record :: proc(r: ^Renderer, cmd: ^rhi.Command_List) {
	state := &r.textures
	share := textures_upload_budget(&r.scene)
	budget := share
	defer r.scene.uploads.textures_spent = share - budget
	first_slot := state.residency.next
	resume := false
	for i in 0..<TEXTURE_UPLOADS {
		slot := (first_slot + i) % TEXTURE_UPLOADS
		upload := &state.residency.uploads[slot]
		if !upload.active || upload.done {continue}
		index := int(upload.request.handle) - 1
		if index < 0 || index >= state.count || state.textures[index] == 0 || state.residency.streams[index].stamp != upload.request.stamp {
			texture_upload_drop(r, upload)
			continue
		}
		stream := &state.residency.streams[index]
		fresh := len(upload.levels)
		before := budget
		for upload.mip < fresh && budget > 0 {
			mip := upload.request.level + upload.mip
			width, height := max(stream.size.x >> uint(mip), 1), max(stream.size.y >> uint(mip), 1)
			row, rows := rhi.format_rows(stream.format, width, height)
			block := u32(4) if rhi.format_block_size(stream.format) > 0 else 1
			if budget < row {break}
			count := u32(min(u64(rows) - u64(upload.row), budget / row))
			bytes := u64(count) * row
			level := upload.levels[upload.mip]
			if len(upload.planes) > 0 {
				format := texture_field_format(stream.format)
				layout := asset.texture_field_layout(format)
				stride := asset.texture_block_bytes(format)
				columns := int(row) / stride
				planes := &upload.planes[upload.mip]
				fit, size := texture_bc_fit(&layout, planes, level, columns, int(upload.row),
					int(count), stride, budget)
				count = u32(fit)
				bytes = max(u64(count) * row, u64(size))
				if bytes > budget {break}
				ring := rhi.frame_alloc(r.device, u64(size), 16)
				if ring.ptr == nil {set_error(r, "texture upload ring exhausted");return}
				texture_bc_batch(&layout, planes, level, columns, int(upload.row),
					int(count), stride, ([^]u8)(ring.ptr)[:size], state.residency.bc_order)
				texture_bc_copy(r, cmd, ring, upload.texture, u32(upload.mip), width, height,
					upload.row, count, layout.modes > 0)
			} else {
				ring := rhi.frame_alloc(r.device, bytes, 16)
				if ring.ptr == nil {set_error(r, "texture upload ring exhausted");return}
				copy(([^]u8)(ring.ptr)[:bytes], level[u64(upload.row) * row:][:bytes])
				y := upload.row * block
				rhi.cmd_copy_buffer_to_texture(cmd, ring.buffer, ring.offset, upload.texture,
					u32(upload.mip), {0, y, width, min(count * block, height - y)})
			}
			if t := r.transfers; t != nil {t.levels_bytes += bytes;t.level_copies += 1}
			budget -= bytes
			upload.row += count
			if u64(upload.row) >= u64(rows) {upload.mip, upload.row = upload.mip + 1, 0}
		}
		if upload.mip < fresh {
			// Shorter rows may use the remainder without moving the next
			// turn past a texture that could not send even one row.
			if !resume {
				state.residency.next = slot if before == budget else (slot + 1) % TEXTURE_UPLOADS
				resume = true
			}
			continue
		}
		first := upload.request.level + fresh
		held := state.textures[index]
		if t := r.transfers; t != nil {t.retained_bytes += stream.chain[first];t.retained_copies += 1}
		rhi.cmd_copy_texture(cmd, held, upload.texture, u32(first - int(stream.top)), u32(fresh), u32(int(stream.levels) - first))
		rhi.cmd_barrier_texture(cmd, held, .Shader_Read)
		rhi.cmd_barrier_texture(cmd, upload.texture, .Shader_Read)
		upload.done = true
	}
}

// The textures whose levels all went take their entries of the table,
// between frames: the frame after them reads them.
@(private)
texture_uploads_install :: proc(r: ^Renderer) {
	for &upload in r.textures.residency.uploads {
		if !upload.active || !upload.done {continue}
		result := texture_levels_install(r, upload.request, upload.texture)
		transfer_event(r, .Levels_Ready if result == .Set else .Levels_Cancelled,
			u32(upload.request.handle), 0, u64(upload.request.stamp), upload.start)
		texture_plane_mips_free(r, upload.planes)
		upload = {}
		r.budget.frame = 0
	}
}

// The texture of a request keeps the levels it has from now on: its loader
// cannot read other levels of its source. Nothing when it changed since.
texture_stream_stop :: proc(r: ^Renderer, request: Texture_Request) {
	index := int(request.handle) - 1
	if index < 0 || index >= len(r.textures.residency.streams) || r.textures.residency.streams[index].stamp != request.stamp {return}
	texture_stream_forget(&r.textures, index)
}

@(private)
texture_streamable :: proc "contextless" (data: Texture_Data) -> bool {
	return data.source.x > 0 && data.source.y > 0 && data.layers <= 1 && !data.cube &&
	       data.level >= 0 && data.level <= rhi.MAX_TEXTURE_MIPS - len(data.levels) &&
	       data.level + len(data.levels) > 1
}

// The stream of a texture given data, of which it holds the levels from
// `dropped` on: none for one not streamed, as an array or a cube. What shows it is not known yet.
@(private)
texture_stream_set :: proc(stream: ^Texture_Stream, data: Texture_Data, dropped: int) {
	stream^ = {stamp = stream.stamp + 1}
	if !texture_streamable(data) {return}
	stream.size = {u32(data.source.x), u32(data.source.y)}
	stream.width = math.log2(f32(stream.size.x))
	stream.window = max(f32)
	stream.format = data.format
	stream.levels = u8(data.level + len(data.levels))
	stream.top = u8(data.level + dropped)
	stream.target = stream.top
	texture_chain(stream)
}

// The bytes of the levels of the source of a stream from each one on, in its format.
@(private)
texture_chain :: proc "contextless" (stream: ^Texture_Stream) {
	below: u64
	for level := int(stream.levels) - 1; level >= 0; level -= 1 {
		row, rows := rhi.format_rows(stream.format, max(stream.size.x >> uint(level), 1), max(stream.size.y >> uint(level), 1))
		below += row * rows
		stream.chain[level] = below
	}
}

// The entry of the table holds no streamed texture any more.
@(private)
texture_stream_forget :: proc "contextless" (state: ^Texture_State, index: int) {
	t := &state.residency
	if index < 0 || index >= len(t.streams) {return}
	stream := &t.streams[index]
	if stream.levels > 0 && stream.target != stream.top {t.pending = max(t.pending - 1, 0)}
	stream^ = {stamp = stream.stamp + 1}
	t.retarget = true
	if index + 1 != t.stream_end {return}
	for t.stream_end > 0 && t.streams[t.stream_end - 1].levels == 0 {t.stream_end -= 1}
	if t.stream_end == 0 {
		// No old view or pending readback can affect another mip choice.
		t.added, t.changed, t.written, t.frames = false, t.read, {}, 0
	}
}
