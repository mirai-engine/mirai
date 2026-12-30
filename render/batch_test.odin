package mirai_render

import "base:intrinsics"
import "core:math"
import "core:mem"
import "mirai:render/abi"
import "core:math/linalg"
import "core:slice"
import "core:strings"
import "core:testing"
import "mirai:rhi"
import mm "mirai:std/math"

// A unit box centred on the origin.
@(private = "file")
batch_box :: proc(r: ^Renderer) -> Mesh_Handle {
	vertices: [8]Mesh_Vertex
	for &v, i in vertices {
		v.position = {f32(i & 1) - 0.5, f32(i >> 1 & 1) - 0.5, f32(i >> 2 & 1) - 0.5}
		v.normal = linalg.normalize(v.position)
		v.color = {1, 1, 1}
		v.tangent = {1, 0, 0, 1}
	}
	indices := [36]u32{0, 2, 1, 1, 2, 3, 4, 5, 6, 5, 7, 6, 0, 1, 4, 1, 5, 4, 2, 6, 3, 3, 6, 7, 0, 4, 2, 2, 4, 6, 1, 3, 5, 3, 7, 5}
	handle, ok := mesh_add(r, vertices[:], indices[:])
	assert(ok)
	return handle
}

@(private = "file")
batch_row_word :: proc(row: Gpu_Instance, at: int) -> u32 {
	return transmute(u32)row.world[at / 4][at % 4]
}

@(test)
batch_instances_keep_their_rotation_and_scale_within_their_precision :: proc(t: ^testing.T) {
	rotations := [?]mm.Quat{
		1,
		mm.quat_axis_angle({0, 1, 0}, 2.1),
		mm.quat_axis_angle(linalg.normalize(Vec3{1, 2, -3}), -0.7),
		mm.quat_axis_angle({1, 0, 0}, math.PI * 0.5),
	}
	for q in rotations {
		packed := batch_instance({12.5, -3, 1000}, q, {0.8, 1.6, 3.2})
		back, scale := batch_instance_unpack(packed)
		testing.expect(t, mm.quat_angle(q, back) < 0.3 * math.PI / 180, "the rotation comes back within 0.3 degrees")
		testing.expect(t, linalg.length(scale - Vec3{0.8, 1.6, 3.2}) < 2e-3, "each scale comes back as a half float")
		// The rows are the rotation of each axis scaled by its own scale and the position, as batch_placement makes them.
		rows := batch_instance_rows(packed)
		for axis in 0 ..< 3 {
			unit: Vec3
			unit[axis] = scale[axis]
			testing.expect(t, linalg.length(Vec3{rows[0][axis], rows[1][axis], rows[2][axis]} - mm.quat_rotate(back, unit)) < 1e-4)
		}
		testing.expect(t, rows[0].w == 12.5 && rows[1].w == -3 && rows[2].w == 1000)
	}
}

@(test)
a_batch_keeps_its_handle_and_reuses_its_words_and_a_wrong_one_changes_nothing :: proc(t: ^testing.T) {
	r:=new(Renderer);defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	mesh := batch_box(r)
	pool := len(r.scene.indices)
	instances := [3]Batch_Instance{batch_instance({0, 0, 0}, 1, {1, 1, 1}), batch_instance({4, 0, 0}, 1, {1, 2, 1}), batch_instance({8, 0, 0}, 1, {2, 1, 2})}
	handle, error := batch_set(r, 0, 0, {mesh = mesh, tint = 1}, instances[:])
	if !testing.expect_value(t, error, "") {return}
	testing.expect_value(t, len(r.scene.indices), pool + 3 * BATCH_WORDS)
	batches, held := batch_count(r)
	testing.expect(t, batches == 1 && held == 3)
	// Replacing keeps the handle and the words of the pool.
	again, replaced := batch_set(r, handle, 0, {mesh = mesh, tint = 1}, instances[:2])
	testing.expect(t, replaced == "" && again == handle)
	testing.expect_value(t, len(r.scene.indices), pool + 2 * BATCH_WORDS)
	testing.expect_value(t, batch_instance_at(&r.scene, &r.scene.batch.records[0], 0), instances[0])
	// Wrong input says what is wrong and leaves the batch as it was.
	bad_scale := [1]Batch_Instance{batch_instance({0, 0, 0}, 1, {-1, 1, 1})}
	infinite := math.inf_f32(1)
	bad_position := [1]Batch_Instance{batch_instance({infinite, 0, 0}, 1, {1, 1, 1})}
	_, refused := batch_set(r, handle, 0, {mesh = mesh}, bad_scale[:])
	testing.expect(t, refused != "")
	_, refused = batch_set(r, handle, 0, {mesh = mesh}, bad_position[:])
	testing.expect(t, refused != "")
	_, refused = batch_set(r, handle, 0, {mesh = Mesh_Handle(99)}, instances[:])
	testing.expect(t, refused != "")
	_, refused = batch_set(r, handle, 0, {mesh = mesh, cull_distance = -1}, instances[:])
	testing.expect(t, refused != "")
	testing.expect_value(t, r.scene.batch.records[0].count, 2)
	// A removed batch frees its words, and its handle names nothing after.
	testing.expect(t, batch_remove(r, handle))
	testing.expect_value(t, len(r.scene.indices), pool)
	testing.expect(t, !batch_remove(r, handle))
	_, refused = batch_set(r, handle, 0, {mesh = mesh}, instances[:])
	testing.expect(t, refused != "", "a removed handle is refused")
	next, _ := batch_set(r, 0, 0, {mesh = mesh}, instances[:])
	testing.expect(t, next != handle, "the record comes back with another generation")
	// What each instance shows of its own is a word of each, which the row names; a color for each instance, or none.
	colors := [3]u32{batch_color({1, 0.5, 0.25}, 1), batch_color(1, 0), batch_color(0, 0.5)}
	_, refused = batch_set(r, next, 0, {mesh = mesh}, instances[:], colors[:2])
	testing.expect(t, refused != "")
	_, colored := batch_set(r, next, 0, {mesh = mesh, tint = 1}, instances[:], colors[:])
	testing.expect_value(t, colored, "")
	index, _ := batch_index(&r.scene, next)
	record := &r.scene.batch.records[index]
	testing.expect(t, record.colored && r.scene.indices[record.colors] == 0xff4080ff && r.scene.indices[record.colors + 1] == 0x00ffffff)
	batches_build(r)
	testing.expect_value(t, transmute(u32)r.scene.batch.rows[0].world_inv[2].x, record.colors + 1)
	_, _ = batch_set(r, next, 0, {mesh = mesh, tint = 1}, instances[:])
	batches_build(r)
	testing.expect(t, !record.colored && r.scene.batch.rows[0].world_inv[2].x == 0, "set again without them, it has none")
}

// A batch the GPU fills holds its room and its count in the pool, which the
// row of its table names and each view zeroes; its room changes only when
// asked for another, it takes no flag of the rays that see it, and neither
// rays nor the picker meet it.
@(test)
a_batch_the_gpu_fills_holds_its_room_and_its_count :: proc(t: ^testing.T) {
	r:=new(Renderer);defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	mesh := batch_box(r)
	pool := len(r.scene.indices)
	Refused :: struct {desc: Batch_Desc, capacity: u32, low, high: Vec3}
	nan := math.nan_f32()
	refused := [?]Refused{
		{{mesh = mesh, flags = {.Ray_Visible}}, 8, 0, 1},
		{{mesh = mesh, flags = {.Casts_Shadow, .Ray_Visible}}, 8, 0, 1},
		{{mesh = mesh, flags = {.Casts_Shadow, .Rays_Only}}, 8, 0, 1},
		{{mesh = mesh, flags = {.Moving}}, 0, 0, 1},
		{{mesh = mesh, flags = {.Moving}}, BATCH_INDICES_MAX + 1, 0, 1},
		{{mesh = mesh}, 0, 0, 1},
		{{mesh = mesh}, BATCH_INDICES_MAX + 1, 0, 1},
		{{mesh = mesh}, 8, {nan, 0, 0}, 1},
		{{mesh = mesh}, 8, 1, 0},
		{{mesh = Mesh_Handle(99)}, 8, 0, 1},
	}
	for c in refused {
		handle, problem := batch_reserve(r, 0, 7, c.desc, c.capacity, c.low, c.high)
		testing.expectf(t, handle == 0 && problem != "", "%v is refused", c)
	}
	for scale in ([?]f32{0, -1, nan, math.inf_f32(1)}) {
		handle, problem := batch_reserve(r, 0, 7, {mesh = mesh}, 8, 0, 1, scale)
		testing.expectf(t, handle == 0 && problem != "", "a largest scale of %v is refused", scale)
	}
	testing.expect_value(t, len(r.scene.indices), pool)
	handle, problem := batch_reserve(r, 0, 7, {mesh = mesh}, 100, {-10, 0, -10}, {10, 2, 10})
	if !testing.expect_value(t, problem, "") {return}
	testing.expect_value(t, len(r.scene.indices), pool + 100 * BATCH_WORDS + 1)
	index, _ := batch_index(&r.scene, handle)
	record := &r.scene.batch.records[index]
	testing.expect(t, record.filled && record.count == 100 && record.words == u32(pool) + 1)
	// The same room keeps its words; a box elsewhere moves its anchor alone.
	same, kept := batch_reserve(r, handle, 7, {mesh = mesh, tint = 1}, 100, {990, 0, -10}, {1010, 2, 10})
	testing.expect(t, kept == "" && same == handle && len(r.scene.indices) == pool + 100 * BATCH_WORDS + 1 && record.words == u32(pool) + 1)
	testing.expect(t, record.anchor.x > 900 && record.bounds_max.x - record.bounds_min.x == 20)
	r.world_key = 7
	batches_build(r)
	b := &r.scene.batch
	testing.expect(t, len(b.drawn) == 1 && b.slots == 2 * BATCH_GROUP && b.groups.count >= 2, "its room in groups of slots")
	testing.expect_value(t, batch_row_word(b.rows[0], 1), 100)
	testing.expect_value(t, transmute(u32)b.rows[0].world_inv[2].z, record.words)
	testing.expect(t, len(b.counts) == 1 && b.counts[0] == record.words - 1, "each view zeroes its count")
	testing.expect(t, len(b.traced) == 0 && len(b.hw) == 0 && batch_row_word(b.rows[0], 11) == 0, "no ray meets it")
	_, met := batch_ray(r, 7, {1000, 10, 0}, {0, -1, 0}, 100)
	testing.expect(t, !met, "the picker does not know its instances")
	// Reserved again as it is, it changes nothing.
	revision, tables := b.revision, b.tables
	_, again := batch_reserve(r, handle, 7, {mesh = mesh, tint = 1}, 100, {990, 0, -10}, {1010, 2, 10})
	batches_build(r)
	testing.expect(t, again == "" && b.revision == revision && b.tables == tables, "the same room, box and description change nothing")
	// Other room takes other words and gives the old back; a CPU batch in its place has no count.
	old := record.words
	_, grown := batch_reserve(r, handle, 7, {mesh = mesh}, 200, 0, 1)
	testing.expect(t, grown == "" && record.count == 200 && record.words != old)
	freed := false
	for range in r.scene.pool_free[.Index] {freed ||= range.first == old - 1 && range.count >= 100 * BATCH_WORDS + 1}
	testing.expect(t, freed, "the old room is free")
	instances := [1]Batch_Instance{batch_instance({0, 0, 0}, 1, {1, 1, 1})}
	_, set := batch_set(r, handle, 7, {mesh = mesh}, instances[:])
	testing.expect(t, set == "" && !record.filled)
	batches_build(r)
	testing.expect(t, len(b.counts) == 0 && b.rows[0].world_inv[2].z == 0)
	testing.expect(t, batch_remove(r, handle))
	batches_build(r)
	testing.expect_value(t, len(r.scene.indices), pool)
}

