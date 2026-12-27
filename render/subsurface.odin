package mirai_render

import "mirai:rhi"

// In a cinematic shot with a visible opaque subsurface, direct lighting and
// the composite leave the light a white Lambert reflector takes per pixel in
// t.subsurface[0], spread across the view into t.subsurface[1] and down it
// into the image, with half its taps while Settings.subsurface_coarse.
@(private)
subsurface_allowed :: proc(p: ^Pass) -> bool {
	return p.camera.cinematic && p.r.settings.subsurface && !view_inspected(p.inspection)
}

// Irradiance with distance, diffusion radii and reflected weight (vis_lighting.slang).
@(private)
SUBSURFACE_SLICES :: 3

@(private)
pass_subsurface :: proc(p: ^Pass) {
	r, cmd, t := p.r, p.cmd, p.t
	Params :: struct {vertical, pad0, pad1, pad2: u32}
	rhi.cmd_timestamp(cmd, "subsurface")
	coarse := rhi.Shader_Constants{SUBSURFACE_COMP_COARSE} if r.settings.subsurface_coarse else {}
	rhi.cmd_bind_pipeline(cmd, pipeline_of(r, .Subsurface, coarse, {SUBSURFACE_COMP_COARSE})^)
	for vertical in u32(0) ..= 1 {
		params := Params{vertical = vertical}
		set_params(cmd, &params)
		rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.subsurface[0])
		rhi.cmd_bind_texture(cmd, SLOT_PASS3, t.subsurface[1] if vertical != 0 else r.dummy_texture)
		rhi.cmd_bind_texture(cmd, SLOT_PASS4, t.subsurface[1] if vertical == 0 else t.display)
		rhi.cmd_dispatch(cmd, groups(t.width, 8), groups(t.height, 8))
	}
}
