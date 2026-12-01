package mirai_render

import "core:fmt"
import "core:mem"
import "mirai:asset"
import "mirai:rhi"
import "mirai:std/base"

// What the renderer holds of the scene: the meshes and their geometry, the
// instances and the batches, the materials, the lights and what is made of
// them for the cull. Changes go up in the next frame, through its transient
// memory; what it has no room for stays dirty and goes with the one after.

Scene_State :: struct {
	geometry:             Geometry_State,
	meshes:               [dynamic]Mesh_Record,
	mesh_rows:            Table(Gpu_Mesh), // of meshes
	free_meshes:          [dynamic]u32,
	skinned:              [dynamic]Mesh_Handle,
	values:               Table(u32), // the pool of words (gpu_types.odin)
	colors:               [dynamic]Colors_Range, // by Colors_Handle - 1; a count of 0 is free
	draws:                Table(Gpu_Cull_Draw),
	scatters:             bool, // some material has a subsurface
	scatters_own:         bool, // an instance was given one over a material of its own
	class_draws:          [CLASSES]u32, // draws of each class of pipeline
	items:                Table(Gpu_Cull_Item),
	items_stale:          bool, // the items of every instance are made again
	instance_items:       [dynamic]Pool_Range, // of items, by instance
	entries:              Entries, // the decals, the layers and the outlines
	blend:                Blend_State,
	entries_stale:        bool,

	instances:            [dynamic]Gpu_Instance,
	instance_next:        [dynamic]i32,
	instance_prev:        [dynamic]i32, // the one before in the list of its mesh, -1 for the first: an instance leaves it at once
	overlays:             [dynamic]Instance_Overlays, // parallel to instances
	instance_keys:        [dynamic]Instance_Key,
	instance_revision:    u64, // counts the updates that gave an index another instance, or another number of them
	instances_dirty:      bool,
	touched:              [dynamic]u64, // a bit by instance that goes to the GPU alone: changed since the last upload, or drawn in motion by it
	touched_count:        int,
	hidden_count:         int, // instances of the set that are hidden
	highlighted:          int, // instances with a highlight level
	instance_capacity:    int,
	instance_buffer:      rhi.Buffer, // the instances, then the rows of the batches

	materials:            [dynamic]Gpu_Material_Row, // the material table; row 0 is the default
	material_versions:    [dynamic]u32, // of each row of the table, counted up whenever its values change
	program_rows:         [PROGRAM_CAPACITY]u32, // rows of the table of each Surface program, by id
	program_opaque_rows:  [PROGRAM_CAPACITY]u32, // of them, those not blended: the visibility target may hold the program
	program_shown_opaque: [PROGRAM_CAPACITY]bool, // programs of blended rows an instance shows otherwise by its values
	programs_used:        u32, // ids with rows there
	programs_arrived:     bool, // a program got its first row: the next frame asks for its pipelines (programs_ask)
	programmed_rows:      u32, // rows with a Surface program
	materials_dirty:      bool, // the whole table goes to the GPU
	material_ranges:      [dynamic]Pool_Range, // else the rows that changed since the last upload
	material_capacity:    int,
	material_buffer:      rhi.Buffer,

	viewmodels:           [OWNER_SLOTS]f32, // the field of view of the viewmodel of each local slot (scene_set_viewmodels)
	viewmodel_instances:  [dynamic]Viewmodel_Instance, // viewmodel.odin
	viewmodel_cameras:    [OWNER_SLOTS]Camera, // of each local slot, the camera its viewmodel is placed for in this frame
	displaced:            map[Instance_Key]Mesh_Handle, // the poses of the instances whose material programs move their vertices (displace.odin)
	displaced_stale:      bool, // an instance may need a pose it lacks or have one it no longer needs: displaced_reconcile
	batch:                Batch_State,

	lights:               [dynamic]Gpu_Light,
	light_shadowless:     [dynamic]bool, // of each light, whether it casts no shadows (Light_Desc.shadowless)
	light_capacity:       int,
	dynamic_light_capacity: int, // lights the tail of light_buffer holds after its header, past light_capacity (frame_dynamic_lights)
	light_buffer:         rhi.Buffer,
	lights_dirty:         bool,                // every light goes to the GPU
	light_ranges:         [dynamic]Pool_Range, // else the lights that changed since the last upload
	lights_changed:       bool, // a light came, went or changed since the last frame began
	lights_scale:         f32,  // render units per nit the lights are in: the light scale, or the one before a world started without light
	light_revision:       u64,  // counts the sets of lights: an index means the same light while it holds
	light_scale:          f32,  // render units per nit (light_scale_of)
	light_key:            f32,  // what the strongest local light gives a white surface a metre away that faces it, nits
	exposure:             Exposure, // of the views whose camera has no exposure of its own (Exposure.own)
	indirect:             f32,      // what multiplies the light the surroundings give (scene_set_indirect)
	sun:                  Sun_Desc,
	environment:          Environment,

	cull:                 Cull_State,
	maps:                 Map_State,
	local:                Local_Lights,
	lighting:             Light_State,
	refused:              Scene_Refused,
	bounds_min:           Vec3,
	bounds_max:           Vec3,
	has_bounds:           bool,
	bounds_stale:         bool, // instances came, went, moved or hid: bounds_settle updates bounds_min/max once
	triangle_total:       u64,
}

