package cloth

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:path/filepath"
import "core:testing"
import "mirai:asset"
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
Cloth_Test_World :: struct {
	using world: Test_World,
	cloths:      core.Table(Cloth),
	colliders:   core.Table(Cloth_Colliders),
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

// A renderer, the assets of a folder and a world of cloths, stepped at 60 frames a second.
@(private = "file")
Fixture :: struct {
	shaders:  gpu.Shader_Assets,
	device:   ^rhi.Device,
	renderer: ^gpu.Renderer,
	folder:   string,
	assets:   host.Assets,
	app:      host.App,
	w:        Cloth_Test_World,
	state:    Cloth_Gpu,
	poses:    erender.Posed_Meshes,
	id:       core.World_Id,
	problems: ^core.Problems,
	wind:     core.Entity,
	skins:    [4]struct {e: core.Entity, pose: erender.Pose_Handle},
	skin_count: int,
	frames:   int,
	drawn, has_renderer, has_assets, has_world: bool,
}

@(private = "file")
fixture_init :: proc(f: ^Fixture, t: ^testing.T, name: string) -> bool {
	root, _ := filepath.clean(ROOT, context.temp_allocator)
	problem: string
	f.shaders, problem = gpu.shader_assets_load(fmt.tprintf("%s/.mirai/test-shaders/cloth", root))
	if !testing.expect(t, problem == "", problem) {return false}
	f.device = shared_device.take_or_skip(t)
	if f.device == nil {
		gpu.shader_assets_destroy(&f.shaders)
		return false
	}
	f.renderer = new(gpu.Renderer)
	settings := gpu.DEFAULT_SETTINGS
	settings.taa, settings.gi_enabled = false, false
	if !testing.expect(t, gpu.renderer_init(f.renderer, {device = f.device, width = 64, height = 48, settings = settings, shaders = &f.shaders}), f.renderer.error) {return false}
	f.has_renderer = true
	f.folder = base.test_folder(t, name)
	if f.folder == "" || !testing.expect(t, host.assets_init(&f.assets, {root = f.folder, renderer = f.renderer})) {return false}
	f.has_assets = true
	f.app = {allocator = context.allocator, renderer = f.renderer, assets = &f.assets, device = f.device}
	gpu.scene_world(f.renderer, 1)
	if !test_world_init(t, &f.w) {return false}
	f.has_world = true
	f.id = {index = 1}
	f.problems = new(core.Problems, context.temp_allocator)
	return true
}

@(private = "file")
fixture_destroy :: proc(f: ^Fixture) {
	if f.has_world {
		for skin in f.skins[:f.skin_count] {erender.posed_release_skin(&f.poses, f.renderer, skin.e, skin.pose)}
		cloth_release(&f.state, f.renderer, &f.poses, f.id)
		erender.posed_meshes_free(&f.poses)
		test_world_destroy(&f.w)
	}
	if f.has_assets {host.assets_destroy(&f.assets)}
	if f.has_renderer {gpu.renderer_destroy(f.renderer)}
	if f.renderer != nil {free(f.renderer)}
}

// A sheet of cells from `origin`, its rows going `down` and its columns `right`, both metres. It
// faces down x right.
@(private = "file")
Sheet :: struct {
	origin, right, down: [3]f32,
	columns, rows:       int,
}

@(private = "file")
sheet_mesh :: proc(s: Sheet, vertices: ^[dynamic]asset.Vertex, indices: ^[dynamic]u32, color: u32 = 0xffffffff) {
	base := u32(len(vertices))
	side := u32(s.columns + 1)
	normal := mm.normal_pack(linalg.normalize(linalg.cross(s.down, s.right)))
	tangent := mm.tangent_pack(linalg.normalize(s.right), 1)
	for r in 0 ..= s.rows {
		for c in 0 ..= s.columns {
			u, v := f32(c) / f32(s.columns), f32(r) / f32(s.rows)
			append(vertices, asset.Vertex{position = s.origin + s.right * u + s.down * v, normal = normal, uv = {u, v}, uv1 = {u, v}, color = color, tangent = tangent})
		}
	}
	for r in 0 ..< u32(s.rows) {
		for c in 0 ..< u32(s.columns) {
			i := base + r * side + c
			append(indices, i, i + side, i + 1, i + 1, i + side, i + side + 1)
		}
	}
}

// A mesh without a file, as a game makes one.
@(private = "file")
mesh_generated :: proc(f: ^Fixture, t: ^testing.T, vertices: []asset.Vertex, indices: []u32, lods := false) -> (id: base.Asset_Id, ok: bool) {
	positions := make([][3]f32, len(vertices), context.temp_allocator)
	normals := make([][3]f32, len(vertices), context.temp_allocator)
	uvs := make([][2]f32, len(vertices), context.temp_allocator)
	for v, i in vertices {positions[i], normals[i], uvs[i] = v.position, mm.normal_unpack(v.normal), v.uv}
	id, ok = host.assets_mesh_generate(&f.assets, geom.Mesh{positions = positions, normals = normals, uvs = uvs, indices = indices}, options = {no_lods = !lods, label = "cloth"})
	testing.expect(t, ok)
	return
}

// A .mesh in the folder of the assets: with its vertex colors, and skinned to `joints` when it
// has them, every vertex to the joint `joint`.
@(private = "file")
mesh_file :: proc(f: ^Fixture, t: ^testing.T, name: string, id: base.Asset_Id, vertices: []asset.Vertex, indices: []u32, joints: []asset.Rig_Joint = nil, joint: u16 = 0) -> bool {
	desc := asset.Mesh_Desc{id = id}
	skin: []asset.Skin_Vertex
	if len(joints) > 0 {
		skin = make([]asset.Skin_Vertex, len(vertices), context.temp_allocator)
		for &s in skin {s.joints[0], s.weights[0] = joint, 255}
		desc.joints, desc.skeleton = joints, base.Asset_Id{9001, 1}
	}
	if !testing.expect(t, asset.mesh_chains_make({vertices = vertices, skin = skin, flags = {.Has_Colors}}, indices, false, &desc.geometry, context.temp_allocator)) {return false}
	if !testing.expect_value(t, asset.mesh_save(fmt.tprintf("%s/%s.mesh", f.folder, name), &f.assets.types, desc), asset.Error.None) {return false}
	return testing.expect(t, host.assets_scan(&f.assets))
}

@(private = "file")
cloth_entity :: proc(f: ^Fixture, mesh: base.Asset_Id, cfg: Cloth) -> core.Entity {
	e := core.create(&f.w.entities)
	core.add(&f.w.meshes, e, erender.Mesh_Renderer{mesh = mesh, shadows = true})
	core.add(&f.w.worlds, e, core.World_Transform{transform = mm.TRANSFORM_IDENTITY, previous = mm.TRANSFORM_IDENTITY})
	core.add(&f.w.cloths, e, cfg)
	test_world_settle(&f.w)
	return e
}

// The skin of an entity over every vertex of its mesh, all of them to `joint` of `joints`.
@(private = "file")
skin_entity :: proc(f: ^Fixture, t: ^testing.T, e: core.Entity, mesh: base.Asset_Id, joints: u32, joint: u16 = 0) -> (pose: erender.Pose_Handle, ok: bool) {
	entry := host.assets_mesh(&f.assets, mesh)
	if !testing.expect(t, entry != nil && !entry.failed) {return}
	influences := make([]erender.Skin_Influence, entry.vertex_count, context.temp_allocator)
	for &i in influences {i.joints[0], i.weights[0] = joint, 255}
	pose, ok = erender.posed_acquire_skin(&f.poses, f.renderer, e, entry.handle, influences, joints)
	if !testing.expect(t, ok && pose != 0) {return 0, false}
	f.skins[f.skin_count] = {e, pose}
	f.skin_count += 1
	return
}

// The wind of the world: it blows as `velocity`, m/s, without gusts.
@(private = "file")
wind_set :: proc(f: ^Fixture, velocity: [3]f32) {
	speed := linalg.length(velocity)
	rotation := quaternion128(1)
	if speed > 0 {
		to := velocity / speed
		rotation = mm.quat_axis_angle({0, 1, 0}, math.PI) if to.z > 0.9999 else linalg.quaternion_between_two_vector3([3]f32{0, 0, -1}, to)
	}
	if f.wind == core.NONE {
		f.wind = core.create(&f.w.entities)
		core.add(&f.w.worlds, f.wind, core.World_Transform{transform = mm.TRANSFORM_IDENTITY, previous = mm.TRANSFORM_IDENTITY})
		core.add(&f.w.winds, f.wind, volume.Wind{zone = volume.ZONE_DEFAULT})
		test_world_settle(&f.w)
	}
	f.w.worlds.values[core.row_of(&f.w.worlds, f.wind)].rotation = rotation
	f.w.winds.values[core.row_of(&f.w.winds, f.wind)].speed = speed
}

@(private = "file")
slot_of :: proc(f: ^Fixture, e: core.Entity) -> ^Cloth_Instance {
	for &slot in f.state.slots {
		if slot.valid && slot.entity == e {return &slot}
	}
	return nil
}

@(private = "file")
fixture_step :: proc(f: ^Fixture, t: ^testing.T, frames := 1) -> bool {
	camera := gpu.Camera{position = {0, 1, 5}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 100, exposure = gpu.UNIT_EXPOSURE}
	for _ in 0 ..< frames {
		time := core.Time{playing = true, dt = 1.0 / 60.0, seconds = f64(f.frames) / 60.0}
		w := &f.w
		cloth_render(
			&f.state, core.read(&w.cloths), core.read(&w.colliders), core.read(&w.meshes),
			core.read(&w.worlds), core.read(&w.parents), core.read(&w.hidden),
			core.read(&w.winds), core.read(&w.gravities), core.read(&w.volumes),
			core.read(&w.sections), core.read(&w.splines),
			{}, {}, &f.app, time, core.Frame_Time{dt = 1.0 / 60.0}, f.id, &f.poses, f.problems,
		)
		if !f.drawn {
			f.drawn = true
			instances := make([dynamic]gpu.Instance_Desc, context.temp_allocator)
			for slot in f.state.slots {
				if !slot.valid || slot.failed {continue}
				append(&instances, gpu.Instance_Desc{object_id = u64(slot.entity), mesh = slot.source, pose = slot.pose, transform = gpu.Mat4(1), tint = {1, 1, 1}})
			}
			if !testing.expect(t, gpu.scene_update(f.renderer, 0, instances[:], true), f.renderer.error) {return false}
		}
		if !testing.expect(t, gpu.renderer_frame(f.renderer, {camera = camera}), f.renderer.error) {return false}
		f.frames += 1
	}
	return true
}

// What the entity draws now and where its mesh has each vertex at rest.
@(private = "file")
Drawn :: struct {
	vertices: []gpu.Gpu_Posed_Vertex,
	rest:     [][3]f32,
}

@(private = "file")
fixture_read :: proc(f: ^Fixture, t: ^testing.T, e: core.Entity) -> (drawn: Drawn, ok: bool) {
	slot := slot_of(f, e)
	if !testing.expect(t, slot != nil && !slot.failed && slot.pose != 0, "the entity has no cloth") {return}
	rhi.device_wait_idle(f.device)
	pose := f.renderer.scene.poses[base.handle_index(base.Handle(slot.pose))]
	drawn.vertices = make([]gpu.Gpu_Posed_Vertex, pose.vertices_posed, context.temp_allocator)
	if !testing.expect(t, rhi.buffer_read_slice(f.device, f.renderer.scene.vertex_buffer, u64(pose.posed_word) * 4, drawn.vertices)) {return}
	rest := make([dynamic][3]f32, context.temp_allocator)
	indices := make([dynamic]u32, context.temp_allocator)
	if !testing.expect(t, erender.pose_topology(f.renderer, slot.pose, &rest, nil, &indices) && len(rest) == len(drawn.vertices)) {return}
	drawn.rest = rest[:]
	for v in drawn.vertices {
		if !testing.expect(t, abs(v.position.x) < 1e4 && abs(v.position.y) < 1e4 && abs(v.position.z) < 1e4, "a vertex of the cloth is not a number") {return}
	}
	return drawn, true
}

@(private = "file")
fixture_clean :: proc(f: ^Fixture, t: ^testing.T, problems := 0) {
	testing.expect_value(t, f.problems.count, problems)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// A sheet made without a file hangs from its pinned edge, a wind across it blows it, its normals
// and tangents come out of the cloth as it is, and the frames after its first allocate nothing.
@(test)
gpu_cloth_hangs_from_its_pins_blows_with_the_wind_and_steady_frames_allocate_nothing :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	f := new(Fixture); defer free(f)
	defer fixture_destroy(f)
	if !fixture_init(f, t, "cloth-hang-wind") {return}

	// Level at y = 1, pinned along x = -0.5.
	vertices := make([dynamic]asset.Vertex, context.temp_allocator)
	indices := make([dynamic]u32, context.temp_allocator)
	sheet_mesh({origin = {-0.5, 1, 0.5}, right = {0, 0, -1}, down = {1, 0, 0}, columns = 8, rows = 8}, &vertices, &indices)
	mesh, made := mesh_generated(f, t, vertices[:], indices[:])
	if !made {return}
	cfg := CLOTH_DEFAULT
	cfg.pin_axis, cfg.pin_band = {-1, 0, 0}, 0.05
	e := cloth_entity(f, mesh, cfg)
	wind_set(f, {3, 0, 0})

	if !fixture_step(f, t, 1) {return}
	slot := slot_of(f, e)
	if !testing.expect(t, slot != nil && !slot.failed) {return}
	testing.expect(t, erender.pose_recompute_tangents(f.renderer, slot.pose), "the cloth does not ask for the tangents of its pose")
	if !fixture_step(f, t, 150) {return}

	tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracker, context.allocator)
	defer mem.tracking_allocator_destroy(&tracker)
	{
		context.allocator = mem.tracking_allocator(&tracker)
		if !fixture_step(f, t, 4) {return}
	}
	testing.expect_value(t, tracker.total_allocation_count, 0)

	drawn, read := fixture_read(f, t, e)
	if !read {return}
	pin_error, drop, blown: f32
	blown = -max(f32)
	tilted := 0
	for v, i in drawn.vertices {
		rest := drawn.rest[i]
		if rest.x <= -0.49 {
			pin_error = max(pin_error, linalg.length(v.position - rest))
		} else if rest.x >= 0.49 {
			drop = max(drop, rest.y - v.position.y)
			// Hanging straight down, the far edge would be under the pins at x = -0.5.
			blown = max(blown, v.position.x + 0.5)
		}
		n := mm.normal_unpack(v.normal)
		tangent, sign := mm.tangent_unpack(v.tangent)
		testing.expect(t, abs(linalg.length(n) - 1) < 1e-2 && abs(linalg.length(tangent) - 1) < 1e-2 && abs(linalg.dot(n, tangent)) < 2e-2 && abs(sign) == 1, "its normal and tangent are no frame")
		if abs(n.y) < 0.95 {tilted += 1}
	}
	testing.expectf(t, pin_error < 1e-4, "the pinned vertices moved %.6f m", pin_error)
	testing.expectf(t, drop > 0.15, "the far edge dropped %.3f m", drop)
	testing.expectf(t, blown > 0.15, "a wind of 3 m/s blew the far edge %.3f m from under its pins", blown)
	testing.expect(t, tilted > 0, "the normals are still those of the level sheet")
	fixture_clean(f, t)
}

