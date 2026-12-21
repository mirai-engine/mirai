package mirai_render

import "core:c"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:strings"
import stbi "vendor:stb/image"
import "core:testing"
import "mirai:rhi"

@(private)
Area_Fixture :: struct {
	using base: Fixture,
	cube:       Mesh_Handle,
	camera:     Camera,
}

@(private)
area_init :: proc(t: ^testing.T, f: ^Area_Fixture, loc := #caller_location) -> bool {
	settings := DEFAULT_SETTINGS
	settings.gi_enabled, settings.taa = false, false
	if !fixture_init(t, f, 96, 96, settings, programs = true, loc = loc) {return false}
	vertices: [24]Mesh_Vertex
	indices: [36]u32
	normals := [6]Vec3{{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}}
	for n, face in normals {
		u := Vec3{n.y, n.z, n.x}
		v := linalg.cross(n, u)
		corners := [4]Vec3{n - u - v, n + u - v, n + u + v, n - u + v}
		for c, i in corners {vertices[face * 4 + i] = {position = c * 0.5, normal = n, color = {1, 1, 1}}}
		base := u32(face * 4)
		for q, i in ([6]u32{base, base + 1, base + 2, base, base + 2, base + 3}) {indices[face * 6 + i] = q}
	}
	added: bool
	f.cube, added = mesh_add(f.renderer, vertices[:], indices[:])
	f.camera = {position = {0, 4, 0.001}, forward = {0, -4, -0.001}, up = {0, 0, -1}, fov_y = 70, near = 0.05, far = 100, exposure = TUNED_EXPOSURE}
	return testing.expect(t, added)
}

// A white matte floor whose top is at y = 0, with the lights given.
@(private)
area_scene :: proc(f: ^Area_Fixture, lights: []Light_Desc, extra: []Instance_Desc = nil) {
	floor := Mat4(1)
	floor[0, 0], floor[1, 1], floor[2, 2], floor[1, 3] = 10, 0.1, 10, -0.05
	instances := make([dynamic]Instance_Desc, context.temp_allocator)
	append(&instances, Instance_Desc{object_id = 1, mesh = f.cube, transform = floor, tint = {1, 1, 1}})
	append(&instances, ..extra)
	scene_given(f.renderer, instances[:], lights, {}, {sky = {0, 0, 0}})
}

// The direct light of every pixel, as a mean over `frames` frames, of the
// pipeline or of the reference of the lights.
@(private)
area_direct :: proc(t: ^testing.T, f: ^Area_Fixture, frames: int, reference: bool, pipeline: Render_Pipeline_Handle = 0) -> []Vec3 {
	r := f.renderer
	fixture_read_direct(r, pipeline)
	size := int(r.main.targets.width * r.main.targets.height)
	sum := make([]Vec3, size, context.temp_allocator)
	texels := make([]f16, size * 4, context.temp_allocator)
	for _ in 0 ..< frames {
		r.main_pipeline = reference_pipeline(r, {.Lights}, nil) if reference else pipeline
		testing.expect(t, renderer_frame(r, {camera = f.camera}), r.error)
		if !testing.expect(t, rhi.texture_read(f.device, r.main.targets.direct, ([^]u8)(raw_data(texels))[:len(texels) * 2])) {return sum}
		for &value, i in sum {value += {f32(texels[i * 4]), f32(texels[i * 4 + 1]), f32(texels[i * 4 + 2])} / f32(frames)}
	}
	return sum
}

@(private)
area_luminance :: proc(c: Vec3) -> f32 {return 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z}

