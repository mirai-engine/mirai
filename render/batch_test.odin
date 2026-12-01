package mirai_render

import "core:math"
import "mirai:render/abi"
import "core:math/linalg"
import "core:slice"
import "core:testing"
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
	pool := len(r.scene.values.rows)
	instances := [3]Batch_Instance{batch_instance({0, 0, 0}, 1, {1, 1, 1}), batch_instance({4, 0, 0}, 1, {1, 2, 1}), batch_instance({8, 0, 0}, 1, {2, 1, 2})}
	handle, error := batch_set(r, 0, 0, {mesh = mesh, tint = 1}, instances[:])
	if !testing.expect_value(t, error, "") {return}
	testing.expect_value(t, len(r.scene.values.rows), pool + 3 * BATCH_WORDS)
	batches, held := batch_count(r)
	testing.expect(t, batches == 1 && held == 3)
	// Replacing keeps the handle and the words of the pool.
	again, replaced := batch_set(r, handle, 0, {mesh = mesh, tint = 1}, instances[:2])
	testing.expect(t, replaced == "" && again == handle)
	testing.expect_value(t, len(r.scene.values.rows), pool + 2 * BATCH_WORDS)
	testing.expect_value(t, batch_instance_at(&r.scene, &r.scene.batch.records[0], 0), instances[0])
	// Wrong input says what is wrong and leaves the batch as it was.
	bad_scale := [1]Batch_Instance{batch_instance({0, 0, 0}, 1, {0, 1, 0})}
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
	testing.expect_value(t, len(r.scene.values.rows), pool)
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
	testing.expect(t, record.colored && r.scene.values.rows[record.colors] == 0xff4080ff && r.scene.values.rows[record.colors + 1] == 0x00ffffff)
	batches_build(r)
	testing.expect_value(t, transmute(u32)r.scene.batch.rows[0].world_inv[2].x, record.colors + 1)
	_, _ = batch_set(r, next, 0, {mesh = mesh, tint = 1}, instances[:])
	batches_build(r)
	testing.expect(t, !record.colored && r.scene.batch.rows[0].world_inv[2].x == 0, "set again without them, it has none")
}

// A batch the GPU fills holds its room and its count in the pool, which the
// row of its table names and each view zeroes; its room changes only when
// asked for another, it casts no shadow, and the picker does not meet it.
@(test)
a_batch_the_gpu_fills_holds_its_room_and_its_count :: proc(t: ^testing.T) {
	r:=new(Renderer);defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	mesh := batch_box(r)
	pool := len(r.scene.values.rows)
	Refused :: struct {desc: Batch_Desc, capacity: u32, low, high: Vec3}
	nan := math.nan_f32()
	refused := [?]Refused{
		{{mesh = mesh, flags = {.Casts_Shadow}}, 8, 0, 1},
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
	testing.expect_value(t, len(r.scene.values.rows), pool)
	handle, problem := batch_reserve(r, 0, 7, {mesh = mesh}, 100, {-10, 0, -10}, {10, 2, 10})
	if !testing.expect_value(t, problem, "") {return}
	testing.expect_value(t, len(r.scene.values.rows), pool + 100 * BATCH_WORDS + 1)
	index, _ := batch_index(&r.scene, handle)
	record := &r.scene.batch.records[index]
	testing.expect(t, record.filled && record.count == 100 && record.words == u32(pool) + 1)
	// The same room keeps its words; a box elsewhere moves its anchor alone.
	same, kept := batch_reserve(r, handle, 7, {mesh = mesh, tint = 1}, 100, {990, 0, -10}, {1010, 2, 10})
	testing.expect(t, kept == "" && same == handle && len(r.scene.values.rows) == pool + 100 * BATCH_WORDS + 1 && record.words == u32(pool) + 1)
	testing.expect(t, record.anchor.x > 900 && record.bounds_max.x - record.bounds_min.x == 20)
	r.world_key = 7
	batches_build(r)
	b := &r.scene.batch
	testing.expect(t, len(b.drawn) == 1 && b.slots == 2 * BATCH_GROUP && b.groups.count >= 2, "its room in groups of slots")
	testing.expect_value(t, batch_row_word(b.rows[0], 1), 100)
	testing.expect_value(t, transmute(u32)b.rows[0].world_inv[2].z, record.words)
	testing.expect(t, len(b.counts) == 1 && b.counts[0] == record.words - 1, "each view zeroes its count")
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
	for range in r.scene.values.free {freed ||= range.first == old - 1 && range.count >= 100 * BATCH_WORDS + 1}
	testing.expect(t, freed, "the old room is free")
	instances := [1]Batch_Instance{batch_instance({0, 0, 0}, 1, {1, 1, 1})}
	_, set := batch_set(r, handle, 7, {mesh = mesh}, instances[:])
	testing.expect(t, set == "" && !record.filled)
	batches_build(r)
	testing.expect(t, len(b.counts) == 0 && b.rows[0].world_inv[2].z == 0)
	testing.expect(t, batch_remove(r, handle))
	batches_build(r)
	testing.expect_value(t, len(r.scene.values.rows), pool)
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
	other, _ := batch_set(r, 0, 7, {mesh = mesh, flags = {.Casts_Shadow}}, many[:3])
	r.world_key = 7
	batches_build(r)
	b := &r.scene.batch
	testing.expect_value(t, len(b.drawn), 2)
	// Two groups of 64 slots for 70 instances, then one for 3.
	testing.expect_value(t, b.slots, 3 * BATCH_GROUP)
	testing.expect(t, b.groups.count >= 3, "a word for each group, with room to grow")
	testing.expect(t, r.scene.values.rows[b.groups.first] == 0 && r.scene.values.rows[b.groups.first + 1] == 0 && r.scene.values.rows[b.groups.first + 2] == 1)

	first := b.rows[0]
	testing.expect_value(t, batch_row_word(first, 1), 70)
	testing.expect_value(t, batch_row_word(first, 2), 0)
	testing.expect(t, first.world[1].y == 40 && first.world[1].z == 50, "fade and cull distances")
	second := b.rows[1]
	testing.expect_value(t, batch_row_word(second, 2), 2 * BATCH_GROUP)

	// Instances of the scene move the rows and the visible lists after them.
	instance := Instance_Desc{object_id = 1, mesh = mesh, transform = 1, tint = 1}
	scene_given(r, {instance}, nil, {}, {})
	batches_build(r)

	// Another world draws its own.
	r.world_key = 8
	batches_build(r)
	testing.expect_value(t, len(b.drawn), 1)
	testing.expect_value(t, b.slots, BATCH_GROUP)
	// A removed mesh takes its batches out of the tables.
	r.world_key = 7
	testing.expect(t, mesh_remove(r, mesh))
	batches_build(r)
	testing.expect_value(t, len(b.drawn), 0)
	testing.expect(t, batch_remove(r, shown) && batch_remove(r, other))
}

// Setting, growing, taking out or adding one batch among many writes its own
// row and group words, and the row that takes the place of one that goes:
// as many whatever the number of batches, once the group table has grown
// (by half again what it holds, so it moves rarely). The tables stay what writing every
// row again gives: each row names its batch, each word of a group the row
// of its batch, the items of each its slots, and the box of all what a look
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
				clear(&s.values.dirty)
				switch change {
				case .Set:    _, _ = batch_set(r, handles[target], 0, {mesh = mesh, tint = 0.5}, {placed[target]})
				case .Grow:   _, _ = batch_set(r, handles[target], 0, {mesh = mesh, flags = {.Casts_Shadow}}, instances[:])
				case .Remove: testing.expect(t, batch_remove(r, handles[target + 1]))
				case .Add:    _, _ = batch_set(r, 0, 0, {mesh = mesh, flags = {.Casts_Shadow}}, instances[:2])
				}
				batches_build(r)
				rows, words := 0, 0
				for range in b.dirty {rows += int(range.count)}
				for range in s.values.dirty {
					low, high := max(range.first, b.groups.first), min(range.first + range.count, b.groups.first + b.groups.count)
					if low < high {words += int(high - low)}
				}
				testing.expectf(t, round == 0 || rows <= 2 && words <= 3, "%d batches, %v: %d rows and %d words of groups written", n, change, rows, words)
				low, high := Vec3{1e30, 1e30, 1e30}, Vec3{-1e30, -1e30, -1e30}
				for index, k in b.drawn {
					record := &b.records[index]
					testing.expect(t, record.drawn == i32(k) && transmute(u32)b.rows[k].world[0].z == record.slot)
					for g in 0 ..< record.groups {testing.expect(t, s.values.rows[b.groups.first + record.slot / BATCH_GROUP + g] == u32(k))}
					low, high = linalg.min(low, b.boxes[k].min), linalg.max(high, b.boxes[k].max)
					for item in s.items.rows[record.items.first:][:record.items.count] {testing.expect(t, item.base == record.slot && item.count == record.count)}
				}
				testing.expectf(t, b.bounds_min == low && b.bounds_max == high, "%d batches, %v: the box of all", n, change)
			}
		}
		testing.expect_value(t, len(b.drawn), n)
	}
}