// What each flag a batch the GPU fills takes gives it: one that moves holds
// as many words again, where its instances were, which its row names; one
// that casts gives its row a class of the maps of the sun. By either tracer
// it is in no tree, list of the rays nor TLAS, and what comes, goes or changes
// starts no history again.
@(test)
a_batch_the_gpu_fills_moves_and_casts_without_the_rays :: proc(t: ^testing.T) {
	tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracker, context.allocator)
	defer mem.tracking_allocator_destroy(&tracker)
	ROOM :: 100
	WORDS :: ROOM * BATCH_WORDS
	Case :: struct {
		flags: Batch_Flags,
		room:  int, // words of the pool
		moves: bool,
		class: u32, // of its row
	}
	cases := [?]Case{
		{{}, WORDS + 1, false, 0},
		{{.Moving}, 2 * WORDS + 1, true, 0},
		{{.Casts_Shadow}, WORDS + 1, false, RAY_SHADOW_ONLY},
		{{.Casts_Shadow, .Moving}, 2 * WORDS + 1, true, RAY_SHADOW_ONLY},
	}
	for hardware in ([2]bool{false, true}) {
		r := new(Renderer)
		defer free(r)
		r.allocator = mem.tracking_allocator(&tracker)
		scene_init(r)
		defer scene_destroy(r)
		r.hardware_rt = hardware
		s, b := &r.scene, &r.scene.batch
		mesh := batch_box(r)
		initial := [2]int{len(s.indices), len(s.blas_nodes)}
		s.changes, s.occluders = {}, {}
		handle: Batch_Handle
		// Alone, then each in the place of the one before.
		for replaces in ([2]bool{false, true}) {
			for c in cases {
				problem: string
				handle, problem = batch_reserve(r, handle, 0, {mesh = mesh, tint = 1, flags = c.flags}, ROOM, {-10, 0, -10}, {10, 2, 10})
				if !testing.expect_value(t, problem, "") {return}
				batches_build(r)
				batches_trees_build(r)
				batches_build(r)
				record := &b.records[0]
				row := b.rows[0]
				free := 0
				for range in s.pool_free[.Index] {free += int(range.count)}
				held := len(s.indices) - free - initial[0] - int(b.groups.count)
				testing.expectf(t, held == c.room, "%v holds %d words, not %d", c.flags, held, c.room)
				previous := record.words + WORDS if c.moves else 0
				testing.expectf(t, batch_previous(record) == previous && batch_row_word(row, 8) == previous, "%v: its row names where its instances were at %d, not %d", c.flags, batch_row_word(row, 8), previous)
				testing.expectf(t, batch_row_word(row, 11) == c.class, "%v: class %d", c.flags, batch_row_word(row, 11))
				testing.expectf(t, record.classes == 0 && record.tree_nodes == 0 && len(b.traced) == 0 && len(b.hw) == 0 && b.hw_count == 0 && b.reserved_rays == 0,
					"%v, hardware %v: no ray meets it", c.flags, hardware)
				testing.expectf(t, len(s.blas_nodes) == initial[1] && s.tlas_nodes[0].bounds_min.x > s.tlas_nodes[0].bounds_max.x, "%v: neither a tree nor the TLAS holds it", c.flags)
				testing.expect_value(t, len(b.counts), 1)
				// The same again, its box moved, keeps its words.
				words, revision := record.words, b.revision
				_, problem = batch_reserve(r, handle, 0, {mesh = mesh, tint = 1, flags = c.flags}, ROOM, {-10, 0, -10}, {10, 2, 10})
				testing.expectf(t, problem == "" && b.revision == revision, "%v: as it is, nothing changes", c.flags)
				_, problem = batch_reserve(r, handle, 0, {mesh = mesh, tint = 1, flags = c.flags}, ROOM, {990, 0, -10}, {1010, 2, 10})
				testing.expectf(t, problem == "" && record.words == words && batch_previous(record) == previous, "%v: its box alone takes no memory", c.flags)
				if !replaces {
					testing.expect(t, batch_remove(r, handle))
					handle = 0
				}
				testing.expectf(t, s.changes == {} && s.occluders == {}, "%v: the light around it keeps its history", c.flags)
			}
		}
		testing.expect(t, batch_remove(r, handle))
		batches_build(r)
		testing.expect_value(t, [2]int{len(s.indices), len(s.blas_nodes)}, initial)
		// The CPU says where its instances are, not where they were.
		instances := [1]Batch_Instance{batch_instance({0, 0, 0}, 1, 1)}
		_, refused := batch_set(r, 0, 0, {mesh = mesh, flags = {.Moving}}, instances[:])
		testing.expect(t, refused != "")
		_, refused = batch_stage(r, 0, {mesh = mesh, flags = {.Moving}}, instances[:])
		testing.expect(t, refused != "" && len(s.indices) == initial[0])
	}
	testing.expect_value(t, len(tracker.bad_free_array), 0)
}

// What the levels of the sun leave out by how narrow it is (batch_widest of
// scene.slang) is an instance, not the box of the world the batch stays in: a
// batch the GPU fills is as wide as one the CPU gives of the same largest
// instance, by its largest scale or its basis, however large its box; that
// scale alone changes its row without taking memory.
@(test)
a_batch_the_gpu_fills_is_as_wide_as_its_largest_instance :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	b := &r.scene.batch
	mesh := batch_box(r)
	turned := mm.quat_to_mat3(mm.quat_axis_angle({0, 1, 0}, 0.5))
	Case :: struct {
		half:  f32, // of the box of the world it stays in, metres
		basis: matrix[3, 3]f32,
		scale: f32, // the largest its stage writes
		wide:  f32, // times the diagonal of the mesh
	}
	cases := [?]Case{
		{1, {}, 1, 1},
		{250, {}, 1, 1},
		{250, {}, 2.5, 2.5},
		{250, {}, 0.25, 0.25},
		{5000, {}, 2.5, 2.5},
		{250, turned * 3, 1, 3},
	}
	filled, given: Batch_Handle
	problem: string
	for c in cases {
		desc := Batch_Desc{mesh = mesh, tint = 1, flags = {.Casts_Shadow}, basis = c.basis}
		words := b.records[0].words if filled != 0 else 0
		filled, problem = batch_reserve(r, filled, 0, desc, 100, -c.half, c.half, c.scale)
		if !testing.expect_value(t, problem, "") {return}
		testing.expectf(t, words == 0 || b.records[0].words == words, "%v: it takes no memory", c)
		instances := [2]Batch_Instance{batch_instance(-c.half, 1, c.scale), batch_instance(c.half, 1, 0.5 * c.scale)}
		given, problem = batch_set(r, given, 0, desc, instances[:])
		if !testing.expect_value(t, problem, "") {return}
		batches_build(r)
		revision := b.revision
		_, problem = batch_reserve(r, filled, 0, desc, 100, -c.half, c.half, c.scale)
		testing.expectf(t, problem == "" && b.revision == revision, "%v: as it is, nothing changes", c)
		wide, as_given := b.rows[b.records[0].drawn].world_inv[2].w, b.rows[b.records[1].drawn].world_inv[2].w
		expected := c.wide * linalg.length(Vec3{1, 1, 1})
		testing.expectf(t, abs(wide - expected) < 1e-3 && abs(as_given - expected) < 1e-3, "%v: %v metres wide, %v from the CPU, not %v", c, wide, as_given, expected)
	}
}

