package portals

import "core:fmt"
import "core:mem"
import "mirai:asset"
import "core:math"
import "core:math/linalg"
import "core:path/filepath"
import "core:testing"
import "mirai:host"
import gpu "mirai:render"
import "mirai:rhi"
import "mirai:rhi/shared_device"
import "mirai:std/base"
import mm "mirai:std/math"

// The nested view of a mirror on the GPU, with the shaders of the engine and
// those of the plugin: a generation into .mirai/tmp of the engine, which the
// tests after the first find up to date.

@(private = "file")
ROOT :: #directory + "/../../.."

@(private = "file")
WIDTH :: 96
@(private = "file")
HEIGHT :: 64

@(private = "file")
Gpu_Fixture :: struct {
	device:   ^rhi.Device,
	renderer: gpu.Renderer,
	assets:   host.Assets,
	app:      host.App,
	cube:     gpu.Mesh_Handle,
}

@(private = "file")
gpu_fixture_init :: proc(t: ^testing.T, f: ^Gpu_Fixture) -> bool {
	root, _ := filepath.clean(ROOT, context.temp_allocator)
	// mirai test generates them: cook is not shipped, and the game compiles its test files.
	output := fmt.tprintf("%s/.mirai/test-shaders/portals", root)
	loaded, problem := gpu.shader_assets_load(output)
	if !testing.expect(t, problem == "", problem) {return false}
	device := shared_device.take_or_skip(t)
	if device == nil {
		gpu.shader_assets_destroy(&loaded)
		return false
	}
	f.device = device
	settings := gpu.DEFAULT_SETTINGS
	settings.taa, settings.gi_enabled = false, false
	if !testing.expect(t, gpu.renderer_init(&f.renderer, {device = device, width = WIDTH, height = HEIGHT, settings = settings, shaders = &loaded}), f.renderer.error) {return false}
	folder := base.test_folder(t, "portals-gpu")
	if folder == "" || !testing.expect(t, host.assets_init(&f.assets, {root = folder, renderer = &f.renderer})) {return false}
	f.app = host.App{allocator = context.allocator, renderer = &f.renderer, assets = &f.assets, device = device}
	cube := host.assets_shape(&f.assets, .Cube)
	if !testing.expect(t, cube != nil) {return false}
	f.cube = cube.handle
	gpu.scene_world(&f.renderer, 1)
	return true
}

@(private = "file")
gpu_fixture_destroy :: proc(f: ^Gpu_Fixture) {
	if f.device == nil {return}
	host.assets_destroy(&f.assets)
	gpu.renderer_destroy(&f.renderer)
}

@(private = "file")
trs :: proc(position, scale: [3]f32) -> matrix[4, 4]f32 {
	m: matrix[4, 4]f32 = 1
	m[0, 0], m[1, 1], m[2, 2] = scale.x, scale.y, scale.z
	m[0, 3], m[1, 3], m[2, 3] = position.x, position.y, position.z
	return m
}

// The gate of a mirror as portals_render makes it, without its body.
@(private = "file")
mirror_gate :: proc(shown: mm.Transform) -> Gate {
	normal := mm.quat_rotate(shown.rotation, [3]f32{0, 0, 1})
	plane := [4]f32{normal.x, normal.y, normal.z, -(normal.x * shown.position.x + normal.y * shown.position.y + normal.z * shown.position.z)}
	gate := Gate{entrance = {shown.position, shown.rotation, {shown.scale.x, shown.scale.y, 1}}, exit = shown, mirror = true, plane = plane, exit_plane = plane}
	gate.through = gate_through(shown, shown, true)
	gate.previous = gate.through
	for &corner, i in gate.corners {
		corner = shown.position + mm.quat_rotate(shown.rotation, [3]f32{(i & 1 != 0 ? 0.5 : -0.5) * shown.scale.x, (i & 2 != 0 ? 0.5 : -0.5) * shown.scale.y, 0})
	}
	return gate
}

