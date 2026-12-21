package rhi

import "core:fmt"
import "core:os"
import "core:slice"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "mirai:std/base"
import vk "vendor:vulkan"

@(private = "file")
TEST_DEVICE :: Pipeline_Device{vendor = 0x10de, device = 0x2484, driver = 7, uuid = {1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}}

// The blob of a pipeline: bytes of its own, and shared, when given, between
// them, as a driver puts what all its blobs share in each.
@(private = "file")
test_blob :: proc(key: u64, size: int, shared: []u8 = nil, allocator := context.allocator) -> []u8 {
	data := make([]u8, size + len(shared), allocator)
	state := base.hash_u64(key)
	for &b in data[:size / 3] {state = state * 6364136223846793005 + 1442695040888963407; b = u8(state >> 56)}
	copy(data[size / 3:], shared)
	for &b in data[size / 3 + len(shared):] {state = state * 6364136223846793005 + 1442695040888963407; b = u8(state >> 56)}
	return data
}

// A run: reads the store of path, uses the keys it finds and puts those it
// does not, and writes it back. Returns the keys it found whole.
@(private = "file")
test_run :: proc(path: string, keys: []u64, size := 1000, limit := PIPELINE_STORE_BYTES, device := TEST_DEVICE, shared: []u8 = nil) -> (found: [dynamic]u64) {
	found.allocator = context.temp_allocator
	s: Pipeline_Store
	pipeline_store_init(&s, device, limit)
	defer pipeline_store_destroy(&s)
	pipeline_store_load(&s, path)
	for key in keys {
		expected := test_blob(key, size, shared, context.temp_allocator)
		if blob := pipeline_store_find(&s, key); blob != nil {
			if string(blob) == string(expected) {append(&found, key)}
			delete(blob)
		} else {
			pipeline_store_put(&s, {key}, expected)
		}
	}
	pipeline_store_save(&s, path)
	return
}

// What a run that reads the store of path finds there, without changing it.
@(private = "file")
test_state :: proc(path: string, device := TEST_DEVICE) -> Pipeline_Store_State {
	s: Pipeline_Store
	pipeline_store_init(&s, device)
	defer pipeline_store_destroy(&s)
	return pipeline_store_load(&s, path)
}

@(private = "file")
test_has :: proc(found: []u64, key: u64) -> bool {
	for k in found {if k == key {return true}}
	return false
}

@(test)
pipeline_store_keeps_the_pipelines_of_its_runs_within_its_limit :: proc(t: ^testing.T) {
	folder := base.test_folder(t, "pipeline-store")
	if folder == "" {return}
	path := fmt.tprintf("%s/pipelines.bin", folder)
	limit := 48 + 5 * (24 + 1000 + 20 + 4)
	first := test_run(path, {1, 2, 3}, limit = limit)
	testing.expect_value(t, len(first), 0)
	again := test_run(path, {1, 2, 3}, limit = limit)
	testing.expect(t, test_has(again[:], 1) && test_has(again[:], 2) && test_has(again[:], 3), "a second run finds what the first compiled")
	// A run that compiles more than fits keeps the last it used.
	test_run(path, {4, 5, 6, 7, 8, 9, 10, 11}, limit = limit)
	info, error := os.stat(path, context.temp_allocator)
	testing.expect(t, error == nil && info.size <= i64(limit), "the file stays within the limit")
	kept := test_run(path, {11, 10, 9, 8, 7, 1}, limit = limit)
	testing.expect(t, test_has(kept[:], 11) && test_has(kept[:], 10) && test_has(kept[:], 7), "the last used are kept")
	testing.expect(t, !test_has(kept[:], 1), "the oldest went to make room")
}

// What every blob of a driver holds (NVIDIA a dictionary of megabytes) is kept
// once, wherever it sits in each blob.
@(test)
pipeline_store_keeps_what_blobs_share_once :: proc(t: ^testing.T) {
	folder := base.test_folder(t, "pipeline-store")
	if folder == "" {return}
	path := fmt.tprintf("%s/pipelines.bin", folder)
	shared := test_blob(0, 2 << 20, nil, context.temp_allocator)
	keys := [?]u64{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20}
	own := 30000
	test_run(path, keys[:], size = own, shared = shared)
	info, error := os.stat(path, context.temp_allocator)
	if !testing.expect(t, error == nil) {return}
	testing.expectf(t, info.size < i64(len(shared) + len(keys) * (own + 2 * PIPELINE_CHUNK_MAX)), "%d bytes for %d blobs of %d", info.size, len(keys), len(shared) + own)
	testing.expect_value(t, len(test_run(path, keys[:], size = own, shared = shared)), len(keys))
}

