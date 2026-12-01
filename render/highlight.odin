package mirai_render

import "core:math"
import "core:math/linalg"
import "mirai:render/abi"
import "mirai:rhi"
import mm "mirai:std/math"

// The outline levels of an instance (Instance_Desc.highlight): 1 to
// HIGHLIGHT_LEVELS are the editor's, styled by Renderer.highlight; the next
// OUTLINE_STYLES are the styles of the game, styled by Renderer.outlines. Every
// level of the editor is drawn over those of the game.
HIGHLIGHT_LEVELS :: abi.HIGHLIGHT_LEVELS
OUTLINE_STYLES :: abi.OUTLINE_STYLES

// The outline level of style (1 to OUTLINE_STYLES) of the game.
outline_level :: proc "contextless" (style: u8) -> u8 {return style == 0 || style > OUTLINE_STYLES ? 0 : HIGHLIGHT_LEVELS + style}

// What the tonemap pass reads of the outline: x enabled, y glow radius and zw
// window size in points; bounds, the conservative screen region (min/max UV);
// wide.x, the View_Wide the pass writes, 0 for the image of the window.
Tonemap_Params :: struct {outline: Vec4, bounds: Vec4, wide: Vec4}

// The Params_Block of highlight_filter.comp. Colors are in display space;
// filtering premultiplied values avoids fringes when Retina upsamples them.
Highlight_Filter_Params :: struct {
    colors: [HIGHLIGHT_LEVELS + OUTLINE_STYLES + 2]Vec4,
    fill, behind: [(HIGHLIGHT_LEVELS + OUTLINE_STYLES + 2) / 4]Vec4,
    widths: Vec4, // x of the editor's levels, y of the game's; z the highest outlined rank
    region: [4]u32,
}

// The order in which levels cover one another: the game's styles below every
// level of the editor, the first style above the others.
@(private)
highlight_rank :: proc "contextless" (level:u32) -> u32 {
    if level > HIGHLIGHT_LEVELS {return level <= HIGHLIGHT_LEVELS + OUTLINE_STYLES ? HIGHLIGHT_LEVELS + OUTLINE_STYLES + 1 - level : 0}
    switch level {
    case 0:return 0
    case 3:return 15 + OUTLINE_STYLES
    case 1:return 14 + OUTLINE_STYLES
    case 2:return 13 + OUTLINE_STYLES
    case 4:return 1 + OUTLINE_STYLES
    case:return 17 - level + OUTLINE_STYLES
    }
}

// The style of a level and its index there.
@(private)
highlight_style_of :: proc(r: ^Renderer, level: u32) -> (^Highlight_Style, int) {
    if level > HIGHLIGHT_LEVELS {return &r.outlines, int(level - HIGHLIGHT_LEVELS - 1)}
    return &r.highlight, int(level - 1)
}

Highlight_Levels :: bit_set[1 ..= HIGHLIGHT_LEVELS + OUTLINE_STYLES; u32]

// The outline levels an instance shows something at, as the filter draws
// them: a level of the editor whose style has a radius and a coat or a color
// that is not transparent, and every style of the game, whose mask a
// PostProcess may read whatever its style.
highlight_levels_shown :: proc(r: ^Renderer) -> (shown: Highlight_Levels) {
    for level in 1 ..= HIGHLIGHT_LEVELS + OUTLINE_STYLES {
        style, at := highlight_style_of(r, u32(level))
        if level > HIGHLIGHT_LEVELS || style.width > 0 && (style.fill[at] > 0 || style.colors[at].a > 0) {shown += {level}}
    }
    return
}

// Whether the Geometry stage of the view drew the outline mask this frame.
@(private)
highlight_drawn_in :: proc(p: ^Pass) -> bool {return !p.texture && p.r.scene.highlighted > 0 && p.t.highlight != 0}

// Whether the outline of some style is drawn: one with a glow radius.
@(private)
highlight_outlined :: proc(r: ^Renderer) -> bool {return r.highlight.width > 0 || r.outlines.width > 0}

