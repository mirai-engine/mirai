package mirai_render

import "core:mem"
import "core:slice"
import "core:testing"
import "mirai:asset"
import "mirai:std/base"
import mm "mirai:std/math"

// A grid of quads of side cells, as a file or a job encodes it, with its coarser levels when
// levels is set: then a wave, which they keep the shape of.
@(private)
uploads_grid :: proc(cells: int, levels := false) -> (g: asset.Mesh_Geometry, ok: bool) {
	vertices := make([]asset.Vertex, (cells + 1) * (cells + 1), context.temp_allocator)
	indices := make([dynamic]u32, context.temp_allocator)
	for z in 0 ..= cells {
		for x in 0 ..= cells {
			y := f32(0.5) * f32((x * 7 + z * 3) % 5) if levels else 0
			vertices[z * (cells + 1) + x] = {position = {f32(x), y, f32(z)}, normal = mm.normal_pack({0, 1, 0})}
		}
	}
	for z in 0 ..< cells {
		for x in 0 ..< cells {
			a := u32(z * (cells + 1) + x)
			b, c, d := a + 1, a + u32(cells + 1), a + u32(cells + 2)
			append(&indices, a, c, b, b, c, d)
		}
	}
	ok = asset.mesh_chains_make({vertices = vertices}, indices[:], levels, &g, context.temp_allocator)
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
		if hardware {bytes += u64(g.triangle_count) * 48}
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
// the CPU and writes them as its ranges go, a frame's budget at a time: in
// the end they hold what a mesh added at once holds. What reads the pools on the CPU before writes all it lacks.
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
	testing.expect(t, entry.ranges[0].fill == .Bytes && entry.ranges[1].fill == .Bytes, "its blocks and its clusters wait")

	BUDGET :: 4096
	held := uploads_held(s)
	sent: u64
	for _ in 0 ..< 1000 {
		if !uploads_frame(t, r, BUDGET, held, &sent) || !entry.active {break}
		for range, at in entry.ranges[:entry.count] {
			if range.fill == .Held {continue}
			gone := range.count if at < entry.at else (entry.sent if at == entry.at else 0)
			testing.expectf(t, range.filled == gone, "range %d holds %d of %d that went", at, range.filled, gone)
		}
	}
	testing.expect(t, !mesh_upload_pending(r, request))

	a, b := s.meshes[whole], s.meshes[later]
	testing.expect(t, a.vertex_span == b.vertex_span && a.index_span == b.index_span)
	same :: proc(x, y: []$T) -> bool {return mem.compare(mem.slice_to_bytes(x), mem.slice_to_bytes(y)) == 0}
	testing.expect(t, same(s.vertices[a.vertex_word:][:a.vertex_span], s.vertices[b.vertex_word:][:b.vertex_span]), "its blocks")
	clusters := a.cluster_count * CLUSTER_WORDS
	testing.expect(t, same(s.indices[a.cluster_word:][:clusters], s.indices[b.cluster_word:][:clusters]), "its clusters")
	chains := a.chain_count * CHAIN_WORDS
	testing.expect(t, same(s.indices[a.chain_word:][:chains], s.indices[b.chain_word:][:chains]), "its chains")
	la := mem.slice_data_cast([]Gpu_Level, s.indices[a.level_word:][:a.level_count * LEVEL_WORDS])
	lb := mem.slice_data_cast([]Gpu_Level, s.indices[b.level_word:][:b.level_count * LEVEL_WORDS])
	for level, k in la {
		mine, other := level, lb[k]
		if mine.base != GPU_NONE {mine.base -= a.vertex_word;other.base -= b.vertex_word}
		testing.expectf(t, mine == other, "level %d", k)
	}
	testing.expect(t, same(s.indices[a.slot_word:][:a.slot_count], s.indices[b.slot_word:][:b.slot_count]), "its slots")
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
// axes come with it, and the stream of its levels is the one the job made,
// not a copy. So the frame takes geometry whose levels no longer hold
// together as the job saw them, and the mesh reads what the job saw.
@(test)
a_mesh_taken_with_what_a_job_made_ahead_walks_none_of_its_geometry :: proc(t: ^testing.T) {
	g, built := uploads_grid(160, levels = true)
	if !testing.expect(t, built) {return}
	ahead, made := mesh_ahead_make(g, 1, true, context.allocator)
	defer mesh_ahead_destroy(&ahead)
	if !testing.expect(t, made && ahead.stream != nil && ahead.slots == 1, "a mesh some levels of which stream") {return}
	stream, axes := ahead.stream, ahead.slab_axes
	taken := g
	taken.levels = slice.clone(g.levels, context.temp_allocator)
	taken.levels[taken.chains[0].first_level + 1].error = taken.levels[taken.chains[0].first_level].error
	testing.expect(t, !mesh_geometry_check(taken, 1), "a coarser level no coarser than the one before")
	r := uploads_renderer()
	defer uploads_free(r)
	s := &r.scene
	handle, request, added := mesh_add_over_frames(r, taken, nil, &ahead)
	if !testing.expect(t, added, "the frame does not check it again") {return}
	m := s.meshes[handle]
	testing.expect(t, m.stream == stream && ahead.stream == nil, "it takes the stream of the job")
	testing.expect(t, m.slab_axes == axes)
	held := uploads_held(s)
	sent: u64
	for _ in 0 ..< 1000 {if !uploads_frame(t, r, UPLOAD_FRAME_BYTES, held, &sent) {break}}
	testing.expect(t, !mesh_upload_pending(r, request))
	levels := mem.slice_data_cast([]Gpu_Level, s.indices[m.level_word:][:m.level_count * LEVEL_WORDS])
	for l, k in ahead.made.levels {testing.expectf(t, levels[k].error == l.error, "level %d has the error the job saw", k)}
	meshes_clear(r)
	testing.expect(t, len(s.levels.streamed) == 0 && s.levels.held == 0)
}

// The levels of streamed meshes a frame loads stay within the staging of the
// loads (LEVEL_LOAD_WORDS) and go to the GPU alone: their rows name them, the
// publication copies them from the staging, the CPU never writes their ranges
// of the vertex pool, and a reader on the CPU meets them decoded from their
// compressed blocks as the whole mesh holds them. What does not fit waits for
// the frames after.
@(test)
the_levels_a_frame_loads_go_from_the_staging_to_the_gpu_alone :: proc(t: ^testing.T) {
	r := uploads_renderer()
	defer uploads_free(r)
	s := &r.scene
	g, built := uploads_grid(160, levels = true)
	if !testing.expect(t, built) {return}
	whole, made := mesh_made_build(g, context.allocator, whole = true)
	if !testing.expect(t, made) {return}
	defer mesh_made_destroy(&whole)
	handles: [12]Mesh_Handle
	for &handle in handles {
		added: bool
		handle, added = mesh_add_geometry(r, g, nil)
		if !testing.expect(t, added && s.meshes[handle].stream != nil, "a mesh some levels of which stream") {return}
	}
	same :: proc(x, y: []u8) -> bool {return len(x) == len(y) && mem.compare(x, y) == 0}
	st := &s.levels
	loaded, waited := 0, false
	for frame in 0 ..< 64 {
		for handle in handles {mesh_ask_whole(s, s.meshes[handle])}
		levels_update(r, 0)
		testing.expectf(t, st.loaded_bytes <= LEVEL_LOAD_WORDS * 4, "frame %d loads %d bytes", frame, st.loaded_bytes)
		copies := make([dynamic]Geometry_Copy, context.temp_allocator)
		testing.expect(t, levels_copies_add(r, &copies, len(s.vertices)))
		if !testing.expect_value(t, len(copies), st.load_count) {return}
		for load, k in st.loads[:st.load_count] {
			words := load.stream.words[load.level]
			want := slice_bytes(whole.root[whole.levels[load.level].base:][:words])
			testing.expect(t, copies[k].offset == u64(load.base) * 4 && same(copies[k].bytes, want), "the publication copies it from the staging")
			testing.expect(t, !same(slice_bytes(s.vertices[load.base:][:words]), want), "the CPU never writes its range")
			p := record_pooled(s, s.meshes[load.stream.mesh])
			testing.expect(t, p.levels[load.level].base == load.base, "its row names it")
			testing.expect(t, same(slice_bytes(pooled_level_block(p, load.level)), want), "a reader on the CPU decodes it")
		}
		levels_copies_sent(r, len(s.vertices))
		testing.expect_value(t, st.load_count, 0)
		loaded += int(st.loaded)
		waited ||= st.waiting > 0
		if st.requested == 0 {break}
	}
	testing.expect(t, waited, "a frame leaves what does not fit to the next")
	testing.expect(t, loaded > 0 && st.requested == 0, "every level asked for loads over frames")
}

// Deferred native inputs stay with their mesh through the build. Their
// decoded positions and indices match those of an immediate publication.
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
	for frame in ([]bool{false, true}) {
		r := uploads_renderer()
		defer uploads_free(r)
		r.hardware_rt = true
		s := &r.scene
		big: Mesh_Handle
		if frame {
			ahead, ready := mesh_ahead_make(big_grid, 1, false, context.allocator)
			defer mesh_ahead_destroy(&ahead)
			if !testing.expect(t, ready) {return}
			big, _, _ = mesh_add_over_frames(r, big_grid, nil, &ahead)
			price := mesh_add_bytes(&ahead, 1, true)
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
		for ; frames < 100 && uploads_frame(t, r, UPLOAD_FRAME_BYTES / 2, held, &sent); frames += 1 {}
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
