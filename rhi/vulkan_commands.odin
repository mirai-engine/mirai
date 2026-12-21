#+build linux, windows
package rhi

import "core:mem"
import "core:strings"
import "core:time"
import "mirai:std/base"
import vk "vendor:vulkan"

MAX_PENDING_IMAGE_BARRIERS :: 32
// What a render pass records before it goes out: its commands and the
// resources its draws use (pass_end).
PASS_RESOURCE_CAPACITY :: 256

Slot_Binding :: struct {
	set:     bool,
	kind:    Binding_Kind,
	buffer:  Buffer,
	offset:  u64,
	range:   u64,
	texture: Texture,
	mip:     i32,
	sampler: Sampler,
	accel:   Accel,
	atomic:  bool, // of a buffer: cmd_bind_buffer
}

@(private)
Pass_Command_Kind :: enum u8 {Pipeline, Slot, Index, Viewport, Scissor, Cull, Draw, Draw_Indexed, Draw_Indirect, Draw_Indexed_Indirect, Push_Label, Pop_Label, Timestamp}

@(private)
Pass_Command :: struct {
	kind: Pass_Command_Kind,
	slot: u32,
	using _: struct #raw_union {
		binding:  Slot_Binding,
		pipeline: Pipeline,
		draw:     struct {buffer: Buffer, offset: u64, values: [4]u32},
		rect:     [4]f32,
		cull:     Cull_Mode,
		name:     string,
	},
}

// A resource the draws of a render pass use, with every access they make.
@(private)
Pass_Use :: struct {
	texture: Texture,
	buffer:  Buffer,
	mip:     i32, // of the texture, or -1 for all
	access:  bit_set[Access],
	stages:  Shader_Stages, // of the draws that make its shader accesses
}

// Inside a render pass nothing reaches the command buffer: the pass is
// recorded and goes out at cmd_end_render_pass, after the barriers that what
// its draws bind needs, which no pass can hold.
Command_List :: struct {
	device:          ^Device,
	cmd:             vk.CommandBuffer,
	immediate:       bool,
	timed_work:      bool, // GPU work since the last timestamp
	in_render_pass:  bool,
	pipeline:        Pipeline,
	slots:           [MAX_BINDING_SLOTS]Slot_Binding,
	access_log:      ^Access_Log, // cmd_access_log
	dirty:           bool,
	image_barriers:  [MAX_PENDING_IMAGE_BARRIERS]vk.ImageMemoryBarrier2,
	image_count:     int,
	memory_barrier:  vk.MemoryBarrier2,
	memory_pending:  bool,
	index_buffer:    Buffer,
	pass:            Render_Pass_Desc,
	pass_extent:     [2]u32,
	pass_failed:     bool, // the pass reported an error and does not go out
	pass_pipeline:   Pipeline, // the bindings when the pass began, from which its commands replay
	pass_slots:      [MAX_BINDING_SLOTS]Slot_Binding,
	pass_dirty:      bool,
	commands:        []Pass_Command, // MAX_RENDER_PASS_COMMANDS, made with the device
	command_count:   int,
	uses:            [PASS_RESOURCE_CAPACITY]Pass_Use,
	use_count:       int,
}

@(private)
vk_list_reset :: proc(c: ^Command_List) {
	c.timed_work = false
	c.in_render_pass = false
	c.pipeline = 0
	c.slots = {}
	c.dirty = false
	c.image_count = 0
	c.memory_pending = false
	c.command_count = 0
	c.use_count = 0
}

// ---------------------------------------------------------------- hazards

@(private)
vk_stage_flags2 :: proc "contextless" (stages: Gpu_Stages) -> (flags: vk.PipelineStageFlags2) {
	if .Vertex in stages {flags += {.VERTEX_SHADER}}
	if .Fragment in stages {flags += {.FRAGMENT_SHADER}}
	if .Compute in stages {flags += {.COMPUTE_SHADER}}
	if .Index in stages {flags += {.INDEX_INPUT}}
	if .Indirect in stages {flags += {.DRAW_INDIRECT}}
	if .Color in stages {flags += {.COLOR_ATTACHMENT_OUTPUT}}
	if .Depth in stages {flags += {.EARLY_FRAGMENT_TESTS, .LATE_FRAGMENT_TESTS}}
	if .Transfer in stages {flags += {.ALL_TRANSFER}}
	if .Accel_Build in stages {flags += {.ACCELERATION_STRUCTURE_BUILD_KHR}}
	if .Host in stages {flags += {.HOST}}
	if .Present in stages {flags += {.BOTTOM_OF_PIPE}}
	return
}

@(private)
vk_access_flags2 :: proc "contextless" (accesses: bit_set[Access; u16]) -> (flags: vk.AccessFlags2) {
	for a in accesses {
		switch a {
		case .None, .Present:
		case .Shader_Read:                         flags += {.SHADER_READ, .UNIFORM_READ}
		case .Shader_Write, .Shader_Atomic:        flags += {.SHADER_READ, .SHADER_WRITE}
		case .Index_Read:                          flags += {.INDEX_READ}
		case .Indirect_Read:                       flags += {.INDIRECT_COMMAND_READ}
		case .Color_Target:                        flags += {.COLOR_ATTACHMENT_READ, .COLOR_ATTACHMENT_WRITE}
		case .Depth_Target:                        flags += {.DEPTH_STENCIL_ATTACHMENT_READ, .DEPTH_STENCIL_ATTACHMENT_WRITE}
		case .Depth_Read:                          flags += {.SHADER_READ}
		case .Transfer_Read:                       flags += {.TRANSFER_READ}
		case .Transfer_Write:                      flags += {.TRANSFER_WRITE}
		case .Accel_Build_Input:                   flags += {.SHADER_READ, .ACCELERATION_STRUCTURE_READ_KHR}
		case .Accel_Build_Write:                   flags += {.ACCELERATION_STRUCTURE_READ_KHR, .ACCELERATION_STRUCTURE_WRITE_KHR}
		case .Accel_Read:                          flags += {.ACCELERATION_STRUCTURE_READ_KHR}
		case .Host_Read:                           flags += {.HOST_READ}
		}
	}
	return
}

