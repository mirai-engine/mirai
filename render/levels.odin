package mirai_render

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "mirai:asset"
import "mirai:rhi"
import "mirai:std/base"
import "mirai:std/geom"
import "mirai:std/jobs"
import mm "mirai:std/math"

// The levels of the chains of the meshes in the pools. As it registers a mesh
// the renderer cuts every level into clusters (level_clusters): their rows
// stay in its block of the index pool, the vertices and triangles each names
// are words of the block of its level. The coarsest levels of a mesh, up to
// GEOMETRY_ROOT_WORDS of them a level of each chain at a time, are its root,
// in its block of the vertex pool; a mesh with more keeps the compressed
// blocks of the others (Mesh_Stream) and they come and go in ranges of the
// vertex pool that only the GPU holds: a level decodes into the staging of
// the loads, which the next publication copies to its range with the row
// that names it, so the coarser level draws until then. The CPU never writes
// those ranges, which take no memory of the host, and reads such a level
// decoded from its compressed block (pooled_level_block).
//
// The cull leaves in a buffer the finest level any copy of each chain asks
// for, the eye of the view wherever it looks (cut.slang), and the CPU adds
// what the batches ask for; both come back MAX_FRAMES_IN_FLIGHT frames later.
// A chain whose finest level there is coarser than what was asked loads the
// next finer one, up to LEVEL_LOAD_WORDS a frame and within
// Settings.geometry_memory; past it, the finest levels no copy asked for in
// LEVEL_KEEP frames go, nor one a cut rays trace takes. A chain draws no finer
// than the finest level of it there (Gpu_Chain.detail).

GEOMETRY_ROOT_WORDS :: (64 << 10) / 4
// Decoded words a frame loads at most, and the bytes of the blocks they
// decode from: the staging of the loads. A level of more stays in its root.
LEVEL_LOAD_WORDS :: (8 << 20) / 4
LEVEL_LOADS_MAX :: 64
LEVEL_KEEP :: u64(90) // frames after the last ask before a level may go
GEOMETRY_MEMORY_LEAST :: u64(256) << 20
GEOMETRY_MEMORY_SHARE :: f64(0.08) // of the memory of the device
WANTED_NONE :: max(u32)
// Frames in a row with levels that found no room before Stats.problem says so.
LEVEL_SHORT_FRAMES :: 120

// What the renderer keeps of a mesh with levels out of its root.
Mesh_Stream :: struct {
	mesh:        u32,
	geometry:    asset.Mesh_Geometry, // its chains, levels, runs and the compressed blocks of its levels, in allocator
	chain_first: u32,    // its first chain among those the views ask for
	roots:       []u32,  // of each chain, the finest of its levels always there
	finest:      []u32,  // the finest there
	wanted:      []u32,  // the finest asked for, as of the last frame read back
	asked:       []u64,  // the last frame + 1 a copy asked for its finest level or a finer one
	bases:       []u32,  // of each level out of the root, where its block is while it is there; GPU_NONE: not there
	words:       []u32,  // of each level, the words of its block
	cuts:        []u8,   // of each level, a bit for each ray cut that takes it
	cut_missing: [MESH_RAY_LEVELS]u32, // levels of each cut out of the pools
	allocator:   mem.Allocator,
}

// A level decoded for the CPU, out of the pools (pooled_level_block).
Level_Scratch :: struct {
	words:   [dynamic]u32, // the block as the pools hold it
	block:   [dynamic]u8,  // as asset decodes it
	decoder: asset.Stream_Decoder,
	source:  rawptr, // the levels of the geometry it holds a level of; nil: none
	level:   u32,
}

@(private)
level_scratch_init :: proc(sc: ^Level_Scratch, a: mem.Allocator) -> bool {
	sc^ = {words = make([dynamic]u32, a), block = make([dynamic]u8, a)}
	return asset.stream_decoder_init(&sc.decoder, a) == .None
}

@(private)
level_scratch_destroy :: proc(sc: ^Level_Scratch) {
	delete(sc.words);delete(sc.block)
	asset.stream_decoder_destroy(&sc.decoder)
	sc^ = {}
}

// A level that loads, and once its row names it, its words in the staging
// until the publication copies them.
@(private)
Level_Load :: struct {
	stream: ^Mesh_Stream,
	level:  u32, // of its mesh
	base:   u32, // of its range of the vertex pool
	first:  u32, // of its words in Levels_State.staged
	block:  u32, // of its block in Levels_State.blocks
	ok:     bool,
}

// A level to load: the next finer one of a chain, by how many levels finer it is asked for.
@(private)
Level_Request :: struct {
	stream:   ^Mesh_Stream,
	chain:    u32,
	priority: u32,
	words:    u32,
}

Levels_State :: struct {
	streamed:        [dynamic]u32, // the handles of the meshes with a Mesh_Stream
	chain_rows:      u32,          // the chains the views may ask for: past the last one held
	chain_free:      [dynamic]Pool_Range,
	cpu_wanted:      [dynamic]u32, // what the CPU asked for this frame, by chain
	requests:        [dynamic]Level_Request,
	loads:           [LEVEL_LOADS_MAX]Level_Load, // of the last frame, until the publication copies them
	load_count:      int,
	scratch:         Level_Scratch,
	staged:          []u32, // LEVEL_LOAD_WORDS: the words of the loads
	blocks:          []u8,  // LEVEL_LOAD_WORDS * 4 bytes: the blocks of the loads as asset decodes them
	decoders:        []asset.Stream_Decoder, // of each worker of jobs, at least one
	jobs:            ^jobs.Job_System, // the levels decode in its jobs; nil: on the calling thread
	held:            u64, // bytes of the levels out of the roots in the pools
	wanted_buffer:   rhi.Buffer,
	wanted_rows:     u32,
	wanted_readback: [rhi.MAX_FRAMES_IN_FLIGHT]rhi.Buffer,
	wanted_frame:    [rhi.MAX_FRAMES_IN_FLIGHT]u64, // frame + 1 of what each holds; 0: nothing
	feedback_frame:  u64, // frame + 1 of the last read back
	// Of the last frame.
	requested, loaded, evicted, waiting: u32,
	loaded_bytes:    u64,
	short:           bool, // the memory of the levels is short of what the views ask for
	short_frames:    u32,
	problem_buffer:  [512]u8,
}

