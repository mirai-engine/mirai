package cloth

import "core:math"
import "core:math/linalg"
import "mirai:asset"
import "mirai:std/base"
import "mirai:std/geom"
import mm "mirai:std/math"

// The simulation mesh of a cloth made of the mesh an entity draws: the outer sheet alone of a mesh
// that is a thin shell with two sides, in triangles of the edge length asked for. Its vertices
// are vertices of the mesh, so each keeps the place, the maps of its color and the influences of
// the skin it had.

PROXY_EDGE_MIN :: f32(0.002)          // metres
PROXY_EDGE_MAX :: f32(10)             // metres
PROXY_TRIANGLES :: CLOTH_MAX_TRIS / CLOTH_CAPACITY // of a proxy whose edge length nobody gives: the share of a cloth in the pools of a world
CLOTH_OWN_TRIANGLES :: 2 * PROXY_TRIANGLES // a mesh with more is simulated as a proxy of itself, unless its Cloth names one
PROXY_WELD :: f32(5e-5)               // metres: vertices closer than this are one
SHEET_MAX_THICKNESS :: f32(0.025)     // metres between the two sides of a thin shell
SHEET_OPPOSING_DOT :: f32(-0.5)       // the normals of two sides are more than 120 degrees apart
SHEET_SMOOTH_DOT :: f32(0.7)          // triangles of one side fold by less than about 45 degrees (stops at beveled rims)
SHEET_MIN_PAIRED :: f32(0.45)         // share of the area of the mesh that has another side
SHEET_MAX_ASPECT :: f32(0.15)         // thickness over the extent of the mesh
SHEET_MAX_CONFLICT :: f32(0.15)       // opposite-pair conflict share above which the mesh is a tube/solid, not two sheets

Proxy_Source :: struct {
	vertices: []asset.Vertex,      // of the finest level of the mesh
	skin:     []asset.Skin_Vertex, // empty, or one per vertex
	indices:  []u32,
}

// In the temporary allocator.
Proxy_Mesh :: struct {
	vertices:    []asset.Vertex,
	skin:        []asset.Skin_Vertex, // empty, or one per vertex
	indices:     []u32,
	sheet:       bool, // the mesh is a thin shell with two sides, and this is its outer one
	edge_length: f32,  // metres: the mean of the edges of its triangles
}

Proxy_Error :: enum u8 {
	None,
	Invalid_Mesh,    // no triangle with area, an index outside the vertices or a vertex that is not a number
	Invalid_Length,  // the edge length is neither 0 nor from PROXY_EDGE_MIN to PROXY_EDGE_MAX
	Out_Of_Memory,
}

@(private)
Sheet_Tri :: struct {
	corners:    [3]u32,
	normal:     [3]f32,
	centroid:   [3]f32,
	area:       f32,
	bmin, bmax: [3]f32,
}

// Sets of triangles with a side each: two triangles are joined on the same side or on opposite
// ones, and joining two that are already the other way round fails.
@(private)
Sides :: struct {
	parent: []u32,
	flip:   []bool, // whether a triangle is on the other side from its parent
}

@(private)
sides_find :: proc(s: ^Sides, t: u32) -> (root: u32, flipped: bool) {
	root = t
	for s.parent[root] != root {
		flipped ~= s.flip[root]
		root = s.parent[root]
	}
	at, side := t, flipped
	for s.parent[at] != at {
		next, next_side := s.parent[at], side ~ s.flip[at]
		s.parent[at], s.flip[at] = root, side
		at, side = next, next_side
	}
	return
}

@(private)
sides_join :: proc(s: ^Sides, a, b: u32, opposite: bool) -> bool {
	ra, fa := sides_find(s, a)
	rb, fb := sides_find(s, b)
	if ra == rb {return (fa ~ fb) == opposite}
	s.parent[rb] = ra
	s.flip[rb] = fa ~ fb ~ opposite
	return true
}

