package mirai_render

import "core:math"
import "core:math/linalg"
import "core:testing"
import "mirai:asset"
import "mirai:render/abi"
import mm "mirai:std/math"

@(test)
a_fresh_scene_chooses_units_after_its_own_lights_are_known :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	r.scene.lights_scale = 1
	for key in ([3]f32{1024, 256, 0}) {
		r.scene.light_key = key
		scene_world(r, 1, true)
		scene_set_environment(r, {}, {sky = {512, 512, 512}})
		if !testing.expect(t, scene_lights_settle(r)) {return}
		testing.expect_value(t, r.scene.light_scale, f32(1.0 / 512))
	}
}

@(test)
only_large_drops_in_scene_flux_discard_the_probe_light :: proc(t: ^testing.T) {
	Case :: struct {
		name: string,
		ratio: f32,
		local: f32,
		before, after: Ddgi_Clear,
		warm: bool,
	}
	for c in ([]Case{
		{"gradual fade", 0.95, 0, .None, .None, false},
		{"threefold drop", 1.0 / 3, 0, .None, .None, true},
		{"sunset cut", 1.0 / 65536, 0, .None, .Light, true},
		{"blackout", 0, 0, .None, .Light, true},
		{"local light dominates", 0, 2, .None, .None, false},
		{"noon cut", 64, 0, .None, .None, true},
		{"uninitialized atlases", 0, 0, .All, .All, true},
	}) {
		r := new(Renderer)
		defer free(r)
		r.ddgi = {valid = true, atlas = {total = 12288}, budget = 256, needs_clear = c.before}
		r.scene.light_scale, r.scene.lights_scale = 1, 1
		env := Environment{sky = {1, 1, 1}}
		scene_set_environment(r, {}, env)
		r.scene.light_flux = c.local * sky_flux({}, env, 1)
		testing.expect(t, scene_lights_settle(r))
		r.gi_warm_spread = 0
		env.sky *= c.ratio
		scene_set_environment(r, {}, env)
		testing.expect(t, scene_lights_settle(r))
		testing.expectf(t, r.ddgi.needs_clear == c.after, "%s cleared %v", c.name, r.ddgi.needs_clear)
		testing.expect(t, (r.gi_warm_spread > 0) == c.warm, c.name)
		testing.expect(t, !r.scene.changes.seen, c.name)
	}
}

@(test)
renderer_gi_settling_reports_active_warm_or_urgent_probe_work :: proc(t: ^testing.T) {
	Case :: struct {
		name:     string,
		gi:       bool,
		valid:    bool,
		clear:    Ddgi_Clear,
		warm:     bool,
		spread:   u32,
		moved:    bool,
		quiet:    u32,
		expected: bool,
	}
	cases := [?]Case{
		{name = "gi off", gi = false, warm = true, expected = false},
		{name = "uninitialized volume", gi = true, valid = false, expected = true},
		{name = "new atlas", gi = true, valid = true, clear = .All, expected = true},
		{name = "abrupt dimming", gi = true, valid = true, clear = .Light, expected = true},
		{name = "world restarted", gi = true, valid = true, warm = true, expected = true},
		{name = "warm spread remaining", gi = true, valid = true, spread = 4, quiet = 2, expected = true},
		{name = "cascades scrolled", gi = true, valid = true, moved = true, quiet = 2, expected = true},
		{name = "moving light", gi = true, valid = true, expected = true},
		{name = "one quiet update", gi = true, valid = true, quiet = 1, expected = true},
		{name = "two quiet updates", gi = true, valid = true, quiet = 2, expected = false},
	}
	testing.expect_value(t, renderer_gi_settling(nil), false)
	for c in cases {
		r := new(Renderer)
		defer free(r)
		r.settings.gi_enabled = c.gi
		r.ddgi.valid = c.valid
		r.ddgi.needs_clear = c.clear
		r.gi_warm = c.warm
		r.gi_warm_spread = c.spread
		r.ddgi.moved = c.moved
		r.ddgi.quiet = c.quiet
		testing.expectf(t, renderer_gi_settling(r) == c.expected, "%s: got %v, want %v", c.name, renderer_gi_settling(r), c.expected)
	}
}