@(private)
vk_image_layout :: proc "contextless" (layout: Layout) -> vk.ImageLayout {
	switch layout {
	case .Undefined:    return .UNDEFINED
	case .General:      return .GENERAL
	case .Read_Only:    return .SHADER_READ_ONLY_OPTIMAL
	case .Color_Target: return .COLOR_ATTACHMENT_OPTIMAL
	case .Depth_Target: return .DEPTH_ATTACHMENT_OPTIMAL
	case .Transfer_Src: return .TRANSFER_SRC_OPTIMAL
	case .Transfer_Dst: return .TRANSFER_DST_OPTIMAL
	case .Present:      return .PRESENT_SRC_KHR
	}
	return .UNDEFINED
}

@(private)
WRITE_ACCESS :: vk.AccessFlags2{.SHADER_WRITE, .SHADER_STORAGE_WRITE, .COLOR_ATTACHMENT_WRITE, .DEPTH_STENCIL_ATTACHMENT_WRITE, .TRANSFER_WRITE, .HOST_WRITE, .MEMORY_WRITE, .ACCELERATION_STRUCTURE_WRITE_KHR}

// A source scope makes only the memory of writes available.
@(private)
vk_source_access :: proc "contextless" (src: Hazard_Scope) -> vk.AccessFlags2 {
	return vk_access_flags2(src.accesses) & WRITE_ACCESS
}

@(private)
hazard_memory :: proc(c: ^Command_List, src, dst: Hazard_Scope) {
	if !c.memory_pending {
		c.memory_barrier = {sType = .MEMORY_BARRIER_2}
		c.memory_pending = true
	}
	c.memory_barrier.srcStageMask += vk_stage_flags2(src.stages) if src.stages != {} else {.ALL_COMMANDS}
	c.memory_barrier.srcAccessMask += vk_source_access(src)
	c.memory_barrier.dstStageMask += vk_stage_flags2(dst.stages)
	c.memory_barrier.dstAccessMask += vk_access_flags2(dst.accesses)
}

@(private)
hazard_image :: proc(c: ^Command_List, t: ^Vk_Texture, old, new: Layout, src, dst: Hazard_Scope, first, count: u32) {
	// Barriers of one batch are not ordered among themselves: a second one
	// of the same mips waits for the first in a batch of its own.
	for pending in c.image_barriers[:c.image_count] {
		r := pending.subresourceRange
		if pending.image == t.image && r.baseMipLevel < first + count && first < r.baseMipLevel + r.levelCount {vk_flush_barriers(c); break}
	}
	if c.image_count == MAX_PENDING_IMAGE_BARRIERS {vk_flush_barriers(c)}
	c.image_barriers[c.image_count] = {
		sType = .IMAGE_MEMORY_BARRIER_2,
		// First use (UNDEFINED, e.g. a freshly acquired swapchain image) chains
		// with the acquire semaphore wait, which covers ALL_COMMANDS.
		srcStageMask = vk_stage_flags2(src.stages) if src.stages != {} else {.ALL_COMMANDS},
		srcAccessMask = vk_source_access(src),
		dstStageMask = vk_stage_flags2(dst.stages) if dst.stages != {} else {.BOTTOM_OF_PIPE},
		dstAccessMask = vk_access_flags2(dst.accesses),
		oldLayout = vk_image_layout(old),
		newLayout = vk_image_layout(new),
		srcQueueFamilyIndex = vk.QUEUE_FAMILY_IGNORED,
		dstQueueFamilyIndex = vk.QUEUE_FAMILY_IGNORED,
		image = t.image,
		subresourceRange = {aspectMask = t.aspect, baseMipLevel = first, levelCount = count, layerCount = max(t.desc.layers, 1)},
	}
	c.image_count += 1
}

@(private)
hazard_accel_read :: proc(c: ^Command_List, accel: Accel, stages: Shader_Stages) {
	if a := pool_get(&c.device.accels, base.Handle(accel)); a != nil {hazard_buffer(c, a.buffer, .Accel_Read, stages)}
}

@(private)
vk_flush_barriers :: proc(c: ^Command_List) {
	if c.image_count == 0 && !c.memory_pending {return}
	info := vk.DependencyInfo{sType = .DEPENDENCY_INFO}
	if c.memory_pending {
		info.memoryBarrierCount = 1
		info.pMemoryBarriers = &c.memory_barrier
	}
	if c.image_count > 0 {
		info.imageMemoryBarrierCount = u32(c.image_count)
		info.pImageMemoryBarriers = &c.image_barriers[0]
	}
	vk_count(c, .Barrier)
	c.device.dvk.CmdPipelineBarrier2(c.cmd, &info)
	c.image_count = 0
	c.memory_pending = false
}

// The native command buffer of the list, for a platform service that records
// into it: its VkCommandBuffer, the barriers asked for so far recorded. The
// hazard tracker knows nothing of what the service records. Outside a render pass.
cmd_native :: proc(c: ^Command_List) -> rawptr {
	assert(!c.in_render_pass, "rhi: native commands inside a render pass")
	vk_flush_barriers(c)
	return rawptr(c.cmd)
}

// ---------------------------------------------------------------- render passes

cmd_begin_render_pass :: proc(c: ^Command_List, desc: ^Render_Pass_Desc) {
	d := c.device
	assert(!c.in_render_pass, "rhi: nested render pass")
	access_note_pass(c, desc)
	c.in_render_pass = true
	c.pass = desc^
	c.pass_failed = false
	c.pass_pipeline, c.pass_slots, c.pass_dirty = c.pipeline, c.slots, c.dirty
	c.command_count = 0
	c.use_count = 0
	c.dirty = true
	width, height: u32 = max(u32), max(u32)
	for i in 0 ..< desc.color_count + 1 {
		texture, mip, layer := vk_pass_target(desc, i)
		if i == desc.color_count && texture == 0 {break}
		size: [2]u32
		inside: bool
		problem: string
		if t := pool_get(&d.textures, base.Handle(texture)); t != nil {
			size, inside = attachment_extent(t.desc, mip, layer)
			load, store := desc.depth.load, desc.depth.store
			if i < desc.color_count {load, store = desc.colors[i].load, desc.colors[i].store}
			problem = attachment_problem(t.desc, load, store)
		}
		kind := "depth" if i == desc.color_count else "color"
		if !inside {set_error(d, "render pass %s: its %s target is not a texture or has no mip %d or layer %d", desc.name, kind, mip, layer)}
		if problem != "" {set_error(d, "render pass %s: its %s target: %s", desc.name, kind, problem)}
		if !inside || problem != "" {
			c.pass_failed = true
			return
		}
		width = min(width, size.x)
		height = min(height, size.y)
	}
	if width == max(u32) {width, height = 1, 1}
	c.pass_extent = {width, height}
}