// Which triangles of a mesh are its outer sheet, when it is a thin shell with two sides: most of
// its area has triangles back to back within SHEET_MAX_THICKNESS, and every one of them is on one
// side or the other with its neighbours and against the one behind it. A sheet with one side, a
// solid and a tube thinner than that thickness are no shell. The outer side is the one that faces
// away from the middle of the mesh; of a flat one, the one that faces +Z, then +Y, then +X.
// Triangles with nothing behind them stay with the outer sheet where they go on from it, so the
// rim of the shell and what hangs from its other side leave with the inner one.
@(private)
outer_sheet :: proc(positions: [][3]f32, tris: []Sheet_Tri, keep: []bool) -> bool {
	count := len(tris)
	if count < 2 {return false}
	gmin, gmax := tris[0].bmin, tris[0].bmax
	total: f32
	for t in tris {
		gmin, gmax = linalg.min(gmin, t.bmin), linalg.max(gmax, t.bmax)
		total += t.area
	}
	span := gmax - gmin
	extent := max(span.x, span.y, span.z)
	if !(extent > 1e-3) || !(total > 1e-8) {return false}

	// A grid of the triangles by their bounds, of cells no smaller than the thickness or a triangle.
	cell := max(SHEET_MAX_THICKNESS, 2 * math.sqrt(total / f32(count)), extent / 64)
	dims: [3]int
	for a in 0 ..< 3 {dims[a] = clamp(int(span[a] / cell) + 1, 1, 64)}
	cell_of :: proc(p, gmin: [3]f32, cell: f32, dims: [3]int) -> (at: [3]int) {
		for a in 0 ..< 3 {at[a] = clamp(int((p[a] - gmin[a]) / cell), 0, dims[a] - 1)}
		return
	}
	heads := make([]u32, dims.x * dims.y * dims.z, context.temp_allocator)
	for &h in heads {h = max(u32)}
	Node :: struct {tri, next: u32}
	nodes := make([dynamic]Node, 0, count * 2, context.temp_allocator)
	for t, ti in tris {
		lo, hi := cell_of(t.bmin, gmin, cell, dims), cell_of(t.bmax, gmin, cell, dims)
		for z in lo.z ..= hi.z {for y in lo.y ..= hi.y {for x in lo.x ..= hi.x {
			at := (z * dims.y + y) * dims.x + x
			append(&nodes, Node{u32(ti), heads[at]})
			heads[at] = u32(len(nodes) - 1)
		}}}
	}

	// The triangle behind each one: the nearest that faces the other way, each behind the other.
	behind := make([]u32, count, context.temp_allocator)
	seen := make([]u32, count, context.temp_allocator)
	paired_area, thickness: f32
	middle: [3]f32
	for t, ti in tris {
		behind[ti] = max(u32)
		best := SHEET_MAX_THICKNESS * SHEET_MAX_THICKNESS
		lo, hi := cell_of(t.centroid - SHEET_MAX_THICKNESS, gmin, cell, dims), cell_of(t.centroid + SHEET_MAX_THICKNESS, gmin, cell, dims)
		for z in lo.z ..= hi.z {for y in lo.y ..= hi.y {for x in lo.x ..= hi.x {
			for node := heads[(z * dims.y + y) * dims.x + x]; node != max(u32); node = nodes[node].next {
				other := nodes[node].tri
				if int(other) == ti || seen[other] == u32(ti + 1) {continue}
				seen[other] = u32(ti + 1)
				o := tris[other]
				if linalg.dot(t.normal, o.normal) >= SHEET_OPPOSING_DOT {continue}
				nearest, _, _ := closest_point_on_triangle(t.centroid, positions[o.corners[0]], positions[o.corners[1]], positions[o.corners[2]])
				delta := nearest - t.centroid
				d2 := linalg.dot(delta, delta)
				if d2 > best {continue}
				if d2 > 1e-10 {
					dist := math.sqrt(d2)
					if linalg.dot(delta, t.normal) > -0.5 * dist || linalg.dot(delta, o.normal) < 0.5 * dist {continue}
				}
				best = d2
				behind[ti] = other
			}
		}}}
		if behind[ti] != max(u32) {
			paired_area += t.area
			thickness += t.area * math.sqrt(best)
			middle += t.centroid * t.area
		}
	}
	if paired_area < total * SHEET_MIN_PAIRED || thickness / paired_area > extent * SHEET_MAX_ASPECT {return false}
	middle /= paired_area

	// The triangles on each edge.
	Edge :: [2]u32
	edge_head := make(map[Edge]u32, count * 2, context.temp_allocator)
	edge_next := make([]u32, count * 3, context.temp_allocator)
	for t, ti in tris {
		for k in 0 ..< 3 {
			a, b := t.corners[k], t.corners[(k + 1) % 3]
			key := Edge{min(a, b), max(a, b)}
			at := u32(ti * 3 + k)
			head, found := edge_head[key]
			edge_next[at] = head if found else max(u32)
			edge_head[key] = at
		}
	}

	// Pass 1: join smoothly connected paired triangles on the same sheet first (strict angle
	// stops before rounded/beveled rims wrap onto the opposite side).
	sides := Sides{make([]u32, count, context.temp_allocator), make([]bool, count, context.temp_allocator)}
	for &p, i in sides.parent {p = u32(i)}
	for t, ti in tris {
		if behind[ti] == max(u32) {continue}
		for k in 0 ..< 3 {
			a, b := t.corners[k], t.corners[(k + 1) % 3]
			for at := edge_head[Edge{min(a, b), max(a, b)}]; at != max(u32); at = edge_next[at] {
				other := at / 3
				if int(other) <= ti || behind[other] == max(u32) || linalg.dot(t.normal, tris[other].normal) <= SHEET_SMOOTH_DOT {continue}
				sides_join(&sides, u32(ti), other, false)
			}
		}
	}
	// Pass 2: join opposing faces across the shell thickness. A thin tube or solid wraps one
	// smooth component all the way around, so almost every opposite join conflicts; a real thin
	// shell with minor pinched seams has almost zero conflicts.
	opp_total, opp_conflicts: f32
	for t, ti in tris {
		if behind[ti] == max(u32) {continue}
		opp_total += t.area
		if !sides_join(&sides, u32(ti), behind[ti], true) {
			opp_conflicts += t.area
		}
	}
	if opp_total <= 0 || opp_conflicts > opp_total * SHEET_MAX_CONFLICT {return false}

	// Of the two sides of each set, the outer one.
	Side :: struct {area, outward: f32, normal: [3]f32}
	measured := make([][2]Side, count, context.temp_allocator)
	for t, ti in tris {
		if behind[ti] == max(u32) {continue}
		root, flipped := sides_find(&sides, u32(ti))
		side := &measured[root][int(flipped)]
		side.area += t.area
		side.outward += t.area * linalg.dot(t.centroid - middle, t.normal)
		side.normal += t.normal * t.area
	}
	outer := make([]bool, count, context.temp_allocator) // of a root: its outer side is the flipped one
	for &pair, root in measured {
		whole := pair[0].area + pair[1].area
		if !(whole > 0) {continue}
		switch {
		case abs(pair[0].outward - pair[1].outward) > whole * 1e-3:
			outer[root] = pair[1].outward > pair[0].outward
		case abs(pair[0].area - pair[1].area) > whole * 1e-4:
			outer[root] = pair[1].area > pair[0].area
		case:
			facing := pair[1].normal - pair[0].normal
			outer[root] = facing.z > 0 if abs(facing.z) > whole * 1e-4 else (facing.y > 0 if abs(facing.y) > whole * 1e-4 else facing.x > 0)
		}
	}

	// The outer sheet, and what goes on from it with nothing behind and no vertex of the inner one.
	inner_vertex := make([]bool, len(positions), context.temp_allocator)
	outer_vertex := make([]bool, len(positions), context.temp_allocator)
	queue := make([dynamic]u32, 0, count, context.temp_allocator)
	outer_area, inner_area: f32
	for t, ti in tris {
		keep[ti] = false
		if behind[ti] == max(u32) {continue}
		root, flipped := sides_find(&sides, u32(ti))
		if flipped == outer[root] {
			keep[ti] = true
			outer_area += t.area
			for corner in t.corners {outer_vertex[corner] = true}
			append(&queue, u32(ti))
		} else {
			inner_area += t.area
			for corner in t.corners {inner_vertex[corner] = true}
		}
	}
	if outer_area < total * 0.2 || inner_area < total * 0.2 {return false}
	for head := 0; head < len(queue); head += 1 {
		t := tris[queue[head]]
		for k in 0 ..< 3 {
			a, b := t.corners[k], t.corners[(k + 1) % 3]
			for at := edge_head[Edge{min(a, b), max(a, b)}]; at != max(u32); at = edge_next[at] {
				other := at / 3
				o := tris[other]
				if keep[other] || behind[other] != max(u32) || linalg.dot(t.normal, o.normal) <= SHEET_SMOOTH_DOT {continue}
				inside := false
				for corner in o.corners {inside ||= inner_vertex[corner] && !outer_vertex[corner]}
				if inside {continue}
				keep[other] = true
				for corner in o.corners {outer_vertex[corner] = true}
				append(&queue, other)
			}
		}
	}
	return true
}

