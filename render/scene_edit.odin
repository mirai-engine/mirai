package mirai_render

import "core:math/linalg"
import "core:slice"
import "mirai:rhi"
import "mirai:std/base"

// Immutable meshes own reusable ranges in the common geometry pools.

@(private)
range_add :: proc(ranges:^[dynamic]Pool_Range,added:Pool_Range) {
    if added.count==0 {return}
    joined:=added
    for i:=0;i<len(ranges); {
        held:=ranges^[i]
        if joined.first>held.first+held.count || held.first>joined.first+joined.count {i+=1;continue}
        end:=max(joined.first+joined.count,held.first+held.count)
        joined.first=min(joined.first,held.first)
        joined.count=end-joined.first
        unordered_remove(ranges,i)
        i=0
    }
    append(ranges,joined)
}

@(private)
pool_store :: proc(pool:^[dynamic]$T,free,dirty:^[dynamic]Pool_Range,first:u32) -> u32 {
    count:=u32(len(pool))-first
    destination:=first
    for &range,index in free^ {
        if range.count<count {continue}
        destination=range.first
        range.first+=count;range.count-=count
        if range.count==0 {unordered_remove(free,index)}
        copy(pool^[destination:][:count],pool^[first:][:count])
        base.truncate(pool,first)
        break
    }
    range_add(dirty,{destination,count})
    return destination
}

// Room for count elements, in the first free range that holds them or past
// the end, as pool_store places them, for a caller that writes them later:
// they are not dirty and hold nothing yet. False without memory.
@(private)
pool_take :: proc(pool:^[dynamic]$T,free:^[dynamic]Pool_Range,count:u32) -> (first:u32,ok:bool) {
    if count==0 {return u32(len(pool)),true}
    for &range,index in free^ {
        if range.count<count {continue}
        first=range.first
        range.first+=count;range.count-=count
        if range.count==0 {unordered_remove(free,index)}
        return first,true
    }
    first=u32(len(pool))
    if !pool_reserve(pool,int(count)) || non_zero_resize(pool,len(pool)+int(count))!=nil {return 0,false}
    return first,true
}

// Room in the copy of the CPU of a pool for more elements past its end, with
// the slack its buffer on the GPU grows with (pool_room): grown to the
// element, it would copy itself whole each time a mesh takes its end.
@(private)
pool_reserve :: proc(pool:^[dynamic]$T,more:int) -> bool {
    needed:=len(pool)+more
    if needed<=cap(pool) {return true}
    return reserve(pool,needed+min(needed/2,int(POOL_SLACK_BYTES/size_of(T))))==nil
}

@(private)
pool_release :: proc(pool:^[dynamic]$T,free:^[dynamic]Pool_Range,first,count:u32) {
    range_add(free,{first,count})
    for i:=0;i<len(free); {
        range:=free^[i]
        if range.first+range.count!=u32(len(pool)) {i+=1;continue}
        base.truncate(pool,range.first)
        unordered_remove(free,i)
        i=0
    }
}

// The ranges of a pool in order and joined, once for the many added to them at the same time: pool_release
// looks through the others for each.
@(private)
pool_free_join :: proc(pool:^[dynamic]$T,free:^[dynamic]Pool_Range) {
    slice.sort_by(free[:],proc(a,b:Pool_Range) -> bool {return a.first<b.first})
    kept:=0
    for range in free^ {
        if kept>0 && free[kept-1].first+free[kept-1].count==range.first {free[kept-1].count+=range.count;continue}
        free[kept]=range
        kept+=1
    }
    if kept>0 && free[kept-1].first+free[kept-1].count==u32(len(pool)) {
        kept-=1
        base.truncate(pool,free[kept].first)
    }
    base.truncate(free,kept)
}