cmd_end_render_pass :: proc(c: ^Command_List) {
	if !c.in_render_pass {return}
	d := c.device
	c.in_render_pass = false
	// A pass that does not go out leaves the bindings as they were before it.
	defer if c.pass_failed {c.pipeline, c.slots, c.dirty = c.pass_pipeline, c.pass_slots, c.pass_dirty}
	if c.pass_failed {return}
	desc := &c.pass
	for u in c.uses[:c.use_count] {
		if u.texture != 0 {
			for i in 0 ..< desc.color_count + 1 {
				texture, mip, _ := vk_pass_target(desc, i)
				if u.texture == texture && (u.mip < 0 || u32(u.mip) == mip) {
					set_error(d, "render pass %s reads in a shader mip %d of its target %d, which it draws into; a pass reads the other mips of a target or what earlier passes wrote", desc.name, mip, i)
					c.pass_failed = true
					return
				}
			}
		}
		// A resource the pass writes takes one barrier, which covers its reads
		// in the pass and makes what it leaves visible to the readers after it.
		if .Shader_Write in u.access {
			if u.texture != 0 {hazard_texture(c, u.texture, .Shader_Write, u.mip, u.stages)} else {hazard_buffer(c, u.buffer, .Shader_Write, u.stages)}
			continue
		}
		if .Shader_Atomic in u.access {hazard_buffer(c, u.buffer, .Shader_Atomic, u.stages); continue}
		for access in u.access {
			if u.texture != 0 {hazard_texture(c, u.texture, access, u.mip, u.stages)} else {hazard_buffer(c, u.buffer, access, u.stages)}
		}
	}
	colors: [MAX_COLOR_TARGETS]vk.RenderingAttachmentInfo
	for i in 0 ..< desc.color_count {
		a := desc.colors[i]
		cmd_barrier_texture(c, a.texture, .Color_Target, i32(a.mip))
		t := pool_get(&d.textures, base.Handle(a.texture))
		colors[i] = {
			sType = .RENDERING_ATTACHMENT_INFO, imageView = vk_target_view(t, a.mip, a.layer), imageLayout = .COLOR_ATTACHMENT_OPTIMAL,
			loadOp = .CLEAR if a.load == .Clear else (.LOAD if a.load == .Load else .DONT_CARE),
			storeOp = .STORE if a.store == .Store else .DONT_CARE,
		}
		if format_is_uint(t.desc.format) {colors[i].clearValue.color.uint32 = a.clear_uint} else {colors[i].clearValue.color.float32 = a.clear}
	}
	depth_info: vk.RenderingAttachmentInfo
	has_depth := desc.depth.texture != 0
	if has_depth {
		cmd_barrier_texture(c, desc.depth.texture, .Depth_Target, i32(desc.depth.mip))
		t := pool_get(&d.textures, base.Handle(desc.depth.texture))
		depth_info = {
			sType = .RENDERING_ATTACHMENT_INFO, imageView = vk_target_view(t, desc.depth.mip, desc.depth.layer), imageLayout = .DEPTH_ATTACHMENT_OPTIMAL,
			loadOp = .CLEAR if desc.depth.load == .Clear else (.LOAD if desc.depth.load == .Load else .DONT_CARE),
			storeOp = .STORE if desc.depth.store == .Store else .DONT_CARE,
		}
		depth_info.clearValue.depthStencil.depth = desc.depth.clear
	}
	vk_flush_barriers(c)
	info := vk.RenderingInfo{
		sType = .RENDERING_INFO,
		renderArea = {extent = {c.pass_extent.x, c.pass_extent.y}},
		layerCount = 1,
		colorAttachmentCount = u32(desc.color_count),
		pColorAttachments = &colors[0],
		pDepthAttachment = &depth_info if has_depth else nil,
	}
	if desc.name != "" {vk_label_push(c, desc.name)}
	vk_count(c, .Render_Pass)
	d.dvk.CmdBeginRendering(c.cmd, &info)
	area := pass_area(desc.area, c.pass_extent)
	vk_viewport(c, 0, 0, f32(area.x), f32(area.y))
	vk_scissor(c, 0, 0, area.x, area.y)
	c.pipeline, c.slots, c.dirty = c.pass_pipeline, c.pass_slots, true
	for &command in c.commands[:c.command_count] {
		switch command.kind {
		case .Pipeline:
			c.pipeline = command.pipeline
			if p := grow_pool_get(&d.pipelines, base.Handle(command.pipeline)); p != nil {
				vk_count(c, .Pipeline_Bind)
				vk_pressure(c, p.pressure)
				vk_pipeline_bind(c, p)
				vk_mark(c, .Pipeline, vk_pipeline_name(p))
			}
			c.dirty = true
		case .Slot:
			c.slots[command.slot] = command.binding
			c.dirty = true
		case .Index:
			if b := pool_get(&d.buffers, base.Handle(command.draw.buffer)); b != nil {d.dvk.CmdBindIndexBuffer(c.cmd, b.handle, vk.DeviceSize(command.draw.offset), .UINT32)}
		case .Viewport:
			vk_viewport(c, command.rect.x, command.rect.y, command.rect.z, command.rect.w)
		case .Scissor:
			r := transmute([4]u32)command.rect
			vk_scissor(c, i32(r.x), i32(r.y), r.z, r.w)
		case .Cull:
			vk_cull(c, command.cull)
		case .Draw:
			v := command.draw.values
			if vk_flush_bindings(c, .GRAPHICS) {vk_count(c, .Draw); d.dvk.CmdDraw(c.cmd, v.x, v.y, v.z, v.w)}
		case .Draw_Indexed:
			v := command.draw.values
			if vk_flush_bindings(c, .GRAPHICS) {vk_count(c, .Draw); d.dvk.CmdDrawIndexed(c.cmd, v.x, v.y, v.z, 0, v.w)}
		case .Draw_Indirect, .Draw_Indexed_Indirect:
			b := pool_get(&d.buffers, base.Handle(command.draw.buffer))
			if b == nil || !vk_flush_bindings(c, .GRAPHICS) {continue}
			offset, count, stride := vk.DeviceSize(command.draw.offset), command.draw.values.x, command.draw.values.y
			vk_count(c, .Indirect_Draw, count)
			if command.kind == .Draw_Indirect {d.dvk.CmdDrawIndirect(c.cmd, b.handle, offset, count, stride)} else {d.dvk.CmdDrawIndexedIndirect(c.cmd, b.handle, offset, count, stride)}
		case .Push_Label: vk_label_push(c, command.name)
		case .Pop_Label:  vk_label_pop(c)
		case .Timestamp:  vk_section(c, command.name)
		}
	}
	c.timed_work = true
	d.dvk.CmdEndRendering(c.cmd)
	if desc.name != "" {vk_label_pop(c)}
}

