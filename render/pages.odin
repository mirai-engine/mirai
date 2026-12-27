package mirai_render

import "core:fmt"
import "core:mem"
import "core:slice"
import "mirai:asset"
import "mirai:rhi"
import "mirai:std/jobs"
import "mirai:render/abi"

// The pages of streamed meshes. A mesh with the blocks of its pages (of a
// file, or made in memory and packed: asset.mesh_pages_pack) whose root is
// not every page (asset.Mesh_Info.root_page) keeps its root in its block of
// the vertex pool and the others out of it: their entries start GPU_NONE. The
// renderer keeps its pages and their compressed blocks (Mesh_Stream), and a
// region of the vertex pool, made when the first such mesh comes, holds the
// pages the views ask for in units of PAGE_UNIT_WORDS words: a page takes
// the units its words need, side by side in a block of PAGE_BLOCK_UNITS,
// which a page of MESH_PAGE_WORDS fills. It grows to what the views ask for,
// within Settings.page_pool_bytes and the pages out of the root of the
// streamed meshes. Only the GPU holds the region: a page decodes into the
// staging of the loads, which the publication copies to its units, and a
// growth moves the region before on the GPU.
//
// The cull (cull_clusters.comp) asks for the page of the children of a
// cluster it draws in their place, once a frame each in a table that keeps
// its highest priority, and stamps the first unit of every page it draws;
// both come back MAX_FRAMES_IN_FLIGHT frames later. Each frame the most
// wanted pages whose parents are in the pools load, up to PAGE_LOAD_WORDS
// decoded words, into free units or those of the pages drawn least recently,
// not within PAGE_KEEP frames, with no children in the pools and not in a
// cut rays trace. So every page in the pools has its parents there too, and
// the clusters the cull draws cover each mesh once.

PAGE_UNIT_WORDS :: abi.PAGE_UNIT_WORDS // PAGE_UNIT_WORDS of cull_clusters.comp
// The units of a block: a page lies within one.
PAGE_BLOCK_UNITS :: 4
#assert(PAGE_BLOCK_UNITS * PAGE_UNIT_WORDS == asset.MESH_PAGE_WORDS)
@(private = "file")
PAGE_BLOCK_FULL :: u8(1 << PAGE_BLOCK_UNITS - 1)
// Frames after its last stamp before a page in use may give its units up:
// past the frames its stamps take to come back.
PAGE_KEEP :: u64(60)
// The decoded words of the pages one frame loads; the first page loads whatever it has.
PAGE_LOAD_WORDS :: 1 << 19
#assert(PAGE_LOAD_WORDS >= asset.MESH_PAGE_WORDS)
PAGE_LOADS_MAX :: 64
// Entries of the table of the pages the cull asks for, a power of two: it doubles
// while a frame fills half of it or a request finds no entry (counted, dropped).
PAGE_REQUEST_START :: 4096
// Words before the first request: the first counts them (cull_clusters.comp).
PAGE_REQUEST_FIRST :: abi.PAGE_REQUEST_FIRST
// Frames in a row with pages that found no room before Stats.problem says so.
PAGE_SHORT_FRAMES :: 120
PAGE_UNIT_NONE :: max(u32)
// The most units a region takes: its words stay within the u32 words of the pool.
PAGE_UNITS_MAX :: 65536
// The units of a new region at most: a frame whose pages find no room grows it.
PAGE_UNITS_START :: 256
#assert(PAGE_UNITS_MAX % PAGE_BLOCK_UNITS == 0 && PAGE_UNITS_START % PAGE_BLOCK_UNITS == 0)

// A page the cull asks for: the mesh, the page, the most pixels the error of a
// cluster drawn in place of its children spans, and its key in the table of
// the cull (0: an empty entry). Rays ask with priority 0.
Page_Request :: struct {
	mesh, page: u32,
	priority:   f32,
	key:        u32,
}
#assert(size_of(Page_Request) == 4 * 4)

// What the renderer keeps of a mesh with pages out of the root.
Mesh_Stream :: struct {
	id:           u32, // of the decoded block in Page_Scratch; never 0
	mesh:         u32, // its handle
	pages:        []asset.Mesh_Page,
	data:         []u8, // the compressed blocks of its pages (asset.Mesh_Geometry.page_data)
	flags:        asset.Mesh_Flags,
	root:         u32, // pages from it on are in its block
	units_out:    u32, // what its pages out of the root take at most (page_units_most)
	units:        []u32, // of each page out of the root, its first unit; PAGE_UNIT_NONE while it has none
	children:     []u32, // of each page, the pages in the region it is a parent of
	parent_first: []u32, // page k has the parents parents[parent_first[k]:parent_first[k + 1]]
	parents:      []u32, // the pages of the clusters a page holds the children of
	cuts:         []u8, // of each page, a bit for each ray cut that takes some cluster of it
	cut_missing:  [asset.MESH_RAY_LEVELS]u32, // pages of each cut out of the pools
	allocator:    mem.Allocator,
}

// A unit of the region: the page that starts in it, and the frame + 1 it
// was last drawn or loaded.
Page_Slot :: struct {
	mesh, page: u32, // mesh GPU_NONE: no page starts in it
	stamp:      u64,
}

// A page out of the pools decoded for the CPU (pooled_cluster).
Page_Scratch :: struct {
	words:        []u32, // MESH_PAGE_WORDS
	coded:        []u8, // MESH_PAGE_SCRATCH_BYTES, what decoding it works in
	decoder:      asset.Stream_Decoder,
	stream, page: u32, // what it holds; stream 0: nothing
}

// A page that may give its units up this frame, and the frame + 1 it was drawn.
@(private)
Page_Victim :: struct {
	stamp: u64,
	unit:  u32,
}

@(private)
Page_Load :: struct {
	stream:      ^Mesh_Stream,
	page, unit:  u32,
	first:       u32, // its block in Pages_State.staged
	ok:          bool,
}

// A loaded page whose block waits in Pages_State.staged for the publication.
@(private)
Page_Upload :: struct {
	mesh, page, unit: u32,
	first, words:     u32, // in Pages_State.staged
}