// With the memory ending at each request in turn, a room for what moves is
// refused, says so and leaves what the renderer had: no words, no record, and
// the batch it would replace.
@(test)
a_batch_the_gpu_fills_without_memory_is_refused_and_leaves_what_there_was :: proc(t: ^testing.T) {
	for replaces in ([2]bool{false, true}) {
		limit := Memory_Limit{owner = context.allocator, remaining = max(int)}
		r := new(Renderer)
		defer free(r)
		r.allocator = {memory_limit_proc, &limit}
		scene_init(r)
		defer scene_destroy(r)
		s, b := &r.scene, &r.scene.batch
		mesh := batch_box(r)
		handle: Batch_Handle
		problem: string
		if replaces {
			handle, problem = batch_reserve(r, 0, 0, {mesh = mesh}, 8, 0, 1)
			if !testing.expect_value(t, problem, "") {return}
			batches_build(r)
		}
		held := [4]int{len(s.indices), len(b.records), len(b.free), len(b.queue)}
		record := b.records[0] if replaces else {}
		refused := 0
		for served in 0 ..< 16 {
			limit.remaining = served
			made: Batch_Handle
			made, problem = batch_reserve(r, handle, 0, {mesh = mesh, flags = {.Moving, .Casts_Shadow}}, 50_000, 0, 1)
			limit.remaining = max(int)
			if problem == "" {
				testing.expect(t, batch_remove(r, made))
				break
			}
			refused += 1
			testing.expectf(t, made == handle && strings.contains(problem, "out of memory"), "%d requests served: %s", served, problem)
			testing.expectf(t, held == [4]int{len(s.indices), len(b.records), len(b.free), len(b.queue)}, "%d requests served leave what there was", served)
			testing.expectf(t, !replaces || b.records[0] == record, "%d requests served leave the batch it would replace", served)
		}
		testing.expectf(t, problem == "" && refused > 0, "refused %d times, then: %s", refused, problem)
	}
}

@(test)
the_tables_of_the_batches_drawn_follow_the_world_shown_and_the_instances :: proc(t: ^testing.T) {
	r:=new(Renderer);defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	mesh := batch_box(r)
	many := make([]Batch_Instance, 70)
	defer delete(many)
	for &b, i in many {b = batch_instance({f32(i) * 2, 0, 0}, 1, {1, 1, 1})}
	shown, _ := batch_set(r, 0, 7, {mesh = mesh, cull_distance = 50, fade_distance = 40}, many[:])
	_, _ = batch_set(r, 0, 8, {mesh = mesh}, many[:3])
	traced, _ := batch_set(r, 0, 7, {mesh = mesh, flags = {.Casts_Shadow, .Ray_Visible}}, many[:3])
	r.world_key = 7
	batches_build(r)
	b := &r.scene.batch
	testing.expect_value(t, len(b.drawn), 2)
	// Two groups of 64 slots for 70 instances, then one for 3.
	testing.expect_value(t, b.slots, 3 * BATCH_GROUP)
	testing.expect(t, b.groups.count >= 3, "a word for each group, with room to grow")
	testing.expect(t, r.scene.indices[b.groups.first] == 0 && r.scene.indices[b.groups.first + 1] == 0 && r.scene.indices[b.groups.first + 2] == 1)

	first := b.rows[0]
	testing.expect_value(t, batch_row_word(first, 1), 70)
	testing.expect_value(t, batch_row_word(first, 2), 0)
	testing.expect(t, first.world[1].y == 40 && first.world[1].z == 50, "fade and cull distances")
	testing.expect_value(t, batch_row_word(first, 11), 0)
	second := b.rows[1]
	testing.expect_value(t, batch_row_word(second, 2), 2 * BATCH_GROUP)
	testing.expect_value(t, batch_row_word(second, 11), RAY_SMALL) // unit boxes: within SMALL_INSTANCE_REACH

	// Rays meet the second one: an item of the software TLAS, whose reference
	// past the instances names it, and its instances in a native TLAS.
	testing.expect_value(t, len(b.traced), 1)
	testing.expect_value(t, len(b.hw), 0)
	found := false
	for ref in r.scene.tlas_refs {found ||= ref == 1}
	testing.expect(t, found, "the reference of the traced batch is its index past the instances")
	testing.expect(t, r.scene.batch.records[2].tree_nodes > 0, "a traced batch has the tree of its instances")
	// Instances of the scene move the rows and the visible lists after them.
	instance := Instance_Desc{object_id = 1, mesh = mesh, transform = 1, tint = 1}
	scene_given(r, {instance}, nil, {}, {})
	batches_build(r)

	// Traced by hardware, the native TLAS takes their instances after the one
	// of the scene, with the custom indices of their slots (tlas_batches.comp).
	r.hardware_rt = true
	b.built = false
	batches_build(r)
	testing.expect_value(t, b.hw_count, 3)
	testing.expect(t, len(b.hw) == 1 && b.hw[0].slot == 2 * BATCH_GROUP && b.hw[0].mask == RAY_SMALL)
	r.hardware_rt = false
	found = false
	for ref in r.scene.tlas_refs {found ||= ref == 2}
	testing.expect(t, found)
	// Another world draws its own.
	r.world_key = 8
	batches_build(r)
	testing.expect_value(t, len(b.drawn), 1)
	testing.expect_value(t, b.slots, BATCH_GROUP)
	testing.expect_value(t, b.hw_count, 0)
	// A removed mesh takes its batches out of the tables.
	r.world_key = 7
	testing.expect(t, mesh_remove(r, mesh))
	batches_build(r)
	testing.expect_value(t, len(b.drawn), 0)
	testing.expect(t, batch_remove(r, shown) && batch_remove(r, traced))
}

// Setting, growing, taking out or adding one batch among many writes its own
// row and group words, and the row that takes the place of one that goes:
// as many whatever the number of batches, once the group table has grown
// (by half again what it holds, so it moves rarely). The tables stay what writing every
// row again gives: each row names its batch, each word of a group the row
// of its batch, and the lists rays read and the box of all hold what a look
// at every row finds.
@(test)
one_batch_among_many_writes_its_own_rows_alone :: proc(t: ^testing.T) {
	Change :: enum {Set, Grow, Remove, Add}
	for n in ([]int{16, 256, 2048}) {
		r := new(Renderer)
		defer free(r)
		r.allocator = context.allocator
		scene_init(r)
		defer scene_destroy(r)
		mesh := batch_box(r)
		r.hardware_rt, r.scene.tlas_off = true, true
		instances: [BATCH_GROUP + 6]Batch_Instance
		for &b, i in instances {b = batch_instance({f32(i) * 2, 0, 0}, 1, {1, 1, 1})}
		handles := make([]Batch_Handle, n)
		defer delete(handles)
		placed := make([]Batch_Instance, n)
		defer delete(placed)
		desc :: proc(mesh: Mesh_Handle, i: int) -> Batch_Desc {
			return {mesh = mesh, object_id = u64(i), flags = {.Casts_Shadow} if i % 2 == 0 else {}, vertex = {1, 0, 0, 0} if i % 5 == 0 else {}}
		}
		for &h, i in handles {
			placed[i] = batch_instance({f32(i % 64) * 3, f32(i % 7), f32(i / 64) * 3}, 1, {1, 1, 1})
			h, _ = batch_set(r, 0, 0, desc(mesh, i), {placed[i]})
		}
		batches_build(r)
		s := &r.scene
		b := &s.batch
		for round in 0 ..< 2 {
			target := n / 2 + round * 4
			for change in Change {
				clear(&b.dirty)
				clear(&s.pool_dirty[.Index])
				switch change {
				case .Set:    _, _ = batch_set(r, handles[target], 0, {mesh = mesh, tint = 0.5}, {placed[target]})
				case .Grow:   _, _ = batch_set(r, handles[target], 0, {mesh = mesh, flags = {.Ray_Visible}}, instances[:])
				case .Remove: testing.expect(t, batch_remove(r, handles[target + 1]))
				case .Add:    _, _ = batch_set(r, 0, 0, {mesh = mesh, flags = {.Casts_Shadow}}, instances[:2])
				}
				batches_build(r)
				rows, words := 0, 0
				for range in b.dirty {rows += int(range.count)}
				for range in s.pool_dirty[.Index] {
					low, high := max(range.first, b.groups.first), min(range.first + range.count, b.groups.first + b.groups.count)
					if low < high {words += int(high - low)}
				}
				testing.expectf(t, round == 0 || rows <= 2 && words <= 3, "%d batches, %v: %d rows and %d words of groups written", n, change, rows, words)
				low, high := Vec3{1e30, 1e30, 1e30}, Vec3{-1e30, -1e30, -1e30}
				rays, rayed, hooked := 0, 0, false
				for index, k in b.drawn {
					record := &b.records[index]
					testing.expect(t, record.drawn == i32(k) && transmute(u32)b.rows[k].world[0].z == record.slot)
					for g in 0 ..< record.groups {testing.expect(t, s.indices[b.groups.first + record.slot / BATCH_GROUP + g] == u32(k))}
					low, high = linalg.min(low, b.boxes[k].min), linalg.max(high, b.boxes[k].max)
					hooked ||= record.desc.vertex != {}
					if record.classes == 0 {continue}
					rays += 1
					rayed += int(record.count)
					at := record.listed[.Hw]
					testing.expect(t, at > 0 && b.hw[at - 1].record == index && b.hw[at - 1].slot == record.slot && b.hw[at - 1].count == record.count)
				}
				testing.expectf(t, len(b.hw) == rays && b.hw_count == rayed && b.hooked == hooked, "%d batches, %v: the list of the native TLAS", n, change)
				testing.expectf(t, b.bounds_min == low && b.bounds_max == high, "%d batches, %v: the box of all", n, change)
			}
		}
		testing.expect_value(t, len(b.drawn), n)
	}
}

