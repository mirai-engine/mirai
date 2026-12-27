package mirai_render

import "core:math"
import "core:math/linalg"
import "core:testing"
import "mirai:render/abi"
import "mirai:rhi"
import mm "mirai:std/math"

@(test)
shadow_rounds_hold_across_readbacks_after_a_spike :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	s := &r.scene
	s.cull_capacity[.Raster_Vertices], s.cull_capacity[.Raster_Triangles] = 100, 50
	for c in ([]struct {frame: u64, need: [2]u32, rounds: u32}{
		{0, {100, 50}, 1},
		{1, {300, 0}, abi.RASTER_ROUNDS},
		{2, {100, 50}, abi.RASTER_ROUNDS},
		{2, {}, abi.RASTER_ROUNDS},
		{5, {25, 20}, abi.RASTER_ROUNDS},
		{6, {100, 50}, 1},
		{7, {0, 51}, abi.RASTER_ROUNDS},
		{9, {101, 0}, abi.RASTER_ROUNDS},
		{13, {}, abi.RASTER_ROUNDS},
		{14, {}, 1},
		{15, {300, 150}, abi.RASTER_ROUNDS},
	}) {
		r.frame = c.frame
		shadow_atlas_feedback(r, c.need)
		testing.expect_value(t, shadow_atlas_rounds(r), c.rounds)
	}
	testing.expect_value(t, s.raster_shadow_wanted, [2]u32{300, 150})
	renderer_capacity_marks_set(r, {})
	testing.expect(t, s.raster_shadow_wanted == {} && shadow_atlas_rounds(r) == 1)
}

// The rounds past the two phases of a view stay while a readback can still say
// it needs them, and from the first frame of what none has measured.
@(test)
view_rounds_hold_until_a_readback_says_the_lists_have_room :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	s := &r.scene
	start := CULL_START
	for list, k in ([2]Cull_List{.Raster_Vertices, .Raster_Triangles}) {s.raster_share[k] = start[list]}
	room := start[.Raster_Triangles]
	HOLD :: 1 + 2 * rhi.MAX_FRAMES_IN_FLIGHT
	seen := 0
	Case :: struct {name: string, frame: u64, need, dropped, deferred: u32, count: int, cut, open: bool}
	for c in ([]Case{
		{"the first frame", 0, 0, 0, 0, 3, true, true},
		{"before its readback", HOLD - 1, room, 0, 0, 3, false, true},
		{"what it needs fits", HOLD, room, 0, 0, 3, false, false},
		{"fewer to draw", 10, room, 0, 0, 2, false, false},
		{"more to draw", 20, room, 0, 0, 3, false, true},
		{"and measured", 20 + HOLD, room, 0, 0, 3, false, false},
		{"past the share of a round", 30, room + 1, 0, 0, 3, false, true},
		{"a spike holds", 30 + HOLD - 1, 0, 0, 0, 3, false, true},
		{"then goes", 30 + HOLD, 0, 0, 0, 3, false, false},
		{"a cluster left out", 40, 0, 1, 0, 3, false, true},
		{"a cluster left to the next round", 50, 0, 0, 1, 3, false, true},
		{"a cut", 60, 0, 0, 0, 3, true, true},
	}) {
		r.frame = c.frame
		stats: Gpu_Cull_Stats
		stats.most_raster_need[1], stats.most_dropped[.Raster_Vertices], stats.raster[2] = c.need, c.dropped, c.deferred
		raster_view_feedback(r, &stats)
		testing.expect(t, raster_view_open(r, &seen, c.count, c.cut) == c.open, c.name)
	}
	r.frame = 100
	testing.expect(t, !raster_view_open(r, &seen, 3, false))
	renderer_capacity_marks_set(r, {})
	testing.expect(t, raster_view_open(r, &seen, 3, false), "new marks are of another scene")
	r.frame = 200
	s.raster_share[1] = 2
	testing.expect(t, raster_view_open(r, &seen, 3, false), "a share under the first size")
}

// The levels of the sun, as the frame plans them around an eye.
@(private = "file")
levels_around :: proc(toward, eye, origin: Vec3, far: f32 = 0, distance: f32 = 0) -> (maps: [SHADOW_SUN_LEVELS]Gpu_Shadow_Map, levels: int) {
	columns, rows := shadow_atlas_shape(SHADOW_SUN_LEVELS)
	levels = shadow_sun_levels(maps[:], toward, eye, origin, far, distance, {-4000, -50, -4000}, {4000, 300, 4000}, true, columns, rows)
	return
}

