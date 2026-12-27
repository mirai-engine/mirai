package mirai_render

import "mirai:render/abi"
import "mirai:rhi"
import mm "mirai:std/math"

// The surfaces of water (Instance_Desc.water). A pixel shows the nearest one
// alone, so they take no peel nor the targets of one: a first pass finds
// where the nearest lies (water_depth.frag), a second draws one point of each
// 2x2 pixels (water_points.frag), which the lamps and the probe volume light
// (water_light.comp), and the last shades each pixel once, straight into the image, where its depth
// equals that of the first (water.frag). The optics are those of a sheet of
// glass (glass_pass.slang).
//
// What else blends is ordered with it at each pixel. The glass layers behind
// the water go into the image before the water copies it, with the wet way
// behind them already taken; those in front of it go over it after. Between
// them the intervals of the additive blends and of the Blend stage of
// extensions are those layer_split.comp cuts.

WATER_SURFACES_MAX :: abi.WATER_SURFACES_MAX

// What layer_split.comp gives of the glass layers of a view with water.
Layer_Split :: enum u32 {
	Nearest, // the nearest of the water and the layers
	Under,   // layer k where it lies behind the water, and the layer behind it
	Over,    // layer k where nothing of the water is in front of it, and what is next behind it
	Water,   // the water, and the first layer behind it
	Past,    // where what the layers left out behind the water starts
}

// A side of the water: which of the glass layers a pass shades.
Water_Side :: enum u32 {
	None,  // the view draws no water: all of them
	Under,
	Over,
}

@(private)
water_program_stage :: proc "contextless" (id: Pipeline_Id) -> bool {
	return id == .Water_Points || id == .Water || id == .Water_Mapped
}

@(private)
water_pipelines_list :: proc(r: ^Renderer, list: ^Pipeline_List) {
	add :: proc(r: ^Renderer, list: ^Pipeline_List, id: Pipeline_Id, fragment: Shader_Id, rays: Pipeline_Rays, desc: rhi.Graphics_Pipeline_Desc) {
		desc := desc
		desc.vertex, desc.fragment = &r.shader_codes[.Cluster_Draw_Vert], &r.shader_codes[fragment]
		desc.depth_format, desc.depth_test, desc.cull = .D32_Float, true, .None
		pipeline_listed(list, {id = id, target = pipeline_slot(r, id, rays), shaders = {.Cluster_Draw_Vert, fragment}, rays = rays, required = true, graphics = true, desc = desc})
	}
	descs := TRANSIENT_TARGETS
	depth := rhi.Graphics_Pipeline_Desc{color_count = 1, depth_write = true, depth_compare = .Greater, name = "water depth"}
	depth.color_formats[0] = descs[.Water_Depth].format
	add(r, list, .Water_Depth, .Water_Depth_Frag, .Any, depth)
	points := rhi.Graphics_Pipeline_Desc{color_count = 3, depth_write = true, depth_compare = .Greater, name = "water points"}
	for target, i in WATER_POINT_TARGETS {points.color_formats[i] = descs[target].format}
	add(r, list, .Water_Points, .Water_Points_Frag, .Any, points)
	// The first pass wrote the depth with the same vertices.
	shade := rhi.Graphics_Pipeline_Desc{
		color_formats = {0 = .RGBA16_Float, 1 = .RG8_Unorm}, color_count = 2, blend = {1 = .Premultiplied},
		depth_compare = .Equal, name = "water",
	}
	add(r, list, .Water, .Water_Frag, .Software, shade)
	add(r, list, .Water, .Water_Hw_Frag, .Hardware, shade)
	shade.name = "water mapped"
	add(r, list, .Water_Mapped, .Water_Mapped_Frag, .Any, shade)
}

@(private)
WATER_POINT_TARGETS :: [3]Transient_Target{.Water_Surface, .Water_Layers, .Water_Points}

// Takes the nearest surfaces of water of the view out of the glass layers.
@(private)
water_in_frustum :: proc(p: ^Pass) {
	p.water_count = 0
	#reverse for &entry, k in p.translucent {
		entry.single = entry.water && p.water_count < WATER_SURFACES_MAX
		if !entry.single {continue}
		p.waters[p.water_count] = u32(k)
		p.water_count += 1
	}
}

