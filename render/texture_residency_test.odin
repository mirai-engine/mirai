package mirai_render

import "core:math"
import "core:math/rand"
import "core:testing"
import "mirai:rhi"

@(private = "file")
square_stream :: proc(side: u32, top: u8, lod: f32, shown := true) -> (stream: Texture_Stream) {
	stream.size, stream.format, stream.top, stream.target = {side, side}, .RGBA8_Unorm, top, top
	stream.width, stream.window = math.log2(f32(side)), max(f32)
	for s := side; ; s /= 2 {
		stream.levels += 1
		if s <= 1 {break}
	}
	texture_chain(&stream)
	stream.lod, stream.shown = lod, shown
	return
}

// A texture comes to the level the frames sample, at once when it needs more
// levels and only TEXTURE_KEEP_LEVELS past it when it needs fewer; between
// the largest max_size takes and the one of side TEXTURE_TAIL. One no frame
// samples keeps the levels it has.
@(test)
a_streamed_texture_follows_what_is_sampled_with_hysteresis_within_its_range :: proc(t: ^testing.T) {
	target :: proc(top: u8, lod: f32, max_size := 4096) -> u8 {
		stream := square_stream(1024, top, lod)
		return texture_target(&stream, max_size, 0)
	}
	testing.expect_value(t, target(0, 3.5), 3)
	testing.expect_value(t, target(3, 3.2), 3)
	testing.expect_value(t, target(3, 2.9), 2)
	testing.expect_value(t, target(2, 3.1), 2) // without the hysteresis it would be 3
	testing.expect_value(t, target(2, 3.4), 3)
	testing.expect_value(t, target(5, -8), 0)
	testing.expect_value(t, target(0, 20), 3) // 1024 >> 3 is TEXTURE_TAIL
	testing.expect_value(t, target(0, -8, 512), 1)
	unseen := square_stream(1024, 1, 9, shown = false)
	testing.expect_value(t, texture_target(&unseen, 4096, 0), 1)
	small := square_stream(64, 0, 9)
	first, last := texture_level_range(&small, 4096)
	testing.expect(t, first == 0 && last == 0, "a texture smaller than the tail keeps every level")
}

// While the levels the frames sample take more than the room of the pool,
// those no frame samples give levels up first, the same share of a level
// each; past their tails the others too, the coarser the farther.
@(test)
past_the_pool_what_no_frame_samples_gives_levels_up_first :: proc(t: ^testing.T) {
	streams := []Texture_Stream{square_stream(1024, 0, 1.5), square_stream(1024, 0, 0.5), square_stream(1024, 0, 0, shown = false)}
	whole := streams[0].chain[0]
	tail := streams[2].chain[3]
	// Room for the two sampled ones as they ask and the tail of the unseen one.
	room := streams[0].chain[1] + streams[1].chain[0] + tail
	reduced, pending := texture_targets(streams, 4096, room)
	testing.expect(t, streams[0].target == 1 && streams[1].target == 0 && streams[2].target == 3, "the unseen one alone gives levels up")
	testing.expect(t, reduced == 0 && pending == 2, "nothing sampled is held coarser")
	// Less room: the sampled ones take the same share of a level more.
	room = u64(f64(whole) * 1.1)
	reduced, pending = texture_targets(streams, 4096, room)
	total := streams[0].chain[streams[0].target] + streams[1].chain[streams[1].target] + streams[2].chain[streams[2].target]
	testing.expectf(t, total <= room, "%d bytes do not fit the room", total)
	testing.expectf(t, streams[0].target > streams[1].target && streams[2].target == 3, "targets %d, %d and %d", streams[0].target, streams[1].target, streams[2].target)
	testing.expect_value(t, reduced, 2)
	testing.expect_value(t, pending, 3)
	// With room, each keeps what is sampled, and the unseen one its levels.
	reduced, _ = texture_targets(streams, 4096, max(u64))
	testing.expect(t, reduced == 0 && streams[0].target == 1 && streams[1].target == 0 && streams[2].target == 0)
}

