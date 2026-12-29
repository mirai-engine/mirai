package mirai_render

import "core:testing"
import "mirai:asset"
import "mirai:render/abi"
import "mirai:rhi"
import mm "mirai:std/math"

// A blend that only reflects light is left out where it is too small, unless it
// is glass, and past where the media leave nothing of it. One around the eye,
// one the camera can be in, water and one with light of its own never are.
@(test)
glass_only_blends_without_light_of_their_own_are_lost_from_far :: proc(t: ^testing.T) {
	s: Scene_State
	// A pixel is 1 cm at a metre: at 100 m two of them are 2 m.
	f := Gpu_Frame{detail_eye = {0, 0, 0, 0.1}, detail_footprint = {0, 0.01, 0, 0}, cut = {1, 1, 0, 0}}
	at :: proc(z, size: f32) -> mm.Aabb {return {{0, 0, z}, {0, size, z}}}
	around := mm.Aabb{{-50, -50, -50}, {50, 50, 50}}
	for c in ([]struct {entry: Translucent, box: mm.Aabb, faint: f32, lost: bool}{
		{{forward = true}, at(100, 1.9), 0, true}, {{forward = true}, at(100, 2.1), 0, false},
		{{glass = true}, at(100, 1.9), 0, false}, {{glass = true}, at(100, 10), 90, true},
		{{forward = true}, at(100, 10), 90, true}, {{forward = true}, at(100, 10), 110, false},
		{{forward = true}, around, 0.5, false}, {{glass = true, medium = 1}, at(100, 1), 90, false},
		{{forward = true, water = true}, at(100, 1), 90, false}, {{forward = true, glows = true}, at(100, 1), 90, false},
	}) {
		testing.expectf(t, blend_lost(&s, &f, c.entry, c.box, 0, c.faint) == c.lost, "%v over %v m", c.entry, c.faint)
	}
	f.cut.y = 0
	testing.expect(t, !blend_lost(&s, &f, {forward = true}, at(100, 0.1), 0, 0), "without a least size every one shows")
}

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
	resize(&r.scene.instance_lists, 1)
	defer delete(r.scene.instance_lists)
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
		frame_solid_top(r, 7, 9, eye, 600, {{to_box = cabin}})
		instance, _, air := medium_at(r, origin_point(eye, origin), culled = true)
		testing.expect_value(t, instance, u32(1))
		testing.expect_value(t, air.count, u32(1))
		testing.expect_value(t, air.cuts[0].to_box, origin_from_world(cabin, origin))
		instance, _, air = medium_at(r, origin_point(eye + {8, 0, 0}, origin), culled = true)
		testing.expect_value(t, instance, u32(0))
		testing.expect_value(t, air.count, u32(0))
		instance, _, air = medium_at(r, origin_point(eye, origin), layers = 2)
		testing.expect_value(t, instance, u32(0))
		testing.expect_value(t, air.count, u32(0))
		// A visible sheet with dry cuts binds its cuts even from the air above it.
		above := Vec3{3, 620, -4}
		r.solid_top_count = 0
		frame_solid_top(r, 7, 9, above, 600, {{to_box = cabin}})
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
// would discard: of an instance whose every material the glass layer (the forward
// pass) may draw shows only its front, turned for one that mirrors its mesh. A
// thin sheet, a two-sided blend, a slot of either beside one-sided ones and the
// solid the camera may be in keep both faces.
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

