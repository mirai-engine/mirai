package rhi

import "mirai:std/base"

// What a command list reached while it had a log (cmd_access_log): each
// texture and buffer its dispatches and draws bind, the targets of its render
// passes, its copies and fills and the accesses of cmd_barrier_*, once each,
// written if any of them writes it. A layer above checks it against what it
// declared; the texture table and acceleration structures are not in it.
Access_Entry :: struct {
	texture: Texture,
	buffer:  Buffer,
	write:   bool,
}

ACCESS_LOG_CAPACITY :: 256

Access_Log :: struct {
	entries:  [ACCESS_LOG_CAPACITY]Access_Entry,
	count:    int,
	overflow: bool, // more resources than it holds: those past them are not in it
}

// Logs what the list reaches from now on into log; nil stops.
cmd_access_log :: proc "contextless" (c: ^Command_List, log: ^Access_Log) {c.access_log = log}

@(private)
access_note :: proc "contextless" (c: ^Command_List, texture: Texture, buffer: Buffer, write: bool) {
	log := c.access_log
	if log == nil || texture == 0 && buffer == 0 {return}
	for &entry in log.entries[:log.count] {
		if entry.texture == texture && entry.buffer == buffer {entry.write ||= write; return}
	}
	if log.count == ACCESS_LOG_CAPACITY {log.overflow = true; return}
	log.entries[log.count] = {texture, buffer, write}
	log.count += 1
}

// What the slots of the bound pipeline reach.
@(private)
access_note_bound :: proc(c: ^Command_List) {
	if c.access_log == nil {return}
	p := grow_pool_get(&c.device.pipelines, base.Handle(c.pipeline))
	if p == nil {return}
	for i in p.used_slots[:p.used_count] {
		s := c.slots[i]
		if !s.set {continue}
		#partial switch p.slots[i].kind {
		case .Uniform_Buffer, .Storage_Buffer: access_note(c, 0, s.buffer, false)
		case .Storage_Buffer_RW:               access_note(c, 0, s.buffer, true)
		case .Sampled_Texture:                 access_note(c, s.texture, 0, false)
		case .Storage_Texture:                 access_note(c, s.texture, 0, true)
		}
	}
}

// The targets of a render pass, which it writes.
@(private)
access_note_pass :: proc "contextless" (c: ^Command_List, desc: ^Render_Pass_Desc) {
	for a in desc.colors[:clamp(desc.color_count, 0, MAX_COLOR_TARGETS)] {access_note(c, a.texture, 0, true)}
	access_note(c, desc.depth.texture, 0, true)
}
