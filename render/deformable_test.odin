package mirai_render

import "core:testing"
import "mirai:asset"
import mm "mirai:std/math"

// A deformable poses the vertices of its source in a Pose_Slot (current,
// previous, rest, and posed cluster bounds) without cloning source_mesh's
// topology, clusters, page tables, or indices.
@(test)
a_deformable_poses_level_0_of_its_source_in_its_own_vertices :: proc(t: ^testing.T) {
	r:=new(Renderer);defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	SIDE :: 33
	vertices := make([]asset.Vertex, SIDE * SIDE, context.temp_allocator)
	for &v, i in vertices {
		x, z := f32(i % SIDE), f32(i / SIDE)
		v = {position = {x, 0.3 * f32((i * 7) % 5), z}, normal = mm.normal_pack({0, 1, 0}), color = 0xffffffff, tangent = mm.tangent_pack({1, 0, 0}, 1), uv = {x / SIDE, z / SIDE}}
	}
	indices := make([dynamic]u32, context.temp_allocator)
	for z in 0 ..< SIDE - 1 {
		for x in 0 ..< SIDE - 1 {
			a := u32(z * SIDE + x)
			append(&indices, a, a + SIDE, a + 1, a + 1, a + SIDE, a + SIDE + 1)
		}
	}
	g: asset.Mesh_Geometry
	if !testing.expect(t, asset.mesh_build_dag({vertices = vertices}, indices[:], &g, context.temp_allocator)) {return}
	source, added := mesh_add_geometry(r, g, {0})
	if !testing.expect(t, added) {return}
	original := r.scene.meshes[source]
	mesh_count_before := len(r.scene.meshes)
	testing.expect(t, original.level_count >= 2, "the grid has a DAG")
	// Asked for level 0 alone, as what its topology drives does.
	testing.expect(t, !first(deformable_create(r, source, 1, true)), "level 0 alone starts at level 0")
	pose, made := deformable_create(r, source, level0_only = true)
	if !testing.expect(t, made) {return}
	testing.expect_value(t, len(r.scene.meshes), mesh_count_before)
	p := pose_get(&r.scene, pose)
	if !testing.expect(t, p != nil) {return}
	count, clusters := level0_vertices(&r.scene, original)
	testing.expect(t, p.flags & POSE_FLAG_LEVEL0 != 0 && p.vertices_posed == count && count < original.vertex_count)
	testing.expect_value(t, p.vertex_span, 2 * count * POSED_WORDS + clusters * POSED_BOUNDS_WORDS)
	testing.expect_value(t, p.rest_span, count * POSED_WORDS)
	testing.expect(t, p.header_word != GPU_NONE)
	written, rest, posed, row, known := deformable_vertices(r, pose)
	testing.expect_value(t, row, u32(source))
	testing.expect(t, known && posed == count && written == p.posed_word && rest == p.rest_word)
	testing.expect_value(t, gpu_pose(p^).previous_word, written + count * POSED_WORDS)
	testing.expect(t, pose_remove(r, pose))
	testing.expect(t, !pose_valid(r, pose))
	// Not asked, it poses every level; locked later it holds level 0 in the words it has.
	every, every_made := deformable_create(r, source)
	if !testing.expect(t, every_made) {return}
	testing.expect(t, !pose_valid(r, pose), "the handle of the pose that left names no other in its slot")
	q := pose_get(&r.scene, every)
	span := q.vertex_span
	testing.expect(t, q.flags & POSE_FLAG_LEVEL0 == 0 && q.vertices_posed == original.vertex_count && q.cluster_count == original.cluster_count)
	q.fresh, q.dirty = false, false
	testing.expect(t, pose_level0_lock(r, every) && pose_level0_lock(r, every))
	testing.expect(t, q.flags & POSE_FLAG_LEVEL0 != 0 && q.vertices_posed == count && q.cluster_count == clusters && q.vertex_span == span)
	testing.expect(t, q.fresh && q.dirty && q.ray_cut == 0 && q.ray_cut_pinned, "it is posed again, and its rays stay at level 0")
	testing.expect_value(t, gpu_pose(q^).previous_word, q.posed_word + original.vertex_count * POSED_WORDS)
	testing.expect(t, pose_remove(r, every))
}

