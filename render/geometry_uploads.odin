package mirai_render

import "mirai:asset"
import "mirai:rhi"
import "mirai:std/jobs"

// Deferred geometry and texture levels share UPLOAD_FRAME_BYTES. A mesh
// keeps its slot and serial through the native BLAS inputs, if required.
// Until both drawing and tracing are ready, no instance, batch or pose reads
// it. Optional cuts can stream while the mandatory cut is already traceable.
// A publication outside a frame drains the queue. The CPU pools are filled
// as ranges go, or earlier for a CPU reader (mesh_filled).

GEOMETRY_UPLOADS :: 8 // meshes that go over frames at once
UPLOAD_FRAME_BYTES :: 4 << 20 // of what goes over frames, recorded in a frame: levels of textures and geometry together

// A mesh whose geometry goes over frames: its handle, and which of the meshes
// that took that handle it is.
Mesh_Upload :: struct {
	mesh:   Mesh_Handle,
	serial: u64,
}

// Where the copy of the CPU of a range comes from.
@(private)
Upload_Fill :: enum u8 {
	Held,  // the pool holds it
	Bytes, // source, written into the pool as the range goes
	Pages, // the blocks of the pages of Geometry_Upload.geometry, gathered as the range goes
	Inputs, // the inputs of the native BLAS of a cut of its mesh (Upload_Range.ray), decoded as the range goes
}

// Elements of one pool.
@(private)
Upload_Range :: struct {
	pool:         Mesh_Pool,
	first, count: u32,
	fill:         Upload_Fill,
	source:       []u8, // of fill .Bytes
	filled:       u32,  // of fill other than .Held, the elements written into the pool
	ray:          u8,   // of fill .Inputs, the cut
}

// Its block of each pool (its clusters apart from the rest of its block of
// the index pool), the tables and trees of its cuts.
@(private)
UPLOAD_RANGES :: 3 + 5 * asset.MESH_RAY_LEVELS

@(private)
Geometry_Upload :: struct {
	request:  Mesh_Upload,
	start:    Transfer_Start,
	ranges:   [UPLOAD_RANGES]Upload_Range,
	count:    int,
	at:       int, // the range that goes next
	sent:     u32, // of it, the elements, or words, that went
	inputs:   bool, // the native input phase
	refinement: bool, // an additional cut of a mesh already drawn
	geometry: asset.Mesh_Geometry, // whose pages a range of fill .Pages gathers
	page:     u32, // the next of them
	active:   bool,
	done:     bool, // its last range went in a frame
	draw:     bool, // all its ranges have a turn before this draw
}

// What the copy of the CPU of a mesh registered over frames is written from.
@(private)
Upload_From :: struct {
	geometry: asset.Mesh_Geometry, // its clusters and the blocks of its pages from stored on
	stored:   u32,
	rays:     ^Mesh_Rays, // its tables and trees; nil: the pools hold them
}

@(private)
Geometry_Uploads :: struct {
	entries:        [GEOMETRY_UPLOADS]Geometry_Upload,
	next:           int, // first slot to try on the next turn
	serial:         u64,
	waiting:        bool, // generated geometry still needs a slot
	builds_left:    bool, // ready native inputs deferred by the submission budget
	urgent:         bool, // spend the transfer budget without the streaming decode limit
	textures_spent: u64, // of UPLOAD_FRAME_BYTES, what the levels of textures took in the frame being recorded
}

// Whether the queue has room for another mesh.
mesh_upload_room :: proc(r: ^Renderer) -> bool {
	for &e in r.scene.uploads.entries {if !e.active {return true}}
	return false
}

// Whether the geometry of a mesh added over frames still goes to the GPU.
mesh_upload_pending :: proc(r: ^Renderer, request: Mesh_Upload) -> bool {
	if request == {} {return false}
	for &e in r.scene.uploads.entries {if e.active && !e.refinement && e.request == request {return true}}
	return false
}

