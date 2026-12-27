package mirai_render

import "mirai:rhi"
import "mirai:std/base"

// Surface programs that move vertices (`//! vertex`, Program_Vertex). An
// unposed instance whose materials have one acquires a displaced Pose_Slot
// (Pose_Slot.displaced_owned). A posed instance (skinned and/or externally
// deformed) runs the vertex hook in place AFTER skin.comp and AFTER .Geometry
// external deformers, before the single pose_bounds.comp + ray refit!

@(private)
Instance_Vertex :: struct {
	moves, timed: bool,
	reach:        f32, // the largest of its programs, in the space of the mesh
	inputs:       u64, // what its vertices are moved from
}

// What the programs of the materials of an instance of mesh do to its vertices.
@(private)
instance_vertex :: proc(r: ^Renderer, mesh: Mesh_Record, material: u32, palette: []u32, values: u32 = 0) -> (v: Instance_Vertex) {
	s := &r.scene
	v.inputs = base.HASH_SEED
	given := values
	for word in instance_block_rows(instance_material_values_block(s, given)) {v.inputs = base.hash_mix(v.inputs, u64(word))}
	for packed in s.indices[mesh.slot_word:][:mesh.slot_count] {
		row := instance_row(packed, material, palette)
		if int(row) >= len(s.materials) || s.materials[row].program_id == 0 {continue}
		mat := &s.materials[row]
		program := program_of_id(r, mat.program_id)
		if program == nil || program.domain != .Surface || !program.vertex.declared {continue}
		v.moves = true
		v.timed ||= .Time in program.vertex.reads
		reach := program.vertex.reach
		if offset := program.vertex.reach_offset; offset >= 0 {
			words := transmute([PROGRAM_PARAMETER_BYTES / 4]u32)mat.custom_params
			reach = transmute(f32)words[offset / 4]
			if shown := instance_row_words(s, given, row); shown != nil {reach = transmute(f32)shown[PARAMETERS_AT + int(offset / 4)]}
			if !(reach >= 0) || reach > 1e30 {reach = 0}
		}
		v.reach = max(v.reach, reach)
		version := s.material_versions[row] if int(row) < len(s.material_versions) else 0
		v.inputs = base.hash_mix(base.hash_mix(v.inputs, u64(row)), u64(version))
	}
	return
}

// Whether a Pose_Handle is owned by displace.odin for an unposed instance.
@(private)
pose_displaced :: proc "contextless" (s: ^Scene_State, handle: Pose_Handle) -> bool {
	p := pose_get(s, handle)
	return p != nil && p.displaced_owned
}

// The pose an instance shows: its explicit Pose_Handle if given, or its
// displaced Pose_Handle when its programs move vertices and it already has one.
@(private)
displaced_pose :: proc(r: ^Renderer, desc: Instance_Desc) -> Pose_Handle {
	s := &r.scene
	if desc.pose != 0 {return desc.pose}
	source := s.meshes[desc.mesh]
	material := u32(desc.material) if desc.material != 0 && int(desc.material) < len(s.materials) else GPU_NONE
	slots := desc.slot_materials
	for &row in slots {if row > u32(len(s.materials)) {row = 0}}
	wants := instance_vertex(r, source, material, slots[:]).moves
	pose, has := s.displaced[Instance_Key{desc.object_id, desc.copy_owner, desc.copy_variant}]
	if has && wants && pose_displaced(s, pose) && pose_get(s, pose).source == desc.mesh {return pose}
	if has || wants {s.displaced_stale = true}
	return 0
}

// Creates a displaced-owned Pose_Slot for an unposed instance whose programs move vertices.
@(private)
displaced_create :: proc(r: ^Renderer, source: Mesh_Handle) -> (Pose_Handle, bool) {
	s := &r.scene
	if int(source) >= len(s.meshes) || mesh_pending(s, u32(source)) {return 0, false}
	handle, ok := pose_slot_alloc(r, source, 0, false, false)
	if !ok {return 0, false}
	p := pose_get(s, handle)
	p.displaced_owned = true
	return handle, true
}

