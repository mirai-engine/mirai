package rhi

import "base:runtime"
import "core:sync"
import "mirai:std/base"

// Generational resource pool of a fixed capacity, shared by both backends. A
// handle is a base.Handle: the slot in the low 32 bits and its generation in
// the high 32, which starts at 1 so the zero handle stays invalid. Using a
// handle after its resource was destroyed returns nil instead of aliasing the
// slot's next occupant.
Pool :: struct($T: typeid) {
	items:       []T,
	generations: []u32,
	alive:       []bool,
	free:        []u32, // ring, FIFO: a freed slot is reused after every other free slot
	free_head:   int,
	free_count:  int,
	used:        int,   // slots handed out at least once
	count:       int,
}

pool_init :: proc(p: ^Pool($T), capacity: int, allocator: runtime.Allocator) -> bool {
	items, items_error := make([]T, capacity, allocator)
	generations, generations_error := make([]u32, capacity, allocator)
	alive, alive_error := make([]bool, capacity, allocator)
	free, free_error := make([]u32, capacity, allocator)
	if items_error != nil || generations_error != nil || alive_error != nil || free_error != nil {
		delete(items, allocator)
		delete(generations, allocator)
		delete(alive, allocator)
		delete(free, allocator)
		return false
	}
	p.items, p.generations, p.alive, p.free = items, generations, alive, free
	return true
}

pool_has_room :: proc "contextless" (p: ^Pool($T)) -> bool {
	return p.free_count > 0 || p.used < len(p.items)
}

// The acceleration structures the device can hold, when it holds them all; 0 while there is room.
accels_full :: proc "contextless" (d: ^Device) -> int {
	return 0 if d == nil || pool_has_room(&d.accels) else len(d.accels.items)
}

pool_add :: proc "contextless" (p: ^Pool($T), item: T) -> base.Handle {
	index: u32
	if p.used < len(p.items) {
		// Fresh slots first: FIFO reuse then spreads generations over every
		// slot of the pool before one of them repeats.
		index = u32(p.used)
		p.used += 1
		p.generations[index] = 1
	} else if p.free_count > 0 {
		index = p.free[p.free_head]
		p.free_head = (p.free_head + 1) % len(p.free)
		p.free_count -= 1
	} else {
		return 0
	}
	p.items[index] = item
	p.alive[index] = true
	p.count += 1
	return base.handle_make(index, p.generations[index])
}

// Reads only the slot of the handle: another thread may add to the pool
// meanwhile (pipelines), as long as it does not remove that slot.
pool_get :: proc "contextless" (p: ^Pool($T), handle: base.Handle) -> ^T {
	if handle == 0 {return nil}
	index := base.handle_index(handle)
	if int(index) >= len(p.items) || !p.alive[index] || p.generations[index] != base.handle_generation(handle) {return nil}
	return &p.items[index]
}

// The handle of a live slot.
pool_handle :: proc "contextless" (p: ^Pool($T), index: int) -> base.Handle {
	return base.handle_make(u32(index), p.generations[index])
}

pool_remove :: proc "contextless" (p: ^Pool($T), handle: base.Handle) -> (item: T, ok: bool) {
	if pool_get(p, handle) == nil {return}
	index := base.handle_index(handle)
	item = p.items[index]
	p.items[index] = {}
	p.alive[index] = false
	p.generations[index] += 1
	if p.generations[index] == 0 {p.generations[index] = 1}
	p.free[(p.free_head + p.free_count) % len(p.free)] = index
	p.free_count += 1
	p.count -= 1
	return item, true
}

pool_destroy :: proc(p: ^Pool($T), allocator: runtime.Allocator) {
	delete(p.items, allocator)
	delete(p.generations, allocator)
	delete(p.alive, allocator)
	delete(p.free, allocator)
	p^ = {}
}

GROW_POOL_CHUNKS :: 256

Grow_Pool_Chunk :: struct($T: typeid) {
	items:       []T,
	generations: []u32,
	alive:       []bool,
}

// Generational resource pool that grows in fixed-size chunks without moving
// existing slots. Readers (grow_pool_get) stay lock-free while another thread
// adds and grows the pool under an external lock; removals stay on the owning
// thread under the same lock.
Grow_Pool :: struct($T: typeid) {
	chunks:      [GROW_POOL_CHUNKS]^Grow_Pool_Chunk(T),
	chunk_count: int,
	chunk_size:  int, // power of two
	chunk_shift: u32,
	chunk_mask:  u32,
	capacity:    int,
	free:        []u32, // ring, FIFO
	free_head:   int,
	free_count:  int,
	used:        int,
	count:       int,
}

@(private)
grow_pool_chunk_size :: proc "contextless" (initial: int) -> (size: int, shift: u32) {
	n := clamp(initial, 1, 1 << 20)
	size = 1
	for size < n {
		size <<= 1
		shift += 1
	}
	return
}