// The glass layer draws glass, and the forward pass what lets no light through:
// the lit blends with light, the additive and the unlit ones by their emission alone.
// A program that may say unlit of a point leaves its material lit. Only
// glass is Glass for the pipelines a game makes first (abi.material_features).
@(test)
the_glass_layer_draws_glass_and_the_forward_pass_the_other_blends :: proc(t: ^testing.T) {
	glass := DEFAULT_MATERIAL
	glass.alpha_mode, glass.transmission = .Blend, 1
	blend := DEFAULT_MATERIAL
	blend.alpha_mode = .Blend
	additive := DEFAULT_MATERIAL
	additive.alpha_mode = .Additive
	opaque := DEFAULT_MATERIAL
	unlit := blend
	unlit.unlit = true
	unlit_program, says_unlit := unlit, blend
	unlit_program.program_id, says_unlit.program_id = 1, 2
	Case :: struct {
		name:             string,
		a, b:             Material_Desc,
		glass, forward:   bool,
		lit:              bool,
	}
	cases := []Case{
		{"glass", glass, glass, true, false, false},
		{"lit blend", blend, blend, false, true, true},
		{"additive", additive, additive, false, true, false},
		{"lit blend beside an additive one", blend, additive, false, true, true},
		{"glass beside a lit blend", glass, blend, true, true, true},
		{"opaque beside a lit blend", opaque, blend, false, true, true},
		{"unlit blend", unlit, unlit, false, true, false},
		{"unlit blend of a program", unlit_program, unlit_program, false, true, false},
		{"unlit blend beside a lit one", unlit, blend, false, true, true},
		{"blend of a program that says unlit", says_unlit, says_unlit, false, true, true},
	}
	vertices, indices := edit_grid(2, 1)
	defer delete(vertices)
	defer delete(indices)
	for c in cases {
		r := new(Renderer)
		defer free(r)
		r.allocator = context.allocator
		r.programs = {loaded = true, programs = {{id = 1, domain = .Surface}, {id = 2, domain = .Surface, standard = true, layers = {.Unlit}}}}
		scene_init(r)
		defer scene_destroy(r)
		materials_set(r, {c.a, c.b})
		mesh, ok := edit_add(r, vertices[:], indices[:], {1, 2})
		if !testing.expectf(t, ok, "%s: the mesh is added", c.name) {continue}
		entry := instance_alpha(&r.scene, r.scene.meshes[mesh], GPU_NONE).translucent
		testing.expectf(t, translucent_in_layer(entry) == c.glass && entry.forward == c.forward && entry.lit_blend == c.lit,
			"%s: glass %v, forward %v, lit %v", c.name, translucent_in_layer(entry), entry.forward, entry.lit_blend)
	}
	for mode in asset.Alpha_Mode {
		info := asset.MATERIAL_DEFAULTS
		info.alpha_mode = mode
		testing.expectf(t, abi.material_features(info) == ({.Decals} if mode == .Decal else {}), "%v: features %v", mode, abi.material_features(info))
		info.transmission = 1
		wanted := abi.Render_Features{.Decals} if mode == .Decal else {.Glass} if mode == .Blend || mode == .Opaque else {}
		testing.expectf(t, abi.material_features(info) == wanted, "%v that transmits: features %v", mode, abi.material_features(info))
	}
}

@(test)
only_visible_blends_reserve_draws_and_ask_for_back_lighting :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	r.features_ready = {.Glass}
	defer delete(r.scene.instances)
	defer delete(r.scene.translucent)
	defer delete(r.scene.meshes)
	resize(&r.scene.instance_keys, 2)
	defer delete(r.scene.instance_keys)
	resize(&r.scene.instance_lists, 2)
	defer delete(r.scene.instance_lists)
	append(&r.scene.meshes, Mesh_Record{})
	for layer, i in ([2]u32{1, 2}) {
		inst: Gpu_Instance
		inst.meta.w = layer << INSTANCE_LAYERS_SHIFT
		inst.bounds_min.xyz, inst.bounds_max.xyz = {-1, -1, -1}, {1, 1, 1}
		append(&r.scene.instances, inst)
		append(&r.scene.translucent, Translucent{
			instance = u32(i), slots = 4, multi_program = i == 1,
			glass = true, transmits = i == 1, medium = u32(i),
		})
	}
	for c in ([]struct {layers: u32, room: int, back: bool}{
		{1, 1, false}, {2, 4, true}, {3, 5, true}, {0, 0, false}, {1, 1, false},
	}) {
		p := Pass{r = r}
		p.frame.layers = c.layers
		translucency_in_frustum(&p, &p.frame)
		testing.expectf(t, p.blend_draw_room == c.room && p.glass_transmits == c.back,
			"layers %d, draw capacity %d, back %v", c.layers, p.blend_draw_room, p.glass_transmits)
		testing.expectf(t, p.glass_sheets == c.back, "layers %d: the mesh of the solid is open", c.layers)
		r.scene.meshes[0].flags = MESH_FLAG_CLOSED
		p = Pass{r = r}
		p.frame.layers = c.layers
		translucency_in_frustum(&p, &p.frame)
		testing.expectf(t, !p.glass_sheets, "layers %d: a closed solid is no sheet", c.layers)
		r.scene.meshes[0].flags = 0
	}
}

// The medium can put an exit in place of the surface. It does not ask
// the lighting pass for the transmission ray of a diffuse back.
@(test)
the_sun_maps_answer_for_a_glass_front_on_either_side_of_a_medium :: proc(t: ^testing.T) {
	Case :: struct {
		name: string,
		maps, medium: u32,
		height: f32,
		transmits, mapped, exit: bool,
	}
	for c in ([]Case{
		{"sheet", 1, 0, 0, false, true, false},
		{"unmapped", 0, 0, 0, false, false, false},
		{"back light", 3, 0, 0, true, false, false},
		{"crossing", 3, 1, 0, false, true, true},
		{"at the limit", 3, 1, GLASS_MEDIUM_NEAR, false, true, true},
		{"above dry cuts", 3, 1, GLASS_MEDIUM_NEAR + 0.01, false, true, false},
		{"back under water", 3, 1, -1, true, false, true},
	}) {
		p := Pass{glass_medium = c.medium, glass_transmits = c.transmits}
		p.frame.sun_maps.x = c.maps
		p.glass_medium_top = 5
		p.frame.camera_position.y = p.glass_medium_top + c.height
		testing.expectf(t, glass_mapped(&p) == c.mapped, "%s", c.name)
		testing.expectf(t, glass_can_exit(&p) == c.exit, "%s: medium exit", c.name)
	}
}
