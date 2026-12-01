package mirai_render

import "core:math"
import "core:math/linalg"
import "mirai:render/abi"
import "mirai:rhi"

// The light of a view (light.slang), from its G-buffer to its image: the maps of
// the sun and the sky (maps.odin) and of the local lights (local_lights.odin),
// what surrounds its eye (around.odin), what of the light around reaches each
// pixel, and the shade. Nothing of it comes from the frames before but the
// image a reflection sees and the faces of what surrounds the eye that this
// frame does not draw.

// The constants of the light of a view (Light_Frame of light.slang).
Gpu_Light_Frame :: struct {
	sun, sun_right, sun_above, sun_toward: Vec4,
	sun_levels:  [SUN_LEVELS]Vec4,
	map_atlas:   Vec4,
	sky_right, sky_above, sky_toward: [SKY_TURNS]Vec4,
	sky_reach:   Vec4,
	around_eyes: [3]Vec4,
	around:      [4]u32,
	tint_right, tint_above, tint_reach: Vec4,
	local:       [4]u32, // x rows of the local lights, y and z tiles of the view, w texels a side of their atlas
	local_off:   Vec4,
	quality:     [4]u32, // x abi.QUALITY_*, y steps of a reflected ray, z slices of the ambient occlusion, w levels of the sun
}

// The rows of the light of the sun and the Sky at the eye, and of what surrounds it (sky_light_rows of light.slang).
@(private)
SKY_LIGHT_ROWS :: 16

// What the light of a frame is drawn with, shared by its views.
@(private)
Light_State :: struct {
	sky_light:   rhi.Buffer,
	constants:   rhi.Transient, // Gpu_Light_Frame of the view being recorded
	tiles:       rhi.Buffer,    // shade_tiles.comp
	around:      Around,
}

@(private)
light_destroy :: proc(r: ^Renderer) {
	l := &r.scene.lighting
	for b in ([]rhi.Buffer{l.sky_light, l.tiles}) {if b != 0 {rhi.buffer_destroy(r.device, b)}}
	around_destroy(r, &l.around)
	l^ = {}
}

// The targets of the light of a view, at the size it is drawn at: those its
// shade reads, shared, and the copy of its image the next frame reflects.
@(private)
light_targets :: proc(r: ^Renderer, t: ^Targets) -> bool {
	half := [2]u32{groups(t.width, 2), groups(t.height, 2)}
	around := ambient_size(r, t)
	ok := true
	for &a, i in t.ambient {ok &&= target(r, nil, &a, around.x, around.y, .RGBA16_Float, {.Sampled, .Storage}, "ambient" if i == 0 else "ambient samples", shared = true)}
	ok &&= target(r, nil, &t.ambient_depth, around.x, around.y, .R32_Float, {.Sampled, .Storage}, "ambient depth", shared = true)
	if t.scene_before == 0 {
		t.scene_before = rhi.texture_create(r.device, {width = t.width, height = t.height, format = .RGBA16_Float, usage = {.Sampled, .Storage}, name = "scene before"})
		t.scene_before_depth = rhi.texture_create(r.device, {width = half.x, height = half.y, format = .R16_Float, usage = {.Sampled, .Storage}, name = "scene before depth"})
		t.scene_before_valid = false
	}
	ok &&= t.scene_before != 0 && t.scene_before_depth != 0
	if !ok {set_error(r, "targets of the light: %s", rhi.device_error(r.device))}
	return ok
}

// What the light around each pixel is drawn at.
@(private = "file")
ambient_size :: proc(r: ^Renderer, t: ^Targets) -> [2]u32 {return {t.width, t.height} if r.settings.ambient_full else {groups(t.width, 2), groups(t.height, 2)}}

// What the settings draw of the light of a view (light.slang, light_draws).
@(private = "file")
light_quality :: proc(r: ^Renderer) -> [4]u32 {
	q := &r.settings
	bits := abi.QUALITY_SOFT if q.sun_soft else 0
	bits |= abi.QUALITY_CONTACT if q.contact_shadows else 0
	bits |= abi.QUALITY_BOUNCE if q.bounce else 0
	bits |= abi.QUALITY_AROUND if q.reflections > 0 else 0
	bits |= abi.QUALITY_REFRACT if q.refraction else 0
	return {u32(bits), q.reflections if q.reflections > 1 else 0, q.ambient_slices, sun_levels(q.sun_distance)}
}

// Whether a view is lit: one that shows a mode of inspection is not, but for a part of its light.
@(private)
view_lit :: proc(p: ^Pass) -> bool {return !view_inspected(p.inspection) || p.inspection.mode >= .Sun}