@(private)
levels_destroy :: proc(r: ^Renderer) {
	st := &r.scene.levels
	if d := r.device; d != nil {
		if st.wanted_buffer != 0 {rhi.buffer_destroy(d, st.wanted_buffer)}
		for b in st.wanted_readback {if b != 0 {rhi.buffer_destroy(d, b)}}
	}
	a := r.allocator
	delete(st.streamed);delete(st.chain_free);delete(st.cpu_wanted);delete(st.requests)
	delete(st.staged, a);delete(st.blocks, a)
	level_scratch_destroy(&st.scratch)
	for &d in st.decoders {asset.stream_decoder_destroy(&d)}
	delete(st.decoders, a)
	jobs := st.jobs
	st^ = {}
	st.jobs = jobs
}

// The bytes the levels out of the roots may take.
geometry_memory :: proc(r: ^Renderer) -> u64 {
	if r.settings.geometry_memory > 0 {return r.settings.geometry_memory}
	if r.device == nil {return GEOMETRY_MEMORY_LEAST}
	info := rhi.device_info(r.device)
	return max(u64(f64(info.memory) * GEOMETRY_MEMORY_SHARE), GEOMETRY_MEMORY_LEAST)
}

@(private)
chain_flags :: proc "contextless" (flags: asset.Mesh_Flags, kind: asset.Mesh_Chain_Kind) -> (bits: u32) {
	if .Has_Colors in flags {bits |= CHAIN_FLAG_COLORS}
	if .Has_Uv1 in flags {bits |= CHAIN_FLAG_UV1}
	if .Has_Surface in flags {bits |= CHAIN_FLAG_SURFACE}
	if .Exact_Places in flags {bits |= CHAIN_FLAG_EXACT}
	if .Wide_Uvs in flags {bits |= CHAIN_FLAG_WIDE}
	if kind == .Cards {bits |= CHAIN_FLAG_CARDS}
	return
}

// The words of the streams of the block of a level, less its indices.
@(private)
level_stream_words :: proc "contextless" (flags: asset.Mesh_Flags, l: asset.Mesh_Level) -> u32 {
	return u32(asset.mesh_level_layout(flags, l.vertex_count, l.index_count).indices) / 4
}

// The words of the vertices and of the triangles of a cluster in the block of its level.
@(private)
cluster_words :: proc "contextless" (c: Gpu_Cluster) -> (vertices, triangles: u32) {
	return (cluster_vertex_count(c) + 1) / 2, (3 * cluster_triangle_count(c) + 3) / 4
}

cluster_vertex_count :: #force_inline proc "contextless" (c: Gpu_Cluster) -> u32 {return (c.counts & 0xff) + 1}
cluster_triangle_count :: #force_inline proc "contextless" (c: Gpu_Cluster) -> u32 {return (c.counts >> 8) & 0xff}
cluster_slot :: #force_inline proc "contextless" (c: Gpu_Cluster) -> u32 {return (c.counts >> 16) & 0x1f}
cluster_chain :: #force_inline proc "contextless" (c: Gpu_Cluster) -> u32 {return c.cone_chain >> 16}

// The place of vertex v of a level of a chain in the space of its mesh, and
// where it goes in the next level.
@(private)
level_places :: proc "contextless" (chain: Gpu_Chain, flags: asset.Mesh_Flags, block: []u8, v: int) -> (here, next: Vec3) {
	if .Exact_Places in flags {
		pair := mem.slice_data_cast([][2]Vec3, block)[v]
		here, next = pair[0], pair[1]
	} else {
		p := mem.slice_data_cast([]asset.Vertex_Place, block)[v]
		corner := Vec3(chain.corner)
		here = corner + Vec3{f32(p.place.x), f32(p.place.y), f32(p.place.z)} * chain.span
		next = corner + Vec3{f32(p.next.x), f32(p.next.y), f32(p.next.z)} * chain.span
	}
	return
}

// Cuts a level into clusters: each run of its triangles, in their order,
// into clusters of consecutive triangles while one has room for the next
// (CLUSTER_TRIANGLES, CLUSTER_VERTICES). The rows go to records and the
// vertices and triangles of each to words, from `at` words past the base of
// the level; either may be nil. The same block always gives the same
// clusters: the renderer cuts a level again as it loads. False for a block
// that does not hold together or without memory.
@(private)
level_clusters :: proc(g: asset.Mesh_Geometry, chain: Gpu_Chain, chain_index, level: u32, block: []u8, at: u32, records: ^[dynamic]Gpu_Cluster, words: ^[dynamic]u32) -> bool {
	l := g.levels[level]
	layout := asset.mesh_level_layout(g.flags, l.vertex_count, l.index_count)
	if layout.size > len(block) || l.index_count % 3 != 0 {return false}
	indices := mem.slice_data_cast([]u16, block[layout.indices:layout.size])
	coarsest := level - chain.first_level + 2 == chain.level_count
	slot_of := make([]u16, l.vertex_count, context.temp_allocator)
	slice.fill(slot_of, max(u16))
	locals: [CLUSTER_VERTICES]u16
	corners: [CLUSTER_TRIANGLES * 3]u8
	at := at
	for run in g.runs[l.first_run:][:l.run_count] {
		if run.first_index % 3 != 0 || run.index_count % 3 != 0 || u64(run.first_index) + u64(run.index_count) > u64(len(indices)) || run.slot >= asset.MESH_MAX_SLOTS {return false}
		first := run.first_index / 3
		end := first + run.index_count / 3
		for first < end {
			vertices, triangles := u32(0), u32(0)
			t := first
			for ; t < end && triangles < CLUSTER_TRIANGLES; t += 1 {
				fresh := u32(0)
				for k in 0 ..< 3 {
					v := indices[3 * t + u32(k)]
					if u32(v) >= l.vertex_count {return false}
					if slot_of[v] == max(u16) {fresh += 1}
				}
				// The same vertex twice in a fresh triangle counts once.
				a, b, c := indices[3 * t], indices[3 * t + 1], indices[3 * t + 2]
				if slot_of[a] == max(u16) && (a == b || a == c) {fresh -= 1}
				if slot_of[b] == max(u16) && b == c {fresh -= 1}
				if vertices + fresh > CLUSTER_VERTICES {break}
				for k in 0 ..< 3 {
					v := indices[3 * t + u32(k)]
					if slot_of[v] == max(u16) {
						slot_of[v] = u16(vertices)
						locals[vertices] = v
						vertices += 1
					}
					corners[3 * triangles + u32(k)] = u8(slot_of[v])
				}
				triangles += 1
			}
			for v in locals[:vertices] {slot_of[v] = max(u16)}
			c := Gpu_Cluster{level = level, counts = (vertices - 1) | triangles << 8 | run.slot << 16, first_triangle = first}
			c.cone_chain = chain_index << 16
			vertex_words, triangle_words := cluster_words(c)
			c.vertices, c.triangles = at, at + vertex_words
			at += vertex_words + triangle_words
			if records != nil {
				cluster_bounds_make(&c, chain, g.flags, block[:layout.attributes], locals[:vertices], corners[:3 * triangles], coarsest)
				if _, error := append(records, c); error != nil {return false}
			}
			if words != nil {
				from := len(words)
				if resize(words, from + int(vertex_words + triangle_words)) != nil {return false}
				out := words[from:]
				slice.zero(out)
				for v, k in locals[:vertices] {out[k / 2] |= u32(v) << (16 * u32(k & 1))}
				for corner, k in corners[:3 * triangles] {out[vertex_words + u32(k) / 4] |= u32(corner) << (8 * u32(k & 3))}
			}
			first = t
		}
	}
	return true
}

