package mirai_render

import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:testing"
import "mirai:asset"
import mm "mirai:std/math"

// A bumpy sheet of side cells as a file holds it: a DAG with pages out of
// its root and the LZ block of each page in page_data.
@(private)
streamed_sheet :: proc(side: int) -> (g: asset.Mesh_Geometry, ok: bool) {
	vertices := make([dynamic]asset.Vertex, context.temp_allocator)
	indices := make([dynamic]u32, context.temp_allocator)
	for z in 0 ..= side {
		for x in 0 ..= side {
			y := 0.3 * math.sin(f32(x) * 0.4) * math.cos(f32(z) * 0.3)
			uv := [2]f32{f32(x), f32(z)} / f32(side)
			append(&vertices, asset.Vertex{position = {f32(x), y, f32(z)}, normal = mm.normal_pack({0, 1, 0}), uv = uv, uv1 = uv.yx * 2, color = mm.rgba8_pack({uv.x, uv.y, 0.5, 1}), tangent = mm.tangent_pack({1, 0, 0}, 1)})
		}
	}
	row := u32(side + 1)
	for z in 0 ..< u32(side) {
		for x in 0 ..< u32(side) {
			a := z * row + x
			append(&indices, a, a + row, a + 1, a + 1, a + row, a + row + 1)
		}
	}
	if !asset.mesh_build_dag({vertices = vertices[:], flags = {.Has_Colors, .Has_Uv1}}, indices[:], &g, context.temp_allocator) {return}
	if !asset.mesh_pages_pack(&g, context.temp_allocator) {return}
	return g, g.root_page > 0
}

// A renderer without a device whose region grows to units.
@(private = "file")
streamed_renderer :: proc(r: ^Renderer, units: int) {
	r.allocator = context.allocator
	r.settings = DEFAULT_SETTINGS
	r.settings.page_pool_bytes = u64(units) * PAGE_UNIT_WORDS * 4
	scene_init(r)
}

// The free units of the region taken by no page: what loads next evicts.
@(private = "file")
region_fill :: proc(st: ^Pages_State) {
	for unit in 0 ..< st.unit_count {
		if st.masks[unit / PAGE_BLOCK_UNITS] & (1 << (unit % PAGE_BLOCK_UNITS)) == 0 {page_units_mark(st, unit, 1, true)}
	}
}

// Whether the CPU wrote no word of the region: no range of the vertex pool
// it uploads goes into it.
@(private = "file")
region_untouched :: proc(s: ^Scene_State) -> bool {
	end := s.pages.region + s.pages.unit_count * PAGE_UNIT_WORDS
	for range in s.pool_dirty[.Vertex] {
		if range.first < end && range.first + range.count > s.pages.region {return false}
	}
	return true
}

// The decoded block of a page, as a file holds it.
@(private = "file")
page_block :: proc(t: ^testing.T, g: asset.Mesh_Geometry, page: u32) -> []u32 {
	block := make([]u32, asset.MESH_PAGE_WORDS, context.temp_allocator)
	scratch := make([]u8, asset.MESH_PAGE_SCRATCH_BYTES, context.temp_allocator)
	decoder: asset.Stream_Decoder
	testing.expect_value(t, asset.stream_decoder_init(&decoder), asset.Error.None)
	defer asset.stream_decoder_destroy(&decoder)
	testing.expect_value(t, asset.mesh_page_decode(g.flags, g.pages[page], g.page_data, scratch, block, &decoder), asset.Error.None)
	return block[:g.pages[page].words]
}

// A page loaded this frame waits in the staging with its decoded block, for
// the publication to copy to its units.
@(private = "file")
page_staged :: proc(st: ^Pages_State, mesh, page: u32, block: []u32) -> bool {
	for u in st.uploads[:st.upload_count] {
		if u.mesh != mesh || u.page != page {continue}
		return int(u.words) == len(block) && mem.compare(mem.slice_to_bytes(st.staged[u.first:][:u.words]), mem.slice_to_bytes(block)) == 0
	}
	return false
}

// The pages out of the root whose parents are all in parents_from on: with
// parents_from the root, those the root alone lets load.
@(private = "file")
pages_under :: proc(stream: ^Mesh_Stream, inside: proc(stream: ^Mesh_Stream, page: u32) -> bool) -> [dynamic]u32 {
	found := make([dynamic]u32, context.temp_allocator)
	for page in 0 ..< stream.root {
		parents := page_parents(stream, page)
		if len(parents) == 0 {continue}
		all := true
		for parent in parents {all &&= inside(stream, parent)}
		if all {append(&found, page)}
	}
	return found
}

