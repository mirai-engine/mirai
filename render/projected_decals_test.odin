package mirai_render

import "core:math/linalg"
import "core:testing"
import "mirai:asset"
import "mirai:render/abi"
import mm "mirai:std/math"

@(private = "file")
projected_placed :: proc(position, scale: Vec3, turn := linalg.QUATERNIONF32_IDENTITY) -> Mat4 {
	return mm.transform_matrix({position = position, rotation = turn, scale = scale})
}

// The rows of a box undo its transform wherever it is, relative to the origin; one without volume has none.
@(test)
projected_box_undoes_its_transform_from_the_origin :: proc(t: ^testing.T) {
	origin := Vec3{-19456, 0, 15360}
	m := projected_placed({-20000.25, 12, 15000.5}, {2, -1, 3}, linalg.quaternion_angle_axis(f32(0.6), linalg.normalize(Vec3{1, 2, 3})))
	rows, center, axes, ok := projected_placement(m, origin)
	testing.expect(t, ok && center == Vec3{-544.25, 12, -359.5})
	for local in ([]Vec3{{0, 0, 0}, {0.5, -0.5, 0.25}, {-0.5, 0.5, 0.5}}) {
		at := center + axes[0] * local.x + axes[1] * local.y + axes[2] * local.z
		got := Vec3{linalg.dot(rows[0].xyz, at) + rows[0].w, linalg.dot(rows[1].xyz, at) + rows[1].w, linalg.dot(rows[2].xyz, at) + rows[2].w}
		testing.expectf(t, linalg.length(got - local) < 1e-3, "%v came back as %v", local, got)
	}
	nan := transmute(f32)u32(0x7fc00000)
	for bad in ([]Mat4{projected_placed({}, {1, 0, 1}), projected_placed({nan, 0, 0}, 1), projected_placed({}, {1, nan, 1})}) {
		_, _, _, made := projected_placement(bad, {})
		testing.expect(t, !made)
	}
}

// A view keeps the decals its frustum meets, over the tiles they cover and no less.
@(test)
projected_decals_of_a_view_are_those_in_its_frustum :: proc(t: ^testing.T) {
	Case :: struct {name: string, position, scale: Vec3, seen: bool, low, high: [2]u32}
	camera := Camera{position = {0, 0, 5}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 90, near = 0.1, far = 100}
	view, proj, _ := camera_matrices(camera, 2)
	eye_view := matrix_from_eye(view)
	view_proj := proj * eye_view
	frustum := frustum_from_eye(view_proj, camera.position)
	pixels := [2]u32{640, 320}
	for c in ([]Case{
		{"ahead", {0, 0, 0}, {1, 1, 0.1}, true, {18, 8}, {22, 12}},
		{"behind the eye", {0, 0, 12}, {1, 1, 1}, false, {}, {}},
		{"past the right side", {14, 0, 0}, {1, 1, 1}, false, {}, {}},
		{"past the far plane", {0, 0, -200}, {1, 1, 1}, false, {}, {}},
		{"across the right side", {10, 0, 0}, {2, 1, 0.1}, true, {37, 8}, {40, 12}},
		{"around the eye", {0, 0, 5}, {4, 4, 4}, true, {0, 0}, {40, 20}},
	}) {
		_, center, axes, ok := projected_placement(projected_placed(c.position, c.scale), {})
		testing.expect(t, ok)
		testing.expectf(t, projected_in_frustum(frustum, center, axes) == c.seen, "%s: seen is not %v", c.name, c.seen)
		if !c.seen {continue}
		low, high := projected_tiles(view_proj, camera.position, center, axes, pixels)
		testing.expectf(t, low == c.low && high == c.high, "%s: tiles %v to %v, not %v to %v", c.name, low, high, c.low, c.high)
	}
}

// The words of a view hold its rows, its tiles and every list at its longest,
// and stay as many while a camera moves a little.
@(test)
projected_words_hold_the_longest_lists :: proc(t: ^testing.T) {
	v := Projected_View{count = 3, size = {10, 5}, entries = 90}
	words := projected_words(&v, 1000)
	need := u64(3 * abi.PROJECTED_DECAL_WORDS + 1 + 50 + 90 + 50)
	testing.expectf(t, words >= need && v.first == 1000 && u64(v.end) == 1000 + words, "%d words for %d", words, need)
	testing.expect_value(t, projected_lists(&v), u32(1000 + 3 * abi.PROJECTED_DECAL_WORDS + 1))
	moved := v
	moved.entries += 4
	testing.expect_value(t, projected_words(&moved, 1000), words)
	none: Projected_View
	testing.expect_value(t, projected_words(&none, 1000), u64(0))
	// The mask of a tile gives 32 decals to each of its 64 threads.
	testing.expect_value(t, abi.PROJECTED_DECALS_MAX, 64 * 32)
	testing.expect(t, asset.DECAL_WRITES_ALL <= transmute(asset.Decal_Writes)u8(255))
}
