package mirai_render

import "core:mem"
import "mirai:rhi"
import "mirai:std/base"

// The tables of the scene the GPU reads: rows the CPU holds, whose ranges that
// changed go up with the next frame, each frame's through its transient
// memory. Rows are taken and let go in ranges. The geometry itself, which the
// CPU keeps compressed, has pools of ranges alone (Range_Pool).

@(private) Pool_Range :: struct {first,count:u32}

// Joins a range with those it touches.
@(private)
range_add :: proc(ranges:^[dynamic]Pool_Range,added:Pool_Range) {
	if added.count==0 {return}
	joined:=added
	for i:=0;i<len(ranges); {
		held:=ranges^[i]
		if joined.first>held.first+held.count || held.first>joined.first+joined.count {i+=1;continue}
		end:=max(joined.first+joined.count,held.first+held.count)
		joined.first=min(joined.first,held.first)
		joined.count=end-joined.first
		unordered_remove(ranges,i)
		i=0
	}
	append(ranges,joined)
}

// The first free range that holds count, else GPU_NONE.
@(private)
range_take :: proc(free:^[dynamic]Pool_Range,count:u32) -> u32 {
	for &range,index in free^ {
		if range.count<count {continue}
		first:=range.first
		range.first+=count;range.count-=count
		if range.count==0 {unordered_remove(free,index)}
		return first
	}
	return GPU_NONE
}

@(private)
Table :: struct($T: typeid) {
	rows:     [dynamic]T,
	free:     [dynamic]Pool_Range,
	dirty:    [dynamic]Pool_Range, // past TABLE_RANGES_MAX, one around them all
	buffer:   rhi.Buffer,
	capacity: u32, // rows of the buffer
}
TABLE_RANGES_MAX :: 64

@(private)
table_init :: proc(t: ^Table($T), allocator: mem.Allocator) {
	t.rows = make([dynamic]T, allocator)
	t.free = make([dynamic]Pool_Range, allocator)
	t.dirty = make([dynamic]Pool_Range, allocator)
}

@(private)
table_destroy :: proc(r: ^Renderer, t: ^Table($T)) {
	if t.buffer != 0 {rhi.buffer_destroy(r.device, t.buffer)}
	delete(t.rows); delete(t.free); delete(t.dirty)
	t^ = {}
}

@(private)
table_clear :: proc(t: ^Table($T)) {
	clear(&t.rows); clear(&t.free); clear(&t.dirty)
}

// Room for count rows, in the first free range that holds them or past the
// end. They hold nothing yet. False without memory.
@(private)
table_take :: proc(t: ^Table($T), count: u32) -> (first: u32, ok: bool) {
	if count == 0 {return u32(len(t.rows)), true}
	if first = range_take(&t.free, count); first != GPU_NONE {return first, true}
	first = u32(len(t.rows))
	needed := len(t.rows) + int(count)
	if needed > cap(t.rows) && reserve(&t.rows, needed + needed / 2) != nil {return 0, false}
	if resize(&t.rows, needed) != nil {return 0, false}
	return first, true
}

@(private)
table_release :: proc(t: ^Table($T), first, count: u32) {
	if count == 0 {return}
	for &row in t.rows[first:][:count] {row = {}}
	// What is past the last row held needs no room to be remembered.
	if first + count == u32(len(t.rows)) {base.truncate(&t.rows, first)} else {range_add(&t.free, {first, count})}
	for i := 0; i < len(t.free); {
		range := t.free[i]
		if range.first + range.count != u32(len(t.rows)) {i += 1; continue}
		base.truncate(&t.rows, range.first)
		unordered_remove(&t.free, i)
		i = 0
	}
}

@(private)
table_touch :: proc(t: ^Table($T), first, count: u32) {
	if len(t.dirty) >= TABLE_RANGES_MAX {
		low, high := first, first + count
		for range in t.dirty {low = min(low, range.first); high = max(high, range.first + range.count)}
		clear(&t.dirty)
		append(&t.dirty, Pool_Range{low, high - low})
		return
	}
	range_add(&t.dirty, {first, count})
}

// The ranges that changed go up; a buffer too small is made again and takes
// every row. What the transient memory of the frame has no room for stays.
@(private)
table_upload :: proc(r: ^Renderer, cmd: ^rhi.Command_List, t: ^Table($T), name: string, usage := rhi.Buffer_Usage{.Storage}) -> bool {
	ok, made := ensure_buffer(r, &t.buffer, u64(len(t.rows)) * size_of(T), usage + {.Transfer_Dst}, name)
	if !ok {
		set_error(r, "%s: %s", name, rhi.device_error(r.device))
		return false
	}
	if made {
		t.capacity = u32(rhi.buffer_size(r.device, t.buffer) / size_of(T))
		clear(&t.dirty)
		if len(t.rows) > 0 {append(&t.dirty, Pool_Range{0, u32(len(t.rows))})}
	}
	if len(t.dirty) == 0 {return true}
	for &range in t.dirty {
		if range.first + range.count > u32(len(t.rows)) {range.count = u32(len(t.rows)) - min(range.first, u32(len(t.rows)))}
	}
	if !upload_ranges(r, cmd, t.rows[:], t.dirty[:], t.buffer) {return false}
	clear(&t.dirty)
	return true
}

// Grows a GPU buffer geometrically; reports whether it was recreated (its
// previous contents are gone and must be uploaded again).
@(private)
ensure_buffer :: proc(r: ^Renderer, buffer: ^rhi.Buffer, size: u64, usage: rhi.Buffer_Usage, name: string, memory: rhi.Memory = .GPU) -> (ok, recreated: bool) {
	needed := (max(size, 256) + 7) &~ 7 // half as much again is whole words: a fill takes nothing else
	if buffer^ != 0 && rhi.buffer_size(r.device, buffer^) >= needed {return true, false}
	if buffer^ != 0 {rhi.buffer_destroy(r.device, buffer^)}
	buffer^ = rhi.buffer_create(r.device, {size = needed + needed / 2, usage = usage, memory = memory, name = name})
	return buffer^ != 0, true
}