@(test)
batches_rays_meet_change_the_light_and_others_do_not :: proc(t: ^testing.T) {
	r:=new(Renderer);defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	mesh := batch_box(r)
	instances := [2]Batch_Instance{batch_instance({0, 0, 0}, 1, {1, 1, 1}), batch_instance({30, 0, 0}, 1, {1, 1, 1})}
	r.scene.changes = {}
	raster, _ := batch_set(r, 0, 0, {mesh = mesh}, instances[:])
	testing.expect(t, r.scene.changes.count == 0 && !r.scene.changes.all, "what no ray meets changes no light")
	shadow, _ := batch_set(r, 0, 0, {mesh = mesh, flags = {.Casts_Shadow}}, instances[:])
	testing.expect_value(t, r.scene.changes.count, 1)
	sphere := r.scene.changes.spheres[0]
	testing.expect(t, abs(sphere.x - 15) < 1e-3 && sphere.w > 15, "around the box of its instances")
	// Of another world: the light of the world shown stays.
	r.scene.changes = {}
	_, _ = batch_set(r, 0, 5, {mesh = mesh, flags = {.Ray_Visible}}, instances[:])
	testing.expect_value(t, r.scene.changes.count, 0)
	// Taking it out changes the light where it was.
	testing.expect(t, batch_remove(r, shadow))
	testing.expect_value(t, r.scene.changes.count, 1)
	testing.expect(t, batch_remove(r, raster))
	testing.expect_value(t, r.scene.changes.count, 1)
}

// A batch the rays of the probes do not meet (every instance small) changes
// none of what they keep when it is set or edited, but still the shadows of
// the views; a larger one changes both.
@(test)
editing_a_small_batch_leaves_the_probes_and_moves_shadows :: proc(t: ^testing.T) {
	Case :: struct {
		name:   string,
		scale:  Vec3,
		probes: bool,
	}
	cases := [?]Case{{"small", {1, 1, 1}, false}, {"large", {3, 3, 3}, true}}
	for c in cases {
		r := new(Renderer)
		defer free(r)
		r.allocator = context.allocator
		scene_init(r)
		defer scene_destroy(r)
		mesh := batch_box(r)
		desc := Batch_Desc{mesh = mesh, flags = {.Casts_Shadow, .Ray_Visible}}
		instances := [2]Batch_Instance{batch_instance({0, 0, 0}, 1, c.scale), batch_instance({10, 0, 0}, 1, c.scale)}
		handle, error := batch_set(r, 0, 0, desc, instances[:])
		if !testing.expect_value(t, error, "") {return}
		r.scene.changes, r.scene.occluders, r.probe_hits.listed_count = {}, {}, 0
		edited := [2]Batch_Instance{instances[0], batch_instance({11, 0, 0}, 1, c.scale)}
		again, refused := batch_set(r, handle, 0, desc, edited[:])
		testing.expect(t, refused == "" && again == handle)
		testing.expectf(t, (r.scene.changes.count > 0) == c.probes, "%s: light changes %d", c.name, r.scene.changes.count)
		testing.expectf(t, r.scene.occluders.count > 0, "%s: the shadows see it change", c.name)
		probe_changes_list(r, &r.scene.changes, &r.scene.occluders, 1)
		testing.expectf(t, (r.probe_hits.listed_count > 0) == c.probes, "%s: probe changes %d", c.name, r.probe_hits.listed_count)
		testing.expect(t, batch_remove(r, handle))
	}
}

// A batch set to what it holds already, its description, instances and
// colors, changes nothing: no light, no shadow, no table, no revision. Any
// difference sets it again.
@(test)
a_batch_set_to_what_it_holds_changes_nothing :: proc(t: ^testing.T) {
	r:=new(Renderer);defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	mesh := batch_box(r)
	instances := [2]Batch_Instance{batch_instance({0, 0, 0}, 1, {1, 1, 1}), batch_instance({30, 0, 0}, 1, {1, 1, 1})}
	moved := [2]Batch_Instance{instances[0], batch_instance({31, 0, 0}, 1, {1, 1, 1})}
	colors := [2]u32{batch_color({1, 0.5, 0.25}, 1), BATCH_COLOR_PLAIN}
	desc := Batch_Desc{mesh = mesh, flags = {.Casts_Shadow, .Ray_Visible}, fade_distance = 40, cull_distance = 60}
	faded := desc
	faded.cull_distance = 70
	Set :: struct {desc: Batch_Desc, instances: []Batch_Instance, colors: []u32, changes: bool}
	cases := [?]Set{
		{desc, instances[:], colors[:], false},
		{faded, instances[:], colors[:], true},
		{desc, moved[:], colors[:], true},
		{desc, instances[:], nil, true},
		{desc, instances[:1], colors[:1], true},
	}
	for c, i in cases {
		handle, error := batch_set(r, 0, 0, desc, instances[:], colors[:])
		if !testing.expect_value(t, error, "") {return}
		batches_build(r)
		r.scene.changes = {}
		revision, tables := r.scene.batch.revision, r.scene.batch.tables
		again, refused := batch_set(r, handle, 0, c.desc, c.instances, c.colors)
		testing.expect(t, refused == "" && again == handle)
		batches_build(r)
		changed := r.scene.changes.count > 0 || r.scene.batch.revision != revision || r.scene.batch.tables != tables
		testing.expectf(t, changed == c.changes, "case %d: changed %v", i, changed)
		testing.expect(t, batch_remove(r, handle))
	}
}

@(test)
meshes_clear_forgets_every_batch_and_says_so :: proc(t: ^testing.T) {
	r:=new(Renderer);defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	mesh := batch_box(r)
	instances := [1]Batch_Instance{batch_instance({0, 0, 0}, 1, {1, 1, 1})}
	handle, _ := batch_set(r, 0, 0, {mesh = mesh}, instances[:])
	epoch := batches_epoch(r)
	meshes_clear(r)
	testing.expect(t, batches_epoch(r) != epoch)
	testing.expect(t, !batch_remove(r, handle))
	batches, _ := batch_count(r)
	testing.expect_value(t, batches, 0)
}

@(test)
the_tree_of_a_traced_batch_is_built_for_rays_traced_by_software_alone :: proc(t: ^testing.T) {
	r:=new(Renderer);defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	mesh := batch_box(r)
	instances := make([]Batch_Instance, 37)
	defer delete(instances)
	for &b, i in instances {b = batch_instance({f32(i % 6) * 3, 0, f32(i / 6) * 3}, 1, {1, 1, 1})}
	r.hardware_rt = true
	handle, _ := batch_set(r, 0, 0, {mesh = mesh, flags = {.Casts_Shadow}}, instances[:])
	record := &r.scene.batch.records[0]
	testing.expect_value(t, record.tree_nodes, 0)
	r.hardware_rt = false
	batches_trees_build(r)
	if !testing.expect(t, record.tree_nodes > 0) {return}
	// Its leaves name every instance once, and their boxes hold them.
	seen := make([]bool, len(instances))
	defer delete(seen)
	for node in r.scene.blas_nodes[record.tree:][:record.tree_nodes] {
		if node.count == 0 {continue}
		for local in r.scene.indices[record.order + node.left_first:][:node.count] {
			testing.expect(t, !seen[local])
			seen[local] = true
			p := instances[local].position
			testing.expect(t, p.x >= node.bounds_min.x && p.x <= node.bounds_max.x && p.z >= node.bounds_min.z && p.z <= node.bounds_max.z)
		}
	}
	for s in seen {testing.expect(t, s)}
	// Moving an instance of the scene refits the software TLAS over the box of the batch too.
	scene_given(r, {{object_id = 1, mesh = mesh, transform = 1, tint = 1}}, nil, {}, {})
	batches_build(r)
	moved := linalg.matrix4_translate_f32({0, 50, 0})
	testing.expect(t, scene_move(r, {0}, {moved}))
	root := r.scene.tlas_nodes[0]
	testing.expect(t, root.bounds_max.y >= 50.4 && root.bounds_min.x <= -0.5 && root.bounds_max.z >= 18, "the root holds the moved instance and the batch")
	// The instances of the scene, the batches rays meet or both down to none
	// and back, a frame each: the tree holds what there is, and is refit over it.
	holds :: proc(r: ^Renderer) -> bool {
		s := &r.scene
		if len(s.instances) + len(s.batch.traced) == 0 {return s.tlas_nodes[0].bounds_min.x > s.tlas_nodes[0].bounds_max.x}
		seen := 0
		for ref in s.tlas_refs {
			index := int(ref)
			if index >= len(s.instances) && !slice.contains(s.batch.traced[:], u32(index - len(s.instances))) {return false}
			seen += 1
		}
		return seen == len(s.instances) + len(s.batch.traced)
	}
	cases := [?]struct {
		name:               string,
		instances, batches: bool, // which go to none
	}{{"instances to none and back with batches that trace", true, false}, {"batches to none and back with instances", false, true}, {"both to none and back", true, true}}
	for c in cases {
		if c.instances {testing.expect(t, scene_given(r, nil, nil, {}, {}))}
		if c.batches {testing.expect(t, batch_remove(r, handle))}
		batches_build(r)
		testing.expectf(t, holds(r), "%s: the tree holds what there is with none", c.name)
		if c.instances {testing.expect(t, scene_given(r, {{object_id = 1, mesh = mesh, transform = 1, tint = 1}}, nil, {}, {}))}
		if c.batches {handle, _ = batch_set(r, 0, 0, {mesh = mesh, flags = {.Casts_Shadow}}, instances[:])}
		batches_build(r)
		testing.expect(t, scene_move(r, {0}, {linalg.matrix4_translate_f32({0, 60, 0})}))
		root = r.scene.tlas_nodes[0]
		testing.expectf(t, holds(r) && len(r.scene.batch.traced) == 1, "%s: the tree holds what came back", c.name)
		testing.expectf(t, root.bounds_max.y >= 60.4 && root.bounds_max.z >= 18, "%s: the root holds the moved instance and the batch", c.name)
	}
	testing.expect(t, batch_remove(r, handle))
}

