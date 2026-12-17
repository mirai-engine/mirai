package mirai_render

import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:render/abi"
import "mirai:rhi"

// No jitter and no probes: a pixel shows one surface point, lit by the sun
// alone. Shadows are checked ray by ray, at single pixels of small images:
// the fixtures draw with the reference of the lights, whose every pixel
// traces its own rays.
@(private = "file")
glass_settings :: proc() -> Settings {
	s := DEFAULT_SETTINGS
	s.gi_enabled = false
	s.taa = false
	return s
}

// A unit square facing +Y, its tangent along +X.
@(private = "file")
sheet_mesh :: proc(r: ^Renderer) -> Mesh_Handle {
	corners := [4]Vec3{{-0.5, 0, -0.5}, {0.5, 0, -0.5}, {0.5, 0, 0.5}, {-0.5, 0, 0.5}}
	vertices: [4]Mesh_Vertex
	for c, i in corners {vertices[i] = {position = c, normal = {0, 1, 0}, tangent = {1, 0, 0, 1}, uv = {c.x + 0.5, c.z + 0.5}, color = {1, 1, 1}}}
	mesh, _ := mesh_add(r, vertices[:], []u32{0, 2, 1, 0, 3, 2})
	return mesh
}

// A unit cube, counter-clockwise seen from outside, and a vertex at `loose`
// that no triangle uses.
@(private = "file")
box_mesh :: proc(r: ^Renderer, loose: Maybe(Vec3) = nil) -> Mesh_Handle {
	vertices: [25]Mesh_Vertex
	indices: [36]u32
	for n, face in ([6]Vec3{{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}}) {
		u := Vec3{n.y, n.z, n.x}
		v := Vec3{n.y * u.z - n.z * u.y, n.z * u.x - n.x * u.z, n.x * u.y - n.y * u.x}
		for c, i in ([4]Vec3{n - u - v, n + u - v, n + u + v, n - u + v}) {vertices[face * 4 + i] = {position = c * 0.5, normal = n, color = {1, 1, 1}}}
		base := u32(face * 4)
		for q, i in ([6]u32{base, base + 1, base + 2, base, base + 2, base + 3}) {indices[face * 6 + i] = q}
	}
	count := 24
	if p, ok := loose.?; ok {
		vertices[24] = {position = p, normal = {1, 0, 0}, color = {1, 1, 1}}
		count = 25
	}
	mesh, _ := mesh_add(r, vertices[:count], indices[:])
	return mesh
}

// A sphere of diameter 1.
ball_mesh :: proc(r: ^Renderer) -> Mesh_Handle {
	RINGS :: 24
	SEGMENTS :: 48
	vertices := make([dynamic]Mesh_Vertex, context.temp_allocator)
	indices := make([dynamic]u32, context.temp_allocator)
	for ring in 0 ..= RINGS {
		theta := math.PI * f32(ring) / RINGS
		for segment in 0 ..= SEGMENTS {
			phi := 2 * math.PI * f32(segment) / SEGMENTS
			n := Vec3{math.sin(theta) * math.cos(phi), math.cos(theta), math.sin(theta) * math.sin(phi)}
			append(&vertices, Mesh_Vertex{position = n * 0.5, normal = n, color = {1, 1, 1}})
		}
	}
	row := u32(SEGMENTS + 1)
	for ring in 0 ..< u32(RINGS) {
		for segment in 0 ..< u32(SEGMENTS) {
			a := ring * row + segment
			b := a + row
			if ring != 0 {append(&indices, a, a + 1, b + 1)}
			if ring != RINGS - 1 {append(&indices, a, b + 1, b)}
		}
	}
	mesh, _ := mesh_add(r, vertices[:], indices[:])
	return mesh
}

@(private = "file")
placed :: proc(position, scale: Vec3) -> Mat4 {
	m := Mat4(1)
	m[0, 0], m[1, 1], m[2, 2] = scale.x, scale.y, scale.z
	m[0, 3], m[1, 3], m[2, 3] = position.x, position.y, position.z
	return m
}

// A sheet standing in the XY plane, facing +Z.
@(private = "file")
standing :: proc(position: Vec3, width, height: f32) -> Mat4 {
	m := Mat4{}
	m[0, 0] = width
	m[1, 2] = -height
	m[2, 1] = 1
	m[0, 3], m[1, 3], m[2, 3], m[3, 3] = position.x, position.y, position.z, 1
	return m
}

@(private = "file")
glass_pixel :: proc(r: ^Renderer, camera: Camera, world: Vec3) -> [2]int {
	view, proj, _ := camera_matrices(camera, f32(r.targets.width) / f32(r.targets.height))
	clip := (proj * view) * Vec4{world.x, world.y, world.z, 1}
	ndc := clip.xy / clip.w
	return {int((ndc.x * 0.5 + 0.5) * f32(r.targets.width)), int((0.5 - ndc.y * 0.5) * f32(r.targets.height))}
}

@(private = "file")
read_halves :: proc(t: ^testing.T, f: ^Fixture, target: rhi.Texture, p: [2]int) -> Vec3 {
	r := f.renderer
	rhi.device_wait_idle(f.device)
	pixels := make([]f16, int(r.targets.width * r.targets.height) * 4, context.temp_allocator)
	testing.expect(t, golden_read_texture(f.device, target, mem.slice_data_cast([]u8, pixels)), rhi.device_error(f.device))
	i := (p.y * int(r.targets.width) + p.x) * 4
	return {f32(pixels[i]), f32(pixels[i + 1]), f32(pixels[i + 2])}
}

// The lit scene with its blended surfaces, in linear light, where a world
// position shows after `count` frames.
@(private = "file")
shown :: proc(t: ^testing.T, f: ^Fixture, camera: Camera, world: Vec3, count := 3) -> Vec3 {
	r := f.renderer
	for _ in 0 ..< count {testing.expect(t, fixture_frame(f, {camera = camera}), r.error)}
	return read_halves(t, f, r.targets.display, glass_pixel(r, camera, world))
}

@(private = "file")
glass_material :: proc(color: Vec3, opacity: f32, roughness: f32 = 0.3) -> Material_Desc {
	m := DEFAULT_MATERIAL
	m.base_color = color
	m.opacity = opacity
	m.alpha_mode = .Blend
	m.roughness = roughness
	m.transmission = 1
	return m
}

@(private = "file")
SUN :: Sun_Desc{direction = {1, 1, 0}, color = {1, 1, 1}, illuminance = 1 * math.PI, enabled = true, indirect = 1, scattering = 1}