// The words of the region before a growth, which the publication moves to the new one.
@(private)
Page_Move :: struct {
	from, words: u32, // words 0: none
}

Pages_State :: struct {
	region:           u32, // the first word of the units in the vertex pool
	unit_count:       u32, // whole blocks; 0: no region
	refused:          bool, // the GPU had no memory for the region or for its growth: it grows no more
	pages_out:        u32, // out of the root, of the streamed meshes
	units_out:        u32, // what they take at most: the most units the region grows to
	pages_held:       u32,
	units_held:       u32,
	short:            u32, // pages that found no room since the region last grew for them
	short_units:      u32, // the units they take
	units:            []Page_Slot,
	masks:            []u8, // of each block, a bit for each unit taken
	open:             [2][dynamic]u32, // the blocks with every unit free, and those with some
	listed:           []u32, // of each block, where open lists it; PAGE_UNIT_NONE: full
	requests:         [dynamic]Page_Request,
	victims:          [dynamic]Page_Victim, // the oldest last, sorted by the first eviction of a frame
	victims_sorted:   bool,
	loads:            [PAGE_LOADS_MAX]Page_Load,
	load_count:       int,
	staged:           []u32, // PAGE_LOAD_WORDS: the decoded blocks of the loads of the frame
	uploads:          [PAGE_LOADS_MAX]Page_Upload,
	upload_count:     int,
	move:             Page_Move,
	scratch:          Page_Scratch,
	decode_scratch:   []u8, // MESH_PAGE_SCRATCH_BYTES of each worker of jobs, at least one
	decoders:         []asset.Stream_Decoder, // of each worker of jobs, at least one
	streamed:         [dynamic]u32, // the handles of the meshes with a Mesh_Stream
	next_id:          u32,
	jobs:             ^jobs.Job_System, // the pages decode in its jobs; nil: on the calling thread
	request_buffer:   rhi.Buffer, // the requests of the frame (PAGE_REQUEST_FIRST, then a table of Page_Request)
	request_capacity: u32, // entries of the table
	stamp_buffer:     rhi.Buffer, // of each unit, the stamp of the last frame that drew the page starting in it
	request_readback: [rhi.MAX_FRAMES_IN_FLIGHT]rhi.Buffer,
	stamp_readback:   [rhi.MAX_FRAMES_IN_FLIGHT]rhi.Buffer,
	readback_frame:   [rhi.MAX_FRAMES_IN_FLIGHT]u64, // frame + 1 of what each holds; 0: nothing
	feedback_frame:   u64, // frame + 1 of the last request table read successfully
	stamps_clear:     bool, // the stamp buffer is zeroed before the next frame stamps it
	// Of the last frame.
	requested, loaded, evicted, dropped: u32,
	short_frames:     u32, // in a row with requests dropped or no room for a page
	problem_buffer:   [512]u8,
}

@(private)
page_resident :: #force_inline proc "contextless" (stream: ^Mesh_Stream, page: u32) -> bool {
	return page >= stream.root || stream.units[page] != PAGE_UNIT_NONE
}

@(private)
page_parents :: #force_inline proc "contextless" (stream: ^Mesh_Stream, page: u32) -> []u32 {
	return stream.parents[stream.parent_first[page]:stream.parent_first[page + 1]]
}

@(private)
page_parents_resident :: proc "contextless" (stream: ^Mesh_Stream, page: u32) -> bool {
	for parent in page_parents(stream, page) {if !page_resident(stream, parent) {return false}}
	return true
}

// The units a page of words takes.
@(private)
page_units :: #force_inline proc "contextless" (words: u32) -> u32 {
	return max((words + PAGE_UNIT_WORDS - 1) / PAGE_UNIT_WORDS, 1)
}

// The units a page of words takes at most from a region that holds every
// page: one of three leaves a unit only a page of one fills.
@(private)
page_units_most_of :: #force_inline proc "contextless" (words: u32) -> u32 {
	units := page_units(words)
	return PAGE_BLOCK_UNITS if units == PAGE_BLOCK_UNITS - 1 else units
}

// The units pages take at most from a region that holds them all.
@(private)
pages_units_out :: proc "contextless" (pages: []asset.Mesh_Page) -> (units: u32) {
	for page in pages {units += page_units_most_of(page.words)}
	return
}

// Where in a block, of mask the units taken, a page of units fits: at an
// offset of a multiple of them first, which keeps runs of two whole. PAGE_BLOCK_UNITS: nowhere.
@(private)
page_block_fit :: proc "contextless" (mask: u8, units: u32) -> u32 {
	need := u8(1 << units - 1)
	for aligned in ([2]bool{true, false}) {
		for at := u32(0); at + units <= PAGE_BLOCK_UNITS; at += 1 {
			if (at % units == 0) == aligned && mask & (need << at) == 0 {return at}
		}
	}
	return PAGE_BLOCK_UNITS
}

// Takes or frees the units of a page in its block, which moves between the
// lists of the open blocks.
@(private)
page_units_mark :: proc(st: ^Pages_State, unit, units: u32, taken: bool) {
	block := unit / PAGE_BLOCK_UNITS
	bits := u8(1 << units - 1) << (unit % PAGE_BLOCK_UNITS)
	mask := st.masks[block] | bits if taken else st.masks[block] &~ bits
	list :: proc "contextless" (mask: u8) -> int {return 0 if mask == 0 else 1 if mask != PAGE_BLOCK_FULL else -1}
	was, now := list(st.masks[block]), list(mask)
	st.masks[block] = mask
	if taken {st.units_held += units} else {st.units_held -= units}
	if was == now {return}
	if was >= 0 {
		open := &st.open[was]
		at, last := st.listed[block], pop(open)
		if last != block {open[at] = last;st.listed[last] = at}
	}
	st.listed[block] = PAGE_UNIT_NONE
	// Each list has room for every block (pages_region_grow).
	if now >= 0 {st.listed[block] = u32(len(st.open[now]));append(&st.open[now], block)}
}

