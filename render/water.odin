package mirai_render

import "mirai:asset"
import "mirai:render/abi"
import "mirai:rhi"
import mm "mirai:std/math"

// The two layers of a view: the surfaces of water (Instance_Desc.water) and the
// rest of its glass. A pixel shows the nearest surface of each alone: a first
// pass finds where it lies (layer_depth.frag), a second draws one point of each
// 2x2 pixels (layer_points.frag), which the lamps and the probe volume light
// (layer_light.comp), and the last shades each pixel once, straight into the
// image, where its depth equals that of the first (layer.frag). Glass past its
// layer goes forward (translucent_forward).
//
// What else blends is ordered with them at each pixel. Glass behind the water
// goes into the image before the water copies it, with the wet way behind it
// already taken; glass in front of it goes over it after. Between them the
// intervals of the blends and of the Blend stage of extensions are those
// layer_split.comp cuts.

LAYER_SOLIDS_MAX :: abi.LAYER_SOLIDS_MAX

// What layer_split.comp gives of the glass layer of a view with water.
Layer_Split :: enum u32 {
	Nearest, // the nearest of the water and the glass
	Under,   // the glass where it lies behind the water
	Over,    // the glass where nothing of the water is in front of it, and the water behind it
	Water,   // the water, and the glass behind it
}

// A side of the water: where a pass shades the glass layer.
Water_Side :: enum u32 {
	None,  // the view draws no water: everywhere
	Under,
	Over,
}

@(private)
layer_pipelines_list :: proc(r: ^Renderer, list: ^Pipeline_List) {
	add :: proc(r: ^Renderer, list: ^Pipeline_List, id: Pipeline_Id, fragment: Shader_Id, rays: Pipeline_Rays, desc: rhi.Graphics_Pipeline_Desc) {
		desc := desc
		desc.vertex, desc.fragment = &r.shader_codes[.Cluster_Draw_Vert], &r.shader_codes[fragment]
		desc.depth_format, desc.depth_test, desc.cull = .D32_Float, true, .None
		pipeline_listed(list, {id = id, target = pipeline_slot(r, id, rays), shaders = {.Cluster_Draw_Vert, fragment}, rays = rays, required = true, graphics = true, desc = desc})
	}
	descs := TRANSIENT_TARGETS
	depth := rhi.Graphics_Pipeline_Desc{color_count = 1, depth_write = true, depth_compare = .Greater, name = "layer depth"}
	depth.color_formats[0] = descs[.Water_Depth].format
	add(r, list, .Layer_Depth, .Layer_Depth_Frag, .Any, depth)
	points := rhi.Graphics_Pipeline_Desc{color_count = len(LAYER_POINT_TARGETS), depth_write = true, depth_compare = .Greater, name = "layer points"}
	for target, i in LAYER_POINT_TARGETS {points.color_formats[i] = descs[target].format}
	add(r, list, .Layer_Points, .Layer_Points_Frag, .Any, points)
	// The first pass wrote the depth with the same vertices.
	shade := rhi.Graphics_Pipeline_Desc{
		color_formats = {0 = .RGBA16_Float, 1 = .RG8_Unorm}, color_count = 2, blend = {1 = .Premultiplied},
		depth_compare = .Equal, name = "layer",
	}
	add(r, list, .Layer, .Layer_Frag, .Software, shade)
	add(r, list, .Layer, .Layer_Hw_Frag, .Hardware, shade)
	shade.name = "layer mapped"
	add(r, list, .Layer_Mapped, .Layer_Mapped_Frag, .Any, shade)
}

@(private)
LAYER_POINT_TARGETS :: [4]Transient_Target{.Point_Surface, .Point_Layers, .Point_Depth, .Point_Ids}

// Takes the nearest surfaces of water of the view out of the glass layer.
@(private)
water_in_frustum :: proc(p: ^Pass) {
	p.water_count = 0
	#reverse for &entry, k in p.translucent {
		entry.single = entry.water && p.water_count < len(p.solids)
		if !entry.single {continue}
		p.solids[p.water_count] = u32(k)
		p.water_count += 1
	}
}

// After the waters, the solids of the glass layer its passes tell apart: the
// one the camera may be in and the nearest open ones.
@(private)
layer_solids :: proc(p: ^Pass) {
	p.solid_count = p.water_count
	#reverse for entry, k in p.translucent {
		if p.solid_count == len(p.solids) {break}
		if !translucent_in_layer(entry) || entry.medium == 0 {continue}
		held := entry.instance + 1 == p.glass_medium
		if !held && (p.r.scene.meshes[entry.mesh].flags & MESH_FLAG_CLOSED != 0 || p.solid_count + 1 == len(p.solids)) {continue}
		p.solids[p.solid_count] = u32(k)
		p.solid_count += 1
	}
}

