package cloth

import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "mirai:asset"
import "mirai:core"
import erender "mirai:engine/render"
import escene "mirai:engine/scene"
import volume "mirai:engine/volume"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"

// Composable GPU XPBD cloth plugin: attaches onto any static or skinned mesh's
// Pose_Slot via erender.posed_acquire_deform (Deform_Stack) with GPU recompute
// tangents enabled. One path simulates the mesh of the entity or, with
// Cloth.proxy, a coarser mesh the vertices of the entity follow: particles with
// the mass of the fabric around them, stretch and dihedral bending in physical
// units, geodesic tethers, the air on each live triangle, gravity, fluid
// drag/buoyancy, the motion of the entity in the world, teleport reset, the
// drive toward the animated pose, its backstop, and GPU bone-attached sphere
// and tapered capsule colliders: those listed, or the bodies of its bones
// (body_colliders.odin). The particles are posed on the GPU with the
// influences of their own mesh and the joints of the skin (skin_joints): the
// cloth reads no vertex of the pose it writes.

CLOTH_CAPACITY :: 32
CLOTH_COLLIDERS_MAX :: 16
CLOTH_FLUID_MAX :: 8
CLOTH_MAX_PARTICLES :: 32768
CLOTH_MAX_CONSTRAINTS :: 196608
CLOTH_MAX_TRIS :: 65536
CLOTH_MAX_VERTICES :: 65536
CLOTH_AIR_DENSITY :: f32(1.225) // kg/m^3

Cloth_Weight_Mode :: enum u8 {
	Auto_Top,      // pins the band at the top of pin_axis; the rest is free, with every map whole
	Vertex_Colors, // red: max distance (0 pins), green: backstop distance, blue: backstop radius, alpha: animation drive
}

Cloth_Collider_Kind :: enum u32 {
	Sphere  = 0,
	Capsule = 1,
}

Cloth_Collider :: struct {
	point_a:  [3]f32, // sphere center or capsule start, in the space of its bone (of the entity when bone < 0)
	radius:   f32,    // metres; of a capsule, at point_a
	point_b:  [3]f32, // capsule end (unused for sphere)
	bone:     i32,    // joint of the mesh of the entity that carries it; < 0: none
	kind:     Cloth_Collider_Kind,
	friction: f32,    // [0..1] Coulomb friction against the motion of the collider
	radius_b: f32,    // metres at point_b of a capsule that tapers; 0: radius
}

// 48 bytes matching cloth_common.slang Cloth_Collider.
@(private)
Gpu_Cloth_Collider :: struct {
	point_a:  [3]f32, // in the space of the entity; of a bone, where the mesh has it at bind
	radius:   f32,
	point_b:  [3]f32,
	bone:     i32,
	kind:     u32,
	friction: f32,
	radius_b: f32,
	pad0:     u32,
}
#assert(size_of(Gpu_Cloth_Collider) == 48)

@(component, description = "Simulates this entity's mesh as GPU XPBD cloth on top of its static or skinned pose.")
Cloth :: struct {
	weight_mode:        Cloth_Weight_Mode,
	substeps:           u8 `mirai:"min=1,max=16"`,
	pin_axis:           [3]f32,
	pin_band:           f32 `mirai:"min=0,max=1"`,
	max_distance:       f32 `mirai:"min=0,unit=m"`,         // from the animated pose, where its map is whole; 0: any
	density:            f32 `mirai:"min=0.01,unit=kg/m2"`,  // of the fabric: with the area around a vertex, its mass
	stretch_compliance: f32 `mirai:"min=0,unit=m/N"`,       // the strain a newton per metre of width gives the fabric
	bend_compliance:    f32 `mirai:"min=0,unit=1/(N m)"`,   // the curvature a newton metre per metre of width gives it
	tether_scale:       f32 `mirai:"min=0"`,                // of the length along the cloth to the nearest pinned vertex, which none goes past; 0: no tethers
	damping:            f32 `mirai:"min=0,unit=1/s"`,       // of the velocity of the cloth over that of its entity
	drag:               f32 `mirai:"min=0"`,                // drag coefficient of a face square to the air
	lift:               f32 `mirai:"min=0"`,                // lift coefficient of a face the air slides along
	fluid_drag:         f32 `mirai:"min=0,unit=1/s"`,
	fluid_buoyancy:     f32 `mirai:"min=0,max=2"`,
	gravity_scale:      f32,
	inertia_scale:      f32 `mirai:"min=0,max=1"`,          // the share of the motion of its entity the cloth is left behind by
	teleport_distance:  f32 `mirai:"min=0,unit=m"`,         // a move of the entity past it in one frame starts the cloth again; 0: none does
	collision_margin:   f32 `mirai:"min=0,unit=m"`,
	anim_drive:         f32 `mirai:"min=0,unit=1/s"`,       // how fast its free vertices are drawn to the animated pose where its map is whole; 0: not at all
	backstop_radius:    f32 `mirai:"min=0,unit=m"`,         // sphere behind the animated surface the cloth stays out of, where its map is whole; 0: none
	backstop_distance:  f32 `mirai:"min=0,unit=m"`,         // from the animated surface to that sphere, along its normal inward
	bind_distance:      f32 `mirai:"min=0,unit=m"`,         // with a proxy: a vertex of the mesh farther from it than this keeps its own pose; 0: every vertex follows
	proxy:              base.Asset_Id,                      // optional simulation .mesh (cloth.proxy.generate), or the entity's own to simulate it whole; zero simulates the entity's own mesh and, past CLOTH_OWN_TRIANGLES, a proxy made of it when the cloth is
}

// A light woven fabric: 350 g/m^2, a membrane of 2 kN/m and a plate of 0.5 mN m.
CLOTH_DEFAULT :: Cloth{
	weight_mode        = .Auto_Top,
	substeps           = 4,
	pin_axis           = {0, 1, 0},
	pin_band           = 0.08,
	max_distance       = 0,
	density            = 0.35,
	stretch_compliance = 0.0005,
	bend_compliance    = 2000,
	tether_scale       = 1.0,
	damping            = 0.5,
	drag               = 1.0,
	lift               = 0.25,
	fluid_drag         = 8.0,
	fluid_buoyancy     = 0.65,
	gravity_scale      = 1.0,
	inertia_scale      = 1.0,
	teleport_distance  = 2.0,
	collision_margin   = 0.01,
}

@(component, description = "Sphere and capsule colliders (static or bone-attached on GPU) for a Cloth entity. Without this, a cloth on a rig with a Ragdoll meets the capsules and spheres of its bodies; empty, it meets none.")
Cloth_Colliders :: struct {
	items: [CLOTH_COLLIDERS_MAX]Cloth_Collider,
	count: u32,
}

@(private)
Gpu_Fluid_Region :: struct {
	inv_row0:   [4]f32,
	inv_row1:   [4]f32,
	inv_row2:   [4]f32,
	extents:    [4]f32,
	origin_y:   [4]f32,
	kind:       u32,
	dry:        u32,
	pad0, pad1: u32,
}
#assert(size_of(Gpu_Fluid_Region) == 96)

@(private)
Gpu_Fluid_Env :: struct {
	count:            u32,
	pad0, pad1, pad2: u32,
	regions:          [CLOTH_FLUID_MAX]Gpu_Fluid_Region,
}
#assert(size_of(Gpu_Fluid_Env) == 16 + CLOTH_FLUID_MAX * 96)