// Attaches or detaches a displaced Pose_Handle on instance index.
@(private = "file")
displaced_swap :: proc(r: ^Renderer, index: u32, pose: Pose_Handle) {
	s := &r.scene
	inst := &s.instances[index]
	mesh := inst.meta.x & INSTANCE_MESH_MASK
	pose_link_instance(s, index, pose)
	p := pose_get(s, pose)
	inst.pose_slot = p.header_word if p != nil else GPU_NONE
	cut := p.ray_cut if p != nil else u32(ray_cut_always(s.meshes[mesh]))
	inst.meta.x = mesh | cut << INSTANCE_RAY_SHIFT | inst.meta.x & (INSTANCE_UNSHADOWED | INSTANCE_VIEWMODEL | INSTANCE_FLAG_GLASS)
	s.ray_cuts_stale = true
	if !pose_instance_box(s, index) {
		instance_touch(s, index)
	}
	s.tlas_moved, s.tlas_dirty, s.bounds_stale = true, true, true
}

// Gives each unposed instance whose programs move its vertices a displaced Pose_Slot,
// detaches it from those that no longer need one, and frees unused displaced poses.
@(private)
displaced_reconcile :: proc(r: ^Renderer) {
	s := &r.scene
	s.displaced_stale = false
	swapped := false
	for i in 0 ..< len(s.instances) {
		inst := s.instances[i]
		mesh := inst.meta.x & INSTANCE_MESH_MASK
		if instance_absent(inst) || int(mesh) >= len(s.meshes) {continue}
		cur_pose := s.instance_pose[i] if i < len(s.instance_pose) else 0
		if cur_pose != 0 && !pose_displaced(s, cur_pose) {continue}
		has := cur_pose != 0
		source := Mesh_Handle(mesh)
		wants := instance_vertex(r, s.meshes[mesh], inst.meta.y, instance_slots(s, inst.material_values)).moves
		if has == wants {continue}
		if has {
			displaced_swap(r, u32(i), 0)
			swapped = true
			continue
		}
		key := s.instance_keys[i]
		pose, found := s.displaced[key]
		if found && !(pose_displaced(s, pose) && pose_get(s, pose).source == source && pose_get(s, pose).first_instance < 0) {
			if pose_displaced(s, pose) && pose_get(s, pose).first_instance < 0 {pose_remove(r, pose)}
			delete_key(&s.displaced, key)
			found = false
		}
		if !found {
			made, ok := displaced_create(r, source)
			if !ok {
				s.displaced_stale ||= mesh_pending(s, u32(source))
				continue
			}
			pose = made
			s.displaced[key] = pose
		}
		displaced_swap(r, u32(i), pose)
		swapped = true
	}
	gone := make([dynamic]Instance_Key, context.temp_allocator)
	for key, pose in s.displaced {
		p := pose_get(s, pose)
		if p == nil || !p.displaced_owned || p.first_instance < 0 {append(&gone, key)}
	}
	for key in gone {
		if pose := s.displaced[key]; pose_displaced(s, pose) {pose_remove(r, pose)}
		delete_key(&s.displaced, key)
	}
	if swapped {instances_moved(s)}
}

// Before the boxes of the poses: reconciles displaced poses and detects input
// changes on both displaced-owned poses and skinned/external poses with //! vertex.
// The time is an input of the latter alone: a displaced pose whose programs read
// it sways (Pose_Slot.sways), updated within the deformation radius (pose_sway).
@(private)
displaced_prepare :: proc(r: ^Renderer) {
	s := &r.scene
	if s.displaced_stale {displaced_reconcile(r)}
	for handle in s.pose_active {
		p := pose_get(s, handle)
		if p == nil || int(p.source) >= len(s.meshes) {continue}
		v: Instance_Vertex
		if index := p.first_instance; index >= 0 {
			inst := &s.instances[index]
			v = instance_vertex(r, s.meshes[p.source], inst.meta.y, instance_slots(s, inst.material_values), inst.material_values)
			for row in inst.world {for value in row {v.inputs = base.hash_mix(v.inputs, u64(transmute(u32)value))}}
			for row in inst.prev_world {for value in row {v.inputs = base.hash_mix(v.inputs, u64(transmute(u32)value))}}
			if v.timed && !p.displaced_owned {v.inputs = base.hash_mix(v.inputs, u64(transmute(u32)r.time) << 32 | u64(transmute(u32)r.previous_time))}
		}
		p.sways = p.displaced_owned && v.timed
		// Only a sway with conservative rest bounds can cast at rest in distant sun levels.
		if at_rest := p.sways && v.reach > 0; at_rest != (p.flags & POSE_FLAG_SWAYS != 0) {
			p.flags ~= POSE_FLAG_SWAYS
			pose_header_write(s, p)
		}
		if !p.displaced_owned && v.moves != p.moves {
			p.moves = v.moves
			p.dirty, p.retrace = true, true
		}
		if v.reach != p.reach {
			p.reach = v.reach
			p.bounds_dirty = true
			p.dirty ||= !p.displaced_owned
		}
		if !v.moves || v.inputs == p.inputs {continue}
		p.inputs = v.inputs
		p.dirty = true
		p.settle = !p.fresh
		p.retrace = true
	}
}