@(private = "file")
in_root :: proc(stream: ^Mesh_Stream, page: u32) -> bool {return page >= stream.root}

@(test)
page_feedback_must_cover_the_last_refinement :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	r.settings = DEFAULT_SETTINGS
	st := &r.scene.pages
	draw: u64
	r.frame = 10
	testing.expect(t, !renderer_pages_settling(r, &draw), "no streamed mesh")
	st.pages_out, st.units_out, st.unit_count, st.request_capacity = 12, 48, PAGE_BLOCK_UNITS, PAGE_REQUEST_START
	for c in ([]struct {frame, feedback: u64, requested, dropped: u32, wait: bool}{
		{10, 8, 0, 0, true}, // no feedback from this view yet
		{11, 9, 0, 0, true},
		{12, 10, 1, 0, true}, // a parent loaded
		{13, 11, 0, 0, true}, // the same request, already resident
		{14, 12, 1, 0, true}, // its child loaded
		{15, 13, 0, 0, true},
		{16, 14, 0, 1, true}, // the request table grew and discarded its readbacks
		{17, 14, 0, 0, true},
		{18, 16, 0, 0, false},
	}) {
		r.frame, st.feedback_frame, st.requested, st.dropped = c.frame, c.feedback, c.requested, c.dropped
		testing.expectf(t, renderer_pages_settling(r, &draw) == c.wait, "frame %d", c.frame)
	}
	st.short, st.dropped = 1, 1
	testing.expect(t, renderer_pages_settling(r, &draw), "the region can still grow")
	r.settings.page_pool_bytes = PAGE_BLOCK_UNITS * PAGE_UNIT_WORDS * 4
	testing.expect(t, !renderer_pages_settling(r, &draw), "no space left at the budget")
	st.short, st.dropped, st.pages_out, st.pages_held = 0, 0, 1, 1
	testing.expect(t, !renderer_pages_settling(r, &draw), "all pages resident")
}

// Whether the decoded whole of a mesh, its pages out of the pools read from
// their compressed blocks, is the geometry it was given.
@(private = "file")
decodes_as_given :: proc(t: ^testing.T, r: ^Renderer, handle: Mesh_Handle, g: asset.Mesh_Geometry) -> bool {
	decoded, ok := record_decode(&r.scene, r.scene.meshes[handle], context.temp_allocator)
	if !testing.expect(t, ok, "the mesh decodes whole") {return false}
	same :: proc(a, b: []$T) -> bool {return len(a) == len(b) && mem.compare(mem.slice_to_bytes(a), mem.slice_to_bytes(b)) == 0}
	return testing.expect(t, same(decoded.clusters, g.clusters) && same(decoded.vertices, g.vertices) && same(decoded.uv1s, g.uv1s) &&
		same(decoded.colors, g.colors) && same(decoded.triangles, g.triangles), "decoded whole, the mesh has the arrays it was given")
}

// A mesh of a file keeps its root in its block and its other pages out of
// the pools, and reads whole all the same; a page that loads takes the units
// its words need, its decoded block waits in the staging for the
// publication, the CPU writes no word of the region, and the mesh that goes
// frees its units and its loads.
@(test)
a_streamed_mesh_keeps_its_root_and_loads_its_other_pages_into_units :: proc(t: ^testing.T) {
	g, built := streamed_sheet(160)
	if !testing.expect(t, built, "the sheet has pages out of its root") {return}
	r:=new(Renderer);defer free(r)
	streamed_renderer(r, 32)
	defer scene_destroy(r)
	handle, added := mesh_add_geometry(r, g, {0})
	if !testing.expect(t, added) {return}
	s := &r.scene
	m := s.meshes[handle]
	stream := m.stream
	if !testing.expect(t, stream != nil && m.flags & MESH_FLAG_STREAMED != 0, "the mesh streams") {return}
	testing.expect(t, s.pages.unit_count > 0 && s.pages.unit_count == pages_units_most(r), "the region holds what the budget and the mesh allow")
	stored: u32
	for page, k in record_pooled(s, m).pages {
		testing.expectf(t, (page.base == GPU_NONE) == (u32(k) < g.root_page), "page %d is in the pools only in the root", k)
		if u32(k) >= g.root_page {stored += g.pages[k].words}
	}
	testing.expect_value(t, m.vertex_span, stored)
	decodes_as_given(t, r, handle, g)

	frontier := pages_under(stream, in_root)
	if !testing.expect(t, len(frontier) > 0, "some page has its parents in the root") {return}
	page := frontier[0]
	requests := []Page_Request{{mesh = u32(handle), page = page, priority = 2}}
	testing.expect_value(t, pages_load(r, requests), 1)
	unit := stream.units[page]
	if !testing.expect(t, unit != PAGE_UNIT_NONE) {return}
	m = s.meshes[handle]
	base := record_pooled(s, m).pages[page].base
	testing.expect_value(t, base, s.pages.region + unit * PAGE_UNIT_WORDS)
	testing.expect_value(t, s.pages.units_held, page_units(g.pages[page].words))
	testing.expect_value(t, s.pages.pages_held, 1)
	testing.expect(t, page_staged(&s.pages, u32(handle), page, page_block(t, g, page)), "the staging holds the decoded block of the page")
	testing.expect(t, region_untouched(s), "the CPU writes no word of the region")
	for parent in page_parents(stream, page) {testing.expect_value(t, stream.children[parent], 1)}
	decodes_as_given(t, r, handle, g)

	testing.expect(t, mesh_remove(r, handle))
	testing.expect_value(t, s.pages.units_held, 0)
	testing.expect_value(t, s.pages.pages_held, 0)
	testing.expect_value(t, s.pages.upload_count, 0)
	testing.expect_value(t, len(s.pages.open[0]), int(s.pages.unit_count / PAGE_BLOCK_UNITS))
	testing.expect_value(t, len(s.pages.streamed), 0)
	for held in s.pages.units {testing.expect_value(t, held.mesh, GPU_NONE)}
}

