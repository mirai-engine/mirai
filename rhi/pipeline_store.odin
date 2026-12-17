package rhi

import "base:intrinsics"
import "base:runtime"
import "core:os"
import "core:slice"
import "core:sync"
import "core:time"
import "mirai:std/base"
import "mirai:std/serial"

// The compiled pipelines of a device kept across runs: one key per pipeline,
// with overlapping compiles sharing a driver blob. Every process that names
// the same file shares it (the editor and the players of an engine checkout
// all of its projects), so a write keeps the pipelines used last, those of this
// run first, while they fit in the limit: pipelines of shaders that changed and
// of projects no longer played age out by bytes. The file belongs to one device
// and driver; that of another is discarded whole, as is a file whose index does
// not read back exactly.
//
// A driver puts in the blob of each pipeline what all of them share (NVIDIA a
// dictionary of megabytes), so blobs are kept as chunks cut by their content,
// each stored once: the same bytes give the same chunks wherever they sit.
//
// The file starts with its index (its chunks and its entries), which is all a
// device reads when it is made: the bytes of a chunk are read from the file
// when a pipeline takes it, and checked against its hash the first time, so a
// process holds in memory the index and only the chunks it compiled since the
// last write. A pipeline with a chunk that does not check is dropped and
// compiled again. The file is read through a handle that stays on the file
// read even once another process replaces it.
//
// The file is written while the run adds to it, so a run that crashes, is
// killed or loses its device keeps what it compiled; each write takes in the
// index of what another process wrote there meanwhile, and streams the chunks
// to the new file from memory and from the files they are in. The procedures
// take Pipeline_Store.lock themselves; a write holds it only to lay out the
// file and to take the file it wrote, never while it reads or writes bytes, and
// a pipeline reads its chunks outside it, so the threads that compile go on.
//
// Against one device-wide VkPipelineCache blob and against the driver's own
// disk cache alone, this store ties on warm time and memory (demo, RTX 3070:
// 690, 677 and 657-756 ms of startup), keeps 10% fewer bytes than the blob
// (14.7 against 16.2 MiB), ages pipelines out, and is shared by executables of
// any name, which the driver's cache is not (a renamed one compiled for 70 s):
// the table is in the rendering skill's rhi reference, under Pipeline cache.
PIPELINE_STORE_MAGIC :: u32(0x5350_494d) // "MIPS"
PIPELINE_STORE_VERSION :: u32(4)
PIPELINE_STORE_BYTES :: 256 << 20      // the most a store file holds, and the chunks a run adds in memory
PIPELINE_STORE_READ_BYTES :: 1 << 30   // the largest file taken: one past the limit, written with a larger one, is cut to it on the next write
PIPELINE_STORE_INDEX_BYTES :: 64 << 20 // the largest index read
PIPELINE_STORE_WRITE_RATE :: 1 << 30   // bytes per second for the minimum cost of rewriting the file
PIPELINE_STORE_SAVE_SHARE :: 8         // compile cost per write cost, and file bytes per new byte
PIPELINE_CHUNK_MIN :: 2 << 10
PIPELINE_CHUNK_MAX :: 64 << 10
PIPELINE_CHUNK_BITS :: 13              // a cut after PIPELINE_CHUNK_MIN has 1 chance in 2^13 per byte

// What a driver blob is valid for: the device, its driver, and the cache UUID
// the driver gives its blobs.
Pipeline_Device :: struct {
	vendor, device, driver: u32,
	uuid:                   [16]u8,
}

Pipeline_Chunk :: struct {
	id:       [2]u64, // base.hash128 of its bytes
	data:     []u8,   // its bytes while only memory has them: this run added it and no write took it yet
	at:       i64,    // where its bytes start in its file
	size:     int,
	file:     int,    // its file, an index + 1 into Pipeline_Store.files; 0: data has it, or nothing (refs 0)
	refs:     int,    // entries that hold it
	verified: bool,   // its bytes hash to id: a chunk of a file is checked when an entry first takes it
	bad:      bool,   // its bytes do not hash to id: no entry is taken or written with it
}

Pipeline_Entry :: struct {
	key:    u64,
	chunks: []u32, // indices into Pipeline_Store.chunks, in the order of the blob
	size:   int,   // bytes of the blob
	last:   i64,   // when a run last used it, in Unix nanoseconds, as the file says
	used:   u64,   // when this run used it, counted in uses of the store; 0 = not used
}

Pipeline_Store :: struct {
	device:    Pipeline_Device,
	limit:     int, // the most bytes of the file, and of the chunks only memory has
	files:     [dynamic]serial.Read_File, // the files chunks are read from; nil once none is
	chunks:    [dynamic]Pipeline_Chunk,
	by_id:     base.Hash_Map(u32), // id[0] of a chunk that holds bytes -> its index
	entries:   [dynamic]Pipeline_Entry,
	by_key:    base.Hash_Map(u32), // key of an entry -> its index
	owned:     int, // bytes of the chunks only memory has
	unsaved:   time.Duration, // what the driver took to compile the pipelines added since the file was written
	save_cost: time.Duration, // what the last write of the file took
	uses:      u64,
	gear:      [256]u64, // the value of each byte in the rolling hash that cuts chunks
	lock:      sync.Mutex, // pipelines are created on several threads
	reading:   int,  // threads that read files outside the lock: a file no chunk is in closes once none does
	save_lock: sync.Mutex, // serializes file replacements independently of compilation
	writing:   bool, // a write copies the bytes of chunks outside the lock: those released wait in retired
	retired:   [dynamic][]u8,
	stamp:     [2]i64, // modification time and size of the file as this store last read or wrote it
	allocator: runtime.Allocator,
}