// A level of the sun is a square twice as wide as the one before, around the
// eye, placed on a texel of its own: an eye that moves by less than a texel
// of a level leaves it where it is, or moves it by one whole texel, and by
// its texels the level holds the same places of the world from any origin
// the frame draws from. Its depths hold the scene, as far as the camera sees.
@(test)
the_levels_of_the_sun_lie_on_texels_of_the_world_around_the_eye :: proc(t: ^testing.T) {
	toward := Vec3{0.4, 1, 0.3}
	cases := []struct {
		name:        string,
		eye, origin: Vec3,
	}{
		{"at the origin", {0.013, 2, 0.017}, {}},
		{"a step away", {0.513, 2.2, -0.317}, {}},
		{"far from the origin", {1234.5, 40, -987.25}, {}},
		{"from another origin", {210.5, 40, 36.75}, {1024, 0, -1024}},
	}
	for c in cases {
		maps, levels := levels_around(toward, c.eye, c.origin)
		if !testing.expectf(t, levels == SHADOW_SUN_LEVELS, "%s: %d levels reach the scene", c.name, levels) {continue}
		for m, k in maps[:levels] {
			radius := SHADOW_SUN_FIRST * f32(u32(1) << u32(k))
			texel := 2 * radius / f32(abi.SHADOW_SUN_SIDE)
			testing.expectf(t, abs((m.span.z - m.span.x) - 2 * radius) < 1e-3 * radius && abs((m.span.w - m.span.y) - 2 * radius) < 1e-3 * radius, "%s, level %d: %v wide, not %v", c.name, k, m.span.z - m.span.x, 2 * radius)
			// Its corner on a texel of the world: the origin and the corner, on the axes of the light.
			for axis, i in ([2]Vec3{m.right, m.up}) {
				at := f64(linalg.dot(c.origin, axis)) + f64(linalg.dot(m.origin, axis)) + f64(m.span[i])
				steps := at / f64(texel)
				testing.expectf(t, abs(steps - math.round(steps)) < 0.02, "%s, level %d: its corner lies %v texels of the world along axis %d", c.name, k, steps, i)
			}
			// The eye within half a texel of its middle, and a sphere of its radius within its depths.
			local := Vec3{linalg.dot(c.eye - m.origin, m.right), linalg.dot(c.eye - m.origin, m.up), linalg.dot(c.eye - m.origin, m.forward)}
			middle := Vec2{0.5 * (m.span.x + m.span.z), 0.5 * (m.span.y + m.span.w)}
			testing.expectf(t, abs(local.x - middle.x) <= 0.51 * texel && abs(local.y - middle.y) <= 0.51 * texel, "%s, level %d: the eye lies %v from its middle, a texel is %v", c.name, k, local.xy - middle, texel)
			for i in 0 ..< 8 {
				corner := Vec3{4000 if i & 1 != 0 else -4000, 300 if i & 2 != 0 else -50, 4000 if i & 4 != 0 else -4000}
				z := linalg.dot(corner - m.origin, m.forward)
				testing.expectf(t, m.near < z && z < m.far, "%s, level %d: its depths %v to %v hold the corner of the scene at %v", c.name, k, m.near, m.far, z)
			}
			width, height := m.rect.w & 0xFFFF, m.rect.w >> 16
			testing.expectf(t, m.rect.z == abi.SHADOW_SUN_SIDE && m.rect.x + m.rect.z <= width && m.rect.y + m.rect.z <= height, "%s, level %d: its square of the atlas %v", c.name, k, m.rect)
		}
	}
	// The same eye in the world from two origins: the same places in the same texels.
	a, _ := levels_around(toward, {210.5, 40, 36.75}, {1024, 0, -1024})
	b, _ := levels_around(toward, {1234.5, 40, -987.25}, {})
	for m, k in a {
		n := b[k]
		shift := Vec3{1024, 0, -1024}
		corner_a := m.origin + m.right * m.span.x + m.up * m.span.y + shift
		corner_b := n.origin + n.right * n.span.x + n.up * n.span.y
		across := corner_a - corner_b
		across -= m.forward * linalg.dot(across, m.forward)
		testing.expectf(t, linalg.length(across) < 2e-3, "level %d: its corner lies %v apart from two origins", k, across)
	}
	// An eye that creeps: each level moves by whole texels of its own, never by less.
	still, _ := levels_around(toward, {0.013, 2, 0.017}, {})
	for step in 1 ..= 40 {
		crept, _ := levels_around(toward, Vec3{0.013, 2, 0.017} + Vec3{0.0031, 0, 0.0017} * f32(step), {})
		for m, k in crept {
			texel := 2 * SHADOW_SUN_FIRST * f32(u32(1) << u32(k)) / f32(abi.SHADOW_SUN_SIDE)
			moved := (m.span.xy - still[k].span.xy) / texel
			testing.expectf(t, abs(moved.x - math.round(moved.x)) < 0.02 && abs(moved.y - math.round(moved.y)) < 0.02, "step %d, level %d: it moved %v texels", step, k, moved)
		}
	}
	// A scene no farther than a level reaches takes no level past it.
	near: [SHADOW_SUN_LEVELS]Gpu_Shadow_Map
	count := shadow_sun_levels(near[:], toward, {0, 2, 0}, {}, 3000, 0, {-20, 0, -20}, {20, 6, 20}, true, 4, 3)
	testing.expectf(t, count >= 3 && count < SHADOW_SUN_LEVELS && SHADOW_SUN_FIRST * f32(u32(1) << u32(count - 1)) >= 20, "a scene 20 m around takes %d levels", count)
	// Nor does a view whose sun casts no farther: the last level holds that distance.
	for distance in ([]f32{64, 128, 256, 1024}) {
		capped, _ := levels_around(toward, {0.013, 2, 0.017}, {}, distance = distance)
		taken := 0
		for m in capped {if m.rect.z != 0 {taken += 1}}
		last := SHADOW_SUN_FIRST * f32(u32(1) << u32(max(taken, 1) - 1))
		testing.expectf(t, taken > 0 && last >= distance && last < 2 * distance, "a sun that casts %v m takes %d levels, the last %v m", distance, taken, last)
	}
}