// A surface with its own F0 and a coat, behind the camera, seen only in a
// mirror in front of it: the visibility pass of the view keeps what it reflects and
// its layers, which the frustum of the view alone does not see the need for,
// and the pixels of the view itself reflect as they do without the target.
@(test)
a_surface_seen_only_in_a_mirror_keeps_its_reflectance_and_layers :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	r := &f.renderer
	values := host.assets_material_values(&f.assets, 0)
	// Under the coat the base meets an IOR of 1.5 instead of the air: its F0 is that of a relative IOR of 2.
	values.ior, values.specular_color = 3, {0.2, 0.8, 0.4}
	values.coat.weight, values.coat.ior = 1, 1.5
	material, derived := host.assets_material_derive(&f.assets, values)
	if !testing.expect(t, derived) {return}
	host.assets_commit(&f.assets)
	gpu.scene_set_environment(r,{direction = {0.2, 1, 0.3}, color = {1, 1, 1}, illuminance = math.PI, enabled = true, indirect = 1, scattering = 1},{sky = {0.3, 0.4, 0.6}})
	gpu.scene_update(r,0,{
		{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, -4}, {20, 0.2, 20}), tint = {0.5, 0.5, 0.5}},
		{object_id = 2, mesh = f.cube, transform = trs({0, 1, 3}, {6, 6, 0.2}), material = gpu.Material_Handle(material), tint = {1, 1, 1}},
	},true)
	camera := gpu.Camera{position = {0, 1, 0}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.1, far = 100, exposure = gpu.UNIT_EXPOSURE}
	state := new(Portals_Gpu)
	defer free(state)
	state.gates[0] = mirror_gate({position = {0, 1, -3}, rotation = 1, scale = {2, 2, 1}})
	state.count = 1
	state.nested = true
	state.constants.count = 1
	for _ in 0 ..< 3 {
		state.pipeline = gpu.stage_pipeline(r, {stage = .Mask, shader = "portal_mask", name = "portal masks"})
		if !testing.expect(t, state.pipeline != 0, "the shaders of the plugin have the mask of portals") {return}
		testing.expect(t, gpu.frame_node(r, {stage = .Lit, name = "surface readback", uses = {{resource = .Normal}}, record = proc(_: ^gpu.Stage_Pass, _: rawptr) {}}))
		testing.expect(t, gpu.frame_node(r,{stage=.Mask,name="portals",uses={{resource=.Nested_Views,access=.Write}},record=portals_record,user=state}))
		testing.expect(t, gpu.renderer_frame(r, {camera = camera, inspection = {mode = .Specular}}), r.error)
	}
	rhi.device_wait_idle(f.device)
	targets := &r.targets
	w, h := int(targets.width), int(targets.height)
	x, y := w / 2, h / 2
	specular_pixels := make([][4]f16, w * h, context.temp_allocator)
	normals := make([]u32, w * h, context.temp_allocator)
	if !testing.expect(t, rhi.texture_read(f.device, targets.display, mem.slice_data_cast([]u8, specular_pixels)) &&
	                     rhi.texture_read(f.device, targets.normal, mem.slice_data_cast([]u8, normals)), rhi.device_error(f.device)) {return}
	f0 := specular_pixels[y * w + x]
	seen := [3]f32{f32(f0[0]), f32(f0[1]), f32(f0[2])}
	testing.expectf(t, abs(seen.x - 0.2 / 9) < 0.004 && abs(seen.y - 0.8 / 9) < 0.004 && abs(seen.z - 0.4 / 9) < 0.004, "the mirror shows the F0 of the surface: %v", seen)
	_, flags := gpu.gbuffer_normal_decode(normals[y * w + x])
	coated := .Coat in transmute(asset.Material_Layers)flags
	testing.expect(t, coated, "the mirror shows the coat of the surface")
	// The ground in front of the mirror, in the view itself: the default dielectric of its albedo.
	ground := specular_pixels[(h - 2) * w + x]
	testing.expectf(t, abs(f32(ground[0]) - 0.04) < 0.005 && ground[3] == 1, "the view itself reflects what its albedo gives: %v", ground)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation reported %d errors; last: %s", rhi.device_validation_errors(f.device), rhi.device_validation_message(f.device))
}

