#+build linux, windows
package rhi

import "mirai:std/base"

// Vulkan keeps the last write of each resource and the reads made visible
// since. An access that needs an order against them requests a pipeline
// barrier or layout transition from vulkan_commands.odin.

// Where on the GPU an access runs.
Gpu_Stage :: enum u8 {Vertex, Fragment, Compute, Index, Indirect, Color, Depth, Transfer, Accel_Build, Host, Present}
Gpu_Stages :: bit_set[Gpu_Stage; u16]

// The last write of a resource not yet superseded (None = clean) and the reads
// made visible since, with the stages each ran in.
Hazard :: struct {
	write:        Access,
	reads:        bit_set[Access; u16],
	write_stages: Gpu_Stages,
	read_stages:  Gpu_Stages,
}

// The arrangement of the texels of a mip that an access requires.
Layout :: enum u8 {Undefined, General, Read_Only, Color_Target, Depth_Target, Transfer_Src, Transfer_Dst, Present}

// The hazard state of a mip of a texture; its layers share it.
Hazard_Level :: struct {
	layout: Layout,
	hazard: Hazard,
}

// One side of a dependency: the stages it waits for or holds, and the
// accesses whose memory it makes available (source) or visible (destination).
Hazard_Scope :: struct {
	stages:   Gpu_Stages,
	accesses: bit_set[Access; u16],
}

// The shader stages an access of an explicit barrier may run in: any.
@(private)
ANY_SHADER :: Shader_Stages{.Vertex, .Fragment, .Compute}

// shader: the stages of the shaders that make a shader access (a dispatch,
// or the stages of a draw that bind the resource); the others ignore them.
@(private)
access_stages :: proc "contextless" (a: Access, shader: Shader_Stages) -> Gpu_Stages {
	switch a {
	case .None: return {}
	case .Shader_Read, .Shader_Write, .Shader_Atomic, .Depth_Read, .Accel_Read:
		stages: Gpu_Stages
		if .Vertex in shader {stages += {.Vertex}}
		if .Fragment in shader {stages += {.Fragment}}
		if .Compute in shader {stages += {.Compute}}
		return stages
	case .Index_Read:                           return {.Index}
	case .Indirect_Read:                        return {.Indirect}
	case .Color_Target:                         return {.Color}
	case .Depth_Target:                         return {.Depth}
	case .Transfer_Read, .Transfer_Write:       return {.Transfer}
	case .Accel_Build_Input, .Accel_Build_Write: return {.Accel_Build}
	case .Present:                              return {.Present}
	case .Host_Read:                            return {.Host}
	}
	return {}
}

// The layout a mip in layout `current` takes for an access.
@(private)
hazard_layout :: proc "contextless" (usage: Texture_Usage, current: Layout, a: Access) -> Layout {
	#partial switch a {
	case .Shader_Read, .Depth_Read: return .General if .Storage in usage else .Read_Only
	case .Shader_Write:             return .General
	case .Color_Target:             return .Color_Target
	case .Depth_Target:             return .Depth_Target
	case .Transfer_Read:            return .Transfer_Src
	case .Transfer_Write:           return .Transfer_Dst
	case .Present:                  return .Present
	}
	return current
}

// Source scope of a dependency: the stages of the last write (or layout
// transition), plus those of every read since when the access must wait for
// them. Reads need an execution dependency only.
@(private)
hazard_source :: proc "contextless" (h: Hazard, after_reads: bool) -> Hazard_Scope {
	s := Hazard_Scope{stages = h.write_stages}
	if h.write != .None {s.accesses = {h.write}}
	if after_reads {s.stages += h.read_stages}
	return s
}

// A read the state already made visible to the stages it runs in.
@(private)
hazard_read_visible :: proc "contextless" (h: Hazard, access: Access, stages: Gpu_Stages) -> bool {
	return access in h.reads && stages <= h.read_stages
}

// Atomic updates of one resource need no order among themselves: a run of
// them keeps one state, and the access after the run waits for all of them.
@(private)
hazard_atomic_run :: proc "contextless" (h: ^Hazard, access: Access, stages: Gpu_Stages) -> bool {
	if access != .Shader_Atomic || h.write != .Shader_Atomic || h.reads != {} {return false}
	h.write_stages += stages
	return true
}