// Target i of a pass: its colors, then its depth.
@(private)
vk_pass_target :: proc(desc: ^Render_Pass_Desc, i: int) -> (texture: Texture, mip, layer: u32) {
	if i < desc.color_count {a := desc.colors[i]; return a.texture, a.mip, a.layer}
	return desc.depth.texture, desc.depth.mip, desc.depth.layer
}

// The view of one mip of one layer that a pass draws into.
@(private)
vk_target_view :: proc(t: ^Vk_Texture, mip, layer: u32) -> vk.ImageView {
	if t.layer_views != nil {return t.layer_views[mip * t.desc.layers + layer]}
	return t.mip_views[mip] if t.desc.mip_levels > 1 else t.view
}

@(private)
vk_pass_record :: proc(c: ^Command_List, command: Pass_Command) {
	if c.pass_failed {return}
	if c.command_count == len(c.commands) {
		set_error(c.device, "render pass %s records more than %d commands; split it into several passes", c.pass.name, len(c.commands))
		c.pass_failed = true
		return
	}
	c.commands[c.command_count] = command
	c.command_count += 1
}

// Adds an access of a resource to those of the pass being recorded; two mips
// of one texture count as all of them.
@(private)
vk_pass_use :: proc(c: ^Command_List, texture: Texture, buffer: Buffer, access: Access, mip: i32 = -1, stages: Shader_Stages = {}) {
	for &u in c.uses[:c.use_count] {
		if u.texture == texture && u.buffer == buffer {
			u.access += {access}
			u.stages += stages
			if u.mip != mip {u.mip = -1}
			return
		}
	}
	if c.use_count == PASS_RESOURCE_CAPACITY {
		set_error(c.device, "render pass %s uses more than %d resources; split it into several passes", c.pass.name, PASS_RESOURCE_CAPACITY)
		c.pass_failed = true
		return
	}
	c.uses[c.use_count] = {texture, buffer, mip, {access}, stages}
	c.use_count += 1
}

// What a draw of the pass being recorded reads and writes through the slots of
// its pipeline. False when it cannot be drawn.
@(private)
vk_pass_draw :: proc(c: ^Command_List) -> bool {
	if c.pass_failed {return false}
	d := c.device
	p := grow_pool_get(&d.pipelines, base.Handle(c.pipeline))
	if p == nil {set_error(d, "draw without a pipeline in render pass %s", c.pass.name); return false}
	if p.bind_point != .GRAPHICS {set_error(d, "pipeline %s cannot be used inside a render pass", vk_pipeline_name(p)); return false}
	if !c.dirty {return true}
	c.dirty = false
	for i in p.used_slots[:p.used_count] {
		slot := p.slots[i]
		if !c.slots[i].set {continue}
		s := c.slots[i]
		switch slot.kind {
		case .Uniform_Buffer, .Storage_Buffer: vk_pass_use(c, 0, s.buffer, .Shader_Read, stages = slot.stages)
		case .Storage_Buffer_RW:               vk_pass_use(c, 0, s.buffer, .Shader_Atomic if s.atomic else .Shader_Write, stages = slot.stages)
		case .Sampled_Texture:                 vk_pass_use(c, s.texture, 0, .Shader_Read, s.mip, slot.stages)
		case .Storage_Texture:                 vk_pass_use(c, s.texture, 0, .Shader_Write, s.mip, slot.stages)
		case .Sampler, .Texture_Table:
		case .Accel:
			if a := pool_get(&d.accels, base.Handle(s.accel)); a != nil {vk_pass_use(c, 0, a.buffer, .Accel_Read, stages = slot.stages)}
		}
	}
	return !c.pass_failed
}

// Viewport in pixels with a Y-up NDC (negative height), matching Metal.
cmd_set_viewport :: proc(c: ^Command_List, x, y, width, height: f32) {
	if c.in_render_pass {vk_pass_record(c, {kind = .Viewport, rect = {x, y, width, height}})} else {vk_viewport(c, x, y, width, height)}
}

@(private)
vk_viewport :: proc(c: ^Command_List, x, y, width, height: f32) {
	viewport := vk.Viewport{x = x, y = y + height, width = width, height = -height, minDepth = 0, maxDepth = 1}
	c.device.dvk.CmdSetViewport(c.cmd, 0, 1, &viewport)
}

cmd_set_scissor :: proc(c: ^Command_List, x, y: i32, width, height: u32) {
	if c.in_render_pass {vk_pass_record(c, {kind = .Scissor, rect = transmute([4]f32)[4]u32{u32(max(x, 0)), u32(max(y, 0)), width, height}})} else {vk_scissor(c, x, y, width, height)}
}

@(private)
vk_scissor :: proc(c: ^Command_List, x, y: i32, width, height: u32) {
	scissor := vk.Rect2D{offset = {max(x, 0), max(y, 0)}, extent = {width, height}}
	c.device.dvk.CmdSetScissor(c.cmd, 0, 1, &scissor)
}