// The file: STORE_HEADER bytes, the index (a CHUNK_HEADER for each chunk, then
// each entry: ENTRY_HEADER and the u32 index of each of its chunks), and the
// bytes of the chunks in their order.
@(private = "file")
STORE_HEADER :: 48
@(private = "file")
CHUNK_HEADER :: 24
@(private = "file")
ENTRY_HEADER :: 20

pipeline_store_init :: proc(s: ^Pipeline_Store, device: Pipeline_Device, limit := PIPELINE_STORE_BYTES, allocator := context.allocator) {
	s^ = {device = device, limit = limit, allocator = allocator}
	s.files.allocator = allocator
	s.chunks.allocator = allocator
	s.entries.allocator = allocator
	s.retired.allocator = allocator
	for &g, i in s.gear {g = base.hash_u64(u64(i) + 1)}
}

pipeline_store_destroy :: proc(s: ^Pipeline_Store) {
	pipeline_store_clear(s)
	delete(s.files)
	delete(s.retired)
	s^ = {}
}

@(private = "file")
pipeline_store_clear :: proc(s: ^Pipeline_Store) {
	for c in s.chunks {if c.file == 0 {delete(c.data, s.allocator)}}
	for e in s.entries {delete(e.chunks, s.allocator)}
	for r in s.retired {delete(r, s.allocator)}
	for f in s.files {if f != nil {serial.file_close(f)}}
	clear(&s.retired)
	clear(&s.files)
	delete(s.chunks)
	delete(s.entries)
	base.hash_map_destroy(&s.by_id)
	base.hash_map_destroy(&s.by_key)
	s.chunks, s.entries, s.owned, s.unsaved, s.save_cost = {}, {}, 0, 0, 0
	s.chunks.allocator = s.allocator
	s.entries.allocator = s.allocator
}

// Reads the index of the store of path, after removing what processes that
// ended left of their writes. A file that is missing, of another device or
// version, or whose index does not read back exactly leaves the store empty:
// the next save replaces it. Says which of those it found.
pipeline_store_load :: proc(s: ^Pipeline_Store, path: string) -> Pipeline_Store_State {
	serial.file_remove_stale(path)
	stamp := pipeline_file_stamp(path, s.allocator)
	index, state := pipeline_index_read(s.device, path, s.allocator)
	defer delete(index.bytes, s.allocator)
	sync.guard(&s.lock)
	s.stamp = stamp
	if state != .Read {return state}
	pipeline_store_clear(s)
	if !pipeline_index_take(s, index) {pipeline_store_clear(s); return .Unreadable}
	return .Read
}

@(private = "file")
pipeline_file_stamp :: proc(path: string, allocator: runtime.Allocator) -> [2]i64 {
	info, error := os.stat(path, allocator)
	if error != nil {return {}}
	defer os.file_info_delete(info, allocator)
	return {time.to_unix_nanoseconds(info.modification_time), info.size}
}

// The index of a file, and the handle it was read through, which reads the
// chunks of that file whatever replaces it later.
@(private = "file")
Pipeline_Index :: struct {
	file:                     serial.Read_File,
	size:                     i64, // of the file
	chunk_count, entry_count: int,
	bytes:                    []u8,
}

// The index of the file of path when it is valid for device; the handle is
// open only when it is Read.
@(private = "file")
pipeline_index_read :: proc(device: Pipeline_Device, path: string, allocator: runtime.Allocator) -> (index: Pipeline_Index, state: Pipeline_Store_State) {
	file, error := serial.file_open_read(path)
	if error != .None {return {}, .Missing if error == .Not_Found else .Unreadable}
	state = .Unreadable
	defer if state != .Read {serial.file_close(file)}
	size, sized := serial.file_size(file)
	header: [STORE_HEADER]u8
	if !sized || size < STORE_HEADER || size > PIPELINE_STORE_READ_BYTES || !serial.file_read_at(file, 0, header[:]) {return}
	if store_read_u32(header[:], 0) != PIPELINE_STORE_MAGIC || store_read_u32(header[:], 4) != PIPELINE_STORE_VERSION {return}
	theirs := Pipeline_Device{vendor = store_read_u32(header[:], 8), device = store_read_u32(header[:], 12), driver = store_read_u32(header[:], 16)}
	copy(theirs.uuid[:], header[32:48])
	if theirs != device {state = .Other_Device; return}
	chunk_count, entry_count, index_bytes := int(store_read_u32(header[:], 20)), int(store_read_u32(header[:], 24)), int(store_read_u32(header[:], 28))
	if index_bytes > PIPELINE_STORE_INDEX_BYTES || i64(index_bytes) > size - STORE_HEADER {return}
	if chunk_count > index_bytes / CHUNK_HEADER || entry_count > (index_bytes - chunk_count * CHUNK_HEADER) / ENTRY_HEADER {return}
	bytes, alloc_error := make([]u8, index_bytes, allocator)
	if alloc_error != nil {return}
	if !serial.file_read_at(file, STORE_HEADER, bytes) {delete(bytes, allocator); return}
	return {file = file, size = size, chunk_count = chunk_count, entry_count = entry_count, bytes = bytes}, .Read
}