// After a draw, whether instances still lack their first geometry. Generated
// meshes can wait outside the queue. Unused meshes and optional cuts of an
// already drawable mesh must never hold a view open.
renderer_geometry_pending :: proc "contextless" (r: ^Renderer) -> bool {
	if r == nil {return false}
	s := &r.scene
	for &e in s.uploads.entries {
		if e.active && !e.refinement && s.meshes[e.request.mesh].first_instance >= 0 {return true}
	}
	if s.uploads.waiting || s.uploads.builds_left {
		for &m in s.meshes {
			if (m.upload_waiting || m.blas_waiting) && m.first_instance >= 0 {return true}
		}
	}
	return false
}

// A synchronous opening draw cannot spend another simulation frame on uploads.
// Leave small direct loads to the draw itself. Count even optional cuts that
// the first camera could request before publication.
renderer_geometry_needs_drain :: proc(r: ^Renderer) -> bool {
	if r == nil {return false}
	if renderer_geometry_pending(r) {return true}
	if !r.hardware_rt {return false}
	budget: Blas_Budget
	for &m in r.scene.meshes {
		if m.vertex_count == 0 || mesh_rays_wait(m) {continue}
		for ray in m.rays[:m.ray_count] {
			if ray.blas == 0 && ray.table_count != 0 && !blas_build_take(&budget, ray.table_count) {
				return true
			}
		}
	}
	return false
}

// Whether a mesh is unavailable for drawing, including a refused native cut.
mesh_uploading :: proc(r: ^Renderer, mesh: Mesh_Handle) -> bool {
	return mesh_pending(&r.scene, u32(mesh), drawing = false)
}

@(private)
mesh_pending :: proc "contextless" (s: ^Scene_State, mesh: u32, drawing := true) -> bool {
	if int(mesh) < len(s.meshes) {
		m := &s.meshes[mesh]
		if m.upload_waiting || m.blas_waiting {return true}
		if s.tlas_off && m.blas_retry != 0 &&
		   !ray_cut_traceable(m^, ray_cut_always(m^), true) {return true}
	}
	e := mesh_transfer(s, mesh)
	return e != nil && !(drawing && e.draw)
}

@(private)
mesh_transfer :: proc "contextless" (s: ^Scene_State, mesh: u32) -> ^Geometry_Upload {
	for &e in s.uploads.entries {if e.active && !e.refinement && u32(e.request.mesh) == mesh {return &e}}
	return nil
}

// Whether the inputs of the native BLAS of a mesh still go to the GPU.
@(private)
inputs_queued :: proc "contextless" (s: ^Scene_State, mesh: u32) -> bool {
	if int(mesh) < len(s.meshes) {
		m := &s.meshes[mesh]
		if m.upload_waiting && m.rays[0].input_indices != 0 {return true}
	}
	for &e in s.uploads.entries {if e.active && e.inputs && !e.done && u32(e.request.mesh) == mesh {return true}}
	return false
}

// Whether ranges wait for the publication of a frame.
@(private)
geometry_uploads_left :: proc "contextless" (s: ^Scene_State) -> bool {
	for &e in s.uploads.entries {if e.active && !e.done {return true}}
	return false
}

// Registers a mesh as mesh_add_geometry does, and gives its geometry to the
// GPU over the frames that follow: until all of it went, no instance draws
// it and no ray meets it, and then it shows at once. With the cuts of
// ahead, the copy of the CPU is written as it goes too, and g and the cuts
// are read until then: the caller keeps them while mesh_upload_pending.
// When the queue is full nothing is taken. Retry when mesh_upload_room.
mesh_add_over_frames :: proc(r: ^Renderer, g: asset.Mesh_Geometry, given_words: []u32, ahead: ^Mesh_Ahead = nil, caller := #caller_location) -> (handle: Mesh_Handle, request: Mesh_Upload, ok: bool) {
	if !mesh_upload_room(r) {
		transfer_event(r, .Queue_Full, 0, 0, caller = caller)
		return
	}
	render_zone(r, "mesh reserve")
	later: Geometry_Upload
	if handle, ok = mesh_register(r, g, given_words, ahead, &later); !ok {return}
	request = upload_start(r, &later)
	if r.transfers != nil {
		transfer_event(r, .Mesh_Queued, u32(handle), upload_bytes(&later), request.serial, caller = caller)
	}
	return
}