// A mirror in front of a player in first person shows its body and never its
// viewmodel: the view draws the weapon, the nested view of the mirror the body
// alone.
@(test)
a_mirror_shows_the_body_of_the_player_and_never_its_viewmodel :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	r := &f.renderer
	gpu.scene_set_environment(r, {direction = {0.2, 1, 0.3}, color = {1, 1, 1}, illuminance = math.PI, enabled = true}, {sky = {0.3, 0.4, 0.6}})
	eye := [3]f32{0, 1.6, 0}
	gpu.scene_update(r, 0, {
		{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, -4}, {20, 0.2, 20}), tint = {0.5, 0.5, 0.5}},
		// The body around the eye, blue, and the weapon under it, red.
		{object_id = 2, mesh = f.cube, transform = trs({0, 0.85, 0.05}, {0.5, 1.7, 0.3}), tint = {0, 0, 1}, owner = 1},
		{object_id = 3, mesh = f.cube, transform = trs(eye + {0.12, -0.12, -0.45}, {0.05, 0.05, 0.4}), tint = {1, 0, 0}, owner = 1, viewmodel = true},
	}, true)
	gpu.scene_set_viewmodels(r, {55 * math.RAD_PER_DEG, 0, 0, 0})
	camera := gpu.Camera{position = eye, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 90, near = 0.05, far = 100, exposure = gpu.UNIT_EXPOSURE, own = 1}
	state := new(Portals_Gpu)
	defer free(state)
	state.gates[0] = mirror_gate({position = {0, 1.2, -2}, rotation = 1, scale = {3, 2.4, 1}})
	state.count = 1
	state.nested = true
	state.constants.count = 1
	for _ in 0 ..< 3 {
		state.pipeline = gpu.stage_pipeline(r, {stage = .Mask, shader = "portal_mask", name = "portal masks"})
		if !testing.expect(t, state.pipeline != 0, "the shaders of the plugin have the mask of portals") {return}
		testing.expect(t, gpu.frame_node(r,{stage=.Mask,name="portals",uses={{resource=.Nested_Views,access=.Write}},record=portals_record,user=state}))
		testing.expect(t, gpu.renderer_frame(r, {camera = camera, inspection = {mode = .Albedo}}), r.error)
	}
	rhi.device_wait_idle(f.device)
	targets := &r.targets
	count := int(targets.width * targets.height)
	albedo := make([]f16, count * 4, context.temp_allocator)
	depths := make([]f32, count, context.temp_allocator)
	testing.expect(t, rhi.texture_read(f.device, targets.display, mem.slice_data_cast([]u8, albedo)) && gpu.opaque_depth_read(f.device, targets, depths), rhi.device_error(f.device))
	body, weapon, nested, drawn := 0, 0, 0, 0
	for i in 0 ..< count {
		red, blue := albedo[i * 4] > 0.3 && albedo[i * 4 + 2] < 0.05, albedo[i * 4 + 2] > 0.3 && albedo[i * 4] < 0.05
		if depths[i] < 0 {
			nested += 1
			if blue {body += 1}
			if red {weapon += 1}
		} else if red {drawn += 1}
	}
	testing.expectf(t, nested > 0 && body > 0, "the mirror shows the body: %d of its %d pixels", body, nested)
	testing.expectf(t, weapon == 0, "the mirror never shows the viewmodel: %d pixels", weapon)
	testing.expectf(t, drawn > 0, "the view draws its viewmodel: %d pixels", drawn)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation reported %d errors; last: %s", rhi.device_validation_errors(f.device), rhi.device_validation_message(f.device))
}