// Whether a box may lie behind a surface of water of the view: not
// while the eye and the box are on one side of the box around the surface.
@(private)
water_may_cover :: proc(p: ^Pass, box: mm.Aabb, eye: Vec3) -> bool {
	surfaces: for k in p.solids[:p.water_count] {
		water := p.translucent[k].box
		for axis in 0 ..< 3 {
			if min(eye[axis], box.min[axis]) > water.max[axis] || max(eye[axis], box.max[axis]) < water.min[axis] {continue surfaces}
		}
		return true
	}
	return false
}

@(private)
ensure_layer_targets :: proc(p: ^Pass) -> bool {
	r, t := p.r, p.t
	t.glass_backed ||= p.draw_glass
	t.water ||= p.draw_water
	return scene_copy_target(r, t) &&
	       (!p.draw_glass || target(r, nil, &t.glass_zbuffer, t.full_width, t.full_height, .D32_Float, {.Depth_Target}, "glass z", shared = true)) &&
	       (!p.draw_water || target(r, nil, &t.water_zbuffer, t.full_width, t.full_height, .D32_Float, {.Depth_Target}, "water z", shared = true)) &&
	       target(r, nil, &t.points_z, (t.full_width + 1) / 2, (t.full_height + 1) / 2, .D32_Float, {.Depth_Target}, "layer points z", shared = true)
}

// The draws of a layer in a render pass: with a stage for both faces, or one
// for the outside and, in the second place, one for the inside. Split between
// complete instances so the command count stays within the pass bound.
@(private = "file")
layer_draw :: proc(p: ^Pass, water: bool, pass: ^rhi.Render_Pass_Desc, base: ^rhi.Pipeline, faces: [2]^rhi.Pipeline) {
	r, cmd := p.r, p.cmd
	#assert(2 * RUN_COMMANDS * asset.MESH_MAX_SLOTS + RUN_COMMANDS <= rhi.MAX_RENDER_PASS_COMMANDS)
	cluster_draws_bind(r, cmd)
	rhi.cmd_begin_render_pass(cmd, pass)
	commands := 0
	run: Translucent_Run
	for entry, k in p.translucent {
		if !(entry.single if water else translucent_in_layer(entry)) {continue}
		needed := 2 * RUN_COMMANDS * translucent_draw_room(entry)
		if commands + needed + RUN_COMMANDS > rhi.MAX_RENDER_PASS_COMMANDS {
			translucent_run_end(p, &run)
			rhi.cmd_end_render_pass(cmd)
			for &color in pass.colors[:pass.color_count] {color.load = .Load}
			pass.depth.load = .Load
			rhi.cmd_begin_render_pass(cmd, pass)
			commands = 0
		}
		for stage, face in faces {
			if stage == nil {continue}
			cull := translucent_cull(entry, true, p.glass_medium)
			if faces[1] != nil {
				// Only the medium of the camera shows its inside.
				if face == 1 && cull != .None {continue}
				cull = .Back if (face == 0) != entry.mirrored else .Front
			}
			commands += translucent_entry_draw(p, &run, base, stage, k, cull)
		}
	}
	translucent_run_end(p, &run)
	rhi.cmd_end_render_pass(cmd)
}

// Where the nearest surface of a layer is.
@(private)
layer_depth :: proc(p: ^Pass, water: bool) {
	r, cmd, t := p.r, p.cmd, p.t
	rhi.cmd_timestamp(cmd, "water depth" if water else "glass layer")
	params, _ := glass_params(p)
	set_params(cmd, &params)
	rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.depth)
	rhi.cmd_bind_texture(cmd, SLOT_PASS8, t.opaque_depth)
	pass := rhi.Render_Pass_Desc{color_count = 1, name = "layer depth", area = {t.width, t.height}}
	pass.colors[0] = {texture = t.water_depth if water else t.glass_depth, load = .Clear, store = .Store}
	pass.depth = {texture = t.water_zbuffer if water else t.glass_zbuffer, load = .Clear, store = .Store}
	stage := &r.pipelines[.Layer_Depth]
	layer_draw(p, water, &pass, nil, {stage, nil})
}