@(private)
Gpu_Aero_Params :: struct {
	particle_base:  u32,
	particle_count: u32,
	corner_base:    u32,
	pad0:           u32,
	sub_dt:         f32,
	drag:           f32,
	lift:           f32,
	air_share:      f32,
	time:           f32,
	ride:           f32,
	pad1, pad2:     f32,
	wind_local:     [4]f32,
	world_rows:     [3][4]f32,
	frame_rows:     [3][4]f32,
}
#assert(size_of(Gpu_Aero_Params) == 160)

@(private)
Gpu_Predict_Params :: struct {
	particle_base:    u32,
	particle_count:   u32,
	joint_first:      u32,
	joint_count:      u32,
	flags:            u32,
	sub_dt:           f32,
	substep_frac:     f32,
	damping:          f32,
	fluid_drag:       f32,
	fluid_buoyancy:   f32,
	inertia_scale:    f32,
	anim_drive:       f32,
	inv_density:      f32,
	pad0, pad1, pad2: f32,
	gravity_local:    [4]f32,
	world_rows:       [3][4]f32,
	frame_rows:       [3][4]f32,
}
#assert(size_of(Gpu_Predict_Params) == 176)

@(private)
Gpu_Solve_Params :: struct {
	particle_base:    u32,
	constraint_first: u32,
	constraint_count: u32,
	kind:             Cloth_Constraint_Kind,
	alpha:            f32,
	pad0, pad1, pad2: u32,
}
#assert(size_of(Gpu_Solve_Params) == 32)

@(private)
Gpu_Collide_Params :: struct {
	particle_base:     u32,
	particle_count:    u32,
	collider_count:    u32,
	joint_first:       u32,
	joint_count:       u32,
	flags:             u32,
	sub_dt:            f32,
	substep_frac:      f32,
	substep_before:    f32,
	collision_margin:  f32,
	max_distance:      f32,
	tether_scale:      f32,
	backstop_radius:   f32,
	backstop_distance: f32,
	inertia_scale:     f32,
	pad0:              f32,
	frame_rows:        [3][4]f32,
}
#assert(size_of(Gpu_Collide_Params) == 112)

@(private)
Gpu_Transfer_Params :: struct {
	particle_base: u32,
	tri_base:      u32,
	bind_base:     u32,
	written_word:  u32,
	input_word:    u32,
	vertex_count:  u32,
	pad0, pad1:    u32,
}
#assert(size_of(Gpu_Transfer_Params) == 32)

@(private)
Cloth_Range :: struct {
	first, count: u32,
}

@(private)
Cloth_Pool_Alloc :: struct {
	capacity: u32,
	free:     [CLOTH_CAPACITY * 2]Cloth_Range,
	count:    int,
	inited:   bool,
}

@(private)
cloth_pool_init :: proc(p: ^Cloth_Pool_Alloc, capacity: u32) {
	if p.inited {return}
	p.capacity = capacity
	p.free[0] = {0, capacity}
	p.count = 1
	p.inited = true
}

@(private)
cloth_pool_take :: proc(p: ^Cloth_Pool_Alloc, count: u32) -> (first: u32, ok: bool) {
	if count == 0 {return 0, true}
	for i in 0 ..< p.count {
		r := &p.free[i]
		if r.count < count {continue}
		first = r.first
		r.first += count
		r.count -= count
		if r.count == 0 {
			for j := i; j + 1 < p.count; j += 1 {p.free[j] = p.free[j + 1]}
			p.count -= 1
		}
		return first, true
	}
	return 0, false
}

@(private)
cloth_pool_release :: proc(p: ^Cloth_Pool_Alloc, first, count: u32) {
	if count == 0 {return}
	// Insert sorted by first and coalesce adjacent ranges.
	at := 0
	for at < p.count && p.free[at].first < first {at += 1}
	if at > 0 && p.free[at - 1].first + p.free[at - 1].count == first {
		p.free[at - 1].count += count
		if at < p.count && p.free[at - 1].first + p.free[at - 1].count == p.free[at].first {
			p.free[at - 1].count += p.free[at].count
			for j := at; j + 1 < p.count; j += 1 {p.free[j] = p.free[j + 1]}
			p.count -= 1
		}
		return
	}
	if at < p.count && first + count == p.free[at].first {
		p.free[at].first = first
		p.free[at].count += count
		return
	}
	if p.count >= len(p.free) {return}
	for j := p.count; j > at; j -= 1 {p.free[j] = p.free[j - 1]}
	p.free[at] = {first, count}
	p.count += 1
}

@(private)
Cloth_Instance :: struct {
	entity:           core.Entity,
	source:           erender.Mesh_Handle,
	proxy:            base.Asset_Id,
	proxy_source:     erender.Mesh_Handle,
	pose:             erender.Pose_Handle,
	topology:         Cloth_Topology,
	binds:            []Gpu_Cloth_Bind, // of the vertices of the pose, in the allocator of the state
	joint_binds:      []mm.Mat4,        // erender.mesh_joint_binds of its mesh, in the allocator of the state
	joint_nodes:      []u32,            // the rows of the bones of its skeleton its joints are, likewise
	particle_first:   u32,
	constraint_first: u32,
	tri_first:        u32,
	corner_first:     u32,
	bind_first:       u32,
	rest_min, rest_max: [3]f32,
	from, to:         mm.Transform, // of its entity in the world, the frame before and this one
	placed:           bool,         // from is of a frame it was simulated in
	// Cached config for detecting topology rebuilds
	weight_mode:      Cloth_Weight_Mode,
	pin_axis:         [3]f32,
	pin_band:         f32,
	bind_distance:    f32,
	weights_version:  u32,
	// Per-frame solver data (copied on CPU before .Geometry pass, zero allocs)
	cfg:              Cloth,
	world_mat:        matrix[4, 4]f32,
	gravity_local:    [3]f32,
	wind_local:       [4]f32,
	joint_first:      u32,
	joint_count:      u32,
	colliders:        [CLOTH_COLLIDERS_MAX]Gpu_Cloth_Collider,
	collider_count:   u32,
	dt:               f32,
	time:             f32,
	reset:            bool,
	uploaded:         bool,
	idle:             bool, // not simulated this frame: its entity has no object space
	seen:             u64,
	valid:            bool,
	// It could not be made of what its cached config says: nothing of it is held, and it is tried
	// again when that changes or another cloth gives room back (released).
	failed:           bool,
	released:         u32,
}

@(private)
Weight_Override :: struct {
	entity:  core.Entity,
	weights: []f32,
	version: u32,
}

@(storage,life="world_host", shared)
Cloth_Gpu :: struct {
	world:            u64,
	slots:            [CLOTH_CAPACITY]Cloth_Instance,
	overrides:        [CLOTH_CAPACITY]Weight_Override,
	particle_alloc:   Cloth_Pool_Alloc,
	constraint_alloc: Cloth_Pool_Alloc,
	tri_alloc:        Cloth_Pool_Alloc,
	corner_alloc:     Cloth_Pool_Alloc,
	bind_alloc:       Cloth_Pool_Alloc,
	fluid_env:        Gpu_Fluid_Env,
	pipe_aero:        erender.Pipeline,
	pipe_predict:     erender.Pipeline,
	pipe_solve:       erender.Pipeline,
	pipe_collide:     erender.Pipeline,
	pipe_transfer:    erender.Pipeline,
	allocator:        mem.Allocator,
	active_count:     int,
	frame:            u64,
	released:         u32, // cloths that gave their room in the pools back
}

