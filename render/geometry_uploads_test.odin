package mirai_render

import "base:runtime"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:rhi"
import "mirai:std/base"
import "mirai:std/jobs"
import mm "mirai:std/math"

// A flat grid of quads of side cells, as a file or a job encodes it.
@(private)
uploads_grid :: proc(cells: int) -> (g: asset.Mesh_Geometry, ok: bool) {
	vertices := make([]asset.Vertex, (cells + 1) * (cells + 1), context.temp_allocator)
	indices := make([dynamic]u32, context.temp_allocator)
	for z in 0 ..= cells {
		for x in 0 ..= cells {vertices[z * (cells + 1) + x] = {position = {f32(x), 0, f32(z)}, normal = mm.normal_pack({0, 1, 0})}}
	}
	for z in 0 ..< cells {
		for x in 0 ..< cells {
			a := u32(z * (cells + 1) + x)
			b, c, d := a + 1, a + u32(cells + 1), a + u32(cells + 2)
			append(&indices, a, c, b, b, c, d)
		}
	}
	ok = asset.mesh_build({vertices = vertices}, indices[:], &g, context.temp_allocator)
	return
}

@(private)
uploads_renderer :: proc() -> ^Renderer {
	r := new(Renderer)
	r.allocator = context.allocator
	scene_init(r)
	return r
}

@(private)
uploads_free :: proc(r: ^Renderer) {
	scene_destroy(r)
	free(r)
}

// The elements each pool of the CPU holds, as a GPU that kept up holds them.
@(private = "file")
uploads_held :: proc(s: ^Scene_State) -> [Mesh_Pool]int {
	return {.Vertex = len(s.vertices), .Index = len(s.indices), .Node = len(s.blas_nodes), .Triangle = len(s.blas_triangles)}
}

// The publication of one frame: what was done shows first, then the next
// ranges go. Whether the queue still had something.
@(private = "file")
uploads_frame :: proc(t: ^testing.T, r: ^Renderer, budget: u64, held: [Mesh_Pool]int, sent: ^u64) -> bool {
	geometry_uploads_retire(r)
	if !geometry_uploads_left(&r.scene) {return false}
	copies := make([dynamic]Geometry_Copy, context.temp_allocator)
	spent, ok := geometry_uploads_take(r, &copies, held, budget)
	testing.expect(t, ok)
	testing.expectf(t, spent <= budget, "a frame sends %d bytes, more than its %d", spent, budget)
	for c in copies {sent^ += u64(len(c.bytes))}
	return true
}

// A mesh added over frames keeps its geometry out of the dirty ranges and
// sends it a budget at a time: until all of it went its instances are not
// drawn, a move does not show them, and its request is pending; in the frame
// after its last range they show at once. A range past what the buffer of
// its pool holds waits for it to grow.
@(test)
a_mesh_added_over_frames_is_hidden_until_all_its_geometry_went :: proc(t: ^testing.T) {
	r := uploads_renderer()
	defer uploads_free(r)
	s := &r.scene
	small_grid, small_ok := uploads_grid(2)
	big_grid, big_ok := uploads_grid(40)
	if !testing.expect(t, small_ok && big_ok) {return}
	small, _ := mesh_add_geometry(r, small_grid, nil)
	for &ranges in s.pool_dirty {clear(&ranges)}
	big, request, added := mesh_add_over_frames(r, big_grid, nil)
	if !testing.expect(t, added && request.mesh == big && mesh_upload_pending(r, request) && mesh_uploading(r, big)) {return}
	for ranges in s.pool_dirty {testing.expect_value(t, len(ranges), 0)}
	testing.expect(t, !mesh_uploading(r, small))

	scene_given(r, {{object_id = 1, mesh = small, transform = 1}, {object_id = 2, mesh = big, transform = 1, highlight = 1}, {object_id = 3, mesh = big, transform = 1, hidden = true}}, nil, {}, {})
	shown := 1
	testing.expect_value(t, s.instances[shown].meta.w & (INSTANCE_FLAG_HIDDEN | INSTANCE_FLAG_COLLAPSED), u32(INSTANCE_FLAG_HIDDEN | INSTANCE_FLAG_COLLAPSED))
	testing.expect(t, !highlight_drawn(s.instances[shown].meta.w) && s.hw_instances[shown].mask_flags == 0, "no outline, and no ray meets it")
	testing.expect_value(t, s.instances[2].meta.w & (INSTANCE_FLAG_HIDDEN | INSTANCE_FLAG_COLLAPSED), u32(INSTANCE_FLAG_HIDDEN))
	testing.expect_value(t, s.hidden_count, 2)
	testing.expect(t, s.instances[0].meta.w & INSTANCE_FLAG_HIDDEN == 0)
	moved := Mat4(1)
	moved[0, 3] = 3
	testing.expect(t, scene_move(r, {1}, {moved}))
	testing.expect(t, s.instances[shown].meta.w & INSTANCE_FLAG_HIDDEN != 0, "a move does not show it while its mesh goes")

	total := upload_bytes(&s.uploads.entries[0])
	record := s.meshes[big]
	// The vertex pool holds less than its block: the rest waits.
	held := uploads_held(s)
	held[.Vertex] = int(record.vertex_word + record.vertex_span / 2)
	sent: u64
	BUDGET :: 4096
	for _ in 0 ..< 1000 {
		if !uploads_frame(t, r, BUDGET, held, &sent) {break}
	}
	entry := s.uploads.entries[0]
	testing.expect(t, entry.active && !entry.done && entry.at == 0 && entry.sent == record.vertex_span / 2, "past what the pool holds it waits")
	testing.expect(t, mesh_upload_pending(r, request))

	held = uploads_held(s)
	frames := 0
	for ; frames < 1000; frames += 1 {
		if !uploads_frame(t, r, BUDGET, held, &sent) {break}
		if s.uploads.entries[0].done {
			testing.expect(t, mesh_upload_pending(r, request) && s.instances[shown].meta.w & INSTANCE_FLAG_HIDDEN != 0, "it shows before the frame after its last range")
		}
	}
	testing.expect_value(t, sent, total)
	testing.expectf(t, u64(frames) * BUDGET >= total - u64(record.vertex_span / 2) * 4 && frames > 1, "over %d frames", frames)
	testing.expect(t, !mesh_upload_pending(r, request) && !mesh_uploading(r, big))
	testing.expect(t, !renderer_geometry_pending(r), "the draw after publication is complete")
	testing.expect_value(t, s.instances[shown].meta.w & (INSTANCE_FLAG_HIDDEN | INSTANCE_FLAG_COLLAPSED), u32(0))
	testing.expect(t, highlight_drawn(s.instances[shown].meta.w) && s.hw_instances[shown].mask_flags != 0, "outlined, and rays meet it")
	testing.expect(t, s.instances[2].meta.w & INSTANCE_FLAG_HIDDEN != 0, "one its description hides stays hidden")
	testing.expect_value(t, s.hidden_count, 1)
	testing.expect(t, s.geometry_dirty && !s.batch.built)
	testing.expect(t, instance_touched(s, u32(shown)) || s.instances_dirty, "the instance that shows goes to the GPU")
}

