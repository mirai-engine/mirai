package mirai_render

import "core:math/linalg"
import "core:mem"
import "mirai:asset"
import mm "mirai:std/math"
import "mirai:std/spatial"

// Rays against the triangles of a mesh, on the CPU: what the picker of an
// editor and the interfaces placed in the world ask. A mesh a ray meets in many
// frames keeps its decoded finest levels and a tree of their triangles
// (mesh_ray_prepare).

MESH_RAY_TRIANGLES :: 65536 // a ray meets of a pose, or of a mesh without a tree, at most

@(private)
Mesh_Ray_Tree :: struct {
	mesh:      Mesh_Handle,
	made:      u64, // the row of its chains it was made of, plus one: another mesh in the handle is another one; 0: none
	positions: [][3]f32,
	uvs:       []Vec2,
	indices:   []u32,
	tree:      spatial.Bvh,
	allocator: mem.Allocator,
}

@(private)
mesh_ray_tree_destroy :: proc(tree: ^Mesh_Ray_Tree) {
	if tree.made == 0 {return}
	spatial.bvh_destroy(&tree.tree)
	delete(tree.positions, tree.allocator)
	delete(tree.uvs, tree.allocator)
	delete(tree.indices, tree.allocator)
	tree^ = {}
}

@(private)
mesh_ray_tree :: proc(r: ^Renderer, mesh: Mesh_Handle) -> ^Mesh_Ray_Tree {
	m := &r.scene.meshes[mesh]
	for &tree in r.ui_offscreen.trees {
		if tree.made == u64(m.chain_first) + 1 && tree.mesh == mesh {return &tree}
	}
	return nil
}

@(private = "file")
tree_fill :: proc(r: ^Renderer, mesh: Mesh_Handle, tree: ^Mesh_Ray_Tree, build: bool, allocator: mem.Allocator) -> bool {
	s := &r.scene
	m := &s.meshes[mesh]
	vertices, indices, decoded := mesh_decoded(s, m, r.allocator)
	defer {delete(vertices); delete(indices)}
	if !decoded {return false}
	errors: [3]mem.Allocator_Error
	tree.allocator = allocator
	tree.positions, errors[0] = make([][3]f32, len(vertices), allocator)
	tree.uvs, errors[1] = make([]Vec2, len(vertices), allocator)
	tree.indices, errors[2] = make([]u32, len(indices), allocator)
	ok := errors == {}
	if ok {
		for v, at in vertices {tree.positions[at], tree.uvs[at] = v.position, v.uv}
		copy(tree.indices, indices[:])
		ok = !build || spatial.bvh_build_triangles(&tree.tree, tree.positions, tree.indices, {max_leaf_size = 4, allocator = allocator})
	}
	if !ok {
		delete(tree.positions, allocator); delete(tree.uvs, allocator); delete(tree.indices, allocator)
		tree^ = {}
		return false
	}
	tree.mesh, tree.made = mesh, u64(m.chain_first) + 1
	return true
}

// Makes what mesh_ray meets a mesh with: for a mesh a ray will meet in many
// frames, as one a widget is drawn on or the editor picks. A pose needs none.
// It stays until mesh_ray_release or the mesh goes. False without memory for it.
mesh_ray_prepare :: proc(r: ^Renderer, mesh: Mesh_Handle) -> bool {
	s := &r.scene
	if int(mesh) >= len(s.meshes) || !s.meshes[mesh].live {return false}
	if s.meshes[mesh].skin != nil || mesh_ray_tree(r, mesh) != nil {return true}
	trees := &r.ui_offscreen.trees
	free: ^Mesh_Ray_Tree
	for &tree in trees {
		if tree.made == 0 {free = &tree; break}
	}
	if free == nil {
		if trees.allocator.procedure == nil {trees.allocator = r.allocator}
		if _, error := append(trees, Mesh_Ray_Tree{}); error != nil {return false}
		free = &trees[len(trees) - 1]
	}
	return tree_fill(r, mesh, free, true, r.allocator)
}

// Lets go of what mesh_ray_prepare made for a mesh.
mesh_ray_release :: proc(r: ^Renderer, mesh: Mesh_Handle) {
	if int(mesh) >= len(r.scene.meshes) {return}
	if tree := mesh_ray_tree(r, mesh); tree != nil {mesh_ray_tree_destroy(tree)}
}