// The faces the draws after it leave out, until another pipeline is bound,
// which sets its own (Graphics_Pipeline_Desc.cull).
cmd_set_cull :: proc(c: ^Command_List, mode: Cull_Mode) {
	if c.in_render_pass {vk_pass_record(c, {kind = .Cull, cull = mode})} else {vk_cull(c, mode)}
}

@(private)
vk_cull :: proc(c: ^Command_List, mode: Cull_Mode) {
	c.device.dvk.CmdSetCullMode(c.cmd, vk_cull_flags(mode))
}

@(private)
vk_cull_flags :: proc(mode: Cull_Mode) -> vk.CullModeFlags {
	switch mode {
	case .None:
	case .Back:  return {.BACK}
	case .Front: return {.FRONT}
	}
	return {}
}

// ---------------------------------------------------------------- bindings

cmd_bind_pipeline :: proc(c: ^Command_List, pipeline: Pipeline) {
	p := grow_pool_get(&c.device.pipelines, base.Handle(pipeline))
	if p == nil {set_error(c.device, "bind of an invalid pipeline")} else if p.bound == {} {p.bound = time.tick_now()}
	bound := pipeline if p != nil else 0
	if c.pipeline == bound {return}
	c.pipeline = bound
	c.dirty = true
	if c.in_render_pass {vk_pass_record(c, {kind = .Pipeline, pipeline = bound})} else if p != nil {
		vk_count(c, .Pipeline_Bind)
		vk_pressure(c, p.pressure)
		vk_pipeline_bind(c, p)
		vk_mark(c, .Pipeline, vk_pipeline_name(p))
	}
}

@(private)
vk_pipeline_bind :: proc(c: ^Command_List, p: ^Vk_Pipeline) {
	c.device.dvk.CmdBindPipeline(c.cmd, p.bind_point, p.handle)
	if p.bind_point == .GRAPHICS {c.device.dvk.CmdSetCullMode(c.cmd, p.cull)}
	if p.uses_table {c.device.dvk.CmdBindDescriptorSets(c.cmd, p.bind_point, p.layout, 1, 1, &c.device.table_sets[table_copy(c.immediate, c.device.slot)], 0, nil)}
}

// A binding of the slot changed: a pass being recorded replays it. Within a
// pass no layout changes between draws, so the same binding again pushes nothing.
@(private)
vk_slot_set :: proc(c: ^Command_List, slot: u32, binding: Slot_Binding) {
	if c.in_render_pass && c.slots[slot] == binding {return}
	c.slots[slot] = binding
	c.dirty = true
	if c.in_render_pass {vk_pass_record(c, {kind = .Slot, slot = slot, binding = binding})}
}

// atomic: the shaders of the slot update the buffer only with atomics, so
// it needs no barrier against the atomic updates of the dispatches and draws
// before it (Access.Shader_Atomic).
cmd_bind_buffer :: proc(c: ^Command_List, slot: u32, buffer: Buffer, offset: u64 = 0, size: u64 = 0, atomic := false) {
	b := pool_get(&c.device.buffers, base.Handle(buffer))
	if b == nil || !binding_slot_valid(slot, .Storage_Buffer) {set_error(c.device, "invalid buffer binding at slot %d", slot); return}
	range := size if size > 0 else b.size - offset
	vk_slot_set(c, slot, {set = true, buffer = buffer, offset = offset, range = range, atomic = atomic})
}

cmd_bind_transient :: proc(c: ^Command_List, slot: u32, t: Transient) {
	cmd_bind_buffer(c, slot, t.buffer, t.offset, t.size)
}

// Copies small per-dispatch parameters into the frame ring and binds them as a
// uniform buffer at slot.
cmd_set_constants :: proc(c: ^Command_List, slot: u32, data: rawptr, size: int) -> bool {
	t: Transient
	if c.immediate {
		set_error(c.device, "constants are only available inside frames")
		return false
	}
	t = frame_alloc(c.device, u64(size), 256)
	if t.ptr == nil {
		// Never let the next draw/dispatch run with a previous pass's parameters.
		if slot < MAX_BINDING_SLOTS {vk_slot_set(c, slot, {})}
		return false
	}
	(cast([^]u8)t.ptr)[0] = 0
	copy_bytes(t.ptr, data, size)
	cmd_bind_transient(c, slot, t)
	return true
}

@(private)
copy_bytes :: proc "contextless" (dst, src: rawptr, size: int) {
	if size > 0 {mem.copy(dst, src, size)}
}

cmd_bind_texture :: proc(c: ^Command_List, slot: u32, texture: Texture, mip: i32 = -1) {
	t := pool_get(&c.device.textures, base.Handle(texture))
	if t == nil || slot >= MAX_BINDING_SLOTS {set_error(c.device, "invalid texture binding at slot %d", slot); return}
	if mip >= 0 && u32(mip) >= t.desc.mip_levels {set_error(c.device, "texture binding at slot %d: mip %d out of range", slot, mip); vk_slot_set(c, slot, {}); return}
	vk_slot_set(c, slot, {set = true, texture = texture, mip = mip})
}

cmd_bind_sampler :: proc(c: ^Command_List, slot: u32, sampler: Sampler) {
	if pool_get(&c.device.samplers, base.Handle(sampler)) == nil || !binding_slot_valid(slot, .Sampler) {set_error(c.device, "invalid sampler binding at slot %d", slot); return}
	vk_slot_set(c, slot, {set = true, sampler = sampler})
}

cmd_bind_accel :: proc(c: ^Command_List, slot: u32, accel: Accel) {
	if pool_get(&c.device.accels, base.Handle(accel)) == nil || !binding_slot_valid(slot, .Accel) {set_error(c.device, "invalid acceleration structure binding at slot %d", slot); return}
	vk_slot_set(c, slot, {set = true, accel = accel})
}