// The far mesh of a section, made in memory (asset.mesh_build_far), streams
// as a mesh of a file: its root in its block, its other pages into units
// from the blocks it carries, and its coarsest ray cut of the root alone.
@(test)
a_far_mesh_made_in_memory_streams_as_a_mesh_of_a_file :: proc(t: ^testing.T) {
	sheet, built := streamed_sheet(96)
	if !testing.expect(t, built) {return}
	parts := [2]asset.Far_Part{{geometry = sheet, placement = Mat4(1)}, {geometry = sheet, placement = linalg.matrix4_translate_f32({200, 0, 0})}}
	for &part in parts {part.materials[0] = {base_color = {0.5, 0.5, 0.5, 1}, roughness = 0.5}}
	g: asset.Mesh_Geometry
	if !testing.expect(t, asset.mesh_build_far(parts[:], 0, &g, context.temp_allocator)) {return}
	if !testing.expect(t, g.root_page > 0 && len(g.page_data) > 0, "the far mesh has pages out of its root and their blocks") {return}
	r := new(Renderer);defer free(r)
	streamed_renderer(r, 32)
	defer scene_destroy(r)
	handle, added := mesh_add_geometry(r, g, {0})
	if !testing.expect(t, added) {return}
	s := &r.scene
	m := s.meshes[handle]
	stream := m.stream
	if !testing.expect(t, stream != nil && m.flags & MESH_FLAG_STREAMED != 0 && m.flags & MESH_FLAG_SURFACE != 0, "the far mesh streams") {return}
	stored: u32
	for page, k in record_pooled(s, m).pages {
		testing.expectf(t, (page.base == GPU_NONE) == (u32(k) < g.root_page), "page %d is in the pools only in the root", k)
		if u32(k) >= g.root_page {stored += g.pages[k].words}
	}
	testing.expect_value(t, m.vertex_span, stored)
	testing.expect(t, m.ray_count > 1 && stream.cut_missing[ray_cut_always(m)] == 0, "rays always trace its coarsest cut, of the root")
	decodes_as_given(t, r, handle, g)
	decoded, _ := record_decode(&r.scene, m, context.temp_allocator)
	testing.expect(t, mem.compare(mem.slice_to_bytes(decoded.surfaces), mem.slice_to_bytes(g.surfaces)) == 0 && len(decoded.surfaces) == len(g.surfaces), "and its surfaces")

	frontier := pages_under(stream, in_root)
	if !testing.expect(t, len(frontier) > 0) {return}
	page := frontier[0]
	testing.expect_value(t, pages_load(r, []Page_Request{{mesh = u32(handle), page = page, priority = 2}}), 1)
	if !testing.expect(t, stream.units[page] != PAGE_UNIT_NONE) {return}
	testing.expect(t, page_staged(&s.pages, u32(handle), page, page_block(t, g, page)), "the staging holds the decoded block of the page")
	testing.expect(t, region_untouched(s), "the CPU writes no word of the region")
	decodes_as_given(t, r, handle, g)
	testing.expect(t, mesh_remove(r, handle))
	testing.expect_value(t, s.pages.units_held, 0)
}