// How far a point is from a capsule that tapers from radius_a at a to radius_b at b: the nearest
// of the spheres between its two, as cloth_collide.comp.slang takes it.
@(private = "file")
capsule_distance :: proc(p, a, b: [3]f32, radius_a, radius_b: f32) -> f32 {
	ab := b - a
	ab2 := linalg.dot(ab, ab)
	along := linalg.dot(p - a, ab) / ab2
	slope := (radius_a - radius_b) / math.sqrt(ab2)
	away := linalg.length(p - a - ab * along)
	s := clamp(along - away * slope / math.sqrt((1 - slope * slope) * ab2), 0, 1)
	return linalg.length(p - (a + ab * s)) - (radius_a + (radius_b - radius_a) * s)
}

// A cloth over a skin: its pinned vertices go where their joint takes them, with no vertex of
// the pose read back, and a capsule that tapers along another bone pushes the cloth out of all of
// it as the bone moves.
@(test)
gpu_cloth_follows_its_skin_and_stays_out_of_a_tapered_capsule_on_a_moving_bone :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	f := new(Fixture); defer free(f)
	defer fixture_destroy(f)
	if !fixture_init(f, t, "cloth-skin-capsule") {return}

	// A curtain in the XY plane hanging from y = 1.
	vertices := make([dynamic]asset.Vertex, context.temp_allocator)
	indices := make([dynamic]u32, context.temp_allocator)
	sheet_mesh({origin = {-0.5, 1, 0}, right = {1, 0, 0}, down = {0, -1, 0}, columns = 10, rows = 10}, &vertices, &indices)
	mesh := base.Asset_Id{71, 1}
	joints := [2]asset.Rig_Joint{{node = 0, inverse_bind = 1}, {node = 1, inverse_bind = 1}}
	if !mesh_file(f, t, "curtain", mesh, vertices[:], indices[:], joints[:]) {return}
	cfg := CLOTH_DEFAULT
	cfg.pin_band = 0.05
	e := cloth_entity(f, mesh, cfg)
	capsule := Cloth_Collider{point_a = {-0.6, 0.45, 0}, point_b = {0.6, 0.45, 0}, radius = 0.25, radius_b = 0.08, bone = 1, kind = .Capsule, friction = 0.1}
	colliders := Cloth_Colliders{count = 1}
	colliders.items[0] = capsule
	core.add(&f.w.colliders, e, colliders)
	test_world_settle(&f.w)
	pose, skinned := skin_entity(f, t, e, mesh, 2)
	if !skinned {return}

	// Joint 0 carries the curtain 0.3 m along X; joint 1 brings the capsule through it from behind.
	moved: [3]f32
	for frame in 0 ..< 60 {
		along := min(f32(frame) / 30, 1)
		moved = {0.3 * along, 0, -0.45 + 0.6 * along}
		palette := [2]gpu.Mat4{gpu.Mat4(1), gpu.Mat4(1)}
		palette[0][0, 3] = 0.3 * along
		palette[1][0, 3], palette[1][2, 3] = moved.x, moved.z
		testing.expect(t, erender.skin_update(f.renderer, pose, palette[:], frame == 0))
		if !fixture_step(f, t) {return}
	}
	slot := slot_of(f, e)
	if !testing.expect(t, slot != nil && slot.pose == pose, "the cloth and the skin do not share one pose") {return}
	testing.expect(t, slot.joint_count == 2)

	drawn, read := fixture_read(f, t, e)
	if !read {return}
	a, b := capsule.point_a + moved, capsule.point_b + moved
	pin_error, inside, thick, thin: f32
	thick, thin = -max(f32), -max(f32)
	for v, i in drawn.vertices {
		rest := drawn.rest[i]
		if rest.y >= 0.99 {
			pin_error = max(pin_error, linalg.length(v.position - (rest + {0.3, 0, 0})))
			continue
		}
		inside = max(inside, -(capsule_distance(v.position, a, b, capsule.radius, capsule.radius_b) - cfg.collision_margin))
		if abs(rest.y - 0.4) < 0.11 {
			if rest.x < -0.3 {thick = max(thick, v.position.z)}
			if rest.x > 0.3 {thin = max(thin, v.position.z)}
		}
	}
	testing.expectf(t, pin_error < 1e-4, "the pinned vertices are %.6f m from where their joint has them", pin_error)
	testing.expectf(t, inside < 5e-3, "the cloth is %.4f m inside the capsule", inside)
	// The capsule ends 0.15 m in front of the curtain: its thick end pushes the cloth farther, and
	// the curtain, one piece, carries some of that over the thin end.
	testing.expectf(t, thick > 0.33 && thin > 0.15 && thick - thin > 0.06, "the cloth is at z %.3f over the thick end and %.3f over the thin one", thick, thin)
	fixture_clean(f, t)
}