// Every project and run that names the file shares it: a write keeps the
// pipelines used last while they fit, however many runs ago that was, so those
// of shaders that changed and of projects no longer played leave by bytes;
// those of another device or driver leave at once.
@(test)
pipeline_store_keeps_the_pipelines_used_last_within_its_bytes :: proc(t: ^testing.T) {
	folder := base.test_folder(t, "pipeline-store")
	if folder == "" {return}
	path := fmt.tprintf("%s/pipelines.bin", folder)
	testing.expect_value(t, test_state(path), Pipeline_Store_State.Missing)
	limit := 48 + 4 * (24 + 1000 + 20 + 4)
	test_run(path, {1, 2}, limit = limit)
	for _ in 0 ..< 12 {test_run(path, {1}, limit = limit)}
	testing.expect_value(t, len(test_run(path, {1, 2}, limit = limit)), 2)
	test_run(path, {3, 4}, limit = limit) // another project
	testing.expect_value(t, len(test_run(path, {1, 2}, limit = limit)), 2)
	test_run(path, {3, 4}, limit = limit)
	test_run(path, {5, 6}, limit = limit)
	testing.expect_value(t, len(test_run(path, {3, 4}, limit = limit)), 2)
	testing.expect_value(t, len(test_run(path, {1, 2}, limit = limit)), 0)
	other := TEST_DEVICE
	other.driver += 1
	testing.expect_value(t, test_state(path), Pipeline_Store_State.Read)
	testing.expect_value(t, test_state(path, other), Pipeline_Store_State.Other_Device)
	testing.expect_value(t, len(test_run(path, {1}, device = other)), 0)
	testing.expect_value(t, len(test_run(path, {1})), 0)
}

// A file a store with a larger limit wrote is read whole, not replaced, and
// the next write cuts it to the pipelines used last.
@(test)
pipeline_store_cuts_a_file_past_its_limit :: proc(t: ^testing.T) {
	folder := base.test_folder(t, "pipeline-store")
	if folder == "" {return}
	path := fmt.tprintf("%s/pipelines.bin", folder)
	limit := 48 + 3 * (24 + 1000 + 20 + 4)
	test_run(path, {1, 2, 3, 4, 5, 6})
	test_run(path, {6, 5})
	testing.expect_value(t, len(test_run(path, {6, 5}, limit = limit)), 2)
	info, error := os.stat(path, context.temp_allocator)
	testing.expectf(t, error == nil && info.size <= i64(limit), "the file is cut to the limit: %d bytes for %d", info.size, limit)
	testing.expect_value(t, len(test_run(path, {6, 5, 4, 3, 2, 1})), 3)
}

// A chunk of the file is checked when a pipeline first takes it, never when
// the file is read: a pipeline with a chunk that changed compiles again, the
// others are read, and the next write leaves the file whole again.
@(test)
pipeline_store_checks_the_chunks_of_a_pipeline_when_it_is_taken :: proc(t: ^testing.T) {
	folder := base.test_folder(t, "pipeline-store")
	if folder == "" {return}
	path := fmt.tprintf("%s/pipelines.bin", folder)
	test_run(path, {1, 2}, size = 64)
	data, read_error := os.read_entire_file(path, context.temp_allocator)
	if !testing.expect(t, read_error == nil && len(data) > 48) {return}
	data[48 + int(store_read_u32(data, 28))] ~= 1 // the bytes of the first chunk: that of the pipeline used last, 2
	testing.expect_value(t, os.write_entire_file(path, data), nil)
	{
		s: Pipeline_Store
		pipeline_store_init(&s, TEST_DEVICE)
		defer pipeline_store_destroy(&s)
		testing.expect_value(t, pipeline_store_load(&s, path), Pipeline_Store_State.Read)
		testing.expect(t, pipeline_store_has(&s, 1) && pipeline_store_has(&s, 2) && !pipeline_store_has(&s, 9), "the index says which pipelines it keeps")
		for c in s.chunks {testing.expect(t, !c.verified && c.data == nil, "reading the file reads and hashes none of its chunks")}
		// A blob put with the bytes the changed chunk should hold does not take it.
		expected := test_blob(2, 64, nil, context.temp_allocator)
		pipeline_store_put(&s, {7}, expected)
		blob := pipeline_store_find(&s, 7)
		testing.expect(t, string(blob) == string(expected), "a blob with the id of a changed chunk keeps its own bytes")
		delete(blob)
		testing.expect(t, pipeline_store_find(&s, 2) == nil, "the pipeline of the changed chunk is not read")
		testing.expect(t, !pipeline_store_has(&s, 2) && pipeline_store_has(&s, 7), "and is kept no more")
		testing.expect_value(t, len(s.entries), 2)
	}
	found := test_run(path, {1, 2}, size = 64)
	testing.expect(t, len(found) == 1 && found[0] == 1, "the other pipeline is read")
	testing.expect_value(t, len(test_run(path, {1, 2}, size = 64)), 2)
}