@(private)
hazard_buffer :: proc(c: ^Command_List, buffer: Buffer, access: Access, stages: Shader_Stages) {
	b := pool_get(&c.device.buffers, base.Handle(buffer))
	if b == nil {return}
	assert(!c.in_render_pass, "rhi: buffer barriers must be recorded outside render passes")
	h := &b.hazard
	dst := Hazard_Scope{access_stages(access, stages), {access}}
	if access_is_write(access) {
		if hazard_atomic_run(h, access, dst.stages) {return}
		if h.write != .None || h.reads != {} {hazard_memory(c, hazard_source(h^, true), dst)}
		h^ = {write = access, write_stages = dst.stages}
		return
	}
	if hazard_read_visible(h^, access, dst.stages) {return}
	if h.write != .None {hazard_memory(c, hazard_source(h^, false), dst)}
	h.reads += {access}
	h.read_stages += dst.stages
}

// mip: the one mip the access reaches, or -1 for all of them.
@(private)
hazard_texture :: proc(c: ^Command_List, texture: Texture, access: Access, mip: i32, stages: Shader_Stages) {
	t := pool_get(&c.device.textures, base.Handle(texture))
	if t == nil || mip >= i32(t.desc.mip_levels) {return}
	if mip < 0 {hazard_levels(c, t, access, 0, t.desc.mip_levels, stages)} else {hazard_levels(c, t, access, u32(mip), 1, stages)}
}

// Brings mips [first, first + count) to an access with one barrier for each
// run of mips in one state: a texture used whole takes one.
@(private)
hazard_levels :: proc(c: ^Command_List, t: ^$T, access: Access, first, count: u32, stages: Shader_Stages = {}) {
	if t.desc.heap != 0 && !t.held {hazard_alias_take(c, t, {access_stages(access, stages), {access}})}
	for at := first; at < first + count; {
		run := at + 1
		for run < first + count && t.levels[run] == t.levels[at] {run += 1}
		level := hazard_level(c, t, t.levels[at], access, stages, at, run - at)
		for &l in t.levels[at:run] {l = level}
		at = run
	}
}

// A texture of a heap takes its range from the textures that overlap it,
// before its access dst: what they held is gone, and its mips start
// undefined after every access to them, whose writes a memory barrier
// makes available to it.
@(private)
hazard_alias_take :: proc(c: ^Command_List, t: ^$T, dst: Hazard_Scope) {
	d := c.device
	heap := pool_get(&d.heaps, base.Handle(t.desc.heap))
	if heap == nil {return}
	src: Hazard_Scope
	for handle in heap.textures[:heap.count] {
		other := pool_get(&d.textures, base.Handle(handle))
		if other == nil || other == t || !other.held || other.desc.offset >= t.desc.offset + t.placed || t.desc.offset >= other.desc.offset + other.placed {continue}
		for &level in other.levels[:other.desc.mip_levels] {
			before := hazard_source(level.hazard, true)
			src.stages += before.stages
			src.accesses += before.accesses
			level = {}
		}
		other.held = false
	}
	t.held = true
	for &level in t.levels[:t.desc.mip_levels] {level = {hazard = {write_stages = src.stages}}}
	if src.accesses != {} {hazard_memory(c, src, dst)}
}

// The barrier a run of mips in state `level` needs for an access, and their state after it.
@(private)
hazard_level :: proc(c: ^Command_List, t: ^$T, level: Hazard_Level, access: Access, stages: Shader_Stages, first, count: u32) -> Hazard_Level {
	level := level
	h := &level.hazard
	new_layout := hazard_layout(t.desc.usage, level.layout, access)
	layout_change := new_layout != level.layout
	dst := Hazard_Scope{access_stages(access, stages), {access}}
	if !layout_change {
		if access_is_write(access) {
			if h.write == .None && h.reads == {} {h^ = {write = access, write_stages = dst.stages}; return level}
		} else if h.write == .None || hazard_read_visible(h^, access, dst.stages) {
			h.reads += {access}
			h.read_stages += dst.stages
			return level
		}
	}
	assert(!c.in_render_pass, "rhi: texture transitions must be recorded outside render passes")
	hazard_image(c, t, level.layout, new_layout, hazard_source(h^, access_is_write(access) || layout_change), dst, first, count)
	level.layout = new_layout
	if access_is_write(access) {
		h^ = {write = access, write_stages = dst.stages}
	} else if layout_change {
		// The layout transition is a write made visible to this reader; later
		// readers chain from this reader's stages.
		h^ = {write = access, write_stages = dst.stages, reads = {access}, read_stages = dst.stages}
	} else {
		h.reads += {access}
		h.read_stages += dst.stages
	}
	return level
}

