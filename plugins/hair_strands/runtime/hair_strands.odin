package hair_strands

import "core:math/linalg"
import "core:mem"
import "mirai:core"
import erender "mirai:engine/render"
import escene "mirai:engine/scene"
import volume "mirai:engine/volume"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"

// Barycentric triangle-anchored GPU hair/fur strands plugin:
// - Binds strand roots directly to live scalp mesh triangles (static, skinned,
//   morphed, or deformed Pose_Slot) read on GPU via mesh_triangle_positions_posed.
// - Simulates XPBD strands (root lock, stretch, bend, rest-shape restoration,
//   gravity, wind, damping, and GPU bone-attached capsule collisions via
//   erender.pass_skin_bones_bind) in a single register-resident compute pass.
// - Writes live 3D ribbon strips directly into a Pose_Slot submitted via
//   erender.instance_add so hair participates natively in Mirai's unified
//   deferred visibility, shadows, GI, reflections, and ray tracing pipeline
//   with zero custom forward hacks and zero direct render/rhi imports.

HAIR_CAPACITY :: 32
HAIR_COLLIDERS_MAX :: 16
HAIR_MAX_ROOTS :: 8192
HAIR_MAX_POINTS :: 65536
HAIR_SURFACE_PROGRAM :: "Hair_Fiber"

Hair_Collider_Kind :: enum u32 {
	Sphere  = 0,
	Capsule = 1,
}

Hair_Collider :: struct {
	point_a:  [3]f32, // sphere center or capsule start, in the space of its bone (of the scalp when bone < 0)
	radius:   f32,    // metres
	point_b:  [3]f32, // capsule end (unused for sphere)
	bone:     i32,    // joint of the mesh of the scalp that carries it; < 0: none
	kind:     Hair_Collider_Kind,
	friction: f32,    // [0..1] tangential velocity damping on contact
}

// 48 bytes matching hair_common.slang Hair_Collider.
@(private)
Gpu_Hair_Collider :: struct {
	point_a:    [3]f32, // in the space of the scalp; of a bone, where its mesh has it at bind
	radius:     f32,
	point_b:    [3]f32,
	bone:       i32,
	kind:       u32,
	friction:   f32,
	pad0, pad1: u32,
}
#assert(size_of(Gpu_Hair_Collider) == 48)

@(component, description = "Real-time GPU hair or fur strands anchored barycentrically to a static or skinned scalp mesh.")
Hair_Strands :: struct {
	scalp:              core.Entity,                        // scalp entity; NONE uses this entity itself
	material:           base.Asset_Id,                      // optional hair material asset
	tint:               [3]f32,                             // hair albedo tint
	shadows:            bool,                               // whether strands cast shadows
	strand_count:       u16 `mirai:"min=1,max=4096"`,       // procedural strand count (ignored when guides are set)
	render_per_guide:   u32 `mirai:"min=1,max=16"`,      // rendered strands per simulated guide
	points_per_strand:  u8 `mirai:"min=2,max=32"`,          // control points per strand (default 8)
	substeps:           u8 `mirai:"min=1,max=16"`,           // XPBD substeps per frame (default 4)
	strand_length:      f32 `mirai:"min=0.01,unit=m"`,      // procedural strand length (default 0.35m)
	root_width:         f32 `mirai:"min=0.0005,unit=m"`,    // ribbon width at root (default 0.008m)
	tip_width:          f32 `mirai:"min=0.0002,unit=m"`,    // ribbon width at tip (default 0.002m)
	growth_axis:        [3]f32,                             // procedural scalp hemisphere axis (default {0, 1, 0})
	growth_min_dot:     f32 `mirai:"min=-1,max=1"`,         // min dot(face_normal, growth_axis) (default 0.25)
	scalp_min_height:   f32 `mirai:"min=0,max=1"`,          // normalized scalp cutoff along growth_axis
	stretch_compliance: f32 `mirai:"min=0"`,                // XPBD stretch compliance (0 = inextensible)
	bend_compliance:    f32 `mirai:"min=0"`,                // XPBD 2-hop bend compliance (default 0.02)
	rest_stiffness:     f32 `mirai:"min=0,max=1"`,          // restoration toward live scalp rest curve (default 0.15)
	damping:            f32 `mirai:"min=0"`,                // velocity damping (1/s, default 1.2)
	wind_drag:          f32 `mirai:"min=0"`,                // aerodynamic wind coupling (default 2.0)
	gravity_scale:      f32,                                // multiplier on world gravity (default 1.0)
	inertia_scale:      f32 `mirai:"min=0,max=1"`,          // world-motion inertia (default 0.85)
	teleport_distance:  f32 `mirai:"min=0,unit=m"`,         // a move of the scalp past it in one frame starts the strands again (default 2.0m); 0: none does
	collision_margin:   f32 `mirai:"min=0,unit=m"`,         // collider offset margin (default 0.005m)
	seed:               u32,                                // deterministic procedural seed
}

HAIR_STRANDS_DEFAULT :: Hair_Strands{
	tint               = {0.18, 0.12, 0.08},
	shadows            = true,
	strand_count       = 128,
	render_per_guide   = 1,
	points_per_strand  = 8,
	substeps           = 4,
	strand_length      = 0.35,
	root_width         = 0.008,
	tip_width          = 0.002,
	growth_axis        = {0, 1, 0},
	growth_min_dot     = 0.25,
	stretch_compliance = 0.0001,
	bend_compliance    = 0.02,
	rest_stiffness     = 0.15,
	damping            = 1.2,
	wind_drag          = 2.0,
	gravity_scale      = 1.0,
	inertia_scale      = 0.85,
	teleport_distance  = 2.0,
	collision_margin   = 0.005,
	seed               = 1,
}