// With MIRAI_AREA_DUMP=<folder>, the light of a case as an image to look at.
@(private)
area_dump :: proc(f: ^Area_Fixture, values: []Vec3, name: string) {
	folder, found := os.lookup_env("MIRAI_AREA_DUMP", context.temp_allocator)
	if !found {return}
	width, height := int(f.renderer.main.targets.width), int(f.renderer.main.targets.height)
	pixels := make([]u8, width * height * 3, context.temp_allocator)
	for value, i in values {
		for channel in 0 ..< 3 {pixels[i * 3 + channel] = u8(clamp(math.pow(value[channel] / (1 + value[channel]), 1 / 2.2) * 255, 0, 255))}
	}
	path := strings.clone_to_cstring(fmt.tprintf("%s/%s.png", folder, name), context.temp_allocator)
	stbi.write_png(path, i32(width), i32(height), 3, raw_data(pixels), c.ptrdiff_t(width * 3))
}

// The pixels of a grid over the view where the reference is lit, at least
// `least` of the brightest, and how far the light of each is from it at most,
// as a share of the reference.
@(private)
area_compare :: proc(f: ^Area_Fixture, approximate, reference: []Vec3, least: f32 = 0.05) -> (worst: f32, lit: int, mean: f32, at: [2]int) {
	width, height := int(f.renderer.main.targets.width), int(f.renderer.main.targets.height)
	// Over 5x5 pixels: the reference is a mean of random points.
	around :: proc(values: []Vec3, width, x, y: int) -> f32 {
		sum: f32
		for dy in -2 ..= 2 {for dx in -2 ..= 2 {sum += area_luminance(values[(y + dy) * width + x + dx])}}
		return sum / 25
	}
	// Within a few pixels of where the light stops, a pixel straddles its edge,
	// and where a light touches the surface the mean of its points there spikes.
	edge :: proc(values: []Vec3, width, x, y: int, dark: f32) -> bool {
		for dy in -4 ..= 4 {for dx in -4 ..= 4 {if area_luminance(values[(y + dy) * width + x + dx]) < dark {return true}}}
		return false
	}
	brightest: f32
	for y := 4; y < height - 4; y += 8 {for x := 4; x < width - 4; x += 8 {brightest = max(brightest, around(reference, width, x, y))}}
	for y := 4; y < height - 4; y += 8 {
		for x := 4; x < width - 4; x += 8 {
			want := around(reference, width, x, y)
			if want < least * brightest || edge(reference, width, x, y, 0.001 * brightest) {continue}
			lit += 1
			error := abs(around(approximate, width, x, y) - want) / want
			mean += error
			if error > worst {worst, at = error, {x, y}}
		}
	}
	if lit > 0 {mean /= f32(lit)}
	return
}

