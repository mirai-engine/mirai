package mirai_render

import "core:math"
import "core:math/linalg"
import "core:testing"
import mm "mirai:std/math"

// Far from the centre of the world, the places the helpers take relative to
// the origin are those of the world minus the origin, as f64 finds them: a
// point, a cell of a grid, a transform into the world and one out of it, a
// plane and a rigid transform of the world, which keep what they do.
@(test)
places_relative_to_the_origin_lose_nothing_the_origin_takes :: proc(t: ^testing.T) {
	origin := Vec3{-20480, 1024, 15360}
	testing.expect_value(t, origin_point({-20000.25, 1030.5, 15000.125}, origin), Vec3{479.75, 6.5, -359.875})
	testing.expect_value(t, origin_cell({-160003, 4, 120001}, 0.125, origin), Vec3{479.625, -1023.5, -359.875})
	testing.expect_value(t, origin_cell({3, 0, -2}, 0.5, {}), Vec3{1.5, 0, -1})
	place := mm.transform_matrix(mm.Transform{position = {-20000.5, 1100, 15000.25}, rotation = mm.quat_axis_angle(linalg.normalize(Vec3{1, 2, -1}), 0.7), scale = 1})
	into := origin_to_world(rows_3x4(place), origin)
	testing.expect(t, into[0].w == 479.5 && into[1].w == 76 && into[2].w == -359.75)
	testing.expect_value(t, origin_matrix(place, origin)[0, 3], into[0].w)
	// A point of the world: its place in the transform out of the world is the same from the origin.
	inverse := linalg.inverse(linalg.matrix_cast(place, f64))
	out_of: [3]Vec4
	for row in 0 ..< 3 {out_of[row] = {f32(inverse[row, 0]), f32(inverse[row, 1]), f32(inverse[row, 2]), f32(inverse[row, 3])}}
	relative := origin_from_world(out_of, origin)
	point := Vec3{-19998.5, 1101, 15001.25}
	for row in 0 ..< 3 {
		at := origin_point(point, origin)
		got := relative[row].x * at.x + relative[row].y * at.y + relative[row].z * at.z + relative[row].w
		want := f32(inverse[row, 0] * f64(point.x) + inverse[row, 1] * f64(point.y) + inverse[row, 2] * f64(point.z) + inverse[row, 3])
		testing.expectf(t, abs(got - want) < 1e-3, "row %d: %v from the origin, %v in the world", row, got, want)
	}
	plane := Vec4{0, 1, 0, -1100}
	testing.expect_value(t, origin_plane(plane, origin), Vec4{0, 1, 0, -76})
	testing.expect_value(t, origin_plane({}, origin), Vec4{})
	// A rigid transform of the world takes a point relative to the origin where it takes it in the world.
	carried := linalg.matrix4_translate_f32({3, 0, -2}) * linalg.matrix4_rotate_f32(0.5, {0, 1, 0})
	moved := origin_transform(carried, origin)
	at := origin_point(point, origin)
	world := (linalg.matrix_cast(carried, f64) * [4]f64{f64(point.x), f64(point.y), f64(point.z), 1}).xyz
	there := (moved * Vec4{at.x, at.y, at.z, 1}).xyz
	for axis in 0 ..< 3 {testing.expect(t, abs(f64(there[axis]) - (world[axis] - f64(origin[axis]))) < 1e-3)}
	testing.expect_value(t, origin_transform({}, origin), Mat4{})
	// The origin snaps to whole steps, which the shaders take.
	testing.expect_value(t, origin_cells({15003, -600, -12001}), [4]i32{15, -1, -12, 0})
	testing.expect_value(t, origin_snap({15003, -600, -12001}), Vec3{15360, -1024, -12288})
}

// A world drawn between frames near the centre while the window looked from
// far away (a preview): the origin follows its eye, and the cascades of the
// light of each world, kept relative to the origin, stay where they are in the
// world, as the instances do. Within reach, nothing moves.
@(test)
the_origin_follows_the_eye_of_a_preview_and_the_cascades_stay_in_the_world :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	renderer_origin_follow(r, {16000, 0, -9000})
	far := renderer_origin(r)
	testing.expect_value(t, far, Vec3{16384, 0, -9216})
	r.ddgi.cascades, r.ddgi.corners[0] = 1, {-10, -4, -10, 1}
	r.kept_count = 1
	r.kept[0].ddgi.cascades, r.kept[0].ddgi.corners[0] = 1, {-20, -4, -20, 2}
	renderer_origin_follow(r, {0.5, 1, -0.25})
	testing.expect_value(t, renderer_origin(r), Vec3{})
	testing.expect_value(t, r.ddgi.corners[0], Vec4{-10 + far.x, -4, -10 + far.z, 1})
	testing.expect_value(t, r.kept[0].ddgi.corners[0], Vec4{-20 + far.x, -4, -20 + far.z, 2})
	renderer_origin_follow(r, {900, -1000, 1020})
	testing.expect_value(t, renderer_origin(r), Vec3{})
}