@(component, description = "Sphere and capsule colliders (static or bone-attached on GPU) for a Hair_Strands entity.")
Hair_Colliders :: struct {
	items: [HAIR_COLLIDERS_MAX]Hair_Collider,
	count: u32,
}

@(private)
Gpu_Hair_Sim_Params :: struct {
	root_first:         u32,
	strand_count:       u32,
	scalp_mesh:         u32,
	scalp_pose_slot:    u32,
	substeps:           u32,
	collider_count:     u32,
	joint_first:        u32,
	joint_count:        u32,
	flags:              u32,
	dt:                 f32,
	damping:            f32,
	stretch_compliance: f32,
	bend_compliance:    f32,
	rest_stiffness:     f32,
	wind_drag:          f32,
	inertia_scale:      f32,
	collision_margin:   f32,
	time:               f32,
	pad0, pad1:         u32,
	gravity_local:      [4]f32,
	wind_local:         [4]f32,
	prev_to_curr0:      [4]f32,
	prev_to_curr1:      [4]f32,
	prev_to_curr2:      [4]f32,
}
#assert(size_of(Gpu_Hair_Sim_Params) == 160)

@(private)
Gpu_Hair_Ribbon_Params :: struct {
	root_first:       u32,
	render_first:     u32,
	vertex_map_first: u32,
	written_word:     u32,
	vertex_count:     u32,
	scalp_mesh:       u32,
	scalp_pose_slot:  u32,
	pad0:             u32,
}
#assert(size_of(Gpu_Hair_Ribbon_Params) == 32)

@(private)
Hair_Range :: struct {
	first, count: u32,
}

@(private)
Hair_Pool_Alloc :: struct {
	capacity: u32,
	free:     [HAIR_CAPACITY * 2]Hair_Range,
	count:    int,
	inited:   bool,
}

@(private)
hair_pool_init :: proc(p: ^Hair_Pool_Alloc, capacity: u32) {
	if p.inited {return}
	p.capacity = capacity
	p.free[0] = {0, capacity}
	p.count = 1
	p.inited = true
}