// Writes copy the chunks outside the lock while other threads put and replace
// pipelines, which releases chunks: every pipeline the file holds reads back
// as it was put.
@(test)
pipeline_store_is_written_while_threads_put :: proc(t: ^testing.T) {
	folder := base.test_folder(t, "pipeline-store")
	if folder == "" {return}
	path := fmt.tprintf("%s/pipelines.bin", folder)
	s: Pipeline_Store
	pipeline_store_init(&s, TEST_DEVICE, 4 << 20)
	defer pipeline_store_destroy(&s)
	Worker :: struct {s: ^Pipeline_Store, first: u64, stop: bool, started: ^int}
	started := 0
	workers: [3]Worker
	threads: [3]^thread.Thread
	for &w, i in workers {
		w = {s = &s, first = u64(i) * 100, started = &started}
		threads[i] = thread.create_and_start_with_data(&w, proc(data: rawptr) {
			w := (^Worker)(data)
			for round := u64(0); !sync.atomic_load(&w.stop); round += 1 {
				key := w.first + round % 40
				pipeline_store_put(w.s, {key}, test_blob(key, 9000, nil, context.temp_allocator))
				if round == 0 {sync.atomic_add(w.started, 1)}
				delete(pipeline_store_find(w.s, w.first + (round * 7) % 40))
				free_all(context.temp_allocator)
			}
		})
	}
	for sync.atomic_load(&started) < len(workers) {time.sleep(time.Millisecond)}
	for _ in 0 ..< 6 {pipeline_store_save(&s, path)}
	for &w, i in workers {
		sync.atomic_store(&w.stop, true)
		thread.join(threads[i])
		thread.destroy(threads[i])
	}
	read: Pipeline_Store
	pipeline_store_init(&read, TEST_DEVICE)
	defer pipeline_store_destroy(&read)
	if !testing.expect_value(t, pipeline_store_load(&read, path), Pipeline_Store_State.Read) {return}
	keys := make([dynamic]u64, context.temp_allocator)
	for e in read.entries {append(&keys, e.key)}
	testing.expect(t, len(keys) > 0)
	for key in keys {
		blob := pipeline_store_find(&read, key)
		testing.expectf(t, string(blob) == string(test_blob(key, 9000, nil, context.temp_allocator)), "pipeline %d reads back as it was put", key)
		delete(blob)
	}
}