grow_pool_init :: proc(p: ^Grow_Pool($T), initial_capacity: int, allocator: runtime.Allocator) -> bool {
	p^ = {}
	size, shift := grow_pool_chunk_size(initial_capacity)
	p.chunk_size, p.chunk_shift, p.chunk_mask = size, shift, u32(size - 1)
	if !grow_pool_grow(p, allocator) {
		p^ = {}
		return false
	}
	return true
}

@(private)
grow_pool_grow :: proc(p: ^Grow_Pool($T), allocator: runtime.Allocator) -> bool {
	if p.chunk_size <= 0 || p.chunk_count >= GROW_POOL_CHUNKS {return false}
	chunk, chunk_error := new(Grow_Pool_Chunk(T), allocator)
	items, items_error := make([]T, p.chunk_size, allocator)
	generations, generations_error := make([]u32, p.chunk_size, allocator)
	alive, alive_error := make([]bool, p.chunk_size, allocator)
	new_free, free_error := make([]u32, p.capacity + p.chunk_size, allocator)
	if chunk_error != nil || items_error != nil || generations_error != nil || alive_error != nil || free_error != nil {
		delete(items, allocator)
		delete(generations, allocator)
		delete(alive, allocator)
		delete(new_free, allocator)
		free(chunk, allocator)
		return false
	}
	for i in 0 ..< p.free_count {
		new_free[i] = p.free[(p.free_head + i) % len(p.free)]
	}
	delete(p.free, allocator)
	p.free = new_free
	p.free_head = 0
	chunk^ = {items = items, generations = generations, alive = alive}
	sync.atomic_store_explicit(&p.chunks[p.chunk_count], chunk, .Release)
	p.chunk_count += 1
	p.capacity += p.chunk_size
	return true
}

grow_pool_add :: proc(p: ^Grow_Pool($T), item: T, allocator: runtime.Allocator) -> base.Handle {
	index: u32
	fresh := false
	if p.used < p.capacity {
		index = u32(p.used)
		p.used += 1
		fresh = true
	} else if p.free_count > 0 {
		index = p.free[p.free_head]
		p.free_head = (p.free_head + 1) % len(p.free)
		p.free_count -= 1
	} else {
		if !grow_pool_grow(p, allocator) {return 0}
		index = u32(p.used)
		p.used += 1
		fresh = true
	}
	chunk := p.chunks[index >> p.chunk_shift]
	local := index & p.chunk_mask
	if fresh {chunk.generations[local] = 1}
	chunk.items[local] = item
	sync.atomic_store_explicit(&chunk.alive[local], true, .Release)
	p.count += 1
	return base.handle_make(index, chunk.generations[local])
}

// Lock-free reader safe against concurrent grow_pool_add on another thread.
grow_pool_get :: proc "contextless" (p: ^Grow_Pool($T), handle: base.Handle) -> ^T {
	if handle == 0 {return nil}
	index := base.handle_index(handle)
	c := int(index >> p.chunk_shift)
	if c >= GROW_POOL_CHUNKS {return nil}
	chunk := sync.atomic_load_explicit(&p.chunks[c], .Acquire)
	if chunk == nil {return nil}
	local := index & p.chunk_mask
	if !sync.atomic_load_explicit(&chunk.alive[local], .Acquire) || chunk.generations[local] != base.handle_generation(handle) {return nil}
	return &chunk.items[local]
}

grow_pool_handle :: proc "contextless" (p: ^Grow_Pool($T), index: int) -> base.Handle {
	chunk := p.chunks[u32(index) >> p.chunk_shift]
	return base.handle_make(u32(index), chunk.generations[u32(index) & p.chunk_mask])
}

grow_pool_remove :: proc "contextless" (p: ^Grow_Pool($T), handle: base.Handle) -> (item: T, ok: bool) {
	if grow_pool_get(p, handle) == nil {return}
	index := base.handle_index(handle)
	chunk := p.chunks[index >> p.chunk_shift]
	local := index & p.chunk_mask
	item = chunk.items[local]
	chunk.items[local] = {}
	sync.atomic_store_explicit(&chunk.alive[local], false, .Release)
	chunk.generations[local] += 1
	if chunk.generations[local] == 0 {chunk.generations[local] = 1}
	p.free[(p.free_head + p.free_count) % len(p.free)] = index
	p.free_count += 1
	p.count -= 1
	return item, true
}

grow_pool_destroy :: proc(p: ^Grow_Pool($T), allocator: runtime.Allocator) {
	for c in 0 ..< p.chunk_count {
		chunk := p.chunks[c]
		if chunk == nil {continue}
		delete(chunk.items, allocator)
		delete(chunk.generations, allocator)
		delete(chunk.alive, allocator)
		free(chunk, allocator)
	}
	delete(p.free, allocator)
	p^ = {}
}
