package mirai_render

import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:render/abi"
import "mirai:rhi"
import mm "mirai:std/math"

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
	testing.expect_value(t, rhi.texture_desc(r.device, r.targets.glass[0].meta).format, rhi.Format.RG32_Uint)
	// In darkness only the pane's emission reaches the eye. An overbright channel
	// saturates at the largest finite half without losing the other two channels.
	glow := Instance_Desc{
		object_id = 1, mesh = sheet, transform = placed({}, {4, 1, 4}),
		material = 4, tint = {1, 1, 1}, emission = {1.25, 23.5, 70000},
	}
	testing.expect(t, scene_given(r, {glow}, nil, {}, {}), r.error)
	testing.expect_value(t, shown(t, &f, above, {}), Vec3{1.25, 23.5, 65504})
	testing.expect_value(t, rhi.texture_desc(r.device, r.targets.glass[0].meta).format, rhi.Format.RGBA32_Uint)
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
	for id in ([]Pipeline_Id{.Glass_Layer, .Glass_Filter, .Glass_Levels, .Decal, .Decal_Emissive, .Thumbnail, .Thumbnail_Values, .Preview_Backdrop, .Debug_Views, .Cost_Pixels, .Cull_Cost}) {
		testing.expectf(t, r.pipelines[id] == 0, "%v waits for a frame that needs it", id)
	}
	testing.expect(t, r.pipelines[.Translucent] != 0, "translucency is ready")
	for id in ([]Pipeline_Id{.Highlight, .Cluster_Draws, .Impostor, .Vis_Shade}) {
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
			if strings.contains(name, "layers") {testing.expectf(t, record.used == {}, "%s: %s has a first use and no pass ran it", c.name, name)}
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
// after), and how many trace rays: the points and the light of the glass, and
// the light and the shading of the water, which come with it.
@(private = "file")
pane_records :: proc(r: ^Renderer, before: u64, records: []Pipeline_Record) -> (glass, waited, traced: int) {
	count, _ := renderer_pipeline_records(r, before, renderer_pipelines_asked(r), records)
	for &record in records[:count] {
		if !record.featured || record.feature != .Glass {continue}
		records[glass] = record
		glass += 1
		waited += int(record.waited != {} && record.waited == record.asked)
		name := pipeline_record_name(&record)
		// The name of a compute pipeline says its tracer; that which shades the water has one of each.
		if name == "water" {traced += 1}
		for stage in ([]Shader_Id{.Glass_Light_Hw_Comp, .Glass_Light_Comp, .Glass_Points_Hw_Comp, .Glass_Points_Comp, .Water_Light_Hw_Comp, .Water_Light_Comp}) {
			traced += int(strings.has_prefix(name, r.shader_codes[stage].name))
		}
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
	testing.expectf(t, .Glass in r.features_making && glass > traced && traced == 4 && waited == 0, "the threads were asked for %d pipelines of the glass, %d of them of the hardware tracer", glass, traced)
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

// The local lights of a layer come from one point of each 2x2 pixels: moved
// by one pixel down and across, the view puts a point where it had a pixel
// between four, which shows within 3 % of the peak what the point gives of a
// pane that diffuses; and a pane takes none of the light of the points of
// another in front of it.
@(test)
glass_takes_its_local_light_from_points_on_its_surface :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 96, 64, glass_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	// It diffuses most of the light, the same whichever way it is seen from.
	coat := glass_material({1, 1, 1}, 1, 1)
	coat.transmission = 0.25
	materials_set(r, {coat, glass_material({1, 1, 1}, 1, 1)})
	sheet := sheet_mesh(r)
	wall := Instance_Desc{object_id = 1, mesh = sheet, transform = standing({0, 0, -8}, 40, 40), tint = {0, 0, 0}}
	pane := Instance_Desc{object_id = 2, mesh = sheet, transform = standing({}, 3, 3), material = 1, tint = {1, 1, 1}}
	lamp := Light_Desc{position = {0.6, 0.4, 1}, color = {1, 1, 1}, intensity = 4, range = 6, indirect = 1, scattering = 1}
	image :: proc(t: ^testing.T, f: ^Fixture, camera: Camera) -> []Vec3 {
		r := f.renderer
		for _ in 0 ..< 3 {testing.expect(t, fixture_frame(f, {camera = camera}), r.error)}
		rhi.device_wait_idle(f.device)
		count := int(r.targets.width * r.targets.height)
		halves := make([]f16, count * 4, context.temp_allocator)
		testing.expect(t, golden_read_texture(f.device, r.targets.display, mem.slice_data_cast([]u8, halves)), rhi.device_error(f.device))
		pixels := make([]Vec3, count, context.temp_allocator)
		for &c, i in pixels {c = {f32(halves[i * 4]), f32(halves[i * 4 + 1]), f32(halves[i * 4 + 2])}}
		return pixels
	}
	W, H :: 96, 64
	camera := Camera{position = {0, 0, 3}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 45, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	step := 2 * 3 * math.tan(f32(math.PI) / 8) / H // a pixel at the pane
	moved := camera
	moved.position += {step, -step, 0}
	testing.expect(t, scene_given(r, {wall, pane}, {lamp}, {}, {}), r.error)
	before := image(t, &f, camera)
	after := image(t, &f, moved)
	peak, low, worst := f32(0), max(f32), f32(0)
	// Inside the pane, which spans 9 to 87 pixels across.
	for y := 2; y < H - 2; y += 2 {
		for x := 16; x < W - 16; x += 2 {
			between, point := before[(y + 1) * W + x + 1].x, after[y * W + x].x
			peak, low = max(peak, point), min(low, point)
			worst = max(worst, abs(between - point))
		}
	}
	testing.expectf(t, peak > 0.05 && peak > 3 * low, "the lamp lights the pane unevenly: %v to %v", low, peak)
	testing.expectf(t, worst <= 0.03 * peak, "a pixel between points is %v off what a point there gives, of a peak of %v", worst, peak)

	// A small pane in front, by the lamp, over one behind beyond its reach.
	near := Instance_Desc{object_id = 3, mesh = sheet, transform = standing({0, 0, 0.5}, 0.8, 0.8), material = 2, tint = {1, 1, 1}}
	behind := pane
	behind.transform = standing({0, 0, -2.5}, 6, 6)
	lamp = {position = {0, 0, 1.5}, color = {1, 1, 1}, intensity = 4, range = 2.5, indirect = 1, scattering = 1}
	testing.expect(t, scene_given(r, {wall, behind, near}, {lamp}, {}, {}), r.error)
	for shift in 0 ..< 2 {
		view := camera
		view.position.x += f32(shift) * step
		seen := image(t, &f, view)
		meta := make([][2]u32, W * H, context.temp_allocator)
		testing.expect(t, golden_read_texture(f.device, r.targets.glass[0].meta,
			mem.slice_data_cast([]u8, meta)), rhi.device_error(f.device))
		edges := 0
		for y in 8 ..< H - 8 {
			for x in 4 ..< W - 5 {
				if meta[y * W + x].y == meta[y * W + x + 1].y {continue}
				// The side of the near pane is the lit one.
				lit, dark := x, x + 1
				if seen[y * W + x + 4].x > seen[y * W + x - 3].x {lit, dark = x + 1, x}
				inward := lit + (lit - dark) * 3
				edges += 1
				testing.expectf(t, seen[y * W + dark].x <= 0.02 * seen[y * W + lit].x, "shift %d, row %d: the pane behind takes %v at the edge of one lit %v", shift, y, seen[y * W + dark], seen[y * W + lit])
				testing.expectf(t, seen[y * W + lit].x >= 0.6 * seen[y * W + inward].x, "shift %d, row %d: the near pane keeps its light at its edge: %v, %v inside", shift, y, seen[y * W + lit], seen[y * W + inward])
			}
		}
		testing.expectf(t, edges >= 2 * (H - 16) - 4, "shift %d: the near pane has two edges in each row: %d", shift, edges)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// The probe light of a layer comes to each pixel from the points around it,
// by the lobes of the pixel: foam beside points that diffuse nothing still
// takes the irradiance there, and the sky a sheet reflects follows the
// normal of each pixel. The rows of a sheet seen at a slant alternate between
// what the points stand on (even rows, which hold the first pixel of each
// 2x2) and what the case checks (odd rows), each pixel of those as the same
// pixel of a sheet all of what it shows. A sheet all of what the points stand
// on shows how far apart the two are.
@(test)
glass_takes_the_light_of_the_probes_by_the_lobes_of_each_pixel :: proc(t: ^testing.T) {
	W, H :: 64, 64
	f: Fixture
	settings := glass_settings()
	settings.gi_enabled = true
	if !fixture_init(t, &f, W, H, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	slant := f32(25) * math.PI / 180
	camera := Camera{position = {0, 1, 0}, forward = {0, -math.sin(slant), -math.cos(slant)}, up = {0, 1, 0}, fov_y = 30, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	// Where the edges of the rows of pixels meet the plane y = 0, from the top.
	view, proj, _ := camera_matrices(camera, f32(W) / f32(H))
	from_clip := linalg.inverse(proj * view)
	edges: [H + 1]f32
	for &z, k in edges {
		y := 1 - 2 * f32(k) / H
		a, b := from_clip * Vec4{0, y, 0.3, 1}, from_clip * Vec4{0, y, 0.6, 1}
		near, far := a.xyz / a.w, b.xyz / b.w
		z = near.z + (far.z - near.z) * near.y / (near.y - far.y)
	}
	Kind :: enum {Foam, Glint}
	// One sheet: each row of pixels as the points (`under`) or as the checked
	// pixels (`over`) of a case of kind `kind`.
	rows_sheet :: proc(r: ^Renderer, camera: Camera, edges: []f32, kind: Kind, under, over: bool) -> (Mesh_Handle, [64]bool) {
		vertices := make([dynamic]Mesh_Vertex, context.temp_allocator)
		indices := make([dynamic]u32, context.temp_allocator)
		checked: [64]bool
		tilt := f32(15) * math.PI / 180
		for i in 0 ..< len(edges) - 1 {
			far, near := edges[i], edges[i + 1]
			row := glass_pixel(r, camera, {0, 0, 0.5 * (far + near)}).y
			odd := row >= 0 && row < 64 && row % 2 == 1
			if odd {checked[row] = true}
			shown := over if odd else under
			normal, color := Vec3{0, 1, 0}, Vec3{1, 1, 1}
			if !shown {
				if kind == .Foam {color = {}} else {normal = {0, math.cos(tilt), -math.sin(tilt)}}
			}
			base := u32(len(vertices))
			for c in ([4]Vec3{{-4, 0, far}, {4, 0, far}, {4, 0, near}, {-4, 0, near}}) {
				append(&vertices, Mesh_Vertex{position = c, normal = normal, tangent = {1, 0, 0, 1}, uv = {c.x, c.z}, color = color})
			}
			for q in ([6]u32{0, 2, 1, 0, 3, 2}) {append(&indices, base + q)}
		}
		mesh, _ := mesh_add(r, vertices[:], indices[:])
		return mesh, checked
	}
	image :: proc(t: ^testing.T, f: ^Fixture, camera: Camera) -> []Vec3 {
		r := f.renderer
		for _ in 0 ..< 16 {testing.expect(t, fixture_frame(f, {camera = camera}), r.error)}
		rhi.device_wait_idle(f.device)
		count := int(r.targets.width * r.targets.height)
		halves := make([]f16, count * 4, context.temp_allocator)
		testing.expect(t, golden_read_texture(f.device, r.targets.display, mem.slice_data_cast([]u8, halves)), rhi.device_error(f.device))
		pixels := make([]Vec3, count, context.temp_allocator)
		for &c, i in pixels {c = {f32(halves[i * 4]), f32(halves[i * 4 + 1]), f32(halves[i * 4 + 2])}}
		return pixels
	}
	// Foam: a lit blend that diffuses on the checked rows and not on the
	// others. Glint: a smooth open sheet of water, which lets nothing it
	// sees through come back, flat on the checked rows and turned 15 degrees
	// away from the camera on the others.
	foam := DEFAULT_MATERIAL
	foam.alpha_mode, foam.opacity, foam.roughness = .Blend, 1, 0.5
	water := glass_material({1, 1, 1}, 1, 0.05)
	water.thickness, water.attenuation_color, water.attenuation_distance = 1, {0.01, 0.01, 0.01}, 0.05
	materials_set(r, {foam, water})
	for kind in Kind {
		material := Material_Handle(1 if kind == .Foam else 2)
		seen: [3][]Vec3
		checked: [64]bool
		for points, i in ([3][2]bool{{false, true}, {true, true}, {false, false}}) {
			mesh: Mesh_Handle
			mesh, checked = rows_sheet(r, camera, edges[:], kind, points[0], points[1])
			sheet := Instance_Desc{object_id = 1, mesh = mesh, transform = Mat4(1), material = material, tint = {1, 1, 1}}
			testing.expect(t, scene_given(r, {sheet}, nil, {}, {sky = {1, 1, 1}}), r.error)
			seen[i] = image(t, &f, camera)
		}
		rows := 0
		for y in 4 ..< H - 4 {
			if !checked[y] {continue}
			rows += 1
			for x in 8 ..< W - 8 {
				i := y * W + x
				mixed, whole, under := seen[0][i].y, seen[1][i].y, seen[2][i].y
				testing.expectf(t, abs(under - whole) > 0.15 * whole, "%v row %d: the two rows differ too little to tell apart: %v, %v", kind, y, under, whole)
				testing.expectf(t, abs(mixed - whole) <= 0.03 * whole + 1e-3, "%v pixel %v: %v between other points, %v among its own, %v all other", kind, [2]int{x, y}, mixed, whole, under)
			}
		}
		testing.expectf(t, rows >= (H - 8) / 2 - 2, "%v: %d rows checked", kind, rows)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

@(test)
glass_rough_scatters_what_shows_through :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 128, 96, glass_settings(), reference = {.Lights}) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	smooth := glass_material({1, 1, 1}, 1, 0.05)
	coated := smooth
	coated.coat.weight, coated.coat.roughness = 1, 0.5
	if !testing.expect(t, materials_set(r, {smooth, glass_material({1, 1, 1}, 1, 0.7), coated}), r.error) {return}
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
	// Keep red in every mip, then let the coat alone widen the lobe over a blue wall.
	blue.emission = red.emission
	if !testing.expect(t, scene_given(r, {red, blue, pane}, nil, {}, {}), r.error) {return}
	before := shown(t, &f, camera, point, 1)
	testing.expectf(t, before.r > 0.85 && before.b < 0.05, "a red wall behind rough glass: %v", before)
	pane.material = 3
	red.emission, blue.emission = {0, 0, 1}, {0, 0, 1}
	if !testing.expect(t, scene_given(r, {red, blue, pane}, nil, {}, {}), r.error) {return}
	after := shown(t, &f, camera, point, 1)
	testing.expectf(t, after.b > 0.85 && after.r < 0.05, "the coat sees only the blue wall: %v", after)
	red.emission = {1, 0, 0}
	if !testing.expect(t, scene_given(r, {red, blue, pane}, nil, {}, {}), r.error) {return}
	mixed := shown(t, &f, camera, point, 1)
	testing.expectf(t, mixed.r > 0.3 && mixed.b > 0.1, "the coat blurs both colors: %v", mixed)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// Check every level against the preceding RGBA16F image, including the
// extra row and column at the corner and the boundary between batches.
@(private = "file")
check_glass_mips :: proc(t: ^testing.T, f: ^Fixture, camera: Camera) {
	r, d := f.renderer, f.device
	scene := r.targets.scene_copy
	desc := rhi.texture_desc(d, scene)
	exposure := exposure_of_ev100(camera.exposure.ev100) / r.scene.light_scale
	w, h := int(desc.width), int(desc.height)
	pixels := make([][4]f16, w * h, context.temp_allocator)
	if !testing.expect(t, rhi.texture_read(d, scene, mem.slice_data_cast([]u8, pixels))) {return}
	testing.expect(t, desc.mip_levels > 1 + DEPTH_PYRAMID_BATCH)
	for level in 1 ..< desc.mip_levels {
		nw, nh := w / 2, h / 2
		image := rhi.texture_create(d, {width = u32(nw), height = u32(nh),
			format = .RGBA16_Float, usage = {.Sampled}, name = "glass level"})
		defer rhi.texture_destroy(d, image)
		cmd := rhi.immediate_begin(d)
		rhi.cmd_copy_texture(cmd, scene, image, level)
		if !testing.expect(t, rhi.immediate_end(d, cmd), rhi.device_error(d)) {return}
		next := make([][4]f16, nw * nh, context.temp_allocator)
		if !testing.expect(t, rhi.texture_read(d, image, mem.slice_data_cast([]u8, next))) {return}
		for texel, i in next {
			x, y := i % nw, i / nw
			right := w if x + 1 == nw else 2 * x + 2
			bottom := h if y + 1 == nh else 2 * y + 2
			sum, coverage := Vec4{}, f32(0)
			for v in 2 * y ..< bottom {
				for u in 2 * x ..< right {
					c := Vec4(pixels[v * w + u])
					coverage += c.a
					if level == 1 {
						c.rgb *= c.a
						c /= 1 + max(0, linalg.dot(c.rgb, Vec3{0.2126, 0.7152, 0.0722})) * exposure
					}
					sum += c
				}
			}
			if level == 1 && sum.a > 0 {sum *= coverage / sum.a}
			want := sum / f32((right - 2 * x) * (bottom - 2 * y))
			for value, k in want {
				if abs(value - f32(texel[k])) <= 0.001 * max(1, value) {continue}
				testing.expectf(t, false, "mip %d (%d,%d) got %v, want %v", level, x, y, texel, want)
				return
			}
		}
		w, h, pixels = nw, nh, next
	}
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
	// The draw of the pane, the one instance the view draws by itself (cluster_draws.comp).
	pane_indices :: proc(f: ^Fixture) -> u32 {
		draw: [1]rhi.Draw_Indirect
		if !rhi.buffer_read_slice(f.device, f.renderer.scene.draws, 0, draw[:]) {return max(u32)}
		return draw[0].vertex_count
	}
	testing.expect_value(t, pane_indices(&f), 0)
	scene_given(r, {floor, pane}, nil, SUN, {})
	first := shown(t, &f, above, {0, 1, 0}, 1)
	settled := shown(t, &f, above, {0, 1, 0}, 3)
	testing.expectf(t, first.g < 0.6 * first.r && abs(first.r - settled.r) < 0.02 && abs(first.g - settled.g) < 0.02, "the glass is there in the first frame without the wall: %v, then %v", first, settled)
	testing.expectf(t, pane_indices(&f) > 0, "without the wall the pane is drawn")
	// A tie in reverse Z must stay with the opaque surface.
	wall.transform = pane.transform
	scene_given(r, {floor, pane, wall}, nil, SUN, {})
	flush := shown(t, &f, above, {0, 1, 0}, 1)
	testing.expectf(t, abs(flush.r - flush.g) < 0.01 && flush.r > 0.5, "the pane lies flush with the wall: %v", flush)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// The passes that draw instances by themselves list, of each, the clusters
// that show (cluster_draws.comp): of a glass of many clusters, those of the
// cut of the view in its frustum, fewer where half of it is out of the view,
// none of a slot it does not have; the highlight, every cluster of level 0,
// wherever the camera is.
@(test)
the_passes_of_instances_drawn_by_themselves_list_the_clusters_that_show :: proc(t: ^testing.T) {
	SIDE :: 32
	vertices := make([]Mesh_Vertex, (SIDE + 1) * (SIDE + 1), context.temp_allocator)
	for &v, i in vertices {
		x, z := f32(i % (SIDE + 1)) / SIDE * 2 - 1, f32(i / (SIDE + 1)) / SIDE * 2 - 1
		// Bumps four quads wide, which no coarser level holds within a pixel of the cameras.
		y := 0.1 * math.sin(x * math.PI * 8) * math.sin(z * math.PI * 8)
		v = {position = {x, y, z}, normal = {0, 1, 0}, tangent = {1, 0, 0, 1}, uv = {x * 0.5 + 0.5, z * 0.5 + 0.5}, color = {1, 1, 1}}
	}
	indices := make([]u32, SIDE * SIDE * 6, context.temp_allocator)
	for quad in 0 ..< u32(SIDE * SIDE) {
		a := quad / SIDE * (SIDE + 1) + quad % SIDE
		copy(indices[quad * 6:], []u32{a, a + SIDE + 1, a + SIDE + 2, a, a + SIDE + 2, a + 1})
	}
	above := Camera{position = {0, 2.5, 0}, forward = {0, -1, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	// The view reaches 2.5 tan 30 * 96 / 64 = 2.17 to each side of the camera at the grid: from
	// x = 2.4 the half of the grid under x = 0.23 is out of it.
	aside := above
	aside.position.x = 2.4
	Case :: struct {
		name:      string,
		camera:    Camera,
		material:  Material_Handle, // 1: glass, 2: opaque
		highlight: bool,
		want:      enum {All_Level0, Some, Fewer_Than_Above},
	}
	cases := []Case{
		{"glass seen whole", above, 1, false, .Some},
		{"glass half out of the view", aside, 1, false, .Fewer_Than_Above},
		{"highlight seen whole", above, 2, true, .All_Level0},
		{"highlight half out of the view", aside, 2, true, .All_Level0},
	}
	listed_above: u32
	for c in cases {
		f: Fixture
		if !fixture_init(t, &f, 96, 64, glass_settings(), reference = {.Lights}) {return}
		defer fixture_destroy(&f)
		r := f.renderer
		materials_set(r, {glass_material({1, 0, 0}, 0.6), DEFAULT_MATERIAL})
		grid, added := mesh_add(r, vertices, indices)
		if !testing.expect(t, added, r.error) {return}
		instance := Instance_Desc{object_id = 1, mesh = grid, material = c.material, tint = {1, 1, 1}, transform = Mat4(1)}
		if c.highlight {instance.highlight = 1}
		scene_given(r, {instance}, nil, SUN, {})
		shown(t, &f, c.camera, {}, 3)
		rhi.device_wait_idle(f.device)
		draw: [1]rhi.Draw_Indirect
		if !testing.expect(t, rhi.buffer_read_slice(f.device, r.scene.draws, 0, draw[:]), c.name) {continue}
		testing.expectf(t, draw[0].vertex_count % CLUSTER_DRAW_VERTICES == 0 && draw[0].first_instance == 0, "%s: a run of vertices a cluster, of the instance: %v", c.name, draw[0])
		listed := draw[0].vertex_count / CLUSTER_DRAW_VERTICES
		_, level0 := record_level(&r.scene, r.scene.meshes[grid], 0)
		if !testing.expectf(t, level0 > 1, "%s: the grid has %d clusters at level 0", c.name, level0) {continue}
		switch c.want {
		case .All_Level0: testing.expectf(t, listed == level0, "%s: %d clusters listed of %d", c.name, listed, level0)
		case .Some:
			testing.expectf(t, listed > 1 && listed <= r.scene.meshes[grid].cluster_count, "%s: %d clusters listed", c.name, listed)
			listed_above = listed
		case .Fewer_Than_Above: testing.expectf(t, listed > 0 && listed < listed_above, "%s: %d clusters listed, %d seen whole", c.name, listed, listed_above)
		}
		ordinals := make([]u32, listed, context.temp_allocator)
		if listed > 0 && rhi.buffer_read_slice(f.device, r.scene.draw_clusters, u64(draw[0].first_vertex / CLUSTER_DRAW_VERTICES) * size_of(u32), ordinals) {
			for ordinal, k in ordinals {
				testing.expectf(t, ordinal < r.scene.meshes[grid].cluster_count && (k == 0 || ordinal > ordinals[k - 1]), "%s: the clusters listed are of the mesh, in its order: %v", c.name, ordinals)
			}
		}
		testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "%s: validation: %s", c.name, rhi.device_validation_message(f.device))
	}
}

@(test)
glass_passes_preserve_the_image_past_the_command_budget :: proc(t: ^testing.T) {
	f: Fixture
	settings := glass_settings()
	settings.glass_layers = 2
	if !fixture_init(t, &f, 32, 24, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	rhi.timestamps_want(f.device, true)
	defer rhi.timestamps_want(f.device, false)
	solid := glass_material({1, 0.8, 0.8}, 0.65)
	solid.thickness = 0.1
	if !testing.expect(t, materials_set(r, {
		glass_material({1, 0.8, 0.8}, 0.2),
		glass_material({0.4, 1, 0.8}, 0.5),
		glass_material({0.8, 0.4, 1}, 0.7), solid,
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
	// The nearest sheet covers the center but sorts before the fillers by
	// its distant center. Later sheets must still fail its depth test.
	instances[0].transform = standing({6.5, 0, 3}, 16, 2)
	instances[0].material = 4
	for &inst, i in instances[4:] {
		// Alternate cull modes so consecutive records cannot coalesce.
		inst = {object_id = u64(i + 5), mesh = sheet, material = 4,
			transform = standing({2, 0, 0}, 0.01 if i % 2 == 0 else -0.01, 0.01), tint = 1}
	}
	instances[len(instances) - 1].transform = standing({100, 0, 0}, 1, 1)
	env := Environment{background = {0.4, 0.4, 0.4}, use_background = true}
	image :: proc(t: ^testing.T, f: ^Fixture, camera: Camera, split: bool) -> (Vec3, [2]u8) {
		r, d := f.renderer, f.device
		if !testing.expect(t, fixture_frame(f, {camera = camera}), r.error) {return {}, {}}
		if rhi.device_info(d).features.timestamps {
			timings, measured := rhi.frame_timings_take(d, rhi.frame_number(d) - 1)
			peels, overflow, shades := u32(0), u32(0), u32(0)
			for timing in timings {
				if timing.name == "glass layers" {peels += timing.commands.render_passes}
				if timing.name == "glass shade" {shades += timing.commands.indirect_dispatches}
				if timing.name == "translucent" {overflow += timing.commands.render_passes}
			}
			testing.expect_value(t, shades, u32(2))
			testing.expectf(t, measured && (peels > 2 && overflow > 1 if split else peels == 2 && overflow == 1),
				"split %v: %d peel passes, %d overflow passes", split, peels, overflow)
		}
		at := glass_pixel(r, camera, {})
		color := read_halves(t, f, r.targets.display, at)
		mask: [32 * 24][2]u8
		testing.expect(t, golden_read_texture(d, r.targets.composition, mem.slice_data_cast([]u8, mask[:])))
		depth: [32 * 24]f32
		testing.expect(t, golden_read_texture(d, r.targets.glass[0].depth, mem.slice_data_cast([]u8, depth[:])))
		testing.expect(t, abs(depth[at.y * 32 + at.x] - 3) < 0.001, "the nearest sheet survives")
		return color, mask[at.y * 32 + at.x]
	}
	if !testing.expect(t, scene_given(r, instances[:4], nil, SUN, env), r.error) {return}
	expected, coverage := image(t, &f, camera, false)
	if !testing.expect(t, scene_given(r, instances, nil, SUN, env), r.error) {return}
	actual, mask := image(t, &f, camera, true)
	testing.expect(t, coverage[0] > coverage[1] && coverage[1] > 0)
	testing.expect_value(t, mask, coverage)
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

// The private Z of the peel lives in tile memory while no pass of it can
// split. With panes enough to split one it takes memory of its own, and they
// make the same sheet as one pane of their size.
@(test)
glass_private_depth_takes_memory_only_when_the_peel_can_split :: proc(t: ^testing.T) {
	f: Fixture
	settings := glass_settings()
	settings.sun_shadows = false
	if !fixture_init(t, &f, 96, 64, settings) {return}
	defer fixture_destroy(&f)
	r, d := f.renderer, f.device
	camera := Camera{position = {0, 5, 0}, forward = {0, -1, 0}, up = {0, 0, -1},
	                 fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	center :: proc(t: ^testing.T, f: ^Fixture, camera: Camera) -> Vec3 {
		r := f.renderer
		// The lists of the draws grow the frame after they ask.
		for _ in 0 ..< 4 {testing.expect(t, fixture_frame(f, {camera = camera}), r.error)}
		rhi.device_wait_idle(f.device)
		pixels := make([][4]f16, int(r.targets.width * r.targets.height), context.temp_allocator)
		testing.expect(t, golden_read_texture(f.device, r.targets.display, mem.slice_data_cast([]u8, pixels)), rhi.device_error(f.device))
		c := pixels[(r.targets.height / 2 + 3) * r.targets.width + r.targets.width / 2 + 3]
		return {f32(c.x), f32(c.y), f32(c.z)}
	}
	pane_given(t, &f)
	one := center(t, &f, camera)
	testing.expect(t, .Transient in rhi.texture_desc(d, r.targets.glass_zbuffer).usage)
	if rhi.device_info(d).backend == .Metal {testing.expect_value(t, rhi.texture_bytes(d, r.targets.glass_zbuffer), u64(0))}

	SIDE :: 75
	#assert(SIDE * SIDE > rhi.MAX_RENDER_PASS_COMMANDS / 3)
	sheet := sheet_mesh(r)
	instances := make([]Instance_Desc, SIDE * SIDE + 1, context.temp_allocator)
	instances[0] = {object_id = 1, mesh = sheet, transform = placed({}, {20, 1, 20}), tint = {1, 1, 1}}
	size := f32(2) / SIDE
	for &pane, i in instances[1:] {
		at := Vec3{(f32(i % SIDE) + 0.5) * size - 1, 1, (f32(i / SIDE) + 0.5) * size - 1}
		pane = {object_id = u64(i + 2), mesh = sheet, transform = placed(at, {size, 1, size}), material = 1, tint = {1, 1, 1}}
	}
	testing.expect(t, scene_given(r, instances, nil, SUN, {}), r.error)
	many := center(t, &f, camera)
	testing.expect(t, .Transient not_in rhi.texture_desc(d, r.targets.glass_zbuffer).usage)
	testing.expectf(t, linalg.length(one - many) < 0.01, "one pane %v, many %v", one, many)
	testing.expectf(t, rhi.device_validation_errors(d) == 0, "validation: %s", rhi.device_validation_message(d))
}

@(test)
glass_targets_follow_the_first_draw_of_each_view :: proc(t: ^testing.T) {
	f: Fixture
	settings := glass_settings()
	settings.sun_shadows = false
	if !fixture_init(t, &f, 96, 64, settings) {return}
	defer fixture_destroy(&f)
	r, d := f.renderer, f.device
	empty :: proc(v: ^Targets) -> bool {
		return v.glass_count == 0 && v.glass_zbuffer == 0 && v.scene_copy == 0 &&
		       v.glass[0].depth == 0 && v.glass_points == 0 && v.composition == 0
	}
	pane_given(t, &f)
	camera := Camera{position = {0, 5, 0}, forward = {0, -1, 0}, up = {0, 0, -1},
	                 fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	for frame in ([]Frame_Desc{{ui_only = true}, {camera = camera, inspection = {mode = .Albedo}}}) {
		if !testing.expect(t, fixture_frame(&f, frame), r.error) {return}
		testing.expect(t, empty(&r.targets))
	}
	away := camera
	away.forward = -camera.forward
	views := [2]Frame_View{}
	for &view in views {
		image, made := view_texture_add(r, 96, 64, "glass view")
		if !testing.expect(t, made, r.error) {return}
		view = {texture = image, camera = away, rect = {0, 0, 96, 64}}
	}
	defer view_texture_remove(r, views[1].texture)
	frame := Frame_Desc{offscreen = true, views = views[:]}
	if !testing.expect(t, fixture_frame(&f, frame), r.error) {return}
	a, b := texture_view_find(r, views[0].texture), texture_view_find(r, views[1].texture)
	if !testing.expect(t, a != nil && b != nil) {return}
	x, y := &a.targets, &b.targets
	if !testing.expect(t, empty(x) && empty(y) && x.transient > 0 && x.transient == y.transient) {return}
	cold := rhi.heap_size(d, r.transients[y.transient - 1].heap)
	views[0].camera, views[1].disabled = camera, true
	if !testing.expect(t, fixture_frame(&f, frame), r.error) {return}
	testing.expect(t, empty(&r.targets) && empty(y), "idle main and cached views stay cold")
	if !testing.expect(t, x.glass_zbuffer != 0 && x.scene_copy != 0 && x.glass[0].depth != 0) {return}
	testing.expect(t, x.transient != y.transient && x.transient > 0)
	held := r.texture_view_bytes
	views[1].camera, views[1].disabled = camera, false
	if !testing.expect(t, fixture_frame(&f, frame), r.error) {return}
	testing.expect(t, x.transient == y.transient && x.scene_copy == y.scene_copy)
	testing.expect(t, y.glass_zbuffer != 0 && x.glass_zbuffer != y.glass_zbuffer)
	// The shared heap and copy count once. Only private Z replaces the cold heap.
	testing.expect_value(t, r.texture_view_bytes, held - cold + rhi.texture_bytes(d, y.glass_zbuffer))
	snapshot, depth := y.scene_copy, y.glass[0].depth
	testing.expect(t, view_texture_remove(r, views[0].texture))
	frame.views = views[1:]
	testing.expect(t, fixture_frame(&f, frame), r.error)
	testing.expect(t, y.scene_copy == snapshot && y.glass[0].depth == depth)
	testing.expectf(t, rhi.device_validation_errors(d) == 0, "validation: %s", rhi.device_validation_message(d))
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
		for _ in 0 ..< 8 {
			camera.forward = -camera.forward
			testing.expect(t, fixture_frame(&f, {camera = camera}), r.error)
			testing.expect_value(t, [2]rhi.Texture{r.targets.scene_copy, r.targets.glass[1].depth}, targets)
		}
	}
	testing.expect_value(t, tracking.total_allocation_count, 0)
	testing.expect_value(t, [2]rhi.Texture{r.targets.scene_copy, r.targets.glass[1].depth}, targets)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// Each stage of a frame with two layers of glass, a medium, sun shadows and
// the temporal resolve reaches only what it declares. An omitted use must
// reject the frame, and restoring the declaration must allow the next one.
@(test)
glass_frame_stages_reach_only_what_they_declare :: proc(t: ^testing.T) {
	when !USES_CHECKED {return}
	f: Fixture
	settings := glass_settings()
	settings.taa = true
	settings.glass_layers = 2
	if !fixture_init(t, &f, 96, 64, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	materials_set(r, {glass_material({1, 0.8, 0.8}, 0.5), glass_material({0.8, 1, 0.8}, 0.5)})
	sheet, box := sheet_mesh(r), box_mesh(r)
	instances := []Instance_Desc{
		{object_id = 1, mesh = sheet, transform = placed({}, {20, 1, 20}), tint = {1, 1, 1}},
		{object_id = 2, mesh = box, transform = placed({0, 0.5, 0}, {1, 1, 1}), tint = {1, 1, 1}},
		{object_id = 3, mesh = sheet, transform = placed({0, 2, 0}, {3, 1, 3}), material = 1, tint = {1, 1, 1}},
		{object_id = 4, mesh = sheet, transform = placed({0, 3, 0}, {3, 1, 3}), material = 2, tint = {1, 1, 1}},
	}
	scene_given(r, instances, nil, SUN, {})
	camera := Camera{position = {0, 6, 2}, forward = {0, -6, -2}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	// What a medium leaves for what is blended after it.
	media :: proc(s: ^Stage_Pass, user: rawptr) {
		grid := stage_media_grid(s)
		pass_texture_shape(s, {resource = .Media, format = .RGBA16_Float, width = grid.cells.x, height = grid.cells.y, depth = grid.cells.z + grid.cells.w})
	}
	Case :: struct {stage: Render_Stage, without: Render_Resource, error: string}
	cases := [?]Case{
		{.Geometry, .None, ""},
		{.Direct, .Shadow_Atlas, ""},
		{.Composite, .Shadow_Atlas, "stage Composite reads Shadow_Atlas"},
		{.Transparency, .Shadow_Atlas, "stage Transparency reads Shadow_Atlas"},
		{.Lit, .Glass, "stage Lit writes Glass"},
		{.Transparency, .Media, "stage Transparency reads Media"},
		{.Resolve, .Change, "stage Resolve reads Change"},
		{.Resolve, .Water_Depth, "stage Resolve reads Water_Depth"},
		{.Resolve, .Motion, "stage Resolve reads Motion"},
		{.Resolve, .Composition, "stage Resolve reads Composition"},
		{.Output, .Taa, "stage Output reads Taa"},
		{.Output, .None, ""},
	}
	plan := plan_find(r, r.standard_pipelines[.Full])
	for c in cases {
		pass: ^Plan_Pass
		for &held in plan.passes[:plan.pass_count] {if held.stage == c.stage {pass = &held}}
		kept := pass^
		count := 0
		for use, u in kept.uses[:kept.use_count] {
			if use.resource == c.without {continue}
			pass.uses[count], pass.optional[count] = use, kept.optional[u]
			count += 1
		}
		pass.use_count = count
		for _ in 0 ..< 3 {
			frame_node(r, {stage = .Lit, name = "media", uses = {{resource = .Media, access = .Write}}, record = media})
			ok := fixture_frame(&f, {camera = camera})
			if c.error == "" {
				testing.expectf(t, ok && r.error == "", "%v as declared: %s", c.stage, r.error)
			} else {
				testing.expectf(t, !ok && strings.has_prefix(r.error, c.error), "%v without %v: %q", c.stage, c.without, r.error)
			}
		}
		if c.stage == .Resolve && c.without == .Composition {
			// With no visible glass the retained texture is neither cleared nor read.
			away := camera
			away.forward = -away.forward
			testing.expect(t, fixture_frame(&f, {camera = away}), r.error)
			testing.expect(t, r.targets.composition != 0, "the heap kept its coverage target")
		}
		pass^ = kept
	}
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

// A custom upscaler sees hardware depth and UV motion at the same surface
// as TAA. Opaque depth is still that of the moving floor, even at grazing.
@(test)
temporal_inputs_follow_the_dominant_surface_through_glass :: proc(t: ^testing.T) {
	W :: 96
	H :: 64
	centre :: H / 2 * W + W / 2
	f: Fixture
	if !fixture_init(t, &f, W, H, glass_settings()) {return}
	defer fixture_destroy(&f)
	r, d := f.renderer, f.device
	rhi.timestamps_want(d, true)
	defer rhi.timestamps_want(d, false)
	// A Lit writer has already initialized Reactive when coverage starts.
	mark :: proc(s: ^Stage_Pass, user: rawptr) {
		if s.glass != .Behind || !pass_resource(s, 0, .Reactive) {return}
		pass := rhi.Render_Pass_Desc{color_count = 1, name = "reactive test"}
		pass.colors[0] = {texture = s.pass.t.reactive, load = .Clear, store = .Store, clear = {1, 0, 0, 0}}
		rhi.cmd_begin_render_pass(s.pass.cmd, &pass)
		rhi.cmd_end_render_pass(s.pass.cmd)
		pass_timestamp(s, "after reactive")
	}
	shader := pass_shader()
	pipeline := rhi.pipeline_create_compute(d, {shader = &shader, name = "temporal inputs"})
	if !testing.expect(t, pipeline != 0, rhi.device_error(d)) {return}
	defer rhi.pipeline_destroy(d, pipeline)
	State :: struct {copy: Scale_Pass, history: bool}
	state := State{copy = {pipeline = pipeline, source = .Display, target = .Taa, scale = 1}}
	record :: proc(s: ^Stage_Pass, user: rawptr) {
		state := (^State)(user)
		state.history = s.history
		scale_record(s, &state.copy)
	}
	desc := Resolve_Desc{passes = {{stage = .Custom, name = "surface", record = record,
		user = &state, uses = {{.Display, .Read, false}, {.Depth, .Read, false},
		{.Motion, .Read, false}, {.Composition, .Read, false}, {.Reactive, .Read, false},
		{.Taa, .Write, false}}}}}
	sheet := sheet_mesh(r)
	water := glass_material(1, 1, 0.02)
	water.thickness, water.attenuation_distance, water.attenuation_color = 1, 1, {0.01, 0.02, 0.03}
	thin := glass_material(1, 1, 0.02)
	clear := thin
	clear.thickness, clear.ior = 1, 1
	blend := DEFAULT_MATERIAL
	blend.alpha_mode, blend.opacity = .Blend, 0.7
	if !testing.expect(t, materials_set(r, {water, thin, clear, blend}), r.error) {return}
	depth, opaque: [W * H]f32
	motion: [W * H][2]f16
	coverage: [W * H][2]u8
	cases := [?]struct {material: Material_Handle, grazing, behind: bool}{
		{1, false, false}, {1, true, false}, {2, false, false}, {3, false, false}, {3, false, true},
	}
	for sample in cases {
		camera := Camera{position = {0, 5, 0}, forward = {0, -1, 0}, up = {0, 0, -1},
			fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
		if sample.grazing {camera.forward, camera.up = {0, -0.18, -1}, {0, 1, 0}}
		_, proj, _ := camera_matrices(camera, f32(W) / H)
		for step in 0 ..< 4 {
			cut := step == 0 || step == 3
			if step == 3 {camera.position.x += 3}
			floor := Instance_Desc{object_id = 1, mesh = sheet, tint = 1,
				transform = placed({-0.5 * f32(step), 0, 0}, {100, 1, 100})}
			layer := Instance_Desc{object_id = 2, mesh = sheet, tint = 1, material = sample.material,
				transform = placed({f32(step), 3, 0}, {80, 1, 80})}
			layers := [3]Instance_Desc{floor, layer, {object_id = 3, mesh = sheet, tint = 1,
				material = 4, transform = placed({0, 1.5, 0}, {80, 1, 80})}}
			count := 3 if sample.behind else 2
			if sample.behind && step == 3 {count = 1}
			if !testing.expect(t, scene_update(r, 0, layers[:count], true), r.error) {return}
			handle, reason := renderer_resolve(r, desc)
			if !testing.expect(t, handle != 0, reason) {return}
			if step == 2 {
				testing.expect(t, frame_node(r, {stage = .Lit, name = "mark", record = mark,
				                              uses = {{resource = .Reactive, access = .Write}}}), r.error)
			}
			if !testing.expect(t, fixture_frame(&f, {camera = camera, camera_cut = cut}), r.error) {return}
			testing.expect_value(t, state.history, !cut)
			if step != 2 && count != 1 {continue}
			if step == 2 && rhi.device_info(d).features.timestamps {
				timings, measured := rhi.frame_timings_take(d, rhi.frame_number(d) - 1)
				found := false
				for timing in timings {
					if timing.name != "after reactive" {continue}
					found = true
					testing.expect_value(t, timing.commands.render_passes, u32(0))
				}
				testing.expect(t, measured && found, "no standalone pass before overflow")
			}
			rhi.device_wait_idle(d)
			v := &r.main.targets
			ok := golden_read_texture(d, v.depth, mem.slice_data_cast([]u8, depth[:]))
			ok &&= golden_read_depth(d, v, opaque[:])
			ok &&= golden_read_texture(d, v.motion, mem.slice_data_cast([]u8, motion[:]))
			ok &&= golden_read_texture(d, v.composition, mem.slice_data_cast([]u8, coverage[:]))
			if !testing.expect(t, ok, rhi.device_error(d)) {return}
			if count == 1 {
				testing.expect_value(t, coverage[centre], [2]u8{})
				continue
			}
			reactive: [W * H]u8
			testing.expect(t, golden_read_texture(d, v.reactive, reactive[:]), rhi.device_error(d))
			testing.expect_value(t, reactive[centre], u8(255))
			z := proj[2, 3] / (depth[centre] + proj[2, 2])
			surface := sample.material == 1
			ratio := f32(0.4) if surface else f32(1)
			dx := f32(0) if surface else 0.25 * proj[0, 0] / opaque[centre]
			testing.expectf(t, opaque[centre] > 4 && abs(z / opaque[centre] - ratio) < 0.002,
				"%v: visible depth %v over opaque %v", sample, z, opaque[centre])
			total, own := coverage[centre][0], coverage[centre][1]
			testing.expectf(t, (own >= 128) == surface && total >= own, "%v: coverage %v", sample, coverage[centre])
			if sample.behind {testing.expectf(t, abs(int(total) - 179) <= 2, "coverage through a clear sheet: %d", total)}
			testing.expectf(t, abs(f32(motion[centre].x) - dx) < 0.001 && abs(f32(motion[centre].y)) < 0.001,
				"%v: motion %v, expected [%v, 0]", sample, motion[centre], dx)
		}
	}
	testing.expectf(t, rhi.device_validation_errors(d) == 0, "validation: %s", rhi.device_validation_message(d))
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
	// Only the medium is present. Its boundary is beyond the far plane.
	testing.expect(t, scene_given(r, {sea}, nil, {}, {sky = 1}), r.error)
	air := shown(t, &f, camera, {0, 0, -2})
	frame_solid_top(r, 23, 0, {}, 12)
	wet := shown(t, &f, camera, {0, 0, -2}, 1)
	testing.expectf(t, wet.g < 0.3 * air.g && abs(wet.b / air.b - 1) < 0.02, "medium: %v over %v", wet, air)
	testing.expect(t, r.targets.glass_zbuffer == 0 && r.targets.scene_copy == 0 && r.targets.glass[0].depth == 0)
	testing.expect(t, scene_given(r, {sea, glass}, nil, {}, {sky = 1}), r.error)
	dry := shown(t, &f, camera, {0, 0, -2})
	short := [3]Vec4{{0.25, 0, 0, 0}, {0, 0.25, 0, 0}, {0, 0, 0.25, 0}}
	// The long axis of the second cabin is turned along the view.
	long := [3]Vec4{{0, 0, -0.0625, 0}, {0, 0.25, 0, 0}, {0.25, 0, 0, 0}}
	next := short
	next[2].w = 1.25 // dry between 3 and 7 m, beyond a metre of water
	// A round room beside the ray, which crosses it over less than its box: 1.25 of its 4 m.
	aside := next
	aside[0].w = -0.475
	room :: proc(box: [3]Vec4, shape := Media_Shape.Box) -> Media_Body {return {to_box = box, shape = shape}}
	Case :: struct {cuts: []Media_Body, wet: f32}
	cases := [?]Case{{{room(short)}, 8}, {{room(short), room(long)}, 2}, {{room(long), room(short)}, 2},
	                 {nil, 10}, {{room(next)}, 6}, {{room(short), room(next)}, 4}, {{room(next), room(short)}, 4},
	                 {{room(aside)}, 6}, {{room(aside, .Capsule)}, 8.751}, {{room(aside, .Cylinder)}, 8.751}}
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
				frame_solid_top(r, 23, 0, {}, level, {room(short)})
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

	// A cut outside the view keeps the medium active above the surface.
	// Requesting back lighting forces the ray-capable pipeline on the same front.
	if !testing.expect(t, len(r.scene.translucent) == 1 && r.targets.shadow_atlas.levels > 0) {return}
	cut := [3]Vec4{{1, 0, 0, 10}, {0, 1, 0, 0}, {0, 0, 1, 0}}
	colors := make([]f16, len(halves), context.temp_allocator)
	masks := make([]u8, len(halves) / 2, context.temp_allocator)
	separate := make([]u8, len(masks), context.temp_allocator)
	for split in ([2]bool{false, true}) {
		r.scene.translucent[0].transmits = split
		frame_solid_top(r, 1, 0, camera.position, 0, {{to_box = cut}})
		if !testing.expect(t, fixture_frame(&f, {camera = camera}), r.error) {return}
		rhi.device_wait_idle(f.device)
		image := colors if split else halves
		mask := separate if split else masks
		ok := golden_read_texture(f.device, r.targets.display, mem.slice_data_cast([]u8, image))
		ok &&= golden_read_texture(f.device, r.targets.composition, mask)
		if !testing.expect(t, ok, rhi.device_error(f.device)) {return}
	}
	testing.expect(t, string(masks) == string(separate), "the sheet keeps both coverage channels")
	for value, i in halves {
		a, b := f32(value), f32(colors[i])
		if abs(a - b) <= 0.002 * max(1, abs(b)) {continue}
		testing.expectf(t, false, "channel %d: mapped front %v, ray-capable pipeline %v", i, a, b)
		break
	}
	// An idle effect must not spread the light of the shallow shelf into deep water.
	idle :: proc(_: ^Stage_Pass, _: rawptr) {}
	for blend in ([2]bool{false, true}) {
		frame_media(r, {{shape = .Plane, ior = water.ior, loss = 1}})
		frame_solid_top(r, 1, 0, camera.position, 0, {{to_box = cut}})
		uses := []Render_Use{{resource = .Water_Depth}}
		if !blend {uses = nil}
		testing.expect(t, frame_node(r, {stage = .Blend, name = "empty", record = idle, uses = uses}))
		if !testing.expect(t, fixture_frame(&f, {camera = camera}), r.error) {return}
		testing.expect_value(t, r.targets.glass_wet, blend)
		rhi.device_wait_idle(f.device)
		words: [GLASS_DISPATCH_SIZE / 4]u32
		if !testing.expect(t, rhi.buffer_read_slice(f.device, r.glass_dispatch, 0, words[:])) {return}
		batch := (GLASS_DISPATCH_COPY + GLASS_DISPATCH_PAIR) / 4
		testing.expect_value(t, words[batch] != 0, !blend)
		testing.expect_value(t, words[batch + 4] != 0, blend)
		image := colors if blend else halves
		if !testing.expect(t, golden_read_texture(f.device, r.targets.display, mem.slice_data_cast([]u8, image))) {return}
	}
	for value, i in halves {
		a, b := f32(value), f32(colors[i])
		if abs(a - b) <= 0.002 * max(1, abs(b)) {continue}
		testing.expectf(t, false, "channel %d at the shelf: plain %v, idle blend %v", i, a, b)
		break
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A blended sheet among many lights, with and without shadows, takes the
// light of every one that reaches each of its points from the lists of the
// cells of the grid of the lights: the same light at a point whether the box
// of its instance is small or reaches far more lights than a list holds.
@(test)
blended_light_is_the_same_whatever_the_box_of_its_instance :: proc(t: ^testing.T) {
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
	for side, i in ([2]f32{2, 40}) {
		floor := Instance_Desc{object_id = 1, mesh = sheet, transform = placed({}, {30, 1, 30}), tint = {1, 1, 1}}
		blended := Instance_Desc{object_id = 2, mesh = sheet, transform = placed(at, {side, 1, side}), material = 1, tint = {1, 1, 1}}
		testing.expect(t, scene_given(r, {floor, blended}, lights[:], {}, {}), r.error)
		seen[i] = shown(t, &f, camera, at, 4)
		lists := r.stats.light_lists
		testing.expectf(t, lists.cells > 0 && lists.entries > 0, "the cells list the lights without shadows: %v", lists)
	}
	delta := seen[0] - seen[1]
	testing.expectf(t, seen[0].x > 0 && max(abs(delta.x), abs(delta.y), abs(delta.z)) <= 1e-3 * seen[0].x, "the same light from a small sheet and a wide one: %v and %v", seen[0], seen[1])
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
	rhi.timestamps_want(f.device, true)
	defer rhi.timestamps_want(f.device, false)
	off := shown(t, &f, camera, {})
	testing.expect(t, off.g > 0.1)
	if rhi.device_info(f.device).features.timestamps {
		timings, measured := rhi.frame_timings_take(f.device, rhi.frame_number(f.device) - 1)
		testing.expect(t, measured)
		for timing in timings {
			testing.expect(t, timing.name != "glass points" && timing.name != "glass snapshot",
			               "a sky-lit blend needs neither local lights nor a scene copy")
		}
	}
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

	// Split the same lamp across a full list, then one beyond it. Neither
	// the list nor its tree fallback should trace through the blocker.
	lamps: [abi.LIGHT_LIST_WORDS]Light_Desc
	for count in ([3]int{1, len(lamps) - 1, len(lamps)}) {
		for &lamp in lamps[:count] {
			lamp = light_x
			lamp.shadowless = true
			lamp.intensity /= f32(count)
		}
		testing.expect(t, scene_given(r, {scene_box, blocker}, lamps[:count], {}, {}), r.error)
		lit := shown(t, &f, camera, face_x, 4)
		lists := r.stats.light_lists
		testing.expectf(t, lists.cells > 0 && (lists.walked > 0) == (count == len(lamps)),
			"%d shadowless lamps: %v", count, lists)
		testing.expectf(t, abs(lit.x - lx.x) < 0.01 * lx.x,
			"%d shadowless lamps give %v, expected the unblocked %v", count, lit, lx)
	}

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

// A layer copies the scene and lets it through only where it holds glass that
// refracts: under a lit blend that covers the glass, the nearest layer holds
// the blend alone and its dispatch of the way through stays empty.
// The nearest layer shades each 8x8 tile it covers once, and no other.
@(private = "file")
check_glass_tiles :: proc(t: ^testing.T, f: ^Fixture, name: string) {
	r := f.renderer
	width, height := int(r.targets.width), int(r.targets.height)
	columns, rows := (width + 7) / 8, (height + 7) / 8
	depths := make([]f32, width * height, context.temp_allocator)
	left := make([]bool, columns * rows, context.temp_allocator)
	words := make([]u32, GLASS_DISPATCH_SIZE / 4 + columns * rows, context.temp_allocator)
	if !testing.expect(t, rhi.texture_read(f.device, r.targets.glass[0].depth, slice.to_bytes(depths)), rhi.device_error(f.device)) {return}
	if !testing.expect(t, rhi.buffer_read_slice(f.device, r.glass_dispatch, 0, words)) {return}
	covered: u32
	for depth, i in depths {
		tile := i / width / 8 * columns + i % width / 8
		if depth > 0 && !left[tile] {
			left[tile] = true
			covered += 1
		}
	}
	args := (^[4]u32)(&words[GLASS_DISPATCH_TILES / 4])^
	testing.expectf(t, covered > 0 && args == {covered, 1, 1, covered}, "%s: %d of %d tiles covered, dispatched %v", name, covered, len(left), args)
	for word in words[GLASS_DISPATCH_SIZE / 4:][:min(int(args.w), len(left))] {
		x, y := int(word & 0xffff), int(word >> 16)
		if !testing.expectf(t, x < columns && y < rows && left[y * columns + x], "%s: tile %d %d is empty or listed twice", name, x, y) {return}
		left[y * columns + x] = false
	}
}

@(test)
a_layer_without_glass_that_refracts_lets_nothing_through :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 64, 64, glass_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	blend := DEFAULT_MATERIAL
	blend.alpha_mode, blend.opacity = .Blend, 0.5
	solid := glass_material(1, 0.5, 0.02)
	solid.thickness = 0.1
	materials_set(r, {glass_material(1, 0.5), blend, glass_material(1, 0.5, 0.02), solid})
	sheet := sheet_mesh(r)
	floor := Instance_Desc{object_id = 1, mesh = sheet, transform = placed({}, {20, 1, 20}), tint = {1, 1, 1}}
	pane := Instance_Desc{object_id = 2, mesh = sheet, transform = placed({0, 1, 0}, {2, 1, 2}), material = 1, tint = {1, 1, 1}}
	over := Instance_Desc{object_id = 3, mesh = sheet, transform = placed({0, 2, 0}, {6, 1, 6}), material = 2, tint = {1, 1, 1}}
	under := Instance_Desc{object_id = 3, mesh = sheet, transform = placed({0, 0.5, 0}, {1, 1, 1}), material = 2, tint = {1, 1, 1}}
	above := Camera{position = {0, 5, 0}, forward = {0, -1, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	// At four metres, the last pixel of the centre 2x2 is 1.5 pixel widths off axis.
	pixel := 8 * math.tan(f32(math.PI / 6)) / 64
	speck := pane
	speck.transform = placed({1.5 * pixel, 1, 1.5 * pixel}, {pixel, 1, pixel})
	smooth, slab := pane, pane
	smooth.material, slab.material = 3, 4
	Case :: struct {name: string, scene: []Instance_Desc, through: [GLASS_LAYERS_MAX]bool, blur: bool}
	for c in ([]Case{
		{"glass alone", {floor, pane}, {true, false}, true},
		{"smooth glass", {floor, smooth}, {false, false}, false},
		{"a smooth sheet that refracts", {floor, slab}, {true, false}, true},
		{"a blend over the glass", {floor, pane, over}, {false, true}, true},
		{"a blend under the glass", {floor, pane, under}, {true, false}, true},
		{"one pixel of glass over a blend", {floor, speck, under}, {true, false}, true},
	}) {
		testing.expect(t, scene_given(r, c.scene, nil, SUN, {}), r.error)
		shown(t, &f, above, {})
		rhi.device_wait_idle(f.device)
		words: [GLASS_DISPATCH_SIZE / 4]u32
		if !testing.expect(t, rhi.buffer_read_slice(f.device, r.glass_dispatch, 0, words[:])) {continue}
		check_glass_tiles(t, &f, c.name)
		for k in 0 ..< GLASS_LAYERS_MAX {
			at := (GLASS_DISPATCH_THROUGH + 16 * k) / 4
			testing.expectf(t, (words[at] != 0 && words[at + 2] == 1) == c.through[k], "%s: layer %d lets the scene through: %v", c.name, k, words[at:at + 3])
			// At 64x64 the pane ends inside the image. A ray may bend
			// beyond it, so every requested copy still covers its full mip.
			if c.through[k] {
				testing.expectf(t, words[at] == 8 && words[at + 1] > 0 && words[at + 1] < 8, "%s: dispatch %v", c.name, words[at:at + 3])
			}
			snapshot := (GLASS_DISPATCH_COPY + GLASS_DISPATCH_LAYER * k) / 4
			for batch in 0 ..= GLASS_MIP_BATCHES {
				start := snapshot + GLASS_DISPATCH_PAIR / 4 * batch
				want: [3]u32
				if c.through[k] && (batch == 0 || batch == 1 && c.blur) {
					side := u32(8) >> u32(batch)
					want = {side, side, 1}
				}
				got := [3]u32{words[start], words[start + 1], words[start + 2]}
				testing.expectf(t, got == want, "%s: layer %d batch %d got %v, want %v", c.name, k, batch, got, want)
				testing.expect_value(t, words[start + 4], u32(0))
			}
		}
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A refraction ray can land beyond the pane. Shrinking a copy is safe only if the
// deeper pane already took a complete snapshot, including all of the blurred levels.
@(test)
glass_reuses_only_unchanged_rows_of_a_deeper_snapshot :: proc(t: ^testing.T) {
	f: Fixture
	settings := glass_settings()
	settings.glass_layers, settings.render_scale = 2, 1
	if !fixture_init(t, &f, 383, 319, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	water, pane := glass_material(1, 1, 0.02), glass_material(1, 0.76, 0.63)
	water.thickness, pane.thickness = 1, 0.04
	smooth := glass_material(1, 1, 0.02)
	if !testing.expect(t, materials_set(r, {water, pane, smooth}), r.error) {return}
	sheet := sheet_mesh(r)
	sea := Instance_Desc{object_id = 23, mesh = sheet, material = 1, tint = 1,
		transform = placed({0, 12, 0}, {60, 1, 60})}
	front := Instance_Desc{object_id = 24, mesh = sheet, material = 2, tint = 1,
		transform = standing({0, 0.3, -1.7}, 2, 1.05)}
	camera := Camera{forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 70,
		near = 0.05, far = 10, exposure = UNIT_EXPOSURE}
	for c in ([]struct{overlap, blurred: bool}{{true, true}, {true, false}, {false, false}}) {
		overlap := c.overlap
		back := front
		back.object_id, back.material = 25, 2 if c.blurred else 3
		back.transform = standing({0.2, 0.6, -2.7}, 1.6, 0.87) if overlap else
		                 standing({2.5, 0.6, -2.7}, 0.52, 0.87)
		if !testing.expect(t, scene_given(r, {sea, front, back}, nil, {}, {sky = 1}), r.error) {return}
		frame_solid_top(r, sea.object_id, 0, {}, 12)
		if !testing.expect(t, fixture_frame(&f, {camera = camera}), r.error) {return}
		rhi.device_wait_idle(f.device)
		words: [GLASS_DISPATCH_SIZE / 4]u32
		if !testing.expect(t, rhi.buffer_read_slice(f.device, r.glass_dispatch, 0, words[:])) {return}
		rows := words[GLASS_DISPATCH_THROUGH / 4 + 1]
		testing.expect_value(t, words[(GLASS_DISPATCH_THROUGH + 16) / 4 + 1] != 0, overlap)
		testing.expect(t, rows > 0 && rows < groups(r.targets.height, 8))
		at := GLASS_DISPATCH_COPY / 4 + 1
		full := groups(r.targets.height, 8)
		testing.expect_value(t, words[at], rows if overlap else full)
		testing.expect_value(t, words[at + GLASS_DISPATCH_LAYER / 4], full if overlap else 0)
		for level: u32 = 1; level < glass_scene_levels(&r.targets); level += DEPTH_PYRAMID_BATCH {
			at += GLASS_DISPATCH_PAIR / 4
			full = max(1, r.targets.height >> (level + 3))
			covered := min(full, groups(rows, 1 << level))
			// A smooth rear pane supplied mip zero alone.
			testing.expect_value(t, words[at], covered if c.blurred else full)
			testing.expect_value(t, words[at + GLASS_DISPATCH_LAYER / 4], full if c.blurred else 0)
		}
	}
	// A bright edge and partial coverage reach the last tile on both axes.
	front.transform = standing({0.8, -0.6, -1.7}, 2, 1.8)
	wall := Instance_Desc{object_id = 26, mesh = sheet, emission = {16, 0, 0}, tint = 1,
		transform = standing({0.3, 0, -3}, 2, 8)}
	if !testing.expect(t, scene_given(r, {front, wall}, nil, {}, {use_background = true, background = {0, 0, 1}}), r.error) {return}
	if !testing.expect(t, fixture_frame(&f, {camera = camera}), r.error) {return}
	rhi.device_wait_idle(f.device)
	check_glass_mips(t, &f, camera)
	check_glass_tiles(t, &f, "the last tiles")
	testing.expect(t, rhi.device_validation_errors(f.device) == 0, rhi.device_validation_message(f.device))
}

// Under the water a frame publishes (frame_media), the sun reaches what it lights by one way down whatever
// draws it: an opaque floor, a blended pane and a glass pane take what the water over them takes of each
// colour and the share its surface lets in; a floor in a dry room under the sea loses only the water over
// the room; a sun pattern scales it by its strength, which over 1 never darkens its shade further; a band
// of flat waves over the sea, whether a point is in it or under it, changes nothing; within the reach of
// waves past their map a surface is at the surface, as the sheet of the water far away; and the first 25 cm
// under the surface fade in.
@(test)
the_sun_under_the_water_reaches_opaques_blends_glass_and_dry_rooms_alike :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 96, 64, glass_settings()) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	blend := DEFAULT_MATERIAL
	blend.alpha_mode, blend.base_color, blend.opacity = .Blend, {0.8, 0.8, 0.8}, 0.7
	materials_set(r, {blend, glass_material({0.8, 0.8, 0.8}, 0.6)})
	sheet := sheet_mesh(r)
	camera := Camera{position = {0, 6, 0.01}, forward = {0, -1, -0.001}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	SURFACE :: f32(2)
	LOSS :: Vec3{0.3, 0.1, 0.05}
	sea := Media_Body{to_box = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}}, still = SURFACE, shape = .Plane, ior = 1.333, loss = LOSS, diffuse_share = 1}
	shallow := sea
	shallow.still = 1.1
	// A room from y -0.5 to 1.5 around the floor, which takes the water out of where it is.
	room := Media_Body{to_box = {{1.0 / 30, 0, 0, 0}, {0, 0.5, 0, -0.25}, {0, 0, 1.0 / 30, 0}}}
	Case :: struct {
		name:    string,
		pane:    Material_Handle, // material of a pane a metre down over a black floor; 0: a grey floor alone
		bodies:  []Media_Body,
		at:      Vec3,
		water:   f32, // metres of water the sun crosses down to it
		pattern: f32, // strength of a sun pattern the same at every depth; 0: none
		band:    f32, // how far from the still surface a band of flat waves over the sea reaches; 0: none
		away:    bool, // the map of that band lies away from the point
		bright:  bool, // that sun pattern is of twice the sun, not of a half
		scale:   f32, // what the pattern makes of the sun
	}
	cases := []Case{
		{"an opaque floor two metres down", 0, {sea}, {1, 0, 0.5}, 2, 0, 0, false, false, 1},
		{"a blended pane a metre down", 1, {sea}, {0, 1, 0}, 1, 0, 0, false, false, 1},
		{"a glass pane a metre down", 2, {sea}, {0, 1, 0}, 1, 0, 0, false, false, 1},
		{"a floor in a dry room under the sea", 0, {room, sea}, {1, 0, 0.5}, 0.5, 0, 0, false, false, 1},
		{"an opaque floor under a pattern of a half", 0, {sea}, {1, 0, 0.5}, 2, 1, 0, false, false, 0.5},
		{"a blended pane under half that pattern", 1, {sea}, {0, 1, 0}, 1, 0.5, 0, false, false, 0.75},
		{"an opaque floor under a band of waves it is out of", 0, {sea}, {1, 0, 0.5}, 2, 0, 1, false, false, 1},
		{"a blended pane in a band of flat waves", 1, {sea}, {0, 1, 0}, 1, 0, 1.5, false, false, 1},
		{"a blended pane a tenth of a metre down", 1, {shallow}, {0, 1, 0}, 0.1, 0, 0, false, false, 1},
		{"a blended pane within the reach of waves whose map lies away", 1, {sea}, {0, 1, 0}, 0, 0, 1.5, true, false, 1},
		{"an opaque floor under four times a pattern of a half", 0, {sea}, {1, 0, 0.5}, 2, 4, 0, false, false, 0.5},
		{"an opaque floor under half a pattern of two", 0, {sea}, {1, 0, 0.5}, 2, 0.5, 0, false, true, 1.5},
		{"an opaque floor under a pattern of two", 0, {sea}, {1, 0, 0.5}, 2, 1, 0, false, true, 2},
		{"a blended pane under 1.7 times a pattern of two", 1, {sea}, {0, 1, 0}, 1, 1.7, 0, false, true, 2.7},
	}
	// Patterns of a half and of twice the sun: planes 0 to 3 in one texture, plane 4 in the red of another.
	patterns: [2][2]Texture_Handle
	for &planes, i in patterns {
		texels: [4 * 4 * 4]f16
		for &texel in texels {texel = 0.5 if i == 0 else 2}
		for &plane, k in planes {
			ok: bool
			plane, ok = texture_add_dynamic(r, 4, 4, .RGBA16F, false, "test sun pattern" if k == 0 else "test sun pattern deepest", mem.slice_data_cast([]u8, texels[:]))
			if !testing.expect(t, ok, r.error) {return}
		}
	}
	// A band of waves as flat as the still surface: no height over it, a normal straight up.
	flat: [4 * 4 * 4]f16
	band, band_ok := texture_add_dynamic(r, 4, 4, .RGBA16F, false, "test band", mem.slice_data_cast([]u8, flat[:]))
	if !testing.expect(t, band_ok, r.error) {return}
	sun := Sun_Desc{direction = {0, 1, 0}, color = {1, 1, 1}, illuminance = math.PI, enabled = true, scattering = 1}
	entering, loss := 1 - mm.fresnel_dielectric(1, 1.333), LOSS
	for c in cases {
		floor := Instance_Desc{object_id = 1, mesh = sheet, transform = placed({}, {20, 1, 20}), tint = 0.5 if c.pane == 0 else 0}
		pane := Instance_Desc{object_id = 2, mesh = sheet, transform = placed({0, 1, 0}, {3, 1, 3}), material = c.pane, tint = {1, 1, 1}}
		scene_given(r, {floor, pane} if c.pane != 0 else {floor}, nil, sun, {})
		lit: [2]Vec3
		for bodies, i in ([2][]Media_Body{nil, c.bodies}) {
			for _ in 0 ..< 3 {
				pattern := Media_Pattern{planes = patterns[1 if c.bright else 0], depths = {1, 2, 4, 8, 16}, side = 4, strength = c.pattern} if c.pattern > 0 else {}
				frame_media(r, bodies, pattern, {texture = band, low = {50, 50} if c.away else {-10, -10}, side = 20, reach = c.band} if c.band > 0 else {})
				testing.expect(t, fixture_frame(&f, {camera = camera}), r.error)
			}
			lit[i] = read_halves(t, &f, r.targets.display, glass_pixel(r, camera, c.at))
		}
		for k in 0 ..< 3 {
			// Under the first MEDIA_SURFACE_FADE (0.25 m) of water the sun fades in from all of it.
			expected := math.lerp(f32(1), (1 if c.away else entering) * math.exp(-loss[k] * c.water) * c.scale, min(c.water / 0.25, 1))
			testing.expectf(t, lit[0][k] > 0.02 && abs(lit[1][k] / lit[0][k] - expected) < 0.03 * expected, "%s: the sun through the water %v of %v, expected %v", c.name, lit[1] / lit[0], lit[0], expected)
		}
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}