// A batch set to what it holds already, its description, instances and
// colors, changes nothing: no table, no revision. Any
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
	desc := Batch_Desc{mesh = mesh, flags = {.Casts_Shadow}, fade_distance = 40, cull_distance = 60}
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
		revision, tables := r.scene.batch.revision, r.scene.batch.tables
		again, refused := batch_set(r, handle, 0, c.desc, c.instances, c.colors)
		testing.expect(t, refused == "" && again == handle)
		batches_build(r)
		changed := r.scene.batch.revision != revision || r.scene.batch.tables != tables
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
	testing.expect(t, ok && info.handle == handle && info.object_id == 42 && info.count == 2)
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

// A batch keeps its instances relative to an anchor of its own: a jump of the
// origin moves its row and its box, not the words of its instances, and they
// stay where they are in the world.
@(test)
a_jump_of_the_origin_moves_the_row_of_a_batch_and_not_its_instances :: proc(t: ^testing.T) {
	r:=new(Renderer);defer free(r)
	r.allocator = context.allocator
	scene_init(r)
	defer scene_destroy(r)
	mesh := batch_box(r)
	far := Vec3{15003.25, 2, -12001.5}
	instances := [3]Batch_Instance{batch_instance(far, 1, {1, 1, 1}), batch_instance(far + {4, 0, 0}, 1, {1, 2, 1}), batch_instance(far + {0, 0, 9}, 1, {2, 1, 2})}
	handle, _ := batch_set(r, 0, 0, {mesh = mesh, flags = {.Casts_Shadow}}, instances[:])
	batches_build(r)
	record := &r.scene.batch.records[0]
	testing.expect_value(t, record.anchor, Vec3{15360, 0, -12288})
	words := make([]u32, record.count * BATCH_WORDS)
	defer delete(words)
	copy(words, r.scene.values.rows[record.words:][:len(words)])
	renderer_origin_set(r, far + {300, 0, 900})
	testing.expect_value(t, renderer_origin(r), Vec3{15360, 0, -11264})
	batches_build(r)
	for word, i in words {testing.expect_value(t, r.scene.values.rows[record.words + u32(i)], word)}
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