// What a frame samples of each texture (texture_feedback in scene.slang) is
// a level of its width: a finer one is taken at once, a coarser one at the
// end of the window of TEXTURE_FEEDBACK_FRAMES, and a texture no frame of a
// window sampled is unseen and keeps its levels. Codes out of range or
// random never give a level outside the texture.
@(test)
the_feedback_of_the_frames_sets_the_level_of_each_texture :: proc(t: ^testing.T) {
	residency: Texture_Residency
	defer delete(residency.streams)
	append(&residency.streams, square_stream(1024, 0, 0, shown = false), square_stream(1024, 0, 0, shown = false), Texture_Stream{})
	code :: proc(level: f32) -> u32 {return u32((level - TEXTURE_FEEDBACK_LOW) * TEXTURE_FEEDBACK_STEPS)}
	// The same feedback until the window under way ends.
	window :: proc(residency: ^Texture_Residency, codes: []u32) {
		for {
			textures_feedback_take(residency, codes)
			if residency.frames == 0 {break}
		}
	}
	// A texel across the width of a pixel at level 3 of 1024: log2(8 / 1024).
	at3 := code(3 - 10)
	textures_feedback_take(&residency, {at3, TEXTURE_FEEDBACK_NONE, at3})
	streams := residency.streams[:]
	testing.expect(t, streams[0].shown && abs(streams[0].lod - 3) < 1e-3 && residency.retarget, "the first frame that samples it gives its level")
	testing.expect(t, !streams[1].shown && !streams[2].shown, "nothing is asked of a texture no pass sampled, nor of one not streamed")
	residency.retarget = false
	// Coarser within the window: kept; finer: at once.
	textures_feedback_take(&residency, {code(5 - 10), TEXTURE_FEEDBACK_NONE})
	testing.expect(t, abs(streams[0].lod - 3) < 1e-3 && !residency.retarget)
	textures_feedback_take(&residency, {code(1 - 10)})
	testing.expect(t, abs(streams[0].lod - 1) < 1e-3 && residency.retarget)
	window(&residency, {code(4 - 10), code(6 - 10)})
	testing.expectf(t, abs(streams[0].lod - 1) < 1e-3, "the window that ends took a finer one: %v", streams[0].lod)
	testing.expect(t, streams[1].shown && abs(streams[1].lod - 6) < 1e-3, "the second one was sampled from the start of the window")
	window(&residency, {code(4 - 10), code(6 - 10)})
	testing.expectf(t, abs(streams[0].lod - 4) < 1e-3, "a window sampled coarser lets levels go: %v", streams[0].lod)
	window(&residency, {code(4 - 10), TEXTURE_FEEDBACK_NONE})
	testing.expect(t, !streams[1].shown && texture_target(&streams[1], 4096, 0) == streams[1].top, "a window that never sampled it leaves it unseen with its levels")
	// Every level for a program, and hostile codes.
	textures_feedback_take(&residency, {0, max(u32) - 1, 7, 1, 2, 3})
	testing.expect_value(t, texture_target(&streams[0], 4096, 0), 0)
	for _ in 0 ..< 3 * TEXTURE_FEEDBACK_FRAMES {
		codes: [2]u32
		for &c in codes {c = rand.uint32()}
		textures_feedback_take(&residency, codes[:])
		for &stream in streams[:2] {
			first, last := texture_level_range(&stream, 4096)
			level := int(texture_target(&stream, 4096, 0))
			testing.expectf(t, !math.is_nan(stream.lod) && level >= first && level <= last, "level %d of %v", level, stream.lod)
		}
	}
}

@(test)
ui_images_lead_texture_requests_only_while_drawn_and_within_the_pool :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	res := &r.textures.residency
	defer delete(res.streams)
	append(&res.streams, square_stream(2048, 4, 0), square_stream(256, 1, 0))
	for &stream in res.streams {stream.target = 0}
	r.textures.count, res.pending = 2, 2
	r.textures.bytes = res.streams[0].chain[4] + res.streams[1].chain[1]
	world, icon := texture_growth(&res.streams[0], 0), texture_growth(&res.streams[1], 0)
	res.recording, res.turn, res.pin_turn = true, 1, 1
	ui_feedback(r, {{material = UI_MATERIAL_IMAGE_BIT | texture_entry(1)}, {}, {}}, nil)
	r.settings.texture_pool_megabytes = 32
	for c in ([]struct {room: u64, limit: int, first: Texture_Handle, count: int}{
		{world + icon, 1, 2, 1}, {world + icon, 2, 2, 2}, {world, 2, 2, 1},
		{icon, 2, 2, 1}, {icon - 1, 2, 0, 0},
	}) {
		r.texture_view_bytes = (32 << 20) - r.textures.bytes - c.room
		res.streams[0].missed = max(u32)
		out: [2]Texture_Request
		count := texture_requests(r, out[:c.limit], nil)
		testing.expectf(t, count == c.count && out[0].handle == c.first, "%v got %v", c, out[:count])
	}
	res.pin_turn += 1
	r.texture_view_bytes = 0
	out: [1]Texture_Request
	testing.expect_value(t, texture_requests(r, out[:], nil), 1)
	testing.expect_value(t, out[0].handle, 1)
}

