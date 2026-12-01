package mirai_render

import "mirai:rhi"

// Decals: surfaces of materials of asset.Alpha_Mode.Decal, and the layers an
// instance shows over its own surface (Instance_Desc.overlays), change the
// surface under them before it is lit, and are never lit themselves. Each view
// draws them, after its depth pyramid and before its resolve, against its
// final depth without writing it, into decal targets of its own that blend
// premultiplied (decal.vert, decal.frag); the Decal stage of extensions draws
// into the same targets after them. The resolve applies what they hold to
// the surface of each pixel before it packs the G-buffer (decal_buffer.slang).
// A view has the targets, the pass and the constant of the resolve only while
// the scene has a decal or an extension asks for the stage; the emission
// target only while one of them emits, and the filter target only while a
// layer multiplies.
//
// The decals are drawn by the order of their materials
// (asset.Material_Decal.order), their program and the place of their instance
// and slot in the scene: the same in every view (entries.odin).

// The decal targets of a view and the formats they have (decal.frag), in
// their order.
@(private)
DECAL_FORMATS :: [Decal_Target]rhi.Format{.Color = .RGBA8_Srgb, .Normal = .RGBA16_Float, .Surface = .RGBA8_Unorm, .Emission = .RGBA16_Float, .Filter = .RGBA8_Unorm}

// Where the resolve reads each (decal_buffer.slang).
@(private)
DECAL_SLOTS :: [Decal_Target]u32{.Color = SLOT_PASS5, .Normal = SLOT_PASS6, .Surface = SLOT_PASS7, .Emission = SLOT_PASS8, .Filter = SLOT_PASS4}

@(private)
decal_pipelines_list :: proc(r: ^Renderer, list: ^Pipeline_List) {
	fragments := [3]Shader_Id{.Decal_Frag, .Decal_Emissive_Frag, .Decal_Filtered_Frag}
	for fragment, k in fragments {
		desc := rhi.Graphics_Pipeline_Desc{
			vertex = &r.shader_codes[.Decal_Vert], fragment = &r.shader_codes[fragment], color_count = 3 + k,
			depth_format = .D32_Float, depth_test = true, depth_compare = .Greater_Equal, cull = .None, name = "decals",
		}
		multiplied := desc
		for format, target in DECAL_FORMATS {
			if int(target) >= desc.color_count {continue}
			desc.color_formats[target], multiplied.color_formats[target] = format, format
			desc.blend[target], multiplied.blend[target] = .Premultiplied, .Multiply
		}
		pipeline_graphics_listed(list, r, Pipeline_Id(int(Pipeline_Id.Decal) + k), desc)
		multiplied.fragment_constants, multiplied.name = {DECAL_FRAG_MULTIPLIES}, "decals that multiply"
		pipeline_graphics_listed(list, r, Pipeline_Id(int(Pipeline_Id.Decal_Multiply) + k), multiplied)
	}
}

// The decal targets of a view while it draws decals: transient targets
// (targets.odin), which take no memory of their own.
@(private)
decal_targets :: proc(r: ^Renderer, t: ^Targets, decals: bool) -> bool {
	return !decals || transient_targets(r, t)
}

// The decal targets of the view: those it has, in the order of Decal_Target.
// The filter comes with the emission.
@(private)
decal_textures :: proc(p: ^Pass) -> (textures: [Decal_Target]rhi.Texture, targets: Decal_Targets) {
	t := p.t
	textures = {.Color = t.decal_color, .Normal = t.decal_normal, .Surface = t.decal_surface, .Emission = t.decal_emission, .Filter = t.decal_filter}
	targets = {.Color, .Normal, .Surface}
	if p.decal_emission || p.decal_filter {targets += {.Emission}}
	if p.decal_filter {targets += {.Filter}}
	return
}

// The pass of the decals of a view, against the depth its raster left, then
// the Decal stage of extensions over them.
@(private)
pass_decals :: proc(p: ^Pass) {
	r, cmd, t := p.r, p.cmd, p.t
	list := &r.scene.entries.decals
	render_zone(r, "decals")
	rhi.cmd_timestamp(cmd, "decals")
	textures, targets := decal_textures(p)
	pass := rhi.Render_Pass_Desc{name = "decals"}
	for texture, target in textures {
		if target not_in targets {continue}
		pass.colors[pass.color_count] = {texture = texture, load = .Clear, store = .Store}
		// What nothing multiplies stays as it is.
		if target == .Filter {pass.colors[pass.color_count].clear = {1, 1, 1, 1}}
		pass.color_count += 1
	}
	drawn := entries_record(p, list, t.hiz[p.current] if p.pyramid else 0)
	if drawn {pass.depth = {texture = t.depth, load = .Load, store = .Store}}
	rhi.cmd_begin_render_pass(cmd, &pass)
	if drawn {
		textures_feedback_bind(r, cmd)
		kind := 2 if .Filter in targets else 1 if .Emission in targets else 0
		for run in list.runs {
			id := Pipeline_Id(int(Pipeline_Id.Decal_Multiply if run.multiplies else Pipeline_Id.Decal) + kind)
			target := &r.pipelines[id]
			spared := target if textures_feedback_turn(r, run.program) else pipeline_of(r, id, {DECAL_FRAG_QUIET}, optional = {DECAL_FRAG_QUIET})
			rhi.cmd_bind_pipeline(cmd, program_spared(r, target, spared, run.program))
			entry_run_draw(cmd, list, run)
		}
	}
	rhi.cmd_end_render_pass(cmd)
	if stage_asked(r, .Decal) {stage_run(p, .Decal)}
}