// The instances and what is built of them. Gone until the next scene_update.
@(private)
scene_instances_clear :: proc(s: ^Scene_State) {
	for &inst in s.instances {instance_material_values_release(s, &inst)}
	clear(&s.translucent)
	s.decals_stale = true
	clear(&s.instances)
	clear(&s.instance_lists)
	clear(&s.material_links)
	s.material_free, s.material_link_count = 0, 0
	for &users in s.material_users {users = {}}
	clear(&s.viewmodel_instances)
	clear(&s.instance_next)
	clear(&s.instance_prev)
	clear(&s.instance_pose)
	clear(&s.instance_pose_next)
	clear(&s.instance_pose_prev)
	for &mesh in s.meshes {mesh.first_instance=-1}
	for &pose in s.poses {pose.first_instance=-1}
	clear(&s.overlays);s.overlay_count=0;clear(&s.writers)
	clear(&s.instance_keys)
	s.highlighted = 0
	clear(&s.hw_instances)
	clear(&s.tlas_items)
	touched_trim(s, 0)
	s.hidden_count, s.absent_count = 0, 0
	clear(&s.tlas_refs)
	clear(&s.tlas_nodes)
	append(&s.tlas_nodes, TLAS_EMPTY)
	append(&s.tlas_refs, 0)
	s.tlas_node_count = 1
	s.has_bounds, s.bounds_stale = false, false
}

// Removes only this mesh's ranges and hides the instances that named it.
// If active Pose_Slots still reference this mesh, hides unposed instances
// and marks the mesh retired; its pool ranges are freed when the last pose goes.
mesh_remove :: proc(r: ^Renderer, handle: Mesh_Handle) -> bool {
	s := &r.scene
	if int(handle) >= len(s.meshes) || s.meshes[handle].vertex_count == 0 || s.meshes[handle].retired {return false}
	scene_changed(s)
	return mesh_release(r, handle)
}

// The same without changing the light of the scene.
@(private)
mesh_release :: proc(r: ^Renderer, handle: Mesh_Handle) -> bool {
	s := &r.scene
	if int(handle) >= len(s.meshes) || s.meshes[handle].vertex_count == 0 || s.meshes[handle].retired {return false}
	// Hide unposed instances immediately; posed instances keep referencing this mesh until their Pose_Slots go.
	if s.meshes[handle].pose_refs > 0 {
		// Its poses outlive the owner of any borrowed upload source.
		mesh_filled(s, u32(handle))
		s.meshes[handle].retired = true
		for index := s.meshes[handle].first_instance; index >= 0; index = s.instance_next[index] {
			if int(index) < len(s.instance_pose) && s.instance_pose[index] != 0 {continue}
			inst := &s.instances[index]
			if inst.meta.w & (INSTANCE_FLAG_HIDDEN | INSTANCE_FLAG_TRANSLUCENT) == 0 {
				for layer in s.overlays[index].entries[:s.overlays[index].count] {if layer.enabled {s.overlay_count -= 1}}
			}
			occluder_moved(s, u32(index), inst^, INSTANCE_ABSENT)
			if inst.meta.w & INSTANCE_FLAG_HIDDEN == 0 {inst.meta.w |= INSTANCE_FLAG_HIDDEN; s.hidden_count += 1}
			inst.meta.w &~= INSTANCE_FLAG_COLLAPSED
			s.hw_instances[index].mask_flags = 0
			s.overlays[index] = {}
			material_users_unlink(s, u32(index))
			instance_lists_set(s, u32(index), {})
			instance_touch(s, u32(index))
			s.active_programs_dirty = true
		}
		batches_mesh_removed(s, handle)
		s.decals_stale = true
		s.tlas_dirty = true
		return true
	}
	return mesh_release_final(r, handle)
}