// The side of the triangles PROXY_TRIANGLES of which cover an area, within what a proxy takes.
proxy_edge_of :: proc "contextless" (area: f32) -> f32 {
	return clamp(math.sqrt(area / (math.SQRT_THREE / 4 * PROXY_TRIANGLES)), PROXY_EDGE_MIN, PROXY_EDGE_MAX)
}

// The proxy of a mesh in triangles of about edge_length, or at 0 of proxy_edge_of its surface: see
// Proxy_Mesh.
proxy_build :: proc(source: Proxy_Source, edge_length: f32) -> (mesh: Proxy_Mesh, error: Proxy_Error) {
	scratch := context.temp_allocator
	count := len(source.vertices)
	edge_length := edge_length
	if edge_length != 0 && !(edge_length >= PROXY_EDGE_MIN && edge_length <= PROXY_EDGE_MAX) {return {}, .Invalid_Length}
	if count == 0 || len(source.indices) < 3 || len(source.indices) % 3 != 0 || (len(source.skin) != 0 && len(source.skin) != count) {return {}, .Invalid_Mesh}

	// One vertex per place: the first there, with the least of each map of those it stands for,
	// so a pinned one stays pinned.
	positions, p_err := make([][3]f32, count, scratch)
	welds, w_err := make([]u32, count, scratch)
	colors, c_err := make([]u32, count, scratch)
	if p_err != nil || w_err != nil || c_err != nil {return {}, .Out_Of_Memory}
	for v, i in source.vertices {
		if !(abs(v.position.x) <= max(f32) && abs(v.position.y) <= max(f32) && abs(v.position.z) <= max(f32)) {return {}, .Invalid_Mesh}
		positions[i] = v.position
		colors[i] = v.color
	}
	if geom.positions_weld(positions, PROXY_WELD, welds) == 0 {return {}, .Out_Of_Memory}
	for first, i in welds {
		merged: u32
		for shift := u32(0); shift < 32; shift += 8 {
			merged |= min(colors[first] >> shift & 0xff, source.vertices[i].color >> shift & 0xff) << shift
		}
		colors[first] = merged
	}

	tris, t_err := make([dynamic]Sheet_Tri, 0, len(source.indices) / 3, scratch)
	if t_err != nil {return {}, .Out_Of_Memory}
	for t := 0; t + 2 < len(source.indices); t += 3 {
		i0, i1, i2 := source.indices[t], source.indices[t + 1], source.indices[t + 2]
		if int(i0) >= count || int(i1) >= count || int(i2) >= count {return {}, .Invalid_Mesh}
		corners := [3]u32{welds[i0], welds[i1], welds[i2]}
		a, b, c := positions[corners[0]], positions[corners[1]], positions[corners[2]]
		face := linalg.cross(b - a, c - a)
		twice := linalg.length(face)
		if corners[0] == corners[1] || corners[1] == corners[2] || corners[2] == corners[0] || !(twice > 1e-12 && twice <= max(f32)) {continue}
		append(&tris, Sheet_Tri{corners = corners, normal = face / twice, centroid = (a + b + c) / 3, area = 0.5 * twice, bmin = linalg.min(a, b, c), bmax = linalg.max(a, b, c)})
	}
	if len(tris) == 0 {return {}, .Invalid_Mesh}

	keep, k_err := make([]bool, len(tris), scratch)
	if k_err != nil {return {}, .Out_Of_Memory}
	mesh.sheet = outer_sheet(positions, tris[:], keep)
	indices, i_err := make([dynamic]u32, 0, len(tris) * 3, scratch)
	if i_err != nil {return {}, .Out_Of_Memory}
	area: f32
	for t, ti in tris {
		if mesh.sheet && !keep[ti] {continue}
		append(&indices, t.corners[0], t.corners[1], t.corners[2])
		area += t.area
	}

	if edge_length == 0 {edge_length = proxy_edge_of(area)}
	// As many triangles as its area holds with sides of edge_length, each of them a vertex of the
	// mesh and none farther from its surface than half an edge.
	target := max(int(math.ceil(area / (math.SQRT_THREE / 4 * edge_length * edge_length))), 1) * 3
	if target < len(indices) {
		result, failed := geom.simplify(indices[:], indices[:], positions, target, edge_length * 0.5, {.Sparse, .Error_Absolute, .Regularize})
		if failed != .None {return {}, .Invalid_Mesh}
		resize(&indices, result.index_count)
	}
	if len(indices) < 3 {return {}, .Invalid_Mesh}

	// The vertices its triangles name, with the normal of the triangles around each.
	slots := make([]u32, count, scratch)
	for &slot in slots {slot = max(u32)}
	vertices := make([dynamic]asset.Vertex, 0, len(indices), scratch)
	skin := make([dynamic]asset.Skin_Vertex, 0, len(indices) if len(source.skin) > 0 else 0, scratch)
	for &index in indices {
		if slots[index] == max(u32) {
			slots[index] = u32(len(vertices))
			vertex := source.vertices[index]
			vertex.color = colors[index]
			vertex.material = 0
			append(&vertices, vertex)
			if len(source.skin) > 0 {append(&skin, source.skin[index])}
		}
		index = slots[index]
	}
	normals := make([][3]f32, len(vertices), scratch)
	edges: f32
	for t := 0; t + 2 < len(indices); t += 3 {
		a, b, c := vertices[indices[t]].position, vertices[indices[t + 1]].position, vertices[indices[t + 2]].position
		face := linalg.cross(b - a, c - a)
		for k in 0 ..< 3 {normals[indices[t + k]] += face}
		edges += linalg.length(b - a) + linalg.length(c - b) + linalg.length(a - c)
	}
	for &vertex, i in vertices {
		normal := normals[i]
		length := linalg.length(normal)
		normal = normal / length if length > 1e-20 else mm.normal_unpack(vertex.normal)
		along := linalg.cross(normal, [3]f32{1, 0, 0} if abs(normal.x) < 0.9 else [3]f32{0, 1, 0})
		vertex.normal = mm.normal_pack(normal)
		vertex.tangent = mm.tangent_pack(linalg.normalize(along), 1)
	}
	mesh.vertices, mesh.skin, mesh.indices = vertices[:], skin[:], indices[:]
	mesh.edge_length = edges / f32(len(indices))
	return mesh, .None
}

