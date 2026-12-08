package hair_strands

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "mirai:asset"
import "core:path/filepath"
import "core:testing"
import "mirai:core"
import erender "mirai:engine/render"
import escene "mirai:engine/scene"
import volume "mirai:engine/volume"
import "mirai:host"
import gpu "mirai:render"
import "mirai:rhi"
import "mirai:rhi/shared_device"
import "mirai:std/base"
import "mirai:std/geom"
import mm "mirai:std/math"

@(private = "file")
ROOT :: #directory + "/../../.."

@(private)
@(test_world)
Hair_Test_World :: struct {
	using world: Test_World,
	strands:     core.Table(Hair_Strands),
	colliders:   core.Table(Hair_Colliders),
	meshes:      core.Table(erender.Mesh_Renderer),
	worlds:      core.Table(core.World_Transform),
	parents:     core.Table(core.Parent),
	hidden:      core.Table(erender.Hidden),
	winds:       core.Table(volume.Wind),
	gravities:   core.Table(volume.Gravity),
	volumes:     core.Table(volume.Volume),
	sections:    core.Table(escene.Scene_Reference),
	splines:     core.Table(volume.Spline),
}

@(private = "file")
build_scalp_patch_mesh :: proc(a: ^host.Assets) -> (id: base.Asset_Id, ok: bool) {
	// Horizontal scalp patch in XZ at y = 1.0 facing +Y.
	positions := [4][3]f32{
		{-0.5, 1.0, -0.5},
		{-0.5, 1.0, 0.5},
		{0.5, 1.0, -0.5},
		{0.5, 1.0, 0.5},
	}
	normals := [4][3]f32{{0, 1, 0}, {0, 1, 0}, {0, 1, 0}, {0, 1, 0}}
	uvs := [4][2]f32{{0, 0}, {0, 1}, {1, 0}, {1, 1}}
	// Winding so cross(b-a, c-a) = +Y.
	indices := [6]u32{0, 1, 2, 2, 1, 3}
	return host.assets_mesh_generate(a, geom.Mesh{
		positions = positions[:],
		normals   = normals[:],
		uvs       = uvs[:],
		indices   = indices[:],
	}, options = {no_lods = true, label = "scalp patch"})
}

@(private = "file")
is_finite_vec3 :: proc(v: [3]f32) -> bool {
	return !math.is_nan(v.x) && !math.is_inf(v.x) && !math.is_nan(v.y) && !math.is_inf(v.y) && !math.is_nan(v.z) && !math.is_inf(v.z)
}