// Takes the index of a file into an empty store, with its handle: false when
// it does not read back exactly, the handle then closed with the store.
@(private = "file")
pipeline_index_take :: proc(s: ^Pipeline_Store, index: Pipeline_Index) -> bool {
	if _, error := append(&s.files, index.file); error != nil {serial.file_close(index.file); return false}
	file := len(s.files)
	data := index.bytes
	if reserve(&s.chunks, index.chunk_count) != nil || reserve(&s.entries, index.entry_count) != nil {return false}
	if !base.hash_map_init(&s.by_id, max(index.chunk_count, 1), s.allocator) || !base.hash_map_init(&s.by_key, max(index.entry_count, 1), s.allocator) {return false}
	at, offset := 0, i64(STORE_HEADER + len(data))
	for _ in 0 ..< index.chunk_count {
		id := [2]u64{store_read_u64(data, at), store_read_u64(data, at + 8)}
		size := int(store_read_u32(data, at + 16))
		at += CHUNK_HEADER
		if size == 0 || size > PIPELINE_CHUNK_MAX || i64(size) > index.size - offset {return false}
		if base.hash_map_contains(&s.by_id, id[0]) || !base.hash_map_set(&s.by_id, id[0], u32(len(s.chunks))) {return false}
		append(&s.chunks, Pipeline_Chunk{id = id, at = offset, size = size, file = file})
		offset += i64(size)
	}
	if offset != index.size {return false}
	for _ in 0 ..< index.entry_count {
		if len(data) - at < ENTRY_HEADER {return false}
		key, last, count := store_read_u64(data, at), i64(store_read_u64(data, at + 8)), int(store_read_u32(data, at + 16))
		at += ENTRY_HEADER
		if count == 0 || count > (len(data) - at) / 4 || base.hash_map_contains(&s.by_key, key) {return false}
		chunks, error := make([]u32, count, s.allocator)
		if error != nil {return false}
		size := 0
		for &c in chunks {
			c = store_read_u32(data, at)
			at += 4
			if int(c) >= len(s.chunks) {delete(chunks, s.allocator); return false}
			size += s.chunks[c].size
		}
		for c in chunks {s.chunks[c].refs += 1}
		base.hash_map_set(&s.by_key, key, u32(len(s.entries)))
		append(&s.entries, Pipeline_Entry{key = key, chunks = chunks, size = size, last = last})
	}
	if at != len(data) {return false}
	for c in s.chunks {if c.refs == 0 {return false}}
	return true
}

// Whether the store has a blob of key: the driver makes that pipeline from
// it, without compiling it.
pipeline_store_has :: proc(s: ^Pipeline_Store, key: u64) -> bool {
	sync.lock(&s.lock)
	defer sync.unlock(&s.lock)
	_, found := base.hash_map_get(&s.by_key, key)
	return found
}

// A copy of the blob of key, in allocator, marked as used by this run; nil
// without one, without memory, or when a chunk of it read from its file does
// not match its hash: then the entry is dropped and the pipeline compiles again.
pipeline_store_find :: proc(s: ^Pipeline_Store, key: u64, allocator := context.allocator) -> []u8 {
	sync.lock(&s.lock)
	defer sync.unlock(&s.lock)
	i, found := base.hash_map_get(&s.by_key, key)
	if !found {return nil}
	chunks := s.entries[i].chunks
	blob, error := make([]u8, s.entries[i].size, allocator)
	if error != nil {return nil}
	whole := pipeline_store_gather(s, chunks, blob)
	// Reading the file let other threads replace or drop the entry meanwhile.
	if i, found = base.hash_map_get(&s.by_key, key); found && raw_data(s.entries[i].chunks) == raw_data(chunks) {
		if whole {
			s.uses += 1
			s.entries[i].used = s.uses
		} else {
			pipeline_store_drop(s, int(i))
		}
	}
	pipeline_store_close_unread(s)
	if !whole {delete(blob, allocator); return nil}
	return blob
}

// Copies the bytes of chunks into out, those in memory under the lock and
// those of files without it, which it gives up meanwhile: held on entry and on
// return. A chunk of a file is checked against its hash the first time it is
// read; one that does not check is bad, and so is what holds it: false.
@(private = "file")
pipeline_store_gather :: proc(s: ^Pipeline_Store, chunks: []u32, out: []u8) -> bool {
	Read :: struct {chunk: u32, file: serial.Read_File, at: i64, into, size: int, id: [2]u64, verified: bool}
	reads, reads_error := make([dynamic]Read, 0, len(chunks), s.allocator)
	if reads_error != nil {return false}
	defer delete(reads)
	at := 0
	for c in chunks {
		chunk := &s.chunks[c]
		if chunk.bad || chunk.refs == 0 {return false}
		if chunk.file == 0 {
			copy(out[at:], chunk.data)
		} else if _, error := append(&reads, Read{c, s.files[chunk.file - 1], chunk.at, at, chunk.size, chunk.id, chunk.verified}); error != nil {
			return false
		}
		at += chunk.size
	}
	if len(reads) == 0 {return true}
	s.reading += 1
	sync.unlock(&s.lock)
	failed := len(reads)
	for r, n in reads {
		piece := out[r.into:][:r.size]
		if !serial.file_read_at(r.file, r.at, piece) || !r.verified && base.hash128(piece) != r.id {failed = n; break}
	}
	sync.lock(&s.lock)
	s.reading -= 1
	pipeline_store_close_unread(s)
	for r in reads[:failed] {s.chunks[r.chunk].verified = true}
	if failed == len(reads) {return true}
	// The entries that share it fail when they are taken; a blob put with the
	// bytes it should have makes a chunk of its own.
	bad := &s.chunks[reads[failed].chunk]
	bad.bad = true
	if found, exists := base.hash_map_get(&s.by_id, bad.id[0]); exists && found == reads[failed].chunk {base.hash_map_remove(&s.by_id, bad.id[0])}
	return false
}

