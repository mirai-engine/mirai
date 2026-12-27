package cloth

import "core:math"
import "core:math/linalg"
import "core:testing"
import "mirai:asset"
import mm "mirai:std/math"

// A sheet of a square `size` metres wide of cells x cells, hung by the red of its top row, whose upper
// half follows joint 1.
@(private = "file")
hung_sheet :: proc(cells: int, size: f32) -> (positions: [dynamic][3]f32, colors, indices: [dynamic]u32, skin: []asset.Skin_Vertex) {
	positions = make([dynamic][3]f32, context.temp_allocator)
	colors, indices = make([dynamic]u32, context.temp_allocator), make([dynamic]u32, context.temp_allocator)
	influences := make([dynamic]asset.Skin_Vertex, context.temp_allocator)
	side := u32(cells + 1)
	for r in 0 ..= cells {
		for c in 0 ..= cells {
			append(&positions, [3]f32{f32(c) / f32(cells) - 0.5, 0.5 - f32(r) / f32(cells), 0} * size)
			append(&colors, 0xffffff00 if r == 0 else 0xffffffff)
			influence: asset.Skin_Vertex
			influence.joints[0], influence.weights[0] = 1 if 2 * r < cells else 0, 255
			append(&influences, influence)
		}
	}
	for r in 0 ..< u32(cells) {
		for c in 0 ..< u32(cells) {
			i := r * side + c
			append(&indices, i, i + side, i + 1, i + 1, i + side, i + side + 1)
		}
	}
	return positions, colors, indices, influences[:]
}

// A mesh with more triangles than a cloth has room for is simulated as a proxy of itself, whatever its
// size: within the budget, with its surface, the vertices that hang it and their skin, and every vertex of
// the mesh bound to it where it was. One with fewer is simulated as it is.
@(test)
a_mesh_too_fine_to_simulate_is_a_proxy_of_itself :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for c in ([?]struct {cells: int, size: f32, painted, derived: bool}{{45, 1, true, false}, {46, 1, true, true}, {100, 1, true, true}, {100, 0.2, true, true}, {100, 12, true, true}, {100, 1, false, true}}) {
		positions, colors, indices, skin := hung_sheet(c.cells, c.size)
		if !c.painted {clear(&colors)}
		mesh := make([][3]f32, len(positions), context.temp_allocator)
		copy(mesh, positions[:])
		before := len(indices)
		derived := cloth_own_proxy(&positions, &colors, &indices, &skin)
		if !testing.expectf(t, derived == c.derived, "%v: %d triangles", c, before / 3) {continue}
		if !derived {
			testing.expect(t, len(indices) == before && len(positions) == len(mesh))
			continue
		}
		triangles := len(indices) / 3
		testing.expectf(t, triangles <= PROXY_TRIANGLES + 1 && triangles > PROXY_TRIANGLES * 6 / 10, "%v: %d triangles", c, triangles)
		testing.expect(t, len(skin) == len(positions) && len(colors) == (len(positions) if c.painted else 0))
		area: f32
		for i := 0; i < len(indices); i += 3 {
			p := positions[indices[i]]
			area += 0.5 * linalg.length(linalg.cross(positions[indices[i + 1]] - p, positions[indices[i + 2]] - p))
		}
		testing.expectf(t, abs(area / (c.size * c.size) - 1) < 0.02, "%v: its area is %v", c, area)
		for p, i in positions {
			if c.painted {testing.expect_value(t, colors[i], 0xffffff00 if p.y > 0.4999 * c.size else 0xffffffff)}
			testing.expect(t, skin[i].joints[0] == (1 if p.y > 1e-4 * c.size else 0))
		}
		maps, _ := cloth_compute_maps(positions[:], colors[:], .Vertex_Colors if c.painted else .Auto_Top, {0, 1, 0}, 0.02, context.temp_allocator)
		topo, made := cloth_build_topology({positions = positions[:], indices = indices[:], maps = maps, skin = skin}, context.allocator)
		if !testing.expect(t, made && topo.free_count > 0) {continue}
		defer cloth_topology_destroy(&topo)
		testing.expect(t, int(topo.free_count) < len(topo.rest), "nothing hangs it")
		binds, bound := cloth_bind_proxy(&topo, mesh, 0, context.allocator)
		defer delete(binds)
		testing.expect(t, bound && len(binds) == len(mesh))
	}
}