// The box of a cluster over the places of its vertices here and in the next
// level, and the cone of the normals of its triangles there and halfway,
// where every one of them is within it. The cut never takes the coarsest
// level of a chain on its way past it (chain_wanted of cut.slang): its
// vertices stay where they are.
@(private = "file")
cluster_bounds_make :: proc(c: ^Gpu_Cluster, chain: Gpu_Chain, flags: asset.Mesh_Flags, places: []u8, locals: []u16, corners: []u8, coarsest: bool) {
	here, next: [CLUSTER_VERTICES]Vec3
	low, high := Vec3(max(f32)), Vec3(-max(f32))
	for v, k in locals {
		here[k], next[k] = level_places(chain, flags, places, int(v))
		if coarsest {next[k] = here[k]}
		low, high = linalg.min(low, here[k], next[k]), linalg.max(high, here[k], next[k])
	}
	c.low, c.high = low, high
	positions: [3 * CLUSTER_TRIANGLES * 3]geom.Vec3
	indices: [3 * CLUSTER_TRIANGLES * 3]u32
	normals: [3 * CLUSTER_TRIANGLES]Vec3
	count, normal_count := 0, 0
	for shape in 0 ..< 3 {
		blend := f32(shape) * 0.5
		for t in 0 ..< len(corners) / 3 {
			p: [3]Vec3
			for k in 0 ..< 3 {
				local := corners[3 * t + k]
				p[k] = linalg.lerp(here[local], next[local], blend)
				positions[count + k] = p[k]
				indices[count + k] = u32(count + k)
			}
			count += 3
			n := linalg.cross(p[1] - p[0], p[2] - p[0])
			length := linalg.length(n)
			if length > 1e-20 {
				normals[normal_count] = n / length
				normal_count += 1
			}
		}
	}
	if normal_count == 0 {return}
	bounds := geom.cluster_bounds(indices[:count], positions[:count])
	if !(bounds.cone_cutoff < 1) || linalg.length(bounds.cone_axis) < 0.5 {return}
	axis := mm.octahedral_encode(bounds.cone_axis)
	packed := [2]i8{mm.snorm8_pack(axis.x), mm.snorm8_pack(axis.y)}
	stored := mm.octahedral_decode({mm.snorm8_unpack(packed.x), mm.snorm8_unpack(packed.y)})
	least := f32(1)
	for n in normals[:normal_count] {least = min(least, linalg.dot(stored, n))}
	if least <= 0 {return}
	cutoff := math.ceil(math.sqrt(max(1 - least * least, 0)) * 127)
	if cutoff >= 127 {return}
	c.cone_chain |= u32(u8(packed.x)) | u32(u8(packed.y)) << 8
	c.counts |= CLUSTER_CONE | u32(u8(i8(cutoff))) << 24
}

// What a mesh registers with, made of its geometry on any thread: the rows
// of its chains, levels and clusters, the blocks of its root and of each of
// its levels, which of them are its root, and the cuts rays trace.
Mesh_Made :: struct {
	chains:    []Gpu_Chain,
	levels:    []Gpu_Level, // base: from the first word of root, GPU_NONE for a level out of it
	clusters:  []Gpu_Cluster,
	root:      []u32,  // the blocks of the levels of its root, one after another
	words:     []u32,  // of each level, the words of its block
	roots:     []u32,  // of each chain, the finest of its levels in root
	streamed:  bool,   // some level is out of root
	vertex_count, number_count: u32,
	finest_clusters: u32, // the clusters of the finest levels, first of them
	allocator: mem.Allocator,
}

mesh_made_destroy :: proc(made: ^Mesh_Made) {
	a := made.allocator
	delete(made.chains, a);delete(made.levels, a);delete(made.clusters, a);delete(made.root, a);delete(made.words, a);delete(made.roots, a)
	made^ = {}
}

// The rows of the chains of a mesh as the GPU reads them, without what the
// pools give them.
@(private = "file")
chain_rows :: proc(g: asset.Mesh_Geometry, out: []Gpu_Chain) {
	for c, k in g.chains {
		corner := Vec3{f32(c.corner.x), f32(c.corner.y), f32(c.corner.z)} * g.position_step
		out[k] = {
			corner = corner, span = g.position_step,
			bounds_min = c.bounds_min, bounds_max = c.bounds_max,
			uv = {c.uv_min.x, c.uv_min.y, c.uv_size.x, c.uv_size.y}, uv1 = {c.uv1_min.x, c.uv1_min.y, c.uv1_size.x, c.uv1_size.y},
			first_level = c.first_level, level_count = c.level_count, flags = chain_flags(g.flags, c.kind),
			first_number = g.levels[c.first_level].first_vertex, detail = 0, wanted = GPU_NONE,
		}
	}
}