@(private = "file")
upload_add :: proc(e: ^Geometry_Upload, range: Upload_Range) {
	if range.count == 0 {return}
	range := range
	// A source that is not the range is not what the pool lacks.
	_, element := upload_range_bytes(range)
	if range.fill == .Bytes && u64(len(range.source)) != u64(range.count) * element {range.fill, range.source = .Held, nil}
	e.ranges[e.count] = range
	e.count += 1
}

// The ranges of a mesh as they go. from:
// where the copy of the CPU of a mesh registered over frames comes from.
@(private)
upload_make :: proc(s: ^Scene_State, handle: Mesh_Handle, from: ^Upload_From = nil) -> (e: Geometry_Upload) {
	m := s.meshes[handle]
	e.request.mesh = handle
	if from == nil {
		upload_add(&e, {pool = .Vertex, first = m.vertex_word, count = m.vertex_span})
		upload_add(&e, {pool = .Index, first = m.index_word, count = m.index_span})
	} else {
		e.geometry, e.page = from.geometry, from.stored
		clusters := m.cluster_count * CLUSTER_WORDS
		upload_add(&e, {pool = .Vertex, first = m.vertex_word, count = m.vertex_span, fill = .Pages})
		upload_add(&e, {pool = .Index, first = m.cluster_word, count = clusters, fill = .Bytes, source = slice_bytes(from.geometry.clusters)})
		upload_add(&e, {pool = .Index, first = m.index_word + clusters, count = m.index_span - clusters})
	}
	for ray, k in m.rays[:m.ray_count] {
		cut: Mesh_Ray_Cut
		fill := Upload_Fill.Held
		if from != nil && from.rays != nil && k < from.rays.count {cut, fill = from.rays.cuts[k], .Bytes}
		upload_add(&e, {pool = .Index, first = ray.table_word, count = ray.table_count, fill = fill, source = slice_bytes(cut.primitives)})
		upload_add(&e, {pool = .Node, first = ray.bvh_root, count = ray.bvh_node_count, fill = fill, source = slice_bytes(cut.nodes)})
		upload_add(&e, {pool = .Triangle, first = ray.triangle_offset, count = ray.triangle_count, fill = fill, source = slice_bytes(cut.triangles)})
	}
	if from == nil {
		for ray, k in m.rays[:m.ray_count] {
			if ray.input_indices == 0 || ray.blas != 0 {continue}
			e.inputs = true
			upload_inputs(&e, ray, u8(k), true)
		}
	}
	return
}

@(private = "file")
upload_inputs :: proc(e: ^Geometry_Upload, ray: Mesh_Ray_Record, cut: u8, prepared: bool) {
	upload_add(e, {pool = .Vertex, first = ray.input_vertex, count = ray.input_vertices,
		fill = .Inputs, ray = cut, filled = ray.input_vertices if prepared else 0})
	upload_add(e, {pool = .Index, first = ray.input_index, count = ray.input_indices,
		fill = .Inputs, ray = cut, filled = ray.input_indices if prepared else 0})
}

// The bytes of a range, and those of one of its elements.
@(private)
upload_range_bytes :: proc "contextless" (range: Upload_Range) -> (bytes, element: u64) {
	switch range.pool {
	case .Vertex, .Index: element = size_of(u32)
	case .Node:           element = size_of(Gpu_Bvh_Node)
	case .Triangle:       element = size_of(Gpu_Bvh_Triangle)
	}
	return u64(range.count) * element, element
}