// A resource a slot of the bound compute pipeline writes: its write barrier
// already covers reads of the same buffer or texture mip(s) by other slots.
@(private)
Slot_Write :: struct {
	buffer:  Buffer,
	texture: Texture,
	mip:     i32,
}

// Brings every resource bound to the current compute pipeline to the access
// its binding kind implies. Writes go first and suppress matching reads so a
// resource bound to both slots stays dirty for later readers.
@(private)
hazard_dispatch :: proc(c: ^Command_List) {
	d := c.device
	p := grow_pool_get(&d.pipelines, base.Handle(c.pipeline)) // by handle: the pool may grow while bound
	used := p.used_slots[:p.used_count]
	writes: [MAX_BINDING_SLOTS]Slot_Write = ---
	write_count := 0
	for i in used {
		if !c.slots[i].set {continue}
		s := c.slots[i]
		#partial switch p.slots[i].kind {
		case .Storage_Buffer_RW:
			hazard_buffer(c, s.buffer, .Shader_Atomic if s.atomic else .Shader_Write, {.Compute})
			writes[write_count] = {buffer = s.buffer}
			write_count += 1
		case .Storage_Texture:
			hazard_texture(c, s.texture, .Shader_Write, s.mip, {.Compute})
			writes[write_count] = {texture = s.texture, mip = s.mip}
			write_count += 1
		}
	}
	written := writes[:write_count]
	for i in used {
		if !c.slots[i].set {continue}
		s := c.slots[i]
		#partial switch p.slots[i].kind {
		case .Uniform_Buffer, .Storage_Buffer:
			covered := false
			for w in written {if w.buffer != 0 && w.buffer == s.buffer {covered = true; break}}
			if !covered {hazard_buffer(c, s.buffer, .Shader_Read, {.Compute})}
		case .Sampled_Texture:
			// A mip a slot writes keeps the state of that write even when it is in
			// the mips read: marking it read now would take the write, which the
			// dispatch has not made yet, for one made visible to the next reader.
			t := pool_get(&d.textures, base.Handle(s.texture))
			if t == nil {continue}
			first, end := u32(max(s.mip, 0)), u32(s.mip + 1) if s.mip >= 0 else t.desc.mip_levels
			for at := first; at < end; {
				if slot_mip_written(written, s.texture, at) {at += 1; continue}
				run := at + 1
				for run < end && !slot_mip_written(written, s.texture, run) {run += 1}
				hazard_levels(c, t, .Shader_Read, at, run - at, {.Compute})
				at = run
			}
		case .Accel:
			hazard_accel_read(c, s.accel, {.Compute})
		}
	}
}

@(private)
slot_mip_written :: proc "contextless" (written: []Slot_Write, texture: Texture, mip: u32) -> bool {
	for w in written {if w.texture == texture && (w.mip < 0 || u32(w.mip) == mip) {return true}}
	return false
}

cmd_barrier_buffer :: proc(c: ^Command_List, buffer: Buffer, access: Access) {
	access_note(c, 0, buffer, access_is_write(access))
	hazard_buffer(c, buffer, access, ANY_SHADER)
}

// mip: the one mip the access reaches, or -1 for all of them.
cmd_barrier_texture :: proc(c: ^Command_List, texture: Texture, access: Access, mip: i32 = -1) {
	access_note(c, texture, 0, access_is_write(access))
	hazard_texture(c, texture, access, mip, ANY_SHADER)
}
