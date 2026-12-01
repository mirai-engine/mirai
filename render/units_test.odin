package mirai_render

import "core:math"
import "core:mem"
import "core:testing"
import "mirai:rhi"

@(private = "file")
Units_Fixture :: struct {
	using base: Fixture,
	floor:      Instance_Desc,
}

// A white Lambert floor wider than the view, without reflections, TAA and, unless asked, GI.
@(private = "file")
units_fixture :: proc(t: ^testing.T, f: ^Units_Fixture, gi := false, loc := #caller_location) -> bool {
	settings := DEFAULT_SETTINGS
	settings.taa = false
	if !fixture_init(t, f, 64, 64, settings, loc = loc) {return false}
	lambert := DEFAULT_MATERIAL
	lambert.specular_factor = 0
	materials_set(f.renderer, {lambert})
	scale := Mat4(1)
	scale[0, 0], scale[2, 2] = 40, 40
	f.floor = {object_id = 1, mesh = unit_square(f.renderer), transform = scale, material = 1, tint = {1, 1, 1}}
	return true
}

@(private = "file")
unit_square :: proc(r: ^Renderer) -> Mesh_Handle {
	vertices := [4]Mesh_Vertex{{position = {-0.5, 0, -0.5}, normal = {0, 1, 0}, color = {1, 1, 1}}, {position = {0.5, 0, -0.5}, normal = {0, 1, 0}, color = {1, 1, 1}}, {position = {0.5, 0, 0.5}, normal = {0, 1, 0}, color = {1, 1, 1}}, {position = {-0.5, 0, 0.5}, normal = {0, 1, 0}, color = {1, 1, 1}}}
	indices := [6]u32{0, 2, 1, 0, 3, 2}
	mesh, _ := mesh_add(r, vertices[:], indices[:])
	return mesh
}

@(private = "file")
DOWN :: Camera{position = {0, 3, 0}, forward = {0, -3, 0}, up = {0, 0, -1}, fov_y = 40, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}

@(private = "file")
near :: proc(value, expected, share: f32) -> bool {return abs(value - expected) <= abs(expected) * share}

@(private = "file")
exposure_state :: proc(t: ^testing.T, f: ^Units_Fixture) -> Gpu_Exposure {
	rhi.device_wait_idle(f.device)
	state: [1]Gpu_Exposure
	testing.expect(t, rhi.buffer_read_slice(f.device, f.renderer.main.exposure, 0, state[:]), rhi.device_error(f.device))
	return state[0]
}

// The EV100 of a frame 1/60 s on that cuts to `camera`.
@(private = "file")
exposure_cut :: proc(t: ^testing.T, f: ^Units_Fixture, camera: Camera, time: ^f32) -> f32 {
	time^ += 1.0 / 60
	testing.expect(t, renderer_frame(f.renderer, {camera = camera, camera_cut = true, time = time^}), f.renderer.error)
	return exposure_state(t, f).ev100
}

// Render units at a point of the view, as a share of its width and height from the top left.
@(private = "file")
render_units_at :: proc(t: ^testing.T, f: ^Units_Fixture, target: rhi.Texture, x, y: f32) -> Vec3 {
	r := f.renderer
	rhi.device_wait_idle(f.device)
	pixels := make([]f16, int(r.targets.width * r.targets.height) * 4, context.temp_allocator)
	testing.expect(t, golden_read_texture(f.device, target, mem.slice_data_cast([]u8, pixels)), rhi.device_error(f.device))
	at := (int(y * f32(r.targets.height)) * int(r.targets.width) + int(x * f32(r.targets.width))) * 4
	return {f32(pixels[at]), f32(pixels[at + 1]), f32(pixels[at + 2])}
}

// An unlit square of relative emission over the left half of the view, a hand above the floor.
@(private = "file")
glow_over_the_left :: proc(f: ^Units_Fixture) -> Instance_Desc {
	transform := Mat4(1)
	transform[0, 0], transform[2, 2] = 1.2, 3
	transform[0, 3], transform[1, 3] = -0.6, 0.5
	return {object_id = 2, mesh = f.floor.mesh, transform = transform, material = 2, tint = {1, 1, 1}}
}