@(test)
a_move_after_batch_removal_keeps_only_the_remaining_boxes_in_the_tree :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	mesh := batch_box(r)
	instance := Instance_Desc{object_id = 1, mesh = mesh, transform = 1, tint = 1}
	testing.expect(t, scene_given(r, {instance}, nil, {}, {}))
	items := [1]Batch_Instance{batch_instance({10, 0, 0}, 1, {1, 1, 1})}
	raster, _ := batch_set(r, 0, 0, {mesh = mesh}, items[:])
	traced, _ := batch_set(r, 0, 0, {mesh = mesh, flags = {.Ray_Visible}}, items[:])
	batches_build(r)
	s := &r.scene
	testing.expect(t, slice.contains(s.tlas_refs[:], u32(2)))

	// The traced row first takes the raster row's place, then leaves the table altogether.
	for handle, i in ([2]Batch_Handle{raster, traced}) {
		testing.expect(t, batch_remove(r, handle))
		y := f32(i + 1)
		testing.expect(t, scene_move(r, {0}, {linalg.matrix4_translate_f32({0, y, 0})}))
		batches_build(r)
		tlas_settle(s)
		testing.expect_value(t, len(s.tlas_refs), 2 - i)
		root := s.tlas_nodes[0]
		testing.expect_value(t, root.bounds_max.y, y + 0.5)
		testing.expect_value(t, root.bounds_max.x, f32(10.5 if i == 0 else 0.5))
	}
}

@(test)
a_batch_says_what_it_is_and_its_revision_moves_when_it_is_set_again :: proc(t: ^testing.T) {
	r:=new(Renderer);defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	mesh := batch_box(r)
	instances := [2]Batch_Instance{batch_instance({0, 0, 0}, 1, {1, 1, 1}), batch_instance({3, 0, 0}, 1, {1, 1, 1})}
	handle, _ := batch_set(r, 0, 0, {mesh = mesh, object_id = 42}, instances[:])
	revision := batches_revision(r)
	info, ok := batch_info(r, 0)
	testing.expect(t, ok && info.handle == handle && info.desc.object_id == 42 && info.count == 2)
	batch_set(r, handle, 0, {mesh = mesh, object_id = 43}, instances[:])
	testing.expect(t, batches_revision(r) > revision)
	testing.expect(t, batch_remove(r, handle))
	_, ok = batch_info(r, 0)
	testing.expect(t, !ok)
}

@(test)
a_ray_finds_the_instance_of_a_batch_it_meets_first :: proc(t: ^testing.T) {
	r:=new(Renderer);defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	mesh := batch_box(r)
	instances := [3]Batch_Instance{batch_instance({0, 0, 0}, 1, {1, 1, 1}), batch_instance({4, 0, 0}, 1, {1, 3, 1}), batch_instance({8, 0, 0}, 1, {2, 1, 2})}
	handle, _ := batch_set(r, 0, 5, {mesh = mesh, object_id = 9}, instances[:])
	other, _ := batch_set(r, 0, 6, {mesh = mesh}, instances[:])
	hit, found := batch_ray(r, 5, {4, 10, 0}, {0, -1, 0}, 100)
	testing.expect(t, found && hit.handle == handle && hit.instance == 1 && hit.object_id == 9)
	testing.expect(t, abs(hit.distance - 8.5) < 1e-3, "the top of the instance one and a half metres up")
	testing.expect(t, linalg.length(hit.normal - Vec3{0, 1, 0}) < 1e-3)
	// Along x the nearest one is met first; past max_distance or in another world, none.
	hit, found = batch_ray(r, 5, {-10, 0, 0}, {1, 0, 0}, 100)
	testing.expect(t, found && hit.instance == 0 && abs(hit.distance - 9.5) < 1e-3)
	_, found = batch_ray(r, 5, {-10, 0, 0}, {1, 0, 0}, 5)
	testing.expect(t, !found)
	_, found = batch_ray(r, 7, {-10, 0, 0}, {1, 0, 0}, 100)
	testing.expect(t, !found)
	_, found = batch_ray(r, 5, {2, 10, 0}, {0, -1, 0}, 100)
	testing.expect(t, !found, "between instances")
	_ = other
}

// An instance a game scales to 0 to hide it, on one axis or all, hides alone:
// its batch keeps every other one and its index, the pool keeps it as a
// point and no ray meets it. A scale that is not finite or is negative still
// refuses the batch, leaving what it had.
@(test)
an_instance_of_a_scale_of_zero_hides_alone :: proc(t: ^testing.T) {
	r:=new(Renderer);defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	mesh := batch_box(r)
	instances := [3]Batch_Instance{batch_instance({0, 0, 0}, 1, {1, 1, 1}), batch_instance({4, 0, 0}, 1, {0, 0, 0}), batch_instance({8, 0, 0}, 1, {2, 1, 2})}
	colors := [3]u32{BATCH_COLOR_PLAIN, BATCH_COLOR_PLAIN, batch_color({1, 0, 0}, 0)}
	handle, error := batch_set(r, 0, 5, {mesh = mesh}, instances[:], colors[:])
	testing.expect_value(t, error, "")
	info, _ := batch_info(r, 0)
	testing.expect_value(t, info.count, 3)
	record := &r.scene.batch.records[0]
	_, scale := batch_instance_unpack(batch_instance_at(&r.scene, record, 1))
	testing.expect(t, scale == {} && batch_instance_hidden(batch_instance_at(&r.scene, record, 1)), "the pool keeps it as a point")
	_, found := batch_ray(r, 5, {4, 10, 0}, {0, -1, 0}, 100)
	testing.expect(t, !found, "no ray meets the hidden one")
	hit, met := batch_ray(r, 5, {8, 10, 0}, {0, -1, 0}, 100)
	testing.expect(t, met && hit.instance == 2, "the one after it keeps its index")
	revision := batches_revision(r)
	again, _ := batch_set(r, handle, 5, {mesh = mesh}, instances[:], colors[:])
	testing.expect(t, again == handle && batches_revision(r) == revision, "given again it holds the same and changes nothing")

	// One axis of 0 hides it whole, -0 too; the others are refused.
	cases := [?]struct {scale: [3]u16, hidden, refused: bool}{
		{{mm.half_pack(1), 0, mm.half_pack(1)}, true, false},
		{{0x8000, mm.half_pack(1), mm.half_pack(1)}, true, false},
		{{0x7e00, 0, mm.half_pack(1)}, false, true},  // NaN beside a 0
		{{0x7c00, mm.half_pack(1), mm.half_pack(1)}, false, true}, // infinite
		{{mm.half_pack(-1), mm.half_pack(1), mm.half_pack(1)}, false, true},
	}
	for c, i in cases {
		given := instances
		given[1].scale = {c.scale[0], c.scale[1], c.scale[2], 0}
		revision = batches_revision(r)
		_, problem := batch_set(r, handle, 5, {mesh = mesh}, given[:], colors[:])
		testing.expectf(t, (problem != "") == c.refused, "case %d: %s", i, problem)
		if c.refused {
			testing.expectf(t, batches_revision(r) == revision && r.scene.batch.records[0].count == 3, "case %d leaves what it had", i)
			continue
		}
		_, stored := batch_instance_unpack(batch_instance_at(&r.scene, &r.scene.batch.records[0], 1))
		testing.expectf(t, stored == {} && r.scene.batch.records[0].count == 3, "case %d is kept as a point", i)
	}
}