@(test)
pipeline_store_replaces_a_file_it_cannot_read :: proc(t: ^testing.T) {
	folder := base.test_folder(t, "pipeline-store")
	if folder == "" {return}
	path := fmt.tprintf("%s/pipelines.bin", folder)
	test_run(path, {1, 2}, size = 64)
	valid, read_error := os.read_entire_file(path, context.temp_allocator)
	if !testing.expect(t, read_error == nil && len(valid) > 0) {return}

	Case :: struct {name: string, data: []u8}
	cases := make([dynamic]Case, context.temp_allocator)
	for size in ([]int{0, 1, 47, 48, 71, 100, len(valid) - 5, len(valid) - 1}) {append(&cases, Case{"truncated", valid[:size]})}
	large := make([]u8, len(valid), context.temp_allocator)
	copy(large, valid)
	store_write_u32(large, 28, max(u32))
	append(&cases, Case{"an index past the file", large})
	index_end := 48 + int(store_read_u32(valid, 28))
	flipped := make([]u8, len(valid), context.temp_allocator)
	copy(flipped, valid)
	flipped[index_end - 1] ~= 0xff
	append(&cases, Case{"the last chunk index changed", flipped})
	huge := make([]u8, len(valid), context.temp_allocator)
	copy(huge, valid)
	store_write_u32(huge, 24, max(u32))
	append(&cases, Case{"a count past the file", huge})
	overflow := make([]u8, len(valid), context.temp_allocator)
	copy(overflow, valid)
	store_write_u32(overflow, 48 + 16, max(u32))
	append(&cases, Case{"a chunk past the file", overflow})
	index := make([]u8, len(valid), context.temp_allocator)
	copy(index, valid)
	store_write_u32(index, index_end - 4, 99)
	append(&cases, Case{"an entry of a chunk that is not there", index})
	longer := make([]u8, len(valid) + 3, context.temp_allocator)
	copy(longer, valid)
	append(&cases, Case{"bytes after the last entry", longer})
	driver := [?]u8{32, 0, 0, 0, 1, 0, 0, 0, 0xde, 0x10, 0, 0, 0x84, 0x24, 0, 0}
	append(&cases, Case{"a driver blob of before", driver[:]})
	before := make([]u8, len(valid), context.temp_allocator)
	copy(before, valid)
	store_write_u32(before, 4, PIPELINE_STORE_VERSION - 1)
	append(&cases, Case{"a store of the version before", before})
	state := u64(0x9e3779b97f4a7c15)
	for _ in 0 ..< 32 {
		random := make([]u8, 48 + int(state % 512), context.temp_allocator)
		for &b in random {state = state * 6364136223846793005 + 1442695040888963407; b = u8(state >> 56)}
		copy(random, valid[:48])
		store_write_u32(random, 20, u32(state % 4))
		store_write_u32(random, 24, u32((state >> 8) % 4))
		append(&cases, Case{"random entries", random})
	}
	for c in cases {
		testing.expect_value(t, os.write_entire_file(path, c.data), nil)
		testing.expectf(t, test_state(path) == .Unreadable, "%s: it is told unreadable", c.name)
		testing.expectf(t, len(test_run(path, {1, 2}, size = 64)) == 0, "%s: nothing is taken from it", c.name)
		testing.expectf(t, len(test_run(path, {1, 2}, size = 64)) == 2, "%s: the next run reads the file that replaced it", c.name)
	}
}

@(test)
pipeline_store_batches_small_additions_but_checkpoints_expensive_compiles :: proc(t: ^testing.T) {
	s: Pipeline_Store
	pipeline_store_init(&s, TEST_DEVICE)
	defer pipeline_store_destroy(&s)
	// A fast rename into the OS cache still rewrites a 240 MiB file. Four small
	// compiles at four seconds each cross the recovery threshold (15 s) once.
	s.stamp[1], s.save_cost = 240 << 20, time.Millisecond
	for key in 1 ..= 4 {
		blob := test_blob(u64(key), 1024, nil, context.temp_allocator)
		due := pipeline_store_put(&s, {u64(key)}, blob, 4 * time.Second)
		testing.expect_value(t, due, key == 4)
	}
	// Even on a new or small store, batch short compiles before rewriting the file.
	s.stamp[1], s.unsaved = 40 << 10, 0
	blob := test_blob(5, 1024, nil, context.temp_allocator)
	testing.expect(t, !pipeline_store_put(&s, {5}, blob, 9 * time.Millisecond))
	testing.expect(t, pipeline_store_put(&s, {7}, blob, 2 * time.Second))
	folder := base.test_folder(t, "pipeline-store")
	if folder == "" {return}
	path := fmt.tprintf("%s/pipelines.bin", folder)
	if !testing.expect(t, pipeline_store_save(&s, path)) {return}
	files := len(s.files)
	testing.expect(t, pipeline_store_flush(&s, path) && len(s.files) == files, "a completed checkpoint covers the batch")
	pipeline_store_put(&s, {6}, test_blob(6, 512, nil, context.temp_allocator), time.Nanosecond)
	testing.expect(t, pipeline_store_flush(&s, path) && s.owned == 0, "flush even a partial batch on exit")
}