// The levels of textures take half the bytes of a frame while geometry waits
// too. The next frame starts after the last mesh served.
@(test)
geometry_and_textures_share_the_bytes_of_a_frame :: proc(t: ^testing.T) {
	r := uploads_renderer()
	defer uploads_free(r)
	s := &r.scene
	testing.expect_value(t, textures_upload_budget(s), u64(UPLOAD_FRAME_BYTES))
	first_grid, _ := uploads_grid(24)
	second_grid, _ := uploads_grid(8)
	first, first_request, _ := mesh_add_over_frames(r, first_grid, nil)
	_, second_request, _ := mesh_add_over_frames(r, second_grid, nil)
	testing.expect(t, mesh_upload_pending(r, first_request) && mesh_upload_pending(r, second_request) && first_request.serial != second_request.serial)
	testing.expect_value(t, textures_upload_budget(s), u64(UPLOAD_FRAME_BYTES / 2))
	s.uploads.textures_spent = UPLOAD_FRAME_BYTES / 2
	testing.expect_value(t, geometry_upload_budget(s), u64(UPLOAD_FRAME_BYTES / 2))
	s.uploads.textures_spent = UPLOAD_FRAME_BYTES + 1
	testing.expect_value(t, geometry_upload_budget(s), u64(0))
	s.uploads.textures_spent = 0
	testing.expect_value(t, geometry_upload_budget(s), u64(UPLOAD_FRAME_BYTES))

	// Less than the first: the second waits.
	firsts := upload_bytes(&s.uploads.entries[0])
	held := uploads_held(s)
	sent: u64
	uploads_frame(t, r, firsts / 2, held, &sent)
	testing.expect(t, !s.uploads.entries[0].done && s.uploads.entries[1].at == 0 && s.uploads.entries[1].sent == 0)
	// The second gets a turn even though the first could consume another frame.
	uploads_frame(t, r, upload_bytes(&s.uploads.entries[1]), held, &sent)
	testing.expect(t, !s.uploads.entries[0].done && s.uploads.entries[1].done)
	uploads_frame(t, r, firsts, held, &sent)
	testing.expect(t, s.uploads.entries[0].done)
	testing.expect(t, !uploads_frame(t, r, UPLOAD_FRAME_BYTES, held, &sent))
	testing.expect(t, !mesh_uploading(r, first) && !mesh_upload_pending(r, second_request) && !geometry_uploads_left(s))
	testing.expect_value(t, textures_upload_budget(s), u64(UPLOAD_FRAME_BYTES))
}