@(test)
glass_filters_the_scene_where_a_coat_covers_it :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 96, 64, glass_settings(), reference = {.Lights}) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	coat := glass_material({1, 0, 0}, 0.6)
	coat.transmission = 0
	// The opacity of an opaque material is not part of its glass.
	whole := glass_material({1, 0, 0}, 0.6)
	whole.alpha_mode = .Opaque
	materials_set(r, {coat, glass_material({1, 0, 0}, 0.6), whole})
	sheet := sheet_mesh(r)
	floor := Instance_Desc{object_id = 1, mesh = sheet, transform = placed({}, {20, 1, 20}), tint = {1, 1, 1}}
	above := Camera{position = {0, 5, 0}, forward = {0, -5, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	scene_given(r, {floor}, nil, SUN, {})
	open := shown(t, &f, above, {0, 1, 0})
	testing.expect_value(t, r.targets.scene_copy, rhi.Texture(0))
	scene_given(r, {floor, {object_id = 2, mesh = sheet, transform = placed({0, 1, 0}, {2, 1, 2}), material = 1, tint = {1, 1, 1}}}, nil, SUN, {})
	covered := shown(t, &f, above, {0, 1, 0})
	// 60% of the sheet is a red surface lit by the sun and 40% of the floor shows.
	testing.expectf(t, abs(covered.g - 0.4 * open.g) < 0.03 && covered.r > open.r * 0.9, "a coat covers the floor with its own color: %v over %v", covered, open)

	for layers in ([]u32{1, 2}) {
		settings := r.settings
		settings.glass_layers = layers
		testing.expect(t, renderer_apply_settings(r, settings))
		scene_given(r, {floor, {object_id = 2, mesh = sheet, transform = placed({0, 1, 0}, {2, 1, 2}), material = 2, tint = {1, 1, 1}}}, nil, SUN, {})
		through := shown(t, &f, above, {0, 1, 0})
		// Glass diffuses nothing: the floor comes whole through the 40% the
		// sheet does not cover, and through the rest by its filter, which
		// takes what is not red and the little the surface reflects.
		testing.expectf(t, abs(through.r - (0.4 + 0.6 * 0.96) * open.r) < 0.03 && abs(through.g - 0.4 * open.g) < 0.02 && abs(through.g - through.b) < 0.01,
			"%d layers: glass filters the floor behind it: %v over %v", layers, through, open)
		testing.expect(t, r.scene.instances[1].meta.w & INSTANCE_FLAG_BLENDED != 0 && r.scene.instances[0].meta.w & INSTANCE_FLAG_BLENDED == 0, "only the glass is its own class of ray")
	}
	scene_given(r, {floor, {object_id = 2, mesh = sheet, transform = placed({0, 1, 0}, {2, 1, 2}), material = 3, tint = {1, 1, 1}}}, nil, SUN, {})
	red := shown(t, &f, above, {0, 1, 0})
	testing.expectf(t, len(r.scene.translucent) == 1 && abs(red.r - 0.96 * open.r) < 0.04 && red.g < 0.02, "a transmissive material is glass of its base color whatever its alpha mode: %v", red)

	// Where a blended surface covers nothing there is no surface, nor its
	// highlight; at half its coverage it mirrors half of the sun. Glass covers
	// whole and mirrors it as a black coat does, over what it lets through.
	card :: proc(opacity, transmission: f32) -> Material_Desc {
		m := glass_material({0, 0, 0}, opacity, 0.5)
		m.transmission = transmission
		return m
	}
	clear := card(1, 1)
	clear.base_color = {1, 1, 1}
	faint := clear
	faint.specular_factor = 0.3
	materials_set(r, {card(0, 0), card(0.5, 0), card(1, 0), clear, faint})
	mirror := Camera{position = {-3, 3, 0}, forward = {3, -3, 0}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	scene_given(r, {}, nil, SUN, {})
	empty := shown(t, &f, mirror, {})
	gleams: [5]Vec3
	for &gleam, i in gleams {
		scene_given(r, {{object_id = 1, mesh = sheet, transform = placed({}, {4, 1, 4}), material = Material_Handle(i + 1), tint = {1, 1, 1}}}, nil, SUN, {})
		gleam = shown(t, &f, mirror, {})
	}
	full := gleams[2]
	near :: proc(a, b, full: Vec3) -> bool {return abs(a.x - b.x) <= 0.05 * full.x + 2e-3 && abs(a.z - b.z) <= 0.05 * full.z + 2e-3}
	testing.expectf(t, full.x > empty.x + 0.05, "a black coat mirrors the sun: %v over %v", full, empty)
	testing.expectf(t, near(gleams[0], empty, full), "a card that covers nothing shows nothing: %v, without it %v", gleams[0], empty)
	testing.expectf(t, near(gleams[1], 0.5 * (full + empty), full), "a card that covers half mirrors half: %v, whole %v, without it %v", gleams[1], full, empty)
	// Glass seen from outside reflects as Fresnel says for its index (Tessendorf eq. 62): for 1.5 at the 45
	// degrees of this sun and view, 0.0502 where Schlick's approximation of the same F0 gives 0.0421 (the black
	// coat): about 1.19 of it.
	exact := (gleams[3].x - 0.96 * empty.x) / full.x
	testing.expectf(t, exact > 1.1 && exact < 1.3, "glass mirrors the sun as Fresnel says: %v of a black coat, about 1.19 (%v, %v)", exact, gleams[3], full)
	// Its specular factor scales that reflectance at every angle, as it scales F0 and f90: the index the
	// reflectance is of is the material's, not one guessed from the scaled F0 (which would reflect as much
	// as a weaker glass, and grazing whole whatever the factor).
	scaled := (gleams[4].x - 0.96 * empty.x) / full.x
	testing.expectf(t, abs(scaled - 0.3 * exact) < 0.1 * 0.3 * exact + 0.01, "a specular factor of 0.3 scales the reflectance: %v of a black coat, %v unscaled (%v)", scaled, exact, gleams[4])
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// The editor and a game leave glass and the tools of the editor for later:
// their renderer starts with fewer pipelines than one that starts with all,
// none of theirs, nor their variants that spare work, and every one it draws
// with, and the first frame that sees glass makes those of glass and draws it
// as one that started with all does. A tool asked for makes its own.
@(test)
glass_left_for_later_is_made_by_the_frame_that_first_sees_it :: proc(t: ^testing.T) {
	above := Camera{position = {0, 5, 0}, forward = {0, -5, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	seen :: proc(t: ^testing.T, f: ^Fixture, camera: Camera, glass: bool) -> Vec3 {
		r := f.renderer
		materials_set(r, {glass_material({1, 0, 0}, 0.6)})
		sheet := sheet_mesh(r)
		floor := Instance_Desc{object_id = 1, mesh = sheet, transform = placed({}, {20, 1, 20}), tint = {1, 1, 1}}
		pane := Instance_Desc{object_id = 2, mesh = sheet, transform = placed({0, 1, 0}, {2, 1, 2}), material = 1, tint = {1, 1, 1}}
		scene_given(r, {floor, pane} if glass else {floor}, nil, SUN, {})
		return shown(t, f, camera, {0, 1, 0})
	}
	whole: Fixture
	if !fixture_init(t, &whole, 96, 64, glass_settings(), reference = {.Lights}) {return}
	started := whole.renderer.pipelines_started
	want := seen(t, &whole, above, true)
	fixture_destroy(&whole)

	game: Fixture
	if !fixture_init(t, &game, 96, 64, glass_settings(), desc = {later = {.Previews, .Debug, .Glass, .Decals}}, reference = {.Lights}) {return}
	defer fixture_destroy(&game)
	r := game.renderer
	testing.expectf(t, r.pipelines_started > 0 && r.pipelines_started < started, "it starts with fewer pipelines than one that starts with all: %d of %d", r.pipelines_started, started)
	for id in ([]Pipeline_Id{.Glass_Layer, .Glass_Filter, .Glass_Levels, .Glass_Overflow, .Decal, .Decal_Draws, .Thumbnail, .Thumbnail_Values, .Preview_Backdrop, .Debug_Views, .Cost_Pixels, .Cull_Cost}) {
		testing.expectf(t, r.pipelines[id] == 0, "%v waits for a frame that needs it", id)
	}
	rays := Pipeline_Rays.Hardware if r.hardware_rt else .Software
	testing.expect(t, pipeline_slot(r, .Translucent, rays)^ != 0, "translucency is ready for the active tracer")
	for id in ([]Pipeline_Id{.Highlight, .Impostor, .Resolve, .Composite}) {
		testing.expectf(t, r.pipelines[id] != 0, "%v, which a game draws with, is there", id)
	}
	for v in r.variants[:r.variant_count] {
		testing.expectf(t, !pipeline_later(r, v.id) || v.pipeline == 0 && v.state == .None, "no variant of %v, left for later, is made or asked", v.id)
	}
	seen(t, &game, above, false)
	testing.expect(t, .Glass in r.later && r.pipelines[.Glass_Layer] == 0, "a scene without glass leaves it for later")
	got := seen(t, &game, above, true)
	testing.expect(t, .Glass not_in r.later && r.pipelines[.Glass_Layer] != 0 && r.pipelines[.Glass_Filter] != 0, "the frame that sees glass made its pipelines")
	testing.expectf(t, abs(got.r - want.r) < 0.01 && abs(got.g - want.g) < 0.01 && abs(got.b - want.b) < 0.01, "and drew it as one that started with all: %v, not %v", got, want)
	testing.expect_value(t, renderer_cost_ask(r), "")
	testing.expect(t, .Debug not_in r.later && r.pipelines[.Cost_Pixels] != 0, "asking for the cost of a frame made the pipelines of the debug views")
	testing.expect(t, .Previews in r.later && r.pipelines[.Thumbnail] == 0, "and not those of the previews")
	testing.expect(t, .Decals in r.later && r.pipelines[.Decal] == 0, "nothing asked for decals")
	testing.expectf(t, rhi.device_validation_errors(game.device) == 0, "validation: %s", rhi.device_validation_message(game.device))
}

// With a window (pipelines_async) no frame waits for the driver to make the
// glass left for later: the threads make it, asked ahead when its instances
// arrive in the scene, with the stages of the Surface programs its rows have
// and of no other. While the driver takes its time, a frame that has it in
// view draws without it and needs it, which a load waits for; one that has
// not, and those after the view left it, need nothing. Once in place it draws
// as with a renderer that started with all, and the record of each pipeline
// says when a pass first bound it: none while no frame draws glass.
@(test)
glass_left_for_later_is_made_by_the_threads_with_a_window :: proc(t: ^testing.T) {
	above := Camera{position = {0, 5, 0}, forward = {0, -5, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	away := Camera{position = {0, 5, 0}, forward = {0, 5, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	// The records of the glass asked for since `before`, those a frame went
	// without and those a pass bound.
	glass_records :: proc(r: ^Renderer, before: u64, records: []Pipeline_Record) -> (glass, needed, used: int) {
		count, _ := renderer_pipeline_records(r, before, renderer_pipelines_asked(r), records)
		for &record in records[:count] {
			if !record.featured || record.feature != .Glass {continue}
			records[glass] = record
			glass += 1
			needed += int(record.needed != {})
			used += int(record.used != {})
		}
		return
	}
	want: [2]Vec3
	for programmed in ([]bool{false, true}) {
		whole: Fixture
		if !fixture_init(t, &whole, 96, 64, glass_settings(), reference = {.Lights}) {return}
		pane_given(t, &whole, programmed)
		want[int(programmed)] = shown(t, &whole, above, {0, 1, 0})
		fixture_destroy(&whole)
	}

	Case :: struct {
		name:       string,
		first:      Camera, // of the frames drawn as the glass arrives
		then:       Camera, // where the view turns while the driver makes it
		needed:     bool,   // the first frames have the glass in view
		programmed: bool,   // the glass is of the Grid program
	}
	for c in ([]Case{{"in view as it arrives", above, away, true, false}, {"out of view as it arrives", away, above, false, false}, {"of a program", above, away, true, true}}) {
		game: Fixture
		if !fixture_init(t, &game, 96, 64, glass_settings(), desc = {later = {.Previews, .Debug, .Glass, .Decals}, pipeline_thread = true}, reference = {.Lights}) {return}
		defer fixture_destroy(&game)
		r := game.renderer
		records := make([]Pipeline_Record, PIPELINE_RECORDS, context.temp_allocator)
		pipeline_threads_hold(r, true)
		before := renderer_pipelines_asked(r)
		pane_given(t, &game, c.programmed)
		testing.expectf(t, fixture_frame(&game, {camera = c.first}), "%s: %s", c.name, r.error)
		testing.expectf(t, .Glass not_in r.later && .Glass in r.features_making && .Glass not_in r.features_ready && r.pipelines[.Glass_Layer] == 0, "%s: the frame asked the threads for the glass and waited for none", c.name)
		glass, needed, _ := glass_records(r, before, records)
		testing.expectf(t, glass > 0 && needed == (glass if c.needed else 0), "%s: of the %d pipelines the glass asked for, the first frame went without %d", c.name, glass, needed)
		programs := 0
		for &record in records[:glass] {
			name := pipeline_record_name(&record)
			testing.expectf(t, record.asker == .Ahead && record.waited == {}, "%s: %s was asked by %v and the frame waited for it: %v", c.name, name, record.asker, record.waited != {})
			if !strings.contains(name, "__") {continue}
			programs += 1
			testing.expectf(t, c.programmed && strings.contains(name, "__Grid"), "%s: %s is of a program no row of the scene has", c.name, name)
		}
		testing.expectf(t, (programs > 0) == c.programmed, "%s: %d pipelines of programs came with the glass", c.name, programs)

		// The frames as the glass arrives, the view turned, and turned back:
		// those with it in view go without all of it, the others without nothing.
		late := renderer_pipelines_late(r)
		for view, at in ([]Camera{c.first, c.then, c.first}) {
			seen := c.needed == (at != 1)
			for _ in 0 ..< 2 {testing.expectf(t, fixture_frame(&game, {camera = view}), "%s: %s", c.name, r.error)}
			testing.expectf(t, renderer_pipelines_pending(r) == (glass if seen else 0), "%s: view %d has %d pipelines pending of the %d of the glass", c.name, at, renderer_pipelines_pending(r), glass)
			testing.expectf(t, renderer_pipelines_late(r) - late == (2 if seen else 0), "%s: view %d counted %d late frames of 2", c.name, at, renderer_pipelines_late(r) - late)
			late = renderer_pipelines_late(r)
		}
		_, needed, _ = glass_records(r, before, records)
		testing.expectf(t, needed == glass, "%s: %d of the %d pipelines of the glass say a frame went without them", c.name, needed, glass)

		// In place and out of view: no pass bound any.
		pipeline_threads_hold(r, false)
		renderer_pipelines_wait(r, all = true)
		for _ in 0 ..< 2 {testing.expectf(t, fixture_frame(&game, {camera = away}), "%s: %s", c.name, r.error)}
		_, _, used := glass_records(r, before, records)
		testing.expectf(t, .Glass in r.features_ready || .Glass in r.features_making, "%s: the glass is made", c.name)
		testing.expectf(t, used == 0 && renderer_pipelines_pending(r) == 0, "%s: %d pipelines of the glass say a pass bound them with no glass in view, %d pending", c.name, used, renderer_pipelines_pending(r))

		got := shown(t, &game, above, {0, 1, 0})
		testing.expectf(t, .Glass in r.features_ready && .Glass not_in r.features_making && r.pipelines[.Glass_Layer] != 0 && r.pipelines[.Glass_Filter] != 0, "%s: once in place the glass draws", c.name)
		testing.expectf(t, abs(got.r - want[int(c.programmed)].r) < 0.01 && abs(got.g - want[int(c.programmed)].g) < 0.01 && abs(got.b - want[int(c.programmed)].b) < 0.01, "%s: as with a renderer that started with all: %v, not %v", c.name, got, want[int(c.programmed)])
		_, _, used = glass_records(r, before, records)
		testing.expectf(t, used > 0 && used < glass, "%s: %d of the %d pipelines of the glass say a pass bound them", c.name, used, glass)
		for &record in records[:glass] {
			name := pipeline_record_name(&record)
			testing.expectf(t, record.state == .Placed && (record.used == {} || time.tick_diff(record.placed, record.used) >= 0), "%s: %s is %v, bound before it was in place", c.name, name, record.state)
			// The pane has no layers of its own and nothing inside: what draws it was bound, not what such glass takes.
			if strings.has_prefix(name, "glass_layer__Grid.frag" if c.programmed else "glass layer +") {testing.expectf(t, record.used != {}, "%s: %s drew the pane and its record has no first use", c.name, name)}
			if strings.has_prefix(name, "glass_inside") || strings.contains(name, "layers") {testing.expectf(t, record.used == {}, "%s: %s has a first use and no pass ran it", c.name, name)}
		}
		testing.expectf(t, rhi.device_validation_errors(game.device) == 0, "%s: validation: %s", c.name, rhi.device_validation_message(game.device))
	}
}

// A floor and over it a pane of glass, of the Grid program when programmed.
@(private = "file")
pane_given :: proc(t: ^testing.T, f: ^Fixture, programmed := false) {
	r := f.renderer
	glass := glass_material({1, 0, 0}, 0.6)
	if grid := program_find(r, "Grid", .Surface); programmed && testing.expect(t, grid != nil, "the tests have the Grid program") {
		glass.program_id = grid.id
		glass.custom_params = program_defaults(grid)
	}
	materials_set(r, {glass})
	sheet := sheet_mesh(r)
	floor := Instance_Desc{object_id = 1, mesh = sheet, transform = placed({}, {20, 1, 20}), tint = {1, 1, 1}}
	pane := Instance_Desc{object_id = 2, mesh = sheet, transform = placed({0, 1, 0}, {2, 1, 2}), material = 1, tint = {1, 1, 1}}
	testing.expect(t, scene_given(r, {floor, pane}, nil, SUN, {}), r.error)
}

// The records of the glass asked for after `before`, into records: how many,
// how many of them the thread of the frames made where it asked (its wait
// began as it asked; one it only waited for later, as a test does, began
// after), and how many trace rays for the glass light or overflow pass.
@(private = "file")
pane_records :: proc(r: ^Renderer, before: u64, records: []Pipeline_Record) -> (glass, waited, traced: int) {
	count, _ := renderer_pipeline_records(r, before, renderer_pipelines_asked(r), records)
	for &record in records[:count] {
		if !record.featured || record.feature != .Glass {continue}
		records[glass] = record
		glass += 1
		waited += int(record.waited != {} && record.waited == record.asked)
		name := pipeline_record_name(&record)
		traced += int(strings.has_prefix(name, "glass_light") || name == "translucent")
	}
	return
}

// With a window and every job of the threads but a few taken, the glass that
// arrives is asked of the threads as far as jobs are free: the thread of the
// frames makes none of it and waits for no compile. What no job was free for
// is asked for when one is, and the glass draws, as with a renderer that
// started with all, once every pipeline is in place. What waits for a job,
// that of the tracer among it, is not refused: a change of other settings
// keeps the tracer meanwhile.
@(test)
glass_asked_for_with_few_jobs_free_blocks_no_frame_and_is_made_when_they_are :: proc(t: ^testing.T) {
	above := Camera{position = {0, 5, 0}, forward = {0, -5, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	whole: Fixture
	if !fixture_init(t, &whole, 96, 64, glass_settings(), reference = {.Lights}) {return}
	pane_given(t, &whole, programmed = true)
	want := shown(t, &whole, above, {0, 1, 0})
	fixture_destroy(&whole)

	FREE :: 2
	game: Fixture
	if !fixture_init(t, &game, 96, 64, glass_settings(), desc = {later = {.Previews, .Debug, .Glass, .Decals}, pipeline_thread = true}, reference = {.Lights}) {return}
	defer fixture_destroy(&game)
	r := game.renderer
	records := make([]Pipeline_Record, PIPELINE_RECORDS, context.temp_allocator)
	pipeline_threads_hold(r, true)
	pipeline_jobs_take(r, 0)
	before := renderer_pipelines_asked(r)
	pane_given(t, &game, programmed = true)
	testing.expect(t, fixture_frame(&game, {camera = above}), r.error)
	testing.expect(t, .Glass not_in r.features_ready && renderer_pipelines_pending(r) > 0,
		"a full queue must not report a complete draw while glass is missing")
	away := above
	away.forward = {0, 1, 0}
	testing.expect(t, fixture_frame(&game, {camera = away}), r.error)
	testing.expect_value(t, renderer_pipelines_pending(r), 0)
	pipeline_jobs_take(r, -1)
	pipeline_jobs_take(r, FREE)
	for at in 0 ..< 3 {
		testing.expect(t, fixture_frame(&game, {camera = above}), r.error)
		glass, waited, _ := pane_records(r, before, records)
		testing.expectf(t, glass == FREE && waited == 0, "frame %d: %d pipelines of the glass were asked for with %d jobs free, and the thread of the frames made %d of them", at, glass, FREE, waited)
		testing.expectf(t, .Glass not_in r.features_ready && r.pipelines[.Glass_Layer] == 0, "frame %d: the glass is not made", at)
	}
	_, _, traced := pane_records(r, before, records)
	hardware, settings := r.hardware_rt, r.settings
	settings.sun_radius *= 2
	testing.expectf(t, traced == 0 && renderer_apply_settings(r, settings) && r.hardware_rt == hardware && r.hardware_rt_note == "",
		"with the pipeline of the tracer waiting for a job (%d asked for), a change of other settings changed the tracer: %s", traced, r.hardware_rt_note)
	// The jobs of the others end: what was left is asked for, and made.
	pipeline_jobs_take(r, -1)
	pipeline_threads_hold(r, false)
	for _ in 0 ..< 8 {
		if .Glass in r.features_ready {break}
		renderer_pipelines_wait(r, all = true)
		testing.expect(t, fixture_frame(&game, {camera = above}), r.error)
	}
	glass, waited, _ := pane_records(r, before, records)
	testing.expectf(t, .Glass in r.features_ready && glass > FREE && waited == 0, "the glass is made: of its %d pipelines the thread of the frames made %d", glass, waited)
	for &record in records[:glass] {testing.expectf(t, record.state == .Placed, "%s is %v", pipeline_record_name(&record), record.state)}
	got := shown(t, &game, above, {0, 1, 0})
	testing.expectf(t, abs(got.r - want.r) < 0.01 && abs(got.g - want.g) < 0.01 && abs(got.b - want.b) < 0.01, "and draws as with a renderer that started with all: %v, not %v", got, want)
	testing.expectf(t, renderer_pipelines_pending(r) == 0, "%d pipelines pending", renderer_pipelines_pending(r))
	testing.expectf(t, rhi.device_validation_errors(game.device) == 0, "validation: %s", rhi.device_validation_message(game.device))
}

// The tracer of the rays changes once the glass is made, with a window: the
// change makes what the tracer it goes to lacks of it, and the first frame
// that draws the glass with that tracer asks for nothing: no pipeline of a
// program that no row of the scene has is made where the frame would wait.
@(test)
glass_made_draws_with_the_other_tracer_and_makes_no_program_of_no_row :: proc(t: ^testing.T) {
	above := Camera{position = {0, 5, 0}, forward = {0, -5, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	game: Fixture
	if !fixture_init(t, &game, 96, 64, glass_settings(), desc = {later = {.Previews, .Debug, .Glass, .Decals}, pipeline_thread = true}, programs = true) {return}
	defer fixture_destroy(&game)
	r := game.renderer
	// Only a device with both tracers changes between them.
	if !r.hardware_rt || !SOFTWARE_TRACER {return}
	pane_given(t, &game)
	for _ in 0 ..< 4 {
		if .Glass in r.features_ready {break}
		testing.expect(t, renderer_frame(r, {camera = above}), r.error)
		renderer_pipelines_wait(r, all = true)
	}
	testing.expect(t, renderer_frame(r, {camera = above}), r.error)
	if !testing.expect(t, .Glass in r.features_ready, "the glass is made, rays traced by hardware") {return}
	settings := r.settings
	settings.trace_mode = .Software
	testing.expect(t, renderer_apply_settings(r, settings) && !r.hardware_rt, r.error)
	before := renderer_pipelines_asked(r)
	for _ in 0 ..< 2 {testing.expect(t, renderer_frame(r, {camera = above}), r.error)}
	testing.expectf(t, .Glass in r.features_ready && renderer_pipelines_pending(r) == 0, "the glass draws, rays traced by software, short of %d pipelines", renderer_pipelines_pending(r))
	records := make([]Pipeline_Record, PIPELINE_RECORDS, context.temp_allocator)
	count, _ := renderer_pipeline_records(r, before, renderer_pipelines_asked(r), records)
	programs := 0
	for &record in records[:count] {
		if !strings.contains(pipeline_record_name(&record), "__") {continue}
		if programs == 0 {testing.expectf(t, false, "%s, of a program no row has, was made by %v: the frame waited for it %v", pipeline_record_name(&record), record.asker, record.waited != {})}
		programs += 1
	}
	testing.expectf(t, programs == 0, "the frames after the change made %d pipelines of programs no row has", programs)
	testing.expectf(t, rhi.device_validation_errors(game.device) == 0, "validation: %s", rhi.device_validation_message(game.device))
}

// The tracer of the rays changes while the threads make the glass, the driver
// taking its time. A pipeline the threads still make is not one the device
// refused: a change of other settings keeps the tracer, and a change of
// tracer waits for no compile. The frames of the tracer it goes to are short
// of what both tracers draw the glass with and of nothing asked for the one
// it left, which the threads still make, for when it returns: back to it,
// the frames are short of that too. Once all is in place the glass draws.
@(test)
glass_asked_of_the_threads_follows_a_change_of_tracer :: proc(t: ^testing.T) {
	above := Camera{position = {0, 5, 0}, forward = {0, -5, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	game: Fixture
	if !fixture_init(t, &game, 96, 64, glass_settings(), desc = {later = {.Previews, .Debug, .Glass, .Decals}, pipeline_thread = true}, programs = true) {return}
	defer fixture_destroy(&game)
	r := game.renderer
	if !r.hardware_rt || !SOFTWARE_TRACER {return}
	records := make([]Pipeline_Record, PIPELINE_RECORDS, context.temp_allocator)
	pipeline_threads_hold(r, true)
	defer pipeline_threads_hold(r, false)
	before := renderer_pipelines_asked(r)
	pane_given(t, &game)
	testing.expect(t, renderer_frame(r, {camera = above}), r.error)
	glass, waited, traced := pane_records(r, before, records)
	testing.expectf(t, .Glass in r.features_making && glass > traced && traced == 2 && waited == 0, "the threads were asked for %d pipelines of the glass, %d of them of the hardware tracer", glass, traced)
	// With the pipelines of the hardware tracer taken for refused, a change
	// of settings would wait for every compile: the test would not end.
	if !testing.expectf(t, tracer_missing(r, .Hardware) == "", "%s, which the threads still make, counts as one the device did not make", tracer_missing(r, .Hardware)) {return}

	settings := r.settings
	settings.sun_radius *= 2
	testing.expect(t, renderer_apply_settings(r, settings) && r.hardware_rt, "a change of other settings keeps the rays traced by hardware")
	testing.expect_value(t, r.hardware_rt_note, "")

	r.features_short += {.Glass}
	settings.trace_mode = .Software
	testing.expect(t, renderer_apply_settings(r, settings) && !r.hardware_rt, r.error)
	testing.expect(t, r.features_short == {})
	for _ in 0 ..< 2 {testing.expect(t, renderer_frame(r, {camera = above}), r.error)}
	testing.expectf(t, renderer_pipelines_pending(r) == glass - traced, "rays traced by software, the frames are short of %d pipelines, not of the %d both tracers draw the glass with", renderer_pipelines_pending(r), glass - traced)
	testing.expect(t, .Glass not_in r.features_ready, "the glass is not made yet")

	settings.trace_mode = .Hardware
	testing.expect(t, renderer_apply_settings(r, settings) && r.hardware_rt, r.error)
	for _ in 0 ..< 2 {testing.expect(t, renderer_frame(r, {camera = above}), r.error)}
	testing.expectf(t, renderer_pipelines_pending(r) == glass, "back to hardware, the frames are short of %d pipelines of the %d of the glass", renderer_pipelines_pending(r), glass)
	again, _, _ := pane_records(r, before, records)
	testing.expectf(t, again == glass, "the changes of tracer asked the threads for %d more pipelines of the glass", again - glass)

	pipeline_threads_hold(r, false)
	renderer_pipelines_wait(r, all = true)
	for _ in 0 ..< 2 {testing.expect(t, renderer_frame(r, {camera = above}), r.error)}
	testing.expectf(t, .Glass in r.features_ready && r.hardware_rt && renderer_pipelines_pending(r) == 0, "in place, the glass draws: %d pending", renderer_pipelines_pending(r))
	testing.expectf(t, rhi.device_validation_errors(game.device) == 0, "validation: %s", rhi.device_validation_message(game.device))
}

// The layers of a glass material lie over it as over an opaque base. Seen
// where it mirrors the sun, a coated, fuzzy or anisotropic pane over nothing
// sends what a black opaque surface with the same layers does, since glass
// diffuses nothing, and not what a pane without them does. A tinted coat
// filters what shows through, crossed once.
@(test)
glass_wears_the_layers_of_its_material :: proc(t: ^testing.T) {
	f: Fixture
	// The base of the glass reflects as Fresnel says for its index, the opaque one by Schlick from its F0 (about
	// 1.18 of it here): the layers are compared, so each pane may outshine its opaque twin by no more than
	// their bases do, and by no less than nothing (a coat reflects by Schlick on both)
	// (glass_filters_the_scene_where_a_coat_covers_it compares the Fresnel of the base).
	if !fixture_init(t, &f, 64, 64, glass_settings(), reference = {.Lights}) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	pane := glass_material({1, 1, 1}, 1, 0.5)
	black := DEFAULT_MATERIAL
	black.base_color = {0, 0, 0}
	black.roughness = 0.5
	layered :: proc(base: Material_Desc, which: int) -> Material_Desc {
		m := base
		switch which {
		case 1: m.coat.weight, m.coat.roughness = 1, 0.15
		case 2: m.fuzz = {weight = 1, color = {1, 1, 1}, roughness = 0.5}
		case 3: m.anisotropy.amount = 0.8
		}
		return m
	}
	NAMES :: [4]string{"plain", "coat", "fuzz", "anisotropy"}
	// Smooth enough for the sun not to shine in them seen from above.
	clear := glass_material({1, 1, 1}, 1, 0.2)
	tinted := layered(clear, 1)
	tinted.coat.color = {1, 0.25, 0.25}
	// A pane that transmits diffusely: glass_light lights its back (Translucent.transmits), and only then.
	leafy := pane
	leafy.diffuse_transmission = {weight = 1, color = {1, 1, 1}}
	materials: [11]Material_Desc
	for i in 0 ..< 4 {materials[i], materials[4 + i] = layered(pane, i), layered(black, i)}
	materials[8], materials[9], materials[10] = clear, tinted, leafy
	materials_set(r, materials[:])
	sheet := sheet_mesh(r)
	mirror := Camera{position = {-3, 3, 0}, forward = {3, -3, 0}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	seen :: proc(t: ^testing.T, f: ^Fixture, sheet: Mesh_Handle, material: int, camera: Camera) -> Vec3 {
		scene_given(f.renderer, {{object_id = 1, mesh = sheet, transform = placed({}, {4, 1, 4}), material = Material_Handle(material + 1), tint = {1, 1, 1}}}, nil, SUN, {})
		return shown(t, f, camera, {})
	}
	plain := seen(t, &f, sheet, 0, mirror)
	base := plain.x / seen(t, &f, sheet, 4, mirror).x // how much the base of glass outshines the opaque one
	for name, i in NAMES {
		glass := seen(t, &f, sheet, i, mirror)
		testing.expectf(t, len(r.scene.translucent) == 1 && r.scene.translucent[0].layered == (i > 0) && !r.scene.translucent[0].transmits, "%s: the pane is glass, with layers or without, and transmits nothing diffusely", name)
		opaque := seen(t, &f, sheet, 4 + i, mirror)
		ratio := glass.x / opaque.x
		testing.expectf(t, ratio > 0.95 && ratio < 1.05 * base && abs(glass.x - glass.z) <= 0.05 * glass.x + 2e-3, "%s: glass %v, black opaque surface %v (%v of it), the bases %v", name, glass, opaque, ratio, base)
		// The fuzz changes least there: it takes a few percent of the lobe and adds its sheen.
		if i > 0 {testing.expectf(t, abs(glass.x - plain.x) > 0.03 * plain.x, "%s: the layer shows on glass: %v, without it %v", name, glass, plain)}
	}

	floor := Instance_Desc{object_id = 1, mesh = sheet, transform = placed({}, {20, 1, 20}), tint = {1, 1, 1}}
	above := Camera{position = {0, 5, 0}, forward = {0, -5, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	over := proc(t: ^testing.T, f: ^Fixture, floor: Instance_Desc, sheet: Mesh_Handle, material: int, camera: Camera) -> Vec3 {
		scene_given(f.renderer, {floor, {object_id = 2, mesh = sheet, transform = placed({0, 1, 0}, {2, 1, 2}), material = Material_Handle(material + 1), tint = {1, 1, 1}}}, nil, SUN, {})
		return shown(t, f, camera, {0, 1, 0})
	}
	// The pane that transmits diffusely is marked so: glass_light lights its back, and compiles without the back
	// (MIRAI_GLASS_LIGHT_FRONT) only while no glass in sight is.
	seen(t, &f, sheet, 10, mirror)
	testing.expectf(t, len(r.scene.translucent) == 1 && r.scene.translucent[0].transmits, "the pane that transmits diffusely is marked")
	through := over(t, &f, floor, sheet, 8, above)
	filtered := over(t, &f, floor, sheet, 9, above)
	// The coat leaves the square root of its color crossed once face on, and
	// reflects about as much as the glass under it would without it.
	testing.expectf(t, abs(filtered.x - through.x) < 0.03 * through.x && abs(filtered.y - 0.5 * filtered.x) < 0.02 * filtered.x && abs(filtered.y - filtered.z) < 0.01 * filtered.x,
		"a tinted coat filters the floor through glass: %v, without it %v", filtered, through)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

@(test)
glass_solid_filters_once_and_absorbs :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 96, 64, glass_settings(), reference = {.Lights}) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	green := glass_material({0.2, 1, 0.2}, 1, 0.05)
	green.thickness = 0.5
	smoky := glass_material({1, 1, 1}, 1, 0.05)
	smoky.thickness = 0.5
	smoky.attenuation_color = {1, 1, 0.25}
	smoky.attenuation_distance = 0.5
	materials_set(r, {green, smoky, glass_material({1, 1, 1}, 1, 0.05)})
	sheet, box := sheet_mesh(r), box_mesh(r)
	floor := Instance_Desc{object_id = 1, mesh = sheet, transform = placed({}, {20, 1, 20}), tint = {1, 1, 1}}
	block := Instance_Desc{object_id = 2, mesh = box, transform = placed({0, 1, 0}, {2, 0.5, 2}), material = 1, tint = {1, 1, 1}}
	pane := Instance_Desc{object_id = 3, mesh = sheet, transform = placed({0, 2, 0}, {3, 1, 3}), material = 3, tint = {1, 1, 1}}
	above := Camera{position = {0, 5, 0}, forward = {0, -5, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	scene_given(r, {floor}, nil, SUN, {})
	open := shown(t, &f, above, {0, 1, 0})
	scene_given(r, {floor, pane}, nil, SUN, {})
	paned := shown(t, &f, above, {})
	// An instance that mirrors its mesh shows the faces its twin shows. Behind
	// a pane, the forward pass draws the solid: here one sunk in the floor,
	// which hides its back face, so only the face the view enters filters it.
	for mirrored in ([2]bool{false, true}) {
		scale := Vec3{-2 if mirrored else 2, 0.5, 2}
		block.transform = placed({0, 1, 0}, scale)
		scene_given(r, {floor, block}, nil, SUN, {})
		through := shown(t, &f, above, {0, 1, 0})
		testing.expectf(t, abs(through.g - 0.96 * open.g) < 0.04 && abs(through.r - 0.2 * 0.96 * open.r) < 0.03, "mirrored %v: the two faces of a solid are one filter: %v over %v", mirrored, through, open)
		rhi.device_wait_idle(f.device)
		depths := make([]f32, int(r.targets.width * r.targets.height), context.temp_allocator)
		testing.expect(t, golden_read_texture(f.device, r.targets.glass[0].depth, mem.slice_data_cast([]u8, depths)), rhi.device_error(f.device))
		center := glass_pixel(r, above, {0, 1, 0})
		depth := depths[center.y * int(r.targets.width) + center.x]
		testing.expectf(t, abs(depth - 3.75) < 0.02, "mirrored %v: the layer is the face where the view enters the solid: depth %v", mirrored, depth)
		sunk := block
		sunk.transform = placed({}, scale)
		scene_given(r, {floor, sunk, pane}, nil, SUN, {})
		behind := shown(t, &f, above, {})
		testing.expectf(t, abs(behind.g - 0.96 * paned.g) < 0.04 && abs(behind.r - 0.2 * 0.96 * paned.r) < 0.03, "mirrored %v: behind a pane the face the view enters filters the floor: %v over %v", mirrored, behind, paned)
	}
	block.transform = placed({0, 1, 0}, {2, 0.5, 2})
	block.material = 2
	scene_given(r, {floor, block}, nil, SUN, {})
	absorbed := shown(t, &f, above, {0, 1, 0})
	testing.expectf(t, abs(absorbed.r - 0.96 * open.r) < 0.04 && abs(absorbed.b - 0.25 * 0.96 * open.b) < 0.03, "half a unit of the solid leaves a quarter of the blue: %v over %v", absorbed, open)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// The rays of the indirect light go through glass: a room lit by the sky
// through a sheet of red glass takes the light of the sky white.
@(test)
glass_lets_the_indirect_light_through_uncolored :: proc(t: ^testing.T) {
	settings := glass_settings()
	settings.gi_enabled = true
	f: Fixture
	if !fixture_init(t, &f, 96, 64, settings, reference = {.Lights}) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	materials_set(r, {glass_material({1, 0.2, 0.2}, 1, 0.05)})
	sheet, box := sheet_mesh(r), box_mesh(r)
	// A closed white room under the glass, lit by the sky alone.
	white := Vec3{0.9, 0.9, 0.9}
	room := []Instance_Desc{
		{object_id = 1, mesh = box, transform = placed({0, -0.1, 0}, {6, 0.2, 6}), tint = white},
		{object_id = 2, mesh = box, transform = placed({-3.1, 1.6, 0}, {0.2, 3.4, 6.4}), tint = white},
		{object_id = 3, mesh = box, transform = placed({3.1, 1.6, 0}, {0.2, 3.4, 6.4}), tint = white},
		{object_id = 4, mesh = box, transform = placed({0, 1.6, -3.1}, {6.4, 3.4, 0.2}), tint = white},
		{object_id = 5, mesh = box, transform = placed({0, 1.6, 3.1}, {6.4, 3.4, 0.2}), tint = white},
		{object_id = 6, mesh = sheet, transform = placed({0, 3.2, 0}, {6.4, 1, 6.4}), material = 1, tint = {1, 1, 1}},
	}
	camera := Camera{position = {0, 2.5, 2.5}, forward = {0, -2.5, -2.5}, up = {0, 1, 0}, fov_y = 70, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	floor := glass_pixel(r, camera, {0, 0.001, 0})
	for provider in ([]Trace_Mode{.Software, .Hardware}) {
		if !fixture_traces(r, provider) {continue}
		settings := r.settings
		settings.trace_mode = provider
		testing.expect(t, renderer_apply_settings(r, settings))
		scene_given(r, room, nil, {}, {sky = {1, 1, 1}})
		for _ in 0 ..< 48 {testing.expect(t, fixture_frame(&f, {camera = camera, inspection = {mode = .Indirect}}), r.error)}
		light := read_halves(t, &f, r.targets.display, floor)
		testing.expectf(t, light.r > 0.05 && abs(light.g - light.r) < 0.1 * light.r, "%v: the glass leaves the light of the sky white: %v", provider, light)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A solid that is not a pane is crossed as a slab as thick as its material:
// a ball of glass moves the wall behind it aside, without turning it over.
@(test)
glass_ball_shows_the_scene_behind_it_across_a_slab :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 128, 96, glass_settings(), reference = {.Lights}) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	clear := glass_material({1, 1, 1}, 1, 0.05)
	clear.thickness = 1
	materials_set(r, {clear})
	sheet, ball := sheet_mesh(r), ball_mesh(r)
	// A wall that glows red on the left and blue on the right.
	red := Instance_Desc{object_id = 1, mesh = sheet, transform = standing({-4, 1, -4}, 8, 12), tint = {0, 0, 0}, emission = {1, 0, 0}}
	blue := Instance_Desc{object_id = 2, mesh = sheet, transform = standing({4, 1, -4}, 8, 12), tint = {0, 0, 0}, emission = {0, 0, 1}}
	lens := Instance_Desc{object_id = 3, mesh = ball, transform = placed({0, 1, 0}, {2, 2, 2}), material = 1, tint = {1, 1, 1}}
	camera := Camera{position = {0, 1, 6}, forward = {0, 0, -6}, up = {0, 1, 0}, fov_y = 40, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	scene_given(r, {red, blue, lens}, nil, {}, {})
	through_left := shown(t, &f, camera, {-0.4, 1, 0})
	through_right := shown(t, &f, camera, {0.4, 1, 0})
	testing.expectf(t, through_left.r > 0.7 && through_left.b < 0.1 && through_right.b > 0.7 && through_right.r < 0.1,
		"a ball of glass shows the wall behind it as it stands: %v on its left, %v on its right", through_left, through_right)
	beside := shown(t, &f, camera, {-1.6, 1, 0})
	testing.expectf(t, beside.r > 0.9 && beside.b < 0.05, "beside the ball the wall is where it was: %v", beside)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

@(test)
glass_pane_shows_what_a_ray_through_it_finds :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 256, 192, glass_settings(), reference = {.Lights}) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	clear := glass_material({1, 1, 1}, 1, 0.05)
	clear.thickness = 0.4
	materials_set(r, {clear})
	// The same box twice: the loose vertex of the second lies between its top
	// and its bottom, so only the first is a pane; the second is crossed as a
	// slab as thick as its material, as thick as the box.
	sheet, slab, solid := sheet_mesh(r), box_mesh(r), box_mesh(r, Vec3{0.5, 0.1, 0.2})
	// A floor that glows red where x < 0 and blue where x > 0.
	red := Instance_Desc{object_id = 1, mesh = sheet, transform = placed({-5, 0, 0}, {10, 1, 10}), tint = {0, 0, 0}, emission = {1, 0, 0}}
	blue := Instance_Desc{object_id = 2, mesh = sheet, transform = placed({5, 0, 0}, {10, 1, 10}), tint = {0, 0, 0}, emission = {0, 0, 1}}
	pane := Instance_Desc{object_id = 3, mesh = slab, transform = placed({0, 0.6, 0}, {3, 0.4, 3}), material = 1, tint = {1, 1, 1}}
	camera := Camera{position = {2.5, 3, 0}, forward = {-2.5, -3, 0}, up = {0, 1, 0}, fov_y = 40, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	// About 40 degrees from straight down, the view leaves the pane 15 cm
	// nearer the camera than it would go without it.
	at := [4]f32{-0.3, -0.2, -0.05, 0.05}
	scene_given(r, {red, blue, pane}, nil, {}, {})
	seen: [4]Vec3
	for &c, i in seen {c = shown(t, &f, camera, {at[i], 0, 0})}
	testing.expectf(t, seen[1].r > 0.7 && seen[1].b < 0.1 && seen[2].b > 0.7 && seen[2].r < 0.1, "the edge of the floor shows moved aside: %v at -20 cm, %v at -5 cm", seen[1], seen[2])
	pane.mesh = solid
	scene_given(r, {red, blue, pane}, nil, {}, {})
	for c, i in seen {
		solid := shown(t, &f, camera, {at[i], 0, 0})
		testing.expectf(t, abs(c.r - solid.r) < 0.05 && abs(c.b - solid.b) < 0.05, "at %v m the pane shows %v and the solid %v", at[i], c, solid)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

@(test)
glass_rough_scatters_what_shows_through :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 128, 96, glass_settings(), reference = {.Lights}) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	materials_set(r, {glass_material({1, 1, 1}, 1, 0.05), glass_material({1, 1, 1}, 1, 0.7)})
	sheet := sheet_mesh(r)
	red := Instance_Desc{object_id = 1, mesh = sheet, transform = standing({-4, 1, -4}, 8, 12), tint = {0, 0, 0}, emission = {1, 0, 0}}
	blue := Instance_Desc{object_id = 2, mesh = sheet, transform = standing({4, 1, -4}, 8, 12), tint = {0, 0, 0}, emission = {0, 0, 1}}
	pane := Instance_Desc{object_id = 3, mesh = sheet, transform = standing({0, 1, 0}, 6, 4), material = 1, tint = {1, 1, 1}}
	camera := Camera{position = {0, 1, 5}, forward = {0, 0, -5}, up = {0, 1, 0}, fov_y = 50, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	// A point of the wall a hand's width into its red half.
	point := Vec3{-0.12, 1, 0}
	scene_given(r, {red, blue, pane}, nil, {}, {})
	sharp := shown(t, &f, camera, point)
	testing.expectf(t, sharp.r > 0.85 && sharp.b < 0.05, "smooth glass shows the wall as it is: %v", sharp)
	pane.material = 2
	scene_given(r, {red, blue, pane}, nil, {}, {})
	frosted := shown(t, &f, camera, point)
	testing.expectf(t, frosted.r > 0.3 && frosted.b > 0.1, "frosted glass mixes in the blue beside it: %v", frosted)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// The cull pass turns the glass passes off while every blended instance is
// hidden, with the same two-phase test as the opaque draws.
@(test)
glass_behind_a_wall_shows_the_frame_the_wall_goes :: proc(t: ^testing.T) {
	f: Fixture
	settings := glass_settings()
	if !fixture_init(t, &f, 96, 64, settings, reference = {.Lights}) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	materials_set(r, {glass_material({1, 0, 0}, 0.6)})
	sheet := sheet_mesh(r)
	floor := Instance_Desc{object_id = 1, mesh = sheet, transform = placed({}, {20, 1, 20}), tint = {1, 1, 1}}
	pane := Instance_Desc{object_id = 2, mesh = sheet, transform = placed({0, 1, 0}, {2, 1, 2}), material = 1, tint = {1, 1, 1}}
	wall := Instance_Desc{object_id = 3, mesh = sheet, transform = placed({0, 2, 0}, {8, 1, 8}), tint = {1, 1, 1}}
	above := Camera{position = {0, 5, 0}, forward = {0, -5, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	scene_given(r, {floor, pane, wall}, nil, SUN, {})
	hidden := shown(t, &f, above, {0, 1, 0}, 4)
	testing.expectf(t, abs(hidden.r - hidden.g) < 0.01 && hidden.r > 0.5, "the wall hides the glass: %v", hidden)
	// The draw of the pane, the one blended instance of the view (translucent_draws.comp).
	pane_indices :: proc(f: ^Fixture) -> u32 {
		draw: [1]rhi.Draw_Indexed_Indirect
		if !rhi.buffer_read_slice(f.device, f.renderer.scene.translucent_draws, 0, draw[:]) {return max(u32)}
		return draw[0].index_count
	}
	testing.expect_value(t, pane_indices(&f), 0)
	scene_given(r, {floor, pane}, nil, SUN, {})
	first := shown(t, &f, above, {0, 1, 0}, 1)
	settled := shown(t, &f, above, {0, 1, 0}, 3)
	testing.expectf(t, first.g < 0.6 * first.r && abs(first.r - settled.r) < 0.02 && abs(first.g - settled.g) < 0.02, "the glass is there in the first frame without the wall: %v, then %v", first, settled)
	testing.expectf(t, pane_indices(&f) > 0, "without the wall the pane is drawn")
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

@(test)
glass_passes_preserve_the_image_past_the_command_budget :: proc(t: ^testing.T) {
	f: Fixture
	settings := glass_settings()
	settings.glass_layers = 2
	if !fixture_init(t, &f, 32, 24, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	if !testing.expect(t, materials_set(r, {
		glass_material({1, 0.8, 0.8}, 0.2),
		glass_material({0.4, 1, 0.8}, 0.5),
		glass_material({0.8, 0.4, 1}, 0.7),
	}), r.error) {return}
	sheet := sheet_mesh(r)
	camera := Camera{position = {0, 0, 6}, forward = {0, 0, -1}, up = {0, 1, 0},
		fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	FILLERS :: 6000
	instances := make([]Instance_Desc, FILLERS + 5, context.temp_allocator)
	for z, i in ([4]f32{3, 2, 1, -1}) {
		instances[i] = {object_id = u64(i + 1), mesh = sheet, material = Material_Handle(i % 3 + 1),
			transform = standing({0, 0, z}, 2, 2), tint = 1}
	}
	for &inst, i in instances[4:] {
		inst = {object_id = u64(i + 5), mesh = sheet, material = 1,
			transform = standing({2, 0, 0}, 0.01, 0.01), tint = 1}
	}
	instances[len(instances) - 1].transform = standing({100, 0, 0}, 1, 1)
	env := Environment{background = {0.4, 0.4, 0.4}, use_background = true}
	if !testing.expect(t, scene_given(r, instances[:4], nil, SUN, env), r.error) {return}
	expected := shown(t, &f, camera, {}, count = 1)
	if !testing.expect(t, scene_given(r, instances, nil, SUN, env), r.error) {return}
	actual := shown(t, &f, camera, {}, count = 1)
	delta := actual - expected
	testing.expectf(t, max(abs(delta.x), abs(delta.y), abs(delta.z)) < 0.002,
		"split glass passes changed the center pixel: %v, expected %v", actual, expected)
	testing.expect_value(t, rhi.device_error(f.device), "")
	view, projection, _ := camera_matrices(camera, 32.0 / 24.0)
	frame := Gpu_Frame{frustum = frustum_from_eye(projection * matrix_from_eye(view), camera.position),
		camera_position = {0, 0, 6, camera.near}, layers = LAYERS_ALL}
	pass := Pass{r = r}
	testing.expect_value(t, len(glass_visible(&pass, &frame)), FILLERS + 4)
}

@(test)
glass_cost_counts_only_forward_fragments_by_mesh_and_material :: proc(t: ^testing.T) {
	f: Fixture
	settings := glass_settings()
	settings.glass_layers = 2
	if !fixture_init(t, &f, 32, 24, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	glass := glass_material({0.8, 0.6, 0.4}, 0.5)
	if !testing.expect(t, materials_set(r, {glass, glass, glass, glass}), r.error) {return}
	sheet := sheet_mesh(r)
	camera := Camera{position = {0, 0, 6}, forward = {0, 0, -1}, up = {0, 1, 0},
		fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	instances: [5]Instance_Desc
	for z, i in ([5]f32{3, 2, 1, 0, 0}) {
		x := f32(100) if i == 4 else 0
		instances[i] = {object_id = u64(i + 1), mesh = sheet, material = Material_Handle(min(i, 3) + 1),
			transform = standing({x, 0, z}, 20, 20), tint = 1}
	}
	if !testing.expect(t, scene_given(r, instances[:], nil, SUN, {}), r.error) {return}
	if !testing.expect(t, renderer_frame(r, {camera = camera}), r.error) {return}
	if !testing.expect_value(t, renderer_cost_ask(r), "") {return}
	cost: Cost
	ready := false
	for _ in 0 ..< 8 {
		if !testing.expect(t, renderer_frame(r, {camera = camera}), r.error) {return}
		if cost, ready = renderer_cost(r); ready {break}
	}
	if !testing.expect(t, ready, "the forward fragment count never came") {return}
	pixels := r.targets.width * r.targets.height
	for row, i in cost.materials[1:5] {
		testing.expect_value(t, row.pixels, 0)
		testing.expect_value(t, row.translucent_fragments, pixels if i >= 2 else 0)
	}
	testing.expect_value(t, cost.meshes[sheet].translucent_fragments, 2 * pixels)
}

@(test)
glass_frames_stay_allocation_free :: proc(t: ^testing.T) {
	f: Fixture
	settings := glass_settings()
	settings.gi_enabled = true
	settings.glass_layers = 2
	if !fixture_init(t, &f, 96, 64, settings, reference = {.Lights}) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	solid := glass_material({0.96, 0.98, 1}, 1, 0.05)
	solid.thickness = 0.5
	materials_set(r, {solid, glass_material({1, 0.8, 0.8}, 1)})
	sheet, box := sheet_mesh(r), box_mesh(r)
	instances := []Instance_Desc{
		{object_id = 1, mesh = sheet, transform = placed({}, {20, 1, 20}), tint = {1, 1, 1}},
		{object_id = 2, mesh = box, transform = placed({0, 1, 0}, {2, 0.5, 2}), material = 1, tint = {1, 1, 1}},
		{object_id = 3, mesh = sheet, transform = placed({0, 2, 0}, {2, 1, 2}), material = 2, tint = {1, 1, 1}},
		{object_id = 4, mesh = sheet, transform = placed({0, 0.5, 0}, {2, 1, 2}), material = 2, tint = {1, 1, 1}},
	}
	scene_given(r, instances, []Light_Desc{{position = {1, 3, 1}, color = {1, 1, 1}, intensity = 8 * math.PI, range = 10, indirect = 1, scattering = 1}}, SUN, {})
	camera := Camera{position = {0, 5, 0.5}, forward = {0, -5, -0.5}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 4 {testing.expect(t, fixture_frame(&f, {camera = camera}), r.error)}
	targets := [2]rhi.Texture{r.targets.scene_copy, r.targets.glass[1].depth}
	testing.expect(t, targets[0] != 0 && targets[1] != 0, "both layers have their targets")
	tracking: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracking, context.allocator)
	defer mem.tracking_allocator_destroy(&tracking)
	{
		context.allocator = mem.tracking_allocator(&tracking)
		for _ in 0 ..< 8 {testing.expect(t, fixture_frame(&f, {camera = camera}), r.error)}
	}
	testing.expect_value(t, tracking.total_allocation_count, 0)
	testing.expect_value(t, [2]rhi.Texture{r.targets.scene_copy, r.targets.glass[1].depth}, targets)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// The water grid shifts under a still view of a moving floor, then the
// view pans. Thin windows retain the motion and depth of the floor.
@(test)
taa_follows_the_water_surface_across_grid_recentres :: proc(t: ^testing.T) {
	W :: 96
	H :: 64
	settings := glass_settings()
	settings.taa = true
	f: Fixture
	if !fixture_init(t, &f, W, H, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	sheet := sheet_mesh(r)
	water := glass_material(1, 1, 0.02)
	water.thickness, water.attenuation_distance, water.attenuation_color = 1, 1, {0.01, 0.02, 0.03}
	testing.expect(t, materials_set(r, {water, glass_material(1, 1, 0.02)}), r.error)
	frames := make([]f16, W * H, context.temp_allocator)
	color := make([]f16, W * H * 4, context.temp_allocator)
	centre :: H / 2 * W + W / 2
	for thin in ([2]bool{false, true}) {
		camera := Camera{position = {0, 5, 0}, forward = {0, -1, 0}, up = {0, 0, -1},
			fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
		for step in 0 ..< 20 {
			floor := Instance_Desc{object_id = 1, mesh = sheet, tint = 1, transform = placed({-0.5 * f32(step), 0, 0}, {50, 1, 50})}
			layer := Instance_Desc{object_id = 2, mesh = sheet, tint = 1, material = 2 if thin else 1,
				transform = placed({f32(step / 4), 3, 0}, {30, 1, 30})}
			testing.expect(t, scene_update(r, 0, {floor, layer}, true), r.error)
			testing.expect(t, fixture_frame(&f, {camera = camera, camera_cut = step == 0}), r.error)
		}
		rhi.device_wait_idle(f.device)
		turn := (r.main.frames - 1) % 2
		testing.expect(t, golden_read_texture(f.device, r.main.targets.taa[turn], mem.slice_data_cast([]u8, color)))
		testing.expect(t, golden_read_texture(f.device, r.main.targets.taa_frames[turn], mem.slice_data_cast([]u8, frames)))
		depth, kept := f32(color[4 * centre + 3]), f32(frames[centre])
		testing.expectf(t, depth == (5 if thin else 2) && (kept < 9 if thin else kept > 14),
			"thin %v: depth %v, frames %v", thin, depth, kept)
		if thin {continue}
		camera.position.x += 0.4
		testing.expect(t, fixture_frame(&f, {camera = camera}), r.error)
		rhi.device_wait_idle(f.device)
		testing.expect(t, golden_read_texture(f.device, r.main.targets.taa_frames[1 - turn], mem.slice_data_cast([]u8, frames)))
		testing.expectf(t, f32(frames[centre]) < 9, "the camera moves relative to the water: %v", frames[centre])
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A real refracting pane separates two media. The ray through it keeps
// the absorption behind the opening, independent of the order of the rooms.
@(test)
water_beyond_a_window_begins_at_the_last_dry_wall :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 96, 64, glass_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	water := glass_material(1, 1, 0.02)
	water.thickness, water.attenuation_distance = 1, 4
	water.attenuation_color = {0.12, 0.5, 1}
	pane := glass_material(1, 1, 0.01)
	pane.thickness, pane.ior = 0.04, 1.5
	testing.expect(t, materials_set(r, {water, pane}), r.error)
	sheet := sheet_mesh(r)
	sea := Instance_Desc{object_id = 23, mesh = sheet, material = 1, tint = 1,
		transform = placed({0, 12, 0}, {60, 1, 60})}
	glass := Instance_Desc{object_id = 24, mesh = box_mesh(r), material = 2, tint = 1,
		transform = placed({0, 0, -2}, {6, 6, 0.04})}
	camera := Camera{forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 40,
		near = 0.05, far = 10, exposure = UNIT_EXPOSURE}
	testing.expect(t, scene_given(r, {sea, glass}, nil, {}, {sky = 1}), r.error)
	dry := shown(t, &f, camera, {0, 0, -2})
	short := [3]Vec4{{0.25, 0, 0, 0}, {0, 0.25, 0, 0}, {0, 0, 0.25, 0}}
	// The long axis of the second cabin is turned along the view.
	long := [3]Vec4{{0, 0, -0.0625, 0}, {0, 0.25, 0, 0}, {0.25, 0, 0, 0}}
	next := short
	next[2].w = 1.25 // dry between 3 and 7 m, beyond a metre of water
	Case :: struct {cuts: [][3]Vec4, wet: f32}
	cases := [?]Case{{{short}, 8}, {{short, long}, 2}, {{long, short}, 2},
	                 {nil, 10}, {{next}, 6}, {{short, next}, 4}, {{next, short}, 4}}
	for layers in 1 ..= GLASS_LAYERS_MAX {
		settings := r.settings
		settings.glass_layers = u32(layers)
		testing.expect(t, renderer_apply_settings(r, settings), r.error)
		for sample, i in cases {
			frame_solid_top(r, 23, 0, {}, 12, sample.cuts)
			c := shown(t, &f, camera, {0, 0, -2}, 1)
			expected := math.pow(f32(0.5), sample.wet / water.attenuation_distance)
			testing.expectf(t, c.r < c.g && abs(c.g / dry.g - expected) < 0.05 &&
				abs(c.b / dry.b - 1) < 0.02, "layers %v, rooms %v: %v against dry %v", layers, i, c, dry)
		}
		// At the waterline one half of the same pane looks out into air.
		// With the room submerged both halves must see water.
		for y in ([]f32{-0.3, 0.3}) {
			// The sky varies with elevation. Compare the same ray in dry air.
			at := Vec3{0, y, -2}
			air := shown(t, &f, camera, at, 1)
			for level in ([]f32{0, 12}) {
				frame_solid_top(r, 23, 0, {}, level, {short})
				c := shown(t, &f, camera, at, 1)
				expected := f32(1) if level == 0 && y > 0 else f32(0.25)
				testing.expectf(t, abs(c.g / air.g - expected) < 0.05 && abs(c.b / air.b - 1) < 0.02,
				                "layers %v, top %v, y %v: %v against dry %v", layers, level, y, c, air)
			}
		}
	}
	testing.expect_value(t, rhi.device_validation_errors(f.device), 0)
}

// From inside a block of water: straight up the view leaves it into the sky,
// past the critical angle the top reflects the floor inside, and the water
// absorbs what the view crosses of it from the camera.
@(test)
glass_seen_from_inside_bends_out_reflects_past_the_critical_angle_absorbs_and_scatters :: proc(t: ^testing.T) {
	f: Fixture
	// What a back face reflects inside comes from the probe volume.
	inside_settings := glass_settings()
	inside_settings.gi_enabled = true
	if !fixture_init(t, &f, 96, 64, inside_settings, reference = {.Lights}) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	water := glass_material({1, 1, 1}, 1, 0.02)
	water.thickness = 1
	water.ior = 1.33
	murky := water
	murky.attenuation_color = {1, 1, 0.25}
	murky.attenuation_distance = 1
	milky := murky
	milky.scatter_color = {0, 0, 1}
	materials_set(r, {water, murky, milky})
	sheet, box := sheet_mesh(r), box_mesh(r)
	block := Instance_Desc{object_id = 1, mesh = box, transform = placed({}, {40, 4, 40}), material = 1, tint = {1, 1, 1}}
	floor := Instance_Desc{object_id = 2, mesh = sheet, transform = placed({0, -1.9, 0}, {39, 1, 39}), tint = {0.1, 1, 0.1}}
	sky := Environment{sky = {0.1, 0.1, 1}}
	critical := math.asin(f32(1) / 1.33)
	look :: proc(from: Vec3, angle: f32) -> Camera {
		return {position = from, forward = {math.sin(angle), math.cos(angle), 0}, up = {0, 0, 1}, fov_y = 20, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	}
	for provider in ([]Trace_Mode{.Software, .Hardware}) {
		if !fixture_traces(r, provider) {continue}
		settings := r.settings
		settings.trace_mode = provider
		testing.expect(t, renderer_apply_settings(r, settings))
		scene_given(r, {block, floor}, nil, SUN, sky)
		inside := Vec3{0, 0, 0}
		window := look(inside, critical - 0.25)
		// Both views need the floor's reflected light. The first tracer starts with empty probes.
		testing.expect(t, fixture_frame(&f, {camera = window}), r.error)
		warm := r.gi_warm_spread
		for _ in 0 ..< warm {testing.expect(t, fixture_frame(&f, {camera = window}), r.error)}
		testing.expect_value(t, r.gi_warm_spread, 0)
		up := shown(t, &f, window, window.position + window.forward)
		testing.expectf(t, up.b > 2 * up.g && up.b > 0.05, "%v: within the window the view leaves into the sky: %v", provider, up)
		mirror := look(inside, critical + 0.1)
		reflected := shown(t, &f, mirror, mirror.position + mirror.forward)
		testing.expectf(t, reflected.g > 2 * reflected.b && reflected.g > 0.05, "%v: past the critical angle the top reflects the floor inside: %v", provider, reflected)
		// Just within the window, at 48 degrees, a view leaving the water reflects 0.39 as Fresnel says
		// (Tessendorf eq. 62), where Schlick's approximation from F0 gives 0.45; well within it, 0.25 rad
		// below the critical angle, about 0.025. The sky through the edge is 0.61 / 0.975 = 0.63 of that
		// through the middle of the window (0.56 by Schlick).
		edge := look(inside, critical - 0.013)
		exact := shown(t, &f, edge, edge.position + edge.forward)
		testing.expectf(t, exact.b > 0.59 * up.b && exact.b < 0.7 * up.b, "%v: near the critical angle the sky leaves as the exact Fresnel says: %v, 0.63 of %v", provider, exact, up)
		// Looking down at the floor a metre away, with nothing of the glass between.
		down := Camera{position = {0, -0.9, 0}, forward = {0, -1, 0}, up = {0, 0, -1}, fov_y = 30, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
		clear := shown(t, &f, down, {0, -1.9, 0})
		block.material = 2
		scene_given(r, {block, floor}, nil, SUN, sky)
		absorbed := shown(t, &f, down, {0, -1.9, 0})
		testing.expectf(t, clear.g > 0.05 && abs(absorbed.g - clear.g) < 0.02 * clear.g + 1e-3 && abs(absorbed.b - 0.25 * clear.b) < 0.05 * clear.b + 1e-3,
			"%v: a metre of the water leaves a quarter of the blue: %v of %v", provider, absorbed, clear)
		// What it stops of the blue it scatters back towards the eye, lit by the sky and the sun that reach it.
		block.material = 3
		scene_given(r, {block, floor}, nil, SUN, sky)
		scattered := shown(t, &f, down, {0, -1.9, 0})
		testing.expectf(t, scattered.b > absorbed.b * 1.05 && abs(scattered.g - absorbed.g) < 0.02 * absorbed.g + 1e-3,
			"%v: a solid that scatters adds its color to what it lets through: %v over %v", provider, scattered, absorbed)
		block.material = 1
		// From outside nothing of this applies: the camera over the block sees its top as glass.
		outside := Camera{position = {0, 6, 0.01}, forward = {0, -7.9, -0.01}, up = {0, 0, -1}, fov_y = 30, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
		scene_given(r, {block, floor}, nil, SUN, sky)
		seen := shown(t, &f, outside, {0, -1.9, 0})
		testing.expectf(t, seen.g > 2 * seen.b, "%v: from outside the floor shows through the top: %v", provider, seen)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// The surface of water bends the view of each pixel aside by its tilt, the
// more the deeper what it meets lies, and what the water takes on the way is
// that of the way to what the pixel shows. Over a drop beside a shelf, the
// pixels whose view lands on the shelf show it as bright as the shelf itself,
// moved as far as the shelf lies deep: the edge moves with the surface, not
// cut where the shelf stands. A block over the water, which the view under
// the surface cannot meet, lends none of its color to the water around it.
@(test)
glass_sheet_shows_what_it_bends_the_view_onto :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 256, 192, glass_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	water := glass_material({1, 1, 1}, 1, 0.02)
	water.thickness = 1
	water.ior = 1.33
	water.attenuation_color = {0.3, 0.3, 0.3}
	water.attenuation_distance = 1
	materials_set(r, {water})
	sheet, box := sheet_mesh(r), box_mesh(r)
	// Tilted about Z: its plane bends nothing (sheet_through leaves it out), its tilt alone does.
	TILT :: f32(20 * math.PI / 180)
	surface := placed({}, {40, 1, 40})
	surface[0, 0], surface[0, 1] = 40 * math.cos(TILT), -math.sin(TILT)
	surface[1, 0], surface[1, 1] = 40 * math.sin(TILT), math.cos(TILT)
	SHELF :: f32(-1)
	EDGE :: f32(0.35)
	instances := []Instance_Desc{
		{object_id = 1, mesh = sheet, transform = surface, material = 1, tint = {1, 1, 1}},
		{object_id = 2, mesh = box, transform = placed({0, -7.5, 0}, {30, 1, 30}), tint = {0.02, 0.02, 0.02}},
		// A shelf a metre under the surface, its edges along x -EDGE and EDGE.
		{object_id = 3, mesh = box, transform = placed({0, 0.5 * (SHELF - 7), 0}, {2 * EDGE, SHELF + 7, 4}), tint = {0.8, 0.8, 0.8}},
		// A bright red block over the water reveals any foreground weight left on a bilinear edge.
		{object_id = 4, mesh = box, transform = placed({0, 0.5 * SHELF + 0.05, -0.55}, {0.2, 0.1 - SHELF, 0.2}), tint = {0.3, 0.3, 0.3}},
		{object_id = 5, mesh = box, transform = placed({0, 0.4, -0.55}, {0.3, 0.6, 0.3}), tint = {1, 0, 0}, emission = {40, 0, 0}},
	}
	testing.expect(t, scene_given(r, instances, nil, SUN, {sky = {0.05, 0.05, 0.3}}), r.error)
	camera := Camera{position = {0, 4, 0.001}, forward = {0, -1, 0}, up = {0, 0, -1}, fov_y = 30, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 3 {testing.expect(t, fixture_frame(&f, {camera = camera}), r.error)}
	rhi.device_wait_idle(f.device)
	width := int(r.targets.width)
	halves := make([]f16, width * int(r.targets.height) * 4, context.temp_allocator)
	testing.expect(t, golden_read_texture(f.device, r.targets.display, mem.slice_data_cast([]u8, halves)), rhi.device_error(f.device))
	at := proc(halves: []f16, width: int, p: [2]int) -> Vec3 {
		i := (p.y * width + p.x) * 4
		return {f32(halves[i]), f32(halves[i + 1]), f32(halves[i + 2])}
	}
	shelf := at(halves, width, glass_pixel(r, camera, {0, SHELF, 0.3})).g
	deep := at(halves, width, glass_pixel(r, camera, {1, -7, 0.3})).g
	testing.expectf(t, shelf > 4 * deep + 0.02, "the shelf shows brighter than the floor past the drop: %v and %v", shelf, deep)
	// Rows along both edges of the shelf, clear of the block: the pixels past
	// the edge that show the shelf, and those that show neither.
	moved, dimmed, rows := 0, 0, 0
	first, last := glass_pixel(r, camera, {0, SHELF, 0.05}).y, glass_pixel(r, camera, {0, SHELF, 0.75}).y
	for y in first ..< last {
		rows += 1
		for side in ([2]f32{-EDGE, EDGE}) {
			edge := glass_pixel(r, camera, {side, SHELF, 0.4}).x
			out := side > 0 ? 1 : -1
			for d in -12 ..= 12 {
				g := at(halves, width, {edge + out * d, y}).g
				if d >= 2 && g > deep + 0.6 * (shelf - deep) {moved += 1}
				if g > deep + 0.2 * (shelf - deep) && g < deep + 0.6 * (shelf - deep) {dimmed += 1}
			}
		}
	}
	testing.expectf(t, moved >= 2 * rows, "the tilt moves the view past one edge onto the shelf, the shelf's depth aside: %d pixels in %d rows", moved, rows)
	testing.expectf(t, dimmed <= 3 * rows, "%d pixels in %d rows along the edges show neither the shelf nor the floor past it", dimmed, rows)
	// Around the block, beyond where any of it stands, nothing red.
	low, high := [2]int{width, width}, [2]int{0, 0}
	for corner in 0 ..< 8 {
		p := glass_pixel(r, camera, {corner & 1 == 0 ? -0.15 : 0.15, corner & 2 == 0 ? 0.1 : 0.7, corner & 4 == 0 ? -0.7 : -0.4})
		low, high = {min(low.x, p.x), min(low.y, p.y)}, {max(high.x, p.x), max(high.y, p.y)}
	}
	reddish := 0
	for y in low.y - 14 ..= high.y + 14 {
		for x in low.x - 14 ..= high.x + 14 {
			if x >= low.x - 2 && x <= high.x + 2 && y >= low.y - 2 && y <= high.y + 2 {continue}
			c := at(halves, width, {x, y})
			if c.r > 0.02 && c.r > 1.5 * c.g && c.r > 1.5 * c.b {reddish += 1}
		}
	}
	testing.expectf(t, reddish == 0, "%d pixels of the water around the block over it take its color", reddish)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A blended sheet among many lights, with and without shadows, takes the
// light of every one that reaches each of its points: the same whether the
// lists of its instance hold them (translucent_draws.comp) or, a wide sheet
// whose box reaches more than a list holds, those of the cells it is split into.
@(test)
blended_light_is_the_same_from_the_lists_of_its_instance_as_from_those_of_its_cells :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, glass_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	decal := DEFAULT_MATERIAL
	decal.base_color = {0.8, 0.8, 0.8}
	decal.opacity = 0.5
	decal.alpha_mode = .Blend
	materials_set(r, {decal})
	sheet := sheet_mesh(r)
	lights := make([dynamic]Light_Desc, context.temp_allocator)
	for x in 0 ..< 20 {
		for z in 0 ..< 20 {
			append(&lights, Light_Desc{position = {-11.4 + 1.2 * f32(x), 1, -11.4 + 1.2 * f32(z)}, color = {1, 0.8, 0.6},
				intensity = 2, range = 1.8, shadowless = (x + z) % 3 != 0})
		}
	}
	camera := Camera{position = {0, 4, 0.01}, forward = {0, -1, 0}, up = {0, 0, -1}, fov_y = 40, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	at := Vec3{0.3, 0.5, 0.2}
	seen: [2]Vec3
	lists, sides: [2]u32
	for side, i in ([2]f32{2, 40}) {
		floor := Instance_Desc{object_id = 1, mesh = sheet, transform = placed({}, {30, 1, 30}), tint = {1, 1, 1}}
		blended := Instance_Desc{object_id = 2, mesh = sheet, transform = placed(at, {side, 1, side}), material = 1, tint = {1, 1, 1}}
		testing.expect(t, scene_given(r, {floor, blended}, lights[:], {}, {}), r.error)
		seen[i] = shown(t, &f, camera, at, 4)
		words := make([]u32, (abi.TRANSLUCENT_LIST_COLUMNS * LIGHT_LIST_TILE) * (u32(r.scene.translucent_draws_capacity + abi.TRANSLUCENT_CELLS) / abi.TRANSLUCENT_LIST_COLUMNS) * LIGHT_LIST_ROWS, context.temp_allocator)
		if !testing.expect(t, rhi.texture_read(f.device, r.scene.translucent_lists, mem.slice_data_cast([]u8, words))) {return}
		lists[i] = words[0]
		cells: [2][2]u32
		testing.expect(t, rhi.buffer_read_slice(f.device, r.scene.translucent_entries, 0, cells[:]))
		sides[i] = cells[1].y

		// cell_list writes a count and its entries. The other texels retain unrelated GPU data.
		// This flat sheet splits into 8 x 1 x 8 cells when the instance list overflows.
		if !testing.expect_value(t, sides[i], u32(0x080108 if i == 1 else 0x010101)) {return}
		WIDTH :: abi.TRANSLUCENT_LIST_COLUMNS * LIGHT_LIST_TILE
		used := make([dynamic]u32, 0, 65 * abi.LIGHT_LIST_WORDS, context.temp_allocator)
		for k in 0 ..< (65 if i == 1 else 1) {
			block := 0 if k == 0 else int(cells[1].x) + k - 1
			if !testing.expect(t, block < len(words) / abi.LIGHT_LIST_WORDS) {return}
			row, col := block / abi.TRANSLUCENT_LIST_COLUMNS, block % abi.TRANSLUCENT_LIST_COLUMNS
			start := row * WIDTH * LIGHT_LIST_ROWS + col * LIGHT_LIST_TILE
			count := words[start]
			if count == max(u32) {count = 0}
			if !testing.expect(t, count < abi.LIGHT_LIST_WORDS) {return}
			for j in 0 ..= int(count) {
				append(&used, words[start + j / LIGHT_LIST_TILE * WIDTH + j % LIGHT_LIST_TILE])
			}
		}
		golden_check(mem.slice_data_cast([]u8, used[:]), .R32_Uint)
	}
	WALK :: 0xFFFFFFFF
	testing.expectf(t, lists[0] != WALK && lists[0] > 0, "the list of the sheet alone holds its shadowless lights: %v", lists[0])
	testing.expectf(t, lists[1] == WALK && sides[0] == 0x010101 && sides[1] != 0x010101,
		"the box of the wide sheet reaches more than a list holds (%v) and is split (%x), the other not (%x)", lists[1], sides[1], sides[0])
	delta := seen[0] - seen[1]
	testing.expectf(t, seen[0].x > 0 && max(abs(delta.x), abs(delta.y), abs(delta.z)) <= 1e-3 * seen[0].x, "the same light from the lists of the sheet and of a cell: %v and %v", seen[0], seen[1])
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A decal blended 1 cm over the whole floor of a closed room is as dark as
// the floor under the roof the sun lights, frame after frame of a still view:
// a forward blend traces no ray, so the maps of the view hide the sun from it
// at the level of its pixel, which the floor beside it reads, in the page of
// its texel or the nearest coarser one drawn, near the eye as far from it.
@(test)
blended_decal_indoors_takes_the_shadow_of_the_roof :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 320, 180, glass_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	decal := DEFAULT_MATERIAL
	decal.base_color = {0.8, 0.8, 0.8}
	decal.opacity = 0.9
	decal.alpha_mode = .Blend
	materials_set(r, {decal})
	box := box_mesh(r)
	sheet := sheet_mesh(r)
	instances := []Instance_Desc{
		{object_id = 1, mesh = box, transform = placed({0, -0.1, 0}, {24, 0.2, 24}), tint = {0.8, 0.8, 0.8}},
		{object_id = 2, mesh = box, transform = placed({0, 3.1, 0}, {24, 0.2, 24}), tint = {0.8, 0.8, 0.8}},
		{object_id = 3, mesh = box, transform = placed({12, 1.5, 0}, {0.2, 3.2, 24}), tint = {0.8, 0.8, 0.8}},
		{object_id = 4, mesh = box, transform = placed({-12, 1.5, 0}, {0.2, 3.2, 24}), tint = {0.8, 0.8, 0.8}},
		{object_id = 5, mesh = box, transform = placed({0, 1.5, 12}, {24, 3.2, 0.2}), tint = {0.8, 0.8, 0.8}},
		{object_id = 6, mesh = box, transform = placed({0, 1.5, -12}, {24, 3.2, 0.2}), tint = {0.8, 0.8, 0.8}},
		{object_id = 7, mesh = sheet, transform = placed({0, 0.01, 0}, {23.6, 1, 23.6}), material = 1, tint = {1, 1, 1}},
	}
	sun := Sun_Desc{direction = {1, 1, 0.3}, color = {1, 1, 1}, illuminance = 10 * math.PI, enabled = true, indirect = 1, scattering = 1}
	testing.expect(t, scene_given(r, instances, nil, sun, {}), r.error)
	camera := Camera{position = {-10, 2.5, 0.01}, forward = {10, -2.5, 0}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for _ in 0 ..< 30 {testing.expect(t, fixture_frame(&f, {camera = camera}), r.error)}
	rhi.device_wait_idle(f.device)
	w, h := int(r.targets.width), int(r.targets.height)
	pixels := make([]f16, w * h * 4, context.temp_allocator)
	testing.expect(t, golden_read_texture(f.device, r.targets.display, mem.slice_data_cast([]u8, pixels)), rhi.device_error(f.device))
	// The lower half of the image is the decal over the floor, near and far.
	lit, brightest := 0, f32(0)
	for y in h / 2 ..< h {
		for x in 0 ..< w {
			v := f32(pixels[(y * w + x) * 4])
			if v > 0.02 {lit += 1}
			brightest = max(brightest, v)
		}
	}
	testing.expectf(t, lit == 0, "%d of %d pixels of the decal under the roof are lit, up to %f", lit, w * (h - h / 2), brightest)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

@(test)
lit_blend_keeps_sky_while_probes_arrive :: proc(t: ^testing.T) {
	f: Fixture
	settings := glass_settings()
	settings.probe_budget = 8
	if !fixture_init(t, &f, 64, 64, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	m := DEFAULT_MATERIAL
	m.alpha_mode, m.opacity = .Blend, 0.95
	materials_set(r, {m})
	sheet := Instance_Desc{object_id = 1, mesh = sheet_mesh(r), transform = placed({}, {128, 1, 128}), material = 1, tint = {1, 1, 1}}
	testing.expect(t, scene_given(r, {sheet}, nil, {}, {sky = {1, 1, 1}}), r.error)
	camera := Camera{position = {0, 4, 0}, forward = {0, -1, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	off := shown(t, &f, camera, {})
	testing.expect(t, off.g > 0.1)
	settings.gi_enabled = true
	testing.expect(t, renderer_apply_settings(r, settings), r.error)
	for x in ([]f32{0, 4, 8, 4, 0}) {
		camera.position.x = x
		on := shown(t, &f, camera, {x, 0, 0}, 1)
		testing.expectf(t, on.g > 0.75 * off.g, "open sheet at %v: %v, sky %v", x, on, off)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A lit translucent mesh shades both directional sun and local lights by its
// surface normal, including an edged spotlight in a dense light cell.
@(test)
lit_translucent_mesh_shades_directional_sun_and_local_light :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 96, 64, glass_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	blade := DEFAULT_MATERIAL
	blade.base_color = {0.8, 0.8, 0.8}
	blade.opacity = 0.85
	blade.alpha_mode = .Blend
	blade.roughness = 0.7
	blade.transmission = 0
	materials_set(r, {blade})
	cube := box_mesh(r)
	scene_box := Instance_Desc{object_id = 1, mesh = cube, transform = placed({}, {1, 1, 1}), material = 1, tint = {1, 1, 1}}
	// Viewed from (+X, 0, +Z): face +X (normal +X) and face +Z (normal +Z) are both visible.
	camera := Camera{position = {2.4, 0, 2.4}, forward = {-2.4, 0, -2.4}, up = {0, 1, 0}, fov_y = 45, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	face_x := Vec3{0.5, 0, 0.05}
	face_z := Vec3{0.05, 0, 0.5}

	// Directional sun from +X lights +X face over +Z face, and flips when sun comes from +Z.
	sun_x := Sun_Desc{direction = {1, 0.05, 0}, color = {1, 1, 1}, illuminance = 4 * math.PI, enabled = true, indirect = 1, scattering = 1}
	sun_z := Sun_Desc{direction = {0, 0.05, 1}, color = {1, 1, 1}, illuminance = 4 * math.PI, enabled = true, indirect = 1, scattering = 1}
	testing.expect(t, scene_given(r, {scene_box}, nil, sun_x, {}), r.error)
	sx := shown(t, &f, camera, face_x, 3)
	sz := read_halves(t, &f, r.targets.display, glass_pixel(r, camera, face_z))
	testing.expectf(t, sx.x > sz.x * 4 + 0.1, "sun from +X lights +X face (%v) over +Z face (%v)", sx, sz)

	testing.expect(t, scene_given(r, {scene_box}, nil, sun_z, {}), r.error)
	sx = shown(t, &f, camera, face_x, 3)
	sz = read_halves(t, &f, r.targets.display, glass_pixel(r, camera, face_z))
	testing.expectf(t, sz.x > sx.x * 4 + 0.1, "sun from +Z lights +Z face (%v) over +X face (%v)", sz, sx)

	// Local point light (no sun) from +X vs +Z lights only the facing side.
	light_x := Light_Desc{position = {2, 0, 0}, color = {1, 1, 1}, intensity = 16, range = 6, indirect = 1, scattering = 1}
	light_z := Light_Desc{position = {0, 0, 2}, color = {1, 1, 1}, intensity = 16, range = 6, indirect = 1, scattering = 1}
	testing.expect(t, scene_given(r, {scene_box}, {light_x}, {}, {}), r.error)
	lx := shown(t, &f, camera, face_x, 3)
	lz := read_halves(t, &f, r.targets.display, glass_pixel(r, camera, face_z))
	testing.expectf(t, lx.x > lz.x * 4 + 0.1, "local light at +X lights +X face (%v) over +Z face (%v)", lx, lz)

	// Between the lamp and the blend, clear of the camera ray to face_x.
	blocker := Instance_Desc{object_id = 2, mesh = cube, transform = placed({1.25, 0, 0}, {0.2, 1, 0.6}), tint = {1, 1, 1}}
	testing.expect(t, scene_given(r, {scene_box, blocker}, {light_x}, {}, {}), r.error)
	blocked := shown(t, &f, camera, face_x, 3)
	testing.expectf(t, blocked.x < lx.x * 0.25, "the blocker dims the blended face from %v to %v", lx, blocked)

	testing.expect(t, scene_given(r, {scene_box}, {light_z}, {}, {}), r.error)
	lx = shown(t, &f, camera, face_x, 3)
	lz = read_halves(t, &f, r.targets.display, glass_pixel(r, camera, face_z))
	testing.expectf(t, lz.x > lx.x * 4 + 0.1, "local light at +Z lights +Z face (%v) over +X face (%v)", lz, lx)

	// Dense local lights (> DIRECT_FEW) plus an edged spotlight: the spotlight still reaches the +X face.
	dense := make([dynamic]Light_Desc, 0, 24, context.temp_allocator)
	for i in 0 ..< 16 {
		append(&dense, Light_Desc{position = {-3, f32(i % 4) * 0.2, -3}, color = {0.01, 0.01, 0.01}, intensity = 0.01, range = 12, indirect = 1, scattering = 1})
	}
	append(&dense, Light_Desc{
		position = {2, 0, 0}, direction = {-1, 0, 0}, cone = 0.6, inner = 0.7,
		color = {1, 0.2, 0.1}, intensity = 24, range = 8, indirect = 1, scattering = 1,
	})
	testing.expect(t, scene_given(r, {scene_box}, dense[:], {}, {}), r.error)
	spot_x := shown(t, &f, camera, face_x, 3)
	spot_z := read_halves(t, &f, r.targets.display, glass_pixel(r, camera, face_z))
	testing.expectf(t, spot_x.r > 0.2 && spot_x.r > spot_z.r * 4, "edged spotlight in dense cell still lights +X face (%v) over +Z (%v)", spot_x, spot_z)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A single-sided canopy is visible from outside. Its back must not veil the
// pilot's view, even when the instance is mirrored.
@(test)
blended_sheets_respect_their_sidedness :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, glass_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	front := Camera{position = {0, 4, 0}, forward = {0, -1, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	back := front
	back.position, back.forward = -front.position, -front.forward
	pane := Instance_Desc{object_id = 1, mesh = sheet_mesh(r), material = 1, tint = {1, 1, 1}, emission = {1, 0, 0}}
	m := DEFAULT_MATERIAL
	m.alpha_mode, m.opacity = .Blend, 0.5
	add := m
	add.alpha_mode = .Additive
	for material in ([]Material_Desc{m, add, glass_material({1, 1, 1}, 0.5)}) {
		for both in ([2]bool{false, true}) {
			desc := material
			desc.two_sided = both
			materials_set(r, {desc})
			for width in ([2]f32{8, -8}) {
				pane.transform = placed({}, {width, 1, 8})
				testing.expect(t, scene_given(r, {pane}, nil, {}, {}), r.error)
				a := shown(t, &f, front, {}).r
				b := shown(t, &f, back, {}).r
				// Transmission without thickness is always a two-sided sheet.
				visible := both || desc.transmission > 0
				testing.expectf(t, a > 0.01 && (visible ? abs(a - b) < a * 0.05 : b < 0.001),
				                "%v transmission=%v two-sided=%v width=%v front=%v back=%v",
				                desc.alpha_mode, desc.transmission, both, width, a, b)
			}
		}
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}
