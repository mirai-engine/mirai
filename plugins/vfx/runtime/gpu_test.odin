package vfx

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import erender "mirai:engine/render"
import evolume "mirai:engine/volume"
import "mirai:host"
import gpu "mirai:render"
import "mirai:rhi"
import "mirai:rhi/shared_device"
import "mirai:std/base"
import mm "mirai:std/math"
import fog "plugins:fog/runtime"
import "plugins:vfx/runtime/effect"

// The passes of the plugin on the GPU, with the shaders of the engine, the
// stages of the plugin and the programs of testdata: a generation into
// .mirai/tmp of the engine, which the tests after the first find up to date.

@(private = "file")
ROOT :: #directory + "/../../.."

@(private = "file")
Gpu_Fixture :: struct {
	t:          ^testing.T,
	reader:     Test_Read,
	ranges:     Range_Read,
	device:     ^rhi.Device,
	renderer:   gpu.Renderer,
	assets:     host.Assets,
	app:        host.App,
	sync:       Particle_Sync,
	cube:       gpu.Mesh_Handle,
	cube_primitives: u32, // of level 0 of the cube
	folder:     string,
}

@(private = "file", deferred_out = gpu_fixture_destroy)
gpu_fixture :: proc(t: ^testing.T, width, height: u32, taa := gpu.DEFAULT_SETTINGS.taa,
                    gi := gpu.DEFAULT_SETTINGS.gi_enabled) -> (f: ^Gpu_Fixture, ok: bool) {
	settings := gpu.DEFAULT_SETTINGS
	settings.taa, settings.gi_enabled = taa, gi
	settings.probe_budget, settings.probe_rays = 4096, 64
	settings.probe_grid, settings.probe_cascades, settings.probe_spacing = 8, 2, 1.5
	root, _ := filepath.clean(ROOT, context.temp_allocator)
	// mirai test generates them: cook is not shipped, and the game compiles its test files.
	output := fmt.tprintf("%s/.mirai/test-shaders/vfx", root)
	loaded, problem := gpu.shader_assets_load(output)
	if !testing.expect(t, problem == "", problem) {return}
	device := shared_device.take_or_skip(t)
	if device == nil {
		gpu.shader_assets_destroy(&loaded)
		return
	}
	f = new(Gpu_Fixture)
	f.t, f.device = t, device
	if !testing.expect(t, gpu.renderer_init(&f.renderer, {device = device, width = width, height = height, settings = settings, shaders = &loaded}), f.renderer.error) {return}
	f.folder = base.test_folder(t, "vfx-gpu")
	if !testing.expect(t, host.assets_init(&f.assets, {root = f.folder, renderer = &f.renderer})) {return}
	f.app = host.App{allocator = context.allocator, renderer = &f.renderer, assets = &f.assets, device = device}
	cube := host.assets_shape(&f.assets, .Cube)
	if !testing.expect(t, cube != nil) {return}
	f.cube = cube.handle
	f.sync.world = 1
	gpu.scene_world(&f.renderer, f.sync.world)
	// Its geometry goes to the GPU over frames: before, it has no triangles to give.
	for _ in 0 ..< 16 {
		if !gpu.mesh_uploading(&f.renderer, f.cube) {break}
		if !testing.expect(t, gpu.renderer_frame(&f.renderer, {camera = FRONT, urgent_geometry = true}), f.renderer.error) {return}
		rhi.device_wait_idle(device)
	}
	count, there := erender.mesh_primitive_count(f.app.renderer, f.cube)
	if !testing.expect(t, there && count > 0, "the cube is on the GPU") {return}
	f.cube_primitives = count
	return f, true
}

@(private = "file")
gpu_fixture_destroy :: proc(f: ^Gpu_Fixture, ok: bool) {
	if f == nil {return}
	defer free(f)
	if ok {expect_clean(f.t, f.device)}
	particle_sync_free(&f.sync)
	host.assets_destroy(&f.assets)
	gpu.renderer_destroy(&f.renderer)
}

// The emitters of a world for the next frame, the whole list: each one is
// put in the pool and those it does not name leave it. False when one found
// no room.
@(private = "file")
frame_emitters :: proc(f: ^Gpu_Fixture, sync: ^Particle_Sync, emitters: []Emitter_Desc, dt: f32, capacity: u32 = CAPACITY, lights: u32 = PARTICLE_LIGHTS) -> bool {
	pool := &sync.pool
	ok := pool_frame(pool, dt, capacity, erender.max_storage_range(&f.app), false, len(emitters) > 0)
	for &desc in emitters {ok = pool_put(pool, &desc) && ok}
	listed: for i := pool.order_count - 1; i >= 0; i -= 1 {
		id := pool.slots[pool.order[i]].id
		for desc in emitters {if desc.id == id {continue listed}}
		pool_remove(pool, id)
	}
	particles_frame(sync, &f.app, lights)
	return ok
}

// What the finish pass counted two frames ago.
@(private = "file")
particles_alive :: proc(f: ^Gpu_Fixture) -> u32 {
	values, _ := erender.counters(f.app.renderer, "particles")
	return values[0]
}

// The resource rows of an emitter, those given first, as particles_sync makes them.
@(private = "file")
test_resources :: proc(sync: ^Particle_Sync, rows: ..Resource_Desc) -> u32 {
	first := u32(len(sync.resources)) + 1
	all: [RESOURCE_ROWS]Resource_Desc
	copy(all[:], rows)
	append(&sync.resources, ..all[:])
	return first
}

@(private = "file")
GRADIENT_WHITE :: effect.Particle_Gradient{colors = {{1, 1, 1, 1}, {1, 1, 1, 1}, {1, 1, 1, 1}, {1, 1, 1, 1}, {1, 1, 1, 1}, {1, 1, 1, 1}, {1, 1, 1, 1}, {1, 1, 1, 1}}, times = {0, 1, 1, 1, 1, 1, 1, 1}}

@(private = "file")
trs :: proc(position, scale: [3]f32) -> matrix[4, 4]f32 {
	m: matrix[4, 4]f32 = 1
	m[0, 0], m[1, 1], m[2, 2] = scale.x, scale.y, scale.z
	m[0, 3], m[1, 3], m[2, 3] = position.x, position.y, position.z
	return m
}

@(private = "file")
test_camera :: proc(position: [3]f32, forward: [3]f32 = {0, 0, -1}, fov := f32(60)) -> gpu.Camera {
	return {position = position, forward = forward, up = {0, 1, 0}, fov_y = fov,
		near = 0.05, far = 100, exposure = gpu.UNIT_EXPOSURE}
}

@(private = "file", deferred_out = release_pixels)
capture_pixels :: proc(t: ^testing.T, r: ^gpu.Renderer, loc := #caller_location) -> ([]u8, int, bool) {
	pixels, w, _, ok := gpu.renderer_capture(r)
	return pixels, w, testing.expect(t, ok, r.error, loc = loc)
}

@(private = "file")
release_pixels :: proc(pixels: []u8, w: int, ok: bool) {
	if ok {delete(pixels)}
}

@(private = "file")
project :: proc(r: ^gpu.Renderer, c: gpu.Camera, p: [3]f32) -> [2]int {
	forward := linalg.normalize(c.forward)
	right := linalg.normalize(linalg.cross(forward, c.up))
	up := linalg.cross(right, forward)
	d := p - c.position
	focal := 1 / math.tan(math.to_radians(c.fov_y) * 0.5)
	aspect := f32(r.targets.width) / f32(r.targets.height)
	depth := linalg.dot(d, forward)
	ndc := [2]f32{linalg.dot(d, right) * focal / aspect / depth, linalg.dot(d, up) * focal / depth}
	if c.projection == .Orthographic {ndc = {linalg.dot(d, right) * 2 / (c.height * aspect), linalg.dot(d, up) * 2 / c.height}}
	return {int((ndc.x * 0.5 + 0.5) * f32(r.targets.width)), int((0.5 - ndc.y * 0.5) * f32(r.targets.height))}
}

@(private = "file")
pixel :: proc(pixels: []u8, width: int, p: [2]int) -> [3]f32 {
	i := (p.y * width + p.x) * 4
	return {f32(pixels[i]), f32(pixels[i + 1]), f32(pixels[i + 2])}
}

@(private = "file")
expect_clean :: proc(t: ^testing.T, d: ^rhi.Device) {
	testing.expectf(t, rhi.device_validation_errors(d) == 0, "validation reported %d errors; last: %s", rhi.device_validation_errors(d), rhi.device_validation_message(d))
}

@(private = "file")
test_emitter :: proc(id: u64, position: [3]f32) -> Emitter_Desc {
    spec:=new(Emitter_Info,context.temp_allocator)
    spec.info={
        shape=.Point,lifetime={0.5,0.5},size={0.6,0.6},colors={{1,1,1,1},{1,1,1,1}},
        render=.Billboard,blend=.Additive,intensity=4,flipbook={1,1},
        size_over_life=effect.PARTICLE_CURVE_ONE,color_over_life=GRADIENT_WHITE,
    }
    return {id=id,capacity=64,transform=trs(position,{1,1,1}),previous=trs(position,{1,1,1}),spec=spec}
}

@(test)
particles_start_glow_and_die_on_the_gpu :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 96, 64, taa = false)
	if !initialized {return}
	r := &f.renderer
	gpu.scene_set_environment(r,{},{sky = {0.05, 0.05, 0.05}})
	gpu.scene_update(r,0,{{object_id = 1, mesh = f.cube, transform = trs({0, -0.6, 0}, {12, 0.2, 12}), tint = {0.2, 0.2, 0.2}}},true)
	camera := test_camera({0, 1, 4}, {0, -0.5, -4})
	emitter := test_emitter(7, {0, 0.5, 0})
	DT :: f32(1.0 / 60)
	seconds: f32
	for i in 0 ..< 6 {
		emitter.spawns = test_burst(32) if i == 0 else {}
		testing.expect(t, frame_emitters(f, &f.sync, {emitter}, DT))
		seconds += DT
		testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = seconds}), r.error)
	}
	rhi.device_wait_idle(f.device)
	testing.expect_value(t, particles_alive(f), u32(32))
	if pixels, w, ok := capture_pixels(t, r); ok {
		glow := pixel(pixels, w, project(r, camera, {0, 0.5, 0}))
		around := pixel(pixels, w, project(r, camera, {1.6, 0.5, 0}))
		testing.expectf(t, glow[0] > around[0] + 60, "the particles %v must glow over the scene around them %v", glow, around)
	}
	emitter.spawns = {}
	for _ in 0 ..< 40 {
		frame_emitters(f, &f.sync, {emitter}, DT)
		seconds += DT
		testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = seconds}), r.error)
	}
	testing.expect_value(t, particles_alive(f), u32(0))
}

@(test)
particles_of_every_kind_draw_around_glass_without_validation_errors :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 96, 64)
	if !initialized {return}
	r := &f.renderer
	gpu.materials_set(r, {{base_color = {0.8, 0.9, 1}, opacity = 0.25, alpha_mode = .Blend, roughness = 0.1, ior = 1.5}})
	gpu.scene_light_update(r,0,{position = {1, 2, 1}, color = {1, 0.8, 0.6}, intensity = 8 * math.PI, range = 10, indirect = 1, scattering = 1})
	gpu.scene_set_environment(r,{direction = {0.3, 1, 0.2}, color = {1, 1, 1}, illuminance = 1 * math.PI, enabled = true, indirect = 1, scattering = 1},{sky = {0.2, 0.3, 0.5}})
	gpu.scene_update(r,0,{
		{object_id = 1, mesh = f.cube, transform = trs({0, -0.6, 0}, {12, 0.2, 12}), tint = {0.6, 0.6, 0.6}},
		{object_id = 2, mesh = f.cube, transform = trs({0, 0.5, 1.2}, {3, 2, 0.05}), material = 1},
	},true)
	camera := test_camera({0, 1, 4}, {0, -0.7, -4})
	smoke := test_emitter(1, {0, 0, 0})
	smoke.info.blend, smoke.info.lit, smoke.info.sort, smoke.info.collision = .Alpha, true, .On, .World
	smoke.info.speed, smoke.info.shape, smoke.info.shape_angle, smoke.info.acceleration = {1, 2}, .Cone, 0.4, {0, -4, 0}
	smoke.info.noise, smoke.info.noise_frequency, smoke.info.noise_speed = 2, 1, 1
	smoke.info.trigger, smoke.event_target, smoke.info.sub_count = .Death, 2, 4
	smoke.info.velocity = {{-0.5, 0, -0.5}, {0.5, 1, 0.5}}
	sparks := test_emitter(2, {0, 0, 0})
	sparks.info.render, sparks.info.collision, sparks.info.speed, sparks.info.stretch, sparks.info.bounce = .Velocity, .World, {2, 3}, 0.05, 0.5
	sparks.info.emission_mode = .Relative
	trail := test_emitter(3, {0, 0.5, 0})
	trail.info.render, trail.info.lit, trail.info.lifetime = .Ribbon, true, {0.4, 0.4}
	pieces := test_emitter(4, {0, 1, 0})
	pieces.info.render, pieces.info.lit, pieces.info.collision, pieces.info.size, pieces.info.spin = .Mesh, true, .World, {0.1, 0.2}, {-3, 3}
	mesh_choices(&pieces, f.app.renderer, {f.cube}, {1})
	pieces.info.shape, pieces.info.shape_size, pieces.info.acceleration = .Sphere, {0.3, 0.3, 0.3}, {0, -9.8, 0}
	ripples := test_emitter(5, {0, -0.45, 0})
	ripples.info.render, ripples.info.flipbook, ripples.info.local_space = .Horizontal, {2, 2}, true
	// Heat behind the glass and in front of it: each side displaces the image it draws over.
	behind := test_emitter(6, {0.5, 0.3, 0})
	behind.info.blend, behind.info.distortion, behind.info.lifetime, behind.info.size = .Distort, 0.3, {10, 10}, {1.5, 1.5}
	before := behind
	before.id, before.transform, before.previous = 7, trs({-0.5, 0.6, 2.2}, {1, 1, 1}), trs({-0.5, 0.6, 2.2}, {1, 1, 1})
	DT :: f32(1.0 / 60)
	seconds: f32
	births: u32
	for i in 0 ..< 24 {
		previous := trail.transform
		trail.transform = trs({math.sin(seconds * 6), 0.5, math.cos(seconds * 6) * 0.5}, {1, 1, 1})
		trail.previous = previous
		smoke.spawns = test_rate(2, DT, births)
		trail.spawns = test_rate(2, DT, births)
		pieces.spawns = test_burst(1, births) if i % 4 == 0 else {}
		// A prewarm: births over the whole life before the first frame.
		ripples.spawns = test_rate(16, 0.5, births) if i == 0 else {}
		behind.spawns = test_burst(1, births) if i == 0 else {}
		before.spawns = behind.spawns
		births += 16
		testing.expect(t, frame_emitters(f, &f.sync, {smoke, sparks, trail, pieces, ripples, behind, before}, DT))
		seconds += DT
		testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = seconds}), r.error)
	}
	rhi.device_wait_idle(f.device)
	testing.expectf(t, particles_alive(f) > 20, "particles alive: %d", particles_alive(f))
	testing.expect_value(t, u32(f.sync.pool.order_count), u32(7))
	testing.expect(t, r.targets.distortion != 0 && r.targets.scene_copy != 0, "the view distorts with glass in it")
	// The second set drops the trail: its range goes back to the pool.
	testing.expect(t, frame_emitters(f, &f.sync, {smoke, sparks, pieces, ripples, behind, before}, DT))
	testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = seconds + DT}), r.error)
	testing.expect_value(t, u32(f.sync.pool.order_count), u32(6))
}

@(test)
particles_keep_steady_frames_allocation_free :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 64, 48)
	if !initialized {return}
	r := &f.renderer
	gpu.scene_set_environment(r,{},{sky = {0.2, 0.3, 0.5}})
	gpu.scene_update(r,0,{{object_id = 1, mesh = f.cube, transform = trs({0, -0.6, 0}, {12, 0.2, 12})}},true)
	camera := test_camera({0, 1, 4}, {0, -0.7, -4})
	emitters := [2]Emitter_Desc{test_emitter(1, {0, 0, 0}), test_emitter(2, {1, 0, 0})}
	emitters[1].info.blend, emitters[1].info.sort, emitters[1].info.lit = .Alpha, .On, true
	for &e in emitters {e.spawns = test_rate(3, 1.0 / 60)}
	for _ in 0 ..< 4 {
		frame_emitters(f, &f.sync, emitters[:], 1.0 / 60)
		testing.expect(t, gpu.renderer_frame(r, {camera = camera}), r.error)
	}
	tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracker, context.allocator)
	defer mem.tracking_allocator_destroy(&tracker)
	{
		context.allocator = mem.tracking_allocator(&tracker)
		for _ in 0 ..< 4 {
			frame_emitters(f, &f.sync, emitters[:], 1.0 / 60)
			gpu.renderer_frame(r, {camera = camera})
		}
	}
	testing.expect_value(t, tracker.total_allocation_count, i64(0))
}

// The GPU keeps the rows of the emitters of a world that did not change: a
// frame that changes nothing puts none in the pool and writes none, one that
// moves an emitter writes its row alone, and every emitter keeps its
// particles; frames that change nothing allocate nothing.
@(test)
particle_rows_go_to_the_gpu_only_when_their_emitter_changes :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 64, 48)
	if !initialized {return}
	w := new(Emitters_World)
	defer free(w)
	if !test_world_init(t, w) {return}
	defer test_world_destroy(w)
	w.settings = PARTICLE_SETTINGS_DEFAULT
	r := &f.renderer
	gpu.scene_set_environment(r, {}, {sky = {0.2, 0.3, 0.5}})
	camera := test_camera({0, 1, 4}, {0, -0.7, -4})
	emitters: [3]core.Entity
	for &e, i in emitters {
		e = core.create(&w.entities)
		place := mm.TRANSFORM_IDENTITY
		place.position = {f32(i) - 1, 0, 0}
		core.add(&w.emitters, e, Particle_Emitter{active = true, loop = true, preset = .Smoke})
		core.add(&w.worlds, e, core.World_Transform{place, place})
		// A burst of 8 that the clock started; no tick starts more.
		births_add(clock_of(&w.clocks, e), 0, 8, 8, 0)
	}
	test_world_settle(w)
	problems: core.Problems
	tell :: proc(f: ^Gpu_Fixture, w: ^Emitters_World, problems: ^core.Problems) {
		drawn: erender.Render_Sync
		particles_sync(
			core.read(&w.emitters), core.read(&w.overrides), core.read(&w.worlds),
			core.read(&w.hidden), core.read(&w.parents), core.ref(&w.hierarchy),
			core.read(&w.bindings), core.read(&w.meshes), core.ref(&drawn),
			core.read(&w.listeners), core.read(&w.grids), core.read(&w.volumes),
			core.read(&w.textures), core.ref(&w.clocks), {}, core.ref(&w.settings),
			&f.sync, &Particle_Channels{}, nil, {}, {index = 1}, {}, {dt = 1.0 / 60, alpha = 1},
			{}, problems, &f.app, {}, {}, {}, {}, {}, {}, {},
		)
	}
	for _ in 0 ..< 3 {
		tell(f, w, &problems)
		testing.expect(t, gpu.renderer_frame(r, {camera = camera}), r.error)
	}
	pool := &f.sync.pool
	tell(f, w, &problems)
	testing.expect(t, pool.pending == {} && pool.dirty == {}, "a frame that changes nothing tells the GPU nothing")
	testing.expect(t, gpu.renderer_frame(r, {camera = camera}), r.error)
	moved := core.edit(&w.worlds, emitters[1])
	moved.transform.position.y, moved.previous.position.y = 1, 1
	test_world_settle(w)
	tell(f, w, &problems)
	only: Slot_Bits
	bits_add(&only, pool_slot_find(pool, u64(emitters[1])))
	testing.expect(t, pool.pending == only && pool.dirty == only, "a frame that moves one emitter writes its row alone")
	for _ in 0 ..< 3 {
		testing.expect(t, gpu.renderer_frame(r, {camera = camera}), r.error)
		tell(f, w, &problems)
	}
	tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracker, context.allocator)
	defer mem.tracking_allocator_destroy(&tracker)
	{
		context.allocator = mem.tracking_allocator(&tracker)
		for _ in 0 ..< 4 {
			testing.expect(t, gpu.renderer_frame(r, {camera = camera}), r.error)
			tell(f, w, &problems)
		}
	}
	testing.expect_value(t, tracker.total_allocation_count, i64(0))
	rhi.device_wait_idle(f.device)
	testing.expect_value(t, particles_alive(f), u32(len(emitters) * 8))
}

@(test)
ribbon_lays_a_band_along_the_path_of_its_emitter :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 128, 64, taa = false)
	if !initialized {return}
	r := &f.renderer
	gpu.scene_set_environment(r,{},{sky = {0.02, 0.02, 0.02}})
	gpu.scene_update(r,0,{{object_id = 1, mesh = f.cube, transform = trs({0, -1, 0}, {12, 0.2, 12}), tint = {0.1, 0.1, 0.1}}},true)
	camera := test_camera({0, 0, 5}, {0, 0, -5})
	trail := test_emitter(1, {-2, 0, 0})
	trail.info.render, trail.info.lifetime, trail.info.size, trail.info.soft = .Ribbon, {2, 2}, {0.3, 0.3}, 0
	DT :: f32(1.0 / 60)
	for i in 0 ..< 60 {
		trail.previous = trail.transform
		trail.transform = trs({-2 + f32(i + 1) * 4.0 / 60, 0, 0}, {1, 1, 1})
		trail.spawns = test_rate(2, DT, u32(i) * 2)
		frame_emitters(f, &f.sync, {trail}, DT)
		testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = f32(i) * DT}), r.error)
	}
	rhi.device_wait_idle(f.device)
	pixels, w, ok := capture_pixels(t, r)
	if !ok {return}
	band := pixel(pixels, w, project(r, camera, {0, 0, 0}))
	above := pixel(pixels, w, project(r, camera, {0, 0.6, 0}))
	testing.expectf(t, band[0] > above[0] + 60, "the ribbon %v must cover its path, unlike what is above it %v", band, above)
}

@(test)
blade_width_stays_on_emitter_up_through_a_reversal :: proc(t: ^testing.T) {
	f, ok := gpu_fixture(t, 160, 160, taa = false)
	if !ok {return}
	r := &f.renderer
	gpu.scene_set_environment(r, {}, {sky = {0.02, 0.02, 0.02}})
	camera := test_camera({0, 0, 3})
	trail := test_emitter(1, {-0.6, -1, 0})
	trail.info.render, trail.info.ribbon_axis = .Ribbon, .Emitter_Up
	DT :: f32(1.0 / 60)
	// Travel back down the blade axis between two steep sweeps.
	for end, i in ([3][3]f32{{0, 1, 0}, {0, -1, 0}, {0.6, 1, 0}}) {
		trail.previous = trail.transform
		trail.transform = trs(end, {1, 1, 1})
		trail.spawns = test_rate(12, DT, u32(i)*12)
		testing.expect(t, frame_emitters(f, &f.sync, {trail}, DT))
		testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = f32(i)*DT}), r.error)
	}
	pixels, w, captured := capture_pixels(t, r)
	if !captured {return}
	// At y=0 the blade spans only 0.09 m either side of each crossing in x.
	sky := pixel(pixels, w, project(r, camera, {1, 0, 0}))
	for x in ([2]f32{-0.3, 0.3}) {
		on := pixel(pixels, w, project(r, camera, {x, 0, 0}))
		off := pixel(pixels, w, project(r, camera, {x*0.5, 0, 0}))
		testing.expectf(t, off.r < sky.r + 15, "blade spread sideways at %v: %v", x, off)
		testing.expectf(t, on.r > off.r + 60, "crossing at %v: blade %v, beside %v", x, on, off)
	}
}

@(test)
blade_births_follow_the_short_turn_around_the_emitter :: proc(t: ^testing.T) {
	f, ok := gpu_fixture(t, 64, 64, taa = false)
	if !ok {return}
	DT :: f32(1.0 / 60)
	trail := test_emitter(1, {})
	trail.info.render, trail.info.ribbon_axis = .Ribbon, .Emitter_Up
	trail.info.shape_offset = {0, 1, 0}
	// Matrix extraction changes quaternion hemisphere across -120 degrees.
	a := mm.quat_axis_angle({0, 0, 1}, -90 * mm.RAD_PER_DEG)
	b := mm.quat_axis_angle({0, 0, 1}, -150 * mm.RAD_PER_DEG)
	trail.previous = mm.transform_matrix({{}, a, {1, 1, 1}})
	trail.transform = mm.transform_matrix({{}, b, {1, 1, 1}})
	trail.spawns = test_rate(4, DT)
	pool := &f.sync.pool
	camera := test_camera({0, 0, 3})
	testing.expect(t, frame_emitters(f, &f.sync, {trail}, DT))
	testing.expect(t, gpu.renderer_frame(&f.renderer, {camera = camera}), f.renderer.error)
	trail.spawns = {}
	read := test_frame_read(t, f, {trail}, DT, camera, DT,
		{pool_buffer(pool, .Particles), pool_buffer(pool, .Data)})
	if read[0] == nil || read[1] == nil {return}
	live := 0
	for p, i in mem.slice_data_cast([]Gpu_Particle, read[0]) {
		if p.lifetime <= 0 {continue}
		live += 1
		at := ATTRIBUTES_AT + i*DRAW_LOOK_BYTES + POSE_AT
		q := mem.slice_data_cast([][4]i16, read[1][at:])[0]
		got := quaternion(x=f32(q.x), y=f32(q.y), z=f32(q.z), w=f32(q.w)) / 32767
		// Readback advances one more tick after the four births.
		want := mm.quat_nlerp(a, b, 2 - p.age/DT)
		testing.expectf(t, abs(linalg.dot(got, want)) > 0.99995, "pose %v, want %v", got, want)
		tip := mm.quat_rotate(want, trail.info.shape_offset)
		testing.expectf(t, linalg.length(p.position - tip) < 1e-4, "offset %v, want %v", p.position, tip)
	}
	testing.expect_value(t, live, 4)
}

// Two heads leave a trail each, one ribbon of the trail emitter per head:
// two bands, nothing between them, and points that die along a trail before
// those behind them leave no gap.
@(test)
trails_of_two_heads_lay_two_bands_and_close_over_their_dead :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 192, 128, taa = false)
	if !initialized {return}
	r := &f.renderer
	gpu.scene_set_environment(r,{},{sky = {0.02, 0.02, 0.02}})
	camera := test_camera({0, 0, 4})
	heads := test_emitter(1, {-2.5, 0.6, 0})
	heads.info.lifetime, heads.info.velocity, heads.info.size, heads.info.intensity = {5, 5}, {{3, 0, 0}, {3, 0, 0}}, {0.01, 0.01}, 0
	heads.info.trigger, heads.info.sub_count, heads.event_target = .Trail, 1, 2
	trail := test_emitter(2, {0, 0, 0})
	trail.capacity = 256
	trail.info.render, trail.info.soft, trail.info.size = .Ribbon, 0, {0.12, 0.12}
	// Some points of a trail die long before the older ones behind them.
	trail.info.lifetime = {0.4, 3}
	DT :: f32(1.0 / 60)
	for i in 0 ..< 48 {
		// One head at y 0.6, the next frame one at y -0.6, both leaving along +x.
		heads.spawns = {}
		if i < 2 {
			heads.transform = trs({-2.5, 0.6 if i == 0 else -0.6, 0}, {1, 1, 1})
			heads.spawns = test_burst(1, u32(i))
		}
		heads.previous = heads.transform
		testing.expect(t, frame_emitters(f, &f.sync, {heads, trail}, DT))
		testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = f32(i) * DT}), r.error)
	}
	rhi.device_wait_idle(f.device)
	pixels, w, ok := capture_pixels(t, r)
	if !ok {return}
	for x in ([]f32{-2, -1.5, -1, -0.5}) {
		upper := pixel(pixels, w, project(r, camera, {x, 0.6, 0}))
		lower := pixel(pixels, w, project(r, camera, {x, -0.6, 0}))
		between := pixel(pixels, w, project(r, camera, {x, 0, 0}))
		testing.expectf(t, upper[0] > between[0] + 60 && lower[0] > between[0] + 60, "at x %v each trail %v %v must cover its path, and nothing between them %v", x, upper, lower, between)
	}
}

// The points of a quarter circle, every 45 degrees from -45 to 135, one a
// frame: the middle segments have neighbours at both ends.
@(private = "file")
quarter_circle :: proc(t: ^testing.T, f: ^Gpu_Fixture, trail: ^Emitter_Desc, camera: gpu.Camera, radius: f32) {
	for i in 0 ..< 5 {
		angle := math.to_radians(f32(-45 + 45 * i))
		trail.transform = trs({radius * math.cos(angle), radius * math.sin(angle), 0}, {1, 1, 1})
		trail.previous = trail.transform
		trail.spawns = test_burst(1, u32(i))
		testing.expect(t, frame_emitters(f, &f.sync, {trail^}, 1.0 / 60))
		testing.expect(t, gpu.renderer_frame(&f.renderer, {camera = camera, time = f32(i) / 60}), f.renderer.error)
	}
	trail.spawns = {}
}

// A ribbon through points of a quarter circle follows the circle between
// them, where straight pieces would cut inside it.
@(test)
a_ribbon_follows_the_curve_through_its_points :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 256, 256, taa = false)
	if !initialized {return}
	r := &f.renderer
	gpu.scene_set_environment(r,{},{sky = {0.02, 0.02, 0.02}})
	camera := test_camera({0.75, 0.75, 3.5})
	RADIUS :: f32(1.5)
	trail := test_emitter(1, {0, 0, 0})
	trail.info.render, trail.info.soft, trail.info.size, trail.info.lifetime = .Ribbon, 0, {0.06, 0.06}, {10, 10}
	quarter_circle(t, f, &trail, camera, RADIUS)
	for i in 0 ..< 3 {
		frame_emitters(f, &f.sync, {trail}, 1.0 / 60)
		testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = f32(5 + i) / 60}), r.error)
	}
	rhi.device_wait_idle(f.device)
	pixels, w, ok := capture_pixels(t, r)
	if !ok {return}
	for degrees in ([]f32{22.5, 67.5}) {
		angle := math.to_radians(degrees)
		on := pixel(pixels, w, project(r, camera, {RADIUS * math.cos(angle), RADIUS * math.sin(angle), 0}))
		// Where a straight piece between its points passes, inside the circle.
		chord := pixel(pixels, w, project(r, camera, {RADIUS * math.cos(f32(math.PI / 8)) * math.cos(angle), RADIUS * math.cos(f32(math.PI / 8)) * math.sin(angle), 0}))
		testing.expectf(t, on[0] > chord[0] + 60, "the ribbon %v must lie on the circle at %v degrees, not on the chord between its points %v", on, degrees, chord)
	}
}

// Each segment of a ribbon takes the pieces its own turn asks for (those at
// the ends, which turn less, fewer), rising at once and coming down one a
// frame where the curve asks for fewer.
@(test)
ribbon_pieces_follow_each_segment_rise_at_once_and_come_down_a_frame_at_a_time :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 64, 64)
	if !initialized {return}
	near := gpu.Camera{position = {0, 0, 3.5}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 2000, exposure = gpu.UNIT_EXPOSURE}
	far := near
	far.position.z = 1000
	trail := test_emitter(1, {0, 0, 0})
	trail.info.render, trail.info.lifetime = .Ribbon, {30, 30}
	quarter_circle(t, f, &trail, near, 1.5)
	pieces :: proc(t: ^testing.T, f: ^Gpu_Fixture, trail: Emitter_Desc, camera: gpu.Camera) -> (most, instances: u32) {
		read := test_frame_read(t, f, {trail}, 1.0 / 60, camera, 0, {pool_buffer(&f.sync.pool, .Particles), pool_buffer(&f.sync.pool, .State)})
		if read[0] == nil || read[1] == nil {return}
		slot := pool_slot_find(&f.sync.pool, 1)
		range := f.sync.pool.slots[slot]
		for p in mem.slice_data_cast([]Gpu_Particle, read[0])[range.offset:][:range.capacity] {
			if p.lifetime > 0 {most = max(most, (p.flags >> RIBBON_PIECES_SHIFT) & 15)}
		}
		return most, mem.slice_data_cast([]Gpu_State, read[1])[slot].draw[1]
	}
	most, instances := pieces(t, f, trail, near)
	testing.expectf(t, most > 1 && instances > 4 && instances < 4 * most, "a curve seen from near is cut in pieces, each segment its own: at most %d, %d quads", most, instances)
	for k in 1 ..< min(most, 3) {
		got, _ := pieces(t, f, trail, far)
		testing.expectf(t, got == most - k, "seen from far, a frame comes down one piece: %d, not %d", got, most - k)
	}
	again, _ := pieces(t, f, trail, near)
	testing.expect_value(t, again, most)
}