// A relative emission is the value the exposed image shows, whatever the
// exposure, and the meter does not count it: the exposure is the floor's.
@(test)
a_relative_emission_shows_its_value_at_any_exposure_and_is_not_metered :: proc(t: ^testing.T) {
	f: Units_Fixture
	if !units_fixture(t, &f) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	lambert, glow := DEFAULT_MATERIAL, DEFAULT_MATERIAL
	lambert.specular_factor = 0
	glow.unlit, glow.emission, glow.emission_mode = true, {0.5, 0.25, 0.1}, .Relative
	materials_set(r, {lambert, glow})
	// A sun a meter does not clamp: the floor shows 1000 / pi nits.
	sun := Sun_Desc{direction = {0, 1, 0}, color = {1, 1, 1}, illuminance = 1000, enabled = true, indirect = 1, scattering = 1}
	scene_given(r, {f.floor, glow_over_the_left(&f)}, nil, sun, {})
	for ev in ([2]f32{11, 3}) {
		camera := DOWN
		camera.exposure = {mode = .Manual, ev100 = ev, own = true}
		testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
		shown := render_units_at(t, &f, r.targets.image, 0.25, 0.5) * exposure_state(t, &f).exposure
		testing.expectf(t, near(shown.x, 0.5, 0.02) && near(shown.y, 0.25, 0.02) && near(shown.z, 0.1, 0.03), "at EV100 %v the exposed image shows %v", ev, shown)
	}
	metered :: proc(t: ^testing.T, f: ^Units_Fixture, instances: []Instance_Desc, sun: Sun_Desc) -> f32 {
		r := f.renderer
		scene_given(r, instances, nil, sun, {})
		camera := DOWN
		camera.exposure = {}
		for _ in 0 ..< 3 {testing.expect(t, renderer_frame(r, {camera = camera, time = 0}), r.error)}
		return exposure_state(t, f).ev100
	}
	floor := metered(t, &f, {f.floor}, sun)
	covered := metered(t, &f, {f.floor, glow_over_the_left(&f)}, sun)
	testing.expectf(t, abs(covered - floor) < 0.2, "half the view glowing leaves the exposure of the floor: EV100 %v and %v", covered, floor)
	// The same square glowing in nits, ten times the floor, is light the meter counts.
	glow.emission, glow.emission_mode = 10 * 1000 / math.PI, .Physical
	materials_set(r, {lambert, glow})
	physical := metered(t, &f, {f.floor, glow_over_the_left(&f)}, sun)
	testing.expectf(t, physical > floor + 1, "a physical glow raises it: EV100 %v from %v", physical, floor)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// While the exposure adapts to 4 EV less light and back, a relative emission
// shows its value but for what the exposure moved in that frame: its passes
// take the exposure the GPU left for the view in the frame before.
@(test)
a_relative_emission_follows_an_adapting_exposure_a_frame_behind :: proc(t: ^testing.T) {
	f: Units_Fixture
	if !units_fixture(t, &f) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	lambert, glow := DEFAULT_MATERIAL, DEFAULT_MATERIAL
	lambert.specular_factor = 0
	glow.unlit, glow.emission, glow.emission_mode = true, {0.5, 0.25, 0.1}, .Relative
	materials_set(r, {lambert, glow})
	camera := DOWN
	camera.exposure = {range = {-6, 24}, adaptation = 1, own = true}
	strong := Sun_Desc{direction = {0, 1, 0}, color = {1, 1, 1}, illuminance = 1600000, enabled = true, indirect = 1, scattering = 1}
	weak := strong
	weak.illuminance = 100000
	scene_given(r, {f.floor, glow_over_the_left(&f)}, nil, strong, {})
	time := f32(0)
	exposure_cut(t, &f, camera, &time)
	// And a frame on, for the CPU to read back the exposure of the cut.
	time += 1.0 / 60
	testing.expect(t, renderer_frame(r, {camera = camera, time = time}), r.error)
	for sun in ([2]Sun_Desc{weak, strong}) {
		scene_given(r, {f.floor, glow_over_the_left(&f)}, nil, sun, {})
		before := exposure_state(t, &f).ev100
		previous, moved := before, f32(0)
		for _ in 0 ..< 60 {
			time += 1.0 / 60
			testing.expect(t, renderer_frame(r, {camera = camera, time = time}), r.error)
			state := exposure_state(t, &f)
			shown := render_units_at(t, &f, r.targets.image, 0.25, 0.5).y * state.exposure
			apart, step := abs(math.log2(shown / 0.25)), abs(state.ev100 - previous)
			testing.expectf(t, apart <= step + 0.01, "the glow is %v EV off while the exposure moved %v EV in the frame", apart, step)
			previous, moved = state.ev100, max(moved, step)
		}
		testing.expectf(t, abs(previous - before) > 3.5 && moved > 0.15, "the exposure adapts to 4 EV: %v EV in a second, at most %v EV a frame", previous - before, moved)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// With nothing to meter, as when all the view glows relative to the exposure
// in front of a backdrop, the exposure begins at a middle gray card under the
// sun and the sky, and the glow shows its value.
@(test)
with_nothing_to_meter_the_exposure_begins_at_a_card_under_the_sun_and_sky :: proc(t: ^testing.T) {
	f: Units_Fixture
	if !units_fixture(t, &f) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	glow := DEFAULT_MATERIAL
	glow.unlit, glow.emission, glow.emission_mode = true, {0.5, 0.25, 0.1}, .Relative
	materials_set(r, {glow})
	covering := f.floor
	covering.material = 1
	// 30 degrees above the horizon: half the light of the sun overhead, an EV below the strongest light.
	scene_given(r, {covering}, nil, {direction = {0, 0.5, 0.8660254}, color = {1, 1, 1}, illuminance = 100000, enabled = true, indirect = 1, scattering = 1}, {sky = {1000, 1000, 1000}, background = {0, 0, 0}, use_background = true})
	camera := DOWN
	camera.exposure = {}
	for _ in 0 ..< 4 {testing.expect(t, renderer_frame(r, {camera = camera, time = 0}), r.error)}
	state := exposure_state(t, &f)
	card := MIDDLE_GRAY * (100000 * 0.5 / math.PI + 1000)
	testing.expectf(t, abs(state.ev100 - math.log2(card * 100 / LIGHT_METER_K)) < 0.1, "EV100 %v for a card of %v nits", state.ev100, card)
	shown := render_units_at(t, &f, r.targets.image, 0.5, 0.5) * state.exposure
	testing.expectf(t, near(shown.x, 0.5, 0.02) && near(shown.y, 0.25, 0.02) && near(shown.z, 0.1, 0.03), "the glow shows %v", shown)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

@(test)
the_scene_exposes_the_views_whose_camera_has_no_exposure :: proc(t: ^testing.T) {
	f: Units_Fixture
	if !units_fixture(t, &f) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	scene_given(r, {f.floor}, nil, {direction = {0, 1, 0}, color = {1, 1, 1}, illuminance = 100000, enabled = true, indirect = 1, scattering = 1}, {})
	metered := DOWN
	metered.exposure = {}
	testing.expect(t, renderer_frame(r, {camera = metered, time = 0}), r.error)
	plain := exposure_state(t, &f)
	scene_set_exposure(r, {compensation = 1})
	testing.expect(t, renderer_frame(r, {camera = metered, time = 0}), r.error)
	brighter := exposure_state(t, &f)
	testing.expectf(t, near(brighter.exposure, 2 * plain.exposure, 0.01), "+1 EV of the scene doubles the exposure of a camera without its own: %v from %v", brighter.exposure, plain.exposure)
	scene_set_exposure(r, {mode = .Manual, ev100 = 10})
	testing.expect(t, renderer_frame(r, {camera = metered, time = 0}), r.error)
	manual := exposure_state(t, &f)
	testing.expectf(t, manual.ev100 == 10, "a Manual scene exposes a camera without its own at its EV100: %v", manual.ev100)
	own := metered
	own.exposure = {own = true}
	testing.expect(t, renderer_frame(r, {camera = own, time = 0}), r.error)
	replaced := exposure_state(t, &f)
	testing.expectf(t, near(replaced.exposure, plain.exposure, 0.01), "the exposure of a camera replaces that of the scene: %v, not %v", replaced.exposure, manual.exposure)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}