// What lights the view before its shade: its constants, the light of the sky
// at its eye, the maps, what surrounds it and the light around each pixel.
@(private)
light_record :: proc(p: ^Pass) -> bool {
	r, cmd, t := p.r, p.cmd, p.t
	s := &r.scene
	l := &s.lighting
	if !light_targets(r, t) || !maps_prepare(r, cmd) {return false}
	ok, made := ensure_buffer(r, &l.sky_light, SKY_LIGHT_ROWS * size_of(Vec4), {.Storage, .Transfer_Dst}, "sky light")
	if !ok {set_error(r, "sky light: %s", rhi.device_error(r.device)); return false}
	if made {rhi.cmd_fill_buffer(cmd, l.sky_light, 0, rhi.buffer_size(r.device, l.sky_light), 0)}
	light: Gpu_Light_Frame
	sun := p.frame.sun_direction
	color := p.frame.sun_color.xyz
	shines := sun.w > 0.5 && luminance_of(color) > 0
	toward := linalg.normalize(sun.xyz) if shines else Vec3{0, 1, 0}
	light.sun = {toward.x, toward.y, toward.z, math.tan(max(r.settings.sun_radius, SUN_RADIUS))}
	light.quality = light_quality(r)
	casts := shines && sun.w < SUN_UNSHADOWED && p.draw && r.settings.sun_side > 0
	faces := maps_place(p, &light, casts)
	around_place(p, &light)
	if !upload_transient(r, cmd, faces[:], s.maps.faces) {return false}
	if !p.draw {light.sky_reach.w = 0}
	if casts && r.settings.colored_shadows {pass_tint(p, &light, toward)}
	l.constants = rhi.frame_alloc(r.device, size_of(Gpu_Light_Frame), 256)
	if l.constants.ptr == nil {set_error(r, "light constants: %s", rhi.device_error(r.device)); return false}
	(cast(^Gpu_Light_Frame)l.constants.ptr)^ = light
	if p.first || p.texture {
		rhi.cmd_timestamp(cmd, "sky light")
		rhi.cmd_bind_pipeline(cmd, r.pipelines[.Sky_Light])
		rhi.cmd_bind_buffer(cmd, SLOT_PASS0, l.sky_light)
		rhi.cmd_dispatch(cmd, 1)
	}
	p.blends = blend_depth_record(p)
	if !local_lights_record(p, &light) {return false}
	if p.draw {
		rhi.cmd_timestamp(cmd, "map cull")
		maps_cull(p)
		rhi.cmd_timestamp(cmd, "sun maps")
		map_pass(p, 0, s.maps.atlas, "sun and sky maps")
		local_lights_maps(p)
		if !around_draw(p) {return false}
		bind_scene_table(p)
	}
	light_bind(p)
	around_light(p)
	rhi.cmd_timestamp(cmd, "ambient")
	Params :: struct {size: [2]u32, full, pad: u32}
	params := Params{size = ambient_size(r, t), full = 1 if r.settings.ambient_full else 0}
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Ambient])
	set_params(cmd, &params)
	light_bind(p)
	rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.ambient[1])
	rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.ambient_depth)
	rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.linear_depth)
	rhi.cmd_bind_texture(cmd, SLOT_PASS3, t.normal)
	rhi.cmd_dispatch(cmd, groups(params.size.x, 8), groups(params.size.y, 8))
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Ambient_Blur])
	set_params(cmd, &params)
	rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.ambient[0])
	rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.ambient[1])
	rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.ambient_depth)
	rhi.cmd_dispatch(cmd, groups(params.size.x, 8), groups(params.size.y, 8))
	return true
}

// What every pass that lights a place of the view reads.
@(private)
light_bind :: proc(p: ^Pass) {
	r, cmd := p.r, p.cmd
	l := &r.scene.lighting
	rhi.cmd_bind_transient(cmd, SLOT_LIGHT, l.constants)
	rhi.cmd_bind_buffer(cmd, SLOT_SKY_LIGHT, l.sky_light)
	rhi.cmd_bind_texture(cmd, SLOT_SUN_MAPS, r.scene.maps.atlas)
	rhi.cmd_bind_texture(cmd, SLOT_SUN_TINT, texture_or_dummy(r, r.scene.blend.tint))
	rhi.cmd_bind_texture(cmd, SLOT_AROUND, texture_or_dummy(r, l.around.atlas))
	rhi.cmd_bind_texture(cmd, SLOT_AROUND_NEAR, texture_or_dummy(r, l.around.nearness))
	rhi.cmd_bind_texture(cmd, SLOT_AMBIENT, texture_or_dummy(r, p.t.ambient[0]))
	local_lights_bind(r, cmd)
}

// The light of nothing, as the passes that light read it.
@(private)
light_bind_none :: proc(p: ^Pass) {
	r, cmd := p.r, p.cmd
	constants := rhi.frame_alloc(r.device, size_of(Gpu_Light_Frame), 256)
	if constants.ptr == nil {return}
	(cast(^Gpu_Light_Frame)constants.ptr)^ = {}
	rhi.cmd_bind_transient(cmd, SLOT_LIGHT, constants)
	for slot in ([]u32{SLOT_SKY_LIGHT, SLOT_LIGHT_LISTS, SLOT_LIGHT_FACES}) {rhi.cmd_bind_buffer(cmd, slot, r.dummy_buffer)}
	for slot in ([]u32{SLOT_SUN_MAPS, SLOT_SUN_TINT, SLOT_AROUND, SLOT_AROUND_NEAR, SLOT_AMBIENT, SLOT_LIGHT_ATLAS}) {rhi.cmd_bind_texture(cmd, slot, r.dummy_texture)}
}