// Requests load once each, the most wanted first, and the units a page
// takes are free ones, else those of the page drawn least recently, never
// one drawn within PAGE_KEEP frames, one with children in the pools or a
// parent of the page that asks.
@(test)
pages_load_the_most_wanted_once_into_free_then_least_recent_units :: proc(t: ^testing.T) {
	g, built := streamed_sheet(160)
	if !testing.expect(t, built) {return}
	r:=new(Renderer);defer free(r)
	streamed_renderer(r, 4 * PAGE_BLOCK_UNITS)
	defer scene_destroy(r)
	h1, added1 := mesh_add_geometry(r, g, {0})
	h2, added2 := mesh_add_geometry(r, g, {0})
	if !testing.expect(t, added1 && added2) {return}
	s := &r.scene
	s1, s2 := s.meshes[h1].stream, s.meshes[h2].stream
	m1, m2 := u32(h1), u32(h2)
	// A page, a page of no more units whose one parent is that one (it takes
	// the units that one gives up), and one whose one parent is that other.
	a, b, c := PAGE_UNIT_NONE, PAGE_UNIT_NONE, PAGE_UNIT_NONE
	only :: proc(stream: ^Mesh_Stream, page, parent: u32) -> bool {
		parents := page_parents(stream, page)
		return len(parents) == 1 && parents[0] == parent
	}
	search: for first in 0 ..< s1.root {
		for page in 0 ..< s1.root {
			if !only(s1, page, first) || page_units(s1.pages[page].words) > page_units(s1.pages[first].words) {continue}
			for child in 0 ..< s1.root {if only(s1, child, page) {a, b, c = first, page, child;break search}}
		}
	}
	if !testing.expect(t, c != PAGE_UNIT_NONE, "a chain of three pages, the second of no more units than the first") {return}
	// The ancestors of the first are in the pools of both meshes: with
	// children there, they give their units up to none of these pages.
	for m in ([2]u32{m1, m2}) {
		for _ in 0 ..< s1.root {
			if page_parents_resident(s.meshes[m].stream, a) {break}
			pages_load(r, []Page_Request{{m, a, 1, 0}})
		}
	}
	if !testing.expect(t, page_parents_resident(s1, a) && page_parents_resident(s2, a) && !page_resident(s1, a), "the ancestors of the first page are in the pools") {return}
	s.pages.requested = 0
	resident :: proc(r: ^Renderer, mesh, page: u32) -> bool {return page_resident(r.scene.meshes[mesh].stream, page)}
	stamp :: proc(r: ^Renderer, mesh, page: u32, frame: u64) {r.scene.pages.units[r.scene.meshes[mesh].stream.units[page]].stamp = frame}

	// What is no page out of the pools counts not at all, and one whose parents
	// are not there waits.
	r.frame = 100
	requests := []Page_Request{{m1, a, 9, 0}, {m1, s1.root, 50, 0}, {m2 + 7, a, 50, 0}, {m1, c, 50, 0}, {m2, a, 5, 0}}
	testing.expect_value(t, pages_load(r, requests), 2)
	testing.expect_value(t, s.pages.requested, 3)
	testing.expect(t, resident(r, m1, a) && resident(r, m2, a) && !resident(r, m1, c), "free units take the pages whose parents are there")
	// The rest of the region holds what no page gives up.
	region_fill(&s.pages)

	// Pages drawn within PAGE_KEEP frames keep their units.
	s.pages.dropped = 0
	testing.expect_value(t, pages_load(r, []Page_Request{{m2, b, 1, 0}}), 0)
	testing.expect(t, s.pages.dropped > 0, "the page found no room")

	// Past them, the least recently drawn gives its units up.
	r.frame += 10 * PAGE_KEEP
	stamp(r, m1, a, 10);stamp(r, m2, a, 20)
	testing.expect_value(t, pages_load(r, []Page_Request{{m2, b, 1, 0}}), 1)
	testing.expect(t, !resident(r, m1, a) && resident(r, m2, a) && resident(r, m2, b), "the page of the first mesh, drawn first, left")
	testing.expect_value(t, record_pooled(s, s.meshes[h1]).pages[a].base, GPU_NONE)
	testing.expect_value(t, s2.children[a], 1)

	// A page with children in the pools keeps its units.
	r.frame += 10 * PAGE_KEEP
	stamp(r, m2, a, 10);stamp(r, m2, b, 20)
	testing.expect_value(t, pages_load(r, []Page_Request{{m1, a, 1, 0}}), 1)
	testing.expect(t, resident(r, m2, a) && !resident(r, m2, b) && resident(r, m1, a), "the child left, not its parent")
	testing.expect_value(t, s2.children[a], 0)
	testing.expect_value(t, record_pooled(s, s.meshes[h2]).pages[b].base, GPU_NONE)

	// The parent of the page that asks keeps its units.
	r.frame += 10 * PAGE_KEEP
	stamp(r, m2, a, 10);stamp(r, m1, a, 20)
	testing.expect_value(t, pages_load(r, []Page_Request{{m2, b, 1, 0}}), 1)
	testing.expect(t, resident(r, m2, a) && resident(r, m2, b) && !resident(r, m1, a), "the parent stayed")
}