// A rectangle, a capsule and a rectangle that goes into the floor, which
// its points see in part beyond their horizon, give what their reference gives: sixteen points of them
// every frame, each with its own falloff, cosines and ray, averaged over
// frames.
@(test)
area_lights_give_what_their_points_give :: proc(t: ^testing.T) {
	f: Area_Fixture
	if !area_init(t, &f) {return}
	defer fixture_destroy(&f)
	cases := [?]struct {name: string, light: Light_Desc, worst, mean: f32}{
		{"rectangle above", {position = {0.3, 1.2, 0}, color = {1, 1, 1}, intensity = 3 * math.PI / 2, range = 20, direction = {0, -1, 0}, axis = {1, 0, 0}, size = {2, 1}, indirect = 1, scattering = 1}, 0.06, 0.03},
		{"tilted rectangle", {position = {0, 0.5, 0}, color = {1, 0.8, 0.6}, intensity = 3 * math.PI / 2.1, range = 20, direction = {0.8, -0.6, 0}, axis = {0, 0, 1}, size = {1.5, 1.4}, indirect = 1, scattering = 1}, 0.06, 0.03},
		{"capsule", {position = {0, 0.8, 0.2}, color = {0.7, 0.9, 1}, intensity = 3 * math.PI, range = 20, axis = {1, 0, 0.3}, length = 2.5, radius = 0.05, indirect = 1, scattering = 1}, 0.06, 0.03},
	}
	for c in cases {
		area_scene(&f, []Light_Desc{c.light})
		approximate := area_direct(t, &f, 4, false)
		reference := area_direct(t, &f, 64, true)
		area_dump(&f, approximate, fmt.tprintf("%s approximation", c.name))
		area_dump(&f, reference, fmt.tprintf("%s reference", c.name))
		worst, lit, mean, at := area_compare(&f, approximate, reference, 0.01)
		testing.expectf(t, lit > 10, "%s: %d pixels of the grid are lit", c.name, lit)
		testing.expectf(t, worst < c.worst && mean < c.mean, "%s: the light is up to %.1f%% (at %v) and %.1f%% on average from its reference", c.name, worst * 100, at, mean * 100)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation reported %d errors; last: %s", rhi.device_validation_errors(f.device), rhi.device_validation_message(f.device))
}

@(private)
area_sampled_camera :: proc(f: ^Area_Fixture) -> Camera {
	camera := f.camera
	camera.projection, camera.height = .Orthographic, 5.6
	return camera
}

// The surface that shows a rectangle, its face within the clearance before
// the plane of the light, casts no shadow of it however a ray leans: the
// floor far to its sides, whose rays graze the plane, is lit as with that
// face behind the plane. Both projections must agree.
@(test)
the_surface_that_shows_a_rectangle_casts_no_shadow_of_it :: proc(t: ^testing.T) {
	f: Area_Fixture
	if !area_init(t, &f) {return}
	defer fixture_destroy(&f)
	light := Light_Desc{position = {0, 1.2, 0}, color = {1, 1, 1}, intensity = 3 * math.PI / 2, range = 20, direction = {0, -1, 0}, axis = {1, 0, 0}, size = {2, 1}, indirect = 1, scattering = 1}
	// The panel, its lower face `before` metres under the plane of the light.
	panel :: proc(f: ^Area_Fixture, before: f32) -> Instance_Desc {
		m := Mat4(1)
		m[0, 0], m[1, 1], m[2, 2], m[1, 3] = 2.2, 0.1, 1.2, 1.2 - before + 0.05
		return {object_id = 2, mesh = f.cube, transform = m, tint = {1, 1, 1}}
	}
	above := f.camera
	cases := [?]struct {name: string, camera: Camera}{{"perspective", above}, {"orthographic", area_sampled_camera(&f)}}
	for c in cases {
		f.camera = c.camera
		area_scene(&f, []Light_Desc{light}, []Instance_Desc{panel(&f, -0.02)})
		behind := slice.clone(area_direct(t, &f, 4, false), context.temp_allocator)
		area_scene(&f, []Light_Desc{light}, []Instance_Desc{panel(&f, 0.012)})
		before := area_direct(t, &f, 4, false)
		area_dump(&f, before, fmt.tprintf("panel before %s", c.name))
		area_dump(&f, behind, fmt.tprintf("panel behind %s", c.name))
		worst, lit, mean, at := area_compare(&f, before, behind, 0.01)
		testing.expectf(t, lit > 10, "%s: %d pixels of the grid are lit", c.name, lit)
		testing.expectf(t, worst < 0.04 && mean < 0.015, "%s: the panel takes up to %.1f%% (at %v) and %.1f%% on average of the light of its rectangle", c.name, worst * 100, at, mean * 100)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation reported %d errors; last: %s", rhi.device_validation_errors(f.device), rhi.device_validation_message(f.device))
}

// A rectangle lights the side it faces alone; small and far it gives what a
// point light of its intensity gives.
@(test)
rectangles_light_one_side_and_far_away_are_points :: proc(t: ^testing.T) {
	f: Area_Fixture
	if !area_init(t, &f) {return}
	defer fixture_destroy(&f)
	area_scene(&f, []Light_Desc{{position = {0, 1.5, 0}, color = {1, 1, 1}, intensity = 5 * math.PI / 4, range = 20, direction = {0, 1, 0}, axis = {1, 0, 0}, size = {2, 2}, indirect = 1, scattering = 1}})
	brightest: f32
	for value in area_direct(t, &f, 2, false) {brightest = max(brightest, area_luminance(value))}
	testing.expectf(t, brightest == 0, "a rectangle facing up lights the floor under it: %v", brightest)

	area_scene(&f, []Light_Desc{{position = {0, 3, 0}, color = {1, 1, 1}, intensity = 5 * math.PI / 0.0016, range = 20, direction = {0, -1, 0}, axis = {1, 0, 0}, size = {0.04, 0.04}, indirect = 1, scattering = 1}})
	rectangle := area_direct(t, &f, 2, false)
	area_scene(&f, []Light_Desc{{position = {0, 3, 0}, color = {1, 1, 1}, intensity = 5 * math.PI, range = 20, radius = 0.01, indirect = 1, scattering = 1}})
	sphere := area_direct(t, &f, 2, false)
	worst, lit, _, _ := area_compare(&f, rectangle, sphere)
	testing.expect(t, lit > 20)
	// The rectangle also leans away from the points off its axis: its cosine.
	width := int(f.renderer.main.targets.width)
	middle := (width / 2) * width + width / 2
	testing.expectf(t, abs(area_luminance(rectangle[middle]) / area_luminance(sphere[middle]) - 1) < 0.015, "under its center a small rectangle gives %v and a point %v", rectangle[middle], sphere[middle])
	testing.expectf(t, worst < 0.45, "off its axis it should fall with the cosine and no faster: %.1f%%", worst * 100)
}

// The highlight a rectangle leaves on a glossy floor, a smooth and a rough
// one, is that of its reference, the mean of its points, within a few
// percent of it: the transformed cosine of the lobe, not the point of the
// rectangle nearest the mirror direction, whose highlight keeps the hard
// edges of the rectangle and lands tens of percent away.
@(test)
rectangles_light_glossy_floors_as_their_points_do :: proc(t: ^testing.T) {
	f: Area_Fixture
	if !area_init(t, &f) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	cases := [?]struct {name: string, roughness, mean: f32}{{"smooth", 0.3, 0.1}, {"rough", 0.6, 0.07}}
	light := Light_Desc{position = {0.2, 1, -0.3}, color = {1, 1, 1}, intensity = 3 * math.PI, range = 20, direction = {0, -1, 0}, axis = {0, 0, 1}, size = {2, 1}, indirect = 1, scattering = 1}
	floor := Mat4(1)
	floor[0, 0], floor[1, 1], floor[2, 2], floor[1, 3] = 10, 0.1, 10, -0.05
	for c in cases {
		glossy := DEFAULT_MATERIAL
		glossy.base_color, glossy.metallic, glossy.roughness = {0.9, 0.9, 0.9}, 1, c.roughness
		materials_set(r, {glossy})
		scene_given(r, {{object_id = 1, mesh = f.cube, transform = floor, material = 1, tint = {1, 1, 1}}}, {light}, {}, {sky = {0, 0, 0}})
		reference := area_direct(t, &f, 64, true)
		approximate := area_direct(t, &f, 4, false)
		area_dump(&f, approximate, fmt.tprintf("glossy %s", c.name))
		area_dump(&f, reference, fmt.tprintf("glossy %s reference", c.name))
		_, lit, mean, _ := area_compare(&f, approximate, reference, 0.05)
		testing.expectf(t, lit > 10, "%s: %d pixels of the grid are lit", c.name, lit)
		testing.expectf(t, mean < c.mean, "%s: the highlight is %.1f%% from its reference on average", c.name, mean * 100)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation reported %d errors; last: %s", rhi.device_validation_errors(f.device), rhi.device_validation_message(f.device))
}

// The image of a light colors the light it gives where that part of it
// falls, red on one side and blue on the other: the emission of a material
// across a rectangle, the texture a rectangle projects across its face and
// the one a spot projects across its cone. A spot with a white texture gives
// what one without it gives.
@(test)
lights_color_their_light_by_their_image :: proc(t: ^testing.T) {
	f: Area_Fixture
	if !area_init(t, &f) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	SIZE :: 32
	pixels, white: [SIZE * SIZE * 4]u8
	for y in 0 ..< SIZE {
		for x in 0 ..< SIZE {
			at := (y * SIZE + x) * 4
			if x < SIZE / 2 {pixels[at] = 255} else {pixels[at + 2] = 255}
			pixels[at + 3] = 255
			white[at], white[at + 1], white[at + 2], white[at + 3] = 255, 255, 255, 255
		}
	}
	texture, added := texture_add(r, {pixels = pixels[:], width = SIZE, height = SIZE, srgb = true, name = "halves"})
	if !testing.expect(t, added, r.error) {return}
	blank, made := texture_add(r, {pixels = white[:], width = SIZE, height = SIZE, srgb = true, name = "white"})
	if !testing.expect(t, made, r.error) {return}
	screen := DEFAULT_MATERIAL
	screen.emission = {1, 1, 1}
	screen.textures[.Emission] = texture
	materials_set(r, {screen})
	rect := Light_Desc{position = {0, 0.6, 0}, color = {1, 1, 1}, intensity = 3 * math.PI / 2.4, range = 20, direction = {0, -1, 0}, axis = {1, 0, 0}, size = {2.4, 1}, indirect = 1, scattering = 1}
	spot := Light_Desc{position = {0, 1.2, 0}, color = {1, 1, 1}, intensity = 2 * math.PI, range = 20, radius = 0.02, direction = {0, -1, 0}, cone = 1.1, inner = 0.8, texture_axis = {1, 0, 0}, indirect = 1, scattering = 1}
	shown, projected, aimed := rect, rect, spot
	shown.material, projected.texture, aimed.texture = 1, texture, texture
	// One color for the diffuse light of each point of a rectangle: off the edge of a texture of two colors it errs most.
	cases := [?]struct {name: string, light: Light_Desc, worst, mean: f32}{
		{"a rectangle that shows its material", shown, 0.35, 0.12},
		{"a rectangle that projects its texture", projected, 0.35, 0.12},
		{"a spot that projects its texture", aimed, 0.35, 0.12},
	}
	width := int(r.main.targets.width)
	column :: proc(f: ^Area_Fixture, x: f32) -> int {
		view, proj, _ := camera_matrices(f.camera, 1)
		clip := proj * view * Vec4{x, 0, 0, 1}
		return int((clip.x / clip.w * 0.5 + 0.5) * f32(f.renderer.main.targets.width))
	}
	row := width / 2
	for c in cases {
		area_scene(&f, []Light_Desc{c.light})
		direct := area_direct(t, &f, 2, false)
		reference := area_direct(t, &f, 48, true)
		area_dump(&f, direct, fmt.tprintf("%s approximation", c.name))
		area_dump(&f, reference, fmt.tprintf("%s reference", c.name))
		for values, kind in ([2][]Vec3{direct, reference}) {
			left, right := values[row * width + column(&f, -0.7)], values[row * width + column(&f, 0.7)]
			label := "approximation" if kind == 0 else "reference"
			testing.expectf(t, left.x > 2 * left.z && right.z > 2 * right.x, "%s, %s: red on the left and blue on the right, not %v and %v", c.name, label, left, right)
		}
		worst, lit, mean, at := area_compare(&f, direct, reference)
		testing.expectf(t, lit > 20, "%s: %d pixels of the grid are lit", c.name, lit)
		testing.expectf(t, worst < c.worst && mean < c.mean, "%s: up to %.1f%% (at %v) and %.1f%% on average from its reference", c.name, worst * 100, at, mean * 100)
	}
	plain := spot
	area_scene(&f, []Light_Desc{plain})
	untextured := slice.clone(area_direct(t, &f, 2, false), context.temp_allocator)
	plain.texture = blank
	area_scene(&f, []Light_Desc{plain})
	testing.expect(t, slice.equal(untextured, area_direct(t, &f, 2, false)), "a spot with a white texture gives what one without it gives")
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation reported %d errors; last: %s", rhi.device_validation_errors(f.device), rhi.device_validation_message(f.device))
}

// A spot shines whole within the share `inner` of its half-angle and fades
// smoothly from there to its edge, between the cosines of both: by default
// (0.8) as its fixed last fifth did, at once with 1 (a hard edge).
@(test)
area_spot_fades_from_its_inner_angle :: proc(t: ^testing.T) {
	f: Area_Fixture
	if !area_init(t, &f) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	HEIGHT :: f32(2)
	OUTER :: f32(0.5)
	point := Light_Desc{position = {0, HEIGHT, 0}, color = {1, 1, 1}, intensity = 4 * math.PI, range = 40, radius = 0.01, indirect = 1, scattering = 1, shadowless = true}
	area_scene(&f, []Light_Desc{point})
	whole := slice.clone(area_direct(t, &f, 1, false), context.temp_allocator)
	width, height := int(r.main.targets.width), int(r.main.targets.height)
	view, proj, _ := camera_matrices(f.camera, f32(width) / f32(height))
	to_clip := proj * view
	from_clip := linalg.inverse(to_clip)
	origin := to_clip * Vec4{0, 0, 0, 1}
	row := clamp(int((origin.y / origin.w * 0.5 + 0.5) * f32(height)), 0, height - 1)
	// The angle from the axis of the spot of the floor under the center of a pixel of the row through it.
	angle_of :: proc(from_clip: Mat4, x, width: int, y: f32) -> f32 {
		ndc := (f32(x) + 0.5) / f32(width) * 2 - 1
		near, far := from_clip * Vec4{ndc, y, 0, 1}, from_clip * Vec4{ndc, y, 1, 1}
		a, b := near.xyz / near.w, far.xyz / far.w
		floor := a + (b - a) * (a.y / (a.y - b.y))
		return math.atan2(linalg.length(floor.xz), HEIGHT)
	}
	smooth :: proc(outer, inner, along: f32) -> f32 {
		s := clamp((along - outer) / (inner - outer), 0, 1)
		return s * s * (3 - 2 * s)
	}
	for inner in ([]f32{0.8, 1, 0.5}) {
		spot := point
		spot.direction, spot.cone, spot.inner = {0, -1, 0}, OUTER, inner
		area_scene(&f, []Light_Desc{spot})
		cone := area_direct(t, &f, 1, false)
		checked, worst := 0, f32(0)
		for x in 0 ..< width {
			angle := angle_of(from_clip, x, width, origin.y / origin.w)
			if angle > 1.2 * OUTER {continue}
			// Of a hard edge, the pixels it splits.
			if inner == 1 && abs(angle - OUTER) < 0.01 * OUTER {continue}
			want: f32
			switch {
			case inner == 1: want = 1 if angle < OUTER else 0
			// The fixed fade the spots had before inner: from 0.8 of the half-angle, as smoothstep.
			case inner == 0.8: want = math.smoothstep(math.cos(OUTER), math.cos(0.8 * OUTER), math.cos(angle))
			case: want = smooth(math.cos(OUTER), math.cos(inner * OUTER), math.cos(angle))
			}
			base := area_luminance(whole[row * width + x])
			if !(base > 0) {continue}
			got := area_luminance(cone[row * width + x]) / base
			worst = max(worst, abs(got - want))
			checked += 1
		}
		testing.expectf(t, checked > 10, "inner %v: %d pixels within the cone", inner, checked)
		testing.expectf(t, worst < 0.02, "inner %v: the fade is up to %v from its curve", inner, worst)
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation reported %d errors; last: %s", rhi.device_validation_errors(f.device), rhi.device_validation_message(f.device))
}