@(private)
CLOTH_PARTICLES_BUF :: erender.Buffer_Desc{
	name = "cloth_particles",
	size = u64(CLOTH_MAX_PARTICLES) * size_of(Gpu_Cloth_Particle),
}
@(private)
CLOTH_REST_BUF :: erender.Buffer_Desc{
	name = "cloth_rest",
	size = u64(CLOTH_MAX_PARTICLES) * size_of(Gpu_Cloth_Rest),
}
@(private)
CLOTH_CONSTRAINTS_BUF :: erender.Buffer_Desc{
	name = "cloth_constraints",
	size = u64(CLOTH_MAX_CONSTRAINTS) * size_of(Gpu_Cloth_Constraint),
}
@(private)
CLOTH_TRIS_BUF :: erender.Buffer_Desc{
	name = "cloth_tris",
	size = u64(CLOTH_MAX_TRIS) * size_of(Gpu_Cloth_Tri),
}
@(private)
CLOTH_CORNERS_BUF :: erender.Buffer_Desc{
	name = "cloth_corners",
	size = u64(CLOTH_MAX_TRIS) * 3 * size_of(Gpu_Cloth_Corner),
}
@(private)
CLOTH_BINDS_BUF :: erender.Buffer_Desc{
	name = "cloth_binds",
	size = u64(CLOTH_MAX_VERTICES) * size_of(Gpu_Cloth_Bind),
}

// Optional max distance map of the vertices of the mesh the cloth is made of, in place of the one
// its weight_mode gives (0 = pinned, up to 1 = Cloth.max_distance away); the other maps are whole.
// Copies `weights` using the state allocator; pass nil to clear an override.
cloth_weights_set :: proc(state: ^Cloth_Gpu, e: core.Entity, weights: []f32, allocator := context.allocator) -> bool {
	if state == nil || e == core.NONE {return false}
	if state.allocator.procedure == nil {state.allocator = allocator}
	at := -1
	for &ov, i in state.overrides {
		if ov.entity == e {at = i; break}
		if ov.entity == core.NONE && at < 0 {at = i}
	}
	if at < 0 {return false}
	ov := &state.overrides[at]
	if ov.weights != nil {delete(ov.weights, state.allocator); ov.weights = nil}
	if len(weights) == 0 {
		ov.entity = core.NONE
		ov.version += 1
		return true
	}
	buf, err := make([]f32, len(weights), state.allocator)
	if err != nil {return false}
	copy(buf, weights)
	ov.entity = e
	ov.weights = buf
	ov.version += 1
	return true
}

@(private)
weight_override_find :: proc(state: ^Cloth_Gpu, e: core.Entity) -> ([]f32, u32) {
	for ov in state.overrides {
		if ov.entity == e {return ov.weights, ov.version}
	}
	return nil, 0
}

@(private)
rows_3x4 :: proc "contextless" (m: matrix[4, 4]f32) -> (r0, r1, r2: [4]f32) {
	r0 = {m[0, 0], m[0, 1], m[0, 2], m[0, 3]}
	r1 = {m[1, 0], m[1, 1], m[1, 2], m[1, 3]}
	r2 = {m[2, 0], m[2, 1], m[2, 2], m[2, 3]}
	return
}

@(private)
xform_vec_inv :: proc "contextless" (inv: matrix[4, 4]f32, v: [3]f32) -> [3]f32 {
	return {
		inv[0, 0] * v.x + inv[0, 1] * v.y + inv[0, 2] * v.z,
		inv[1, 0] * v.x + inv[1, 1] * v.y + inv[1, 2] * v.z,
		inv[2, 0] * v.x + inv[2, 1] * v.y + inv[2, 2] * v.z,
	}
}

// A float of a component as the solver takes it: within its range, or `fallback` where it is not
// a number.
@(private)
sane :: proc "contextless" (v, low, high, fallback: f32) -> f32 {
	return clamp(v, low, high) if abs(v) <= max(f32) else fallback
}

// A Cloth as the solver takes it: every value within the range its field declares.
@(private)
cloth_sane :: proc "contextless" (c: Cloth) -> Cloth {
	d := CLOTH_DEFAULT
	s := c
	s.weight_mode = c.weight_mode if c.weight_mode <= max(Cloth_Weight_Mode) else d.weight_mode
	s.substeps = clamp(c.substeps, 1, 16)
	for a in 0 ..< 3 {s.pin_axis[a] = sane(c.pin_axis[a], -1, 1, d.pin_axis[a])}
	s.pin_band = sane(c.pin_band, 0, 1, d.pin_band)
	s.max_distance = sane(c.max_distance, 0, 1e6, d.max_distance)
	s.density = sane(c.density, 0.01, 1e3, d.density)
	s.stretch_compliance = sane(c.stretch_compliance, 0, 1e6, d.stretch_compliance)
	s.bend_compliance = sane(c.bend_compliance, 0, 1e9, d.bend_compliance)
	s.tether_scale = sane(c.tether_scale, 0, 1e3, d.tether_scale)
	s.damping = sane(c.damping, 0, 1e3, d.damping)
	s.drag = sane(c.drag, 0, 1e3, d.drag)
	s.lift = sane(c.lift, 0, 1e3, d.lift)
	s.fluid_drag = sane(c.fluid_drag, 0, 1e3, d.fluid_drag)
	s.fluid_buoyancy = sane(c.fluid_buoyancy, 0, 2, d.fluid_buoyancy)
	s.gravity_scale = sane(c.gravity_scale, -1e3, 1e3, d.gravity_scale)
	s.inertia_scale = sane(c.inertia_scale, 0, 1, d.inertia_scale)
	s.teleport_distance = sane(c.teleport_distance, 0, max(f32), d.teleport_distance)
	s.collision_margin = sane(c.collision_margin, 0, 1e3, d.collision_margin)
	s.anim_drive = sane(c.anim_drive, 0, 1e6, d.anim_drive)
	s.backstop_radius = sane(c.backstop_radius, 0, 1e6, d.backstop_radius)
	s.backstop_distance = sane(c.backstop_distance, 0, 1e6, d.backstop_distance)
	s.bind_distance = sane(c.bind_distance, 0, 1e6, d.bind_distance)
	return s
}

// The inverse of the world matrix of a cloth; false for one that has none (a scale of zero) or is
// not numbers: there is no object space to simulate in.
@(private)
world_inverse :: proc "contextless" (world: mm.Mat4) -> (inverse: mm.Mat4, ok: bool) {
	if !(abs(linalg.determinant(world)) > 1e-12) {return}
	inverse = linalg.inverse(world)
	for v in linalg.matrix_flatten(inverse) {
		if !(abs(v) <= max(f32)) {return {}, false}
	}
	return inverse, true
}