// A skipped draw can be planned again with a smaller share or a different
// head after cancellation. Only the actual copy can release the source.
@(test)
the_first_draw_reserves_whole_meshes_in_queue_order :: proc(t: ^testing.T) {
	g, made := uploads_grid(4)
	if !testing.expect(t, made) {return}
	for hardware in ([]bool{false, true}) {
		r := uploads_renderer()
		defer uploads_free(r)
		r.hardware_rt = hardware
		s := &r.scene
		first, old, one := mesh_add_over_frames(r, g, nil)
		second, next, two := mesh_add_over_frames(r, g, nil)
		if !testing.expect(t, one && two && scene_given(r, {
			{object_id = 1, mesh = first, transform = 1},
			{object_id = 2, mesh = second, transform = 1},
		}, nil, {}, {})) {return}
		s.uploads.next = 1
		rows := u64(2 * size_of(Gpu_Mesh))
		bytes := upload_bytes(&s.uploads.entries[1])
		if hardware {bytes += u64(g.levels[0].triangle_count) * 48}
		for room in ([]u64{bytes - 1, bytes, bytes - 1, 2 * bytes}) {
			geometry_first_draw(r, rows + room)
			testing.expect_value(t, mesh_pending(s, u32(second)), room < bytes)
			testing.expect_value(t, mesh_pending(s, u32(first)), room < 2 * bytes)
			testing.expect_value(t, s.hidden_count, 2 - int(room / bytes))
			testing.expect(t, mesh_upload_pending(r, old) && mesh_upload_pending(r, next))
			testing.expect(t, mesh_uploading(r, first) && mesh_uploading(r, second))
		}
		events: [8]Transfer_Event
		report := Transfer_Report{events = events[:]}
		r.transfers = &report
		testing.expect(t, mesh_remove(r, second) && !mesh_upload_pending(r, next))
		again, fresh, ok := mesh_add_over_frames(r, g, nil)
		testing.expect(t, ok && again == second && fresh != next && mesh_uploading(r, again))
		testing.expect_value(t, events[0].kind, Transfer_Kind.Mesh_Cancelled)
		testing.expect_value(t, events[0].serial, next.serial)
		testing.expect_value(t, report.deferred_bytes, u64(0))
		geometry_first_draw(r, rows + bytes)
		testing.expect(t, !mesh_pending(s, u32(again)) && mesh_pending(s, u32(first)))
		r.transfers = nil
	}
}

// A mesh removed while its geometry goes leaves the queue; one that takes its
// slot and its ranges is another request, sends every word of its own from
// the copy of the CPU, and its instances wait for it. Another caller
// waits until the queue has room.
@(test)
a_mesh_that_takes_the_slot_of_one_still_going_shows_only_its_own_geometry :: proc(t: ^testing.T) {
	r := uploads_renderer()
	defer uploads_free(r)
	s := &r.scene
	grid, _ := uploads_grid(16)
	gone, gone_request, _ := mesh_add_over_frames(r, grid, nil)
	scene_given(r, {{object_id = 1, mesh = gone, transform = 1}}, nil, {}, {})
	held := uploads_held(s)
	sent: u64
	uploads_frame(t, r, 256, held, &sent)
	testing.expect(t, sent > 0 && mesh_upload_pending(r, gone_request))
	before := s.meshes[gone]
	testing.expect(t, mesh_remove(r, gone))
	testing.expect(t, !mesh_upload_pending(r, gone_request) && !geometry_uploads_left(s), "it leaves the queue")
	testing.expect(t, s.instances[0].meta.w & (INSTANCE_FLAG_HIDDEN | INSTANCE_FLAG_COLLAPSED) == INSTANCE_FLAG_HIDDEN)

	other, _ := uploads_grid(15)
	reused, request, _ := mesh_add_over_frames(r, other, nil)
	testing.expect_value(t, reused, gone)
	testing.expect(t, request != gone_request && !mesh_upload_pending(r, gone_request) && mesh_upload_pending(r, request))
	record := s.meshes[reused]
	testing.expect_value(t, record.vertex_word, before.vertex_word)
	entry := s.uploads.entries[0]
	testing.expect(t, entry.at == 0 && entry.sent == 0, "it sends its words from the first")
	copies := make([dynamic]Geometry_Copy, context.temp_allocator)
	_, ok := geometry_uploads_take(r, &copies, uploads_held(s), u64(record.vertex_span) * 4)
	testing.expect(t, ok && len(copies) == 1)
	testing.expect(t, mem.compare(copies[0].bytes, mem.slice_to_bytes(s.vertices[record.vertex_word:][:record.vertex_span])) == 0, "what goes is what it put there")
	testing.expect_value(t, copies[0].offset, u64(record.vertex_word) * 4)
	scene_given(r, {{object_id = 2, mesh = reused, transform = 1}}, nil, {}, {})
	testing.expect(t, s.instances[0].meta.w & INSTANCE_FLAG_COLLAPSED != 0, "its instance waits for it")

	// Refuse the ninth without sending anything outside the budget.
	small, _ := uploads_grid(1)
	for _ in 1 ..< GEOMETRY_UPLOADS {_, queued, _ := mesh_add_over_frames(r, small, nil);testing.expect(t, queued != {})}
	testing.expect(t, !mesh_upload_room(r))
	for &ranges in s.pool_dirty {clear(&ranges)}
	_, none, added := mesh_add_over_frames(r, small, nil)
	testing.expect(t, !added && none == {})
	for ranges in s.pool_dirty {testing.expect_value(t, len(ranges), 0)}
	testing.expect(t, mesh_remove(r, reused))
	last, retry, accepted := mesh_add_over_frames(r, small, nil)
	testing.expect(t, accepted && last == reused && retry != request && mesh_upload_pending(r, retry))
	meshes_clear(r)
	testing.expect(t, mesh_upload_room(r) && !geometry_uploads_left(s))
}