// What there was no memory for, for renderer_stats().problem.
@(private)
Scene_Refused :: struct {
	values: int, // instances left without what they alone show
}

// How many instances were left without what they alone show, for lack of memory.
scene_values_refused :: proc(r: ^Renderer) -> int {return r.scene.refused.values}

// The tables of the scene grow in the allocator of the renderer. False
// without memory for the lists of a fixed size.
scene_init :: proc(r: ^Renderer) -> bool {
	s := &r.scene
	a := r.allocator
	geometry_init(r)
	table_init(&s.mesh_rows, a)
	table_init(&s.values, a)
	table_init(&s.draws, a)
	table_init(&s.items, a)
	s.meshes = make([dynamic]Mesh_Record, a)
	s.free_meshes = make([dynamic]u32, a)
	s.skinned = make([dynamic]Mesh_Handle, a)
	s.colors = make([dynamic]Colors_Range, a)
	s.instance_items = make([dynamic]Pool_Range, a)
	entries_init(r)
	blend_init(r)
	s.light_scale, s.lights_scale = 1, 1
	s.indirect = 1
	s.instances = make([dynamic]Gpu_Instance, a)
	s.instance_next = make([dynamic]i32, a)
	s.instance_prev = make([dynamic]i32, a)
	s.overlays = make([dynamic]Instance_Overlays, a)
	s.materials = make([dynamic]Gpu_Material_Row, a)
	errors: [2]mem.Allocator_Error
	s.material_ranges, errors[0] = make([dynamic]Pool_Range, 0, MATERIAL_RANGES_MAX + 1, a)
	s.instance_keys = make([dynamic]Instance_Key, a)
	s.viewmodel_instances = make([dynamic]Viewmodel_Instance, a)
	s.displaced = make(map[Instance_Key]Mesh_Handle, a)
	s.material_versions = make([dynamic]u32, a)
	batches_init(r)
	local_lights_init(r)
	s.touched = make([dynamic]u64, a)
	s.lights = make([dynamic]Gpu_Light, a)
	s.light_shadowless = make([dynamic]bool, a)
	s.light_ranges, errors[1] = make([dynamic]Pool_Range, 0, LIGHT_RANGES_MAX + 1, a)
	return errors == {}
}

// The buffers of the tables that are written whole, large enough for the
// scene: the instances with the rows of the batches after them, the materials
// and the lights.
@(private)
ensure_scene_capacity :: proc(r: ^Renderer) -> bool {
	s := &r.scene
	d := r.device
	instances := len(s.instances) + len(s.batch.rows)
	if s.instance_buffer == 0 || instances > s.instance_capacity {
		if s.instance_buffer != 0 {rhi.buffer_destroy(d, s.instance_buffer)}
		s.instance_capacity = max(instances + instances / 2, 1024)
		s.instance_buffer = rhi.buffer_create(d, {size = u64(s.instance_capacity) * size_of(Gpu_Instance), usage = {.Storage, .Transfer_Dst}, name = "instances"})
		s.instances_dirty = true
	}
	if s.material_buffer == 0 || len(s.materials) > s.material_capacity {
		if s.material_buffer != 0 {rhi.buffer_destroy(d, s.material_buffer)}
		s.material_capacity = max(len(s.materials) + len(s.materials) / 2, 256)
		s.material_buffer = rhi.buffer_create(d, {size = u64(s.material_capacity) * size_of(Gpu_Material_Row), usage = {.Storage, .Transfer_Dst}, name = "materials"})
		s.materials_dirty = true
	}
	if s.light_buffer == 0 || len(s.lights) > s.light_capacity || dynamic_lights_wanted(r) > s.dynamic_light_capacity {
		if s.light_buffer != 0 {rhi.buffer_destroy(d, s.light_buffer)}
		s.light_capacity = max(len(s.lights) + len(s.lights) / 2, 64)
		s.dynamic_light_capacity = dynamic_lights_wanted(r)
		rows := s.light_capacity + (s.dynamic_light_capacity + 1 if s.dynamic_light_capacity > 0 else 0)
		s.light_buffer = rhi.buffer_create(d, {size = u64(rows) * size_of(Gpu_Light), usage = {.Storage, .Transfer_Dst}, name = "lights"})
		s.lights_dirty = true
	}
	ok := s.instance_buffer != 0 && s.material_buffer != 0 && s.light_buffer != 0
	if !ok {set_error(r, "scene buffers: %s", rhi.device_error(d))}
	return ok
}