// Rays trace a pose with the cut of the instance nearest the eye that shows it, by the
// distances of an unposed one, and a change of cut gives back what the one before held.
@(test)
a_pose_traces_level_0_near_the_eye_and_coarser_cuts_far_away :: proc(t: ^testing.T) {
	r := new(Renderer);defer free(r)
	r.allocator, r.settings = context.allocator, DEFAULT_SETTINGS
	scene_init(r)
	defer scene_destroy(r)
	SIDE :: 65
	vertices := make([]asset.Vertex, SIDE * SIDE, context.temp_allocator)
	for &v, i in vertices {
		x, z := f32(i % SIDE), f32(i / SIDE)
		v = {position = {x, 0.3 * f32((i * 7) % 5), z}, normal = mm.normal_pack({0, 1, 0}), color = 0xffffffff, tangent = mm.tangent_pack({1, 0, 0}, 1), uv = {x / SIDE, z / SIDE}}
	}
	indices := make([dynamic]u32, context.temp_allocator)
	for z in 0 ..< SIDE - 1 {
		for x in 0 ..< SIDE - 1 {
			a := u32(z * SIDE + x)
			append(&indices, a, a + SIDE, a + 1, a + 1, a + SIDE, a + SIDE + 1)
		}
	}
	g: asset.Mesh_Geometry
	if !testing.expect(t, asset.mesh_build_dag({vertices = vertices}, indices[:], &g, context.temp_allocator)) {return}
	source, added := mesh_add_geometry(r, g, {0})
	if !testing.expect(t, added) {return}
	s := &r.scene
	m := s.meshes[source]
	if !testing.expectf(t, m.ray_count >= 3, "the mesh has %d cuts", m.ray_count) {return}
	whole, whole_made := deformable_create(r, source)
	coarse, coarse_made := deformable_create(r, source, 1)
	pinned, pinned_made := deformable_create(r, source)
	if !testing.expect(t, whole_made && coarse_made && pinned_made) {return}
	testing.expect(t, pose_ray_cut_set(r, pinned, 1))
	at :: proc(x: f32) -> Mat4 {m := Mat4(1);m[0, 3] = x;return m}
	FAR :: f32(1e6)
	descs := [6]Instance_Desc{
		{object_id = 1, mesh = source, pose = whole, transform = at(0)},
		{object_id = 2, mesh = source, pose = whole, transform = at(FAR)},
		{object_id = 3, mesh = source, pose = whole, transform = at(-FAR), hidden = true},
		{object_id = 4, mesh = source, pose = coarse, transform = at(0)},
		{object_id = 5, mesh = source, pose = pinned, transform = at(0)},
		{object_id = 6, mesh = source, transform = at(0)},
	}
	if !testing.expect(t, scene_update(r, 0, descs[:])) {return}
	p, c, held := pose_get(s, whole), pose_get(s, coarse), pose_get(s, pinned)
	last := m.ray_count - 1
	finest := c.ray_cut
	testing.expect(t, p.ray_cut == 0 && finest >= 1 && finest == pose_ray_cut_finest(s, m, c.first_cluster), "a new pose traces the finest cut it holds")
	// Where cut 1 starts to serve, by the error rays may leave there.
	serves := ray_cut_distance(r.settings, m.rays[1].error)
	Step :: struct {name: string, x: f32, whole, coarse: u32}
	steps := []Step{
		{"beside it", 0, 0, finest},
		{"short of where cut 1 serves", -serves * 0.9, 0, finest},
		{"far from every one that shows", -FAR, last, last},
		{"beside the other that shows it", FAR, 0, last},
		{"far again", -FAR, last, last},
		{"beside it again", 0, 0, finest},
	}
	nodes, triangles := 0, 0
	for round in 0 ..< 3 {
		for step in steps {
			r.frame += 1
			ray_cuts_update(r, {step.x, 0, 0})
			testing.expectf(t, p.ray_cut == step.whole && c.ray_cut == step.coarse, "%s: cuts %d and %d", step.name, p.ray_cut, c.ray_cut)
			testing.expect_value(t, p.triangle_count, m.rays[p.ray_cut].triangle_count)
			testing.expect(t, held.ray_cut == 1, "a pinned cut stays")
			for index in 0 ..< 2 {testing.expect_value(t, s.instances[index].meta.x >> INSTANCE_RAY_SHIFT & 3, p.ray_cut)}
			if step.x == 0 {testing.expect_value(t, s.instances[5].meta.x >> INSTANCE_RAY_SHIFT & 3, p.ray_cut)}
		}
		if round == 0 {nodes, triangles = len(s.blas_nodes), len(s.blas_triangles)}
	}
	testing.expect(t, len(s.blas_nodes) == nodes && len(s.blas_triangles) == triangles, "the cuts it left are taken again")
	for pose in ([3]Pose_Handle{whole, coarse, pinned}) {testing.expect(t, pose_remove(r, pose))}
}

@(private = "file")
first :: proc(handle: Pose_Handle, ok: bool) -> bool {return ok}