// The image of the view, in t.image: its light over the emission the resolve
// left there, the sky where nothing is, or what the mode of inspection of the
// view shows in their place.
@(private)
pass_shade :: proc(p: ^Pass) -> bool {
	r, cmd, t := p.r, p.cmd, p.t
	l := &r.scene.lighting
	gbuffer :: proc(p: ^Pass) {
		cmd, t := p.cmd, p.t
		rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.albedo)
		rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.normal)
		rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.surface)
		rhi.cmd_bind_texture(cmd, SLOT_PASS3, t.linear_depth)
		rhi.cmd_bind_texture(cmd, SLOT_PASS5, t.image)
	}
	p.shown = t.image
	if view_inspected(p.inspection) {t.scene_before_valid = false}
	if !view_lit(p) {
		rhi.cmd_timestamp(cmd, "shade")
		rhi.cmd_bind_pipeline(cmd, r.pipelines[.Shade_Inspect])
		gbuffer(p)
		rhi.cmd_bind_texture(cmd, SLOT_PASS4, t.motion)
		rhi.cmd_dispatch(cmd, groups(t.width, 8), groups(t.height, 8))
		if p.inspection.record != nil {stage_inspect(p)}
		return true
	}
	if !light_record(p) {return false}
	tiles := [2]u32{groups(t.width, 8), groups(t.height, 8)}
	room := tiles.x * tiles.y
	ok, _ := ensure_buffer(r, &l.tiles, (abi.SHADE_TILES_HEAD + 5 * u64(room)) * size_of(u32), {.Storage, .Indirect, .Transfer_Dst}, "shade tiles")
	if !ok {set_error(r, "shade tiles: %s", rhi.device_error(r.device)); return false}
	head: [abi.SHADE_TILES_HEAD]u32
	for list in 0 ..< len(head) / 4 {head[4 * list + 2] = 1}
	if !upload_transient(r, cmd, head[:], l.tiles) {return false}
	scatters, parts := subsurface_begin(p), view_inspected(p.inspection)
	rhi.cmd_timestamp(cmd, "shade")
	Params :: struct {columns, room, list, pad: u32}
	params := Params{columns = SHADE_COLUMNS, room = room}
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Shade_Tiles])
	set_params(cmd, &params)
	rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.linear_depth)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS1, l.tiles)
	light_bind(p)
	rhi.cmd_dispatch(cmd, tiles.x, tiles.y)
	for pipeline, list in ([5]Pipeline_Id{.Shade_Parts if parts else .Shade_Plain, .Shade, .Shade_Sky, .Shade_Scatters if scatters else .Shade, .Shade_Plain_Lights}) {
		if parts && list != 0 && list != 2 {continue} // of the parts, every tile
		params.list = u32(list)
		rhi.cmd_bind_pipeline(cmd, r.pipelines[pipeline])
		set_params(cmd, &params)
		light_bind(p)
		gbuffer(p)
		rhi.cmd_bind_texture(cmd, SLOT_PASS4, t.ambient_depth)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS6, l.tiles)
		rhi.cmd_bind_texture(cmd, SLOT_PASS7, t.scene_before if t.scene_before_valid else r.dummy_texture)
		rhi.cmd_bind_texture(cmd, SLOT_PASS8, t.scene_before_depth if t.scene_before_valid else r.dummy_texture)
		if scatters {rhi.cmd_bind_texture(cmd, SLOT_PASS9, t.subsurface[0])}
		if pipeline == .Shade_Parts {rhi.cmd_dispatch(cmd, tiles.x, tiles.y)} else {rhi.cmd_dispatch_indirect(cmd, l.tiles, u64(list * 4 * size_of(u32)))}
	}
	if scatters {pass_subsurface(p, SHADE_COLUMNS, room)}
	if p.inspection.record != nil {stage_inspect(p)}
	return true
}

@(private = "file")
SHADE_COLUMNS :: u32(256) // groups across the dispatches of the lists of the shade

// The copy of the lit image of a view before what blends over it, which what
// blends shows through and reflects, and the reflections of the next frame.
@(private)
scene_before_record :: proc(p: ^Pass) {
	r, cmd, t := p.r, p.cmd, p.t
	rhi.cmd_timestamp(cmd, "scene copy")
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Scene_Before])
	rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.image)
	rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.linear_depth)
	rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.scene_before)
	rhi.cmd_bind_texture(cmd, SLOT_PASS3, t.scene_before_depth)
	rhi.cmd_dispatch(cmd, groups(t.width, 8), groups(t.height, 8))
	t.scene_before_valid = true
}