// A hidden instance neither moves the anchor of its batch nor stretches its
// box, which hold those shown: a pooled batch whose hidden instances wait at
// the origin keeps its box and its precision where it draws. A batch whose
// every instance is hidden keeps one around their points; one with a basis
// draws them all, the hidden scale aside.
@(test)
hidden_instances_leave_the_anchor_and_the_box_of_their_batch :: proc(t: ^testing.T) {
	r := new(Renderer); defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	mesh := batch_box(r)
	hidden :: proc(position: Vec3) -> Batch_Instance {return batch_instance(position, 1, {})}
	shown :: proc(position: Vec3) -> Batch_Instance {return batch_instance(position, 1, {1, 1, 1})}
	turned := matrix[3, 3]f32{1, 0, 0, 0, 1, 0, 0, 0, 1}
	cases := []struct {basis: matrix[3, 3]f32, instances: []Batch_Instance, low, high: Vec3}{
		{{}, {hidden({}), shown({500, 0, 0}), shown({504, 0, 0})}, {499.5, -0.5, -0.5}, {504.5, 0.5, 0.5}},
		{{}, {shown({500, 0, 0}), hidden({}), hidden({-40, 8, 0})}, {499.5, -0.5, -0.5}, {500.5, 0.5, 0.5}},
		{{}, {hidden({}), hidden({500, 0, 0})}, {0, 0, 0}, {500, 0, 0}},
		{turned, {hidden({}), shown({500, 0, 0})}, {-0.5, -0.5, -0.5}, {500.5, 0.5, 0.5}},
	}
	for c, i in cases {
		handle, problem := batch_set(r, 0, 0, {mesh = mesh, basis = c.basis}, c.instances)
		if !testing.expectf(t, problem == "", "case %d: %s", i, problem) {continue}
		index, _ := batch_index(&r.scene, handle)
		record := &r.scene.batch.records[index]
		testing.expectf(t, record.anchor == origin_snap((c.low + c.high) * 0.5), "case %d: anchor %v", i, record.anchor)
		low, high := record.bounds_min + record.anchor, record.bounds_max + record.anchor
		testing.expectf(t, linalg.length(low - c.low) < 1e-3 && linalg.length(high - c.high) < 1e-3, "case %d: box %v..%v, not %v..%v", i, low, high, c.low, c.high)
		again, _ := batch_set(r, handle, 0, {mesh = mesh, basis = c.basis}, c.instances)
		testing.expectf(t, again == handle && !record.gone, "case %d: given again it holds the same", i)
		testing.expect(t, batch_remove(r, handle))
	}
}

// A batch of Rays_Only is in no layer, so no view draws it, and the rays of
// its other flags meet it as any other: the far crown of foliage and the
// pose its probes see.
@(test)
a_batch_only_rays_meet_is_in_no_layer_and_the_picker_does_not_find_it :: proc(t: ^testing.T) {
	r:=new(Renderer);defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	mesh := batch_box(r)
	instances := [2]Batch_Instance{batch_instance({0, 0, 0}, 1, {1, 1, 1}), batch_instance({4, 0, 0}, 1, {1, 1, 1})}
	_, refused := batch_set(r, 0, 0, {mesh = mesh, flags = {.Rays_Only}}, instances[:])
	testing.expect(t, refused != "", "no ray meets a batch of Rays_Only alone")
	crown, error := batch_set(r, 0, 0, {mesh = mesh, flags = {.Casts_Shadow, .Rays_Only}}, instances[:])
	if !testing.expect_value(t, error, "") {return}
	drawn, _ := batch_set(r, 0, 0, {mesh = mesh, layers = 2, flags = {.Casts_Shadow}}, instances[:])
	batches_build(r)
	b := &r.scene.batch
	testing.expect_value(t, len(b.drawn), 2)
	testing.expect_value(t, b.rows[0].meta.w >> INSTANCE_LAYERS_SHIFT, 0)
	testing.expect_value(t, b.rows[1].meta.w >> INSTANCE_LAYERS_SHIFT, 2)
	testing.expect_value(t, batch_row_word(b.rows[0], 11), RAY_SHADOW_ONLY)
	testing.expect_value(t, len(b.traced), 2)
	hit, found := batch_ray(r, 0, {0, 10, 0}, {0, -1, 0}, 100)
	testing.expect(t, found && hit.handle == drawn, "the picker meets what is drawn, not the crown")
	testing.expect(t, batch_remove(r, crown) && batch_remove(r, drawn))
}

// A batch keeps its instances relative to an anchor of its own: a jump of the
// origin moves its row and its box, not the words of its instances, its tree
// or the rows a native TLAS takes, and they stay where they are in the world.
@(test)
a_jump_of_the_origin_moves_the_row_of_a_batch_and_not_its_instances :: proc(t: ^testing.T) {
	r:=new(Renderer);defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	mesh := batch_box(r)
	far := Vec3{15003.25, 2, -12001.5}
	instances := [3]Batch_Instance{batch_instance(far, 1, {1, 1, 1}), batch_instance(far + {4, 0, 0}, 1, {1, 2, 1}), batch_instance(far + {0, 0, 9}, 1, {2, 1, 2})}
	handle, _ := batch_set(r, 0, 0, {mesh = mesh, flags = {.Casts_Shadow, .Ray_Visible}}, instances[:])
	batches_build(r)
	record := &r.scene.batch.records[0]
	testing.expect_value(t, record.anchor, Vec3{15360, 0, -12288})
	words := make([]u32, record.count * BATCH_WORDS)
	defer delete(words)
	copy(words, r.scene.indices[record.words:][:len(words)])
	nodes := make([]Gpu_Bvh_Node, record.tree_nodes)
	defer delete(nodes)
	copy(nodes, r.scene.blas_nodes[record.tree:][:record.tree_nodes])
	clear(&r.scene.pool_dirty[.Index])
	clear(&r.scene.pool_dirty[.Node])
	renderer_origin_set(r, far + {300, 0, 900})
	testing.expect_value(t, renderer_origin(r), Vec3{15360, 0, -11264})
	batches_build(r)
	testing.expect(t, len(r.scene.pool_dirty[.Node]) == 0, "the tree of the batch stays")
	for word, i in words {testing.expect_value(t, r.scene.indices[record.words + u32(i)], word)}
	for node, i in nodes {testing.expect_value(t, r.scene.blas_nodes[record.tree + u32(i)], node)}
	// The row takes them where they are: an instance placed as the shaders place it.
	row := r.scene.batch.rows[0]
	offset := row.world_inv[1].xyz
	testing.expect_value(t, offset, Vec3{0, 0, -1024})
	rows := batch_instance_rows(batch_instance_at(&r.scene, record, 1))
	place := Vec3{rows[0].w, rows[1].w, rows[2].w} + offset
	testing.expect_value(t, place, origin_point(far + {4, 0, 0}, renderer_origin(r)))
	testing.expect(t, row.bounds_min.x <= place.x - 0.5 && row.bounds_max.z >= origin_point(far, renderer_origin(r)).z + 9.5)
	// So does a ray of the CPU.
	hit, found := batch_ray(r, 0, far + {4, 10, 0}, {0, -1, 0}, 100)
	testing.expect(t, found && hit.instance == 1 && abs(hit.distance - 9) < 1e-3)
	testing.expect(t, batch_remove(r, handle))
}

@(test)
test_batch_marks_active_programs_dirty :: proc(t: ^testing.T) {
	r := new(Renderer); defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	mesh := batch_box(r)
	r.scene.active_programs_dirty = false
	instances := [1]Batch_Instance{batch_instance({0, 0, 0}, 1, {1, 1, 1})}
	handle, _ := batch_set(r, 0, 0, {mesh = mesh}, instances[:])
	batches_build(r)
	testing.expect(t, !r.scene.batch.changed, "batches_build settles batch.changed")
	testing.expect(t, r.scene.active_programs_dirty, "upload_scene must refresh active_opaque_programs after batches_build")
	r.scene.active_programs_dirty = false
	testing.expect(t, batch_remove(r, handle))
	batches_build(r)
	testing.expect(t, r.scene.active_programs_dirty, "removing a batch must also mark active_programs_dirty")
}

// A batch whose rows have a Surface program with a function vertex (`//!
// vertex`) grows the boxes its views cull it by with the reach of that
// function times its largest scale, over its own reach, and keeps that reach
// apart for the maps of the sun; a reach its program reads from a parameter
// is read again when that parameter changes. Its program is among those whose
// stages place the batches drawn, which move them only once those stages are
// made: until then every stage of the engine draws them at rest. A row
// without such a program, or a batch that rays alone meet, is moved by none.
@(test)
a_batch_whose_program_moves_vertices_grows_its_boxes_and_is_placed_by_that_program :: proc(t: ^testing.T) {
	r := new(Renderer); defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	defer program_catalog_destroy(&r.programs)
	source, pieces, ready := moved_grid(t, r)
	if !ready {return}
	moving := DEFAULT_MATERIAL
	moving.program_id = pieces.id
	moving.custom_params = program_defaults(pieces)
	testing.expect(t, program_parameter_set(&moving.custom_params, program_parameter(pieces, "reach"), {0.5, 0, 0, 0}))
	materials_set(r, {moving, DEFAULT_MATERIAL})
	s := &r.scene
	b := &s.batch
	flags := s.materials[1].volume.flags
	testing.expect(t, flags & abi.MATERIAL_PROGRAM_VERTEX != 0 && flags & abi.MATERIAL_PROGRAM_VERTEX_TIMED == 0, "the row says its program moves vertices, and that it reads no time")
	testing.expect(t, s.materials[2].volume.flags & abi.MATERIAL_PROGRAM_VERTEX == 0)
	instances := []Batch_Instance{batch_instance({0, 0, 0}, 1, {1, 1, 1}), batch_instance({4, 0, 0}, 1, {2, 2, 2})}
	handle, problem := batch_set(r, 0, 0, {mesh = source, material = 1, reach = 0.25}, instances)
	testing.expect_value(t, problem, "")
	batches_build(r)
	if !testing.expect_value(t, len(b.rows), 1) {return}
	testing.expect_value(t, b.rows[0].world_inv[1].w, f32(0.25 + 0.5 * 2))
	testing.expect_value(t, b.rows[0].prev_world[1].w, f32(0.5 * 2))
	testing.expect(t, b.programmed == 1 && b.programs_stale)
	testing.expect(t, batch_programs_ready(r) == {} && b.ready_count == 0, "without its stages made, the engine draws it at rest")
	testing.expect(t, !b.programs_stale && program_bit_has(&b.programs, pieces.id))
	// The reach its parameter gives is read again when the parameter changes.
	testing.expect(t, program_parameter_set(&moving.custom_params, program_parameter(pieces, "reach"), {1, 0, 0, 0}))
	materials_update(r, {moving, DEFAULT_MATERIAL}, {1})
	batches_build(r)
	testing.expect_value(t, b.rows[0].world_inv[1].w, f32(0.25 + 1 * 2))
	// A row of no program moves nothing: the batch keeps its own reach alone.
	materials_update(r, {DEFAULT_MATERIAL, DEFAULT_MATERIAL}, {1})
	batches_build(r)
	testing.expect_value(t, b.rows[0].world_inv[1].w, f32(0.25))
	testing.expect_value(t, b.rows[0].prev_world[1].w, f32(0))
	batch_programs_update(r)
	testing.expect(t, b.programmed == 0 && b.programs == {} && batch_programs_ready(r) == {} && b.ready_count == 0)
	// A batch that rays alone meet is drawn by no view, nor moved.
	materials_update(r, {moving, DEFAULT_MATERIAL}, {1})
	rays, rays_problem := batch_set(r, 0, 0, {mesh = source, material = 1, flags = {.Rays_Only, .Ray_Visible}}, instances)
	testing.expect_value(t, rays_problem, "")
	batches_build(r)
	testing.expect_value(t, b.programmed, 1)
	testing.expect(t, batch_remove(r, handle))
	batches_build(r)
	testing.expect_value(t, b.programmed, 0)
	testing.expect(t, batch_remove(r, rays))
}

