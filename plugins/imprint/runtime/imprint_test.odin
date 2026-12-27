package imprint

import "core:testing"
import "mirai:core"
import "mirai:std/base"
import mm "mirai:std/math"
import phys "plugins:physics/runtime"
import vfx "plugins:vfx/runtime"

// A stamp presses all of its depth on the ground, less as it rises, and
// nothing from its reach up; one without reach presses only on the ground.
@(test)
a_stamp_presses_less_the_higher_it_is :: proc(t: ^testing.T) {
	stamp := Imprint_Stamp{radius = 0.3, depth = 0.2, reach = 0.1}
	testing.expect_value(t, stamp_press(stamp, 0), 0.2)
	testing.expect_value(t, stamp_press(stamp, -0.05), 0.2)
	testing.expect(t, abs(stamp_press(stamp, 0.05) - 0.1) < 1e-6, "halfway up its reach it presses half its depth")
	testing.expect_value(t, stamp_press(stamp, 0.1), 0)
	testing.expect_value(t, stamp_press(stamp, 1), 0)
	stamp.reach = 0
	testing.expect_value(t, stamp_press(stamp, 0), 0.2)
	testing.expect_value(t, stamp_press(stamp, 0.01), 0)
	stamp.depth = 0
	testing.expect_value(t, stamp_press(stamp, 0), 0)
}

// A stamp with a stride leaves a print each stride it goes, on alternate
// sides of where it goes, half its gait away; between prints, none.
@(test)
a_stride_leaves_prints_on_alternate_sides :: proc(t: ^testing.T) {
	stamp := Imprint_Stamp{radius = 0.1, depth = 0.1, stride = 0.6, gait = 0.3}
	stride := Stride{entity = core.Entity(1)}
	forward := [3]f32{1, 0, 0}
	_, early := stride_print(&stride, stamp, {0, 0, 0}, forward, 0.4)
	testing.expect(t, !early, "no print before a stride")
	first, ok := stride_print(&stride, stamp, {1, 0, 0}, forward, 0.4)
	testing.expect(t, ok, "a print once it went a stride")
	second, again := stride_print(&stride, stamp, {2, 0, 0}, forward, 0.6)
	testing.expect(t, again, "and one each stride after")
	testing.expect(t, abs(first.z) > 0.149 && abs(first.z) < 0.151 && abs(second.z) > 0.149 && first.z * second.z < 0, "half the gait away, on alternate sides")
	testing.expect(t, first.x == 1 && second.x == 2, "where it stands along its way")
	testing.expect(t, abs(stride.travelled - 0.2) < 1e-5, "what it went past the stride counts for the next one")
}

// A stamp without a radius is as wide and as low as its collider lies on the ground, turned, scaled and off
// center as it is; what a stamp gives stays, and one that fits nothing is a person's.
@(test)
a_stamp_takes_the_shape_of_its_collider :: proc(t: ^testing.T) {
	box := phys.collider_box({0.5, 1, 0.2})
	raised := phys.collider_capsule(0.4, 0.5)
	raised.center = {0, 0.9, 0}
	hull := phys.COLLIDER_DEFAULT
	hull.kind = .Hull
	start := IMPRINT_STAMP_DEFAULT
	own, low := start, start
	own.radius, own.reach = 0.2, 0
	low.bottom, low.reach = 0.7, 0.05
	at := mm.Transform{position = {3, 10, -4}, rotation = 1, scale = 1}
	turned := proc(at: mm.Transform, axis: [3]f32, angle: f32) -> mm.Transform {
		at := at
		at.rotation = mm.quat_axis_angle(axis, angle)
		return at
	}
	grown := at
	grown.scale = {2, 2, 2}
	QUARTER :: f32(mm.PI / 2)
	Case :: struct {name: string, stamp: Imprint_Stamp, collider: phys.Collider, has: bool, pose: mm.Transform, radius, bottom, reach: f32}
	for c in ([]Case{
		{"a ball", start, phys.collider_sphere(0.6), true, at, 0.6, 0.6, 0.2},
		{"a scaled ball", start, phys.collider_sphere(0.6), true, grown, 1.2, 1.2, 0.4},
		{"a character on its feet", start, raised, true, at, 0.4, 0, 0.4 / 3},
		{"a box", start, box, true, at, 0.2, 1, 0.2 / 3},
		{"a box lying on its thin side", start, box, true, turned(at, {1, 0, 0}, QUARTER), 0.5, 0.2, 0.5 / 3},
		{"a turned box", start, box, true, turned(at, {0, 1, 0}, 0.7), 0.2, 1, 0.2 / 3},
		{"a wheel", start, phys.collider_cylinder(0.35, 0.1), true, turned(at, {0, 0, 1}, QUARTER), 0.1, 0.35, 0.1 / 3},
		{"a hull", start, hull, true, at, 1, 2, 1.0 / 3},
		{"a radius of its own", own, box, true, at, 0.2, 0, 0},
		{"a bottom and a reach of its own", low, phys.collider_sphere(0.6), true, at, 0.6, 0.7, 0.05},
		{"no collider", start, {}, false, at, 0.3, 0, 0.1},
	}) {
		bounds := mm.Aabb{{2, 8, -6}, {4, 11, -1}}
		fit := stamp_fit(c.stamp, c.collider, c.has, bounds, c.collider.kind == .Hull, c.pose)
		testing.expectf(t, abs(fit.radius - c.radius) < 1e-4 && abs(fit.bottom - c.bottom) < 1e-4 && abs(fit.reach - c.reach) < 1e-4, "%s: radius %v, bottom %v, reach %v", c.name, fit.radius, fit.bottom, fit.reach)
		testing.expect(t, fit.depth == c.stamp.depth && fit.berm == c.stamp.berm)
	}
}

@(private)
@(test_world)
Imprint_Grid_World :: struct {
	using world: Test_World,
	grids: core.Table(vfx.Particle_Grid),
}

// Only the flat grid the program of the imprints reads its fluid from deposits into them.
@(test)
a_flat_fluid_grid_writes_the_ground_every_frame :: proc(t: ^testing.T) {
	w: Imprint_Grid_World
	if !test_world_init(t, &w) {return}
	defer test_world_destroy(&w)
	for c in ([]struct {name: string, height: u32, deposits: bool}{{IMPRINT_GRID, 1, false}, {FLUID_GRID, 32, false}, {FLUID_GRID, 1, true}}) {
		grid := vfx.PARTICLE_GRID_DEFAULT
		grid.cells.y = c.height
		base.text_set(grid.name[:], c.name)
		core.add(&w.grids, core.create(&w.entities), grid)
		test_world_settle(&w)
		testing.expectf(t, fluid_deposits(core.read(&w.grids)) == c.deposits, "%s, %d cells high", c.name, c.height)
	}
}