// Each particle is posed with the influences of its own vertex: of a curtain whose right half
// follows another joint, held within 2 cm of its animated pose, every vertex is by where its own
// joint takes it, 20 cm from where the other would.
@(test)
gpu_cloth_particles_follow_the_joints_of_their_own_vertices :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	f := new(Fixture); defer free(f)
	defer fixture_destroy(f)
	if !fixture_init(f, t, "cloth-influences") {return}

	vertices := make([dynamic]asset.Vertex, context.temp_allocator)
	indices := make([dynamic]u32, context.temp_allocator)
	sheet_mesh({origin = {-0.5, 1, 0}, right = {1, 0, 0}, down = {0, -1, 0}, columns = 10, rows = 10}, &vertices, &indices)
	skin := make([]asset.Skin_Vertex, len(vertices), context.temp_allocator)
	for &influence, i in skin {influence.joints[0], influence.weights[0] = 1 if vertices[i].position.x > 0.01 else 0, 255}
	mesh := base.Asset_Id{75, 1}
	joints := [2]asset.Rig_Joint{{node = 0, inverse_bind = 1}, {node = 1, inverse_bind = 1}}
	desc := asset.Mesh_Desc{id = mesh, joints = joints[:], skeleton = {9001, 1}}
	if !testing.expect(t, asset.mesh_chains_make({vertices = vertices[:], skin = skin}, indices[:], false, &desc.geometry, context.temp_allocator)) {return}
	if !testing.expect_value(t, asset.mesh_save(fmt.tprintf("%s/halves.mesh", f.folder), &f.assets.types, desc), asset.Error.None) {return}
	if !testing.expect(t, host.assets_scan(&f.assets)) {return}

	cfg := CLOTH_DEFAULT
	cfg.pin_band = 0.05
	cfg.max_distance = 0.02
	e := cloth_entity(f, mesh, cfg)
	// The skin of the renderer, with the influences of the file as the animation gives them.
	entry := host.assets_mesh(&f.assets, mesh)
	if !testing.expect(t, entry != nil && !entry.failed) {return}
	file: asset.Asset
	if !testing.expect_value(t, host.assets_file(&f.assets, mesh, asset.KIND_MESH, &file), asset.Error.None) {return}
	defer asset.asset_close(&file)
	view, failed := asset.mesh_view(&file, &f.assets.types)
	if !testing.expect(t, failed == .None && len(view.skin) >= int(entry.vertex_count)) {return}
	pose, skinned := erender.posed_acquire_skin(&f.poses, f.renderer, e, entry.handle, view.skin[:entry.vertex_count], 2)
	if !testing.expect(t, skinned && pose != 0) {return}
	f.skins[0], f.skin_count = {e, pose}, 1

	moves := [2][3]f32{{0.3, 0, 0}, {0.3, 0, 0.2}}
	for frame in 0 ..< 40 {
		along := min(f32(frame) / 20, 1)
		palette := [2]gpu.Mat4{gpu.Mat4(1), gpu.Mat4(1)}
		for move, joint in moves {
			palette[joint][0, 3], palette[joint][2, 3] = move.x * along, move.z * along
		}
		testing.expect(t, erender.skin_update(f.renderer, pose, palette[:], frame == 0))
		if !fixture_step(f, t) {return}
	}
	drawn, read := fixture_read(f, t, e)
	if !read {return}
	counts: [2]int
	farthest: f32
	for v, i in drawn.vertices {
		rest := drawn.rest[i]
		joint := 1 if rest.x > 0.01 else 0
		counts[joint] += 1
		farthest = max(farthest, linalg.length(v.position - (rest + moves[joint])))
	}
	testing.expect(t, counts[0] > 0 && counts[1] > 0)
	testing.expectf(t, farthest < cfg.max_distance + 2e-3, "a vertex is %.4f m from where its own joint has it, with a max distance of %.2f m", farthest, cfg.max_distance)
	fixture_clean(f, t)
}