@(test)
points_scope_tracks_only_active_opaque_and_gi_programs :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	r.points.capacity = 64
	r.programs.loaded = true
	programs := [3]Program{
		{id = 1, domain = .Surface, gi = false},
		{id = 2, domain = .Surface, gi = true},
		{id = 3, domain = .Surface, gi = true},
	}
	r.programs.programs = programs[:]

	// Rows: 0=default, 1=non-GI opaque, 2=GI opaque, 3=GI blended, 4=GI uninstantiated.
	s := &r.scene
	s.materials = make([dynamic]Gpu_Material_Row, 0, 5, context.temp_allocator)
	append(&s.materials,
		Gpu_Material_Row{},
		Gpu_Material_Row{shared = {program_id = 1}},
		Gpu_Material_Row{shared = {program_id = 2}, volume = {flags = abi.MATERIAL_PROGRAM_GI}},
		Gpu_Material_Row{shared = {program_id = 3, alpha_mode = u32(asset.Alpha_Mode.Blend)}, volume = {flags = abi.MATERIAL_PROGRAM_GI}},
		Gpu_Material_Row{shared = {program_id = 3}, volume = {flags = abi.MATERIAL_PROGRAM_GI}},
	)
	s.meshes = make([dynamic]Mesh_Record, 0, 1, context.temp_allocator)
	append(&s.meshes, Mesh_Record{slot_word = 0, slot_count = 1})
	s.indices = make([dynamic]u32, 0, 1, context.temp_allocator)
	append(&s.indices, 0)

	s.instances = make([dynamic]Gpu_Instance, 0, 4, context.temp_allocator)
	// No active opaque programmed instances (only default, hidden, and blended).
	append(&s.instances,
		Gpu_Instance{meta = {0, 0, 0, 0}, material_values = GPU_NONE},
		Gpu_Instance{meta = {0, 2, 0, INSTANCE_FLAG_HIDDEN}, material_values = GPU_NONE},
		Gpu_Instance{meta = {0, 3, 0, INSTANCE_FLAG_BLENDED}, material_values = GPU_NONE},
	)
	s.programmed_rows = 4
	s.active_programs_dirty = true
	scene_active_programs_update(s)
	testing.expect_value(t, s.active_opaque_count, u32(0))
	testing.expect_value(t, s.active_gi_count, u32(0))
	testing.expect_value(t, points_needed(r, .All), false)
	testing.expect_value(t, points_needed(r, .Gi), false)

	// Adding an active opaque non-GI program enables .All but keeps .Gi at 0.
	append(&s.instances, Gpu_Instance{meta = {0, 1, 0, 0}, material_values = GPU_NONE})
	s.active_programs_dirty = true
	scene_active_programs_update(s)
	testing.expect_value(t, s.active_opaque_count, u32(1))
	testing.expect_value(t, s.active_gi_count, u32(0))
	testing.expect_value(t, points_needed(r, .All), true)
	testing.expect_value(t, points_needed(r, .Gi), false)

	// Unhiding the GI opaque instance enables .Gi with count 1 (ignoring uninstantiated/blended program 3).
	s.instances[1].meta.w = 0
	s.active_programs_dirty = true
	scene_active_programs_update(s)
	testing.expect_value(t, s.active_opaque_count, u32(2))
	testing.expect_value(t, s.active_gi_count, u32(1))
	testing.expect(t, program_bit_has(&s.active_gi_programs, 2))
	testing.expect(t, !program_bit_has(&s.active_gi_programs, 1))
	testing.expect(t, !program_bit_has(&s.active_gi_programs, 3))
	testing.expect_value(t, points_needed(r, .Gi), true)

	// Mask scoped to instance 3 (non-GI program 1) matches only program 1.
	mask := instance_opaque_program_mask(s, 3)
	testing.expect_value(t, program_mask_count(&mask), u32(1))
	testing.expect(t, program_bit_has(&mask, 1))
	testing.expect_value(t, points_needed(r, .Mask, &mask), true)
	empty_mask := instance_opaque_program_mask(s, 0)
	testing.expect_value(t, points_needed(r, .Mask, &empty_mask), false)

	// Any live use of the program can require the full inputs.
	row := &s.materials[1]
	row.textures[.Normal] = GPU_NONE
	for i in 0 ..< 5 {
		s.instances[3].pose_slot = 0 if i == 3 else GPU_NONE
		row.textures[.Coat_Normal] = 1 if i == 0 else GPU_NONE
		row.layers = transmute(u32)asset.Material_Layers{.Anisotropy} if i == 1 else 0
		s.meshes[0].flags = MESH_FLAG_SURFACE if i == 2 else 0
		scene_active_programs_update(s)
		testing.expect_value(t, program_bit_has(&s.full_input_programs, 1), i != 4)
		testing.expect(t, program_bit_has(&s.full_input_programs, 2))
	}
}