// Proving test 1: strand roots track a live skinned moving scalp triangle on GPU,
// strands drape under gravity and sway under wind, and produce stable
// view-independent 3D ribbon vertices with 0 validation errors or leaks.
@(test)
gpu_dense_hair_tracks_skinned_scalp_and_wind_view_independently :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root, _ := filepath.clean(ROOT, context.temp_allocator)
	loaded, problem := gpu.shader_assets_load(fmt.tprintf("%s/.mirai/test-shaders/hair_strands", root))
	if !testing.expect(t, problem == "", problem) {return}
	device := shared_device.take_or_skip(t)
	if device == nil {
		gpu.shader_assets_destroy(&loaded)
		return
	}
	renderer := new(gpu.Renderer); defer free(renderer)
	settings := gpu.DEFAULT_SETTINGS
	settings.taa, settings.gi_enabled = false, false
	if !testing.expect(t, gpu.renderer_init(renderer, {device = device, width = 64, height = 48, settings = settings, shaders = &loaded}), renderer.error) {return}
	defer gpu.renderer_destroy(renderer)

	assets: host.Assets
	folder := base.test_folder(t, "hair-scalp-wind")
	if folder == "" || !testing.expect(t, host.assets_init(&assets, {root = folder, renderer = renderer})) {return}
	defer host.assets_destroy(&assets)
	app := host.App{allocator = context.allocator, renderer = renderer, assets = &assets, device = device}
	defer delete(app.extras.instances)
	gpu.scene_world(renderer, 1)

	w: Hair_Test_World
	if !test_world_init(t, &w) {return}
	defer test_world_destroy(&w)
	state: Hair_Strands_Gpu
	poses: erender.Posed_Meshes
	id := core.World_Id{index = 1}
	defer erender.posed_free(&poses)
	defer hair_strands_release(&state, renderer, &assets, id)

	scalp_id, scalp_ok := build_scalp_patch_mesh(&assets)
	if !testing.expect(t, scalp_ok) {return}
	scalp_entry := host.assets_mesh(&assets, scalp_id)
	scalp_mesh := scalp_entry.handle

	e := core.create(&w.entities)
	core.add(&w.meshes, e, erender.Mesh_Renderer{mesh = scalp_id, shadows = true})
	core.add(&w.worlds, e, core.World_Transform{transform = mm.TRANSFORM_IDENTITY, previous = mm.TRANSFORM_IDENTITY})
	cfg := HAIR_STRANDS_DEFAULT
	cfg.render_per_guide = 8
	cfg.points_per_strand = 6
	cfg.strand_length = 0.50
	cfg.root_width = 0.04
	cfg.tip_width = 0.02
	cfg.rest_stiffness = 0.05 // supple so gravity + wind clearly drape/sway tips
	cfg.wind_drag = 3.0
	core.add(&w.strands, e, cfg)

	GUIDES :: 2
	POINTS :: 6
	STRANDS :: GUIDES * 8
	base_root := [3]f32{-0.12, 1.0, -0.10}
	guides: [GUIDES][POINTS][3]f32
	for k in 0 ..< POINTS {
		guides[0][k] = base_root + {0, f32(k) * 0.10, 0}
		guides[1][k] = base_root + {0.38, f32(k) * 0.13, f32(k) * -0.035}
	}
	testing.expect(t, hair_strands_set_guides(&state, e, mem.slice_data_cast([][3]f32, guides[:]), POINTS))

	// Wind blowing along +X (rotate entity forward -Z by -90 deg around Y -> +X).
	wind_e := core.create(&w.entities)
	core.add(&w.worlds, wind_e, core.World_Transform{
		transform = {rotation = mm.quat_axis_angle({0, 1, 0}, -math.PI * 0.5), scale = {1, 1, 1}},
		previous  = mm.TRANSFORM_IDENTITY,
	})
	core.add(&w.winds, wind_e, volume.Wind{speed = 12.0, gusts = 0, zone = volume.ZONE_DEFAULT})
	test_world_settle(&w)

	// Skin the scalp mesh to Joint 0.
	infs := make([]erender.Skin_Influence, scalp_entry.vertex_count, context.temp_allocator)
	for &inf in infs {inf.joints[0] = 0; inf.weights[0] = 255}
	scalp_pose, skin_ok := erender.posed_acquire_skin(&poses, renderer, e, scalp_mesh, infs, 1)
	if !testing.expect(t, skin_ok && scalp_pose != 0) {return}
	defer erender.posed_release_skin(&poses, renderer, e, scalp_pose)

	camera := gpu.Camera{position = {0.8, 2.0, 2.5}, forward = linalg.normalize([3]f32{0, -0.3, -1}), up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = gpu.UNIT_EXPOSURE}
	sim_time := core.Time{playing = true, dt = 1.0 / 60.0}
	sim_frame := core.Frame_Time{dt = 1.0 / 60.0}
	problems := new(core.Problems, context.temp_allocator)

	// Move Joint 0 smoothly to (+0.75 X, +0.40 Y, -0.25 Z) across 24 frames!
	final_shift := [3]f32{0.75, 0.40, -0.25}
	for step in 0 ..< 24 {
		sim_time.seconds = f64(step) / 60.0
		frac := f32(step) / 23.0
		j0 := gpu.Mat4(1)
		j0[0, 3] = final_shift.x * frac
		j0[1, 3] = final_shift.y * frac
		j0[2, 3] = final_shift.z * frac
		testing.expect(t, erender.skin_update(renderer, scalp_pose, {j0}, step == 0))

		clear(&app.extras.instances)
		hair_strands_render(
			&state, core.read(&w.strands), core.read(&w.colliders), core.read(&w.meshes),
			core.read(&w.worlds), core.read(&w.parents), core.read(&w.hidden),
			core.read(&w.winds), core.read(&w.gravities), core.read(&w.volumes),
			core.read(&w.sections), core.read(&w.splines),
			&app, &app.extras, sim_time, sim_frame, id, &poses, problems,
		)
		if step == 0 {
			host.assets_commit(&assets)
			rpose := hair_strands_ribbon_pose(&state, e)
			rmesh := hair_strands_ribbon_mesh(&state, e)
			if !testing.expect(t, rpose != 0 && rmesh != 0 && len(app.extras.instances) == 1) {return}
			testing.expect(t, gpu.scene_update(renderer, 0, {
				{object_id = u64(e), mesh = scalp_mesh, pose = scalp_pose, transform = gpu.Mat4(1), tint = {1, 1, 1}},
				app.extras.instances[0],
			}, true), renderer.error)
		}
		if !testing.expect(t, gpu.renderer_frame(renderer, {camera = camera}), renderer.error) {return}
	}
	rhi.device_wait_idle(device)
	testing.expect_value(t, problems.count, 0)

	rpose := hair_strands_ribbon_pose(&state, e)
	slot := renderer.scene.poses[base.handle_index(base.Handle(rpose))]
	actual := make([]gpu.Gpu_Posed_Vertex, slot.vertices_posed, context.temp_allocator)
	if !testing.expect(t, rhi.buffer_read_slice(device, renderer.scene.vertex_buffer, u64(slot.posed_word) * 4, actual)) {return}

	s := &state.slots[0]
	if !testing.expect(t, len(s.groom.roots) == GUIDES && len(s.render_strands) == STRANDS) {return}
	vertices: [STRANDS][POINTS][2]gpu.Gpu_Posed_Vertex
	seen: [STRANDS][POINTS][2]bool
	for v, i in actual {
		testing.expect(t, is_finite_vec3(v.position), "ribbon vertex position is finite")
		n := mm.normal_unpack(v.normal)
		tg, _ := mm.tangent_unpack(v.tangent)
		testing.expect(t, is_finite_vec3(n) && abs(linalg.length(n) - 1.0) < 1e-2)
		testing.expect(t, is_finite_vec3(tg) && abs(linalg.length(tg) - 1.0) < 1e-2)
		code := s.ribbon_vmap[i]
		strand, k, side := code >> 16, (code >> 1) & 0x7FFF, code & 1
		vertices[strand][k][side] = v
		seen[strand][k][side] = true
	}
	centers: [STRANDS][POINTS][3]f32
	for ribbon, strand in vertices {
		for pair, k in ribbon {
			testing.expect(t, seen[strand][k][0] && seen[strand][k][1])
			p := (pair[0].position + pair[1].position) * 0.5
			centers[strand][k] = p
			width := pair[1].position - pair[0].position
			expected := linalg.lerp(cfg.root_width, cfg.tip_width, f32(k) / f32(POINTS - 1))
			testing.expectf(t, abs(linalg.length(width) - expected) < 1e-4,
				"view-independent ribbon width %f, expected %f", linalg.length(width), expected)
		}
	}

	// The MikkTSpace frame of the ribbon uvs: the tangent runs across it towards u = 1 and the
	// bitangent up the image, so -w * cross(normal, tangent) runs down v, from root to tip.
	for ribbon, strand in vertices {
		for pair, k in ribbon {
			across := linalg.normalize(pair[1].position - pair[0].position)
			along := linalg.normalize(centers[strand][min(k + 1, POINTS - 1)] - centers[strand][max(k - 1, 0)])
			for v in pair {
				n := mm.normal_unpack(v.normal)
				tg, w := mm.tangent_unpack(v.tangent)
				down_v := linalg.normalize(-w * linalg.cross(n, tg))
				testing.expectf(t, w == -1 && linalg.dot(tg, across) > 0.999 && linalg.dot(down_v, along) > 0.99,
					"strand %d point %d: tangent %v w %v across %v, down v %v along %v", strand, k, tg, w, across, down_v, along)
			}
		}
	}

	root_center, tip_center := centers[0][0], centers[0][POINTS - 1]
	testing.expect(t, linalg.length(root_center - base_root - final_shift) < 1e-3)
	testing.expectf(t, tip_center.x > root_center.x + 0.15, "wind drape: %v", tip_center - root_center)
	testing.expectf(t, tip_center.y < root_center.y + 0.45, "gravity drape: %v", tip_center - root_center)

	positions := make([dynamic][3]f32, context.temp_allocator)
	indices := make([dynamic]u32, context.temp_allocator)
	primitives := make([dynamic]u32, context.temp_allocator)
	if !testing.expect(t, erender.mesh_level0_primitives(renderer, scalp_mesh, &positions, nil, &indices, &primitives)) {return}
	tri_by_prim := make(map[u32][3][3]f32, len(primitives), context.temp_allocator)
	for primitive, t_idx in primitives {
		tri: [3][3]f32
		for j in 0 ..< 3 {tri[j] = positions[indices[t_idx * 3 + j]]}
		tri_by_prim[primitive] = tri
	}
	testing.expect(t, s.groom.roots[0].primitive != s.groom.roots[1].primitive)
	for binding, strand in s.render_strands {
		if binding.weight0 == 1 {continue}
		tri, found := tri_by_prim[binding.primitive]
		if !testing.expect(t, found) {continue}
		a, b, c := tri[0], tri[1], tri[2]
		_, _, n_s := hair_triangle_frame(a, b, c)
		anchor := a + (b - a) * binding.bary_u + (c - a) * binding.bary_v + n_s * binding.normal_offset + final_shift
		testing.expect(t, linalg.length(centers[strand][0] - anchor) < 1e-3)
		k := POINTS - 1
		v0 := centers[binding.guide0 * 8][k] - centers[binding.guide0 * 8][0]
		v1 := centers[binding.guide1 * 8][k] - centers[binding.guide1 * 8][0]
		expected := anchor + linalg.lerp(v1, v0, binding.weight0) + n_s * binding.rest_local_offset.z
		testing.expectf(t, linalg.length(centers[strand][k] - expected) < 1e-3,
			"strand %d tip: %v, expected %v", strand, centers[strand][k], expected)
	}

	program := erender.program_find(&assets, HAIR_SURFACE_PROGRAM, .Surface)
	material := host.assets_material_values(&assets, u32(app.extras.instances[0].material))
	if !testing.expect(t, program != nil && material.program_id == program.id && material.two_sided) {return}
	texels := make([][4]f16, renderer.targets.width * renderer.targets.height, context.temp_allocator)
	if !testing.expect(t, rhi.texture_read(device, renderer.targets.normal, mem.slice_data_cast([]u8, texels))) {return}
	layers := transmute(u32)(asset.Material_Layers{.Coat, .Anisotropy, .Diffuse_Transmission})
	shaded := 0
	for texel in texels {
		_, _, present := gpu.gbuffer_normal_decode([4]f32{f32(texel.x), f32(texel.y), f32(texel.z), f32(texel.w)})
		if present & layers == layers {shaded += 1}
	}
	testing.expectf(t, shaded > 0, "Hair Fiber must write pixels with both lobes and transmission")
	testing.expectf(t, rhi.device_validation_errors(device) == 0, "validation: %s", rhi.device_validation_message(device))
}