// The newest point of a trail is where its head is in the frame, however fast it goes.
@(test)
a_trail_reaches_its_head :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 64, 64)
	if !initialized {return}
	camera := test_camera({0, 0, 6})
	heads := test_emitter(1, {-3, 0, 0})
	heads.info.lifetime, heads.info.velocity = {5, 5}, {{30, 0, 0}, {30, 0, 0}}
	heads.info.trigger, heads.info.sub_count, heads.event_target = .Trail, 1, 2
	trail := test_emitter(2, {0, 0, 0})
	trail.capacity = 256
	trail.info.render, trail.info.lifetime = .Ribbon, {1, 1}
	for i in 0 ..< 7 {
		heads.spawns = test_burst(1) if i == 0 else {}
		testing.expect(t, frame_emitters(f, &f.sync, {heads, trail}, 1.0 / 60))
		testing.expect(t, gpu.renderer_frame(&f.renderer, {camera = camera, time = f32(i) / 60}), f.renderer.error)
	}
	heads.spawns = {}
	read := test_frame_read(t, f, {heads, trail}, 1.0 / 60, camera, 0, {pool_buffer(&f.sync.pool, .Particles), {}})
	if read[0] == nil {return}
	particles := mem.slice_data_cast([]Gpu_Particle, read[0])
	head_range := f.sync.pool.slots[pool_slot_find(&f.sync.pool, 1)]
	trail_range := f.sync.pool.slots[pool_slot_find(&f.sync.pool, 2)]
	head: [3]f32
	for p in particles[head_range.offset:][:head_range.capacity] {if p.lifetime > 0 {head = p.position}}
	newest, youngest := [3]f32{}, f32(max(f32))
	for p in particles[trail_range.offset:][:trail_range.capacity] {
		if p.lifetime > 0 && p.age < youngest {newest, youngest = p.position, p.age}
	}
	testing.expectf(t, linalg.length(newest - head) < 0.05, "the newest point %v of the trail is at its head %v", newest, head)
}

@(test)
ribbon_lists_sort_by_ribbon_then_age :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 64, 64)
	if !initialized {return}
	camera := test_camera({0, 0, 6})
	PER :: 900
	ribbons := test_emitter(1, {0, 0, 0})
	ribbons.capacity = 3 * PER
	ribbons.info.render, ribbons.info.lifetime = .Ribbon, {30, 30}
	program := erender.program_find(&f.assets, "Two_Ribbons", .Vfx)
	if !testing.expect(t, program != nil, "testdata has the Vfx program Two_Ribbons") {return}
	ribbons.program = {id = program.id, parameters = transmute([16][4]f32)erender.program_defaults(program), attributes = u32(program.attributes)}
	base.text_set(ribbons.info.program[:], program.name)
	for i in 0 ..< 3 {
		// A burst: the ages of a frame are alike, and the slot orders them.
		ribbons.spawns = test_burst(PER, u32(i) * PER)
		testing.expect(t, frame_emitters(f, &f.sync, {ribbons}, 1.0 / 60))
		testing.expect(t, gpu.renderer_frame(&f.renderer, {camera = camera, time = f32(i) / 60}), f.renderer.error)
	}
	ribbons.spawns = {}
	read := test_frame_read(t, f, {ribbons}, 1.0 / 60, camera, 0, {pool_buffer(&f.sync.pool, .Particles), pool_buffer(&f.sync.pool, .Lists)})
	if read[0] == nil || read[1] == nil {return}
	particles := mem.slice_data_cast([]Gpu_Particle, read[0])
	lists := mem.slice_data_cast([]u32, read[1])
	slot := &f.sync.pool.slots[pool_slot_find(&f.sync.pool, 1)]
	drawn := lists[f.sync.pool.capacity + slot.offset:][:3 * PER]
	boundaries := 0
	for k in 1 ..< len(drawn) {
		a, b := particles[drawn[k - 1]], particles[drawn[k]]
		ra, rb := a.flags >> RIBBON_SHIFT, b.flags >> RIBBON_SHIFT
		boundaries += 1 if ra != rb else 0
		if !testing.expectf(t, ra < rb || ra == rb && (a.age < b.age || a.age == b.age && drawn[k - 1] < drawn[k]), "in order at %d: (%d, %v) then (%d, %v)", k, ra, a.age, rb, b.age) {break}
	}
	testing.expect_value(t, boundaries, 1)
}

@(test)
a_builtin_beam_arcs_between_its_endpoints :: proc(t:^testing.T) {
    f, initialized := gpu_fixture(t, 96, 96, taa = false)
    if !initialized {return}
    camera:=gpu.Camera{position={0,0,4},forward={0,0,-1},up={0,1,0},fov_y=55,
        near=0.05,far=100,exposure=gpu.UNIT_EXPOSURE}
    beam:=test_emitter(1,{-1,0,0})
    beam.info.render,beam.info.beam_end,beam.info.beam_arc=.Beam,{2,0,0},0.8
    beam.info.size,beam.info.lifetime={0.2,0.2},{5,5}
    beam.spawns=test_burst(1)
    for i in 0..<4 {
        testing.expect(t,frame_emitters(f,&f.sync,{beam},1.0/60))
        testing.expect(t,gpu.renderer_frame(&f.renderer,{camera=camera,time=f32(i)/60}),f.renderer.error)
        beam.spawns={}
    }
    pixels,w,_,ok:=gpu.renderer_capture(&f.renderer)
    if !testing.expect(t,ok) {return}
    defer delete(pixels)
    arc:=pixel(pixels,w,project(&f.renderer,camera,{0,0.8,0}))
    chord:=pixel(pixels,w,project(&f.renderer,camera,{}))
    testing.expectf(t,arc.r>chord.r+60,"arc %v and chord %v",arc,chord)
}

// Mesh particles pick among the meshes of their effect by weight, once, and
// each mesh draws a run of the list of those that show it.
@(test)
mesh_particles_pick_their_meshes_by_weight :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 64, 64)
	if !initialized {return}
	camera := test_camera({0, 0, 4})
	sphere := host.assets_shape(&f.assets, .Sphere)
	if !testing.expect(t, sphere != nil) {return}
	COUNT :: 800
	pieces := test_emitter(1, {0, 0, 0})
	pieces.capacity = COUNT
	pieces.info.render, pieces.info.lifetime, pieces.info.size = .Mesh, {30, 30}, {0.3, 0.3}
	pieces.info.shape, pieces.info.shape_size = .Box, {1, 1, 1}
	mesh_choices(&pieces, f.app.renderer, {f.cube, sphere.handle}, {3, 1})
	pieces.spawns = test_burst(COUNT)
	testing.expect(t, frame_emitters(f, &f.sync, {pieces}, 1.0 / 60))
	testing.expect(t, gpu.renderer_frame(&f.renderer, {camera = camera}), f.renderer.error)
	pieces.spawns = {}
	picked :: proc(t: ^testing.T, f: ^Gpu_Fixture, pieces: Emitter_Desc, camera: gpu.Camera) -> (counts: [effect.PARTICLE_MESHES]u32, draws: [effect.PARTICLE_MESHES]u32) {
		read := test_frame_read(t, f, {pieces}, 1.0 / 60, camera, 0, {pool_buffer(&f.sync.pool, .Particles), pool_buffer(&f.sync.pool, .Events)})
		if read[0] == nil || read[1] == nil {return}
		slot := f.sync.pool.slots[pool_slot_find(&f.sync.pool, 1)]
		for p in mem.slice_data_cast([]Gpu_Particle, read[0])[slot.offset:][:slot.capacity] {
			if p.lifetime > 0 {counts[(p.flags >> MESH_CHOICE_SHIFT) & (effect.PARTICLE_MESHES - 1)] += 1}
		}
		for c in 0 ..< effect.PARTICLE_MESHES {
			at := int(mesh_draw(u32(pool_slot_find(&f.sync.pool, 1)), u32(c)))
			draws[c] = mem.slice_data_cast([]u32, read[1][at:][:16])[1]
		}
		return
	}
	first, draws := picked(t, f, pieces, camera)
	testing.expectf(t, first[0] + first[1] == COUNT && first[0] > 540 && first[0] < 660, "a weight of 3 to 1: %v", first)
	testing.expectf(t, draws == first, "each mesh draws those that show it: %v of %v", draws, first)
	again, _ := picked(t, f, pieces, camera)
	testing.expect_value(t, again, first)
}

// A long box along -Z of its mesh, which a particle that faces its velocity
// lays along where it goes.
// A box 0.1 across and 1 long, along z.
@(private = "file")
stick_mesh :: proc(r: ^gpu.Renderer) -> (gpu.Mesh_Handle, bool) {
	corners := [8][3]f32{{-0.05, -0.05, -0.5}, {0.05, -0.05, -0.5}, {0.05, 0.05, -0.5}, {-0.05, 0.05, -0.5}, {-0.05, -0.05, 0.5}, {0.05, -0.05, 0.5}, {0.05, 0.05, 0.5}, {-0.05, 0.05, 0.5}}
	faces := [6][4]u32{{0, 3, 2, 1}, {4, 5, 6, 7}, {0, 1, 5, 4}, {2, 3, 7, 6}, {1, 2, 6, 5}, {0, 4, 7, 3}}
	vertices := make([dynamic]gpu.Mesh_Vertex, context.temp_allocator)
	indices := make([dynamic]u32, context.temp_allocator)
	for face in faces {
		a, b, c := corners[face[0]], corners[face[1]], corners[face[2]]
		normal := linalg.normalize(linalg.cross(b - a, c - a))
		first := u32(len(vertices))
		for k in face {append(&vertices, gpu.Mesh_Vertex{position = corners[k], normal = normal, color = {1, 1, 1}, tangent = {1, 0, 0, 1}})}
		append(&indices, first, first + 1, first + 2, first, first + 2, first + 3)
	}
	return gpu.mesh_add(r, vertices[:], indices[:])
}

@(test)
mesh_particles_face_their_velocity :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 128, 128, taa = false)
	if !initialized {return}
	r := &f.renderer
	gpu.scene_set_environment(r,{direction = {0.2, 0.4, 1}, color = {1, 1, 1}, illuminance = 4 * math.PI, enabled = true, indirect = 1, scattering = 1},{sky = {0.02, 0.02, 0.02}})
	stick, added := stick_mesh(r)
	if !testing.expect(t, added) {return}
	camera := test_camera({0, 0, 3})
	for _ in 0 ..< 3 {testing.expect(t, gpu.renderer_frame(r, {camera = camera}), r.error)}
	sticks := test_emitter(1, {0, 0, 0})
	sticks.info.render, sticks.info.lifetime, sticks.info.size, sticks.info.lit = .Mesh, {30, 30}, {1, 1}, true
	// It leaves along +x until drag stops it: at rest it keeps where it went.
	sticks.info.velocity, sticks.info.facing, sticks.info.drag = {{1, 0, 0}, {1, 0, 0}}, .Velocity, 40
	if !testing.expect(t, mesh_choices(&sticks, f.app.renderer, {stick}, {1})) {return}
	for i in 0 ..< 40 {
		sticks.spawns = test_burst(1) if i == 0 else {}
		testing.expect(t, frame_emitters(f, &f.sync, {sticks}, 1.0 / 60))
		testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = f32(i) / 60}), r.error)
	}
	rhi.device_wait_idle(f.device)
	pixels, w, ok := capture_pixels(t, r)
	if !ok {return}
	sky := pixel(pixels, w, project(r, camera, {0, 0.8, 0}))
	read := test_frame_read(t, f, {sticks}, 1.0 / 60, camera, 1, {pool_buffer(&f.sync.pool, .Particles), {}})
	if read[0] == nil {return}
	at: [3]f32
	for p in mem.slice_data_cast([]Gpu_Particle, read[0])[:sticks.capacity] {if p.lifetime > 0 {at = p.position}}
	for x in ([]f32{-0.35, 0.35}) {
		along := pixel(pixels, w, project(r, camera, at + {x, 0, 0}))
		testing.expectf(t, along[0] > sky[0] + 30, "the stick lies along where it went, also at rest: at x %v %v, the sky %v", x, along, sky)
	}
	above := pixel(pixels, w, project(r, camera, at + {0, 0.35, 0}))
	testing.expectf(t, abs(above[0] - sky[0]) < 10, "and not across it: %v, the sky %v", above, sky)
}

@(test)
mesh_particles_of_a_blending_material_cover_by_their_alpha :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 128, 64, taa = false)
	if !initialized {return}
	r := &f.renderer
	red := gpu.DEFAULT_MATERIAL
	red.base_color, red.alpha_mode = {1, 0.05, 0.05}, .Blend
	gpu.materials_set(r, {red})
	gpu.scene_set_environment(r,{},{sky = {0.02, 0.02, 0.02}})
	gpu.scene_update(r,0,{{object_id = 1, mesh = f.cube, transform = trs({0, 0, -2}, {12, 12, 0.2}), tint = {0.1, 0.1, 0.1}}},true)
	camera := test_camera({0, 0, 5}, {0, 0, -5})
	// Two cubes of the material: one with full alpha, one whose curve takes its alpha to zero.
	shown := test_emitter(1, {-1.2, 0, 0})
	shown.info.render, shown.material, shown.blended, shown.info.blend = .Mesh, 1, true, .Alpha
	mesh_choices(&shown, f.app.renderer, {f.cube}, {1})
	shown.info.lifetime, shown.info.size, shown.info.soft, shown.info.emission_mode, shown.info.intensity = {10, 10}, {1, 1}, 0, .Relative, 1
	faded := shown
	faded.spec=new(Emitter_Info,context.temp_allocator)
	faded.spec^=shown.spec^
	faded.id, faded.transform, faded.previous = 2, trs({1.2, 0, 0}, {1, 1, 1}), trs({1.2, 0, 0}, {1, 1, 1})
	faded.info.colors = {{1, 1, 1, 0}, {1, 1, 1, 0}}
	DT :: f32(1.0 / 60)
	for i in 0 ..< 8 {
		shown.spawns = test_burst(1) if i == 0 else {}
		faded.spawns = shown.spawns
		testing.expect(t, frame_emitters(f, &f.sync, {shown, faded}, DT))
		testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = f32(i) * DT}), r.error)
	}
	rhi.device_wait_idle(f.device)
	testing.expect_value(t, f.sync.pool.meshes, false)
	testing.expect(t, r.targets.normal == 0, "blended meshes without surface reads need no normal attachment")
	pixels, w, ok := capture_pixels(t, r)
	if !ok {return}
	cover := pixel(pixels, w, project(r, camera, {-1.2, 0, 0.5}))
	clear := pixel(pixels, w, project(r, camera, {1.2, 0, 0.5}))
	wall := pixel(pixels, w, project(r, camera, {0, 1.5, 0}))
	testing.expectf(t, cover[0] > wall[0] + 80 && cover[0] > cover[1] + 60, "the cube of full alpha %v must show its red over the wall %v", cover, wall)
	testing.expectf(t, abs(clear[0] - wall[0]) < 12 && abs(clear[1] - wall[1]) < 12, "the cube of no alpha %v must leave the wall %v as it is", clear, wall)
}

// An opaque mesh particle takes the light of the lamps without shadows, and of
// those of particles, that the same mesh of the scene takes beside it: where
// its cell lists them, and where they are more than a list holds and each that
// reaches it comes from their tree (lights_each of light_lists.slang). The mesh
// of the scene takes groups of a crowd there, which stand for lamps in one
// place as they are and for lamps apart with an error.
@(test)
opaque_mesh_particles_take_the_light_a_mesh_of_the_scene_takes :: proc(t: ^testing.T) {
	Case :: struct {name: string, lamps, flying: int, walked, apart: bool, error: f32}
	CROWD :: 160
	for c in ([]Case{
		{"a few lamps", 12, 0, false, true, 0.01},
		{"lights of particles", 0, 2, false, true, 0.01},
		{"a crowd of lamps in two places", CROWD, 0, true, false, 0.01},
		{"a crowd of lamps", CROWD, 0, true, true, 0.06},
		{"a crowd and lights of particles", CROWD, 2, true, true, 0.06},
	}) {
		f, initialized := gpu_fixture(t, 128, 64, taa = false, gi = false)
		if !initialized {return}
		r := &f.renderer
		gpu.scene_set_environment(r, {}, {sky = {0.001, 0.001, 0.001}})
		gpu.scene_update(r, 0, {{object_id = 1, mesh = f.cube, transform = trs({1, 0, 0}, {1, 1, 1}), tint = {0.6, 0.6, 0.6}}}, true)
		// The same lamps on both sides of the plane between the two.
		for i in 0 ..< c.lamps {
			row, side := i / 2, f32(1) if i % 2 == 0 else -1
			at := [3]f32{side * (0.2 + 0.2 * f32(row % 10)), -0.9 + 0.25 * f32(row / 10), 1.6 + 0.1 * f32(row % 3)} if c.apart else {side * 1.1, 0.2, 1.7}
			testing.expect(t, gpu.scene_light_update(r, u32(i), {position = at, color = {1, 0.8, 0.6}, intensity = 24 / f32(c.lamps), range = 6, radius = 0.02, indirect = 1, scattering = 1, shadowless = true}))
		}
		emitters := make([dynamic]Emitter_Desc, context.temp_allocator)
		cube := test_emitter(1, {-1, 0, 0})
		cube.info.render, cube.info.lifetime, cube.info.size, cube.info.facing = .Mesh, {100, 100}, {1, 1}, .Emitter
		cube.info.colors, cube.info.intensity, cube.info.lit = {{0.6, 0.6, 0.6, 1}, {0.6, 0.6, 0.6, 1}}, 1, true
		if !testing.expect(t, mesh_choices(&cube, f.app.renderer, {f.cube}, {1})) {return}
		cube.spawns = test_burst(1)
		append(&emitters, cube)
		for k in 0 ..< c.flying {append(&emitters, light_emitter(u64(k + 2), {f32(k * 2 - 1), 0.3, 1.8}, {}, 3, 5))}
		for i in 0 ..< 10 {
			testing.expect(t, frame_emitters(f, &f.sync, emitters[:], 1.0 / 60))
			testing.expect(t, gpu.renderer_frame(r, {camera = FRONT, time = f32(i) / 60}), r.error)
			for &e in emitters {e.spawns = {}}
		}
		lists := r.stats.light_lists
		testing.expectf(t, (lists.walked > 0) == c.walked, "%s: cells with more lamps than a list holds: %v", c.name, lists)
		pixels, w, ok := capture_pixels(t, r)
		if !ok {return}
		for y in ([]f32{-0.3, 0, 0.3}) {
			for x in ([]f32{0.75, 1, 1.25}) {
				particle, mesh := pixel(pixels, w, project(r, FRONT, {-x, y, 0.5})), pixel(pixels, w, project(r, FRONT, {x, y, 0.5}))
				testing.expectf(t, mesh.x > 40, "%s light the mesh of the scene at %v, %v: %v", c.name, x, y, mesh)
				for k in 0 ..< 3 {testing.expectf(t, abs(particle[k] - mesh[k]) <= c.error * mesh[k] + 1, "%s at %v, %v: the particle %v, the mesh of the scene %v", c.name, x, y, particle, mesh)}
			}
		}
	}
}

// Two faces 1 across that meet in a ridge toward +z, one turned to -x and one
// to +x, and nothing behind them.
@(private = "file")
ridge_mesh :: proc(r: ^gpu.Renderer) -> (gpu.Mesh_Handle, bool) {
	s := f32(math.SQRT_TWO) * 0.5
	vertices := [8]gpu.Mesh_Vertex{
		{position = {-0.5, -0.5, 0}, normal = {-s, 0, s}, color = {1, 1, 1}, tangent = {s, 0, s, 1}},
		{position = {0, -0.5, 0.5}, normal = {-s, 0, s}, color = {1, 1, 1}, tangent = {s, 0, s, 1}},
		{position = {0, 0.5, 0.5}, normal = {-s, 0, s}, color = {1, 1, 1}, tangent = {s, 0, s, 1}},
		{position = {-0.5, 0.5, 0}, normal = {-s, 0, s}, color = {1, 1, 1}, tangent = {s, 0, s, 1}},
		{position = {0, -0.5, 0.5}, normal = {s, 0, s}, color = {1, 1, 1}, tangent = {s, 0, -s, 1}},
		{position = {0.5, -0.5, 0}, normal = {s, 0, s}, color = {1, 1, 1}, tangent = {s, 0, -s, 1}},
		{position = {0.5, 0.5, 0}, normal = {s, 0, s}, color = {1, 1, 1}, tangent = {s, 0, -s, 1}},
		{position = {0, 0.5, 0.5}, normal = {s, 0, s}, color = {1, 1, 1}, tangent = {s, 0, -s, 1}},
	}
	indices := [12]u32{0, 1, 2, 0, 2, 3, 4, 5, 6, 4, 6, 7}
	return gpu.mesh_add(r, vertices[:], indices[:])
}

@(private = "file")
lit_ridge :: proc(t: ^testing.T, f: ^Gpu_Fixture, camera: gpu.Camera, sun: bool) {
	r := &f.renderer
	shard := gpu.DEFAULT_MATERIAL
	shard.base_color = {0.8, 0.8, 0.8}
	if sun {shard.base_color = {0.2, 0.15, 0.6}}
	shard.alpha_mode, shard.opacity, shard.roughness = .Blend, 0.9, 0.6
	gpu.materials_set(r, {shard})
	ridge, added := ridge_mesh(r)
	if !testing.expect(t, added) {return}
	shown := test_emitter(1, {})
	shown.info.render, shown.material, shown.blended, shown.info.blend, shown.info.lit = .Mesh, 1, true, .Alpha, true
	if !testing.expect(t, mesh_choices(&shown, f.app.renderer, {ridge}, {1})) {return}
	shown.info.lifetime, shown.info.size, shown.info.soft, shown.info.facing = {30, 30}, {1.6, 1.6}, 0, .Emitter
	DT :: f32(1.0 / 60)
	shown.spawns = test_burst(1)
	// A lone shadowed lamp and the empty root both precede the shadowless
	// tree at index one. Only the former may light the ridge through that root.
	cases := []struct{side: f32, extra, shadowless: bool}{
		{1, false, false}, {-1, false, false}, {1, true, false}, {-1, true, true},
	}
	for c in cases {
		if sun && c.extra {break}
		side := c.side
		if sun {
			direction := linalg.normalize([3]f32{side, 0.3, 0.6})
			gpu.scene_set_environment(r, {direction = direction, color = {1, 0.9, 0.7},
				illuminance = 6 * math.PI, enabled = true, indirect = 1, scattering = 1}, {sky = {0.01, 0.01, 0.01}})
		} else {
			gpu.scene_set_environment(r, {}, {sky = {0.005, 0.005, 0.005}})
			if c.extra {
				testing.expect(t, gpu.scene_light_update(r, 1, {
					position = {0, 0, 80}, color = 1, intensity = 1, range = 1, shadowless = true,
				}))
			}
			gpu.scene_light_update(r, 0, {position = {2 * side, 0.2, 0.8}, color = {1, 0.95, 0.85},
				intensity = 24, range = 10, indirect = 1, scattering = 1, shadowless = c.shadowless})
		}
		for i in 0 ..< 8 {
			testing.expect(t, frame_emitters(f, &f.sync, {shown}, DT))
			testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = f32(i) * DT}), r.error)
			shown.spawns = {}
		}
		rhi.device_wait_idle(f.device)
		pixels, w, ok := capture_pixels(t, r)
		if !ok {return}
		lit := pixel(pixels, w, project(r, camera, {0.4 * side, 0, 0.4}))
		dark := pixel(pixels, w, project(r, camera, {-0.4 * side, 0, 0.4}))
		contrast := lit - dark
		testing.expectf(t, contrast.x + contrast.y + contrast.z > (60 if sun else 50),
			"ridge toward light %v, lit %v, dark %v", c, lit, dark)
	}
}

@(test)
lit_mesh_particles_of_a_blending_material_shade_the_sun_by_their_normal :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 128, 128, taa = false)
	if initialized {lit_ridge(t, f, test_camera({0, 0, 4}, fov = 50), sun = true)}
}

// A lit puff under a slab takes none of the sun, and one beside it takes it:
// from the maps of the sun in a view that draws them, by a ray in one that
// draws none (orthographic).
@(test)
lit_particles_in_the_shadow_of_the_sun_take_none_of_it :: proc(t: ^testing.T) {
	particles_under_a_slab(t, false)
}

@(test)
lit_particles_under_a_slab_take_none_of_a_lamp_above_it :: proc(t: ^testing.T) {
	particles_under_a_slab(t, true)
}

@(private)
particles_under_a_slab :: proc(t: ^testing.T, lamp: bool) {
	for projection in ([2]gpu.Projection{.Perspective, .Orthographic}) {
		f, initialized := gpu_fixture(t, 128, 64, taa = false, gi = false)
		if !initialized {return}
		r := &f.renderer
		gpu.scene_set_environment(r, {direction = linalg.normalize([3]f32{0.05, 1, 0.02}), color = {1, 1, 1},
			illuminance = 6 * math.PI, enabled = !lamp, indirect = 1, scattering = 1}, {sky = {0.005, 0.005, 0.005}})
		if lamp {
			gpu.scene_light_update(r, 0, {position = {0, 4, 0}, color = {1, 1, 1}, intensity = 120 * math.PI,
				range = 12, radius = 0.05, indirect = 1, scattering = 1})
		}
		gpu.scene_update(r, 0, {{object_id = 1, mesh = f.cube, transform = trs({-1, 1.2, 0}, {2, 0.2, 2}), tint = {0.5, 0.5, 0.5}}}, true)
		camera := test_camera({0, 0, 5}, fov = 50)
		camera.projection, camera.height = projection, 3
		emitters := [2]Emitter_Desc{test_emitter(1, {-1, 0, 0}), test_emitter(2, {1, 0, 0})}
		for &e in emitters {
			e.info.blend, e.info.lit, e.info.lifetime, e.info.soft = .Alpha, true, {30, 30}, 0
			e.spawns = test_burst(1)
		}
		DT :: f32(1.0 / 60)
		for i in 0 ..< 8 {
			testing.expect(t, frame_emitters(f, &f.sync, emitters[:], DT))
			testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = f32(i) * DT}), r.error)
			for &e in emitters {e.spawns = {}}
		}
		rhi.device_wait_idle(f.device)
		testing.expectf(t, (r.targets.shadow_atlas.levels > 0) == (!lamp && projection == .Perspective), "%v: %d sun levels", projection, r.targets.shadow_atlas.levels)
		pixels, w, ok := capture_pixels(t, r)
		if !ok {return}
		shaded, open := pixel(pixels, w, project(r, camera, {-1, 0, 0})), pixel(pixels, w, project(r, camera, {1, 0, 0}))
		testing.expectf(t, open[0] > 40 && shaded[0] < 0.5 * open[0], "%v: the puff under the slab %v, the one in the open %v", projection, shaded, open)
	}
}

@(test)
lit_translucent_particles_shade_directional_sun_and_local_lights :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 128, 128, taa = false, gi = false)
	if !initialized {return}
	camera := test_camera({0, 0, 4}, fov = 50)
	lit_ridge(t, f, camera, sun = false)
	gpu.scene_light_remove(&f.renderer, 1)
	gpu.scene_light_remove(&f.renderer, 0)
	DT :: f32(1.0 / 60)
	ribbon_sun :: proc(t: ^testing.T, f: ^Gpu_Fixture, camera: gpu.Camera, sun_dir: [3]f32) -> f32 {
		r := &f.renderer
		gpu.scene_set_environment(r, {direction = sun_dir, color = {1, 1, 1}, illuminance = 6 * math.PI, enabled = true, indirect = 1, scattering = 1}, {sky = {0.005, 0.005, 0.005}})
		trail := test_emitter(2, {-1.5, 0, 0})
		trail.info.render, trail.info.blend, trail.info.lit = .Ribbon, .Alpha, true
		trail.info.lifetime, trail.info.size, trail.info.soft = {2, 2}, {0.4, 0.4}, 0
		for i in 0 ..< 30 {
			trail.previous = trail.transform
			trail.transform = trs({-1.5 + f32(i + 1) * 3.0 / 30, 0, 0}, {1, 1, 1})
			trail.spawns = test_rate(2, DT, u32(i) * 2)
			testing.expect(t, frame_emitters(f, &f.sync, {trail}, DT))
			testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = f32(i) * DT}), r.error)
		}
		rhi.device_wait_idle(f.device)
		pixels, w, ok := capture_pixels(t, r)
		if !ok {return 0}
		c := pixel(pixels, w, project(r, camera, {0, 0, 0}))
		return c[0] + c[1] + c[2]
	}
	front := ribbon_sun(t, f, camera, linalg.normalize([3]f32{0, 0.1, 1}))
	back := ribbon_sun(t, f, camera, linalg.normalize([3]f32{0, 0.1, -1}))
	testing.expectf(t, front > back + 80, "lit ribbon is brighter front-lit (%v) than backlit (%v)", front, back)
}

@(test)
particle_lists_given_between_frames_add_up :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 64, 48)
	if !initialized {return}
	r := &f.renderer
	camera := test_camera({0, 1, 4}, {0, -0.7, -4})
	emitter := test_emitter(9, {0, 0, 0})
	emitter.info.lifetime = {5, 5}
	for i in 0 ..< 3 {
		emitter.spawns = test_burst(10, u32(i) * 10)
		testing.expect(t, frame_emitters(f, &f.sync, {emitter}, 1.0 / 60))
	}
	emitter.spawns = {}
	// Frames without another list simulate what there is.
	for _ in 0 ..< 4 {
		particles_frame(&f.sync, &f.app)
		testing.expect(t, gpu.renderer_frame(r, {camera = camera}), r.error)
	}
	rhi.device_wait_idle(f.device)
	testing.expect_value(t, particles_alive(f), u32(30))
}

@(test)
particle_pool_keeps_its_size_when_the_device_refuses_another :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 64, 48)
	if !initialized {return}
	r := &f.renderer
	camera := test_camera({0, 1, 4}, {0, -0.7, -4})
	emitter := test_emitter(4, {0, 0, 0})
	emitter.info.lifetime = {5, 5}
	emitter.spawns = test_burst(10)
	// A world whose first capacity the device refuses has no pool, and says so.
	testing.expect(t, !frame_emitters(f, &f.sync, {emitter}, 1.0 / 60, max(u32)))
	testing.expect(t, f.sync.pool.slots == nil)
	for _ in 0 ..< 4 {
		testing.expect(t, frame_emitters(f, &f.sync, {emitter}, 1.0 / 60, 8192))
		emitter.spawns = {}
		testing.expect(t, gpu.renderer_frame(r, {camera = camera}), r.error)
	}
	rhi.device_wait_idle(f.device)
	testing.expect_value(t, particles_alive(f), u32(10))
	// Asked again, the refused capacity leaves the pool and its particles as they were.
	testing.expect(t, frame_emitters(f, &f.sync, {emitter}, 1.0 / 60, max(u32)))
	testing.expect_value(t, f.sync.pool.capacity, u32(8192))
	testing.expect(t, gpu.renderer_frame(r, {camera = camera}), r.error)
	rhi.device_wait_idle(f.device)
	testing.expect_value(t, particles_alive(f), u32(10))
	testing.expect(t, frame_emitters(f, &f.sync, {emitter}, 1.0 / 60, 4096))
	testing.expect_value(t, f.sync.pool.capacity, u32(4096))
}

// Each event starts its particles once, though the lists come two by two between frames.
@(test)
particle_events_start_once_when_lists_come_between_frames :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 64, 48)
	if !initialized {return}
	r := &f.renderer
	camera := test_camera({0, 1, 4}, {0, -0.7, -4})
	flash := test_emitter(1, {0, 0, 0})
	flash.info.lifetime = {0.02, 0.02}
	flash.info.trigger, flash.event_target, flash.info.sub_count = .Death, 2, 3
	flash.spawns = test_burst(8)
	sparks := test_emitter(2, {0, 0, 0})
	sparks.info.lifetime = {5, 5}
	testing.expect(t, frame_emitters(f, &f.sync, {flash, sparks}, 1.0 / 60))
	testing.expect(t, gpu.renderer_frame(r, {camera = camera}), r.error)
	flash.spawns = {}
	for _ in 0 ..< 8 {
		for _ in 0 ..< 2 {testing.expect(t, frame_emitters(f, &f.sync, {flash, sparks}, 1.0 / 120))}
		testing.expect(t, gpu.renderer_frame(r, {camera = camera}), r.error)
	}
	rhi.device_wait_idle(f.device)
	testing.expect_value(t, particles_alive(f), u32(24))
}

// A burst starts at one instant: its particles die together. Births spread
// over time die one after another, and those older than the frame (a
// prewarm) start as far into their life as they got.
@(test)
particle_births_start_at_their_instant :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 64, 48)
	if !initialized {return}
	r := &f.renderer
	camera := test_camera({0, 1, 4}, {0, -0.7, -4})
	DT :: f32(1.0 / 60)
	burst := test_emitter(1, {0, 0, 0})
	burst.info.lifetime = {0.1, 0.1}
	burst.spawns = test_burst(20)
	spread := test_emitter(2, {1, 0, 0})
	spread.info.lifetime = {0.4, 0.4}
	// Ages 0.375, 0.35 ... 0 at the end of the first frame: fifteen of them before it.
	spread.spawns[0] = {count = 16, per = 1, age = 0.375, spacing = 0.025}
	testing.expect(t, frame_emitters(f, &f.sync, {burst, spread}, DT))
	testing.expect(t, gpu.renderer_frame(r, {camera = camera}), r.error)
	burst.spawns = {}
	spread.spawns = {}
	// The particles alive after frames more: paused, the stats of the frames
	// that follow (two behind) count them as they were.
	alive_after :: proc(t: ^testing.T, f: ^Gpu_Fixture, camera: gpu.Camera, emitters: []Emitter_Desc, frames: int) -> u32 {
		r := &f.renderer
		for _ in 0 ..< frames {
			testing.expect(t, frame_emitters(f, &f.sync, emitters, DT))
			testing.expect(t, gpu.renderer_frame(r, {camera = camera}), r.error)
		}
		for &e in emitters {e.paused = true}
		for _ in 0 ..< 3 {
			testing.expect(t, frame_emitters(f, &f.sync, emitters, DT))
			testing.expect(t, gpu.renderer_frame(r, {camera = camera}), r.error)
		}
		for &e in emitters {e.paused = false}
		rhi.device_wait_idle(f.device)
		return particles_alive(f)
	}
	emitters := [2]Emitter_Desc{burst, spread}
	// Four frames on: the burst, 0.067 s old, all of it; the spread ones from 0.375 + 0.067 s, all but two.
	testing.expect_value(t, alive_after(t, f, camera, emitters[:], 4), u32(20 + 14))
	// Ten: the burst, 0.167 s old, gone at once; six spread ones gone.
	testing.expect_value(t, alive_after(t, f, camera, emitters[:], 6), u32(10))
}