@(private)
slice_bytes :: proc(data: []$T) -> []u8 {
	return ([^]u8)(raw_data(data))[:len(data) * size_of(T)]
}

@(private)
upload_transient :: proc(r: ^Renderer, cmd: ^rhi.Command_List, data: []$T, target: rhi.Buffer, offset: u64 = 0) -> bool {
	if len(data) == 0 {return true}
	bytes := slice_bytes(data)
	t := rhi.frame_alloc(r.device, u64(len(bytes)), 16)
	if t.ptr == nil {set_error(r, "transient ring exhausted uploading %d bytes", len(bytes)); return false}
	copy(([^]u8)(t.ptr)[:len(bytes)], bytes)
	rhi.cmd_copy_buffer(cmd, t.buffer, t.offset, target, offset, u64(len(bytes)))
	return true
}

// The rows of data in ranges, each to its place in target past base rows.
@(private)
upload_ranges :: proc(r: ^Renderer, cmd: ^rhi.Command_List, data: []$T, ranges: []Pool_Range, target: rhi.Buffer, base := 0) -> bool {
	rows := 0
	for range in ranges {rows += int(range.count)}
	if rows == 0 {return true}
	size := u64(size_of(T))
	t := rhi.frame_alloc(r.device, u64(rows) * size, 16)
	if t.ptr == nil {set_error(r, "transient ring exhausted uploading %d rows", rows); return false}
	at := u64(0)
	for range in ranges {
		if range.count == 0 {continue}
		bytes := slice_bytes(data[range.first:][:range.count])
		mem.copy(rawptr(uintptr(t.ptr) + uintptr(at)), raw_data(bytes), len(bytes))
		rhi.cmd_copy_buffer(cmd, t.buffer, t.offset + at, target, u64(base + int(range.first)) * size, u64(len(bytes)))
		at += u64(len(bytes))
	}
	return true
}

// A buffer of the GPU alone in ranges of elements. It grows by making it
// again: what it held is copied into the new one at the start of the next
// frame, before anything is written into it (pool_record).
@(private)
Range_Pool :: struct {
	buffer:   rhi.Buffer,
	element:  u32, // bytes
	used:     u32, // elements, the free ranges below it apart
	capacity: u32,
	free:     [dynamic]Pool_Range,
	held:     u32, // elements in ranges taken
	old:      rhi.Buffer, // to copy from
	old_used: u32,
	usage:    rhi.Buffer_Usage,
	name:     string,
	made:     u64, // times the buffer was made
}

@(private)
pool_init :: proc(p: ^Range_Pool, element: u32, usage: rhi.Buffer_Usage, name: string, allocator: mem.Allocator) {
	p.element, p.usage, p.name = element, usage + {.Storage, .Transfer_Src, .Transfer_Dst}, name
	p.free = make([dynamic]Pool_Range, allocator)
}

@(private)
pool_destroy :: proc(r: ^Renderer, p: ^Range_Pool) {
	if p.buffer != 0 {rhi.buffer_destroy(r.device, p.buffer)}
	if p.old != 0 {rhi.buffer_destroy(r.device, p.old)}
	delete(p.free)
	p^ = {}
}

// A range of count elements; none where the GPU has no memory to grow for it.
@(private)
pool_take :: proc(r: ^Renderer, p: ^Range_Pool, count: u32) -> (first: u32, ok: bool) {
	if count == 0 {return 0, true}
	if first = range_take(&p.free, count); first != GPU_NONE {
		p.held += count
		return first, true
	}
	if u64(p.used) + u64(count) > u64(p.capacity) {
		needed := u64(p.used) + u64(count)
		size := (needed + needed / 4) * u64(p.element)
		// A copy on its way keeps its source: another growth waits for it.
		if p.old != 0 {return 0, false}
		most := rhi.device_info(r.device).max_storage_range
		if most > 0 {size = min(size, most)}
		if size < needed * u64(p.element) {return 0, false}
		buffer := rhi.buffer_create(r.device, {size = max(size, 1 << 20), usage = p.usage, name = p.name})
		if buffer == 0 {return 0, false}
		p.old, p.old_used = p.buffer, p.used
		p.buffer = buffer
		p.capacity = u32(rhi.buffer_size(r.device, buffer) / u64(p.element))
		p.made += 1
	}
	first = p.used
	p.used += count
	p.held += count
	return first, true
}

@(private)
pool_release :: proc(p: ^Range_Pool, range: Pool_Range) {
	if range.count == 0 {return}
	p.held -= range.count
	range_add(&p.free, range)
	for i := 0; i < len(p.free); {
		last := p.free[i]
		if last.first + last.count != p.used {i += 1; continue}
		p.used = last.first
		unordered_remove(&p.free, i)
		i = 0
	}
}

// What the pool held before it grew, at the start of the list of a frame.
@(private)
pool_record :: proc(r: ^Renderer, cmd: ^rhi.Command_List, p: ^Range_Pool) {
	if p.old == 0 {return}
	if p.old_used > 0 {rhi.cmd_copy_buffer(cmd, p.old, 0, p.buffer, 0, u64(p.old_used) * u64(p.element))}
	rhi.buffer_destroy(r.device, p.old)
	p.old = 0
}

@(private)
pool_bytes :: proc(r: ^Renderer, p: ^Range_Pool) -> u64 {
	return rhi.buffer_size(r.device, p.buffer) if p.buffer != 0 else 0
}