@(test)
animated_ui_waits_only_for_new_streams :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	res := &r.textures.residency
	defer delete(res.streams)
	for _ in 0 ..< 4 {append(&res.streams, square_stream(256, 0, 0))}
	r.textures.count, res.recording = len(res.streams), true
	r.programs = {loaded = true, programs = {{id = 1, domain = .Ui,
		parameters = {{kind = .Texture, offset = 4, components = 1}}}}}
	shapes := []Ui_Shape{
		{params = {transmute(f32)(texture_entry(1) | UI_MATERIAL_IMAGE_BIT), 3, 0, 0}},
		{stroke = {0, transmute(f32)(texture_entry(2) + 1), 0, 0}},
		{stroke = {transmute(f32)u32(1), 0, 0, 0}, params = {0, transmute(f32)texture_entry(3), 0, 0}},
	}
	icon := UI_MATERIAL_IMAGE_BIT | texture_entry(0)
	mask, program := UI_MATERIAL_SHAPE_BIT, UI_MATERIAL_PROGRAM_BIT | 1
	parameter := UI_MATERIAL_PROGRAM_BIT | 2
	vertices: [9]Ui_Vertex
	frame := Frame_Desc{offscreen = true, streamed = true,
		ui = {{vertices = vertices[:], shapes = shapes}}}
	// A settled camera. Each readback arrives two turns after submission.
	textures_feedback_frame(res, frame)
	res.read = res.turn
	for c in ([]struct {materials: [3]u32, pending: int}{
		{{icon, mask, icon}, 1}, {{mask, icon, mask}, 1}, {{icon, mask, 0}, 0},
		{{program, icon, mask}, 1}, {{mask, icon, program}, 1}, {{program, mask, icon}, 0},
		{{parameter, icon, 0}, 1}, {{icon, parameter, 0}, 1}, {{icon, parameter, 0}, 0},
		{{icon, 0, 0}, 0}, {{icon, UI_MATERIAL_SHAPE_BIT | 99, 0}, 0},
		{{mask, icon, 0}, 1},
	}) {
		frame.ui[0].revision += 1
		for material, i in c.materials {vertices[i * 3].material = material}
		textures_feedback_frame(res, frame)
		ui_feedback(r, frame.ui[0].vertices, frame.ui[0].shapes)
		res.read = max(res.read, res.turn - 2)
		testing.expect_value(t, textures_update(r), c.pending)
	}
}

// Frames that draw UI alone over a still scene (those an editor composes while
// its UI animates) sample nothing of the scene: its textures stay shown with
// their levels however long that lasts, even past the pool, while an image the
// UI shows meanwhile is promoted at once, and the programs keep their turns.
@(test)
ui_frames_over_a_still_scene_keep_its_textures_and_promote_what_the_ui_shows :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	res := &r.textures.residency
	defer delete(res.streams)
	// A texture of the scene at its finest level, an image no frame showed yet, at its
	// tail, and a texture nothing samples.
	append(&res.streams, square_stream(1024, 0, 0), square_stream(1024, 3, 0, shown = false), square_stream(1024, 0, 0, shown = false))
	r.textures.count = len(res.streams)
	code :: proc(level: f32) -> u32 {return u32((level - TEXTURE_FEEDBACK_LOW) * TEXTURE_FEEDBACK_STEPS)}
	scene, icon, idle := &res.streams[0], &res.streams[1], &res.streams[2]
	// The pool holds what the frames sample and a tail more: what is unseen gives levels up.
	room := scene.chain[0] + icon.chain[1] + idle.chain[3]
	composed := Frame_Desc{ui_only = true}
	testing.expect(t, feedback_covered(r, composed) && !feedback_covered(r, {}))
	r.ui_only = true
	testing.expect(t, !feedback_covered(r, composed), "a renderer of UI alone has no scene its frames leave out")
	r.ui_only = false
	textures_feedback_frame(res, {})
	textures_feedback_take(res, {code(0 - 10), TEXTURE_FEEDBACK_NONE}, res.covered)
	for frame in 0 ..< 2 * TEXTURE_FEEDBACK_FRAMES {
		textures_feedback_frame(res, composed, feedback_covered(r, composed))
		// Halfway the UI shows the image, two levels finer than it holds.
		shown := frame >= TEXTURE_FEEDBACK_FRAMES
		textures_feedback_take(res, {TEXTURE_FEEDBACK_NONE, code(1 - 10) if shown else TEXTURE_FEEDBACK_NONE}, res.covered)
		texture_targets(res.streams[:], 4096, room)
		if !testing.expectf(t, scene.shown && scene.target == 0, "frame %d: the texture of the scene went to level %d, shown %v", frame, scene.target, scene.shown) {return}
		testing.expect_value(t, icon.shown, shown)
	}
	testing.expect_value(t, res.frames, 1)
	testing.expect(t, icon.target == 1 && abs(icon.lod - 1) < 1e-3, "the image the UI shows asks for the level it is sampled at")
	testing.expect_value(t, idle.target, 3)
	// Frames that draw the scene without sampling it end windows, and it goes unseen.
	for _ in 0 ..< 2 * TEXTURE_FEEDBACK_FRAMES {
		textures_feedback_frame(res, {})
		textures_feedback_take(res, {TEXTURE_FEEDBACK_NONE, code(1 - 10)}, res.covered)
	}
	texture_targets(res.streams[:], 4096, room)
	testing.expect(t, !scene.shown && scene.target > 0 && icon.shown && icon.target == 1)
	// Each program has its turn within TEXTURE_FEEDBACK_TURNS frames of the scene, whatever
	// frames of UI alone come between them.
	for gap in 1 ..= TEXTURE_FEEDBACK_TURNS {
		turns: [TEXTURE_FEEDBACK_TURNS]int
		res.recording = true
		for at in 0 ..< TEXTURE_FEEDBACK_TURNS * (gap + 1) {
			covered := at % (gap + 1) != 0
			textures_feedback_frame(res, composed if covered else Frame_Desc{}, covered)
			if covered {continue}
			for &turn, program in turns {turn += int(textures_feedback_turn(r, u32(program)))}
		}
		for turn, program in turns {testing.expectf(t, turn == 1, "program %d recorded %d times with %d frames of UI between", program, turn, gap)}
	}
}