// Puts in place of a mesh with more than CLOTH_OWN_TRIANGLES what a cloth simulates of it: its proxy.
// False, with the mesh as it was, for one with fewer, or that has no proxy.
@(private)
cloth_own_proxy :: proc(positions: ^[dynamic][3]f32, colors, indices: ^[dynamic]u32, skin: ^[]asset.Skin_Vertex) -> bool {
	if len(indices) / 3 <= CLOTH_OWN_TRIANGLES || len(colors) != 0 && len(colors) != len(positions) {return false}
	vertices, failed := make([]asset.Vertex, len(positions), context.temp_allocator)
	if failed != nil {return false}
	for &vertex, i in vertices {vertex.position, vertex.color = positions[i], colors[i] if len(colors) > 0 else 0xffffffff}
	proxy, error := proxy_build({vertices = vertices, skin = skin^, indices = indices[:]}, 0)
	if error != .None || len(proxy.indices) >= len(indices) {return false}
	painted := len(colors) > 0
	for vertex, i in proxy.vertices {
		positions[i] = vertex.position
		if painted {colors[i] = vertex.color}
	}
	base.truncate(positions, len(proxy.vertices))
	if painted {base.truncate(colors, len(proxy.vertices))}
	copy(indices[:], proxy.indices)
	base.truncate(indices, len(proxy.indices))
	skin^ = proxy.skin
	return true
}
