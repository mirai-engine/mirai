package mirai_render

import "core:fmt"
import "core:math"
import "core:mem"
import "core:time"
import "core:math/linalg"
import "core:testing"
import "mirai:rhi"
import "mirai:rhi/shared_device"
import "mirai:std/base"

// A box of size 1, counter-clockwise seen from outside.
@(private = "file")
trace_box :: proc(r: ^Renderer) -> Mesh_Handle {
	vertices: [24]Mesh_Vertex
	indices: [36]u32
	for n, face in ([6]Vec3{{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}}) {
		u := Vec3{n.y, n.z, n.x}
		v := Vec3{n.y * u.z - n.z * u.y, n.z * u.x - n.x * u.z, n.x * u.y - n.y * u.x}
		for c, i in ([4]Vec3{n - u - v, n + u - v, n + u + v, n - u + v}) {vertices[face * 4 + i] = {position = c * 0.5, normal = n, color = {1, 1, 1}}}
		base := u32(face * 4)
		quad := [6]u32{base, base + 1, base + 2, base, base + 2, base + 3}
		copy(indices[face * 6:], quad[:])
	}
	mesh, _ := mesh_add(r, vertices[:], indices[:])
	return mesh
}

@(private = "file")
trace_placed :: proc(position, scale: Vec3) -> Mat4 {
	m := Mat4(1)
	m[0, 0], m[1, 1], m[2, 2] = scale.x, scale.y, scale.z
	m[0, 3], m[1, 3], m[2, 3] = position.x, position.y, position.z
	return m
}

@(private = "file")
// Where a point of the world shows, from 0 to 1 across the image from its top left corner.
trace_pixel :: proc(r: ^Renderer, camera: Camera, world: Vec3) -> [2]f32 {
	view, proj, _ := camera_matrices(camera, f32(r.targets.width) / f32(r.targets.height))
	clip := (proj * view) * Vec4{world.x, world.y, world.z, 1}
	ndc := clip.xy / clip.w
	return {ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5}
}

@(private = "file")
Trace_Image :: struct {pixels: []u8, width, height: int}