// The first unit of free room for a page of units: in a block some page
// holds already, else in an empty one. PAGE_UNIT_NONE when none has room.
@(private)
page_room :: proc "contextless" (st: ^Pages_State, units: u32) -> u32 {
	if st.units_held + units > st.unit_count {return PAGE_UNIT_NONE}
	if units < PAGE_BLOCK_UNITS {
		for block in st.open[1] {
			if at := page_block_fit(st.masks[block], units); at < PAGE_BLOCK_UNITS {return block * PAGE_BLOCK_UNITS + at}
		}
	}
	if n := len(st.open[0]); n > 0 {return st.open[0][n - 1] * PAGE_BLOCK_UNITS}
	return PAGE_UNIT_NONE
}

// The region, made at the first streamed mesh with room for PAGE_UNITS_START
// units at most (units: what the pages out of its root take at most), and
// the tables and GPU buffers of the streaming. False without it: then
// streamed meshes keep their root alone.
@(private)
pages_region_ensure :: proc(r: ^Renderer, units: u32) -> bool {
	st := &r.scene.pages
	if st.unit_count > 0 || st.refused {return st.unit_count > 0}
	return pages_region_grow(r, min(pages_units_most(r, units), PAGE_UNITS_START))
}

// The most units the region grows to, in whole blocks: those of
// Settings.page_pool_bytes, and no more than the pages out of the root of
// the streamed meshes take, with more of one that comes.
@(private)
pages_units_most :: proc "contextless" (r: ^Renderer, more: u32 = 0) -> u32 {
	BLOCK :: u64(PAGE_BLOCK_UNITS)
	budget := r.settings.page_pool_bytes / (PAGE_UNIT_WORDS * 4) / BLOCK * BLOCK
	wanted := (u64(r.scene.pages.units_out) + u64(more) + BLOCK - 1) / BLOCK * BLOCK
	return u32(min(budget, PAGE_UNITS_MAX, wanted))
}

// The bytes the region holds of those it shares with the texture pool
// (Settings.page_pool_shared): what it grew past its own.
@(private)
pages_shared_bytes :: proc "contextless" (r: ^Renderer) -> u64 {
	own := r.settings.page_pool_bytes - min(r.settings.page_pool_shared, r.settings.page_pool_bytes)
	held := u64(r.scene.pages.unit_count) * PAGE_UNIT_WORDS * 4
	return min(held - min(held, own), r.settings.page_pool_shared)
}

// Between frames, after one whose pages found no room: the region grows to
// a power of two of its units that holds them too, within pages_units_most,
// once the publication moved the pages of the growth before.
@(private)
pages_region_need :: proc(r: ^Renderer) {
	s := &r.scene
	st := &s.pages
	short := st.short_units
	if st.move.words > 0 {return}
	st.short, st.short_units = 0, 0
	if short == 0 || st.unit_count == 0 || st.refused || r.budget.tight {return}
	most := pages_units_most(r)
	units := st.unit_count
	for units < most && units < st.unit_count + short {units *= 2}
	units = min(units, most)
	if units <= st.unit_count {return}
	// Growing the page region can replace the entire vertex pool. Both
	// buffers live until the GPU has copied the previous one.
	if r.budget.limited {
		words := units * PAGE_UNIT_WORDS
		for available in s.pool_free[.Vertex] {
			if available.count >= words {words = 0;break}
		}
		needed := (u64(len(s.vertices)) + u64(words)) * size_of(u32)
		if pool_capacity(needed) > residency_headroom(r) &&
		   (s.vertex_buffer == 0 || needed > rhi.buffer_size(r.device, s.vertex_buffer)) {return}
	}
	pages_region_grow(r, units)
}