// Whether the tables of a geometry hold together as the renderer reads them:
// each chain has levels, the last empty, and each level its runs.
@(private)
geometry_tables_valid :: proc(g: asset.Mesh_Geometry) -> bool {
	if len(g.chains) == 0 || len(g.chains) > 0xffff || len(g.levels) == 0 || !(g.position_step > 0) {return false}
	for c in g.chains {
		if c.level_count < 2 || c.level_count > asset.MESH_MAX_LEVELS || u64(c.first_level) + u64(c.level_count) > u64(len(g.levels)) {return false}
	}
	for l in g.levels {
		if u64(l.first_run) + u64(l.run_count) > u64(len(g.runs)) || l.vertex_count > asset.MESH_LEVEL_VERTICES {return false}
		if u64(l.data_offset) + u64(l.data_bytes) > u64(len(g.level_data)) {return false}
		if l.block_bytes < u32(asset.mesh_level_layout(g.flags, l.vertex_count, l.index_count).size) {return false}
	}
	return true
}

// Cuts every level of a mesh into clusters and chooses its root: from the
// coarsest level of each chain with triangles, a finer level of each chain
// in turn while all fit in GEOMETRY_ROOT_WORDS; whole, when whole is set.
// Any thread; what it makes is in allocator. False for a geometry that does
// not decode or hold together, or without memory.
mesh_made_build :: proc(g: asset.Mesh_Geometry, allocator := context.allocator, whole := false) -> (made: Mesh_Made, ok: bool) {
	made.allocator = allocator
	defer if !ok {mesh_made_destroy(&made)}
	if !geometry_tables_valid(g) {return}
	error: mem.Allocator_Error
	if made.chains, error = make([]Gpu_Chain, len(g.chains), allocator); error != nil {return}
	if made.levels, error = make([]Gpu_Level, len(g.levels), allocator); error != nil {return}
	if made.words, error = make([]u32, len(g.levels), allocator); error != nil {return}
	if made.roots, error = make([]u32, len(g.chains), allocator); error != nil {return}
	chain_rows(g, made.chains)
	clusters: [dynamic]Gpu_Cluster
	if clusters, error = make([dynamic]Gpu_Cluster, 0, 64, allocator); error != nil {return}
	// Once made holds them, mesh_made_destroy frees them.
	defer if !ok && made.clusters == nil {delete(clusters)}
	extra := make([]u32, len(g.levels), context.temp_allocator)
	block := make([dynamic]u8, context.temp_allocator)
	decoder: asset.Stream_Decoder
	if asset.stream_decoder_init(&decoder, context.temp_allocator) != .None {return}
	defer asset.stream_decoder_destroy(&decoder)
	// The clusters of the finest levels first, as their vertices are numbered:
	// what reads the mesh at its finest (a pose of them, the CPU) reads those.
	for coarse in 0 ..< 2 {for chain, k in made.chains {
		levels := [2]u32{chain.first_level, chain.first_level + 1} if coarse == 0 else [2]u32{chain.first_level + 1, chain.first_level + chain.level_count}
		for level in levels[0] ..< levels[1] {
			l := g.levels[level]
			if resize(&block, int(l.block_bytes)) != nil || !asset.mesh_level_block(g, int(level), block[:], &decoder) {return}
			first := u32(len(clusters))
			stream := level_stream_words(g.flags, l)
			if !level_clusters(g, chain, u32(k), level, block[:], stream, &clusters, nil) {return}
			made.levels[level] = {base = GPU_NONE, vertex_count = l.vertex_count, error = l.error, first_number = l.first_vertex, first_cluster = first, cluster_count = u32(len(clusters)) - first, chain = u32(k)}
			for c in clusters[first:] {
				vertex_words, triangle_words := cluster_words(c)
				extra[level] += vertex_words + triangle_words
			}
			made.words[level] = stream + extra[level]
		}
		if coarse == 0 {
			made.number_count += g.levels[chain.first_level].vertex_count
			made.finest_clusters = u32(len(clusters))
		}
	}}
	for l in g.levels {made.vertex_count = max(made.vertex_count, l.first_vertex + l.vertex_count)}
	made.clusters = clusters[:]
	// The root: the coarsest of each chain first, then finer ones in turn. A
	// level larger than the staging of the loads is there with the coarser ones.
	total := u32(0)
	for chain, k in made.chains {
		made.roots[k] = chain.level_count - 2
		for local in 0 ..< chain.level_count - 2 {
			level := chain.first_level + local
			if made.words[level] > LEVEL_LOAD_WORDS || g.levels[level].block_bytes > LEVEL_LOAD_WORDS * 4 {made.roots[k] = local;break}
		}
		for local in made.roots[k] ..< chain.level_count - 1 {total += made.words[chain.first_level + local]}
	}
	for grown := true; grown; {
		grown = false
		for chain, k in made.chains {
			if made.roots[k] == 0 {continue}
			more := made.words[chain.first_level + made.roots[k] - 1]
			if !whole && total + more > GEOMETRY_ROOT_WORDS {continue}
			total += more
			made.roots[k] -= 1
			grown = true
		}
	}
	// The empty last level of each chain takes nothing and is always there.
	for chain, k in made.chains {
		made.streamed ||= made.roots[k] > 0
		total += made.words[chain.first_level + chain.level_count - 1]
	}
	if made.root, error = make([]u32, total, allocator); error != nil {return}
	at := u32(0)
	for chain, k in made.chains {
		for local in made.roots[k] ..< chain.level_count {
			level := chain.first_level + local
			l := g.levels[level]
			if resize(&block, int(l.block_bytes)) != nil || !asset.mesh_level_block(g, int(level), block[:], &decoder) {return}
			if !level_block_write(g, made.chains[k], u32(k), level, block[:], made.root[at:][:made.words[level]]) {return}
			made.levels[level].base = at
			at += made.words[level]
		}
	}
	for &chain, k in made.chains {chain.detail = f32(made.roots[k])}
	return made, true
}