// Each write takes in what another process wrote meanwhile and replaces an unreadable file.
@(test)
pipeline_store_is_written_as_its_compiling_adds_up_with_what_others_wrote :: proc(t: ^testing.T) {
	folder := base.test_folder(t, "pipeline-store")
	if folder == "" {return}
	path := fmt.tprintf("%s/pipelines.bin", folder)
	limit := 1 << 20
	ours, theirs: Pipeline_Store
	pipeline_store_init(&ours, TEST_DEVICE, limit)
	pipeline_store_init(&theirs, TEST_DEVICE, limit)
	defer pipeline_store_destroy(&ours)
	defer pipeline_store_destroy(&theirs)
	pipeline_store_load(&ours, path)
	pipeline_store_load(&theirs, path)
	put :: proc(s: ^Pipeline_Store, key: u64, took: time.Duration) -> bool {return pipeline_store_put(s, {key}, test_blob(key, 600, nil, context.temp_allocator), took)}
	put(&theirs, 10, time.Millisecond)
	testing.expect(t, pipeline_store_save(&theirs, path), "another process writes its own")
	ours.save_cost = time.Second
	testing.expect(t, !put(&ours, 1, time.Second), "a write waits until the compiling it keeps outweighs it")
	testing.expect(t, put(&ours, 2, PIPELINE_STORE_SAVE_SHARE * time.Second) && pipeline_store_save(&ours, path))
	testing.expect_value(t, ours.unsaved, 0)
	read :: proc(path: string, keys: []u64) -> (found: int) {
		s: Pipeline_Store
		pipeline_store_init(&s, TEST_DEVICE, 1 << 20)
		defer pipeline_store_destroy(&s)
		pipeline_store_load(&s, path)
		for key in keys {
			blob := pipeline_store_find(&s, key)
			if blob != nil && string(blob) == string(test_blob(key, 600, nil, context.temp_allocator)) {found += 1}
			delete(blob)
		}
		return
	}
	testing.expect_value(t, read(path, {1, 2, 10}), 3)
	put(&theirs, 11, 0)
	testing.expect(t, put(&theirs, 12, time.Hour) && pipeline_store_save(&theirs, path))
	testing.expect_value(t, read(path, {1, 2, 10, 11, 12}), 5)
	garbage := [?]u8{0x4d, 0x49, 0x50, 0x53, 3, 0, 0, 0, 1}
	testing.expect_value(t, os.write_entire_file(path, garbage[:]), nil)
	put(&ours, 3, 0)
	testing.expect(t, put(&ours, 4, time.Hour) && pipeline_store_save(&ours, path), "a file it cannot read is replaced")
	testing.expect_value(t, read(path, {1, 2, 3, 4, 10}), 5)
}

// What a process that ended left of its write goes when the store is read; the
// write of a process that runs stays.
@(test)
pipeline_store_removes_what_ended_writes_left :: proc(t: ^testing.T) {
	folder := base.test_folder(t, "pipeline-store")
	if folder == "" {return}
	path := fmt.tprintf("%s/pipelines.bin", folder)
	ended := fmt.tprintf("%s.%d.tmp", path, 1 << 30)
	running := fmt.tprintf("%s.%d.tmp", path, os.get_ppid()) // this process writes its own in each run
	partial := [?]u8{1, 2, 3}
	testing.expect_value(t, os.write_entire_file(ended, partial[:]), nil)
	testing.expect_value(t, os.write_entire_file(running, partial[:]), nil)
	test_run(path, {1})
	testing.expect(t, !os.exists(ended), "the write of a process that ended is removed")
	testing.expect(t, os.exists(running), "the write of a process that runs is kept")
	testing.expect_value(t, len(test_run(path, {1})), 1)
}

// The key of a pipeline follows what the driver compiles of it: its code, its
// state and the constants of each stage, never its name.
@(test)
pipeline_keys_follow_the_code_the_state_and_the_constants :: proc(t: ^testing.T) {
	spirv := [2][8]u8{{1, 2, 3, 4, 5, 6, 7, 8}, {8, 7, 6, 5, 4, 3, 2, 1}}
	codes: [2]Shader_Code
	for &code, i in codes {
		shader_code_set(&code, spirv[i][:], "main0")
		code.constants = {"first", "second"}
	}
	compute := Compute_Pipeline_Desc{shader = &codes[0], name = "a"}
	key := pipeline_key_compute(compute)
	Compute_Case :: struct {name: string, desc: Compute_Pipeline_Desc, same: bool}
	for c in ([]Compute_Case{
		{"another name", {shader = &codes[0], name = "b"}, true},
		{"another code", {shader = &codes[1], name = "a"}, false},
		{"a constant", {shader = &codes[0], constants = {0}, name = "a"}, false},
		{"another constant", {shader = &codes[0], constants = {1}, name = "a"}, false},
	}) {
		testing.expectf(t, (pipeline_key_compute(c.desc) == key) == c.same, "%s", c.name)
	}
	testing.expect(t, pipeline_key_compute({shader = &codes[0], constants = {0}}) != pipeline_key_compute({shader = &codes[0], constants = {1}}), "each constant is a pipeline of its own")
	graphics := Graphics_Pipeline_Desc{vertex = &codes[0], fragment = &codes[1], color_formats = {0 = .RGBA8_Unorm}, color_count = 1, name = "a"}
	graphics_key := pipeline_key_graphics(graphics)
	Graphics_Case :: struct {name: string, vertex, fragment: Shader_Constants, cull: Cull_Mode, same: bool}
	for c in ([]Graphics_Case{
		{"the same", {}, {}, .None, true},
		{"a constant of the vertex stage", {0}, {}, .None, false},
		{"a constant of the fragment stage", {}, {0}, .None, false},
		{"another state", {}, {}, .Back, false},
	}) {
		desc := graphics
		desc.vertex_constants, desc.fragment_constants, desc.cull, desc.name = c.vertex, c.fragment, c.cull, "b"
		testing.expectf(t, (pipeline_key_graphics(desc) == graphics_key) == c.same, "%s", c.name)
	}
	vertex, fragment := graphics, graphics
	vertex.vertex_constants, fragment.fragment_constants = {0}, {0}
	testing.expect(t, pipeline_key_graphics(vertex) != pipeline_key_graphics(fragment), "a constant belongs to its stage")
}