// Names the world the next frames show and whose scene the renderer is given
// from now on: another one, or fresh, starts with a light scale of its own,
// that of the lights, the sun and the sky it has in its first frame. Every
// view starts its histories again.
scene_world :: proc(r: ^Renderer, world: u64, fresh := false) {
	if !r.world_known || fresh || world != r.world_key {
		r.scene.light_scale = 0
		r.scene.lights_changed = true
	}
	r.world_key, r.world_known, r.world_switched = world, true, true
	r.light_rescale = 0
	renderer_camera_cut(r)
	for view in views_all(r) {view.ev100_known = false}
}

// Records the uploads of what changed of the scene, and the poses it moves.
@(private)
upload_scene :: proc(r: ^Renderer, cmd: ^rhi.Command_List) -> bool {
	s := &r.scene
	bounds_settle(s)
	zone := render_zone_begin(r, "geometry")
	ok := geometry_record(r, cmd)
	base.profile_end(zone)
	// What the frame's transient memory has no room for stays dirty and goes
	// with the next frame: the GPU never falls behind the scene unnoticed.
	if s.materials_dirty || len(s.material_ranges) > 0 {
		s.scatters = false
		for &m in s.materials {s.scatters ||= asset.Material_Layer.Subsurface in transmute(asset.Material_Layers)m.layers}
	}
	if s.materials_dirty {
		if upload_transient(r, cmd, s.materials[:], s.material_buffer) {
			s.materials_dirty = false
			clear(&s.material_ranges)
		} else {ok = false}
	} else if len(s.material_ranges) > 0 {
		if upload_ranges(r, cmd, s.materials[:], s.material_ranges[:], s.material_buffer) {clear(&s.material_ranges)} else {ok = false}
	}
	if s.instances_dirty {
		if upload_transient(r, cmd, s.instances[:], s.instance_buffer) && batches_upload(r, cmd, true) {
			s.instances_dirty = false
			touched_settle(s)
		} else {ok = false}
	} else {
		if !batches_upload(r, cmd, false) {ok = false}
		if s.touched_count > 0 {
			if upload_touched(r, cmd) {touched_settle(s)} else {ok = false}
		}
	}
	// What lists the draws of the scene makes those it lacks: before they are uploaded and counted.
	items_settle(r)
	ok &&= entries_settle(r, cmd) && meshes_upload(r, cmd) && table_upload(r, cmd, &s.items, "cull items")
	ok &&= lights_upload(r, cmd)
	dynamic_lights_settle(r, cmd)
	zone = render_zone_begin(r, "poses")
	// The programs of the instances read the tables just uploaded.
	ok = ok && poses_record(r, cmd) && displaced_record(r, cmd)
	base.profile_end(zone)
	return ok
}

// What the scene could not do, and how to avoid it; "" when nothing.
@(private)
scene_problem :: proc(r: ^Renderer, buffer: []u8) -> string {
	if problem := geometry_problem(r); problem != "" {return problem}
	if n := r.scene.refused.values; n > 0 {
		return fmt.bprintf(buffer, "there was no memory for what %d instances alone show: they show their mesh as it is", n)
	}
	return ""
}

scene_destroy :: proc(r: ^Renderer) {
	s := &r.scene
	d := r.device
	meshes_clear(r)
	batches_destroy(r)
	entries_destroy(r)
	blend_destroy(r)
	cull_destroy(r)
	maps_destroy(r)
	local_lights_destroy(r)
	light_destroy(r)
	geometry_destroy(r)
	table_destroy(r, &s.mesh_rows)
	table_destroy(r, &s.values)
	table_destroy(r, &s.draws)
	table_destroy(r, &s.items)
	for buffer in ([]rhi.Buffer{s.instance_buffer, s.material_buffer, s.light_buffer}) {if buffer != 0 {rhi.buffer_destroy(d, buffer)}}
	delete(s.meshes); delete(s.free_meshes); delete(s.skinned); delete(s.colors); delete(s.instance_items)
	delete(s.instances); delete(s.instance_next); delete(s.instance_prev); delete(s.overlays); delete(s.instance_keys)
	delete(s.touched); delete(s.materials); delete(s.material_ranges); delete(s.material_versions)
	delete(s.viewmodel_instances); delete(s.displaced)
	delete(s.lights); delete(s.light_shadowless); delete(s.light_ranges)
	s^ = {}
}
