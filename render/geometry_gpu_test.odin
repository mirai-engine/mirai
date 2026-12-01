package mirai_render

import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:testing"
import "mirai:asset"
import "mirai:rhi"
import mm "mirai:std/math"

@(private = "file")
GEOMETRY_CAMERA :: Camera{position = {0, 0, 0}, forward = {0, 0, -1}, up = {0, 1, 0}, fov_y = 60, near = 0.05, far = 2000, exposure = UNIT_EXPOSURE}

@(private = "file")
geometry_settings :: proc() -> Settings {
	s := DEFAULT_SETTINGS
	s.taa = false
	return s
}

// A sphere of radius 1 as an asset has it, with its levels.
@(private = "file")
sphere_make :: proc(rings: int, g: ^asset.Mesh_Geometry) -> bool {
	segments := rings * 2
	vertices := make([dynamic]asset.Vertex, context.temp_allocator)
	indices := make([dynamic]u32, context.temp_allocator)
	for i in 0 ..= rings {
		polar := math.PI * f32(i) / f32(rings)
		for j in 0 ..= segments {
			turn := 2 * math.PI * f32(j) / f32(segments)
			n := Vec3{math.sin(polar) * math.cos(turn), math.cos(polar), math.sin(polar) * math.sin(turn)}
			append(&vertices, asset.Vertex{position = n, normal = mm.normal_pack(n), uv = {f32(j) / f32(segments), f32(i) / f32(rings)}, color = 0xffffffff, tangent = mm.tangent_pack({1, 0, 0}, 1)})
		}
	}
	row := u32(segments + 1)
	for i in 0 ..< u32(rings) {
		for j in 0 ..< u32(segments) {
			a := i * row + j
			append(&indices, a, a + 1, a + row, a + 1, a + row + 1, a + row)
		}
	}
	return asset.mesh_chains_make({vertices = vertices[:]}, indices[:], true, g, context.temp_allocator)
}

// Cards of one quad each: most of them close together, over a ball of radius
// 0.2, one of each twenty far from the others, over one of radius 2.
@(private = "file")
cards_make :: proc(count: int, g: ^asset.Mesh_Geometry) -> bool {
	vertices := make([dynamic]asset.Vertex, context.temp_allocator)
	indices := make([dynamic]u32, context.temp_allocator)
	for k in 0 ..< count {
		y := 1 - 2 * (f32(k) + 0.5) / f32(count)
		turn := f32(k) * 2.39996
		n := Vec3{math.sqrt(1 - y * y) * math.cos(turn), y, math.sqrt(1 - y * y) * math.sin(turn)}
		u := linalg.normalize(linalg.cross(n, Vec3{0.31, 0.9, 0.2}))
		v := linalg.cross(n, u)
		radius := f32(2) if k % 20 == 0 else 0.2
		base := u32(len(vertices))
		for c in ([4][2]f32{{-1, -1}, {1, -1}, {1, 1}, {-1, 1}}) {
			append(&vertices, asset.Vertex{position = n * radius + (u * c.x + v * c.y) * 0.05, normal = mm.normal_pack(n), uv = c * 0.5 + 0.5, color = 0xffffffff, tangent = mm.tangent_pack(u, 1)})
		}
		append(&indices, base, base + 1, base + 2, base, base + 2, base + 3)
	}
	return asset.mesh_chains_make({vertices = vertices[:]}, indices[:], true, g, context.temp_allocator)
}

@(private = "file")
placed_at :: proc(position: Vec3, scale: f32 = 1) -> Mat4 {
	return linalg.matrix4_translate_f32(position) * linalg.matrix4_scale_f32(scale)
}

@(private = "file")
frames_drawn :: proc(t: ^testing.T, f: ^Fixture, camera: Camera, count: int) -> ^Stats {
	for _ in 0 ..< count {testing.expect(t, renderer_frame(f.renderer, {camera = camera, time = f32(f.renderer.frame + 1) / 60}), f.renderer.error)}
	rhi.device_wait_idle(f.device)
	return renderer_stats_of_last_frame(f.renderer)
}