// A long frame is simulated in steps: births and deaths inside it keep
// their times.
@(test)
particle_long_frames_take_several_steps :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 64, 48)
	if !initialized {return}
	r := &f.renderer
	camera := test_camera({0, 1, 4}, {0, -0.7, -4})
	emitter := test_emitter(1, {0, 0, 0})
	emitter.info.lifetime = {0.115, 0.115}
	// Twenty-five births 0.01 s apart over a frame of 0.25 s: those born in its last 0.115 s live.
	emitter.spawns[0] = {count = 25, per = 1, age = 0.24, spacing = 0.01}
	testing.expect(t, frame_emitters(f, &f.sync, {emitter}, 0.25))
	testing.expect(t, gpu.renderer_frame(r, {camera = camera}), r.error)
	testing.expect_value(t, f.sync.pool.steps, u32(8))
	emitter.spawns = {}
	for _ in 0 ..< 2 {
		testing.expect(t, frame_emitters(f, &f.sync, {emitter}, 0))
		testing.expect(t, gpu.renderer_frame(r, {camera = camera}), r.error)
	}
	rhi.device_wait_idle(f.device)
	testing.expect_value(t, particles_alive(f), u32(12))
}

// Another generation of an emitter starts it empty; a paused one keeps its
// particles as they are.
@(test)
particle_generations_restart_and_pauses_hold :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 64, 48)
	if !initialized {return}
	r := &f.renderer
	camera := test_camera({0, 1, 4}, {0, -0.7, -4})
	DT :: f32(1.0 / 60)
	held := test_emitter(1, {0, 0, 0})
	held.info.lifetime = {0.1, 0.1}
	held.spawns = test_burst(10)
	again := test_emitter(2, {1, 0, 0})
	again.info.lifetime = {5, 5}
	again.spawns = test_burst(7)
	testing.expect(t, frame_emitters(f, &f.sync, {held, again}, DT))
	testing.expect(t, gpu.renderer_frame(r, {camera = camera}), r.error)
	held.spawns = {}
	again.spawns = {}
	held.paused = true
	again.generation = 1
	for _ in 0 ..< 20 {
		testing.expect(t, frame_emitters(f, &f.sync, {held, again}, DT))
		testing.expect(t, gpu.renderer_frame(r, {camera = camera}), r.error)
	}
	rhi.device_wait_idle(f.device)
	testing.expect_value(t, particles_alive(f), u32(10))
}

// Each world keeps its particles while another one is drawn, and loses them
// when it goes.
@(test)
particle_worlds_keep_their_own_pools :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 64, 48)
	if !initialized {return}
	r := &f.renderer
	camera := test_camera({0, 1, 4}, {0, -0.7, -4})
	DT :: f32(1.0 / 60)
	edit := test_emitter(5, {0, 0, 0})
	edit.info.lifetime = {5, 5}
	edit.spawns = test_burst(11)
	play := test_emitter(5, {0, 0, 0}) // the same id, in another world
	play.info.lifetime = {5, 5}
	play.spawns = test_burst(4)
	other: Particle_Sync
	defer particle_sync_free(&other)
	edit_world, play_world := core.World_Id{index = 1}, core.World_Id{index = 2}
	f.sync.world, other.world = erender.world_key(edit_world), erender.world_key(play_world)
	draw :: proc(t: ^testing.T, f: ^Gpu_Fixture, sync: ^Particle_Sync, emitter: Emitter_Desc, camera: gpu.Camera) {
		gpu.scene_world(&f.renderer, sync.world)
		testing.expect(t, frame_emitters(f, sync, {emitter}, DT))
		testing.expect(t, gpu.renderer_frame(&f.renderer, {camera = camera}), f.renderer.error)
	}
	draw(t, f, &f.sync, edit, camera)
	draw(t, f, &other, play, camera)
	edit.spawns = {}
	play.spawns = {}
	for _ in 0 ..< 3 {draw(t, f, &other, play, camera)}
	rhi.device_wait_idle(f.device)
	testing.expect_value(t, particles_alive(f), u32(4))
	for _ in 0 ..< 3 {draw(t, f, &f.sync, edit, camera)}
	rhi.device_wait_idle(f.device)
	testing.expect_value(t, particles_alive(f), u32(11))
	testing.expect(t, erender.buffer_release(f.app.renderer, edit_world, "vfx particles"))
	testing.expect(t, !erender.buffer_release(f.app.renderer, edit_world, "vfx particles"))
	pool_release(f.app.renderer, edit_world, &f.sync.pool)
	pool_free(&f.sync.pool)
	for _ in 0 ..< 3 {draw(t, f, &f.sync, edit, camera)}
	rhi.device_wait_idle(f.device)
	testing.expect_value(t, particles_alive(f), u32(0))
}

// The Vfx program Orbit of the plugin keeps the particles it starts on their circle, where
// the gravity of their effect would take them down.
@(test)
particle_programs_move_and_keep_their_particles :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 96, 64, taa = false)
	if !initialized {return}
	r := &f.renderer
	gpu.scene_set_environment(r,{},{sky = {0.02, 0.02, 0.02}})
	gpu.scene_update(r,0,{{object_id = 1, mesh = f.cube, transform = trs({0, -1.6, 0}, {12, 0.2, 12}), tint = {0.1, 0.1, 0.1}}},true)
	camera := test_camera({0, 3, 3}, {0, -3, -3})
	program := erender.program_find(&f.assets, "Orbit", .Vfx)
	testing.expect(t, program != nil, "the plugin has the Vfx program Orbit")
	if program == nil {return}
	testing.expect(t, program.attributes > 0 && program.attributes <= erender.PARTICLE_ATTRIBUTE_BYTES)
	ring := test_emitter(1, {0, 0, 0})
	ring.capacity, ring.info.lifetime, ring.info.size = 256, {5, 5}, {0.15, 0.15}
	ring.info.shape, ring.info.shape_size, ring.info.shell = .Circle, {1, 1, 1}, 1
	ring.info.acceleration = {0, -9.8, 0}
	// Its speed is a value of the instance, as a game gives it; a name the program does not declare is refused.
	base.text_set(ring.info.program[:], "Orbit")
	override: Particle_Override
	testing.expect_value(t, value_set(&override, "parameters.heat", f32(1)), Error.None)
	testing.expect(t, particle_program_check(&f.assets, &ring.info, nil, &override, &ring.program) != "")
	value_remove(&override, "parameters.heat")
	testing.expect_value(t, value_set(&override, "parameters.speed", f32(3)), Error.None)
	testing.expect_value(t, particle_program_check(&f.assets, &ring.info, nil, &override, &ring.program), "")
	speed := erender.program_parameter(program, "speed")
	testing.expect(t, speed != nil && ring.program.parameters[speed.offset / 16][(speed.offset % 16) / 4] == 3)
	DT :: f32(1.0 / 60)
	for i in 0 ..< 40 {
		ring.spawns = test_burst(200) if i == 0 else {}
		testing.expect(t, frame_emitters(f, &f.sync, {ring}, DT))
		testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = f32(i) * DT}), r.error)
	}
	rhi.device_wait_idle(f.device)
	testing.expect_value(t, particles_alive(f), u32(200))
	// Orbit has no rebase, whose stage is not generated: it asks for no stage the shaders lack.
	_, missing := gpu.renderer_shaders_missing(r)
	testing.expect_value(t, missing, "")
	if pixels, w, ok := capture_pixels(t, r); ok {
		on := pixel(pixels, w, project(r, camera, {1, 0, 0}))
		below := pixel(pixels, w, project(r, camera, {1, -1.2, 0}))
		testing.expectf(t, on[0] > below[0] + 60, "the ring %v stays where gravity would have left it %v", on, below)
	}
}


// A Surface shape starts its particles on the triangles of its surface,
// wherever the emitter is.
@(test)
particle_surface_shape_starts_particles_on_its_mesh :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 96, 64, taa = false)
	if !initialized {return}
	r := &f.renderer
	gpu.scene_set_environment(r,{},{sky = {0.02, 0.02, 0.02}})
	gpu.scene_update(r,0,{{object_id = 1, mesh = f.cube, transform = trs({0, -1, 0}, {12, 0.2, 12}), tint = {0.05, 0.05, 0.05}}},true)
	camera := test_camera({0, 1, 5}, {0, -0.5, -5})
	shell := test_emitter(1, {-2.5, 2, 0})
	shell.capacity, shell.info.lifetime, shell.info.size = 512, {5, 5}, {0.12, 0.12}
	shell.info.shape = .Surface
	box := trs({1.2, 0.5, 0}, {0.8, 0.8, 0.8})
	shell.resources = test_resources(&f.sync, {kind = .Surface, mesh = f.cube, triangles = f.cube_primitives, transform = box, previous = box})
	DT :: f32(1.0 / 60)
	for i in 0 ..< 8 {
		shell.spawns = test_burst(400) if i == 0 else {}
		testing.expect(t, frame_emitters(f, &f.sync, {shell}, DT))
		testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = f32(i) * DT}), r.error)
	}
	rhi.device_wait_idle(f.device)
	testing.expect_value(t, particles_alive(f), u32(400))
	if pixels, w, ok := capture_pixels(t, r); ok {
		on := pixel(pixels, w, project(r, camera, {1.2, 0.9, 0.4}))
		emitter := pixel(pixels, w, project(r, camera, {-2.5, 2, 0}))
		testing.expectf(t, on[0] > emitter[0] + 60, "the box %v glows with its particles, the emitter %v does not", on, emitter)
	}
}

// A program keeps its particles on the triangles of a surface it reads as the
// surface moves (testdata/stick.slang).
@(test)
particle_programs_follow_a_surface_that_moves :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 96, 64, taa = false)
	if !initialized {return}
	r := &f.renderer
	gpu.scene_set_environment(r,{},{sky = {0.02, 0.02, 0.02}})
	gpu.scene_update(r,0,{{object_id = 1, mesh = f.cube, transform = trs({0, -1, 0}, {12, 0.2, 12}), tint = {0.05, 0.05, 0.05}}},true)
	camera := test_camera({0, 1, 5}, {0, -0.5, -5})
	program := erender.program_find(&f.assets, "Stick", .Vfx)
	if !testing.expect(t, program != nil && len(program.resources) == 1 && program.resources[0].kind == .Surface, "testdata has the Vfx program Stick, which reads a surface") {return}
	sticky := test_emitter(1, {0, 3, 0})
	sticky.capacity, sticky.info.lifetime, sticky.info.size = 512, {5, 5}, {0.12, 0.12}
	sticky.program = {id = program.id, parameters = transmute([16][4]f32)erender.program_defaults(program), attributes = u32(program.attributes)}
	base.text_set(sticky.info.program[:], program.name)
	DT :: f32(1.0 / 60)
	place :: proc(x: f32) -> matrix[4, 4]f32 {return trs({x, 0.5, 0}, {0.6, 0.6, 0.6})}
	for i in 0 ..< 40 {
		x := -1.5 + f32(i) * 3.0 / 39
		clear(&f.sync.resources)
		sticky.resources = test_resources(&f.sync, {}, {kind = .Surface, mesh = f.cube, triangles = f.cube_primitives, transform = place(x), previous = place(max(x - 3.0 / 39, -1.5))})
		sticky.spawns = test_burst(300) if i == 0 else {}
		testing.expect(t, frame_emitters(f, &f.sync, {sticky}, DT))
		testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = f32(i) * DT}), r.error)
	}
	rhi.device_wait_idle(f.device)
	testing.expect_value(t, particles_alive(f), u32(300))
	if pixels, w, ok := capture_pixels(t, r); ok {
		now := pixel(pixels, w, project(r, camera, {1.5, 0.5, 0.31}))
		before := pixel(pixels, w, project(r, camera, {-1.5, 0.5, 0.31}))
		testing.expectf(t, now[0] > before[0] + 60, "the particles %v went with the surface, away from where it started %v", now, before)
	}
}

// An emitter of a channel starts particles of its effect where each birth a
// game gives the channel is, as many as it asks for.
@(test)
particle_channel_births_start_where_the_game_says :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 96, 64, taa = false)
	if !initialized {return}
	r := &f.renderer
	gpu.scene_set_environment(r,{},{sky = {0.02, 0.02, 0.02}})
	gpu.scene_update(r,0,{{object_id = 1, mesh = f.cube, transform = trs({0, -1, 0}, {12, 0.2, 12}), tint = {0.05, 0.05, 0.05}}},true)
	camera := test_camera({0, 1, 5}, {0, -0.5, -5})
	impacts := test_emitter(1, {0, 3, 0})
	impacts.capacity, impacts.info.lifetime, impacts.info.size = 512, {5, 5}, {0.15, 0.15}
	impacts.info.shape, impacts.info.shape_size = .Sphere, {0.1, 0.1, 0.1}
	DT :: f32(1.0 / 60)
	for i in 0 ..< 8 {
		clear(&f.sync.births)
		if i == 0 {
			append(&f.sync.births, Gpu_Birth{position = {-1.5, 0.5, 0}, size = 1, color = {1, 1, 1, 1}, count = 40, number = 0})
			append(&f.sync.births, Gpu_Birth{position = {1.5, 0.5, 0}, size = 1, color = {1, 1, 1, 1}, count = 60, number = 1})
		}
		impacts.births = {0, u32(len(f.sync.births))}
		testing.expect(t, frame_emitters(f, &f.sync, {impacts}, DT))
		testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = f32(i) * DT}), r.error)
	}
	rhi.device_wait_idle(f.device)
	testing.expect_value(t, particles_alive(f), u32(100))
	if pixels, w, ok := capture_pixels(t, r); ok {
		left := pixel(pixels, w, project(r, camera, {-1.5, 0.5, 0}))
		right := pixel(pixels, w, project(r, camera, {1.5, 0.5, 0}))
		emitter := pixel(pixels, w, project(r, camera, {0, 3, 0}))
		testing.expectf(t, left[0] > emitter[0] + 60 && right[0] > emitter[0] + 60, "the births %v %v glow, the emitter %v does not", left, right, emitter)
	}
}

// The Surface shape of a skin starts its particles on its triangles as the
// renderer poses them, not where its file places them.
@(test)
particle_surface_shape_starts_particles_on_the_posed_skin :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 96, 64, taa = false)
	if !initialized {return}
	r := &f.renderer
	identity: matrix[4, 4]f32 = 1
	// Posed: the skin one metre up.
	cube := host.assets_shape(&f.assets, .Cube)
	influences := make([]erender.Skin_Influence, cube.vertex_count, context.temp_allocator)
	for &influence in influences {influence.weights[0] = 255}
	posed, made := erender.skin_create(f.app.renderer, f.cube, influences, 2)
	if !testing.expect(t, made, r.error) {return}
	up := moved({0, 1, 0})
	testing.expect(t, erender.skin_update(f.app.renderer, posed, {up, up}, reset_motion = true))
	gpu.scene_set_environment(r,{},{sky = {0.02, 0.02, 0.02}})
	gpu.scene_update(r,0,{{object_id = 1, mesh = f.cube, transform = trs({0, -1, 0}, {12, 0.2, 12}), tint = {0.05, 0.05, 0.05}}},true)
	camera := test_camera({0, 1, 5}, {0, -0.5, -5})
	onto := test_emitter(2, {2.5, 2, 0})
	onto.capacity, onto.info.lifetime, onto.info.size = 512, {5, 5}, {0.12, 0.12}
	onto.info.shape = .Surface
	erender.pose_mark_external_read(f.app.renderer, posed)
	onto.resources = test_resources(&f.sync, {kind = .Surface, mesh = f.cube, pose_slot = erender.pose_header_word(f.app.renderer, posed), posed = true, triangles = f.cube_primitives, transform = identity, previous = identity})
	DT :: f32(1.0 / 60)
	for i in 0 ..< 8 {
		onto.spawns = test_burst(400) if i == 0 else {}
		testing.expect(t, frame_emitters(f, &f.sync, {onto}, DT))
		testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = f32(i) * DT}), r.error)
	}
	rhi.device_wait_idle(f.device)
	testing.expect_value(t, particles_alive(f), u32(400))
	if pixels, w, ok := capture_pixels(t, r); ok {
		skin := pixel(pixels, w, project(r, camera, {0, 1, 0.5}))
		unposed := pixel(pixels, w, project(r, camera, {0, -0.2, 0.5}))
		beside := pixel(pixels, w, project(r, camera, {2.5, 2, 0}))
		testing.expectf(t, skin[0] > beside[0] + 60 && skin[0] > unposed[0] + 60, "the posed skin %v glows with its particles, its bind pose %v and the emitter %v do not", skin, unposed, beside)
	}
}

// A program reads the bones a resource binds directly from the renderer's
// persistent GPU skin_joints buffer: each in the world, moving at its velocity,
// with its parent, its scale and its turn, those several emitters read gathered
// once; past the bones, or with none bound, it reads none (testdata/bone_probe.slang).
@(test)
particle_programs_read_the_bones_of_a_skeleton :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 96, 64, taa = false)
	if !initialized {return}
	r := &f.renderer
	camera := test_camera({0, 1, 5}, {0, -0.5, -5})
	program := erender.program_find(&f.assets, "Bone_Probe", .Vfx)
	if !testing.expect(t, program != nil && len(program.resources) == 1 && program.resources[0].kind == .Bones, "testdata has the Vfx program Bone_Probe, which reads bones") {return}
	cube := host.assets_shape(&f.assets, .Cube)
	influences := make([]erender.Skin_Influence, cube.vertex_count, context.temp_allocator)
	for &influence in influences {influence.weights[0] = 255}
	posed, made := erender.skin_create(f.app.renderer, f.cube, influences, 3)
	if !testing.expect(t, made, r.error) {return}
	// A root, a z-mirrored spine turning 0.5 -> 0.75 rad about z in 0.25 s (1 rad/s),
	// and a hand moving +1 m along y in 0.25 s (+4 m/s), with non-identity bind poses.
	rig := core.Entity(7)
	DT :: f32(0.25)
	bind_mats := [3]mm.Mat4{
		mm.MAT4_IDENTITY,
		mm.transform_matrix({{0, 0.5, 0}, 1, {1, 1, 1}}),
		mm.transform_matrix({{0.5, 0, 0}, 1, {1, 1, 1}}),
	}
	binds := [3]Gpu_Bone_Bind{
		{bind = mm.mat4_rows(bind_mats[0]), parent = max(u32)},
		{bind = mm.mat4_rows(bind_mats[1]), parent = 0},
		{bind = mm.mat4_rows(bind_mats[2]), parent = 1},
	}
	prev_pose := [3]mm.Transform{
		{{0, 1, 0}, 1, {1, 1, 1}},
		{{0, 2, 0}, mm.quat_axis_angle({0, 0, 1}, 0.5), {1.5, 2, -1}},
		{{1, 1, 0}, 1, {2, 2.5, 3}},
	}
	pose := prev_pose
	pose[1].rotation = mm.quat_axis_angle({0, 0, 1}, 0.75)
	pose[2].position.y += 1
	// Skin joints hold pose * inverse(bind); particle_bones multiplies back by bind.
	prev_skin, curr_skin: [3]mm.Mat4
	for i in 0 ..< 3 {
		inv_bind := linalg.inverse(bind_mats[i])
		prev_skin[i] = mm.transform_matrix(prev_pose[i]) * inv_bind
		curr_skin[i] = mm.transform_matrix(pose[i]) * inv_bind
	}
	// A pose made again keeps no motion until a frame has drawn it: the frames below draw it where
	// it was, and the one read back where it is 0.25 s later.
	testing.expect(t, erender.skin_update(f.app.renderer, posed, prev_skin[:], reset_motion = true))
	probe_emitter :: proc(t: ^testing.T, f: ^Gpu_Fixture, id: u64, at: [3]f32) -> (desc: Emitter_Desc, ok: bool) {
		desc = test_emitter(id, at)
		desc.info.lifetime = {100, 100}
		base.text_set(desc.info.program[:], "Bone_Probe")
		ok = testing.expect_value(t, particle_program_check(&f.assets, &desc.info, nil, nil, &desc.program), "")
		return
	}
	probe, probe_ok := probe_emitter(t, f, 1, {0, 5, 0})
	unbound, unbound_ok := probe_emitter(t, f, 2, {10, 0, 0})
	if !probe_ok || !unbound_ok || !testing.expect(t, probe.program.moves) {return}
	for i in 0 ..< 4 {
		clear(&f.sync.resources);clear(&f.sync.bone_sources);f.sync.bones_used = 0
		body := bones_resource_of_pose(&f.sync, f.app.renderer, rig, posed, mm.MAT4_IDENTITY, mm.MAT4_IDENTITY, binds[:])
		testing.expect_value(t, bones_resource_of_pose(&f.sync, f.app.renderer, rig, posed, mm.MAT4_IDENTITY, mm.MAT4_IDENTITY, binds[:]), body)
		testing.expect_value(t, f.sync.bones_used, u32(3))
		probe.resources = test_resources(&f.sync, {}, body)
		probe.spawns = test_burst(4) if i == 0 else {}
		unbound.spawns = test_burst(2) if i == 0 else {}
		testing.expect(t, frame_emitters(f, &f.sync, {probe, unbound}, DT))
		testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = f32(i) * DT}), r.error)
	}
	// Keep the same bone_sources bound for the readback frame, which moves the skin.
	testing.expect(t, erender.skin_update(f.app.renderer, posed, curr_skin[:]))
	clear(&f.sync.resources);clear(&f.sync.bone_sources);f.sync.bones_used = 0
	body := bones_resource_of_pose(&f.sync, f.app.renderer, rig, posed, mm.MAT4_IDENTITY, mm.MAT4_IDENTITY, binds[:])
	probe.resources = test_resources(&f.sync, {}, body)
	probe.spawns, unbound.spawns = {}, {}
	read := test_frame_read(t, f, {probe, unbound}, DT, camera, 4 * DT, {pool_buffer(&f.sync.pool, .Particles), world_buffer(&f.sync)})
	if read[0] == nil || read[1] == nil {return}
	unpacked := mem.slice_data_cast([]Gpu_Bone, read[1][bones_base(&f.sync):][:3 * size_of(Gpu_Bone)])
	seen: [3]bool
	missing := 0
	for p in mem.slice_data_cast([]Gpu_Particle, read[0]) {
		if p.lifetime < 50 {continue}
		if p.rotation == -2 {
			testing.expectf(t, p.position == {0, 5, 0} && p.spin == 3 || p.position == {10, 0, 0}, "a bone past those of the resource or of none is not valid: %v", p)
			missing += 1
			continue
		}
		i := int(p.spin)
		if !testing.expectf(t, i >= 0 && i < 3 && !seen[i], "bone %v once", p.spin) {continue}
		seen[i] = true
		bone := unpacked[i]
		testing.expectf(t, linalg.length(p.position - bone.position) < 1e-4 && linalg.length(bone.position - pose[i].position) < 1e-4, "bone %d is at %v, unpacked at %v", i, p.position, bone.position)
		testing.expectf(t, linalg.length(p.velocity - bone.velocity) < 1e-4, "bone %d moves at %v, unpacked %v", i, p.velocity, bone.velocity)
		testing.expect_value(t, p.rotation, binds[i].parent == max(u32) ? f32(-1) : f32(binds[i].parent))
		scale := [3]f32{transmute(f32)p.seed, p.size - 10, p.lifetime - 100}
		testing.expectf(t, linalg.length(scale - pose[i].scale) < 1e-4 && abs(p.age - 1 - pose[i].rotation.z) < 1e-4, "bone %d: scale %v (want %v) and turn.z %v (want %v)", i, scale, pose[i].scale, p.age - 1, pose[i].rotation.z)
	}
	testing.expect_value(t, seen, [3]bool{true, true, true})
	testing.expect_value(t, missing, 3)
	testing.expectf(t, linalg.length(unpacked[2].velocity - {0, 4, 0}) < 1e-3, "hand velocity %v", unpacked[2].velocity)
	testing.expectf(t, linalg.length(unpacked[1].angular - {0, 0, 1}) < 1e-3 && linalg.length(unpacked[2].angular) < 1e-4, "the spine turns at %v rad/s, the hand at %v", unpacked[1].angular, unpacked[2].angular)
}

// A program reads a transform resource directly and interpolated at t in [0, 1]
// (shortest-hemisphere rotation between previous and current), returns valid=false
// when unbound, and never produces NaN from particle_turn_of when Y is degenerate
// and X lies along +Z or -Z (testdata/transform_probe.slang).
@(test)
particle_programs_read_transform_resources_and_degenerate_turns :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 96, 64, taa = false)
	if !initialized {return}
	r := &f.renderer
	camera := test_camera({0, 1, 5}, {0, -0.5, -5})
	program := erender.program_find(&f.assets, "Transform_Probe", .Vfx)
	if !testing.expect(t, program != nil && len(program.resources) == 1 && program.resources[0].kind == .Transform, "testdata has the Vfx program Transform_Probe, which reads a transform") {return}
	probe_emitter :: proc(t: ^testing.T, f: ^Gpu_Fixture, id: u64, at: [3]f32) -> (desc: Emitter_Desc, ok: bool) {
		desc = test_emitter(id, at)
		desc.info.lifetime = {100, 100}
		base.text_set(desc.info.program[:], "Transform_Probe")
		ok = testing.expect_value(t, particle_program_check(&f.assets, &desc.info, nil, nil, &desc.program), "")
		return
	}
	interpolated, ok0 := probe_emitter(t, f, 1, {0, 5, 0})
	degenerate, ok1 := probe_emitter(t, f, 2, {5, 5, 0})
	unbound, ok2 := probe_emitter(t, f, 3, {10, 0, 0})
	if !ok0 || !ok1 || !ok2 {return}
	// +150 deg to -150 deg around +Y crosses 180 deg by shortest arc (60 deg), not 0 deg.
	prev_tr := mm.Transform{position = {1, 2, 3}, rotation = mm.quat_axis_angle({0, 1, 0}, 150 * mm.RAD_PER_DEG), scale = {1, 2, 3}}
	curr_tr := mm.Transform{position = {5, 6, 7}, rotation = mm.quat_axis_angle({0, 1, 0}, -150 * mm.RAD_PER_DEG), scale = {3, 6, 9}}
	// Degenerate Y column with X along +Z (world) and -Z (previous): previously produced NaN in particle_turn_of.
	pos_z, neg_z: matrix[4, 4]f32
	pos_z[2, 0], pos_z[1, 2], pos_z[0, 3], pos_z[1, 3], pos_z[3, 3] = 1, 1, 2, 1, 1
	neg_z[2, 0], neg_z[1, 2], neg_z[0, 3], neg_z[1, 3], neg_z[3, 3] = -1, 1, -2, 1, 1
	DT :: f32(1.0 / 60)
	for i in 0 ..< 4 {
		clear(&f.sync.resources)
		interpolated.resources = test_resources(&f.sync, {}, Resource_Desc{kind = .Transform, transform = mm.transform_matrix(curr_tr), previous = mm.transform_matrix(prev_tr)})
		degenerate.resources = test_resources(&f.sync, {}, Resource_Desc{kind = .Transform, transform = pos_z, previous = neg_z})
		interpolated.spawns = test_burst(5) if i == 0 else {}
		degenerate.spawns = test_burst(5) if i == 0 else {}
		unbound.spawns = test_burst(2) if i == 0 else {}
		testing.expect(t, frame_emitters(f, &f.sync, {interpolated, degenerate, unbound}, DT))
		testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = f32(i) * DT}), r.error)
	}
	read := test_frame_read(t, f, {interpolated, degenerate, unbound}, DT, camera, 4 * DT, {pool_buffer(&f.sync.pool, .Particles), {}})
	if read[0] == nil {return}
	interp_slot := u32(pool_slot_find(&f.sync.pool, 1))
	degen_slot := u32(pool_slot_find(&f.sync.pool, 2))
	unbound_slot := u32(pool_slot_find(&f.sync.pool, 3))
	seen_interp, seen_degen: [5]bool
	seen_unbound := 0
	quat_close :: proc(a: [4]f32, b: mm.Quat) -> bool {
		dot := a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w
		return abs(abs(dot) - 1) < 1e-4
	}
	for p in mem.slice_data_cast([]Gpu_Particle, read[0]) {
		if p.lifetime != 100 {continue}
		switch p.emitter {
		case unbound_slot:
			testing.expectf(t, p.rotation == -2 && p.position == {10, 0, 0}, "unbound transform must be invalid: %v", p)
			seen_unbound += 1
		case interp_slot:
			slot := int(p.seed)
			if !testing.expectf(t, slot >= 0 && slot < 5 && !seen_interp[slot], "interp slot %d once", slot) {continue}
			seen_interp[slot] = true
			rot := [4]f32{p.age - 10, p.size - 10, p.rotation - 10, p.spin - 10}
			want_positions := [5][3]f32{{1, 2, 3}, {3, 4, 5}, {5, 6, 7}, {5, 6, 7}, {1, 2, 3}}
			want_scales := [5][3]f32{{1, 2, 3}, {2, 4, 6}, {3, 6, 9}, {3, 6, 9}, {1, 2, 3}}
			want_rots := [5]mm.Quat{prev_tr.rotation, mm.quat_axis_angle({0, 1, 0}, mm.PI), curr_tr.rotation, curr_tr.rotation, prev_tr.rotation}
			want_pos := want_positions[slot]
			want_scale := want_scales[slot]
			want_rot := want_rots[slot]
			testing.expectf(t, linalg.length(p.position - want_pos) < 1e-4, "slot %d pos %v, want %v", slot, p.position, want_pos)
			testing.expectf(t, linalg.length(p.velocity - want_scale) < 1e-4, "slot %d scale %v, want %v", slot, p.velocity, want_scale)
			testing.expectf(t, quat_close(rot, want_rot), "slot %d rot %v, want %v", slot, rot, want_rot)
		case degen_slot:
			slot := int(p.seed)
			if !testing.expectf(t, slot >= 0 && slot < 5 && !seen_degen[slot], "degen slot %d once", slot) {continue}
			seen_degen[slot] = true
			rot := [4]f32{p.age - 10, p.size - 10, p.rotation - 10, p.spin - 10}
			finite := !math.is_nan(rot.x) && !math.is_nan(rot.y) && !math.is_nan(rot.z) && !math.is_nan(rot.w)
			testing.expectf(t, finite && abs(linalg.length(rot) - 1) < 1e-4, "degenerate slot %d produced non-unit/NaN quat %v", slot, rot)
			q := quaternion(w = rot.w, x = rot.x, y = rot.y, z = rot.z)
			if slot == 2 || slot == 3 {
				testing.expectf(t, linalg.length(mm.quat_rotate(q, {1, 0, 0}) - {0, 0, 1}) < 1e-4, "degenerate +Z slot %d axis %v", slot, mm.quat_rotate(q, {1, 0, 0}))
			} else if slot == 0 || slot == 4 {
				testing.expectf(t, linalg.length(mm.quat_rotate(q, {1, 0, 0}) - {0, 0, -1}) < 1e-4, "degenerate -Z slot %d axis %v", slot, mm.quat_rotate(q, {1, 0, 0}))
			}
		}
	}
	testing.expect_value(t, seen_interp, [5]bool{true, true, true, true, true})
	testing.expect_value(t, seen_degen, [5]bool{true, true, true, true, true})
	testing.expect_value(t, seen_unbound, 2)
}

@(private = "file")
moved :: proc(offset: [3]f32) -> matrix[4, 4]f32 {
	m: matrix[4, 4]f32 = 1
	m[0, 3], m[1, 3], m[2, 3] = offset.x, offset.y, offset.z
	return m
}

// What a test reads back of the buffers of a world at the end of a frame.
@(private = "file")
Test_Read :: struct {
	sync:    ^Particle_Sync,
	buffers: [2]erender.Buffer_Desc,
}

@(private = "file")
TEST_READ_NAMES :: [2]string{"vfx test read 0", "vfx test read 1"}

@(private = "file")
test_read_pass :: proc(pass: ^erender.Pass, user: rawptr) {
	read := cast(^Test_Read)user
	if pass.world != read.sync.world {return}
	names := TEST_READ_NAMES
	for b, i in read.buffers {
		if b.size > 0 {erender.pass_readback(pass, b, 0, {names[i], b.size})}
	}
}

// The frame of the emitters, with the buffers read back at its end: what
// they held, once the frames in flight are done.
@(private = "file")
test_frame_read :: proc(t: ^testing.T, f: ^Gpu_Fixture, emitters: []Emitter_Desc, dt: f32, camera: gpu.Camera, time: f32, buffers: [2]erender.Buffer_Desc) -> (read: [2][]u8) {
	r := &f.renderer
	testing.expect(t, frame_emitters(f, &f.sync, emitters, dt))
	f.reader = {sync = &f.sync, buffers = buffers}
	erender.frame_node(f.app.renderer,{stage=.Simulate,name="test read pass",record=test_read_pass,user=&f.reader})
	testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = time}), r.error)
	for i in 0 ..< rhi.MAX_FRAMES_IN_FLIGHT + 1 {
		testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = time}), r.error)
	}
	names := TEST_READ_NAMES
	for b, i in buffers {
		if b.size == 0 {continue}
		data, _, ok := gpu.readback(r, f.sync.world, names[i])
		if testing.expectf(t, ok && len(data) == int(b.size), "%s came back", names[i]) {read[i] = data}
	}
	return
}