// Proving test 2: hair strands collide cleanly with a bone-attached capsule
// transformed directly on GPU from skin_bones_buffer.
@(test)
gpu_hair_strands_collide_with_bone_capsule :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root, _ := filepath.clean(ROOT, context.temp_allocator)
	loaded, problem := gpu.shader_assets_load(fmt.tprintf("%s/.mirai/test-shaders/hair_strands", root))
	if !testing.expect(t, problem == "", problem) {return}
	device := shared_device.take_or_skip(t)
	if device == nil {
		gpu.shader_assets_destroy(&loaded)
		return
	}
	renderer := new(gpu.Renderer); defer free(renderer)
	settings := gpu.DEFAULT_SETTINGS
	settings.taa, settings.gi_enabled = false, false
	if !testing.expect(t, gpu.renderer_init(renderer, {device = device, width = 64, height = 48, settings = settings, shaders = &loaded}), renderer.error) {return}
	defer gpu.renderer_destroy(renderer)

	assets: host.Assets
	folder := base.test_folder(t, "hair-bone-capsule")
	if folder == "" || !testing.expect(t, host.assets_init(&assets, {root = folder, renderer = renderer})) {return}
	defer host.assets_destroy(&assets)
	app := host.App{allocator = context.allocator, renderer = renderer, assets = &assets, device = device}
	defer delete(app.extras.instances)
	gpu.scene_world(renderer, 1)

	w: Hair_Test_World
	if !test_world_init(t, &w) {return}
	defer test_world_destroy(&w)
	state: Hair_Strands_Gpu
	poses: erender.Posed_Meshes
	id := core.World_Id{index = 1}
	defer erender.posed_free(&poses)
	defer hair_strands_release(&state, renderer, &assets, id)

	scalp_id, scalp_ok := build_scalp_patch_mesh(&assets)
	if !testing.expect(t, scalp_ok) {return}
	scalp_entry := host.assets_mesh(&assets, scalp_id)
	scalp_mesh := scalp_entry.handle

	e := core.create(&w.entities)
	core.add(&w.meshes, e, erender.Mesh_Renderer{mesh = scalp_id, shadows = true})
	core.add(&w.worlds, e, core.World_Transform{transform = mm.TRANSFORM_IDENTITY, previous = mm.TRANSFORM_IDENTITY})
	cfg := HAIR_STRANDS_DEFAULT
	cfg.points_per_strand = 6
	cfg.rest_stiffness = 0.0
	cfg.collision_margin = 0.01
	core.add(&w.strands, e, cfg)

	// Hanging strand starting at (0, 1.0, 0) going straight down -Y to y = 0.25!
	guides: [6][3]f32
	for k in 0 ..< 6 {guides[k] = {0, 1.0 - f32(k) * 0.15, 0}}
	testing.expect(t, hair_strands_set_guides(&state, e, guides[:], 6))

	// Horizontal capsule on Joint 1 (radius 0.20m) positioned at y = 0.55 directly in front of the strand.
	cols := Hair_Colliders{count = 1}
	cols.items[0] = Hair_Collider{
		point_a = {-0.3, 0.55, 0},
		point_b = {0.3, 0.55, 0},
		radius  = 0.20,
		bone    = 1,
		kind    = .Capsule,
	}
	core.add(&w.colliders, e, cols)
	test_world_settle(&w)

	infs := make([]erender.Skin_Influence, scalp_entry.vertex_count, context.temp_allocator)
	for &inf in infs {inf.joints[0] = 0; inf.weights[0] = 255}
	scalp_pose, skin_ok := erender.posed_acquire_skin(&poses, renderer, e, scalp_mesh, infs, 2)
	if !testing.expect(t, skin_ok && scalp_pose != 0) {return}
	defer erender.posed_release_skin(&poses, renderer, e, scalp_pose)

	camera := gpu.Camera{position = {0, 1, 3}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = gpu.UNIT_EXPOSURE}
	sim_time := core.Time{playing = true, dt = 1.0 / 60.0}
	sim_frame := core.Frame_Time{dt = 1.0 / 60.0}
	problems := new(core.Problems, context.temp_allocator)

	for step in 0 ..< 16 {
		sim_time.seconds = f64(step) / 60.0
		frac := f32(step) / 15.0
		j0 := gpu.Mat4(1)
		j1 := gpu.Mat4(1)
		// Sweep Joint 1's capsule from z = -0.35 to z = +0.10, pushing strand forward along +Z!
		j1[2, 3] = -0.35 + 0.45 * frac
		palette := [2]gpu.Mat4{j0, j1}
		testing.expect(t, erender.skin_update(renderer, scalp_pose, palette[:], step == 0))

		clear(&app.extras.instances)
		hair_strands_render(
			&state, core.read(&w.strands), core.read(&w.colliders), core.read(&w.meshes),
			core.read(&w.worlds), core.read(&w.parents), core.read(&w.hidden),
			core.read(&w.winds), core.read(&w.gravities), core.read(&w.volumes),
			core.read(&w.sections), core.read(&w.splines),
			&app, &app.extras, sim_time, sim_frame, id, &poses, problems,
		)
		if step == 0 {
			host.assets_commit(&assets)
			testing.expect(t, gpu.scene_update(renderer, 0, {
				{object_id = u64(e), mesh = scalp_mesh, pose = scalp_pose, transform = gpu.Mat4(1), tint = {1, 1, 1}},
				app.extras.instances[0],
			}, true), renderer.error)
		}
		if !testing.expect(t, gpu.renderer_frame(renderer, {camera = camera}), renderer.error) {return}
	}
	rhi.device_wait_idle(device)
	testing.expect_value(t, problems.count, 0)

	rpose := hair_strands_ribbon_pose(&state, e)
	slot := renderer.scene.poses[base.handle_index(base.Handle(rpose))]
	actual := make([]gpu.Gpu_Posed_Vertex, slot.vertices_posed, context.temp_allocator)
	if !testing.expect(t, rhi.buffer_read_slice(device, renderer.scene.vertex_buffer, u64(slot.posed_word) * 4, actual)) {return}

	// Verify middle/lower strand points were pushed along +Z outside the capsule (center z = +0.10, R = 0.21m).
	vmap := state.slots[0].ribbon_vmap
	pt_centers: [6][3]f32
	pt_counts: [6]int
	for v, i in actual {
		testing.expect(t, is_finite_vec3(v.position), "finite ribbon position")
		k := (vmap[i] >> 1) & 0x7FFF
		pt_centers[k] += v.position
		pt_counts[k] += 1
	}
	max_z := f32(-1e9)
	cap_a := [3]f32{-0.3, 0.55, 0.10}
	cap_b := [3]f32{0.3, 0.55, 0.10}
	cap_r := f32(0.20 + cfg.collision_margin)
	min_dist := f32(1e9)
	for k in 1 ..< 6 {
		p := pt_centers[k] / f32(pt_counts[k])
		max_z = max(max_z, p.z)
		ab := cap_b - cap_a
		u := clamp(linalg.dot(p - cap_a, ab) / linalg.dot(ab, ab), 0, 1)
		closest := cap_a + ab * u
		min_dist = min(min_dist, linalg.length(p - closest))
	}
	testing.expectf(t, max_z > 0.25, "bone-attached capsule must push strand forward along +Z (max_z=%.4f)", max_z)
	testing.expectf(t, min_dist >= cap_r - 0.02, "strand points stay outside bone capsule (min_dist=%.4f vs r=%.4f)", min_dist, cap_r)
	testing.expectf(t, rhi.device_validation_errors(device) == 0, "validation: %s", rhi.device_validation_message(device))
}