// A device reads the index of the file and none of the bytes of its chunks,
// whatever the file holds: each pipeline reads its own when it is taken,
// exactly, through the file it was read from even once another process
// replaced it.
@(test)
pipeline_store_reads_the_index_and_the_chunks_of_each_pipeline_taken :: proc(t: ^testing.T) {
	folder := base.test_folder(t, "pipeline-store")
	if folder == "" {return}
	path := fmt.tprintf("%s/pipelines.bin", folder)
	Case :: struct {name: string, keys: int, size: int, shared: int}
	for c in ([]Case{
		{"one small pipeline", 1, 64, 0},
		{"many pipelines", 4000, 200, 0},
		{"blobs that share a dictionary", 40, 30000, 1 << 20},
	}) {
		os.remove(path)
		shared := test_blob(0, c.shared, nil, context.temp_allocator) if c.shared > 0 else nil
		keys := make([]u64, c.keys, context.temp_allocator)
		for &key, i in keys {key = u64(i) + 1}
		test_run(path, keys, size = c.size, shared = shared)
		s: Pipeline_Store
		pipeline_store_init(&s, TEST_DEVICE)
		defer pipeline_store_destroy(&s)
		if !testing.expectf(t, pipeline_store_load(&s, path) == .Read, "%s: read", c.name) {continue}
		in_memory := 0
		for chunk in s.chunks {in_memory += len(chunk.data)}
		testing.expectf(t, in_memory == 0 && s.owned == 0, "%s: no chunk is read with the index (%d bytes)", c.name, in_memory)
		testing.expectf(t, len(s.entries) == c.keys && s.by_key.count == c.keys, "%s: every entry is found by its key", c.name)
		// Another process replaces the file meanwhile.
		test_run(path, {1 << 40}, size = 64)
		for key in keys {
			blob := pipeline_store_find(&s, key)
			if !testing.expectf(t, string(blob) == string(test_blob(key, c.size, shared, context.temp_allocator)), "%s: pipeline %d reads back exactly", c.name, key) {
				delete(blob)
				break
			}
			delete(blob)
		}
		testing.expectf(t, pipeline_store_find(&s, 1 << 41) == nil, "%s: a key it lacks is not found", c.name)
		in_memory = 0
		for chunk in s.chunks {in_memory += len(chunk.data)}
		testing.expectf(t, in_memory == 0, "%s: what is read goes to the blobs, not to the store", c.name)
	}
}