// A portal seen through another shows what is behind it, at the distance of the
// way through both, so that it does not appear as the eye goes through the first.
// Those that stand behind the exit of the first, before the eye seen through it, neither show nor
// take the room of the one that does.
@(test)
a_portal_seen_through_another_shows_where_it_leads :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	r := &f.renderer
	gpu.scene_set_environment(r, {direction = {0.2, 1, 0.3}, color = {1, 1, 1}, illuminance = math.PI, enabled = true}, {sky = {0.3, 0.4, 0.6}})
	// Three places 50 m apart along X, each past an opening 2 m ahead: a blue wall behind the second, a red one in the third.
	gpu.scene_update(r, 0, {
		{object_id = 1, mesh = f.cube, transform = trs({50, 1, -4}, {6, 6, 0.2}), tint = {0, 0, 1}},
		{object_id = 2, mesh = f.cube, transform = trs({100, 1, -3}, {6, 6, 0.2}), tint = {1, 0, 0}},
		{object_id = 3, mesh = f.cube, transform = trs({200, 1, -1}, {6, 6, 0.2}), tint = {0, 1, 0}},
	}, true)
	camera := gpu.Camera{position = {0, 1, 0}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.1, far = 100, exposure = gpu.UNIT_EXPOSURE}
	state := new(Portals_Gpu)
	defer free(state)
	ways := [5][2][3]f32{{{0, 1, -2}, {50, 1, 0}}, {{50, 1, -2}, {100, 1, 0}}, {{50, 1, 1}, {200, 1, 0}}, {{50, 1, 0.8}, {200, 1, 0}}, {{50, 1, 0.6}, {200, 1, 0}}}
	for way, i in ways {
		gate := &state.gates[i]
		gate^ = mirror_gate({position = way[0], rotation = 1, scale = {1.5, 1.5, 1}})
		gate.mirror, gate.exit = false, {way[1], mm.quat_axis_angle({0, 1, 0}, math.PI), {1, 1, 1}}
		gate.exit_plane = {0, 0, -1, 0}
		gate.through = gate_through(gate.entrance, gate.exit, false)
		gate.previous = gate.through
	}
	state.count, state.nested = len(ways), true
	state.constants.count = len(ways)
	for _ in 0 ..< 3 {
		state.pipeline = gpu.stage_pipeline(r, {stage = .Mask, shader = "portal_mask", name = "portal masks"})
		if !testing.expect(t, state.pipeline != 0, "the shaders of the plugin have the mask of portals") {return}
		testing.expect(t, gpu.frame_node(r,{stage=.Mask,name="portals",uses={{resource=.Nested_Views,access=.Write}},record=portals_record,user=state}))
		testing.expect(t, gpu.renderer_frame(r, {camera = camera, inspection = {mode = .Albedo}}), r.error)
	}
	rhi.device_wait_idle(f.device)
	targets := &r.targets
	w, h := int(targets.width), int(targets.height)
	albedo := make([][4]f16, w * h, context.temp_allocator)
	depths := make([]f32, w * h, context.temp_allocator)
	if !testing.expect(t, rhi.texture_read(f.device, targets.display, mem.slice_data_cast([]u8, albedo)) && gpu.opaque_depth_read(f.device, targets, depths), rhi.device_error(f.device)) {return}
	// The second opening is 4 m away: past its edge, and within the first, the wall behind it shows.
	Case :: struct {x: f32, color: [3]f32, depth: f32}
	for c in ([]Case{{0, {1, 0, 0}, 2 + 2 + 2.9}, {0.9, {0, 0, 1}, 2 + 3.9}}) {
		// Where a point c.x to the right of the view, 4 m away, shows.
		pixel := h / 2 * w + w / 2 + int(c.x / 4 / math.tan(f32(math.PI / 6)) * f32(h) / 2)
		seen := albedo[pixel]
		testing.expectf(t, abs(f32(seen[0]) - c.color.r) < 0.01 && abs(f32(seen[2]) - c.color.b) < 0.01 && abs(depths[pixel] + c.depth) < 0.02,
		                "%v m aside: %v at %v m", c.x, seen, -depths[pixel])
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation reported %d errors; last: %s", rhi.device_validation_errors(f.device), rhi.device_validation_message(f.device))
}