// The edge a surface is divided by: as many triangles as the budget, within what a proxy takes.
@(test)
the_edge_of_a_proxy_follows_its_surface :: proc(t: ^testing.T) {
	for c in ([?][2]f32{{1, 0.0336}, {4, 0.0672}, {1e-9, PROXY_EDGE_MIN}, {1e9, PROXY_EDGE_MAX}}) {
		testing.expectf(t, abs(proxy_edge_of(c[0]) - c[1]) < 0.01 * c[1], "%v m2: %v", c[0], proxy_edge_of(c[0]))
	}
}

// A cloth meets the colliders it lists, even none, and else the bodies of the bones its mesh follows, where
// they are and as large as they are in the world, whatever the units of the bones.
@(test)
a_cloth_that_lists_no_colliders_meets_the_bodies_of_its_bones :: proc(t: ^testing.T) {
	turn := mm.quat_axis_angle({0, 0, 1}, math.PI / 2)
	place :: proc(scale: f32, turn: mm.Quat) -> mm.Mat4 {return mm.transform_matrix({{0, 1, 0}, turn, scale})}
	bodies: Cloth_Body_Colliders
	thigh := Cloth_Body_Collider{bone = 7, anchor = {0, 0.5, 0}, point_a = {0, -0.2, 0}, point_b = {0, 0.2, 0}, radius = 0.1, friction = 0.5, kind = .Capsule}
	cloth_body_add(&bodies, thigh)
	cloth_body_add(&bodies, {bone = 3, radius = 0.12, kind = .Sphere})
	cloth_body_add(&bodies, {bone = 99, radius = 1, kind = .Sphere})
	nodes := [2]u32{3, 7}
	rows: [CLOTH_COLLIDERS_MAX]Gpu_Cloth_Collider
	for scale in ([?]f32{1, 0.01, 100}) {
		in_units := bodies
		in_units.items[0].anchor /= scale
		binds := [2]mm.Mat4{mm.MAT4_IDENTITY, place(scale, turn)}
		count := cloth_colliders_rows(nil, &in_units, nodes[:], binds[:], &rows)
		if !testing.expectf(t, count == 2, "at %v: %d", scale, count) {return}
		// +Y of the bone is -X of the mesh, a metre up.
		testing.expectf(t, rows[0].bone == 1 && rows[0].kind == 1 && rows[0].radius == 0.1 && rows[0].friction == 0.5, "at %v: %v", scale, rows[0])
		testing.expectf(t, linalg.distance(rows[0].point_a, [3]f32{-0.3, 1, 0}) < 1e-4 && linalg.distance(rows[0].point_b, [3]f32{-0.7, 1, 0}) < 1e-4, "at %v: from %v to %v", scale, rows[0].point_a, rows[0].point_b)
		testing.expect(t, rows[1].bone == 0 && rows[1].kind == 0 && rows[1].point_a == {})
	}
	binds := [2]mm.Mat4{mm.MAT4_IDENTITY, mm.MAT4_IDENTITY}
	listed := Cloth_Colliders{count = 1}
	listed.items[0] = {radius = 0.7, bone = -1}
	testing.expect(t, cloth_colliders_rows(listed, &bodies, nodes[:], binds[:], &rows) == 1 && rows[0].radius == 0.7, "those it lists win")
	testing.expect_value(t, cloth_colliders_rows(Cloth_Colliders{}, &bodies, nodes[:], binds[:], &rows), 0)
	testing.expect_value(t, cloth_colliders_rows(nil, nil, nodes[:], binds[:], &rows), 0)
	// Past the room, the smallest go.
	full: Cloth_Body_Colliders
	for i in 0 ..< CLOTH_COLLIDERS_MAX + 4 {cloth_body_add(&full, {bone = u32(i), radius = 0.01 * f32(i + 1), kind = .Sphere})}
	testing.expect_value(t, full.count, CLOTH_COLLIDERS_MAX)
	for item in full.items {testing.expect(t, item.bone >= 4)}
}