// Only textures that need more levels are read, the farthest from their
// target first, none while the textures take more than the pool; those being
// read are left out. One that needs fewer gives them up alone.
@(test)
texture_requests_put_what_is_most_blurred_first :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	resize(&r.textures.residency.streams, 3)
	defer delete(r.textures.residency.streams)
	streams := r.textures.residency.streams
	streams[0] = square_stream(1024, 0, 0);streams[0].target = 3
	streams[1] = square_stream(1024, 5, 0);streams[1].target = 2
	streams[2] = square_stream(1024, 4, 0);streams[2].target = 3
	r.textures.count, r.textures.residency.pending = 3, 3
	out: [4]Texture_Request
	count := texture_requests(r, out[:], nil)
	testing.expect(t, count == 2 && out[0].handle == 2 && out[1].handle == 3, "what grows, the most first; not what shrinks")
	testing.expect(t, out[0].level == 2 && out[0].stamp == streams[1].stamp)
	count = texture_requests(r, out[:1], {2})
	testing.expect(t, count == 1 && out[0].handle == 3, "what is being read is left out")
	// Even a continuous stream three levels behind leaves a turn for one level.
	progress := false
	for _ in 0..<3 * TEXTURE_UPLOADS {
		testing.expect_value(t, texture_requests(r, out[:1], nil), 1)
		progress ||= out[0].handle == 3
	}
	testing.expect(t, progress)
	r.settings.texture_pool_megabytes, r.textures.bytes = 1, 2 << 20
	testing.expect_value(t, texture_requests(r, out[:], nil), 0)
}

// A request is answered only while the texture is the one it asked about.
@(test)
a_stream_forgets_its_texture_with_a_new_stamp :: proc(t: ^testing.T) {
	state: Texture_State
	resize(&state.residency.streams, 2)
	defer delete(state.residency.streams)
	data := Texture_Data{format = .RGBA8_Unorm, width = 256, height = 256, level = 2, source = {1024, 1024}}
	for _ in 0 ..< 9 {append(&data.levels, nil)}
	defer delete(data.levels)
	texture_stream_set(&state.residency.streams[0], data, 1)
	stream := state.residency.streams[0]
	testing.expect(t, stream.levels == 11 && stream.top == 3 && stream.target == 3, "levels of the source, and the first it holds")
	testing.expect(t, !stream.shown && stream.window == max(f32), "no frame sampled it yet")
	row, rows := rhi.format_rows(.RGBA8_Unorm, 1024, 1024)
	testing.expect_value(t, stream.chain[0] - stream.chain[1], row * rows)
	stamp := stream.stamp
	texture_stream_forget(&state, 0)
	testing.expect(t, state.residency.streams[0].levels == 0 && state.residency.streams[0].stamp == stamp + 1)
	testing.expect(t, state.residency.retarget)
}