// Friction is against the motion of the collider itself: a sheet lying on a sphere that a bone
// carries away goes with it, and one on the same sphere without friction is left behind.
@(test)
gpu_cloth_is_carried_by_the_friction_of_a_collider_that_moves :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	f := new(Fixture); defer free(f)
	defer fixture_destroy(f)
	if !fixture_init(f, t, "cloth-friction") {return}

	vertices := make([dynamic]asset.Vertex, context.temp_allocator)
	indices := make([dynamic]u32, context.temp_allocator)
	sheet_mesh({origin = {-0.2, 0.02, 0.2}, right = {0, 0, -0.4}, down = {0.4, 0, 0}, columns = 6, rows = 6}, &vertices, &indices)
	mesh := base.Asset_Id{72, 1}
	joints := [2]asset.Rig_Joint{{node = 0, inverse_bind = 1}, {node = 1, inverse_bind = 1}}
	if !mesh_file(f, t, "napkin", mesh, vertices[:], indices[:], joints[:]) {return}
	entry := host.assets_mesh(&f.assets, mesh)
	if !testing.expect(t, entry != nil && !entry.failed) {return}
	free_weights := make([]f32, entry.vertex_count, context.temp_allocator)
	for &w in free_weights {w = 1}

	entities: [2]core.Entity
	poses: [2]erender.Pose_Handle
	for friction, i in ([2]f32{1, 0}) {
		cfg := CLOTH_DEFAULT
		cfg.damping = 0
		entities[i] = cloth_entity(f, mesh, cfg)
		colliders := Cloth_Colliders{count = 1}
		colliders.items[0] = {point_a = {0, -1, 0}, radius = 1, bone = 1, kind = .Sphere, friction = friction}
		core.add(&f.w.colliders, entities[i], colliders)
		testing.expect(t, cloth_weights_set(&f.state, entities[i], free_weights))
		skinned: bool
		if poses[i], skinned = skin_entity(f, t, entities[i], mesh, 2); !skinned {return}
	}
	test_world_settle(&f.w)

	// The sheets settle on the sphere for a third of a second, and it leaves at 0.5 m/s along X.
	for frame in 0 ..< 80 {
		palette := [2]gpu.Mat4{gpu.Mat4(1), gpu.Mat4(1)}
		palette[1][0, 3] = 0.5 * f32(max(frame - 20, 0)) / 60
		for pose in poses {testing.expect(t, erender.skin_update(f.renderer, pose, palette[:], frame == 0))}
		if !fixture_step(f, t) {return}
	}
	centers: [2]f32
	for e, i in entities {
		drawn, read := fixture_read(f, t, e)
		if !read {return}
		for v in drawn.vertices {centers[i] += v.position.x / f32(len(drawn.vertices))}
	}
	testing.expectf(t, centers[0] > 0.35, "a sheet on a sphere that went 0.5 m with friction 1 went %.3f m", centers[0])
	testing.expectf(t, centers[1] < 0.15, "a sheet on a sphere that went 0.5 m without friction went %.3f m", centers[1])
	fixture_clean(f, t)
}