// A collider as the solver takes it; false for one that is not numbers. The palette of a skin
// moves points of the mesh at bind (it is joint * inverse_bind), so the points given in the space
// of a bone go there first, through the bind of its joint: binds, of erender.mesh_joint_binds. A
// joint past them is bound at the identity.
@(private)
cloth_collider_row :: proc "contextless" (c: Cloth_Collider, binds: []mm.Mat4) -> (row: Gpu_Cloth_Collider, ok: bool) {
	for a in 0 ..< 3 {
		if !(abs(c.point_a[a]) <= max(f32)) || !(abs(c.point_b[a]) <= max(f32)) {return}
	}
	if !(c.radius >= 0 && c.radius <= max(f32)) || !(c.radius_b >= 0 && c.radius_b <= max(f32)) {return}
	row = {
		point_a  = c.point_a,
		radius   = c.radius,
		point_b  = c.point_b,
		bone     = max(c.bone, -1),
		kind     = 1 if c.kind == .Capsule else 0,
		friction = sane(c.friction, 0, 1, 0),
		radius_b = c.radius_b,
	}
	if c.bone >= 0 && int(c.bone) < len(binds) {
		bind := binds[c.bone]
		row.point_a = (bind * [4]f32{c.point_a.x, c.point_a.y, c.point_a.z, 1}).xyz
		row.point_b = (bind * [4]f32{c.point_b.x, c.point_b.y, c.point_b.z, 1}).xyz
	}
	return row, true
}

@(private)
gravity_at_point :: proc(gravities: ^core.Table(volume.Gravity, .Read), zones: volume.Where, point: [3]f32) -> [3]f32 {
	if gravities == nil || core.count(gravities) == 0 {return volume.GRAVITY_WORLD}
	Ctx :: struct {
		gravities: ^core.Table(volume.Gravity, .Read),
		worlds:    ^core.Table(core.World_Transform, .Read),
		point:     [3]f32,
	}
	of :: proc(c: Ctx, row: i32) -> [3]f32 {
		pose, placed := core.get(c.worlds, core.entity_at(c.gravities, int(row)))
		if !placed {pose.transform = mm.TRANSFORM_IDENTITY}
		return volume.gravity_of(core.at(c.gravities, int(row)), pose.transform, c.point)
	}
	return volume.combine(volume.gather(zones, gravities, point), volume.GRAVITY_WORLD, Ctx{gravities, zones.worlds, point}, of, volume.mix_linear)
}

@(private)
fluid_env_build :: proc(world: core.World_Read, queries: core.Ref(core.World_Queries)) -> (env: Gpu_Fluid_Env) {
	q := core.world_query_read(world, queries)
	if q.fluids == nil {return}
	regions: [CLOTH_FLUID_MAX * 2]core.World_Fluid_Region
	total, _ := q.fluids(q.user, regions[:])
	count := min(total, len(regions))
	if count == 0 {return}
	// Ascending priority: higher priority overwrites lower priority in shader loop.
	slice.sort_by(regions[:count], proc(a, b: core.World_Fluid_Region) -> bool {
		return a.priority < b.priority
	})
	start := max(count - CLOTH_FLUID_MAX, 0)
	n := u32(0)
	for reg in regions[start:count] {
		dst := &env.regions[n]
		dst.dry = 1 if reg.dry else 0
		if reg.plane {
			dst.kind = 0
			dst.origin_y = {reg.position.x, reg.position.y, reg.position.z, reg.position.y}
		} else {
			dst.kind = 1
			rot := reg.rotation if reg.rotation != 0 else quaternion(w = 1, x = 0, y = 0, z = 0)
			mat := mm.transform_matrix({position = reg.position, rotation = rot, scale = {1, 1, 1}})
			inv := linalg.inverse(mat)
			dst.inv_row0, dst.inv_row1, dst.inv_row2 = rows_3x4(inv)
			dst.extents = {reg.extents.x, reg.extents.y, reg.extents.z, 0}
			dst.origin_y = {reg.position.x, reg.position.y, reg.position.z, reg.position.y}
		}
		n += 1
	}
	env.count = n
	return
}

// The influences of the first `vertices` vertices of the mesh of a file and its joints, in the
// temporary allocator. None for a mesh without a skin, or one made at run time.
@(private)
mesh_skin_read :: proc(assets: ^host.Assets, mesh: base.Asset_Id, vertices: int) -> (skin: []asset.Skin_Vertex, joints: []asset.Rig_Joint) {
	if mesh == {} || host.assets_mesh_generated(assets, mesh) || !host.assets_mesh_rigged(assets, mesh) {return}
	file: asset.Asset
	if host.assets_file(assets, mesh, asset.KIND_MESH, &file) != .None {return}
	defer asset.asset_close(&file)
	view, failed := asset.mesh_view(&file, &assets.types)
	if failed != .None || len(view.joints) == 0 || len(view.skin) < vertices || !asset.mesh_check_indices(view) {return}
	return slice.clone(view.skin[:vertices], context.temp_allocator), slice.clone(view.joints, context.temp_allocator)
}

// Names the joints of the influences of a proxy by the rows of the mesh it clothes, whose skin
// the GPU holds: the two meet in the bones of their skeleton. False for a joint that mesh has not.
@(private)
skin_remap :: proc(skin: []asset.Skin_Vertex, from, to: []asset.Rig_Joint) -> bool {
	same := len(from) == len(to)
	if same {
		for joint, i in from {
			if joint.node != to[i].node {same = false; break}
		}
	}
	if same {return true}
	rows := make([]u16, len(from), context.temp_allocator)
	for joint, i in from {
		rows[i] = max(u16)
		for other, row in to {
			if other.node == joint.node {rows[i] = u16(row); break}
		}
	}
	for &vertex in skin {
		for &joint, k in vertex.joints {
			if vertex.weights[k] == 0 {continue}
			if int(joint) >= len(rows) || rows[joint] == max(u16) {return false}
			joint = rows[joint]
		}
	}
	return true
}

@(private)
cloth_slot_drop :: proc(state: ^Cloth_Gpu, renderer: ^erender.Renderer, poses: ^erender.Posed_Meshes, slot: ^Cloth_Instance) {
	if !slot.valid {return}
	if !slot.failed {
		cloth_pool_release(&state.particle_alloc, slot.particle_first, u32(len(slot.topology.rest)))
		cloth_pool_release(&state.constraint_alloc, slot.constraint_first, u32(len(slot.topology.constraints)))
		cloth_pool_release(&state.tri_alloc, slot.tri_first, u32(len(slot.topology.tris)))
		cloth_pool_release(&state.corner_alloc, slot.corner_first, u32(len(slot.topology.corners)))
		cloth_pool_release(&state.bind_alloc, slot.bind_first, u32(len(slot.binds)))
		delete(slot.binds, state.allocator)
		cloth_topology_destroy(&slot.topology)
		erender.posed_release_deform(poses, renderer, slot.entity, slot.pose)
		if slot.joint_binds != nil {delete(slot.joint_binds, state.allocator)}
		if slot.joint_nodes != nil {delete(slot.joint_nodes, state.allocator)}
		state.released += 1
	}
	slot^ = {}
}

// Keeps the slot of a cloth that could not be made with what it was to be made of, so its topology
// is not built again every frame.
@(private)
cloth_slot_fail :: proc(state: ^Cloth_Gpu, slot: ^Cloth_Instance, e: core.Entity, source, proxy_source: erender.Mesh_Handle, cfg: Cloth, weights_version: u32) {
	slot^ = {
		entity          = e,
		source          = source,
		proxy           = cfg.proxy,
		proxy_source    = proxy_source,
		weight_mode     = cfg.weight_mode,
		pin_axis        = cfg.pin_axis,
		pin_band        = cfg.pin_band,
		bind_distance   = cfg.bind_distance,
		weights_version = weights_version,
		seen            = state.frame,
		valid           = true,
		failed          = true,
		released        = state.released,
	}
}

