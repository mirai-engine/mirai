package mirai_render

import "core:testing"
import "mirai:rhi"
import mm "mirai:std/math"

// The surface an extension gives over an eye (frame_solid_top) holds the camera of a pass at that eye in the
// solid while under it, measured from the origin of the frame: far from the centre of the world, after the
// origin jumped, as near it. A pass of another camera (another view of the screen) keeps the top of the box:
// it is not under the waves over the first eye.
@(test)
glass_medium_takes_the_top_of_its_eye_from_the_origin_of_the_frame :: proc(t: ^testing.T) {
	medium_at :: proc(r: ^Renderer, camera: Vec3, culled := false, layers := LAYERS_ALL) -> (u32, f32, Solid_Cuts) {
		pass := Pass{r = r}
		f := Gpu_Frame{camera_position = {camera.x, camera.y, camera.z, 0.1}, layers = layers}
		if culled {f.frustum[0] = {0, 1, 0, -1e5}}
		glass_visible(&pass, &f)
		return pass.glass_medium, pass.glass_medium_top, pass.glass_cuts
	}
	r := new(Renderer)
	defer free(r)
	append(&r.scene.meshes, Mesh_Record{})
	defer delete(r.scene.meshes)
	defer {delete(r.scene.translucent);delete(r.scene.instances);delete(r.scene.instance_keys)}
	// A sheet of water whose box reaches from 590 to 601 m (crests over a still surface at 600), in the world.
	for origin in ([]Vec3{{}, {0, 1024, 0}, {-2048, 0, 3072}}) {
		clear(&r.scene.translucent);clear(&r.scene.instances);clear(&r.scene.instance_keys)
		r.origin = origin
		inst: Gpu_Instance
		inst.meta.w = 1 << INSTANCE_LAYERS_SHIFT
		inst.bounds_min = origin_point({-50, 590, -50}, origin)
		inst.bounds_max.xyz = origin_point({50, 601, 50}, origin)
		append(&r.scene.instances, inst)
		append(&r.scene.instance_keys, Instance_Key{object = 7, owner = 9})
		append(&r.scene.translucent, Translucent{instance = 0, medium = 3})
		r.solid_top_count = 0
		// The eye at 599.6 m, over a trough whose surface is at 599.2 there (more than GLASS_MEDIUM_NEAR under it): in the air.
		eye := Vec3{3, 599.6, -4}
		frame_solid_top(r, 7, 9, eye, 599.2)
		medium, top, _ := medium_at(r, origin_point(eye, origin))
		testing.expectf(t, medium == 0, "origin %v: the eye over the trough is in the air (top %v)", origin, top)
		// The same eye under a crest at 599.9: in the water, the top where the extension said, from the origin.
		r.solid_top_count = 0
		frame_solid_top(r, 7, 9, eye, 599.9)
		medium, top, _ = medium_at(r, origin_point(eye, origin))
		testing.expectf(t, medium == 1 && abs(top - origin_point({0, 599.9, 0}, origin).y) < 1e-3, "origin %v: the eye under the crest is in the water at its top (%v, top %v)", origin, medium, top)
		// Another view, 20 m away at the same height: not at the eye the top was given for, so the box's top
		// holds it (in the water, under 601), not the trough of the first eye.
		medium, top, _ = medium_at(r, origin_point({23, 599.95, -4}, origin))
		testing.expectf(t, medium == 1 && abs(top - origin_point({0, 601, 0}, origin).y) < 1e-3, "origin %v: another view keeps the top of the box (%v, top %v)", origin, medium, top)
		// A sealed cabin stays in world space until the view picks its origin. The sheet may be behind the eye.
		r.solid_top_count = 0
		room, _ := mm.transform_inverse_matrix({eye, mm.QUAT_IDENTITY, {4, 0.4, 8}})
		cabin := mm.mat4_rows(room)
		frame_solid_top(r, 7, 9, eye, 600, {cabin})
		instance, _, air := medium_at(r, origin_point(eye, origin), culled = true)
		testing.expect_value(t, instance, u32(1))
		testing.expect_value(t, air.count, u32(1))
		testing.expect_value(t, air.boxes[0], origin_from_world(cabin, origin))
		instance, _, air = medium_at(r, origin_point(eye + {8, 0, 0}, origin), culled = true)
		testing.expect_value(t, instance, u32(0))
		testing.expect_value(t, air.count, u32(0))
		instance, _, air = medium_at(r, origin_point(eye, origin), layers = 2)
		testing.expect_value(t, instance, u32(0))
		testing.expect_value(t, air.count, u32(0))
		// A visible sheet with dry cuts binds its cuts even from the air above it.
		above := Vec3{3, 620, -4}
		r.solid_top_count = 0
		frame_solid_top(r, 7, 9, above, 600, {cabin})
		instance, _, air = medium_at(r, origin_point(above, origin))
		testing.expect_value(t, instance, u32(1))
		testing.expect_value(t, air.count, u32(1))
	}
	// A pane tilted 45 degrees has air under it even inside its world bounds.
	r.origin, r.solid_top_count = {}, 0
	r.scene.meshes[0] = {flags = MESH_FLAG_CLOSED, bounds_min = {-2,-0.1,-2}, bounds_max = {2,0.1,2}}
	inst := &r.scene.instances[0]
	inst.bounds_min, inst.bounds_max.xyz = {-1.5,-1.5,-2}, {1.5,1.5,2}
	inst.world_inv = {{0.7071,0.7071,0,0}, {-0.7071,0.7071,0,0}, {0,0,1,0}}
	for c in ([]struct {at: Vec3, medium: u32}{{{0,-2,0},0}, {{1,0,0},0}, {{1,1,0},1}}) {
		instance, _, _ := medium_at(r, c.at)
		testing.expect_value(t, instance, c.medium)
	}
}

