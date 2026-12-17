package mirai_render

import "mirai:rhi"

// Copies rows of a dynamic texture (texture_add_dynamic) from a buffer of the
// world of the pass (pass_buffer) at offset, a multiple of 16, tightly packed
// from the top, outside a pass of draws: the materials of the views after it
// and of the next frames read them. rows: the first row and how many; zero:
// all of them. False for a texture that is gone or not dynamic, rows past its
// bottom, or a buffer that does not hold them. For mipmapped textures,
// levels supplies the aligned offsets of all lower levels, largest first.
pass_texture_copy :: proc(s: ^Stage_Pass, buffer: Extension_Buffer_Desc, offset: u64, handle: Texture_Handle, rows: [2]u32 = {}, levels: []u64 = nil) -> bool {
	r := s.pass.r
	state := &r.textures
	index := int(handle) - 1
	if index < 0 || index >= state.count || state.textures[index] == 0 || state.dynamic_format[index] == .Undefined {return false}
	width, height := u32(state.sizes[index].x), u32(state.sizes[index].y)
	first, count := rows[0], rows[1]
	if rows == {} {first, count = 0, height}
	if count == 0 || first >= height || count > height - first {return false}
	source := extension_buffer_find(r, s.world, buffer)
	texel := u64(rhi.format_size(state.dynamic_format[index]))
	bytes := u64(width) * u64(count) * texel
	if source == nil || offset % 16 != 0 || offset > source.size || bytes > source.size - offset {return false}
	texture := state.textures[index]
	if int(rhi.texture_desc(r.device, texture).mip_levels) != 1 + len(levels) {return false}
	for at, i in levels {
		mip := u32(i + 1)
		size := u64(max(1, width >> mip)) * u64(max(1, height >> mip)) * texel
		if at % 16 != 0 || at > source.size || size > source.size - at {return false}
	}
	rhi.cmd_copy_buffer_to_texture(s.pass.cmd, source.buffer, offset, texture, 0, {0, first, width, count})
	for at, i in levels {rhi.cmd_copy_buffer_to_texture(s.pass.cmd, source.buffer, at, texture, u32(i + 1))}
	rhi.cmd_barrier_texture(s.pass.cmd, texture, .Shader_Read)
	return true
}

// Binds a level of a dynamic texture made with storage (texture_add_dynamic)
// at SLOT_PASS0 + slot, outside a pass of draws, for the dispatches after it
// to write (a storage texture of the shader) or read (a sampled one); mip -1:
// every level, to read. The device orders the dispatches that write and read
// it. After the last write of the frame, pass_texture_settle. False for a
// texture that is gone, not dynamic or without storage, a mip it does not
// have, or a slot past SLOT_PASS9.
pass_texture_bind :: proc(s: ^Stage_Pass, slot: u32, handle: Texture_Handle, mip: i32 = -1) -> bool {
	texture := dynamic_storage_texture(s.pass.r, handle)
	if texture == 0 || slot > SLOT_PASS9 - SLOT_PASS0 || mip < -1 || mip >= i32(rhi.texture_desc(s.pass.r.device, texture).mip_levels) {return false}
	rhi.cmd_bind_texture(s.pass.cmd, SLOT_PASS0 + slot, texture, mip)
	return true
}

// After the dispatches of a pass wrote a dynamic texture (pass_texture_bind):
// the materials of the views after it and of the next frames, and the
// dispatches that read it at texture_index, read what they wrote. False for a
// texture that is gone, not dynamic or without storage.
pass_texture_settle :: proc(s: ^Stage_Pass, handle: Texture_Handle) -> bool {
	texture := dynamic_storage_texture(s.pass.r, handle)
	if texture == 0 {return false}
	rhi.cmd_barrier_texture(s.pass.cmd, texture, .Shader_Read)
	return true
}

// The texture of a dynamic texture made with storage; 0 for another handle.
@(private)
dynamic_storage_texture :: proc(r: ^Renderer, handle: Texture_Handle) -> rhi.Texture {
	state := &r.textures
	index := int(handle) - 1
	if index < 0 || index >= state.count || state.textures[index] == 0 || state.dynamic_format[index] == .Undefined {return 0}
	texture := state.textures[index]
	return texture if .Storage in rhi.texture_desc(r.device, texture).usage else 0
}