@(private)
Cloth_Make_Result :: enum {
	Ready,
	Pending, // mesh clusters are still streaming in; retry next frame without failing the slot
	Failed,
}

// Makes the cloth of an entity over the pose it was given: the topology of the mesh it simulates
// (its own, or its proxy), the binds of the vertices of the pose, and their room in the pools.
// Pending while geometry clusters are not yet resident; Failed (with what was wrong reported and
// nothing held) when it cannot be made.
@(private)
cloth_slot_make :: proc(
	state: ^Cloth_Gpu,
	app: ^host.App,
	problems: ^core.Problems,
	slot: ^Cloth_Instance,
	e: core.Entity,
	static: erender.Mesh_Renderer,
	source, proxy_source: erender.Mesh_Handle,
	pose: erender.Pose_Handle,
	cfg: Cloth,
	ov_weights: []f32,
	ov_ver: u32,
) -> Cloth_Make_Result {
	use_proxy := cfg.proxy != {}
	what := "proxy mesh" if use_proxy else "mesh"
	code := "cloth.proxy" if use_proxy else "cloth.topology"
	rest_min, rest_max, bounded := erender.mesh_bounds(app.renderer, source)
	if !bounded {return .Pending}

	positions := make([dynamic][3]f32, context.temp_allocator)
	colors := make([dynamic]u32, context.temp_allocator)
	indices := make([dynamic]u32, context.temp_allocator)
	primitives := make([dynamic]u32, context.temp_allocator)
	if !erender.mesh_level0_primitives(app.renderer, proxy_source if use_proxy else source, &positions, nil, &indices, &primitives, &colors) {
		return .Pending
	}
	if len(positions) == 0 || len(indices) < 3 {
		core.report(problems, e, code, "its %s has no triangles (%d vertices, %d triangles), so this cloth stays as its mesh", what, len(positions), len(indices) / 3)
		return .Failed
	}
	skin, joints := mesh_skin_read(app.assets, cfg.proxy if use_proxy else static.mesh, len(positions))
	if use_proxy && len(skin) > 0 {
		_, shown := mesh_skin_read(app.assets, static.mesh, 0)
		if len(shown) == 0 {
			skin = nil
		} else if !skin_remap(skin, joints, shown) {
			core.report(problems, e, code, "its proxy mesh is skinned to bones its mesh has no joint of, so this cloth stays as its mesh: generate the proxy again with cloth.proxy.generate")
			return .Failed
		}
	}
	// Weights given for the vertices of its mesh are of the whole of it.
	derived := !use_proxy && len(ov_weights) != len(positions) && cloth_own_proxy(&positions, &colors, &indices, &skin)
	maps: [][4]f32
	if len(ov_weights) == len(positions) {
		maps = make([][4]f32, len(positions), context.temp_allocator)
		for w, i in ov_weights {maps[i] = {sane(w, 0, 1, 0), 1, 1, 1}}
	} else {
		maps, _ = cloth_compute_maps(positions[:], colors[:], cfg.weight_mode, cfg.pin_axis, cfg.pin_band, context.temp_allocator)
	}
	topo, t_ok := cloth_build_topology({positions = positions[:], indices = indices[:], maps = maps, skin = skin}, state.allocator)
	if !t_ok {
		core.report(problems, e, code, "no cloth could be made of its %s (%d vertices, %d triangles): it needs triangles with area, and memory for their constraints", what, len(positions), len(indices) / 3)
		return .Failed
	}
	if topo.free_count == 0 {
		cloth_topology_destroy(&topo)
		core.report(problems, e, code, "every vertex of its %s is pinned, so this cloth stays as its mesh: lower pin_band, or paint a max distance above zero in the red of its vertex colors", what)
		return .Failed
	}

	binds: []Gpu_Cloth_Bind
	bound: bool
	if use_proxy || derived {
		render_pos := make([dynamic][3]f32, context.temp_allocator)
		render_idx := make([dynamic]u32, context.temp_allocator)
		if !erender.pose_topology(app.renderer, pose, &render_pos, nil, &render_idx) {
			cloth_topology_destroy(&topo)
			return .Pending
		}
		binds, bound = cloth_bind_proxy(&topo, render_pos[:], cfg.bind_distance, state.allocator)
	} else {
		binds, bound = cloth_bind_direct(&topo, state.allocator)
	}
	if !bound {
		cloth_topology_destroy(&topo)
		core.report(problems, e, code, "the vertices of its mesh could not be bound to its cloth: there is no memory for them")
		return .Failed
	}

	p_first, p_ok := cloth_pool_take(&state.particle_alloc, u32(len(topo.rest)))
	c_first, c_ok := cloth_pool_take(&state.constraint_alloc, u32(len(topo.constraints)))
	t_first, tri_ok := cloth_pool_take(&state.tri_alloc, u32(len(topo.tris)))
	k_first, k_ok := cloth_pool_take(&state.corner_alloc, u32(len(topo.corners)))
	b_first, b_ok := cloth_pool_take(&state.bind_alloc, u32(len(binds)))
	if !p_ok || !c_ok || !tri_ok || !k_ok || !b_ok {
		if p_ok {cloth_pool_release(&state.particle_alloc, p_first, u32(len(topo.rest)))}
		if c_ok {cloth_pool_release(&state.constraint_alloc, c_first, u32(len(topo.constraints)))}
		if tri_ok {cloth_pool_release(&state.tri_alloc, t_first, u32(len(topo.tris)))}
		if k_ok {cloth_pool_release(&state.corner_alloc, k_first, u32(len(topo.corners)))}
		if b_ok {cloth_pool_release(&state.bind_alloc, b_first, u32(len(binds)))}
		core.report(problems, e, "cloth.pool", "the cloths of a world hold %d particles, %d constraints, %d triangles and %d vertices at most, and its %d, %d, %d and %d do not fit: give it a coarser proxy (cloth.proxy.generate) or remove the Cloth of another entity", CLOTH_MAX_PARTICLES, CLOTH_MAX_CONSTRAINTS, CLOTH_MAX_TRIS, CLOTH_MAX_VERTICES, len(topo.rest), len(topo.constraints), len(topo.tris), len(binds))
		delete(binds, state.allocator)
		cloth_topology_destroy(&topo)
		return .Failed
	}
	slot^ = {
		entity           = e,
		source           = source,
		proxy            = cfg.proxy,
		proxy_source     = proxy_source,
		pose             = pose,
		topology         = topo,
		binds            = binds,
		joint_binds      = erender.mesh_joint_binds(app.assets, static.mesh, state.allocator),
		joint_nodes      = mesh_joint_nodes(app.assets, static.mesh, state.allocator),
		particle_first   = p_first,
		constraint_first = c_first,
		tri_first        = t_first,
		corner_first     = k_first,
		bind_first       = b_first,
		rest_min         = rest_min,
		rest_max         = rest_max,
		weight_mode      = cfg.weight_mode,
		pin_axis         = cfg.pin_axis,
		pin_band         = cfg.pin_band,
		bind_distance    = cfg.bind_distance,
		weights_version  = ov_ver,
		reset            = true,
		valid            = true,
	}
	return .Ready
}