@(private)
upload_bytes :: proc "contextless" (e: ^Geometry_Upload) -> (bytes: u64) {
	for range in e.ranges[:e.count] {
		range_bytes, _ := upload_range_bytes(range)
		bytes += range_bytes
	}
	return
}

// Generated geometry already lives in the pools. A burst can outlast the
// queue without borrowing the producer's memory or uploading dirty ranges.
@(private)
upload_generated :: proc(r: ^Renderer, handle: Mesh_Handle, caller := #caller_location) {
	s := &r.scene
	e := upload_make(s, handle)
	// A mesh that waits for its first instance must not occupy a slot.
	wait := r.hardware_rt && mesh_rays_wait(s.meshes[handle])
	request := upload_start(r, &e, wait)
	if request == {} {
		s.meshes[handle].upload_waiting = true
		s.uploads.waiting ||= !wait
	} else if r.transfers != nil {
		transfer_event(r, .Mesh_Queued, u32(handle), upload_bytes(&e), request.serial, caller = caller)
	}
}

@(private)
uploads_admit :: proc(r: ^Renderer, frame: bool) {
	s := &r.scene
	if !s.uploads.waiting || frame && !mesh_upload_room(r) {return}
	s.uploads.waiting = false
	shown := false
	for &m, i in s.meshes {
		if !m.upload_waiting || r.hardware_rt && mesh_rays_wait(m) {continue}
		if frame && !mesh_upload_room(r) {s.uploads.waiting = true;break}
		m.upload_waiting = false
		if frame {
			upload_generated(r, Mesh_Handle(i))
		} else {
			// An immediate publication drains even the meshes outside the queue.
			e := upload_make(s, Mesh_Handle(i))
			for range in e.ranges[:e.count] {
				range_add(&s.pool_dirty[range.pool], {range.first, range.count})
			}
			if mesh_shown(r, u32(i)) {shown = true}
		}
	}
	if shown {mesh_visibility_changed(r)}
}

// Detach the ranges even when a generated mesh has to wait for a slot.
@(private)
upload_start :: proc(r: ^Renderer, e: ^Geometry_Upload, wait := false) -> Mesh_Upload {
	s := &r.scene
	for range in e.ranges[:e.count] {
		range_remove(&s.pool_dirty[range.pool], {range.first, range.count})
	}
	if wait {return {}}
	for &slot in s.uploads.entries {
		if slot.active {continue}
		slot = e^
		slot.active = true
		slot.start = transfer_start(r)
		s.uploads.serial += 1
		slot.request.serial = s.uploads.serial
		s.geometry_dirty = true
		return slot.request
	}
	return {}
}

// What the levels of textures may take of UPLOAD_FRAME_BYTES in a frame:
// half while geometry waits too. The geometry takes what they left.
@(private)
textures_upload_budget :: proc "contextless" (s: ^Scene_State) -> u64 {
	if s.geometry_dirty && (s.migrating || s.refused.blases > 0) {return UPLOAD_FRAME_BYTES / 2}
	for &e in s.uploads.entries {if e.active {return UPLOAD_FRAME_BYTES / 2}}
	// A refinement can enter during publication, after the texture copies.
	if s.tlas_off && s.geometry_dirty {return UPLOAD_FRAME_BYTES - GEOMETRY_UPLOADS * size_of(Gpu_Mesh)}
	return UPLOAD_FRAME_BYTES
}
@(private)
geometry_upload_budget :: proc "contextless" (s: ^Scene_State) -> u64 {
	return UPLOAD_FRAME_BYTES - min(s.uploads.textures_spent, UPLOAD_FRAME_BYTES)
}

// A streamed cut serially unpacks pages into shared scratch. Charge more
// for it than for triangles decoded directly from the vertex pool.
BLAS_DECODE_TRIANGLES :: 1 << 14
STREAM_DECODE_COST :: 4
BLAS_BUILD_TRIANGLES :: 1 << 15

// File meshes and prepared inputs can bypass the transfer queue. Bound all
// static builds together, including many tiny cuts with high per-build cost.
BLAS_SUBMISSION_TRIANGLES :: 1 << 18
BLAS_SUBMISSION_BUILDS :: 128

