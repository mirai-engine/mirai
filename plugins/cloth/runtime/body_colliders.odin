package cloth

import "core:math"
import "core:math/linalg"
import "mirai:core"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"

// The colliders of a cloth that lists none: the spheres and capsules of the bodies on the bones of its
// rig, which another library knows (cloth_ragdoll) and writes here when they change.

// A body on a bone. The anchor is in the space of the bone, whatever its scale; the rest is in the axes of
// the bone and the metres of the cloth entity.
Cloth_Body_Collider :: struct {
	bone:             u32,    // row of the skeleton
	anchor:           [3]f32,
	point_a, point_b: [3]f32, // from the anchor: the center of a sphere, or the ends of a capsule
	radius:           f32,
	friction:         f32,
	kind:             Cloth_Collider_Kind,
}

Cloth_Body_Colliders :: struct {
	items: [CLOTH_COLLIDERS_MAX]Cloth_Body_Collider,
	count: u32,
}

@(storage, life = "world_host", shared)
Cloth_Bodies :: struct {
	cloths: core.Entity_Map(Cloth_Body_Colliders), // by the entity with the Cloth
}

cloth_bodies_free :: proc(bodies: ^Cloth_Bodies) {core.entity_map_destroy(&bodies.cloths)}

// The bones the joints of a mesh are, as rows of its skeleton, in allocator. None for a mesh without
// joints, or without memory.
@(private)
mesh_joint_nodes :: proc(assets: ^host.Assets, mesh: base.Asset_Id, allocator := context.allocator) -> []u32 {
	_, joints := mesh_skin_read(assets, mesh, 0)
	if len(joints) == 0 {return nil}
	nodes, failed := make([]u32, len(joints), allocator)
	if failed != nil {return nil}
	for joint, i in joints {nodes[i] = joint.node}
	return nodes
}

// A body on a bone as the solver takes it: false when no joint of the mesh is that bone, or it is not
// numbers. The bind of the joint gives where the bone has its anchor and how it turns; its scale is of the
// units of the bone, and not of the body.
@(private)
cloth_body_row :: proc "contextless" (c: Cloth_Body_Collider, nodes: []u32, binds: []mm.Mat4) -> (row: Gpu_Cloth_Collider, ok: bool) {
	joint := -1
	for node, i in nodes {if node == c.bone {joint = i; break}}
	if joint < 0 || joint >= len(binds) {return}
	bind := binds[joint]
	turn: matrix[3, 3]f32
	for axis in 0 ..< 3 {
		way := bind[axis].xyz
		length := linalg.length(way)
		if !(length > 1e-12 && length <= max(f32)) {return}
		turn[axis] = way / length
	}
	anchor := (bind * [4]f32{c.anchor.x, c.anchor.y, c.anchor.z, 1}).xyz
	listed := Cloth_Collider{point_a = anchor + turn * c.point_a, point_b = anchor + turn * c.point_b, radius = c.radius, bone = -1, kind = c.kind, friction = c.friction}
	row = cloth_collider_row(listed, nil) or_return
	row.bone = i32(joint)
	return row, true
}

// The colliders a cloth meets, as the solver takes them, and how many: those it lists, even none, or else
// those of the bodies of its bones. What is not numbers, or on a bone its mesh does not follow, is left out.
@(private)
cloth_colliders_rows :: proc "contextless" (listed: Maybe(Cloth_Colliders), bodies: ^Cloth_Body_Colliders, nodes: []u32, binds: []mm.Mat4, rows: ^[CLOTH_COLLIDERS_MAX]Gpu_Cloth_Collider) -> (count: u32) {
	if list, has := listed.?; has {
		for c in list.items[:min(list.count, CLOTH_COLLIDERS_MAX)] {
			rows[count] = cloth_collider_row(c, binds) or_continue
			count += 1
		}
	} else if bodies != nil {
		for c in bodies.items[:min(bodies.count, CLOTH_COLLIDERS_MAX)] {
			rows[count] = cloth_body_row(c, nodes, binds) or_continue
			count += 1
		}
	}
	return
}

// Keeps a body for a cloth that has room for CLOTH_COLLIDERS_MAX: past them, the largest.
cloth_body_add :: proc "contextless" (bodies: ^Cloth_Body_Colliders, body: Cloth_Body_Collider) {
	size :: proc "contextless" (c: Cloth_Body_Collider) -> f32 {
		length := linalg.distance(c.point_a, c.point_b) if c.kind == .Capsule else 0
		return c.radius * c.radius * (length + c.radius * f32(4.0 / 3.0)) * math.PI
	}
	if bodies.count < CLOTH_COLLIDERS_MAX {
		bodies.items[bodies.count] = body
		bodies.count += 1
		return
	}
	least := 0
	for item, i in bodies.items {if size(item) < size(bodies.items[least]) {least = i}}
	if size(body) > size(bodies.items[least]) {bodies.items[least] = body}
}