// Of the pages a frame wants, the decoded words it loads stay within
// PAGE_LOAD_WORDS once a page loaded.
@(test)
a_frame_loads_pages_up_to_its_budget_of_words :: proc(t: ^testing.T) {
	g, built := streamed_sheet(220)
	if !testing.expect(t, built) {return}
	r:=new(Renderer);defer free(r)
	streamed_renderer(r, PAGE_UNITS_START)
	defer scene_destroy(r)
	handle, added := mesh_add_geometry(r, g, {0})
	if !testing.expect(t, added) {return}
	stream := r.scene.meshes[handle].stream
	// Every page out of the root, the coarsest most wanted: a page loads after its parents in the same frame.
	requests := make([]Page_Request, stream.root, context.temp_allocator)
	total := 0
	for page in 0 ..< stream.root {
		requests[page] = {mesh = u32(handle), page = page, priority = f32(page)}
		total += int(stream.pages[page].words)
	}
	if !testing.expectf(t, total > PAGE_LOAD_WORDS, "the pages out of the root (%d words) pass the budget", total) {return}
	loaded := pages_load(r, requests)
	words := 0
	for page in 0 ..< stream.root {if stream.units[page] != PAGE_UNIT_NONE {words += int(stream.pages[page].words)}}
	testing.expectf(t, loaded > 1 && words <= PAGE_LOAD_WORDS, "%d pages of %d words load in a frame", loaded, words)
	testing.expect(t, int(r.scene.pages.loaded) == loaded)
}

// An instance traces the cut its distance asks for only once its pages are
// all in the pools; until then the nearest it can on the way to the
// coarsest, which a streamed mesh always has.
@(test)
the_ray_cut_of_a_streamed_mesh_falls_back_toward_the_coarsest :: proc(t: ^testing.T) {
	g, built := streamed_sheet(160)
	if !testing.expect(t, built) {return}
	r:=new(Renderer);defer free(r)
	streamed_renderer(r, 4 * PAGE_BLOCK_UNITS)
	defer scene_destroy(r)
	handle, added := mesh_add_geometry(r, g, {0})
	if !testing.expect(t, added) {return}
	s := &r.scene
	m := &s.meshes[handle]
	if !testing.expect(t, m.ray_count > 1, "the sheet has coarser ray cuts") {return}
	always := ray_cut_always(m^)
	testing.expect_value(t, always, int(m.ray_count) - 1)
	testing.expect_value(t, m.stream.cut_missing[always], 0)
	testing.expect(t, m.stream.cut_missing[0] > 0, "level 0 has pages out of the root")
	scene_given(r, []Instance_Desc{{object_id = 1, mesh = handle, transform = Mat4(1)}}, nil, {}, {})
	cut :: proc(s: ^Scene_State) -> int {return int(s.instances[0].meta.x >> INSTANCE_RAY_SHIFT & 3)}
	testing.expect_value(t, cut(s), always)
	eye := (m.bounds_min + m.bounds_max) * 0.5
	ray_cuts_update(r, eye)
	traceable := always
	for k := always; k >= 0; k -= 1 {
		if m.stream.cut_missing[k] != 0 {break}
		traceable = k
	}
	testing.expect_value(t, cut(s), traceable)
	testing.expect(t, m.rays[0].wanted > 0, "the instance wants level 0")
	// Once its pages are there, the instance traces it.
	m.stream.cut_missing[0] = 0
	s.ray_cuts_stale = true
	ray_cuts_update(r, eye)
	testing.expect_value(t, cut(s), 0)
}