@(private)
Blas_Budget :: struct {
	triangles, builds: u32,
}

@(private)
blas_build_take :: proc(b: ^Blas_Budget, triangles: u32) -> bool {
	if b.builds >= BLAS_SUBMISSION_BUILDS ||
	   !build_fits(b.triangles, triangles, BLAS_SUBMISSION_TRIANGLES) {return false}
	b.triangles += triangles
	b.builds += 1
	return true
}

@(private = "file")
decode_cost :: proc(m: ^Mesh_Record) -> u32 {
	return STREAM_DECODE_COST if m.stream != nil else 1
}

// Builds are indivisible. Allow a mesh over the limit only on its own.
@(private = "file")
build_fits :: proc(built, triangles, limit: u32) -> bool {
	return built == 0 || triangles <= limit - min(built, limit)
}

// Continue after the last slot served so that reusing a low slot cannot
// starve later ones. At most budget bytes. held: what the buffer of each
// pool holds; a range past it waits for the pool to grow, and the next mesh
// goes meanwhile. An entry whose ranges all went is done. What the copies
// took.
@(private)
geometry_uploads_take :: proc(r: ^Renderer, copies: ^[dynamic]Geometry_Copy, held: [Mesh_Pool]int,
                              budget: u64, frame := true) -> (spent: u64, ok: bool) {
	render_zone(r, "deferred fill")
	s := &r.scene
	first := s.uploads.next
	limit := u32(BLAS_SUBMISSION_TRIANGLES) if s.uploads.urgent else BLAS_BUILD_TRIANGLES
	limited := frame && !s.uploads.urgent
	decode, built := u32(BLAS_DECODE_TRIANGLES), u32(0)
	// A refinement added during publication may have filled an earlier hole.
	for i in 0..<2 * GEOMETRY_UPLOADS {
		slot := (first + i) % GEOMETRY_UPLOADS
		e := &s.uploads.entries[slot]
		if !e.active || e.done || e.draw != (i < GEOMETRY_UPLOADS) {continue}
		m := &s.meshes[e.request.mesh]
		triangles: u32
		if frame && e.inputs {
			for ray in m.rays[:m.ray_count] {triangles += ray.input_indices / 3}
			if !build_fits(built, triangles, limit) {return spent, true}
		}
		for e.at < e.count {
			range := e.ranges[e.at]
			_, element := upload_range_bytes(range)
			reach := u32(clamp(held[range.pool] - int(range.first), 0, int(range.count)))
			count := u32(min(u64(reach - min(e.sent, reach)), (budget - spent) / element))
			if limited && range.fill == .Inputs && range.pool == .Vertex && range.filled < range.count {
				// A partial copy can already have decoded the last triangle.
				cost := decode_cost(m)
				ready := range.filled - e.sent
				count = min(count, ready + decode / cost * 9)
				if count > ready {decode -= ((count - ready + 8) / 9) * cost}
			}
			if count > 0 {
				s.uploads.next = (slot + 1) % GEOMETRY_UPLOADS
				upload_fill(s, e, &e.ranges[e.at], e.sent + count, s.pages.jobs)
				buffer, _, _, _, _ := pool_gpu(s, range.pool)
				copy := Geometry_Copy{
					buffer = buffer^, offset = u64(range.first + e.sent) * element,
					bytes = upload_pool_bytes(s, range.pool, range.first + e.sent, count),
				}
				if _, error := append(copies, copy); error != nil {set_error(r, "geometry copy allocation failed");return spent, false}
				spent += u64(count) * element
				e.sent += count
			}
			if e.sent < reach {return spent, true}
			if e.sent < range.count {break}
			e.at, e.sent = e.at + 1, 0
		}
		e.done = e.at == e.count
		if e.done {built += triangles}
	}
	return spent, true
}

// Triangles a worker decodes at a time of the inputs of a BLAS.
@(private = "file")
INPUT_GRAIN :: 2048