// Final release of a Mesh_Record whose pose_refs == 0.
@(private)
mesh_release_final :: proc(r: ^Renderer, handle: Mesh_Handle) -> bool {
	s := &r.scene
	if int(handle) >= len(s.meshes) || s.meshes[handle].vertex_count == 0 {return false}
	mesh_ray_release(r, handle)
	removed := s.meshes[handle]
	freed := u64(removed.vertex_span + removed.index_span) * 4
	for ray in removed.rays[:removed.ray_count] {
		freed += u64(ray.table_count + ray.posed_index_count) * 4 + u64(ray.bvh_node_count) * size_of(Gpu_Bvh_Node) + u64(ray.triangle_count) * size_of(Gpu_Bvh_Triangle)
		if ray.blas != 0 {freed += u64(ray.table_count) * BLAS_TRIANGLE_BYTES}
	}
	geometry_released(s, freed)
	geometry_uploads_cancel(r, i64(handle))
	skin_binding_release(r, removed.skin_binding)
	if removed.tangent_weld_count > 0 {skin_pool_free(&s.tangent_welds, removed.tangent_weld_first, removed.tangent_weld_count)}
	if removed.stream != nil {mesh_stream_remove(r, u32(handle), removed.stream)}
	pool_release(&s.vertices, &s.pool_free[.Vertex], removed.vertex_word, removed.vertex_span)
	pool_release(&s.indices, &s.pool_free[.Index], removed.index_word, removed.index_span)
	for ray in removed.rays[:removed.ray_count] {
		if ray.blas != 0 {rhi.accel_destroy(r.device, ray.blas)}
		if ray.bvh_node_count > 0 {
			pool_release(&s.blas_nodes, &s.pool_free[.Node], ray.bvh_root, ray.bvh_node_count)
			pool_release(&s.blas_triangles, &s.pool_free[.Triangle], ray.triangle_offset, ray.triangle_count)
		}
		if ray.table_count > 0 {pool_release(&s.indices, &s.pool_free[.Index], ray.table_word, ray.table_count)}
		if ray.posed_index_count > 0 {pool_release(&s.indices, &s.pool_free[.Index], ray.posed_index_word, ray.posed_index_count)}
		if ray.input_vertices > 0 {pool_release(&s.vertices, &s.pool_free[.Vertex], ray.input_vertex, ray.input_vertices)}
		if ray.input_indices > 0 {pool_release(&s.indices, &s.pool_free[.Index], ray.input_index, ray.input_indices)}
	}
	// Its instances leave its list: they are in none until written again.
	for index := removed.first_instance; index >= 0; {
		inst := &s.instances[index]
		next := s.instance_next[index]
		s.instance_next[index], s.instance_prev[index] = -1, -1
		pose_unlink_instance(s, u32(index))
		inst.pose_slot = GPU_NONE
		if inst.meta.w & (INSTANCE_FLAG_HIDDEN | INSTANCE_FLAG_TRANSLUCENT) == 0 {
			for layer in s.overlays[index].entries[:s.overlays[index].count] {if layer.enabled {s.overlay_count -= 1}}
		}
		occluder_moved(s, u32(index), inst^, INSTANCE_ABSENT)
		if inst.meta.w & INSTANCE_FLAG_HIDDEN == 0 {inst.meta.w |= INSTANCE_FLAG_HIDDEN; s.hidden_count += 1}
		inst.meta.w &~= INSTANCE_FLAG_COLLAPSED
		s.hw_instances[index].mask_flags = 0
		s.overlays[index] = {}
		material_users_unlink(s, u32(index))
		instance_lists_set(s, u32(index), {})
		instance_touch(s, u32(index))
		s.active_programs_dirty = true
		index = next
	}
	s.decals_stale = true
	batches_mesh_removed(s, handle)
	s.triangle_total -= u64(removed.triangle_count)
	s.meshes[handle] = {first_instance = -1}
	append(&s.free_meshes, u32(handle))
	range_add(&s.mesh_dirty, {u32(handle), 1})
	s.geometry_dirty = true
	s.tlas_dirty = true
	return true
}

// The entry a new texture takes: the first a removed one left, else the next.
@(private)
texture_slot :: proc "contextless" (state: ^Texture_State) -> int {
	for texture, index in state.textures[:state.count] {
		if texture == 0 {return index}
	}
	return state.count
}

// Removes one texture, between frames. The handles of the others stay as
// they are and the next texture added takes the one this leaves. Materials
// that name it must be replaced with materials_set before the next frame.
// False for a handle that names no texture.
texture_remove :: proc(r: ^Renderer, handle: Texture_Handle) -> bool {
	state := &r.textures
	index := int(handle) - 1
	if index < 0 || index >= state.count || state.textures[index] == 0 {return false}
	for &upload in state.residency.uploads {
		if upload.active && upload.request.handle == handle {texture_upload_drop(r, &upload)}
	}
	materials_texture_gone(r, texture_entry(index))
	rhi.texture_table_set(r.device, texture_entry(index), 0)
	rhi.texture_destroy(r.device, state.textures[index])
	geometry_released(&r.scene, state.stored[index])
	state.bytes -= state.stored[index]
	if state.partial[index] {state.reduced -= 1}
	state.textures[index] = 0
	state.keys[index] = 0
	state.sizes[index] = {}
	state.stored[index] = 0
	state.partial[index] = false
	state.dynamic_format[index] = .Undefined
	texture_stream_forget(state, index)
	for state.count > 0 && state.textures[state.count - 1] == 0 {state.count -= 1}
	return true
}