// The raster of the blends leaves out in hardware the back faces fragment_blended
// would discard: of an instance whose every glass (forward) material shows only
// its front, turned for one that mirrors its mesh. A thin sheet, a two-sided
// blend, a slot of either beside one-sided ones and the solid the camera may be
// in keep both faces.
@(test)
glass_raster_leaves_out_back_faces_only_where_every_material_shows_its_front :: proc(t: ^testing.T) {
	solid := DEFAULT_MATERIAL
	solid.alpha_mode, solid.transmission, solid.thickness = .Blend, 1, 0.5
	sheet := solid
	sheet.thickness = 0
	blend := DEFAULT_MATERIAL
	blend.alpha_mode = .Blend
	sided_blend := blend
	sided_blend.two_sided = true
	Case :: struct {
		name:                       string,
		a, b:                       Material_Desc,
		glass_front, forward_front: bool,
	}
	cases := []Case{
		{"solid glass", solid, solid, true, true},
		{"thin sheet", sheet, sheet, false, true},
		{"solid beside a sheet", solid, sheet, false, true},
		{"one-sided blend", blend, blend, true, true},
		{"two-sided blend", sided_blend, sided_blend, true, false},
		{"one-sided beside a two-sided blend", blend, sided_blend, true, false},
		{"solid glass beside a one-sided blend", solid, blend, true, true},
	}
	vertices, indices := edit_grid(2, 1)
	defer delete(vertices)
	defer delete(indices)
	for c in cases {
		r := new(Renderer)
		defer free(r)
		r.allocator = context.allocator
		scene_init(r)
		defer scene_destroy(r)
		materials_set(r, {c.a, c.b})
		mesh, ok := edit_add(r, vertices[:], indices[:], {1, 2})
		if !testing.expectf(t, ok, "%s: the mesh is added", c.name) {continue}
		a := instance_alpha(&r.scene, r.scene.meshes[mesh], GPU_NONE).translucent
		testing.expectf(t, a.glass_front == c.glass_front && a.forward_front == c.forward_front,
			"%s: glass front %v forward front %v", c.name, a.glass_front, a.forward_front)
	}
	Cull_Case :: struct {
		entry:  Translucent,
		glass:  bool,
		medium: u32,
		cull:   rhi.Cull_Mode,
	}
	cull_cases := []Cull_Case{
		{{instance = 4, glass_front = true}, true, 0, .Back},
		{{instance = 4, glass_front = true, mirrored = true}, true, 0, .Front},
		{{instance = 4, glass_front = true}, true, 5, .None},
		{{instance = 4, glass_front = true, mirrored = true}, true, 5, .None},
		{{instance = 4, glass_front = true}, true, 3, .Back},
		{{instance = 4}, true, 0, .None},
		{{instance = 4, forward_front = true}, false, 0, .Back},
		{{instance = 4, forward_front = true, mirrored = true}, false, 5, .Front},
		{{instance = 4, glass_front = true}, false, 0, .None},
	}
	for c, i in cull_cases {
		cull := translucent_cull(c.entry, c.glass, c.medium)
		testing.expectf(t, cull == c.cull, "case %d: %v, glass %v, medium %d: cull %v, wanted %v", i, c.entry, c.glass, c.medium, cull, c.cull)
	}
	mirror := [3]Vec4{{-2, 0, 0, 1}, {0, 1, 0, 0}, {0, 0, 3, 0}}
	turned := [3]Vec4{{0, 1, 0, 0}, {-1, 0, 0, 0}, {0, 0, 1, 0}}
	testing.expect(t, rows_mirrored(mirror) && !rows_mirrored(turned), "a scale of -1 mirrors, a turn does not")
}