// A floor in the sun seen in a mirror is lit as the same floor seen directly:
// the nested view, whose reflection turns the winding of what it draws around,
// draws the top of the floor and not its underside, which the floor shades.
@(test)
a_lit_floor_seen_in_a_mirror_is_lit_as_seen_directly :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	r := &f.renderer
	gpu.scene_set_environment(r, {direction = {0.2, 1, 0.3}, color = {1, 1, 1}, illuminance = math.PI, enabled = true}, {sky = {0.3, 0.4, 0.6}})
	gpu.scene_update(r, 0, {{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, -4}, {20, 0.2, 20}), tint = {0.5, 0.5, 0.5}}}, true)
	camera := gpu.Camera{position = {0, 1.6, 1}, forward = {0, -0.35, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = gpu.UNIT_EXPOSURE}
	state := new(Portals_Gpu)
	defer free(state)
	state.gates[0] = mirror_gate({position = {0, 1, -2}, rotation = 1, scale = {4, 2, 1}})
	state.count = 1
	state.nested = true
	state.constants.count = 1
	for _ in 0 ..< 4 {
		state.pipeline = gpu.stage_pipeline(r, {stage = .Mask, shader = "portal_mask", name = "portal masks"})
		if !testing.expect(t, state.pipeline != 0, "the shaders of the plugin have the mask of portals") {return}
		testing.expect(t, gpu.frame_node(r,{stage=.Mask,name="portals",uses={{resource=.Nested_Views,access=.Write}},record=portals_record,user=state}))
		testing.expect(t, gpu.renderer_frame(r, {camera = camera}), r.error)
	}
	rhi.device_wait_idle(f.device)
	targets := &r.targets
	testing.expect(t, targets.normal == 0)
	count := int(targets.width * targets.height)
	display := make([]f16, count * 4, context.temp_allocator)
	depths := make([]f32, count, context.temp_allocator)
	testing.expect(t, rhi.texture_read(f.device, targets.display, ([^]u8)(raw_data(display))[:count * 8]) && gpu.opaque_depth_read(f.device, targets, depths), rhi.device_error(f.device))
	mirrored, direct: [dynamic]f32
	mirrored.allocator, direct.allocator = context.temp_allocator, context.temp_allocator
	for i in 0 ..< count {
		l := 0.2126 * f32(display[i * 4]) + 0.7152 * f32(display[i * 4 + 1]) + 0.0722 * f32(display[i * 4 + 2])
		// The floor of each: below the middle of the mirror, below the horizon of the view.
		y := i / int(targets.width)
		if depths[i] < 0 && y > int(targets.height) / 2 {append(&mirrored, l)}
		if depths[i] > 0 && y > int(targets.height) * 3 / 4 {append(&direct, l)}
	}
	mean :: proc(values: []f32) -> (m: f32) {
		for v in values {m += v}
		return m / max(f32(len(values)), 1)
	}
	if !testing.expectf(t, len(mirrored) > 50 && len(direct) > 50, "the floor is seen in the mirror (%d pixels) and directly (%d)", len(mirrored), len(direct)) {return}
	testing.expectf(t, abs(mean(mirrored[:]) - mean(direct[:])) <= 0.05 * mean(direct[:]), "the floor in the mirror is lit as the floor seen directly: %.4f, %.4f", mean(mirrored[:]), mean(direct[:]))
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation reported %d errors; last: %s", rhi.device_validation_errors(f.device), rhi.device_validation_message(f.device))
}

// The gate of a portal as portals_render makes it.
@(private = "file")
portal_gate :: proc(entrance, exit: mm.Transform) -> Gate {
	opening := mm.Transform{entrance.position, entrance.rotation, {entrance.scale.x, entrance.scale.y, 1}}
	normal, exit_normal := mm.quat_rotate(entrance.rotation, [3]f32{0, 0, 1}), mm.quat_rotate(exit.rotation, [3]f32{0, 0, 1})
	gate := Gate{
		entrance = opening, exit = exit, through = gate_through(entrance, exit, false),
		plane = {normal.x, normal.y, normal.z, -linalg.dot(normal, entrance.position)},
		exit_plane = {exit_normal.x, exit_normal.y, exit_normal.z, -linalg.dot(exit_normal, exit.position)},
	}
	gate.previous = gate.through
	for &corner, i in gate.corners {
		corner = entrance.position + mm.quat_rotate(entrance.rotation, [3]f32{(i & 1 != 0 ? 0.5 : -0.5) * entrance.scale.x, (i & 2 != 0 ? 0.5 : -0.5) * entrance.scale.y, 0})
	}
	return gate
}