// The atlas of a view holds the levels its shadows reach, by the quality of
// its shadows, in the fewest squares: Medium 32 MiB, not the 48 every level takes.
@(test)
the_shadow_atlas_holds_the_levels_the_quality_reaches :: proc(t: ^testing.T) {
	for c in ([]struct {distance: f32, levels: int, columns, rows: u32, mebibytes: u32}{
		{128, 6, 3, 2, 24},   // Low
		{512, 8, 4, 2, 32},   // Medium
		{1024, 9, 3, 3, 36},  // High
		{2048, 10, 5, 2, 40}, // Ultra
		{0, 12, 4, 3, 48},    // as far as the scene and the camera
		{4, 1, 1, 1, 4},
		{5, 2, 2, 1, 8},
	}) {
		levels := shadow_sun_level_count(c.distance)
		columns, rows := shadow_atlas_shape(levels)
		bytes := columns * rows * abi.SHADOW_SUN_SIDE * abi.SHADOW_SUN_SIDE * 4
		testing.expectf(t, levels == c.levels && columns == c.columns && rows == c.rows && bytes == c.mebibytes << 20,
			"%v m: %d levels in %dx%d squares, %d MiB", c.distance, levels, columns, rows, bytes >> 20)
		// The levels that distance takes fill the squares, each in its own.
		maps: [SHADOW_SUN_LEVELS]Gpu_Shadow_Map
		n := shadow_sun_levels(maps[:], {0.3, 1, 0.2}, {0.5, 2, 0.5}, {}, 0, c.distance, {-4000, -50, -4000}, {4000, 300, 4000}, true, columns, rows)
		testing.expectf(t, n == c.levels, "%v m: %d levels drawn", c.distance, n)
		for m, k in maps[:n] {
			width, height := m.rect.w & 0xFFFF, m.rect.w >> 16
			testing.expectf(t, width == columns * abi.SHADOW_SUN_SIDE && height == rows * abi.SHADOW_SUN_SIDE && m.rect.x + m.rect.z <= width && m.rect.y + m.rect.z <= height,
				"%v m, level %d: square %v of an atlas %dx%d", c.distance, k, m.rect, width, height)
			for o in maps[:k] {testing.expectf(t, o.rect.xy != m.rect.xy, "%v m, level %d: a square of its own", c.distance, k)}
		}
	}
}