// Closes the files no chunk is in any more, unless a thread reads one.
@(private = "file")
pipeline_store_close_unread :: proc(s: ^Pipeline_Store) {
	if s.reading > 0 {return}
	open := false
	for f in s.files {open ||= f != nil}
	if !open {return}
	held, error := make([]bool, len(s.files), s.allocator)
	if error != nil {return}
	defer delete(held, s.allocator)
	for c in s.chunks {if c.file != 0 && c.refs > 0 {held[c.file - 1] = true}}
	for &f, i in s.files {
		if f != nil && !held[i] {serial.file_close(f); f = nil}
	}
}

// The length of the chunk data starts with: where the rolling hash of the last
// 64 bytes has its top PIPELINE_CHUNK_BITS clear, between PIPELINE_CHUNK_MIN
// and PIPELINE_CHUNK_MAX.
pipeline_chunk_length :: proc(gear: ^[256]u64, data: []u8) -> int {
	end := min(len(data), PIPELINE_CHUNK_MAX)
	if end <= PIPELINE_CHUNK_MIN {return end}
	h: u64
	for i in max(PIPELINE_CHUNK_MIN - 64, 0) ..< end {
		h = h << 1 + gear[data[i]]
		if i + 1 >= PIPELINE_CHUNK_MIN && h >> (64 - PIPELINE_CHUNK_BITS) == 0 {return i + 1}
	}
	return end
}

@(private = "file")
Pipeline_Cut :: struct {
	length: int,
	id:     [2]u64,
}

// Keeps a copy of data, the blob of this run for keys. Past the limit the
// pipelines this run used longest ago go first; a blob that does not fit at all
// is not kept. took: what the driver took to compile it. due: what was added
// since the file was written took long enough to call for pipeline_store_save,
// so a process that ends without device_destroy loses little compiling.
// Cutting and hashing run before the lock: they read only data and the gear.
// Each key owns its list of chunk indices so replacement and eviction remain independent.
pipeline_store_put :: proc(s: ^Pipeline_Store, keys: []u64, data: []u8, took: time.Duration = 0) -> (due: bool) {
	if len(keys) == 0 || len(data) == 0 || len(data) > s.limit {return}
	cuts := make([dynamic]Pipeline_Cut, s.allocator)
	defer delete(cuts)
	for at := 0; at < len(data); {
		length := pipeline_chunk_length(&s.gear, data[at:])
		if _, error := append(&cuts, Pipeline_Cut{length, base.hash128(data[at:][:length])}); error != nil {return}
		at += length
	}
	sync.guard(&s.lock)
	if !pipeline_store_check(s, cuts[:], data) {return}
	for key in keys {
		if i, found := base.hash_map_get(&s.by_key, key); found {pipeline_store_drop(s, int(i))}
	}
	pipeline_store_evict(s, len(data))
	for key in keys {
		if base.hash_map_contains(&s.by_key, key) {continue}
		if !pipeline_store_insert(s, key, data, cuts[:]) {return}
	}
	s.unsaved += took
	// A checkpoint rewrites the whole file, even when a costly compile adds only a few
	// distinct chunks. Batch those bytes, but bound the compile work lost on a crash.
	size := min(s.stamp[1], i64(s.limit))
	cost := max(s.save_cost, time.Duration(size * i64(time.Second) / PIPELINE_STORE_WRITE_RATE))
	interval := cost * PIPELINE_STORE_SAVE_SHARE
	if i64(s.owned) * PIPELINE_STORE_SAVE_SHARE < size {interval *= PIPELINE_STORE_SAVE_SHARE}
	return s.unsaved > max(interval, 2 * time.Second)
}

@(private = "file")
pipeline_store_insert :: proc(s: ^Pipeline_Store, key: u64, data: []u8, cuts: []Pipeline_Cut) -> bool {
	if !pipeline_map_room(&s.by_key, s.allocator) {return false}
	chunks, error := make([]u32, len(cuts), s.allocator)
	if error != nil {return false}
	at := 0
	for cut, n in cuts {
		index, ok := pipeline_store_chunk(s, data[at:][:cut.length], cut.id)
		if !ok {
			for taken in chunks[:n] {pipeline_store_release(s, taken)}
			delete(chunks, s.allocator)
			return false
		}
		chunks[n] = index
		at += cut.length
	}
	s.uses += 1
	if _, append_error := append(&s.entries, Pipeline_Entry{key = key, chunks = chunks, size = len(data), used = s.uses}); append_error != nil {
		for c in chunks {pipeline_store_release(s, c)}
		delete(chunks, s.allocator)
		return false
	}
	base.hash_map_set(&s.by_key, key, u32(len(s.entries) - 1))
	return true
}