// The inputs of the BLAS of a cut whose pages are out of the pools come from
// their compressed blocks: the corners of each triangle as the mesh has them.
@(test)
blas_inputs_of_a_cut_out_of_the_pools_decode_its_pages :: proc(t: ^testing.T) {
	g, built := streamed_sheet(160)
	if !testing.expect(t, built) {return}
	r:=new(Renderer);defer free(r)
	streamed_renderer(r, 2 * PAGE_BLOCK_UNITS)
	defer scene_destroy(r)
	r.hardware_rt = true
	handle, added := mesh_add_geometry(r, g, {0})
	if !testing.expect(t, added) {return}
	s := &r.scene
	m := &s.meshes[handle]
	testing.expect(t, !ray_cut_wanted(r, m^, 0) && ray_cut_wanted(r, m^, ray_cut_always(m^)), "a streamed mesh builds its coarsest cut alone")
	m.rays[0].wanted = r.frame + 1
	if _, ok := blas_inputs_add(r, m); !testing.expect(t, ok) {return}
	ray := m.rays[0]
	if !testing.expect(t, ray.input_vertices == ray.table_count * 9 && ray.table_count > 0) {return}
	positions := s.vertices[ray.input_vertex:][:ray.input_vertices]
	for primitive, k in s.indices[ray.table_word:][:ray.table_count] {
		a, b, c := primitive_positions(g, primitive)
		for want, corner in ([3]Vec3{a, b, c}) {
			at := k * 9 + corner * 3
			got := transmute(Vec3)[3]u32{positions[at], positions[at + 1], positions[at + 2]}
			if got != want {testing.expectf(t, false, "corner %d of primitive %d is %v, not %v", corner, k, got, want);return}
		}
	}
}

// A page asked for whose parents are not all in the pools brings, in its
// place, a missing parent whose own parents are: the request does not stay
// stuck because the view drew only one of its parents.
@(test)
a_page_whose_parents_are_missing_brings_its_parents_first :: proc(t: ^testing.T) {
	g, built := streamed_sheet(256)
	if !testing.expect(t, built, "the sheet has pages out of its root") {return}
	r:=new(Renderer);defer free(r)
	streamed_renderer(r, 4 * PAGE_UNITS_START)
	defer scene_destroy(r)
	handle, added := mesh_add_geometry(r, g, {0})
	if !testing.expect(t, added) {return}
	stream := r.scene.meshes[handle].stream
	// The deepest page of a chain whose ancestors out of the root are all missing.
	deep := asset.MESH_PAGE_NONE
	for page in 0 ..< stream.root {
		for parent in page_parents(stream, page) {if parent < stream.root {deep = page;break}}
		if deep != asset.MESH_PAGE_NONE {break}
	}
	if !testing.expect(t, deep != asset.MESH_PAGE_NONE, "some page has a parent out of the root") {return}
	for _ in 0 ..< 64 {
		if page_resident(stream, deep) {break}
		testing.expect(t, pages_load(r, []Page_Request{{mesh = u32(handle), page = deep, priority = 1}}) > 0, "each frame loads an ancestor or the page")
	}
	testing.expect(t, page_resident(stream, deep) && page_parents_resident(stream, deep), "the page arrives after its parents")
}