// Before the update of a frame the atlases hold the light of the cascades
// where their last update placed them: a pass that reads them then (contact,
// before the probe volume stage) reads them with that place, the others with
// the place of the frame; before any update, with none. The place they hold
// stays where it is in the world as the origin moves.
@(test)
the_probes_are_read_with_the_place_the_atlases_hold :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	g := &r.ddgi
	g.valid, g.levels, g.cascades, g.counts, g.spacing = true, 2, 2, {16, 8, 16}, 1
	g.total, g.per_row = 16 * 8 * 16 * 2, 64
	f: Gpu_Frame
	ddgi_grid(r, 0, {})
	ddgi_frame_constants(r, &f, held = true)
	testing.expect(t, f.volume_atlas == {} && f.volume_counts.w == 0, "before any update the atlases hold nothing to read")
	ddgi_hold(g)
	held := g.corners
	ddgi_grid(r, 0, {5, 0, -3})
	testing.expect(t, g.corners != held, "the cascades moved")
	Case :: struct {held: bool, corners: [2 * VOLUME_CASCADES_MAX]Vec4, cells: [2 * VOLUME_CASCADES_MAX][4]i32}
	for c in ([]Case{{false, g.corners, g.cells}, {true, held, g.prev_cells}}) {
		ddgi_frame_constants(r, &f, held = c.held)
		testing.expectf(t, f.volume_cascades == c.corners && f.volume_cells == c.cells, "held %v: %v", c.held, f.volume_cascades[:2])
		testing.expectf(t, f.volume_atlas.w != 0, "held %v reads the atlases", c.held)
	}
	ddgi_origin_moved(g, {1, 0, 0})
	testing.expect_value(t, g.prev_corners[1], held[1] - {1, 0, 0, 0})
	testing.expect_value(t, g.prev_centers[0], Vec3{-1, 0, 0})
}

// The sun pattern of a frame (frame_media) reads the same world from any origin: for a point relative to
// the origin, the texel media_pattern (sun_through.slang) takes is that of the point in the world, on the
// grid of the texture; the texel of its second reading, turned by the angle of a 3-4-5 triangle, is that of
// the point turned, on the grid of the texture, which the turned grid shares every 5 repeats; and the place
// of the point among the patches that choose between them is its place in the world, in turns of their
// period. Without patches, no second reading.
@(test)
a_sun_pattern_reads_the_same_world_from_any_origin :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	resize(&r.textures.textures, 2)
	defer delete(r.textures.textures)
	resize(&r.textures.sizes, 2)
	defer delete(r.textures.sizes)
	for i in 0 ..< 2 {r.textures.textures[i], r.textures.sizes[i] = 1, {256, 256}}
	r.textures.count = 2
	TEXELS :: f64(256)
	sea := Media_Body{to_box = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}}, still = 2, shape = .Plane, ior = 1.333, loss = 0.1}
	pattern := Media_Pattern{planes = {1, 2}, depths = {1.5, 3, 6, 12, 24}, side = 7.5, strength = 0.7, patches = 283.5}
	frame_media(r, {sea}, pattern)
	// The distance of v from the nearest multiple of period.
	off :: proc(v, period: f64) -> f64 {return abs(v - period * math.round(v / period))}
	turn :: proc(v: [2]f64) -> [2]f64 {return {0.6 * v.x - 0.8 * v.y, 0.8 * v.x + 0.6 * v.y}}
	// 15360 m is exactly 2048 repeats of the 7.5 m texture on each axis.
	for origin in ([]Vec3{
		{}, {-15360, 0, 15360}, {-17408, 0, 9216}, {1024, 512, -3072}, {20480, -1024, -15360},
	}) {
		r.origin = origin
		m := media_frame(r)
		testing.expect_value(t, m.pattern_more.yz, [2]f32{283.5, 256})
		testing.expectf(t, m.pattern_varied.x >= 0 && m.pattern_varied.x < 5 * 256 && m.pattern_varied.y >= 0 && m.pattern_varied.y < 5 * 256, "%v: the texel of the turned reading within its 5 repeats: %v", origin, m.pattern_varied)
		for point in ([]Vec3{origin + {3.25, -4, -7.75}, origin + {-60.5, -10, 41}, origin + {117, -3, -0.125}}) {
			crossed := origin_point(point, origin).xz
			world := [2]f64{f64(point.x), f64(point.z)}
			texel := [2]f64{f64(crossed.x * m.pattern_map.x + m.pattern_map.y), f64(crossed.y * m.pattern_map.x + m.pattern_map.z)}
			varied := [2]f64{f64(crossed.x * m.pattern_map.x + m.pattern_varied.x), f64(crossed.y * m.pattern_map.x + m.pattern_varied.y)}
			turned, world_turned := turn(varied), turn(world / 7.5 * TEXELS)
			patches := [2]f64{f64(crossed.x / 283.5 + m.pattern_varied.z), f64(crossed.y / 283.5 + m.pattern_varied.w)}
			for axis in 0 ..< 2 {
				testing.expectf(t, off(texel[axis] - world[axis] / 7.5 * TEXELS, TEXELS) < 0.01, "%v from %v: the texel %v is of the world, axis %d", point, origin, texel, axis)
				testing.expectf(t, off(turned[axis] - world_turned[axis], TEXELS) < 0.01, "%v from %v: the turned texel %v is of the world turned, axis %d", point, origin, turned, axis)
				testing.expectf(t, off(patches[axis] - world[axis] / 283.5, 1) < 1e-4, "%v from %v: among the patches at %v as in the world, axis %d", point, origin, patches, axis)
			}
		}
	}
	pattern.patches = 0
	frame_media(r, {sea}, pattern)
	testing.expect_value(t, media_frame(r).pattern_varied, Vec4{})
}