// The same curtain of a square metre in 81 vertices and in 625 hangs the same in a breeze, to
// the centimetre: its weight and what the air does to it are those of its area, its fabric that
// of its compliance, and its tethers hold the length the one pass of the solver over finer
// triangles would let go of (5% of it, without them).
@(test)
gpu_cloth_hangs_the_same_whatever_the_size_of_its_triangles :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	f := new(Fixture); defer free(f)
	defer fixture_destroy(f)
	if !fixture_init(f, t, "cloth-resolution") {return}

	entities: [2]core.Entity
	for cells, i in ([2]int{8, 24}) {
		vertices := make([dynamic]asset.Vertex, context.temp_allocator)
		indices := make([dynamic]u32, context.temp_allocator)
		sheet_mesh({origin = {-0.5, 0, 0}, right = {1, 0, 0}, down = {0, -1, 0}, columns = cells, rows = cells}, &vertices, &indices)
		mesh, made := mesh_generated(f, t, vertices[:], indices[:])
		if !made {return}
		cfg := CLOTH_DEFAULT
		cfg.pin_band = 0.01
		cfg.damping = 2
		entities[i] = cloth_entity(f, mesh, cfg)
	}
	wind_set(f, {0, 0, 2.5})
	if !fixture_step(f, t, 300) {return}

	// Where the hem and the middle row are, as the mean of a second: a breeze never leaves a
	// cloth quite still.
	Hung :: struct {hem, middle: [3]f32}
	hung: [2]Hung
	SAMPLES :: 6
	for _ in 0 ..< SAMPLES {
		for e, i in entities {
			drawn, read := fixture_read(f, t, e)
			if !read {return}
			hem, middle: [3]f32
			hems, middles: f32
			pin_error: f32
			for v, k in drawn.vertices {
				rest := drawn.rest[k]
				switch {
				case rest.y > -1e-4:
					pin_error = max(pin_error, linalg.length(v.position - rest))
				case rest.y < -0.999:
					hem += v.position
					hems += 1
				case abs(rest.y + 0.5) < 1e-3:
					middle += v.position
					middles += 1
				}
			}
			if !testing.expect(t, hems > 0 && middles > 0 && pin_error < 1e-4) {return}
			hung[i].hem += hem / hems / SAMPLES
			hung[i].middle += middle / middles / SAMPLES
		}
		if !fixture_step(f, t, 10) {return}
	}
	for h, i in hung {
		// The breeze holds it out, and it is still a metre of cloth.
		testing.expectf(t, h.hem.z > 0.2 && h.hem.y < -0.5, "curtain %d: its hem is at %v", i, h.hem)
		testing.expectf(t, abs(linalg.length(h.hem) - 1) < 0.03, "curtain %d: its hem is %.3f m from its pins", i, linalg.length(h.hem))
	}
	testing.expectf(t, linalg.length(hung[0].hem - hung[1].hem) < 0.015, "the hem of 8x8 cells is at %v and that of 24x24 at %v", hung[0].hem, hung[1].hem)
	testing.expectf(t, linalg.length(hung[0].middle - hung[1].middle) < 0.015, "the middle of 8x8 cells is at %v and that of 24x24 at %v", hung[0].middle, hung[1].middle)
	fixture_clean(f, t)
}