@(private)
hair_pool_take :: proc(p: ^Hair_Pool_Alloc, count: u32) -> (first: u32, ok: bool) {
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
hair_pool_release :: proc(p: ^Hair_Pool_Alloc, first, count: u32) {
	if count == 0 {return}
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
Hair_Guide_Override :: struct {
	entity:            core.Entity,
	points:            [][3]f32,
	points_per_strand: u32,
	version:           u32,
}

@(private)
Hair_Instance :: struct {
	entity:               core.Entity,
	scalp_entity:         core.Entity,
	scalp_mesh:           erender.Mesh_Handle,
	ribbon_asset:         base.Asset_Id,
	ribbon_mesh:          erender.Mesh_Handle,
	ribbon_pose:          erender.Pose_Handle,
	groom:                Hair_Groom_Data,
	render_strands:       []Gpu_Hair_Render_Strand,
	ribbon_vmap:          []u32,
	binds:                []mm.Mat4, // erender.mesh_joint_binds of the mesh of the scalp, in the allocator of the state
	reach:                f32,       // hair_groom_reach of its groom
	root_first:           u32,
	point_first:          u32,
	vmap_first:           u32,
	render_first:         u32,
	scalp_min, scalp_max: [3]f32,
	prev_world:           matrix[4, 4]f32,
	has_prev_world:       bool,
	guide_version:        u32,
	cfg:                  Hair_Strands,
	scalp_pose:           erender.Pose_Handle,
	scalp_pose_slot:      u32,
	joint_first:          u32,
	joint_count:          u32,
	prev_to_curr:         matrix[4, 4]f32,
	gravity_local:        [3]f32,
	wind_local:           [4]f32,
	colliders:            [HAIR_COLLIDERS_MAX]Gpu_Hair_Collider,
	collider_count:       u32,
	dt:                   f32,
	time:                 f32,
	reset:                bool,
	uploaded:             bool,
	idle:                 bool, // not simulated this frame: its scalp has no object space
	seen:                 u64,
	valid:                bool,
	// It could not be made of what its cached build keys say: nothing of it is held, and it is tried
	// again when they change or other strands give room back (released).
	failed:               bool,
	released:             u32,
}

@(storage,life="world_host", shared)
Hair_Strands_Gpu :: struct {
	world:        u64,
	slots:        [HAIR_CAPACITY]Hair_Instance,
	guides:       [HAIR_CAPACITY]Hair_Guide_Override,
	root_alloc:   Hair_Pool_Alloc,
	point_alloc:  Hair_Pool_Alloc,
	vmap_alloc:   Hair_Pool_Alloc,
	render_alloc: Hair_Pool_Alloc,
	pipe_sim:     erender.Pipeline,
	pipe_ribbon:  erender.Pipeline,
	allocator:    mem.Allocator,
	active_count: int,
	frame:        u64,
	released:     u32, // strands that gave their room in the pools back
}

@(private)
HAIR_ROOTS_BUF :: erender.Buffer_Desc{
	name = "hair_roots",
	size = u64(HAIR_MAX_ROOTS) * size_of(Gpu_Hair_Root),
}
@(private)
HAIR_POINTS_BUF :: erender.Buffer_Desc{
	name = "hair_points",
	size = u64(HAIR_MAX_POINTS) * size_of(Gpu_Hair_Point),
}
@(private)
HAIR_VMAP_BUF :: erender.Buffer_Desc{
	name = "hair_ribbon_vmap",
	size = u64(HAIR_MAX_RIBBON_VERTS) * size_of(u32),
}

@(private)
HAIR_RENDER_BUF :: erender.Buffer_Desc{
	name = "hair_render_strands",
	size = u64(HAIR_MAX_RENDER_STRANDS) * size_of(Gpu_Hair_Render_Strand),
}

// Supplies explicit guide strand polylines (packed contiguously, `points_per_strand`
// points per strand) for an entity with Hair_Strands. Pass nil to revert to procedural.
hair_strands_set_guides :: proc(
	state: ^Hair_Strands_Gpu,
	e: core.Entity,
	points: [][3]f32,
	points_per_strand: u32,
	allocator := context.allocator,
) -> bool {
	if state == nil || e == core.NONE {return false}
	if state.allocator.procedure == nil {state.allocator = allocator}
	at := -1
	for &g, i in state.guides {
		if g.entity == e {at = i; break}
		if g.entity == core.NONE && at < 0 {at = i}
	}
	if at < 0 {return false}
	g := &state.guides[at]
	if len(points) == 0 {
		delete(g.points, state.allocator)
		g.points = nil
		g.entity = core.NONE
		g.points_per_strand = 0
		g.version += 1
		return true
	}
	if points_per_strand < 2 || points_per_strand > HAIR_MAX_POINTS_PER_STRAND || len(points) % int(points_per_strand) != 0 {
		return false
	}
	if _, fits := hair_render_count(len(points) / int(points_per_strand), points_per_strand, 1); !fits {return false}
	for p in points {if !hair_position_valid(p) {return false}}
	buf, err := make([][3]f32, len(points), state.allocator)
	if err != nil {return false}
	copy(buf, points)
	delete(g.points, state.allocator)
	g.entity = e
	g.points = buf
	g.points_per_strand = points_per_strand
	g.version += 1
	return true
}

// Returns the live posed ribbon Pose_Handle of a Hair_Strands entity (0 if inactive).
hair_strands_ribbon_pose :: proc(state: ^Hair_Strands_Gpu, e: core.Entity) -> erender.Pose_Handle {
	if state == nil {return 0}
	for s in state.slots {
		if s.valid && s.entity == e {return s.ribbon_pose}
	}
	return 0
}

// Returns the generated ribbon Mesh_Handle of a Hair_Strands entity (0 if inactive).
hair_strands_ribbon_mesh :: proc(state: ^Hair_Strands_Gpu, e: core.Entity) -> erender.Mesh_Handle {
	if state == nil {return 0}
	for s in state.slots {
		if s.valid && s.entity == e {return s.ribbon_mesh}
	}
	return 0
}

@(private)
guide_override_find :: proc(state: ^Hair_Strands_Gpu, e: core.Entity) -> (points: [][3]f32, pps: u32, version: u32) {
	for g in state.guides {
		if g.entity == e {return g.points, g.points_per_strand, g.version}
	}
	return nil, 0, 0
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

// A Hair_Strands as the solver takes it: every value within the range its field declares.
@(private)
hair_sane :: proc "contextless" (c: Hair_Strands) -> Hair_Strands {
	d := HAIR_STRANDS_DEFAULT
	s := c
	for a in 0 ..< 3 {
		s.tint[a] = sane(c.tint[a], 0, 1e3, d.tint[a])
		s.growth_axis[a] = sane(c.growth_axis[a], -1, 1, d.growth_axis[a])
	}
	s.strand_count = clamp(c.strand_count, 1, 4096)
	s.render_per_guide = max(c.render_per_guide, 1)
	s.points_per_strand = clamp(c.points_per_strand, 2, HAIR_MAX_POINTS_PER_STRAND)
	s.substeps = clamp(c.substeps, 1, 16)
	s.strand_length = sane(c.strand_length, 0.01, 1e3, d.strand_length)
	s.root_width = sane(c.root_width, 0.0005, 1e3, d.root_width)
	s.tip_width = sane(c.tip_width, 0.0002, 1e3, d.tip_width)
	s.scalp_min_height = sane(c.scalp_min_height, 0, 1, 0)
	s.growth_min_dot = sane(c.growth_min_dot, -1, 1, d.growth_min_dot)
	s.stretch_compliance = sane(c.stretch_compliance, 0, 1e6, d.stretch_compliance)
	s.bend_compliance = sane(c.bend_compliance, 0, 1e6, d.bend_compliance)
	s.rest_stiffness = sane(c.rest_stiffness, 0, 1, d.rest_stiffness)
	s.damping = sane(c.damping, 0, 1e3, d.damping)
	s.wind_drag = sane(c.wind_drag, 0, 1e3, d.wind_drag)
	s.gravity_scale = sane(c.gravity_scale, -1e3, 1e3, d.gravity_scale)
	s.inertia_scale = sane(c.inertia_scale, 0, 1, d.inertia_scale)
	s.teleport_distance = sane(c.teleport_distance, 0, max(f32), d.teleport_distance)
	s.collision_margin = sane(c.collision_margin, 0, 1e3, d.collision_margin)
	return s
}

// The inverse of the world matrix of a scalp; false for one that has none (a scale of zero) or is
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
hair_collider_row :: proc "contextless" (c: Hair_Collider, binds: []mm.Mat4) -> (row: Gpu_Hair_Collider, ok: bool) {
	for a in 0 ..< 3 {
		if !(abs(c.point_a[a]) <= max(f32)) || !(abs(c.point_b[a]) <= max(f32)) {return}
	}
	if !(c.radius >= 0 && c.radius <= max(f32)) {return}
	row = {
		point_a  = c.point_a,
		radius   = c.radius,
		point_b  = c.point_b,
		bone     = max(c.bone, -1),
		kind     = 1 if c.kind == .Capsule else 0,
		friction = sane(c.friction, 0, 1, 0),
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
hair_slot_drop :: proc(state: ^Hair_Strands_Gpu, renderer: ^erender.Renderer, assets: ^host.Assets, slot: ^Hair_Instance) {
	if !slot.valid {return}
	if !slot.failed {
		hair_pool_release(&state.root_alloc, slot.root_first, u32(len(slot.groom.roots)))
		hair_pool_release(&state.point_alloc, slot.point_first, u32(len(slot.groom.points)))
		hair_pool_release(&state.vmap_alloc, slot.vmap_first, u32(len(slot.ribbon_vmap)))
		hair_pool_release(&state.render_alloc, slot.render_first, u32(len(slot.render_strands)))
		delete(slot.render_strands, state.allocator)
		if slot.ribbon_pose != 0 {erender.pose_remove(renderer, slot.ribbon_pose)}
		if assets != nil && slot.ribbon_asset != {} {host.assets_mesh_release(assets, slot.ribbon_asset)}
		if slot.ribbon_vmap != nil && state.allocator.procedure != nil {delete(slot.ribbon_vmap, state.allocator)}
		if slot.binds != nil && state.allocator.procedure != nil {delete(slot.binds, state.allocator)}
		hair_groom_destroy(&slot.groom)
		state.released += 1
	}
	slot^ = {}
}

// Keeps the slot of strands that could not be made with what they were to be made of, so their
// groom and ribbon are not built again every frame.
@(private)
hair_slot_fail :: proc(state: ^Hair_Strands_Gpu, slot: ^Hair_Instance, e, scalp: core.Entity, scalp_mesh: erender.Mesh_Handle, cfg: Hair_Strands, guide_version: u32) {
	slot^ = {
		entity            = e,
		scalp_entity      = scalp,
		scalp_mesh        = scalp_mesh,
		cfg               = cfg,
		guide_version     = guide_version,
		seen              = state.frame,
		valid             = true,
		failed            = true,
		released          = state.released,
	}
}

@(private)
hair_default_material :: proc(assets: ^host.Assets) -> erender.Material_Handle {
	desc := host.assets_material_values(assets, 0)
	desc.two_sided = true
	if program := erender.program_find(assets, HAIR_SURFACE_PROGRAM, .Surface); program != nil {
		desc.program_id = program.id
		desc.custom_params = erender.program_defaults(program)
		base.text_set(desc.program[:], HAIR_SURFACE_PROGRAM)
	}
	row, _ := host.assets_material_derive(assets, desc)
	return erender.Material_Handle(row)
}

@(step = "render", loops = "game editor", before = "render_sync")
hair_strands_render :: proc(
	state: ^Hair_Strands_Gpu,
	strands_tbl: ^core.Table(Hair_Strands, .Read),
	colliders_tbl: ^core.Table(Hair_Colliders, .Read),
	meshes: ^core.Table(erender.Mesh_Renderer, .Read),
	worlds: ^core.Table(core.World_Transform, .Read),
	parents: ^core.Table(core.Parent, .Read),
	hidden: ^core.Table(erender.Hidden, .Read),
	winds: ^core.Table(volume.Wind, .Read),
	gravities: ^core.Table(volume.Gravity, .Read),
	volumes: ^core.Table(volume.Volume, .Read),
	sections: ^core.Table(escene.Scene_Reference, .Read),
	splines: ^core.Table(volume.Spline, .Read),
	app: ^host.App,
	extras: ^host.Frame_Extras,
	time: core.Time,
	frame: core.Frame_Time,
	id: core.World_Id,
	poses: ^erender.Posed_Meshes,
	problems: ^core.Problems,
) {
	if state == nil || app == nil || app.renderer == nil || app.assets == nil {return}
	if state.allocator.procedure == nil {state.allocator = app.allocator if app.allocator.procedure != nil else context.allocator}
	hair_pool_init(&state.root_alloc, HAIR_MAX_ROOTS)
	hair_pool_init(&state.point_alloc, HAIR_MAX_POINTS)
	hair_pool_init(&state.vmap_alloc, HAIR_MAX_RIBBON_VERTS)
	hair_pool_init(&state.render_alloc, HAIR_MAX_RENDER_STRANDS)

	state.world = erender.world_key(id)
	state.frame += 1
	state.active_count = 0

	if strands_tbl != nil && core.count(strands_tbl) > 0 {
		state.pipe_sim = erender.stage_pipeline(app.renderer, {stage = .Geometry, shader = "hair_sim", name = "hair sim"})
		state.pipe_ribbon = erender.stage_pipeline(app.renderer, {stage = .Geometry, shader = "hair_ribbon", name = "hair ribbon"})
		if state.pipe_sim == 0 || state.pipe_ribbon == 0 {return}

		zones := volume.Where{volumes = volumes, worlds = worlds, parents = parents, sections = sections, splines = splines}
		seconds := f32(time.seconds) + frame.alpha * time.dt if time.playing else f32(app.seconds)
		dt := clamp(frame.dt if frame.dt > 0 else (time.dt if time.dt > 0 else f32(1.0 / 60.0)), f32(1e-4), f32(1.0 / 20.0))

		default_material: erender.Material_Handle
		for row in 0 ..< core.count(strands_tbl) {
			e := core.entity_at(strands_tbl, row)
			cfg := hair_sane(core.at(strands_tbl, row))
			if erender.is_hidden(hidden, parents, e) {continue}
			scalp_e := cfg.scalp if cfg.scalp != core.NONE else e
			scalp_static, has_scalp_mesh := core.get(meshes, scalp_e)
			scalp_wt, has_scalp_world := core.get(worlds, scalp_e)
			if !has_scalp_mesh || !has_scalp_world {continue}
			scalp_mesh, known := erender.mesh_handle(app.assets, scalp_static)
			if !known {continue}

			at := -1
			for &s, i in state.slots {
				if s.valid && s.entity == e {at = i; break}
				if !s.valid && at < 0 {at = i}
			}
			if at < 0 {
				core.report(problems, e, "hair_strands.slots", "a world simulates the strands of %d entities at most, so this one grows none: remove the Hair_Strands of another entity", HAIR_CAPACITY)
				continue
			}
			slot := &state.slots[at]

			guide_pts, guide_pps, guide_ver := guide_override_find(state, e)
			rebuild := slot.valid && (
				(slot.failed && slot.released != state.released) ||
				slot.scalp_entity != scalp_e ||
				slot.scalp_mesh != scalp_mesh ||
				slot.cfg.strand_count != cfg.strand_count ||
				slot.cfg.points_per_strand != cfg.points_per_strand ||
				slot.cfg.strand_length != cfg.strand_length ||
				slot.cfg.root_width != cfg.root_width ||
				slot.cfg.tip_width != cfg.tip_width ||
				slot.cfg.growth_axis != cfg.growth_axis ||
				slot.cfg.growth_min_dot != cfg.growth_min_dot ||
				slot.cfg.seed != cfg.seed ||
				slot.cfg.render_per_guide != cfg.render_per_guide ||
				slot.cfg.scalp_min_height != cfg.scalp_min_height ||
				slot.guide_version != guide_ver)
			if rebuild {
				hair_slot_drop(state, app.renderer, app.assets, slot)
			}
			if slot.valid && slot.failed {
				slot.seen = state.frame
				continue
			}

			world_mat := mm.transform_matrix(scalp_wt.transform)
			world_inv, placed := world_inverse(world_mat)
			if !placed {
				core.report(problems, e, "hair_strands.transform", "the world transform of its scalp has no inverse (a scale of zero, or a value that is not a number), so its strands are not simulated: give it a scale other than zero")
				if slot.valid {
					slot.seen = state.frame
					slot.idle = true
				}
				continue
			}

			if !slot.valid {
				guide_count, points_per_guide := int(cfg.strand_count), u32(cfg.points_per_strand)
				if len(guide_pts) > 0 {guide_count, points_per_guide = len(guide_pts) / int(guide_pps), guide_pps}
				render_count, fits := hair_render_count(guide_count, points_per_guide, cfg.render_per_guide)
				if !fits {
					core.report(problems, e, "hair_strands.capacity", "%d guides of %d points with %d strands per guide exceed the hair capacity: lower the guide count, point count or render_per_guide (maximum %d)", guide_count, points_per_guide, cfg.render_per_guide, HAIR_MAX_RENDER_PER_GUIDE)
					hair_slot_fail(state, slot, e, scalp_e, scalp_mesh, cfg, guide_ver)
					continue
				}
				scalp_min, scalp_max, bounded := erender.mesh_bounds(app.renderer, scalp_mesh)
				if !bounded {continue}
				s_pos := make([dynamic][3]f32, context.temp_allocator)
				s_idx := make([dynamic]u32, context.temp_allocator)
				s_prim := make([dynamic]u32, context.temp_allocator)
				if !erender.mesh_level0_primitives(app.renderer, scalp_mesh, &s_pos, nil, &s_idx, &s_prim) {continue}

				groom: Hair_Groom_Data
				g_ok: bool
				if len(guide_pts) > 0 {
					groom, g_ok = hair_bind_guides(s_pos[:], s_idx[:], s_prim[:], guide_pts, guide_pps, cfg.root_width, cfg.tip_width, state.allocator)
				} else {
					groom, g_ok = hair_generate_procedural(s_pos[:], s_idx[:], s_prim[:], u32(cfg.strand_count), u32(cfg.points_per_strand), cfg.strand_length, cfg.root_width, cfg.tip_width, cfg.growth_axis, cfg.growth_min_dot, cfg.seed, state.allocator, cfg.scalp_min_height)
				}
				if !g_ok {
					core.report(problems, e, "hair_strands.groom", "no strand could be bound to its scalp (%d triangles): its growth_axis, growth_min_dot and scalp_min_height must leave triangles with area to grow from", len(s_idx) / 3)
					hair_slot_fail(state, slot, e, scalp_e, scalp_mesh, cfg, guide_ver)
					continue
				}
				height := hair_scalp_height(s_pos[:], cfg.growth_axis, cfg.scalp_min_height if len(guide_pts) == 0 else 0)
				bindings, spread, bound := hair_render_bindings(groom, cfg.render_per_guide, cfg.seed,
					s_pos[:], s_idx[:], s_prim[:], height, state.allocator)
				if !bound {
					core.report(problems, e, "hair_strands.bindings", "could not allocate or bind %d render strands", render_count)
					hair_groom_destroy(&groom)
					hair_slot_fail(state, slot, e, scalp_e, scalp_mesh, cfg, guide_ver)
					continue
				}
				reach := hair_groom_reach(groom) + spread

				// The ribbon the strands draw as: its mesh, the pose they write, and the exact
				// cooked-vertex origin mapping (no float rounding).
				ribbon_asset: base.Asset_Id
				ribbon_mesh: erender.Mesh_Handle
				ribbon_pose: erender.Pose_Handle
				vmap: []u32
				drawn := false
				r_origins := make([dynamic]u32, context.temp_allocator)
				if ribbon_geom, rg_ok := hair_build_ribbon_geometry(render_count, groom.points_per_strand, context.temp_allocator); rg_ok {
					ribbon_asset, _ = host.assets_mesh_generate(app.assets, ribbon_geom, options = {no_lods = true, label = "hair strands ribbon", origins = &r_origins})
				}
				if ribbon_entry := host.assets_mesh(app.assets, ribbon_asset); ribbon_asset != {} && ribbon_entry != nil && ribbon_entry.handle != host.ASSETS_MESH_NONE {
					ribbon_mesh = ribbon_entry.handle
					ribbon_pose, _ = erender.deformable_create(app.renderer, ribbon_mesh)
				}
				if ribbon_pose != 0 {
					vmap, drawn = hair_ribbon_vertex_map(r_origins[:], render_count, groom.points_per_strand, state.allocator)
				}
				if !drawn {
					core.report(problems, e, "hair_strands.ribbon", "the ribbon of its %d strands of %d points could not be made: the mesh, pose or ribbon vertex capacity was exceeded, or the cooked topology is invalid", render_count, groom.points_per_strand)
					if ribbon_pose != 0 {erender.pose_remove(app.renderer, ribbon_pose)}
					if ribbon_asset != {} {host.assets_mesh_release(app.assets, ribbon_asset)}
					delete(bindings, state.allocator)
					hair_groom_destroy(&groom)
					hair_slot_fail(state, slot, e, scalp_e, scalp_mesh, cfg, guide_ver)
					continue
				}

				r_first, r_ok := hair_pool_take(&state.root_alloc, u32(len(groom.roots)))
				p_first, p_ok := hair_pool_take(&state.point_alloc, u32(len(groom.points)))
				v_first, v_ok := hair_pool_take(&state.vmap_alloc, u32(len(vmap)))
				b_first, b_ok := hair_pool_take(&state.render_alloc, render_count)
				if !r_ok || !p_ok || !v_ok || !b_ok {
					if r_ok {hair_pool_release(&state.root_alloc, r_first, u32(len(groom.roots)))}
					if p_ok {hair_pool_release(&state.point_alloc, p_first, u32(len(groom.points)))}
					if v_ok {hair_pool_release(&state.vmap_alloc, v_first, u32(len(vmap)))}
					if b_ok {hair_pool_release(&state.render_alloc, b_first, render_count)}
					core.report(problems, e, "hair_strands.pool", "the world has room for %d guides, %d guide points, %d render strands and %d ribbon vertices; the requested %d, %d, %d and %d do not fit", HAIR_MAX_ROOTS, HAIR_MAX_POINTS, HAIR_MAX_RENDER_STRANDS, HAIR_MAX_RIBBON_VERTS, len(groom.roots), len(groom.points), render_count, len(vmap))
					delete(bindings, state.allocator)
					delete(vmap, state.allocator)
					erender.pose_remove(app.renderer, ribbon_pose)
					host.assets_mesh_release(app.assets, ribbon_asset)
					hair_groom_destroy(&groom)
					hair_slot_fail(state, slot, e, scalp_e, scalp_mesh, cfg, guide_ver)
					continue
				}

				// Offset each root's point_first by the global pool offset so GPU shaders index directly.
				for &rt in groom.roots {rt.point_first += p_first}

				slot^ = {
					entity            = e,
					scalp_entity      = scalp_e,
					scalp_mesh        = scalp_mesh,
					ribbon_asset      = ribbon_asset,
					ribbon_mesh       = ribbon_mesh,
					ribbon_pose       = ribbon_pose,
					groom             = groom,
					render_strands    = bindings,
					render_first      = b_first,
					ribbon_vmap       = vmap,
					binds             = erender.mesh_joint_binds(app.assets, scalp_static.mesh, state.allocator),
					reach             = reach,
					root_first        = r_first,
					point_first       = p_first,
					vmap_first        = v_first,
					scalp_min         = scalp_min,
					scalp_max         = scalp_max,
					guide_version     = guide_ver,
					reset             = true,
					uploaded          = false,
					valid             = true,
				}
			}

			slot.seen = state.frame
			slot.idle = false
			slot.cfg = cfg
			slot.dt = dt
			slot.time = seconds

			// Live scalp Pose_Slot handle & non-mutating header/bone queries (respects pose gating).
			scalp_pose := erender.posed_pose(poses, scalp_e)
			slot.scalp_pose = scalp_pose
			// Keep the scalp pose alive whenever our visible hair ribbon is active so a hidden or
			// tighter-bounds scalp entity never freezes visible hair; offscreen/hidden hair still
			// gates both poses.
			if scalp_pose != 0 && slot.ribbon_pose != 0 && erender.pose_active_frame(app.renderer, slot.ribbon_pose) {
				erender.pose_mark_external_read(app.renderer, scalp_pose)
			}
			slot.scalp_pose_slot = erender.pose_header_word(app.renderer, scalp_pose)
			j_first, j_count, has_bones := erender.skin_bones_range(app.renderer, scalp_pose)
			slot.joint_first = j_first if has_bones else 0
			slot.joint_count = j_count if has_bones else 0

			if !slot.has_prev_world {
				slot.prev_world = world_mat
				slot.has_prev_world = true
				slot.prev_to_curr = mm.Mat4(1)
				slot.reset = true
			} else {
				prev_pos := [3]f32{slot.prev_world[0, 3], slot.prev_world[1, 3], slot.prev_world[2, 3]}
				curr_pos := [3]f32{world_mat[0, 3], world_mat[1, 3], world_mat[2, 3]}
				jump := linalg.length(curr_pos - prev_pos)
				if cfg.teleport_distance > 0 && jump > cfg.teleport_distance {
					slot.reset = true
					slot.prev_to_curr = mm.Mat4(1)
				} else {
					slot.prev_to_curr = world_inv * slot.prev_world
				}
				slot.prev_world = world_mat
			}

			center_local := 0.5 * (slot.scalp_min + slot.scalp_max)
			center_world := (world_mat * [4]f32{center_local.x, center_local.y, center_local.z, 1}).xyz
			g_world := gravity_at_point(gravities, zones, center_world) * cfg.gravity_scale
			w_world := volume.wind_at(winds, zones, center_world)
			slot.gravity_local = xform_vec_inv(world_inv, g_world)
			w_local := xform_vec_inv(world_inv, w_world.xyz)
			slot.wind_local = {w_local.x, w_local.y, w_local.z, w_world.w}

			slot.collider_count = 0
			if colliders_tbl != nil {
				if cols, has_cols := core.get(colliders_tbl, e); has_cols {
					for c in cols.items[:min(cols.count, HAIR_COLLIDERS_MAX)] {
						row, sound := hair_collider_row(c, slot.binds)
						if !sound {continue}
						slot.colliders[slot.collider_count] = row
						slot.collider_count += 1
					}
				}
			}

			width := 0.5 * max(cfg.root_width, cfg.tip_width)
			pad := slot.reach + width + cfg.collision_margin
			erender.deformable_update(app.renderer, slot.ribbon_pose, slot.scalp_min - pad, slot.scalp_max + pad, pad)

			// Submit the posed ribbon mesh into Mirai's unified scene pipeline via Frame_Extras.
			if extras != nil {
				mat_handle := erender.Material_Handle(0)
				if cfg.material != {} {
					if mat := host.assets_material(app.assets, cfg.material); mat != nil {
						mat_handle = erender.Material_Handle(mat.row)
					}
				}
				if mat_handle == 0 {
					if default_material == 0 {default_material = hair_default_material(app.assets)}
					mat_handle = default_material
				}
				// A copy of its own: an entity that grows strands on its own mesh draws both.
				erender.instance_add(extras, erender.Instance_Desc{
					object_id    = u64(e),
					copy_owner   = base.name_hash("hair_strands"),
					copy_variant = 1,
					mesh       = slot.ribbon_mesh,
					pose       = slot.ribbon_pose,
					transform  = world_mat,
					material   = mat_handle,
					tint       = cfg.tint,
					shadowless = !cfg.shadows,
				})
			}
			state.active_count += 1
		}
	}

	for &slot in state.slots {
		if slot.valid && slot.seen != state.frame {
			hair_slot_drop(state, app.renderer, app.assets, &slot)
		}
	}
	if state.active_count > 0 {
		erender.frame_node(app.renderer,{stage=.Geometry,name="hair strands",record=hair_strands_record,user=state})
	}
}

@(private)
hair_strands_record :: proc(pass: ^erender.Pass, user: rawptr) {
	state := cast(^Hair_Strands_Gpu)user
	if pass.world != state.world || state.active_count == 0 {return}
	if !erender.pass_vertices_begin(pass, "hair_strands") {return}

	r_ok, r_made := erender.pass_buffer(pass, 0, HAIR_ROOTS_BUF)
	p_ok, p_made := erender.pass_buffer(pass, 1, HAIR_POINTS_BUF)
	v_ok, v_made := erender.pass_buffer(pass, 2, HAIR_VMAP_BUF)
	b_ok, b_made := erender.pass_buffer(pass, 3, HAIR_RENDER_BUF)
	if !r_ok || !p_ok || !v_ok || !b_ok {return}
	reupload_all := r_made || p_made || v_made || b_made

	for &slot in state.slots {
		if !slot.valid || slot.failed {continue}
		if reupload_all {slot.uploaded = false}
		if slot.uploaded {continue}
		if !erender.pass_buffer_write(pass, HAIR_ROOTS_BUF, u64(slot.root_first) * size_of(Gpu_Hair_Root), raw_data(slot.groom.roots), len(slot.groom.roots) * size_of(Gpu_Hair_Root)) ||
		   !erender.pass_buffer_write(pass, HAIR_POINTS_BUF, u64(slot.point_first) * size_of(Gpu_Hair_Point), raw_data(slot.groom.points), len(slot.groom.points) * size_of(Gpu_Hair_Point)) ||
		   !erender.pass_buffer_write(pass, HAIR_VMAP_BUF, u64(slot.vmap_first) * size_of(u32), raw_data(slot.ribbon_vmap), len(slot.ribbon_vmap) * size_of(u32)) ||
		   !erender.pass_buffer_write(pass, HAIR_RENDER_BUF, u64(slot.render_first) * size_of(Gpu_Hair_Render_Strand), raw_data(slot.render_strands), len(slot.render_strands) * size_of(Gpu_Hair_Render_Strand)) {continue}
		slot.uploaded = true
		slot.reset = true
	}

	dummy_collider := Gpu_Hair_Collider{bone = -1}

	for &slot in state.slots {
		if !slot.valid || slot.failed || slot.idle || !slot.uploaded {continue}
		// Respect visibility/distance gating: if the scalp pose or ribbon pose is
		// inactive this frame, skip simulation and reset cleanly on wake.
		if !erender.pass_pose_active(pass, slot.ribbon_pose) ||
		   (slot.scalp_pose != 0 && !erender.pass_pose_active(pass, slot.scalp_pose)) {
			slot.reset = true
			continue
		}
		written, _, count, _, known := erender.pass_deformable(pass, slot.ribbon_pose)
		if !known || count == 0 {continue}
		strand_count := u32(len(slot.groom.roots))
		if strand_count == 0 {continue}

		col_ptr := rawptr(&slot.colliders[0]) if slot.collider_count > 0 else rawptr(&dummy_collider)
		col_bytes := int(max(slot.collider_count, 1)) * size_of(Gpu_Hair_Collider)
		col_rows, col_ok := erender.pass_rows_upload(pass, col_ptr, col_bytes)
		if !col_ok {continue}

		substeps := u32(slot.cfg.substeps)
		p0, p1, p2 := rows_3x4(slot.prev_to_curr)

		// 1. Register-resident GPU XPBD hair simulation pass (reads live scalp Pose_Slot + skin_joints).
		erender.pass_pipeline(pass, state.pipe_sim)
		erender.pass_buffer(pass, 0, HAIR_ROOTS_BUF)
		erender.pass_buffer(pass, 1, HAIR_POINTS_BUF)
		erender.pass_rows(pass, 2, col_rows)
		bones_bound := erender.pass_skin_bones_bind(pass, 3)
		sim := Gpu_Hair_Sim_Params{
			root_first         = slot.root_first,
			strand_count       = strand_count,
			scalp_mesh         = u32(slot.scalp_mesh),
			scalp_pose_slot    = slot.scalp_pose_slot,
			substeps           = substeps,
			collider_count     = slot.collider_count,
			joint_first        = slot.joint_first,
			joint_count        = slot.joint_count if bones_bound else 0,
			flags              = 1 if slot.reset else 0,
			dt                 = slot.dt,
			damping            = slot.cfg.damping,
			stretch_compliance = slot.cfg.stretch_compliance,
			bend_compliance    = slot.cfg.bend_compliance,
			rest_stiffness     = slot.cfg.rest_stiffness,
			wind_drag          = slot.cfg.wind_drag,
			inertia_scale      = slot.cfg.inertia_scale,
			collision_margin   = slot.cfg.collision_margin,
			time               = slot.time,
			gravity_local      = {slot.gravity_local.x, slot.gravity_local.y, slot.gravity_local.z, 0},
			wind_local         = slot.wind_local,
			prev_to_curr0      = p0,
			prev_to_curr1      = p1,
			prev_to_curr2      = p2,
		}
		if !erender.pass_params(pass, &sim, size_of(Gpu_Hair_Sim_Params)) {continue}
		erender.pass_dispatch(pass, (strand_count + 63) / 64)
		slot.reset = false

		// 2. Write stable view-independent 3D ribbon strip vertices into the ribbon's Pose_Slot.
		erender.pass_pipeline(pass, state.pipe_ribbon)
		erender.pass_buffer(pass, 0, HAIR_ROOTS_BUF)
		erender.pass_buffer(pass, 1, HAIR_POINTS_BUF)
		erender.pass_buffer(pass, 2, HAIR_VMAP_BUF)
		erender.pass_buffer(pass, 3, HAIR_RENDER_BUF)
		rb := Gpu_Hair_Ribbon_Params{
			root_first       = slot.root_first,
			render_first     = slot.render_first,
			vertex_map_first = slot.vmap_first,
			written_word     = written,
			vertex_count     = min(count, u32(len(slot.ribbon_vmap))),
			scalp_mesh       = u32(slot.scalp_mesh),
			scalp_pose_slot  = slot.scalp_pose_slot,
		}
		if erender.pass_params(pass, &rb, size_of(Gpu_Hair_Ribbon_Params)) {
			erender.pass_dispatch(pass, (rb.vertex_count + 63) / 64)
		}
	}
}

@(step = "release")
hair_strands_release :: proc(state: ^Hair_Strands_Gpu, renderer: ^erender.Renderer, assets: ^host.Assets, id: core.World_Id) {
	if state == nil {return}
	for &slot in state.slots {
		if slot.valid {hair_slot_drop(state, renderer, assets, &slot)}
	}
	for &g in state.guides {
		if g.points != nil && state.allocator.procedure != nil {
			delete(g.points, state.allocator)
		}
		g = {}
	}
	erender.buffer_release(renderer, id, HAIR_ROOTS_BUF.name)
	erender.buffer_release(renderer, id, HAIR_POINTS_BUF.name)
	erender.buffer_release(renderer, id, HAIR_VMAP_BUF.name)
	erender.buffer_release(renderer, id, HAIR_RENDER_BUF.name)
	state.active_count = 0
}