// The needs of an effect whose program is name, its program, and its rows of
// resources and stages, as particles_sync gives them.
@(private = "file")
test_program :: proc(t: ^testing.T, f: ^Gpu_Fixture, desc: ^Emitter_Desc, name: string, resources: ..Resource_Desc) -> bool {
	base.text_set(desc.info.program[:], name)
	needs: Program_Needs
	if !testing.expectf(t, particle_program_check(&f.assets, &desc.info, nil, nil, &desc.program, &needs) == "", "testdata has the Vfx program %s", name) {return false}
	rows: [RESOURCE_ROWS]Resource_Desc
	copy(rows[1:], resources)
	desc.resources = test_resources(&f.sync, ..rows[:])
	problems: core.Problems
	desc.stages = emitter_stages(&f.sync, &needs, desc.resources, desc.id, core.Entity(desc.id), &problems)
	return testing.expect(t, desc.stages > 0, "its stages have rows")
}

// A grid of the world, as grids_sync makes it, drawn as a volume when one is given.
@(private = "file")
test_grid :: proc(f: ^Gpu_Fixture, name: string, cells: [3]u32, cell_size: f32, layers: u32, first: [3]i32, volume: Maybe(Particle_Volume) = nil) -> u32 {
	medium, drawn := volume.?
	append(&f.sync.grids.entries, Grid_Entry{entity = core.Entity(len(f.sync.grids.entries) + 100), name = base.name_hash(name), cells = cells, layers = layers, cell_size = cell_size, first = first, cleared = first, volume = medium, has_volume = drawn})
	f.sync.grids.layout = 0
	grids_place(&f.sync.grids, u64(len(f.sync.grids.entries)))
	return u32(len(f.sync.grids.entries) - 1)
}

// The floats of a layer of the cells of a grid in what the world buffer read back: the
// copy that holds what the last stage left.
@(private = "file")
test_grid_values :: proc(f: ^Gpu_Fixture, world: []u8, grid: u32) -> []f32 {
	entry := f.sync.grids.entries[grid]
	base := grids_base(&f.sync)
	parity := (cast(^u32)&world[base + grid * 4])^ & 1
	cells := grid_cells(entry.cells)
	values := make([]f32, cells, context.temp_allocator)
	for at in 0 ..< cells {
		address := base + entry.offset + ((parity * cells + at) * entry.layers) * 16
		values[at] = (cast(^f32)&world[address])^
	}
	return values
}

// Each iteration of a stage over a grid reads what the one before left:
// five of them add five to every cell a step.
@(test)
particle_grid_stages_iterate_over_what_the_one_before_left :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 64, 48, taa = false)
	if !initialized {return}
	camera := test_camera({0, 1, 5}, {0, -0.5, -5})
	grid := test_grid(f, "counts", {4, 1, 3}, 0.5, 1, {-2, 0, -1})
	tally := test_emitter(1, {0, 0.5, 0})
	if !test_program(t, f, &tally, "Tally", Resource_Desc{kind = .Grid, first = grid}) {return}
	DT :: f32(1.0 / 60)
	FRAMES :: 6
	world: []u8
	for i in 0 ..< FRAMES {
		if i + 1 < FRAMES {
			testing.expect(t, frame_emitters(f, &f.sync, {tally}, DT))
			testing.expect(t, gpu.renderer_frame(&f.renderer, {camera = camera, time = f32(i) * DT}), f.renderer.error)
			continue
		}
		world = test_frame_read(t, f, {tally}, DT, camera, f32(i) * DT, {world_buffer(&f.sync), {}})[0]
	}
	if world == nil {return}
	for value, at in test_grid_values(f, world, grid) {
		testing.expectf(t, value == 5 * FRAMES, "cell %d holds %v after %d steps of five iterations", at, value, FRAMES)
	}
}

// Particles splat into a grid, a stage over its cells keeps what they splat,
// and they sample it back where they are.
@(test)
particle_splats_go_into_a_grid_that_particles_sample :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 64, 48, taa = false)
	if !initialized {return}
	camera := test_camera({0, 1, 5}, {0, -0.5, -5})
	// Cells of half a metre; the middle of cell (1, 0, 0) is at x 0.75.
	grid := test_grid(f, "heat", {4, 1, 1}, 0.5, 1, {-2, 0, 0})
	hot := test_emitter(1, {0.75, 0.25, 0.25})
	hot.capacity, hot.info.lifetime = 64, {5, 5}
	if !test_program(t, f, &hot, "Spread", Resource_Desc{kind = .Grid, first = grid}) {return}
	hot.program.parameters[0][0] = 1
	DT :: f32(1.0 / 60)
	FRAMES :: 4
	world: []u8
	for i in 0 ..< FRAMES {
		hot.spawns = test_burst(10) if i == 0 else {}
		if i + 1 < FRAMES {
			testing.expect(t, frame_emitters(f, &f.sync, {hot}, DT))
			testing.expect(t, gpu.renderer_frame(&f.renderer, {camera = camera, time = f32(i) * DT}), f.renderer.error)
			continue
		}
		world = test_frame_read(t, f, {hot}, DT, camera, f32(i) * DT, {world_buffer(&f.sync), {}})[0]
	}
	if world == nil {return}
	values := test_grid_values(f, world, grid)
	// The cell of x 0.75 wraps to (0.75 / 0.5) mod 4 = 1.
	for value, at in values {
		want: f32 = 10 * FRAMES if at == 1 else 0
		testing.expectf(t, abs(value - want) < 1e-3, "cell %d holds %v, not %v", at, value, want)
	}
}

@(test)
despawned_world_particles_drain_before_releasing_their_slot :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 64, 48)
	if !initialized {return}
	pool := &f.sync.pool
	emitter := test_emitter(1, {0, 0, 0})
	emitter.info.lifetime = {0.4, 0.4}
	emitter.spawns = test_burst(1)
	camera := gpu.Camera{position = {0, 0, 4}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60}
	DT :: f32(0.05)
	testing.expect(t, frame_emitters(f, &f.sync, {emitter}, DT))
	testing.expect(t, gpu.renderer_frame(&f.renderer, {camera = camera}), f.renderer.error)
	pool_orphan(pool, emitter.id)
	for i in 1 ..< 16 {
		testing.expect(t, pool_frame(pool, DT, CAPACITY, erender.max_storage_range(&f.app), false, false))
		testing.expect(t, particles_frame(&f.sync, &f.app))
		testing.expect(t, gpu.renderer_frame(&f.renderer, {camera = camera, time = f32(i) * DT}), f.renderer.error)
		rhi.device_wait_idle(f.device)
		pool_drain(pool, f.app.renderer, {index = 1})
		if i == 5 {
			testing.expect(t, pool_slot_find(pool, emitter.id) >= 0)
			testing.expect_value(t, particles_alive(f), u32(1))
		}
	}
	testing.expect_value(t, pool_slot_find(pool, emitter.id), -1)
}

// A grid drawn as a volume: a ball of density that glows, over the scene.
@(test)
particle_volumes_draw_the_medium_of_a_grid :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 96, 64, taa = false)
	if !initialized {return}
	r := &f.renderer
	gpu.scene_set_environment(r,{},{sky = {0.02, 0.02, 0.02}})
	gpu.scene_update(r,0,{{object_id = 1, mesh = f.cube, transform = trs({0, -1, 0}, {12, 0.2, 12}), tint = {0.05, 0.05, 0.05}}},true)
	camera := test_camera({0, 1, 5}, {0, -0.5, -5})
	// Two metres of cells of an eighth around (0, 0.5, 0).
	smoke := test_grid(f, "smoke", {16, 16, 16}, 0.125, 1, {-8, -4, -8}, Particle_Volume{density = 6, albedo = {0.5, 0.5, 0.5}, emission = {4, 1.6, 0.4}})
	puff := test_emitter(1, {0, 0.5, 0})
	if !test_program(t, f, &puff, "Puff", Resource_Desc{kind = .Grid, first = smoke}) {return}
	puff.program.parameters[0] = {0.6, 1, 0, 0}
	DT :: f32(1.0 / 60)
	for i in 0 ..< 6 {
		testing.expect(t, frame_emitters(f, &f.sync, {puff}, DT))
		testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = f32(i) * DT}), r.error)
	}
	rhi.device_wait_idle(f.device)
	if pixels, w, ok := capture_pixels(t, r); ok {
		ball := pixel(pixels, w, project(r, camera, {0, 0.5, 0}))
		empty := pixel(pixels, w, project(r, camera, {0.85, 1.35, 0}))
		testing.expectf(t, ball[0] > empty[0] + 60 && ball[0] > ball[2], "the ball %v glows orange, the region around it %v does not", ball, empty)
	}
}

@(private = "file")
test_volume_fog :: proc(f: ^Gpu_Fixture, state: ^fog.Fog_Gpu, media: ^fog.Fog_Media, count := 1) {
	volumes: core.Table(fog.Fog_Volume)
	places: core.Table(evolume.Volume)
	worlds: core.Table(core.World_Transform)
	hidden: core.Table(erender.Hidden)
	parents: core.Table(core.Parent)
	for _ in 0 ..< count {
		fog.medium_add(media, {box = {position = {0, 0, -6}, rotation = 1, scale = {12, 12, 2}}, density = 0.2 / f32(count)})
	}
	fog.fog_render(state, core.read(&volumes), core.read(&places), media, core.read(&worlds), core.read(&hidden), core.read(&parents), {}, {}, erender.GRAPHICS_SETTINGS_DEFAULT, &f.app, nil, {}, {})
}

// A projection supplied as a matrix and the identical perspective give the
// same smoke. The matrix keeps the local march; the perspective is resolved
// by the view's grid. Alternate their order to balance the timing samples.
@(test)
particle_volumes_share_the_grid_only_where_resolved :: proc(t: ^testing.T) {
	WIDTH :: 480
	HEIGHT :: 320
	f, initialized := gpu_fixture(t, WIDTH, HEIGHT, taa = false, gi = false)
	if !initialized {return}
	r := &f.renderer
	rhi.timestamps_want(f.device, true)
	defer rhi.timestamps_want(f.device, false)
	wall := gpu.Instance_Desc{object_id = 1, mesh = f.cube, transform = trs({0, 0, -10}, {30, 30, 0.2}), tint = {0.1, 0.1, 0.1}}
	pane := gpu.Instance_Desc{object_id = 2, mesh = f.cube, transform = trs({0, 0, 0}, {6, 6, 0.05}), material = 1, tint = 1}
	gpu.materials_set(r, {{base_color = 1, alpha_mode = .Blend, roughness = 0.05, transmission = 1, ior = 1.5}})
	gpu.scene_update(r, 0, {wall}, true)
	gpu.scene_set_environment(r, {}, {sky = {0.03, 0.03, 0.03}})
	camera := test_camera({0, 0, 3})
	camera.custom = mm.perspective(math.to_radians(camera.fov_y), f32(WIDTH) / HEIGHT, camera.near, camera.far)
	smoke := test_grid(f, "smoke", {4, 4, 4}, 1, 1, {-2, -2, -2},
		Particle_Volume{density = 1.5, albedo = {0.5, 0.5, 0.5}, anisotropy = 0.2, emission = {0.6, 0.18, 0.06}})
	puff := test_emitter(1, {})
	if !test_program(t, f, &puff, "Puff", Resource_Desc{kind = .Grid, first = smoke}) {return}
	puff.program.parameters[0] = {10, 1, 0, 0}
	state: fog.Fog_Gpu
	defer fog.fog_gpu_free(&state)
	media: fog.Fog_Media
	defer delete(media.queue.items)
	coverage := make([]u8, WIDTH * HEIGHT, context.temp_allocator)
	DT :: f32(1.0 / 60)
	SAMPLES :: 10
	WARM :: rhi.MAX_FRAMES_IN_FLIGHT + 4
	seconds: f32
	times: [2][2*SAMPLES]f32
	count: [2]int
	reference: [3]f32
	for shared, run in ([7]bool{false, true, true, false, false, true, false}) {
		// Through glass, then fine smoke in the perspective view.
		if run == 4 {gpu.scene_update(r, 0, {wall, pane}, true)}
		if run == 6 {f.sync.grids.entries[smoke].cell_size = 0.125}
		camera.projection = .Perspective if shared || run == 6 else .Custom
		mode := int(shared)
		for i in 0 ..< WARM + (run < 4 ? SAMPLES : 0) {
			testing.expect(t, frame_emitters(f, &f.sync, {puff}, DT))
			test_volume_fog(f, &state, &media)
			seconds += DT
			if !testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = seconds}), r.error) {return}
			if i >= WARM {
				times[mode][count[mode]] = gpu.renderer_stats(r).gpu_ms
				count[mode] += 1
			}
		}
		rhi.device_wait_idle(f.device)
		testing.expectf(t, f.sync.grids.entries[smoke].lit == !shared, "run %d must use exactly one lighting path", run)
		if run < 6 && testing.expect(t, rhi.texture_read(f.device, r.targets.reactive, coverage), rhi.device_error(f.device)) {
			alpha := coverage[WIDTH * (HEIGHT/2) + WIDTH/2]
			testing.expectf(t, alpha > 230, "run %d keeps coverage of dense smoke in the temporal resolve, got %d", run, alpha)
		}
		if run == 6 {continue}
		pixels, w, ok := capture_pixels(t, r)
		if !ok {return}
		color: [3]f32
		for y in 0 ..< 16 {
			for x in 0 ..< 16 {color += pixel(pixels, w, {WIDTH/4 + x*WIDTH/32, HEIGHT/4 + y*HEIGHT/32})}
		}
		color /= 256
		testing.expectf(t, color.r > color.b + 15, "run %d shows orange smoke: %v", run, color)
		if !shared {reference = color; continue}
		testing.expectf(t, linalg.max(linalg.abs(color - reference)) <= 12,
			"mean color in the grid %v and in the local march %v (glass %v)", color, reference, run == 5)
	}
	for &values in times {slice.sort(values[:])}
	fmt.printfln("Volume frame GPU median at %dx%d, %d samples each: march %.3f ms, shared %.3f ms",
		WIDTH, HEIGHT, 2*SAMPLES, (times[0][SAMPLES-1]+times[0][SAMPLES])*0.5, (times[1][SAMPLES-1]+times[1][SAMPLES])*0.5)
}

// Two cameras share the simulation, even when only one uses its media.
// Both sides of glass must agree on the path. Filling the grid with other
// volumes leaves both views marching, with the cells lit just once.
@(test)
particle_volumes_choose_once_per_view_across_glass :: proc(t: ^testing.T) {
	SIDE :: 192
	f, initialized := gpu_fixture(t, 2*SIDE, SIDE, taa = false, gi = false)
	if !initialized {return}
	r := &f.renderer
	rhi.timestamps_want(f.device, true)
	defer rhi.timestamps_want(f.device, false)
	gpu.materials_set(r, {{base_color = 1, alpha_mode = .Blend, roughness = 0.05, transmission = 1, ior = 1.5}})
	gpu.scene_update(r, 0, {
		{object_id = 1, mesh = f.cube, transform = trs({0, 0, -10}, {30, 30, 0.2}), tint = 0.1},
		{object_id = 2, mesh = f.cube, transform = trs({0, 0, 0}, {6, 6, 0.05}), material = 1, tint = 1},
	}, true)
	gpu.scene_set_environment(r, {direction = {0, 1, 0}, color = 1, illuminance = math.PI, enabled = true, scattering = 1}, {sky = 0.02})
	camera := test_camera({0, 0, 3})
	custom := camera
	custom.projection = .Custom
	custom.custom = mm.perspective(math.to_radians(camera.fov_y), 1, camera.near, camera.far)
	smoke := test_grid(f, "smoke", {4, 4, 4}, 1, 1, {-2, -2, -2},
		Particle_Volume{albedo = 0.5, anisotropy = 0.2, emission = {0.14, 0.028, 0.008}})
	puff := test_emitter(1, {})
	if !test_program(t, f, &puff, "Puff", Resource_Desc{kind = .Grid, first = smoke}) {return}
	puff.program.parameters[0] = {10, 1, 0, 0}
	state: fog.Fog_Gpu
	defer fog.fog_gpu_free(&state)
	media: fog.Fog_Media
	defer delete(media.queue.items)
	Seen :: [2][gpu.Glass_Side]int
	observe :: proc(pass: ^erender.Pass, user: rawptr) {
		seen := cast(^Seen)user
		_, fields := erender.pass_media_fields(pass)
		seen[int(pass.camera.projection == .Custom)][pass.glass] = 1 + len(fields)
	}
	DT :: f32(1.0 / 60)
	seconds: f32
	for run in 0 ..< 3 {
		views := [2]gpu.Frame_View{{camera = camera, rect = {0, 0, SIDE, SIDE}}, {camera = custom, rect = {SIDE, 0, SIDE, SIDE}}}
		if run == 1 {views[0].camera, views[1].camera = custom, camera}
		if run > 0 {f.sync.grids.entries[smoke].volume.density = 0.2}
		seen: Seen
		for _ in 0 ..< rhi.MAX_FRAMES_IN_FLIGHT + 4 {
			seen = {}
			testing.expect(t, frame_emitters(f, &f.sync, {puff}, DT))
			test_volume_fog(f, &state, &media, run == 2 ? fog.CAPACITY : 1)
			testing.expect(t, erender.frame_node(f.app.renderer, {stage = .Blend, name = "volume path", record = observe,
				user = &seen, uses = {{resource = .Media}}}))
			seconds += DT
			if !testing.expect(t, gpu.renderer_frame(r, {views = views[:], time = seconds}), r.error) {return}
		}
		rhi.device_wait_idle(f.device)
		for side in ([2]gpu.Glass_Side{.Behind, .Front}) {
			testing.expect_value(t, seen[0][side], run == 2 ? 1 : 2)
			testing.expect_value(t, seen[1][side], 1)
		}
		lights := 0
		for timing in gpu.renderer_stats(r).timings {if timing.name == "particle volume light" {lights += 1}}
		testing.expect_value(t, lights, 1)
		if run == 0 {
			pixels, width, ok := capture_pixels(t, r)
			if !ok || !testing.expect(t, width == 2*SIDE) {return}
			a, b := pixel(pixels, width, {SIDE/2, SIDE/2}), pixel(pixels, width, {3*SIDE/2, SIDE/2})
			testing.expectf(t, a.r > a.b + 15 && linalg.max(linalg.abs(a-b)) < 24,
				"emission without density shows in both cameras, grid %v, march %v", a, b)
		}
	}
}

// A still volume lit by three lamps, with shadows and without: from the
// frame the lamps turn on, within a few frames each cell takes what each lamp
// gives it alone, added up (no lamp dropped, no light that leaks), and keeps
// it from frame to frame, with no light that comes and goes.
@(test)
particle_volumes_take_what_each_light_gives_and_hold_it :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 64, 48, taa = false)
	if !initialized {return}
	r := &f.renderer
	gpu.scene_set_environment(r, {}, {})
	camera := test_camera({0, 1, 5}, {0, -0.5, -5})
	// Two metres of cells of a quarter around the origin, all of them dense.
	smoke := test_grid(f, "smoke", {8, 8, 8}, 0.25, 1, {-4, -4, -4}, Particle_Volume{density = 2, albedo = {1, 1, 1}})
	puff := test_emitter(1, {0, 0, 0})
	if !test_program(t, f, &puff, "Puff", Resource_Desc{kind = .Grid, first = smoke}) {return}
	puff.program.parameters[0] = {10, 0, 0, 0}
	lamps := [3][3]f32{{1.6, 0.5, 0}, {-1.2, 1, 1.3}, {0.3, -1.5, -1.1}}
	DT :: f32(1.0 / 60)
	entry := f.sync.grids.entries[smoke]
	first := grids_base(&f.sync) + entry.light
	cells := int(grid_cells(entry.cells))
	// A read holds what the cells held in its first frame; the next one is
	// READ_FRAMES later.
	READ_FRAMES :: rhi.MAX_FRAMES_IN_FLIGHT + 2
	READS :: 10
	read :: proc(t: ^testing.T, f: ^Gpu_Fixture, puff: Emitter_Desc, camera: gpu.Camera, first: u32, cells: int) -> [][4]f32 {
		world := test_frame_read(t, f, {puff}, DT, camera, 0, {world_buffer(&f.sync), {}})[0]
		if world == nil {return nil}
		light := make([][4]f32, cells, context.temp_allocator)
		copy(mem.slice_to_bytes(light), world[first:][:cells * 16])
		return light
	}
	// The most a cell of a differs from b, against b.
	apart :: proc(a, b: [][4]f32) -> (worst: f32) {
		for cell, i in b {
			if cell.g < 1e-4 {continue}
			worst = max(worst, linalg.max(linalg.abs(a[i].rgb - cell.rgb) / cell.rgb))
		}
		return
	}
	for shadowless in ([2]bool{false, true}) {
		alone: [3][][4]f32
		seen: [READS][][4]f32
		// Each lamp alone, then the three, turned on together.
		for run in 0 ..= 3 {
			for len(r.scene.lights) > 0 {gpu.scene_light_remove(r, 0)}
			for lamp, i in lamps {
				if run < 3 && i != run {continue}
				gpu.scene_light_update(r, u32(len(r.scene.lights)), {position = lamp, color = {1, 0.9, 0.8}, intensity = 4 * math.PI, range = 6, radius = 0.05, indirect = 1, scattering = 1, shadowless = shadowless})
			}
			for k in 0 ..< READS {
				seen[k] = read(t, f, puff, camera, first, cells)
				if seen[k] == nil {return}
			}
			if run < 3 {alone[run] = seen[READS - 1]}
		}
		sum := make([][4]f32, cells, context.temp_allocator)
		lit := 0
		for &cell, i in sum {
			cell.rgb = alone[0][i].rgb + alone[1][i].rgb + alone[2][i].rgb
			lit += int(cell.g >= 1e-4)
		}
		what := "without shadows" if shadowless else "with shadows"
		testing.expectf(t, lit == cells, "%s: the lamps light %d cells of %d", what, lit, cells)
		settled := -1
		for k in 0 ..< READS {
			if apart(seen[k], sum) < 0.03 {settled = 1 + k * READ_FRAMES;break}
		}
		testing.expectf(t, settled >= 0 && settled <= 1 + READ_FRAMES, "%s: a cell takes what each lamp gives it alone, added up, %d frames after they turn on (%.3f apart then, %.3f at last)", what, settled, apart(seen[0], sum), apart(seen[READS - 1], sum))
		flicker: f32
		for k in READS / 2 ..< READS {flicker = max(flicker, apart(seen[k], seen[k - 1]))}
		testing.expectf(t, flicker < 0.01, "%s: a cell keeps its light from frame to frame, %.4f apart at most", what, flicker)
		free_all(context.temp_allocator)
	}
}

// A stage traces the scene: from outside a cube, the face it meets and how
// far; from inside, the back of the far face; past it, nothing.
@(test)
particle_stages_trace_the_scene :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 64, 48, taa = false)
	if !initialized {return}
	r := &f.renderer
	// A cube from x 1 to 2, around the middles of the cells.
	gpu.scene_set_environment(r,{},{sky = {0.02, 0.02, 0.02}})
	gpu.scene_update(r,0,{{object_id = 1, mesh = f.cube, transform = trs({1.5, 0.25, 0.25}, {1, 1, 1})}},true)
	camera := test_camera({0, 1, 5}, {0, -0.5, -5})
	// Cells of half a metre from x -1 to 3, their middles at y and z 0.25.
	first := [3]i32{-2, 0, 0}
	seen := test_grid(f, "seen", {8, 1, 1}, 0.5, 1, first)
	probe := test_emitter(1, {0, 0.25, 0})
	if !test_program(t, f, &probe, "Probe", Resource_Desc{kind = .Grid, first = seen}) {return}
	probe.program.parameters[0][0] = 10
	DT :: f32(1.0 / 60)
	world: []u8
	for i in 0 ..< 3 {
		if i < 2 {
			testing.expect(t, frame_emitters(f, &f.sync, {probe}, DT))
			testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = f32(i) * DT}), r.error)
			continue
		}
		world = test_frame_read(t, f, {probe}, DT, camera, f32(i) * DT, {world_buffer(&f.sync), {}})[0]
	}
	if world == nil {return}
	entry := f.sync.grids.entries[seen]
	base := grids_base(&f.sync)
	parity := (cast(^u32)&world[base + seen * 4])^ & 1
	phase := grid_phase(entry.first, entry.cells)
	// x of what each cell met (-1: nothing), whether from inside, the normal along x.
	Want :: struct {distance, inside, normal: f32}
	wants := [8]Want{{1.75, 0, -1}, {1.25, 0, -1}, {0.75, 0, -1}, {0.25, 0, -1}, {0.75, 1, -1}, {0.25, 1, -1}, {-1, 0, 0}, {-1, 0, 0}}
	for want, along in wants {
		at := (u32(along) + phase.x) % 8
		got := (cast(^[4]f32)&world[base + entry.offset + (parity * 8 + at) * 16])^
		testing.expectf(t, abs(got.x - want.distance) < 1e-3 && got.y == want.inside && abs(got.z - want.normal) < 1e-3, "the cell from x %v met %v, not %v", f32(first.x + i32(along)) * 0.5, got.xyz, want)
	}
}

// A layer of a grid with a texture of the world reaches the materials: the
// floor over the region of the grid glows by what its cells count, and past
// the region it does not.
@(test)
particle_world_textures_reach_the_materials :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 96, 64, taa = false)
	if !initialized {return}
	r := &f.renderer
	program := gpu.program_find(r, "Count_Ground", .Surface)
	if !testing.expect(t, program != nil, "testdata has the Surface program Count_Ground") {return}
	material := gpu.DEFAULT_MATERIAL
	material.program_id = program.id
	material.custom_params[0] = {0.01, 0, 0, 0}
	gpu.materials_set(r, {material})
	gpu.scene_set_environment(r,{},{})
	gpu.scene_update(r,0,{{object_id = 1, mesh = f.cube, transform = trs({0, -0.1, 0}, {12, 0.2, 12}), material = 1, tint = {1, 1, 1}}},true)
	camera := test_camera({0, 6, 0.01}, {0, -6, -0.01})
	// Another grid with a texture before it: their texels lie one after the other.
	other := test_grid(f, "other", {4, 1, 4}, 0.25, 1, {10, 0, 10})
	f.sync.grids.entries[other].has_texture, f.sync.grids.entries[other].texture_name = true, world_texture_name("other")
	// Four by three cells of half a metre from x -1 and z -0.5.
	grid := test_grid(f, "counts", {4, 1, 3}, 0.5, 1, {-2, 0, -1})
	entry := &f.sync.grids.entries[grid]
	entry.has_texture, entry.texture_name = true, world_texture_name("counts")
	f.sync.world_textures[0], f.sync.world_textures[1], f.sync.world_texture_count = f.sync.grids.entries[other].name, entry.name, 2
	f.sync.grids.layout = 0
	grids_place(&f.sync.grids, 3)
	grids_place(&f.sync.grids, 2)
	tally := test_emitter(1, {0, 0.5, 0})
	tally.info.size = {0.01, 0.01}
	if !test_program(t, f, &tally, "Tally", Resource_Desc{kind = .Grid, first = grid}) {return}
	DT :: f32(1.0 / 60)
	for i in 0 ..< 6 {
		testing.expect(t, frame_emitters(f, &f.sync, {tally}, DT))
		testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = f32(i) * DT}), r.error)
	}
	rhi.device_wait_idle(f.device)
	testing.expect(t, f.sync.world_shown.names[1] == world_texture_name("counts"), "the views show the texture of counts after that of other")
	if pixels, w, ok := capture_pixels(t, r); ok {
		inside := pixel(pixels, w, project(r, camera, {0.25, 0, 0.25}))
		outside := pixel(pixels, w, project(r, camera, {2.5, 0, 0}))
		testing.expectf(t, inside[0] > outside[0] + 20, "the floor over the grid %v glows, past it %v does not", inside, outside)
	}
}

// A grid whose cells change size gets its texture of the world made again of
// zeros, and copies its layer into it again even when the new texture takes
// the slot, and so the index, of the one it replaced.
@(test)
particle_world_texture_made_again_is_written_again :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 32, 32)
	if !initialized {return}
	grid := test_grid(f, "resized", {4, 1, 4}, 0.5, 1, {0, 0, 0})
	entry := &f.sync.grids.entries[grid]
	entry.has_texture, entry.texture_name = true, world_texture_name("resized")
	f.sync.world_textures[0], f.sync.world_texture_count = entry.name, 1
	world_textures_make(&f.sync, f.app.renderer)
	testing.expect(t, entry.texture_dirty, "a new texture is written")
	before := entry.texture_index
	entry.texture_dirty = false
	world_textures_make(&f.sync, f.app.renderer)
	testing.expect(t, !entry.texture_dirty, "a texture of the same size is not written again")
	entry.cells = {8, 1, 8}
	world_textures_make(&f.sync, f.app.renderer)
	testing.expect_value(t, erender.texture_size(f.app.renderer, f.sync.world_texture_handles[0]), [2]u32{8, 8})
	testing.expect_value(t, entry.texture_index, before)
	testing.expect(t, entry.texture_dirty, "the texture made again in the same slot is written again")
}

// Particles that collide with the traced scene land on the floor they fall
// to: with all the friction they stop where they land, and without any they
// slide on along it.
@(test)
particle_collisions_land_on_the_scene_and_slide_by_their_friction :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 96, 64, taa = false)
	if !initialized {return}
	r := &f.renderer
	gpu.scene_set_environment(r,{},{sky = {0.02, 0.02, 0.02}})
	gpu.scene_update(r,0,{{object_id = 1, mesh = f.cube, transform = trs({0, -0.6, 0}, {12, 0.2, 12}), tint = {0.05, 0.05, 0.05}}},true)
	camera := test_camera({0, 0.6, 4}, {0, -0.3, -4})
	// Thrown at 2 m/s along x from half a metre over the floor: they land 0.64 m on.
	stops := test_emitter(1, {-1.5, 0, 0})
	slides := test_emitter(2, {-1.5, 0, -1})
	for e in ([]^Emitter_Desc{&stops, &slides}) {
		e.info.lifetime, e.info.size, e.info.velocity, e.info.acceleration = {5, 5}, {0.3, 0.3}, {{2, 0, 0}, {2, 0, 0}}, {0, -9.8, 0}
		e.info.collision, e.info.bounce = .World, 0
	}
	stops.info.friction, slides.info.friction = 1, 0
	DT :: f32(1.0 / 60)
	for i in 0 ..< 90 {
		stops.spawns = test_burst(4) if i == 0 else {}
		slides.spawns = stops.spawns
		testing.expect(t, frame_emitters(f, &f.sync, {stops, slides}, DT))
		testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = f32(i) * DT}), r.error)
	}
	rhi.device_wait_idle(f.device)
	testing.expect_value(t, particles_alive(f), u32(8))
	if pixels, w, ok := capture_pixels(t, r); ok {
		floor := pixel(pixels, w, project(r, camera, {0, -0.35, 0.5}))
		landed := pixel(pixels, w, project(r, camera, {-0.86, -0.35, 0}))
		slid := pixel(pixels, w, project(r, camera, {1.5, -0.35, -1}))
		left := pixel(pixels, w, project(r, camera, {-0.86, -0.35, -1}))
		testing.expectf(t, landed[0] > floor[0] + 60, "those that stop %v rest where they landed, over the floor %v", landed, floor)
		testing.expectf(t, slid[0] > floor[0] + 60, "those that slide %v went on along the floor", slid)
		testing.expectf(t, left[0] < floor[0] + 30, "those that slide are no longer where they landed %v", left)
	}
}

// Particles dropped on a floor bounce and then rest on it: slower than the
// rest speed a surface keeps them without a hit or lost life, whatever steps
// the frames take.
@(test)
particles_that_land_rest_at_any_frame_rate :: proc(t: ^testing.T) {
	for dt in ([]f32{1.0 / 30, 1.0 / 144}) {
		f, initialized := gpu_fixture(t, 64, 48)
		if !initialized {return}
		r := &f.renderer
		gpu.scene_update(r,0,{{object_id = 1, mesh = f.cube, transform = trs({0, -0.6, 0}, {12, 0.2, 12})}},true)
		camera := test_camera({0, 1, 4}, {0, -0.7, -4})
		// From 0.45 m over the floor they land at 3 m/s, bounce once at 0.9 m/s and then rest.
		drop := test_emitter(1, {0, 0, 0})
		drop.capacity, drop.info.lifetime, drop.info.size, drop.info.acceleration = 128, {5, 5}, {0.1, 0.1}, {0, -9.8, 0}
		drop.info.collision, drop.info.bounce, drop.info.collision_life, drop.owner = .World, 0.3, 0.1, core.Entity(77)
		for i in 0 ..< int(1.5 / dt) {
			drop.spawns = test_burst(100) if i == 0 else {}
			testing.expect(t, frame_emitters(f, &f.sync, {drop}, dt))
			testing.expect(t, gpu.renderer_frame(r, {camera = camera}), r.error)
		}
		testing.expectf(t, particles_alive(f) == 100, "at steps of %v s all 100 are alive, not %d", dt, particles_alive(f))
	}
}