// Whether a box of glass may lie behind a surface of water of the view: not
// while the eye and the box are on one side of the box around the surface.
@(private)
water_may_cover :: proc(p: ^Pass, box: mm.Aabb, eye: Vec3) -> bool {
	surfaces: for k in p.waters[:p.water_count] {
		water := p.translucent[k].box
		for axis in 0 ..< 3 {
			if min(eye[axis], box.min[axis]) > water.max[axis] || max(eye[axis], box.max[axis]) < water.min[axis] {continue surfaces}
		}
		return true
	}
	return false
}

@(private)
ensure_water_targets :: proc(p: ^Pass) -> bool {
	r, t := p.r, p.t
	t.water = true
	return scene_copy_target(r, t) &&
	       target(r, nil, &t.water_zbuffer, t.full_width, t.full_height, .D32_Float, {.Depth_Target}, "water z", shared = true) &&
	       target(r, nil, &t.water_points_z, (t.full_width + 1) / 2, (t.full_height + 1) / 2, .D32_Float, {.Depth_Target}, "water points z", shared = true)
}

// The draws of the surfaces of water in a render pass: with a stage for both
// faces, or one for the outside and, in the second place, one for the inside.
@(private = "file")
water_draw :: proc(p: ^Pass, pass: ^rhi.Render_Pass_Desc, faces: [2]^rhi.Pipeline, plain := false) {
	r, cmd := p.r, p.cmd
	cluster_draws_bind(r, cmd)
	rhi.cmd_begin_render_pass(cmd, pass)
	for k in p.waters[:p.water_count] {
		entry := p.translucent[k]
		for stage, face in faces {
			if stage == nil {continue}
			cull := translucent_cull(entry, true, p.glass_medium)
			if faces[1] != nil {
				// Only the medium of the camera shows its inside.
				if face == 1 && cull != .None {continue}
				cull = .Back if (face == 0) != entry.mirrored else .Front
			}
			rhi.cmd_bind_pipeline(cmd, stage^ if plain else program_graphics(r, stage, entry.program))
			rhi.cmd_set_cull(cmd, cull)
			cluster_draws_draw(r, cmd, entry.draw, 1)
		}
	}
	rhi.cmd_end_render_pass(cmd)
}

// Where the nearest surface of water is.
@(private)
water_depth :: proc(p: ^Pass) {
	r, cmd, t := p.r, p.cmd, p.t
	rhi.cmd_timestamp(cmd, "water depth")
	params, _ := glass_params(p)
	params.can_exit = u32(glass_can_exit(p))
	set_params(cmd, &params)
	rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.depth)
	rhi.cmd_bind_texture(cmd, SLOT_PASS8, t.opaque_depth)
	pass := rhi.Render_Pass_Desc{color_count = 1, name = "water depth", area = {t.width, t.height}}
	pass.colors[0] = {texture = t.water_depth, load = .Clear, store = .Store}
	pass.depth = {texture = t.water_zbuffer, load = .Clear, store = .Store}
	water_draw(p, &pass, {&r.pipelines[.Water_Depth], nil}, plain = true)
}

// The interval of a pass (Layer_Split) into the ends of the view.
@(private)
layer_split :: proc(p: ^Pass, split: Layer_Split, k := 0) {
	r, cmd, t := p.r, p.cmd, p.t
	Params :: struct {split, deeper, pad0, pad1: u32}
	deeper := k + 1 < p.glass_layers
	params := Params{split = u32(split), deeper = u32(deeper)}
	if split == .Past {params.deeper = 0}
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Layer_Split])
	set_params(cmd, &params)
	rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.glass[k].depth)
	rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.glass[k + 1].depth if deeper else r.dummy_texture)
	rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.water_depth)
	rhi.cmd_bind_texture(cmd, SLOT_PASS3, t.layer_nearest if split == .Nearest else t.layer_near)
	rhi.cmd_bind_texture(cmd, SLOT_PASS4, r.dummy_back if split == .Nearest else t.layer_far)
	rhi.cmd_bind_texture(cmd, SLOT_PASS5, r.dummy_texture if split == .Nearest else t.layer_nearest)
	rhi.cmd_dispatch(cmd, groups(t.width, 8), groups(t.height, 8))
}