// A box of glass or of a forward blend marks on each level the squares its
// footprint across the light covers, grown by the taps of its points, and
// none on a level it lies off.
@(test)
a_blended_box_marks_the_squares_of_the_levels_it_covers :: proc(t: ^testing.T) {
	maps: [SHADOW_SUN_LEVELS]Gpu_Shadow_Map
	columns, rows := shadow_atlas_shape(SHADOW_SUN_LEVELS)
	// The sun straight down: right is x and up is -z or z, a level is a square of x and z around the eye.
	n := shadow_sun_levels(maps[:], {0, 1, 0}, {0, 2, 0}, {}, 0, 0, {-4000, -50, -4000}, {4000, 300, 4000}, true, columns, rows)
	if !testing.expect(t, n == SHADOW_SUN_LEVELS) {return}
	marked :: proc(words: ^[abi.SHADOW_RECEIVER_RAYS]u32, k: int) -> (count: int) {
		for w in words[k * abi.SHADOW_RECEIVER_LEVEL:][:abi.SHADOW_RECEIVER_LEVEL] {
			for bit in 0 ..< u32(32) {if w & (1 << bit) != 0 {count += 1}}
		}
		return
	}
	{
		words: [abi.SHADOW_RECEIVER_RAYS]u32
		shadow_receivers_box(&words, maps[:n-1], {-9000, -1, -9000}, {9000, 1, 9000})
		testing.expect(t, shadow_receivers_full(words[:], n-1))
		testing.expect(t, !shadow_receivers_full(words[:], n))
		for i in 0 ..< (n-1) * abi.SHADOW_RECEIVER_LEVEL {
			words[i] &~= 1 << 31
			testing.expect(t, !shadow_receivers_full(words[:], n-1))
			words[i] = max(u32)
		}
	}
	for c in ([]struct {name: string, low, high: Vec3, finest, most: int}{
		// 1 m around the eye, grown by its taps and the slack to 3.6 m: up to 9x9 squares of 0.5 m of the finest level.
		{"a pane at the eye", {-0.5, 0, -0.5}, {0.5, 3, 0.5}, 0, 81},
		// 100 m away: off the levels narrower than it, a square or so of the coarser.
		{"a pane far away", {100, 0, 100}, {101, 3, 101}, 5, 9},
		// Past the widest level.
		{"a pane past every level", {9000, 0, 9000}, {9001, 3, 9001}, SHADOW_SUN_LEVELS, 0},
		{"no box", {1, 1, 1}, {-1, -1, -1}, SHADOW_SUN_LEVELS, 0},
	}) {
		words: [abi.SHADOW_RECEIVER_RAYS]u32
		shadow_receivers_box(&words, maps[:n], c.low, c.high)
		for k in 0 ..< n {
			count := marked(&words, k)
			if k < c.finest {
				testing.expectf(t, count == 0, "%s: level %d marks %d squares", c.name, k, count)
			} else {
				testing.expectf(t, count >= 1 && count <= c.most, "%s: level %d marks %d squares, not 1 to %d", c.name, k, count, c.most)
			}
		}
	}
}

@(test)
the_extruded_view_retains_offscreen_casters_only_along_the_sun :: proc(t: ^testing.T) {
	box := [6]Vec4{{1,0,0,1}, {-1,0,0,1}, {0,1,0,1}, {0,-1,0,1}, {0,0,1,1}, {0,0,-1,1}}
	for c in ([]struct {sun, point: Vec3, casts: bool}{
		{{1,1,0}, {0,0,0}, true},
		{{1,1,0}, {30,30,0}, true},
		{{1,1,0}, {30,28,0}, true},
		{{1,1,0}, {30,27,0}, false},
		{{1,1,0}, {-2,-2,0}, false},
		{{0,0,-1}, {0,0,-50}, true},
		{{0,0,-1}, {2,0,-50}, false},
		{{1,-1,1}, {20,-20,20}, true},
		{{1,-1,1}, {20,-20,4}, false},
	}) {
		planes: [12]Vec4
		count := shadow_caster_planes(box, c.sun, &planes)
		inside := true
		for p in planes[:count] {inside &&= linalg.dot(p.xyz, c.point) + p.w >= -1e-5}
		testing.expectf(t, inside == c.casts, "caster %v with %d planes", c, count)
	}
}

@(test)
sun_levels_have_ordered_depth_even_outside_the_camera_interval :: proc(t: ^testing.T) {
	maps: [SHADOW_SUN_LEVELS]Gpu_Shadow_Map
	for z in ([]f32{-100, -5, 0, 5, 100}) {
		n := shadow_sun_levels(maps[:], {0,0,1}, {}, {}, 10, 0, {-1,-1,z}, {1,1,z+1}, true, 4, 3)
		for m in maps[:n] {testing.expect(t, m.near < m.far && m.near >= -10 && m.far <= 10)}
	}
}

@(test)
a_raster_round_holds_its_share_of_the_whole_draw :: proc(t: ^testing.T) {
	for c in ([]struct {need, share: u32}{
		{0, 0}, {1, 1}, {3, 1}, {4, 2}, {12_000_000, 4_000_000}, {max(u32), CULL_MARK_MAX},
	}) {
		testing.expect_value(t, raster_round_share(c.need), c.share)
	}
}