// Bending is the angle of each hinge against the one it was made with. An arch pinned at its
// feet stands under its weight where the same arch without bending falls through to hang
// inside out, with every edge as long as it was; and a level strip clamped at one end sags in
// proportion to its weight, as a plate does, where the length across a hinge would let it fall
// before holding anything.
@(test)
gpu_cloth_bending_holds_an_arch_up_and_a_level_strip_in_proportion_to_its_weight :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	f := new(Fixture); defer free(f)
	defer fixture_destroy(f)
	if !fixture_init(f, t, "cloth-bending") {return}

	// An arch of radius 0.2 m over the X axis, 0.3 m wide, its two feet pinned in the red of its colors.
	RADIUS :: f32(0.2)
	arch := make([dynamic]asset.Vertex, context.temp_allocator)
	arch_indices := make([dynamic]u32, context.temp_allocator)
	ARCS :: 12
	for r in 0 ..= ARCS {
		angle := math.PI * f32(r) / ARCS
		for c in 0 ..= 4 {
			at := [3]f32{-RADIUS * math.cos(angle), RADIUS * math.sin(angle), 0.15 - 0.3 * f32(c) / 4}
			color := u32(0xffffff00) if r == 0 || r == ARCS else 0xfffffffe
			append(&arch, asset.Vertex{position = at, normal = mm.normal_pack({-math.cos(angle), math.sin(angle), 0}), color = color, uv = {f32(c) / 4, f32(r) / ARCS}, tangent = mm.tangent_pack({0, 0, -1}, 1)})
		}
	}
	for r in 0 ..< u32(ARCS) {
		for c in 0 ..< u32(4) {
			i := r * 5 + c
			append(&arch_indices, i, i + 5, i + 1, i + 1, i + 5, i + 6)
		}
	}
	arch_mesh := base.Asset_Id{73, 1}
	if !mesh_file(f, t, "arch", arch_mesh, arch[:], arch_indices[:]) {return}

	// A strip level at y = 0 from x = 0 to 0.3, clamped by its first two rows: 0.2 m of it are free.
	strip := make([dynamic]asset.Vertex, context.temp_allocator)
	strip_indices := make([dynamic]u32, context.temp_allocator)
	sheet_mesh({origin = {0, 0, 0.1}, right = {0, 0, -0.2}, down = {0.3, 0, 0}, columns = 4, rows = 6}, &strip, &strip_indices)
	strip_mesh, made := mesh_generated(f, t, strip[:], strip_indices[:])
	if !made {return}

	STIFF :: f32(20) // 1/(N m): a plate of 0.05 N m, card more than cloth
	LIMP :: f32(1e9)
	arches: [2]core.Entity
	for compliance, i in ([2]f32{0.05, LIMP}) {
		cfg := CLOTH_DEFAULT
		cfg.weight_mode = .Vertex_Colors
		cfg.bend_compliance = compliance
		cfg.damping = 4
		arches[i] = cloth_entity(f, arch_mesh, cfg)
	}
	Strip :: struct {gravity, compliance: f32}
	strips: [3]core.Entity
	strip_cases := [3]Strip{{1, STIFF}, {0.25, STIFF}, {1, LIMP}}
	for s, i in strip_cases {
		cfg := CLOTH_DEFAULT
		cfg.pin_axis, cfg.pin_band = {-1, 0, 0}, 0.18
		// Substeps short enough that the plate, not the solver, is what gives.
		cfg.substeps = 16
		cfg.bend_compliance = s.compliance
		cfg.gravity_scale = s.gravity
		cfg.damping = 4
		strips[i] = cloth_entity(f, strip_mesh, cfg)
	}
	if !fixture_step(f, t, 300) {return}

	crowns: [2]f32
	for e, i in arches {
		drawn, read := fixture_read(f, t, e)
		if !read {return}
		count: f32
		for v, k in drawn.vertices {
			rest := drawn.rest[k]
			if rest.y < 1e-4 {
				testing.expect(t, linalg.length(v.position - rest) < 1e-4, "a foot of the arch moved")
			} else if rest.y > RADIUS - 1e-3 {
				crowns[i] += v.position.y
				count += 1
			}
		}
		if !testing.expect(t, count > 0) {return}
		crowns[i] /= count
	}
	testing.expectf(t, crowns[0] > 0.8 * RADIUS, "the crown of an arch %.2f m high that bends as a plate of 20 N m is at %.3f m", RADIUS, crowns[0])
	testing.expectf(t, crowns[1] < -0.5 * RADIUS, "the crown of the same arch with nothing against bending is at %.3f m", crowns[1])

	sags: [3]f32
	for e, i in strips {
		drawn, read := fixture_read(f, t, e)
		if !read {return}
		count: f32
		for v, k in drawn.vertices {
			if drawn.rest[k].x > 0.299 {
				sags[i] -= v.position.y
				count += 1
			}
		}
		if !testing.expect(t, count > 0) {return}
		sags[i] /= count
	}
	// What its compliance says in metres: the hinge of each row past the clamp turns by the moment
	// of the weight of the rows beyond it, times the row over the rigidity, 1 / STIFF N m. Rows of
	// 0.05 m and 0.35 kg/m^2, the last of half the cloth: 48 mm at the end, where a plate that
	// bends all along its 0.25 m sags 34.
	ROW :: f32(0.05)
	plate: f32
	for hinge in 1 ..= 5 {
		moment: f32
		for row in hinge + 1 ..= 6 {
			moment += CLOTH_DEFAULT.density * ROW * (0.5 if row == 6 else 1) * 9.81 * ROW * f32(row - hinge)
		}
		plate += moment * ROW * STIFF * ROW * f32(6 - hinge)
	}
	testing.expectf(t, abs(sags[0] / plate - 1) < 0.25, "the end of the strip sags %.4f m, and its hinges say %.4f m", sags[0], plate)
	testing.expectf(t, sags[1] > 0 && abs(sags[0] / sags[1] - 4) < 0.8, "at a quarter of its weight the strip sags %.2f times less (%.4f and %.4f m)", sags[0] / sags[1], sags[0], sags[1])
	testing.expectf(t, sags[2] > 0.15, "the end of a strip with nothing against bending sags %.3f m", sags[2])
	fixture_clean(f, t)
}