@(private = "file")
Input_Decode :: struct {
	mesh:       Pooled_Mesh,
	primitives: []u32,
	positions:  []u32,
}

@(private = "file")
input_decode :: proc(d: ^Input_Decode, first, last, worker: int) {
	blas_input_positions(d.mesh, d.primitives[first:last], d.positions[first * 9:last * 9])
}

// Writes into the pool what a range lacks up to its element until, from
// where its copy of the CPU comes: what goes next reads the pool. A range of
// pages writes whole pages, the last past until. js: whose workers decode the
// inputs of a frame with the thread of its owner; nil: the caller alone.
@(private)
upload_fill :: proc(s: ^Scene_State, e: ^Geometry_Upload, range: ^Upload_Range, until: u32, js: ^jobs.Job_System = nil) {
	until := min(until, range.count)
	switch range.fill {
	case .Held:
	case .Bytes:
		if range.filled >= until {return}
		_, element := upload_range_bytes(range^)
		count := until - range.filled
		copy(upload_pool_bytes(s, range.pool, range.first + range.filled, count), range.source[u64(range.filled) * element:][:u64(count) * element])
		range.filled = until
	case .Pages:
		g := e.geometry
		for range.filled < until && int(e.page) < len(g.pages) {
			page := g.pages[e.page]
			words := page_words(g, page)
			asset.mesh_page_gather(g, page, s.vertices[range.first + range.filled:][:words])
			range.filled += words
			e.page += 1
		}
	case .Inputs:
		if range.filled >= until {return}
		if range.pool == .Vertex {
			m := s.meshes[e.request.mesh]
			ray := m.rays[range.ray]
			p := record_pooled(s, m)
			primitives := s.indices[ray.table_word:][:ray.table_count]
			end := (until + 8) / 9
			input := Input_Decode{p, primitives[range.filled / 9:end], s.vertices[range.first:][range.filled:end * 9]}
			// Streamed meshes decode non-root pages through a single shared scratch (pooled_page_block).
			if p.stream == nil && js != nil && jobs.worker_count(js) > 1 && len(input.primitives) > INPUT_GRAIN {
				jobs.parallel_for(js, jobs.OWNER, len(input.primitives), INPUT_GRAIN, input_decode, &input)
			} else {
				input_decode(&input, 0, len(input.primitives), jobs.OWNER)
			}
			range.filled = end * 9
		} else {
			blas_input_indices(s.indices[range.first:][range.filled:until], range.filled)
			range.filled = until
		}
	}
}

// Writes into the pools of the CPU all a mesh whose geometry still goes
// lacks, for what reads them on the CPU before it went.
@(private)
mesh_filled :: proc(s: ^Scene_State, mesh: u32) {
	for &e in s.uploads.entries {
		if !e.active || e.inputs || u32(e.request.mesh) != mesh {continue}
		for &range in e.ranges[:e.count] {
			upload_fill(s, &e, &range, range.count)
			range.fill, range.source = .Held, nil
		}
		e.geometry = {}
	}
}

// The inputs whose room blas_inputs_add just took for the cuts of a mesh are
// decoded and go to the GPU with the uploads of the frames, and its BLAS is
// built once they went (inputs_queued). The queue has room.
@(private)
blas_inputs_queue :: proc(r: ^Renderer, mesh: u32, staged: ^Geometry_Upload, tables: bool) -> u64 {
	m := r.scene.meshes[mesh]
	e := Geometry_Upload{inputs = true}
	e.request.mesh = Mesh_Handle(mesh)
	// A small mesh can send both phases in its first turn. Its tables are
	// already among these ranges and have just been partitioned in place.
	together := staged != nil && !staged.done
	if together {
		e = staged^
		e.inputs = true
	}
	for ray, k in m.rays[:m.ray_count] {
		if !together && (tables || m.tested != 0 && ray.input_indices > 0 && ray.blas == 0) {
			if staged != nil {range_remove(&r.scene.pool_dirty[.Index], {ray.table_word, ray.table_count})}
			upload_add(&e, {pool = .Index, first = ray.table_word, count = ray.table_count})
		}
		if ray.blas != 0 || ray.input_indices == 0 {continue}
		upload_inputs(&e, ray, u8(k), false)
	}
	if staged == nil {
		e.refinement = !r.hardware_rt || ray_cut_traceable(m, ray_cut_always(m), true)
		return upload_start(r, &e).serial
	}
	e.active, e.request, e.start = true, staged.request, staged.start
	staged^ = e
	return e.request.serial
}
#assert(UPLOAD_RANGES >= 3 * asset.MESH_RAY_LEVELS)