// Writes the block of a level as the pools hold it into out, of its words:
// its streams, then the vertices and triangles of its clusters. False for a
// block that does not decode as its clusters were cut, or without memory.
@(private)
level_block_write :: proc(g: asset.Mesh_Geometry, chain: Gpu_Chain, chain_index, level: u32, block: []u8, out: []u32) -> bool {
	l := g.levels[level]
	stream := level_stream_words(g.flags, l)
	if u32(len(out)) < stream {return false}
	copy(slice_bytes(out[:stream]), block[:stream * 4])
	// The words of the clusters go in place: past out they do not fit.
	words := slice.into_dynamic(out[stream:])
	return level_clusters(g, chain, chain_index, level, block, stream, nil, &words) && len(words) == len(out) - int(stream)
}

// What a streamed mesh keeps, in a, where it lives until the mesh goes: its
// tables, the compressed blocks of its levels and the cuts of rays that take
// each. Any thread; nil without memory.
@(private)
mesh_stream_build :: proc(g: asset.Mesh_Geometry, made: ^Mesh_Made, rays: ^Mesh_Rays, a: mem.Allocator) -> ^Mesh_Stream {
	stream, error := new(Mesh_Stream, a)
	if error != nil {return nil}
	stream.allocator = a
	ok := false
	defer if !ok {mesh_stream_free(stream)}
	stream.geometry = {flags = g.flags, position_step = g.position_step, bounds_min = g.bounds_min, bounds_max = g.bounds_max}
	if stream.geometry.chains, error = slice.clone(g.chains, a); error != nil {return nil}
	if stream.geometry.levels, error = slice.clone(g.levels, a); error != nil {return nil}
	if stream.geometry.runs, error = slice.clone(g.runs, a); error != nil {return nil}
	if stream.geometry.level_data, error = slice.clone(g.level_data, a); error != nil {return nil}
	if stream.roots, error = slice.clone(made.roots, a); error != nil {return nil}
	if stream.finest, error = slice.clone(made.roots, a); error != nil {return nil}
	if stream.words, error = slice.clone(made.words, a); error != nil {return nil}
	if stream.wanted, error = make([]u32, len(g.chains), a); error != nil {return nil}
	if stream.asked, error = make([]u64, len(g.chains), a); error != nil {return nil}
	if stream.bases, error = make([]u32, len(g.levels), a); error != nil {return nil}
	if stream.cuts, error = make([]u8, len(g.levels), a); error != nil {return nil}
	slice.fill(stream.wanted, WANTED_NONE)
	slice.fill(stream.bases, GPU_NONE)
	for cut, k in rays.cuts[:rays.count] {
		last := GPU_NONE
		for primitive in cut.primitives {
			level := made.clusters[primitive >> PRIMITIVE_TRIANGLE_BITS].level
			if level != last {stream.cuts[level] |= 1 << u8(k)}
			last = level
		}
	}
	for bits, level in stream.cuts {
		if made.levels[level].base != GPU_NONE {continue}
		for k in 0 ..< MESH_RAY_LEVELS {if bits & (1 << u8(k)) != 0 {stream.cut_missing[k] += 1}}
	}
	ok = true
	return stream
}

@(private)
mesh_stream_free :: proc(stream: ^Mesh_Stream) {
	if stream == nil {return}
	a := stream.allocator
	g := &stream.geometry
	delete(g.chains, a);delete(g.levels, a);delete(g.runs, a);delete(g.level_data, a)
	delete(stream.roots, a);delete(stream.finest, a);delete(stream.words, a);delete(stream.wanted, a);delete(stream.asked, a)
	delete(stream.bases, a);delete(stream.cuts, a)
	free(stream, a)
}

// Whether a level of a mesh is in the pools.
@(private)
level_resident :: #force_inline proc "contextless" (s: ^Scene_State, m: Mesh_Record, level: u32) -> bool {
	return s.indices[m.level_word + level * LEVEL_WORDS] != GPU_NONE
}

// A stream the renderer takes: the chains it has among those the views ask
// for, and the decoders of the loads. A load transaction; false without memory.
@(private)
mesh_stream_start :: proc(r: ^Renderer, stream: ^Mesh_Stream) -> bool {
	st := &r.scene.levels
	a := r.allocator
	count := u32(len(stream.geometry.chains))
	if st.chain_free.allocator.procedure == nil {st.chain_free.allocator = a}
	if st.cpu_wanted.allocator.procedure == nil {st.cpu_wanted.allocator = a}
	if st.requests.allocator.procedure == nil {st.requests.allocator = a}
	first := st.chain_rows
	taken := false
	for &range, at in st.chain_free {
		if range.count < count {continue}
		first = range.first
		range.first += count;range.count -= count
		if range.count == 0 {unordered_remove(&st.chain_free, at)}
		taken = true
		break
	}
	if !taken {
		if resize(&st.cpu_wanted, int(st.chain_rows + count)) != nil {return false}
		st.chain_rows += count
	}
	for k in 0 ..< count {st.cpu_wanted[first + k] = WANTED_NONE}
	stream.chain_first = first
	if st.decoders == nil {
		workers := max(jobs.worker_count(st.jobs) if st.jobs != nil else 1, 1)
		decoders, error := make([]asset.Stream_Decoder, workers, a)
		if error != nil {return false}
		for &d in decoders {
			if asset.stream_decoder_init(&d, a) == .None {continue}
			for &made in decoders {asset.stream_decoder_destroy(&made)}
			delete(decoders, a)
			return false
		}
		st.decoders = decoders
	}
	if st.staged == nil {
		error: mem.Allocator_Error
		if st.staged, error = make([]u32, LEVEL_LOAD_WORDS, a); error != nil {return false}
	}
	if st.blocks == nil {
		error: mem.Allocator_Error
		if st.blocks, error = make([]u8, LEVEL_LOAD_WORDS * 4, a); error != nil {return false}
	}
	if st.scratch.decoder.allocator.procedure == nil && !level_scratch_init(&st.scratch, a) {return false}
	return true
}