// A mesh that follows the cloth of a proxy. At rest every vertex of it is where it was, whatever
// its distance from the proxy. And of a body with a skirt, with a proxy of the skirt alone, the
// body and the waist the proxy pins keep the pose their skin gives them, to the bit, while the
// skirt blows in the wind. A flat mesh with coarser levels, which lose nothing of it at rest, is
// drawn in its finest whatever the proxy. A proxy that is not there says so, and the mesh stays as
// it is.
@(test)
gpu_cloth_proxy_leaves_a_mesh_at_rest_where_it_was_and_what_is_not_cloth_to_its_skin :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	f := new(Fixture); defer free(f)
	defer fixture_destroy(f)
	if !fixture_init(f, t, "cloth-proxy") {return}

	// The body: a wall 5 cm behind the skirt, from the waist up and down to its knees. The skirt:
	// a fine wavy sheet from y = 1 down, 4 mm in front of its proxy.
	vertices := make([dynamic]asset.Vertex, context.temp_allocator)
	indices := make([dynamic]u32, context.temp_allocator)
	sheet_mesh({origin = {-0.3, 1.4, -0.05}, right = {0.6, 0, 0}, down = {0, -0.9, 0}, columns = 6, rows = 9}, &vertices, &indices)
	body_count := len(vertices)
	sheet_mesh({origin = {-0.3, 1, 0.004}, right = {0.6, 0, 0}, down = {0, -0.6, 0}, columns = 18, rows = 18}, &vertices, &indices)
	for &v in vertices[body_count:] {v.position.z += 0.002 * math.sin(v.position.x * 50) * math.cos(v.position.y * 37)}
	mesh := base.Asset_Id{74, 1}
	joints := [1]asset.Rig_Joint{{node = 0, inverse_bind = 1}}
	if !mesh_file(f, t, "dress", mesh, vertices[:], indices[:], joints[:]) {return}

	// The proxy of the skirt, whose joints are in another order: its vertices follow the same bone.
	proxy_vertices := make([dynamic]asset.Vertex, context.temp_allocator)
	proxy_indices := make([dynamic]u32, context.temp_allocator)
	sheet_mesh({origin = {-0.3, 1, 0}, right = {0.6, 0, 0}, down = {0, -0.6, 0}, columns = 5, rows = 5}, &proxy_vertices, &proxy_indices)
	proxy := base.Asset_Id{74, 2}
	proxy_joints := [2]asset.Rig_Joint{{node = 5, inverse_bind = 1}, {node = 0, inverse_bind = 1}}
	if !mesh_file(f, t, "dress-proxy", proxy, proxy_vertices[:], proxy_indices[:], proxy_joints[:], joint = 1) {return}

	// At rest: no weight, no air, and every vertex bound however far.
	rest_cfg := CLOTH_DEFAULT
	rest_cfg.proxy = proxy
	rest_cfg.pin_band = 0.05
	rest_cfg.gravity_scale, rest_cfg.drag, rest_cfg.lift = 0, 0, 0
	at_rest := cloth_entity(f, mesh, rest_cfg)
	// Worn: a proxy of the skirt alone, in a wind.
	worn_cfg := CLOTH_DEFAULT
	worn_cfg.proxy = proxy
	worn_cfg.pin_band = 0.21 // its first two rows: the triangles between them are no cloth
	worn_cfg.bind_distance = 0.03
	worn := cloth_entity(f, mesh, worn_cfg)
	flat_vertices := make([dynamic]asset.Vertex, context.temp_allocator)
	flat_indices := make([dynamic]u32, context.temp_allocator)
	sheet_mesh({origin = {-0.3, 1, 0.004}, right = {0.6, 0, 0}, down = {0, -0.6, 0}, columns = 40, rows = 40}, &flat_vertices, &flat_indices)
	flat_mesh, generated := mesh_generated(f, t, flat_vertices[:], flat_indices[:], lods = true)
	if !generated {return}
	flat := cloth_entity(f, flat_mesh, worn_cfg)
	missing_cfg := CLOTH_DEFAULT
	missing_cfg.proxy = {404, 404}
	missing := cloth_entity(f, mesh, missing_cfg)
	wind_set(f, {0, 0, 4})

	poses: [2]erender.Pose_Handle
	for e, i in ([2]core.Entity{at_rest, worn}) {
		skinned: bool
		if poses[i], skinned = skin_entity(f, t, e, mesh, 1); !skinned {return}
	}
	// The bone of the worn one walks 0.2 m along X and stops.
	walked := [3]f32{0.2, 0, 0}
	for frame in 0 ..< 90 {
		still, walking := gpu.Mat4(1), gpu.Mat4(1)
		walking[0, 3] = walked.x * min(f32(frame) / 40, 1)
		testing.expect(t, erender.skin_update(f.renderer, poses[0], {still}, frame == 0))
		testing.expect(t, erender.skin_update(f.renderer, poses[1], {walking}, frame == 0))
		if !fixture_step(f, t) {return}
	}

	slot := slot_of(f, missing)
	testing.expect(t, slot != nil && slot.failed, "a cloth whose proxy is not there was made")
	testing.expect(t, f.problems.count == 1 && base.text_get(f.problems.entries[0].code[:]) == "cloth.proxy" && f.problems.entries[0].entity == missing, "a proxy that is not there was not reported")
	slot = slot_of(f, worn)
	if !testing.expect(t, slot != nil && !slot.failed) {return}
	testing.expect_value(t, len(slot.topology.rest), 36)
	testing.expect(t, slot.topology.rest[0].influences.joints[0] == 0 && slot.topology.rest[0].influences.weights[0] == 255, "the influences of the proxy do not name the joint of the mesh")

	drawn, read := fixture_read(f, t, at_rest)
	if !read {return}
	testing.expect_value(t, len(drawn.vertices), len(drawn.rest))
	rest_error: f32
	for v, i in drawn.vertices {rest_error = max(rest_error, linalg.length(v.position - drawn.rest[i]))}
	testing.expectf(t, rest_error < 1e-4, "at rest a vertex of the mesh is %.6f m from where it was", rest_error)
	bound := 0
	for b in slot_of(f, at_rest).binds {bound += int(b.tri != CLOTH_INVALID)}
	testing.expectf(t, bound > len(drawn.vertices) * 3 / 4, "%d of %d vertices follow a proxy with no bind distance", bound, len(drawn.vertices))

	drawn, read = fixture_read(f, t, worn)
	if !read {return}
	body_error, waist_error, hem: f32
	bodies, waists, hems: int
	for v, i in drawn.vertices {
		rest := drawn.rest[i]
		off := linalg.length(v.position - (rest + walked))
		switch {
		case rest.z < -0.04:
			body_error = max(body_error, off)
			bodies += 1
		case rest.y > 0.9:
			// By the triangles between the two pinned rows of the proxy.
			waist_error = max(waist_error, off)
			waists += 1
		case rest.y < 0.41:
			hem = max(hem, v.position.z - rest.z)
			hems += 1
		}
	}
	if !testing.expect(t, bodies > 0 && waists > 0 && hems > 0) {return}
	testing.expectf(t, body_error < 1e-5, "a vertex of the body is %.7f m from where its skin has it", body_error)
	testing.expectf(t, waist_error < 1e-5, "a vertex of the waist is %.7f m from where its skin has it", waist_error)
	testing.expectf(t, hem > 0.1, "the wind blew the hem of the skirt %.3f m", hem)

	drawn, read = fixture_read(f, t, flat)
	if !read {return}
	flat_pose := f.renderer.scene.poses[base.handle_index(base.Handle(slot_of(f, flat).pose))]
	finest := make([dynamic][3]f32, context.temp_allocator)
	finest_indices := make([dynamic]u32, context.temp_allocator)
	primitives := make([dynamic]u32, context.temp_allocator)
	if !testing.expect(t, erender.mesh_level0_primitives(f.renderer, erender.Mesh_Handle(flat_pose.source), &finest, nil, &finest_indices, &primitives)) {return}
	testing.expect(t, f.renderer.scene.meshes[flat_pose.source].level_count > 1, "the flat mesh has no coarser level to be drawn in")
	testing.expectf(t, len(drawn.vertices) == len(finest), "the pose of a cloth with a proxy holds %d vertices, and its finest level %d", len(drawn.vertices), len(finest))
	hem = 0
	for v, i in drawn.vertices {hem = max(hem, v.position.z - drawn.rest[i].z)}
	testing.expectf(t, hem > 0.1, "the wind blew the hem of the flat mesh %.3f m", hem)
	fixture_clean(f, t, problems = 1)
}