// Compares the chunks of files the cuts of data would share, not checked
// yet, with those bytes, reading them without the lock, which it gives up
// meanwhile: held on entry and on return. One that differs is bad: the
// entries that hold it fail when they are taken, and data makes a chunk of
// its own. False without memory.
@(private = "file")
pipeline_store_check :: proc(s: ^Pipeline_Store, cuts: []Pipeline_Cut, data: []u8) -> bool {
	Check :: struct {chunk: u32, file: serial.Read_File, at: i64, from, size: int}
	checks: [dynamic]Check
	checks.allocator = s.allocator
	defer delete(checks)
	from := 0
	for cut in cuts {
		defer from += cut.length
		found, exists := base.hash_map_get(&s.by_id, cut.id[0])
		if !exists {continue}
		chunk := &s.chunks[found]
		if chunk.id != cut.id || chunk.verified || chunk.file == 0 {continue}
		if chunk.size != cut.length {
			chunk.bad = true
			base.hash_map_remove(&s.by_id, chunk.id[0])
			continue
		}
		if _, error := append(&checks, Check{found, s.files[chunk.file - 1], chunk.at, from, cut.length}); error != nil {return false}
	}
	if len(checks) == 0 {return true}
	buffer, error := make([]u8, PIPELINE_CHUNK_MAX, s.allocator)
	if error != nil {return false}
	defer delete(buffer, s.allocator)
	same, same_error := make([]bool, len(checks), s.allocator)
	if same_error != nil {return false}
	defer delete(same, s.allocator)
	s.reading += 1
	sync.unlock(&s.lock)
	for c, n in checks {
		piece := buffer[:c.size]
		same[n] = serial.file_read_at(c.file, c.at, piece) && string(piece) == string(data[c.from:][:c.size])
	}
	sync.lock(&s.lock)
	s.reading -= 1
	pipeline_store_close_unread(s)
	for c, n in checks {
		chunk := &s.chunks[c.chunk]
		if same[n] {chunk.verified = true; continue}
		chunk.bad = true
		if found, exists := base.hash_map_get(&s.by_id, chunk.id[0]); exists && found == c.chunk {base.hash_map_remove(&s.by_id, chunk.id[0])}
	}
	return true
}

// Room in m for one more key: it doubles when full. False without memory.
@(private = "file")
pipeline_map_room :: proc(m: ^base.Hash_Map(u32), allocator: runtime.Allocator) -> bool {
	if m.keys == nil {return base.hash_map_init(m, 64, allocator)}
	return m.count < m.capacity || base.hash_map_grow(m, 2 * m.capacity)
}

// Drops the entries that hold chunks only memory has, those this run used
// longest ago first, until size more bytes of them fit in the limit. The
// candidates are found and ordered once.
@(private = "file")
pipeline_store_evict :: proc(s: ^Pipeline_Store, size: int) {
	if s.owned + size <= s.limit {return}
	Candidate :: struct {key: u64, used: u64, last: i64}
	candidates := make([dynamic]Candidate, s.allocator)
	defer delete(candidates)
	outer: for e in s.entries {
		for c in e.chunks {
			if s.chunks[c].file == 0 {
				append(&candidates, Candidate{e.key, e.used, e.last})
				continue outer
			}
		}
	}
	slice.sort_by(candidates[:], proc(a, b: Candidate) -> bool {
		if (a.used == 0) != (b.used == 0) {return a.used == 0}
		return a.last < b.last if a.used == 0 else a.used < b.used
	})
	for c in candidates {
		if s.owned + size <= s.limit {return}
		if i, found := base.hash_map_get(&s.by_key, c.key); found {pipeline_store_drop(s, int(i))}
	}
}

// The index of a chunk with those bytes, whose hash is id, held once more: the
// one the store has, which a chunk of a file is taken for by its id alone (its
// bytes are checked when it is read), or a copy. Not ok without memory.
@(private = "file")
pipeline_store_chunk :: proc(s: ^Pipeline_Store, bytes: []u8, id: [2]u64) -> (index: u32, ok: bool) {
	if found, exists := base.hash_map_get(&s.by_id, id[0]); exists && s.chunks[found].id == id && s.chunks[found].size == len(bytes) {
		s.chunks[found].refs += 1
		return found, true
	}
	if !pipeline_map_room(&s.by_id, s.allocator) {return 0, false}
	data, error := make([]u8, len(bytes), s.allocator)
	if error != nil {return 0, false}
	copy(data, bytes)
	index = u32(len(s.chunks))
	if _, append_error := append(&s.chunks, Pipeline_Chunk{id = id, data = data, size = len(data), refs = 1, verified = true}); append_error != nil {
		delete(data, s.allocator)
		return 0, false
	}
	// Another chunk with the same id[0] keeps the slot: this one is only not shared.
	if !base.hash_map_contains(&s.by_id, id[0]) {base.hash_map_set(&s.by_id, id[0], index)}
	s.owned += len(data)
	return index, true
}

@(private = "file")
pipeline_store_release :: proc(s: ^Pipeline_Store, index: u32) {
	c := &s.chunks[index]
	c.refs -= 1
	if c.refs > 0 {return}
	if found, exists := base.hash_map_get(&s.by_id, c.id[0]); exists && found == index {base.hash_map_remove(&s.by_id, c.id[0])}
	if c.file == 0 && c.data != nil {
		s.owned -= len(c.data)
		// A write may be copying it; without memory to wait in retired it is left, never freed under the write.
		if !s.writing {delete(c.data, s.allocator)} else {append(&s.retired, c.data)}
	}
	c.data, c.file = nil, 0
}