// An instance whose material program moves vertices gets a Pose_Slot over its
// shared source mesh, kept while it keeps its identity, mesh and program, with
// a box grown by the reach the program reads from its parameters; the pose
// goes when the instance goes or its material stops moving vertices.
@(test)
an_instance_whose_program_moves_vertices_shows_a_pose_of_its_own :: proc(t: ^testing.T) {
	r := new(Renderer); defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	defer program_catalog_destroy(&r.programs)
	source, pieces, ready := moved_grid(t, r)
	if !ready {return}
	moving := DEFAULT_MATERIAL
	moving.program_id = pieces.id
	moving.custom_params = program_defaults(pieces)
	testing.expect(t, program_parameter_set(&moving.custom_params, program_parameter(pieces, "reach"), {0.5, 0, 0, 0}))
	materials_set(r, {moving, DEFAULT_MATERIAL})
	s := &r.scene
	desc := Instance_Desc{object_id = 1, mesh = source, transform = Mat4(1), material = 1, tint = {1, 1, 1}}
	scene_given(r, {desc}, nil, {}, {})
	displaced_prepare(r)
	pose := s.instance_pose[0]
	if !testing.expect(t, pose != 0 && Mesh_Handle(s.instances[0].meta.x & INSTANCE_MESH_MASK) == source && pose_displaced(s, pose), "the instance attaches a pose slot over its shared source mesh") {return}
	p := pose_get(s, pose)
	testing.expect(t, p != nil && p.source == source && p.fresh && p.dirty && len(s.displaced) == 1)
	testing.expect_value(t, p.previous_word, p.posed_word + p.vertices_posed * POSED_WORDS)
	skins_bounds(r)
	testing.expect_value(t, s.instances[0].bounds_min.xyz, s.meshes[source].bounds_min - 0.5)
	testing.expect_value(t, s.instances[0].bounds_max.xyz, s.meshes[source].bounds_max + 0.5)
	// Another reach grows its box; the same scene keeps its pose.
	testing.expect(t, program_parameter_set(&moving.custom_params, program_parameter(pieces, "reach"), {1, 0, 0, 0}))
	p.inputs = 0
	materials_update(r, {moving, DEFAULT_MATERIAL}, {1})
	displaced_prepare(r)
	testing.expect(t, p.dirty && p.inputs != 0)
	skins_bounds(r)
	testing.expect_value(t, s.instances[0].bounds_max.xyz, s.meshes[source].bounds_max + 1)
	// A reach the instance gives over its row grows its box alone and moves its pose again: the row stays.
	further := moving
	testing.expect(t, program_parameter_set(&further.custom_params, program_parameter(pieces, "reach"), {2, 0, 0, 0}))
	given: Instance_Material_Values
	instance_material_values_hold(r, &given, 1, moving, further)
	version := s.material_versions[1]
	p.dirty = false
	testing.expect(t, scene_tint(r, {0}, {{1, 1, 1}}, {{}}, {given}))
	displaced_prepare(r)
	testing.expect(t, p.dirty && s.material_versions[1] == version)
	skins_bounds(r)
	testing.expect_value(t, s.instances[0].bounds_max.xyz, s.meshes[source].bounds_max + 2)
	testing.expect(t, scene_tint(r, {0}, {{1, 1, 1}}, {{}}, {{}}))
	displaced_prepare(r)
	skins_bounds(r)
	testing.expect_value(t, s.instances[0].bounds_max.xyz, s.meshes[source].bounds_max + 1)
	scene_given(r, {desc}, nil, {}, {})
	displaced_prepare(r)
	testing.expect_value(t, s.instance_pose[0], pose)
	// A material that moves nothing gives it its mesh back, and the pose goes.
	plain := DEFAULT_MATERIAL
	materials_update(r, {plain, DEFAULT_MATERIAL}, {1})
	displaced_prepare(r)
	testing.expect_value(t, s.instance_pose[0], Pose_Handle(0))
	testing.expect(t, len(s.displaced) == 0 && !pose_valid(r, pose))
	testing.expect_value(t, s.instances[0].bounds_max.xyz, s.meshes[source].bounds_max)
	// Moving again it takes a new pose, which goes with the instance.
	materials_update(r, {moving, DEFAULT_MATERIAL}, {1})
	displaced_prepare(r)
	testing.expect(t, pose_displaced(s, s.instance_pose[0]) && len(s.displaced) == 1)
	other := desc
	other.object_id = 2
	testing.expect(t, scene_update(r, 0, {other}))
	displaced_prepare(r)
	moved := s.instance_pose[0]
	testing.expect(t, pose_displaced(s, moved) && len(s.displaced) == 1, "another identity, another pose: the first goes")
	scene_given(r, {}, nil, {}, {})
	displaced_prepare(r)
	testing.expect(t, len(s.displaced) == 0 && !pose_valid(r, moved))
}

// What a frame that moved, traced and measured a pose leaves of it (poses_refit).
@(private = "file")
pose_settled :: proc(p: ^Pose_Slot) {
	p.dirty, p.retrace, p.settle, p.fresh = false, false, false, false
}