// A write moves to the file what the run compiled, which memory then lets go,
// and takes in what another process wrote by its index alone: neither the
// chunks of the other file nor a second copy of the file are held, and the
// order of use of both is kept.
@(test)
pipeline_store_writes_and_merges_without_holding_the_file :: proc(t: ^testing.T) {
	folder := base.test_folder(t, "pipeline-store")
	if folder == "" {return}
	path := fmt.tprintf("%s/pipelines.bin", folder)
	limit := 48 + 6 * (24 + 1000 + 20 + 4)
	ours, theirs: Pipeline_Store
	pipeline_store_init(&ours, TEST_DEVICE, limit)
	pipeline_store_init(&theirs, TEST_DEVICE, limit)
	defer pipeline_store_destroy(&ours)
	defer pipeline_store_destroy(&theirs)
	pipeline_store_load(&ours, path)
	pipeline_store_load(&theirs, path)
	for key in ([]u64{1, 2, 3}) {pipeline_store_put(&ours, {key}, test_blob(key, 1000, nil, context.temp_allocator))}
	testing.expect_value(t, ours.owned, 3 * 1000)
	testing.expect(t, pipeline_store_save(&ours, path))
	testing.expect_value(t, ours.owned, 0)
	for chunk in ours.chunks {testing.expect(t, chunk.refs == 0 || chunk.data == nil && chunk.file != 0, "a written chunk is read from the file")}
	for key in ([]u64{4, 5, 6, 7}) {pipeline_store_put(&theirs, {key}, test_blob(key, 1000, nil, context.temp_allocator))}
	testing.expect(t, pipeline_store_save(&theirs, path), "the other process writes over the first")
	// The first uses 3 and 1 again, then writes: what it used comes first, the other's next, while they fit.
	for key in ([]u64{3, 1}) {
		blob := pipeline_store_find(&ours, key)
		testing.expect(t, string(blob) == string(test_blob(key, 1000, nil, context.temp_allocator)))
		delete(blob)
	}
	testing.expect(t, pipeline_store_save(&ours, path))
	testing.expect_value(t, ours.owned, 0)
	open := 0
	for f in ours.files {open += int(f != nil)}
	testing.expect_value(t, open, 1)
	read: Pipeline_Store
	pipeline_store_init(&read, TEST_DEVICE, limit)
	defer pipeline_store_destroy(&read)
	if !testing.expect_value(t, pipeline_store_load(&read, path), Pipeline_Store_State.Read) {return}
	order := make([]Pipeline_Entry, len(read.entries), context.temp_allocator)
	copy(order, read.entries[:])
	slice.sort_by(order, proc(a, b: Pipeline_Entry) -> bool {return a.last > b.last})
	keys := make([dynamic]u64, context.temp_allocator)
	for e in order {append(&keys, e.key)}
	testing.expectf(t, len(keys) == 6 && keys[0] == 1 && keys[1] == 3, "the pipelines used last come first: %v", keys[:])
	for key in ([]u64{4, 5, 6, 7}) {testing.expectf(t, slice.contains(keys[:], key) || key == 4, "the other process's pipeline %d is kept: %v", key, keys[:])}
	for key in keys {
		blob := pipeline_store_find(&read, key)
		testing.expectf(t, string(blob) == string(test_blob(key, 1000, nil, context.temp_allocator)), "pipeline %d reads back", key)
		delete(blob)
	}
}

// A corrupt file-backed chunk whose stored size differs from a freshly inserted
// chunk sharing the same id is marked bad and never aliased (no OOB slice on find).
@(test)
pipeline_store_rejects_mismatched_size_chunk_aliasing :: proc(t: ^testing.T) {
	folder := base.test_folder(t, "pipeline-store")
	if folder == "" {return}
	path := fmt.tprintf("%s/pipelines.bin", folder)
	small := test_blob(77, 128, nil, context.temp_allocator)
	large := test_blob(77, 512, nil, context.temp_allocator)
	seed: Pipeline_Store
	pipeline_store_init(&seed, TEST_DEVICE, 1 << 20)
	defer pipeline_store_destroy(&seed)
	pipeline_store_put(&seed, {1}, large)
	testing.expect(t, pipeline_store_save(&seed, path))
	// Corrupt the chunk id in the file's index so it collides with small's chunk id while keeping size 512.
	small_id := base.hash128(small)
	raw, err := os.read_entire_file(path, context.temp_allocator)
	if !testing.expect(t, err == nil && len(raw) >= 48 + 24) {return}
	store_write_u64(raw, 48, small_id[0])
	store_write_u64(raw, 56, small_id[1])
	testing.expect_value(t, os.write_entire_file(path, raw), nil)
	s: Pipeline_Store
	pipeline_store_init(&s, TEST_DEVICE, 1 << 20)
	defer pipeline_store_destroy(&s)
	testing.expect_value(t, pipeline_store_load(&s, path), Pipeline_Store_State.Read)
	pipeline_store_put(&s, {2}, small)
	got := pipeline_store_find(&s, 2)
	defer delete(got)
	testing.expect(t, string(got) == string(small), "small blob reads back intact without aliasing larger corrupt chunk")
}