// The interval of a pass (Layer_Split) into the ends of the view.
@(private)
layer_split :: proc(p: ^Pass, split: Layer_Split) {
	r, cmd, t := p.r, p.cmd, p.t
	params := [4]u32{0 = u32(split)}
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Layer_Split])
	set_params(cmd, &params)
	rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.glass_depth)
	rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.water_depth)
	rhi.cmd_bind_texture(cmd, SLOT_PASS3, t.layer_nearest if split == .Nearest else t.layer_near)
	rhi.cmd_bind_texture(cmd, SLOT_PASS4, r.dummy_back if split == .Nearest else t.layer_far)
	rhi.cmd_bind_texture(cmd, SLOT_PASS5, r.dummy_texture if split == .Nearest else t.layer_nearest)
	rhi.cmd_dispatch(cmd, groups(t.width, 8), groups(t.height, 8))
}

// A layer over what lies behind it in the image, the water or a side of the
// glass: the blends behind it first, then the copy it shows, and its light.
@(private)
layer_shade :: proc(p: ^Pass, water: bool, side := Water_Side.None) {
	r, cmd, t := p.r, p.cmd, p.t
	near, far := t.water_depth if water else t.glass_depth, rhi.Texture(0)
	if water && p.draw_glass || side != .None {
		layer_split(p, .Water if water else .Under if side == .Under else .Over)
		far = t.layer_far
		if !water {near = t.layer_near}
	}
	params, media := glass_params(p)
	params.water_pass, params.side = u32(water), u32(side)
	params.points = u32(p.use_gi || lights_listed(p.frame) || direct_local_points_needed(r, p))
	effect := t.glass_effect if p.wet_blend else r.dummy_texture
	if p.wet_blend {
		// Preserve the raw background, then attenuate it before what is blended over it.
		params.snapshot = 3
		layer_copy(p, &params, media, effect, near, far, t.display, t.scene_copy)
		params.snapshot = 2
		layer_copy(p, &params, media, effect, near, far, t.scene_copy, t.display)
	}
	// Under a layer in front of the water all other glass behind it is overflow.
	translucent_forward(p, near, far, !water || p.draw_glass && p.glass_under, sheet = water)
	if p.blend {side_run(p, .Blend, .Behind, near, far if far != 0 else near)}
	params.snapshot = 1
	layer_copy(p, &params, media, effect, near, far, t.display, t.scene_copy)
	if params.points != 0 {layer_points(p, water, &params)}

	rhi.cmd_timestamp(cmd, "water shade" if water else "glass shade")
	modes: rhi.Shader_Constants
	if p.frame.media.counts.x == 0 {modes += {LAYER_FRAG_DRY}}
	if !p.glass_transmits {modes += {LAYER_FRAG_FRONT}}
	if media_even(&p.frame.media) {modes += {LAYER_FRAG_EVEN}}
	if water {modes += {LAYER_FRAG_SHEET}} else if !p.glass_sheets && p.glass_medium == 0 {modes += {LAYER_FRAG_PANES}}
	// Each face has a stage without the code of the other: both in one cost twice as much.
	outside := modes
	if water || params.can_exit == 0 {outside += {LAYER_FRAG_ABOVE}}
	if water && params.points != 0 && p.use_gi {outside += {LAYER_FRAG_GIVEN}}
	if water && p.frame.media.counts.x == 1 {outside += {LAYER_FRAG_OPEN}}
	id := Pipeline_Id.Layer_Mapped if glass_mapped(p) else .Layer
	faces := [2]^rhi.Pipeline{pipeline_of(r, id, outside, outside), nil}
	if water && params.can_exit != 0 {
		inside := modes + {LAYER_FRAG_BELOW}
		faces[1] = pipeline_of(r, id, inside, inside)
	}
	pass := rhi.Render_Pass_Desc{color_count = 2, name = "layer", area = {t.width, t.height}}
	pass.colors[0] = {texture = t.display, load = .Load, store = .Store}
	pass.colors[1] = {texture = t.composition, load = .Load if p.composed else .Clear, store = .Store}
	pass.depth = {texture = t.water_zbuffer if water else t.glass_zbuffer, load = .Load, store = .Store}
	set_params(cmd, &params)
	textures_feedback_bind(r, cmd)
	rhi.cmd_bind_texture(cmd, SLOT_MEDIA, media)
	rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.glass_points if params.points != 0 else r.dummy_texture)
	rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.glass_probes if params.points != 0 else r.dummy_texture)
	rhi.cmd_bind_texture(cmd, SLOT_PASS3, texture_or_dummy(r, far))
	rhi.cmd_bind_texture(cmd, SLOT_PASS4, near)
	rhi.cmd_bind_texture(cmd, SLOT_PASS5, t.scene_copy)
	rhi.cmd_bind_texture(cmd, SLOT_PASS6, effect)
	rhi.cmd_bind_texture(cmd, SLOT_PASS8, t.opaque_depth)
	rhi.cmd_bind_texture(cmd, SLOT_GLASS_DEPTH, t.shadow_atlas.depth if p.frame.sun_maps.x != 0 else r.dummy_texture)
	layer_draw(p, water, &pass, pipeline_of(r, id), faces)
	p.composed = true
}