// A time-only update within the deformation radius keeps a bounded pose's
// rays and boxes. Other inputs, untimed poses and deformers update both.
@(test)
a_sway_keeps_its_rays_and_boxes_and_moves_in_range_even_without_wind :: proc(t: ^testing.T) {
	r := new(Renderer); defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	defer program_catalog_destroy(&r.programs)
	source, pieces, ready := moved_grid(t, r)
	if !ready {return}
	pieces.vertex.reads += {.Time}
	swaying := DEFAULT_MATERIAL
	swaying.program_id = pieces.id
	swaying.custom_params = program_defaults(pieces)
	testing.expect(t, program_parameter_set(&swaying.custom_params, program_parameter(pieces, "reach"), {0.5, 0, 0, 0}))
	materials_set(r, {swaying, DEFAULT_MATERIAL})
	s := &r.scene
	desc := Instance_Desc{object_id = 1, mesh = source, transform = Mat4(1), material = 1, tint = {1, 1, 1}}
	scene_given(r, {desc}, nil, {}, {})
	displaced_prepare(r)
	pose := s.instance_pose[0]
	p := pose_get(s, pose)
	if !testing.expect(t, p != nil && pose_displaced(s, pose) && p.sways && p.reach == 0.5, "a displaced pose whose program reads the time sways") {return}
	testing.expect(t, gpu_pose(p^).flags & POSE_FLAG_SWAYS != 0, "only bounded sway can cast at rest in distant levels")
	eye := Vec3{1, 0, 1}
	near := []Camera{{position = eye}}
	far := []Camera{{position = {1000, 0, 1}}}
	job, queued := pose_bounds_job(p, 0)
	testing.expect(t, p.dirty && p.retrace && pose_traced(r, p, {eye}), "its first frame traces it")
	testing.expect(t, queued && job.rest == 1 && job.reach == 0.5, "and measures its boxes from where it rests, grown by its reach")
	testing.expect(t, !pose_traced(r, p, {eye}, false))
	pose_settled(p)
	_, queued = pose_bounds_job(p, 0)
	testing.expect(t, !queued && !pose_traced(r, p, {eye}, false))
	testing.expect(t, pose_traced(r, p, {eye}), "the first ray frame catches up a stationary sway")
	pose_settled(p)
	{
		// A whole window uses main even when it appears in the list of views.
		r.main.targets.full_width, r.main.targets.width = 800, 800
		r.main.targets.full_height, r.main.targets.height = 600, 600
		defer r.main.targets = {}
		away := Camera{position = {0, 0, 12}, forward = {0, 0, 1}, up = {0, 1, 0}, fov_y = 60}
		frame := Frame_Desc{views = {{camera = away, rect = {0, 0, 800, 600}}}}
		eyes: [VIEW_CAPACITY + TEXTURE_VIEW_CAPACITY + 2]Camera
		sides: [len(eyes)]mm.Frustum
		cams := frame_cameras(r, frame, &eyes, sides[:])
		testing.expect(t, !pose_active_in_frame(r, p, frame, cams, sides[:]), "a clean sway behind the view can sleep")
		testing.expect(t, pose_active_in_frame(r, p, frame, cams, nil), "a ray or shadow reader keeps it active")
		p.external_read = true
		testing.expect(t, pose_active_in_frame(r, p, frame, cams, sides[:]))
		p.external_read = false
		eyes[1] = away
		eyes[1].forward.z = -1
		sides[1] = pose_frustum(eyes[1], &r.main.targets)
		testing.expect(t, pose_active_in_frame(r, p, frame, eyes[:2], sides[:]), "visible to the second eye")
	}
	r.settings.deformation_distance = 30
	r.time = 0.001
	pose_sway(r, p, near)
	testing.expect(t, p.dirty && frame_cut(&r.settings).zw == Vec2{0, 30},
	               "timed motion and its shadows have a radius even at startup without wind")
	pose_settled(p)
	r.settings.wind = true
	for frame in 1 ..= 3 {
		r.previous_time, r.time = r.time, f32(frame) / 60
		displaced_prepare(r)
		testing.expect(t, !p.dirty, "the time is no input of a sway")
		pose_sway(r, p, near)
		testing.expectf(t, p.dirty && !p.retrace, "frame %d: the time moves it near", frame)
		_, queued = pose_bounds_job(p, 0)
		testing.expectf(t, !queued && !pose_traced(r, p, {eye}), "frame %d: but measures no box and traces nothing", frame)
		pose_settled(p)
	}
	r.previous_time, r.time = r.time, 1
	pose_sway(r, p, far)
	testing.expect(t, !p.dirty, "past the wind it keeps the sway it had")
	pose_sway(r, p, near)
	pose_settled(p)
	r.settings.wind = false
	pose_sway(r, p, far)
	testing.expect(t, p.dirty && !p.retrace, "wind off clears a frozen sway even when paused")
	pose_settled(p)
	r.time += 1
	pose_sway(r, p, far)
	testing.expect(t, !p.dirty, "a distant pose is cleared just once")
	pose_sway(r, p, near)
	testing.expect(t, p.dirty && frame_cut(&r.settings).zw == Vec2{0, 30},
	               "nearby timed motion still moves and casts without wind")
	pose_settled(p)
	pose_sway(r, p, near)
	testing.expect(t, !p.dirty, "paused motion needs no repeat evaluation")
	r.time += 1
	pose_sway(r, p, near)
	testing.expect(t, p.dirty && !p.retrace, "a timed effect continues while wind is off")
	pose_settled(p)
	r.settings.wind = true
	pose_sway(r, p, near)
	testing.expect(t, p.dirty && frame_cut(&r.settings).zw == Vec2{30, 30},
	               "wind back on restores the animated sun levels even while paused")
	pose_settled(p)
	pose_sway(r, p, near)
	testing.expect(t, !p.dirty, "a time that stands moves nothing")
	// What else it reads, where it stands, traces it again and measures its boxes.
	moved := desc
	moved.transform[0, 3] = 2
	testing.expect(t, scene_update(r, 0, {moved}))
	displaced_prepare(r)
	job, queued = pose_bounds_job(p, 0)
	testing.expect(t, p.dirty && p.retrace && pose_traced(r, p, {eye}) && queued && job.rest == 1, "a move traces it again and measures its boxes")
	pose_settled(p)
	// Without the time it moves only as its inputs do, and each move measures where its vertices are.
	pieces.vertex.reads -= {.Time}
	displaced_programs_changed(r)
	displaced_prepare(r)
	job, queued = pose_bounds_job(p, 0)
	testing.expect(t, !p.sways && p.dirty && pose_traced(r, p, {eye}), "what reads no time does not sway")
	testing.expect(t, gpu_pose(p^).flags & POSE_FLAG_SWAYS == 0, "static displacement casts its posed geometry")
	testing.expect(t, queued && job.rest == 0 && job.reach == 0, "its boxes are of where its vertices are")
	// A deformer moves its pose each frame: each is measured and traced.
	deformed, made := deformable_create(r, source)
	if !testing.expect(t, made) {return}
	held := desc
	held.object_id, held.pose = 2, deformed
	scene_given(r, {held}, nil, {}, {})
	displaced_prepare(r)
	q := pose_get(s, deformed)
	if !testing.expect(t, q != nil && q.has_external && q.first_instance >= 0 && !q.sways) {return}
	testing.expect(t, gpu_pose(q^).flags & POSE_FLAG_SWAYS == 0, "an external deformer keeps its pose at every shadow level")
	for frame in 0 ..< 2 {
		pose_settled(q)
		testing.expect(t, deformable_update(r, deformed, s.meshes[source].bounds_min, s.meshes[source].bounds_max + f32(frame)))
		q.retrace = false
		job, queued = pose_bounds_job(q, 0)
		testing.expectf(t, q.dirty && queued && job.rest == 0 && pose_traced(r, q, {eye}), "frame %d: a deformed pose is measured and traced", frame)
	}
	inst := &s.instances[q.first_instance]
	inst.meta.w |= INSTANCE_FLAG_BLENDED
	q.retrace = true
	testing.expect(t, !pose_traced(r, q, {eye}) && q.behind && !q.retrace)
	pose_settled(q)
	_, queued = pose_bounds_job(q, 0)
	testing.expect(t, !queued && !pose_traced(r, q, {eye}))
	append(&s.batch.rows, Gpu_Instance{pose_slot = q.header_word})
	testing.expect(t, pose_traced(r, q, {eye}), "a batch shares the deformed vertices")
	pop(&s.batch.rows)
	inst.meta.w &~= INSTANCE_FLAG_BLENDED
	testing.expect(t, pose_traced(r, q, {eye}), "a solid needs them even without another move")
	testing.expect(t, pose_remove(r, deformed))
}