@(test)
pipeline_store_keeps_one_blob_for_concurrent_compiles :: proc(t: ^testing.T) {
	folder := base.test_folder(t, "shared-cache")
	if folder == "" {return}
	path := fmt.tprintf("%s/pipelines.bin", folder)
	s: Pipeline_Store
	pipeline_store_init(&s, TEST_DEVICE)
	defer pipeline_store_destroy(&s)
	blob := test_blob(1, 128 << 10, nil, context.temp_allocator)
	other := test_blob(2, 1024, nil, context.temp_allocator)
	pipeline_store_put(&s, {1, 2, 1, 3}, blob, time.Second)
	testing.expect(t, s.owned == len(blob) && len(s.entries) == 3 && s.unsaved == time.Second)
	pipeline_store_put(&s, {2}, other)
	if !testing.expect(t, pipeline_store_save(&s, path)) {return}
	testing.expect_value(t, pipeline_store_load(&s, path), Pipeline_Store_State.Read)
	for key in ([]u64{1, 2, 3}) {
		got := pipeline_store_find(&s, key, context.temp_allocator)
		testing.expect(t, slice.equal(got, other if key == 2 else blob))
	}
}

when ODIN_OS == .Linux || ODIN_OS == .Windows {
	@(test)
	vk_pipeline_cache_exports_once_after_the_last_overlapping_miss :: proc(t: ^testing.T) {
		Trace :: struct {created, exported, destroyed: int}
		trace: Trace
		d := new(Device)
		defer free(d)
		d.allocator = context.allocator
		d.handle = cast(vk.Device)&trace
		pipeline_store_init(&d.pipelines_kept, TEST_DEVICE)
		defer pipeline_store_destroy(&d.pipelines_kept)
		d.dvk.CreatePipelineCache = proc "system" (device: vk.Device, _: ^vk.PipelineCacheCreateInfo,
			_: ^vk.AllocationCallbacks, out: ^vk.PipelineCache) -> vk.Result {
			tr := cast(^Trace)device
			tr.created += 1
			out^ = vk.PipelineCache(tr.created)
			return .SUCCESS
		}
		d.dvk.GetPipelineCacheData = proc "system" (device: vk.Device, _: vk.PipelineCache,
			size: ^int, data: rawptr) -> vk.Result {
			size^ = 1
			if data != nil {
				(cast(^Trace)device).exported += 1
				(cast(^u8)data)^ = 42
			}
			return .SUCCESS
		}
		d.dvk.DestroyPipelineCache = proc "system" (device: vk.Device, _: vk.PipelineCache,
			_: ^vk.AllocationCallbacks) {
			(cast(^Trace)device).destroyed += 1
		}
		a, batch := vk_pipeline_cache_open(d, 1)
		b, other := vk_pipeline_cache_open(d, 2)
		testing.expect(t, a == b && batch == other && batch != nil)
		vk_pipeline_cache_close(d, 1, a, batch, true, false, time.Second)
		testing.expect(t, trace == Trace{1, 0, 0})
		vk_pipeline_cache_close(d, 2, b, other, false, false, 0)
		testing.expect(t, trace == Trace{1, 1, 1} && d.cache_batch == nil)
		testing.expect(t, pipeline_store_has(&d.pipelines_kept, 1))
		testing.expect(t, !pipeline_store_has(&d.pipelines_kept, 2))
		warm, hit := vk_pipeline_cache_open(d, 1)
		testing.expect(t, hit == nil)
		vk_pipeline_cache_close(d, 1, warm, hit, true, true, 0)
		testing.expect(t, trace == Trace{2, 1, 2})
	}
}

// The stages of a pipeline count each slot they share once and the texture
// table never: one past MAX_PIPELINE_BINDINGS is what a Vulkan device may refuse.
@(test)
pipeline_bindings_count_shared_slots_once_and_leave_the_table_out :: proc(t: ^testing.T) {
	vertex, fragment: [MAX_PIPELINE_BINDINGS]Binding_Info
	for i in 0 ..< MAX_PIPELINE_BINDINGS {
		vertex[i] = {slot = u32(i), kind = .Storage_Buffer if i < MAX_BUFFER_BINDING_SLOTS else .Sampled_Texture}
		fragment[i] = vertex[i]
	}
	fragment[0] = {slot = TEXTURE_TABLE_SLOT, kind = .Texture_Table}
	a := Shader_Code{name = "a.vert", bindings = vertex[:]}
	b := Shader_Code{name = "b.frag", bindings = fragment[:]}
	testing.expect_value(t, pipeline_bindings(&a, &b), MAX_PIPELINE_BINDINGS)
	fragment[0] = {slot = MAX_PIPELINE_BINDINGS, kind = .Sampled_Texture}
	testing.expect_value(t, pipeline_bindings(&a, &b), MAX_PIPELINE_BINDINGS + 1)
	testing.expect_value(t, pipeline_bindings(&b, nil), MAX_PIPELINE_BINDINGS)
}