// Two floors fifty metres apart, a portal standing on the first whose exit
// stands on the second, and a rectangle of light before the exit that shines
// through it: the frames of the view of `camera`, and the mean over them of
// the direct light of each pixel and the depth of the last (below 0: seen
// through the portal). pole: a pole stands before the portal, in the way of
// the light.
@(private = "file")
portal_lit :: proc(t: ^testing.T, f: ^Gpu_Fixture, camera: gpu.Camera, frames: int, pole, shadowless: bool) -> (light: []f32, depths: []f32, ok: bool) {
	r := &f.renderer
	entrance := mm.Transform{{0, 1, -2}, 1, {2, 2, 1}}
	exit := mm.Transform{{50, 1, -2}, mm.quat_axis_angle({0, 1, 0}, math.PI), {2, 2, 1}}
	lamp := gpu.Light_Desc{position = {50, 1.2, -5}, color = {1, 1, 1}, intensity = 40 * math.PI, range = 30, direction = {0, 0, 1}, axis = {1, 0, 0}, size = {2, 1.6}, indirect = 1, scattering = 1, shadowless = shadowless}
	instances := [3]gpu.Instance_Desc {
		{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {12, 0.2, 12}), tint = {0.8, 0.8, 0.8}},
		{object_id = 2, mesh = f.cube, transform = trs({50, -0.1, 0}, {12, 0.2, 12}), tint = {0.8, 0.8, 0.8}},
		{object_id = 3, mesh = f.cube, transform = trs({0, 0.6, -1}, {0.15, 1.2, 0.15}), tint = {0.8, 0.8, 0.8}},
	}
	gpu.scene_set_environment(r, {}, {sky = {0, 0, 0}})
	// With no sun, sky, emission or indirect light, the HDR image holds only the lamp's light.
	gpu.scene_set_indirect(r, 0)
	gpu.scene_update(r, 0, instances[:pole ? 3 : 2], true)
	if !testing.expect(t, gpu.scene_light_update(r, 0, lamp), r.error) {return}
	state := new(Portals_Gpu)
	defer free(state)
	state.gates[0] = portal_gate(entrance, exit)
	state.count = 1
	state.nested = true
	state.constants.count = 1
	exits, throughs := [1]mm.Transform{exit}, [1]mm.Transform{through_of(entrance, exit)}
	sizes := [1][2]f32{{2, 2}}
	behind := Gate_Lights{state = state, exits = exits[:], throughs = throughs[:], sizes = sizes[:], shadows = true}
	gate_lights_add(&behind, lamp, .Rect)
	if !testing.expect_value(t, state.constants.light_count, 1) {return}
	targets := &r.targets
	count := int(targets.width * targets.height)
	light = make([]f32, count, context.temp_allocator)
	depths = make([]f32, count, context.temp_allocator)
	texels := make([]f16, count * 4, context.temp_allocator)
	for _ in 0 ..< frames {
		state.pipeline = gpu.stage_pipeline(r, {stage = .Mask, shader = "portal_mask", name = "portal masks"})
		if !testing.expect(t, state.pipeline != 0, "the shaders of the plugin have the mask of portals") {return}
		testing.expect(t, gpu.frame_node(r,{stage=.Mask,name="portals",uses={{resource=.Nested_Views,access=.Write}},record=portals_record,user=state}))
		testing.expect(t, gpu.renderer_frame(r, {camera = camera}), r.error)
		rhi.device_wait_idle(f.device)
		if !testing.expect(t, rhi.texture_read(f.device, targets.display, ([^]u8)(raw_data(texels))[:count * 8]), rhi.device_error(f.device)) {return}
		for &sum, i in light {sum += (0.2126 * f32(texels[i * 4]) + 0.7152 * f32(texels[i * 4 + 1]) + 0.0722 * f32(texels[i * 4 + 2])) / f32(frames)}
	}
	return light, depths, testing.expect(t, gpu.opaque_depth_read(f.device, targets, depths), rhi.device_error(f.device))
}