// A pass of glass.comp over a layer: the copy of the scene with its levels,
// or what the layer takes of the background before the effects behind it.
@(private = "file")
layer_copy :: proc(p: ^Pass, params: ^Glass_Params, media, effect, near, far, source, output: rhi.Texture) {
	r, cmd, t := p.r, p.cmd, p.t
	water := params.water_pass != 0
	if params.snapshot == 2 {rhi.cmd_timestamp(cmd, "water background" if water else "glass background")}
	else {rhi.cmd_timestamp(cmd, "water snapshot" if water else "glass snapshot")}
	rhi.cmd_bind_pipeline(cmd, glass_stage(p))
	set_params(cmd, params)
	rhi.cmd_bind_texture(cmd, SLOT_MEDIA, media)
	rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.water_depth if p.draw_water else r.dummy_texture)
	rhi.cmd_bind_texture(cmd, SLOT_PASS3, texture_or_dummy(r, far))
	rhi.cmd_bind_texture(cmd, SLOT_PASS4, near)
	rhi.cmd_bind_texture(cmd, SLOT_PASS5, source)
	rhi.cmd_bind_texture(cmd, SLOT_PASS6, effect)
	rhi.cmd_bind_texture(cmd, SLOT_PASS7, output, 0)
	rhi.cmd_bind_texture(cmd, SLOT_PASS8, t.opaque_depth)
	// The groups of the view, zero until the culling shows the layer.
	rhi.cmd_dispatch_indirect(cmd, p.view.glass_dispatch, 0)
	// After the effects the copy of a sheet keeps what it refracts, that of a pane shows them.
	if params.snapshot == 3 || params.snapshot == 1 && !(water && p.wet_blend) {glass_scene_levels_record(p)}
}

// The light of the lamps and of the probe volume at one point of each 2x2
// pixels, by the surface the layer has there.
@(private = "file")
layer_points :: proc(p: ^Pass, water: bool, params: ^Glass_Params) {
	r, cmd, t := p.r, p.cmd, p.t
	rhi.cmd_timestamp(cmd, "water points" if water else "glass points")
	set_params(cmd, params)
	rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.depth)
	rhi.cmd_bind_texture(cmd, SLOT_PASS8, t.opaque_depth)
	pass := rhi.Render_Pass_Desc{color_count = len(t.points), name = "layer points", area = {(t.width + 1) / 2, (t.height + 1) / 2}}
	for texture, i in t.points {pass.colors[i] = {texture = texture, load = .Clear, store = .Store}}
	pass.depth = {texture = t.points_z, load = .Clear, store = .Store}
	stage := &r.pipelines[.Layer_Points]
	layer_draw(p, water, &pass, stage, {stage, nil})

	modes := rhi.Shader_Constants{} if p.glass_transmits else {LAYER_LIGHT_COMP_FRONT}
	if compact_lights(&p.frame, len(r.scene.lights), &r.scene.light_grid) {modes += {LAYER_LIGHT_COMP_COMPACT}}
	pipeline := pipeline_of(r, .Layer_Light, modes, modes)^
	rhi.cmd_timestamp(cmd, "water light" if water else "glass light")
	light_grid_record(r, cmd)
	rhi.cmd_bind_texture(cmd, SLOT_LIGHT_LISTS, light_grid_lists(r))
	rhi.cmd_bind_pipeline(cmd, pipeline)
	set_params(cmd, params)
	rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.points[0])
	rhi.cmd_bind_texture(cmd, SLOT_LAYERS, t.points[1])
	rhi.cmd_bind_texture(cmd, SLOT_PASS4, t.points[2])
	rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.points[3])
	rhi.cmd_bind_texture(cmd, SLOT_PASS7, t.glass_points)
	rhi.cmd_bind_texture(cmd, SLOT_PASS8, t.glass_probes)
	rhi.cmd_dispatch_indirect(cmd, p.view.glass_dispatch, GLASS_DISPATCH_POINTS)
}

// The rows and the instances of the solids, by the tag of a pixel.
@(private)
layer_table :: proc(p: ^Pass) -> (table: [LAYER_SOLIDS_MAX][2]u32) {
	for k, i in p.solids[:p.solid_count] {
		entry := p.translucent[k]
		table[i] = {entry.medium - 1, entry.instance}
	}
	return
}