@(private = "file")
pipeline_store_drop :: proc(s: ^Pipeline_Store, i: int) {
	e := s.entries[i]
	for c in e.chunks {pipeline_store_release(s, c)}
	delete(e.chunks, s.allocator)
	base.hash_map_remove(&s.by_key, e.key)
	unordered_remove(&s.entries, i)
	if i < len(s.entries) {base.hash_map_set(&s.by_key, s.entries[i].key, u32(i))}
}

// Where the bytes of a chunk of the next file are read from while it is
// written outside the lock: data, or else file at at.
@(private = "file")
Pipeline_Source :: struct {
	id:   [2]u64,
	data: []u8,
	file: serial.Read_File,
	at:   i64,
	size: int,
}

// What the next file holds, laid out under the lock in temporary memory: its
// chunks in file order, and its entries with the indices of those chunks and
// the time each was last used.
@(private = "file")
Pipeline_Layout :: struct {
	size, index: int, // bytes of the file and of its index
	sources:     []Pipeline_Source, // the chunks of the file, in its order
	placed:      []u32, // by chunk of the store when laid out: its index in the file + 1; 0: it is not in it
	entries:     []Pipeline_Entry,
}

// The entries this run used, the last used first, then those of earlier runs
// and of other processes, the last used first, while they fit in s.limit, each
// chunk once. Those this run used are written as used at now, a nanosecond
// apart in that order, so the next run keeps it.
@(private = "file")
pipeline_store_layout :: proc(s: ^Pipeline_Store, now: i64) -> (layout: Pipeline_Layout, ok: bool) {
	order, order_error := make([]Pipeline_Entry, len(s.entries), context.temp_allocator)
	placed, placed_error := make([]u32, len(s.chunks), context.temp_allocator)
	// The rank + 1 of the entry that last counted a chunk, so one a blob holds twice counts once.
	seen, seen_error := make([]u32, len(s.chunks), context.temp_allocator)
	if order_error != nil || placed_error != nil || seen_error != nil {return}
	copy(order, s.entries[:])
	slice.sort_by(order, proc(a, b: Pipeline_Entry) -> bool {
		if (a.used != 0) != (b.used != 0) {return a.used != 0}
		return a.used > b.used if a.used != 0 else a.last > b.last
	})
	layout.size = STORE_HEADER
	chunk_count, kept, index_bytes := 0, 0, 0
	outer: for e, rank in order {
		cost := ENTRY_HEADER + 4 * len(e.chunks)
		index_cost := cost
		for c in e.chunks {
			if s.chunks[c].bad {continue outer}
			if placed[c] != 0 || seen[c] == u32(rank + 1) {continue}
			seen[c] = u32(rank + 1)
			cost += CHUNK_HEADER + s.chunks[c].size
			index_cost += CHUNK_HEADER
		}
		if cost > s.limit - layout.size || index_cost > PIPELINE_STORE_INDEX_BYTES - index_bytes {continue}
		for c in e.chunks {
			if placed[c] == 0 {chunk_count += 1; placed[c] = u32(chunk_count)}
		}
		layout.size += cost
		index_bytes += index_cost
		order[kept] = e
		kept += 1
	}
	sources, sources_error := make([]Pipeline_Source, chunk_count, context.temp_allocator)
	if sources_error != nil {return}
	for p, c in placed {
		if p == 0 {continue}
		chunk := s.chunks[c]
		sources[p - 1] = {id = chunk.id, data = chunk.data, at = chunk.at, size = chunk.size}
		if chunk.file != 0 {sources[p - 1].file = s.files[chunk.file - 1]}
		layout.index += CHUNK_HEADER
	}
	layout.sources, layout.placed, layout.entries = sources, placed, order[:kept]
	for &e, rank in layout.entries {
		indices, error := make([]u32, len(e.chunks), context.temp_allocator)
		if error != nil {return}
		for c, n in e.chunks {indices[n] = placed[c] - 1}
		e.chunks = indices
		if e.used != 0 {e.last = now - i64(rank)}
		layout.index += ENTRY_HEADER + 4 * len(e.chunks)
	}
	return layout, true
}