// Proving test 3: hair respects scalp pose visibility gating (does not defeat
// gating via external_read), skips simulation while gated, and resets cleanly
// onto the moved scalp on wake.
@(test)
gpu_hair_respects_scalp_pose_gating_and_resets_on_wake :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root, _ := filepath.clean(ROOT, context.temp_allocator)
	loaded, problem := gpu.shader_assets_load(fmt.tprintf("%s/.mirai/test-shaders/hair_strands", root))
	if !testing.expect(t, problem == "", problem) {return}
	device := shared_device.take_or_skip(t)
	if device == nil {
		gpu.shader_assets_destroy(&loaded)
		return
	}
	renderer := new(gpu.Renderer); defer free(renderer)
	settings := gpu.DEFAULT_SETTINGS
	settings.taa, settings.gi_enabled = false, false
	if !testing.expect(t, gpu.renderer_init(renderer, {device = device, width = 64, height = 48, settings = settings, shaders = &loaded}), renderer.error) {return}
	defer gpu.renderer_destroy(renderer)

	assets: host.Assets
	folder := base.test_folder(t, "hair-gating")
	if folder == "" || !testing.expect(t, host.assets_init(&assets, {root = folder, renderer = renderer})) {return}
	defer host.assets_destroy(&assets)
	app := host.App{allocator = context.allocator, renderer = renderer, assets = &assets, device = device}
	defer delete(app.extras.instances)
	gpu.scene_world(renderer, 1)

	w: Hair_Test_World
	if !test_world_init(t, &w) {return}
	defer test_world_destroy(&w)
	state: Hair_Strands_Gpu
	poses: erender.Posed_Meshes
	id := core.World_Id{index = 1}
	defer erender.posed_free(&poses)
	defer hair_strands_release(&state, renderer, &assets, id)

	scalp_id, scalp_ok := build_scalp_patch_mesh(&assets)
	if !testing.expect(t, scalp_ok) {return}
	scalp_entry := host.assets_mesh(&assets, scalp_id)
	scalp_mesh := scalp_entry.handle

	e := core.create(&w.entities)
	core.add(&w.meshes, e, erender.Mesh_Renderer{mesh = scalp_id, shadows = true})
	core.add(&w.worlds, e, core.World_Transform{transform = mm.TRANSFORM_IDENTITY, previous = mm.TRANSFORM_IDENTITY})
	cfg := HAIR_STRANDS_DEFAULT
	cfg.points_per_strand = 4
	core.add(&w.strands, e, cfg)

	guides := [4][3]f32{{0, 1.0, 0}, {0, 1.1, 0}, {0, 1.2, 0}, {0, 1.3, 0}}
	testing.expect(t, hair_strands_set_guides(&state, e, guides[:], 4))
	test_world_settle(&w)

	infs := make([]erender.Skin_Influence, scalp_entry.vertex_count, context.temp_allocator)
	for &inf in infs {inf.joints[0] = 0; inf.weights[0] = 255}
	scalp_pose, skin_ok := erender.posed_acquire_skin(&poses, renderer, e, scalp_mesh, infs, 1)
	if !testing.expect(t, skin_ok && scalp_pose != 0) {return}
	defer erender.posed_release_skin(&poses, renderer, e, scalp_pose)

	camera := gpu.Camera{position = {0, 1.5, 4}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = gpu.UNIT_EXPOSURE}
	sim_time := core.Time{playing = true, dt = 1.0 / 60.0}
	sim_frame := core.Frame_Time{dt = 1.0 / 60.0}
	problems := new(core.Problems, context.temp_allocator)

	// Frame 0: visible, initializes ribbon at y = 1.0.
	j0 := gpu.Mat4(1)
	testing.expect(t, erender.skin_update(renderer, scalp_pose, {j0}, true))
	clear(&app.extras.instances)
	hair_strands_render(
		&state, core.read(&w.strands), core.read(&w.colliders), core.read(&w.meshes),
		core.read(&w.worlds), core.read(&w.parents), core.read(&w.hidden),
		core.read(&w.winds), core.read(&w.gravities), core.read(&w.volumes),
		core.read(&w.sections), core.read(&w.splines),
		&app, &app.extras, sim_time, sim_frame, id, &poses, problems,
	)
	host.assets_commit(&assets)
	ribbon_inst := app.extras.instances[0]
	scalp_inst := gpu.Instance_Desc{object_id = u64(e), mesh = scalp_mesh, pose = scalp_pose, transform = gpu.Mat4(1), tint = {1, 1, 1}}
	testing.expect(t, gpu.scene_update(renderer, 0, {scalp_inst, ribbon_inst}, true), renderer.error)
	if !testing.expect(t, gpu.renderer_frame(renderer, {camera = camera}), renderer.error) {return}
	rhi.device_wait_idle(device)
	testing.expect(t, erender.pose_active_frame(renderer, scalp_pose))

	rpose := hair_strands_ribbon_pose(&state, e)
	rslot := renderer.scene.poses[base.handle_index(base.Handle(rpose))]
	before := make([]gpu.Gpu_Posed_Vertex, rslot.vertices_posed, context.temp_allocator)
	if !testing.expect(t, rhi.buffer_read_slice(device, renderer.scene.vertex_buffer, u64(rslot.posed_word) * 4, before)) {return}

	// 1. Hide ONLY the scalp while the hair ribbon stays visible: active hair keeps the scalp
	//    pose alive via pose_mark_external_read so visible hair follows head motion instead of freezing.
	scalp_inst.hidden = true
	testing.expect(t, gpu.scene_update(renderer, 0, {scalp_inst, ribbon_inst}))
	j0[1, 3] = 0.5
	testing.expect(t, erender.skin_update(renderer, scalp_pose, {j0}))
	clear(&app.extras.instances)
	hair_strands_render(
		&state, core.read(&w.strands), core.read(&w.colliders), core.read(&w.meshes),
		core.read(&w.worlds), core.read(&w.parents), core.read(&w.hidden),
		core.read(&w.winds), core.read(&w.gravities), core.read(&w.volumes),
		core.read(&w.sections), core.read(&w.splines),
		&app, &app.extras, sim_time, sim_frame, id, &poses, problems,
	)
	if !testing.expect(t, gpu.renderer_frame(renderer, {camera = camera}), renderer.error) {return}
	rhi.device_wait_idle(device)
	testing.expect(t, erender.pose_active_frame(renderer, scalp_pose), "visible hair must keep hidden scalp pose active")
	testing.expect(t, !state.slots[0].reset, "visible hair over hidden scalp must stay active")
	if !testing.expect(t, rhi.buffer_read_slice(device, renderer.scene.vertex_buffer, u64(rslot.posed_word) * 4, before)) {return}
	testing.expect(t, before[0].position.y > 1.2, "visible hair must track moved hidden scalp")

	// 2. Hide BOTH ribbon and scalp: now hair must NOT defeat gating!
	//    Frame 1 transitions ribbon_pose inactive; then moving the bone while hidden leaves
	//    scalp_pose inactive AND dirty.
	ribbon_inst.hidden = true
	testing.expect(t, gpu.scene_update(renderer, 0, {scalp_inst, ribbon_inst}))
	for frame in 0 ..< 2 {
		if frame == 1 {
			j0[1, 3] = 1.5
			testing.expect(t, erender.skin_update(renderer, scalp_pose, {j0}))
		}
		clear(&app.extras.instances)
		hair_strands_render(
			&state, core.read(&w.strands), core.read(&w.colliders), core.read(&w.meshes),
			core.read(&w.worlds), core.read(&w.parents), core.read(&w.hidden),
			core.read(&w.winds), core.read(&w.gravities), core.read(&w.volumes),
			core.read(&w.sections), core.read(&w.splines),
			&app, &app.extras, sim_time, sim_frame, id, &poses, problems,
		)
		if !testing.expect(t, gpu.renderer_frame(renderer, {camera = camera}), renderer.error) {return}
		rhi.device_wait_idle(device)
	}
	testing.expect(t, !erender.pose_active_frame(renderer, scalp_pose), "hidden hair must not keep hidden scalp pose active")
	testing.expect(t, erender.pose_dirty(renderer, scalp_pose), "hidden scalp pose must remain dirty")
	testing.expect(t, state.slots[0].reset, "gated hair must arm reset for clean wake")

	gated := make([]gpu.Gpu_Posed_Vertex, rslot.vertices_posed, context.temp_allocator)
	if !testing.expect(t, rhi.buffer_read_slice(device, renderer.scene.vertex_buffer, u64(rslot.posed_word) * 4, gated)) {return}
	for v, i in gated {
		testing.expect(t, linalg.length(v.position - before[i].position) < 1e-5, "gated hair must not dispatch simulation or ribbon write")
	}

	// 3. Unhide both: wakes up and resets strands cleanly to y = 2.5 .. 2.8!
	scalp_inst.hidden = false
	ribbon_inst.hidden = false
	testing.expect(t, gpu.scene_update(renderer, 0, {scalp_inst, ribbon_inst}))
	clear(&app.extras.instances)
	hair_strands_render(
		&state, core.read(&w.strands), core.read(&w.colliders), core.read(&w.meshes),
		core.read(&w.worlds), core.read(&w.parents), core.read(&w.hidden),
		core.read(&w.winds), core.read(&w.gravities), core.read(&w.volumes),
		core.read(&w.sections), core.read(&w.splines),
		&app, &app.extras, sim_time, sim_frame, id, &poses, problems,
	)
	if !testing.expect(t, gpu.renderer_frame(renderer, {camera = camera}), renderer.error) {return}
	rhi.device_wait_idle(device)
	testing.expect(t, erender.pose_active_frame(renderer, scalp_pose))
	testing.expect(t, !state.slots[0].reset)

	woke := make([]gpu.Gpu_Posed_Vertex, rslot.vertices_posed, context.temp_allocator)
	if !testing.expect(t, rhi.buffer_read_slice(device, renderer.scene.vertex_buffer, u64(rslot.posed_word) * 4, woke)) {return}
	for v, i in woke {
		k := (state.slots[0].ribbon_vmap[i] >> 1) & 0x7FFF
		expected_y := f32(2.5) + f32(k) * 0.1
		testing.expectf(t, abs(v.position.y - expected_y) < 1e-3, "woken strand point %d at y=%.4f want %.4f", k, v.position.y, expected_y)
	}
	testing.expectf(t, rhi.device_validation_errors(device) == 0, "validation: %s", rhi.device_validation_message(device))
}