@(test)
texture_budget_reclaims_only_installed_bytes_and_leaves_space_for_replacements :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	for c in ([]struct {
		used, budget, held, views, pool, room: u64,
		limited, tight: bool,
	}{
		{0, 0, 0, 0, 0, 0, false, false},
		{0, 0, 0, 100, 1024, 924, true, false},
		{5000, 8192, 128, 100, 1024, 924, true, false},
		{7500, 8192, 1024, 100, 1024, 692, true, true},
		{7500, 8192, 1024, 100, 0, 692, true, true},
		{8200, 8192, 100, 0, 1024, 0, true, true},
		{1900, 2048, 200, 0, 0, 92, true, true},
	}) {
		r.budget = {}
		r.textures.bytes, r.texture_view_bytes = c.held << 20, c.views << 20
		r.settings.texture_pool_megabytes = u32(c.pool)
		residency_budget(r, c.used << 20, c.budget << 20)
		bytes, limited := texture_pool_room(r)
		testing.expectf(t, bytes == c.room << 20 && limited == c.limited && r.budget.tight == c.tight,
			"budget %v, got %d bytes, limited %v, tight %v", c, bytes, limited, r.budget.tight)
	}
	r.textures.residency.retarget = false
	residency_budget(r, 1880 << 20, 2048 << 20)
	testing.expect(t, !r.textures.residency.retarget && r.budget.tight)
	residency_budget(r, 1700 << 20, 2048 << 20)
	testing.expect(t, r.textures.residency.retarget && !r.budget.tight)
}

@(test)
only_streams_can_drop_below_64_texels_when_the_pool_is_full :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	r.budget = {limited = true}
	pixels := make([]u8, 256 * 256 * 4)
	defer delete(pixels)
	for c in ([]struct {
		side: int,
		source: [2]int,
		layers: int,
		cube: bool,
		level, kept: int,
	}{
		{256, {}, 1, false, 0, 64},
		{96, {}, 1, false, 0, 96},
		{32, {}, 1, false, 0, 32},
		{256, {256, 256}, 2, false, 0, 64},
		{256, {256, 256}, 1, true, 0, 64},
		{256, {256, 256}, 1, false, rhi.MAX_TEXTURE_MIPS, 64},
		{256, {256, 256}, 1, false, 0, 1},
	}) {
		data := Texture_Data{width = c.side, height = c.side, format = .RGBA8_Unorm,
			source = c.source, cube = c.cube, layers = c.layers, level = c.level}
		defer delete(data.levels)
		for side := c.side; side > 0; side /= 2 {append(&data.levels, pixels[:side * side * 4])}
		first, bytes := texture_pool_first(r, data)
		testing.expect_value(t, c.side >> uint(first), c.kept)
		stream: Texture_Stream
		texture_stream_set(&stream, data, first)
		testing.expect_value(t, stream.levels > 0, c.kept == 1)
		if stream.levels > 0 {testing.expect_value(t, bytes, stream.chain[stream.top])}
	}
}

@(test)
fixed_textures_can_use_streamed_mips_within_device_headroom :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	r.settings.texture_pool_megabytes = 2
	stream := square_stream(1024, 1, 1)
	held, copy_bytes := stream.chain[stream.top], stream.chain[stream.top + 1]
	r.textures.bytes = held
	r.textures.count = 1
	append(&r.textures.residency.streams, stream)
	defer delete(r.textures.residency.streams)

	data := Texture_Data{width = 256, height = 256, format = .RGBA8_Unorm}
	pixels := make([]u8, 256 * 256 * 4)
	defer delete(pixels)
	defer delete(data.levels)
	for side := data.width; side > 0; side /= 2 {append(&data.levels, pixels[:side * side * 4])}
	full, half := stream.chain[2], stream.chain[3]
	for c in ([]struct {
		streamed, limited: bool,
		pool, replacement, pending: u64,
		first: int,
	}{
		{true,  false, held, 0, 0, 0},
		{false, false, held, 0, 0, 2},
		{true,  true,  held, copy_bytes + full, 0, 0},
		{true,  true,  held, copy_bytes + full, full - half, 1},
		{true,  true,  held, 0, 0, 2},
		// Free pool bytes and credit share the same device headroom.
		{true,  true,  held + half, copy_bytes + full - 1, 0, 1},
		// Fixed loads must leave the stream its 128-texel tail.
		{true,  false, full + half, 0, 0, 0},
		{true,  false, full + half - 1, 0, 0, 1},
		{true,  false, full, 0, 0, 1},
	}) {
		r.textures.residency.streams[0] = stream if c.streamed else Texture_Stream{}
		r.texture_view_bytes = (2 << 20) - c.pool
		r.budget = {limited = c.limited, textures = 2 << 20, replacement = c.replacement}
		r.textures.residency.uploads[0] = {active = c.pending > 0, bytes = c.pending}
		first, bytes := texture_pool_first(r, data)
		testing.expectf(t, first == c.first && bytes == stream.chain[2 + c.first],
			"%v kept level %d (%d bytes)", c, first, bytes)
	}
}