// A mesh that streams goes: its levels out of its root leave the pools and its chains are free again.
@(private)
mesh_stream_remove :: proc(r: ^Renderer, handle: u32, stream: ^Mesh_Stream) {
	s := &r.scene
	st := &s.levels
	for base, level in stream.bases {
		if base == GPU_NONE {continue}
		pool_release(&s.vertices, &s.pool_free[.Vertex], base, stream.words[level])
		st.held -= min(st.held, u64(stream.words[level]) * 4)
	}
	// Its loads the publication has not copied yet have no range to go to now.
	for k := st.load_count - 1; k >= 0; k -= 1 {
		if st.loads[k].stream != stream {continue}
		st.load_count -= 1
		st.loads[k] = st.loads[st.load_count]
	}
	count := u32(len(stream.geometry.chains))
	if count > 0 {range_add(&st.chain_free, {stream.chain_first, count})}
	for known, at in st.streamed {if known == handle {unordered_remove(&st.streamed, at);break}}
	if st.scratch.source == rawptr(raw_data(stream.geometry.levels)) {st.scratch.source = nil}
	mesh_stream_free(stream)
}

// Asks for a level of a chain of a mesh, or the next coarser there is, as a copy of it does.
@(private)
chain_ask :: proc "contextless" (s: ^Scene_State, m: Mesh_Record, chain, level: u32) {
	if m.stream == nil {return}
	row := m.stream.chain_first + chain
	if int(row) < len(s.levels.cpu_wanted) {s.levels.cpu_wanted[row] = min(s.levels.cpu_wanted[row], level)}
}

// Asks for every level of a mesh: what draws it whole, a pose and what reads it on the CPU.
@(private)
mesh_ask_whole :: proc "contextless" (s: ^Scene_State, m: Mesh_Record) {
	if m.stream == nil {return}
	for _, k in m.stream.geometry.chains {chain_ask(s, m, u32(k), 0)}
}

// Writes where the block of a level is, and the finest level of its chain there.
@(private)
level_row_write :: proc(r: ^Renderer, m: Mesh_Record, level, base: u32) {
	s := &r.scene
	stream := m.stream
	word := m.level_word + level * LEVEL_WORDS
	s.indices[word] = base
	range_add(&s.pool_dirty[.Index], {word, 1})
	chain := s.indices[word + u32(offset_of(Gpu_Level, chain)) / 4]
	detail := m.chain_word + chain * CHAIN_WORDS + u32(offset_of(Gpu_Chain, detail)) / 4
	s.indices[detail] = transmute(u32)f32(stream.finest[chain])
	range_add(&s.pool_dirty[.Index], {detail, 1})
	s.primitive_revision += 1
	s.meshes[stream.mesh].primitive_revision = s.primitive_revision
	s.geometry_dirty = true
}

// Whether a ray cut an instance traced within RAY_CUT_KEEP frames takes a level.
@(private)
level_traced :: proc "contextless" (r: ^Renderer, m: Mesh_Record, level: u32) -> bool {
	bits := m.stream.cuts[level]
	for k in 0 ..< int(m.ray_count) {
		traced := m.rays[k].traced
		if bits & (1 << u8(k)) != 0 && traced > 0 && r.frame + 1 - traced <= RAY_CUT_KEEP {return true}
	}
	return false
}

// The finest level of a chain leaves the pools: the chain steps back to the next coarser one.
@(private)
level_release :: proc(r: ^Renderer, handle, chain: u32) {
	s := &r.scene
	m := s.meshes[handle]
	stream := m.stream
	c := stream.geometry.chains[chain]
	level := c.first_level + stream.finest[chain]
	pool_release(&s.vertices, &s.pool_free[.Vertex], stream.bases[level], stream.words[level])
	s.levels.held -= min(s.levels.held, u64(stream.words[level]) * 4)
	stream.bases[level] = GPU_NONE
	stream.finest[chain] += 1
	level_row_write(r, m, level, GPU_NONE)
	for k in 0 ..< MESH_RAY_LEVELS {
		if stream.cuts[level] & (1 << u8(k)) == 0 {continue}
		// The instances that trace the cut choose another.
		if stream.cut_missing[k] == 0 {s.ray_cuts_stale = true}
		stream.cut_missing[k] += 1
	}
}

// Lets the finest levels no copy asked for go until `bytes` are free: those
// of the chains asked least recently first. False when there are not that many.
@(private = "file")
levels_evict :: proc(r: ^Renderer, bytes: u64, keep: ^Mesh_Stream) -> bool {
	s := &r.scene
	freed := u64(0)
	for freed < bytes {
		best_handle, best_chain, best_asked := GPU_NONE, u32(0), max(u64)
		for handle in s.levels.streamed {
			m := s.meshes[handle]
			stream := m.stream
			if stream == keep || m.pose_refs > 0 {continue}
			for c, k in stream.geometry.chains {
				if stream.finest[k] >= stream.roots[k] || stream.wanted[k] <= stream.finest[k] || stream.asked[k] + LEVEL_KEEP > r.frame + 1 {continue}
				if level_traced(r, m, c.first_level + stream.finest[k]) || level_loading(&s.levels, stream, c.first_level + stream.finest[k]) {continue}
				if stream.asked[k] < best_asked {best_handle, best_chain, best_asked = handle, u32(k), stream.asked[k]}
			}
		}
		if best_handle == GPU_NONE {return false}
		stream := s.meshes[best_handle].stream
		freed += u64(stream.words[stream.geometry.chains[best_chain].first_level + stream.finest[best_chain]]) * 4
		level_release(r, best_handle, best_chain)
		s.levels.evicted += 1
	}
	return true
}

@(private = "file")
level_loading :: proc "contextless" (st: ^Levels_State, stream: ^Mesh_Stream, level: u32) -> bool {
	for load in st.loads[:st.load_count] {if load.stream == stream && load.level == level {return true}}
	return false
}