// A mesh added over frames with its cuts takes its blocks in the pools of
// the CPU and writes them as its ranges go, a frame's budget at a time (a
// range of pages whole pages): in the end they hold what a mesh added at
// once holds. What reads the pools on the CPU before writes all it lacks.
@(test)
the_copy_of_the_cpu_of_a_mesh_added_over_frames_is_written_as_it_goes :: proc(t: ^testing.T) {
	r := uploads_renderer()
	defer uploads_free(r)
	s := &r.scene
	grid, built := uploads_grid(40)
	ahead, made := mesh_ahead_make(grid, 1, true, context.allocator)
	defer mesh_ahead_destroy(&ahead)
	if !testing.expect(t, built && made) {return}
	whole, _ := mesh_add_geometry(r, grid, nil, &ahead)
	for &ranges in s.pool_dirty {clear(&ranges)}
	later, request, added := mesh_add_over_frames(r, grid, nil, &ahead)
	if !testing.expect(t, added && mesh_upload_pending(r, request)) {return}
	for ranges in s.pool_dirty {testing.expect_value(t, len(ranges), 0)}
	entry := &s.uploads.entries[0]
	for range in entry.ranges[:entry.count] {testing.expect_value(t, range.filled, u32(0))}
	testing.expect(t, entry.ranges[0].fill == .Pages && entry.ranges[1].fill == .Bytes, "its blocks and its clusters wait")

	page_most: u32
	for page in grid.pages {page_most = max(page_most, page_words(grid, page))}
	BUDGET :: 4096
	held := uploads_held(s)
	sent: u64
	for _ in 0 ..< 1000 {
		if !uploads_frame(t, r, BUDGET, held, &sent) || !entry.active {break}
		for range, at in entry.ranges[:entry.count] {
			if range.fill == .Held {continue}
			gone := range.count if at < entry.at else (entry.sent if at == entry.at else 0)
			slack := page_most if range.fill == .Pages else 0
			testing.expectf(t, range.filled >= gone && range.filled <= gone + slack, "range %d holds %d of %d that went", at, range.filled, gone)
		}
	}
	testing.expect(t, !mesh_upload_pending(r, request))

	a, b := s.meshes[whole], s.meshes[later]
	testing.expect(t, a.vertex_span == b.vertex_span && a.index_span == b.index_span)
	same :: proc(x, y: []$T) -> bool {return mem.compare(mem.slice_to_bytes(x), mem.slice_to_bytes(y)) == 0}
	testing.expect(t, same(s.vertices[a.vertex_word:][:a.vertex_span], s.vertices[b.vertex_word:][:b.vertex_span]), "its blocks")
	clusters := a.cluster_count * CLUSTER_WORDS
	testing.expect(t, same(s.indices[a.cluster_word:][:clusters], s.indices[b.cluster_word:][:clusters]), "its clusters")
	pa := mem.slice_data_cast([]Gpu_Mesh_Page, s.indices[a.page_word:][:a.page_count * PAGE_ENTRY_WORDS])
	pb := mem.slice_data_cast([]Gpu_Mesh_Page, s.indices[b.page_word:][:b.page_count * PAGE_ENTRY_WORDS])
	for page, k in pa {
		mine, other := page, pb[k]
		if mine.base != GPU_NONE {mine.base -= a.vertex_word;other.base -= b.vertex_word}
		testing.expectf(t, mine == other, "page %d", k)
	}
	rest := a.index_span - (a.level_word - a.index_word)
	testing.expect(t, same(s.indices[a.level_word:][:rest], s.indices[b.level_word:][:rest]), "its levels and slots")
	for k in 0 ..< a.ray_count {
		x, y := a.rays[k], b.rays[k]
		testing.expect(t, same(s.blas_nodes[x.bvh_root:][:x.bvh_node_count], s.blas_nodes[y.bvh_root:][:y.bvh_node_count]), "its trees")
		testing.expect(t, same(s.blas_triangles[x.triangle_offset:][:x.triangle_count], s.blas_triangles[y.triangle_offset:][:y.triangle_count]))
	}

	early, early_request, _ := mesh_add_over_frames(r, grid, nil, &ahead)
	testing.expect(t, mesh_upload_pending(r, early_request))
	want, got := make([dynamic]Vec3, context.temp_allocator), make([dynamic]Vec3, context.temp_allocator)
	want_indices, got_indices := make([dynamic]u32, context.temp_allocator), make([dynamic]u32, context.temp_allocator)
	testing.expect(t, mesh_triangles(r, whole, &want, &want_indices) && mesh_triangles(r, early, &got, &got_indices))
	testing.expect(t, same(want[:], got[:]) && same(want_indices[:], got_indices[:]), "a reader on the CPU meets it whole")
	testing.expect(t, mesh_upload_pending(r, early_request), "and it still goes")
}