// The region with room for units in place of the one there is: a range of
// the vertex pool where pool_take finds one, to which the pages in it move
// with their entries on the GPU (pages_move_record), and the range before
// goes free. The other geometry stays where it is. A load, or the frame after
// one whose pages found no room: false without memory, and the region stays
// as it was and grows no more.
@(private)
pages_region_grow :: proc(r: ^Renderer, units: u32) -> bool {
	s := &r.scene
	st := &s.pages
	old := st.unit_count
	if units <= old || st.move.words > 0 {return old > 0}
	a := r.allocator
	words := units * PAGE_UNIT_WORDS
	blocks := units / PAGE_BLOCK_UNITS
	grown: []Page_Slot
	masks: []u8
	listed: []u32
	stamps: rhi.Buffer
	readbacks: [rhi.MAX_FRAMES_IN_FLIGHT]rhi.Buffer
	region: u32
	taken, ok := false, false
	defer if !ok {
		delete(grown, a);delete(masks, a);delete(listed, a)
		if d := r.device; d != nil {
			if stamps != 0 {rhi.buffer_destroy(d, stamps)}
			for b in readbacks {if b != 0 {rhi.buffer_destroy(d, b)}}
		}
		if taken {pool_release(&s.vertices, &s.pool_free[.Vertex], region, words)}
		if old == 0 {pages_buffers_destroy(r)}
		st.refused = true
	}
	error: mem.Allocator_Error
	if grown, error = make([]Page_Slot, units, a); error != nil {return false}
	if masks, error = make([]u8, blocks, a); error != nil {return false}
	if listed, error = make([]u32, blocks, a); error != nil {return false}
	if st.staged == nil {
		if st.staged, error = make([]u32, PAGE_LOAD_WORDS, a); error != nil {return false}
	}
	for &list in st.open {
		if list.allocator.procedure == nil {list.allocator = a}
		if reserve(&list, int(blocks)) != nil {return false}
	}
	if st.victims.allocator.procedure == nil {st.victims.allocator = a}
	if st.requests.allocator.procedure == nil {st.requests.allocator = a}
	if reserve(&st.victims, int(units)) != nil || reserve(&st.requests, PAGE_REQUEST_START) != nil {return false}
	if d := r.device; d != nil {
		if st.request_capacity == 0 && !page_table_make(r, PAGE_REQUEST_START) {return false}
		stamps = rhi.buffer_create(d, {size = u64(units) * 4, usage = {.Storage}, name = "page stamps"})
		if stamps == 0 {return false}
		for &b in readbacks {
			b = rhi.buffer_create(d, {size = u64(units) * 4, memory = .Readback, name = "page stamps readback"})
			if b == 0 {return false}
		}
	}
	// A unit holds nothing until a page loads into it, and the CPU never
	// writes the range: its words take no memory of the host.
	if region, taken = pool_take(&s.vertices, &s.pool_free[.Vertex], words); !taken || !pool_room(r, .Vertex, 0) {return false}
	copy(grown, st.units)
	for &unit in grown[old:] {unit = {mesh = GPU_NONE}}
	copy(masks, st.masks)
	for k in 0 ..< 2 {clear(&st.open[k])}
	for mask, block in masks {
		listed[block] = PAGE_UNIT_NONE
		if mask == PAGE_BLOCK_FULL {continue}
		k := 0 if mask == 0 else 1
		listed[block] = u32(len(st.open[k]))
		append(&st.open[k], u32(block))
	}
	for held, k in grown[:old] {
		if held.mesh != GPU_NONE {page_entry_write(r, s.meshes[held.mesh], held.page, region + u32(k) * PAGE_UNIT_WORDS)}
	}
	if old > 0 {
		st.move = {st.region, old * PAGE_UNIT_WORDS}
		pool_release(&s.vertices, &s.pool_free[.Vertex], st.region, old * PAGE_UNIT_WORDS)
	}
	delete(st.units, a);delete(st.masks, a);delete(st.listed, a)
	st.units, st.masks, st.listed, st.region, st.unit_count = grown, masks, listed, region, units
	// Streamed textures give up what the region took of their pool.
	if pages_shared_bytes(r) > 0 {r.textures.residency.retarget = true}
	if d := r.device; d != nil {
		if st.stamp_buffer != 0 {rhi.buffer_destroy(d, st.stamp_buffer)}
		for b in st.stamp_readback {if b != 0 {rhi.buffer_destroy(d, b)}}
		st.stamp_buffer, st.stamp_readback = stamps, readbacks
	}
	st.stamps_clear = true
	st.readback_frame = {}
	st.victims_sorted = false
	s.geometry_dirty = true
	ok = true
	return true
}

// The GPU moves the pages of the region before a growth to the new one: in
// the publication, after the pools that grew moved and before what it
// uploads, which may go over the range before.
@(private)
pages_move_record :: proc(r: ^Renderer, list: ^rhi.Command_List) {
	s := &r.scene
	move := s.pages.move
	if move.words == 0 {return}
	bytes := u64(move.words) * 4
	rhi.cmd_copy_buffer(list, s.vertex_buffer, u64(move.from) * 4, s.vertex_buffer, u64(s.pages.region) * 4, bytes)
	if t := r.transfers; t != nil {t.moved_bytes += bytes;t.moves += 1}
	s.pages.move = {}
}

// The copies of the blocks of the pages loaded since the last publication
// to their units, within the words the vertex buffer holds.
@(private)
pages_copies_add :: proc(r: ^Renderer, copies: ^[dynamic]Geometry_Copy, held: int) -> bool {
	s := &r.scene
	st := &s.pages
	for u in st.uploads[:st.upload_count] {
		base := st.region + u.unit * PAGE_UNIT_WORDS
		if int(base) + int(u.words) > held {continue}
		if _, error := append(copies, Geometry_Copy{s.vertex_buffer, u64(base) * 4, slice_bytes(st.staged[u.first:][:u.words])}); error != nil {
			set_error(r, "geometry copy allocation failed")
			return false
		}
	}
	return true
}

// After a publication: the loads it copied are done.
@(private)
pages_copies_sent :: proc(r: ^Renderer, held: int) {
	st := &r.scene.pages
	kept := 0
	for u in st.uploads[:st.upload_count] {
		if int(st.region + u.unit * PAGE_UNIT_WORDS) + int(u.words) <= held {continue}
		st.uploads[kept] = u
		kept += 1
	}
	st.upload_count = kept
}

// The table of the requests with entries entries and its readbacks, in place
// of those there were, whose requests are dropped. False without memory: then
// nothing asks for pages or stamps them.
@(private)
page_table_make :: proc(r: ^Renderer, entries: u32) -> bool {
	st := &r.scene.pages
	bytes := u64(PAGE_REQUEST_FIRST * 4) + u64(entries) * size_of(Page_Request)
	if st.request_buffer != 0 {rhi.buffer_destroy(r.device, st.request_buffer)}
	st.request_buffer = rhi.buffer_create(r.device, {size = bytes, usage = {.Storage}, name = "page requests"})
	made := st.request_buffer != 0
	for &b in st.request_readback {
		if b != 0 {rhi.buffer_destroy(r.device, b)}
		b = rhi.buffer_create(r.device, {size = bytes, memory = .Readback, name = "page requests readback"})
		made &&= b != 0
	}
	st.request_capacity = entries if made else 0
	st.readback_frame = {}
	return made
}

@(private)
pages_buffers_destroy :: proc(r: ^Renderer) {
	st := &r.scene.pages
	if r.device == nil {return}
	for b in ([]rhi.Buffer{st.request_buffer, st.stamp_buffer}) {if b != 0 {rhi.buffer_destroy(r.device, b)}}
	for k in 0 ..< rhi.MAX_FRAMES_IN_FLIGHT {
		if st.request_readback[k] != 0 {rhi.buffer_destroy(r.device, st.request_readback[k])}
		if st.stamp_readback[k] != 0 {rhi.buffer_destroy(r.device, st.stamp_readback[k])}
	}
	st.request_buffer, st.stamp_buffer, st.request_readback, st.stamp_readback, st.request_capacity = 0, 0, {}, {}, 0
}