// The levels of the ray cuts instances want that are not in the pools, to
// the CPU's asks: rays trace a cut once all its levels are there.
@(private = "file")
levels_ray_asks :: proc(r: ^Renderer) {
	s := &r.scene
	for handle in s.levels.streamed {
		m := s.meshes[handle]
		stream := m.stream
		always := ray_cut_always(m)
		for k in 0 ..< int(m.ray_count) {
			if k == always || stream.cut_missing[k] == 0 || !ray_cut_wanted(r, m, k) {continue}
			for c, chain in stream.geometry.chains {
				for local in 0 ..< c.level_count {
					if stream.cuts[c.first_level + local] & (1 << u8(k)) != 0 {chain_ask(s, m, u32(chain), local)}
				}
			}
		}
		if m.pose_refs > 0 {mesh_ask_whole(s, m)}
	}
}

// Reads what the cull of the frame that used slot last asked for, adds what
// the CPU asks for, and loads the levels they want.
@(private)
levels_update :: proc(r: ^Renderer, slot: int) {
	s := &r.scene
	st := &s.levels
	st.requested, st.loaded, st.evicted, st.waiting, st.loaded_bytes = 0, 0, 0, 0, 0
	if len(st.streamed) == 0 {return}
	gpu: []u32
	if frame := st.wanted_frame[slot]; frame > 0 && r.device != nil {
		if mapped := rhi.buffer_mapped(r.device, st.wanted_readback[slot]); mapped != nil {
			gpu = ([^]u32)(mapped)[:st.wanted_rows]
			st.feedback_frame = frame
		}
		st.wanted_frame[slot] = 0
	}
	batches_levels_ask(r)
	levels_ray_asks(r)
	clear(&st.requests)
	for handle in st.streamed {
		m := s.meshes[handle]
		stream := m.stream
		for c, k in stream.geometry.chains {
			row := stream.chain_first + u32(k)
			wanted := st.cpu_wanted[row]
			if int(row) < len(gpu) {wanted = min(wanted, gpu[row])}
			st.cpu_wanted[row] = WANTED_NONE
			stream.wanted[k] = wanted
			if wanted <= stream.finest[k] {stream.asked[k] = r.frame + 1}
			if wanted >= stream.finest[k] || stream.finest[k] == 0 {continue}
			level := c.first_level + stream.finest[k] - 1
			append(&st.requests, Level_Request{stream, u32(k), stream.finest[k] - wanted, stream.words[level]})
		}
	}
	slice.sort_by(st.requests[:], proc(a, b: Level_Request) -> bool {
		if a.priority != b.priority {return a.priority > b.priority}
		if a.words != b.words {return a.words < b.words}
		if a.stream.mesh != b.stream.mesh {return a.stream.mesh < b.stream.mesh}
		return a.chain < b.chain
	})
	st.requested = u32(len(st.requests))
	levels_load(r)
	st.short_frames = st.short_frames + 1 if st.short else 0
}

// Takes the room of the levels the requests ask for, within the staging, and
// decodes them into it, in the jobs of the renderer when it has them; then
// their rows say they are there, and the next publication copies both. The
// loads of the frame before wait for it: none load meanwhile.
@(private = "file")
levels_load :: proc(r: ^Renderer) {
	s := &r.scene
	st := &s.levels
	st.short = false
	// Without a GPU no publication copies the loads of the frame before.
	if r.device == nil {st.load_count = 0}
	if st.load_count > 0 {st.waiting = u32(len(st.requests));return}
	budget := geometry_memory(r)
	words, bytes := u32(0), u64(0)
	for request in st.requests {
		stream := request.stream
		level := stream.geometry.chains[request.chain].first_level + stream.finest[request.chain] - 1
		block := (u64(stream.geometry.levels[level].block_bytes) + 15) &~ u64(15)
		if st.load_count == LEVEL_LOADS_MAX || words + request.words > LEVEL_LOAD_WORDS || bytes + block > LEVEL_LOAD_WORDS * 4 {st.waiting += 1;continue}
		held := u64(request.words) * 4
		if st.held + held > budget && !levels_evict(r, st.held + held - budget, stream) {
			st.short = true
			continue
		}
		if !pool_room(r, .Vertex, int(request.words)) {st.short = true;continue}
		base, taken := pool_take(&s.vertices, &s.pool_free[.Vertex], request.words)
		if !taken {st.short = true;continue}
		st.loads[st.load_count] = {stream = stream, level = level, base = base, first = words, block = u32(bytes)}
		st.load_count += 1
		st.held += held
		words += request.words
		bytes += block
	}
	levels_decode(r)
	kept := 0
	for load in st.loads[:st.load_count] {
		stream := load.stream
		m := s.meshes[stream.mesh]
		if !load.ok {
			pool_release(&s.vertices, &s.pool_free[.Vertex], load.base, stream.words[load.level])
			st.held -= min(st.held, u64(stream.words[load.level]) * 4)
			continue
		}
		k := s.indices[m.level_word + load.level * LEVEL_WORDS + u32(offset_of(Gpu_Level, chain)) / 4]
		stream.bases[load.level] = load.base
		stream.finest[k] -= 1
		level_row_write(r, m, load.level, load.base)
		for cut in 0 ..< MESH_RAY_LEVELS {
			if stream.cuts[load.level] & (1 << u8(cut)) == 0 {continue}
			stream.cut_missing[cut] -= 1
			// The instances that want the cut may trace it now.
			if stream.cut_missing[cut] == 0 {s.ray_cuts_stale = true}
		}
		st.loads[kept] = load
		kept += 1
		st.loaded += 1
		st.loaded_bytes += u64(stream.words[load.level]) * 4
	}
	st.load_count = kept
}