// The region starts at what the streamed meshes can take and grows,
// between frames, after one whose pages found no room: the pages in it keep
// their units and their entries point into the new region, which the
// publication fills by moving the one before on the GPU, and grows no more
// until it did; nothing else placed in the pools moves.
@(test)
the_page_region_grows_from_what_the_views_ask_for_and_nothing_placed_moves :: proc(t: ^testing.T) {
	small, built_small := streamed_sheet(96)
	big, built_big := streamed_sheet(160)
	if !testing.expect(t, built_small && built_big, "the sheets have pages out of their root") {return}
	r := new(Renderer);defer free(r)
	streamed_renderer(r, PAGE_UNITS_MAX)
	defer scene_destroy(r)
	s := &r.scene
	st := &s.pages
	h1, added1 := mesh_add_geometry(r, small, {0})
	if !testing.expect(t, added1) {return}
	first := st.unit_count
	wanted := (s.meshes[h1].stream.units_out + PAGE_BLOCK_UNITS - 1) / PAGE_BLOCK_UNITS * PAGE_BLOCK_UNITS
	testing.expectf(t, first == min(wanted, PAGE_UNITS_START), "the region starts at what the mesh can take: %d units for %d", first, wanted)
	h2, added2 := mesh_add_geometry(r, big, {0})
	if !testing.expect(t, added2) {return}
	testing.expect_value(t, st.unit_count, first)
	placed := [2]Mesh_Handle{h1, h2}
	at: [2]u32
	blocks: [2][]u32
	for h, k in placed {
		m := s.meshes[h]
		at[k] = m.vertex_word
		blocks[k] = make([]u32, m.vertex_span, context.temp_allocator)
		copy(blocks[k], s.vertices[m.vertex_word:][:m.vertex_span])
	}
	stream := s.meshes[h2].stream
	if !testing.expectf(t, stream.units_out > first, "more units ask than the region holds: %d for %d", stream.units_out, first) {return}
	// Every page out of the root, the coarsest most wanted.
	frontier := make([]u32, stream.root, context.temp_allocator)
	for &page, k in frontier {page = u32(k)}
	ask :: proc(handle: Mesh_Handle, pages: []u32) -> []Page_Request {
		requests := make([]Page_Request, len(pages), context.temp_allocator)
		for page, k in pages {requests[k] = {mesh = u32(handle), page = page, priority = f32(page)}}
		return requests
	}
	// Within PAGE_KEEP frames no page gives its units up.
	r.frame = 10
	for frames := 0; st.short == 0 && frames < len(frontier); frames += 1 {
		pages_load(r, ask(h2, frontier[:]))
		r.frame += 1
	}
	if !testing.expectf(t, st.short > 0 && st.short_units > 0, "the pages fill the region and some find no room: %d short", st.short) {return}
	kept := make(map[u32]u32, context.temp_allocator)
	for page in frontier {if stream.units[page] != PAGE_UNIT_NONE {kept[page] = stream.units[page]}}
	before := st.region
	short, short_units := st.short, st.short_units
	for budget in ([]Residency_Budget{{limited = true, tight = true}, {limited = true, replacement = 1}}) {
		r.budget = budget
		pages_region_need(r)
		testing.expect(t, st.unit_count == first && !st.refused)
		st.short, st.short_units = short, short_units
	}
	r.budget = {limited = true, replacement = 256 << 20}
	r.textures.residency.uploads[0] = {active = true, bytes = r.budget.replacement}
	pages_region_need(r)
	testing.expect(t, st.unit_count == first && !st.refused)
	st.short, st.short_units = short, short_units
	r.textures.residency.uploads[0] = {}
	// What it grows past its own comes out of the pool of the textures.
	r.settings.page_pool_shared = r.settings.page_pool_bytes - u64(first) * PAGE_UNIT_WORDS * 4
	r.settings.texture_pool_megabytes = 64
	defer r.settings.page_pool_shared, r.settings.texture_pool_megabytes = 0, 0
	testing.expect_value(t, pages_shared_bytes(r), 0)
	whole, _ := texture_pool_room(r)
	r.textures.residency.retarget = false
	pages_region_need(r)
	taken := u64(st.unit_count - first) * PAGE_UNIT_WORDS * 4
	left, _ := texture_pool_room(r)
	testing.expectf(t, pages_shared_bytes(r) == taken && whole - left == min(taken, whole) && r.textures.residency.retarget, "the textures give up %d bytes, not %d", taken, whole - left)
	testing.expectf(t, st.unit_count > first && st.unit_count <= pages_units_most(r) && st.short == 0, "the region grew from %d to %d units, within %d", first, st.unit_count, pages_units_most(r))
	testing.expect(t, st.move == Page_Move{before, first * PAGE_UNIT_WORDS}, "the publication moves the region before into the new one")
	testing.expect(t, region_untouched(s), "the CPU writes no word of the region")
	for page, unit in kept {
		base := record_pooled(s, s.meshes[h2]).pages[page].base
		testing.expectf(t, stream.units[page] == unit && base == st.region + unit * PAGE_UNIT_WORDS, "page %d is at its unit %d of the new region", page, unit)
	}
	for h, k in placed {
		m := s.meshes[h]
		testing.expectf(t, m.vertex_word == at[k] && mem.compare(mem.slice_to_bytes(s.vertices[m.vertex_word:][:m.vertex_span]), mem.slice_to_bytes(blocks[k])) == 0, "mesh %d stays where it was placed", k)
	}
	grown := st.unit_count
	st.short, st.short_units = short, short_units
	pages_region_need(r)
	testing.expect(t, st.unit_count == grown && st.short == short, "until the publication moved it, the region waits")
	st.move = {}
	testing.expect(t, pages_load(r, ask(h2, frontier[:])) > 0, "the pages that waited load")
	decodes_as_given(t, r, h2, big)
	decodes_as_given(t, r, h1, small)
}