// The slot of a program in the table of a frame, as vertex_program_slot of
// scene.slang reads it: 1 + its rank by id among those ready, 0 for one not.
@(private = "file")
table_slot :: proc(table: [abi.VERTEX_PROGRAM_TABLE][4]u32, program: u32) -> u32 {
	if program >= abi.VERTEX_PROGRAM_TABLE * 64 {return 0}
	row := table[program / 64]
	bit := program % 32
	below := u32(1) << bit - 1
	word := row.y if program & 32 != 0 else row.x
	if (word >> bit) & 1 == 0 {return 0}
	before := intrinsics.count_ones(row.x) + intrinsics.count_ones(row.y & below) if program & 32 != 0 else intrinsics.count_ones(row.x & below)
	return 1 + row.z + before
}

// The table of the programs ready in a frame gives each its rank by id, plus
// one, across the words and the rows of 64, and every other program 0: the
// slot the cull writes in the word of the bin of an entry and the resolve reads.
@(test)
the_table_of_the_ready_programs_gives_each_its_rank_by_id :: proc(t: ^testing.T) {
	cases := []struct {ready, not: []u32}{
		{nil, {0, 1, 63, 64, 1023}},
		{{5}, {4, 6, 37, 69}},
		{{3, 31, 32, 40, 63, 64, 70, 1000, 1023}, {0, 33, 65, 999}},
		{{100, 101, 900}, {1, 99, 102, 899, 901}},
	}
	for c in cases {
		table := vertex_program_table(c.ready)
		for id, i in c.ready {testing.expectf(t, table_slot(table, id) == u32(i + 1), "%v: program %d takes slot %d, not %d", c.ready, id, i + 1, table_slot(table, id))}
		for id in c.not {testing.expectf(t, table_slot(table, id) == 0, "%v: program %d is not ready", c.ready, id)}
	}
	beyond := vertex_program_table({abi.VERTEX_PROGRAM_TABLE * 64})
	testing.expect(t, beyond == {}, "an id past the table takes no slot")
}

// Each program whose function vertex moves the batches drawn takes its slot
// once its stages of the view and of the maps and its resolve are all made,
// apart from the others: one being made, or made again, leaves only the
// batches it moves at rest, in the raster and in the resolve, which read the
// same table. The resolve of the engine reads them at rest, so a program
// whose own is not made yet keeps them so.
@(test)
a_program_whose_stages_are_made_moves_its_batches_while_another_is_made :: proc(t: ^testing.T) {
	r := new(Renderer); defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	defer program_catalog_destroy(&r.programs)
	source, pieces, ready := moved_grid(t, r)
	if !ready {return}
	grid := program_find(r, "Grid", .Surface)
	if !testing.expect(t, grid != nil && grid.id != pieces.id, "the tests have the Grid program") {return}
	moving := DEFAULT_MATERIAL
	moving.program_id = pieces.id
	moving.custom_params = program_defaults(pieces)
	materials_set(r, {moving})
	_, problem := batch_set(r, 0, 0, {mesh = source, material = 1}, {batch_instance({}, 1, 1)})
	testing.expect_value(t, problem, "")
	batches_build(r)
	b := &r.scene.batch
	batch_programs_update(r)
	// A second program that moves a batch drawn, as a project with two would have.
	program_bit_set(&b.programs, grid.id)
	made :: proc(r: ^Renderer, id: u32, stages: bit_set[Raster_Program], resolved: bool) {
		for stage in Raster_Program {
			r.raster_stages[stage].asked[id] = true
			r.raster_stages[stage].pipelines[id] = rhi.Pipeline(1) if stage in stages else 0
		}
		r.visibility_shading.stages.pipelines[id] = rhi.Pipeline(2) if resolved else 0
	}
	Case :: struct {pieces, grid: bit_set[Raster_Program], unresolved, slots: []u32}
	low, high := min(pieces.id, grid.id), max(pieces.id, grid.id)
	both := bit_set[Raster_Program]{.View, .Shadow}
	cases := []Case{
		{{}, {}, nil, nil},
		{{.View}, {.Shadow}, nil, nil},
		{both, {}, nil, {pieces.id}},
		{{.View}, {.View, .Shadow, .Cost}, nil, {grid.id}},
		{both, both, nil, {low, high}},
		{both, both, {pieces.id}, {grid.id}},
		{both, {}, {pieces.id}, nil},
		{both, both, {pieces.id, grid.id}, nil},
	}
	for c in cases {
		made(r, pieces.id, c.pieces, !slice.contains(c.unresolved, pieces.id))
		made(r, grid.id, c.grid, !slice.contains(c.unresolved, grid.id))
		table := batch_programs_ready(r)
		testing.expectf(t, b.ready_count == len(c.slots), "%v %v %v: %d slots, not %d", c.pieces, c.grid, c.unresolved, b.ready_count, len(c.slots))
		for id, i in b.ready[:b.ready_count] {testing.expectf(t, i < len(c.slots) && id == c.slots[i], "%v %v %v: slot %d is program %d", c.pieces, c.grid, c.unresolved, i + 1, id)}
		for id in ([]u32{pieces.id, grid.id}) {
			at := u32(0)
			for kept, i in c.slots {if kept == id {at = u32(i + 1)}}
			testing.expectf(t, table_slot(table, id) == at, "%v %v %v: program %d reads slot %d in the frame, not %d", c.pieces, c.grid, c.unresolved, id, at, table_slot(table, id))
		}
	}
	for id in ([2]u32{pieces.id, grid.id}) {made(r, id, {}, false)}
}

@(test)
staged_blocks_change_the_world_together_and_only_on_publication :: proc(t: ^testing.T) {
	tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracker, context.allocator)
	defer mem.tracking_allocator_destroy(&tracker)
	r := new(Renderer)
	defer free(r)
	r.allocator = mem.tracking_allocator(&tracker)
	scene_init(r)
	defer scene_destroy(r)
	s, b := &r.scene, &r.scene.batch
	mesh := batch_box(r)
	initial := [2]int{len(s.indices), len(s.blas_nodes)}
	desc := Batch_Desc{mesh = mesh, tint = 0.75, flags = {.Casts_Shadow, .Ray_Visible},
	                   sway = 2, wind = 4, vertex = {1, 0, 0, 0}, object_id = 42}
	one := [1]Batch_Instance{batch_instance({0, 0, 0}, 1, 4)}
	old, problem := batch_set(r, 0, 0, desc, one[:])
	if !testing.expect_value(t, problem, "") {return}
	batches_build(r)
	s.changes, s.occluders = {}, {}
	revision, tables := b.revision, b.tables
	replacement: [3]Batch_Handle
	for &handle, i in replacement {
		one[0].position.x = f32(i + 1) * 10
		handle, problem = batch_stage(r, 0, desc, one[:], {0xff00ff}, {{1, 2, 3, 4}})
		if !testing.expect_value(t, problem, "") {return}
		testing.expect_value(t, batch_status(r, handle), .Ready)
		at, _ := batch_index(s, handle)
		_, visible := batch_info(r, at)
		testing.expect(t, !visible && b.records[at].groups == 1 && b.records[at].tree_nodes > 0)
		_, replaced := batch_set(r, handle, 0, desc, one[:])
		_, filled := batch_reserve(r, handle, 0, {mesh = mesh}, 1, 0, 1)
		testing.expect(t, replaced != "" && filled != "")
		batches_build(r)
		testing.expect(t, len(b.rows) == 1 && len(b.traced) == 1 && b.tables == tables)
		testing.expect(t, b.revision == revision && s.changes == {} && s.occluders == {})
		_, picked := batch_ray(r, 0, {10, 10, 0}, {0, -1, 0}, 100)
		testing.expect(t, !picked)
	}
	for world in ([3]u64{max(u64), 1, 0}) {
		r.world_key = world
		batches_build(r)
		testing.expect_value(t, len(b.rows), 1 if world == 0 else 0)
	}
	testing.expect(t, batches_wind(r, 4, 0.5))
	clear(&s.pool_dirty[.Index])
	clear(&s.pool_dirty[.Node])
	before := tracker.total_allocation_count
	for handle in replacement {batch_publish(r, handle)}
	testing.expect_value(t, tracker.total_allocation_count, before)
	testing.expect(t, batch_remove(r, old))
	batches_build(r)
	testing.expect(t, s.occluders.count > 0 && s.changes.count > 0)
	testing.expect(t, b.hooked && len(b.rows) == 3 && len(b.traced) == 3 && b.reserved_rays == 0)
	testing.expect(t, len(s.pool_dirty[.Node]) == 0)
	words := u32(0)
	for range in s.pool_dirty[.Index] {words += range.count}
	testing.expect_value(t, words, 3)
	for row, k in b.rows {
		testing.expect_value(t, row.world_inv[2].y, 4)
		testing.expect(t, row.custom != 0 && row.material_values != 0)
		record := &b.records[b.drawn[k]]
		testing.expect_value(t, s.indices[b.groups.first + record.slot / BATCH_GROUP], u32(k))
	}
	hit, picked := batch_ray(r, 0, {10, 10, 0}, {0, -1, 0}, 100)
	testing.expect(t, picked && hit.handle == replacement[0] && hit.object_id == 42)
	before = tracker.total_allocation_count
	for _ in 0..<100 {batches_build(r)}
	testing.expect_value(t, tracker.total_allocation_count, before)
	for handle in replacement {testing.expect(t, batch_remove(r, handle))}
	batches_build(r)
	testing.expect_value(t, [2]int{len(s.indices), len(s.blas_nodes)}, initial)
}