// Streams the file of a layout to path, in one rename, and returns a handle
// that reads it. Outside the lock: a chunk released meanwhile keeps its bytes
// in retired, and no file a chunk is read from closes while s.reading counts
// the write.
@(private = "file")
pipeline_store_write :: proc(s: ^Pipeline_Store, path: string, layout: Pipeline_Layout) -> (written: serial.Read_File, ok: bool) {
	index, index_error := make([]u8, STORE_HEADER + layout.index, context.temp_allocator)
	if index_error != nil {return}
	store_write_u32(index, 0, PIPELINE_STORE_MAGIC)
	store_write_u32(index, 4, PIPELINE_STORE_VERSION)
	store_write_u32(index, 8, s.device.vendor)
	store_write_u32(index, 12, s.device.device)
	store_write_u32(index, 16, s.device.driver)
	store_write_u32(index, 20, u32(len(layout.sources)))
	store_write_u32(index, 24, u32(len(layout.entries)))
	store_write_u32(index, 28, u32(layout.index))
	copy(index[32:48], s.device.uuid[:])
	at := STORE_HEADER
	for chunk in layout.sources {
		store_write_u64(index, at, chunk.id[0])
		store_write_u64(index, at + 8, chunk.id[1])
		store_write_u32(index, at + 16, u32(chunk.size))
		at += CHUNK_HEADER
	}
	for e in layout.entries {
		store_write_u64(index, at, e.key)
		store_write_u64(index, at + 8, u64(e.last))
		store_write_u32(index, at + 16, u32(len(e.chunks)))
		at += ENTRY_HEADER
		for c in e.chunks {store_write_u32(index, at, c); at += 4}
	}
	f, error := serial.file_atomic_begin(path)
	if error != .None {return}
	if !serial.file_atomic_write(&f, index) {serial.file_atomic_abort(&f); return}
	// The bytes of the chunks, gathered into pieces of a few chunks.
	buffer, buffer_error := make([]u8, 16 * PIPELINE_CHUNK_MAX, context.temp_allocator)
	if buffer_error != nil {serial.file_atomic_abort(&f); return}
	filled := 0
	for chunk in layout.sources {
		if len(buffer) - filled < chunk.size {
			if !serial.file_atomic_write(&f, buffer[:filled]) {serial.file_atomic_abort(&f); return}
			filled = 0
		}
		piece := buffer[filled:][:chunk.size]
		if chunk.file == nil {
			copy(piece, chunk.data)
		} else if !serial.file_read_at(chunk.file, chunk.at, piece) {
			serial.file_atomic_abort(&f)
			return
		}
		filled += chunk.size
	}
	if !serial.file_atomic_write(&f, buffer[:filled]) {serial.file_atomic_abort(&f); return}
	if serial.file_atomic_commit(&f, reader = &written) != .None {return nil, false}
	return written, true
}

// Takes the file a layout was written to (nil: none was) as the one its chunks
// are read from: their bytes in memory go, as do the entries with a chunk of
// an older file that the new one left out. Under the lock.
@(private = "file")
pipeline_store_written :: proc(s: ^Pipeline_Store, layout: Pipeline_Layout, written: serial.Read_File) -> bool {
	file := 0
	if written != nil {
		if _, error := append(&s.files, written); error != nil {serial.file_close(written); return false}
		file = len(s.files)
	}
	positions, error := make([]i64, len(layout.sources), context.temp_allocator)
	if error != nil {return false}
	at := i64(STORE_HEADER + layout.index)
	for chunk, p in layout.sources {positions[p] = at; at += i64(chunk.size)}
	left := false
	for p, c in layout.placed {
		chunk := &s.chunks[c]
		if chunk.refs == 0 {continue}
		if p == 0 {left ||= chunk.file != 0; continue}
		if chunk.file == 0 {
			s.owned -= len(chunk.data)
			delete(chunk.data, s.allocator)
			chunk.data = nil
		}
		chunk.file, chunk.at = file, positions[p - 1]
	}
	if !left {return true}
	for i := 0; i < len(s.entries); {
		older := false
		for c in s.entries[i].chunks {older ||= s.chunks[c].file != 0 && s.chunks[c].file != file}
		if older {pipeline_store_drop(s, i)} else {i += 1}
	}
	return true
}

// A compile thread skips its checkpoint while another writer is active.
pipeline_store_save :: proc(s: ^Pipeline_Store, path: string) -> bool {
	if !sync.try_lock(&s.save_lock) {return false}
	defer sync.unlock(&s.save_lock)
	return pipeline_store_replace(s, path)
}

// At the end of a batch, wait for any checkpoint and write only what it missed.
pipeline_store_flush :: proc(s: ^Pipeline_Store, path: string) -> bool {
	sync.guard(&s.save_lock)
	sync.lock(&s.lock)
	pending := s.unsaved != 0 || s.owned != 0
	sync.unlock(&s.lock)
	return !pending || pipeline_store_replace(s, path)
}

// Under save_lock, merge other processes' entries and replace the file in a single rename.
@(private = "file")
pipeline_store_replace :: proc(s: ^Pipeline_Store, path: string) -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	start := time.tick_now()
	sync.lock(&s.lock)
	prev_stamp := s.stamp
	sync.unlock(&s.lock)
	if stamp := pipeline_file_stamp(path, s.allocator); stamp != prev_stamp && stamp != {} {pipeline_store_merge(s, path)}
	sync.lock(&s.lock)
	layout, ok := pipeline_store_layout(s, time.to_unix_nanoseconds(time.now()))
	s.unsaved = 0
	s.writing = ok
	s.reading += 1
	sync.unlock(&s.lock)
	written: serial.Read_File
	if ok && len(layout.entries) > 0 {written, ok = pipeline_store_write(s, path, layout)}
	sync.lock(&s.lock)
	s.writing = false
	s.reading -= 1
	for r in s.retired {delete(r, s.allocator)}
	clear(&s.retired)
	if ok {ok = pipeline_store_written(s, layout, written)}
	pipeline_store_close_unread(s)
	sync.unlock(&s.lock)
	if !ok {return false}
	if written == nil {
		removed := os.remove(path) == nil || !os.exists(path)
		if removed {
			sync.lock(&s.lock)
			s.stamp = {}
			sync.unlock(&s.lock)
		}
		return removed
	}
	next_stamp := pipeline_file_stamp(path, s.allocator)
	sync.lock(&s.lock)
	s.stamp = next_stamp
	s.save_cost = time.tick_since(start)
	sync.unlock(&s.lock)
	return true
}