// A rectangle of light behind a portal casts through it the penumbra it
// casts on its own side: a pole before the portal hides from the floor behind
// it the part of the light it covers, three eighths, not all of it as a ray
// to the center of the light alone says; and a light that casts no shadows
// casts none through the portal either.
@(test)
a_light_behind_a_portal_casts_its_penumbra_and_none_without_shadows :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	camera := gpu.Camera{position = {0, 2.5, 3.5}, forward = {0, -2.5, -3.8}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = gpu.UNIT_EXPOSURE}
	// The mean of the 3x3 pixels around a point of the floor.
	around :: proc(light: []f32, camera: gpu.Camera, at: [3]f32) -> (mean: f32) {
		forward := linalg.normalize(camera.forward)
		right := linalg.normalize(linalg.cross(forward, camera.up))
		to := at - camera.position
		span := linalg.dot(to, forward) * math.tan(0.5 * camera.fov_y * math.RAD_PER_DEG)
		x := int((linalg.dot(to, right) / (span * f32(WIDTH) / f32(HEIGHT)) * 0.5 + 0.5) * WIDTH)
		y := int((0.5 - linalg.dot(to, linalg.cross(right, forward)) / span * 0.5) * HEIGHT)
		for dy in -1 ..= 1 {for dx in -1 ..= 1 {mean += light[(y + dy) * WIDTH + x + dx] / 9}}
		return
	}
	behind, beside := [3]f32{0, 0, 0}, [3]f32{0.8, 0, 0}
	open, _, lit := portal_lit(t, f, camera, 32, false, false)
	if !lit {return}
	whole := [2]f32{around(open, camera, behind), around(open, camera, beside)}
	if !testing.expectf(t, whole[0] > 0 && whole[1] > 0, "the light behind the portal lights the floor before it: %v", whole) {return}
	cases := [?]struct {name: string, shadowless: bool, low, high: f32}{
		{"a light with shadows", false, 0.45, 0.8},
		{"a light without shadows", true, 0.97, 1.03},
	}
	for c in cases {
		shadowed, _, drawn := portal_lit(t, f, camera, 48, true, c.shadowless)
		if !drawn {return}
		part := [2]f32{around(shadowed, camera, behind) / whole[0], around(shadowed, camera, beside) / whole[1]}
		testing.expectf(t, part[0] > c.low && part[0] < c.high, "%s: behind the pole the floor keeps %.2f of its light, not between %.2f and %.2f", c.name, part[0], c.low, c.high)
		testing.expectf(t, abs(part[1] - 1) < 0.05, "%s: beside the shadow of the pole the floor keeps %.2f of its light", c.name, part[1])
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation reported %d errors; last: %s", rhi.device_validation_errors(f.device), rhi.device_validation_message(f.device))
}

// An eye that stands against the opening of a portal (down to 10 microns) or
// looks obliquely from beside its wall still looks through it, while an eye
// looking away sees none of it.
@(test)
an_eye_against_an_opening_looks_through_it :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	Case :: struct {
		name:    string,
		pos, fwd: [3]f32,
		min_px, max_px: int,
	}
	total := WIDTH * HEIGHT
	cases := []Case{
		{"frontal 0m on plane", {0, 1, -2}, {0, 0, -1}, total / 4, total},
		{"frontal 10um", {0, 1, -2 + 0.00001}, {0, 0, -1}, total / 4, total},
		{"frontal 500um", {0, 1, -2 + 0.0005}, {0, 0, -1}, total / 4, total},
		{"frontal 30cm", {0, 1, -2 + 0.3}, {0, 0, -1}, total / 4, total},
		{"frontal 500um away", {0, 1, -2 + 0.0005}, {0, 0, 1}, 0, 0},
		{"oblique straddling 5mm", {0.5, 1, -2 + 0.005}, linalg.normalize([3]f32{-1.0, 0, -0.01}), total / 6, total},
	}
	for c in cases {
		camera := gpu.Camera{position = c.pos, forward = c.fwd, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = gpu.UNIT_EXPOSURE}
		_, depths, drawn := portal_lit(t, f, camera, 3, false, false)
		if !drawn {return}
		through := 0
		for depth in depths {if depth < 0 {through += 1}}
		testing.expectf(t, through >= c.min_px && through <= c.max_px, "%s: %d of %d pixels show behind the portal (want %d..%d)", c.name, through, len(depths), c.min_px, c.max_px)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation reported %d errors; last: %s", rhi.device_validation_errors(f.device), rhi.device_validation_message(f.device))
}
