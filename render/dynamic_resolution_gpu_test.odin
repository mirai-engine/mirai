package mirai_render

import "core:math"
import "core:testing"
import "mirai:rhi"

// A view that draws three quarters of each side of its targets (dynamic resolution)
// makes the image a view of targets of that size makes: every pass that
// reads by pixel, by UV of a screen target or by the size of the frame
// before reads what was drawn, with each feature that has passes of its own.
// The image before the resolve is compared pixel by pixel within the drawn
// corner, the image shown by the mean of blocks of it, as the one is
// resolved to 4/3 of the size of the other.
@(test)
a_view_that_draws_a_share_of_its_targets_makes_the_image_of_targets_that_size :: proc(t: ^testing.T) {
	Case :: struct {
		name:   string,
		change: proc(s: ^Settings),
	}
	cases := []Case {
		{"lit without GI", proc(s: ^Settings) {s.gi_enabled = false}},
		{"probes and contact occlusion", proc(s: ^Settings) {}},
		{"direct light at half resolution", proc(s: ^Settings) {s.direct_half_resolution = true}},
		{"no contact shadows or occlusion", proc(s: ^Settings) {s.contact_shadows, s.contact_occlusion = false, false}},
		{"no shadows of the sun", proc(s: ^Settings) {s.sun_shadows = false}},
	}
	FULL :: [2]u32{128, 64}
	DRAWN :: [2]u32{96, 48}
	FRAMES :: 48
	Image :: struct {
		display: []f16, // RGBA of the drawn corner, DRAWN
		shown:   []u8,  // RGBA8 of the image shown, at the size it is resolved to
		shown_size: [2]u32,
		drawn: [2]u32,
	}
	render_case :: proc(t: ^testing.T, c: Case, window: [2]u32, share: f32) -> (image: Image, ok: bool) {
		settings := DEFAULT_SETTINGS
		c.change(&settings)
		if share < 1 {settings.frame_budget_ms, settings.dynamic_least = 1e9, share}
		f: Fixture
		if !fixture_init(t, &f, window.x, window.y, settings) {return}
		defer fixture_destroy(&f)
		r := f.renderer
		cube, made := dynamic_cube(t, r)
		if !made {return}
		floor := Mat4(1)
		floor[0, 0], floor[1, 1], floor[2, 2], floor[1, 3] = 8, 0.1, 8, -0.55
		instances := []Instance_Desc{{object_id = 1, mesh = cube, transform = 1, tint = {0.7, 0.4, 0.2}}, {object_id = 2, mesh = cube, transform = floor, tint = {0.6, 0.6, 0.6}}}
		lights := []Light_Desc{{position = {1.2, 1.5, 1}, color = {1, 0.8, 0.6}, intensity = 4 * math.PI, range = 8, radius = 0.1, indirect = 1, scattering = 1}}
		scene_given(r, instances, lights, {direction = {0.4, 1, 0.3}, color = {1, 1, 1}, illuminance = 1 * math.PI, enabled = true, indirect = 1, scattering = 1}, {sky = {0.2, 0.3, 0.5}})
		camera := Camera{position = {2, 1.6, 2.4}, forward = {-2, -1.4, -2.4}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = UNIT_EXPOSURE}
		for _ in 0 ..< FRAMES {
			// Held at the share: a budget no frame reaches never lets it rise.
			if share < 1 {r.dynamic_resolution = {scale = share}}
			if !testing.expect(t, renderer_frame(r, {camera = camera}), r.error) {return}
		}
		targets := &r.main.targets
		image.drawn = {targets.width, targets.height}
		full := make([]f16, int(targets.full_width * targets.full_height) * 4, context.temp_allocator)
		if !testing.expect(t, rhi.texture_read(f.device, targets.display, ([^]u8)(raw_data(full))[:len(full) * 2])) {return}
		image.display = make([]f16, int(image.drawn.x * image.drawn.y) * 4, context.temp_allocator)
		for y in 0 ..< int(image.drawn.y) {
			copy(image.display[y * int(image.drawn.x) * 4:][:int(image.drawn.x) * 4], full[y * int(targets.full_width) * 4:])
		}
		image.shown_size = {targets.output_width, targets.output_height}
		image.shown = make([]u8, int(image.shown_size.x * image.shown_size.y) * 4, context.temp_allocator)
		if !testing.expect(t, rhi.texture_read(f.device, targets.ldr, image.shown)) {return}
		testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "%s: validation: %s", c.name, rhi.device_validation_message(f.device))
		return image, true
	}
	// The mean luminance of a block of an image shown, of BLOCKS across it.
	BLOCKS :: [2]int{8, 4}
	block :: proc(image: Image, bx, by: int) -> f64 {
		w, h := int(image.shown_size.x) / BLOCKS.x, int(image.shown_size.y) / BLOCKS.y
		sum := 0.0
		for y in by * h ..< (by + 1) * h {
			for x in bx * w ..< (bx + 1) * w {
				p := (y * int(image.shown_size.x) + x) * 4
				sum += (0.2126 * f64(image.shown[p]) + 0.7152 * f64(image.shown[p + 1]) + 0.0722 * f64(image.shown[p + 2])) / 255
			}
		}
		return sum / f64(w * h)
	}
	for c in cases {
		shared, shared_ok := render_case(t, c, FULL, 0.75)
		if !shared_ok {return}
		native, native_ok := render_case(t, c, DRAWN, 1)
		if !native_ok {return}
		if !testing.expectf(t, shared.drawn == DRAWN && native.drawn == DRAWN, "%s: drew %v of %v and %v", c.name, shared.drawn, FULL, native.drawn) {continue}
		// The image before the resolve: the same pixels, but for what the
		// froxels of the media and the noise of the samples move.
		error, level := 0.0, 0.0
		off := 0
		for p in 0 ..< len(native.display) / 4 {
			for k in 0 ..< 3 {
				a, b := f64(shared.display[p * 4 + k]), f64(native.display[p * 4 + k])
				error += abs(a - b)
				level += abs(b)
				if abs(a - b) > 0.25 * max(abs(b), 0.02) {off += 1}
			}
		}
		testing.expectf(t, error <= 0.03 * level, "%s: the drawn corner is %.2f %% off the image of its size", c.name, 100 * error / max(level, 1e-9))
		testing.expectf(t, off * 50 <= len(native.display) / 4 * 3, "%s: %d channels are a quarter off", c.name, off)
		// The image shown: resolved from what was drawn, not from the whole targets.
		for by in 0 ..< BLOCKS.y {
			for bx in 0 ..< BLOCKS.x {
				a, b := block(shared, bx, by), block(native, bx, by)
				testing.expectf(t, abs(a - b) <= 0.05, "%s: the block %d,%d shown is %.3f, at its size %.3f", c.name, bx, by, a, b)
			}
		}
	}
}

// A unit cube for the box of the scene of the test and, stretched, its floor.
@(private = "file")
dynamic_cube :: proc(t: ^testing.T, r: ^Renderer) -> (cube: Mesh_Handle, ok: bool) {
	vertices: [24]Mesh_Vertex
	indices: [36]u32
	normals := [6]Vec3{{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}}
	for n, face in normals {
		u := Vec3{n.y, n.z, n.x}
		v := Vec3{n.y * u.z - n.z * u.y, n.z * u.x - n.x * u.z, n.x * u.y - n.y * u.x}
		corners := [4]Vec3{n - u - v, n + u - v, n + u + v, n - u + v}
		for c, i in corners {vertices[face * 4 + i] = {position = c * 0.5, normal = n, color = {1, 1, 1}}}
		base := u32(face * 4)
		for q, i in ([6]u32{base, base + 1, base + 2, base, base + 2, base + 3}) {indices[face * 6 + i] = q}
	}
	added: bool
	cube, added = mesh_add(r, vertices[:], indices[:])
	if !testing.expect(t, added, r.error) {return}
	return cube, true
}