// What a job made of a mesh ahead (mesh_ahead_make) spares the frame that
// takes it every walk of its geometry: it is not checked again, its slab
// axes and reach come with it, and the stream of its pages is the one the
// job made, not a copy. So the frame takes geometry whose page out of the
// root no longer holds together as the job saw it, and the mesh reads whole
// what the job saw.
@(test)
a_mesh_taken_with_what_a_job_made_ahead_walks_none_of_its_geometry :: proc(t: ^testing.T) {
	g, built := streamed_sheet(160)
	if !testing.expect(t, built) {return}
	ahead, made := mesh_ahead_make(g, 1, true, context.allocator)
	defer mesh_ahead_destroy(&ahead)
	if !testing.expect(t, made && ahead.stream != nil && ahead.slots == 1) {return}
	stream, axes, reach := ahead.stream, ahead.slab_axes, ahead.lod_reach
	taken := g
	taken.triangles = make([]u32, len(g.triangles), context.temp_allocator)
	copy(taken.triangles, g.triangles)
	taken.triangles[g.clusters[0].triangle_first] = 0xffffffff
	testing.expect(t, g.clusters[0].page < g.root_page && !mesh_geometry_check(taken, 1), "a corner out of its cluster in a page out of the root")
	r := uploads_renderer()
	defer uploads_free(r)
	s := &r.scene
	handle, request, added := mesh_add_over_frames(r, taken, nil, &ahead)
	if !testing.expect(t, added, "the frame does not check it again") {return}
	m := s.meshes[handle]
	testing.expect(t, m.stream == stream && ahead.stream == nil, "it takes the stream of the job")
	testing.expect(t, m.slab_axes == axes && m.lod_reach == reach)
	held := uploads_held(s)
	sent: u64
	for _ in 0 ..< 1000 {if !uploads_frame(t, r, UPLOAD_FRAME_BYTES, held, &sent) {break}}
	testing.expect(t, !mesh_upload_pending(r, request))
	decoded, decodes := record_decode(s, s.meshes[handle], context.temp_allocator)
	same :: proc(x, y: []$T) -> bool {return len(x) == len(y) && mem.compare(mem.slice_to_bytes(x), mem.slice_to_bytes(y)) == 0}
	testing.expect(t, decodes && same(decoded.triangles, g.triangles) && same(decoded.vertices, g.vertices), "it reads what the job saw")
	meshes_clear(r)
	testing.expect(t, len(s.pages.streamed) == 0 && s.pages.unit_count == 0 && s.pages.pages_out == 0)
}

// Deferred native inputs stay with their mesh through the build. Their
// decoded positions and indices match those of an immediate publication,
// whether the thread of the frame decodes them alone or with the workers.
@(test)
the_blas_inputs_of_a_mesh_larger_than_a_frame_go_over_frames :: proc(t: ^testing.T) {
	big_grid, big_ok := uploads_grid(212)
	small_grid, small_ok := uploads_grid(4)
	if !testing.expect(t, big_ok && small_ok) {return}
	dirty :: proc(s: ^Scene_State, pool: Mesh_Pool, first, count: u32) -> bool {
		for range in s.pool_dirty[pool] {if range.first < first + count && first < range.first + range.count {return true}}
		return false
	}
	at_once: [2][]u32
	js: jobs.Job_System
	ready := jobs.system_init(&js, {threads = 3, allocator = runtime.heap_allocator()})
	if !testing.expect(t, ready) {return}
	defer jobs.system_destroy(&js)
	for run in 0..<3 {
		frame := run > 0
		r := uploads_renderer()
		defer uploads_free(r)
		r.hardware_rt = true
		s := &r.scene
		if run == 2 {s.pages.jobs = &js}
		big: Mesh_Handle
		if frame {
			ahead, ready := mesh_ahead_make(big_grid, 1, false, context.allocator)
			defer mesh_ahead_destroy(&ahead)
			if !testing.expect(t, ready) {return}
			big, _, _ = mesh_add_over_frames(r, big_grid, nil, &ahead)
			price := mesh_add_bytes(big_grid, 1, &ahead.rays, true)
			build := int(s.meshes[big].rays[0].table_count) * 48
			testing.expect(t, price >= int(upload_bytes(&s.uploads.entries[0])) + build)
			uploaded: u64
			uploads_frame(t, r, max(u64), uploads_held(s), &uploaded)
			geometry_uploads_retire(r)
			testing.expect(t, mesh_uploading(r, big))
		} else {
			big, _ = mesh_add_geometry(r, big_grid, nil)
		}
		small, _ := mesh_add_geometry(r, small_grid, nil)
		testing.expect(t, blas_inputs_cost(r, &s.meshes[big]) * 48 > UPLOAD_FRAME_BYTES)
		testing.expect(t, blas_inputs_cost(r, &s.meshes[small]) * 48 < UPLOAD_FRAME_BYTES)
		for &ranges in s.pool_dirty {clear(&ranges)}
		geometry_blas_inputs(r, frame)
		ray, other := s.meshes[big].rays[0], s.meshes[small].rays[0]
		testing.expect(t, ray.input_indices > 0 && other.input_indices > 0)
		testing.expect(t, dirty(s, .Index, other.input_index, other.input_indices), "the small one goes with the publication")
		if !frame {
			testing.expect(t, !inputs_queued(s, u32(big)) && dirty(s, .Vertex, ray.input_vertex, ray.input_vertices), "between frames all of it goes")
			at_once = {slice.clone(s.vertices[ray.input_vertex:][:ray.input_vertices], context.temp_allocator), slice.clone(s.indices[ray.input_index:][:ray.input_indices], context.temp_allocator)}
			continue
		}
		testing.expect(t, inputs_queued(s, u32(big)) && !inputs_queued(s, u32(small)))
		testing.expect(t, !dirty(s, .Vertex, ray.input_vertex, ray.input_vertices) && !dirty(s, .Index, ray.input_index, ray.input_indices))
		testing.expect(t, mesh_uploading(r, big), "the copy alone cannot publish it")
		for range in s.uploads.entries[0].ranges[:s.uploads.entries[0].count] {
			testing.expect(t, range.fill == .Inputs && range.filled == 0, "nothing of it is decoded in the frame that takes it")
		}
		testing.expect(t, !slice.equal(s.vertices[ray.input_vertex:][:ray.input_vertices], at_once[0]))
		held := uploads_held(s)
		sent: u64
		frames := 0
		s.geometry_dirty = false
		decoded := u32(0)
		for ; frames < 100 && uploads_frame(t, r, UPLOAD_FRAME_BYTES / 2, held, &sent); frames += 1 {
			filled := s.uploads.entries[0].ranges[0].filled / 9
			left := ray.table_count - decoded
			testing.expect_value(t, filled - decoded, min(u32(BLAS_DECODE_TRIANGLES), left))
			decoded = filled
		}
		testing.expect_value(t, sent, u64(ray.input_vertices + ray.input_indices) * 4)
		testing.expectf(t, frames > 1 && !inputs_queued(s, u32(big)), "over %d frames", frames)
		testing.expect(t, s.geometry_dirty && mesh_uploading(r, big), "the build must succeed before publication")
		testing.expect(t, slice.equal(s.vertices[ray.input_vertex:][:ray.input_vertices], at_once[0]) && slice.equal(s.indices[ray.input_index:][:ray.input_indices], at_once[1]), "what went is what goes at once")
	}
}