// A sprite runs the Surface program of its material with the data, the
// random value and the radius the program of its particle gives; a particle
// that gives none leaves the material to its own.
@(test)
particle_sprites_hand_their_data_to_the_program_of_their_material :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 96, 64, taa = false)
	if !initialized {return}
	r := &f.renderer
	surface := gpu.program_find(r, "Particle_Data", .Surface)
	if !testing.expect(t, surface != nil, "testdata has the Surface program Particle_Data") {return}
	material := gpu.DEFAULT_MATERIAL
	material.program_id = surface.id
	gpu.materials_set(r, {material})
	gpu.scene_set_environment(r,{},{sky = {0.02, 0.02, 0.02}})
	gpu.scene_update(r,0,{{object_id = 1, mesh = f.cube, transform = trs({0, -1, 0}, {12, 0.2, 12}), tint = {0.05, 0.05, 0.05}}},true)
	camera := test_camera({0, 0, 4})
	given := test_emitter(1, {-1, 0, 0})
	plain := test_emitter(2, {1, 0, 0})
	given.material, given.info.lifetime = 1, {5, 5}
	plain.material, plain.info.lifetime = 1, {5, 5}
	program := erender.program_find(&f.assets, "Hand_Over", .Vfx)
	if !testing.expect(t, program != nil, "testdata has the Vfx program Hand_Over") {return}
	given.program = {id = program.id, parameters = transmute([16][4]f32)erender.program_defaults(program), attributes = u32(program.attributes)}
	base.text_set(given.info.program[:], program.name)
	DT :: f32(1.0 / 60)
	for i in 0 ..< 6 {
		given.spawns = test_burst(1) if i == 0 else {}
		plain.spawns = given.spawns
		testing.expect(t, frame_emitters(f, &f.sync, {given, plain}, DT))
		testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = f32(i) * DT}), r.error)
	}
	rhi.device_wait_idle(f.device)
	if pixels, w, ok := capture_pixels(t, r); ok {
		blue := pixel(pixels, w, project(r, camera, {-1, 0, 0}))
		green := pixel(pixels, w, project(r, camera, {1, 0, 0}))
		testing.expectf(t, blue[2] > blue[1] + 60 && blue[2] > blue[0] + 60, "the sprite whose particle gives blue, its random value and its size %v shows it", blue)
		testing.expectf(t, green[1] > green[2] + 60 && green[1] > green[0] + 60, "the sprite whose particle gives nothing %v shows the green of its material", green)
	}
}

// A Surface program sees the color of the vertices of its mesh as data and
// the object of its point (testdata/surface_probe.slang).
@(test)
programs_see_the_vertex_colors_and_the_object_of_their_point :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 96, 64, taa = false)
	if !initialized {return}
	r := &f.renderer
	program := gpu.program_find(r, "Surface_Probe", .Surface)
	if !testing.expect(t, program != nil, "testdata has the Surface program Surface_Probe") {return}
	probe := gpu.DEFAULT_MATERIAL
	probe.program_id = program.id
	probe.custom_params[0] = {1, 0, 0, 0}
	gpu.materials_set(r, {probe})
	red := [3]f32{1, 0, 0}
	quad := []gpu.Mesh_Vertex {
		{position = {-0.5, 0, -0.5}, normal = {0, 1, 0}, color = red, tangent = {1, 0, 0, 1}},
		{position = {0.5, 0, -0.5}, normal = {0, 1, 0}, color = red, tangent = {1, 0, 0, 1}},
		{position = {0.5, 0, 0.5}, normal = {0, 1, 0}, color = red, tangent = {1, 0, 0, 1}},
		{position = {-0.5, 0, 0.5}, normal = {0, 1, 0}, color = red, tangent = {1, 0, 0, 1}},
	}
	mesh, made := gpu.mesh_add(r, quad, []u32{0, 2, 1, 0, 3, 2})
	if !testing.expect(t, made, r.error) {return}
	gpu.scene_set_environment(r,{},{sky = {0, 0, 0}})
	gpu.scene_update(r,0,{
		{object_id = 2, mesh = mesh, transform = trs({0, 2, -2}, {3, 2, 3}), material = 1, tint = {1, 1, 1}},
	},true)
	seen :: proc(t: ^testing.T, f: ^Gpu_Fixture, camera: gpu.Camera, points: [2][3]f32) -> (out: [2][3]f32) {
		r := &f.renderer
		for _ in 0 ..< 3 {testing.expect(t, gpu.renderer_frame(r, {camera = camera}), r.error)}
		rhi.device_wait_idle(f.device)
		pixels, w, ok := capture_pixels(t, r)
		if !ok {return}
		for p, i in points {out[i] = pixel(pixels, w, project(r, camera, p))}
		return
	}
	above := gpu.Camera{position = {0, 6, -1.99}, forward = {0, -4, -0.01}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = gpu.UNIT_EXPOSURE}
	drawn := seen(t, f, above, {{-0.8, 2, -2}, {0.8, 2, -2}})
	left, right := drawn[0], drawn[1]
	testing.expectf(t, left.r > left.b + 40 && right.r > 40, "drawn, the probe glows with the red of its vertices: %v %v", left, right)
	testing.expectf(t, left.g > 20 && left.g < left.r, "drawn, the scale of its object along y: %v", left)
	testing.expectf(t, right.b > left.b + 40, "drawn, its +x side of the object: %v against %v", right, left)
}

@(private = "file")
water_sheet :: proc(r: ^gpu.Renderer) -> (gpu.Mesh_Handle, bool) {
	vertices: [4]gpu.Mesh_Vertex
	for c, i in ([4][3]f32{{-1, 0, -1}, {1, 0, -1}, {1, 0, 1}, {-1, 0, 1}}) {
		vertices[i] = {position = c, normal = {0, 1, 0}, tangent = {1, 0, 0, 1}, color = 1}
	}
	return gpu.mesh_add(r, vertices[:], []u32{0, 2, 1, 0, 3, 2})
}

// Particles go behind the media of the view: a fog box between the eye and a
// sprite takes what the sprite sends by what the box lets through, and a
// sprite in front of the box sends as much as without it. Behind a clear pane
// past a thinner box, the sprite is dimmed by it once, as without the pane.
@(test)
particle_sprites_go_behind_the_fog_of_the_view :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 192, 128, taa = false)
	if !initialized {return}
	r := &f.renderer
	wall := gpu.Instance_Desc{object_id = 1, mesh = f.cube, transform = trs({0, 0, -20}, {40, 40, 0.2}), tint = {0.02, 0.02, 0.02}}
	pane := gpu.Instance_Desc{object_id = 2, mesh = f.cube, transform = trs({-0.8, 0, -8}, {3, 3, 0.05}), material = 1, tint = {1, 1, 1}}
	near := pane
	near.object_id, near.transform[2, 3] = 3, -3.5
	sheet, made := water_sheet(r)
	if !testing.expect(t, made, r.error) {return}
	sea := gpu.Instance_Desc{object_id = 4, mesh = sheet, transform = trs({0, 40, 0}, {80, 1, 80}), material = 2, tint = 1}
	gpu.materials_set(r, {{base_color = {1, 1, 1}, alpha_mode = .Blend, roughness = 0.05, transmission = 1, ior = 1.5},
	                     {base_color = 1, alpha_mode = .Blend, transmission = 1, opacity = 1, thickness = 1, ior = 1.333,
	                      attenuation_color = {0.1, 1, 1}, attenuation_distance = 3},
	                     {base_color = 1, alpha_mode = .Blend, opacity = 0.025, roughness = 0.1, ior = 1.5}})
	gpu.scene_update(r,0,{wall},true)
	gpu.scene_set_environment(r,{},{sky = {0.02, 0.02, 0.02}})
	camera := test_camera({0, 0, 0})
	BEHIND :: [3]f32{-0.8, 0, -9}
	FRONT :: [3]f32{0.8, 0, -3}
	behind := test_emitter(1, BEHIND)
	front := test_emitter(2, FRONT)
	behind.info.lifetime, front.info.lifetime = {5, 5}, {5, 5}
	behind.info.intensity, front.info.intensity = 0.5, 0.5
	// Two metres of a medium that stops 1.5 of each metre and scatters nothing: it lets through e^-3.
	medium := fog.Medium{box = {position = {0, 0, -6}, rotation = 1, scale = {6, 6, 2}}, density = 1.5}
	thin := medium
	thin.density = 0.3
	state := fog.Fog_Gpu{}
	defer fog.fog_gpu_free(&state)
	media: fog.Fog_Media
	defer delete(media.queue.items)
	volumes: core.Table(fog.Fog_Volume)
	places: core.Table(evolume.Volume)
	worlds: core.Table(core.World_Transform)
	hidden: core.Table(erender.Hidden)
	parents: core.Table(core.Parent)
	DT :: f32(1.0 / 60)
	seconds: f32
	seen: [6][2][3]f32
	for &frame, run in seen {
		foggy := min(run, 1)
		if run == 3 {gpu.scene_update(r,0,{wall, pane},true)}
		if run == 4 {
			near.material, pane.material = 3, 3
			gpu.scene_update(r, 0, {wall, sea, near}, true)
		}
		if run == 5 {gpu.scene_update(r, 0, {wall, sea, near, pane}, true)}
		for i in 0 ..< 10 {
			behind.spawns = test_burst(1) if foggy == 0 && i == 0 else {}
			front.spawns = behind.spawns
			testing.expect(t, frame_emitters(f, &f.sync, {behind, front}, DT))
			if foggy == 1 {fog.medium_add(&media, run == 1 ? medium : thin)}
			if run >= 4 {
				erender.frame_media(r, {{shape = .Plane, still = 40, ior = 1.333, loss = {math.ln(f32(10)) / 3, 0, 0}}})
				erender.frame_solid_top(r, 4, 0, {}, 40)
			}
			fog.fog_render(&state, core.read(&volumes), core.read(&places), &media, core.read(&worlds), core.read(&hidden), core.read(&parents), {}, {}, erender.GRAPHICS_SETTINGS_DEFAULT, &f.app, nil, {}, {})
			seconds += DT
			testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = seconds}), r.error)
		}
		rhi.device_wait_idle(f.device)
		pixels, w, _, ok := gpu.renderer_capture(r)
		if !testing.expect(t, ok, r.error) {return}
		frame = {pixel(pixels, w, project(r, camera, BEHIND)), pixel(pixels, w, project(r, camera, FRONT))}
		delete(pixels)
	}
	open, misty, hazy, glazed := seen[0], seen[1], seen[2], seen[3]
	testing.expectf(t, open[0].r > 40 && open[1].r > 40, "without fog both sprites show: %v", open)
	testing.expectf(t, misty[0].r < open[0].r * 0.3, "the sprite behind the fog %v is dimmed by it, from %v", misty[0], open[0])
	testing.expectf(t, abs(misty[1].r - open[1].r) <= 0.1 * open[1].r + 2, "the sprite in front of the fog %v shows as without it %v", misty[1], open[1])
	testing.expectf(t, hazy[0].r > misty[0].r + 10 && abs(glazed[0].r - hazy[0].r) <= 0.15 * hazy[0].r + 2, "the sprite behind the pane %v is dimmed by the fog once, as without it %v", glazed[0], hazy[0])
	// Water leaves green alone. Adding a pane beyond the fog must not
	// remove the two metres of fog that now lie between the panes.
	testing.expectf(t, seen[4][0].g > 20 && abs(seen[5][0].g - seen[4][0].g) < 0.15 * seen[4][0].g + 2,
	                "fog through one and two underwater windows: %v %v", seen[4][0], seen[5][0])
}

// A spark three metres away underwater must not inherit the opaque wall's
// twenty metres of absorption on a pixel with no visible glass interface.
@(test)
particle_absorption_ends_at_the_sprite :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 144, 96, taa = false)
	if !initialized {return}
	r := &f.renderer
	wall := gpu.Instance_Desc{object_id = 1, mesh = f.cube, transform = trs({0, 0, -20}, {60, 60, 0.2}), tint = {0.01, 0.01, 0.01}}
	sea := gpu.Instance_Desc{object_id = 2, mesh = f.cube, transform = trs({}, {80, 80, 80}), material = 1, tint = {1, 1, 1}}
	ocean := gpu.Material_Desc{base_color = 1, alpha_mode = .Blend, transmission = 1,
	                           opacity = 1, thickness = 1, ior = 1.333, attenuation_color = {0.1, 1, 1}, attenuation_distance = 3}
	gpu.materials_set(r, {ocean,
	                     {base_color = 1, alpha_mode = .Blend, opacity = 0.056, roughness = 0.1, ior = 1.5},
	                     {base_color = 0.01, alpha_mode = .Blend, transmission = 1, opacity = 1, roughness = 1, ior = 1.5}})
	gpu.scene_set_environment(r, {}, {sky = {0.01, 0.01, 0.01}})
	camera := test_camera({})
	SPARK :: [3]f32{0, 0, -3}
	spark := test_emitter(1, SPARK)
	spark.info.lifetime, spark.info.intensity = {5, 5}, 0.5
	water := erender.Media_Body{shape = .Plane, still = 40, ior = 1.333, loss = {math.ln(f32(10)) / 3, 0, 0}}
	seen: [3][3]f32
	for &sample, run in seen {
		if run == 0 {gpu.scene_update(r, 0, {wall}, true)}
		if run == 2 {gpu.scene_update(r, 0, {wall, sea}, true)}
		for frame in 0 ..< 8 {
			spark.spawns = test_burst(1) if run == 0 && frame == 0 else {}
			testing.expect(t, frame_emitters(f, &f.sync, {spark}, 1.0 / 60))
			if run != 0 {erender.frame_media(r, {water})}
			testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = f32(run * 8 + frame) / 60}), r.error)
		}
		rhi.device_wait_idle(f.device)
		if pixels, width, ok := capture_pixels(t, r); ok {sample = pixel(pixels, width, project(r, camera, SPARK))}
	}
	air, wet, enclosed := seen[0], seen[1], seen[2]
	testing.expectf(t, wet.r > 10 && wet.r < 0.7 * air.r && abs(wet.g - air.g) < 5,
	                "water absorbs the spark's red only: %v to %v", air, wet)
	testing.expectf(t, abs(wet.r - enclosed.r) < 5 && abs(wet.g - enclosed.g) < 5,
	                "an exit past the wall must not change the spark: %v vs %v", wet, enclosed)

	// Look out of a dry cabin through thin glazing. Moving a dark wall behind
	// the spark must not change the path from the spark to the window.
	sheet, made := water_sheet(r)
	if !testing.expect(t, made, r.error) {return}
	sea.mesh, sea.transform = sheet, trs({0, 40, 0}, {60, 1, 60})
	pane := gpu.Instance_Desc{object_id = 3, mesh = f.cube, transform = trs({0, 0, -2}, {6, 6, 0.04}), material = 2, tint = 1}
	room := [3][4]f32{{0.25, 0, 0, 0}, {0, 0.25, 0, 0}, {0, 0, 0.25, 0}}
	dry := erender.Media_Body{to_box = room}
	for z, run in ([2]f32{-4, -20}) {
		wall.transform[2, 3] = z
		gpu.scene_update(r, 0, {wall, sea, pane}, true)
		for frame in 0 ..< 8 {
			testing.expect(t, frame_emitters(f, &f.sync, {spark}, 1.0 / 60))
			erender.frame_media(r, {dry, water})
			erender.frame_solid_top(r, 2, 0, {}, 40, {dry})
			testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = f32(24 + run * 8 + frame) / 60}), r.error)
		}
		rhi.device_wait_idle(f.device)
		if pixels, width, ok := capture_pixels(t, r); ok {seen[run] = pixel(pixels, width, project(r, camera, SPARK))}
	}
	testing.expectf(t, seen[1].r > wet.r && seen[1].r < air.r && abs(seen[0].r - seen[1].r) < 5,
	                "spark through cabin glass with the wall at 4 and 20 m: %v vs %v, wet %v, air %v", seen[0], seen[1], wet, air)

	// Dark glass past the pane can stop the spark behind it, but not one between the two.
	shutter := pane
	shutter.object_id, shutter.material = 4, 3
	shutters: [4][3]f32
	for z, run in ([4]f32{-2.5, -5, -2.5, -5}) {
		shutter.transform[2, 3] = z
		wet_room := run < 2
		if wet_room {gpu.scene_update(r, 0, {wall, sea, pane, shutter}, true)}
		else {gpu.scene_update(r, 0, {wall, pane, shutter}, true)}
		for frame in 0 ..< 8 {
			testing.expect(t, frame_emitters(f, &f.sync, {spark}, 1.0 / 60))
			if wet_room {
				erender.frame_media(r, {dry, water})
				erender.frame_solid_top(r, 2, 0, {}, 40, {dry})
			}
			testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = f32(40 + run * 8 + frame) / 60}), r.error)
		}
		rhi.device_wait_idle(f.device)
		if pixels, width, ok := capture_pixels(t, r); ok {shutters[run] = pixel(pixels, width, project(r, camera, SPARK))}
	}
	for first in ([2]int{0, 2}) {
		behind, between := shutters[first], shutters[first + 1]
		testing.expectf(t, behind.g < 12 && between.g > 60, "spark behind and before dark glass: %v %v", behind, between)
	}

	// The eye is above the sea both times. Crossing the near-medium margin
	// must not make the sprite pay for its path to the surface twice.
	sea.transform[1, 3], water.still = 2, 2
	wall.transform = trs({0, -0.6, -3}, {20, 0.2, 20})
	// A pane off to one side activates the multi-layer path. The centre
	// pixel still sees the same spark through the sea alone.
	pane.transform = trs({0.08, 2.1, -3}, {0.03, 0.02, 0.05})
	surface: [6][3]f32
	for height, run in ([6]f32{2.24, 2.26, 2.24, 2.26, 2.26, 2.26}) {
		if run == 0 {gpu.scene_update(r, 0, {wall, sea}, true)}
		if run == 2 {gpu.scene_update(r, 0, {wall, sea, pane}, true)}
		if run == 3 {
			wall.transform[1, 3] = -20
			gpu.scene_update(r, 0, {wall, sea}, true)
		}
		if run >= 4 {
			ocean.opacity = 0.49 if run == 4 else 0.51
			testing.expect(t, gpu.materials_update(r, {ocean}, {1}), r.error)
		}
		camera = test_camera({0, height, -3}, {0, -1, 0})
		camera.up = {0, 0, -1}
		for frame in 0 ..< 8 {
			testing.expect(t, frame_emitters(f, &f.sync, {spark}, 1.0 / 60))
			erender.frame_media(r, {water})
			erender.frame_solid_top(r, 2, 0, camera.position, 2, {})
			testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = f32(72 + run * 8 + frame) / 60}), r.error)
		}
		rhi.device_wait_idle(f.device)
		if pixels, width, ok := capture_pixels(t, r); ok {surface[run] = pixel(pixels, width, project(r, camera, SPARK))}
	}
	testing.expectf(t, surface[1].r > 12 && abs(surface[0].r - surface[1].r) < 5,
	                "spark from 24 and 26 cm above the sea: %v %v", surface[0], surface[1])
	testing.expectf(t, abs(surface[0].r - surface[2].r) < 5 && abs(surface[0].g - surface[2].g) < 5,
	                "spark with and without glazing elsewhere in the view: %v %v", surface[2], surface[0])
	testing.expectf(t, abs(surface[1].r - surface[3].r) < 5,
	                "spark above a shallow and a deep floor: %v %v", surface[1], surface[3])
	for sample in surface[4:] {
		testing.expectf(t, abs(sample.g - surface[3].g) < 5 && abs(sample.r - surface[3].r) < 5,
		                "TAA coverage must not gate the spark: partial %v, full %v", sample, surface[3])
	}
}

// What a test reads back of the ranges of one emitter (emitter_ranges), in
// the Simulate stage after the particles.
@(private = "file")
Range_Read :: struct {
	sync:  ^Particle_Sync,
	id:    u64,
	count: u32,
}

@(private = "file")
RANGE_NAMES :: [3]string{"vfx test particles", "vfx test attributes", "vfx test state"}

@(private = "file")
range_read_pass :: proc(pass: ^erender.Pass, user: rawptr) {
	r := cast(^Range_Read)user
	if pass.world != r.sync.world {return}
	ranges, ok := emitter_ranges(&r.sync.pool, r.id, r.count)
	if !ok {return}
	names := RANGE_NAMES
	for range, i in ([3]Pool_Range{ranges.particles, ranges.attributes, ranges.state}) {
		if range.size > 0 {erender.pass_readback(pass, range.buffer, range.offset, {names[i], range.size})}
	}
}

// Frames of the emitters of a world with the ranges of one read back, and
// what came back of them: its particles, their Attributes and its counters.
@(private = "file")
range_frames :: proc(t: ^testing.T, f: ^Gpu_Fixture, emitters: []Emitter_Desc, id: u64, count: u32) -> (particles: []Gpu_Particle, words: []u32, state: Gpu_State) {
	camera := test_camera({0, 1, 4}, {0, -0.7, -4})
	f.ranges = {sync = &f.sync, id = id, count = count}
	list := make([]Emitter_Desc, len(emitters), context.temp_allocator)
	copy(list, emitters)
	for i in 0 ..< 3 + rhi.MAX_FRAMES_IN_FLIGHT {
		testing.expect(t, frame_emitters(f, &f.sync, list, 1.0 / 60))
		for &e in list {e.spawns = {}}
		erender.frame_node(f.app.renderer,{stage=.Simulate,name="range read pass",record=range_read_pass,user=&f.ranges})
		testing.expect(t, gpu.renderer_frame(&f.renderer, {camera = camera, time = f32(i) / 60}), f.renderer.error)
	}
	names := RANGE_NAMES
	if data, _, ok := gpu.readback(&f.renderer, f.sync.world, names[0]); ok {particles = ([^]Gpu_Particle)(raw_data(data))[:len(data) / size_of(Gpu_Particle)]}
	if data, _, ok := gpu.readback(&f.renderer, f.sync.world, names[1]); ok {words = ([^]u32)(raw_data(data))[:len(data) / 4]}
	if data, _, ok := gpu.readback(&f.renderer, f.sync.world, names[2]); ok && len(data) == size_of(Gpu_State) {state = (^Gpu_State)(raw_data(data))^}
	return
}

@(test)
custom_attributes_rebase_once_even_while_paused_and_the_arena_grows :: proc(t:^testing.T) {
    f, initialized := gpu_fixture(t, 64, 48)
    if !initialized {return}
    camera:=gpu.Camera{position={0,0,4},forward={0,0,-1},up={0,1,0},fov_y=60,
        near=0.05,far=14000,exposure=gpu.UNIT_EXPOSURE}
    emitter:=test_emitter(1,{0.25,0.5,0})
    emitter.info.lifetime={5,5}
    program:=erender.program_find(&f.assets,"Rebase_Test",.Vfx)
    if !testing.expect(t,program!=nil) {return}
    emitter.program.id,emitter.program.attributes=program.id,u32(program.attributes)
    base.text_set(emitter.info.program[:],program.name)
    emitter.spawns=test_burst(1)
    if !testing.expect(t,frame_emitters(f,&f.sync,{emitter},1.0/60)) {return}
    if !testing.expect(t,gpu.renderer_frame(&f.renderer,{camera=camera}),f.renderer.error) {return}
    old_size:=f.sync.pool.data_bytes
    emitter.spawns={}
    emitter.paused=true
    large:=test_emitter(2,{})
    large.spec=emitter.spec
    large.capacity=4096
    f.ranges=Range_Read{sync=&f.sync,id=1,count=emitter.capacity}
    camera.position.x=8192
    for i in 0..<rhi.MAX_FRAMES_IN_FLIGHT+2 {
        testing.expect(t,frame_emitters(f,&f.sync,{emitter,large},1.0/60))
        erender.frame_node(f.app.renderer,{stage=.Simulate,name="range read pass",record=range_read_pass,user=&f.ranges})
        testing.expect(t,gpu.renderer_frame(&f.renderer,{camera=camera,time=f32(i+1)/60}),f.renderer.error)
    }
    p,_,have_p:=gpu.readback(&f.renderer,f.sync.world,RANGE_NAMES[0])
    a,_,have_a:=gpu.readback(&f.renderer,f.sync.world,RANGE_NAMES[1])
    testing.expect(t,f.sync.pool.data_bytes>old_size && f.sync.pool.origin.x!=0)
    if !testing.expect(t,have_p && have_a) {return}
    seen:=false
    for item,i in mem.slice_data_cast([]Gpu_Particle,p) {
        if item.lifetime==0 {continue}
        seen=true
        point:=(^[3]f32)(raw_data(a[i*16:]))^
        testing.expect_value(t,point,item.position)
        testing.expect_value(t,point+f.sync.pool.origin,[3]f32{0.25,0.5,0})
    }
    testing.expect(t,seen)
}

// The GPU starts a particle of each shape where stateless_eval says, at its offset too.
@(test)
particle_shapes_start_where_the_cpu_says :: proc(t:^testing.T) {
    f, initialized := gpu_fixture(t, 64, 48)
    if !initialized {return}
    COUNT :: 32
    for shape in effect.Particle_Shape {
        if shape==.Surface {continue}
        emitter:=test_emitter(u64(shape)+1,{0.25,0.5,0})
        emitter.transform=mm.transform_matrix({position={0.25,0.5,0},rotation=mm.quat_axis_angle([3]f32{0,0,1},0.7),scale={1,1,1}})
        emitter.previous=emitter.transform
        m:=&emitter.info
        m.shape,m.shape_size,m.shape_angle,m.shell,m.shape_offset=shape,{0.5,0.8,0.3},0.4,0.3,{0.1,0.6,-0.2}
        m.lifetime,m.speed,m.radial_speed,m.orbit_radius={5,5},{0.2,0.2},1,0.7
        emitter.spawns=test_burst(COUNT)
        particles,_,_:=range_frames(t,f,{emitter},emitter.id,emitter.capacity)
        emitter.stateless=true
        seen:=0
        for p in particles {
            if p.lifetime<=0 {continue}
            emitter.spawns[0].age=p.age
            for i in 0..<u32(COUNT) {
                want,_,live:=stateless_eval(&emitter,i)
                if !live || want.seed!=p.seed {continue}
                seen+=1
                place:=p.position+f.sync.pool.origin
                testing.expectf(t,linalg.length(place-want.position)<1e-3,"%v: %v, not %v",shape,place,want.position)
                testing.expectf(t,linalg.length(p.velocity-want.velocity)<1e-2,"%v: speed %v, not %v",shape,p.velocity,want.velocity)
            }
        }
        testing.expectf(t,seen==COUNT,"%v: %d particles",shape,seen)
    }
}

@(test)
a_channel_birth_aligns_the_cone_with_its_surface_normal :: proc(t:^testing.T) {
    f, initialized := gpu_fixture(t, 64, 48)
    if !initialized {return}
    camera:=gpu.Camera{position={0,0,4},forward={0,0,-1},up={0,1,0},fov_y=60,
        near=0.05,far=100,exposure=gpu.UNIT_EXPOSURE}
    emitter:=test_emitter(1,{})
    emitter.info.shape,emitter.info.speed,emitter.info.lifetime=.Cone,{2,2},{5,5}
    append(&f.sync.births,Gpu_Birth{size=1,color={1,1,1,1},normal={0,0,1},count=1})
    emitter.births={0,1}
    f.ranges=Range_Read{sync=&f.sync,id=1,count=emitter.capacity}
    for i in 0..<rhi.MAX_FRAMES_IN_FLIGHT+2 {
        testing.expect(t,frame_emitters(f,&f.sync,{emitter},1.0/60))
        erender.frame_node(f.app.renderer,{stage=.Simulate,name="range read pass",record=range_read_pass,user=&f.ranges})
        testing.expect(t,gpu.renderer_frame(&f.renderer,{camera=camera,time=f32(i)/60}),f.renderer.error)
        clear(&f.sync.births)
        emitter.births={}
    }
    data,_,ok:=gpu.readback(&f.renderer,f.sync.world,RANGE_NAMES[0])
    if !testing.expect(t,ok) {return}
    alive:=0
    for p in mem.slice_data_cast([]Gpu_Particle,data) {
        if p.lifetime<=0 {continue}
        alive+=1
        testing.expect_value(t,p.velocity,[3]f32{0,0,2})
    }
    testing.expect_value(t,alive,1)
}

// Each pass of the particles marks the interval the profiler lists by its name.
@(test)
particle_passes_mark_the_intervals_the_profiler_lists :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 64, 48)
	if !initialized {return}
	rhi.timestamps_want(f.device, true)
	defer rhi.timestamps_want(f.device, false)
	camera := test_camera({0, 1, 4}, {0, -0.7, -4})
	emitter := test_emitter(1, {0, 0, 0})
	emitter.info.lifetime = {5, 5}
	seen: map[string]int
	defer delete(seen)
	for i in 0 ..< 6 {
		emitter.spawns = test_burst(16) if i == 0 else {}
		// Long frames take several steps; each kind of pass still marks one interval.
		testing.expect(t, frame_emitters(f, &f.sync, {emitter}, 0.2))
		testing.expect(t, gpu.renderer_frame(&f.renderer, {camera = camera, time = f32(i) * 0.2}), f.renderer.error)
		frame: map[string]int
		defer delete(frame)
		for timing in gpu.renderer_stats(&f.renderer).timings {
			if strings.has_prefix(timing.name, "particle") {frame[timing.name] += 1}
		}
		for name, count in frame {
			seen[strings.clone(name, context.temp_allocator)] = max(seen[name], count)
		}
	}
	for name in ([]string{"particle begin", "particle emit", "particle simulate", "particle steps", "particle finish", "particle sprites"}) {
		testing.expectf(t, seen[name] == 1, "the profiler lists %q once a frame: %v", name, seen)
	}
}

// The ranges of each emitter point at its rows and its counters: as many
// alive as its rows hold, and the bytes it holds of the pool.
@(test)
particle_ranges_point_at_the_rows_and_counters_of_each_emitter :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 64, 48)
	if !initialized {return}
	a, b := test_emitter(1, {0, 0, 0}), test_emitter(2, {1, 0, 0})
	a.info.lifetime, b.info.lifetime = {5, 5}, {5, 5}
	b.capacity = 32
	a.spawns, b.spawns = test_burst(10), test_burst(7)
	for e in ([]Emitter_Desc{a, b}) {
		particles, _, state := range_frames(t, f, {a, b}, e.id, e.capacity)
		a.spawns, b.spawns = {}, {}
		testing.expect_value(t, len(particles), int(e.capacity))
		held: u32
		for p in particles {if p.lifetime > 0 {held += 1}}
		testing.expect_value(t, held, u32(10) if e.id == 1 else u32(7))
		testing.expect_value(t, state.alive, held)
		at := pool_slot_find(&f.sync.pool, e.id)
		testing.expect(t, at >= 0 && emitter_bytes(&f.sync.pool, at) >= u64(e.capacity) * size_of(Gpu_Particle))
	}
	_, missing := emitter_ranges(&f.sync.pool, 99, 1)
	testing.expect(t, !missing, "no ranges for an emitter the pool does not hold")
}

// The catalog names the Attributes of a program where its particles keep
// them: a program that writes NaN into heat and 1 into calm.
@(test)
particle_attributes_are_where_the_catalog_names_them :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 64, 48)
	if !initialized {return}
	emitter := test_emitter(1, {0, 0, 0})
	emitter.info.lifetime = {5, 5}
	base.text_set(emitter.info.program[:], "Glitch")
	if !testing.expect_value(t, particle_program_check(&f.assets, &emitter.info, nil, nil, &emitter.program), "") {return}
	program := erender.program_find(&f.assets, "Glitch", .Vfx)
	if !testing.expect(t, program != nil && len(program.attribute_fields) == 2) {return}
	heat, calm := program.attribute_fields[0], program.attribute_fields[1]
	testing.expect(t, heat.name == "heat" && calm.name == "calm" && heat.kind == .Float && calm.offset == 4)
	emitter.spawns = test_burst(5)
	particles, words, _ := range_frames(t, f, {emitter}, emitter.id, emitter.capacity)
	ranges, _ := emitter_ranges(&f.sync.pool, emitter.id, emitter.capacity)
	stride := int(ranges.stride / 4)
	if !testing.expect(t, stride > 0 && len(words) == len(particles) * stride) {return}
	held := 0
	for p, slot in particles {
		if !(p.lifetime > 0) {continue}
		held += 1
		testing.expect(t, math.is_nan(transmute(f32)words[slot * stride + int(heat.offset / 4)]))
		testing.expect_value(t, transmute(f32)words[slot * stride + int(calm.offset / 4)], f32(1))
	}
	testing.expect_value(t, held, 5)
}

// A wall lit from the front, behind what the camera at z 5 sees around the origin.
@(private = "file")
lit_wall :: proc(f: ^Gpu_Fixture) {
	gpu.scene_set_environment(&f.renderer, {direction = {0.2, 0.4, 1}, color = {1, 1, 1}, illuminance = math.PI, enabled = true, indirect = 1, scattering = 1}, {sky = {0.02, 0.02, 0.02}})
	gpu.scene_update(&f.renderer, 0, {{object_id = 1, mesh = f.cube, transform = trs({0, 0, -2}, {12, 12, 0.2}), tint = {0.2, 0.2, 0.2}}}, true)
}

@(private = "file")
FRONT :: gpu.Camera{position = {0, 0, 5}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = gpu.UNIT_EXPOSURE}

