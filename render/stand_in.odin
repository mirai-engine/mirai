package mirai_render

import "core:math"
import "core:math/linalg"
import "mirai:asset"
import mm "mirai:std/math"

// Batches that stand in for instances of the scene that stay as they are:
// many of one mesh with the same look cost one row for all of them and 24
// bytes each, and their groups leave the cull and the maps of the sun at
// once. An instance a batch draws keeps its row, hidden, with its index and
// all it was given: who names it by its index does not see the difference,
// and taking it out of its batch shows the row as it is. Both draw the same
// triangles in the same place, so a swap changes no light and no history.

// How far a corner of the box of an instance may land from where the scene
// has it once a batch packs its transform: 1 mm, or a four thousandth of its size.
STAND_IN_ERROR :: f32(0.001)
STAND_IN_ERROR_SHARE :: f32(1.0 / 4000)

// What a batch would draw an instance of the scene as. False for one that
// moves, is hidden, blends, is posed or shows something a batch does not
// hold: a highlight, layers over its material, an emission, a fade, values, a
// wetness or colors of its own, or a transform its packing would not keep.
scene_stand_in :: proc(r: ^Renderer, index: u32) -> (desc: Batch_Desc, instance: Batch_Instance, ok: bool) {
	s := &r.scene
	if int(index) >= len(s.instances) || instance_absent(s.instances[index]) {return}
	inst := &s.instances[index]
	ALONE :: INSTANCE_FLAG_HIDDEN | INSTANCE_FLAG_COLLAPSED | INSTANCE_FLAG_UNIFORM_COLOR | INSTANCE_FLAG_BLENDED | INSTANCE_FLAG_TRANSLUCENT | INSTANCE_FLAG_OUTLINE_ONLY | INSTANCE_FLAG_OWNED | INSTANCE_HIGHLIGHT_MASK
	if inst.meta.w & ALONE != 0 || inst.meta.x & (INSTANCE_VIEWMODEL | INSTANCE_WATER | INSTANCE_FLAG_GLASS | INSTANCE_FLAG_DECAL) != 0 ||
	   inst.pose_slot != GPU_NONE || inst.wet != 0 || inst.color_count != 0 || inst.prev_world != inst.world || s.overlays[index].count > 0 {return}
	handle := Mesh_Handle(inst.meta.x & INSTANCE_MESH_MASK)
	mesh := s.meshes[handle]
	if mesh_pending(s, u32(handle)) || mesh.retired {return}
	own := instance_own(s, inst.material_values)
	block := instance_material_values_block(s, inst.material_values)
	if own.emission != {} || instance_values_fade(s, inst.material_values) != 0 || len(instance_block_rows(block)) > 0 {return}
	if instance_vertex(r, mesh, inst.meta.y, instance_slots(s, inst.material_values), inst.material_values).moves {return}
	m := Mat4(1)
	for row in 0 ..< 3 {for col in 0 ..< 4 {m[row, col] = inst.world[row][col]}}
	placed, plain := mm.transform_from_matrix(m)
	if !plain || min(placed.scale.x, placed.scale.y, placed.scale.z) <= 0 {return}
	instance = batch_instance(placed.position, placed.rotation, placed.scale)
	rows := batch_instance_rows(instance)
	low, high := mesh.bounds_min, mesh.bounds_max
	allowed := max(STAND_IN_ERROR, STAND_IN_ERROR_SHARE * linalg.length(inst.bounds_max.xyz - inst.bounds_min.xyz))
	for corner in 0 ..< 8 {
		p := Vec4{low.x if corner & 1 == 0 else high.x, low.y if corner & 2 == 0 else high.y, low.z if corner & 4 == 0 else high.z, 1}
		off: Vec3
		for row in 0 ..< 3 {off[row] = linalg.dot(rows[row] - inst.world[row], p)}
		if !(linalg.length(off) <= allowed) {return}
	}
	instance.position += r.origin
	desc = {
		mesh = handle, material = Material_Handle(inst.meta.y) if inst.meta.y != GPU_NONE else 0, slot_materials = own.slots,
		tint = own.tint, layers = inst.meta.w >> INSTANCE_LAYERS_SHIFT, stands_in = true, moved = inst.meta.w & INSTANCE_FLAG_SMALL != 0,
		flags = {.Ray_Visible} if inst.meta.x & INSTANCE_UNSHADOWED != 0 else {.Ray_Visible, .Casts_Shadow},
		kind = Draw_Kind(transmute(u32)inst.bounds_max.w),
	}
	return desc, instance, true
}

// Hides the row of an instance a batch draws from now on, or shows it again.
// Nothing of the light or the image is told of it.
scene_stood_in :: proc(r: ^Renderer, index: u32, batched: bool) {
	s := &r.scene
	inst := &s.instances[index]
	if batched == (inst.meta.w & INSTANCE_FLAG_HIDDEN != 0) {return}
	// A mesh that went meanwhile leaves nothing to show.
	if !batched && s.meshes[inst.meta.x & INSTANCE_MESH_MASK].vertex_count == 0 {return}
	inst.meta.w ~= INSTANCE_FLAG_HIDDEN
	s.hidden_count += 1 if batched else -1
	instance_classify(s, index)
	s.hw_instances[index].mask_flags = instance_tlas_flags(s, inst^)
	instance_touch(s, index)
	s.decals_stale, s.active_programs_dirty, s.ray_cuts_stale, s.bounds_stale, s.tlas_dirty = true, true, true, true, true
}

// Whether scene_move would move an instance there.
scene_moves :: proc(r: ^Renderer, index: u32, transform: Mat4, anchor: Vec3) -> bool {
	return r.scene.instances[index].world != rows_3x4(origin_matrix(transform, r.origin - anchor))
}

// Takes instance k out of a batch that stands in: it stays in it as a point,
// which draws nothing and no ray meets, so the others keep their places.
batch_stand_in_drop :: proc(r: ^Renderer, handle: Batch_Handle, k: u32) {
	s := &r.scene
	index, ok := batch_index(s, handle)
	if !ok || k >= s.batch.records[index].count {return}
	record := &s.batch.records[index]
	scale := record.words + k * BATCH_WORDS + 4
	s.indices[scale], s.indices[scale + 1] = 0, 0
	range_add(&s.pool_dirty[.Index], {scale, 2})
	if at := record.listed[.Hw]; at != 0 {s.batch.hw[at - 1].dirty = true}
	s.geometry_dirty, s.tlas_dirty = true, true
}

// Keeps an instance of the scene out of the batches that stand in for others:
// what an extension does with it needs its own row (engine/render reads and
// empties the list in the next frame).
scene_instance_alone :: proc(r: ^Renderer, index: u32) {
	if int(index) < len(r.scene.instances) {append(&r.scene.alone, index)}
}