@(test)
the_device_reserve_keeps_texture_tails_within_replacement_headroom :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	r.textures.bytes = 100 << 20
	r.textures.residency.minimum = 36 << 20
	for c in ([]struct {other, want: u64}{
		{1792, 36}, // the soft pool is empty, but the tails still fit
		{1900, 20}, // leave half the reserve untouched
		{1920, 0},
		{1880, 36}, // recovery does not wait for a 64 MiB increase
	}) {
		residency_budget(r, (c.other << 20) + r.textures.bytes, 2048 << 20)
		room, _ := texture_pool_room(r)
		testing.expect_value(t, room, c.want << 20)
	}
	r.settings.texture_pool_megabytes = 16
	room, _ := texture_pool_room(r)
	testing.expect_value(t, room, 16 << 20)
}

@(test)
when_tails_overflow_the_current_ui_gives_up_its_tail_last :: proc(t: ^testing.T) {
	streams := []Texture_Stream{
		square_stream(1024, 0, -1), square_stream(128, 0, 0), square_stream(128, 0, 0),
	}
	streams[1].pin_turn, streams[2].pin_turn = 2, 1
	room := streams[1].chain[0] + 2 * streams[0].chain[5]
	reduced, pending := texture_targets(streams, 4096, room, 2)
	testing.expect_value(t, streams[1].target, 0)
	testing.expect(t, streams[0].target > 3 && streams[2].target > 0)
	testing.expect(t, reduced == 2 && pending == 2)
	texture_targets(streams, 4096, 12, 2)
	for stream in streams {testing.expect_value(t, stream.target, stream.levels - 1)}
}

// What a pass samples without reporting it (the image of the sky, a map of a water) stays whole while every
// frame demands it, though the pool has no room for what no frame samples, and gives its levels up once none does.
@(test)
a_demanded_texture_comes_back_from_its_last_level_until_no_frame_demands_it :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	res := &r.textures.residency
	defer delete(res.streams)
	unseen := square_stream(1024, 0, 0, shown = false)
	append(&res.streams, unseen, unseen)
	stranded := &res.streams[0]
	stranded.top = stranded.levels - 1
	r.textures.count = len(res.streams)
	room := stranded.chain[0] + stranded.chain[3] // whole, and the tail of the other
	none := []u32{TEXTURE_FEEDBACK_NONE, TEXTURE_FEEDBACK_NONE}
	frame :: proc(r: ^Renderer, none: []u32, demanded, between: bool) {
		res := &r.textures.residency
		if demanded && between {texture_demand(r, 1)}
		textures_feedback_frame(res, {})
		res.recording = true
		if demanded && !between {texture_demand(r, 1)}
		res.read_from[0] = res.turn
		textures_feedback_take(res, none)
	}
	texture_targets(res.streams[:], 4096, room, res.pin_turn)
	testing.expect(t, stranded.target == stranded.top, "nothing asks for the levels of one no frame samples")
	// By a step before the frame or by a pass of it.
	for between in ([]bool{true, false}) {
		stranded.top = stranded.levels - 1
		for _ in 0 ..< 2 * TEXTURE_FEEDBACK_FRAMES {
			frame(r, none, true, between)
			texture_targets(res.streams[:], 4096, room, res.pin_turn)
			testing.expect_value(t, renderer_texture_inspect(r, 1), Texture_Inspect{11, 10, 0, true, true})
		}
		stranded.top = 0
		testing.expect_value(t, res.streams[1].target, 3)
		frame(r, none, false, between)
		testing.expect_value(t, renderer_texture_inspect(r, 1), Texture_Inspect{11, 0, 0, true, false}) // unpinned at once
		for _ in 0 ..< 2 * TEXTURE_FEEDBACK_FRAMES {frame(r, none, false, between)}
		texture_targets(res.streams[:], 4096, room / 2, res.pin_turn)
		testing.expect(t, !stranded.shown && stranded.target > 0)
	}
	// A level other than the first, and what the shader reports is left to it.
	texture_demand(r, 1, 2)
	testing.expect_value(t, stranded.lod, 2)
	texture_demand(r, 2, TEXTURE_REPORTED)
	testing.expect(t, !res.streams[1].shown && renderer_texture_inspect(r, 2).pinned)
}