@(step = "render", loops = "game editor", before = "render_sync")
cloth_render :: proc(
	state: ^Cloth_Gpu,
	cloths: ^core.Table(Cloth, .Read),
	colliders_tbl: ^core.Table(Cloth_Colliders, .Read),
	meshes: ^core.Table(erender.Mesh_Renderer, .Read),
	worlds: ^core.Table(core.World_Transform, .Read),
	parents: ^core.Table(core.Parent, .Read),
	hidden: ^core.Table(erender.Hidden, .Read),
	winds: ^core.Table(volume.Wind, .Read),
	gravities: ^core.Table(volume.Gravity, .Read),
	volumes: ^core.Table(volume.Volume, .Read),
	sections: ^core.Table(escene.Scene_Reference, .Read),
	splines: ^core.Table(volume.Spline, .Read),
	world_read: core.World_Read,
	queries: core.Ref(core.World_Queries),
	app: ^host.App,
	time: core.Time,
	frame: core.Frame_Time,
	id: core.World_Id,
	poses: ^erender.Posed_Meshes,
	problems: ^core.Problems,
	bodies: ^Cloth_Bodies,
) {
	if state == nil || app == nil || app.renderer == nil || app.assets == nil {return}
	if state.allocator.procedure == nil {state.allocator = app.allocator if app.allocator.procedure != nil else context.allocator}
	cloth_pool_init(&state.particle_alloc, CLOTH_MAX_PARTICLES)
	cloth_pool_init(&state.constraint_alloc, CLOTH_MAX_CONSTRAINTS)
	cloth_pool_init(&state.tri_alloc, CLOTH_MAX_TRIS)
	cloth_pool_init(&state.corner_alloc, CLOTH_MAX_TRIS * 3)
	cloth_pool_init(&state.bind_alloc, CLOTH_MAX_VERTICES)

	state.world = erender.world_key(id)
	state.frame += 1
	state.active_count = 0

	if cloths != nil && core.count(cloths) > 0 {
		state.pipe_aero = erender.stage_pipeline(app.renderer, {stage = .Geometry, shader = "cloth_aero", name = "cloth aero"})
		state.pipe_predict = erender.stage_pipeline(app.renderer, {stage = .Geometry, shader = "cloth_predict", name = "cloth predict"})
		state.pipe_solve = erender.stage_pipeline(app.renderer, {stage = .Geometry, shader = "cloth_solve", name = "cloth solve"})
		state.pipe_collide = erender.stage_pipeline(app.renderer, {stage = .Geometry, shader = "cloth_collide", name = "cloth collide"})
		state.pipe_transfer = erender.stage_pipeline(app.renderer, {stage = .Geometry, shader = "cloth_transfer", name = "cloth transfer"})
		if state.pipe_aero == 0 || state.pipe_predict == 0 || state.pipe_solve == 0 || state.pipe_collide == 0 || state.pipe_transfer == 0 {return}

		zones := volume.Where{volumes = volumes, worlds = worlds, parents = parents, sections = sections, splines = splines}
		state.fluid_env = fluid_env_build(world_read, queries)
		seconds := f32(time.seconds) + frame.alpha * time.dt if time.playing else f32(app.seconds)
		dt, _ := cloth_step_timing(frame.dt, time.dt, 1)

		for row in 0 ..< core.count(cloths) {
			e := core.entity_at(cloths, row)
			cfg := cloth_sane(core.at(cloths, row))
			static, has_mesh := core.get(meshes, e)
			wt, has_world := core.get(worlds, e)
			if !has_mesh || !has_world || erender.is_hidden(hidden, parents, e) {continue}
			source, known := erender.mesh_handle(app.assets, static)
			if !known {continue}

			at := -1
			for &s, i in state.slots {
				if s.valid && s.entity == e {at = i; break}
				if !s.valid && at < 0 {at = i}
			}
			if at < 0 {
				core.report(problems, e, "cloth.slots", "a world simulates %d cloths at most, so this one stays as its mesh: remove the Cloth of another entity", CLOTH_CAPACITY)
				continue
			}
			slot := &state.slots[at]

			use_proxy := cfg.proxy != {}
			proxy_source := host.ASSETS_MESH_NONE
			if use_proxy {
				if proxy_entry := host.assets_mesh(app.assets, cfg.proxy); proxy_entry != nil && !proxy_entry.failed {
					proxy_source = proxy_entry.handle
				}
			}

			ov_weights, ov_ver := weight_override_find(state, e)
			current_pose := erender.posed_pose(poses, e)
			topo_changed := slot.valid && (
				slot.source != source ||
				slot.proxy != cfg.proxy ||
				slot.proxy_source != proxy_source ||
				(!slot.failed && current_pose != 0 && current_pose != slot.pose) ||
				(slot.failed && slot.released != state.released) ||
				slot.weight_mode != cfg.weight_mode ||
				slot.pin_axis != cfg.pin_axis ||
				slot.pin_band != cfg.pin_band ||
				slot.bind_distance != cfg.bind_distance ||
				slot.weights_version != ov_ver)
			if topo_changed {
				cloth_slot_drop(state, app.renderer, poses, slot)
			}
			if slot.valid && slot.failed {
				slot.seen = state.frame
				continue
			}

			world_mat := mm.transform_matrix(wt.transform)
			world_inv, placed := world_inverse(world_mat)
			if !placed {
				core.report(problems, e, "cloth.transform", "its world transform has no inverse (a scale of zero, or a value that is not a number), so its cloth is not simulated: give it a scale other than zero")
				if slot.valid {
					slot.seen = state.frame
					slot.idle = true
				}
				continue
			}

			if !slot.valid {
				if use_proxy && proxy_source == host.ASSETS_MESH_NONE {
					core.report(problems, e, "cloth.proxy", "its proxy mesh could not be loaded, so this cloth stays as its mesh: give it a valid .mesh asset or clear proxy")
					cloth_slot_fail(state, slot, e, source, proxy_source, cfg, ov_ver)
					continue
				}
				// The folds of a cloth are not in the error its coarser levels were cut with: a flat
				// sheet would be drawn as its coarsest one.
				pose, acquired := erender.posed_acquire_deform(poses, app.renderer, e, source, recompute_tangents = true, level0_only = true)
				if !acquired {continue}
				switch cloth_slot_make(state, app, problems, slot, e, static, source, proxy_source, pose, cfg, ov_weights, ov_ver) {
				case .Ready:
				case .Pending:
					erender.posed_release_deform(poses, app.renderer, e, pose)
					continue
				case .Failed:
					erender.posed_release_deform(poses, app.renderer, e, pose)
					cloth_slot_fail(state, slot, e, source, proxy_source, cfg, ov_ver)
					continue
				}
			}

			slot.seen = state.frame
			slot.idle = false
			slot.cfg = cfg
			slot.dt = dt
			slot.time = seconds
			slot.world_mat = world_mat
			slot.from = slot.to
			slot.to = wt.transform
			if !slot.placed || (cfg.teleport_distance > 0 && linalg.length(slot.to.position - slot.from.position) > cfg.teleport_distance) {
				slot.placed = true
				slot.from = slot.to
				slot.reset = true
			}

			// Sample world gravity and wind at the cloth center and convert into object space.
			center_local := 0.5 * (slot.rest_min + slot.rest_max)
			center_world := (world_mat * [4]f32{center_local.x, center_local.y, center_local.z, 1}).xyz
			g_world := gravity_at_point(gravities, zones, center_world) * cfg.gravity_scale
			w_world := volume.wind_at(winds, zones, center_world)
			slot.gravity_local = xform_vec_inv(world_inv, g_world)
			w_local := xform_vec_inv(world_inv, w_world.xyz)
			slot.wind_local = {w_local.x, w_local.y, w_local.z, w_world.w}

			// Query persistent GPU bone range (zero CPU bone upload, zero animation dependency).
			j_first, j_count, has_bones := erender.skin_bones_range(app.renderer, slot.pose)
			new_count := j_count if has_bones else 0
			if slot.joint_count == 0 && new_count > 0 {slot.reset = true}
			slot.joint_first = j_first if has_bones else 0
			slot.joint_count = new_count

			listed: Maybe(Cloth_Colliders)
			if colliders_tbl != nil {
				if cols, has_cols := core.get(colliders_tbl, e); has_cols {listed = cols}
			}
			of_bones := core.entity_map_get(&bodies.cloths, e) if bodies != nil else nil
			slot.collider_count = cloth_colliders_rows(listed, of_bones, slot.joint_nodes, slot.joint_binds, &slot.colliders)

			// Expand conservative object-space AABB so cluster/frustum culling & GI stay tight.
			extent := linalg.length(slot.rest_max - slot.rest_min)
			reach := cfg.max_distance if cfg.max_distance > 0 else max(extent * 0.75, f32(0.5))
			erender.deformable_update(app.renderer, slot.pose, slot.rest_min - reach, slot.rest_max + reach, reach)
			state.active_count += 1
		}
	}

	for &slot in state.slots {
		if slot.valid && slot.seen != state.frame {
			cloth_slot_drop(state, app.renderer, poses, &slot)
		}
	}
	if state.active_count > 0 {
		erender.frame_node(app.renderer,{stage=.Geometry,name="cloth",record=cloth_record,user=state})
	}
}