@(private)
pages_destroy :: proc(r: ^Renderer) {
	st := &r.scene.pages
	pages_buffers_destroy(r)
	a := r.allocator
	delete(st.units, a);delete(st.masks, a);delete(st.listed, a);delete(st.open[0]);delete(st.open[1]);delete(st.staged, a)
	delete(st.requests);delete(st.victims);delete(st.scratch.words, a);delete(st.scratch.coded, a);delete(st.decode_scratch, a);delete(st.streamed)
	asset.stream_decoder_destroy(&st.scratch.decoder)
	for &d in st.decoders {asset.stream_decoder_destroy(&d)}
	delete(st.decoders, a)
	st^ = {}
}

// What a streamed mesh keeps: its pages and their blocks, the parents of each
// page and the ray cuts (rays, those made for it) each holds clusters of, in
// a, where it lives until the mesh goes. Any thread; nil without memory.
@(private)
mesh_stream_build :: proc(g: asset.Mesh_Geometry, rays: ^Mesh_Rays, a: mem.Allocator) -> ^Mesh_Stream {
	stream, error := new(Mesh_Stream, a)
	if error != nil {return nil}
	stream.allocator = a
	ok := false
	defer if !ok {mesh_stream_free(stream)}
	count := len(g.pages)
	if stream.pages, error = make([]asset.Mesh_Page, count, a); error != nil {return nil}
	if stream.data, error = make([]u8, len(g.page_data), a); error != nil {return nil}
	if stream.units, error = make([]u32, count, a); error != nil {return nil}
	if stream.children, error = make([]u32, count, a); error != nil {return nil}
	if stream.parent_first, error = make([]u32, count + 1, a); error != nil {return nil}
	if stream.cuts, error = make([]u8, count, a); error != nil {return nil}
	copy(stream.pages, g.pages)
	copy(stream.data, g.page_data)
	slice.fill(stream.units, PAGE_UNIT_NONE)
	stream.flags, stream.root = g.flags, g.root_page
	stream.units_out = pages_units_out(g.pages[:g.root_page])
	// The clusters come by page: a page names a parent page once, the first
	// time one of its clusters holds it as its children's.
	last := make([]u32, count, context.temp_allocator)
	slice.fill(last, PAGE_UNIT_NONE)
	pairs := 0
	for c in g.clusters {
		if c.child_page == asset.MESH_PAGE_NONE || last[c.child_page] == c.page {continue}
		last[c.child_page] = c.page
		stream.parent_first[c.child_page + 1] += 1
		pairs += 1
	}
	for k in 0 ..< count {stream.parent_first[k + 1] += stream.parent_first[k]}
	if stream.parents, error = make([]u32, pairs, a); error != nil {return nil}
	slice.fill(last, PAGE_UNIT_NONE)
	filled := make([]u32, count, context.temp_allocator)
	for c in g.clusters {
		if c.child_page == asset.MESH_PAGE_NONE || last[c.child_page] == c.page {continue}
		last[c.child_page] = c.page
		stream.parents[stream.parent_first[c.child_page] + filled[c.child_page]] = c.page
		filled[c.child_page] += 1
	}
	for cut, k in rays.cuts[:rays.count] {
		for primitive in cut.primitives {stream.cuts[g.clusters[primitive >> PRIMITIVE_TRIANGLE_BITS].page] |= 1 << u8(k)}
	}
	for bits in stream.cuts[:stream.root] {
		for k in 0 ..< asset.MESH_RAY_LEVELS {if bits & (1 << u8(k)) != 0 {stream.cut_missing[k] += 1}}
	}
	ok = true
	return stream
}

// A stream the renderer takes gets its id; the first one reserves the
// region. A load transaction; false without memory.
@(private)
mesh_stream_start :: proc(r: ^Renderer, stream: ^Mesh_Stream) -> bool {
	st := &r.scene.pages
	pages_region_ensure(r, stream.units_out)
	st.pages_out += stream.root
	st.units_out += stream.units_out
	if st.scratch.words == nil {
		words, error := make([]u32, asset.MESH_PAGE_WORDS, r.allocator)
		if error != nil {return false}
		st.scratch.words = words
	}
	if st.scratch.coded == nil {
		coded, error := make([]u8, asset.MESH_PAGE_SCRATCH_BYTES, r.allocator)
		if error != nil {return false}
		st.scratch.coded = coded
	}
	if st.scratch.decoder.allocator.procedure == nil {
		if asset.stream_decoder_init(&st.scratch.decoder, r.allocator) != .None {return false}
	}
	if st.decode_scratch == nil {
		workers := jobs.worker_count(st.jobs) if st.jobs != nil else 1
		coded, error := make([]u8, max(workers, 1) * asset.MESH_PAGE_SCRATCH_BYTES, r.allocator)
		if error != nil {return false}
		decoders, decoders_error := make([]asset.Stream_Decoder, max(workers, 1), r.allocator)
		if decoders_error != nil {delete(coded, r.allocator);return false}
		for &d in decoders {
			if asset.stream_decoder_init(&d, r.allocator) == .None {continue}
			for &made in decoders {asset.stream_decoder_destroy(&made)}
			delete(decoders, r.allocator);delete(coded, r.allocator)
			return false
		}
		st.decode_scratch, st.decoders = coded, decoders
	}
	st.next_id = st.next_id + 1 if st.next_id + 1 != 0 else 1
	stream.id = st.next_id
	return true
}

@(private)
mesh_stream_free :: proc(stream: ^Mesh_Stream) {
	if stream == nil {return}
	a := stream.allocator
	delete(stream.pages, a);delete(stream.data, a);delete(stream.units, a);delete(stream.children, a)
	delete(stream.parent_first, a);delete(stream.parents, a);delete(stream.cuts, a)
	free(stream, a)
}