// Frames of emitters whose first frame starts one particle each.
@(private = "file")
frames_of_one :: proc(t: ^testing.T, f: ^Gpu_Fixture, emitters: []Emitter_Desc, frames: int, camera: gpu.Camera) {
	DT :: f32(1.0 / 60)
	for i in 0 ..< frames {
		for &e in emitters {e.spawns = test_burst(1) if i == 0 else {}}
		testing.expect(t, frame_emitters(f, &f.sync, emitters, DT))
		testing.expect(t, gpu.renderer_frame(&f.renderer, {camera = camera, time = f32(i) * DT}), f.renderer.error)
	}
	rhi.device_wait_idle(f.device)
}

// Mesh particles of an additive material add its light over the lit scene
// without hiding what is behind them; those of an opaque one go into the
// opaque pass.
@(test)
mesh_particles_of_an_additive_material_add_their_light :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 128, 64, taa = false)
	if !initialized {return}
	r := &f.renderer
	glow := gpu.DEFAULT_MATERIAL
	glow.base_color, glow.alpha_mode = {0.3, 0, 0}, .Additive
	gpu.materials_set(r, {glow})
	lit_wall(f)
	// The blended flag is what emitter_desc gives a mesh of an additive material.
	added := test_emitter(1, {-1.2, 0, 0})
	added.info.render, added.material, added.blended = .Mesh, 1, true
	added.info.lifetime, added.info.size, added.info.soft, added.info.emission_mode, added.info.intensity = {10, 10}, {1, 1}, 0, .Relative, 1
	mesh_choices(&added, f.app.renderer, {f.cube}, {1})
	opaque := test_emitter(2, {1.2, 0, 0})
	opaque.info.render, opaque.info.lifetime, opaque.info.size = .Mesh, {10, 10}, {1, 1}
	mesh_choices(&opaque, f.app.renderer, {f.cube}, {1})
	emitters := [2]Emitter_Desc{added, opaque}
	frames_of_one(t, f, emitters[:], 8, FRONT)
	testing.expect(t, f.sync.pool.meshes && f.sync.pool.sprites, "the opaque and additive meshes both draw")
	testing.expect(t, r.targets.normal == 0 && r.targets.motion == 0, "opaque particles leave the wall in visibility shading")
	pixels, w, ok := capture_pixels(t, r)
	if !ok {return}
	glowing := pixel(pixels, w, project(r, FRONT, {-1.2, 0, 0.5}))
	solid := pixel(pixels, w, project(r, FRONT, {1.2, 0, 0.5}))
	wall := pixel(pixels, w, project(r, FRONT, {0, 1.5, 0}))
	testing.expectf(t, wall[1] > 40, "the wall %v is lit", wall)
	testing.expectf(t, glowing[0] > wall[0] + 40, "the additive cube %v adds its red to the wall %v", glowing, wall)
	testing.expectf(t, glowing[1] > wall[1] - 8 && glowing[2] > wall[2] - 8, "and darkens nothing of it: %v over %v", glowing, wall)
	testing.expectf(t, abs(solid[0] - solid[1]) < 12 && abs(solid[0] - wall[0]) > 8, "the opaque cube %v is drawn as a gray surface, not as the wall %v", solid, wall)
}

// Smoke behind a pane of glass stays behind it, pixel by pixel: the glass layer
// holds the pane, the Blend stage draws the smoke on the side of it the smoke is
// on, and the pane filters the smoke where it lies in front of it, as it does not
// where it ends. A blend that lets no light through has no layer: the Blend stage
// comes after all of them.
@(test)
particle_sprites_behind_glass_stay_behind_it :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 96, 64, taa = false)
	if !initialized {return}
	r := &f.renderer
	glass := gpu.DEFAULT_MATERIAL
	glass.base_color, glass.opacity, glass.alpha_mode, glass.transmission = {1, 0, 0}, 0.6, .Blend, 1
	blend := glass
	blend.transmission, blend.unlit = 0, true
	blend.emission, blend.emission_mode = {1, 0, 0}, .Relative
	gpu.materials_set(r, {glass, blend})
	gpu.scene_set_environment(r, {}, {sky = {0.02, 0.02, 0.02}})
	smoke := test_emitter(1, {0, 0, 0})
	smoke.info.blend, smoke.info.lifetime, smoke.info.size, smoke.info.soft = .Alpha, {10, 10}, {2, 2}, 0
	smoke.info.colors, smoke.info.intensity, smoke.info.emission_mode = {{0.5, 0.5, 0.5, 1}, {0.5, 0.5, 0.5, 1}}, 1, .Relative
	emitters := [1]Emitter_Desc{smoke}
	for filters, i in ([2]bool{true, false}) {
		gpu.scene_update(r, 0, {
			{object_id = 1, mesh = f.cube, transform = trs({0, 0, -2}, {12, 12, 0.2}), tint = {0.05, 0.05, 0.05}},
			{object_id = 2, mesh = f.cube, transform = trs({-0.75, 0, 1}, {1.5, 3, 0.05}), material = gpu.Material_Handle(i + 1), tint = 1},
		}, true)
		frames_of_one(t, f, emitters[:], 6, FRONT)
		pixels, w, ok := capture_pixels(t, r)
		if !ok {return}
		behind := pixel(pixels, w, project(r, FRONT, {-0.4, 0, 0}))
		alone := pixel(pixels, w, project(r, FRONT, {0.4, 0, 0}))
		testing.expectf(t, alone[1] > 40, "the smoke shows where the pane ends: %v", alone)
		if filters {
			testing.expectf(t, behind[0] > behind[1] + 30, "the pane is drawn over the smoke behind it: %v", behind)
			testing.expectf(t, behind[1] < 0.85 * alone[1] && behind[1] > 10, "and filters it by its opacity: %v behind it, %v beside it", behind, alone)
		} else {
			testing.expectf(t, abs(behind[1] - alone[1]) < 0.1 * alone[1], "the smoke goes over the blend: %v, %v beside it", behind, alone)
		}
	}
}

// A sprite that multiplies darkens what is behind it by its color and adds nothing.
@(test)
particle_sprites_that_multiply_darken_what_is_behind :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 96, 64, taa = false)
	if !initialized {return}
	r := &f.renderer
	lit_wall(f)
	filter := test_emitter(1, {0, 0, 0})
	filter.info.blend, filter.info.lifetime, filter.info.soft = .Multiply, {10, 10}, 0
	filter.info.colors = {{0.1, 1, 1, 1}, {0.1, 1, 1, 1}}
	emitters := [1]Emitter_Desc{filter}
	frames_of_one(t, f, emitters[:], 6, FRONT)
	pixels, w, ok := capture_pixels(t, r)
	if !ok {return}
	under := pixel(pixels, w, project(r, FRONT, {0, 0, 0}))
	wall := pixel(pixels, w, project(r, FRONT, {0, 1.5, 0}))
	testing.expectf(t, wall[0] > 40, "the wall %v is lit", wall)
	testing.expectf(t, under[0] < wall[0] * 0.75, "the sprite takes red from the wall: %v over %v", under, wall)
	testing.expectf(t, abs(under[1] - wall[1]) < 12 && abs(under[2] - wall[2]) < 12, "and keeps what its color lets through: %v over %v", under, wall)

	// The sharp scene is dark under the filter, but a rough surface also
	// transmits light from the adjacent bright floor. Filter both equally.
	sheet, made := water_sheet(r)
	if !testing.expect(t, made, r.error) {return}
	gpu.scene_set_environment(r, {}, {sky = 0.001})
	gpu.materials_set(r, {{base_color = 1, alpha_mode = .Blend, transmission = 1, opacity = 1,
	                      thickness = 1, ior = 1.01, roughness = 0.9}})
	sea := gpu.Instance_Desc{object_id = 1, mesh = sheet, transform = trs({0, 1, 0}, {20, 1, 20}), material = 1, tint = 1}
	floor := gpu.Instance_Desc{object_id = 2, mesh = f.cube, transform = trs({0, -4, 0}, {20, 0.2, 20}), tint = 1, emission = 1}
	block := gpu.Instance_Desc{object_id = 3, mesh = f.cube, transform = trs({0, -3.7, 0}, {0.45, 0.2, 0.45})}
	gpu.scene_update(r, 0, {floor, block, sea}, true)
	camera := test_camera({0, 3, 0}, {0, -1, 0})
	camera.up = {0, 0, -1}
	for frame in 0 ..< 8 {
		emitters[0].spawns = {}
		testing.expect(t, frame_emitters(f, &f.sync, emitters[:], 1.0 / 60))
		erender.frame_media(r, {{shape = .Plane, still = 1, ior = 1.01}})
		erender.frame_solid_top(r, 1, 0, camera.position, 1, {})
		testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = f32(6 + frame) / 60}), r.error)
	}
	rhi.device_wait_idle(f.device)
	if image, width, got := capture_pixels(t, r); got {
		glazed := pixel(image, width, project(r, camera, {}))
		testing.expectf(t, glazed.g > 40 && glazed.r < glazed.g * 0.75, "filtered through rough water: %v", glazed)
	}
}

// A sprite far thinner than a pixel is drawn two pixels thick with the light
// of what it covers, so the hairline shows along its length.
@(test)
particle_sprites_thinner_than_a_pixel_show_as_a_line :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 96, 64, taa = false)
	if !initialized {return}
	r := &f.renderer
	gpu.scene_set_environment(r, {}, {sky = {0.02, 0.02, 0.02}})
	line := test_emitter(1, {0, 0, 0})
	line.info.lifetime, line.info.size, line.info.soft, line.info.intensity = {10, 10}, {2, 2}, 0, 200
	line.info.scale = {1, 0.005, 1}
	emitters := [1]Emitter_Desc{line}
	frames_of_one(t, f, emitters[:], 6, FRONT)
	pixels, w, ok := capture_pixels(t, r)
	if !ok {return}
	brightest :: proc(pixels: []u8, w: int, at: [2]int) -> int {
		best := 0
		for dy in -1 ..= 1 {best = max(best, int(pixel(pixels, w, {at.x, at.y + dy})[0]))}
		return best
	}
	sky := int(pixel(pixels, w, project(r, FRONT, {0, 0.6, 0}))[0])
	for x in ([]f32{-0.3, 0, 0.3}) {
		on := brightest(pixels, w, project(r, FRONT, {x, 0, 0}))
		testing.expectf(t, on > sky + 40, "the line shows at x=%v: %v over the sky %v", x, on, sky)
	}
}

// A trail that stops and starts again lays two ribbons: nothing between where
// the first ended and where the second began.
@(test)
ribbons_of_two_stretches_of_emission_do_not_join :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 128, 64, taa = false)
	if !initialized {return}
	r := &f.renderer
	gpu.scene_set_environment(r, {}, {sky = {0.02, 0.02, 0.02}})
	trail := test_emitter(1, {-2, 0, 0})
	trail.info.render, trail.info.lifetime, trail.info.size, trail.info.soft = .Ribbon, {2, 2}, {0.3, 0.3}, 0
	DT :: f32(1.0 / 60)
	birth := u32(0)
	for i in 0 ..< 60 {
		trail.previous = trail.transform
		trail.transform = trs({-2 + f32(i + 1) * 4.0 / 60, 0, 0}, {1, 1, 1})
		trail.spawns = {}
		if i < 20 || i >= 40 {
			trail.spawns = test_rate(2, DT, birth)
			trail.spawns[0].ribbon = 1 if i < 20 else 2
			birth += 2
		}
		frame_emitters(f, &f.sync, {trail}, DT)
		testing.expect(t, gpu.renderer_frame(r, {camera = FRONT, time = f32(i) * DT}), r.error)
	}
	rhi.device_wait_idle(f.device)
	pixels, w, ok := capture_pixels(t, r)
	if !ok {return}
	first := pixel(pixels, w, project(r, FRONT, {-1.3, 0, 0}))
	gap := pixel(pixels, w, project(r, FRONT, {0, 0, 0}))
	second := pixel(pixels, w, project(r, FRONT, {1.3, 0, 0}))
	above := pixel(pixels, w, project(r, FRONT, {0, 0.6, 0}))
	testing.expectf(t, first[0] > above[0] + 60 && second[0] > above[0] + 60, "both stretches lay a band: %v and %v over %v", first, second, above)
	testing.expectf(t, abs(gap[0] - above[0]) < 10, "and nothing joins them: %v, the sky %v", gap, above)
}

// A ribbon wide along the up of its emitter stands on edge seen from above,
// where one that faces the camera lies flat; and its texture repeats every
// ribbon_tile metres from its head (testdata/trail_stripes.slang).
@(test)
ribbons_lie_along_the_up_of_their_emitter_and_tile_by_their_length :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 128, 128, taa = false)
	if !initialized {return}
	r := &f.renderer
	surface := gpu.program_find(r, "Trail_Stripes", .Surface)
	if !testing.expect(t, surface != nil, "testdata has the Surface program Trail_Stripes") {return}
	stripes := gpu.DEFAULT_MATERIAL
	stripes.program_id = surface.id
	gpu.materials_set(r, {stripes})
	gpu.scene_set_environment(r, {}, {sky = {0.02, 0.02, 0.02}})
	above := gpu.Camera{position = {0, 6, 0.001}, forward = {0, -6, -0.001}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = gpu.UNIT_EXPOSURE}
	flat := test_emitter(1, {-2, 0, -1})
	flat.info.render, flat.info.lifetime, flat.info.size, flat.info.soft = .Ribbon, {5, 5}, {0.3, 0.3}, 0
	flat.capacity = 256
	upright := flat
	upright.spec = new(Emitter_Info, context.temp_allocator)
	upright.spec^ = flat.spec^
	upright.id, upright.info.ribbon_axis = 2, .Emitter_Up
	tiled := flat
	tiled.spec = new(Emitter_Info, context.temp_allocator)
	tiled.spec^ = flat.spec^
	tiled.id, tiled.material, tiled.info.ribbon_tile = 3, 1, 1
	z := [3]f32{-1, 1, 2.2}
	DT :: f32(1.0 / 60)
	for i in 0 ..< 60 {
		emitters := [3]^Emitter_Desc{&flat, &upright, &tiled}
		for e, k in emitters {
			e.previous = e.transform
			e.transform = trs({-2 + f32(i + 1) * 4.0 / 60, 0, z[k]}, {1, 1, 1})
			e.spawns = test_rate(2, DT, u32(i) * 2)
		}
		frame_emitters(f, &f.sync, {flat, upright, tiled}, DT)
		testing.expect(t, gpu.renderer_frame(r, {camera = above, time = f32(i) * DT}), r.error)
	}
	rhi.device_wait_idle(f.device)
	pixels, w, ok := capture_pixels(t, r)
	if !ok {return}
	sky := pixel(pixels, w, project(r, above, {0, 0, 0}))
	beside_flat := pixel(pixels, w, project(r, above, {0, 0, -1 + 0.1}))
	beside_upright := pixel(pixels, w, project(r, above, {0, 0, 1 + 0.1}))
	testing.expectf(t, beside_flat[0] > sky[0] + 60, "the ribbon that faces the camera lies flat: %v, the sky %v", beside_flat, sky)
	testing.expectf(t, abs(beside_upright[0] - sky[0]) < 10, "the one along the up of its emitter stands on edge: %v, the sky %v", beside_upright, sky)
	// Its head is at x 2: white the first half metre of each metre from it, black the second.
	for x, k in ([4]f32{1.75, 1.25, 0.75, 0.25}) {
		shown := pixel(pixels, w, project(r, above, {x, 0, z[2]}))
		white := k % 2 == 0
		testing.expectf(t, white == (shown[0] > sky[0] + 60), "at x %v, %v metres from its head, the stripes show %v", x, 2 - x, shown)
	}
}

// A Mesh particle that faces as its emitter turns as the emitter was when it
// was born, and the scale of its effect stretches it along each axis.
@(test)
mesh_particles_turn_as_their_emitter_was_and_scale_by_axis :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 128, 128, taa = false)
	if !initialized {return}
	r := &f.renderer
	gpu.scene_set_environment(r, {direction = {0.2, 0.4, 1}, color = {1, 1, 1}, illuminance = 4 * math.PI, enabled = true, indirect = 1, scattering = 1}, {sky = {0.02, 0.02, 0.02}})
	stick, added := stick_mesh(r)
	if !testing.expect(t, added) {return}
	camera := test_camera({0, 0, 3})
	for _ in 0 ..< 3 {testing.expect(t, gpu.renderer_frame(r, {camera = camera}), r.error)}
	// Born turned a quarter about y, its z along the x of the world; then the emitter turns back.
	turned: matrix[4, 4]f32 = 1
	turned[0, 0], turned[0, 2], turned[2, 0], turned[2, 2] = 0, 1, -1, 0
	sticks := test_emitter(1, {0, 0, 0})
	sticks.info.render, sticks.info.lifetime, sticks.info.size, sticks.info.lit = .Mesh, {30, 30}, {1, 1}, true
	sticks.info.facing, sticks.info.scale = .Emitter, {1, 3, 1}
	sticks.transform, sticks.previous = turned, turned
	if !testing.expect(t, mesh_choices(&sticks, f.app.renderer, {stick}, {1})) {return}
	for i in 0 ..< 12 {
		sticks.spawns = test_burst(1) if i == 0 else {}
		if i == 1 {sticks.previous, sticks.transform = turned, 1}
		if i == 2 {sticks.previous = 1}
		testing.expect(t, frame_emitters(f, &f.sync, {sticks}, 1.0 / 60))
		testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = f32(i) / 60}), r.error)
	}
	rhi.device_wait_idle(f.device)
	pixels, w, ok := capture_pixels(t, r)
	if !ok {return}
	sky := pixel(pixels, w, project(r, camera, {0, 0.6, 0}))
	for x in ([]f32{-0.35, 0.35}) {
		along := pixel(pixels, w, project(r, camera, {x, 0, 0}))
		testing.expectf(t, along[0] > sky[0] + 30, "the stick lies along x, as its emitter was turned at its birth: at x %v %v, the sky %v", x, along, sky)
	}
	thick := pixel(pixels, w, project(r, camera, {0.2, 0.12, 0}))
	testing.expectf(t, thick[0] > sky[0] + 30, "three times as thick along y: %v, the sky %v", thick, sky)
	beyond := pixel(pixels, w, project(r, camera, {0.2, 0.3, 0}))
	testing.expectf(t, abs(beyond[0] - sky[0]) < 10, "and no more: %v, the sky %v", beyond, sky)
}

// Particles that move with their emitter take nothing more of its motion by
// inherit_velocity, and their meshes are drawn coming from where the emitter
// was the frame before (motion vectors).
@(test)
local_particles_move_with_their_emitter_once :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 128, 64, taa = false)
	if !initialized {return}
	r := &f.renderer
	gpu.scene_set_environment(r, {direction = {0.2, 0.4, 1}, color = {1, 1, 1}, illuminance = 4 * math.PI, enabled = true, indirect = 1, scattering = 1}, {sky = {0.02, 0.02, 0.02}})
	ridden := test_emitter(1, {-1, 0, 0})
	ridden.info.render, ridden.info.lifetime, ridden.info.size, ridden.info.local_space = .Mesh, {30, 30}, {0.5, 0.5}, true
	mesh_choices(&ridden, f.app.renderer, {f.cube}, {1})
	inheriting := ridden
	inheriting.spec = new(Emitter_Info, context.temp_allocator)
	inheriting.spec^ = ridden.spec^
	inheriting.id, inheriting.info.inherit_velocity = 2, 1
	inheriting.transform = trs({-1, 20, 0}, {1, 1, 1})
	inheriting.previous = inheriting.transform
	STEP :: f32(0.02)
	DT :: f32(1.0 / 60)
	frame :: proc(t: ^testing.T, f: ^Gpu_Fixture, emitters: []Emitter_Desc, i: int, view: gpu.Debug_View) {
		for &e in emitters {
			e.previous = e.transform
			e.transform[0, 3] += STEP
			e.spawns = test_burst(1) if i == 0 else {}
		}
		testing.expect(t, frame_emitters(f, &f.sync, emitters, DT))
		testing.expect(t, gpu.renderer_frame(&f.renderer, {camera = FRONT, time = f32(i) * DT, inspection = {mode = view}}), f.renderer.error)
	}
	emitters := [2]Emitter_Desc{ridden, inheriting}
	for i in 0 ..< 20 {frame(t, f, emitters[:], i, .None)}
	for i in 20 ..< 23 {frame(t, f, emitters[:], i, .Motion)}
	rhi.device_wait_idle(f.device)
	pixels, w, _, ok := gpu.renderer_capture(r)
	testing.expect(t, ok, r.error)
	if !ok {return}
	moving := pixel(pixels, w, project(r, FRONT, {emitters[0].transform[0, 3], 0, 0.25}))
	still := pixel(pixels, w, project(r, FRONT, {1.5, 0.5, 0}))
	delete(pixels)
	testing.expectf(t, moving[0] > still[0] + 20, "the mesh that rides its emitter moves on screen as it does: %v, what stays %v", moving, still)
	read := test_frame_read(t, f, emitters[:], DT, FRONT, 1, {pool_buffer(&f.sync.pool, .Particles), {}})
	if read[0] == nil {return}
	slot := u32(pool_slot_find(&f.sync.pool, 2))
	found := false
	for p in mem.slice_data_cast([]Gpu_Particle, read[0]) {
		if p.lifetime <= 0 || p.emitter != slot {continue}
		found = true
		testing.expectf(t, linalg.length(p.position) < 0.01 && linalg.length(p.velocity) < 0.01, "it stays where its emitter is: at %v going %v of its emitter", p.position, p.velocity)
	}
	testing.expect(t, found)
}

// In daylight (EV 15 under a noon sun) an unlit particle shows its emission in
// the units of its emitter: one relative to the exposure shows whether the
// emission comes from a Surface program or from its color, and ones too bright
// for the half floats of the image saturate to white instead of going black.
@(test)
unlit_particles_show_their_emission_in_their_own_units_in_daylight :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 96, 64, taa = true)
	if !initialized {return}
	r := &f.renderer
	surface := gpu.program_find(r, "Particle_Data", .Surface)
	if !testing.expect(t, surface != nil, "testdata has the Surface program Particle_Data") {return}
	glowing := gpu.DEFAULT_MATERIAL
	glowing.program_id = surface.id
	gpu.materials_set(r, {glowing})
	gpu.scene_set_environment(r, {direction = {0, 1, 0}, color = {1, 1, 1}, illuminance = 100000, enabled = true, indirect = 1, scattering = 1}, {background = {0, 0, 0}, use_background = true})
	daylight := FRONT
	daylight.exposure = {mode = .Manual, ev100 = 15, own = true}
	program := test_emitter(1, {-1, 0, 0})
	program.material, program.info.blend, program.info.emission_mode = 1, .Alpha, .Relative
	bright := test_emitter(2, {1, 0, 0})
	bright.info.emission_mode, bright.info.intensity = .Relative, 1e6
	program.info.lifetime, bright.info.lifetime = {10, 10}, {10, 10}
	// Two of them add up over each other.
	again := bright
	again.id = 3
	emitters := [3]Emitter_Desc{program, bright, again}
	frames_of_one(t, f, emitters[:], 6, daylight)
	pixels, w, ok := capture_pixels(t, r)
	if !ok {return}
	green := pixel(pixels, w, project(r, daylight, {-1, 0, 0}))
	white := pixel(pixels, w, project(r, daylight, {1, 0, 0}))
	testing.expectf(t, green[1] > 100 && green[1] > green[0] + 60, "the relative emission of its Surface program shows: %v", green)
	testing.expectf(t, min(white[0], white[1], white[2]) > 200, "an emission past what the image holds saturates to white: %v", white)
}

// A program that gives the births of its emitter starts none while the clock
// of the emitter never emitted, whatever the frame covers of it (a frame
// longer than the ticks of its clock, the first of its range), and starts
// them once it emits (testdata/sprinkle.slang).
@(test)
program_births_wait_for_their_emitter_to_emit :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 96, 64, taa = false)
	if !initialized {return}
	r := &f.renderer
	program := erender.program_find(&f.assets, "Sprinkle", .Vfx)
	if !testing.expect(t, program != nil && program.births, "testdata has the Vfx program Sprinkle, which gives its births") {return}
	waiting := test_emitter(1, {0, 0, 0})
	waiting.info.lifetime = {30, 30}
	waiting.owner = core.Entity(1)
	waiting.program = {id = program.id, attributes = u32(program.attributes), births = true}
	waiting.program.parameters[0][0] = 600
	base.text_set(waiting.info.program[:], program.name)
	TICK :: f32(1.0 / 60)
	// Two ticks of the clock to each frame, the first of them one tick old.
	frames :: proc(t: ^testing.T, f: ^Gpu_Fixture, e: ^Emitter_Desc, age: ^f32, count: int, emits: bool) {
		for _ in 0 ..< count {
			age^ += TICK if age^ == 0 else 2 * TICK
			e.age = age^
			if emits {e.birth_limit = age^}
			testing.expect(t, frame_emitters(f, &f.sync, {e^}, 2 * TICK))
			testing.expect(t, gpu.renderer_frame(&f.renderer, {camera = FRONT, time = age^}), f.renderer.error)
		}
		rhi.device_wait_idle(f.device)
	}
	age: f32
	frames(t, f, &waiting, &age, 6, false)
	testing.expect_value(t, particles_alive(f), u32(0))
	frames(t, f, &waiting, &age, 6, true)
	testing.expect(t, particles_alive(f) > 0, "once its emitter emits, its program starts particles")
}

// A Mesh particle takes the turn in the world and the scale along each axis
// its program gives it, in place of the facing of its effect, in the opaque pass
// and blended over it (testdata/lay_across.slang).
@(test)
mesh_particles_take_the_turn_and_the_scale_of_their_program :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 128, 128, taa = false)
	if !initialized {return}
	r := &f.renderer
	gpu.scene_set_environment(r, {direction = {0.2, 0.4, 1}, color = {1, 1, 1}, illuminance = 4 * math.PI, enabled = true, indirect = 1, scattering = 1}, {sky = {0.02, 0.02, 0.02}})
	glow := gpu.DEFAULT_MATERIAL
	glow.base_color, glow.alpha_mode = {1, 1, 1}, .Additive
	gpu.materials_set(r, {glow})
	stick, added := stick_mesh(r)
	if !testing.expect(t, added) {return}
	program := erender.program_find(&f.assets, "Lay_Across", .Vfx)
	if !testing.expect(t, program != nil, "testdata has the Vfx program Lay_Across") {return}
	camera := test_camera({0, 0, 3})
	for _ in 0 ..< 3 {testing.expect(t, gpu.renderer_frame(r, {camera = camera}), r.error)}
	// The opaque one above, the additive one below; neither turns by its effect.
	heights := [2]f32{0.7, -0.7}
	sticks: [2]Emitter_Desc
	for &e, i in sticks {
		e = test_emitter(u64(i + 1), {0, heights[i], 0})
		e.info.render, e.info.lifetime, e.info.size, e.info.lit = .Mesh, {30, 30}, {1, 1}, i == 0
		e.program = {id = program.id, attributes = u32(program.attributes)}
		base.text_set(e.info.program[:], program.name)
		if i == 1 {e.material, e.blended, e.info.emission_mode, e.info.intensity = 1, true, .Relative, 1}
		if !testing.expect(t, mesh_choices(&e, f.app.renderer, {stick}, {1})) {return}
	}
	frames_of_one(t, f, sticks[:], 12, camera)
	pixels, w, ok := capture_pixels(t, r)
	if !ok {return}
	sky := pixel(pixels, w, project(r, camera, {0, 0, 0}))
	for y, i in heights {
		name := "blended" if i == 1 else "opaque"
		for x in ([]f32{-0.35, 0.35}) {
			along := pixel(pixels, w, project(r, camera, {x, y, 0}))
			testing.expectf(t, along[0] > sky[0] + 30, "the %s stick lies along x, as its program turns it: at x %v %v, the sky %v", name, x, along, sky)
		}
		thick := pixel(pixels, w, project(r, camera, {0.2, y + 0.12, 0}))
		testing.expectf(t, thick[0] > sky[0] + 30, "the %s stick is three times as thick along y: %v, the sky %v", name, thick, sky)
		beyond := pixel(pixels, w, project(r, camera, {0.2, y + 0.3, 0}))
		testing.expectf(t, abs(beyond[0] - sky[0]) < 10, "and no more: %v, the sky %v", beyond, sky)
	}
}

// The Surface program of the material of a particle reads the share of its
// life the particle lived, its color apart from that of its mesh (white on a
// quad) and where the eye of the view is (testdata/particle_seen.slang).
@(test)
particle_programs_see_the_life_and_the_color_of_their_particle_apart_from_its_mesh :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 96, 64, taa = false)
	if !initialized {return}
	r := &f.renderer
	surface := gpu.program_find(r, "Particle_Seen", .Surface)
	if !testing.expect(t, surface != nil && surface.reads >= {.Particle, .View}, "testdata has the Surface program Particle_Seen, which reads its particle and the view") {return}
	seen := gpu.DEFAULT_MATERIAL
	seen.program_id, seen.alpha_mode = surface.id, .Additive
	gpu.materials_set(r, {seen})
	// A square that faces the camera, blue at its vertices.
	blue := [3]f32{0, 0, 1}
	square := []gpu.Mesh_Vertex {
		{position = {-0.5, -0.5, 0}, normal = {0, 0, 1}, color = blue, tangent = {1, 0, 0, 1}},
		{position = {0.5, -0.5, 0}, normal = {0, 0, 1}, color = blue, tangent = {1, 0, 0, 1}},
		{position = {0.5, 0.5, 0}, normal = {0, 0, 1}, color = blue, tangent = {1, 0, 0, 1}},
		{position = {-0.5, 0.5, 0}, normal = {0, 0, 1}, color = blue, tangent = {1, 0, 0, 1}},
	}
	mesh, made := gpu.mesh_add(r, square, []u32{0, 1, 2, 0, 2, 3})
	if !testing.expect(t, made, r.error) {return}
	gpu.scene_set_environment(r, {}, {sky = {0, 0, 0}})
	GREEN :: [4]f32{0, 1, 0, 1}
	MAGENTA :: [4]f32{1, 0, 1, 1}
	Case :: struct {name: string, x: f32, color: [4]f32, age: f32, mesh: bool, shows: [3]bool}
	// A quad faces the eye wherever it is; the square, only in front of it.
	cases := []Case {
		{"a young green quad", -3, GREEN, 0, false, {false, true, true}},
		{"an old magenta quad", -1.5, MAGENTA, 9.5, false, {true, false, false}},
		{"a young green mesh with blue vertices in front of the eye", 0, GREEN, 0, true, {false, true, true}},
		{"a young green mesh with blue vertices seen from a side", 3, GREEN, 0, true, {false, false, true}},
	}
	emitters := make([]Emitter_Desc, len(cases), context.temp_allocator)
	for c, i in cases {
		e := &emitters[i]
		e^ = test_emitter(u64(i + 1), {c.x, 0, 0})
		e.material, e.info.lifetime, e.info.colors, e.info.intensity = 1, {10, 10}, {c.color, c.color}, 1
		if c.mesh {
			e.info.render, e.blended = .Mesh, true
			if !testing.expect(t, mesh_choices(e, f.app.renderer, {mesh}, {1})) {return}
		}
	}
	DT :: f32(1.0 / 60)
	for i in 0 ..< 6 {
		for &e, k in emitters {
			e.spawns = test_burst(1) if i == 0 else {}
			e.spawns[0].age = cases[k].age
		}
		testing.expect(t, frame_emitters(f, &f.sync, emitters, DT))
		testing.expect(t, gpu.renderer_frame(r, {camera = FRONT, time = f32(i) * DT}), r.error)
	}
	rhi.device_wait_idle(f.device)
	pixels, w, ok := capture_pixels(t, r)
	if !ok {return}
	for c in cases {
		got := pixel(pixels, w, project(r, FRONT, {c.x, 0, 0}))
		for shows, channel in c.shows {
			testing.expectf(t, (got[channel] > 100) == shows && (got[channel] < 80) != shows, "%s shows %v of red (its life), green (the color of its particle) and blue (the life left by the color of its mesh): %v", c.name, c.shows, got)
		}
	}
}

// What the particles of a world wrote of their lights in a frame, read back
// with the particles of one emitter in the same frame: the lights they gave
// (also those past the most shown) and the first LIGHTS_READ of them.
@(private = "file")
Lights_Read :: struct {
	sync:  ^Particle_Sync,
	id:    u64, // an emitter whose particles come back with them; 0: none
	count: u32,
	time:  f32, // of the frames so far
}

@(private = "file")
LIGHTS_READ :: 16

@(private = "file")
lights_read_pass :: proc(pass: ^erender.Pass, user: rawptr) {
	r := cast(^Lights_Read)user
	if pass.world != r.sync.world {return}
	erender.pass_readback(pass, pool_buffer(&r.sync.pool, .Events), LIGHTS_AT, {"vfx test lights", (1 + LIGHTS_READ) * LIGHT_BYTES})
	if r.id == 0 {return}
	if ranges, ok := emitter_ranges(&r.sync.pool, r.id, r.count); ok {
		erender.pass_readback(pass, ranges.particles.buffer, ranges.particles.offset, {"vfx test lit particles", ranges.particles.size})
	}
}