// The rows a skin pool has to upload, and whether each is a row it holds.
@(private = "file")
skin_pool_dirty_rows :: proc(p: ^Skin_Pool($T)) -> (rows: int, held: bool) {
	held = true
	for range in p.dirty {
		rows += int(range.count)
		held &&= int(range.first) + int(range.count) <= len(p.data)
	}
	return
}

// A skin pool uploads only rows a skin holds, and keeps no free range past
// its rows: the joints and the morph weights of a pose that goes leave with
// it, changed since the last upload or not, from the end of the pool or from
// before the rows of others, whether others stay, none does, or others come
// before a frame is drawn, as when a game stops and is played again. Nor does
// a scene that drops its meshes leave the rows of their skins free.
@(test)
the_rows_of_a_skin_that_goes_are_not_uploaded :: proc(t: ^testing.T) {
	r := new(Renderer);defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	vertices: [4]asset.Vertex
	for &v, i in vertices {
		x, z := f32(i % 2), f32(i / 2)
		v = {position = {x, 0, z}, normal = mm.normal_pack({0, 1, 0}), color = 0xffffffff, tangent = mm.tangent_pack({1, 0, 0}, 1), uv = {x, z}}
	}
	g: asset.Mesh_Geometry
	if !testing.expect(t, asset.mesh_build_dag({vertices = vertices[:]}, {0, 2, 1, 1, 2, 3}, &g, context.temp_allocator)) {return}
	source, added := mesh_add_geometry(r, g, {0})
	if !testing.expect(t, added) {return}
	s := &r.scene
	JOINTS :: 2
	MORPHS :: 3
	influences := make([]Skin_Influence, s.meshes[source].vertex_count, context.temp_allocator)
	for &influence in influences {influence = test_two_joints(0.5)}
	morph := Morph_Data{ranges = make([]Morph_Range, len(influences), context.temp_allocator), count = MORPHS}
	palette := [JOINTS]Mat4{Mat4(1), Mat4(1)}
	palette[1][1, 3] = 1.5
	weights := [MORPHS]f32{0.25, 0.5, 1}
	poses := make([dynamic]Pose_Handle, context.temp_allocator)
	Case :: struct {
		name:              string,
		posed, gone, come: int, // skins posed, those of them that go, and those that come after
		first:             bool, // they go from the first posed, whose rows the pool keeps, and not from the last
		rows:              int, // skins whose rows the pool is left with
	}
	go :: proc(t: ^testing.T, r: ^Renderer, poses: ^[dynamic]Pose_Handle, c: Case) {
		for _ in 0 ..< c.gone {
			pose := poses[0] if c.first else poses[len(poses) - 1]
			ordered_remove(poses, 0 if c.first else len(poses) - 1)
			testing.expect(t, pose_remove(r, pose), c.name)
		}
	}
	for c in ([]Case {
			{"the last goes", 3, 1, 0, false, 2},
			{"the first goes", 3, 1, 0, true, 3},
			{"all go", 3, 3, 0, false, 0},
			{"all go and fewer come", 3, 3, 1, false, 1},
			{"all go and as many come", 2, 2, 2, false, 2},
		}) {
		for i in 0 ..< c.posed + c.come {
			if i == c.posed {go(t, r, &poses, c)}
			pose, made := skin_create(r, source, influences, JOINTS, morph)
			if !testing.expect(t, made, c.name) {return}
			append(&poses, pose)
			testing.expect(t, skin_update(r, pose, palette[:], morph_weights = weights[:]), c.name)
		}
		if c.come == 0 {go(t, r, &poses, c)}
		joints, joints_held := skin_pool_dirty_rows(&s.skin_joints)
		testing.expectf(t, joints_held && joints == len(poses) * JOINTS && len(s.skin_joints.data) == c.rows * JOINTS, "%s: %d joints of %d go, of %d poses", c.name, joints, len(s.skin_joints.data), len(poses))
		morphed, morphed_held := skin_pool_dirty_rows(&s.morph_weights)
		testing.expectf(t, morphed_held && morphed == len(poses) * MORPHS && len(s.morph_weights.data) == c.rows * MORPHS, "%s: %d morph weights of %d go, of %d poses", c.name, morphed, len(s.morph_weights.data), len(poses))
		for len(poses) > 0 {testing.expect(t, pose_remove(r, pop(&poses)), c.name)}
	}
	_, made := skin_create(r, source, influences, JOINTS, morph)
	if !testing.expect(t, made) {return}
	meshes_clear(r)
	testing.expect_value(t, len(s.skin_joints.free) + len(s.skin_influences.free) + len(s.morph_ranges.free) + len(s.morph_deltas.free) + len(s.morph_weights.free), 0)
}