@(test)
range_remove_keeps_what_lies_around_the_range :: proc(t: ^testing.T) {
	ranges := make([dynamic]Pool_Range, context.temp_allocator)
	append(&ranges, Pool_Range{0, 10}, Pool_Range{20, 5}, Pool_Range{40, 10})
	range_remove(&ranges, {5, 38})
	total: u32
	for range in ranges {
		testing.expect(t, range.first + range.count <= 5 || range.first >= 43, "nothing of the range stays")
		total += range.count
	}
	testing.expect_value(t, total, u32(5 + 7))
	range_remove(&ranges, {100, 4})
	testing.expect_value(t, len(ranges), 2)
}

@(test)
meshes_finishing_together_update_visibility_once :: proc(t: ^testing.T) {
	r := uploads_renderer()
	defer uploads_free(r)
	grid, ok := uploads_grid(2)
	if !testing.expect(t, ok) {return}
	instances: [GEOMETRY_UPLOADS]Instance_Desc
	for &inst, i in instances {
		mesh, _, added := mesh_add_over_frames(r, grid, nil)
		if !testing.expect(t, added) {return}
		inst = {mesh = mesh, object_id = u64(i + 1), transform = 1}
	}
	if !testing.expect(t, scene_given(r, instances[:], nil, {}, {})) {return}
	s := &r.scene
	testing.expect_value(t, s.hidden_count, len(instances))
	sent: u64
	uploads_frame(t, r, UPLOAD_FRAME_BYTES, uploads_held(s), &sent)
	profile: base.Profile
	when base.PROFILE_COMPILED {
		if !testing.expect(t, base.profile_init(&profile, {threads = 1, zones_per_thread = 32})) {return}
		r.profile = &profile
	}
	defer if r.profile != nil {r.profile = nil; base.profile_destroy(&profile)}
	geometry_uploads_retire(r)
	testing.expect_value(t, s.hidden_count, 0)
	for inst, i in s.instances {
		testing.expect(t, inst.meta.w & INSTANCE_FLAG_COLLAPSED == 0 && s.hw_instances[i].mask_flags != 0)
	}
	when base.PROFILE_COMPILED {
		zones: [32]base.Profile_Zone
		n := base.profile_read(&profile, 0, zones[:])
		updates := 0
		for z in zones[:n] {if z.name == "mesh visibility" {updates += 1}}
		testing.expect_value(t, updates, 1)
	}
}

// The fine cut spans compressed pages outside the root. With workers
// available, each turn still has a single owner of the page scratch.
@(test)
streamed_inputs_with_workers_resume_with_exact_corners :: proc(t: ^testing.T) {
	g, built := streamed_sheet(160)
	if !testing.expect(t, built) {return}
	js: jobs.Job_System
	ready := jobs.system_init(&js, {threads = 3, allocator = runtime.heap_allocator()})
	if !testing.expect(t, ready) {return}
	defer jobs.system_destroy(&js)
	r := uploads_renderer()
	defer uploads_free(r)
	s := &r.scene
	s.pages.jobs, r.hardware_rt = &js, true
	mesh, _, added := mesh_add_over_frames(r, g, nil)
	if !testing.expect(t, added && jobs.worker_count(&js) > 1) {return}
	m := &s.meshes[mesh]
	if !testing.expect(t, m.stream != nil && m.stream.cut_missing[0] > 0) {return}
	sent: u64
	uploads_frame(t, r, max(u64), uploads_held(s), &sent)
	m.rays[0].wanted = r.frame + 1
	geometry_blas_inputs(r, true)
	e := mesh_transfer(s, u32(mesh))
	if !testing.expect(t, e != nil && e.inputs) {return}
	limit :: BLAS_DECODE_TRIANGLES / STREAM_DECODE_COST
	triangles, frames := u32(0), 0
	for !e.done && frames < 100 {
		geometry_uploads_install(r, urgent = frames == 2)
		budget := u64(UPLOAD_FRAME_BYTES)
		if frames == 0 {budget = 37 * 4} // split a triangle between copies
		if frames == 2 {budget = 2 * limit * 9 * 4}
		if !testing.expect(t, uploads_frame(t, r, budget, uploads_held(s), &sent)) {return}
		filled := u32(0)
		for range in e.ranges[:e.count] {
			if range.fill == .Inputs && range.pool == .Vertex {filled += range.filled / 9}
		}
		if frames == 2 {
			testing.expect_value(t, filled - triangles, u32(2 * limit))
		} else {
			testing.expect(t, filled - triangles <= limit)
			if frames == 1 || frames == 3 {testing.expect_value(t, filled - triangles, u32(limit))}
		}
		triangles = filled
		frames += 1
	}
	ray := m.rays[0]
	if !testing.expect(t, frames > 2 && e.done && ray.table_count > limit) {return}
	positions := mem.slice_data_cast([]Vec3, s.vertices[ray.input_vertex:][:ray.input_vertices])
	indices := s.indices[ray.input_index:][:ray.input_indices]
	for primitive, i in s.indices[ray.table_word:][:ray.table_count] {
		a, b, c := primitive_positions(g, primitive)
		for want, j in ([3]Vec3{a, b, c}) {
			at := 3 * i + j
			if !testing.expect(t, indices[at] == u32(at) && positions[at] == want) {return}
		}
	}
}