// The surfaces of water over what lies behind them in the image: the blends
// under them first, then the copy they refract, and their light.
@(private)
water_shade :: proc(p: ^Pass) -> bool {
	r, cmd, t := p.r, p.cmd, p.t
	near, far, limit := t.water_depth, rhi.Texture(0), t.water_depth
	if p.draw_glass {
		layer_split(p, .Water)
		far, limit = t.layer_far, t.layer_far
	}
	translucent_forward(p, near, far)
	params, media := glass_params(p)
	params.copy_levels = glass_scene_levels(t)
	params.panes, params.water_pass, params.can_exit = u32(p.draw_glass), 1, u32(glass_can_exit(p))
	params.points = u32(p.use_gi || lights_listed(p.frame) || direct_local_points_needed(r, p))
	effect := t.glass_effect if p.wet_blend else r.dummy_texture
	if p.blend {
		if p.wet_blend {
			params.snapshot = 3
			water_copy(p, &params, media, effect, t.display, t.scene_copy)
			rhi.cmd_timestamp(cmd, "water background")
			params.snapshot = 2
			water_copy(p, &params, media, effect, t.scene_copy, t.display)
		}
		side_run(p, .Blend, .Behind, near, limit)
	}
	params.snapshot = 1
	water_copy(p, &params, media, effect, t.display, t.scene_copy)
	if params.points != 0 {water_points(p, &params)}

	rhi.cmd_timestamp(cmd, "water shade")
	mapped := glass_mapped(p)
	modes: rhi.Shader_Constants
	if p.frame.media.counts.x == 0 {modes += {WATER_FRAG_DRY}}
	if !p.glass_transmits {modes += {WATER_FRAG_FRONT}}
	if media_even(p) {modes += {WATER_FRAG_EVEN}}
	// Each face has a stage without the code of the other: both in one cost twice as much.
	outside := modes + {WATER_FRAG_ABOVE}
	if params.points != 0 && p.use_gi {outside += {WATER_FRAG_GIVEN}}
	if p.frame.media.counts.x == 1 {outside += {WATER_FRAG_OPEN}}
	id := Pipeline_Id.Water_Mapped if mapped else .Water
	faces := [2]^rhi.Pipeline{pipeline_of(r, id, outside, outside), nil}
	if params.can_exit != 0 {
		inside := modes + {WATER_FRAG_BELOW}
		faces[1] = pipeline_of(r, id, inside, inside)
	}
	pass := rhi.Render_Pass_Desc{color_count = 2, name = "water", area = {t.width, t.height}}
	pass.colors[0] = {texture = t.display, load = .Load, store = .Store}
	pass.colors[1] = {texture = t.composition, load = .Load if p.composed else .Clear, store = .Store}
	pass.depth = {texture = t.water_zbuffer, load = .Load, store = .Dont_Care}
	set_params(cmd, &params)
	textures_feedback_bind(r, cmd)
	rhi.cmd_bind_texture(cmd, SLOT_MEDIA, media)
	rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.glass_points if params.points != 0 else r.dummy_texture)
	rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.glass_probes if params.points != 0 else r.dummy_texture)
	rhi.cmd_bind_texture(cmd, SLOT_PASS3, t.layer_far if p.draw_glass else r.dummy_texture)
	rhi.cmd_bind_texture(cmd, SLOT_PASS4, t.water_depth)
	rhi.cmd_bind_texture(cmd, SLOT_PASS5, t.scene_copy)
	rhi.cmd_bind_texture(cmd, SLOT_PASS6, effect)
	rhi.cmd_bind_texture(cmd, SLOT_PASS8, t.opaque_depth)
	rhi.cmd_bind_texture(cmd, SLOT_GLASS_DEPTH, t.shadow_atlas.depth if p.frame.sun_maps.x != 0 else r.dummy_texture)
	water_draw(p, &pass, faces)
	p.composed = true
	return true
}