@(private)
vk_flush_bindings :: proc(c: ^Command_List, bind_point: vk.PipelineBindPoint) -> bool {
	p := grow_pool_get(&c.device.pipelines, base.Handle(c.pipeline)) // by handle: the pool may grow while bound
	d := c.device
	if p == nil {set_error(d, "draw or dispatch without a pipeline"); return false}
	if p.bind_point != bind_point {
		set_error(d, "pipeline %s cannot be used %s a render pass", vk_pipeline_name(p), "outside" if p.bind_point == .GRAPHICS else "inside")
		return false
	}
	access_note_bound(c)
	if bind_point == .COMPUTE {
		hazard_dispatch(c)
		vk_flush_barriers(c)
	}
	if !c.dirty {return true}
	writes: [MAX_BINDING_SLOTS]vk.WriteDescriptorSet
	buffers: [MAX_BINDING_SLOTS]vk.DescriptorBufferInfo
	images: [MAX_BINDING_SLOTS]vk.DescriptorImageInfo
	accels: [MAX_BINDING_SLOTS]vk.WriteDescriptorSetAccelerationStructureKHR
	accel_handles: [MAX_BINDING_SLOTS]vk.AccelerationStructureKHR
	count: u32
	for i in p.used_slots[:p.used_count] {
		slot := p.slots[i]
		s := c.slots[i]
		if !s.set {set_error(d, "pipeline %s: slot %d is not bound", vk_pipeline_name(p), i); return false}
		w := vk.WriteDescriptorSet{sType = .WRITE_DESCRIPTOR_SET, dstBinding = u32(i), descriptorCount = 1, descriptorType = vk_descriptor_type(slot.kind)}
		switch slot.kind {
		case .Uniform_Buffer, .Storage_Buffer, .Storage_Buffer_RW:
			b := pool_get(&d.buffers, base.Handle(s.buffer))
			if b == nil {set_error(d, "pipeline %s: slot %d buffer was destroyed", vk_pipeline_name(p), i); return false}
			limits := &d.properties.limits
			uniform := slot.kind == .Uniform_Buffer
			max_range := u64(limits.maxUniformBufferRange if uniform else limits.maxStorageBufferRange)
			alignment := u64(limits.minUniformBufferOffsetAlignment if uniform else limits.minStorageBufferOffsetAlignment)
			if s.range > max_range || (alignment > 0 && s.offset % alignment != 0) {
				set_error(d, "pipeline %s: slot %d binds %d bytes at offset %d (device limit %d, alignment %d)", vk_pipeline_name(p), i, s.range, s.offset, max_range, alignment)
				return false
			}
			buffers[i] = {buffer = b.handle, offset = vk.DeviceSize(s.offset), range = vk.DeviceSize(s.range)}
			w.pBufferInfo = &buffers[i]
		case .Sampled_Texture, .Storage_Texture:
			t := pool_get(&d.textures, base.Handle(s.texture))
			if t == nil {set_error(d, "pipeline %s: slot %d holds no texture: it was destroyed or a buffer is bound there", vk_pipeline_name(p), i); return false}
			view := t.view
			if s.mip >= 0 && t.desc.mip_levels > 1 {view = t.mip_views[s.mip]}
			layout := t.levels[max(s.mip, 0)].layout
			if slot.kind == .Storage_Texture {layout = .General}
			if layout != .General && layout != .Read_Only {
				set_error(d, "pipeline %s: slot %d texture is not readable (missing barrier before the pass)", vk_pipeline_name(p), i)
				return false
			}
			images[i] = {imageView = view, imageLayout = vk_image_layout(layout)}
			w.pImageInfo = &images[i]
		case .Sampler:
			sampler := pool_get(&d.samplers, base.Handle(s.sampler))
			if sampler == nil {set_error(d, "pipeline %s: slot %d sampler was destroyed", vk_pipeline_name(p), i); return false}
			images[i] = {sampler = sampler^}
			w.pImageInfo = &images[i]
		case .Accel:
			a := pool_get(&d.accels, base.Handle(s.accel))
			if a == nil {set_error(d, "pipeline %s: slot %d acceleration structure was destroyed", vk_pipeline_name(p), i); return false}
			if !a.built {set_error(d, "pipeline %s: slot %d acceleration structure was never built successfully", vk_pipeline_name(p), i); return false}
			accel_handles[i] = a.handle
			accels[i] = {sType = .WRITE_DESCRIPTOR_SET_ACCELERATION_STRUCTURE_KHR, accelerationStructureCount = 1, pAccelerationStructures = &accel_handles[i]}
			w.pNext = &accels[i]
		case .Texture_Table:
		}
		writes[count] = w
		count += 1
	}
	if count > 0 {c.device.dvk.CmdPushDescriptorSetKHR(c.cmd, p.bind_point, p.layout, 0, count, &writes[0])}
	c.dirty = false
	return true
}

// ---------------------------------------------------------------- draws and dispatches

cmd_bind_index_buffer :: proc(c: ^Command_List, buffer: Buffer, offset: u64 = 0) {
	b := pool_get(&c.device.buffers, base.Handle(buffer))
	if b == nil {return}
	c.index_buffer = buffer
	if c.in_render_pass {vk_pass_record(c, {kind = .Index, draw = {buffer = buffer, offset = offset}})} else {c.device.dvk.CmdBindIndexBuffer(c.cmd, b.handle, vk.DeviceSize(offset), .UINT32)}
}

cmd_draw :: proc(c: ^Command_List, vertex_count: u32, instance_count: u32 = 1, first_vertex: u32 = 0, first_instance: u32 = 0) {
	assert(c.in_render_pass)
	if !vk_pass_draw(c) {return}
	vk_pass_record(c, {kind = .Draw, draw = {values = {vertex_count, instance_count, first_vertex, first_instance}}})
}

// Draws index_count indices of the bound index buffer from first_index.
cmd_draw_indexed :: proc(c: ^Command_List, index_count: u32, instance_count: u32 = 1, first_index: u32 = 0, first_instance: u32 = 0) {
	assert(c.in_render_pass)
	if index_count == 0 || instance_count == 0 {return}
	if pool_get(&c.device.buffers, base.Handle(c.index_buffer)) == nil {set_error(c.device, "indexed draw in render pass %s without an index buffer", c.pass.name); return}
	if !vk_pass_draw(c) {return}
	vk_pass_use(c, 0, c.index_buffer, .Index_Read)
	vk_pass_record(c, {kind = .Draw_Indexed, draw = {values = {index_count, instance_count, first_index, first_instance}}})
}