// A unit box centred on the origin: half a metre each way, 0.87 m from its centre to a corner.
@(private = "file")
probe_box :: proc(r: ^Renderer) -> Mesh_Handle {
	vertices: [8]Mesh_Vertex
	for &v, i in vertices {
		v.position = {f32(i & 1) - 0.5, f32(i >> 1 & 1) - 0.5, f32(i >> 2 & 1) - 0.5}
		v.normal = linalg.normalize(v.position)
		v.color = {1, 1, 1}
		v.tangent = {1, 0, 0, 1}
	}
	indices := [36]u32{0, 2, 1, 1, 2, 3, 4, 5, 6, 5, 7, 6, 0, 1, 4, 1, 5, 4, 2, 6, 3, 3, 6, 7, 0, 4, 2, 2, 4, 6, 1, 3, 5, 3, 7, 5}
	handle, ok := mesh_add(r, vertices[:], indices[:])
	assert(ok)
	return handle
}

// A move of what the rays of the probes do not meet (a small instance) leaves
// their light: no place of the light changes,
// while the shadows of the views still see it move. A move that crosses the
// size of a small instance either way changes what the probes meet, and so
// does the first move of a small one, solid to them until then.
@(test)
moves_of_what_probes_do_not_meet_leave_them_and_still_move_shadows :: proc(t: ^testing.T) {
	Case :: struct {
		name:     string,
		from, to: f32, // the scale of the unit box before and after
		probes:   bool, // what the probes keep changes
		owner:    u8,
		first:    bool, // it had not moved since it came
	}
	cases := [?]Case{
		{"small moves", 1, 1, false, 0, false},
		{"small moves for the first time", 1, 1, true, 0, true},
		{"owned body moves", 4, 4, false, 1, true},
		{"large moves", 4, 4, true, 0, false},
		{"small grows past the reach of the small", 1, 4, true, 0, false},
		{"large shrinks to small", 4, 1, true, 0, false},
	}
	for c in cases {
		r := new(Renderer)
		defer free(r)
		r.allocator = context.allocator
		scene_init(r)
		defer scene_destroy(r)
		mesh := probe_box(r)
		place := linalg.matrix4_scale_f32(c.from)
		testing.expect(t, scene_given(r, {{object_id = 1, owner = c.owner, mesh = mesh, transform = place, tint = 1}}, nil, {}, {}))
		if !c.first {testing.expect(t, scene_move(r, {0}, {linalg.matrix4_translate_f32({1, 0, 0}) * place}))}
		r.scene.changes, r.scene.occluders = {}, {}
		moved := linalg.matrix4_translate_f32({3, 0, 0}) * linalg.matrix4_scale_f32(c.to)
		testing.expect(t, scene_move(r, {0}, {moved}))
		testing.expectf(t, (r.scene.changes.count > 0 || r.scene.changes.all) == c.probes, "%s: light changes %d", c.name, r.scene.changes.count)
		testing.expectf(t, r.scene.occluders.count > 0, "%s: the shadows see it move", c.name)
	}
}

// An instance stays of the class of rays of its size as it turns: the box in
// the world of a box 0.87 m from centre to corner is 1.12 m at 45 degrees, but
// the instance is no larger.
@(test)
turning_an_instance_never_changes_whether_it_is_small :: proc(t: ^testing.T) {
	Case :: struct {
		name:  string,
		scale: Vec3,
		small: bool,
	}
	cases := [?]Case{
		{"0.87 m", 1, true},
		{"1.04 m", 1.2, false},
		{"flat 0.97 m", {1.8, 0.2, 0.6}, true},
	}
	r := new(Renderer)
	defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	mesh := probe_box(r)
	for c, i in cases {
		testing.expect(t, scene_given(r, {{object_id = u64(i + 1), mesh = mesh, transform = linalg.matrix4_scale_f32(c.scale), tint = 1}}, nil, {}, {}))
		testing.expectf(t, r.scene.instances[0].meta.w & INSTANCE_FLAG_SMALL == 0, "%s: solid to the probes until it moves", c.name)
		for step in 1 ..= 16 {
			angle := f32(step) * math.PI / 16
			turned := linalg.matrix4_rotate_f32(angle, linalg.normalize(Vec3{0.3, 1, 0.2})) * linalg.matrix4_scale_f32(c.scale)
			testing.expect(t, scene_move(r, {0}, {turned}))
			small := r.scene.instances[0].meta.w & INSTANCE_FLAG_SMALL != 0
			testing.expectf(t, small == c.small, "%s at %v rad: small %v", c.name, angle, small)
		}
	}
}

