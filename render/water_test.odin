package mirai_render

import "core:testing"
import mm "mirai:std/math"

// Glass is drawn behind the water only where a surface can lie between the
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
// it is an open surface of one solid glass, and the glass layers draw the rest.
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
		instance_lists_set(&s, 0, {blended = true, translucent = {slots = 1, glass = !c.lit, lit_blend = c.lit, medium = 1 if c.solid else 0}})
		if !testing.expect_value(t, len(s.translucent), 1) {return}
		testing.expectf(t, s.translucent[0].water == c.taken, "%v", c)
		p := Pass{translucent = s.translucent[:]}
		water_in_frustum(&p)
		testing.expect_value(t, p.water_count, 1 if c.taken else 0)
		testing.expect_value(t, translucent_in_layers(s.translucent[0]), !c.taken)
	}
}