// surface_vertices.comp
@(private = "file")
Displace_Params :: struct {
	mesh, clusters, instance, program:          u32,
	input, output, input_before, output_before: u32,
	before:                                     u32, // 0 none, 1 copy output->output_before, 2 transform input_before->output_before
	time, previous_time:                        f32,
	first_cluster:                              u32,
	origin:                                     [4]i32,
	first_vertex, pad0, pad1, pad2:             u32,
}

// Runs AFTER skin.comp and AFTER stage_run(.Geometry) external deformers, and
// right BEFORE poses_refit (pose_bounds.comp + ray refit).
@(private)
displaced_record :: proc(r: ^Renderer, cmd: ^rhi.Command_List, constants: rhi.Transient) -> bool {
	s := &r.scene
	begun := false
	for handle in s.pose_active {
		p := pose_get(s, handle)
		if p == nil || !p.active_frame || p.first_instance < 0 || mesh_pending(s, u32(p.source)) {continue}
		if p.displaced_owned {
			if !p.dirty {continue}
		} else if !p.moves || !(p.dirty || p.settle) {
			continue
		}
		// On pure settle for a posed mesh with preserved previous, skip re-running vertex hook.
		if !p.dirty && (p.has_external || p.moves) && !p.fresh {continue}
		mesh := s.meshes[p.source]
		index := u32(p.first_instance)
		palette := instance_slots(s, s.instances[index].material_values)
		material := s.instances[index].meta.y
		written := true
		last := u32(0)
		for {
			next := max(u32)
			for packed in s.indices[mesh.slot_word:][:mesh.slot_count] {
				row := instance_row(packed, material, palette)
				if int(row) >= len(s.materials) {continue}
				id := s.materials[row].program_id
				if id <= last || id >= next {continue}
				if program := program_of_id(r, id); program != nil && program.domain == .Surface && program.vertex.declared {next = id}
			}
			if next == max(u32) {break}
			last = next
			program := program_of_id(r, next)
			pipeline := program_compute(r, &r.vertex_stages, program^, "surface_vertices")
			if pipeline == 0 {written = false; continue}
			if !begun {
				begun = true
				rhi.cmd_timestamp(cmd, "surface vertices")
			}
			has_input := p.has_skin || p.has_external
			params := Displace_Params{
				mesh = u32(p.source),
				clusters = p.cluster_count,
				instance = index,
				program = next,
				input = p.posed_word if has_input else GPU_NONE,
				output = p.posed_word,
				input_before = GPU_NONE,
				output_before = p.previous_word,
				before = 1 if p.fresh else 0,
				time = r.time,
				previous_time = r.previous_time,
				first_cluster = p.first_cluster,
				origin = origin_cells(r.origin),
				first_vertex = p.first_vertex,
			}
			rhi.cmd_bind_pipeline(cmd, pipeline)
			rhi.cmd_bind_transient(cmd, SLOT_FRAME, constants)
			rhi.cmd_bind_buffer(cmd, SLOT_INSTANCES, s.instance_buffer)
			rhi.cmd_bind_buffer(cmd, SLOT_MESHES, s.mesh_buffer)
			rhi.cmd_bind_buffer(cmd, SLOT_VERTICES, s.vertex_buffer)
			rhi.cmd_bind_buffer(cmd, SLOT_INDICES, s.index_buffer)
			rhi.cmd_bind_buffer(cmd, SLOT_MATERIALS, s.material_buffer)
			rhi.cmd_bind_sampler(cmd, SLOT_MATERIAL_SAMPLER, r.material_sampler)
			set_params(cmd, &params)
			rhi.cmd_dispatch(cmd, params.clusters, 1)
		}
		if written {
			p.displaced_pending = false
		} else {
			p.displaced_pending = true
			p.inputs = 0
		}
	}
	if begun {
		rhi.cmd_barrier_buffer(cmd, s.vertex_buffer, .Shader_Write)
	}
	return true
}

// The programs of the shaders changed: re-check all instances and dirty displaced poses.
@(private)
displaced_programs_changed :: proc(r: ^Renderer) {
	s := &r.scene
	s.displaced_stale = true
	for handle in s.pose_active {
		if p := pose_get(s, handle); p != nil && (p.displaced_owned || p.moves) {p.inputs = 0}
	}
}