@(private = "file")
trace_frame :: proc(t: ^testing.T, r: ^Renderer, camera: Camera, frames := 12) -> Trace_Image {
	// A new scene: the light it gathers starts over.
	renderer_camera_cut(r)
	for _ in 0 ..< frames {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
	rhi.device_wait_idle(r.device)
	pixels, width, height, ok := golden_capture(r)
	testing.expect(t, ok, r.error)
	return {pixels, width, height}
}

@(private = "file")
trace_at :: proc(image: Trace_Image, p: [2]f32) -> Vec3 {
	x, y := clamp(int(p.x * f32(image.width)), 0, image.width - 1), clamp(int(p.y * f32(image.height)), 0, image.height - 1)
	i := (y * image.width + x) * 4
	return {f32(image.pixels[i]), f32(image.pixels[i + 1]), f32(image.pixels[i + 2])}
}

// Posts on a floor in the sun, as instances of the scene and as a batch whose
// instances cast shadows and are seen by rays: by software rays, which walk
// the tree of the batch, and by hardware ones where there are.
@(test)
a_batch_casts_the_shadows_of_its_instances :: proc(t: ^testing.T) {
	settings := DEFAULT_SETTINGS
	f: Fixture
	if !fixture_init(t, &f, 160, 96, settings) {return}
	defer fixture_destroy(&f)
	r, device := f.renderer, f.device
	box := trace_box(r)
	floor := Instance_Desc{object_id = 1, mesh = box, transform = trace_placed({0, -0.1, 0}, {14, 0.2, 14}), tint = {0.8, 0.8, 0.8}}
	// The posts deeper than wide, each in the color the batch gives it of its own (a byte a channel).
	color := Vec3{204, 77, 51} / 255
	places := [3]Vec3{{-2, 1, 0}, {0, 1, 0}, {2, 1, 0}}
	posts: [4]Instance_Desc
	posts[0] = floor
	batched: [3]Batch_Instance
	colors: [3]u32
	for p, i in places {
		posts[i + 1] = {object_id = u64(i + 3), mesh = box, transform = trace_placed(p, {0.4, 2, 0.6}), tint = color}
		batched[i] = batch_instance(p, 1, {0.4, 2, 0.6})
		colors[i] = batch_color(color, 0)
	}
	sun := Sun_Desc{direction = {0.70710678, 0.70710678, 0}, color = {1, 1, 1}, illuminance = 1.5 * math.PI, enabled = true, indirect = 1, scattering = 1}
	sky := Environment{sky = {0.3, 0.4, 0.6}}
	camera := Camera{position = {0, 7, 4}, forward = {0, -7, -4}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	// The shadow of the middle post falls away from the sun.
	shadow := trace_pixel(r, camera, {-1, 0, 0})
	for provider in ([]Trace_Mode{.Auto, .Software, .Hardware}) {
		if !fixture_traces(r, provider) {continue}
		applied := r.settings
		applied.trace_mode = provider
		testing.expect(t, renderer_apply_settings(r, applied))
		scene_given(r, posts[:1], nil, sun, sky)
		empty := trace_frame(t, r, camera)
		defer delete(empty.pixels)
		scene_given(r, posts[:], nil, sun, sky)
		instanced := trace_frame(t, r, camera)
		defer delete(instanced.pixels)
		scene_given(r, posts[:1], nil, sun, sky)
		desc := Batch_Desc{mesh = box, tint = 1, flags = {.Casts_Shadow, .Ray_Visible}}
		handle, error := batch_stage(r, r.world_key, desc, batched[:], colors[:])
		if !testing.expect_value(t, error, "") {return}
		testing.expect_value(t, batch_status(r, handle), .Ready)
		hidden := trace_frame(t, r, camera)
		defer delete(hidden.pixels)
		testing.expect_value(t, batch_status(r, handle), .Ready)
		testing.expect(t, len(r.scene.batch.drawn) == 0 && r.scene.batch.hw_count == 0 &&
		               len(r.scene.batch.traced) == 0)
		if len(hidden.pixels) > 0 && len(empty.pixels) > 0 {
			testing.expect(t, abs(trace_at(hidden, shadow).x - trace_at(empty, shadow).x) <= 4)
		}
		// Even a newly loaded mesh casts its shadow on the first frame.
		testing.expect(t, batch_remove(r, handle))
		desc.mesh = trace_box(r)
		handle, error = batch_stage(r, r.world_key, desc, batched[:], colors[:])
		if !testing.expect_value(t, error, "") {return}
		if r.hardware_rt {
			testing.expect_value(t, batch_status(r, handle), .Pending)
			batch_publish(r, handle)
		}
		testing.expect_value(t, batch_status(r, handle, initial = true), .Ready)
		batch_publish(r, handle, initial = true)
		first := trace_frame(t, r, camera, 1)
		defer delete(first.pixels)
		mesh := &r.scene.meshes[desc.mesh]
		testing.expect(t, ray_cut_traceable(mesh^, ray_cut_always(mesh^), r.hardware_rt))
		testing.expect_value(t, r.scene.batch.hw_count, len(batched) if r.hardware_rt else 0)
		testing.expect_value(t, len(r.scene.batch.traced), 0 if r.hardware_rt else 1)
		if len(first.pixels) > 0 && len(empty.pixels) > 0 {
			testing.expectf(t, trace_at(first, shadow).x + 30 < trace_at(empty, shadow).x,
			                "%v: no shadow on the first frame", provider)
		}
		batch := trace_frame(t, r, camera)
		defer delete(batch.pixels)
		testing.expect(t, batch_remove(r, handle))
		if len(empty.pixels) == 0 || len(instanced.pixels) == 0 || len(batch.pixels) != len(instanced.pixels) {continue}
		testing.expectf(t, trace_at(instanced, shadow).x + 30 < trace_at(empty, shadow).x, "%v: the posts cast a shadow: %v under them, %v without them", provider, trace_at(instanced, shadow), trace_at(empty, shadow))
		// The batch gives what its instances give: shadows and what is drawn.
		total, worst := f64(0), f32(0)
		for i in 0 ..< len(batch.pixels) / 4 {
			for c in 0 ..< 3 {
				d := abs(f32(batch.pixels[i * 4 + c]) - f32(instanced.pixels[i * 4 + c]))
				total += f64(d * d)
				worst = max(worst, d)
			}
		}
		rms := math.sqrt(total / f64(len(batch.pixels) / 4 * 3))
		testing.expectf(t, rms < 2, "%v: the batch differs from its instances by %.2f (rms of 0-255), at most %v", provider, rms, worst)
		// Half floats make the posts of the batch a hair thinner: a pixel at the edge of a shadow may differ a little.
		delta := trace_at(batch, shadow) - trace_at(instanced, shadow)
		testing.expectf(t, max(abs(delta.x), abs(delta.y), abs(delta.z)) <= 4, "%v: the shadow of the batch %v, of the instances %v", provider, trace_at(batch, shadow), trace_at(instanced, shadow))
	}
	testing.expectf(t, rhi.device_validation_errors(device) == 0, "validation: %s", rhi.device_validation_message(device))
}

// Instances of the large TLAS test; 0: as many as overflow the ring of the test.
TLAS_INSTANCES :: #config(TLAS_INSTANCES, 0)

// A native TLAS with more instances than the upload ring of the frame holds
// (64 bytes each) is built from buffers of its own: the post among them casts
// its shadow, and the renderer reports nothing it could not do. It prints
// what a frame that builds the TLAS costs the CPU against one that does not.
@(test)
a_native_tlas_larger_than_the_upload_ring_is_built_and_met :: proc(t: ^testing.T) {
	RING :: 4 << 20
	settings := DEFAULT_SETTINGS
	settings.trace_mode = .Hardware
	device := shared_device.create_or_skip(t, {on_message = rhi.message_print, app_name = "mirai large tlas test", validation = true, allow_hardware_ray_tracing = true, upload_bytes_per_frame = RING})
	if device == nil {return}
	defer rhi.device_destroy(device)
	renderer:=new(Renderer);defer free(renderer)
	if !testing.expect(t, renderer_init(renderer, {device = device, width = 160, height = 96, settings = settings}), renderer.error) {return}
	defer renderer_destroy(renderer)
	r := renderer
	if !r.hardware_rt_verified {fmt.eprintln("large tlas test skipped: no hardware ray tracing");return}
	box := trace_box(r)
	floor := Instance_Desc{object_id = 1, mesh = box, transform = trace_placed({0, -0.1, 0}, {14, 0.2, 14}), tint = {0.8, 0.8, 0.8}}
	// The post, then many more instances far below the floor, which no ray of the view meets.
	count := TLAS_INSTANCES if TLAS_INSTANCES > 0 else RING / 64 + 40_000
	batched := make([]Batch_Instance, count)
	defer delete(batched)
	batched[0] = batch_instance({0, 1, 0}, 1, {0.4, 2, 0.4})
	for &b, i in batched[1:] {b = batch_instance({f32(i % 300) * 2 - 300, -200, f32(i / 300) * 2 - 300}, 1, {0.4, 0.4, 0.4})}
	sun := Sun_Desc{direction = {0.70710678, 0.70710678, 0}, color = {1, 1, 1}, illuminance = 1.5 * math.PI, enabled = true, indirect = 1, scattering = 1}
	camera := Camera{position = {0, 7, 4}, forward = {0, -7, -4}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 500, exposure = UNIT_EXPOSURE}
	shadow := trace_pixel(r, camera, {-1, 0, 0})
	scene_given(r, {floor}, nil, sun, {sky = {0.3, 0.4, 0.6}})
	empty := trace_frame(t, r, camera)
	defer delete(empty.pixels)
	_, error := batch_set(r, 0, r.world_key, {mesh = box, tint = {0.8, 0.3, 0.2}, flags = {.Casts_Shadow}}, batched)
	testing.expect_value(t, error, "")
	cast_shadow := trace_frame(t, r, camera)
	defer delete(cast_shadow.pixels)
	testing.expectf(t, r.stats.problem == "", "the renderer built its TLAS: %s", r.stats.problem)
	testing.expect(t, !r.scene.tlas_dirty, "nothing is left to build")
	if len(empty.pixels) > 0 && len(cast_shadow.pixels) == len(empty.pixels) {
		testing.expectf(t, trace_at(cast_shadow, shadow).x + 30 < trace_at(empty, shadow).x, "the post among %d instances casts its shadow: %v, %v without it", count, trace_at(cast_shadow, shadow), trace_at(empty, shadow))
	}
	FRAMES :: 16
	cost: [2]f64
	for rebuild in 0 ..< 2 {
		for frame in 0 ..< FRAMES + 2 {
			r.scene.tlas_dirty = rebuild == 1
			testing.expect(t, renderer_frame(r, {camera = camera}), r.error)
			builds := r.stats.ray_builds
			testing.expect_value(t, builds.tlas, u32(rebuild == 1 && frame < 2))
			testing.expect_value(t, builds.tlas_refit, u32(rebuild == 1 && frame >= 2))
			if frame >= 2 {cost[rebuild] += f64(r.stats.cpu_record_ms) / FRAMES}
		}
	}
	fmt.printfln("native TLAS of %d instances: a frame records in %.3f ms of CPU, %.3f ms when it refits the TLAS", count + 1, cost[0], cost[1])
	// Move a second batch in place after the large one. Its dispatch starts
	// past both the floor and the first batch, whose last row must survive.
	handle: Batch_Handle
	rows: [2][2]rhi.Tlas_Instance
	for &pair, i in rows {
		x := f32(5 + i)
		handle, error = batch_set(r, handle, r.world_key, {mesh = box, flags = {.Casts_Shadow}},
		                          {batch_instance({x, -200, 0}, 1, 1)})
		if !testing.expect_value(t, error, "") {return}
		if !testing.expect(t, renderer_frame(r, {camera = camera}), r.error) {return}
		offset := u64(count) * size_of(rhi.Tlas_Instance)
		if !testing.expect(t, rhi.buffer_read_slice(device, r.scene.tlas_instance_buffer,
		                                           offset, pair[:])) {return}
		testing.expect_value(t, pair[1].transform[0].w, x)
	}
	testing.expect_value(t, rows[1][0], rows[0][0])
	testing.expectf(t, rhi.device_validation_errors(device) == 0, "validation: %s", rhi.device_validation_message(device))
}

// A post 12 m long turned by a rotation its packed instance cannot hold,
// seen closely at its end with its shadow under it: a batch of one with that
// rotation and scale as its basis draws, shades and casts as the instance of
// the scene of the same transform, by each tracer; packed in its instance,
// it would stand apart from it.
@(test)
a_batch_with_a_basis_is_drawn_where_its_transform_says :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_init(t, &f, 160, 96, DEFAULT_SETTINGS) {return}
	defer fixture_destroy(&f)
	r, device := f.renderer, f.device
	box := trace_box(r)
	floor := Instance_Desc{object_id = 1, mesh = box, transform = trace_placed({0, -0.1, 0}, {40, 0.2, 40}), tint = {0.8, 0.8, 0.8}}
	rotation := linalg.quaternion_angle_axis_f32(0.7123, linalg.normalize(Vec3{0.05, 1, 0.031}))
	scale := Vec3{12, 0.2, 0.3}
	centre := Vec3{0, 0.6, 0}
	m := linalg.matrix3_from_quaternion_f32(rotation)
	basis: matrix[3, 3]f32
	for i in 0 ..< 3 {for j in 0 ..< 3 {basis[i, j] = m[i, j] * scale[j]}}
	transform := Mat4(1)
	for i in 0 ..< 3 {
		for j in 0 ..< 3 {transform[i, j] = basis[i, j]}
		transform[i, 3] = centre[i]
	}
	post := Instance_Desc{object_id = 2, mesh = box, transform = transform, tint = {0.9, 0.3, 0.2}}
	end := centre + linalg.quaternion128_mul_vector3(rotation, Vec3{6, 0, 0})
	// Without indirect light: what differs is where things are, not the noise of the probes.
	sun := Sun_Desc{direction = {0.1, 1, 0.05}, color = {1, 1, 1}, illuminance = 1.5 * math.PI, enabled = true, scattering = 1}
	sky := Environment{}
	camera := Camera{position = end + {0, 7, 7}, forward = {0, -7, -7}, up = {0, 1, 0}, fov_y = 3, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
	rms_of :: proc(a, b: Trace_Image) -> (rms: f64, worst: f32) {
		total := f64(0)
		for i in 0 ..< len(a.pixels) / 4 {
			for c in 0 ..< 3 {
				d := abs(f32(a.pixels[i * 4 + c]) - f32(b.pixels[i * 4 + c]))
				total += f64(d * d)
				worst = max(worst, d)
			}
		}
		return math.sqrt(total / f64(len(a.pixels) / 4 * 3)), worst
	}
	for provider in ([]Trace_Mode{.Software, .Hardware}) {
		if !fixture_traces(r, provider) {continue}
		applied := r.settings
		applied.trace_mode = provider
		testing.expect(t, renderer_apply_settings(r, applied))
		scene_given(r, {floor, post}, nil, sun, sky)
		instanced := trace_frame(t, r, camera)
		defer delete(instanced.pixels)
		scene_given(r, {floor}, nil, sun, sky)
		desc := Batch_Desc{mesh = box, tint = {0.9, 0.3, 0.2}, flags = {.Casts_Shadow, .Ray_Visible}, basis = basis}
		handle, error := batch_set(r, 0, r.world_key, desc, {batch_instance(centre, 1, 1)})
		testing.expect_value(t, error, "")
		exact := trace_frame(t, r, camera)
		defer delete(exact.pixels)
		desc.basis = {}
		// Packed, with the 10 bits of each component of its rotation alone and with those that complete them.
		whole := batch_instance(centre, rotation, scale)
		short := whole
		short.scale[3] = 0
		_, error = batch_set(r, handle, r.world_key, desc, {short})
		testing.expect_value(t, error, "")
		packed := trace_frame(t, r, camera)
		defer delete(packed.pixels)
		_, error = batch_set(r, handle, r.world_key, desc, {whole})
		testing.expect_value(t, error, "")
		fine := trace_frame(t, r, camera)
		defer delete(fine.pixels)
		testing.expect(t, batch_remove(r, handle))
		if len(instanced.pixels) == 0 || len(exact.pixels) != len(instanced.pixels) || len(packed.pixels) != len(instanced.pixels) || len(fine.pixels) != len(instanced.pixels) {continue}
		rms, worst := rms_of(exact, instanced)
		apart, _ := rms_of(packed, instanced)
		near, _ := rms_of(fine, instanced)
		testing.expectf(t, near < 1, "%v: packed with all its bits, by %.2f", provider, near)
		testing.expectf(t, rms < 1 && apart > 4 * max(rms, 0.5), "%v: with its basis the batch differs from the instance by %.2f (rms of 0-255, at most %v); packed, by %.2f", provider, rms, worst, apart)
	}
	testing.expectf(t, rhi.device_validation_errors(device) == 0, "validation: %s", rhi.device_validation_message(device))
}

// A replacement twice resident for one frame. Count the actual upload in
// each frame, including the frame that redraws the group table.
@(test)
gpu_batch_blocks_upload_before_the_swap :: proc(t: ^testing.T) {
	COUNT :: #config(STAGED_INSTANCES, 8192)
	BLOCK :: 4096
	for mode in ([]Trace_Mode{.Auto, .Software, .Hardware}) {
		if mode == .Software && !SOFTWARE_TRACER {continue}
		tracker: mem.Tracking_Allocator
		mem.tracking_allocator_init(&tracker, context.allocator)
		defer mem.tracking_allocator_destroy(&tracker)
		settings := DEFAULT_SETTINGS
		settings.trace_mode, settings.gi_enabled, settings.taa = mode, false, false
		f: Fixture
		if !fixture_init(t, &f, 96, 64, settings, desc = {allocator = mem.tracking_allocator(&tracker)}) {return}
		defer fixture_destroy(&f)
		r, d := f.renderer, f.device
		if !fixture_traces(r, mode) {continue}
		testing.expect_value(t, r.hardware_rt, mode != .Software && r.hardware_rt_verified)
		fixture_reads(r, {.Ray_Scene})
		s, b := &r.scene, &r.scene.batch
		desc := Batch_Desc{mesh = trace_box(r), tint = 0.75, flags = {.Casts_Shadow, .Ray_Visible},
		                   sway = 2, wind = 1}
		camera := Camera{position = {0, 7, 4}, forward = {0, -7, -4}, up = {0, 1, 0},
		                 fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
		if !testing.expect(t, renderer_frame(r, {camera = camera}), r.error) {return}
		start, measured := rhi.device_memory_report(d, nil)
		if !testing.expect(t, measured) {return}
		peak_gpu, peak_upload, moved := start.held_bytes, u64(0), u64(0)
		blocks: [2][(COUNT + BLOCK - 1) / BLOCK]Batch_Handle
		items := make([]Batch_Instance, BLOCK)
		defer delete(items)
		colors := make([]u32, BLOCK)
		defer delete(colors)
		for &color in colors {color = BATCH_COLOR_PLAIN}
		visible, initial := batch_set(r, 0, r.world_key, desc, {batch_instance({0, 0, 0}, 1, 1)})
		if !testing.expect_value(t, initial, "") {return}
		if !testing.expect(t, renderer_frame(r, {camera = camera}), r.error) {return}
		// The index pool fits, leaving the software tree to hit pressure.
		if !testing.expect(t, pool_room(r, .Index, BLOCK * 8 + 128)) {return}
		s.pool_bytes_max = 1
		pressure := make([]Batch_Instance, BLOCK * 4 if r.hardware_rt else BLOCK)
		defer delete(pressure)
		for &v, i in pressure {v = batch_instance({f32(i), 0, 0}, 1, 1)}
		before := [2]int{len(s.indices), len(s.blas_nodes)}
		rejected, refusal := batch_stage(r, r.world_key, desc, pressure)
		testing.expect(t, rejected == 0 && refusal != "" && b.reserved_rays == 0)
		testing.expect_value(t, [2]int{len(s.indices), len(s.blas_nodes)}, before)
		s.pool_bytes_max = 0
		geometry_released(s, 1 << 30)
		cancel, problem := batch_stage(r, r.world_key, desc, pressure[:BLOCK])
		if !testing.expect_value(t, problem, "") {return}
		testing.expect(t, batch_remove(r, cancel))
		if !testing.expect(t, renderer_frame(r, {camera = camera}), r.error) {return}
		testing.expect(t, len(b.drawn) == 1 && batch_remove(r, visible))
		total, publication := u64(0), u64(0)
		worst_stage, worst_swap, worst_growth := f64(0), f64(0), f64(0)
		peak_live := start.resource_bytes
		for &version, round in blocks {
			// The first version waits a frame after the last block. The second
			// swaps as soon as the last block joins the already uploaded ones.
			uploaded := len(version) - (1 if round > 0 && len(version) > 1 else 0)
			for &handle, i in version {
				n := min(BLOCK, COUNT - i * BLOCK)
				for &v, j in items[:n] {
					k := i * BLOCK + j
					v = batch_instance({f32(k % 500), -200, f32(k / 500)}, 1, 1)
				}
				report: Transfer_Report
				r.transfers = &report
				capacity := cap(s.blas_nodes)
				began := time.tick_now()
				problem: string
				handle, problem = batch_stage(r, r.world_key, desc, items[:n], colors[:n])
				elapsed := time.duration_milliseconds(time.tick_since(began))
				worst_stage = max(worst_stage, elapsed)
				if capacity != cap(s.blas_nodes) {worst_growth = max(worst_growth, elapsed)}
				testing.expect_value(t, problem, "")
				testing.expect_value(t, batch_status(r, handle), .Ready)
				if i == uploaded {r.transfers = nil;break}
				ok := renderer_frame(r, {camera = camera})
				r.transfers = nil
				if !testing.expect(t, ok, r.error) {return}
				if !testing.expect_value(t, batch_status(r, handle), .Ready) {return}
				testing.expect_value(t, len(b.drawn), round * len(version))
				testing.expect(t, report.geometry_bytes >= u64(n * (BATCH_WORDS + 1) * 4))
				testing.expect(t, report.geometry_bytes < UPLOAD_FRAME_BYTES)
				total += report.geometry_bytes
				moved += report.moved_bytes
				peak_upload = max(peak_upload, report.geometry_bytes)
				memory, ok_memory := rhi.device_memory_report(d, nil)
				testing.expect(t, ok_memory)
				peak_gpu = max(peak_gpu, memory.held_bytes)
				peak_live = max(peak_live, memory.resource_bytes)
			}
			for handle in version {if !testing.expect_value(t, batch_status(r, handle), .Ready) {return}}
			// Read back the last uploaded block while the replacement is hidden.
			last, _ := batch_index(s, version[uploaded - 1])
			record := &b.records[last]
			for pool in ([]Mesh_Pool{.Index, .Node}) {
				at, count := record.words, batch_pool_words(record)
				if pool == .Node {at, count = record.tree, record.tree_nodes}
				if count == 0 {continue}
				buffer, _, size, _, _ := pool_gpu(s, pool)
				// The final block may have grown a pool whose copy is still pending.
				resident := buffer^
				if from := s.pool_moves[pool].from; from != 0 {resident = from}
				held := upload_pool_bytes(s, pool, at, count)
				bytes := make([]u8, len(held))
				defer delete(bytes)
				if !testing.expect(t, rhi.buffer_read(d, resident, u64(at) * u64(size), bytes), rhi.device_error(d)) {return}
				testing.expect(t, mem.compare(bytes, held) == 0)
			}
			tables :: proc(s: ^Scene_State) -> [5]rhi.Buffer {
				return {s.instance_buffer, s.candidate_buffer, s.tlas_instance_buffer,
				        s.tlas_node_buffer, s.tlas_ref_buffer}
			}
			before_swap := tables(s)
			share := f32(round + 1) * 0.25
			testing.expect(t, batches_wind(r, desc.wind, share))
			report: Transfer_Report
			r.transfers = &report
			began := time.tick_now()
			for handle in version {batch_publish(r, handle)}
			if round > 0 {for old in blocks[round - 1] {testing.expect(t, batch_remove(r, old))}}
			worst_swap = max(worst_swap, time.duration_milliseconds(time.tick_since(began)))
			ok := renderer_frame(r, {camera = camera})
			r.transfers = nil
			if !testing.expect(t, ok, r.error) {return}
			testing.expect_value(t, tables(s), before_swap)
			publication = max(publication, report.geometry_bytes)
			total += report.geometry_bytes
			moved += report.moved_bytes
			peak_upload = max(peak_upload, report.geometry_bytes)
			groups := u64((COUNT + BATCH_GROUP - 1) / BATCH_GROUP * 4)
			if uploaded == len(version) {
				testing.expect_value(t, report.geometry_bytes, groups)
			} else {
				tail, _ := batch_index(s, version[uploaded])
				block := &b.records[tail]
				words := batch_pool_words(block) + block.count + INSTANCE_VALUES_HEADER
				if block.tree_nodes > 0 {words += block.count}
				bytes := u64(words) * 4 + u64(block.tree_nodes) * size_of(Gpu_Bvh_Node)
				// A growth of the group table can also move the old groups.
				testing.expect(t, report.geometry_bytes >= bytes + groups &&
				               report.geometry_bytes <= bytes + u64(b.groups.count) * 4)
			}
			testing.expect_value(t, len(b.drawn), len(version))
			for row in b.rows {testing.expect_value(t, row.world_inv[2].y, desc.sway * share)}
			testing.expect_value(t, b.reserved_rays, 0)
			testing.expect_value(t, b.hw_count, COUNT if r.hardware_rt else 0)
			testing.expect_value(t, len(b.traced), 0 if r.hardware_rt else len(version))
			testing.expect(t, !s.tlas_dirty && r.tlas_problem == "", r.tlas_problem)
			memory, ok_memory := rhi.device_memory_report(d, nil)
			testing.expect(t, ok_memory)
			peak_gpu = max(peak_gpu, memory.held_bytes)
			peak_live = max(peak_live, memory.resource_bytes)
		}
		for _ in 0..<4 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
		allocations := tracker.total_allocation_count
		{
			context.allocator = mem.tracking_allocator(&tracker)
			for _ in 0..<8 {testing.expect(t, renderer_frame(r, {camera = camera}), r.error)}
		}
		testing.expect_value(t, tracker.total_allocation_count, allocations)
		fmt.printfln("%v hardware=%v count=%d block=%d bytes total=%d max=%d swap=%d moves=%d gpu_held_start=%d peak=%d renderer_allocator_peak=%d stage_max_ms=%.3f swap_cpu_max_ms=%.3f",
		             mode, r.hardware_rt, COUNT, BLOCK, total, peak_upload, publication, moved,
		             start.held_bytes, peak_gpu, tracker.peak_memory_allocated, worst_stage, worst_swap)
		fmt.printfln("%v gpu_resource_start=%d peak=%d node_bytes=%d node_commit=%d worst_node_resize_ms=%.3f",
		             mode, start.resource_bytes, peak_live, len(s.blas_nodes) * size_of(Gpu_Bvh_Node),
		             s.pool_regions[.Node].committed, worst_growth)
		if !r.hardware_rt {
			held := s.pool_regions[.Node].committed
			used := len(s.blas_nodes) * size_of(Gpu_Bvh_Node)
			testing.expect(t, held >= used && held <= used + base.REGION_STEP)
			for _ in 0..<3 {
				cancelled, error := batch_stage(r, r.world_key, desc, items[:min(BLOCK, COUNT)])
				if !testing.expect_value(t, error, "") {return}
				testing.expect(t, batch_remove(r, cancelled))
				testing.expect_value(t, len(b.drawn), len(blocks[1]))
			}
			// Appending before pool_store reuses a hole takes at most one block of scratch.
			testing.expect(t, s.pool_regions[.Node].committed <= held + 2 * BLOCK * size_of(Gpu_Bvh_Node))
		}
		for handle in blocks[1] {testing.expect(t, batch_remove(r, handle))}
		testing.expect(t, b.slots == 0 && len(b.drawn) == 0 && len(b.hw) == 0 && len(b.traced) == 0)
		meshes_clear(r)
		testing.expect_value(t, s.pool_regions[.Node].committed, 0)
		testing.expectf(t, rhi.device_validation_errors(d) == 0, "%s", rhi.device_validation_message(d))
	}
}