// A mesh that streams goes: its units are free again, and its loads no
// publication copied yet go. Its entries go with its block.
@(private)
mesh_stream_remove :: proc(r: ^Renderer, handle: u32, stream: ^Mesh_Stream) {
	st := &r.scene.pages
	st.pages_out -= min(st.pages_out, stream.root)
	st.units_out -= min(st.units_out, stream.units_out)
	for unit, page in stream.units[:stream.root] {
		if unit == PAGE_UNIT_NONE {continue}
		page_units_mark(st, unit, page_units(stream.pages[page].words), false)
		st.units[unit] = {mesh = GPU_NONE}
		st.pages_held -= 1
	}
	kept := 0
	for u in st.uploads[:st.upload_count] {
		if u.mesh == handle {continue}
		st.uploads[kept] = u
		kept += 1
	}
	st.upload_count = kept
	for known, at in st.streamed {if known == handle {unordered_remove(&st.streamed, at);break}}
	if st.scratch.stream == stream.id {st.scratch.stream = 0}
	mesh_stream_free(stream)
}

// Writes the base of a page in the page table of its mesh.
@(private)
page_entry_write :: proc(r: ^Renderer, m: Mesh_Record, page, base: u32) {
	s := &r.scene
	word := m.page_word + page * PAGE_ENTRY_WORDS
	s.indices[word] = base
	range_add(&s.pool_dirty[.Index], {word, 1})
	s.geometry_dirty = true
}

// Whether a ray cut an instance traced within RAY_CUT_KEEP frames takes clusters of a page.
@(private)
page_traced :: proc "contextless" (r: ^Renderer, m: Mesh_Record, page: u32) -> bool {
	bits := m.stream.cuts[page]
	for k in 0 ..< int(m.ray_count) {
		traced := m.rays[k].traced
		if bits & (1 << u8(k)) != 0 && traced > 0 && r.frame + 1 - traced <= RAY_CUT_KEEP {return true}
	}
	return false
}

// A page leaves its units: its entry goes back to GPU_NONE, and they are free.
@(private)
page_release :: proc(r: ^Renderer, unit: u32) {
	s := &r.scene
	st := &s.pages
	held := st.units[unit]
	m := s.meshes[held.mesh]
	stream := m.stream
	stream.units[held.page] = PAGE_UNIT_NONE
	page_units_mark(st, unit, page_units(stream.pages[held.page].words), false)
	st.pages_held -= 1
	s.primitive_revision += 1
	s.meshes[held.mesh].primitive_revision = s.primitive_revision
	page_entry_write(r, m, held.page, GPU_NONE)
	for parent in page_parents(stream, held.page) {stream.children[parent] -= 1}
	for k in 0 ..< asset.MESH_RAY_LEVELS {
		if stream.cuts[held.page] & (1 << u8(k)) == 0 {continue}
		// The instances that trace the cut choose another.
		if stream.cut_missing[k] == 0 {s.ray_cuts_stale = true}
		stream.cut_missing[k] += 1
	}
	st.units[unit] = {mesh = GPU_NONE}
}

// The first unit of room for a page of a mesh: free units, else those that
// pages drawn least recently give up, not within PAGE_KEEP frames, without
// children in the pools, not in a ray cut traced and not parents of the
// page, until one block has room. False when none does. The first eviction
// of a frame sorts by stamp the pages that may give theirs up, and the next
// ones go on along that list.
@(private)
page_room_take :: proc(r: ^Renderer, stream: ^Mesh_Stream, page: u32) -> (u32, bool) {
	s := &r.scene
	st := &s.pages
	units := page_units(stream.pages[page].words)
	if unit := page_room(st, units); unit != PAGE_UNIT_NONE {return unit, true}
	if !st.victims_sorted {
		st.victims_sorted = true
		clear(&st.victims)
		for held, k in st.units {
			if held.mesh == GPU_NONE || held.stamp + PAGE_KEEP > r.frame + 1 {continue}
			m := s.meshes[held.mesh]
			if !page_traced(r, m, held.page) {append(&st.victims, Page_Victim{held.stamp, u32(k)})}
		}
		slice.sort_by(st.victims[:], proc(a, b: Page_Victim) -> bool {return a.stamp > b.stamp})
	}
	for len(st.victims) > 0 {
		victim := pop(&st.victims).unit
		// Children loaded this frame keep it, and so does being a parent of the
		// page, which then holds it as a parent once it loads.
		held := st.units[victim]
		if held.mesh == GPU_NONE {continue}
		m := s.meshes[held.mesh]
		if m.stream.children[held.page] > 0 || m.stream == stream && slice.contains(page_parents(stream, page), held.page) {continue}
		page_release(r, victim)
		st.evicted += 1
		block := victim / PAGE_BLOCK_UNITS
		if at := page_block_fit(st.masks[block], units); at < PAGE_BLOCK_UNITS {return block * PAGE_BLOCK_UNITS + at, true}
	}
	return 0, false
}

// A page takes units from unit on: it counts in the pools for its parents
// and its cuts. Its entry waits for its block.
@(private)
page_assign :: proc(r: ^Renderer, stream: ^Mesh_Stream, page, unit: u32) {
	s := &r.scene
	stream.units[page] = unit
	s.primitive_revision += 1
	s.meshes[stream.mesh].primitive_revision = s.primitive_revision
	s.pages.units[unit] = {stream.mesh, page, r.frame + 1}
	page_units_mark(&s.pages, unit, page_units(stream.pages[page].words), true)
	s.pages.pages_held += 1
	for parent in page_parents(stream, page) {stream.children[parent] += 1}
	for k in 0 ..< asset.MESH_RAY_LEVELS {
		if stream.cuts[page] & (1 << u8(k)) == 0 {continue}
		stream.cut_missing[k] -= 1
		// The instances that want the cut may trace it now.
		if stream.cut_missing[k] == 0 {s.ray_cuts_stale = true}
	}
}