// A pose traced by hardware asks for its first build, then refits, then a
// build again after SKIN_REBUILD_INTERVAL refits while the frame has
// rebuilds left; the counts of a frame are what it asked.
@(test)
a_pose_blas_is_built_refit_and_built_again_as_counted :: proc(t: ^testing.T) {
	Case :: struct {fresh, rebuilds_left: bool, refits, refits_after: int, op: Pose_Blas}
	cases := []Case{
		{fresh = true, rebuilds_left = true, refits = 0, refits_after = 1, op = .New},
		{fresh = true, rebuilds_left = false, refits = SKIN_REBUILD_INTERVAL, refits_after = SKIN_REBUILD_INTERVAL + 1, op = .New},
		{rebuilds_left = true, refits = SKIN_REBUILD_INTERVAL - 1, refits_after = SKIN_REBUILD_INTERVAL, op = .Refit},
		{rebuilds_left = true, refits = SKIN_REBUILD_INTERVAL, refits_after = 0, op = .Rebuilt},
		{rebuilds_left = false, refits = SKIN_REBUILD_INTERVAL, refits_after = SKIN_REBUILD_INTERVAL + 1, op = .Refit},
	}
	for c in cases {
		p := Pose_Slot{refits = c.refits}
		testing.expect_value(t, pose_blas_select(&p, c.fresh, c.rebuilds_left), c.op)
		testing.expect_value(t, p.refits, c.refits_after)
	}
	// A frame of poses all due rebuilds only as many as it allows; the rest refit.
	poses: [SKIN_REBUILDS_PER_FRAME + 3]Pose_Slot
	selected: [Pose_Blas]u32
	for &p in poses {
		p.refits = SKIN_REBUILD_INTERVAL
		selected[pose_blas_select(&p, false, selected[.Rebuilt] < SKIN_REBUILDS_PER_FRAME)] += 1
	}
	testing.expect_value(t, selected, [Pose_Blas]u32{.New = 0, .Refit = 3, .Rebuilt = SKIN_REBUILDS_PER_FRAME})
}