@(test)
batch_cancel_and_failure_release_the_block_and_invalidate_its_generation :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	s, b := &r.scene, &r.scene.batch
	desc := Batch_Desc{mesh = batch_box(r), tint = 0.75, flags = {.Casts_Shadow}}
	one := [1]Batch_Instance{batch_instance({1, 0, 0}, 1, 1)}
	initial := [2]int{len(s.indices), len(s.blas_nodes)}
	clear(&s.pool_dirty[.Index])
	clear(&s.pool_dirty[.Node])
	for _ in 0..<16 {
		handle, problem := batch_stage(r, 0, desc, one[:], {1}, {{1, 2, 3, 4}})
		if !testing.expect_value(t, problem, "") {return}
		testing.expect(t, batch_remove(r, handle) && !batch_remove(r, handle))
		testing.expect_value(t, batch_status(r, handle), .Failed)
		testing.expect(t, b.slots == 0 && b.reserved_rays == 0 && len(b.free) == 1)
		testing.expect_value(t, [2]int{len(s.indices), len(s.blas_nodes)}, initial)
		testing.expect(t, len(s.pool_dirty[.Index]) == 0 && len(s.pool_dirty[.Node]) == 0)
	}
	released_before := s.released
	b.slots = BATCH_INDICES_MAX
	refused, error := batch_stage(r, 0, desc, one[:])
	testing.expect(t, refused == 0 && error != "" && b.reserved_rays == 0)
	testing.expect_value(t, s.released, released_before)
	testing.expect_value(t, [2]int{len(s.indices), len(s.blas_nodes)}, initial)
	b.slots = 0
	empty, invalid := batch_stage(r, 0, desc, nil)
	testing.expect(t, empty == 0 && invalid != "")
	gone, _ := batch_stage(r, 0, desc, one[:])
	testing.expect(t, mesh_remove(r, desc.mesh))
	desc.mesh = batch_box(r)
	testing.expect_value(t, batch_status(r, gone), .Failed)
	batch_publish(r, gone)
	testing.expect(t, batch_remove(r, gone))
	epoch := batches_epoch(r)
	held, _ := batch_stage(r, 0, desc, one[:])
	meshes_clear(r)
	desc.mesh = batch_box(r)
	fresh, _ := batch_stage(r, 0, desc, one[:])
	testing.expect(t, epoch != batches_epoch(r) && fresh != held)
	batch_publish(r, held)
	testing.expect(t, !batch_remove(r, held) && batch_status(r, held) == .Failed)
	testing.expect(t, batch_status(r, fresh) == .Ready && batch_remove(r, fresh))
}

@(test)
tlas_members_keep_order_activity_and_batch_boundaries :: proc(t: ^testing.T) {
	before := Tlas_Member{3, 7, 8, 1}
	for key, i in ([]Tlas_Member{
		before, {4, 7, 8, 1}, {3, 9, 8, 1}, {3, 7, 0, 1}, {3, 7, 6, 1},
		{3, 7, 8, 0}, {3, 7, 8, 1 | rhi.TLAS_ALPHA_TESTED}, {GPU_NONE, 7, 8, 1},
	}) {
		members := [2]Tlas_Member{{GPU_NONE, 0, 1, 1}, before}
		testing.expect_value(t, tlas_member_same(members[:], 1, key), i == 0)
		testing.expect(t, tlas_member_same(members[:], 1, key))
		testing.expect_value(t, members[0], Tlas_Member{GPU_NONE, 0, 1, 1})
	}
	testing.expect(t, !tlas_member_same(nil, 0, before), "no storage forces a rebuild")
}

@(test)
tlas_batches_rewrite_only_the_span_of_changed_placements :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	s := &r.scene
	mesh := batch_box(r)
	r.hardware_rt, s.tlas_off = true, true
	testing.expect(t, scene_given(r, {{mesh = mesh, transform = 1}}, nil, {}, {}))
	desc := Batch_Desc{mesh = mesh, flags = {.Casts_Shadow}}
	items: [3]Batch_Instance
	for &item, i in items {item = batch_instance({f32(i), 0, 0}, 1, 1)}
	handles: [3]Batch_Handle
	for count, i in ([3]int{2, 1, 3}) {
		h, problem := batch_set(r, 0, 0, desc, items[:count])
		if !testing.expect_value(t, problem, "") {return}
		handles[i] = h
	}
	batches_build(r)
	if !testing.expect(t, len(s.batch.hw) == 3 && len(s.hw_instances) == 1) {return}
	device := new(rhi.Device)
	defer free(device)
	check :: proc(t: ^testing.T, r: ^Renderer, device: ^rhi.Device,
	              first_job: int, want: Tlas_Batches_Params, compatible: bool) {
		s := &r.scene
		r.device = device
		defer r.device = nil
		start, params, same := tlas_batch_changes(r, len(s.tlas_members) == 4)
		testing.expect_value(t, start, first_job)
		testing.expect_value(t, params, want)
		testing.expect_value(t, same, compatible)
	}
	resize(&s.tlas_members, 4)
	check(t, r, device, 0, {jobs = 3, first = 1, total = 6}, false)
	moved := Mat4(1)
	moved[0, 3] = 10
	testing.expect(t, scene_move(r, {0}, {moved}))
	batches_build(r)
	check(t, r, device, 0, {}, true)
	// The same membership and allocation can hold new transforms.
	items[0].position.y = 5
	_, problem := batch_set(r, handles[1], 0, desc, items[:1])
	testing.expect_value(t, problem, "")
	batches_build(r)
	check(t, r, device, 1, {jobs = 1, first = 3, total = 1}, true)
	// Growing within the same group shifts the untouched following batch.
	_, problem = batch_set(r, handles[1], 0, desc, items[:2])
	testing.expect_value(t, problem, "")
	batches_build(r)
	check(t, r, device, 1, {jobs = 2, first = 3, total = 5}, false)
	s.tlas_members[3].source = 7
	check(t, r, device, 2, {jobs = 1, first = 5, total = 3}, false)
	s.tlas_members[1].mask_flags = 0
	check(t, r, device, 0, {jobs = 1, first = 1, total = 2}, false)
	renderer_origin_set(r, {8192, 0, 0})
	batches_build(r)
	check(t, r, device, 0, {jobs = 3, first = 1, total = 7}, true)
	check(t, r, device, 0, {}, true)
	s.batch.hw_buffer = 1
	check(t, r, device, 0, {jobs = 3, first = 1, total = 7}, true)
	clear(&s.tlas_members)
	check(t, r, device, 0, {jobs = 3, first = 1, total = 7}, false)
}

// 5 more bits bring the rotation of an instance of a batch near what a matrix
// holds, and those that keep none unpack as before.
@(test)
a_batch_instance_keeps_its_rotation :: proc(t: ^testing.T) {
	worst, coarse: f32
	for i in 0 ..< 512 {
		angle := f32(i) * 0.0123
		axis := linalg.normalize(Vec3{math.sin(f32(i) * 1.7), math.cos(f32(i) * 2.3), math.sin(f32(i) * 0.9 + 1)})
		q := mm.quat_axis_angle(axis, angle)
		b := batch_instance({}, q, 1)
		apart :: proc(q: mm.Quat, b: Batch_Instance) -> f32 {
			kept, _ := batch_instance_unpack(b)
			return 2 * math.acos(min(abs(kept.x * q.x + kept.y * q.y + kept.z * q.z + kept.w * q.w), 1))
		}
		// acos of a dot of f32 near one tells no angle under a thousandth.
		off: f32
		want, got := mm.quat_to_mat3(q), batch_instance_rows(b)
		for row in 0 ..< 3 {for col in 0 ..< 3 {off = max(off, abs(want[row, col] - got[row][col]))}}
		worst = max(worst, off)
		b.scale[3] = 0
		coarse = max(coarse, apart(q, b))
	}
	testing.expectf(t, worst < 2e-4, "a corner a metre away is %v m off", worst)
	testing.expectf(t, coarse > 1e-3 && coarse < 6e-3, "without them it is %v radians off", coarse)
}