// The view of a camera takes the zones of the water it can meet, with 20 m to spare: those in sight, those whose
// water stands between what it sees and the sun, and those a ray meets once the surface bends it or turns it
// back; under the water none past where it hides all. The other passes keep all, whichever way it looks.
@(test)
a_view_takes_the_water_zones_it_can_meet :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	sea := Media_Body{to_box = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}}, shape = .Plane, ior = 1.333, loss = {0.07, 0.1, 0.4}} // dark past 100 m
	zone :: proc(at, half: Vec3, turned := false) -> (z: Media_Zone) {
		z.volume.kind.x, z.volume.shape, z.loss = 1, {half.x, half.y, half.z, 4}, 0.5
		z.volume.to_local = {{1, 0, 0, -at.x}, {0, 1, 0, -at.y}, {0, 0, 1, -at.z}}
		if turned {z.volume.to_local = {{0, 0, -1, at.z}, {0, 1, 0, -at.y}, {1, 0, 0, -at.x}}}
		return
	}
	UP, LOW :: Vec3{0, 1, 0}, Vec3{0.8, 0.6, 0}
	Case :: struct {name: string, zone: Media_Zone, eye, ahead, sun: Vec3, depth: f32, seen: bool}
	for c in ([]Case{
		{"in front", zone({0, -10, -60}, 10), {0, -5, 0}, {0, 0, -1}, UP, 5, true},
		{"behind", zone({0, -10, 60}, 10), {0, -5, 0}, {0, 0, -1}, UP, 5, false},
		{"around the eye", zone({0, -10, 0}, 30), {0, -5, 0}, {0, 0, -1}, UP, 5, true},
		{"behind, within what it keeps to spare", zone({0, -10, 25}, 10), {0, -5, 0}, {0, 0, -1}, UP, 5, true},
		{"past what the water hides", zone({0, -10, -400}, 10), {0, -5, 0}, {0, 0, -1}, UP, 5, false},
		{"as far, from the air", zone({0, -10, -400}, 10), {0, 5, 0}, {0, 0, -1}, UP, 0, true},
		{"on the way of a low sun to what it sees", zone({90, -10, -60}, 10), {0, -80, 0}, {0, -0.6, -0.8}, LOW, 80, true},
		{"beside it, the sun overhead", zone({150, -10, -60}, 10), {0, -80, 0}, {0, -0.6, -0.8}, UP, 80, false},
		{"mirrored by the surface it looks up to", zone({0, -70, -40}, 5), {0, -5, 0}, {0, 0.6, -0.8}, UP, 5, true},
		{"long to the side and turned to lie ahead", zone({0, -10, -90}, {60, 5, 5}, true), {0, -5, 0}, {0, 0, -1}, UP, 5, true},
		{"without an end", {loss = 0.5}, {0, -5, 0}, {0, 0, -1}, UP, 5, true},
	}) {
		for origin in ([]Vec3{{}, {1024, 0, -2048}}) {
			r.origin = {}
			frame_media(r, {sea}, zones = {c.zone})
			r.media_zones[0].volume.to_local = origin_from_world(c.zone.volume.to_local, -origin)
			r.origin = origin
			f := Gpu_Frame{media = media_frame(r), sun_direction = {c.sun.x, c.sun.y, c.sun.z, 1}, camera_position = {c.eye.x, c.eye.y, c.eye.z, 0.1}, scene_box = {{-500, -100, -500, 0}, {500, 50, 500, 0}}}
			camera := Camera{position = c.eye, forward = c.ahead, up = {0, 1, 0}, fov_y = 60, near = 0.1}
			view, proj, _ := camera_matrices(camera, 1, 1000)
			f.frustum = frustum_from_eye(proj * matrix_from_eye(view), c.eye)
			testing.expect_value(t, f.media.band_texture.y, 0x10001)
			media_zones_seen(r, &f, {c.eye, c.depth, 0})
			testing.expectf(t, f.media.band_texture.y == (0x10001 if c.seen else 1), "%s, from %v: %x", c.name, origin, f.media.band_texture.y)
			testing.expect(t, media_even(&f.media) == !c.seen)
		}
	}
}