// Match the frame's dt up to 0.1 s (platform.FRAME_DT_MAX) so skinned and bone-attached motion is
// not sped up on a slow or background frame, while scaling substeps whenever dt exceeds 1/20 s so
// sub_dt stays bounded.
@(private)
cloth_step_timing :: proc "contextless" (frame_dt, time_dt: f32, base_substeps: u8) -> (dt: f32, substeps: u32) {
	raw := frame_dt if (frame_dt > 0 && frame_dt <= max(f32)) else (time_dt if (time_dt > 0 && time_dt <= max(f32)) else f32(1.0 / 60.0))
	dt = clamp(raw, f32(1e-4), f32(0.1))
	extra := u32(math.ceil(dt * 20.0))
	substeps = max(u32(base_substeps), 1) * max(extra, 1)
	return
}

// From where a point of the world was in the space of an entity at the share `before` of the
// frame to where it is at the share `now`, as the entity moves from one transform to the other.
// The identity for one that does not move, or whose space has no inverse on the way.
@(private)
frame_rows :: proc "contextless" (from, to: mm.Transform, before, now: f32) -> [3][4]f32 {
	if from != to {
		was := mm.transform_matrix(mm.transform_interpolate(from, to, before))
		if inverse, placed := world_inverse(mm.transform_matrix(mm.transform_interpolate(from, to, now))); placed {
			r0, r1, r2 := rows_3x4(inverse * was)
			return {r0, r1, r2}
		}
	}
	return {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}}
}