@(private)
highlight_filter_pass :: proc(p: ^Pass, points: Vec2, bounds: Vec4) {
    r, cmd, t := p.r, p.cmd, p.t
    if bounds.x > bounds.z || bounds.y > bounds.w {return}
    width, height := f32(t.highlight_width), f32(t.highlight_height)
    x := u32(max(math.floor(bounds.x * width) - 1, 0))
    y := u32(max(math.floor(bounds.y * height) - 1, 0))
    end_x := u32(min(math.ceil(bounds.z * width) + 1, width))
    end_y := u32(min(math.ceil(bounds.w * height) + 1, height))
    if end_x <= x || end_y <= y {return}
    params := Highlight_Filter_Params{widths = {r.highlight.width, r.outlines.width, 0, 0}, region = {x, y, end_x - x, end_y - y}}
    for level in 1 ..= u32(HIGHLIGHT_LEVELS + OUTLINE_STYLES) {
        style, at := highlight_style_of(r, level)
        params.colors[level - 1] = style.colors[at]
        params.fill[(level - 1) / 4][(level - 1) % 4] = style.fill[at]
        params.behind[(level - 1) / 4][(level - 1) % 4] = style.behind[at]
    }
    // Interior pixels of the highest outlined level cannot receive another
    // level's glow. Large selections stop after their eight contour neighbors.
    highest: u32
    for inst in r.scene.instances {
        if !highlight_drawn(inst.meta.w) {continue}
        level := (inst.meta.w & INSTANCE_HIGHLIGHT_MASK) >> INSTANCE_HIGHLIGHT_SHIFT
        if level > HIGHLIGHT_LEVELS + OUTLINE_STYLES {continue}
        style, at := highlight_style_of(r, level)
        if style.width > 0 && style.fill[at] == 0 {highest = max(highest, highlight_rank(level))}
    }
    params.widths.z = f32(highest)
    rhi.cmd_bind_pipeline(cmd, r.pipelines[.Highlight_Filter])
    set_params(cmd, &params)
    rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.highlight)
    rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.linear_depth)
    rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.highlight_filtered)
    rhi.cmd_dispatch(cmd, groups(end_x - x, 8), groups(end_y - y, 8))
}

// Editor selection mask: the highlighted instances alone, without the scene's
// occlusion, so the outline follows their complete silhouette. Its unjittered
// window-point mask is independent of TAA.
@(private)
highlight_pass :: proc(p: ^Pass) {
    r, cmd, t := p.r, p.cmd, p.t
    list := &r.scene.entries.outlines
    drawn := entries_record(p, list, 0, outlined = true)
    pass := rhi.Render_Pass_Desc{color_count = 1, name = "highlight mask"}
    pass.colors[0] = {texture = t.highlight, load = .Clear, store = .Store}
    pass.depth = {texture = t.highlight_depth, load = .Clear, store = .Dont_Care, clear = 0}
    rhi.cmd_begin_render_pass(cmd, &pass)
    if drawn {
        for run in list.runs {
            rhi.cmd_bind_pipeline(cmd, program_graphics(r, &r.pipelines[.Highlight], run.program))
            entry_run_draw(cmd, list, run)
        }
    }
    rhi.cmd_end_render_pass(cmd)
}

// Outlines only sample within a few pixels of highlighted silhouettes. Use
// conservative projected world bounds to avoid running the neighborhood
// filter over the rest of the drawable. The boxes are where the view of f
// draws them (drawn_box).
highlight_screen_bounds :: proc(s: ^Scene_State, f: ^Gpu_Frame, points, render_size: Vec2, glow: f32) -> Vec4 {
	lo, hi := Vec2{1e30, 1e30}, Vec2{-1e30, -1e30}
	found := false
	for &inst, index in s.instances {
		if !highlight_drawn(inst.meta.w) || viewmodel_elsewhere(f, &inst) {continue}
		rect := projected_box(drawn_box(s, f, u32(index)), f.view_proj_unjittered, f.camera_position.xyz)
		lo, hi, found = linalg.min(lo, rect.xy), linalg.max(hi, rect.zw), true
	}
	if !found {return {1, 1, 0, 0}}
	// Include contour/glow, mask texel rounding and TAA jitter even when the
	// scene renders below drawable resolution or at a different UI density.
	padding := Vec2{max(glow, 1) / max(points.x, 1) + 2 / max(render_size.x, 1), max(glow, 1) / max(points.y, 1) + 2 / max(render_size.y, 1)}
	lo = linalg.max(lo - padding, Vec2{}); hi = linalg.min(hi + padding, Vec2{1, 1})
	return {lo.x, lo.y, hi.x, hi.y}
}

@(private)
projected_box :: proc(box: mm.Aabb, projection: Mat4, eye: Vec3) -> Vec4 {
	lo, hi := Vec2{1e30, 1e30}, Vec2{-1e30, -1e30}
	for corner in 0 ..< 8 {
		p := Vec3{
			box.min.x if corner & 1 == 0 else box.max.x,
			box.min.y if corner & 2 == 0 else box.max.y,
			box.min.z if corner & 4 == 0 else box.max.z,
		}
		clip := projection * Vec4{p.x - eye.x, p.y - eye.y, p.z - eye.z, 1}
		if !(clip.w > 0.001) {return {0, 0, 1, 1}}
		uv := Vec2{clip.x / clip.w * 0.5 + 0.5, 0.5 - clip.y / clip.w * 0.5}
		lo, hi = linalg.min(lo, uv), linalg.max(hi, uv)
	}
	return {lo.x, lo.y, hi.x, hi.y}
}