// A page takes the units its words need within one block: at an offset of a
// multiple of them first, so that runs of two stay whole, in a block some
// page holds before an empty one, and free units come back to their block.
@(test)
pages_pack_into_the_units_of_blocks :: proc(t: ^testing.T) {
	for c in ([]struct {mask: u8, units, at: u32}{
		{0b0000, 1, 0}, {0b0001, 1, 1}, {0b0111, 1, 3}, {0b1111, 1, PAGE_BLOCK_UNITS},
		{0b0000, 2, 0}, {0b0001, 2, 2}, {0b0100, 2, 0}, {0b1001, 2, 1}, {0b0101, 2, PAGE_BLOCK_UNITS},
		{0b0000, 3, 0}, {0b0001, 3, 1}, {0b0010, 3, PAGE_BLOCK_UNITS}, {0b1000, 3, 0},
		{0b0000, 4, 0}, {0b1000, 4, PAGE_BLOCK_UNITS},
	}) {
		testing.expectf(t, page_block_fit(c.mask, c.units) == c.at, "%d units in a block of mask %04b: at %d, not %d", c.units, c.mask, page_block_fit(c.mask, c.units), c.at)
	}
	for c in ([]struct {words, units: u32}{{1, 1}, {PAGE_UNIT_WORDS, 1}, {PAGE_UNIT_WORDS + 1, 2}, {3 * PAGE_UNIT_WORDS, 3}, {asset.MESH_PAGE_WORDS, PAGE_BLOCK_UNITS}}) {
		testing.expectf(t, page_units(c.words) == c.units, "a page of %d words takes %d units", c.words, c.units)
	}
	BLOCKS :: 4
	st: Pages_State
	st.unit_count = BLOCKS * PAGE_BLOCK_UNITS
	masks: [BLOCKS]u8
	listed: [BLOCKS]u32
	st.masks, st.listed = masks[:], listed[:]
	for &list in st.open {list = make([dynamic]u32, 0, BLOCKS, context.temp_allocator)}
	for block in u32(0) ..< BLOCKS {listed[block] = block;append(&st.open[0], block)}
	// The pages of a region of four blocks, in the order they load, and the
	// first unit each takes: every unit ends up held.
	pages := [?]struct {units, unit: u32}{{4, 12}, {2, 8}, {1, 10}, {1, 11}, {3, 4}, {1, 7}, {2, 0}, {2, 2}}
	for page in pages {
		unit := page_room(&st, page.units)
		testing.expectf(t, unit == page.unit, "a page of %d units takes unit %d, not %d", page.units, page.unit, unit)
		if unit != PAGE_UNIT_NONE {page_units_mark(&st, unit, page.units, true)}
	}
	testing.expect_value(t, st.units_held, st.unit_count)
	testing.expect(t, len(st.open[0]) == 0 && len(st.open[1]) == 0, "no block is open")
	testing.expect_value(t, page_room(&st, 1), PAGE_UNIT_NONE)
	// A page of three units leaves: one of two takes its place, at the start
	// of the block, and the block is open for one of one.
	page_units_mark(&st, 4, 3, false)
	testing.expect(t, len(st.open[1]) == 1 && st.open[1][0] == 1 && listed[1] == 0, "its block is open")
	testing.expect_value(t, page_room(&st, 2), 4)
	page_units_mark(&st, 4, 2, true)
	testing.expect_value(t, page_room(&st, 2), PAGE_UNIT_NONE)
	testing.expect_value(t, page_room(&st, 1), 6)
	// A block whose pages all leave is empty again.
	for page in ([]struct {unit, units: u32}{{4, 2}, {7, 1}}) {page_units_mark(&st, page.unit, page.units, false)}
	testing.expect(t, len(st.open[0]) == 1 && st.open[0][0] == 1 && len(st.open[1]) == 0, "the block is empty again")
	testing.expect_value(t, page_room(&st, 4), 4)
	testing.expect_value(t, st.units_held, st.unit_count - PAGE_BLOCK_UNITS)
}

@(test)
device_pressure_keeps_the_mandatory_blas_and_active_cuts :: proc(t: ^testing.T) {
	r := new(Renderer)
	defer free(r)
	r.frame, r.scene.ray_cut_frame = 12, 10
	m := Mesh_Record{ray_count = 3}
	m.rays[1].wanted, m.rays[2].wanted = 10, 11
	m.rays[1].traced, m.rays[2].traced = 10, 11
	m.rays[1].table_count, m.rays[2].table_count = 10, 10
	bytes := u64(10 * BLAS_TRIANGLE_BYTES)
	// At 1 GiB the reserve is 128 MiB and tight begins at 96 MiB free.
	budget :: u64(1 << 30)
	tight_free :: u64(96 << 20)
	for c in ([]struct {free, held: u64, tight, optional: bool}{
		{tight_free + 2 * bytes + 1, bytes, false, true},
		{tight_free + 2 * bytes, bytes, false, false},
		{tight_free + bytes - 1, 0, false, false},
		{tight_free, 0, true, false},
	}) {
		r.budget = {}
		r.textures.residency.uploads[0] = {}
		residency_budget(r, budget - c.free, budget)
		testing.expect_value(t, r.budget.tight, c.tight)
		r.textures.residency.uploads[0] = {active = true, bytes = c.held}
		for want, k in ([3]bool{true, c.optional, true}) {
			testing.expect_value(t, ray_cut_wanted(r, m, k), want)
		}
	}
}