@(private)
cloth_record :: proc(pass: ^erender.Pass, user: rawptr) {
	state := cast(^Cloth_Gpu)user
	if pass.world != state.world || state.active_count == 0 {return}
	if !erender.pass_vertices_begin(pass, "cloth") {return}

	made: [6]bool
	held := true
	for desc, i in ([6]erender.Buffer_Desc{CLOTH_PARTICLES_BUF, CLOTH_REST_BUF, CLOTH_CONSTRAINTS_BUF, CLOTH_TRIS_BUF, CLOTH_CORNERS_BUF, CLOTH_BINDS_BUF}) {
		ok: bool
		ok, made[i] = erender.pass_buffer(pass, 0, desc)
		held &&= ok
	}
	if !held {return}
	reupload_all := made != {}

	// Upload newly created cloth topologies into persistent world GPU buffers. The particles are
	// not uploaded: the reset of the first frame fills them on the GPU.
	for &slot in state.slots {
		if !slot.valid || slot.failed {continue}
		if reupload_all {slot.uploaded = false}
		if !slot.uploaded {
			topo := &slot.topology
			ok := erender.pass_buffer_write(pass, CLOTH_REST_BUF, u64(slot.particle_first) * size_of(Gpu_Cloth_Rest), raw_data(topo.rest), len(topo.rest) * size_of(Gpu_Cloth_Rest)) &&
				(len(topo.constraints) == 0 || erender.pass_buffer_write(pass, CLOTH_CONSTRAINTS_BUF, u64(slot.constraint_first) * size_of(Gpu_Cloth_Constraint), raw_data(topo.constraints), len(topo.constraints) * size_of(Gpu_Cloth_Constraint))) &&
				erender.pass_buffer_write(pass, CLOTH_TRIS_BUF, u64(slot.tri_first) * size_of(Gpu_Cloth_Tri), raw_data(topo.tris), len(topo.tris) * size_of(Gpu_Cloth_Tri)) &&
				erender.pass_buffer_write(pass, CLOTH_CORNERS_BUF, u64(slot.corner_first) * size_of(Gpu_Cloth_Corner), raw_data(topo.corners), len(topo.corners) * size_of(Gpu_Cloth_Corner)) &&
				erender.pass_buffer_write(pass, CLOTH_BINDS_BUF, u64(slot.bind_first) * size_of(Gpu_Cloth_Bind), raw_data(slot.binds), len(slot.binds) * size_of(Gpu_Cloth_Bind))
			if ok {
				slot.uploaded = true
				slot.reset = true
			}
		}
	}

	fluid_rows, fluid_ok := erender.pass_rows_upload(pass, &state.fluid_env, size_of(Gpu_Fluid_Env))
	if !fluid_ok {return}
	dummy_collider := Gpu_Cloth_Collider{bone = -1}

	for &slot in state.slots {
		if !slot.valid || slot.failed || slot.idle || !slot.uploaded {continue}
		if !erender.pass_pose_active(pass, slot.pose) {
			slot.reset = true
			continue
		}
		written, input, count, _, known := erender.pass_deformable(pass, slot.pose)
		if !known || count == 0 {continue}
		n_particles := u32(len(slot.topology.rest))
		if n_particles == 0 {continue}
		cfg := slot.cfg

		_, substeps := cloth_step_timing(slot.dt, 0, cfg.substeps)
		sub_dt := slot.dt / f32(substeps)
		inv_dt2 := 1.0 / (sub_dt * sub_dt)
		w0, w1, w2 := rows_3x4(slot.world_mat)

		col_ptr := rawptr(&slot.colliders[0]) if slot.collider_count > 0 else rawptr(&dummy_collider)
		col_bytes := int(max(slot.collider_count, 1)) * size_of(Gpu_Cloth_Collider)
		col_rows, col_ok := erender.pass_rows_upload(pass, col_ptr, col_bytes)
		if !col_ok {continue}

		p_groups := (n_particles + 63) / 64
		aero := Gpu_Aero_Params {
			particle_base  = slot.particle_first,
			particle_count = n_particles,
			corner_base    = slot.corner_first,
			sub_dt         = sub_dt,
			drag           = cfg.drag,
			lift           = cfg.lift,
			air_share      = 0.5 * CLOTH_AIR_DENSITY / cfg.density,
			time           = slot.time,
			ride           = 1 - cfg.inertia_scale,
			wind_local     = slot.wind_local,
			world_rows     = {w0, w1, w2},
		}

		// Run substeps (a reset is one step that starts the particles from the animated pose).
		step_count := u32(1) if slot.reset else substeps
		for s in u32(0) ..< step_count {
			before := f32(s) / f32(step_count)
			frac := f32(s + 1) / f32(step_count)
			moved := frame_rows(slot.from, slot.to, before, frac)

			// 1. The normals of the cloth as it is, and the air on its triangles
			if !slot.reset {
				erender.pass_pipeline(pass, state.pipe_aero)
				erender.pass_buffer(pass, 0, CLOTH_PARTICLES_BUF)
				erender.pass_buffer(pass, 1, CLOTH_REST_BUF)
				erender.pass_buffer(pass, 2, CLOTH_CORNERS_BUF)
				aero.frame_rows = moved
				if erender.pass_params(pass, &aero, size_of(Gpu_Aero_Params)) {
					erender.pass_dispatch(pass, p_groups)
				}
			}

			// 2. Predict pass
			erender.pass_pipeline(pass, state.pipe_predict)
			erender.pass_buffer(pass, 0, CLOTH_PARTICLES_BUF)
			erender.pass_buffer(pass, 1, CLOTH_REST_BUF)
			erender.pass_rows(pass, 2, fluid_rows)
			bones_bound := erender.pass_skin_bones_bind(pass, 3)
			pred := Gpu_Predict_Params {
				particle_base  = slot.particle_first,
				particle_count = n_particles,
				joint_first    = slot.joint_first,
				joint_count    = slot.joint_count if bones_bound else 0,
				flags          = (1 if slot.reset else 0) | (2 if s == 0 else 0),
				sub_dt         = sub_dt,
				substep_frac   = frac,
				damping        = cfg.damping,
				fluid_drag     = cfg.fluid_drag,
				fluid_buoyancy = cfg.fluid_buoyancy,
				inertia_scale  = cfg.inertia_scale,
				anim_drive     = cfg.anim_drive,
				inv_density    = 1 / cfg.density,
				gravity_local  = {slot.gravity_local.x, slot.gravity_local.y, slot.gravity_local.z, 0},
				world_rows     = {w0, w1, w2},
				frame_rows     = moved,
			}
			if erender.pass_params(pass, &pred, size_of(Gpu_Predict_Params)) {
				erender.pass_dispatch(pass, p_groups)
			}
			if slot.reset {break}

			// 3. Graph-colored XPBD stretch & bending constraint batches
			if len(slot.topology.constraints) > 0 {
				erender.pass_pipeline(pass, state.pipe_solve)
				erender.pass_buffer(pass, 0, CLOTH_PARTICLES_BUF)
				erender.pass_buffer(pass, 1, CLOTH_CONSTRAINTS_BUF)
				for kind in Cloth_Constraint_Kind {
					batches := slot.topology.stretch_batches if kind == .Stretch else slot.topology.bend_batches
					compliance := cfg.stretch_compliance if kind == .Stretch else cfg.bend_compliance
					for batch in batches {
						sp := Gpu_Solve_Params {
							particle_base    = slot.particle_first,
							constraint_first = slot.constraint_first + batch.first,
							constraint_count = batch.count,
							kind             = kind,
							alpha            = compliance * inv_dt2,
						}
						if erender.pass_params(pass, &sp, size_of(Gpu_Solve_Params)) {
							erender.pass_dispatch(pass, (batch.count + 63) / 64)
						}
					}
				}
			}

			// 4. Tether, max distance, backstop, GPU bone-attached colliders & velocity update
			erender.pass_pipeline(pass, state.pipe_collide)
			erender.pass_buffer(pass, 0, CLOTH_PARTICLES_BUF)
			erender.pass_buffer(pass, 1, CLOTH_REST_BUF)
			erender.pass_rows(pass, 2, col_rows)
			bones_bound = erender.pass_skin_bones_bind(pass, 3)
			cp := Gpu_Collide_Params {
				particle_base     = slot.particle_first,
				particle_count    = n_particles,
				collider_count    = slot.collider_count,
				joint_first       = slot.joint_first,
				joint_count       = slot.joint_count if bones_bound else 0,
				flags             = 1 if s + 1 == step_count else 0,
				sub_dt            = sub_dt,
				substep_frac      = frac,
				substep_before    = before,
				collision_margin  = cfg.collision_margin,
				max_distance      = cfg.max_distance,
				tether_scale      = cfg.tether_scale,
				backstop_radius   = cfg.backstop_radius,
				backstop_distance = cfg.backstop_distance,
				inertia_scale     = cfg.inertia_scale,
				frame_rows        = moved,
			}
			if erender.pass_params(pass, &cp, size_of(Gpu_Collide_Params)) {
				erender.pass_dispatch(pass, p_groups)
			}
		}
		slot.reset = false

		// 5. The normals of the cloth as the substeps left it, for the frames of its binds.
		erender.pass_pipeline(pass, state.pipe_aero)
		erender.pass_buffer(pass, 0, CLOTH_PARTICLES_BUF)
		erender.pass_buffer(pass, 1, CLOTH_REST_BUF)
		erender.pass_buffer(pass, 2, CLOTH_CORNERS_BUF)
		aero.frame_rows = frame_rows(slot.to, slot.to, 0, 1)
		if erender.pass_params(pass, &aero, size_of(Gpu_Aero_Params)) {
			erender.pass_dispatch(pass, p_groups)
		}

		// 6. Write the bound vertices back to the Pose_Slot (recompute_tangents updates N/T next).
		erender.pass_pipeline(pass, state.pipe_transfer)
		erender.pass_buffer(pass, 0, CLOTH_PARTICLES_BUF)
		erender.pass_buffer(pass, 1, CLOTH_TRIS_BUF)
		erender.pass_buffer(pass, 2, CLOTH_BINDS_BUF)
		tp := Gpu_Transfer_Params {
			particle_base = slot.particle_first,
			tri_base      = slot.tri_first,
			bind_base     = slot.bind_first,
			written_word  = written,
			input_word    = input,
			vertex_count  = min(count, u32(len(slot.binds))),
		}
		if erender.pass_params(pass, &tp, size_of(Gpu_Transfer_Params)) {
			erender.pass_dispatch(pass, (tp.vertex_count + 63) / 64)
		}
	}
}

@(step = "release")
cloth_release :: proc(state: ^Cloth_Gpu, renderer: ^erender.Renderer, poses: ^erender.Posed_Meshes, id: core.World_Id) {
	if state == nil {return}
	for &slot in state.slots {
		if slot.valid {cloth_slot_drop(state, renderer, poses, &slot)}
	}
	for &ov in state.overrides {
		if ov.weights != nil && state.allocator.procedure != nil {
			delete(ov.weights, state.allocator)
		}
		ov = {}
	}
	for desc in ([6]erender.Buffer_Desc{CLOTH_PARTICLES_BUF, CLOTH_REST_BUF, CLOTH_CONSTRAINTS_BUF, CLOTH_TRIS_BUF, CLOTH_CORNERS_BUF, CLOTH_BINDS_BUF}) {
		erender.buffer_release(renderer, id, desc.name)
	}
	state.active_count = 0
}