// Loads the pages requests ask for, which it reorders: the most wanted first
// (a page asked twice loads once), while their parents are in the pools and
// up to PAGE_LOAD_WORDS. Decoded in the jobs of the renderer when it has
// them, into the staging the next publication copies. The loads before that
// no publication copied (the GPU refused it) leave first; without a device
// nothing copies them, and they stay. How many it loaded.
@(private)
pages_load :: proc(r: ^Renderer, requests: []Page_Request) -> int {
	s := &r.scene
	st := &s.pages
	if st.unit_count == 0 {return 0}
	for u in st.uploads[:st.upload_count] {
		if r.device != nil && st.units[u.unit].mesh == u.mesh && st.units[u.unit].page == u.page {page_release(r, u.unit)}
	}
	st.upload_count = 0
	st.victims_sorted = false
	kept := 0
	for request in requests {
		if int(request.mesh) >= len(s.meshes) {continue}
		stream := s.meshes[request.mesh].stream
		if stream == nil || request.page >= stream.root || stream.units[request.page] != PAGE_UNIT_NONE {continue}
		requests[kept] = request
		kept += 1
	}
	wanted := requests[:kept]
	// Ties by page: the order the GPU listed them in does not matter.
	slice.sort_by(wanted, proc(a, b: Page_Request) -> bool {
		return a.priority > b.priority || a.priority == b.priority && (a.mesh < b.mesh || a.mesh == b.mesh && a.page < b.page)
	})
	st.requested += u32(kept)
	st.load_count = 0
	words := 0
	loads: for request, at in wanted {
		stream := s.meshes[request.mesh].stream
		// A page whose parents are not all in the pools takes, in its place,
		// those of them whose own parents are: a fine group can be the child
		// of coarse clusters of several pages, and the view may ask for one.
		page := request.page
		for depth := 0; !page_parents_resident(stream, page); depth += 1 {
			missing := asset.MESH_PAGE_NONE
			for parent in page_parents(stream, page) {if !page_resident(stream, parent) && parent < stream.root {missing = parent;break}}
			if missing == asset.MESH_PAGE_NONE || depth == len(stream.pages) {continue loads}
			page = missing
		}
		if st.load_count == PAGE_LOADS_MAX {break}
		if stream.units[page] != PAGE_UNIT_NONE || page_loading(st, stream, page) {continue}
		size := int(stream.pages[page].words)
		if st.load_count > 0 && words + size > PAGE_LOAD_WORDS {break}
		unit, found := page_room_take(r, stream, page)
		if !found {
			st.dropped += u32(len(wanted) - at)
			st.short += u32(len(wanted) - at)
			// The units of the pages that wait, as those of their requests.
			for left in wanted[at:] {st.short_units += page_units(s.meshes[left.mesh].stream.pages[left.page].words)}
			break
		}
		page_assign(r, stream, page, unit)
		st.loads[st.load_count] = {stream = stream, page = page, unit = unit, first = u32(words)}
		st.load_count += 1
		words += size
	}
	pages_decode(r)
	loaded := 0
	for load in st.loads[:st.load_count] {
		m := s.meshes[load.stream.mesh]
		// A page that does not decode, or whose parents did not, leaves.
		if !load.ok || !page_parents_resident(load.stream, load.page) {
			page_release(r, load.unit)
			continue
		}
		page_entry_write(r, m, load.page, st.region + load.unit * PAGE_UNIT_WORDS)
		st.uploads[st.upload_count] = {load.stream.mesh, load.page, load.unit, load.first, load.stream.pages[load.page].words}
		st.upload_count += 1
		loaded += 1
	}
	st.loaded += u32(loaded)
	st.load_count = 0
	return loaded
}

// Whether a page is among the loads of this frame already.
@(private = "file")
page_loading :: proc(st: ^Pages_State, stream: ^Mesh_Stream, page: u32) -> bool {
	for load in st.loads[:st.load_count] {if load.stream == stream && load.page == page {return true}}
	return false
}

// Decodes the loads into the staging.
@(private)
pages_decode :: proc(r: ^Renderer) {
	Decode :: struct {loads: []Page_Load, staged: []u32, scratch: []u8, decoders: []asset.Stream_Decoder}
	st := &r.scene.pages
	decode := Decode{st.loads[:st.load_count], st.staged, st.decode_scratch, st.decoders}
	run :: proc(d: ^Decode, first, last: int, worker: int) {
		scratch: []u8
		decoder: ^asset.Stream_Decoder
		if (worker + 1) * asset.MESH_PAGE_SCRATCH_BYTES <= len(d.scratch) && worker < len(d.decoders) {
			scratch = d.scratch[worker * asset.MESH_PAGE_SCRATCH_BYTES:][:asset.MESH_PAGE_SCRATCH_BYTES]
			decoder = &d.decoders[worker]
		}
		for &load in d.loads[first:last] {
			page := load.stream.pages[load.page]
			out := d.staged[load.first:][:page.words]
			load.ok = asset.mesh_page_decode(load.stream.flags, page, load.stream.data,
			                                scratch, out, decoder) == .None
		}
	}
	if js := st.jobs; js != nil && jobs.worker_count(js) > 1 && len(decode.loads) > 1 {
		jobs.parallel_for(js, jobs.OWNER, len(decode.loads), 1, run, &decode)
	} else {
		run(&decode, 0, len(decode.loads), jobs.OWNER)
	}
}

// The pages of the ray cuts instances want that are not in the pools and
// whose parents are, to the requests, with priority 0: rays trace a cut once
// all its pages are there.
@(private)
pages_ray_requests :: proc(r: ^Renderer) {
	s := &r.scene
	for handle in s.pages.streamed {
		m := s.meshes[handle]
		stream := m.stream
		always := ray_cut_always(m)
		for k in 0 ..< int(m.ray_count) {
			if k == always || stream.cut_missing[k] == 0 || !ray_cut_wanted(r, m, k) {continue}
			for page in 0 ..< stream.root {
				if stream.cuts[page] & (1 << u8(k)) == 0 || stream.units[page] != PAGE_UNIT_NONE || !page_parents_resident(stream, page) {continue}
				append(&s.pages.requests, Page_Request{mesh = handle, page = page})
			}
		}
	}
}

