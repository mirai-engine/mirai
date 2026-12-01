package mirai_render

import "mirai:rhi"

// The subsurface of a view (subsurface.comp): the shade leaves the light a
// white Lambert reflector takes at each of its pixels in t.subsurface[0], which
// spreads across the view into t.subsurface[1] and down it into the image, in
// the tiles that show one. A scene without a material or an instance that has one
// makes none of it.

// The targets of the subsurface of a view, empty; false where none runs.
@(private)
subsurface_begin :: proc(p: ^Pass) -> bool {
	r, t := p.r, p.t
	if !r.settings.subsurface || !r.scene.scatters && !r.scene.scatters_own {return false}
	for &texture, i in t.subsurface {
		if !target(r, nil, &texture, t.width, t.height, .RGBA16_Float, {.Sampled, .Storage, .Color_Target}, "subsurface spread" if i == 1 else "subsurface light", shared = true) {return false}
	}
	clear_textures(p.cmd, t.subsurface[0], t.subsurface[1])
	return true
}

@(private)
pass_subsurface :: proc(p: ^Pass, columns, room: u32) {
	r, cmd, t := p.r, p.cmd, p.t
	Params :: struct {columns, room, vertical, pad: u32}
	rhi.cmd_timestamp(cmd, "subsurface")
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Subsurface])
	for vertical in u32(0) ..= 1 {
		params := Params{columns = columns, room = room, vertical = vertical}
		set_params(cmd, &params)
		rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.albedo)
		rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.normal)
		rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.linear_depth)
		rhi.cmd_bind_texture(cmd, SLOT_PASS3, t.subsurface[vertical])
		rhi.cmd_bind_texture(cmd, SLOT_PASS4, t.subsurface[1] if vertical == 0 else t.image)
		rhi.cmd_bind_texture(cmd, SLOT_PASS5, t.surface)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS6, r.scene.lighting.tiles)
		rhi.cmd_dispatch_indirect(cmd, r.scene.lighting.tiles, 12 * size_of(u32))
	}
}