cmd_draw_indexed_indirect :: proc(c: ^Command_List, buffer: Buffer, offset: u64, draw_count: u32, stride: u32 = size_of(Draw_Indexed_Indirect)) {
	assert(c.in_render_pass)
	if pool_get(&c.device.buffers, base.Handle(buffer)) == nil || draw_count == 0 {return}
	if pool_get(&c.device.buffers, base.Handle(c.index_buffer)) == nil {set_error(c.device, "indexed draw in render pass %s without an index buffer", c.pass.name); return}
	if !vk_pass_draw(c) {return}
	vk_pass_use(c, 0, c.index_buffer, .Index_Read)
	vk_pass_use(c, 0, buffer, .Indirect_Read)
	vk_pass_record(c, {kind = .Draw_Indexed_Indirect, draw = {buffer = buffer, offset = offset, values = {draw_count, stride, 0, 0}}})
}

// Draws whose arguments (Draw_Indirect) the GPU wrote.
cmd_draw_indirect :: proc(c: ^Command_List, buffer: Buffer, offset: u64, draw_count: u32, stride: u32 = size_of(Draw_Indirect)) {
	assert(c.in_render_pass)
	if pool_get(&c.device.buffers, base.Handle(buffer)) == nil || draw_count == 0 {return}
	if !vk_pass_draw(c) {return}
	vk_pass_use(c, 0, buffer, .Indirect_Read)
	vk_pass_record(c, {kind = .Draw_Indirect, draw = {buffer = buffer, offset = offset, values = {draw_count, stride, 0, 0}}})
}

cmd_dispatch :: proc(c: ^Command_List, x: u32, y: u32 = 1, z: u32 = 1) {
	assert(!c.in_render_pass, "rhi: dispatch inside a render pass")
	if x == 0 || y == 0 || z == 0 {return}
	if !vk_flush_bindings(c, .COMPUTE) {return}
	vk_count(c, .Dispatch)
	c.device.dvk.CmdDispatch(c.cmd, x, y, z)
}

cmd_dispatch_indirect :: proc(c: ^Command_List, buffer: Buffer, offset: u64) {
	assert(!c.in_render_pass)
	cmd_barrier_buffer(c, buffer, .Indirect_Read)
	b := pool_get(&c.device.buffers, base.Handle(buffer))
	if b == nil {return}
	if !vk_flush_bindings(c, .COMPUTE) {return}
	vk_count(c, .Indirect_Dispatch)
	c.device.dvk.CmdDispatchIndirect(c.cmd, b.handle, vk.DeviceSize(offset))
}

// ---------------------------------------------------------------- copies

// Vulkan fills and copies buffers with its transfer commands, which keep the
// order of the list as they are: the shader is checked, and not kept.
words_shader_set :: proc(d: ^Device, code: ^Shader_Code) -> bool {
	if problem := words_shader_problem(code); problem != "" {set_error(d, "%s", problem); return false}
	return true
}

cmd_copy_buffer :: proc(c: ^Command_List, src: Buffer, src_offset: u64, dst: Buffer, dst_offset: u64, size: u64) {
	access_note(c, 0, src, false); access_note(c, 0, dst, true)
	assert(!c.in_render_pass)
	d := c.device
	s := pool_get(&d.buffers, base.Handle(src))
	t := pool_get(&d.buffers, base.Handle(dst))
	if s == nil || t == nil || size == 0 {return}
	cmd_barrier_buffer(c, src, .Transfer_Read)
	cmd_barrier_buffer(c, dst, .Transfer_Write)
	vk_flush_barriers(c)
	region := vk.BufferCopy{srcOffset = vk.DeviceSize(src_offset), dstOffset = vk.DeviceSize(dst_offset), size = vk.DeviceSize(size)}
	c.timed_work = true
	c.device.dvk.CmdCopyBuffer(c.cmd, s.handle, t.handle, 1, &region)
}

// Sets every byte of the range to value, as Metal does: Vulkan fills words,
// so the byte goes into all four of each. Words of other values are written
// with buffer_upload or from a shader.
cmd_fill_buffer :: proc(c: ^Command_List, buffer: Buffer, offset: u64, size: u64, value: u8) {
	access_note(c, 0, buffer, true)
	assert(!c.in_render_pass)
	b := pool_get(&c.device.buffers, base.Handle(buffer))
	if b == nil || size == 0 {return}
	if offset % 4 != 0 || size % 4 != 0 {set_error(c.device, "cmd_fill_buffer needs 4-byte aligned offset and size"); return}
	cmd_barrier_buffer(c, buffer, .Transfer_Write)
	vk_flush_barriers(c)
	c.timed_work = true
	c.device.dvk.CmdFillBuffer(c.cmd, b.handle, vk.DeviceSize(offset), vk.DeviceSize(size), u32(value) * 0x01010101)
}

// Copies tightly packed rows from a buffer into one mip of a texture, layer
// after layer.
cmd_copy_buffer_to_texture :: proc(c: ^Command_List, src: Buffer, src_offset: u64, dst: Texture, mip: u32 = 0, region := Texture_Region{}) {
	access_note(c, 0, src, false); access_note(c, dst, 0, true)
	assert(!c.in_render_pass)
	d := c.device
	b := pool_get(&d.buffers, base.Handle(src))
	t := pool_get(&d.textures, base.Handle(dst))
	if b == nil || t == nil || mip >= t.desc.mip_levels {return}
	area, inside := texture_region_resolve(t.desc, mip, region)
	if !inside {return}
	cmd_barrier_buffer(c, src, .Transfer_Read)
	hazard_levels(c, t, .Transfer_Write, mip, 1)
	vk_flush_barriers(c)
	region := vk.BufferImageCopy{
		bufferOffset = vk.DeviceSize(src_offset),
		imageSubresource = {aspectMask = t.aspect, mipLevel = mip, layerCount = max(t.desc.layers, 1)},
		imageOffset = {i32(area.x), i32(area.y), 0},
		imageExtent = {area.width, area.height, 1},
	}
	c.timed_work = true
	c.device.dvk.CmdCopyBufferToImage(c.cmd, b.handle, t.image, .TRANSFER_DST_OPTIMAL, 1, &region)
}