// Reads what the cull of the frame that used slot last stamped and asked
// for, and loads the pages it, the ray cuts and the meshes drawn whole want.
@(private)
pages_update :: proc(r: ^Renderer, slot: int) {
	st := &r.scene.pages
	st.requested, st.loaded, st.evicted, st.dropped = 0, 0, 0, 0
	if st.unit_count == 0 {return}
	clear(&st.requests)
	grow := false
	if frame := st.readback_frame[slot]; frame > 0 && r.device != nil {
		if mapped := rhi.buffer_mapped(r.device, st.stamp_readback[slot]); mapped != nil {
			stamps := ([^]u32)(mapped)[:st.unit_count]
			for &held, k in st.units {
				if held.mesh == GPU_NONE || stamps[k] == 0 {continue}
				// The stamps are the low words of frame + 1.
				full := frame &~ u64(max(u32)) | u64(stamps[k])
				if full > frame {full -= 1 << 32}
				held.stamp = max(held.stamp, full)
			}
		}
		if mapped := rhi.buffer_mapped(r.device, st.request_readback[slot]); mapped != nil {
			st.feedback_frame = frame
			words := ([^]u32)(mapped)
			for request in ([^]Page_Request)(&words[PAGE_REQUEST_FIRST])[:st.request_capacity] {
				if request.key != 0 {append(&st.requests, request)}
			}
			// The pages listed, and the requests that found no entry.
			st.dropped += words[1]
			grow = words[1] > 0 || 2 * words[0] > st.request_capacity
		}
		st.readback_frame[slot] = 0
	}
	pages_ray_requests(r)
	pages_load(r, st.requests[:])
	st.short_frames = st.short_frames + 1 if st.dropped > 0 else 0
	if grow {page_table_make(r, st.request_capacity * 2)}
}

// After a draw, wait for its cull to report back. A page loaded this frame
// can expose finer children, so a quiet reply to an older draw proves nothing.
// Start with draw^ zero and reset it if the view changes. Bound the wait at
// the caller, since a moving view can keep asking for pages indefinitely.
renderer_pages_settling :: proc "contextless" (r: ^Renderer, draw: ^u64) -> bool {
	if r == nil || draw == nil {return false}
	st := &r.scene.pages
	if st.request_capacity == 0 || st.unit_count == 0 {return false}
	if st.pages_out <= st.pages_held {return false}
	if st.short > 0 && (st.refused || r.budget.tight || st.unit_count >= pages_units_most(r)) {return false}
	if draw^ == 0 || st.requested > 0 || st.dropped > 0 {draw^ = r.frame}
	return st.feedback_frame < draw^
}

// The parameters of the cull for the units (Params_Block.pages of cull_common.slang).
@(private)
pages_cull_params :: proc "contextless" (r: ^Renderer) -> [4]u32 {
	st := &r.scene.pages
	if st.unit_count == 0 || st.request_capacity == 0 {return {}}
	return {st.region, st.unit_count, u32(r.frame + 1), st.request_capacity}
}

// The table of the requests starts empty in each frame, before any cull.
@(private)
pages_record_begin :: proc(r: ^Renderer, cmd: ^rhi.Command_List) {
	st := &r.scene.pages
	if st.request_capacity == 0 {return}
	if st.stamps_clear {
		rhi.cmd_fill_buffer(cmd, st.stamp_buffer, 0, u64(st.unit_count) * 4, 0)
		st.stamps_clear = false
	}
	rhi.cmd_fill_buffer(cmd, st.request_buffer, 0, rhi.buffer_size(r.device, st.request_buffer), 0)
}

// What the cull of the frame asked for and stamped goes back to the CPU.
@(private)
pages_record_end :: proc(r: ^Renderer, cmd: ^rhi.Command_List, slot: int) {
	st := &r.scene.pages
	if st.request_capacity == 0 {return}
	rhi.cmd_copy_buffer(cmd, st.request_buffer, 0, st.request_readback[slot], 0, rhi.buffer_size(r.device, st.request_buffer))
	rhi.cmd_copy_buffer(cmd, st.stamp_buffer, 0, st.stamp_readback[slot], 0, u64(st.unit_count) * 4)
	rhi.cmd_barrier_buffer(cmd, st.request_readback[slot], .Host_Read)
	rhi.cmd_barrier_buffer(cmd, st.stamp_readback[slot], .Host_Read)
	st.readback_frame[slot] = r.frame + 1
}

// The counts of the pages for Stats.
@(private)
pages_stats :: proc(r: ^Renderer, s: ^Stats) {
	st := &r.scene.pages
	s.page_units, s.page_units_held, s.pages_resident = st.unit_count, st.units_held, st.pages_held
	s.pages_requested, s.pages_loaded, s.pages_evicted, s.page_requests_dropped = st.requested, st.loaded, st.evicted, st.dropped
	s.page_region_bytes = u64(st.unit_count) * PAGE_UNIT_WORDS * 4
}

// What the region could not do, and how to avoid it; "" when nothing.
@(private)
pages_problem :: proc(r: ^Renderer) -> string {
	st := &r.scene.pages
	MB :: f64(1 << 20)
	if st.refused && st.unit_count == 0 {
		return fmt.bprintf(st.problem_buffer[:], "the GPU has no memory for the page region: streamed meshes draw their root pages alone, coarse near the eye. Fewer sections loaded at once (Streaming_Settings) leave room")
	}
	if st.short_frames >= PAGE_SHORT_FRAMES {
		held := f64(u64(st.unit_count) * PAGE_UNIT_WORDS * 4) / MB
		if st.refused {
			return fmt.bprintf(st.problem_buffer[:], "the page region (%.0f MB, %d pages) is short of what the views ask for and the GPU has no memory to grow it: %d pages waited in the last frame and meshes near the eye stay coarser. A larger lod_error_pixels avoids it", held, st.pages_held, st.dropped)
		}
		return fmt.bprintf(st.problem_buffer[:], "the page region (%.0f MB, %d pages) is short of what the views ask for: %d pages waited in the last frame and meshes near the eye stay coarser. A larger Settings.page_pool_bytes, or a larger lod_error_pixels, avoids it", held, st.pages_held, st.dropped)
	}
	return ""
}