// Frames of the emitters, each read back, and what came back of the last
// of them; first: the emitters of the first frame start their bursts.
@(private = "file")
lights_frames :: proc(t: ^testing.T, f: ^Gpu_Fixture, emitters: []Emitter_Desc, frames: int, camera: gpu.Camera, read: ^Lights_Read, dt: f32 = 1.0 / 60, lights: u32 = PARTICLE_LIGHTS) -> (given: u32, shown: []gpu.Gpu_Light, particles: []Gpu_Particle) {
	for _ in 0 ..< frames {
		testing.expect(t, frame_emitters(f, &f.sync, emitters, dt, lights = lights))
		for &e in emitters {e.spawns = {}}
		erender.frame_node(f.app.renderer,{stage=.Simulate,name="lights read pass",record=lights_read_pass,user=read})
		read.time += dt
		testing.expect(t, gpu.renderer_frame(&f.renderer, {camera = camera, time = read.time}), f.renderer.error)
	}
	rhi.device_wait_idle(f.device)
	data, _, ok := gpu.readback(&f.renderer, f.sync.world, "vfx test lights")
	if !testing.expect(t, ok, "the lights come back") {return}
	given = (^u32)(raw_data(data))^
	all := mem.slice_data_cast([]gpu.Gpu_Light, data[LIGHT_BYTES:])
	shown = all[:min(int(given), int(lights), len(all))]
	if read.id != 0 {
		if bytes, _, have := gpu.readback(&f.renderer, f.sync.world, "vfx test lit particles"); have {particles = mem.slice_data_cast([]Gpu_Particle, bytes)}
	}
	return
}

// A Light emitter of `count` particles at `position` that start with
// `velocity`, each with a white light of `intensity` cd that reaches `range`.
@(private = "file")
light_emitter :: proc(id: u64, position, velocity: [3]f32, intensity, range: f32, count: u32 = 1) -> Emitter_Desc {
	e := test_emitter(id, position)
	e.capacity = max(count, 1)
	e.info.render, e.info.lifetime, e.info.speed = .Light, {100, 100}, {0, 0}
	e.info.velocity = {velocity, velocity}
	e.info.light = {color = {1, 1, 1}, intensity = intensity, range = range, radius = 0.05, indirect = 1, scattering = 1}
	e.spawns = test_burst(count)
	return e
}

// Two lights of particles that fly apart light the wall where each is in the
// same frame (its place is that of its particle when the frame draws), not
// where they started, and a blended panel beside them; the light tree of the
// CPU is not built again for them. Without the lights, the same frame is dark.
@(test)
particle_lights_light_opaque_and_translucent_surfaces_where_they_fly :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 96, 64, taa = false)
	if !initialized {return}
	r := &f.renderer
	panel := gpu.DEFAULT_MATERIAL
	panel.opacity, panel.alpha_mode, panel.roughness = 0.9, .Blend, 0.8
	gpu.materials_set(r, {panel})
	gpu.scene_set_environment(r, {}, {sky = {0.001, 0.001, 0.001}})
	// A wall on the left; on the right, a panel with nothing behind it.
	gpu.scene_update(r, 0, {
		{object_id = 1, mesh = f.cube, transform = trs({-3, 0, -1}, {6, 12, 0.2}), tint = {0.8, 0.8, 0.8}},
		{object_id = 2, mesh = f.cube, transform = trs({1.2, 0, -0.6}, {1.6, 1.6, 0.05}), material = 1},
	}, true)
	left := light_emitter(1, {0, 0, -0.3}, {-2, 0, 0}, 2, 1)
	right := light_emitter(2, {0, 0, -0.3}, {2, 0, 0}, 10, 1)
	emitters := [2]Emitter_Desc{left, right}
	read := Lights_Read{sync = &f.sync, id = 1, count = 1}
	_, _, _ = lights_frames(t, f, emitters[:], 4, FRONT, &read)
	sets := r.scene.light_revision
	given, shown, particles := lights_frames(t, f, emitters[:], 26, FRONT, &read)
	testing.expect_value(t, given, u32(2))
	if !testing.expect(t, len(shown) == 2 && len(particles) == 1 && particles[0].lifetime > 0) {return}
	flew := particles[0].position
	testing.expectf(t, flew.x < -0.8, "the particle flew left: %v", flew)
	matched := false
	for l in shown {matched ||= linalg.length(l.position_range.xyz - flew) < 1e-4}
	testing.expectf(t, matched, "a light is where its particle is in the same frame: %v, lights %v %v", flew, shown[0].position_range, shown[1].position_range)
	testing.expect_value(t, r.scene.light_revision, sets)
	lit, w, _, ok := gpu.renderer_capture(r)
	if !testing.expect(t, ok, r.error) {return}
	defer delete(lit)
	// The same frame without them.
	testing.expect(t, frame_emitters(f, &f.sync, emitters[:], 0, lights = 0))
	testing.expect(t, gpu.renderer_frame(r, {camera = FRONT, time = read.time}), r.error)
	dark, _, _, have := gpu.renderer_capture(r)
	if !testing.expect(t, have, r.error) {return}
	defer delete(dark)
	for c in ([]struct {at: [3]f32, lit: bool, what: string}{
		{{flew.x, 0, -0.9}, true, "the wall where the left light flew"},
		{{-flew.x, 0, -0.575}, true, "the blended panel before the right light"},
		{{-0.15, 0, -0.9}, false, "the wall where they started"},
		{{-3, 0, -0.9}, false, "the wall out of their reach"},
	}) {
		p := project(r, FRONT, c.at)
		on, off := pixel(lit, w, p), pixel(dark, w, p)
		if c.lit {testing.expectf(t, on.x > off.x + 30, "%s is lit: %v over %v", c.what, on, off)}
		else {testing.expectf(t, abs(on.x - off.x) <= 4, "%s is not: %v and %v", c.what, on, off)}
	}
}

// A Light layer draws no sprite of its particles, red as they are, and gives
// the lights its program gives (testdata/beacon.slang): none while they are
// young, then blue.
@(test)
particle_lights_of_a_light_layer_come_from_its_program_and_draw_nothing :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 96, 64, taa = false)
	if !initialized {return}
	r := &f.renderer
	program := erender.program_find(&f.assets, "Beacon", .Vfx)
	if !testing.expect(t, program != nil, "testdata has the Vfx program Beacon") {return}
	gpu.scene_set_environment(r, {}, {sky = {0.001, 0.001, 0.001}})
	gpu.scene_update(r, 0, {{object_id = 1, mesh = f.cube, transform = trs({0, 0, -1}, {12, 12, 0.2}), tint = {0.8, 0.8, 0.8}}}, true)
	beacon := light_emitter(1, {0, 0, -0.4}, {}, 0, 0)
	beacon.info.colors, beacon.info.intensity, beacon.info.size = {{1, 0, 0, 1}, {1, 0, 0, 1}}, 50, {0.6, 0.6}
	beacon.program.id, beacon.program.attributes = program.id, u32(program.attributes)
	base.text_set(beacon.info.program[:], program.name)
	emitters := [1]Emitter_Desc{beacon}
	read := Lights_Read{sync = &f.sync}
	given, _, _ := lights_frames(t, f, emitters[:], 6, FRONT, &read)
	testing.expect_value(t, given, u32(0))
	given2, shown, _ := lights_frames(t, f, emitters[:], 34, FRONT, &read)
	testing.expect_value(t, given2, u32(1))
	if len(shown) == 1 {
		testing.expectf(t, shown[0].color_intensity.z > shown[0].color_intensity.x * 5 && shown[0].position_range.w == 2, "blue, as far as its program says: %v", shown[0])
	}
	pixels, w, ok := capture_pixels(t, r)
	if !ok {return}
	at := pixel(pixels, w, project(r, FRONT, {0, 0, -0.4}))
	near := pixel(pixels, w, project(r, FRONT, {0.5, 0.3, -0.9}))
	testing.expectf(t, at.z > at.x + 30, "no red sprite where the particle is, the wall lit blue behind it: %v", at)
	testing.expectf(t, near.z > near.x + 20, "the wall around it lit blue: %v", near)
}

// Past the most lights a world shows, those of a Light layer stay and the
// others are left out, counted and reported (vfx.lights_over); a fraction
// gives the same particles a light in every frame, and the most of an
// emitter holds.
@(test)
particle_lights_keep_light_layers_first_within_the_most_the_world_shows :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 64, 48, taa = false)
	if !initialized {return}
	gpu.scene_set_environment(&f.renderer, {}, {sky = {0.001, 0.001, 0.001}})
	sparks := light_emitter(1, {2, 0, 0}, {}, 1, 0.5, 300)
	sparks.info.render, sparks.info.shape, sparks.info.shape_size = .Velocity, .Sphere, {0.3, 0.3, 0.3}
	beacon := light_emitter(2, {-2, 0, 0}, {}, 5, 1, 3)
	beacon.info.shape, beacon.info.shape_size = .Sphere, {0.2, 0.2, 0.2}
	emitters := [2]Emitter_Desc{sparks, beacon}
	read := Lights_Read{sync = &f.sync}
	given, shown, _ := lights_frames(t, f, emitters[:], 6, FRONT, &read, lights = 8)
	testing.expect_value(t, given, u32(303))
	if testing.expect_value(t, len(shown), 8) {
		for l, i in shown {
			if i < 3 {testing.expectf(t, l.position_range.x < -1.5, "light %d is of the Light layer: %v", i, l.position_range)}
			else {testing.expectf(t, l.position_range.x > 1.5, "light %d is of the sparks: %v", i, l.position_range)}
		}
	}
	counted, _ := erender.counters(f.app.renderer, "particles")
	testing.expect_value(t, counted[2], u32(295))
	testing.expect_value(t, counted[3], u32(8))
	problems: core.Problems
	lights_report(&problems, f.app.renderer, &f.sync.pool)
	testing.expect(t, core.problem_find(&problems, core.NONE, "vfx.lights_over") != nil, "the lights left out are reported")

	// A half of the particles of one, by their seeds, and at most five of another.
	half := light_emitter(3, {-2, 0, 0}, {}, 1, 0.5, 64)
	half.info.shape, half.info.shape_size, half.info.light.fraction = .Sphere, {0.3, 0.3, 0.3}, 0.5
	few := light_emitter(4, {2, 0, 0}, {}, 1, 0.5, 64)
	few.info.shape, few.info.shape_size, few.info.light.max_lights = .Sphere, {0.3, 0.3, 0.3}, 5
	read2 := Lights_Read{sync = &f.sync}
	halves := [1]Emitter_Desc{half}
	first_given, first, _ := lights_frames(t, f, halves[:], 6, FRONT, &read2)
	again_given, again, _ := lights_frames(t, f, halves[:], 3, FRONT, &read2)
	testing.expectf(t, first_given > 16 && first_given < 48, "about a half of 64: %d", first_given)
	testing.expect_value(t, again_given, first_given)
	for l in first {
		kept := false
		for m in again {kept ||= l.position_range == m.position_range}
		testing.expectf(t, kept, "the same particles keep their lights: %v", l.position_range)
	}
	fews := [1]Emitter_Desc{few}
	few_given, _, _ := lights_frames(t, f, fews[:], 6, FRONT, &read2)
	testing.expect_value(t, few_given, u32(5))
}

// Paused, the lights of particles stay where they are in every frame; once
// the origin of the renderer jumps, they are where their particles are,
// relative to it.
@(test)
particle_lights_hold_while_paused_and_follow_an_origin_jump :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 64, 48, taa = false)
	if !initialized {return}
	camera := FRONT
	camera.far = 14000
	moving := light_emitter(1, {0, 0, 0}, {1, 0, 0}, 2, 1)
	emitters := [1]Emitter_Desc{moving}
	read := Lights_Read{sync = &f.sync, id = 1, count = 1}
	_, before, _ := lights_frames(t, f, emitters[:], 12, camera, &read)
	if !testing.expect_value(t, len(before), 1) {return}
	emitters[0].paused = true
	_, held, _ := lights_frames(t, f, emitters[:], 4, camera, &read, dt = 0)
	_, still, _ := lights_frames(t, f, emitters[:], 4, camera, &read, dt = 0)
	if !testing.expect(t, len(held) == 1 && len(still) == 1) {return}
	testing.expect_value(t, held[0].position_range, still[0].position_range)
	world := held[0].position_range.xyz + gpu.renderer_origin(&f.renderer)
	camera.position.x = 8192
	_, jumped, particles := lights_frames(t, f, emitters[:], 4, camera, &read, dt = 0)
	origin := gpu.renderer_origin(&f.renderer)
	testing.expect(t, origin.x != 0, "the origin jumped")
	if !testing.expect(t, len(jumped) == 1 && len(particles) == 1) {return}
	testing.expectf(t, linalg.length(jumped[0].position_range.xyz + origin - world) < 1e-2, "the light stays where it was in the world: %v + %v, was %v", jumped[0].position_range.xyz, origin, world)
	testing.expectf(t, linalg.length(jumped[0].position_range.xyz - particles[0].position) < 1e-4, "and where its particle is: %v", particles[0].position)
}

// A texture of one color, made while running.
@(private = "file")
solid_texture :: proc(t: ^testing.T, r: ^gpu.Renderer, color: [4]u8, width, height: int, normal_map := false) -> gpu.Texture_Handle {
	pixels := make([]u8, width * height * 4, context.temp_allocator)
	color := color
	for i in 0 ..< width * height {copy(pixels[i * 4:], color[:])}
	handle, made := gpu.texture_add(r, {pixels = pixels, width = width, height = height, normal_map = normal_map, name = "vfx test"})
	testing.expect(t, made, r.error)
	return handle
}

// The lit image of the view at a pixel, in render units before exposure, as
// the Blend stage left it.
@(private = "file")
display_texel :: proc(t: ^testing.T, f: ^Gpu_Fixture, p: [2]int) -> [4]f32 {
	r := &f.renderer
	texels := make([]f16, int(r.targets.width * r.targets.height) * 4, context.temp_allocator)
	if !testing.expect(t, rhi.texture_read(f.device, r.targets.display, slice.to_bytes(texels)), rhi.device_error(f.device)) {return {}}
	at := (p.y * int(r.targets.width) + p.x) * 4
	return {f32(texels[at]), f32(texels[at + 1]), f32(texels[at + 2]), f32(texels[at + 3])}
}

// A sprite that distorts shifts what is behind it by its distortion: two that
// overlap shift it once by what both add, with no double image; what stands
// in front of it is never pulled over what is behind, while what is behind it
// moves whole, also before a farther wall; what it moves is marked for TAA;
// and the view keeps no target for it once it is gone.
@(test)
particle_distortion_shifts_what_is_behind_once_by_what_overlaps :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 128, 64, taa = false)
	if !initialized {return}
	r := &f.renderer
	// Opaque white, and a normal map leaning along u: each quad shifts what is behind it uniformly.
	lens := gpu.DEFAULT_MATERIAL
	lens.textures[.Base_Color] = solid_texture(t, r, {255, 255, 255, 255}, 4, 4)
	lens.textures[.Normal] = solid_texture(t, r, {204, 128, 230, 255}, 4, 4, normal_map = true)
	gpu.materials_set(r, {lens})
	gpu.scene_set_environment(r, {direction = {0.2, 0.4, 1}, color = {1, 1, 1}, illuminance = math.PI, enabled = true, indirect = 1, scattering = 1}, {sky = {0.02, 0.02, 0.02}})
	// A wall dark left of x 0 and bright right of it; a red post in front of the bright side.
	wall := []gpu.Instance_Desc {
		{object_id = 1, mesh = f.cube, transform = trs({-6, 0, -2}, {12, 12, 0.2}), tint = {0.02, 0.02, 0.02}},
		{object_id = 2, mesh = f.cube, transform = trs({6, 0, -2}, {12, 12, 0.2}), tint = {0.9, 0.9, 0.9}},
		{object_id = 3, mesh = f.cube, transform = trs({0.8, 0.8, 1.5}, {0.4, 1, 0.4}), tint = {0.9, 0.02, 0.02}},
		{object_id = 4, mesh = f.cube, transform = trs({-0.8, -1, -1}, {0.4, 0.8, 0.4}), tint = {0.02, 0.9, 0.02}},
	}
	gpu.scene_update(r, 0, wall, true)
	haze :: proc(id: u64, distortion: f32) -> Emitter_Desc {
		e := test_emitter(id, {0, 0, 0})
		e.material, e.info.blend, e.info.distortion = 1, .Distort, distortion
		e.info.lifetime, e.info.size, e.info.soft, e.info.lit = {10, 10}, {4, 4}, 0, false
		return e
	}
	row := project(r, FRONT, {0, 0, -2}).y
	post_row := project(r, FRONT, {0.8, 0.8, 1.5}).y
	behind_row := project(r, FRONT, {-0.8, -1, -1}).y
	Shown :: struct {edge, mixed, red, green: int, moved: u8, still: u8}
	shown := proc(t: ^testing.T, f: ^Gpu_Fixture, emitters: []Emitter_Desc, row, post_row, behind_row: int) -> (s: Shown) {
		r := &f.renderer
		frames_of_one(t, f, emitters, 6, FRONT)
		pixels, w, ok := capture_pixels(t, r)
		if !ok {return}
		// The first bright pixel along the row, and those neither dark nor bright: a double image.
		dark, bright := pixel(pixels, w, {1, row})[1], pixel(pixels, w, {w - 2, row})[1]
		testing.expectf(t, bright > dark + 60, "the wall is dark %f on the left and bright %f on the right", dark, bright)
		s.edge, s.green = -1, -1
		for x in 0 ..< w {
			green := pixel(pixels, w, {x, behind_row})
			if green[1] > green[0] + 60 && s.green < 0 {s.green = x}
			c := pixel(pixels, w, {x, row})
			if c[1] > (dark + bright) / 2 && s.edge < 0 {s.edge = x}
			if c[1] > dark + 0.25 * (bright - dark) && c[1] < bright - 0.25 * (bright - dark) {s.mixed += 1}
			red := pixel(pixels, w, {x, post_row})
			if red[0] > red[1] + 60 {s.red += 1}
		}
		coverage := make([]u8, int(r.targets.width * r.targets.height), context.temp_allocator)
		if testing.expect(t, rhi.texture_read(f.device, r.targets.reactive, coverage), rhi.device_error(f.device)) {
			s.moved = coverage[row * w + w / 2 - 2]
			s.still = coverage[row * w + 2]
		}
		return
	}
	none := shown(t, f, {}, row, post_row, behind_row)
	testing.expect(t, r.pipelines[.Distortion] == 0, "no pipeline of distortion before a frame distorts")
	one := shown(t, f, {haze(1, 1)}, row, post_row, behind_row)
	testing.expect(t, r.pipelines[.Distortion] != 0, "the first frame that distorts makes its pipeline")
	two := shown(t, f, {haze(2, 0.5), haze(3, 0.5)}, row, post_row, behind_row)
	// 1 m along u at 5 m with a slope of 0.6: some 6.6 of the 128 pixels across.
	testing.expectf(t, none.edge > 0 && none.edge - one.edge >= 5 && none.edge - one.edge <= 8, "the edge at pixel %d shows at %d: shifted toward the left", none.edge, one.edge)
	testing.expectf(t, abs(two.edge - one.edge) <= 1, "two that overlap at half the distortion shift it as one: %d against %d", two.edge, one.edge)
	testing.expectf(t, one.mixed <= 2 && two.mixed <= 2, "no double image: %d and %d pixels between dark and bright", one.mixed, two.mixed)
	testing.expectf(t, one.red == none.red && two.red == none.red, "the red post in front keeps its %d pixels: %d and %d", none.red, one.red, two.red)
	testing.expectf(t, none.green > 0 && none.green - one.green >= 4, "the green post behind it, nearer than the wall, shifts with it: from pixel %d to %d", none.green, one.green)
	testing.expectf(t, one.moved > 200 && one.still == 0 && none.moved == 0, "what moved is marked for TAA (%d), what did not is not (%d, %d)", one.moved, one.still, none.moved)
	testing.expect(t, r.targets.distortion != 0 && r.targets.scene_copy != 0)
	frames_of_one(t, f, {}, 2, FRONT)
	testing.expect_value(t, [2]rhi.Texture{r.targets.distortion, r.targets.scene_copy}, [2]rhi.Texture{0, 0})

	// The water retains the unwarped scene through the rear distortion pass.
	sheet, made := water_sheet(r)
	if !testing.expect(t, made, r.error) {return}
	gpu.materials_set(r, {lens, {base_color = 1, alpha_mode = .Blend, transmission = 1,
	                              opacity = 1, ior = 1.01, thickness = 1}})
	sea := gpu.Instance_Desc{object_id = 5, mesh = sheet, transform = trs({0, 1, 0}, {12, 1, 12}), material = 2, tint = 1}
	floor := gpu.Instance_Desc{object_id = 6, mesh = f.cube, transform = trs({5, -2, 0}, {10, 0.2, 10}), tint = 1, emission = 1}
	gpu.scene_update(r, 0, {sea, floor}, true)
	camera := test_camera({0, 3, 0}, {0, -1, 0})
	camera.up = {0, 0, -1}
	warp := haze(3, 0.5)
	for frame in 0 ..< 6 {
		warp.spawns = test_burst(1) if frame == 0 else {}
		testing.expect(t, frame_emitters(f, &f.sync, {warp}, 1.0 / 60))
		erender.frame_media(r, {{shape = .Plane, still = 1, ior = 1.01}})
		erender.frame_solid_top(r, 5, 0, camera.position, 1, {})
		testing.expect(t, gpu.renderer_frame(r, {camera = camera, time = f32(frame) / 60}), r.error)
	}
	rhi.device_wait_idle(f.device)
	testing.expect(t, r.targets.distortion_source != 0 && r.targets.distortion_source != r.targets.scene_copy)
	if pixels, w, ok := capture_pixels(t, r); ok {
		bent := pixel(pixels, w, {w / 2 - 2, row})
		testing.expectf(t, bent.g > 60, "distortion behind water displaces the bright floor: %v", bent)
	}
	gpu.scene_update(r, 0, wall, true)
	frames_of_one(t, f, {}, 2, FRONT)
	testing.expect_value(t, [2]rhi.Texture{r.targets.distortion, r.targets.distortion_source}, [2]rhi.Texture{0, 0})
	testing.expect(t, r.targets.scene_copy != 0, "the glass still owns its scene copy")
}

// A lit sprite, horizontal quad or ribbon whose material has a normal map
// takes the sun by the normal of each fragment: the one leaning toward the
// sun is the brighter. One whose material transmits light shines with the sun
// behind it, unlike one that does not.
@(test)
lit_particles_shade_the_sun_by_their_normal_map_and_transmit_it_from_behind :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 128, 64, taa = false)
	if !initialized {return}
	r := &f.renderer
	white := solid_texture(t, r, {255, 255, 255, 255}, 4, 4)
	toward, away := gpu.DEFAULT_MATERIAL, gpu.DEFAULT_MATERIAL
	toward.textures[.Base_Color], away.textures[.Base_Color] = white, white
	toward.textures[.Normal] = solid_texture(t, r, {230, 128, 166, 255}, 4, 4, normal_map = true)
	away.textures[.Normal] = solid_texture(t, r, {25, 128, 166, 255}, 4, 4, normal_map = true)
	flat, thin := toward, toward
	flat.textures[.Normal] = solid_texture(t, r, {128, 128, 255, 255}, 4, 4, normal_map = true)
	thin.textures[.Normal] = flat.textures[.Normal]
	thin.diffuse_transmission = {weight = 1, color = {1, 1, 1}}
	gpu.materials_set(r, {toward, away, flat, thin})
	above := gpu.Camera{position = {0, 5, 0}, forward = {0, -1, 0}, up = {0, 0, -1}, fov_y = 60, near = 0.05, far = 100, exposure = gpu.UNIT_EXPOSURE}
	Case :: struct {name: string, render: effect.Particle_Render, camera: gpu.Camera, sun: [3]f32, materials: [2]gpu.Material_Handle, at: f32}
	cases := []Case {
		{"camera-facing sprites", .Billboard, FRONT, {1, 0.2, 0.5}, {1, 2}, 0},
		{"horizontal quads", .Horizontal, above, {1, 1, 0}, {1, 2}, 0},
		{"rising ribbons", .Ribbon, FRONT, {1, 0.2, 0.5}, {1, 2}, 0.6},
		{"sprites with the sun behind", .Billboard, FRONT, {0, 0.2, -1}, {4, 3}, 0},
	}
	DT :: f32(1.0 / 60)
	for c, k in cases {
		gpu.scene_set_environment(r, {direction = linalg.normalize(c.sun), color = {1, 1, 1}, illuminance = 4 * math.PI, enabled = true, indirect = 1, scattering = 1}, {sky = {0.01, 0.01, 0.01}})
		emitters: [2]Emitter_Desc
		for &e, side in emitters {
			e = test_emitter(u64(10 * k + side + 1), {1.5 if side == 0 else -1.5, 0, 0})
			e.material, e.info.render, e.info.blend, e.info.lit = c.materials[side], c.render, .Alpha, true
			e.info.lifetime, e.info.size, e.info.soft, e.info.intensity = {10, 10}, {1.4, 1.4}, 0, 1
			if c.render == .Ribbon {
				e.info.lifetime, e.info.speed, e.info.velocity = {1, 1}, {0, 0}, {{0, 2, 0}, {0, 2, 0}}
			}
		}
		for i in 0 ..< 40 {
			for &e in emitters {
				e.spawns = test_rate(2, DT, u32(i) * 2) if c.render == .Ribbon else (test_burst(1) if i == 0 else {})
			}
			testing.expect(t, frame_emitters(f, &f.sync, emitters[:], DT))
			testing.expect(t, gpu.renderer_frame(r, {camera = c.camera, time = f32(i) * DT}), r.error)
		}
		rhi.device_wait_idle(f.device)
		lit := display_texel(t, f, project(r, c.camera, {1.5, c.at, 0}))
		dark := display_texel(t, f, project(r, c.camera, {-1.5, c.at, 0}))
		testing.expectf(t, lit[1] > dark[1] * 1.5 + 0.02, "%s: %v the brighter by the sun than %v", c.name, lit, dark)
	}
}

// A lit sprite of a stylized material, shaded by its normal map, takes the
// light around it by its shade, as a stylized surface does, also where the
// sun does not reach it: under the sky alone it shows that share of what the
// same sprite of a plain material shows.
@(test)
stylized_lit_particles_take_the_light_around_them_by_their_shade :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 128, 64, taa = false)
	if !initialized {return}
	r := &f.renderer
	plain := gpu.DEFAULT_MATERIAL
	plain.textures[.Base_Color] = solid_texture(t, r, {255, 255, 255, 255}, 4, 4)
	plain.textures[.Normal] = solid_texture(t, r, {128, 128, 255, 255}, 4, 4, normal_map = true)
	stylized := plain
	stylized.stylized = {enabled = true, softness = 1, shade = {0.25, 0.25, 0.25}}
	gpu.materials_set(r, {plain, stylized})
	gpu.scene_set_environment(r, {}, {sky = {0.5, 0.5, 0.5}})
	emitters: [2]Emitter_Desc
	for &e, side in emitters {
		e = test_emitter(u64(side + 1), {-1.5 if side == 0 else 1.5, 0, 0})
		e.material, e.info.blend, e.info.lit = gpu.Material_Handle(side + 1), .Alpha, true
		e.info.lifetime, e.info.size, e.info.soft, e.info.intensity = {10, 10}, {1.4, 1.4}, 0, 1
	}
	frames_of_one(t, f, emitters[:], 40, FRONT)
	rhi.device_wait_idle(f.device)
	whole := display_texel(t, f, project(r, FRONT, {-1.5, 0, 0}))
	shaded := display_texel(t, f, project(r, FRONT, {1.5, 0, 0}))
	ratio := shaded[1] / max(whole[1], 1e-6)
	testing.expectf(t, whole[1] > 0.02 && ratio > 0.18 && ratio < 0.32, "the stylized sprite %v shows a quarter of the plain one %v under the sky: %f", shaded, whole, ratio)
}

// The two frames of a flipbook move along its motion texture before its
// material reads them: a still motion (128 of 255) moves nothing, a strong
// one stays inside its tile, and the material reads where it is between the
// frames (testdata/flip_probe.slang).
@(test)
flipbook_frames_move_along_their_motion_inside_their_tile :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 128, 64, taa = false)
	if !initialized {return}
	r := &f.renderer
	probe := gpu.program_find(r, "Flip_Probe", .Surface)
	if !testing.expect(t, probe != nil && .Particle in probe.reads, "testdata has the Surface program Flip_Probe, which reads its particle") {return}
	shown := gpu.DEFAULT_MATERIAL
	shown.program_id = probe.id
	gpu.materials_set(r, {shown})
	gpu.scene_set_environment(r, {}, {sky = {0, 0, 0}})
	still := solid_texture(t, r, {128, 128, 0, 255}, 64, 32)
	strong := solid_texture(t, r, {255, 128, 0, 255}, 64, 32)
	Case :: struct {name: string, x: f32, motion: gpu.Texture_Handle, scale: f32, across: [2]f32}
	cases := []Case {
		{"without motion", -2.5, 0, 1, {0.45, 0.55}},
		{"with a still motion", 0, still, 1, {0.45, 0.55}},
		{"with a motion past its tile", 2.5, strong, 2, {0, 0.05}},
	}
	emitters := make([]Emitter_Desc, len(cases), context.temp_allocator)
	for c, i in cases {
		e := &emitters[i]
		e^ = test_emitter(u64(i + 1), {c.x, 0, 0})
		e.material, e.motion = 1, c.motion
		e.info.blend, e.info.flipbook, e.info.flipbook_motion_scale = .Alpha, {2, 1}, c.scale
		e.info.lifetime, e.info.size, e.info.soft, e.info.emission_mode = {0.5, 0.5}, {1.6, 1.6}, 0, .Relative
	}
	frames_of_one(t, f, emitters, 6, FRONT)
	between: [3]f32
	for c, i in cases {
		texel := display_texel(t, f, project(r, FRONT, {c.x, 0, 0}))
		if !testing.expectf(t, texel[2] > 0, "%s shows its probe: %v", c.name, texel) {continue}
		across := texel[0] / texel[2]
		between[i] = texel[1] / texel[2]
		testing.expectf(t, across >= c.across[0] && across <= c.across[1], "%s: uv0 at %f across its tile, not in %v", c.name, across, c.across)
	}
	testing.expectf(t, between[0] > 0.2 && between[0] < 0.7 && abs(between[1] - between[0]) < 0.01 && abs(between[2] - between[0]) < 0.01, "each is as far between its frames: %v", between)
}

// PARTICLE_FLAG_RESET (bumping generation) clears both live particles and all
// 512 bytes of PARTICLE_STATES_AT before prepare runs on the reset frame, so
// neither ghost particles nor stale program state survive a reset.
@(test)
particle_reset_clears_live_particles_and_program_state :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 64, 48, taa = false)
	if !initialized {return}
	r := &f.renderer
	program := erender.program_find(&f.assets, "State_Probe", .Vfx)
	if !testing.expect(t, program != nil && program.prepare, "testdata has the Vfx program State_Probe with prepare") {return}
	probe := test_emitter(1, {0, 0, 0})
	probe.info.lifetime = {100, 100}
	base.text_set(probe.info.program[:], program.name)
	if !testing.expect_value(t, particle_program_check(&f.assets, &probe.info, nil, nil, &probe.program), "") {return}
	probe.program.parameters[0][0] = transmute(f32)u32(0x12345678)
	DT :: f32(1.0 / 60)
	// Run 5 frames: word 0 of PARTICLE_STATES_AT reaches 5, word 1 = 0x12345678, word 127 = 104, and 8 particles live.
	for i in 0 ..< 5 {
		probe.spawns = test_burst(8) if i == 0 else {}
		testing.expect(t, frame_emitters(f, &f.sync, {probe}, DT))
		testing.expect(t, gpu.renderer_frame(r, {camera = FRONT, time = f32(i) * DT}), r.error)
	}
	rhi.device_wait_idle(f.device)
	testing.expect_value(t, particles_alive(f), u32(8))
	// Reset via generation bump with stamp = 0xCAFEBABE and 1 new particle:
	// all 8 old particles must be cleared, and prepare must see word 0 == 0 -> stores 1.
	probe.generation += 1
	probe.program.parameters[0][0] = transmute(f32)u32(0xCAFEBABE)
	probe.spawns = test_burst(1)
	testing.expect(t, frame_emitters(f, &f.sync, {probe}, DT))
	testing.expect(t, gpu.renderer_frame(r, {camera = FRONT, time = 5 * DT}), r.error)
	probe.spawns = {}
	read := test_frame_read(t, f, {probe}, DT, FRONT, 6 * DT, {pool_buffer(&f.sync.pool, .Particles), pool_buffer(&f.sync.pool, .Data)})
	if read[0] == nil || read[1] == nil {return}
	slot := u32(pool_slot_find(&f.sync.pool, probe.id))
	live := 0
	for p in mem.slice_data_cast([]Gpu_Particle, read[0]) {
		if p.lifetime <= 0 {continue}
		live += 1
		// Spawned on the reset frame when prepare incremented 0 -> 1.
		testing.expect_value(t, p.rotation, f32(1))
	}
	testing.expect_value(t, live, 1)
	// Now reset again with NO program and NO spawns: live must drop to 0 and all 128 state words must be 0.
	plain := test_emitter(1, {0, 0, 0})
	plain.generation = probe.generation + 1
	plain.spawns = {}
	testing.expect(t, frame_emitters(f, &f.sync, {plain}, DT))
	testing.expect(t, gpu.renderer_frame(r, {camera = FRONT, time = 12 * DT}), r.error)
	read_after := test_frame_read(t, f, {plain}, DT, FRONT, 13 * DT, {pool_buffer(&f.sync.pool, .Particles), pool_buffer(&f.sync.pool, .Data)})
	if read_after[0] == nil || read_after[1] == nil {return}
	ghost := 0
	for p in mem.slice_data_cast([]Gpu_Particle, read_after[0]) {
		if p.lifetime > 0 {ghost += 1}
	}
	testing.expect_value(t, ghost, 0)
	state_at := int(STATES_AT) + int(slot) * STATE_BYTES
	state_words := mem.slice_data_cast([]u32, read_after[1][state_at:][:STATE_BYTES])
	for w, wi in state_words {
		if !testing.expectf(t, w == 0, "state word %d after reset is %x, want 0", wi, w) {break}
	}
}