@(test)
two_quiet_probe_updates_end_warmup_even_at_full_budget :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	r.settings.gi_enabled, r.ddgi.valid = true, true
	r.ddgi.budget, r.stats.probes_traced, r.gi_warm_spread = 256, 256, 512
	for c in ([]struct {counts: Probe_Counts, settling: bool}{
		{{}, true}, {{moving = 1}, true}, {{}, true}, {{visible = 1}, true},
		{{}, true}, {{}, false}, {{moving = 1}, true}, {{}, true}, {{}, false},
	}) {
		ddgi_feedback(r, c.counts)
		testing.expect_value(t, renderer_gi_settling(r), c.settling)
		if !c.settling {testing.expect_value(t, r.gi_warm_spread, 0)}
	}
}

// The second set of the volume stays with what the eye sees through an opening
// whatever draws into textures and however seldom, waits for such a camera
// between its images, and goes with the last view that asked for it.
@(test)
the_second_probe_set_stays_with_one_distant_view :: proc(t: ^testing.T) {
	SCREEN, OPENING :: Vec3{211, 7, 11}, Vec3{200, 1.6, -12}
	Case :: struct {
		name:             string,
		every:            u64,  // frames from an image of the camera of a texture to the next, 0 none
		opening:          bool, // a nested view of the window looks there
		center:           Vec3, // of the second set, over the spacing
		requested:        bool,
	}
	for c in ([]Case{
		{name = "neither", requested = false},
		{name = "opening", opening = true, center = OPENING, requested = true},
		{name = "screen of every frame", every = 1, center = SCREEN, requested = true},
		{name = "screen that leaves frames out", every = 4, center = SCREEN, requested = true},
		{name = "opening and screen", every = 4, opening = true, center = OPENING, requested = true},
		{name = "screen too seldom", every = 3 * PROBE_FOCUS_KEEP, center = SCREEN, requested = false},
	}) {
		r := new(Renderer)
		defer free(r)
		g := &r.ddgi
		g.valid, g.levels, g.cascades, g.spacing, g.counts = true, 2, 2, 1, {16, 8, 16}
		frame :: proc(r: ^Renderer, every: u64, opening: bool) -> (moved: bool) {
			g := &r.ddgi
			screens := [1]Frame_View{{texture = 1, camera = {position = {211, 7, 11}}}}
			ddgi_place(r, {}, screens[:] if every > 0 && r.frame % every == 0 else nil)
			if opening {ddgi_request(g, {200, 1.6, -12}, true, r.frame)}
			// What ddgi_resize leaves of the sets.
			g.cascades = 2 * g.levels if g.requested else g.levels
			if g.requested {ddgi_grid(r, 1 - g.primary, g.other)}
			r.frame += 1
			return g.moved
		}
		for _ in 0 ..< 2 * PROBE_FOCUS_KEEP {frame(r, c.every, c.opening)}
		for i in 0 ..< PROBE_FOCUS_KEEP {
			moved := frame(r, c.every, c.opening)
			testing.expectf(t, !moved, "%s: the volume moves with nothing moving, frame %d", c.name, i)
			testing.expectf(t, g.requested == c.requested, "%s: asked %v", c.name, g.requested)
			if c.requested {testing.expectf(t, g.centers[1 - g.primary] == c.center - {0, g.spacing, 0}, "%s: the second set is at %v", c.name, g.centers[1 - g.primary])}
		}
		// Nobody looks far any more.
		for _ in 0 ..= PROBE_FOCUS_KEEP {frame(r, 0, false)}
		testing.expectf(t, !g.requested, "%s: the second set is not given back", c.name)
	}
}

@(test)
probe_turns_bound_the_visible_wait_and_the_texture_window :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	r.ddgi.valid, r.settings.gi_enabled = true, true
	for c in ([]struct {total, budget, quiet: u32, window: int}{
		{41472, 256, 11, 488}, {108, 108, 2, TEXTURE_FEEDBACK_FRAMES}, {41472, 1, 2592, 512},
	}) {
		r.ddgi.total, r.ddgi.budget, r.ddgi.quiet = c.total, c.budget, 0
		testing.expect_value(t, texture_feedback_window(r), c.window)
		for _ in 1 ..< c.quiet {ddgi_feedback(r, {})}
		testing.expect(t, renderer_gi_settling(r))
		ddgi_feedback(r, {moving = 1})
		testing.expect_value(t, r.ddgi.quiet, 0)
		for _ in 0 ..< c.quiet {ddgi_feedback(r, {})}
		testing.expect(t, !renderer_gi_settling(r))
	}
	r.settings.gi_enabled = false
	testing.expect_value(t, texture_feedback_window(r), TEXTURE_FEEDBACK_FRAMES)
}