@(test)
pool_growth_keeps_a_resting_pose_traceable_until_it_moves :: proc(t: ^testing.T) {
	r := uploads_renderer()
	defer uploads_free(r)
	s := &r.scene
	p := Pose_Slot{blas = 1, blas_buffers = {2, 3}, first_instance = 0}
	s.vertex_buffer, s.index_buffer = 2, 3
	defer {s.vertex_buffer, s.index_buffer = 0, 0}
	append(&s.instances, Gpu_Instance{})
	append(&s.instance_pose_next, i32(-1))
	for buffers in ([][2]int{{2, 3}, {4, 3}, {2, 5}, {4, 5}}) {
		s.vertex_buffer = auto_cast buffers[0]
		s.index_buffer = auto_cast buffers[1]
		p.dirty = false
		testing.expect(t, !pose_traced(r, &p, nil) && p.blas == 1)
		p.dirty = true
		testing.expect(t, pose_traced(r, &p, nil))
		testing.expect_value(t, pose_blas_needs_create(s, &p), buffers != [2]int{2, 3})
	}
}

// The same selection that sizes the skin dispatch must follow every view and
// keep the latest CPU palette while an animated mesh sleeps.
@(test)
skin_dispatch_follows_views_and_deformation_distance :: proc(t: ^testing.T) {
	r := new(Renderer); defer free(r)
	r.allocator = context.allocator
	if !testing.expect(t, scene_init(r)) {return}
	defer scene_destroy(r)
	r.settings = DEFAULT_SETTINGS
	r.settings.deformation_distance = 30
	r.main.targets.full_width, r.main.targets.width = 800, 800
	r.main.targets.full_height, r.main.targets.height = 600, 600
	vertices, indices, given := skin_test_geometry()
	source, origins, added := test_mesh_add(r, vertices[:], indices[:])
	if !testing.expect(t, added) {return}
	morph := Morph_Data{ranges = make([]Morph_Range, len(origins), context.temp_allocator), count = 1}
	pose, made := skin_create(r, source, test_by_cluster(origins, given[:]), 2, morph)
	if !testing.expect(t, made) {return}
	s := &r.scene
	p := pose_get(s, pose)
	desc := Instance_Desc{mesh = source, pose = pose, transform = 1, tint = 1}
	sun := Sun_Desc{enabled = true, direction = {0, 1, 0}, illuminance = 1000, color = 1}
	if !testing.expect(t, scene_given(r, {desc}, nil, sun, {})) {return}
	near := Camera{position = {0, 1, 5}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60}
	away, far, side := near, near, near
	away.forward.z, far.position.z, side.position.x = 1, 40, 12
	palette := [2]Mat4{1, 1}
	palette[1][1, 3] = 1
	testing.expect(t, skin_update(r, pose, palette[:], morph_weights = {0.25}))
	skins_bounds(r)
	p.trace = true
	for cam in ([3]Camera{away, side, far}) {
		testing.expect_value(t, poses_prepare(r, {camera = cam}, true), 0)
		testing.expect(t, !p.active_frame && p.gated && p.dirty && !p.trace)
	}
	clear(&s.skin_joints.dirty)
	clear(&s.morph_weights.dirty)
	palette[1][1, 3] = 2
	testing.expect(t, skin_update(r, pose, palette[:], morph_weights = {0.75}))
	skins_bounds(r)
	testing.expect_value(t, len(s.skin_joints.dirty) + len(s.morph_weights.dirty), 0)
	desc.hidden = true
	testing.expect(t, scene_update(r, 0, {desc}))
	testing.expect_value(t, poses_prepare(r, {camera = near}, true), 0)
	desc.hidden = false
	testing.expect(t, scene_update(r, 0, {desc}))
	frame := Frame_Desc{views = {{camera = away}, {camera = near, disabled = true}}}
	testing.expect_value(t, poses_prepare(r, frame, true), 0)
	frame.views[1].disabled = false
	testing.expect_value(t, poses_prepare(r, frame, true), 1)
	testing.expect(t, p.active_frame && !p.gated && p.fresh && p.retrace)
	job := skin_dispatch_job(p, 0, false)
	testing.expect(t, job.cluster_count == p.cluster_count && job.output == p.posed_word &&
	                  job.previous == p.previous_word && job.influence_base == p.binding.influence_first)
	joint := s.skin_joints.data[job.joint_base + 1]
	testing.expect(t, joint.current == rows_3x4(palette[1]) && joint.previous == joint.current)
	testing.expect_value(t, s.morph_weights.data[job.morph_weight_base], Vec2{0.75, 0.75})
	testing.expect(t, len(s.skin_joints.dirty) > 0 && len(s.morph_weights.dirty) > 0)
	pose_settled(p)
	testing.expect_value(t, poses_prepare(r, {camera = near}, true), 0)
	palette[1][1, 3] = 3
	testing.expect(t, skin_update(r, pose, palette[:]))
	testing.expect_value(t, poses_prepare(r, {camera = near}, true), 1)
	testing.expect(t, s.skin_joints.data[job.joint_base+1].previous == joint.current && !p.fresh)
	// Above the view along the light direction, it can still cast into the view.
	below := near
	below.position.y = -10
	testing.expect_value(t, poses_prepare(r, {camera = below}, true), 1)
	short := below
	short.far = 2
	testing.expect_value(t, poses_prepare(r, {camera = short}, true), 0)
	// A shadow can still reach back across the far plane along the light.
	sun.direction = {0, 10, -4}
	scene_set_environment(r, sun, {})
	testing.expect_value(t, poses_prepare(r, {camera = short}, true), 1)
	sun.direction = {0, 1, 0}
	sun.shadowless = true
	scene_set_environment(r, sun, {})
	for cam in ([3]Camera{below, far, below}) {
		testing.expect_value(t, poses_prepare(r, {camera = cam}, true), 0)
		testing.expect(t, !p.active_frame && p.gated && !p.trace)
	}
	testing.expect_value(t, poses_prepare(r, {camera = near}, true), 1)
	// A first-person body can block local light even behind the eye or on an excluded layer.
	desc.owner, desc.layers = 1, 2
	testing.expect(t, scene_update(r, 0, {desc}))
	spot := Light_Desc{position = {0, 6, 0}, direction = {0, -1, 0}, cone = 0.6,
	                   intensity = 100, color = 1, range = 15}
	testing.expect(t, scene_lights_given(r, {spot}, {}, {}) && scene_lights_settle(r))
	eye := away
	eye.own, eye.own_hidden = 1, 2
	testing.expect_value(t, poses_prepare(r, {camera = eye}, false), 0)
	testing.expect_value(t, poses_prepare(r, {camera = eye}, true), 1)
	testing.expect(t, p.active_frame && p.retrace && pose_traced(r, p, {eye.position}))
	eye.forward, eye.layers = near.forward, 1
	testing.expect_value(t, poses_prepare(r, {camera = eye}, true), 1)
	testing.expect_value(t, poses_prepare(r, {camera = far}, true), 0)
	spot.shadowless = true
	testing.expect(t, scene_light_update(r, 0, spot) && scene_lights_settle(r))
	testing.expect_value(t, poses_prepare(r, {camera = away}, true), 0)
	spot.shadowless, spot.position.x = false, 100
	testing.expect(t, scene_light_update(r, 0, spot) && scene_lights_settle(r))
	testing.expect_value(t, poses_prepare(r, {camera = away}, true), 0)
	testing.expect(t, scene_lights_given(r, nil, {}, {}) && scene_lights_settle(r))
	sun.shadowless = false
	scene_set_environment(r, sun, {})
	testing.expect_value(t, poses_prepare(r, {camera = below}, true), 1)
	desc.shadowless = true
	testing.expect(t, scene_update(r, 0, {desc}))
	testing.expect_value(t, poses_prepare(r, {camera = below}, true), 0)
	pose_mark_external_read(r, pose)
	testing.expect_value(t, poses_prepare(r, {camera = far}, true), 1)
	testing.expect_value(t, poses_prepare(r, {camera = far}, true), 0)
}