// Mesh particles with blend == .Distort bypass the opaque pass and refract what is
// behind them in the Distort pass, both with a normal-mapped material and using
// mesh surface normals when no normal map is bound.
@(test)
mesh_particles_distort_what_is_behind :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 128, 64, taa = false)
	if !initialized {return}
	r := &f.renderer
	mapped := gpu.DEFAULT_MATERIAL
	mapped.textures[.Base_Color] = solid_texture(t, r, {255, 255, 255, 255}, 4, 4)
	mapped.textures[.Normal] = solid_texture(t, r, {204, 128, 230, 255}, 4, 4, normal_map = true)
	plain := gpu.DEFAULT_MATERIAL
	plain.textures[.Base_Color] = solid_texture(t, r, {255, 255, 255, 255}, 4, 4)
	gpu.materials_set(r, {mapped, plain})
	gpu.scene_set_environment(r, {direction = {0.2, 0.4, 1}, color = {1, 1, 1}, illuminance = math.PI, enabled = true, indirect = 1, scattering = 1}, {sky = {0.02, 0.02, 0.02}})
	wall := []gpu.Instance_Desc{
		{object_id = 1, mesh = f.cube, transform = trs({-6, 0, -2}, {12, 12, 0.2}), tint = {0.02, 0.02, 0.02}},
		{object_id = 2, mesh = f.cube, transform = trs({6, 0, -2}, {12, 12, 0.2}), tint = {0.9, 0.9, 0.9}},
		{object_id = 3, mesh = f.cube, transform = trs({0.8, 0.8, 1.5}, {0.4, 1, 0.4}), tint = {0.9, 0.02, 0.02}},
	}
	gpu.scene_update(r, 0, wall, true)
	row := project(r, FRONT, {0, 0, -2}).y
	post_row := project(r, FRONT, {0.8, 0.8, 1.5}).y
	measure :: proc(t: ^testing.T, f: ^Gpu_Fixture, emitters: []Emitter_Desc, row, post_row: int) -> (edge, red: int) {
		r := &f.renderer
		frames_of_one(t, f, emitters, 6, FRONT)
		pixels, w, ok := capture_pixels(t, r)
		if !ok {return -1, 0}
		dark, bright := pixel(pixels, w, {1, row})[1], pixel(pixels, w, {w - 2, row})[1]
		edge = -1
		for x in 0 ..< w {
			c := pixel(pixels, w, {x, row})
			if c[1] > (dark + bright) / 2 && edge < 0 {edge = x}
			rp := pixel(pixels, w, {x, post_row})
			if rp[0] > rp[1] + 60 {red += 1}
		}
		return
	}
	none_edge, none_red := measure(t, f, {}, row, post_row)
	lens := test_emitter(1, {0, 0, 0})
	lens.info.render, lens.info.blend, lens.info.distortion = .Mesh, .Distort, 1
	lens.info.lifetime, lens.info.size, lens.info.soft, lens.info.lit = {10, 10}, {3, 3}, 0, false
	lens.material = 1
	mesh_choices(&lens, f.app.renderer, {f.cube}, {1})
	mapped_edge, mapped_red := measure(t, f, {lens}, row, post_row)
	testing.expect(t, !f.sync.pool.meshes && f.sync.pool.sprites, "distorting mesh particles stay out of the opaque pass")
	testing.expectf(t, none_edge > 0 && none_edge - mapped_edge >= 4, "normal-mapped mesh shifts edge from %d to %d", none_edge, mapped_edge)
	testing.expect_value(t, mapped_red, none_red)
	// Without a normal map, a rotated cube uses its view-transverse geometric normal to distort.
	geo := lens
	geo.spec = new(Emitter_Info, context.temp_allocator)
	geo.spec^ = lens.spec^
	geo.id, geo.material = 2, 2
	geo.info.local_space = true
	geo.transform = mm.transform_matrix({{0, 0, 0}, mm.quat_axis_angle({0, 1, 0}, 0.6), {1, 1, 1}})
	geo.previous = geo.transform
	geo_edge, geo_red := measure(t, f, {geo}, row, post_row)
	testing.expectf(t, geo_edge > 0 && abs(geo_edge - none_edge) >= 2, "geometric-normal mesh shifts edge from %d to %d", none_edge, geo_edge)
	testing.expect_value(t, geo_red, none_red)
}

// Declarative Particle_Medium (.Fluid / .Air) rejects out-of-medium births,
// kills particles crossing the Fluid surface, respects higher-priority dry
// boxes, and fires .Collision events when .Air particles enter fluid.
@(test)
fluid_medium_culls_air_and_fluid_particles_at_surface :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 64, 48, taa = false)
	if !initialized {return}
	r := &f.renderer
	regions := []core.World_Fluid_Region{
		{plane = true, position = {0, 0, 0}, rotation = 1, priority = 0},
		{plane = false, position = {4, -2, 0}, rotation = 1, extents = {1, 1, 1}, priority = 1, dry = true},
	}
	f.sync.fields = fields_of((^core.Table(evolume.Gravity, .Read))(nil), (^core.Table(evolume.Wind, .Read))(nil), {}, regions)
	f.sync.fields_ready = true
	f.sync.fields_dirty = true
	// 1: .Fluid underwater rising (+3 m/s) -> spawns underwater, dies after crossing y=0.
	bubble := test_emitter(1, {0, -0.3, 0})
	bubble.info.medium = .Fluid
	bubble.info.lifetime, bubble.info.velocity = {5, 5}, {{0, 3, 0}, {0, 3, 0}}
	// 2: .Fluid in air -> 0 births.
	bubble_air := test_emitter(2, {0, 1, 0})
	bubble_air.info.medium = .Fluid
	bubble_air.info.lifetime = {5, 5}
	// 3: .Fluid in underwater dry box -> 0 births.
	bubble_dry := test_emitter(3, {4, -2, 0})
	bubble_dry.info.medium = .Fluid
	bubble_dry.info.lifetime = {5, 5}
	// 4: .Air above surface falling (-3 m/s), triggers splash (6) on collision with fluid.
	rain := test_emitter(4, {0, 0.3, 0})
	rain.info.medium = .Air
	rain.info.lifetime, rain.info.velocity = {5, 5}, {{0, -3, 0}, {0, -3, 0}}
	rain.info.trigger, rain.info.sub_count = .Collision, 2
	rain.event_target = 6
	// 5: .Air underwater -> 0 births.
	rain_wet := test_emitter(5, {0, -1, 0})
	rain_wet.info.medium = .Air
	rain_wet.info.lifetime = {5, 5}
	// 6: splash sub-emitter triggered by rain hitting the fluid surface.
	splash := test_emitter(6, {0, 0, 0})
	splash.info.medium = .Any
	splash.info.lifetime = {5, 5}
	// 7: .Air inside underwater dry box -> spawns and survives.
	dry_sparks := test_emitter(7, {4, -2, 0})
	dry_sparks.info.medium = .Air
	dry_sparks.info.lifetime = {5, 5}
	emitters := [7]Emitter_Desc{bubble, bubble_air, bubble_dry, rain, rain_wet, splash, dry_sparks}
	DT :: f32(1.0 / 60)
	// Frame 0: burst of 4 on all non-sub emitters. After 2 frames (0.033s, |dy|=0.1m),
	// bubble (-0.2m), rain (+0.2m) and dry_sparks are alive; out-of-medium emitters have 0.
	for i in 0 ..< 2 {
		for &e in emitters {e.spawns = test_burst(4) if i == 0 && e.id != 6 else {}}
		testing.expect(t, frame_emitters(f, &f.sync, emitters[:], DT))
		testing.expect(t, gpu.renderer_frame(r, {camera = FRONT, time = f32(i) * DT}), r.error)
	}
	for &e in emitters {e.spawns = {}}
	early := test_frame_read(t, f, emitters[:], DT, FRONT, 2 * DT, {pool_buffer(&f.sync.pool, .Particles), {}})
	if early[0] == nil {return}
	count_by_id :: proc(sync: ^Particle_Sync, raw: []u8, id: u64) -> int {
		slot := u32(pool_slot_find(&sync.pool, id))
		n := 0
		for p in mem.slice_data_cast([]Gpu_Particle, raw) {
			if p.lifetime > 0 && p.emitter == slot {n += 1}
		}
		return n
	}
	testing.expect_value(t, count_by_id(&f.sync, early[0], 2), 0)
	testing.expect_value(t, count_by_id(&f.sync, early[0], 3), 0)
	testing.expect_value(t, count_by_id(&f.sync, early[0], 5), 0)
	testing.expect_value(t, count_by_id(&f.sync, early[0], 7), 4)
	// Advance ~0.25s more so bubble crosses above y=0 and rain crosses below y=0.
	for i in 0 ..< 16 {
		testing.expect(t, frame_emitters(f, &f.sync, emitters[:], DT))
		testing.expect(t, gpu.renderer_frame(r, {camera = FRONT, time = f32(i + 10) * DT}), r.error)
	}
	late := test_frame_read(t, f, emitters[:], DT, FRONT, 30 * DT, {pool_buffer(&f.sync.pool, .Particles), {}})
	if late[0] == nil {return}
	testing.expect_value(t, count_by_id(&f.sync, late[0], 1), 0)
	testing.expect_value(t, count_by_id(&f.sync, late[0], 4), 0)
	testing.expect_value(t, count_by_id(&f.sync, late[0], 6), 8)
	testing.expect_value(t, count_by_id(&f.sync, late[0], 7), 4)
}

// Two views, with glass and without, draw the same image whether the GPU lists the sprites that
// reach each one (an emitter of LISTED_MIN) or draws them all (one below it),
// those across the edges too. The list of a view holds each once, back to front,
// and the living stay for the simulation.
@(test)
particle_sprites_listed_by_view_draw_the_same_image :: proc(t: ^testing.T) {
	SIDE :: 128
	COUNT :: LISTED_MIN - 24
	f, initialized := gpu_fixture(t, 2 * SIDE, SIDE, taa = false, gi = false)
	if !initialized {return}
	r := &f.renderer
	gpu.materials_set(r, {{base_color = 1, alpha_mode = .Blend, roughness = 0.05, transmission = 1, ior = 1.5}})
	scene := [2]gpu.Instance_Desc {
		{object_id = 1, mesh = f.cube, transform = trs({0, 0, -20}, {60, 60, 0.2}), tint = 0.1},
		{object_id = 2, mesh = f.cube, transform = trs({0, 0, -6}, {4, 4, 0.05}), material = 1, tint = 1},
	}
	gpu.scene_set_environment(r, {}, {sky = 0.05})
	views := [2]gpu.Frame_View {
		{camera = test_camera({0, 0, 2}), rect = {0, 0, SIDE, SIDE}},
		{camera = test_camera({3, 4, 0}, {-0.3, -0.6, -1}, 40), rect = {SIDE, 0, SIDE, SIDE}},
	}
	for render, k in ([4]effect.Particle_Render{.Billboard, .Velocity, .Horizontal, .Billboard}) {
		// The first without glass.
		gpu.scene_update(r, 0, scene[:min(k + 1, 2)], true)
		images: [2][]u8
		for capacity, listed in ([2]u32{COUNT, LISTED_MIN}) {
			e := test_emitter(1, {0, 0, -7})
			e.capacity, e.generation = capacity, u32(2 * k + listed)
			e.info.shape, e.info.shape_size, e.info.speed = .Box, {12, 6, 3}, {0.5, 3}
			e.info.lifetime, e.info.size, e.info.stretch = 1e3, {0.02, 1.2}, 0.2
			e.info.blend, e.info.sort, e.info.render, e.info.intensity = .Alpha, .On, render, 0.5
			e.info.colors = {{1, 0.2, 0.1, 0.6}, {0.1, 0.3, 1, 0.6}}
			for i in 0 ..< 6 {
				e.spawns = test_burst(COUNT) if i == 0 else {}
				testing.expect(t, frame_emitters(f, &f.sync, {e}, 1.0 / 60))
				if !testing.expect(t, gpu.renderer_frame(r, {views = views[:], time = f32(i) / 60}), r.error) {return}
			}
			pixels, _, _, ok := gpu.renderer_capture(r, context.temp_allocator)
			if !testing.expect(t, ok, r.error) {return}
			images[listed] = pixels
			pool := &f.sync.pool
			slot := pool_slot_find(pool, e.id)
			if !testing.expect(t, slot >= 0) {return}
			states := make([]Gpu_State, slot + 1, context.temp_allocator)
			lists := make([]u32, 2 * pool.capacity, context.temp_allocator)
			particles := make([]Gpu_Particle, pool.capacity, context.temp_allocator)
			testing.expect(t, gpu.extension_buffer_read(r, f.sync.world, pool_buffer(pool, .State), 0, slice.to_bytes(states)))
			testing.expect(t, gpu.extension_buffer_read(r, f.sync.world, pool_buffer(pool, .Lists), 0, slice.to_bytes(lists)))
			testing.expect(t, gpu.extension_buffer_read(r, f.sync.world, pool_buffer(pool, .Particles), 0, slice.to_bytes(particles)))
			state := states[slot]
			drawn := state.draw[1]
			testing.expect_value(t, state.live_count[pool.step & 1], u32(COUNT))
			testing.expectf(t, drawn == COUNT if listed == 0 else drawn > 0 && drawn < COUNT, "%v capacity %d draws %d", render, capacity, drawn)
			seen := make(map[u32]bool, context.temp_allocator)
			nearest := max(f32)
			for index in lists[pool.capacity + pool.slots[slot].offset:][:min(drawn, COUNT)] {
				testing.expect(t, !(index in seen))
				seen[index] = true
				depth := linalg.dot(particles[index].position, linalg.normalize(views[1].camera.forward))
				testing.expectf(t, depth <= nearest + 1e-3, "back to front: %f after %f", depth, nearest)
				nearest = depth
			}
		}
		most := 0
		for value, i in images[0] {most = max(most, abs(int(value) - int(images[1][i])))}
		bright := 0
		for value in images[0] {if value > 40 {bright += 1}}
		testing.expect(t, bright > SIDE * SIDE, "the sprites show")
		testing.expectf(t, most <= 1, "%v: a channel differs by %d", render, most)
	}
}

// Optional, on an idle GPU and one thread:
// -define:VFX_BENCH_PARTICLES=100000 -define:ODIN_TEST_THREADS=1.
VFX_BENCH_PARTICLES :: #config(VFX_BENCH_PARTICLES, 0)

// A thin box of still particles across the middle of the view, a share of it in the view.
@(private = "file")
wide_box :: proc(count: u32, share, size: f32, sorted: bool) -> Emitter_Desc {
	e := test_emitter(1, {0, 0, -10})
	e.capacity = count
	e.info.shape, e.info.shape_size = .Box, {10.26 / share, 5.2, 0.05}
	e.info.lifetime, e.info.size, e.info.intensity = 1e6, size, 0.01
	if sorted {e.info.blend, e.info.sort = .Alpha, .On}
	return e
}

// What the views of 100000 particles in one emitter cost with 10, 50 and 100 %
// of them in view: all they dispatch before their draw ("particle view") and
// the draw. Sprites of 2 pixels are all vertices; those of 28, overdraw.
@(test)
bench_particle_views :: proc(t: ^testing.T) {
	when VFX_BENCH_PARTICLES == 0 {return} else {
		WIDTH :: 1920
		HEIGHT :: 1080
		WARM :: rhi.MAX_FRAMES_IN_FLIGHT + 6
		SAMPLES :: 25
		f, initialized := gpu_fixture(t, 2 * WIDTH, HEIGHT, taa = false, gi = false)
		if !initialized {return}
		r := &f.renderer
		rhi.timestamps_want(f.device, true)
		defer rhi.timestamps_want(f.device, false)
		gpu.scene_update(r, 0, {{object_id = 1, mesh = f.cube, transform = trs({0, -50, 0}, 1)}}, true)
		gpu.scene_set_environment(r, {}, {sky = 0.02})
		mark :: proc(pass: ^erender.Pass, user: rawptr) {erender.pass_timestamp(pass, "particle view")}
		Load :: struct {name: string, count: u32, size: f32, sorted: bool}
		loads := [?]Load {
			{"2 px", VFX_BENCH_PARTICLES, 0.02, false},
			{"28 px", VFX_BENCH_PARTICLES, 0.3, false},
			{"2 px sorted", VFX_BENCH_PARTICLES, 0.02, true},
			{"2 px few", 2000, 0.02, false},
		}
		views := [2]gpu.Frame_View {
			{camera = test_camera({}), rect = {0, 0, WIDTH, HEIGHT}},
			{camera = test_camera({0, 0, -20}, {0, 0, 1}), rect = {WIDTH, 0, WIDTH, HEIGHT}},
		}
		// A box across the frustum: one emitter for all, so the CPU culls none.
		for load in loads {for seen in 1 ..= 2 {for share in ([3]f32{0.1, 0.5, 1}) {
			emitter := wide_box(load.count, share, load.size, load.sorted)
			emitter.generation = u32(share * 10) + u32(seen) * 100
			before, draw, frame: [SAMPLES]f32
			for i in 0 ..< WARM + SAMPLES {
				emitter.spawns = test_burst(load.count) if i == 0 else {}
				erender.frame_node(f.app.renderer, {stage = .Blend, name = "particle view", record = mark})
				testing.expect(t, frame_emitters(f, &f.sync, {emitter}, 1.0 / 60))
				if !testing.expect(t, gpu.renderer_frame(r, {views = views[:seen], time = f32(i) / 60}), r.error) {return}
				if i < WARM {continue}
				stats := gpu.renderer_stats(r)
				frame[i - WARM] = stats.gpu_ms
				for timing in stats.timings {
					switch timing.name {
					case "particle view", "particle cull": before[i - WARM] += timing.ms
					case "particle sprites": draw[i - WARM] += timing.ms
					}
				}
			}
			both: [SAMPLES]f32
			for &ms, i in both {ms = before[i] + draw[i]}
			for values in ([][]f32{before[:], draw[:], both[:], frame[:]}) {slice.sort(values)}
			// How many the CPU finds in the last view, and how many it drew.
			rhi.device_wait_idle(f.device)
			particles := make([]Gpu_Particle, load.count, context.temp_allocator)
			states := make([]Gpu_State, 1, context.temp_allocator)
			gpu.extension_buffer_read(r, f.sync.world, pool_buffer(&f.sync.pool, .Particles), 0, slice.to_bytes(particles))
			gpu.extension_buffer_read(r, f.sync.world, pool_buffer(&f.sync.pool, .State), 0, slice.to_bytes(states))
			inside := 0
			for p in particles {if abs(p.position.x) < abs(p.position.z - views[seen - 1].camera.position.z) * math.tan(math.to_radians(f32(30))) * WIDTH / HEIGHT {inside += 1}}
			testing.expectf(t, int(states[0].draw[1]) >= inside, "%d drawn of %d in view", states[0].draw[1], inside)
			M :: SAMPLES / 2
			fmt.printfln("BENCH %-11s | %6d | %d view | %3.0f %% | in view %6d | drawn %6d | before %.3f | draw %.3f | both %.3f ms | frame %.3f ms |",
				load.name, load.count, seen, share * 100, inside, states[0].draw[1], before[M], draw[M], both[M], frame[M])
		}}}
	}
}

// The alpha of a leaf across its diagonal, of kelp up its tile or of a round
// puff, white, as the image of an effect and its outline.
@(private = "file")
Cover :: enum {Leaf, Kelp, Smoke}
@(private = "file")
cover_texture :: proc(t: ^testing.T, f: ^Gpu_Fixture, cover: Cover, side: int, tiles: [2]int = {1, 1}) -> (handle: gpu.Texture_Handle, outline: Outline) {
	pixels := make([]u8, side * side * tiles.x * tiles.y * 4, context.temp_allocator)
	width := side * tiles.x
	for i in 0 ..< len(pixels) / 4 {
		// Each frame turns the shape a little.
		frame := i % width / side + i / width / side * tiles.x
		x, y := (f32(i % width % side) + 0.5) * 2 / f32(side) - 1, (f32(i / width % side) + 0.5) * 2 / f32(side) - 1
		turn := 0.15 * f32(frame)
		x, y = x * math.cos(turn) - y * math.sin(turn), x * math.sin(turn) + y * math.cos(turn)
		alpha: f32
		switch cover {
		case .Leaf: alpha = math.saturate((1.7 - (x + y) * (x + y) - 9 * (x - y) * (x - y)) * 4)
		case .Kelp: alpha = math.saturate((0.15 * (0.9 - y * y) - abs(x - 0.4 * y * (1 - y * y))) * 20)
		case .Smoke: alpha = math.saturate(0.9 - x * x - y * y)
		}
		pixels[i * 4], pixels[i * 4 + 1], pixels[i * 4 + 2], pixels[i * 4 + 3] = 255, 255, 255, u8(alpha * 255 + 0.5)
	}
	made: bool
	handle, made = gpu.texture_add(&f.renderer, {pixels = pixels, width = width, height = side * tiles.y, srgb = true, name = "vfx cover"})
	testing.expect(t, made, f.renderer.error)
	return handle, outline_pixels(pixels, width, side * tiles.y, tiles, 0, false)
}

// Sprites drawn by their outline show what their quads show, at any size, turn and
// stretch, also computed from their age or listed for each view, for every
// frame of a flipbook and without a texture. Other triangles interpolate the uv
// with another rounding, which tips the filter of a few pixels: on an RTX 3070
// the whole quad cut along its other diagonal is up to 5 off, and an outline
// has 27 channels more than 1 off. One that grows by no filter has over 490.
@(test)
sprites_drawn_by_their_outline_show_the_same_image :: proc(t: ^testing.T) {
	SIDE :: 256
	f, initialized := gpu_fixture(t, SIDE, SIDE, taa = false, gi = false)
	if !initialized {return}
	r := &f.renderer
	gpu.scene_set_environment(r, {}, {sky = 0.05})
	leaf, leaf_outline := cover_texture(t, f, .Leaf, 128)
	kelp, kelp_outline := cover_texture(t, f, .Kelp, 64, {2, 2})
	shown := [2]gpu.Material_Desc{gpu.DEFAULT_MATERIAL, gpu.DEFAULT_MATERIAL}
	shown[0].textures[.Base_Color], shown[1].textures[.Base_Color] = leaf, kelp
	gpu.materials_set(r, shown[:])
	Case :: struct {name: string, material: u32, outline: Outline, flipbook: [2]u32, render: effect.Particle_Render, count: u32, sort, stateless: bool, scale: [3]f32}
	// Those that blend in the order of their births are sorted: it is not that of the GPU.
	cases := []Case {
		{"leaf", 1, leaf_outline, {1, 1}, .Billboard, 200, true, false, {}},
		{"leaf across", 1, leaf_outline, {1, 1}, .Billboard, 200, true, false, {0.3, 1, 1}},
		{"leaf by age", 1, leaf_outline, {1, 1}, .Billboard, 200, false, true, {}},
		{"leaves listed", 1, leaf_outline, {1, 1}, .Billboard, LISTED_MIN, true, false, {}},
		{"kelp", 2, kelp_outline, {2, 2}, .Velocity, 200, true, false, {}},
		{"puff", 0, outline_puff(), {1, 1}, .Billboard, 200, true, false, {}},
	}
	rounded := 0 if rhi.device_info(r.device).backend == .Metal else SIDE / 4
	for c, k in cases {
		if !testing.expectf(t, c.outline.count > 4, "%s has an outline", c.name) {continue}
		images: [2][]u8
		for outlined in 0 ..< 2 {
			e := test_emitter(1, {0, 0, -5})
			e.capacity, e.generation, e.stateless = c.count, u32(2 * k + outlined), c.stateless
			e.material = erender.Material_Handle(c.material)
			// At any size, also where it saves too little for a view to take it.
			if outlined == 1 {e.outline = c.outline;e.outline.saved = 1e6}
			e.info.shape, e.info.shape_size, e.info.speed, e.info.scale = .Box, {3, 3, 3}, {0.2, 1}, c.scale
			e.info.lifetime, e.info.size, e.info.stretch, e.info.rotation = 1e3, {0.02, 1.8}, 0.2, {0, 6}
			e.info.blend, e.info.render, e.info.flipbook, e.info.intensity = .Alpha, c.render, c.flipbook, 0.5
			e.info.flipbook_mode, e.info.flipbook_speed = .Random_Start, 3
			e.info.colors = {{1, 0.2, 0.1, 0.6}, {0.1, 0.3, 1, 0.6}}
			e.info.sort = .On if c.sort else .Off
			for i in 0 ..< 4 {
				e.spawns = test_burst(c.count) if i == 0 || c.stateless else {}
				testing.expect(t, frame_emitters(f, &f.sync, {e}, 1.0 / 60))
				if !testing.expect(t, gpu.renderer_frame(r, {camera = FRONT, time = f32(i) / 60}), r.error) {return}
			}
			pixels, _, _, ok := gpu.renderer_capture(r, context.temp_allocator)
			if !testing.expect(t, ok, r.error) {return}
			images[outlined] = pixels
		}
		most, off, bright := 0, 0, 0
		for value, i in images[0] {
			apart := abs(int(value) - int(images[1][i]))
			most = max(most, apart)
			off += int(apart > 1)
			if value > 40 && i % 4 != 3 {bright += 1}
		}
		testing.expectf(t, bright > SIDE, "%s shows: %d", c.name, bright)
		testing.expectf(t, off <= rounded, "%s: %d channels differ by more than 1, up to %d", c.name, off, most)
	}
}

// What the quads and the outlines of sprites of a size on the screen cost:
// the draw and the frame. Too small for their outline, both draw quads.
@(test)
bench_particle_outlines :: proc(t: ^testing.T) {
	when VFX_BENCH_PARTICLES == 0 {return} else {
		WIDTH :: 1920
		HEIGHT :: 1080
		WARM :: rhi.MAX_FRAMES_IN_FLIGHT + 6
		SAMPLES :: 25
		f, initialized := gpu_fixture(t, WIDTH, HEIGHT, taa = false, gi = false)
		if !initialized {return}
		r := &f.renderer
		rhi.timestamps_want(f.device, true)
		defer rhi.timestamps_want(f.device, false)
		gpu.scene_set_environment(r, {}, {sky = 0.02})
		outlines: [Cover]Outline
		materials: [3]gpu.Material_Desc
		for cover in Cover {
			materials[int(cover)] = gpu.DEFAULT_MATERIAL
			if cover == .Smoke {outlines[cover] = outline_puff();continue}
			materials[int(cover)].textures[.Base_Color], outlines[cover] = cover_texture(t, f, cover, 256)
		}
		gpu.materials_set(r, materials[:])
		Load :: struct {count: u32, pixels: f32, lit, stateless: bool}
		loads := [?]Load{{VFX_BENCH_PARTICLES, 16, false, false}, {VFX_BENCH_PARTICLES, 48, false, false}, {VFX_BENCH_PARTICLES, 48, false, true}, {VFX_BENCH_PARTICLES / 2, 80, false, false}, {VFX_BENCH_PARTICLES / 2, 80, false, true}, {2000, 256, true, false}}
		generation := u32(0)
		for cover in Cover {for load in loads {
			times: [2][2]f32
			for outlined in 0 ..< 2 {
				generation += 1
				e := wide_box(load.count, 1, load.pixels * 2 * 10 * math.tan(math.to_radians(f32(30))) / HEIGHT, false)
				e.generation, e.info.blend, e.info.rotation, e.info.lit = generation, .Alpha, {0, 6}, load.lit
				e.material = erender.Material_Handle(int(cover) + 1)
				e.stateless = load.stateless
				if outlined == 1 {e.outline = outlines[cover]}
				draw, frame: [SAMPLES]f32
				for i in 0 ..< WARM + SAMPLES {
					e.spawns = test_burst(load.count) if i == 0 || load.stateless else {}
					testing.expect(t, frame_emitters(f, &f.sync, {e}, 1.0 / 60))
					if !testing.expect(t, gpu.renderer_frame(r, {camera = test_camera({}), time = f32(i) / 60}), r.error) {return}
					if i < WARM {continue}
					stats := gpu.renderer_stats(r)
					frame[i - WARM] = stats.gpu_ms
					for timing in stats.timings {if timing.name == "particle sprites" {draw[i - WARM] += timing.ms}}
				}
				slice.sort(draw[:])
				slice.sort(frame[:])
				times[outlined] = {draw[SAMPLES / 2], frame[SAMPLES / 2]}
			}
			fmt.printfln("BENCH %-5v | %6d | %3.0f px | %s | %d points | draw %.3f -> %.3f ms (%+.0f %%) | frame %.3f -> %.3f ms |",
				cover, load.count, load.pixels, "lit   " if load.lit else "by age" if load.stateless else "unlit ", outlines[cover].count,
				times[0][0], times[1][0], 100 * (times[1][0] / times[0][0] - 1), times[0][1], times[1][1])
		}}
	}
}

// The skeleton and the surface an emitter reads without a binding are those of
// the nearest of the entities it hangs from that draws one, and one it is
// bound to is that alone.
@(test)
resources_without_a_binding_take_what_their_emitter_hangs_from :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 96, 64, taa = false, gi = false)
	if !initialized {return}
	r := &f.renderer
	cube := host.assets_shape(&f.assets, .Cube)
	influences := make([]erender.Skin_Influence, cube.vertex_count, context.temp_allocator)
	for &influence in influences {influence.weights[0] = 255}
	posed, made := erender.skin_create(f.app.renderer, f.cube, influences, 1)
	if !testing.expect(t, made, r.error) {return}
	testing.expect(t, erender.skin_update(f.app.renderer, posed, {mm.MAT4_IDENTITY}, reset_motion = true))
	for i in 0 ..< 4 {
		if _, ready := erender.mesh_primitive_count(f.app.renderer, f.cube); ready {break}
		if !testing.expect(t, gpu.renderer_frame(r, {camera = FRONT, time = f32(i) / 60}), r.error) {return}
	}
	// A body that draws a skin, a hand under it and the emitter under the hand; a stone apart.
	BODY, HAND, EMITTER, STONE :: core.Entity(1), core.Entity(2), core.Entity(3), core.Entity(4)
	hierarchy: core.Hierarchy
	defer delete(hierarchy.parent)
	append(&hierarchy.parent, core.NONE, core.NONE, BODY, HAND, core.NONE)
	body, stone := trs({2, 0, 0}, 1), trs({-2, 0, 0}, 1)
	extras := [2]erender.Instance_Desc {
		{object_id = u64(BODY), replace_source = true, mesh = f.cube, pose = posed, transform = body},
		{object_id = u64(STONE), replace_source = true, mesh = f.cube, transform = stone},
	}
	drawn := erender.Render_Sync{world = {0, 1}}
	meshes: core.Table(erender.Mesh_Renderer)
	worlds: core.Table(core.World_Transform)
	spec: Emitter_Info
	spec.info.shape = .Surface
	for bound in ([2]core.Entity{core.NONE, STONE}) {
		shown := Emitter_Shown{desc = {spec = &spec}}
		shown.needs.resources[0] = {name = base.name_hash("body"), kind = .Bones}
		shown.needs.resources[1] = {name = base.name_hash("skin"), kind = .Surface}
		emitter: Particle_Emitter
		if bound != core.NONE {testing.expect(t, binding_set(&emitter, "body", entity = bound) && binding_set(&emitter, "skin", entity = bound))}
		f.sync.frame += 1
		rows := emitter_resources(&f.sync, &shown, &emitter, &Particle_Bindings{surface = bound}, EMITTER, extras[:], &drawn, core.read(&meshes), core.read(&worlds), {0, 1}, {}, &f.assets, f.app.renderer, nil, core.ref(&hierarchy))
		place := body if bound == core.NONE else stone
		testing.expect_value(t, rows[0].kind, Resource_Kind.Surface)
		testing.expect_value(t, rows[0].transform, place)
		testing.expect_value(t, rows[1].kind, Resource_Kind.Bones if bound == core.NONE else .None)
		testing.expect_value(t, rows[2].transform, place)
	}
}

// A light without a range reaches as far as its intensity shows, and a shower
// of them leaves a lamp its own: each emitter takes its share of the lights.
@(test)
particle_lights_find_their_range_and_share_those_of_the_world :: proc(t: ^testing.T) {
	f, initialized := gpu_fixture(t, 64, 64, taa = false, gi = false)
	if !initialized {return}
	MOST :: LIGHTS_READ
	shower := light_emitter(1, {-1, 0, 0}, {}, 5, 0, 600)
	shower.capacity, shower.info.bursts[0] = 600, {count = 600}
	lamp := light_emitter(2, {1, 0, 0}, {}, 80, 0)
	lamp.info.bursts[0] = {count = 1}
	read := Lights_Read{sync = &f.sync}
	given, shown, _ := lights_frames(t, f, {shower, lamp}, 4, FRONT, &read, lights = MOST)
	testing.expectf(t, given > MOST / 4 && given <= MOST, "%d lights given of %d", given, MOST)
	lamps := 0
	for light in shown {
		range := light.position_range.w
		if abs(range - 2) < 1e-3 {lamps += 1} else {testing.expectf(t, abs(range - 0.5) < 1e-3, "range %f", range)}
	}
	testing.expect_value(t, lamps, 1)
}