// Synchronous file meshes can reach BLAS creation without an upload slot.
// Stand in for the native allocation, keeping the actual per-frame build list.
@(test)
urgent_geometry_paces_ready_blas_inputs_across_submissions :: proc(t: ^testing.T) {
	g, built := uploads_grid(2)
	if !testing.expect(t, built) {return}
	create :: proc(_: ^rhi.Device, desc: rhi.Blas_Desc) -> rhi.Accel {
		return rhi.Accel(desc.triangle_count)
	}
	for c in ([]struct {meshes, triangles, per_frame: int}{
		{40, 65536, 4}, // over two million triangles, exact fit
		{260, 8, 128}, // tiny meshes still cost a build each
		{3, 300000, 1}, // an indivisible cut must make progress alone
		{2, 8000, 2},
	}) {
		r := uploads_renderer()
		defer uploads_free(r)
		r.hardware_rt = true
		s := &r.scene
		instances := make([]Instance_Desc, c.meshes, context.temp_allocator)
		defer for &m in s.meshes {m.rays[0].blas = 0}
		for &instance, i in instances {
			mesh, ok := mesh_add_geometry(r, g, nil)
			if !testing.expect(t, ok) {return}
			instance = {mesh = mesh, object_id = u64(i + 1), transform = 1}
			// Only the descriptor reaches the allocator, no backing GPU buffers.
			ray := &s.meshes[mesh].rays[0]
			ray.table_count, ray.input_indices = u32(c.triangles), u32(c.triangles * 3)
		}
		if !testing.expect(t, scene_given(r, instances, nil, {}, {})) {return}
		testing.expect_value(t, renderer_geometry_needs_drain(r), c.meshes > c.per_frame)
		pending := make([dynamic]rhi.Accel, context.temp_allocator)
		for left := c.meshes; left > 0; {
			geometry_uploads_install(r, urgent = true)
			clear(&pending)
			if !testing.expect(t, geometry_blases_prepare(r, &pending, create)) {return}
			if !testing.expect_value(t, len(pending), min(left, c.per_frame)) {return}
			for blas in pending {testing.expect_value(t, int(blas), c.triangles)}
			left -= len(pending)
			testing.expect_value(t, int(s.hidden_count), left)
			testing.expect_value(t, renderer_geometry_pending(r), left > 0)
			testing.expect_value(t, s.refused.blases, 0)
		}
		testing.expect(t, !renderer_geometry_needs_drain(r))
	}
}

// A device whose places for structures are all taken refuses the BLAS of a mesh, says so and not
// that its memory ran out, and the place a pose leaves shows the mesh.
@(test)
a_mesh_without_a_place_for_its_blas_takes_the_one_a_pose_leaves :: proc(t: ^testing.T) {
	g, built := uploads_grid(2)
	r := uploads_renderer()
	defer uploads_free(r)
	defer r.device = nil
	device := new(rhi.Device, context.temp_allocator)
	device.accels.items = make(type_of(device.accels.items), 2, context.temp_allocator)
	device.accels.used = 2
	r.hardware_rt = true
	s := &r.scene
	mesh, ok := mesh_add_geometry(r, g, nil)
	if !testing.expect(t, built && ok) {return}
	defer s.meshes[mesh].rays[0].blas = 0
	s.meshes[mesh].rays[0].table_count, s.meshes[mesh].rays[0].input_indices = 8, 24
	if !testing.expect(t, scene_given(r, []Instance_Desc{{mesh = mesh, object_id = 1, transform = 1}}, nil, {}, {})) {return}
	r.device = device
	create :: proc(d: ^rhi.Device, desc: rhi.Blas_Desc) -> rhi.Accel {return 0 if rhi.accels_full(d) > 0 else 7}
	pending := make([dynamic]rhi.Accel, context.temp_allocator)
	for _ in 0 ..< 2 {testing.expect(t, geometry_blases_prepare(r, &pending, create))}
	said: [1024]u8
	problem := geometry_refused_problem(r, said[:])
	testing.expect(t, len(pending) == 0 && s.hidden_count == 1 && strings.contains(problem, "holds its 2 acceleration structures"), problem)
	// The pose that goes gives its place back.
	pose := Pose_Slot{blas = 9, triangle_count = 1}
	r.device = nil
	pose_ray_release(r, &pose)
	r.device, device.accels.used = device, 1
	testing.expect(t, geometry_blases_prepare(r, &pending, create))
	testing.expect(t, len(pending) == 1 && s.hidden_count == 0 && s.meshes[mesh].rays[0].blas == 7)
	testing.expect_value(t, geometry_refused_problem(r, said[:]), "")
}