// A pass of glass.comp over the water: the copy of the scene with its levels,
// or what the water takes of the background before the effects under it.
@(private = "file")
water_copy :: proc(p: ^Pass, params: ^Glass_Params, media, effect, source, output: rhi.Texture) {
	r, cmd, t := p.r, p.cmd, p.t
	if params.snapshot != 2 {rhi.cmd_timestamp(cmd, "water snapshot")}
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Glass])
	set_params(cmd, params)
	rhi.cmd_bind_texture(cmd, SLOT_MEDIA, media)
	rhi.cmd_bind_texture(cmd, SLOT_PASS0, r.dummy_layers)
	rhi.cmd_bind_texture(cmd, SLOT_PASS1, r.dummy_layers)
	rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.water_depth)
	rhi.cmd_bind_texture(cmd, SLOT_PASS4, t.water_depth)
	rhi.cmd_bind_texture(cmd, SLOT_PASS5, source)
	rhi.cmd_bind_texture(cmd, SLOT_PASS6, effect)
	rhi.cmd_bind_texture(cmd, SLOT_PASS7, output, 0)
	rhi.cmd_bind_texture(cmd, SLOT_PASS8, t.opaque_depth)
	rhi.cmd_bind_texture(cmd, SLOT_GLASS_DEPTH, t.layer_far if p.draw_glass else r.dummy_texture)
	// The groups of the view, zero until the culling shows the water.
	rhi.cmd_dispatch_indirect(cmd, p.view.glass_dispatch, 0)
	// The copy before the effects keeps what the water refracts: the levels are of that one.
	copied := params.snapshot == 3 || params.snapshot == 1 && !(p.blend && p.wet_blend)
	if copied && params.copy_levels > 1 {glass_scene_levels_record(p, 0, params.copy_levels, whole = true)}
}

// The light of the lamps and of the probe volume at one point of each 2x2
// pixels, by the surface the water has there.
@(private = "file")
water_points :: proc(p: ^Pass, params: ^Glass_Params) {
	r, cmd, t := p.r, p.cmd, p.t
	rhi.cmd_timestamp(cmd, "water points")
	set_params(cmd, params)
	rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.depth)
	rhi.cmd_bind_texture(cmd, SLOT_PASS8, t.opaque_depth)
	pass := rhi.Render_Pass_Desc{color_count = 3, name = "water points", area = {(t.width + 1) / 2, (t.height + 1) / 2}}
	for texture, i in t.water_points {pass.colors[i] = {texture = texture, load = .Clear, store = .Store}}
	pass.depth = {texture = t.water_points_z, load = .Clear, store = .Dont_Care}
	water_draw(p, &pass, {&r.pipelines[.Water_Points], nil})

	modes := rhi.Shader_Constants{} if p.glass_transmits else {WATER_LIGHT_COMP_FRONT}
	if compact_lights(&p.frame, len(r.scene.lights), &r.scene.light_grid) {modes += {WATER_LIGHT_COMP_COMPACT}}
	stage := pipeline_of(r, .Water_Light, modes, modes)^
	rhi.cmd_timestamp(cmd, "water light")
	light_grid_record(r, cmd)
	rhi.cmd_bind_texture(cmd, SLOT_LIGHT_LISTS, light_grid_lists(r))
	rhi.cmd_bind_pipeline(cmd, stage)
	set_params(cmd, params)
	rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.water_points[0])
	rhi.cmd_bind_texture(cmd, SLOT_LAYERS, t.water_points[1])
	rhi.cmd_bind_texture(cmd, SLOT_PASS4, t.water_points[2])
	rhi.cmd_bind_texture(cmd, SLOT_PASS7, t.glass_points)
	rhi.cmd_bind_texture(cmd, SLOT_PASS8, t.glass_probes)
	rhi.cmd_dispatch_indirect(cmd, p.view.glass_dispatch, GLASS_DISPATCH_POINTS)
}

// Whether no zone nor map changes a water of the frame (media_varies).
@(private = "file")
media_even :: proc "contextless" (p: ^Pass) -> bool {return p.frame.media.band_texture.yz == 0}

// The rows and the instances of the surfaces, by the tag of a pixel.
@(private)
water_table :: proc(p: ^Pass) -> (table: [WATER_SURFACES_MAX][2]u32) {
	for k, i in p.waters[:p.water_count] {
		entry := p.translucent[k]
		table[i] = {entry.medium - 1, entry.instance}
	}
	return
}