// A cape on the back of a runner. It hangs while she stands; at a sprint of 7 m/s with the wind
// at her back, slower than she is, the air she runs through still streams it behind her, and into
// a head wind more so: it never comes forward past the plane of its pins, nor up over them. What
// moves the cloth is where its entity is in the world each substep, and what the air does is
// against the speed of the cloth in the world.
@(test)
gpu_cloth_cape_streams_behind_a_sprint_whatever_the_wind :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	f := new(Fixture); defer free(f)
	defer fixture_destroy(f)
	if !fixture_init(f, t, "cloth-cape") {return}

	// Hanging from y = 1.5 down the back of a runner who faces -Z: it faces +Z.
	vertices := make([dynamic]asset.Vertex, context.temp_allocator)
	indices := make([dynamic]u32, context.temp_allocator)
	sheet_mesh({origin = {-0.3, 1.5, 0}, right = {0.6, 0, 0}, down = {0, -1, 0}, columns = 6, rows = 10}, &vertices, &indices)
	mesh, made := mesh_generated(f, t, vertices[:], indices[:])
	if !made {return}
	cfg := CLOTH_DEFAULT
	cfg.pin_band = 0.02
	e := cloth_entity(f, mesh, cfg)
	wind_set(f, {})

	Cape :: struct {forward, hem_y, hem_z: f32}
	cape :: proc(f: ^Fixture, t: ^testing.T, e: core.Entity) -> (c: Cape, ok: bool) {
		drawn := fixture_read(f, t, e) or_return
		c.forward = max(f32)
		hems: f32
		for v, i in drawn.vertices {
			rest := drawn.rest[i]
			if rest.y > 1.499 {
				if !testing.expect(t, linalg.length(v.position - rest) < 1e-4, "a pinned vertex of the cape left its place on the runner") {return}
				continue
			}
			c.forward = min(c.forward, v.position.z)
			if rest.y < 0.501 {
				c.hem_y += v.position.y
				c.hem_z += v.position.z
				hems += 1
			}
		}
		c.hem_y /= hems
		c.hem_z /= hems
		return c, true
	}

	if !fixture_step(f, t, 30) {return}
	standing, read := cape(f, t, e)
	if !read {return}
	testing.expectf(t, abs(standing.hem_z) < 0.02 && abs(standing.hem_y - 0.5) < 0.03, "standing, the hem of the cape is at y %.3f z %.3f", standing.hem_y, standing.hem_z)

	SPRINT :: f32(7) // m/s along -Z
	place := &f.w.worlds.values[core.row_of(&f.w.worlds, e)]
	Leg :: struct {wind: [3]f32, name: string}
	last: Cape
	for leg in ([3]Leg{{{0, 0, -3}, "a wind of 3 m/s at her back"}, {{0, 0, 5}, "a head wind of 5 m/s"}, {{4, 0, 0}, "a wind of 4 m/s from her side"}}) {
		wind_set(f, leg.wind)
		for frame in 0 ..< 120 {
			place.previous = place.transform
			place.position.z -= SPRINT / 60
			if !fixture_step(f, t) {return}
			if frame < 40 || frame % 10 != 9 {continue}
			if last, read = cape(f, t, e); !read {return}
			if !testing.expectf(t, last.forward > -0.02, "sprinting with %s, the cape is %.3f m in front of its pins", leg.name, -last.forward) {return}
			// Level behind her at most, as a flag in a gale: not standing over its pins.
			if !testing.expectf(t, last.hem_y < 1.75, "sprinting with %s, the hem of the cape is at y %.3f, over its pins at 1.5", leg.name, last.hem_y) {return}
		}
		testing.expectf(t, last.hem_z > 0.25, "sprinting with %s, the hem of the cape trails %.3f m behind", leg.name, last.hem_z)
	}
	fixture_clean(f, t)
}

// Lift stays strictly orthogonal to the airflow: even when lift exceeds drag at an oblique angle,
// wind never pushes the cloth upwind.
@(test)
cloth_gpu_lift_does_not_inject_upwind_energy :: proc(t: ^testing.T) {
	f := new(Fixture); defer free(f)
	defer fixture_destroy(f)
	if !fixture_init(f, t, "cloth-lift") {return}

	vertices := make([dynamic]asset.Vertex, context.temp_allocator)
	indices := make([dynamic]u32, context.temp_allocator)
	sheet_mesh({origin = {-0.3, 1.5, 0}, right = {0.6, 0, 0}, down = {0, -1, 0}, columns = 6, rows = 8}, &vertices, &indices)
	mesh, made := mesh_generated(f, t, vertices[:], indices[:])
	if !made {return}
	cfg := CLOTH_DEFAULT
	cfg.pin_band = 0.02
	cfg.drag = 0.2
	cfg.lift = 2.0
	e := cloth_entity(f, mesh, cfg)
	// Oblique wind blowing toward +Z and +X: hem must drift downwind (+Z), never upwind (-Z).
	wind_set(f, {4, 0, 4})

	if !fixture_step(f, t, 90) {return}
	drawn, read := fixture_read(f, t, e)
	if !read {return}
	hem_z, hems: f32
	for v, i in drawn.vertices {
		if drawn.rest[i].y < 0.501 {
			hem_z += v.position.z
			hems += 1
		}
	}
	hem_z /= hems
	testing.expectf(t, hem_z > 0.05, "oblique wind with lift > drag must blow hem downwind (+Z), got z=%.4f", hem_z)
	fixture_clean(f, t)
}