// More generated chunks than slots, each small enough to pair by bytes
// but too large to pair by build triangles. The source goes away at once.
@(test)
generated_geometry_shares_the_upload_and_build_budgets :: proc(t: ^testing.T) {
	r := uploads_renderer()
	defer uploads_free(r)
	r.hardware_rt = true
	s := &r.scene
	g, built := uploads_grid(96)
	ahead, ready := mesh_ahead_make(g, 1, false, context.allocator, generated = true)
	defer mesh_ahead_destroy(&ahead)
	if !testing.expect(t, built && ready) {return}
	COUNT :: GEOMETRY_UPLOADS + 2
	meshes: [COUNT]Mesh_Handle
	defer for mesh in meshes {if int(mesh) < len(s.meshes) {s.meshes[mesh].rays[0].blas = 0}}
	for &mesh in meshes {
		ok: bool
		mesh, ok = mesh_add_geometry(r, g, nil, &ahead)
		if !testing.expect(t, ok && mesh_uploading(r, mesh)) {return}
	}
	indices := slice.clone(ahead.indices, context.temp_allocator)
	mesh_ahead_destroy(&ahead)
	for ranges in s.pool_dirty {testing.expect_value(t, len(ranges), 0)}
	bytes := upload_bytes(&s.uploads.entries[0])
	testing.expect(t, s.uploads.waiting && 2 * bytes < UPLOAD_FRAME_BYTES)
	testing.expect(t, 2 * g.levels[0].triangle_count > BLAS_BUILD_TRIANGLES)
	total: u64
	// Leave a partial input range in flight before the full build turns.
	first := &s.uploads.entries[0]
	partial := bytes - 4
	geometry_first_draw(r, partial)
	uploads_frame(t, r, partial, uploads_held(s), &total)
	testing.expect(t, !first.done && total == partial && inputs_queued(s, u32(meshes[0])))
	for frame in 0..<COUNT - 1 {
		// The final pair can be reserved and built together only on a waiting scene's turn.
		urgent := frame == COUNT - 2
		geometry_uploads_install(r, urgent = urgent)
		geometry_blas_inputs(r, true)
		visible := 0
		for mesh in meshes {if !mesh_pending(s, u32(mesh)) {visible += 1}}
		if urgent {
			testing.expect_value(t, visible, COUNT)
		} else {
			testing.expect(t, visible == frame || visible == frame + 1)
		}
		sent: u64
		if !testing.expect(t, uploads_frame(t, r, UPLOAD_FRAME_BYTES, uploads_held(s), &sent)) {return}
		if urgent {
			testing.expect_value(t, sent, 2 * bytes)
		} else {
			testing.expect(t, sent == bytes || sent == bytes - partial)
		}
		total += sent
		builds := 0
		for mesh in meshes {
			ray := &s.meshes[mesh].rays[0]
			if ray.blas != 0 || inputs_queued(s, u32(mesh)) {continue}
			testing.expect(t, slice.equal(indices, s.indices[ray.input_index:][:ray.input_indices]))
			ray.blas = 1 // stand in for a successful native build
			builds += 1
		}
		testing.expect_value(t, builds, 2 if urgent else 1)
		geometry_uploads_retire(r)
		blas_inputs_release(r)
	}
	testing.expect_value(t, total, COUNT * bytes)
	testing.expect(t, !s.uploads.waiting && !geometry_uploads_left(s))
	for mesh in meshes {testing.expect(t, !mesh_uploading(r, mesh))}
}

@(test)
generated_meshes_waiting_for_instances_share_the_first_draw_decode_budget :: proc(t: ^testing.T) {
	r := uploads_renderer()
	defer uploads_free(r)
	r.hardware_rt = true
	s := &r.scene
	g, built := uploads_grid(80)
	ahead, ready := mesh_ahead_make(g, 1, false, context.allocator, generated = true)
	defer mesh_ahead_destroy(&ahead)
	if !testing.expect(t, built && ready) {return}
	ahead.on_show = true
	a, one := mesh_add_geometry(r, g, nil, &ahead)
	b, two := mesh_add_geometry(r, g, nil, &ahead)
	geometry_uploads_install(r)
	testing.expect(t, one && two && !geometry_uploads_left(s))
	testing.expect(t, !renderer_geometry_pending(r), "uninstanced meshes do not hold the view")
	if !testing.expect(t, scene_given(r, {
		{object_id = 1, mesh = a, transform = 1},
		{object_id = 2, mesh = b, transform = 1},
	}, nil, {}, {})) {return}
	testing.expect(t, renderer_geometry_pending(r), "instances waiting for slots")
	geometry_uploads_install(r)
	testing.expect(t, renderer_geometry_pending(r), "a generated mesh still lacks its inputs")
	testing.expect_value(t, s.hidden_count, 1)
	geometry_blas_inputs(r, true)
	sent: u64
	uploads_frame(t, r, UPLOAD_FRAME_BYTES, uploads_held(s), &sent)
	testing.expect(t, !inputs_queued(s, u32(a)) && inputs_queued(s, u32(b)))
	decoded := u32(0)
	for &e in s.uploads.entries {
		for range in e.ranges[:e.count] {
			if range.fill == .Inputs && range.pool == .Vertex {decoded += range.filled / 9}
		}
	}
	testing.expect_value(t, decoded, u32(BLAS_DECODE_TRIANGLES))
}
