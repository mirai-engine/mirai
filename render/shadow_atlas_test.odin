package mirai_render

import "base:intrinsics"
import "core:math"
import "core:math/linalg"
import "core:testing"
import "mirai:render/abi"

// The levels of the sun, as the frame plans them around an eye.
@(private = "file")
levels_around :: proc(toward, eye, origin: Vec3, far: f32 = 0, distance: f32 = 0) -> (maps: [SHADOW_SUN_LEVELS]Gpu_Shadow_Map, levels: int) {
	levels = shadow_sun_levels(maps[:], toward, eye, origin, far, distance, {-4000, -50, -4000}, {4000, 300, 4000}, true)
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
			testing.expectf(t, m.kind == SHADOW_MAP_ORTHOGRAPHIC && m.rect.z == abi.SHADOW_SUN_SIDE && m.rect.x + m.rect.z <= abi.SHADOW_ATLAS && m.rect.y + m.rect.z <= abi.SHADOW_SUN_HEIGHT, "%s, level %d: its square of the atlas %v", c.name, k, m.rect)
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
	count := shadow_sun_levels(near[:], toward, {0, 2, 0}, {}, 3000, 0, {-20, 0, -20}, {20, 6, 20}, true)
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

// The tiles of a light take the first free square of cells of their size,
// all the faces or none, and give them back whole; lights that ask for more
// than the cells hold get none, and those that hold tiles keep theirs.
@(test)
the_tiles_of_the_lights_take_their_cells_whole_and_give_them_back :: proc(t: ^testing.T) {
	cells: [abi.SHADOW_TILE_ROWS]u32
	lights: [8]Shadow_Light
	cube := u32(1) << SHADOW_LIGHT_MAPS - 1
	used :: proc(cells: [abi.SHADOW_TILE_ROWS]u32) -> (count: int) {
		for row in cells {count += int(intrinsics.count_ones(row))}
		return
	}
	all := int(abi.SHADOW_TILE_ROWS * abi.SHADOW_TILE_COLUMNS)
	// Cubes of 4 cells a side, 96 cells each: as many as fit, then no more.
	fitted := 0
	for &l in lights {
		if shadow_cells_fit(&cells, &l, cube, 2) {fitted += 1}
	}
	testing.expectf(t, fitted == all / 96 && used(cells) == fitted * 96, "%d cubes of 96 cells in %d: %d cells taken", fitted, all, used(cells))
	left := lights[fitted]
	testing.expectf(t, left.faces == 0 && !shadow_cells_fit(&cells, &lights[fitted], cube, 2), "one more finds no room and takes no cell: %v", left)
	// A smaller one fits in what is left, and no tile lies over another.
	testing.expect(t, shadow_cells_fit(&cells, &lights[fitted], cube, 0), "six single cells fit in the rest")
	testing.expect_value(t, used(cells), fitted * 96 + 6)
	seen: [abi.SHADOW_TILE_ROWS]u32
	for l in lights[:fitted + 1] {
		side := u32(1) << l.step
		for at, face in l.cells {
			if l.faces & (1 << u32(face)) == 0 {continue}
			testing.expectf(t, u32(at.x) % side == 0 && u32(at.y) % side == 0 && u32(at.x) + side <= abi.SHADOW_TILE_COLUMNS && u32(at.y) + side <= abi.SHADOW_TILE_ROWS, "a tile of %d cells at %v", side, at)
			for row in u32(at.y) ..< u32(at.y) + side {
				mask := (u32(1) << side - 1) << u32(at.x)
				testing.expectf(t, seen[row] & mask == 0, "two tiles share cells of row %d", row)
				seen[row] |= mask
			}
		}
	}
	testing.expect_value(t, seen, cells)
	// A cone takes one tile, where a tile of a cube was; given back, every cell is free again.
	shadow_cells_give(&cells, &lights[0])
	cone: Shadow_Light
	testing.expect(t, shadow_cells_fit(&cells, &cone, 1 << SHADOW_SPOT_FACE, 2), "a cone fits where a face of a cube was")
	testing.expect_value(t, cone.cells[0], [2]u8{0, 0})
	testing.expect_value(t, used(cells), (fitted - 1) * 96 + 6 + 16)
	shadow_cells_give(&cells, &cone)
	for &l in lights {if l.faces != 0 {shadow_cells_give(&cells, &l)}}
	testing.expect_value(t, used(cells), 0)
}

// The step of the tiles of a light follows the pixels its sphere spans, and
// one that holds a step keeps it while they stay within its slack: an eye
// that steps to and fro across the pixels of a step draws no tile again.
@(test)
the_step_of_a_tile_changes_only_past_its_slack :: proc(t: ^testing.T) {
	most := abi.SHADOW_TILE_STEPS - 1
	// The pixels a step of tiles is asked for up to.
	top :: proc(step: int) -> f32 {return f32(abi.SHADOW_TILE) * f32(u32(1) << u32(step)) / SHADOW_TILE_PIXELS}
	cases := []struct {
		name:   string,
		pixels: f32,
		held:   int,
		step:   int,
	}{
		{"a new light, small", 0.5 * top(0), -1, 0},
		{"a new light, just past the first step", 1.05 * top(0), -1, 1},
		{"a new light that fills the view", 100 * top(most), -1, most},
		{"held, a little past its step", 1.05 * top(1), 1, 1},
		{"held, past its slack", 1.3 * top(1), 1, 2},
		{"held, a little under its step", 0.95 * top(0), 1, 1},
		{"held, under its slack", 0.7 * top(0), 1, 0},
		{"held, far under", 0.1 * top(0), 3, 0},
	}
	for c in cases {
		testing.expectf(t, shadow_tile_step(c.pixels, c.held, most) == c.step, "%s: step %d, not %d", c.name, shadow_tile_step(c.pixels, c.held, most), c.step)
	}
	// To and fro across the border of a step, within the slack: the step it held.
	held := shadow_tile_step(0.98 * top(1), -1, most)
	for k in 0 ..< 16 {
		held = shadow_tile_step((1.1 if k % 2 == 0 else 0.9) * top(1), held, most)
		testing.expectf(t, held == 1, "step %d of the eye: the tile took step %d", k, held)
	}
}

// A light gives a map for each face of the cube around it that it lights
// through, each an ordinary view from its place, or one along its cone.
@(test)
a_light_takes_a_map_for_each_face_it_lights_through :: proc(t: ^testing.T) {
	point := Gpu_Light{position_range = {1, 2, 3, 10}, direction_cone = {0, -1, 0, -2}, size = {0.05, 0, 0, 0}}
	narrow, wide := point, point
	narrow.direction_cone.w = math.cos(f32(0.5))
	wide.direction_cone.w = math.cos(f32(1.3))
	cases := []struct {
		name:  string,
		light: Gpu_Light,
		faces: u32,
	}{
		{"a point", point, 1 << SHADOW_LIGHT_MAPS - 1},
		{"a narrow spot", narrow, 1 << SHADOW_SPOT_FACE},
		// Down: every face but the one up.
		{"a wide spot", wide, (1 << SHADOW_LIGHT_MAPS - 1) &~ (1 << 2)},
	}
	for c in cases {
		maps, faces := shadow_light_maps(c.light)
		testing.expectf(t, faces == c.faces, "%s: faces %b, not %b", c.name, faces, c.faces)
		for m, face in maps {
			held := faces & (1 << u32(face)) != 0 || face == 0 && faces & (1 << SHADOW_SPOT_FACE) != 0
			if !held {continue}
			testing.expectf(t, m.origin == c.light.position_range.xyz && m.far == 10 && m.kind == 0 && m.near > 0, "%s, face %d: %v", c.name, face, m)
			testing.expectf(t, abs(linalg.dot(m.right, m.up)) < 1e-5 && abs(linalg.dot(m.right, m.forward)) < 1e-5 && abs(linalg.length(linalg.cross(m.right, m.up) - m.forward)) < 1e-4 || abs(linalg.length(linalg.cross(m.up, m.right) - m.forward)) < 1e-4, "%s, face %d: its axes %v %v %v", c.name, face, m.right, m.up, m.forward)
			testing.expectf(t, m.span.x < 0 && m.span.y < 0 && m.span.z == -m.span.x && m.span.w == -m.span.y, "%s, face %d: its span %v", c.name, face, m.span)
		}
	}
}


// A coarser sun cascade ignores casters whose orthographic light-space footprint
// lies strictly inside the finer cascade (inset by the edge blend margin), and
// still dirties for casters straddling the border or lying in the outer ring.
@(test)
a_sun_level_skips_casters_inside_its_finer_level :: proc(t: ^testing.T) {
	inner := Gpu_Shadow_Map{right = {1, 0, 0}, up = {0, 0, 1}, forward = {0, -1, 0}, near = -100, far = 100, span = {-16, -16, 16, 16}}
	outer := Gpu_Shadow_Map{right = {1, 0, 0}, up = {0, 0, 1}, forward = {0, -1, 0}, near = -100, far = 100, span = {-32, -32, 32, 32}}
	cases := []struct {
		name:      string,
		low, high: Vec3,
		has_inner: bool,
		want:      bool,
	}{
		{"small caster at center hits cascade 0", {-1, 0, -1}, {1, 2, 1}, false, true},
		{"small caster at center skipped by cascade 1", {-1, 0, -1}, {1, 2, 1}, true, false},
		{"caster straddling cascade 0 border hits cascade 1", {14, 0, -1}, {18, 2, 1}, true, true},
		{"caster in outer ring hits cascade 1", {20, 0, 20}, {24, 5, 24}, true, true},
		{"caster outside cascade 1 skipped", {40, 0, 40}, {44, 5, 44}, true, false},
		{"caster past far plane skipped", {20, -120, 20}, {24, -110, 24}, true, false},
	}
	for c in cases {
		got := shadow_sun_box_hits(outer if c.has_inner else inner, c.low, c.high, inner, c.has_inner)
		testing.expectf(t, got == c.want, "%s: got %v, want %v", c.name, got, c.want)
	}
}