// The GPU geometry of a mesh: its coarsest levels at once, whatever its size;
// the finer ones a view asks for, over the frames that follow; those nobody
// asks for go when the memory of the levels is short, the finest first, and
// what it always has never does.
@(test)
gpu_a_mesh_loads_the_levels_the_views_ask_for_and_gives_back_those_nobody_does :: proc(t: ^testing.T) {
	f: Fixture
	settings := geometry_settings()
	settings.geometry_detail, settings.object_size = 1, 0
	if !fixture_init(t, &f, 256, 256, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	g: asset.Mesh_Geometry
	if !testing.expect(t, sphere_make(160, &g) && len(g.chains) == 1, "a mesh of many levels") {return}
	meshes: [2]Mesh_Handle
	for &mesh in meshes {
		added: bool
		mesh, added = mesh_add_geometry(r, g, {0})
		if !testing.expect(t, added, r.error) {return}
	}
	states := r.scene.geometry.chain_states
	of :: proc(r: ^Renderer, mesh: Mesh_Handle) -> Chain_State {return r.scene.geometry.chain_states[r.scene.meshes[mesh].chain_first]}
	coarsest := of(r, meshes[0]).root
	testing.expectf(t, coarsest > 0, "the mesh is larger than what it always has: %d of %d levels, %d chains", coarsest, len(g.levels), len(states))
	scene_given(r, {{object_id = 1, mesh = meshes[0], transform = placed_at({0, 0, -400}), tint = 1}}, nil, {}, {sky = {1, 1, 1}})
	frames_drawn(t, &f, GEOMETRY_CAMERA, 8)
	testing.expectf(t, of(r, meshes[0]).finest == coarsest, "far away nothing past it loads: %v", of(r, meshes[0]))
	// Near, one after the other: the finest of each comes.
	for mesh, i in meshes {
		scene_given(r, {{object_id = 1, mesh = mesh, transform = placed_at({0, 0, -1.6}), tint = 1}}, nil, {}, {sky = {1, 1, 1}})
		stats := frames_drawn(t, &f, GEOMETRY_CAMERA, 160) // a third of a second a level
		testing.expectf(t, of(r, mesh).finest < coarsest && of(r, mesh).finest <= of(r, mesh).wanted, "mesh %d holds what the view asks for: %v", i, of(r, mesh))
		testing.expect(t, !stats.geometry_loading && stats.geometry_held > 0)
	}
	held := r.stats.geometry_held
	// Without memory for both, the one nobody looks at goes back to its coarsest, and the one seen stays.
	settings.geometry_memory = held - held / 4
	testing.expect(t, renderer_apply_settings(r, settings), r.error)
	seen := of(r, meshes[1]).finest
	for distance in ([]f32{1.6, 1.3, 1.1}) {
		scene_given(r, {{object_id = 1, mesh = meshes[1], transform = placed_at({0, 0, -distance}), tint = 1}}, nil, {}, {sky = {1, 1, 1}})
		frames_drawn(t, &f, GEOMETRY_CAMERA, int(GEOMETRY_KEEP) + 20)
	}
	testing.expectf(t, of(r, meshes[1]).finest <= seen && of(r, meshes[0]).finest <= of(r, meshes[0]).root, "%v stays, %v goes", of(r, meshes[1]), of(r, meshes[0]))
	// A mesh that goes takes its levels with it.
	scene_given(r, nil, nil, {}, {})
	for mesh in meshes {testing.expect(t, mesh_remove(r, mesh))}
	frames_drawn(t, &f, GEOMETRY_CAMERA, 2)
	testing.expect_value(t, len(r.scene.geometry.chains.rows) + len(r.scene.geometry.levels.rows), 0)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// What a copy draws falls with its distance to nothing, at the detail of the
// settings, and the pixels of a copy change little from one distance to the
// next: no level comes of a sudden.
@(test)
gpu_the_detail_of_a_copy_falls_with_its_distance_and_never_jumps :: proc(t: ^testing.T) {
	SIZE :: 256
	f: Fixture
	settings := geometry_settings()
	settings.geometry_detail, settings.object_size = 2, 2
	if !fixture_init(t, &f, SIZE, SIZE, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	g: asset.Mesh_Geometry
	if !testing.expect(t, sphere_make(80, &g)) {return}
	mesh, added := mesh_add_geometry(r, g, {0})
	if !testing.expect(t, added, r.error) {return}
	covered :: proc(t: ^testing.T, f: ^Fixture) -> (pixels: int) {
		depths := make([]f32, SIZE * SIZE, context.temp_allocator)
		testing.expect(t, golden_read_texture(f.device, f.renderer.targets.linear_depth, mem.slice_data_cast([]u8, depths)), rhi.device_error(f.device))
		for depth in depths {if depth > 0 {pixels += 1}}
		return
	}
	shown := u32(max(u32))
	distance := f32(2)
	for shown > 0 && distance < 4000 {
		scene_given(r, {{object_id = 1, mesh = mesh, transform = placed_at({0, 0, -distance}), tint = 1}}, nil, {}, {sky = {1, 1, 1}})
		renderer_camera_cut(r)
		camera := GEOMETRY_CAMERA
		camera.far = 10000
		stats := frames_drawn(t, &f, camera, 8)
		testing.expectf(t, stats.triangles_drawn <= shown, "at %.1f m it draws %d triangles, %d nearer", distance, stats.triangles_drawn, shown)
		shown = stats.triangles_drawn
		// The disc of a sphere, in pixels: what the levels draw is never two pixels away from its edge.
		radius := 1 / math.sqrt(distance * distance - 1) * SIZE / 2 / math.tan(f32(30) * mm.RAD_PER_DEG)
		if radius > 4 {
			pixels := f32(covered(t, &f))
			low, high := math.PI * (radius - 2) * (radius - 2), math.PI * (radius + 2) * (radius + 2)
			testing.expectf(t, pixels > low && pixels < high, "at %.1f m a disc of %.1f pixels of radius covers %.0f, from %.0f to %.0f", distance, radius, pixels, low, high)
		}
		distance *= 1.17
	}
	testing.expectf(t, shown == 0 && distance < 600, "gone where it is smaller than the settings say: at %.1f m", distance)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// Cards a mask cuts are judged by the mean of how far they are from those
// that stand for them, not by the farthest: they take a coarser level than the
// same cards whole, and a chain without cards takes the same.
@(test)
gpu_cards_a_mask_cuts_take_the_level_of_the_mean_of_their_error :: proc(t: ^testing.T) {
	f: Fixture
	settings := geometry_settings()
	settings.geometry_detail, settings.object_size = 2, 0
	if !fixture_init(t, &f, 256, 256, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	whole, masked := DEFAULT_MATERIAL, DEFAULT_MATERIAL
	masked.alpha_mode, masked.opacity = .Mask, 1
	materials_set(r, {whole, masked})
	made: [2]asset.Mesh_Geometry
	if !testing.expect(t, cards_make(4000, &made[0]) && sphere_make(60, &made[1])) {return}
	spreads := false
	for l in made[0].levels {spreads ||= l.spread > 0 && l.spread < l.error * 0.7}
	testing.expect(t, spreads, "the levels of the cards say both")
	for g, cards in made {
		mesh, added := mesh_add_geometry(r, g, {0})
		if !testing.expect(t, added, r.error) {return}
		total: [2]u32
		for distance in ([]f32{16, 32, 64, 128}) {
			drawn: [2]u32
			for material, k in ([2]Material_Handle{1, 2}) {
				scene_given(r, {{object_id = 1, mesh = mesh, transform = placed_at({0, 0, -distance}), material = material, tint = 1}}, nil, {}, {sky = {1, 1, 1}})
				drawn[k] = frames_drawn(t, &f, GEOMETRY_CAMERA, 100).triangles_drawn
				total[k] += drawn[k]
			}
			testing.expectf(t, drawn[1] > 0 && drawn[1] <= drawn[0] && (cards == 0 || drawn[1] == drawn[0]), "mesh %d at %v m: %d triangles masked, %d whole", cards, distance, drawn[1], drawn[0])
		}
		testing.expectf(t, (total[1] < total[0]) == (cards == 0), "mesh %d: %d triangles masked, %d whole", cards, total[1], total[0])
	}
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}

// The cull takes copies out by the frustum, by what hides them and by how far
// its batch is drawn, and grows to a view of more copies than its buffers
// hold: the frame after draws them all.
@(test)
gpu_the_cull_draws_the_copies_in_sight_and_grows_to_the_view_that_needs_most :: proc(t: ^testing.T) {
	f: Fixture
	settings := geometry_settings()
	settings.object_size = 0
	if !fixture_init(t, &f, 256, 256, settings) {return}
	defer fixture_destroy(&f)
	r := f.renderer
	corners := [4]Vec3{{-0.5, -0.5, 0}, {0.5, -0.5, 0}, {0.5, 0.5, 0}, {-0.5, 0.5, 0}}
	vertices: [4]Mesh_Vertex
	for c, i in corners {vertices[i] = {position = c, normal = {0, 0, 1}, tangent = {1, 0, 0, 1}, uv = c.xy + 0.5, color = {1, 1, 1}}}
	quad, added := mesh_add(r, vertices[:], {0, 1, 2, 0, 2, 3})
	if !testing.expect(t, added, r.error) {return}
	// A wall, eight quads before it, four behind it and two out of the view.
	instances := make([dynamic]Instance_Desc, context.temp_allocator)
	append(&instances, Instance_Desc{object_id = 1, mesh = quad, transform = placed_at({0, 0, -20}, 60), tint = 1})
	for k in 0 ..< 8 {append(&instances, Instance_Desc{object_id = u64(10 + k), mesh = quad, transform = placed_at({f32(k) - 3.5, 1, -10}, 0.6), tint = 1})}
	for k in 0 ..< 4 {append(&instances, Instance_Desc{object_id = u64(20 + k), mesh = quad, transform = placed_at({f32(k) - 1.5, 0, -30}, 0.6), tint = 1})}
	append(&instances, Instance_Desc{object_id = 30, mesh = quad, transform = placed_at({0, 0, 10}), tint = 1}, Instance_Desc{object_id = 31, mesh = quad, transform = placed_at({100, 0, -10}), tint = 1})
	scene_given(r, instances[:], nil, {}, {sky = {1, 1, 1}})
	// A batch of sixteen in a row away from the eye, half of them past what it is drawn to.
	row: [16]Batch_Instance
	for &b, k in row {b = batch_instance({f32(k) * 0.2 - 1.5, -1, -2 - f32(k)}, 1, {0.1, 0.1, 0.1})}
	batch, problem := batch_set(r, 0, r.world_key, {mesh = quad, tint = 1, cull_distance = 10}, row[:])
	if !testing.expect_value(t, problem, "") {return}
	stats := frames_drawn(t, &f, GEOMETRY_CAMERA, 6)
	testing.expectf(t, stats.copies_drawn >= 9 + 7 && stats.copies_drawn <= 9 + 9 && stats.triangles_drawn == 2 * stats.copies_drawn, "the wall, eight before it and half of the batch: %d copies, %d triangles", stats.copies_drawn, stats.triangles_drawn)
	testing.expectf(t, stats.copies >= stats.copies_drawn + 4, "those behind the wall are in sight of the frustum: %d of %d", stats.copies, stats.copies_drawn)
	testing.expect(t, batch_remove(r, batch))
	// More copies than the buffers start with.
	many := make([]Batch_Instance, int(CULL_COPIES_LEAST) + 5000, context.temp_allocator)
	for &b, k in many {b = batch_instance({f32(k % 300) * 0.06 - 9, f32(k / 300) * 0.06 - 7, -16}, 1, {0.05, 0.05, 0.05})}
	_, problem = batch_set(r, 0, r.world_key, {mesh = quad, tint = 1}, many)
	if !testing.expect_value(t, problem, "") {return}
	scene_given(r, nil, nil, {}, {sky = {1, 1, 1}})
	stats = frames_drawn(t, &f, GEOMETRY_CAMERA, 8)
	testing.expectf(t, int(stats.copies_drawn) == len(many) && r.scene.cull.copies_capacity > CULL_COPIES_LEAST, "%d of %d copies drawn, room for %d", stats.copies_drawn, len(many), r.scene.cull.copies_capacity)
	testing.expectf(t, rhi.device_validation_errors(f.device) == 0, "validation: %s", rhi.device_validation_message(f.device))
}