// A streamed capture without the UI of the screen says nothing of what the window shows: however many come
// between two of its frames, and whatever feedback is still on its way, the images of its HUD stay the last to
// give their tails up. The next frame that draws a UI without them ends that.
@(test)
a_capture_without_ui_keeps_the_priority_of_the_images_of_the_hud :: proc(t: ^testing.T) {
	hud, other := UI_MATERIAL_IMAGE_BIT | texture_entry(0), UI_MATERIAL_IMAGE_BIT | texture_entry(1)
	draw :: proc(r: ^Renderer, frame: Frame_Desc) {
		textures_feedback_frame(&r.textures.residency, frame)
		for layer in frame.ui {ui_feedback(r, layer.vertices, nil)}
	}
	icon := []Ui_Layer{{vertices = {{material = hud}, {}, {}}}}
	menu := []Ui_Layer{{vertices = {{material = other}, {}, {}}}}
	live := Frame_Desc{ui = icon}
	capture := Frame_Desc{offscreen = true, streamed = true}
	LONG :: 2 * TEXTURE_FEEDBACK_FRAMES + 1
	for c in ([]struct {name: string, between: Frame_Desc, count: int, kept: bool}{
		{"one capture", capture, 1, true},
		{"captures past a window of feedback", capture, LONG, true},
		{"a capture with an empty layer", {offscreen = true, streamed = true, ui = {{}}}, 1, true},
		{"a capture that draws the HUD", {offscreen = true, streamed = true, ui = icon}, LONG, true},
		{"a capture that draws another UI", {offscreen = true, streamed = true, ui = menu}, 1, false},
		{"a frame of the window without UI", {}, 1, false},
		{"a frame of the window with another UI", {ui = menu}, 1, false},
	}) {
		r := new(Renderer)
		defer free(r)
		res := &r.textures.residency
		defer delete(res.streams)
		append(&res.streams, square_stream(128, 0, 0), square_stream(128, 0, 0), square_stream(1024, 0, -1))
		r.textures.count, res.recording = len(res.streams), true
		image, world := &res.streams[0], &res.streams[2]
		code :: proc(level: f32, width: f32) -> u32 {return u32((level - width - TEXTURE_FEEDBACK_LOW) * TEXTURE_FEEDBACK_STEPS)}
		seen := []u32{code(0, 7), TEXTURE_FEEDBACK_NONE, code(0, 10)}
		unseen := []u32{TEXTURE_FEEDBACK_NONE, TEXTURE_FEEDBACK_NONE, code(0, 10)}
		// The feedback of each frame is taken two frames after it.
		pending: [2]struct {codes: []u32, ui, taken: bool}
		pending = {{taken = true}, {taken = true}}
		for i in 0 ..< TEXTURE_FEEDBACK_FRAMES + c.count {
			late := pending[i % 2]
			if !late.taken {textures_feedback_take(res, late.codes, ui = late.ui)}
			frame := live if i < TEXTURE_FEEDBACK_FRAMES else c.between
			draw(r, frame)
			shows := len(frame.ui) > 0 && raw_data(frame.ui) == raw_data(icon)
			pending[i % 2] = {seen if shows else unseen, res.ui, false}
		}
		// Not even the tails fit: the room is that of the image and no more.
		texture_targets(res.streams[:], 4096, image.chain[0] + 2 * world.chain[6], res.pin_turn)
		testing.expectf(t, (image.target == 0) == c.kept, "%s: the image of the HUD goes to level %d, the world to %d", c.name, image.target, world.target)
		if c.kept {testing.expectf(t, image.shown, "%s: the image of the HUD is still shown", c.name)}
	}
}

@(test)
streams_can_shrink_past_the_tail_when_even_the_tails_do_not_fit :: proc(t: ^testing.T) {
	for room in ([]u64{0, 8, 128, 8192, 65536, 100000}) {
		streams := []Texture_Stream{square_stream(1024, 0, -1), square_stream(1024, 0, 0, false)}
		reduced, pending := texture_targets(streams, 4096, room)
		bytes := streams[0].chain[streams[0].target] + streams[1].chain[streams[1].target]
		testing.expectf(t, bytes <= max(room, 8) && pending == 2 && reduced == 1,
			"%d bytes in %d with two required last mips", bytes, room)
		testing.expect_value(t, streams[1].target, 10)
	}
}

@(test)
a_promotion_uses_only_its_growth_in_the_pool :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	r.settings.texture_pool_megabytes = 1
	tables := &r.textures.residency
	defer delete(tables.streams)
	whole := square_stream(256, 0, 0)
	append(&tables.streams, whole, whole, square_stream(256, 1, 0))
	append(&r.textures.textures, 1, 2, 3)
	defer delete(r.textures.textures)
	r.textures.count = 3
	full, tail := tables.streams[0].chain[0], tables.streams[0].chain[1]
	r.textures.bytes = 2 * full + tail
	_, tables.pending = texture_targets(tables.streams[:], 256, 1 << 20)
	testing.expect_value(t, tables.pending, 1)
	data := Texture_Data{format = .RGBA8_Unorm, source = {256, 256}}
	append(&data.levels, make([]u8, 256 * 256 * 4, context.temp_allocator))
	defer delete(data.levels)
	request := Texture_Request{handle = 3, held = 1}
	for c in ([]struct {device, views: u64, count: int, result: Texture_Levels_Result}{
		{full, 0, 1, .Set}, {0, 4, 1, .Set}, {0, 5, 0, .Stale},
	}) {
		r.budget = {limited = true, textures = 1 << 20, replacement = c.device}
		r.texture_view_bytes = c.views
		out: [3]Texture_Request
		count := texture_requests(r, out[:], nil)
		testing.expect_value(t, count, c.count)
		if count > 0 {testing.expect_value(t, out[0], request)}
		testing.expect_value(t, texture_levels_queue(r, request, data), c.result)
		if c.result == .Set {
			testing.expect(t, texture_upload_pending(r, request))
			testing.expect_value(t, residency_upload_bytes(r), full)
			testing.expect_value(t, texture_room(r).pool, 4 - c.views)
			texture_uploads_cancel(r)
		}
	}
}

