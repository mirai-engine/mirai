package mirai_render

import "core:testing"
import mm "mirai:std/math"

// Glass is taken as behind the water only where a surface can lie between the
// eye and it: not while both are on one side of the box around the surface.
@(test)
water_covers_only_glass_across_its_surface :: proc(t: ^testing.T) {
	entries := [?]Translucent{{box = {min = {-50, -1, -50}, max = {50, 1, 50}}}}
	p := Pass{translucent = entries[:], water_count = 1}
	box :: proc(x, y: f32) -> mm.Aabb {return {min = {x - 0.5, y - 0.5, -0.5}, max = {x + 0.5, y + 0.5, 0.5}}}
	Case :: struct {eye: Vec3, box: mm.Aabb, covers: bool}
	for c in ([]Case{
		{{0, 5, 0}, box(0, 3), false},   // both over the crests
		{{0, 5, 0}, box(0, -4), true},   // seen through the surface
		{{0, 5, 0}, box(0, 1), true},    // across the crests
		{{0, -5, 0}, box(0, -3), false}, // both under the troughs
		{{0, -5, 0}, box(0, 4), true},   // through it from below
		{{70, -5, 0}, box(60, 4), false}, // beside a lake
		{{0, 0, 0}, box(0, 3), true},    // the eye among the waves
	}) {
		testing.expectf(t, water_may_cover(&p, c.box, c.eye) == c.covers, "eye %v, glass %v", c.eye, c.box)
	}
	p.water_count = 0
	testing.expect(t, !water_may_cover(&p, box(0, -4), {0, 5, 0}))
}

// The pass of the water takes what an extension declares as water only while
// it is an open surface of one solid glass, and the glass layer or the forward pass draws the rest.
@(test)
water_is_an_open_surface_of_solid_glass_declared_as_such :: proc(t: ^testing.T) {
	s := Scene_State{}
	defer {delete(s.instances); delete(s.instance_lists); delete(s.meshes); delete(s.translucent); delete(s.writers)}
	Case :: struct {water, closed, solid, lit, taken: bool}
	for c in ([]Case{
		{true, false, true, false, true},
		{false, false, true, false, false}, // an open windshield
		{true, true, true, false, false},   // a closed block
		{true, false, false, false, false}, // a thin sheet
		{true, false, false, true, false},  // an opaque or blended water
	}) {
		clear(&s.instances); clear(&s.instance_lists); clear(&s.meshes); clear(&s.translucent)
		append(&s.instances, Gpu_Instance{meta = {INSTANCE_WATER if c.water else 0, 0, 0, 0}})
		resize(&s.instance_lists, 1)
		append(&s.meshes, Mesh_Record{})
		s.meshes[0].flags = MESH_FLAG_CLOSED if c.closed else 0
		instance_lists_set(&s, 0, {blended = true, translucent = {slots = 1, glass = !c.lit, forward = c.lit, lit_blend = c.lit, medium = 1 if c.solid else 0}})
		if !testing.expect_value(t, len(s.translucent), 1) {return}
		testing.expectf(t, s.translucent[0].water == c.taken, "%v", c)
		p := Pass{translucent = s.translucent[:]}
		water_in_frustum(&p)
		testing.expect_value(t, p.water_count, 1 if c.taken else 0)
		testing.expect_value(t, translucent_in_layer(s.translucent[0]), !c.taken && !c.lit)
	}
}

// The water takes of its background apart (Pass.wet_blend) only while something may be blended behind its
// surface: a blend, or a node that places what it draws by Water_Depth and says where, or not where.
@(test)
the_wet_background_is_taken_only_for_blends_behind_the_water :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	record :: proc(s: ^Stage_Pass, user: rawptr) {}
	above, under, away := mm.Aabb{{-1, 2, -1}, {1, 3, 1}}, mm.Aabb{{-1, -4, -1}, {1, -3, 1}}, mm.Aabb{{-1, -4, 90}, {1, -3, 92}}
	eye := Vec3{0, 5, 8}
	Node :: struct {asked, reads: bool, box: Maybe(mm.Aabb)}
	Case :: struct {name: string, blend: Translucent, node: Node, sheets, wet: bool}
	for c in ([]Case{
		{name = "nothing"},
		{name = "a blend over the water", blend = {forward = true, box = above}},
		{name = "a blend under it", blend = {forward = true, box = under}, wet = true},
		{name = "one nearer than all of it", blend = {forward = true, box = under, before = true}},
		{name = "glass over the water", blend = {glass = true, box = above}},
		{name = "glass under it", blend = {glass = true, box = under}, wet = true},
		{name = "particles over it", node = {true, true, above}},
		{name = "particles under it", node = {true, true, under}, wet = true},
		{name = "particles under it, out of sight", node = {true, true, away}},
		{name = "particles anywhere", node = {true, true, nil}, wet = true},
		{name = "a node in front of it", node = {true, false, nil}},
		{name = "a blend and an open solid in the glass layer", blend = {forward = true, box = above}, sheets = true, wet = true},
	}) {
		r.node_count, r.node_stages, r.node_uses = 0, {}, {}
		if c.node.asked {
			testing.expect(t, frame_node(r, {stage = .Blend, record = record, uses = {{resource = .Water_Depth}} if c.node.reads else {}, box = c.node.box}))
		}
		for origin in ([]Vec3{{}, {1024, 0, -2048}}) {
			// Boxes of nodes are of the world, those of the view from its origin.
			r.origin = origin
			for &node in r.nodes[:r.node_count] {
				if box, given := c.node.box.?; given {node.box = mm.Aabb{box.min + origin, box.max + origin}}
			}
			entries := [?]Translucent{{box = {{-50, -1, -50}, {50, 1, 50}}, glass = true, single = true}, c.blend}
			p := Pass{r = r, translucent = entries[:], draw_water = true, water_count = 1, glass_sheets = c.sheets}
			view, proj, _ := camera_matrices({position = eye, forward = {0, -5, -8}, up = {0, 1, 0}, fov_y = 60, near = 0.1}, 1, 500)
			f := Gpu_Frame{camera_position = {eye.x, eye.y, eye.z, 0.1}, frustum = frustum_from_eye(proj * matrix_from_eye(view), eye)}
			testing.expectf(t, blends_wet(&p, &f) == c.wet, "%s, from %v", c.name, origin)
			p.draw_water, p.water_count = false, 0
			testing.expectf(t, !blends_wet(&p, &f), "%s, without water", c.name)
		}
	}
	// A node asked for twice with other places draws in both.
	r.node_count = 0
	for box in ([]Maybe(mm.Aabb){above, above, under}) {frame_node(r, {stage = .Blend, record = record, box = box})}
	testing.expect(t, r.node_count == 1 && r.nodes[0].box == nil)
}