@(private)
upload_pool_bytes :: proc(s: ^Scene_State, pool: Mesh_Pool, first, count: u32) -> []u8 {
	switch pool {
	case .Vertex:   return slice_bytes(s.vertices[first:][:count])
	case .Index:    return slice_bytes(s.indices[first:][:count])
	case .Node:     return slice_bytes(s.blas_nodes[first:][:count])
	case .Triangle: return slice_bytes(s.blas_triangles[first:][:count])
	}
	return nil
}

// Reserve a prefix in the same order as geometry_uploads_take. No arrival
// can displace an older turn. The frame has not prepared any view, pose,
// shadow or batch yet. The upload still owns the source until submission.
@(private)
geometry_uploads_install :: proc(r: ^Renderer, urgent := false) {
	geometry_uploads_retire(r)
	s := &r.scene
	s.uploads.urgent = urgent
	if !geometry_uploads_left(s) {return}
	room := u64(UPLOAD_FRAME_BYTES)
	for &level in r.textures.residency.uploads {
		if level.active && !level.done {room -= textures_upload_budget(s);break}
	}
	geometry_first_draw(r, room)
}

// Bytes after the rows, before any optional cut a view might request.
@(private)
first_draw_bytes :: proc(r: ^Renderer, e: ^Geometry_Upload) -> u64 {
	if e.refinement || e.at != 0 || e.sent != 0 || r.scene.migrating {return 0}
	m := &r.scene.meshes[e.request.mesh]
	cut := ray_cut_always(m^)
	if !r.hardware_rt {
		return upload_bytes(e) if ray_cut_traceable(m^, cut, false) else 0
	}
	if !native_cut_available(m, cut) || mesh_rays_wait(m^) {return 0}
	if e.inputs {
		for range in e.ranges[:e.count] {
			if range.fill == .Inputs && range.filled < range.count {return 0}
		}
		return upload_bytes(e)
	}
	return upload_bytes(e) + u64(m.rays[cut].table_count) * BLAS_INPUT_BYTES
}

// The frame can build the mandatory cut before drawing its first instance.
@(private)
native_cut_available :: proc "contextless" (m: ^Mesh_Record, cut: int) -> bool {
	return m.blas_retry == 0 && m.rays[cut].table_count != 0 &&
	       (m.stream == nil || m.stream.cut_missing[cut] == 0)
}

