package water

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:path/filepath"
import "core:testing"
import "core:slice"
import "mirai:core"
import "mirai:engine/camera"
import "mirai:engine/input"
import "mirai:host"
import gpu "mirai:render"
import "mirai:rhi"
import "mirai:rhi/shared_device"
import "mirai:std/base"
import mm "mirai:std/math"
import fog "plugins:fog/runtime"
import phys "plugins:physics/runtime"
import volume "mirai:engine/volume"
import erender "mirai:engine/render"

// The water of the frame on the GPU, with the shaders of the engine and the
// stages of the plugin, over a dark floor seen from above: the water is
// where its fluid is, and nowhere else.

@(private = "file")
ROOT :: #directory + "/../../.."
@(private = "file")
WIDTH :: 160
@(private = "file")
HEIGHT :: 120

// The fluids, as physics makes them from the rows of a world.
@(private)
@(test_world)
Water_World :: struct {
	using world:   Test_World,
	using physics: phys.Test_Physics,
	waters:        core.Table(Water),
}

@(private = "file")
Gpu_Fixture :: struct {
	device:   ^rhi.Device,
	renderer: gpu.Renderer,
	assets:   host.Assets,
	app:      host.App,
	world:    Water_World,
	host:     phys.Test_Physics_Host,
	state:    Water_Gpu,
	media:    fog.Fog_Media,
	fog:      ^fog.Fog_Gpu, // with it the frames draw the fog of the water too
	cube:     gpu.Mesh_Handle,
	seats:    input.Seats,
	locals:   camera.Local_Views,
}

@(private = "file")
gpu_fixture_init :: proc(t: ^testing.T, f: ^Gpu_Fixture, indirect := true, trace := gpu.Trace_Mode.Auto) -> bool {
	root, _ := filepath.clean(ROOT, context.temp_allocator)
	// mirai test generates them: cook is not shipped, and the game compiles its test files.
	loaded, problem := gpu.shader_assets_load(fmt.tprintf("%s/.mirai/test-shaders/water", root))
	if !testing.expect(t, problem == "", problem) {return false}
	device := shared_device.take_or_skip(t)
	if device == nil {
		gpu.shader_assets_destroy(&loaded)
		return false
	}
	f.device = device
	settings := gpu.DEFAULT_SETTINGS
	settings.taa = false
	settings.gi_enabled = indirect
	settings.trace_mode = trace
	if !testing.expect(t, gpu.renderer_init(&f.renderer, {device = device, width = WIDTH, height = HEIGHT, settings = settings, shaders = &loaded}), f.renderer.error) {return false}
	folder := base.test_folder(t, "water-gpu")
	if folder == "" || !testing.expect(t, host.assets_init(&f.assets, {root = folder, renderer = &f.renderer})) {return false}
	f.app = host.App{allocator = context.allocator, renderer = &f.renderer, assets = &f.assets, device = device}
	cube := host.assets_shape(&f.assets, .Cube)
	if !testing.expect(t, cube != nil) {return false}
	f.cube = cube.handle
	gpu.scene_world(&f.renderer, 1)
	if !test_world_init(t,&f.world) {return false}
	f.world.settings = {bodies = 8, shapes = 8, contacts = 16, fluids = 4}
	return true
}

@(private = "file")
gpu_fixture_destroy :: proc(f: ^Gpu_Fixture) {
	if f.device == nil {return}
	// No frame draws them any more.
	f.state.frame += 1
	ribbons_release(&f.state, &f.assets)
	sheets_release(&f.state, &f.renderer)
	water_gpu_free(&f.state)
	phys.test_host_destroy(&f.host)
	test_world_destroy(&f.world)
	delete(f.media.queue.items)
	delete(f.app.extras.instances)
	host.assets_destroy(&f.assets)
	gpu.renderer_destroy(&f.renderer)
}

// The light of a frame: the sky alone, or a sun over a black sky that bounces nothing.
@(private = "file")
Frame_Light :: struct {
	sun: [3]f32, // towards the sun; zero: none
	sky: [3]f32,
}

// The water as the loop renders it, with the local views when players share the screen.
@(private = "file")
waters_render :: proc(f: ^Gpu_Fixture, view: core.View, settings := Water_Settings{}) {
	w := &f.world
	waters := core.read(&w.waters)
	water_render(&f.state, &f.media, waters, {&w.state}, settings, erender.GRAPHICS_SETTINGS_DEFAULT, view, &f.app, {}, {}, {}, core.read(&w.volumes), core.read(&w.worlds), {&f.seats}, core.read(&w.fluids), core.read(&w.parents), nil, &f.host.problems)
	water_eyes(&f.state, waters, {&w.state}, view, {&f.locals}, {&f.seats}, erender.GRAPHICS_SETTINGS_DEFAULT, &f.renderer)
}

// A frame of the water of the physics over a dark floor at y 0 and what is
// shown with it, seen straight from above by default, and its pixels.
@(private = "file")
water_frame :: proc(t: ^testing.T, f: ^Gpu_Fixture, light := Frame_Light{sky = {0.4, 0.5, 0.6}}, shown: []gpu.Instance_Desc = nil, settings := Water_Settings{},
	camera := gpu.Camera{position = {0, 14, 0.01}, forward = {0, -1, -0.001}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = gpu.UNIT_EXPOSURE}, views: []gpu.Frame_View = nil) -> (pixels: []u8, ok: bool) {
	view := core.View{position = camera.position, rotation = mm.quat_between({0, 0, -1}, camera.forward), fov = mm.PI / 3, near = camera.near, far = camera.far, size = {WIDTH, HEIGHT}}
	for _ in 0 ..< 4 {
		clear(&f.app.extras.instances)
		core.queue_clear(&f.media.queue)
		test_world_settle(&f.world)
		phys.test_step(&f.world.physics, &f.host, 0)
		waters_render(f, view, settings)
		if f.fog != nil {
			fogs: core.Table(fog.Fog_Volume)
			splines: core.Table(volume.Spline)
			hidden: core.Table(erender.Hidden)
			fog.fog_render(f.fog, core.read(&fogs), core.read(&f.world.volumes), &f.media, core.read(&f.world.worlds), core.read(&hidden), core.read(&f.world.parents), nil, core.read(&splines), erender.GRAPHICS_SETTINGS_DEFAULT, &f.app, &f.host.problems, {}, {})
		}
		host.assets_commit(&f.assets)
		instances := make([dynamic]gpu.Instance_Desc, context.temp_allocator)
		append(&instances, gpu.Instance_Desc{object_id = 1, mesh = f.cube, transform = mm.transform_matrix({{0, -0.5, 0}, mm.QUAT_IDENTITY, {40, 1, 40}}), tint = {0.05, 0.05, 0.05}})
		append(&instances, ..shown)
		append(&instances, ..f.app.extras.instances[:])
		sun := gpu.Sun_Desc{direction = light.sun, color = {1, 1, 1}, illuminance = 3, enabled = light.sun != {}, scattering = 1}
		gpu.scene_set_environment(&f.renderer, sun, {sky = light.sky})
		testing.expect(t, gpu.scene_update(&f.renderer, 0, instances[:], true), f.renderer.error)
		testing.expect(t, gpu.renderer_frame(&f.renderer, {camera = camera, views = views}), f.renderer.error)
	}
	rhi.device_wait_idle(f.device)
	pixels, _, _, ok = gpu.renderer_capture(&f.renderer)
	testing.expect(t, ok, f.renderer.error)
	return
}

// A square map of side by side texels over (bounds) of the world, in 8 bits or in half floats.
@(private = "file")
map_texture :: proc(t: ^testing.T, f: ^Gpu_Fixture, texels: [][4]f32, side: int, floats: bool) -> base.Asset_Id {
	id: base.Asset_Id
	ok: bool
	if floats {
		halves := make([][4]f16, len(texels), context.temp_allocator)
		for texel, i in texels {for v, c in texel {halves[i][c] = f16(v)}}
		id, ok = host.assets_texture_generate(&f.assets, slice.to_bytes(halves), side, side, false, "water map", format = .RGBA16F, writable = true)
	} else {
		bytes := make([][4]u8, len(texels), context.temp_allocator)
		for texel, i in texels {for v, c in texel {bytes[i][c] = u8(math.round(v * 255))}}
		id, ok = host.assets_texture_generate(&f.assets, slice.to_bytes(bytes), side, side, false, "water map", texels = true)
	}
	testing.expect(t, ok, f.renderer.error)
	return id
}

@(private = "file")
pixel_at :: proc(pixels: []u8, x, y: int) -> [3]i32 {
	i := (y * WIDTH + x) * 4
	return {i32(pixels[i]), i32(pixels[i + 1]), i32(pixels[i + 2])}
}

// Where a point at a height lands on the image of water_frame: the view looks down with -z up the image.
@(private = "file")
on_image :: proc(p: [2]f32, height: f32 = 0) -> (x, y: int) {
	half := (14 - height) * 0.57735 // tan of half the view, at the height of the camera over the point
	return int(f32(WIDTH) * 0.5 + p.x / half * f32(HEIGHT) * 0.5), int(f32(HEIGHT) * 0.5 + p.y / half * f32(HEIGHT) * 0.5)
}

@(private = "file")
differs :: proc(a, b: [3]i32) -> bool {return abs(a.r - b.r) + abs(a.g - b.g) + abs(a.b - b.b) > 12}