// Hair_Fiber on authored cards: the base lobe leans from root to tip down v, or along u with
// along_u, on a card whose uvs are mirrored and on a mirrored instance as on a plain one, and a
// masked material is shaded by the program as an opaque one is.
@(test)
gpu_hair_fiber_leans_its_lobes_from_root_to_tip_on_cards :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root, _ := filepath.clean(ROOT, context.temp_allocator)
	loaded, problem := gpu.shader_assets_load(fmt.tprintf("%s/.mirai/test-shaders/hair_strands", root))
	if !testing.expect(t, problem == "", problem) {return}
	device := shared_device.take_or_skip(t)
	if device == nil {
		gpu.shader_assets_destroy(&loaded)
		return
	}
	renderer := new(gpu.Renderer); defer free(renderer)
	settings := gpu.DEFAULT_SETTINGS
	settings.taa, settings.gi_enabled = false, false
	if !testing.expect(t, gpu.renderer_init(renderer, {device = device, width = 64, height = 48, settings = settings, shaders = &loaded}), renderer.error) {return}
	defer gpu.renderer_destroy(renderer)

	assets: host.Assets
	folder := base.test_folder(t, "hair-cards")
	if folder == "" || !testing.expect(t, host.assets_init(&assets, {root = folder, renderer = renderer})) {return}
	defer host.assets_destroy(&assets)
	gpu.scene_world(renderer, 1)

	// A card that faces +Z: v runs down it, and u towards +X, or towards -X with mirrored uvs.
	cards: [2]gpu.Mesh_Handle
	for &card, mirrored in cards {
		positions := [4][3]f32{{-0.5, 0.5, 0}, {-0.5, -0.5, 0}, {0.5, 0.5, 0}, {0.5, -0.5, 0}}
		normals := [4][3]f32{{0, 0, 1}, {0, 0, 1}, {0, 0, 1}, {0, 0, 1}}
		uvs := [4][2]f32{{0, 0}, {0, 1}, {1, 0}, {1, 1}}
		if mirrored == 1 {for &uv in uvs {uv.x = 1 - uv.x}}
		indices := [6]u32{0, 1, 2, 2, 1, 3}
		id, made := host.assets_mesh_generate(&assets, geom.Mesh{positions = positions[:], normals = normals[:], uvs = uvs[:], indices = indices[:]}, options = {no_lods = true, label = "hair card"})
		if !testing.expect(t, made) {return}
		card = host.assets_mesh(&assets, id).handle
	}

	program := erender.program_find(&assets, HAIR_SURFACE_PROGRAM, .Surface)
	if !testing.expect(t, program != nil) {return}
	axis, shift := erender.program_parameter(program, "along_u"), erender.program_parameter(program, "lobe_shift")
	if !testing.expect(t, axis != nil && shift != nil) {return}
	cases := []struct {
		name:                                    string,
		along_u, mirrored_uvs, mirrored_instance, masked: bool,
		along:                                            [3]f32, // from root to tip, in the world
	}{
		{"v", false, false, false, false, {0, -1, 0}},
		{"v with mirrored uvs", false, true, false, false, {0, -1, 0}},
		{"v on a mirrored instance", false, false, true, false, {0, -1, 0}},
		{"v of a masked material", false, false, false, true, {0, -1, 0}},
		{"u", true, false, false, false, {1, 0, 0}},
		{"u with mirrored uvs", true, true, false, false, {-1, 0, 0}},
		{"u on a mirrored instance", true, false, true, false, {-1, 0, 0}},
		{"u of a masked material", true, false, false, true, {1, 0, 0}},
	}
	camera := gpu.Camera{position = {0, 0, 2}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 30, near = 0.05, far = 100, exposure = gpu.UNIT_EXPOSURE}
	texels := make([][4]f16, renderer.targets.width * renderer.targets.height, context.temp_allocator)
	layers := transmute(u32)(asset.Material_Layers{.Coat, .Anisotropy, .Diffuse_Transmission})
	for c, i in cases {
		desc := host.assets_material_values(&assets, 0)
		desc.two_sided = true
		if c.masked {desc.alpha_mode, desc.alpha_cutoff = .Mask, 0.5}
		desc.program_id = program.id
		desc.custom_params = erender.program_defaults(program)
		base.text_set(desc.program[:], HAIR_SURFACE_PROGRAM)
		set := erender.program_parameter_set(&desc.custom_params, axis, {f64(u8(c.along_u)), 0, 0, 0})
		set &&= erender.program_parameter_set(&desc.custom_params, shift, {0.4, 0, 0, 0})
		row, derived := host.assets_material_derive(&assets, desc)
		if !testing.expectf(t, set && derived, "%s: its material", c.name) {continue}
		host.assets_commit(&assets)
		transform := gpu.Mat4(1)
		if c.mirrored_instance {transform[0, 0] = -1}
		testing.expect(t, gpu.scene_update(renderer, 0, {
			{object_id = u64(i + 1), mesh = cards[int(c.mirrored_uvs)], transform = transform, tint = {1, 1, 1}, material = erender.Material_Handle(row)},
		}, true), renderer.error)
		for _ in 0 ..< 2 {
			if !testing.expect(t, gpu.renderer_frame(renderer, {camera = camera}), renderer.error) {return}
		}
		rhi.device_wait_idle(device)
		if !testing.expect(t, rhi.texture_read(device, renderer.targets.normal, mem.slice_data_cast([]u8, texels))) {return}
		texel := texels[(renderer.targets.height / 2) * renderer.targets.width + renderer.targets.width / 2]
		normal, _, present := gpu.gbuffer_normal_decode([4]f32{f32(texel.x), f32(texel.y), f32(texel.z), f32(texel.w)})
		// normalize(n + 1.5 tan(0.4) along): 0.536 along the fiber and 0.844 towards the eye.
		lean := linalg.dot(normal, c.along)
		testing.expectf(t, present & layers == layers && abs(lean - 0.536) < 0.03 && abs(normal.z - 0.844) < 0.03,
			"%s: the base lobe leans %v from root to tip, with normal %v and layers %x", c.name, lean, normal, present)
	}
	testing.expectf(t, rhi.device_validation_errors(device) == 0, "validation: %s", rhi.device_validation_message(device))
}