@(private)
geometry_first_draw :: proc(r: ^Renderer, budget: u64) {
	s := &r.scene
	// A growing table recopies every row, including those already resident.
	rows := u64(len(s.meshes)) * size_of(Gpu_Mesh)
	if s.mesh_buffer != 0 && rhi.buffer_size(r.device, s.mesh_buffer) >= rows {
		rows = 0
		for range in s.mesh_dirty {rows += u64(range.count) * size_of(Gpu_Mesh)}
	}
	room := budget - min(budget, rows)
	limit := u32(BLAS_SUBMISSION_TRIANGLES) if s.uploads.urgent else BLAS_BUILD_TRIANGLES
	decode, built := u32(BLAS_DECODE_TRIANGLES), u32(0)
	changed := false
	for i in 0..<GEOMETRY_UPLOADS {
		e := &s.uploads.entries[(s.uploads.next + i) % GEOMETRY_UPLOADS]
		if !e.active || e.done {continue}
		mesh := u32(e.request.mesh)
		bytes := first_draw_bytes(r, e) if room > 0 else 0
		triangles, cost: u32
		if r.hardware_rt && bytes > 0 {
			m := &s.meshes[mesh]
			triangles = m.rays[ray_cut_always(m^)].table_count
			if !e.inputs && !s.uploads.urgent {cost = triangles * decode_cost(m)}
		}
		if bytes == 0 || bytes > room || cost > decode || !build_fits(built, triangles, limit) {
			room = 0
			if e.draw {
				e.draw, s.batch.built = false, false
				if mesh_hide(s, &s.meshes[mesh]) {changed = true}
			}
			continue
		}
		room -= bytes
		decode -= cost
		built += triangles
		if e.draw {continue}
		mesh_filled(s, mesh)
		e.draw = true
		if mesh_shown(r, mesh) {changed = true}
	}
	if changed {mesh_visibility_changed(r)}
}

// Publish completed meshes between frames, before admitting the next batch.
// A renderer without a loader does this at frame start. After a refusal the
// source is in the pools, so the caller and the slot can move on independently.
geometry_uploads_retire :: proc(r: ^Renderer, drawing := false) {
	s := &r.scene
	changed, shown := s.geometry_dirty, false
	for &e in s.uploads.entries {
		if !e.active || !e.done || drawing && !e.draw {continue}
		changed = true
		mesh := u32(e.request.mesh)
		m := s.meshes[mesh]
		if !e.refinement && !mesh_rays_wait(m) &&
		   !ray_cut_traceable(m, ray_cut_always(m), r.hardware_rt) {
			if m.blas_retry != 0 && m.blas_retry > s.released {
				transfer_event(r, .Mesh_Cancelled, mesh, 0, e.request.serial, e.start)
				e = {}
			} else {
				s.geometry_dirty = true
			}
			continue
		}
		if e.inputs {transfer_event(r, .Inputs_Ready, mesh, 0, e.request.serial, e.start)}
		if !e.refinement {transfer_event(r, .Mesh_Ready, mesh, 0, e.request.serial, e.start)}
		reveal := !e.refinement && !e.draw
		e = {}
		if reveal && mesh_shown(r, mesh) {shown = true}
	}
	if shown {mesh_visibility_changed(r)}
	uploads_admit(r, true)
	// Continuous instance edits or refused optional cuts need not delay the switch.
	if !drawing && s.migrating && changed {
		for &m in s.meshes {
			if m.vertex_count > 0 && !mesh_rays_wait(m) && !ray_cut_traceable(m, ray_cut_always(m), true) {return}
		}
		renderer_apply_settings(r, r.settings)
	}
}

// A mesh leaves the queue: it goes, or all of them do (handle -1).
@(private)
geometry_uploads_cancel :: proc(r: ^Renderer, handle: i64 = -1) {
	if handle < 0 {r.scene.uploads.waiting, r.scene.uploads.builds_left = false, false}
	for &e in r.scene.uploads.entries {
		if e.active && (handle < 0 || i64(e.request.mesh) == handle) {
			transfer_event(r, .Mesh_Cancelled, u32(e.request.mesh), 0, e.request.serial, e.start)
			e = {}
		}
	}
}

// Takes a range out of ranges: what they held before and after it stays.
@(private)
range_remove :: proc(ranges: ^[dynamic]Pool_Range, removed: Pool_Range) {
	if removed.count == 0 {return}
	end := removed.first + removed.count
	for i := 0; i < len(ranges); {
		held := ranges[i]
		held_end := held.first + held.count
		if held_end <= removed.first || held.first >= end {i += 1;continue}
		unordered_remove(ranges, i)
		if held.first < removed.first {append(ranges, Pool_Range{held.first, removed.first - held.first})}
		if held_end > end {append(ranges, Pool_Range{end, held_end - end})}
	}
}