// A dry box that draws nothing (no water around its floor, the camera out of it) derives no material: a row
// nothing draws is freed by each round of derived rows and derived again, which opened a round every frame
// that the renderer took for materials changing (the probes traced again each frame).
@(test)
a_dry_box_that_draws_nothing_derives_no_material :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f, indirect = false) {return}
	defer gpu_fixture_destroy(f)
	w := &f.world
	room := core.create(&w.entities)
	core.add(&w.fluids, room, phys.Fluid{density = 0})
	core.add(&w.volumes, room, volume.box({4, 3, 4}))
	core.add(&w.transforms, room, core.Transform{{0, 1.5, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
	before := f.assets.stats.derived
	pixels, ok := water_frame(t, f)
	if !ok {return}
	delete(pixels)
	testing.expect_value(t, w.state.world.fluid_count, 1)
	testing.expectf(t, f.assets.stats.derived == before, "rows derived for a dry box that draws nothing: %v", f.assets.stats.derived - before)
}

@(test)
a_view_in_a_dry_room_crosses_only_the_water_sheet_at_its_floor :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f, indirect = false) {return}
	defer gpu_fixture_destroy(f)
	w := &f.world
	sea, room := core.create(&w.entities), core.create(&w.entities)
	core.add(&w.fluids, sea, phys.FLUID_DEFAULT)
	core.add(&w.volumes, sea, volume.plane())
	core.add(&w.transforms, sea, core.Transform{{0, 15, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
	core.add(&w.fluids, room, phys.Fluid{density = 0, priority = 8})
	core.add(&w.volumes, room, volume.box({6, 4, 6}))
	core.add(&w.transforms, room, core.Transform{{0, 14, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
	pixels, ok := water_frame(t, f)
	if !ok {return}
	delete(pixels)
	testing.expect_value(t, w.state.world.fluid_count, 2)
	if testing.expect_value(t, len(f.app.extras.instances), 1) {
		testing.expect_value(t, f.app.extras.instances[0].object_id, u64(sea))
	}
}

// A view through a submerged window sees the water even when the whole surface is above the frustum.
@(test)
a_submerged_room_keeps_only_the_path_to_its_wall_dry :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f, indirect = false) {return}
	defer gpu_fixture_destroy(f)
	w := &f.world
	camera := gpu.Camera{position = {0, 14, 0}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 25, exposure = gpu.UNIT_EXPOSURE}
	dash := gpu.Instance_Desc{object_id = 19, mesh = f.cube, transform = mm.transform_matrix({{-1, 14, -2}, mm.QUAT_IDENTITY, {0.5, 0.5, 0.5}}), tint = {0.75, 0.08, 0.08}}
	light := Frame_Light{sky = {1, 1, 1}}
	before, dry := water_frame(t, f, light, {dash}, camera = camera)
	if !dry {return}
	defer delete(before)
	sea, room := core.create(&w.entities), core.create(&w.entities)
	core.add(&w.fluids, sea, phys.FLUID_DEFAULT)
	core.add(&w.volumes, sea, volume.plane())
	core.add(&w.transforms, sea, core.Transform{{0, 32, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
	core.add(&w.fluids, room, phys.Fluid{density = 0, priority = 8})
	core.add(&w.transforms, room, core.Transform{camera.position, mm.QUAT_IDENTITY, {1, 1, 1}})
	// The hull of the last lies along x: the dashboard is in its round side.
	for hull, i in ([]volume.Volume{volume.box({4, 4, 4}), volume.sphere(4), volume.cylinder(4, 4), volume.capsule(4, 3)}) {
		core.add(&w.volumes, room, hull)
		if hull.shape == .Capsule {core.edit(&w.transforms, room).rotation = mm.quat_axis_angle({0, 0, 1}, mm.PI / 2)}
		after, wet := water_frame(t, f, light, {dash}, camera = camera)
		if !wet {return}
		defer delete(after)
		sky, water := pixel_at(before, WIDTH / 2, HEIGHT / 2), pixel_at(after, WIDTH / 2, HEIGHT / 2)
		testing.expectf(t, sky.r > water.r + 40 && water.b > water.r, "%d outside: %v through the window, %v in air", i, water, sky)
		a, b := pixel_at(before, 22, HEIGHT / 2), pixel_at(after, 22, HEIGHT / 2)
		testing.expectf(t, differs(a, sky) && !differs(a, b), "%d inside: dashboard %v under water, %v in air", i, b, a)
	}
	testing.expect_value(t, rhi.device_validation_errors(f.device), 0)
}

// Where the water of a lake is another (a Water without a Fluid), a pillar takes its light and the view its
// color as that water says, on the way down of the sun and back to the eye; beside the zone, as the lake does.
@(test)
a_zone_of_a_lake_takes_its_light_both_ways :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	TOP, SURFACE :: f32(0.6), f32(2)
	at := [2][2]f32{{-3, 0}, {3, 0}} // the second in the zone
	shown: [2]gpu.Instance_Desc
	for p, i in at {
		shown[i] = {object_id = u64(10 + i), mesh = f.cube, transform = mm.transform_matrix({{p.x, 0.5 * (TOP - 1), p.y}, mm.QUAT_IDENTITY, {1.6, TOP + 1, 1.6}})}
	}
	w := &f.world
	lake, zone := core.create(&w.entities), core.create(&w.entities)
	core.add(&w.fluids, lake, phys.FLUID_DEFAULT)
	core.add(&w.volumes, lake, volume.box({6, 1.5, 6}))
	core.add(&w.transforms, lake, core.Transform{{0, 0.5, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
	core.add(&w.transforms, zone, core.Transform{{3.5, 0, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
	core.add(&w.worlds, zone, core.World_Transform{transform = {{3.5, 0, 0}, 1, 1}})
	own := Water{attenuation_color = {0.3, 0.7, 0.75}, attenuation_distance = 4}
	red := Water{attenuation_color = {0.8, 0.4, 0.3}, attenuation_distance = 3, sun_scale = 1, ambient_scale = 1, zone = {priority = 1}}
	dim, more := red, red
	dim.sun_scale = 0.5
	more.zone.mode = .Add
	clear := Water{}
	Case :: struct {name: string, zone: Water, shape: volume.Volume, taken: [3]f32, sun: f32}
	cases := [?]Case{
		{"a red box", red, volume.box({3, 4, 6}), absorption(red), 1},
		{"a silo with half the sun", dim, volume.cylinder(3, 4), absorption(red), 0.5},
		{"a ball that adds to the lake", more, volume.sphere(4.5), absorption(own) + absorption(red), 1},
	}
	sun := linalg.normalize([3]f32{0.1, 1, 0.05})
	sun_under := math.sqrt(1 - (1 - sun.y * sun.y) / (WATER_IOR * WATER_IOR))
	lit, seen: [len(cases) + 1][2][3]f32
	for i in 0 ..= len(cases) {
		// The first without anything taken, to compare with.
		core.add(&w.waters, lake, clear if i == 0 else own)
		if i > 0 {
			core.add(&w.waters, zone, cases[i - 1].zone)
			core.add(&w.volumes, zone, cases[i - 1].shape)
		}
		// Of two albedos the difference: what the surface and the water send on their own is the same.
		for tint, j in ([2]f32{0.5, 0.1}) {
			for &pillar in shown {pillar.tint = {tint, tint, tint}}
			pixels, ok := water_frame(t, f, {sun = sun}, shown[:])
			if !ok {return}
			delete(pixels)
			for p, k in at {
				x, y := on_image(p, TOP)
				v := &f.renderer.main.targets
				lit[i][k] += (1 if j == 0 else -1) * light_at(t, f, v.scene_copy, x, y)
				seen[i][k] += (1 if j == 0 else -1) * light_at(t, f, v.display, x, y)
			}
		}
	}
	for c, i in cases {
		for p, k in at {
			taken, share := absorption(own) if k == 0 else c.taken, f32(1) if k == 0 else c.sun
			eye := [3]f32{p.x, 14 - TOP, p.y}
			cosine := eye.y / linalg.length(eye)
			view_under := math.sqrt(1 - (1 - cosine * cosine) / (WATER_IOR * WATER_IOR))
			for axis in 0 ..< 3 {
				down := share * math.exp(-taken[axis] * (SURFACE - TOP) / sun_under)
				both := down * math.exp(-taken[axis] * (SURFACE - TOP) / view_under)
				testing.expectf(t, abs(lit[i + 1][k][axis] / lit[0][k][axis] - down) < 0.03 * down, "%s, pillar %d: sunlight %v, expected %v", c.name, k, lit[i + 1][k][axis] / lit[0][k][axis], down)
				testing.expectf(t, abs(seen[i + 1][k][axis] / seen[0][k][axis] - both) < 0.06 * both, "%s, pillar %d: round trip %v, expected %v", c.name, k, seen[i + 1][k][axis] / seen[0][k][axis], both)
			}
		}
	}
	testing.expect_value(t, len(f.app.extras.instances), 1)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// Maps say what a lake takes, scatters and keeps of the sun from place to place, in 8 bits as in floats: a
// pillar takes its light and the view its color as they say there, both ways, and in a zone over them as it does.
@(test)
the_maps_of_a_lake_change_its_light_under_its_zones :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	TOP, SURFACE :: f32(0.6), f32(2)
	at := [3][2]f32{{-3, -2}, {3, -2}, {3, 3}} // two of the map, and one in the zone
	shown: [3]gpu.Instance_Desc
	for p, i in at {
		shown[i] = {object_id = u64(10 + i), mesh = f.cube, transform = mm.transform_matrix({{p.x, 0.5 * (TOP - 1), p.y}, mm.QUAT_IDENTITY, {1.6, TOP + 1, 1.6}})}
	}
	w := &f.world
	lake, zone := core.create(&w.entities), core.create(&w.entities)
	core.add(&w.fluids, lake, phys.FLUID_DEFAULT)
	core.add(&w.volumes, lake, volume.box({6, 1.5, 6}))
	core.add(&w.transforms, lake, core.Transform{{0, 0.5, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
	core.add(&w.transforms, zone, core.Transform{{3, 0, 3.4}, mm.QUAT_IDENTITY, {1, 1, 1}})
	core.add(&w.worlds, zone, core.World_Transform{transform = {{3, 0, 3.4}, 1, 1}})
	core.add(&w.volumes, zone, volume.box({2.5, 4, 1.8}))
	SIDE :: 4
	loss, scatter: [SIDE * SIDE][4]f32
	for i in 0 ..< SIDE * SIDE {
		if i % SIDE < SIDE / 2 {loss[i], scatter[i] = {0.4, 0.2, 0.1, 1}, {0, 0, 0, 1}} else {loss[i], scatter[i] = {0.1, 0.2, 0.6, 1}, {0, 0, 0, 0.4}}
	}
	maps := Map_Texels{SIDE, loss[:], scatter[:], {-6, -6, 12, 12}}
	red := Water{attenuation_color = {0.8, 0.4, 0.3}, attenuation_distance = 3, sun_scale = 1, ambient_scale = 1, zone = {priority = 1}}
	zones := []erender.Media_Zone{zone_media(optics_of(red), volume.gpu_volume(volume.box({2.5, 4, 1.8}), {{3, 0, 3.4}, 1, 1}, red.zone))}
	sun := linalg.normalize([3]f32{0.1, 1, 0.05})
	sun_under := math.sqrt(1 - (1 - sun.y * sun.y) / (WATER_IOR * WATER_IOR))
	lit, seen: [3][3][3]f32
	for i in 0 ..< 3 {
		// The first without anything taken, to compare with; then a clear lake but for its maps, in 8 bits and in floats.
		look := Water{sun_scale = 1, ambient_scale = 1}
		if i > 0 {
			look.loss_map, look.scatter_map = map_texture(t, f, loss[:], SIDE, i == 2), map_texture(t, f, scatter[:], SIDE, i == 2)
			look.map_bounds = maps.bounds
			core.add(&w.waters, zone, red)
		}
		core.add(&w.waters, lake, look)
		for tint, j in ([2]f32{0.5, 0.1}) {
			for &pillar in shown {pillar.tint = {tint, tint, tint}}
			pixels, ok := water_frame(t, f, {sun = sun}, shown[:])
			if !ok {return}
			delete(pixels)
			for p, k in at {
				x, y := on_image(p, TOP)
				v := &f.renderer.main.targets
				lit[i][k] += (1 if j == 0 else -1) * light_at(t, f, v.scene_copy, x, y)
				seen[i][k] += (1 if j == 0 else -1) * light_at(t, f, v.display, x, y)
			}
		}
	}
	for i in 1 ..< 3 {
		for p, k in at {
			water := optics_at(optics_of(Water{sun_scale = 1, ambient_scale = 1}), {}, maps, zones, {p.x, 1.3, p.y})
			eye := [3]f32{p.x, 14 - TOP, p.y}
			cosine := eye.y / linalg.length(eye)
			view_under := math.sqrt(1 - (1 - cosine * cosine) / (WATER_IOR * WATER_IOR))
			for axis in 0 ..< 3 {
				down := water.sun_scale * math.exp(-water.loss[axis] * (SURFACE - TOP) / sun_under)
				both := down * math.exp(-water.loss[axis] * (SURFACE - TOP) / view_under)
				testing.expectf(t, abs(lit[i][k][axis] / lit[0][k][axis] - down) < 0.03 * down, "map %d, pillar %d: sunlight %v, expected %v", i, k, lit[i][k][axis] / lit[0][k][axis], down)
				testing.expectf(t, abs(seen[i][k][axis] / seen[0][k][axis] - both) < 0.06 * both, "map %d, pillar %d: round trip %v, expected %v", i, k, seen[i][k][axis] / seen[0][k][axis], both)
			}
		}
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// The fog of a lake that is clear but for its map shows the shafts of the sun where the map scatters, and none beside.
@(test)
the_fog_of_a_lake_scatters_as_its_map_says :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f, indirect = false) {return}
	defer gpu_fixture_destroy(f)
	medium := new(fog.Fog_Gpu)
	defer {
		f.fog = nil
		fog.fog_gpu_free(medium)
		free(medium)
	}
	w := &f.world
	lake := core.create(&w.entities)
	core.add(&w.fluids, lake, phys.FLUID_DEFAULT)
	core.add(&w.volumes, lake, volume.box({6, 1.5, 6}))
	core.add(&w.transforms, lake, core.Transform{{0, 0.5, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
	loss := [4][4]f32{{0.2, 0.2, 0.2, 1}, {0.2, 0.2, 0.2, 1}, {0.2, 0.2, 0.2, 1}, {0.2, 0.2, 0.2, 1}}
	sent: [2][2]f32
	for some, i in ([2]f32{0, 0.2}) {
		scatter := [4][4]f32{{0, 0, 0, 1}, {some, some, some, 1}, {0, 0, 0, 1}, {some, some, some, 1}}
		core.add(&w.waters, lake, Water{sun_scale = 1, ambient_scale = 1, map_bounds = {-6, -6, 12, 12}, loss_map = map_texture(t, f, loss[:], 2, true), scatter_map = map_texture(t, f, scatter[:], 2, true)})
		// Over the same lake without its fog: what the water scatters ahead lights the floor too.
		for with in ([2]^fog.Fog_Gpu{nil, medium}) {
			f.fog = with
			pixels, ok := water_frame(t, f, {sun = linalg.normalize([3]f32{0.1, 1, 0.05})})
			if !ok {return}
			delete(pixels)
			for p, k in ([2][2]f32{{-4, 0}, {4, 0}}) {
				x, y := on_image(p)
				sent[i][k] += (1 if with != nil else -1) * light_at(t, f, f.renderer.main.targets.display, x, y).g
			}
		}
	}
	// The sun scattered once straight back, over 2 m of water down and up, through its surface twice.
	g := MEDIUM_ANISOTROPY
	phase := (1 - g * g) / (4 * math.PI * math.pow(1 + g * g + 2 * g, 1.5))
	want := 3 * phase * 0.2 * (1 - math.exp(f32(-2 * 2 * 0.2))) / (2 * 0.2) * 0.98 * 0.98
	testing.expectf(t, abs(sent[1][1] - sent[0][1] - want) < 0.15 * want, "where the map scatters it sends %v, expected %v", sent[1][1] - sent[0][1], want)
	testing.expectf(t, abs(sent[1][0] - sent[0][0]) < 0.002, "where it does not: %v, as %v", sent[1][0], sent[0][0])
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A base of more rooms than a frame has waters: each opens the sea, in the glass, the light and the view, and
// between them it goes on.
@(test)
a_base_of_many_rooms_is_dry_in_each :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f, indirect = false) {return}
	defer gpu_fixture_destroy(f)
	w := &f.world
	w.settings.fluids = 32
	deck := gpu.Instance_Desc{object_id = 21, mesh = f.cube, tint = {0.85, 0.12, 0.08},
		transform = mm.transform_matrix({{0, 2.5, 0}, mm.QUAT_IDENTITY, {17, 0.2, 11}})}
	light := Frame_Light{sky = {1, 1, 1}}
	bare, ok := water_frame(t, f, light, {deck})
	if !ok {return}
	defer delete(bare)
	sea := core.create(&w.entities)
	core.add(&w.fluids, sea, phys.FLUID_DEFAULT)
	core.add(&w.volumes, sea, volume.plane())
	core.add(&w.transforms, sea, core.Transform{{0, 4, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
	rooms: [15][2]f32
	for &at, i in rooms {
		at = {f32(i % 5 - 2) * 3, f32(i / 5 - 1) * 3}
		room := core.create(&w.entities)
		core.add(&w.fluids, room, phys.Fluid{density = 0, priority = 8})
		core.add(&w.volumes, room, volume.box({0.8, 3, 0.8}))
		core.add(&w.transforms, room, core.Transform{{at.x, 4, at.y}, mm.QUAT_IDENTITY, {1, 1, 1}})
	}
	pixels, drawn := water_frame(t, f, light, {deck})
	if !drawn {return}
	defer delete(pixels)
	testing.expect(t, f.state.room_count == len(rooms) && f.state.count == 1)
	for at, i in rooms {
		for beside, k in ([2]f32{0, 1.5}) {
			// Through the middle of the room between the surface and the deck.
			x, y := on_image(at * 1.05 + {beside, 0}, 2.6)
			if x < 0 || x >= WIDTH {continue}
			wet := differs(pixel_at(bare, x, y), pixel_at(pixels, x, y))
			testing.expectf(t, wet == (k == 1), "room %d, %v m beside it: %v, in the air %v", i, beside, pixel_at(pixels, x, y), pixel_at(bare, x, y))
		}
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// With no probes the sky lights what is under a water: of it, a zone lets through to a surface, and to
// what its water scatters to the eye, what its ambient_scale says; beside it all stays.
@(test)
a_zone_of_a_lake_keeps_the_sky_out :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f, indirect = false) {return}
	defer gpu_fixture_destroy(f)
	w := &f.world
	lake, zone := core.create(&w.entities), core.create(&w.entities)
	core.add(&w.fluids, lake, phys.FLUID_DEFAULT)
	core.add(&w.volumes, lake, volume.box({6, 1.5, 6}))
	core.add(&w.transforms, lake, core.Transform{{0, 0.5, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
	core.add(&w.waters, lake, Water{sun_scale = 1, ambient_scale = 1})
	core.add(&w.transforms, zone, core.Transform{{3.5, 0, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
	core.add(&w.worlds, zone, core.World_Transform{transform = {{3.5, 0, 0}, 1, 1}})
	core.add(&w.volumes, zone, volume.box({3, 4, 6}))
	at := [2][2]f32{{-3, 0}, {3, 0}} // the second in the zone
	Case :: struct {name: string, scale: f32, mode: volume.Zone_Mode, murky: bool}
	lit, seen: [6][2][3]f32
	cases := [6]Case{
		{"all of it", 1, .Replace, false},
		{"a cave", 0, .Replace, false},
		{"half", 0.5, .Replace, false},
		{"half over the lake", 0.5, .Add, false},
		{"a murky one", 1, .Replace, true},
		{"a murky cave", 0, .Replace, true},
	}
	for c, i in cases {
		look := Water{sun_scale = 1, ambient_scale = c.scale, zone = {priority = 1, mode = c.mode}}
		if c.murky {look.attenuation_color, look.attenuation_distance, look.scatter_color = {0.5, 0.5, 0.5}, 2, {1, 1, 1}}
		core.add(&w.waters, zone, look)
		pixels, ok := water_frame(t, f, {sky = {1, 1, 1}})
		if !ok {return}
		delete(pixels)
		for p, k in at {
			x, y := on_image(p)
			lit[i][k] = light_at(t, f, f.renderer.main.targets.scene_copy, x, y)
			seen[i][k] = light_at(t, f, f.renderer.main.targets.display, x, y)
		}
		if c.murky {continue}
		for k in 0 ..< 2 {
			kept := lit[i][k].g / lit[0][k].g
			testing.expectf(t, lit[0][k].g > 0.01 && abs(kept - (1 if k == 0 else c.scale)) < 0.03, "%s, place %d: %v of the sky", c.name, k, kept)
		}
	}
	// What the murky water sends adds to the view with the sky, and nothing without it.
	testing.expectf(t, seen[4][1].g > seen[1][1].g + 0.05, "murky water scatters the sky: %v over %v", seen[4][1].g, seen[1][1].g)
	testing.expectf(t, abs(seen[5][1].g - seen[1][1].g) < 0.01, "a murky cave scatters none: %v, not %v", seen[5][1].g, seen[1][1].g)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

@(test)
shore_foam_covers_only_shallow_contacts :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f, indirect = false) {return}
	defer gpu_fixture_destroy(f)
	w := &f.world
	sea := core.create(&w.entities)
	core.add(&w.fluids, sea, phys.FLUID_DEFAULT)
	core.add(&w.volumes, sea, volume.plane())
	core.add(&w.transforms, sea, core.Transform{{0, 4, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
	shoal := gpu.Instance_Desc{object_id = 10, mesh = f.cube,
		transform = mm.transform_matrix({{0, 3.49, 0}, mm.QUAT_IDENTITY, {2, 1, 2}})}
	look := WATER_DEFAULT
	testing.expect_value(t, look.shore_foam, f32(0))
	samples: [2][2][3]i32
	for width, i in ([2]f32{look.shore_foam, 0.5}) {
		look.shore_foam = width
		core.add(&w.waters, sea, look)
		pixels, ok := water_frame(t, f, {sky = {1, 1, 1}}, {shoal})
		if !ok {return}
		samples[i] = {pixel_at(pixels, WIDTH / 2, HEIGHT / 2), pixel_at(pixels, WIDTH / 4, HEIGHT / 2)}
		delete(pixels)
	}
	testing.expectf(t, differs(samples[0][0], samples[1][0]), "over the shoal %v", samples)
	testing.expectf(t, !differs(samples[0][1], samples[1][1]), "in deep water %v", samples)
	testing.expect_value(t, rhi.device_validation_errors(f.device), 0)
}

// Water.opacity hides the seabed from above and nothing of the sky from below: the window of the view up
// through the surface is as bright as that of clear water.
@(test)
the_opacity_of_a_water_hides_its_bed_and_not_the_sky :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f, indirect = false) {return}
	defer gpu_fixture_destroy(f)
	w := &f.world
	sea := core.create(&w.entities)
	core.add(&w.fluids, sea, phys.FLUID_DEFAULT)
	core.add(&w.volumes, sea, volume.plane())
	core.add(&w.transforms, sea, core.Transform{{0, 4, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
	OPACITIES :: [2]f32{0, 0.82}
	ANGLES :: [2]f32{0, 0.6} // from straight up, within the critical angle of 0.848
	bed: [2][3]f32 // what a pale bed adds to the view of a black one
	sky: [2][len(ANGLES)][3]f32
	for opacity, i in OPACITIES {
		look := Water{attenuation_color = {0.9, 0.95, 1}, attenuation_distance = 10, scatter_color = {0.03, 0.2, 1}, opacity = opacity, sun_scale = 1, ambient_scale = 1}
		core.add(&w.waters, sea, look)
		for tint, k in ([2]f32{0.8, 0}) {
			shown := gpu.Instance_Desc{object_id = 10, mesh = f.cube, transform = mm.transform_matrix({{0, 0.5, 0}, mm.QUAT_IDENTITY, {20, 1, 20}}), tint = {tint, tint, tint}}
			pixels, ok := water_frame(t, f, {sky = {1, 1, 1}}, {shown})
			if !ok {return}
			delete(pixels)
			bed[i] += (1 if k == 0 else -1) * light_at(t, f, f.renderer.main.targets.display, WIDTH / 2, HEIGHT / 2)
		}
		for angle, k in ANGLES {
			up := gpu.Camera{position = {0, 2, 0}, forward = {math.sin(angle), math.cos(angle), 0}, up = {0, 0, 1}, fov_y = 20, near = 0.05, far = 100, exposure = gpu.UNIT_EXPOSURE}
			pixels, ok := water_frame(t, f, {sky = {1, 1, 1}}, camera = up)
			if !ok {return}
			delete(pixels)
			sky[i][k] = light_at(t, f, f.renderer.main.targets.display, WIDTH / 2, HEIGHT / 2)
		}
	}
	for c in 0 ..< 3 {
		testing.expectf(t, bed[0][c] > 0.05 && bed[1][c] < 0.05 * bed[0][c], "channel %d: from above the opaque water shows %v of the bed, the clear one %v", c, bed[1][c], bed[0][c])
		for angle, k in ANGLES {
			testing.expectf(t, sky[0][k][c] > 0.3 && abs(sky[1][k][c] - sky[0][k][c]) < 0.02 * sky[0][k][c], "channel %d, %v rad from straight up: the sky from under the opaque water %v, under the clear one %v", c, angle, sky[1][k][c], sky[0][k][c])
		}
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// Water.start_distance: what the view under the water sees nearer than it is as with no water on its way, and
// what lies past it loses and gets only what the rest of the way takes and scatters; for what is opaque and
// what is blended, from a dry room and far from the centre of the world too. From above it changes nothing.
@(test)
a_water_begins_at_its_start_distance_for_a_view_under_it :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f, indirect = false) {return}
	defer gpu_fixture_destroy(f)
	f.fog = new(fog.Fog_Gpu)
	defer {
		fog.fog_gpu_free(f.fog)
		free(f.fog)
	}
	w := &f.world
	START, CLEAR :: f32(6), f32(1000)
	light := Frame_Light{sun = {0, 0.8, 0.6}, sky = {1, 1, 1}}
	look := Water{attenuation_color = {0.5, 0.7, 0.9}, attenuation_distance = 4, scatter_color = {0.2, 0.6, 0.8}, sun_scale = 1, ambient_scale = 1}
	loss := absorption(look)
	sea, room := core.create(&w.entities), core.create(&w.entities)
	core.add(&w.fluids, sea, phys.FLUID_DEFAULT)
	core.add(&w.volumes, sea, volume.plane())
	core.add(&w.volumes, room, volume.box({1, 1, 1}))
	desc := host.assets_material_values(&f.assets, 0)
	desc.alpha_mode, desc.roughness = .Blend, 1
	blended, made := host.assets_material_derive(&f.assets, desc)
	// The forward pass takes the medium by itself (media_over), as particles do.
	desc.alpha_mode = .Additive
	glowing, kept := host.assets_material_derive(&f.assets, desc)
	if !testing.expect(t, made && kept) {return}
	Case :: struct {name: string, at: [3]f32, material: u32, room, glows: bool}
	for c in ([]Case{
		{name = "opaque"}, {name = "blended", material = blended}, {name = "glowing", material = glowing, glows = true},
		{name = "from a dry room", room = true}, {name = "far away", at = {4096, 0, -6144}},
	}) {
		eye := c.at + {0, 14, 0}
		core.add(&w.transforms, sea, core.Transform{c.at + {0, 20, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
		core.add(&w.transforms, room, core.Transform{eye, mm.QUAT_IDENTITY, {1, 1, 1}})
		if c.room {core.add(&w.fluids, room, phys.Fluid{density = 0, priority = 8})} else {core.remove(&w.fluids, room)}
		camera := gpu.Camera{position = eye, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = gpu.UNIT_EXPOSURE}
		for distance in ([]f32{4, 12}) {
			target :: proc(t: ^testing.T, f: ^Gpu_Fixture, light: Frame_Light, camera: gpu.Camera, distance: f32, c: Case) -> (through, sent: [3]f32, ok: bool) {
				for tint in ([2]f32{0.8, 0}) {
					shown := gpu.Instance_Desc{object_id = 10, mesh = f.cube, material = gpu.Material_Handle(c.material), tint = {tint, tint, tint},
						emission = {tint, tint, tint} if c.glows else {},
						transform = mm.transform_matrix({camera.position - {0, 0, distance + 0.5}, mm.QUAT_IDENTITY, {4, 4, 1}})}
					pixels := water_frame(t, f, light, {shown}, camera = camera) or_return
					delete(pixels)
					sent = light_at(t, f, f.renderer.main.targets.display, WIDTH / 2, HEIGHT / 2)
					through = sent if tint > 0 else through - sent
				}
				return through, sent, true
			}
			through, sent: [3][3]f32
			for start, i in ([3]f32{CLEAR, 0, START}) {
				look.start_distance = start
				core.add(&w.waters, sea, look)
				ok: bool
				if through[i], sent[i], ok = target(t, f, light, camera, distance, c); !ok {return}
			}
			inside := f32(1) if c.room else 0 // m of the way in the room
			for channel in 0 ..< 3 {
				whole, rest := math.exp(-loss[channel] * (distance - inside)), math.exp(-loss[channel] * max(distance - START, 0))
				testing.expectf(t, through[0][channel] > 0.02, "%s at %v m: a target nothing hides shows %v", c.name, distance, through[0])
				from_eye, from_start := through[1][channel] / through[0][channel], through[2][channel] / through[0][channel]
				testing.expectf(t, abs(from_eye - whole) < 0.02, "%s at %v m, channel %d: from the eye the water lets %v through, not %v", c.name, distance, channel, from_eye, whole)
				testing.expectf(t, abs(from_start - rest) < 0.02, "%s at %v m, channel %d: past its start the water lets %v through, not %v", c.name, distance, channel, from_start, rest)
			}
			if c.glows {continue} // the water behind shows through it
			veil := [3]f32{sent[0].b, sent[1].b, sent[2].b}
			if distance < START {
				testing.expectf(t, veil[1] > veil[0] + 0.02 && abs(veil[2] - veil[0]) < 1e-3, "%s at %v m: no veil before the start: %v", c.name, distance, veil)
			} else {
				testing.expectf(t, veil[2] > veil[0] + 0.02 && veil[2] < veil[1] - 0.02, "%s at %v m: the veil of the way past the start alone: %v", c.name, distance, veil)
			}
		}
	}
	// The shafts the fog lights in the water begin there too: what a frame with the fog has over one without.
	core.remove(&w.fluids, room)
	core.add(&w.transforms, sea, core.Transform{{0, 20, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
	wall := gpu.Instance_Desc{object_id = 10, mesh = f.cube, transform = mm.transform_matrix({{0, 14, -4.5}, mm.QUAT_IDENTITY, {4, 4, 1}})}
	ahead := gpu.Camera{position = {0, 14, 0}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = gpu.UNIT_EXPOSURE}
	shafts: [2]f32
	lit := f.fog
	for start, i in ([2]f32{0, START}) {
		look.start_distance = start
		core.add(&w.waters, sea, look)
		for with, k in ([2]^fog.Fog_Gpu{lit, nil}) {
			f.fog = with
			pixels, ok := water_frame(t, f, {sun = {0, 0.8, -0.6}}, {wall}, camera = ahead)
			f.fog = lit
			if !ok {return}
			delete(pixels)
			shafts[i] += (1 if k == 0 else -1) * light_at(t, f, f.renderer.main.targets.display, WIDTH / 2, HEIGHT / 2).b
		}
	}
	testing.expectf(t, shafts[0] > 0.005 && abs(shafts[1]) < 1e-3, "the shafts before a wall at 4 m: %v from the eye, %v past the start", shafts[0], shafts[1])
	core.add(&w.transforms, sea, core.Transform{{0, 4, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
	above: [2][3]f32
	for start, i in ([2]f32{0, 30}) {
		look.start_distance = start
		core.add(&w.waters, sea, look)
		pixels, ok := water_frame(t, f, light)
		if !ok {return}
		delete(pixels)
		above[i] = light_at(t, f, f.renderer.main.targets.display, WIDTH / 2, HEIGHT / 2)
	}
	testing.expectf(t, linalg.length(above[1] - above[0]) < 1e-3, "from above the start changes the water: %v, not %v", above[1], above[0])
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// Two players share the screen: each view has the clear way and the exposure depth of the water over its own
// eye, whichever comes first, as when it has the screen for itself.
@(test)
each_view_of_a_split_screen_takes_the_water_over_its_own_eye :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f, indirect = false) {return}
	defer gpu_fixture_destroy(f)
	w := &f.world
	look := Water{attenuation_color = {0.5, 0.7, 0.9}, attenuation_distance = 4, scatter_color = {0.2, 0.6, 0.8}, sun_scale = 1, ambient_scale = 1}
	// Two lakes side by side, each clear to another distance, and a wall 8 m before each eye.
	shown: [3]gpu.Instance_Desc
	eyes := [3][3]f32{{-15, 14, 0}, {15, 14, 0}, {-15, 24, 0}} // under the first, under the second, over the first
	for eye, i in eyes {
		shown[i] = {object_id = u64(10 + i), mesh = f.cube, transform = mm.transform_matrix({eye - {0, 0, 8.5}, mm.QUAT_IDENTITY, {4, 4, 1}}), tint = {0.8, 0.8, 0.8}}
		if i == 2 {continue}
		lake := core.create(&w.entities)
		core.add(&w.fluids, lake, phys.FLUID_DEFAULT)
		core.add(&w.volumes, lake, volume.box({12, 6, 20}))
		core.add(&w.transforms, lake, core.Transform{{eye.x, 14, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
		look.start_distance = f32(1000) if i == 0 else 4
		core.add(&w.waters, lake, look)
	}
	light := Frame_Light{sky = {1, 1, 1}}
	camera_at :: proc(eye: [3]f32) -> gpu.Camera {
		return {position = eye, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = gpu.UNIT_EXPOSURE}
	}
	halves := [2][4]i32{{0, 0, WIDTH / 2, HEIGHT}, {WIDTH / 2, 0, WIDTH / 2, HEIGHT}}
	alone: [3][3]i32
	for eye, i in eyes {
		seen := []gpu.Frame_View{{camera = camera_at(eye), rect = halves[0]}}
		pixels, ok := water_frame(t, f, light, shown[:], camera = camera_at(eye), views = seen)
		if !ok {return}
		defer delete(pixels)
		alone[i] = pixel_at(pixels, WIDTH / 4, HEIGHT / 2)
	}
	testing.expectf(t, differs(alone[0], alone[1]) && differs(alone[0], alone[2]) && differs(alone[1], alone[2]), "the three eyes see the wall another way: %v", alone)
	f.seats.local_count = 2
	for pair in ([][2]int{{0, 1}, {1, 0}, {0, 2}, {2, 0}, {1, 2}, {2, 1}}) {
		seen: [2]gpu.Frame_View
		for eye, slot in pair {
			seen[slot] = {camera = camera_at(eyes[eye]), rect = halves[slot]}
			f.locals.items[slot] = {camera = core.Entity(1), slot = u8(slot + 1), position = eyes[eye]}
		}
		pixels, ok := water_frame(t, f, light, shown[:], camera = camera_at(eyes[pair[0]]), views = seen[:])
		if !ok {return}
		defer delete(pixels)
		for eye, slot in pair {
			got := pixel_at(pixels, WIDTH / 4 + slot * WIDTH / 2, HEIGHT / 2)
			testing.expectf(t, !differs(got, alone[eye]), "views %v: slot %d sees the wall %v, alone %v", pair, slot, got, alone[eye])
		}
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// The clear way that is left at the surface is part of the way of its reflection, not more of it: where it is as
// long as that way, the reflection takes and sends nothing.
@(test)
the_clear_way_is_part_of_the_reflection_under_the_surface :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f, indirect = false) {return}
	defer gpu_fixture_destroy(f)
	f.renderer.settings.gi_max_distance = 6
	w := &f.world
	sea := core.create(&w.entities)
	core.add(&w.fluids, sea, phys.FLUID_DEFAULT)
	core.add(&w.volumes, sea, volume.plane())
	core.add(&w.transforms, sea, core.Transform{{0, 4, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
	look := Water{attenuation_color = {0.5, 0.7, 0.9}, attenuation_distance = 4, scatter_color = {0.2, 0.6, 0.8}, sun_scale = 1, ambient_scale = 1}
	// 1.1 rad from straight up, 1.1 m of water before the surface: past the critical angle.
	camera := gpu.Camera{position = {0, 3.5, 0}, forward = {math.sin(f32(1.1)), math.cos(f32(1.1)), 0}, up = {0, 1, 0}, fov_y = 20, near = 0.05, far = 100, exposure = gpu.UNIT_EXPOSURE}
	seen: [4][3]f32
	for start, i in ([4]f32{1000, 7.5, 4, 0}) {
		look.start_distance = start
		core.add(&w.waters, sea, look)
		pixels, ok := water_frame(t, f, {sky = {1, 1, 1}}, camera = camera)
		if !ok {return}
		delete(pixels)
		seen[i] = light_at(t, f, f.renderer.main.targets.display, WIDTH / 2, HEIGHT / 2)
	}
	testing.expectf(t, linalg.length(seen[1] - seen[0]) < 1e-3, "past the whole way of the reflection a farther start changes nothing: %v, %v", seen[1], seen[0])
	// The surface is clear to both: what is left of the way, 3.1 and 0 m of the 6, tells them apart.
	loss := absorption(look)
	for c in 0 ..< 3 {
		kept := math.exp(-loss[c] * (6 - (4 - 0.5 / math.cos(f32(1.1)))))
		testing.expectf(t, seen[2][c] >= kept * seen[0][c] - 0.02 && abs(seen[2][c] - seen[0][c]) > 0.01, "channel %d: %v of %v past a start at 4 m, no less than %v of it", c, seen[2][c], seen[0][c], kept)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// Past the critical angle the surface reflects the water its maps say, not its own scatter_color, though the
// reflected view goes on far past the walls of a lake.
@(test)
the_surface_reflects_the_water_of_its_maps_inside :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f, indirect = false) {return}
	defer gpu_fixture_destroy(f)
	w := &f.world
	loss, scatter := [4][4]f32{0 ..< 4 = {0.3, 0.3, 0.3, 1}}, [4][4]f32{0 ..< 4 = {0, 0.3, 0, 1}}
	lake := core.create(&w.entities)
	core.add(&w.fluids, lake, phys.FLUID_DEFAULT)
	core.add(&w.transforms, lake, core.Transform{{0, 4, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
	core.add(&w.waters, lake, Water{attenuation_color = {0.5, 0.5, 0.5}, attenuation_distance = 2, scatter_color = {1, 0, 0}, sun_scale = 1, ambient_scale = 1,
		loss_map = map_texture(t, f, loss[:], 2, true), scatter_map = map_texture(t, f, scatter[:], 2, true), map_bounds = {-20, -20, 40, 40}})
	// 1.1 rad from straight up, half a metre under the surface.
	camera := gpu.Camera{position = {0, 3.5, 0}, forward = {math.sin(f32(1.1)), math.cos(f32(1.1)), 0}, up = {0, 1, 0}, fov_y = 20, near = 0.05, far = 100, exposure = gpu.UNIT_EXPOSURE}
	for basin in ([]struct {body: volume.Volume, y: f32}{{volume.plane(), 4}, {volume.box({12, 3, 12}), 1}}) {
		core.add(&w.volumes, lake, basin.body)
		core.add(&w.transforms, lake, core.Transform{{0, basin.y, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
		pixels, ok := water_frame(t, f, {sky = {1, 1, 1}}, camera = camera)
		if !ok {return}
		delete(pixels)
		seen := light_at(t, f, f.renderer.main.targets.display, WIDTH / 2, HEIGHT / 2)
		testing.expectf(t, seen.g > 0.05 && seen.r < 0.05 * seen.g, "%v: under the surface the view sees %v, not the green its map scatters", basin.body.shape, seen)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// What stands far away under a mapped water fades into the color of the open water beside it: the samples of
// the maps do not depend on what ends the view, whether the biome of the eye or a later one hides it.
@(test)
far_geometry_fades_into_the_open_water_of_its_maps :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f, indirect = false) {return}
	defer gpu_fixture_destroy(f)
	w := &f.world
	sea := core.create(&w.entities)
	core.add(&w.fluids, sea, phys.FLUID_DEFAULT)
	core.add(&w.volumes, sea, volume.plane())
	core.add(&w.transforms, sea, core.Transform{{0, 4, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
	camera := gpu.Camera{position = {0, 2, 0}, forward = {1, 0, 0}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 1000, exposure = gpu.UNIT_EXPOSURE}
	SIDE :: 16
	// A green biome around the eye and a red one from x = `border` on, over 128 m; loss: 1/m each of them takes.
	for c in ([]struct {name: string, border: f32, loss: [2]f32, scatters: bool}{
		{"the biome of the eye hides the next", 16, {0.3, 0.3}, true},
		{"the next one shows", 8, {0.1, 0.3}, true},
		{"clear water before a murky one", 16, {0.01, 0.3}, true},
		{"by its loss alone", 8, {0.1, 0.3}, false},
	}) {
		loss, scatter: [SIDE * SIDE][4]f32
		for i in 0 ..< SIDE * SIDE {
			near := (f32(i % SIDE) + 0.5) * 128 / SIDE - 64 < c.border
			taken := c.loss[0 if near else 1]
			loss[i], scatter[i] = {taken, taken, taken, 1}, {0.1 * taken, 0.8 * taken, 0, 1} if near else {0.8 * taken, 0.1 * taken, 0, 1}
			if !c.scatters {loss[i].r *= 0.5 if near else 2}
		}
		look := Water{scatter_color = {0.5, 0.5, 0.5}, sun_scale = 1, ambient_scale = 1, map_bounds = {-64, -64, 128, 128}, loss_map = map_texture(t, f, loss[:], SIDE, true)}
		if c.scatters {look.scatter_map = map_texture(t, f, scatter[:], SIDE, true)}
		core.add(&w.waters, sea, look)
		// A black wall over the right half of the view, past where the water lets anything through.
		for distance in ([]f32{50, 80, 150, 400}) {
			wall := gpu.Instance_Desc{object_id = 23, mesh = f.cube, tint = {0, 0, 0}, transform = mm.transform_matrix({{distance + 1, 0, 200}, mm.QUAT_IDENTITY, {2, 400, 400}})}
			pixels, ok := water_frame(t, f, {sky = {1, 1, 1}}, {wall}, camera = camera)
			if !ok {return}
			delete(pixels)
			display := f.renderer.main.targets.display
			open, stands := light_at(t, f, display, WIDTH / 2 - 3, HEIGHT / 2), light_at(t, f, display, WIDTH / 2 + 3, HEIGHT / 2)
			testing.expectf(t, linalg.length(open) > 0.02 && linalg.length(stands - open) < 0.02 * linalg.length(open),
				"%s: a wall at %v m shows %v, the open water beside it %v", c.name, distance, stands, open)
		}
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// The open horizon under the water is of the water near the eye, by day or night: a biome far away gives no more than
// what the water before it lets through, on a map (of kilometres) as in zones over a clear sea, and no row by the horizon stands out.
@(test)
the_open_horizon_is_of_the_water_near_the_eye :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f, indirect = false) {return}
	defer gpu_fixture_destroy(f)
	w := &f.world
	SURFACE, EYE :: f32(7), f32(2)
	night := Frame_Light{sky = {0.02, 0.02, 0.02}}
	sea := core.create(&w.entities)
	core.add(&w.fluids, sea, phys.FLUID_DEFAULT)
	core.add(&w.volumes, sea, volume.plane())
	core.add(&w.transforms, sea, core.Transform{{0, SURFACE, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
	camera := gpu.Camera{position = {0, EYE, 0}, forward = {1, 0, 0}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 4000, exposure = gpu.UNIT_EXPOSURE}
	SIDE, SIZE :: 256, f32(4096)
	Biome :: struct {loss, scatter: [3]f32} // 1/m
	kelp := Biome{{0.08, 0.025, 0.06}, {0.008, 0.022, 0.005}}
	// Blue shallows around the eye and green kelp from x = `border` on; wall: where the water before it hides it.
	for c in ([]struct {name: string, near: Biome, border, wall: f32}{
		{"shallows", {{0.02, 0.008, 0.006}, {0.002, 0.005, 0.005}}, 120, 400},
		{"wide shallows", {{0.02, 0.008, 0.006}, {0.002, 0.005, 0.005}}, 180, 400},
		{"water that takes the red", {{0.04, 0.012, 0.008}, {0.004, 0.008, 0.007}}, 100, 300},
	}) {
		loss, scatter := make([][4]f32, SIDE * SIDE, context.temp_allocator), make([][4]f32, SIDE * SIDE, context.temp_allocator)
		for i in 0 ..< SIDE * SIDE {
			biome := c.near if (f32(i % SIDE) + 0.5) * SIZE / SIDE - 0.5 * SIZE < c.border else kelp
			loss[i].rgb, scatter[i].rgb = biome.loss, biome.scatter
			loss[i].a, scatter[i].a = 1, 1
		}
		core.add(&w.waters, sea, Water{scatter_color = {0.5, 0.5, 0.5}, sun_scale = 1, ambient_scale = 1, map_bounds = {-0.5 * SIZE, -0.5 * SIZE, SIZE, SIZE},
			loss_map = map_texture(t, f, loss, SIDE, true), scatter_map = map_texture(t, f, scatter, SIDE, true)})
		// What the horizon sends, marched in steps of a metre.
		exact, through := [3]f32{}, [3]f32{0 ..< 3 = 1}
		for step in 0 ..< 4000 {
			biome := c.near if f32(step) < c.border else kelp
			for i in 0 ..< 3 {
				kept := math.exp(-biome.loss[i])
				exact[i] += through[i] * biome.scatter[i] / biome.loss[i] * (1 - kept) * math.exp(-biome.loss[i] * (SURFACE - EYE))
				through[i] *= kept
			}
		}
		// A black wall over the right half of the view.
		wall := gpu.Instance_Desc{object_id = 23, mesh = f.cube, tint = {0, 0, 0}, transform = mm.transform_matrix({{c.wall + 1, 0, 400}, mm.QUAT_IDENTITY, {2, 800, 800}})}
		pixels, ok := water_frame(t, f, night, {wall}, camera = camera)
		if !ok {return}
		delete(pixels)
		display := f.renderer.main.targets.display
		open, stands := light_at(t, f, display, WIDTH / 2 - 3, HEIGHT / 2), light_at(t, f, display, WIDTH / 2 + 3, HEIGHT / 2)
		hue, expected := open.g / open.b, exact.g / exact.b
		testing.expectf(t, open.b > 1e-4 && hue < 1.9 && abs(hue - expected) < 0.25 * expected, "%s: the open horizon is %v, green over blue %v, not %v", c.name, open, hue, expected)
		testing.expectf(t, linalg.length(stands - open) < 0.02 * linalg.length(open), "%s: a wall at %v m shows %v, the open water beside it %v", c.name, c.wall, stands, open)
		// From the underside of the surface over the horizon to the open water under it.
		before := light_at(t, f, display, WIDTH / 4, HEIGHT / 2 - 8)
		for y in HEIGHT / 2 - 7 ..= HEIGHT / 2 + 4 {
			row := light_at(t, f, display, WIDTH / 4, y)
			testing.expectf(t, linalg.length(row - before) < 0.1 * linalg.length(before) && row.g < 1.9 * row.b, "%s: row %d shows %v, the one over it %v", c.name, y, row, before)
			before = row
		}
	}

	// A clear sea: only its zones take and scatter, a blue one around the eye and a green one past it.
	core.add(&w.waters, sea, Water{sun_scale = 1, ambient_scale = 1})
	near, far := core.create(&w.entities), core.create(&w.entities)
	core.add(&w.volumes, near, volume.box({120, 40, 120}))
	core.add(&w.volumes, far, volume.box({200, 40, 200}))
	core.add(&w.waters, near, Water{attenuation_color = {0.37, 0.61, 0.67}, attenuation_distance = 10, scatter_color = {0.1, 0.4, 0.8}, sun_scale = 1, ambient_scale = 1})
	for zone, i in ([2]core.Entity{near, far}) {
		at := [3]f32{700 * f32(i), 0, 0}
		core.add(&w.transforms, zone, core.Transform{at, mm.QUAT_IDENTITY, {1, 1, 1}})
		core.add(&w.worlds, zone, core.World_Transform{transform = {at, 1, 1}})
	}
	seen: [2][3]f32
	for &open, i in seen {
		if i == 1 {core.add(&w.waters, far, Water{attenuation_color = {0.37, 0.8, 0.5}, attenuation_distance = 10, scatter_color = {0.1, 0.9, 0.2}, sun_scale = 1, ambient_scale = 1})}
		pixels, ok := water_frame(t, f, night, camera = camera)
		if !ok {return}
		delete(pixels)
		open = light_at(t, f, f.renderer.main.targets.display, WIDTH / 2, HEIGHT / 2)
	}
	testing.expectf(t, seen[0].b > 1e-4 && seen[1].g < seen[1].b && linalg.length(seen[1] - seen[0]) < 0.02 * linalg.length(seen[0]), "a zone past the one of the eye changes its horizon from %v to %v", seen[0], seen[1])

	// From above a murky sea with that green zone in its deep and no bed: a black blend under the surface takes back
	// all it hides, as an opaque one does.
	core.remove(&w.waters, near)
	core.add(&w.waters, sea, Water{attenuation_color = {0.37, 0.61, 0.67}, attenuation_distance = 30, scatter_color = {0.1, 0.4, 0.8}, sun_scale = 1, ambient_scale = 1})
	core.add(&w.volumes, far, volume.box({200, 500, 200}))
	core.add(&w.transforms, far, core.Transform{{0, -600, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
	core.add(&w.worlds, far, core.World_Transform{transform = {{0, -600, 0}, 1, 1}})
	above := gpu.Camera{position = {60, 14, 0}, forward = {0, -1, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 4000, exposure = gpu.UNIT_EXPOSURE}
	solid := host.assets_material_values(&f.assets, 0)
	solid.opacity, solid.roughness, solid.base_color = 1, 1, {0.8, 0.8, 0.8}
	blend := solid
	blend.alpha_mode = .Blend
	rows: [2]gpu.Material_Handle
	for desc, i in ([2]gpu.Material_Desc{solid, blend}) {
		row, made := host.assets_material_derive(&f.assets, desc)
		if !testing.expect(t, made) {return}
		rows[i] = gpu.Material_Handle(row)
	}
	for row, i in rows {
		card := gpu.Instance_Desc{object_id = 31, mesh = f.cube, material = row, tint = {0, 0, 0}, transform = mm.transform_matrix({{60, EYE, 0}, mm.QUAT_IDENTITY, {3, 0.05, 3}})}
		pixels, ok := water_frame(t, f, night, {card}, camera = above)
		if !ok {return}
		delete(pixels)
		seen[i] = light_at(t, f, f.renderer.main.targets.display, WIDTH / 2, HEIGHT / 2)
	}
	testing.expectf(t, seen[0].b > 1e-4 && linalg.length(seen[1] - seen[0]) < 0.02 * linalg.length(seen[0]), "a black blend under the surface shows %v, an opaque card %v", seen[1], seen[0])
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A zone anywhere between the eye and a wall takes of the light of the wall what its water does over its own
// metres, its blend counting half, however far the wall is; behind the eye it leaves the view as it was.
@(test)
a_zone_across_a_view_takes_its_own_metres :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f, indirect = false) {return}
	defer gpu_fixture_destroy(f)
	w := &f.world
	sea, zone := core.create(&w.entities), core.create(&w.entities)
	core.add(&w.fluids, sea, phys.FLUID_DEFAULT)
	core.add(&w.volumes, sea, volume.plane())
	core.add(&w.transforms, sea, core.Transform{{0, 4, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
	core.add(&w.waters, sea, Water{attenuation_color = {0.9, 0.9, 0.9}, attenuation_distance = 10, sun_scale = 1, ambient_scale = 1})
	core.add(&w.volumes, zone, volume.box({5, 40, 40}))
	murk := Water{attenuation_color = {0.7, 0.8, 0.9}, attenuation_distance = 3, sun_scale = 1, ambient_scale = 1, zone = {mode = .Add, blend = 4}}
	camera := gpu.Camera{position = {0, 2, 0}, forward = {1, 0, 0}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 1000, exposure = gpu.UNIT_EXPOSURE}
	for distance in ([]f32{25, 60}) {
		clear: [3]f32
		for at in ([]f32{0, -60, 9, 14}) { // the middle of the zone; 0: none
			core.add(&w.transforms, zone, core.Transform{{at, 0, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
			core.add(&w.worlds, zone, core.World_Transform{transform = {{at, 0, 0}, 1, 1}})
			if at != 0 {core.add(&w.waters, zone, murk)} else {core.remove(&w.waters, zone)}
			// Of two albedos the difference: what the water sends on its own is the same.
			seen: [3]f32
			for tint, i in ([2]f32{0.9, 0.1}) {
				wall := gpu.Instance_Desc{object_id = 23, mesh = f.cube, tint = tint, transform = mm.transform_matrix({{distance + 1, 0, 0}, mm.QUAT_IDENTITY, {2, 400, 400}})}
				pixels, ok := water_frame(t, f, {sky = {1, 1, 1}}, {wall}, camera = camera)
				if !ok {return}
				delete(pixels)
				seen += (1 if i == 0 else -1) * light_at(t, f, f.renderer.main.targets.display, WIDTH / 2, HEIGHT / 2)
			}
			if at == 0 {clear = seen; continue}
			kept := linalg.exp(-absorption(murk) * 6) if at > 0 else 1
			testing.expectf(t, linalg.length(seen / clear - kept) < 0.03, "a zone at %v m before a wall at %v m leaves %v of it, not %v", at, distance, seen / clear, kept)
		}
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A round room that pierces the surface opens a round hole in it: in the corners of its box the sea goes on.
@(test)
a_round_room_opens_a_round_hole_in_the_surface :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f, indirect = false) {return}
	defer gpu_fixture_destroy(f)
	w := &f.world
	deck := gpu.Instance_Desc{object_id = 21, mesh = f.cube, tint = {0.85, 0.12, 0.08},
		transform = mm.transform_matrix({{0, 2.5, 0}, mm.QUAT_IDENTITY, {9, 0.2, 9}})}
	light := Frame_Light{sky = {1, 1, 1}}
	bare, ok := water_frame(t, f, light, {deck})
	if !ok {return}
	defer delete(bare)
	sea, room := core.create(&w.entities), core.create(&w.entities)
	core.add(&w.fluids, sea, phys.FLUID_DEFAULT)
	core.add(&w.volumes, sea, volume.plane())
	core.add(&w.transforms, sea, core.Transform{{0, 4, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
	core.add(&w.fluids, room, phys.Fluid{density = 0, priority = 8})
	core.add(&w.transforms, room, core.Transform{{0, 4, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
	for hull in ([]volume.Volume{volume.box({3, 3, 3}), volume.cylinder(3, 3), volume.sphere(3)}) {
		core.add(&w.volumes, room, hull)
		pixels, drawn := water_frame(t, f, light, {deck})
		if !drawn {return}
		defer delete(pixels)
		for p, i in ([3][2]f32{{0, 0}, {1.5, 1.5}, {2.55, 2.55}}) {
			x, y := on_image(p, 2.6)
			wet := differs(pixel_at(bare, x, y), pixel_at(pixels, x, y))
			testing.expectf(t, wet == (i == 2 && hull.shape != .Box), "%v at %v: wet %v", hull.shape, p, wet)
		}
	}
	testing.expect_value(t, rhi.device_validation_errors(f.device), 0)
}

// A diver sees the cabin through its keel, both moored at the waterline
// and fully submerged. The ray already stops absorbing at the dry wall.
// A coincident exit face alternately hides and shows the same panel.
@(test)
a_view_from_below_crosses_the_dry_floor_once :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f, indirect = false) {return}
	defer gpu_fixture_destroy(f)
	w := &f.world
	sea, room := core.create(&w.entities), core.create(&w.entities)
	core.add(&w.fluids, sea, phys.FLUID_DEFAULT)
	core.add(&w.volumes, sea, volume.plane())
	core.add(&w.fluids, room, phys.Fluid{density = 0, priority = 8})
	core.add(&w.volumes, room, volume.box({2.2, 1.55, 9.54}))
	core.add(&w.transforms, room, core.Transform{{0, 25.17, -2.8}, mm.QUAT_IDENTITY, {1, 1, 1}})
	camera := gpu.Camera{position = {4.15, 19.5, -3}, forward = linalg.normalize([3]f32{-1, 1, 0}),
		up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 25, exposure = gpu.UNIT_EXPOSURE}
	panel := gpu.Instance_Desc{object_id = 19, mesh = f.cube, tint = {1, 0.03, 0.03},
		transform = mm.transform_matrix({{0, 24.65, -3}, mm.QUAT_IDENTITY, {4.2, 0.2, 14}})}
	for level in ([]f32{24, 28}) {
		core.add(&w.transforms, sea, core.Transform{{0, level, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
		pixels, ok := water_frame(t, f, {sky = 1}, {panel}, camera = camera)
		if !ok {return}
		defer delete(pixels)
		if testing.expect_value(t, len(f.app.extras.instances), 1) {
			testing.expect_value(t, f.app.extras.instances[0].pose, gpu.Pose_Handle(0))
		}
		delta := i32(0)
		for y in HEIGHT / 2 - 10 ..< HEIGHT / 2 + 10 {
			for x in WIDTH / 2 - 5 ..< WIDTH / 2 + 5 {
				p := pixel_at(pixels, x, y)
				for q in ([2][3]i32{pixel_at(pixels, x + 1, y), pixel_at(pixels, x, y + 1)}) {
					delta = max(delta, abs(p.r - q.r), abs(p.g - q.g), abs(p.b - q.b))
				}
			}
		}
		testing.expectf(t, delta < 12, "at %v m the same panel jumps %v codes between pixels", level, delta)
	}
	testing.expect_value(t, rhi.device_validation_errors(f.device), 0)
}

// From the air above a sea, a tilted dry room cuts the surface per fragment without
// deforming water_sheet: an opaque floor inside stays dry, while an open bottom
// still attenuates the seabed below the dry cut.
@(test)
a_dry_room_seen_from_above_clips_the_surface_per_fragment :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f, indirect = false) {return}
	defer gpu_fixture_destroy(f)
	w := &f.world
	camera := gpu.Camera{position = {0, 12, 0}, forward = {0, -1, 0}, up = {0, 0, -1},
		fov_y = 60, near = 0.05, far = 40, exposure = gpu.UNIT_EXPOSURE}
	deck := gpu.Instance_Desc{object_id = 21, mesh = f.cube, tint = {0.85, 0.12, 0.08},
		transform = mm.transform_matrix({{0, 2.5, 0}, mm.QUAT_IDENTITY, {3, 0.2, 3}})}
	light := Frame_Light{sky = {1, 1, 1}}
	dry_ref, ok := water_frame(t, f, light, {deck}, camera = camera)
	if !ok {return}
	defer delete(dry_ref)
	sea, room := core.create(&w.entities), core.create(&w.entities)
	core.add(&w.fluids, sea, phys.FLUID_DEFAULT)
	core.add(&w.volumes, sea, volume.plane())
	core.add(&w.transforms, sea, core.Transform{{0, 4, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
	core.add(&w.fluids, room, phys.Fluid{density = 0, priority = 8})
	core.add(&w.volumes, room, volume.box({2.2, 2.2, 2.2}))
	core.add(&w.transforms, room, core.Transform{{0, 4, 0}, mm.quat_axis_angle({0, 1, 0}, 0.45), {1, 1, 1}})
	with_deck, ok2 := water_frame(t, f, light, {deck}, camera = camera)
	if !ok2 {return}
	defer delete(with_deck)
	// Calm sea with a dry box needs no deformable sheet pass at all.
	if testing.expect_value(t, len(f.app.extras.instances), 1) {
		testing.expect_value(t, f.app.extras.instances[0].pose, gpu.Pose_Handle(0))
	}
	dry_px, deck_px := pixel_at(dry_ref, WIDTH / 2, HEIGHT / 2), pixel_at(with_deck, WIDTH / 2, HEIGHT / 2)
	testing.expectf(t, !differs(dry_px, deck_px), "opaque deck inside dry room stays dry: got %v, want %v", deck_px, dry_px)
	// Outside the room, the sea is drawn normally over the dark seabed.
	outside_px := pixel_at(with_deck, 4, HEIGHT / 2)
	testing.expectf(t, outside_px.b > outside_px.r, "outside dry room shows sea: %v", outside_px)
	// Without the opaque deck, looking down through the dry room still attenuates the seabed below it.
	seabed := gpu.Instance_Desc{object_id = 22, mesh = f.cube, tint = {0.9, 0.2, 0.15},
		transform = mm.transform_matrix({{0, -6, 0}, mm.QUAT_IDENTITY, {20, 0.2, 20}})}
	open_hull, ok3 := water_frame(t, f, light, {seabed}, camera = camera)
	if !ok3 {return}
	defer delete(open_hull)
	through_px := pixel_at(open_hull, WIDTH / 2, HEIGHT / 2)
	testing.expectf(t, through_px.b > through_px.r, "seabed under open dry room is attenuated by water below it: %v", through_px)
	testing.expect_value(t, rhi.device_validation_errors(f.device), 0)
}

// A pane that reflects nothing and lets through what `filter` says.
@(private = "file")
pane_of :: proc(f: ^Gpu_Fixture, filter: [3]f32, at: [3]f32, size: [2]f32) -> (pane: gpu.Instance_Desc, ok: bool) {
	desc := host.assets_material_values(&f.assets, 0)
	desc.alpha_mode, desc.opacity, desc.transmission, desc.thickness = .Blend, 1, 1, 0
	desc.base_color, desc.roughness, desc.specular_factor = filter, 0, 0
	row := host.assets_material_derive(&f.assets, desc) or_return
	return {object_id = 31, mesh = f.cube, material = gpu.Material_Handle(row), tint = 1, transform = mm.transform_matrix({at, mm.QUAT_IDENTITY, {size.x, 0.05, size.y}})}, true
}

// Glass and the water are in order at each pixel: a pane over the surface
// filters all the water shows, one under it only what is under it, and a clear
// one changes nothing on either side, since the wet way behind it stays whole.
@(test)
a_pane_on_each_side_of_the_surface_filters_what_lies_behind_it :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f, indirect = false) {return}
	defer gpu_fixture_destroy(f)
	w := &f.world
	sea := core.create(&w.entities)
	core.add(&w.fluids, sea, phys.FLUID_DEFAULT)
	core.add(&w.volumes, sea, volume.plane())
	core.add(&w.transforms, sea, core.Transform{{0, 6, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
	core.add(&w.waters, sea, Water{attenuation_color = {0.3, 0.6, 0.8}, attenuation_distance = 4, scatter_color = {0.1, 0.4, 0.5}})
	camera := gpu.Camera{position = {0, 12, 0}, forward = {0, -1, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 40, exposure = gpu.UNIT_EXPOSURE}
	bed := gpu.Instance_Desc{object_id = 22, mesh = f.cube, tint = {0.9, 0.9, 0.9}, transform = mm.transform_matrix({{0, 0, 0}, mm.QUAT_IDENTITY, {20, 0.4, 20}})}
	light := Frame_Light{sky = {1, 1, 1}}
	OVER, UNDER :: f32(8), f32(4)
	centre :: proc(t: ^testing.T, f: ^Gpu_Fixture, light: Frame_Light, shown: []gpu.Instance_Desc, camera: gpu.Camera) -> (seen: [3]f32, ok: bool) {
		pixels := water_frame(t, f, light, shown, camera = camera) or_return
		delete(pixels)
		return light_at(t, f, f.renderer.main.targets.display, WIDTH / 2, HEIGHT / 2), true
	}
	water, ok := centre(t, f, light, {bed}, camera)
	if !ok {return}
	for height in ([]f32{OVER, UNDER}) {
		clear_pane, made := pane_of(f, 1, {0, height, 0}, 3)
		red_pane, dyed := pane_of(f, {1, 0, 0}, {0, height, 0}, 3)
		if !testing.expect(t, made && dyed) {return}
		through, seen := centre(t, f, light, {bed, clear_pane}, camera)
		if !seen {return}
		for channel in 0 ..< 3 {
			testing.expectf(t, abs(through[channel] - water[channel]) < 0.03 * water[channel], "clear pane at %v: %v, water alone %v", height, through, water)
		}
		red, filtered := centre(t, f, light, {bed, red_pane}, camera)
		if !filtered {return}
		if height == OVER {
			testing.expectf(t, red.b < 0.01 * water.b && abs(red.r - water.r) < 0.03 * water.r, "a pane over the water filters all of it: %v of %v", red, water)
		} else {
			// The surface reflects and the water over the pane scatters in front of it.
			testing.expectf(t, red.b > 0.05 * water.b && red.b < 0.9 * water.b, "a pane under the water filters only what is under it: %v of %v", red, water)
		}
	}
	testing.expect_value(t, rhi.device_validation_errors(f.device), 0)
}

// A blend under the water loses its own way to the surface, and has the light that scatters over it alone,
// not over the bed under it, as an opaque card there does; the water takes of its background apart (Pass.wet_blend) only once there is one.
@(test)
a_blend_under_the_surface_loses_its_own_way_to_it :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f, indirect = false) {return}
	defer gpu_fixture_destroy(f)
	w := &f.world
	sea := core.create(&w.entities)
	core.add(&w.fluids, sea, phys.FLUID_DEFAULT)
	core.add(&w.volumes, sea, volume.plane())
	core.add(&w.transforms, sea, core.Transform{{0, 6, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
	core.add(&w.waters, sea, Water{attenuation_color = {0.3, 0.6, 0.8}, attenuation_distance = 3, scatter_color = {0.1, 0.4, 0.6}, sun_scale = 1, ambient_scale = 1})
	blend := host.assets_material_values(&f.assets, 0)
	blend.alpha_mode, blend.opacity, blend.roughness, blend.base_color = .Blend, 1, 1, {0.8, 0.8, 0.8}
	solid := blend
	solid.alpha_mode = .Opaque
	rows: [2]gpu.Material_Handle
	for desc, i in ([2]gpu.Material_Desc{solid, blend}) {
		row, ok := host.assets_material_derive(&f.assets, desc)
		if !testing.expect(t, ok) {return}
		rows[i] = gpu.Material_Handle(row)
	}
	light := Frame_Light{sun = linalg.normalize([3]f32{0.1, 1, 0.05}), sky = {1, 1, 1}}
	// A black card shows the light scattered over it alone. A white one also what the water takes of its own;
	// an opaque surface adds to that the sun the water scatters ahead (Sun_Through.down), a blend does not.
	seen: [3][3]f32
	for tint in ([2]f32{0, 1}) {
		for y, k in ([3]f32{8, 5, 1}) {
			for row, i in rows {
				card := gpu.Instance_Desc{object_id = 31, mesh = f.cube, material = row, tint = tint, transform = mm.transform_matrix({{0, y, 0}, mm.QUAT_IDENTITY, {3, 0.05, 3}})}
				pixels, ok := water_frame(t, f, light, {card})
				if !ok {return}
				delete(pixels)
				got := light_at(t, f, f.renderer.main.targets.display, WIDTH / 2, HEIGHT / 2)
				if i == 0 {seen[k] = got; continue}
				testing.expectf(t, linalg.length(got - seen[k]) < (0.01 if tint == 0 else 0.1) * linalg.length(seen[k]), "a blend of %v at %v m, the surface at 6: %v, an opaque card %v", tint, y, got, seen[k])
				// What the water takes of its background is taken apart from the first blend under it on.
				testing.expect_value(t, f.renderer.main.targets.glass_wet, k > 0 || tint > 0)
			}
		}
	}
	testing.expectf(t, seen[1].r > 1.5 * seen[2].r && seen[2].g > seen[2].r, "the deeper one is dimmer and bluer: %v", seen)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// The view into a dry room under the sea loses only the water over its roof,
// with a window there or a mere opening.
@(test)
a_sunken_dry_room_is_as_clear_through_its_window_as_through_an_opening :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f, indirect = false) {return}
	defer gpu_fixture_destroy(f)
	w := &f.world
	sea, room := core.create(&w.entities), core.create(&w.entities)
	core.add(&w.fluids, sea, phys.FLUID_DEFAULT)
	core.add(&w.volumes, sea, volume.plane())
	core.add(&w.transforms, sea, core.Transform{{0, 8, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
	core.add(&w.waters, sea, Water{attenuation_color = {0.3, 0.6, 0.8}, attenuation_distance = 4})
	camera := gpu.Camera{position = {0, 12, 0}, forward = {0, -1, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 40, exposure = gpu.UNIT_EXPOSURE}
	floor := gpu.Instance_Desc{object_id = 23, mesh = f.cube, tint = {0.9, 0.9, 0.9}, transform = mm.transform_matrix({{0, 1, 0}, mm.QUAT_IDENTITY, {3, 0.2, 3}})}
	light := Frame_Light{sky = {1, 1, 1}}
	at_centre :: proc(t: ^testing.T, f: ^Gpu_Fixture, light: Frame_Light, shown: []gpu.Instance_Desc, camera: gpu.Camera) -> (seen: [3]f32, ok: bool) {
		pixels := water_frame(t, f, light, shown, camera = camera) or_return
		delete(pixels)
		return light_at(t, f, f.renderer.main.targets.display, WIDTH / 2, HEIGHT / 2), true
	}
	wet, ok := at_centre(t, f, light, {floor}, camera)
	if !ok {return}
	core.add(&w.fluids, room, phys.Fluid{density = 0, priority = 8})
	core.add(&w.volumes, room, volume.box({2, 3, 2})) // y 1 to 7: a metre of water over it
	core.add(&w.transforms, room, core.Transform{{0, 4, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
	open, opened := at_centre(t, f, light, {floor}, camera)
	window, made := pane_of(f, 1, {0, 7.03, 0}, 3.6)
	if !opened || !testing.expect(t, made) {return}
	glazed, seen := at_centre(t, f, light, {floor, window}, camera)
	if !seen {return}
	testing.expectf(t, open.r > 1.5 * wet.r, "the dry way takes nothing: %v, all of it wet %v", open, wet)
	for channel in 0 ..< 3 {
		testing.expectf(t, abs(glazed[channel] - open[channel]) < 0.03 * open[channel], "through the window %v, through the opening %v", glazed, open)
	}
	testing.expect_value(t, rhi.device_validation_errors(f.device), 0)
}

// A frame without water makes no textures of the ripples and records no pass for them: the water costs
// nothing where there is none.
@(test)
a_frame_without_water_makes_nothing_of_the_ripples :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f, indirect = false) {return}
	defer gpu_fixture_destroy(f)
	pixels, ok := water_frame(t, f)
	if !ok {return}
	delete(pixels)
	testing.expectf(t, f.state.ocean_textures.ripples == 0 && f.state.ocean_textures.ripples_corner == 0 && !f.state.ripple_textures, "the ripples of a frame without water: textures %v and %v", f.state.ocean_textures.ripples, f.state.ocean_textures.ripples_corner)
}

// A lake is a box drawn within its walls, and water along a path a ribbon
// along it: each changes the floor where its fluid is and leaves it as it was
// away from it. Probe lighting is off because the added surfaces also change
// the indirect light reaching dry pixels.
@(test)
a_lake_and_a_river_draw_where_their_fluids_are :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f, indirect = false) {return}
	defer gpu_fixture_destroy(f)
	dry, dry_ok := water_frame(t, f)
	if !dry_ok {return}
	defer delete(dry)
	w := &f.world
	lake := core.create(&w.entities)
	core.add(&w.fluids, lake, phys.FLUID_DEFAULT)
	// An L 1 m deep whose notch is the square from -3 to -1 on x and from 0 to 2 on z.
	core.add(&w.volumes, lake, volume.outline(1))
	core.add(&w.splines, lake, volume.Spline{count = 6, points = {0 = {position = {-2, 0, -2}}, 1 = {position = {2, 0, -2}}, 2 = {position = {2, 0, 0}}, 3 = {position = {0, 0, 0}}, 4 = {position = {0, 0, 2}}, 5 = {position = {-2, 0, 2}}}})
	core.add(&w.transforms, lake, core.Transform{{-3, 0.25, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
	// A Spline with a Fluid: a bend 1.5 m wide and 0.4 m deep, flowing at 1 m/s, its surface over the floor.
	river := core.create(&w.entities)
	core.add(&w.fluids, river, phys.FLUID_DEFAULT)
	core.add(&w.splines, river, volume.Spline{count = 3, points = {0 = {position = {3, 0.3, 3}, width = 1.5, height = 0.4, speed = 1}, 1 = {position = {4, 0.3, 0}, width = 1.5, height = 0.4, speed = 1}, 2 = {position = {3, 0.3, -3}, width = 1.5, height = 0.4, speed = 1}}})
	wet, wet_ok := water_frame(t, f)
	testing.expect_value(t, w.state.world.fluid_count, 2)
	if !wet_ok {return}
	defer delete(wet)
	Case :: struct {name: string, at: [2]f32, water: bool}
	for c in ([]Case{
		{"in the lake", {-4, -1}, true},
		{"in the notch of the lake", {-2, 1}, false},

		{"on the river", {4, 0}, true},
		{"beside the lake", {-3, 4}, false},
		{"between the lake and the river", {0.5, 0}, false},
		{"inside the bend of the river", {1.5, 0}, false},
	}) {
		x, y := on_image(c.at)
		testing.expectf(t, differs(pixel_at(dry, x, y), pixel_at(wet, x, y)) == c.water, "%s: %v without water, %v with it", c.name, pixel_at(dry, x, y), pixel_at(wet, x, y))
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation reported %d errors; last: %s", rhi.device_validation_errors(f.device), rhi.device_validation_message(f.device))
}

// The linear light before the display transform in the nine pixels
// around a point. A reflection can be brighter than the display.
@(private = "file")
light_at :: proc(t: ^testing.T, f: ^Gpu_Fixture, texture: rhi.Texture, x, y: int) -> (light: [3]f32) {
	pixels := make([][4]f16, WIDTH * HEIGHT)
	defer delete(pixels)
	if !testing.expect(t, rhi.texture_read(f.device, texture, slice.to_bytes(pixels)), rhi.device_error(f.device)) {return}
	for dy in -1 ..= 1 {
		for dx in -1 ..= 1 {
			c := pixels[(y + dy) * WIDTH + x + dx]
			for i in 0 ..< 3 {light[i] += f32(c[i]) / 9}
		}
	}
	return
}

// What is under the water takes the light the water lets through on its way
// down: the light of a pillar at a depth, over that of the same pillar under
// water that takes nothing, is what the water takes of each color along the
// light under its surface and along the view, and the top of one out of the
// water keeps its light.
@(test)
the_water_takes_the_light_on_its_way_down :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	Pillar :: struct {at: [2]f32, top: f32}
	pillars := []Pillar{{{-3, -2}, 1.5}, {{3, -2}, 0.2}, {{3, 2.5}, 1}, {{-3, 2.5}, 2.6}}
	shown := make([]gpu.Instance_Desc, len(pillars), context.temp_allocator)
	for p, i in pillars {
		shown[i] = {object_id = u64(10 + i), mesh = f.cube, transform = mm.transform_matrix({{p.at.x, 0.5 * (p.top - 1), p.at.y}, mm.QUAT_IDENTITY, {1.6, p.top + 1, 1.6}}), tint = {0.5, 0.5, 0.5}}
	}
	w := &f.world
	lake := core.create(&w.entities)
	core.add(&w.fluids, lake, phys.FLUID_DEFAULT)
	core.add(&w.volumes, lake, volume.box({5, 1.5, 5}))
	core.add(&w.transforms, lake, core.Transform{{0, 0.5, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
	SURFACE :: f32(2)
	look := Water{attenuation_color = {0.3, 0.7, 0.75}, attenuation_distance = 4}
	clear := look
	clear.attenuation_distance = 0
	taken := absorption(look)
	Case :: struct {name: string, sun: [3]f32, pillar: int, out: bool}
	cases := []Case{
		{"half a metre under a high sun", {0.1, 1, 0.05}, 0, false},
		{"almost two metres under a high sun", {0.1, 1, 0.05}, 1, false},
		{"a metre under a lower sun", {0.8, 0.8, 0.3}, 2, false},
		{"out of the water under a lower sun", {0.8, 0.8, 0.3}, 3, true},
	}
	for c in cases {
		light := Frame_Light{sun = c.sun}
		p := pillars[c.pillar]
		x, y := on_image(p.at, p.top)
		// Subtract two albedos of the same pillar. The sun's reflection
		// on the waves never enters the water and cancels in the difference.
		seen, lit: [2][3]f32
		for water, i in ([2]Water{look, clear}) {
			core.add(&w.waters, lake, water)
			for tint, j in ([2]f32{0.5, 0.1}) {
				shown[c.pillar].tint = {tint, tint, tint}
				pixels, ok := water_frame(t, f, light, shown)
				if !ok {return}
				delete(pixels)
				sign := f32(1) if j == 0 else f32(-1)
				v := &f.renderer.main.targets
				lit[i] += sign * light_at(t, f, v.scene_copy, x, y)
				seen[i] += sign * light_at(t, f, v.display, x, y)
			}
			shown[c.pillar].tint = {0.5, 0.5, 0.5}
		}
		down := [3]f32{1, 1, 1}
		expected := [3]f32{1, 1, 1}
		if !c.out {
			depth := SURFACE - p.top
			sun := linalg.normalize(c.sun)
			// Under the surface the light of the sun and the view go as the surface bends them.
			sun_under := math.sqrt(1 - (1 - sun.y * sun.y) / (WATER_IOR * WATER_IOR))
			eye := [3]f32{p.at.x, 14 - p.top, p.at.y}
			seen := eye.y / linalg.length(eye)
			view_under := math.sqrt(1 - (1 - seen * seen) / (WATER_IOR * WATER_IOR))
			for &e, i in expected {
				down[i] = math.exp(-taken[i] * depth / sun_under)
				e = down[i] * math.exp(-taken[i] * depth / view_under)
			}
		}
		for i in 0 ..< 3 {
			testing.expectf(t, lit[1][i] > 0.1 && abs(lit[0][i] / lit[1][i] - down[i]) < 0.02 * down[i], "%s: sunlight %v, expected %v", c.name, lit[0] / lit[1], down)
			testing.expectf(t, seen[1][i] > 0.1 && abs(seen[0][i] / seen[1][i] - expected[i]) < 0.05 * expected[i], "%s: round trip %v, expected %v", c.name, seen[0] / seen[1], expected)
		}
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation reported %d errors; last: %s", rhi.device_validation_errors(f.device), rhi.device_validation_message(f.device))
}

// A lamp one metre above a surface two metres under water illuminates the
// surface through one metre. Only the return path crosses all two metres.
@(test)
a_lamp_under_water_loses_only_its_own_path :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f, indirect = false) {return}
	defer gpu_fixture_destroy(f)
	w := &f.world
	sea := core.create(&w.entities)
	core.add(&w.fluids, sea, phys.FLUID_DEFAULT)
	core.add(&w.volumes, sea, volume.plane())
	core.add(&w.transforms, sea, core.Transform{{0, 3, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
	top := gpu.Instance_Desc{object_id = 19, mesh = f.cube, transform = mm.transform_matrix({{0, 0.5, 0}, mm.QUAT_IDENTITY, {6, 1, 6}}), tint = {0.5, 0.5, 0.5}}
	look := Water{attenuation_color = {0.4, 0.72, 0.83}, attenuation_distance = 4}
	loss := absorption(look)
	for shadowless in ([]bool{false, true}) {
		testing.expect(t, gpu.scene_light_update(&f.renderer, 0, {position = {0, 2, 0}, color = {1, 1, 1}, intensity = 0.85 * math.PI, range = 10, radius = 0.05, shadowless = shadowless}))
		measured: [2][3]f32
		for &value, i in measured {
			material := look
			if i == 0 {material.attenuation_distance = 0}
			core.add(&w.waters, sea, material)
			pixels, ok := water_frame(t, f, {}, {top})
			if !ok {return}
			defer delete(pixels)
			value = light_at(t, f, f.renderer.main.targets.display, WIDTH / 2, HEIGHT / 2)
		}
		for c, i in loss {
			expected := math.exp(-3 * c)
			testing.expectf(t, abs(measured[1][i] / measured[0][i] - expected) < 0.035, "shadowless %v, channel %d: %v through water, expected %f", shadowless, i, measured[1] / measured[0], expected)
		}
	}
	testing.expect_value(t, rhi.device_validation_errors(f.device), 0)
}

// Read the atlas itself. A display filter over the camera cannot change
// the light held by probes below the sea.
@(test)
underwater_probes_receive_the_sky_through_the_water :: proc(t: ^testing.T) {
	for wet in ([]bool{false, true}) {
		f := new(Gpu_Fixture)
		defer free(f)
		if !gpu_fixture_init(t, f) {return}
		defer gpu_fixture_destroy(f)
		w := &f.world
		sea := core.create(&w.entities)
		core.add(&w.fluids, sea, phys.FLUID_DEFAULT)
		core.add(&w.volumes, sea, volume.plane())
		core.add(&w.transforms, sea, core.Transform{{0, 60, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
		material := Water{attenuation_color = {0.3, 0.65, 1}}
		if wet {material.attenuation_distance = 16}
		core.add(&w.waters, sea, material)
		pixels, ok := water_frame(t, f, {sky = {1, 1, 1}})
		if !ok {return}
		delete(pixels)
		texture := f.renderer.ddgi.irradiance
		desc := rhi.texture_desc(f.device, texture)
		atlas := make([][4]f16, int(desc.width * desc.height))
		defer delete(atlas)
		if !testing.expect(t, rhi.texture_read(f.device, texture, slice.to_bytes(atlas))) {return}
		light: [3]f64
		for v in atlas {
			for i in 0 ..< 3 {light[i] += math.pow(f64(v[i]), 5)}
		}
		testing.expect(t, light.b > 0)
		if wet {
			testing.expectf(t, light.r < light.g && light.g < 0.9 * light.b, "wet probes: %v", light)
		} else {
			testing.expectf(t, abs(light.r - light.b) < 0.01 * light.b, "clear probes: %v", light)
		}
		testing.expect_value(t, rhi.device_validation_errors(f.device), 0)
	}
}

// At grazing incidence the reflected ray stays in the air. The same sky
// lights probes just below the surface through very different RGB losses.
@(test)
the_open_water_reflects_the_sky_on_the_air_side :: proc(t: ^testing.T) {
	for mode in ([]gpu.Trace_Mode{.Auto, .Software}) {
		if mode == .Software && !gpu.SOFTWARE_TRACER {continue}
		f := new(Gpu_Fixture)
		defer free(f)
		if !gpu_fixture_init(t, f, trace = mode) {return}
		defer gpu_fixture_destroy(f)
		w := &f.world
		sea := core.create(&w.entities)
		core.add(&w.fluids, sea, phys.FLUID_DEFAULT)
		core.add(&w.volumes, sea, volume.plane())
		core.add(&w.transforms, sea, core.Transform{{0, 60, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
		core.add(&w.waters, sea, Water{attenuation_color = {0.0001, 0.25, 0.93}, attenuation_distance = 0.25})
		camera := gpu.Camera{position = {0, 60.35, 0}, forward = {0, -0.09, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = gpu.UNIT_EXPOSURE}
		pixels, ok := water_frame(t, f, {sky = {1, 1, 1}}, camera = camera)
		if !ok {return}
		delete(pixels)
		light := light_at(t, f, f.renderer.main.targets.display, WIDTH / 2, HEIGHT / 2)
		testing.expectf(t, light.r > 0.1 && abs(light.r - light.b) < 0.05 * light.b, "%v, sky reflection %v", mode, light)
		// F0, before the view angle and the reflection of the sky.
		surface := f.renderer.main.targets.points[0]
		COLUMNS, ROWS :: (WIDTH + 1) / 2, (HEIGHT + 1) / 2
		texels := make([][4]u32, COLUMNS * ROWS, context.temp_allocator)
		if !testing.expect(t, rhi.texture_read(f.device, surface, slice.to_bytes(texels)),
			rhi.device_error(f.device)) {return}
		specular := texels[ROWS / 2 * COLUMNS + COLUMNS / 2].y
		r := (WATER_IOR - 1) / (WATER_IOR + 1)
		f0 := mm.rgba8_to_linear(specular).rgb
		for channel in f0 {
			testing.expectf(t, abs(channel - r*r) < 0.002, "%v water F0 %v, expected %v", mode, f0, r*r)
		}
		// A broad reflection still follows the slopes of the surface.
		program := erender.program_find(&f.assets, SURFACE_PROGRAM, .Surface)
		if !testing.expect(t, program != nil) {return}
		detail := erender.program_parameter(program, "detail")
		if !testing.expect(t, detail != nil) {return}
		row, made := default_material(&f.assets, Water{roughness = 0.38, opacity = 0.96}, "")
		if !testing.expect(t, made) {return}
		desc := host.assets_material_values(&f.assets, row)
		testing.expect_value(t, gpu.program_parameter_get(&desc.custom_params, detail)[0], f64(1))
		testing.expect_value(t, rhi.device_validation_errors(f.device), 0)
	}
}

// Under the water light comes around as well as down: what the water scatters
// of the sun lights a floor in the shadow of a raft, which the light of the
// sun alone would leave black (nothing bounces, the sky is black), and keeps
// it darker than the floor in the sun.
@(test)
the_water_lights_what_lies_in_shadow_under_it :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f, indirect = false) {return}
	defer gpu_fixture_destroy(f)
	w := &f.world
	lake := core.create(&w.entities)
	core.add(&w.fluids, lake, phys.FLUID_DEFAULT)
	// Its surface 4 m over the floor.
	core.add(&w.volumes, lake, volume.box({16, 6, 16}))
	core.add(&w.transforms, lake, core.Transform{{0, 1, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
	core.add(&w.waters, lake, WATER_DEFAULT)
	// A pale floor, part of it in the shadow of a raft on the surface, under a sun 45 degrees high.
	shown := []gpu.Instance_Desc{
		{object_id = 10, mesh = f.cube, transform = mm.transform_matrix({{0, 0.05, 0}, mm.QUAT_IDENTITY, {14, 0.1, 14}}), tint = {0.8, 0.8, 0.8}},
		{object_id = 11, mesh = f.cube, transform = mm.transform_matrix({{-1, 4.2, 0}, mm.QUAT_IDENTITY, {3, 0.2, 6}}), tint = {0.05, 0.05, 0.05}},
	}
	pixels, ok := water_frame(t, f, {sun = {1, 1, 0}}, shown)
	if !ok {return}
	defer delete(pixels)
	sx, sy := on_image({-4, 0}, 0.1)
	lx, ly := on_image({3, 0}, 0.1)
	shade, lit := pixel_at(pixels, sx, sy), pixel_at(pixels, lx, ly)
	testing.expectf(t, shade.g > 20 && shade.b > 20, "the floor in the shadow of the raft takes what the water scatters: %v", shade)
	testing.expectf(t, lit.g > shade.g + 20, "and stays darker than the floor in the sun: %v and %v", shade, lit)
	// Before the camera path through the water, the floor in shadow receives
	// no red from a water that absorbs every red photon it stops.
	look := WATER_DEFAULT
	look.scatter_color.r = 0
	core.add(&w.waters, lake, look)
	absorbing, read := water_frame(t, f, {sun = {1, 1, 0}}, shown)
	if !read {return}
	defer delete(absorbing)
	down := light_at(t, f, f.renderer.main.targets.scene_copy, sx, sy)
	testing.expectf(t, down.b > 0 && down.r < 0.01 * down.b, "only scattered channels reach the shadow: %v", down)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation reported %d errors; last: %s", rhi.device_validation_errors(f.device), rhi.device_validation_message(f.device))
}

// A view under the water meters the light down there: it settles at a lower
// exposure value than the same view in the air, looking at the same sky.
@(test)
a_view_under_the_water_exposes_for_the_light_down_there :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	w := &f.world
	lake := core.create(&w.entities)
	core.add(&w.fluids, lake, phys.FLUID_DEFAULT)
	// Its surface 10 m over the floor; the eye 8 m under it.
	core.add(&w.volumes, lake, volume.box({40, 12, 40}))
	core.add(&w.transforms, lake, core.Transform{{0, 4, 0}, mm.QUAT_IDENTITY, {1, 1, 1}})
	core.add(&w.waters, lake, WATER_DEFAULT)
	settled :: proc(t: ^testing.T, f: ^Gpu_Fixture) -> f32 {
		camera := gpu.Camera{position = {0, 2, 0}, forward = {0, 0.6, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100}
		view := core.View{position = camera.position, rotation = mm.quat_between({0, 0, -1}, linalg.normalize(camera.forward)), fov = mm.PI / 3, near = camera.near, far = camera.far, size = {WIDTH, HEIGHT}}
		for frame in 0 ..< 6 {
			clear(&f.app.extras.instances)
			core.queue_clear(&f.media.queue)
			test_world_settle(&f.world)
			phys.test_step(&f.world.physics, &f.host, 0)
			waters_render(f, view)
			if frame == 0 {gpu.renderer_pipelines_wait(&f.renderer)}
			host.assets_commit(&f.assets)
			instances := make([dynamic]gpu.Instance_Desc, context.temp_allocator)
			append(&instances, gpu.Instance_Desc{object_id = 1, mesh = f.cube, transform = mm.transform_matrix({{0, -0.5, 0}, mm.QUAT_IDENTITY, {40, 1, 40}}), tint = {0.5, 0.5, 0.5}})
			append(&instances, ..f.app.extras.instances[:])
			gpu.scene_set_environment(&f.renderer, {direction = {0.2, 1, 0.1}, color = {1, 1, 1}, illuminance = 100000, enabled = true, indirect = 1, scattering = 1}, {sky = {3000, 4000, 5000}})
			testing.expect(t, gpu.scene_update(&f.renderer, 0, instances[:], true), f.renderer.error)
			testing.expect(t, gpu.renderer_frame(&f.renderer, {camera = camera}), f.renderer.error)
		}
		rhi.device_wait_idle(f.device)
		state: [1]gpu.Gpu_Exposure
		testing.expect(t, rhi.buffer_read_slice(f.device, f.renderer.main.exposure, 0, state[:]))
		return state[0].ev100
	}
	under := settled(t, f)
	testing.expect(t, f.state.pipelines.mips != 0, "the underwater view filters its caustic planes")
	for handle in f.state.ocean_textures.caustics {
		if !testing.expect(t, handle != 0) {return}
		levels := rhi.texture_desc(f.device, f.renderer.textures.textures[handle - 1]).mip_levels
		testing.expect(t, levels > 0 && CAUSTIC_TEXELS >> (levels - 1) == 1)
	}
	// As much where its map says what it takes, in a water clear by itself.
	taken := absorption(WATER_DEFAULT)
	texels := [4][4]f32{0 ..< 4 = {taken.r, taken.g, taken.b, 1}}
	core.add(&w.waters, lake, Water{scatter_color = WATER_DEFAULT.scatter_color, sun_scale = 1, ambient_scale = 1, loss_map = map_texture(t, f, texels[:], 2, true), map_bounds = {-40, -40, 80, 80}})
	mapped := settled(t, f)
	testing.expect(t, f.state.pipelines.mips == 0, "no filter without a pattern")
	core.remove(&w.fluids, lake)
	dry := settled(t, f)
	testing.expectf(t, abs(mapped - under) < 0.1, "by its map at EV100 %v, not %v", mapped, under)
	testing.expectf(t, under < dry - 0.5, "8 m under the water it exposes at EV100 %v, under the %v of the air", under, dry)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation reported %d errors; last: %s", rhi.device_validation_errors(f.device), rhi.device_validation_message(f.device))
}

// Texels of the levels 1 to 8 of a map of the ocean, and one for alignment.
@(private = "file")
OCEAN_CHAIN :: (OCEAN_GRID - 1) / 3 + 1

// Every level of every map of the ocean, read back from their textures: every level 0, then the levels 1 to 8
// of each map ([cascade][map][level][row][column]), RGBA16F texels as two words each.
@(private = "file")
ocean_map_words :: proc(t: ^testing.T, f: ^Gpu_Fixture) -> (words: []u32, ok: bool) {
	words = make([]u32, 2 * OCEAN_TEXTURES * (OCEAN_GRID + OCEAN_CHAIN), context.temp_allocator)
	for handle, i in f.state.ocean.shared.maps {
		chain := f.renderer.textures.textures[handle - 1]
		if !testing.expect_value(t, rhi.texture_desc(f.device, chain).mip_levels, u32(OCEAN_LEVELS)) {return}
		first := OCEAN_TEXTURES * OCEAN_GRID + i * OCEAN_CHAIN
		for level in 0 ..< OCEAN_LEVELS {
			side := u32(phys.SPECTRUM_SIZE) >> uint(level)
			at := i * OCEAN_GRID if level == 0 else first
			if level > 0 {first += int(side * side)}
			small := rhi.texture_create(f.device, {width = side, height = side, format = .RGBA16_Float, usage = {.Sampled}, name = "ocean level"})
			if !testing.expect(t, small != 0) {return}
			defer rhi.texture_destroy(f.device, small)
			cmd := rhi.immediate_begin(f.device)
			rhi.cmd_copy_texture(cmd, chain, small, u32(level), 0)
			if !testing.expect(t, rhi.immediate_end(f.device, cmd), rhi.device_error(f.device)) {return}
			if !testing.expect(t, rhi.texture_read(f.device, small, mem.slice_to_bytes(words[2 * at:][:2 * side * side])), rhi.device_error(f.device)) {return}
		}
	}
	return words, true
}

// The maps of the spectral ocean on the GPU are the sums of the modes of the physics: at texels of each cascade,
// A and B (the eight fields of Tessendorf eq. 36, 37 and 44 with lambda) equal the discrete Fourier sum of the
// modes phys.spectrum_mode makes, to the precision of the halves the maps keep.
@(test)
the_maps_of_the_ocean_are_the_sums_of_its_modes :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f, indirect = false) {return}
	defer gpu_fixture_destroy(f)
	first, first_ok := water_frame(t, f)
	if !first_ok {return}
	delete(first)
	s := phys.Fluid_Spectrum{wind = {11, 4}, amplitude = 1, fetch = 5e4, peak_enhancement = 3.3, cutoff = 0.02, repeat = 200, choppiness = 0.8, seed = 7}
	s.sigma = phys.spectrum_measure(&s)
	if !testing.expect(t, phys.test_fluid_create(&f.world.physics, {shape = .Plane, density = 1025, waves = {model = .Fourier, spectrum = s}})) {return}
	camera := gpu.Camera{position = {0, 14, 0.01}, forward = {0, -1, -0.001}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = gpu.UNIT_EXPOSURE}
	if !ocean_frames(t, f, camera, 4) {return}
	rhi.device_wait_idle(f.device)
	testing.expect(t, f.state.ocean_ready && f.state.ocean.drawn)
	// A program that does not compile draws as the default material, white, without another sign.
	testing.expect(t, gpu.program_named(&f.renderer, OCEAN_PROGRAM) != nil, "the program Water_Ocean compiles")
	words, ok := ocean_map_words(t, f)
	if !ok {return}
	half :: proc(bits: u32) -> f64 {return f64(transmute(f16)u16(bits))}
	turn := f.state.ocean.time / f64(s.repeat)
	turn -= math.floor(turn)
	sides := phys.SPECTRUM_SIDES
	N :: phys.SPECTRUM_SIZE
	for c in 0 ..< phys.SPECTRUM_CASCADES {
		modes := make([]phys.Spectrum_Mode, N * N, context.temp_allocator)
		for j in 0 ..< N {
			for i in 0 ..< N {
				n, m := phys.spectrum_index(i, N), phys.spectrum_index(j, N)
				if n == -N / 2 || m == -N / 2 {continue}
				modes[j * N + i] = phys.spectrum_mode(&s, c, n, m)
			}
		}
		for texel in ([?][2]int{{0, 0}, {17, 200}, {128, 64}, {255, 3}}) {
			x, z := f64(texel.x) * f64(sides[c]) / N, f64(texel.y) * f64(sides[c]) / N
			want: [8]f64
			for mode in modes {
				kx, kz := f64(mode.k.x), f64(mode.k.y)
				k := math.sqrt(kx * kx + kz * kz)
				if k == 0 {continue}
				p := phys.spectrum_phase(mode.q, turn)
				e := complex(math.cos(p), math.sin(p))
				h := (complex(f64(mode.h0.x), f64(mode.h0.y)) * e + complex(f64(mode.h0_minus.x), f64(mode.h0_minus.y)) * conj(e)) * complex(math.sqrt(f64(s.amplitude)), 0)
				w := h * complex(math.cos(kx * x + kz * z), math.sin(kx * x + kz * z))
				// i w and -i w: their real parts.
				iw, miw := -imag(w), imag(w)
				l := f64(s.choppiness)
				// D = +i k^ h~ (physics.spectrum_packed): its derivatives -(k k / |k|) h~.
				want += {l * kx / k * iw, real(w), l * kz / k * iw, -l * kx * kz / k * real(w), kx * iw, kz * iw, -l * kx * kx / k * real(w), -l * kz * kz / k * real(w)}
			}
			first := (c * OCEAN_MAPS) * OCEAN_GRID + texel.y * N + texel.x
			a, b := words[2 * first:][:2], words[2 * (first + OCEAN_GRID):][:2]
			got := [8]f64{half(a[0] & 0xffff), half(a[0] >> 16), half(a[1] & 0xffff), half(b[0] >> 16), half(b[0] & 0xffff), half(a[1] >> 16), half(b[1] & 0xffff), half(b[1] >> 16)}
			moments := words[2 * (first + 2 * OCEAN_GRID):][:2]
			power := f64(f.state.ocean.slopes[c] * s.amplitude)
			testing.expect(t, abs(half(moments[1] >> 16) - power) < 1e-7 + 1e-3 * power)
			second := [3]f64{half(moments[0] & 0xffff), half(moments[0] >> 16), half(moments[1] & 0xffff)}
			for v, i in ([3]f64{want[4] * want[4], want[5] * want[5], want[4] * want[5]}) {
				testing.expectf(t, abs(second[i] - v) <= 2e-7 + 3e-3 * abs(v), "cascade %v texel %v moment %v: got %v, want %v", c, texel, i, second[i], v)
			}
			scale: f64 = 1e-4
			for v in want {scale = max(scale, abs(v))}
			for v, i in want {
				testing.expectf(t, abs(got[i] - v) <= 2e-3 * scale + 1e-3 * abs(v), "cascade %v texel %v map value %v: got %v, want %v", c, texel, i, got[i], v)
			}
		}
	}
	// Each level of a map is the average of the 2 x 2 texels under it (water_ocean_mips.comp); the last
	// holds the whole band's mean. Only the second moments survive it.
	unpack :: proc(words: []u32, at: int) -> [4]f64 {
		half :: proc(bits: u32) -> f64 {return f64(transmute(f16)u16(bits))}
		a := words[2 * at:][:2]
		return {half(a[0] & 0xffff), half(a[0] >> 16), half(a[1] & 0xffff), half(a[1] >> 16)}
	}
	level_first :: proc(c, m, level: int) -> int {
		if level == 0 {return (c * OCEAN_MAPS + m) * OCEAN_GRID}
		first := OCEAN_TEXTURES * OCEAN_GRID + (c * OCEAN_MAPS + m) * OCEAN_CHAIN
		for j in 1 ..< level {first += (N >> uint(j)) * (N >> uint(j))}
		return first
	}
	for c in 0 ..< phys.SPECTRUM_CASCADES {
		for m in 0 ..< OCEAN_MAPS {
			for level in 1 ..< OCEAN_LEVELS {
				side, below := N >> uint(level), N >> uint(level - 1)
				texel := [2]int{(5 * level) % side, (3 * level + 1) % side}
				sum, most: [4]f64
				for k in 0 ..< 4 {
					term := unpack(words, level_first(c, m, level - 1) + (2 * texel.y + k / 2) * below + 2 * texel.x + k % 2)
					sum += term
					for v, i in term {most[i] = max(most[i], abs(v))}
				}
				got := unpack(words, level_first(c, m, level) + texel.y * side + texel.x)
				for v, i in sum * 0.25 {
					testing.expectf(t, abs(got[i] - v) <= 2e-3 * max(most[i], 1e-2), "cascade %v map %v level %v value %v: got %v, want %v", c, m, level, i, got[i], v)
				}
			}
			last := unpack(words, level_first(c, m, OCEAN_LEVELS - 1))
			if m < 2 {
				for v in last {testing.expectf(t, abs(v) < 1e-2, "cascade %v map %v: mean %v", c, m, v)}
			} else {
				squares: [3]f64
				for i in 0 ..< OCEAN_GRID {
					x, z := unpack(words, level_first(c, 1, 0) + i).x, unpack(words, level_first(c, 0, 0) + i).w
					squares += {x * x, z * z, x * z}
				}
				for v, i in squares / OCEAN_GRID {
					testing.expectf(t, abs(last[i] - v) < 2e-7 + 3e-3 * max(abs(v), last.x + last.y), "cascade %v moment %v: got %v, want mean %v", c, i, last[i], v)
				}
			}
		}
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation reported %d errors; last: %s", rhi.device_validation_errors(f.device), rhi.device_validation_message(f.device))
}

// The ocean of a spectrum after frames that advance the clock, read back: the least Jacobian of the whole map
// x -> x + lambda D at places of the world (every cascade summed there, from the maps) and the most foam its grid
// keeps (water_ocean_foam.comp).
@(private = "file")
ocean_storm :: proc(t: ^testing.T, f: ^Gpu_Fixture, s: phys.Fluid_Spectrum, frames: int) -> (combined, foam: f32, ok: bool) {
	s := s
	s.sigma = phys.spectrum_measure(&s)
	if !testing.expect(t, phys.test_fluid_create(&f.world.physics, {shape = .Plane, density = 1025, waves = {model = .Fourier, spectrum = s}})) {return}
	Read :: struct {world: u64, asked: bool}
	read: Read
	_, _, grid := ocean_buffers()
	record :: proc(pass: ^erender.Pass, user: rawptr) {
		r := cast(^Read)user
		_, _, grid := ocean_buffers()
		r.world = pass.world
		r.asked = erender.pass_readback(pass, grid, 0, {name = "test ocean foam", size = grid.size})
	}
	camera := gpu.Camera{position = {0, 14, 0.01}, forward = {0, -1, -0.001}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = gpu.UNIT_EXPOSURE}
	view := core.View{position = camera.position, rotation = mm.quat_between({0, 0, -1}, camera.forward), fov = mm.PI / 3, near = camera.near, far = camera.far, size = {WIDTH, HEIGHT}}
	for _ in 0 ..< frames {
		f.app.seconds += 1.0 / 30
		clear(&f.app.extras.instances)
		core.queue_clear(&f.media.queue)
		phys.test_step(&f.world.physics, &f.host, 0)
		waters_render(f, view)
		erender.frame_node(&f.renderer,{stage=.Geometry,name="record",record=record,user=rawptr(&read)})
		host.assets_commit(&f.assets)
		instances := make([dynamic]gpu.Instance_Desc, context.temp_allocator)
		append(&instances, ..f.app.extras.instances[:])
		testing.expect(t, gpu.scene_update(&f.renderer, 0, instances[:], true), f.renderer.error)
		testing.expect(t, gpu.renderer_frame(&f.renderer, {camera = camera}), f.renderer.error)
	}
	rhi.device_wait_idle(f.device)
	if !testing.expect(t, read.asked) {return}
	words, words_ok := ocean_map_words(t, f)
	if !words_ok {return}
	half :: proc(bits: u32) -> f32 {return f32(transmute(f16)u16(bits))}
	sides := phys.SPECTRUM_SIDES
	combined = max(f32)
	for z in 0 ..< 256 {
		for x in 0 ..< 256 {
			sum: [3]f32 // lambda dDx/dx, lambda dDz/dz, lambda dDx/dz
			for c in 0 ..< phys.SPECTRUM_CASCADES {
				u := (f32(x) * 0.37 / sides[c]) * f32(phys.SPECTRUM_SIZE)
				v := (f32(z) * 0.41 / sides[c]) * f32(phys.SPECTRUM_SIZE)
				texel := (int(v) % phys.SPECTRUM_SIZE) * phys.SPECTRUM_SIZE + int(u) % phys.SPECTRUM_SIZE
				b := words[2 * ((c * OCEAN_MAPS + 1) * OCEAN_GRID + texel):][:2]
				sum += {half(b[1] & 0xffff), half(b[1] >> 16), half(b[0] >> 16)}
			}
			combined = min(combined, (1 + sum[0]) * (1 + sum[1]) - sum[2] * sum[2])
		}
	}
	kept, _, kept_ok := gpu.readback(&f.renderer, read.world, "test ocean foam")
	if !testing.expect(t, kept_ok && len(kept) == int(grid.size)) {return}
	for v in ([^]f32)(raw_data(kept))[:len(kept) / 4] {foam = max(foam, v)}
	return combined, foam, true
}

// A storm folds the crests of its sea (the Jacobian of the whole map under 0, Tessendorf eq. 45) and foam
// gathers where it is under the foam_bias of WATER_DEFAULT; a calm sea folds nowhere and makes none.
@(test)
a_storm_folds_its_crests_into_foam_and_a_calm_sea_makes_none :: proc(t: ^testing.T) {
	for c in ([]struct {name: string, s: phys.Fluid_Spectrum, folds: bool}{
		{"storm", {wind = {32, 0}, amplitude = 1, fetch = 1.5e5, peak_enhancement = 3.3, cutoff = 0.02, repeat = 200, choppiness = 2, seed = 3}, true}, // that of raft_storm_study
		{"calm", {wind = {5, 0}, amplitude = 1, fetch = 5e4, peak_enhancement = 3.3, cutoff = 0.02, repeat = 200, choppiness = 0.5, seed = 3}, false},
	}) {
		f := new(Gpu_Fixture)
		defer free(f)
		if !gpu_fixture_init(t, f, indirect = false) {return}
		defer gpu_fixture_destroy(f)
		first, first_ok := water_frame(t, f)
		if !first_ok {return}
		delete(first)
		combined, foam, ok := ocean_storm(t, f, c.s, 30)
		if !ok {return}
		if c.folds {
			testing.expectf(t, combined < 0 && foam > 0.2, "%s: least Jacobian of the whole map %v, most foam %v", c.name, combined, foam)
		} else {
			testing.expectf(t, combined > WATER_DEFAULT.foam_bias && foam == 0, "%s: least Jacobian of the whole map %v, most foam %v", c.name, combined, foam)
		}
		testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation reported %d errors; last: %s", rhi.device_validation_errors(f.device), rhi.device_validation_message(f.device))
	}
}

@(private = "file")
SURFACE_POINTS :: 32

@(private = "file")
Surface_Run :: struct {
	state:    ^Water_Gpu,
	body:     int, // of the frame: the plane under test
	pipeline: erender.Pipeline,
	points:   [SURFACE_POINTS][2]f32,
	world:    u64,
	asked:    bool,
}

// water_surface_at of the body under test over the points (testdata/water_surface_test.comp), on the terms of
// the frame from the origin of the world, with the maps of the ocean where it is one.
@(private = "file")
surface_run_record :: proc(pass: ^erender.Pass, user: rawptr) {
	run := cast(^Surface_Run)user
	if run.pipeline == 0 || run.body < 0 || run.body >= run.state.count {return}
	bodies := bodies_relative(run.state, {})
	body := bodies[run.body]
	results := erender.Buffer_Desc{name = "test surface", size = SURFACE_POINTS * size_of(f32)}
	params := [4]u32{SURFACE_POINTS, 0, 0, 0}
	erender.pass_pipeline(pass, run.pipeline)
	if !erender.pass_params(pass, &params, size_of(params)) || !erender.pass_upload(pass, 0, &body, size_of(body)) || !erender.pass_upload(pass, 1, &run.points, size_of(run.points)) {return}
	if bound, _ := erender.pass_buffer(pass, 2, results); !bound {return}
	erender.pass_dispatch(pass, 1)
	run.world = pass.world
	run.asked = erender.pass_readback(pass, results, 0, {name = "test surface", size = results.size})
}

// Frames of the water with a fluid, then the heights the GPU draws over the points.
@(private = "file")
surface_heights :: proc(t: ^testing.T, f: ^Gpu_Fixture, desc: phys.Fluid_Desc, run: ^Surface_Run) -> (heights: [SURFACE_POINTS]f32, ok: bool) {
	first, first_ok := water_frame(t, f)
	if !first_ok {return}
	delete(first)
	if !testing.expect(t, phys.test_fluid_create(&f.world.physics, desc)) {return}
	run.state, run.body = &f.state, 0
	for i in 0 ..< SURFACE_POINTS {run.points[i] = {f32(i % 8) * 6.3 - 21, f32(i / 8) * 9.7 - 17}}
	camera := gpu.Camera{position = {0, 14, 0.01}, forward = {0, -1, -0.001}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = gpu.UNIT_EXPOSURE}
	view := core.View{position = camera.position, rotation = mm.quat_between({0, 0, -1}, camera.forward), fov = mm.PI / 3, near = camera.near, far = camera.far, size = {WIDTH, HEIGHT}}
	for _ in 0 ..< 4 {
		clear(&f.app.extras.instances)
		core.queue_clear(&f.media.queue)
		phys.test_step(&f.world.physics, &f.host, 0)
		waters_render(f, view)
		run.pipeline = erender.stage_pipeline(&f.renderer, {stage = .Geometry, shader = "water_surface_test", name = "water surface test"})
		if run.pipeline == 0 {gpu.renderer_pipelines_wait(&f.renderer)}
		erender.frame_node(&f.renderer,{stage=.Geometry,name="surface run",record=surface_run_record,user=run})
		host.assets_commit(&f.assets)
		instances := make([dynamic]gpu.Instance_Desc, context.temp_allocator)
		append(&instances, ..f.app.extras.instances[:])
		testing.expect(t, gpu.scene_update(&f.renderer, 0, instances[:], true), f.renderer.error)
		testing.expect(t, gpu.renderer_frame(&f.renderer, {camera = camera}), f.renderer.error)
	}
	rhi.device_wait_idle(f.device)
	data, _, read := gpu.readback(&f.renderer, run.world, "test surface")
	if !testing.expect(t, run.asked && read && len(data) == SURFACE_POINTS * size_of(f32), "the heights come back") {return}
	copy(heights[:], ([^]f32)(raw_data(data))[:SURFACE_POINTS])
	return heights, true
}

@(private = "file")
LINE_RUNS :: 24

// water_line_test.comp Test_Params.
@(private = "file")
Line_Params :: struct {
	size, cells:                   [2]u32,
	eye:                           [2]f32,
	over, near, pitch, half, width: f32,
	run:                           u32,
}

@(private = "file")
Line_Run :: struct {
	state:    ^Water_Gpu,
	pipeline: erender.Pipeline,
	world:    u64,
	asked:    bool,
}

@(private = "file")
line_run_record :: proc(pass: ^erender.Pass, user: rawptr) {
	run := cast(^Line_Run)user
	if run.pipeline == 0 {return}
	body := bodies_relative(run.state, {})[0]
	results := erender.Buffer_Desc{name = "test line", size = 3 * LINE_RUNS * size_of(u32)}
	erender.pass_pipeline(pass, run.pipeline)
	if bound, _ := erender.pass_buffer(pass, 1, results); !bound || !erender.pass_buffer_fill(pass, results, 0, results.size) {return}
	erender.pass_pipeline(pass, run.pipeline)
	for i in 0 ..< LINE_RUNS {
		params := Line_Params {
			size = {1920, 1080}, cells = OVER_CELLS, eye = {f32(i) * 7.3 - 60, f32(i % 5) * 11.9 - 20}, over = f32(i % 3 - 1) * 0.02,
			near = i % 2 == 0 ? 0.05 : 0.3, pitch = f32(i % 4) * 0.3 - 0.45, half = 0.57735, width = LENS_WIDTH, run = u32(i),
		}
		if !erender.pass_params(pass, &params, size_of(params)) || !erender.pass_upload(pass, 0, &body, size_of(body)) {return}
		if bound, _ := erender.pass_buffer(pass, 1, results); !bound {return}
		erender.pass_dispatch(pass, 1920 / 8, 1080 / 8)
	}
	run.world = pass.world
	run.asked = erender.pass_readback(pass, results, 0, {name = "test line", size = results.size})
}

// The cells the line on the lens is drawn in (water_over.vert) hold every pixel that shows it over a sea of
// Gerstner, and over the crests of a storm that folds all but one in ten thousand, and leave out most of the view.
@(test)
the_cells_of_the_line_on_the_lens_hold_all_of_it :: proc(t: ^testing.T) {
	storm := phys.Fluid_Spectrum{wind = {32, 0}, amplitude = 1, fetch = 1.5e5, peak_enhancement = 3.3, cutoff = 0.02, repeat = 200, choppiness = 2, seed = 3}
	storm.sigma = phys.spectrum_measure(&storm)
	for sea in ([]phys.Fluid_Desc{{waves = {model = .Fourier, spectrum = storm}}, {waves = {model = .Gerstner, count = 1, waves = {0 = {direction = {1, 0.3}, length = 9, amplitude = 0.6}}, steepness = 0.9}}}) {
		f := new(Gpu_Fixture)
		defer free(f)
		if !gpu_fixture_init(t, f, indirect = false) {return}
		defer gpu_fixture_destroy(f)
		first, first_ok := water_frame(t, f)
		if !first_ok {return}
		delete(first)
		if !testing.expect(t, phys.test_fluid_create(&f.world.physics, {shape = .Plane, density = 1025, waves = sea.waves})) {return}
		camera := gpu.Camera{position = {0, 6, 0}, forward = {0, -0.3, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 2000, exposure = gpu.UNIT_EXPOSURE}
		if !ocean_frames(t, f, camera, 4) {return}
		run := Line_Run{state = &f.state}
		line_test := erender.Stage_Pipeline_Desc{stage = .Geometry, shader = "water_line_test", name = "water line test"}
		if erender.stage_pipeline(&f.renderer, line_test) == 0 {gpu.renderer_pipelines_wait(&f.renderer)}
		shown, lost, drawn: int
		for _ in 0 ..< 6 {
			run.pipeline = erender.stage_pipeline(&f.renderer, line_test)
			run.asked = false
			f.app.seconds += 1.7
			if !ocean_frames(t, f, camera, rhi.MAX_FRAMES_IN_FLIGHT + 1, node = {stage = .Geometry, name = "line run", record = line_run_record, user = &run}) {return}
			rhi.device_wait_idle(f.device)
			data, _, read := gpu.readback(&f.renderer, run.world, "test line")
			if !testing.expect(t, run.asked && read && len(data) == 3 * LINE_RUNS * size_of(u32), "the counts come back") {return}
			counts := ([^][3]u32)(raw_data(data))[:LINE_RUNS]
			for c in counts {
				shown += int(c[0])
				lost += int(c[1])
				drawn += int(c[2])
			}
		}
		share := f64(drawn) / (6 * LINE_RUNS * 1920 * 1080)
		fmt.printfln("%v: %d pixels of the line, %d in cells left out, the cells drawn are %.3f of the view", sea.waves.model, shown, lost, share)
		testing.expectf(t, sea.waves.model == .Gerstner ? lost == 0 : 10_000 * lost < shown, "%v: %d of the %d pixels of the line are in cells left out", sea.waves.model, lost, shown)
		testing.expectf(t, shown > 100_000 && share < 0.4, "%v: %d pixels show the line and %.3f of the view is drawn", sea.waves.model, shown, share)
		testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation reported %d errors; last: %s", rhi.device_validation_errors(f.device), rhi.device_validation_message(f.device))
	}
}

// What the water draws over a place is the surface of the physics there, at the time of the frame: of Gerstner
// waves, wave_surface itself; of a spectral ocean (without choppiness, where no inversion hides an error), the
// field of each cascade at the four texels around the place (every mode summed), blended as the maps are
// sampled. A map read half a texel off misses by tenths of a metre.
@(test)
the_water_draws_the_surface_of_the_physics :: proc(t: ^testing.T) {
	{
		f := new(Gpu_Fixture)
		defer free(f)
		if !gpu_fixture_init(t, f, indirect = false) {return}
		defer gpu_fixture_destroy(f)
		waves: phys.Surface_Waves
		waves.count, waves.steepness = 3, 0.6
		waves.waves[0] = {direction = {1, 0}, length = 23, amplitude = 0.5, speed = 6, phase = 0.3}
		waves.waves[1] = {direction = {0.6, 0.8}, length = 11, amplitude = 0.25, speed = 4.1, phase = 2}
		waves.waves[2] = {direction = {-0.8, 0.6}, length = 5.3, amplitude = 0.1, speed = 2.9, phase = 4}
		run: Surface_Run
		heights, ok := surface_heights(t, f, {shape = .Plane, density = 1000, waves = waves}, &run)
		if ok {
			terms, count := phys.wave_terms(&f.state.waves[0], f.state.time, {})
			for p, i in run.points {
				want, _ := phys.wave_surface(terms[:count], p.x, p.y)
				testing.expectf(t, abs(heights[i] - want) < 1e-3, "Gerstner at %v: drawn %v, physics %v", p, heights[i], want)
			}
		}
		testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation reported %d errors; last: %s", rhi.device_validation_errors(f.device), rhi.device_validation_message(f.device))
	}
	{
		f := new(Gpu_Fixture)
		defer free(f)
		if !gpu_fixture_init(t, f, indirect = false) {return}
		defer gpu_fixture_destroy(f)
		s := phys.Fluid_Spectrum{wind = {11, 4}, amplitude = 1, fetch = 5e4, peak_enhancement = 3.3, cutoff = 0.02, repeat = 200, choppiness = 0, seed = 7}
		s.sigma = phys.spectrum_measure(&s)
		run: Surface_Run
		heights, ok := surface_heights(t, f, {shape = .Plane, density = 1025, waves = {model = .Fourier, spectrum = s}}, &run)
		if ok && testing.expect(t, f.state.ocean != nil && f.state.ocean_ready) {
			N :: phys.SPECTRUM_SIZE
			sides := phys.SPECTRUM_SIDES
			time := f.state.ocean.time
			want: [SURFACE_POINTS]f64
			for c in 0 ..< phys.SPECTRUM_CASCADES {
				modes := make([dynamic]phys.Spectrum_Mode, context.temp_allocator)
				for j in 0 ..< N {
					for i in 0 ..< N {
						n, m := phys.spectrum_index(i, N), phys.spectrum_index(j, N)
						if n == -N / 2 || m == -N / 2 {continue}
						mode := phys.spectrum_mode(&s, c, n, m)
						if mode.h0 != {} || mode.h0_minus != {} {append(&modes, mode)}
					}
				}
				now := make([]phys.Spectrum_Now, len(modes), context.temp_allocator)
				step := f64(sides[c]) / N
				for p, i in run.points {
					at := [2]f64{f64(p.x) / step, f64(p.y) / step}
					low := [2]f64{math.floor(at.x), math.floor(at.y)}
					w := at - low
					node :: proc(modes: []phys.Spectrum_Mode, now: []phys.Spectrum_Now, s: ^phys.Fluid_Spectrum, time, x, z: f64) -> f64 {
						h, _ := phys.spectrum_surface_at(modes, now, s, time, x, z)
						return f64(h)
					}
					a := node(modes[:], now, &s, time, low.x * step, low.y * step)
					b := node(modes[:], now, &s, time, (low.x + 1) * step, low.y * step)
					d := node(modes[:], now, &s, time, low.x * step, (low.y + 1) * step)
					e := node(modes[:], now, &s, time, (low.x + 1) * step, (low.y + 1) * step)
					want[i] += (a * (1 - w.x) + b * w.x) * (1 - w.y) + (d * (1 - w.x) + e * w.x) * w.y
				}
			}
			for p, i in run.points {
				testing.expectf(t, abs(f64(heights[i]) - want[i]) < 4e-3, "ocean at %v: drawn %v, the maps of the physics %v", p, heights[i], want[i])
			}
		}
		testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation reported %d errors; last: %s", rhi.device_validation_errors(f.device), rhi.device_validation_message(f.device))
	}
}

@(private = "file")
FRESNEL_CASES :: 24

@(private = "file")
Fresnel_Run :: struct {
	pipeline: erender.Pipeline,
	cases:    [FRESNEL_CASES][2]f32, // cosine of incidence, index of the far side over the near
	world:    u64,
	asked:    bool,
}

@(private = "file")
fresnel_run_record :: proc(pass: ^erender.Pass, user: rawptr) {
	run := cast(^Fresnel_Run)user
	if run.pipeline == 0 {return}
	results := erender.Buffer_Desc{name = "test fresnel", size = 2 * FRESNEL_CASES * size_of(f32)}
	params := [4]u32{FRESNEL_CASES, 0, 0, 0}
	erender.pass_pipeline(pass, run.pipeline)
	if !erender.pass_params(pass, &params, size_of(params)) || !erender.pass_upload(pass, 0, &run.cases, size_of(run.cases)) {return}
	if bound, _ := erender.pass_buffer(pass, 1, results); !bound {return}
	erender.pass_dispatch(pass, 1)
	run.world = pass.world
	run.asked = erender.pass_readback(pass, results, 0, {name = "test fresnel", size = results.size})
}

// The reflectance the water and the glass take (brdf.slang fresnel_dielectric) is Tessendorf eq. 62, the mean
// of the two polarizations in its form of sines and tangents of the angles of incidence and transmission, from
// air into water and from water out to air; past the critical angle out of the water (eq. 63) all of it.
@(test)
the_surface_reflects_as_fresnel_says :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f, indirect = false) {return}
	defer gpu_fixture_destroy(f)
	run: Fresnel_Run
	for i in 0 ..< FRESNEL_CASES {
		// Half the cases from air into water, half out of it; cosines from grazing to near normal (eq. 62 is 0 / 0
		// at normal incidence).
		cosine := 0.02 + 0.97 * f32(i % (FRESNEL_CASES / 2)) / f32(FRESNEL_CASES / 2 - 1)
		run.cases[i] = {cosine, i < FRESNEL_CASES / 2 ? WATER_IOR : 1 / WATER_IOR}
	}
	first, first_ok := water_frame(t, f)
	if !first_ok {return}
	delete(first)
	camera := gpu.Camera{position = {0, 14, 0.01}, forward = {0, -1, -0.001}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = gpu.UNIT_EXPOSURE}
	for _ in 0 ..< 4 {
		run.pipeline = erender.stage_pipeline(&f.renderer, {stage = .Geometry, shader = "water_fresnel_test", name = "water fresnel test"})
		if run.pipeline == 0 {gpu.renderer_pipelines_wait(&f.renderer)}
		erender.frame_node(&f.renderer,{stage=.Geometry,name="fresnel run",record=fresnel_run_record,user=&run})
		testing.expect(t, gpu.renderer_frame(&f.renderer, {camera = camera}), f.renderer.error)
	}
	rhi.device_wait_idle(f.device)
	data, _, read := gpu.readback(&f.renderer, run.world, "test fresnel")
	if !testing.expectf(t, run.asked && read && len(data) == 2 * FRESNEL_CASES * size_of(f32), "the reflectances come back: pipeline %v, asked %v, read %v, %d bytes", run.pipeline, run.asked, read, len(data)) {return}
	got := ([^]f32)(raw_data(data))[:2 * FRESNEL_CASES]
	for c, i in run.cases {
		incidence := math.acos(f64(c.x))
		sine := math.sin(incidence) / f64(c.y)
		want := 1.0
		if sine < 1 {
			transmission := math.asin(sine)
			minus, plus := transmission - incidence, transmission + incidence
			s := math.sin(minus) / math.sin(plus)
			p := math.tan(minus) / math.tan(plus)
			want = 0.5 * (s * s + p * p)
		}
		testing.expectf(t, abs(f64(got[i]) - want) <= 1e-4, "cosine %v, ratio %v: reflects %v, eq. 62 %v", c.x, c.y, got[i], want)
		// Glass seen from outside (brdf.shading_fresnel with an index): the same, as F0 is that of the index.
		testing.expectf(t, abs(f64(got[FRESNEL_CASES + i]) - want) <= 1e-4, "cosine %v, ratio %v: the base of glass reflects %v, eq. 62 %v", c.x, c.y, got[FRESNEL_CASES + i], want)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation reported %d errors; last: %s", rhi.device_validation_errors(f.device), rhi.device_validation_message(f.device))
}

// Each switch of Water_Settings that changes the light under the water changes what a floor under waves and
// ripples shows, lit by a low sun: whole, the light lights it more; each of the others, which compare a rule
// with what the light does, changes it. The disc of the sun blurs the caustics, which a pixel of the
// image holds several of: their planes tell that of a point sun.
@(test)
each_switch_of_the_light_under_the_water_changes_it :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f) {return}
	defer gpu_fixture_destroy(f)
	first, first_ok := water_frame(t, f)
	if !first_ok {return}
	delete(first)
	// At 12 m depth the refracted low sun crosses the surface about 12 m
	// from the floor sample. Centre the view on the light through the drop.
	desc := phys.Fluid_Desc{shape = .Plane, position = {0, 12, 0}, density = 1000}
	desc.waves.count, desc.waves.steepness = 2, 0.6
	desc.waves.waves[0] = {direction = {1, 0}, length = 9, amplitude = 0.15, speed = 3.7, phase = 0.3}
	desc.waves.waves[1] = {direction = {0.6, 0.8}, length = 5, amplitude = 0.08, speed = 2.8, phase = 2}
	desc.waves.ripple_cell = 0.25
	if !testing.expect(t, phys.test_fluid_ripples(&f.world.physics, &f.host, desc, 0, 0, 1.5, 1, 1.0 / 60), "the sea and its ripples are made") {return}
	for _ in 0 ..< 20 {phys.test_step(&f.world.physics, &f.host, 1.0 / 60)}
	shown := []gpu.Instance_Desc{{object_id = 10, mesh = f.cube, transform = mm.transform_matrix({{0, 0.05, 0}, mm.QUAT_IDENTITY, {80, 0.1, 80}}), tint = {0.8, 0.8, 0.8}}}
	light := Frame_Light{sun = {1, 0.35, 0.2}, sky = {0.3, 0.4, 0.5}}
	frame := proc(t: ^testing.T, f: ^Gpu_Fixture, light: Frame_Light, shown: []gpu.Instance_Desc, settings: Water_Settings) -> (pixels: []u8, ok: bool) {
		camera := gpu.Camera{position = {-11.8, 26, -2.36}, forward = {0, -1, -0.001}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = gpu.UNIT_EXPOSURE}
		view := core.View{position = camera.position, rotation = mm.quat_between({0, 0, -1}, camera.forward), fov = mm.PI / 3, near = camera.near, far = camera.far, size = {WIDTH, HEIGHT}}
		for i in 0 ..< 4 {
			clear(&f.app.extras.instances)
			core.queue_clear(&f.media.queue)
			phys.test_step(&f.world.physics, &f.host, 0)
			waters_render(f, view, settings)
			// The pipelines of the light under the water, ready from the next frame.
			if i == 0 {gpu.renderer_pipelines_wait(&f.renderer)}
			host.assets_commit(&f.assets)
			instances := make([dynamic]gpu.Instance_Desc, context.temp_allocator)
			append(&instances, ..shown)
			append(&instances, ..f.app.extras.instances[:])
			sun := gpu.Sun_Desc{direction = light.sun, color = {1, 1, 1}, illuminance = 3, enabled = true, scattering = 1}
			gpu.scene_set_environment(&f.renderer, sun, {sky = light.sky})
			testing.expect(t, gpu.scene_update(&f.renderer, 0, instances[:], true), f.renderer.error)
			testing.expect(t, gpu.renderer_frame(&f.renderer, {camera = camera}), f.renderer.error)
		}
		rhi.device_wait_idle(f.device)
		pixels, _, _, ok = gpu.renderer_capture(&f.renderer)
		testing.expect(t, ok, f.renderer.error)
		return
	}
	// The mean of the middle of the image, all floor, and how far two frames of it are apart, a channel.
	low, high := [2]int{WIDTH / 4, HEIGHT / 4}, [2]int{3 * WIDTH / 4, 3 * HEIGHT / 4}
	mean :: proc(pixels: []u8, low, high: [2]int) -> (sum: f32) {
		for y in low.y ..< high.y {for x in low.x ..< high.x {p := pixel_at(pixels, x, y); sum += f32(p.r + p.g + p.b) / 3}}
		return sum / f32((high.x - low.x) * (high.y - low.y))
	}
	apart :: proc(a, b: []u8, low, high: [2]int) -> (sum: f32) {
		for y in low.y ..< high.y {for x in low.x ..< high.x {d := pixel_at(a, x, y) - pixel_at(b, x, y); sum += f32(abs(d.r) + abs(d.g) + abs(d.b)) / 3}}
		return sum / f32((high.x - low.x) * (high.y - low.y))
	}
	base_pixels, base_ok := frame(t, f, light, shown, {})
	if !base_ok {return}
	defer delete(base_pixels)
	base := mean(base_pixels, low, high)
	testing.expectf(t, base > 10 && base < 245, "the floor under the water is lit and not past white: %v", base)
	// Every depth receives the same incident light. A focus above the cap can lose some.
	planes :: proc(t: ^testing.T, f: ^Gpu_Fixture) -> (variances: [CAUSTIC_PLANES]f64) {
		texels := make([][4]f16, CAUSTIC_TEXELS * CAUSTIC_TEXELS, context.temp_allocator)
		for handle, i in f.state.ocean_textures.caustics {
			if !testing.expect(t, handle != 0) {return}
			texture := f.renderer.textures.textures[handle - 1]
			if !testing.expect(t, rhi.texture_read(f.device, texture, slice.to_bytes(texels)), rhi.device_error(f.device)) {return}
			for k in 0 ..< min(4, CAUSTIC_PLANES - 4*i) {
				total, square: f64
				for p in texels {
					v := f64(p[k])
					total += v
					square += v*v
				}
				average := total / f64(len(texels))
				variance := square / f64(len(texels)) - average*average
				testing.expectf(t, average > 0.9 && average <= 1.001 && variance > 0.005, "plane %d mean %v variance %v", 4*i+k, average, variance)
				variances[4*i+k] = variance
			}
		}
		return
	}
	blurred := planes(t, f)
	Case :: struct {name: string, settings: Water_Settings, brighter: bool}
	cases := []Case{
		{"caustics_sharp", {caustics_sharp = .On}, false},
		{"light_unrippled", {light_unrippled = .On}, false},
	}
	for c in cases {
		pixels, ok := frame(t, f, light, shown, c.settings)
		if !ok {continue}
		defer delete(pixels)
		if c.settings.caustics_sharp == .On {
			sharp := planes(t, f)
			testing.expectf(t, sharp[3] > 1.1 * blurred[3] && sharp[4] > 1.1 * blurred[4], "%s: planes that vary by %v, blurred by the sun by %v", c.name, sharp, blurred)
			continue
		}
		start, end := low, high
		if c.settings.light_unrippled == .On {
			// At 26 m from the camera the central 24 pixels span 6 m of
			// floor. Only that patch receives light through the local drop.
			centre := [2]int{WIDTH / 2, HEIGHT / 2}
			start, end = centre - 12, centre + 12
		}
		moved := apart(pixels, base_pixels, start, end)
		testing.expectf(t, moved > 0.3, "%s changes the floor under the water: %v a pixel", c.name, moved)
		if c.brighter {testing.expectf(t, mean(pixels, low, high) > base + 0.3, "%s: the light enters whole: %v, not over %v", c.name, mean(pixels, low, high), base)}
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation reported %d errors; last: %s", rhi.device_validation_errors(f.device), rhi.device_validation_message(f.device))
}

// At half a metre a pixel covers a fraction of even the shortest cascade's
// texel. Changing only the second moments cannot change the reflection there.
// A distant view of the same patch must still use the mip-filtered moments.
@(test)
ocean_glints_only_use_moments_for_unresolved_waves :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f, indirect = false) {return}
	defer gpu_fixture_destroy(f)
	first, first_ok := water_frame(t, f)
	if !first_ok {return}
	delete(first)
	w := &f.world
	sea := core.create(&w.entities)
	core.add(&w.waters, sea, WATER_DEFAULT)
	s := phys.Fluid_Spectrum{wind = {5, 4}, amplitude = 1, fetch = 5e4, peak_enhancement = 3.3, cutoff = 0.02, repeat = 200, choppiness = 1, seed = 7}
	s.sigma = phys.spectrum_measure(&s)
	if !testing.expect(t, phys.test_fluid_create(&w.physics, {shape = .Plane, position = {0, 3, 0}, density = 1025, user_data = u64(sea), waves = {model = .Fourier, spectrum = s}})) {return}
	light := Frame_Light{sun = {0, 1, 0}, sky = {0.1, 0.15, 0.2}}
	camera := gpu.Camera{position = {0, 3.5, 0}, forward = {0, -1, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 200, exposure = gpu.UNIT_EXPOSURE}
	start, ready := water_frame(t, f, light, camera = camera)
	defer delete(start)
	if !testing.expect(t, ready && f.state.ocean_ready && f.state.look_count == 1) {return}
	original := f.state.looks[0].row
	ocean := f.state.ocean^
	maps := ocean.shared^
	ocean.shared = &maps
	for c in 0 ..< phys.SPECTRUM_CASCADES {
		maps.maps[c * OCEAN_MAPS + 2] = maps.maps[c * OCEAN_MAPS + 1]
	}
	changed, made := default_material(&f.assets, WATER_DEFAULT, "", &ocean)
	if !testing.expect(t, made && changed != original) {return}
	for distance in ([?]f32{0.5, 12}) {
		camera.position.y = 3 + distance
		f.state.looks[0].row = original
		a, a_ok := water_frame(t, f, light, camera = camera)
		defer delete(a)
		f.state.looks[0].row = changed
		b, b_ok := water_frame(t, f, light, camera = camera)
		defer delete(b)
		if !testing.expect(t, a_ok && b_ok && f.state.looks[0].row == changed) {return}
		delta := 0
		for y in HEIGHT / 4 ..< 3 * HEIGHT / 4 {
			for x in WIDTH / 4 ..< 3 * WIDTH / 4 {
				if differs(pixel_at(a, x, y), pixel_at(b, x, y)) {delta += 1}
			}
		}
		testing.expectf(t, distance < 1 ? delta < 5 : delta > 50, "%d pixels changed at %.1f m", delta, distance)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// The passes of the spectral ocean, as their timestamps name them.
@(private = "file")
OCEAN_PASSES :: [?]string{"water ocean rows", "water ocean columns", "water mips", "water ocean foam", "water sheet"}

// The view of the water of a camera of a test.
@(private = "file")
view_of :: proc(camera: gpu.Camera) -> core.View {
	return {position = camera.position, rotation = mm.quat_between({0, 0, -1}, linalg.normalize(camera.forward)), fov = camera.fov_y * mm.PI / 180, near = camera.near, far = camera.far, size = {WIDTH, HEIGHT}}
}

// Frames of the water of the world seen by a camera, the clock a 30th of a second further each; with timings,
// the GPU ms of each pass of the ocean summed over them.
@(private = "file")
ocean_frames :: proc(t: ^testing.T, f: ^Gpu_Fixture, camera: gpu.Camera, frames: int, timings: ^[len(OCEAN_PASSES)]f64 = nil, node: erender.Node_Desc = {}) -> bool {
	view := view_of(camera)
	if timings != nil {rhi.timestamps_want(f.device, true)}
	defer if timings != nil {rhi.timestamps_want(f.device, false)}
	for _ in 0 ..< frames {
		f.app.seconds += 1.0 / 30
		clear(&f.app.extras.instances)
		core.queue_clear(&f.media.queue)
		phys.test_step(&f.world.physics, &f.host, 0)
		waters_render(f, view)
		if node.record != nil {erender.frame_node(&f.renderer, node)}
		host.assets_commit(&f.assets)
		instances := make([dynamic]gpu.Instance_Desc, context.temp_allocator)
		append(&instances, ..f.app.extras.instances[:])
		if !testing.expect(t, gpu.scene_update(&f.renderer, 0, instances[:], true), f.renderer.error) {return false}
		if !testing.expect(t, gpu.renderer_frame(&f.renderer, {camera = camera}), f.renderer.error) {return false}
		if timings == nil {continue}
		for timing in gpu.renderer_stats(&f.renderer).timings {
			for name, i in OCEAN_PASSES {if timing.name == name {timings[i] += f64(timing.ms)}}
		}
	}
	return true
}

// The GPU time of each pass of the spectral ocean over 60 frames, seen across its surface, looking up at the
// sky from over it and looking down from deep under it: printed to compare changes by.
@(test)
the_passes_of_the_ocean_are_timed :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f, indirect = false) {return}
	defer gpu_fixture_destroy(f)
	first, first_ok := water_frame(t, f)
	if !first_ok {return}
	delete(first)
	s := phys.Fluid_Spectrum{wind = {32, 0}, amplitude = 1, fetch = 1.5e5, peak_enhancement = 3.3, cutoff = 0.02, repeat = 200, choppiness = 2, seed = 3}
	s.sigma = phys.spectrum_measure(&s)
	if !testing.expect(t, phys.test_fluid_create(&f.world.physics, {shape = .Plane, density = 1025, waves = {model = .Fourier, spectrum = s}})) {return}
	gpu.scene_set_environment(&f.renderer, {direction = {0, 1, 0}, color = 1, illuminance = 3, enabled = true}, {})
	FRAMES :: 60
	for c in ([]struct {name: string, camera: gpu.Camera}{
		{"across", {position = {0, 6, 0}, forward = {0, -0.3, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 2000, exposure = gpu.UNIT_EXPOSURE}},
		{"sky", {position = {0, 40, 0}, forward = {0, 1, -0.2}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 2000, exposure = gpu.UNIT_EXPOSURE}},
		{"deep", {position = {0, -60, 0}, forward = {0, -1, -0.3}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 2000, exposure = gpu.UNIT_EXPOSURE}},
	}) {
		if !ocean_frames(t, f, c.camera, 8) {return}
		timings: [len(OCEAN_PASSES)]f64
		if !ocean_frames(t, f, c.camera, FRAMES, &timings) {return}
		total: f64
		line := fmt.tprintf("ocean %s:", c.name)
		for name, i in OCEAN_PASSES {
			total += timings[i] / FRAMES
			line = fmt.tprintf("%s %s %.3f", line, name, timings[i] / FRAMES)
		}
		fmt.printfln("%s; total %.3f ms", line, total)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation reported %d errors; last: %s", rhi.device_validation_errors(f.device), rhi.device_validation_message(f.device))
}

// The most foam the grid of the ocean keeps and how many of its texels keep some, read back after a frame seen
// by a camera: it comes back when the slot of that frame comes again, in frames seen by one away from the
// surface, which write none of it.
@(private = "file")
ocean_foam_after :: proc(t: ^testing.T, f: ^Gpu_Fixture, camera, away: gpu.Camera) -> (most: f32, foamy: int, ok: bool) {
	Read :: struct {world: u64, asked: bool}
	read: Read
	record :: proc(pass: ^erender.Pass, user: rawptr) {
		r := cast(^Read)user
		_, _, grid := ocean_buffers()
		r.world = pass.world
		r.asked = erender.pass_readback(pass, grid, 0, {name = "test ocean foam", size = grid.size})
	}
	view := view_of(camera)
	f.app.seconds += 1.0 / 30
	clear(&f.app.extras.instances)
	core.queue_clear(&f.media.queue)
	phys.test_step(&f.world.physics, &f.host, 0)
	waters_render(f, view)
	erender.frame_node(&f.renderer,{stage=.Geometry,name="record",record=record,user=rawptr(&read)})
	host.assets_commit(&f.assets)
	instances := make([dynamic]gpu.Instance_Desc, context.temp_allocator)
	append(&instances, ..f.app.extras.instances[:])
	if !testing.expect(t, gpu.scene_update(&f.renderer, 0, instances[:], true), f.renderer.error) {return}
	if !testing.expect(t, gpu.renderer_frame(&f.renderer, {camera = camera}), f.renderer.error) || !ocean_frames(t, f, away, rhi.MAX_FRAMES_IN_FLIGHT) {return}
	rhi.device_wait_idle(f.device)
	data, _, read_ok := gpu.readback(&f.renderer, read.world, "test ocean foam")
	if !testing.expect(t, read.asked && read_ok && len(data) == OCEAN_FOAM_SIDE * OCEAN_FOAM_SIDE * 4) {return}
	for v in ([^]f32)(raw_data(data))[:OCEAN_FOAM_SIDE * OCEAN_FOAM_SIDE] {
		most = max(most, v)
		if v > 0 {foamy += 1}
	}
	return most, foamy, true
}

// The ocean writes for a frame only what its views read. Seen across, its maps, all their levels, its foam
// and its sheet. Deep under it looking down, only the caustic cascade in daylight.
// Looking up at the sky from over it, nothing of it. Seen again it keeps none of the foam of before:
// only the crests folding then foam, not the trails of the crests that folded before.
@(test)
the_ocean_writes_only_what_its_views_read :: proc(t: ^testing.T) {
	f := new(Gpu_Fixture)
	defer free(f)
	if !gpu_fixture_init(t, f, indirect = false) {return}
	defer gpu_fixture_destroy(f)
	first, first_ok := water_frame(t, f)
	if !first_ok {return}
	delete(first)
	storm := phys.Fluid_Spectrum{wind = {32, 0}, amplitude = 1, fetch = 1.5e5, peak_enhancement = 3.3, cutoff = 0.02, repeat = 200, choppiness = 2, seed = 3}
	storm.sigma = phys.spectrum_measure(&storm)
	if !testing.expect(t, phys.test_fluid_create(&f.world.physics, {shape = .Plane, density = 1025, waves = {model = .Fourier, spectrum = storm}})) {return}
	across := gpu.Camera{position = {0, 6, 0}, forward = {0, -0.3, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 2000, exposure = gpu.UNIT_EXPOSURE}
	sky := gpu.Camera{position = {0, 40, 0}, forward = {0, 1, -0.2}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 2000, exposure = gpu.UNIT_EXPOSURE}
	deep := gpu.Camera{position = {0, -60, 0}, forward = {0, -1, -0.3}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 2000, exposure = gpu.UNIT_EXPOSURE}
	written :: proc(timings: [len(OCEAN_PASSES)]f64) -> (passes: bit_set[0 ..< len(OCEAN_PASSES)]) {
		for ms, i in timings {if ms > 0 {passes += {i}}}
		return
	}
	for c in ([]struct {name: string, camera: gpu.Camera, drawn, read: bool, passes: bit_set[0 ..< len(OCEAN_PASSES)]}{
		{"across", across, true, true, {0, 1, 2, 3, 4}},
		{"looking up underwater", gpu.Camera{position = deep.position, forward = sky.forward, up = sky.up, fov_y = 60, near = 0.05, far = 2000, exposure = gpu.UNIT_EXPOSURE}, true, true, {0, 1, 2, 4}},
		{"deep", deep, false, true, {0, 1}},
		{"night", deep, false, true, {}},
		{"sky", sky, false, false, {}},
	}) {
		gpu.scene_set_environment(&f.renderer, {direction = {0, 1, 0}, color = 1, illuminance = 3, enabled = c.name != "night"}, {})
		caustic_only := !c.drawn && c.passes != {}
		before: []u32
		if caustic_only {
			rhi.device_wait_idle(f.device)
			words, ok := ocean_map_words(t, f)
			if !ok {return}
			before = words
		}
		if !ocean_frames(t, f, c.camera, 6) {return}
		timings: [len(OCEAN_PASSES)]f64
		if !ocean_frames(t, f, c.camera, 6, &timings) {return}
		o := f.state.ocean
		if !testing.expect(t, o != nil && f.state.ocean_ready, c.name) {return}
		if caustic_only {
			rhi.device_wait_idle(f.device)
			after, ok := ocean_map_words(t, f)
			if !ok {return}
			for cascade in 0 ..< phys.SPECTRUM_CASCADES {
				at := 2 * cascade * OCEAN_MAPS * OCEAN_GRID
				same := slice.equal(before[at:][:2 * OCEAN_GRID], after[at:][:2 * OCEAN_GRID])
				testing.expectf(t, same == (cascade != CAUSTIC_CASCADE), "deep cascade %d unchanged %v", cascade, same)
			}
		}
		testing.expectf(t, o.drawn == c.drawn && o.read == c.read, "%s: drawn %v and read %v", c.name, o.drawn, o.read)
		testing.expectf(t, written(timings) == c.passes, "%s: the passes timed are %v, not %v", c.name, written(timings), c.passes)
	}
	// Across for a while, the trails of the folds stay foamy; away and back, only the crests folding then.
	if !ocean_frames(t, f, across, 60) {return}
	most, trails, ok := ocean_foam_after(t, f, across, sky)
	if !ok {return}
	testing.expectf(t, most > 0.2, "the storm seen across keeps foam: %v", most)
	if !ocean_frames(t, f, sky, 2) {return}
	testing.expect(t, !f.state.ocean.placed, "away, the grid of foam is let go")
	_, folding, folding_ok := ocean_foam_after(t, f, across, sky)
	if !folding_ok {return}
	fmt.printfln("foamy texels: %d kept across, %d seen again", trails, folding)
	testing.expectf(t, folding > 0 && 2 * folding < trails, "seen again %d texels keep foam, of the %d the trails kept", folding, trails)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation reported %d errors; last: %s", rhi.device_validation_errors(f.device), rhi.device_validation_message(f.device))
}