// Where a ray meets a mesh placed by transform, the first texture
// coordinates of the mesh there and the normal of its triangle in the world,
// unit and against the ray: the nearest triangle of its finest levels. A pose of
// skin_create is met as its palette and morph weights of the next frame pose
// it, triangle by triangle. ok false for a miss, a mesh that is not there, a
// pose with more than MESH_RAY_TRIANGLES triangles, or a mesh with as many and
// no tree. A pose an extension deforms is met at rest.
mesh_ray :: proc(r: ^Renderer, mesh: Mesh_Handle, transform: Mat4, origin, direction: Vec3, limit: f32 = max(f32)) -> (distance: f32, uv: Vec2, normal: Vec3, ok: bool) {
	s := &r.scene
	if int(mesh) >= len(s.meshes) {return}
	m := &s.meshes[mesh]
	if !m.live {return}
	inverse := linalg.inverse(transform)
	from := (inverse * Vec4{origin.x, origin.y, origin.z, 1}).xyz
	along := (inverse * Vec4{direction.x, direction.y, direction.z, 0}).xyz
	// x-x is zero only for a finite x: a transform without an inverse meets nothing.
	if from - from != {} || along - along != {} {return}
	skin := m.skin if m.skin != nil && !m.skin.external && !m.skin.displaced && m.skin.binding != nil else nil
	tree := mesh_ray_tree(r, mesh) if skin == nil else nil
	scratch: Mesh_Ray_Tree
	if tree == nil {
		if m.triangle_count > MESH_RAY_TRIANGLES || !tree_fill(r, mesh, &scratch, false, r.allocator) {return}
		tree = &scratch
	}
	defer mesh_ray_tree_destroy(&scratch)
	corner :: proc(tree: ^Mesh_Ray_Tree, skin: ^Skin_State, index: u32) -> Vec3 {
		return tree.positions[index] if skin == nil else posed_position(skin, tree.positions[index], index)
	}
	distance = limit
	nearest := -1
	weights: Vec2
	if tree != &scratch {
		reach := limit if limit < 1e30 else 1e30
		cast := spatial.bvh_ray(&tree.tree, from, along * reach, 1)
		for primitives in spatial.bvh_ray_next(&cast) {
			for t in primitives {
				a, b, c := tree.positions[tree.indices[t * 3]], tree.positions[tree.indices[t * 3 + 1]], tree.positions[tree.indices[t * 3 + 2]]
				hit, w, crossed := mm.ray_triangle({from, along}, {a, b, c})
				if !crossed || hit <= 0 || hit >= distance {continue}
				distance, nearest, weights = hit, int(t), {w.x, w.y}
				cast.max_fraction = hit / reach
			}
		}
	} else {
		for t in 0 ..< len(tree.indices) / 3 {
			a, b, c := corner(tree, skin, tree.indices[t * 3]), corner(tree, skin, tree.indices[t * 3 + 1]), corner(tree, skin, tree.indices[t * 3 + 2])
			hit, w, crossed := mm.ray_triangle({from, along}, {a, b, c})
			if !crossed || hit <= 0 || hit >= distance {continue}
			distance, nearest, weights = hit, t, {w.x, w.y}
		}
	}
	if nearest < 0 {return}
	i, j, k := tree.indices[nearest * 3], tree.indices[nearest * 3 + 1], tree.indices[nearest * 3 + 2]
	a, b, c := corner(tree, skin, i), corner(tree, skin, j), corner(tree, skin, k)
	local := linalg.cross(b - a, c - a)
	normal = linalg.normalize0((linalg.transpose(inverse) * Vec4{local.x, local.y, local.z, 0}).xyz)
	if linalg.dot(normal, direction) > 0 {normal = -normal}
	return distance, tree.uvs[i] * (1 - weights.x - weights.y) + tree.uvs[j] * weights.x + tree.uvs[k] * weights.y, normal, true
}

// Where a vertex of a pose is in the next frame: at rest, with what its
// morph targets add at their weights, taken by its joints, as skin.comp does.
// vertex: of those of its finest levels.
@(private)
posed_position :: proc(skin: ^Skin_State, rest: Vec3, vertex: u32) -> Vec3 {
	b := skin.binding
	position := rest
	if b.morph.count > 0 && int(vertex) < len(b.morph.ranges) {
		span := b.morph.ranges[vertex]
		for delta in b.morph.deltas[span.first:][:span.count] {
			if int(delta.target) < len(skin.morph_weights) {position += asset.morph_position(delta.position, b.morph.step) * skin.morph_weights[delta.target].x}
		}
	}
	if int(vertex) >= len(b.influences) {return position}
	influence := b.influences[vertex]
	rows: [3]Vec4
	for weight, i in influence.weights {
		if weight == 0 || int(influence.joints[i]) >= len(skin.joints) {continue}
		joint := &skin.joints[influence.joints[i]].current
		w := f32(weight) / 255
		rows[0] += joint[0] * w
		rows[1] += joint[1] * w
		rows[2] += joint[2] * w
	}
	q := Vec4{position.x, position.y, position.z, 1}
	return {linalg.dot(rows[0], q), linalg.dot(rows[1], q), linalg.dot(rows[2], q)}
}