// Copies mip 0 into a buffer as tightly packed rows, slice after slice of a 3D texture.
cmd_copy_texture_to_buffer :: proc(c: ^Command_List, src: Texture, dst: Buffer, dst_offset: u64) {
	access_note(c, src, 0, false); access_note(c, 0, dst, true)
	assert(!c.in_render_pass)
	d := c.device
	t := pool_get(&d.textures, base.Handle(src))
	b := pool_get(&d.buffers, base.Handle(dst))
	if b == nil || t == nil {return}
	hazard_levels(c, t, .Transfer_Read, 0, 1)
	cmd_barrier_buffer(c, dst, .Transfer_Write)
	vk_flush_barriers(c)
	region := vk.BufferImageCopy{
		bufferOffset = vk.DeviceSize(dst_offset),
		imageSubresource = {aspectMask = t.aspect, mipLevel = 0, layerCount = 1},
		imageExtent = {t.desc.width, t.desc.height, max(t.desc.depth, 1)},
	}
	c.timed_work = true
	c.device.dvk.CmdCopyImageToBuffer(c.cmd, t.image, .TRANSFER_SRC_OPTIMAL, b.handle, 1, &region)
}

// Copies `mips` mips of a texture from src_mip into the corner of those of
// another from dst_mip, every layer, with its bytes as they are: nothing converts between
// the sRGB encodings of the two. What it copies between: texture_copy_problem;
// neither is the image of the swapchain.
cmd_copy_texture :: proc(c: ^Command_List, src: Texture, dst: Texture, src_mip: u32 = 0, dst_mip: u32 = 0, mips: u32 = 1) {
	access_note(c, src, 0, false); access_note(c, dst, 0, true)
	assert(!c.in_render_pass)
	d := c.device
	s := pool_get(&d.textures, base.Handle(src))
	t := pool_get(&d.textures, base.Handle(dst))
	if s == nil || t == nil {return}
	if src == dst || s.swapchain || t.swapchain {set_error(d, "cmd_copy_texture: it copies between two textures of the device, not the image of the swapchain"); return}
	if problem := texture_copy_problem(s.desc, t.desc, src_mip, dst_mip, mips); problem != "" {set_error(d, "cmd_copy_texture: %s", problem); return}
	hazard_levels(c, s, .Transfer_Read, src_mip, mips)
	hazard_levels(c, t, .Transfer_Write, dst_mip, mips)
	vk_flush_barriers(c)
	regions: [MAX_TEXTURE_MIPS]vk.ImageCopy
	for &region, k in regions[:mips] {
		from := vk.ImageSubresourceLayers{aspectMask = s.aspect, mipLevel = src_mip + u32(k), layerCount = max(s.desc.layers, 1)}
		to := from
		to.mipLevel = dst_mip + u32(k)
		region = {srcSubresource = from, dstSubresource = to, extent = {max(s.desc.width >> from.mipLevel, 1), max(s.desc.height >> from.mipLevel, 1), 1}}
	}
	c.timed_work = true
	d.dvk.CmdCopyImage(c.cmd, s.image, .TRANSFER_SRC_OPTIMAL, t.image, .TRANSFER_DST_OPTIMAL, mips, &regions[0])
}

// ---------------------------------------------------------------- debugging and timing

cmd_push_label :: proc(c: ^Command_List, name: string) {
	if c.in_render_pass {vk_pass_record(c, {kind = .Push_Label, name = name})} else {vk_label_push(c, name)}
}

cmd_pop_label :: proc(c: ^Command_List) {
	if c.in_render_pass {vk_pass_record(c, {kind = .Pop_Label})} else {vk_label_pop(c)}
}

@(private)
vk_label_push :: proc(c: ^Command_List, name: string) {
	vk_mark(c, .Push, name)
	if !c.device.debug_utils || c.device.dvk.CmdBeginDebugUtilsLabelEXT == nil {return}
	label := vk.DebugUtilsLabelEXT{sType = .DEBUG_UTILS_LABEL_EXT, pLabelName = strings.clone_to_cstring(name, context.temp_allocator)}
	c.device.dvk.CmdBeginDebugUtilsLabelEXT(c.cmd, &label)
}

@(private)
vk_label_pop :: proc(c: ^Command_List) {
	vk_mark(c, .Pop)
	if !c.device.debug_utils || c.device.dvk.CmdEndDebugUtilsLabelEXT == nil {return}
	c.device.dvk.CmdEndDebugUtilsLabelEXT(c.cmd)
}

// Records a GPU timestamp in a frame that wants timings. The interval until
// the next timestamp is reported under this name by frame_timings once the
// frame slot completes. It names where the GPU is too, for a loss.
cmd_timestamp :: proc(c: ^Command_List, name: string) {
	if c.immediate {return}
	if c.in_render_pass {vk_pass_record(c, {kind = .Timestamp, name = name})} else {vk_section(c, name)}
}

// Counts a command that reaches the GPU in its frame; a list outside the frames counts nothing.
@(private)
vk_count :: proc(c: ^Command_List, command: Gpu_Command, records: u32 = 1) {
	c.timed_work = true
	if !c.immediate {frame_passes_count(&c.device.frames[c.device.slot].recorded, command, records)}
}

// Keeps what a pipeline bound asks of a core in the pass it is bound in.
@(private)
vk_pressure :: proc(c: ^Command_List, pressure: Pipeline_Pressure) {
	if !c.immediate {frame_passes_pressure(&c.device.frames[c.device.slot].recorded, pressure)}
}

@(private)
vk_section :: proc(c: ^Command_List, name: string) {
	f := &c.device.frames[c.device.slot]
	vk_mark(c, .Section, name)
	if frame_passes_add(&f.recorded, name) && f.passes {
		// Adjacent marks share a boundary. Two timestamp writes alone can take a GPU clock tick.
		if c.timed_work || f.query_count == 0 {vk_timestamp_write(f)}
		f.query_of[f.recorded.count - 1] = f.query_count - 1
		c.timed_work = false
	}
}

@(private)
vk_timestamp_write :: proc(f: ^Vk_Frame) {
	if f.queries == 0 || f.query_count >= MAX_TIMESTAMPS {return}
	f.list.device.dvk.CmdWriteTimestamp2(f.cmd, {.ALL_COMMANDS}, f.queries, f.query_count)
	f.query_count += 1
}