// Takes in the entries of the file of path that s does not have, by their
// index alone: their chunks are read from that file, or are those s has of
// the same ids.
@(private = "file")
pipeline_store_merge :: proc(s: ^Pipeline_Store, path: string) {
	index, state := pipeline_index_read(s.device, path, s.allocator)
	if state != .Read {return}
	defer delete(index.bytes, s.allocator)
	theirs: Pipeline_Store
	pipeline_store_init(&theirs, s.device, s.limit, s.allocator)
	defer pipeline_store_destroy(&theirs)
	if !pipeline_index_take(&theirs, index) {return}
	sync.guard(&s.lock)
	if _, error := append(&s.files, theirs.files[0]); error != nil {return}
	theirs.files[0] = nil
	file := len(s.files)
	// Their chunks as chunks of s: an index + 1; 0 while no entry took it.
	mapped, mapped_error := make([]u32, len(theirs.chunks), context.temp_allocator)
	if mapped_error != nil {return}
	for e in theirs.entries {
		if base.hash_map_contains(&s.by_key, e.key) {continue}
		if !pipeline_map_room(&s.by_key, s.allocator) {return}
		chunks, error := make([]u32, len(e.chunks), s.allocator)
		if error != nil {return}
		taken := 0
		for c in e.chunks {
			if mapped[c] == 0 {
				chunk := theirs.chunks[c]
				if found, exists := base.hash_map_get(&s.by_id, chunk.id[0]); exists && s.chunks[found].id == chunk.id && s.chunks[found].size == chunk.size {
					mapped[c] = found + 1
				} else {
					if !pipeline_map_room(&s.by_id, s.allocator) {break}
					if _, append_error := append(&s.chunks, Pipeline_Chunk{id = chunk.id, at = chunk.at, size = chunk.size, file = file}); append_error != nil {break}
					mapped[c] = u32(len(s.chunks))
					if !base.hash_map_contains(&s.by_id, chunk.id[0]) {base.hash_map_set(&s.by_id, chunk.id[0], mapped[c] - 1)}
				}
			}
			chunks[taken] = mapped[c] - 1
			s.chunks[chunks[taken]].refs += 1
			taken += 1
		}
		if taken == len(chunks) {
			if _, append_error := append(&s.entries, Pipeline_Entry{key = e.key, chunks = chunks, size = e.size, last = max(e.last, 1)}); append_error == nil {
				base.hash_map_set(&s.by_key, e.key, u32(len(s.entries) - 1))
				continue
			}
		}
		// Without memory part of the way: what it took goes back.
		for c in chunks[:taken] {pipeline_store_release(s, c)}
		delete(chunks, s.allocator)
		return
	}
}

// The keys of pipelines: what the driver compiles of them, never their names.
pipeline_key_compute :: proc(desc: Compute_Pipeline_Desc) -> u64 {
	constants := desc.constants
	return base.hash64(([^]u8)(&constants)[:size_of(constants)], base.hash64(shader_code_bytes(desc.shader^), u64(Shader_Stage.Compute) + 1))
}

pipeline_key_graphics :: proc(desc: Graphics_Pipeline_Desc) -> u64 {
	State :: struct #packed {
		formats:                    [MAX_COLOR_TARGETS]Format,
		blend:                      [MAX_COLOR_TARGETS]Blend_Mode,
		count:                      u8,
		depth_format:               Format,
		depth_test, depth_write:    bool,
		depth_compare:              Compare,
		cull:                       Cull_Mode,
		topology:                   Topology,
		constants:                  [2]Shader_Constants,
	}
	state := State{depth_format = desc.depth_format, depth_test = desc.depth_test, depth_write = desc.depth_write, cull = desc.cull, topology = desc.topology,
		constants = {desc.vertex_constants, desc.fragment_constants}}
	if desc.depth_test {state.depth_compare = desc.depth_compare}
	count := clamp(desc.color_count, 0, MAX_COLOR_TARGETS)
	state.count = u8(count)
	formats, blend := desc.color_formats, desc.blend
	copy(state.formats[:count], formats[:count])
	copy(state.blend[:count], blend[:count])
	key := base.hash64(shader_code_bytes(desc.vertex^))
	key = base.hash64(shader_code_bytes(desc.fragment^), key)
	return base.hash64(([^]u8)(&state)[:size_of(state)], key)
}

@(private)
store_read_u32 :: #force_inline proc "contextless" (data: []u8, at: int) -> u32 {return u32(intrinsics.unaligned_load((^u32le)(&data[at])))}
@(private)
store_read_u64 :: #force_inline proc "contextless" (data: []u8, at: int) -> u64 {return u64(intrinsics.unaligned_load((^u64le)(&data[at])))}
@(private)
store_write_u32 :: #force_inline proc "contextless" (data: []u8, at: int, value: u32) {intrinsics.unaligned_store((^u32le)(&data[at]), u32le(value))}
@(private)
store_write_u64 :: #force_inline proc "contextless" (data: []u8, at: int, value: u64) {intrinsics.unaligned_store((^u64le)(&data[at]), u64le(value))}