// Decodes the loads into the staging, each into its own part of it.
@(private = "file")
levels_decode :: proc(r: ^Renderer) {
	Decode :: struct {r: ^Renderer, loads: []Level_Load}
	st := &r.scene.levels
	if st.load_count == 0 {return}
	decode := Decode{r, st.loads[:st.load_count]}
	run :: proc(d: ^Decode, first, last: int, worker: int) {
		s := &d.r.scene
		st := &s.levels
		at := worker if worker >= 0 && worker < len(st.decoders) else 0
		for &load in d.loads[first:last] {
			stream := load.stream
			g := stream.geometry
			block := st.blocks[load.block:][:g.levels[load.level].block_bytes]
			k := level_chain(g, load.level)
			chain := s.indices[s.meshes[stream.mesh].chain_word + k * CHAIN_WORDS:][:CHAIN_WORDS]
			load.ok = asset.mesh_level_block(g, int(load.level), block, &st.decoders[at]) &&
				level_block_write(g, (^Gpu_Chain)(raw_data(chain))^, k, load.level, block, st.staged[load.first:][:stream.words[load.level]])
		}
	}
	if js := st.jobs; js != nil && jobs.worker_count(js) > 1 && len(decode.loads) > 1 && len(st.decoders) > 1 {
		jobs.parallel_for(js, jobs.OWNER, len(decode.loads), 1, run, &decode)
	} else {
		run(&decode, 0, len(decode.loads), 0)
	}
}

// The copies of the levels loaded since the last publication, from the
// staging to their ranges, within the words the vertex buffer holds.
@(private)
levels_copies_add :: proc(r: ^Renderer, copies: ^[dynamic]Geometry_Copy, held: int) -> bool {
	s := &r.scene
	st := &s.levels
	for load in st.loads[:st.load_count] {
		words := load.stream.words[load.level]
		if int(load.base) + int(words) > held {continue}
		if _, error := append(copies, Geometry_Copy{s.vertex_buffer, u64(load.base) * 4, slice_bytes(st.staged[load.first:][:words])}); error != nil {
			set_error(r, "geometry copy allocation failed")
			return false
		}
	}
	return true
}

// After a publication: the loads it copied are done.
@(private)
levels_copies_sent :: proc(r: ^Renderer, held: int) {
	st := &r.scene.levels
	kept := 0
	for load in st.loads[:st.load_count] {
		if int(load.base) + int(load.stream.words[load.level]) <= held {continue}
		st.loads[kept] = load
		kept += 1
	}
	st.load_count = kept
}

// The chain of a level of a geometry, among its chains.
@(private)
level_chain :: proc "contextless" (g: asset.Mesh_Geometry, level: u32) -> u32 {
	for c, k in g.chains {
		if level >= c.first_level && level < c.first_level + c.level_count {return u32(k)}
	}
	return 0
}

// The buffer of what the views ask for starts each frame at WANTED_NONE, before any cull.
@(private)
levels_record_begin :: proc(r: ^Renderer, cmd: ^rhi.Command_List) {
	st := &r.scene.levels
	if st.chain_rows == 0 || r.device == nil {return}
	if st.chain_rows > st.wanted_rows {
		for b in st.wanted_readback {if b != 0 {rhi.buffer_destroy(r.device, b)}}
		if st.wanted_buffer != 0 {rhi.buffer_destroy(r.device, st.wanted_buffer)}
		st.wanted_rows = st.chain_rows + st.chain_rows / 2
		size := u64(st.wanted_rows) * 4
		st.wanted_buffer = rhi.buffer_create(r.device, {size = size, usage = {.Storage}, name = "levels wanted"})
		made := st.wanted_buffer != 0
		for &b in st.wanted_readback {
			b = rhi.buffer_create(r.device, {size = size, memory = .Readback, name = "levels wanted readback"})
			made &&= b != 0
		}
		st.wanted_frame = {}
		if !made {
			if st.wanted_buffer != 0 {rhi.buffer_destroy(r.device, st.wanted_buffer)}
			for &b in st.wanted_readback {if b != 0 {rhi.buffer_destroy(r.device, b)}; b = 0}
			st.wanted_buffer, st.wanted_rows = 0, 0
			return
		}
	}
	rhi.cmd_fill_buffer(cmd, st.wanted_buffer, 0, u64(st.wanted_rows) * 4, 0xff) // WANTED_NONE in every word
}

// What the cull of the frame asked for goes back to the CPU.
@(private)
levels_record_end :: proc(r: ^Renderer, cmd: ^rhi.Command_List, slot: int) {
	st := &r.scene.levels
	if st.wanted_buffer == 0 || st.wanted_readback[slot] == 0 {return}
	rhi.cmd_copy_buffer(cmd, st.wanted_buffer, 0, st.wanted_readback[slot], 0, u64(st.wanted_rows) * 4)
	rhi.cmd_barrier_buffer(cmd, st.wanted_readback[slot], .Host_Read)
	st.wanted_frame[slot] = r.frame + 1
}

// After a draw, whether the levels it asked for may still come: the views
// asked for levels the frames since have not loaded, or their asks have not
// come back yet. Start with draw^ zero and reset it if the view changes.
// Bound the wait at the caller, since a moving view can keep asking.
renderer_levels_settling :: proc "contextless" (r: ^Renderer, draw: ^u64) -> bool {
	if r == nil || draw == nil {return false}
	st := &r.scene.levels
	if len(st.streamed) == 0 || st.wanted_buffer == 0 {return false}
	if st.short {return false}
	if draw^ == 0 || st.requested > 0 {draw^ = r.frame}
	return st.feedback_frame < draw^
}

// Whether levels the views asked for are still on their way.
geometry_loading :: proc "contextless" (r: ^Renderer) -> bool {
	st := &r.scene.levels
	return st.requested > 0 || st.waiting > 0
}

// The counts of the levels for Stats.
@(private)
levels_stats :: proc(r: ^Renderer, s: ^Stats) {
	st := &r.scene.levels
	s.levels_requested, s.levels_loaded, s.levels_evicted, s.levels_waiting = st.requested, st.loaded, st.evicted, st.waiting
	s.level_loaded_bytes = st.loaded_bytes
	s.level_bytes, s.level_memory = st.held, geometry_memory(r)
}

// What the levels could not do, and how to avoid it; "" when nothing.
@(private)
levels_problem :: proc(r: ^Renderer) -> string {
	st := &r.scene.levels
	if st.short_frames < LEVEL_SHORT_FRAMES {return ""}
	MB :: f64(1 << 20)
	return fmt.bprintf(st.problem_buffer[:], "the %.0f MB of the levels of the meshes are short of what the views ask for: meshes near the eye stay coarser. A larger Settings.geometry_memory, or a larger geometry_detail, avoids it", f64(geometry_memory(r)) / MB)
}