@(test)
a_promotion_reserves_room_once_until_installation :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	tables := &r.textures.residency
	defer delete(tables.streams)
	for _ in 0 ..< 2 {append(&tables.streams, square_stream(256, 1, 0))}
	for &s in tables.streams {s.target = 0}
	tables.pending, r.textures.count = 2, 2
	r.textures.bytes = 2 * tables.streams[0].chain[1]
	r.settings.texture_pool_megabytes = 1
	out: [2]Texture_Request
	full := tables.streams[0].chain[0]
	growth := full - tables.streams[0].chain[1]
	free := (1 << 20) - r.textures.bytes
	for c in ([]struct {reserved: u64, requests: int}{
		{0, 2}, {free - 2 * growth, 2}, {free - 2 * growth + 1, 1},
		{free - growth, 1}, {free - growth + 1, 0},
	}) {
		tables.uploads[0] = {active = true, bytes = c.reserved + 1, growth = c.reserved}
		testing.expect_value(t, texture_requests(r, out[:], nil), c.requests)
	}
	r.budget = {limited = true, textures = 1 << 20}
	tables.uploads[0] = {}
	testing.expect_value(t, texture_requests(r, out[:], nil), 1)
	testing.expect_value(t, texture_requests(r, out[:], {1}), 0)
	r.budget.replacement = 2 * full
	tables.uploads[0] = {active = true, bytes = full}
	testing.expect_value(t, texture_requests(r, out[:], nil), 1)
	request := out[0]
	tables.uploads[0].bytes += 1
	testing.expect_value(t, texture_requests(r, out[:], nil), 0)
	// A read started with room, but another upload has since taken one byte too many.
	append(&r.textures.textures, 1, 2)
	defer delete(r.textures.textures)
	data := Texture_Data{format = .RGBA8_Unorm, source = {256, 256}}
	append(&data.levels, make([]u8, 256 * 256 * 4, context.temp_allocator))
	defer delete(data.levels)
	testing.expect_value(t, texture_levels_queue(r, request, data), Texture_Levels_Result.Stale)
}

@(test)
device_samples_charge_pending_uploads_once :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	r.textures.bytes = 128 << 20
	residency_budget(r, 512 << 20, 1024 << 20)
	r.textures.residency.uploads[0] = {active = true, bytes = 64 << 20, growth = 48 << 20}
	pool, device := texture_room(r).pool, residency_headroom(r)
	testing.expect_value(t, pool, 336 << 20)
	testing.expect_value(t, device, 384 << 20)
	residency_budget(r, 576 << 20, 1024 << 20)
	testing.expect_value(t, texture_room(r).pool, pool)
	testing.expect_value(t, residency_headroom(r), device)
}

@(test)
shrinks_use_the_replacement_reserve_even_when_the_pool_is_full :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	stream := square_stream(256, 0, 1)
	bytes := stream.chain[1]
	r.textures.bytes = 2 * stream.chain[0]
	append(&r.textures.residency.streams, stream, stream)
	defer delete(r.textures.residency.streams)
	append(&r.textures.textures, 1, 2)
	defer delete(r.textures.textures)
	r.textures.count = 2
	for c in ([]struct {replacement: u64, second: Texture_Levels_Result}{
		{0, .Stale}, {2 * bytes - 1, .Stale}, {2 * bytes, .Set},
	}) {
		r.budget = {limited = true, replacement = c.replacement}
		testing.expect_value(t, residency_upload_bytes(r), 0)
		first := texture_levels_queue(r, {handle = 1, level = 1}, {})
		testing.expect_value(t, first, Texture_Levels_Result.Set)
		testing.expect_value(t, residency_upload_bytes(r), bytes)
		r.textures.residency.uploads[0].done = c.replacement > 0
		testing.expect_value(t, texture_levels_queue(r, {handle = 2, level = 1}, {}), c.second)
		texture_uploads_cancel(r)
	}
}
