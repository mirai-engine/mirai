package mirai_render

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:time"
import "mirai:rhi"
import "mirai:render/abi"
import "mirai:std/base"

// Binding slots.
SLOT_FRAME            :: abi.SLOT_FRAME
SLOT_PARAMS           :: abi.SLOT_PARAMS
SLOT_LINEAR_SAMPLER   :: abi.SLOT_LINEAR_SAMPLER
SLOT_POINT_SAMPLER    :: abi.SLOT_POINT_SAMPLER
SLOT_INSTANCES        :: abi.SLOT_INSTANCES
SLOT_MESHES           :: abi.SLOT_MESHES
SLOT_VERTICES         :: abi.SLOT_VERTICES
SLOT_VALUES           :: abi.SLOT_VALUES
SLOT_MATERIALS        :: abi.SLOT_MATERIALS
SLOT_LIGHTS           :: abi.SLOT_LIGHTS
SLOT_CHAINS           :: abi.SLOT_CHAINS
SLOT_LEVELS           :: abi.SLOT_LEVELS
SLOT_INDICES          :: abi.SLOT_INDICES
SLOT_COPIES           :: abi.SLOT_COPIES
SLOT_MATERIAL_SAMPLER :: abi.SLOT_MATERIAL_SAMPLER
SLOT_PASS0            :: abi.SLOT_PASS0
SLOT_PASS1            :: abi.SLOT_PASS1
SLOT_PASS2            :: abi.SLOT_PASS2
SLOT_PASS3            :: abi.SLOT_PASS3
SLOT_PASS4            :: abi.SLOT_PASS4
SLOT_PASS5            :: abi.SLOT_PASS5
SLOT_PASS6            :: abi.SLOT_PASS6
SLOT_PASS7            :: abi.SLOT_PASS7
SLOT_PASS8            :: abi.SLOT_PASS8
SLOT_PASS9            :: abi.SLOT_PASS9
SLOT_EXTRA            :: abi.SLOT_EXTRA
SLOT_VIEWS            :: abi.SLOT_VIEWS
SLOT_VISIBILITY       :: abi.SLOT_VISIBILITY
SLOT_AERIAL           :: abi.SLOT_AERIAL
// Of the draw of a Surface program by the resolve: the program, and whether it takes its detail.
SLOT_DRAW             :: abi.SLOT_DRAW

// What the passes of a view record with: the frame, the view with its
// targets, and what several of them decide by.
Pass :: struct {
	r:         ^Renderer,
	cmd:       ^rhi.Command_List,
	view:      ^View_State,
	t:         ^Targets,
	camera:    Camera,
	constants: rhi.Transient, // the Gpu_Frame of the view, with what the extensions add to it
	frame:     Gpu_Frame,
	slot:      int,  // of the frame in flight
	current, previous: int, // of each pair of history targets, the one this frame writes and the one it reads
	first:     bool, // the first view the frame records: what runs once a frame goes with it
	index:     int,  // of the views of the window, in the order of Frame_Desc.views
	plan:      ^Render_Plan, // of the pipeline the view is drawn with
	texture:   bool, // drawn into a texture: nothing of the window goes over it
	offscreen: bool, // a frame no window shows
	inspection: View_Inspection,
	wide:      View_Wide, // of a view into a texture: its image is kept wide too
	view_matrix, unjittered: Mat4,
	jitter:    Vec2,
	jitter_phases: u32, // of the sequence the jitter of the view follows; 0: none
	pyramid_previous: bool, // the depth pyramid of the frame before holds what the view drew then (pass_depth_pyramid)
	pyramid:          bool, // that of this frame holds what the view drew of the opaque scene
	draw:           bool, // there is something of the scene to draw
	only:           u32,  // the instance it draws alone, plus one; 0: every one
	decals:         bool, // the scene has decals or an extension asks for the Decal stage: the view draws them and its resolve applies them (decals.odin)
	decal_emission: bool, // and one of them emits: the view has the emission target
	decal_filter:   bool, // and one of them multiplies: the view has the filter target
	blend:   bool,       // the view runs the Blend stage of extensions
	blended: bool,       // a pass of it drew in reactive: TAA reads the coverage drawn
	glass:   Glass_Side, // of the Lit or Blend stage being recorded
	distorted: bool,        // the Blend stage of this side drew into the distortion target (pass_distortion_begin)
	distortion_drawn: bool, // and that of some side of this frame
	shown: rhi.Texture, // the image so far: the Display or the Taa a pass last wrote, which the Output stage finishes
	nested:       [NESTED_VIEW_CAPACITY]Nested_View,
	nested_count: int,
}

@(private)
or_dummy :: proc(r: ^Renderer, b: rhi.Buffer) -> rhi.Buffer {return b if b != 0 else r.dummy_buffer}

@(private)
texture_or_dummy :: proc(r: ^Renderer, t: rhi.Texture) -> rhi.Texture {return t if t != 0 else r.dummy_texture}

// Binds the tables of the scene and the constants of the view. Public for
// the pass of an extension that bound other constants.
bind_scene_table :: proc(p: ^Pass) {
	r, cmd, t := p.r, p.cmd, p.t
	s := &r.scene
	rhi.cmd_bind_transient(cmd, SLOT_FRAME, p.constants)
	rhi.cmd_bind_sampler(cmd, SLOT_LINEAR_SAMPLER, r.linear_sampler)
	rhi.cmd_bind_sampler(cmd, SLOT_POINT_SAMPLER, r.point_sampler)
	rhi.cmd_bind_sampler(cmd, SLOT_MATERIAL_SAMPLER, r.material_sampler)
	rhi.cmd_bind_buffer(cmd, SLOT_INSTANCES, or_dummy(r, s.instance_buffer))
	rhi.cmd_bind_buffer(cmd, SLOT_MESHES, or_dummy(r, s.mesh_rows.buffer))
	rhi.cmd_bind_buffer(cmd, SLOT_VERTICES, or_dummy(r, s.geometry.words.buffer))
	rhi.cmd_bind_buffer(cmd, SLOT_INDICES, or_dummy(r, s.geometry.indices.buffer))
	rhi.cmd_bind_buffer(cmd, SLOT_CHAINS, or_dummy(r, s.geometry.chains.buffer))
	rhi.cmd_bind_buffer(cmd, SLOT_LEVELS, or_dummy(r, s.geometry.levels.buffer))
	rhi.cmd_bind_buffer(cmd, SLOT_VALUES, or_dummy(r, s.values.buffer))
	rhi.cmd_bind_buffer(cmd, SLOT_MATERIALS, or_dummy(r, s.material_buffer))
	rhi.cmd_bind_buffer(cmd, SLOT_LIGHTS, or_dummy(r, s.light_buffer))
	rhi.cmd_bind_buffer(cmd, SLOT_COPIES, or_dummy(r, s.cull.copies))
	rhi.cmd_bind_texture(cmd, SLOT_VISIBILITY, t.visibility if t.visibility != 0 else r.dummy_visibility)
	rhi.cmd_bind_texture(cmd, SLOT_EXTRA, t.extra if t.extra != 0 else r.dummy_uint)
	rhi.cmd_bind_texture(cmd, SLOT_VIEWS, t.views if t.views != 0 else r.dummy_views)
	// Without an atmosphere no pass reads the aerial perspective: any volume stands for it.
	rhi.cmd_bind_texture(cmd, SLOT_AERIAL, t.aerial if t.aerial != 0 else r.dummy_volume)
}

@(private)
set_params :: proc(cmd: ^rhi.Command_List, params: ^$T) {
	rhi.cmd_set_constants(cmd, SLOT_PARAMS, params, size_of(T))
}

@(private)
groups :: proc "contextless" (size, group: u32) -> u32 {return (size + group - 1) / group}

// What the GPU counted and took in the frame of a slot.
@(private)
read_stats :: proc(r: ^Renderer, slot: int) {
	cull_read(r, slot)
	r.stats.timings, _, _ = rhi.frame_timings(r.device)
	r.stats.commands = rhi.frame_commands(r.device)
	total: f32
	for t in r.stats.timings {total += t.ms}
	r.stats.gpu_ms = total
}

// A finished image of the window into a target the size of the frame.
@(private)
present_blit :: proc(r: ^Renderer, cmd: ^rhi.Command_List, target: rhi.Texture, format: rhi.Format, source: rhi.Texture) {
	if !ensure_blit_pipeline(r, format) {return}
	present := rhi.Render_Pass_Desc{color_count = 1, name = "present"}
	present.colors[0] = {texture = target, load = .Dont_Care, store = .Store}
	rhi.cmd_begin_render_pass(cmd, &present)
	Blit_Params :: struct {decode_srgb, pad0, pad1, pad2: u32}
	blit := Blit_Params{decode_srgb = 1 if format == .BGRA8_Srgb || format == .RGBA8_Srgb else 0}
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Blit])
	set_params(cmd, &blit)
	rhi.cmd_bind_texture(cmd, SLOT_PASS0, source)
	rhi.cmd_draw(cmd, 3)
	rhi.cmd_end_render_pass(cmd)
}

// Records and submits one frame. Must be called outside any immediate
// transaction. Returns false when the frame was skipped (minimized window,
// swapchain recreation) or failed; r.error says which.
renderer_frame :: proc(r:^Renderer,frame:Frame_Desc) -> bool {
    // A renderer of UI alone has no pipelines of the scene to draw one with.
    if r.ui_only && !frame.ui_only {
        covered:=frame
        covered.ui_only=true
        return renderer_frame(r,covered)
    }
    d:=r.device
    r.error=""
    r.pipeline_waiting=""
    started:=time.tick_now()
    zone:=render_zone_begin(r,"uploads arrived")
    texture_uploads_install(r)
    base.profile_end(zone)
    zone=render_zone_begin(r,"programs")
    pipelines_install(r)
    if r.scene.programs_arrived {programs_ask(r)}
    base.profile_end(zone)
    // What the extensions asked of this frame lasts for it alone.
    defer {
        r.pass_count=0;r.main_pipeline=0;r.decal_emission_asked=false;r.eye_taken={};r.dynamic_lights.asked=0
        r.antialiasing_offered=r.antialiasing
        r.antialiasing_offered_count=r.antialiasing_count
        r.antialiasing_count=0
    }
    r.previous_time,r.time=r.time,frame.time
    // After another world the time may jump by what loading it took: the
    // frame keeps the pace of the one before.
    if !r.world_switched {r.delta_time=max(r.time-r.previous_time,0)}
    r.world_switched=false
    r.frame_eye=frame.camera.position
    // The origin follows the eye of the first view of the window; what the
    // frame places comes relative to it. Every view projects from its own eye.
    if !frame.offscreen && !frame.ui_only {
        eye:=frame.camera.position
        for view in frame.views {if view.texture==0 && !view.disabled {eye=view.camera.position;break}}
        renderer_origin_follow(r,eye)
    }
    zone=render_zone_begin(r,"poses")
    frame,framed:=origin_frame(r,frame)
    if framed {
        views:[VIEW_CAPACITY+TEXTURE_VIEW_CAPACITY+1]Detail_View
        poses_levels(r,frame_detail_views(r,frame,views[:]))
        displaced_prepare(r)
        skins_bounds(r)
    }
    base.profile_end(zone)
    if !framed {return false}
    zone=render_zone_begin(r,"batches")
    batches_build(r)
    base.profile_end(zone)
    zone=render_zone_begin(r,"scene capacity")
    scene_lights_settle(r)
    settled:=ensure_scene_capacity(r)
    base.profile_end(zone)
    if !settled {return false}
    zone=render_zone_begin(r,"views prepared")
    // A frame no window shows that draws only into textures leaves the views
    // of the window as they are: it records those alone.
    alone:=frame.offscreen && len(frame.views)>0
    for view in frame.views {if view.texture==0 {alone=false}}
    prepared_ok:=(r.main.targets.ldr!=0 || create_targets(r,&r.main,r.window_width,r.window_height,window_render_scale(r,f32(r.window_height)),true)) &&
                 prepare_views(r,frame.views,alone) && (r.view_count>0 || alone || frame.ui_only || scene_targets(r,&r.main)) &&
                 (frame.ui_only || air_tables_ensure(r))
    if prepared_ok {ground_prepare(r)}
    if prepared_ok && !frame.ui_only {sky_bakes_ensure(r)}
    if prepared_ok && r.view_count>0 {main_scene_release(r)}
    // A window whose pipeline generates frames shows them through the presenter of the device.
    if prepared_ok && !frame.offscreen {
        _,main_plan:=view_plan(r,0,true)
        rhi.swapchain_set_paced(d,main_plan.generates)
    }
    base.profile_end(zone)
    if !prepared_ok {return false}
    prepared:=time.tick_now()
    zone=render_zone_begin(r,"gpu slot")
    cmd,began:=rhi.frame_begin(d,!frame.offscreen)
    base.profile_end(zone)
    if !began {
        gpu_submission_keep(r,false)
        set_error(r,"the device gave no frame to draw: %s",rhi.device_error(d)!=""?rhi.device_error(d):"the window is being resized or its image is not ready")
        return false
    }
    begun:=time.tick_now()
    slot:=int(rhi.frame_number(d)%rhi.MAX_FRAMES_IN_FLIGHT)
    zone=render_zone_begin(r,"readbacks")
    read_stats(r,slot)
    gpu_submission_keep(r,true)
    geometry_update(r,slot,r.delta_time)
    textures_feedback_read(r,slot)
    extension_counters_begin(r,cmd,slot)
    r.scene.cull.shown[slot]=-1
    depth_probes_begin(r,cmd,slot,frame.probes)
    extension_readbacks_take(r,slot)
    r.stats.counters=r.counters.counters[:r.counters.count]
    r.stats.ui_vertices_dropped,r.stats.debug_vertices_dropped=0,0
    r.stats.ui_shapes_dropped,r.stats.ui_layers_dropped=0,0
    r.ui_shape_written,r.ui_shape_cache_count,r.ui_vertex_cache_count=0,0,0
    ui_written:=0
    s:=&r.scene
    base.profile_end(zone)
    zone=render_zone_begin(r,"uploads")
    texture_uploads_record(r,cmd)
    texture_writes_record(r,cmd,frame.texture_writes)
    recorded_ok:=font_record(r,cmd,slot) && ground_table_record(r,cmd)
    base.profile_end(zone)
    zone=render_zone_begin(r,"scene tables")
    recorded_ok=recorded_ok && upload_scene(r,cmd) && viewmodels_place(r,cmd,frame)
    base.profile_end(zone)
    zone=render_zone_begin(r,"cull tables")
    recorded_ok=recorded_ok && cull_prepare(r,cmd) && entries_settle(r,cmd) && (frame.ui_only || air_frame(r,cmd) && sky_bakes_record(r,cmd))
    recorded_ok=recorded_ok && textures_feedback_begin(r,cmd,frame)
    base.profile_end(zone)
    histories_rescale(r,cmd)
    if recorded_ok {
        zone=render_zone_begin(r,"ui textures")
        ui_textures_record(r,cmd,slot,&ui_written,frame.ui_textures)
        base.profile_end(zone)
    }
    if recorded_ok && !frame.ui_only {
        zone=render_zone_begin(r,"extensions")
        geometry:=Pass{r=r,cmd=cmd,slot=slot}
        stage_run(&geometry,.Geometry)
        base.profile_end(zone)
        poses_settle(r)
    }
    if recorded_ok && !frame.ui_only {recorded_ok=ground_bake(r,cmd,slot)}
    // The views drawn into a texture come first: those of the window may show
    // them. What runs once a frame goes with the first view of the window, or
    // with the first one of a frame alone.
    first:=alone
    for view in frame.views {
        if view.texture==0 || view.disabled || !recorded_ok || frame.ui_only {continue}
        state:=texture_view_find(r,view.texture)
        if state==nil {continue}
        recorded_ok=record_view(r,cmd,state,view,{debug=frame.debug if first else nil,offscreen=frame.offscreen},slot,&ui_written,first)
        first=false
        if recorded_ok {texture_view_show(r,cmd,state,slot,view.readback)}
    }
    first=true
    generated:=false
    r.main.generated=false
    for &view in r.views {view.generated=false}
    if recorded_ok && !alone && frame.ui_only {
        zone=render_zone_begin(r,"compose")
        // What covers the scene may show images of previews: they are drawn without it.
        if r.preview_count>0 {
            rhi.cmd_timestamp(cmd,"previews")
            previews_pass(r,cmd,slot)
        }
        compose_views(r,cmd,{ui=frame.ui},slot,&ui_written)
        base.profile_end(zone)
    } else if recorded_ok && !alone && r.view_count==0 {
        single:=Frame_View{camera=frame.camera,camera_cut=frame.camera_cut,carried=frame.carried,inspection=frame.inspection}
        for view in frame.views {
            if view.texture==0 {single.camera,single.camera_cut,single.carried,single.pipeline,single.inspection=view.camera,view.camera_cut,view.carried,view.pipeline,view.inspection;break}
        }
        recorded_ok=record_view(r,cmd,&r.main,single,frame,slot,&ui_written,first)
        generated=recorded_ok && r.main.generated
    } else if recorded_ok && !alone {
        index:=0
        for view in frame.views {
            if view.texture!=0 {continue}
            state:=&r.views[index]
            index+=1
            if view.disabled {state.has_previous=false;continue}
            ok:=record_view(r,cmd,state,view,{panels=frame.panels,debug=frame.debug,effect_views=frame.effect_views,offscreen=frame.offscreen},slot,&ui_written,first,index-1)
            first=false
            recorded_ok &&=ok
            if !ok {break}
        }
        zone=render_zone_begin(r,"compose")
        if recorded_ok {compose_views(r,cmd,frame,slot,&ui_written)}
        for &view in r.views[:r.view_count] {generated||=view.generated}
        if recorded_ok && generated {
            recorded_ok=ensure_generated_target(r,&r.main.targets)
            if recorded_ok {compose_views(r,cmd,frame,slot,&ui_written,true)}
        }
        base.profile_end(zone)
    }
	// ---------------------------------------------------------- present
	zone = render_zone_begin(r, "present")
	if swap := rhi.swapchain_texture(d); recorded_ok && swap != 0 {present_blit(r, cmd, swap, rhi.swapchain_format(d), r.main.targets.ldr)}
	shown_generated := false
	if before := rhi.swapchain_generated_texture(d); recorded_ok && generated && before != 0 {
		present_blit(r, cmd, before, rhi.swapchain_format(d), r.main.targets.generated)
		shown_generated = true
	}
	r.stats.generated = shown_generated
	// The image another process shows, left ready for it to sample.
	if recorded_ok && frame.output != 0 {
		present_blit(r, cmd, frame.output, rhi.texture_desc(d, frame.output).format, r.main.targets.ldr)
		rhi.cmd_barrier_texture(cmd, frame.output, .Shader_Read)
	}
    if recorded_ok {
        cull_end(r,cmd,slot)
        geometry_record_end(r,cmd,slot)
        textures_feedback_end(r,cmd,slot)
        extension_counters_end(r,cmd,slot)
        depth_probes_end(r,cmd,slot)
    }
	base.profile_end(zone)
	rhi.cmd_timestamp(cmd, "end")
	recorded := time.tick_now()
	zone = render_zone_begin(r, "submit")
	ok := rhi.frame_end(d, cmd, shown_generated)
	base.profile_end(zone)
	ended := time.tick_now()
	r.stats.cpu_prepare_ms = f32(time.duration_milliseconds(time.tick_diff(started, prepared)))
	r.stats.cpu_begin_ms = f32(time.duration_milliseconds(time.tick_diff(prepared, begun)))
	r.stats.cpu_record_ms = f32(time.duration_milliseconds(time.tick_diff(begun, recorded)))
	r.stats.cpu_end_ms = f32(time.duration_milliseconds(time.tick_diff(recorded, ended)))

	r.frame += 1
	texture_views_count(r)
	update_stats(r)
	if !ok {set_error(r, "the frame was not submitted: %s", rhi.device_error(d))}
	if ok && recorded_ok && renderer_pipelines_pending(r) > 0 {r.pipeline_thread.late_frames += 1}
	return ok && recorded_ok
}

// Where the views of a frame choose the detail of what they draw from.
@(private)
frame_detail_views :: proc(r: ^Renderer, frame: Frame_Desc, views: []Detail_View) -> []Detail_View {
	detail_view :: proc(r: ^Renderer, camera: Camera, width, height: u32) -> Detail_View {
		low, high := scene_box(r)
		aspect := f32(max(width, 1)) / f32(max(height, 1))
		_, proj, _ := camera_matrices(camera, aspect, camera_reach(camera, low, high))
		pixel := 2 / (abs(proj[1, 1]) * f32(max(height, 1)))
		return {camera.position, max(camera.near, 0.001), {pixel * proj[3, 3], -pixel * proj[3, 2]}}
	}
	if frame.ui_only {return nil}
	count := 0
	rendered, _ := renderer_window_views(r)
	if len(frame.views) == 0 {
		views[0] = detail_view(r, frame.detail.camera if frame.detail.on else frame.camera, rendered.x, rendered.y)
		return views[:1]
	}
	for view in frame.views {
		if view.disabled || count == len(views) {continue}
		width, height := u32(max(view.rect.z, 1)), u32(max(view.rect.w, 1))
		if view.texture == 0 {
			scale := window_render_scale(r, f32(r.views_span.y if r.views_span.y > 0 else r.window_height))
			width, height = render_extent(width, scale), render_extent(height, scale)
		}
		camera := frame.detail.camera if frame.detail.on && view.texture == 0 else view.camera
		views[count] = detail_view(r, camera, width, height)
		count += 1
	}
	return views[:count]
}

// What the histories of the views hold of light, in the units of a new light
// scale (Renderer.light_rescale): a change of units, not of light, keeps every
// history.
@(private)
histories_rescale :: proc(r: ^Renderer, cmd: ^rhi.Command_List) {
	if r.light_rescale <= 0 {return}
	Params :: struct {scale: f32, pad: [3]f32}
	params := Params{scale = r.light_rescale}
	r.light_rescale = 0
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.History_Scale])
	set_params(cmd, &params)
	for view in views_all(r) {
		for texture in view.targets.taa {
			if texture == 0 {continue}
			desc := rhi.texture_desc(r.device, texture)
			rhi.cmd_bind_texture(cmd, SLOT_PASS0, texture)
			rhi.cmd_dispatch(cmd, groups(desc.width, 8), groups(desc.height, 8))
		}
	}
}

// One view of the frame, from its G-buffer to its image in t.ldr. frame: what
// is drawn over the image of a view of the window.
@(private)
record_view :: proc(r:^Renderer,cmd:^rhi.Command_List,state:^View_State,view:Frame_View,frame:Frame_Desc,slot:int,ui_written:^int,first:bool,index:=0) -> bool {
    render_zone(r,"view")
    if view.camera_cut || !state.has_previous {view_camera_cut(state)}
    // A camera carried with what it sees keeps its histories: its last frame
    // is taken as seen from where the camera would have been.
    if view.carried!={} && state.has_previous {
        back:=linalg.inverse(view.carried)
        state.prev_view_proj=state.prev_view_proj*matrix_from_eye(back)
        state.prev_eye=point_carried(view.carried,state.prev_eye)
        state.prev_depth_plane=plane_carried(state.prev_depth_plane,back)
    }
    zone:=render_zone_begin(r,"view plan")
    handle,plan:=view_plan(r,view.pipeline,view.texture==0)
    planned:=view_pipeline_prepare(r,state,handle,plan)
    base.profile_end(zone)
    if !planned {return false}
    // The passes after the Output stage generate the image shown before this
    // one, for a view of a window whose device presents it; with a history, it
    // is shown. Without a window nobody would see it: they do not run.
    generate:=plan.generates && view.texture==0 && !frame.offscreen && rhi.swapchain_generated_texture(r.device)!=0
    shown:=generate && state.has_previous && !state.resources_made
    if generate && !ensure_generated_target(r,&state.targets) {return false}
    extension_textures_release(r,state)
    p:=Pass{r=r,cmd=cmd,view=state,t=&state.targets,camera=view.camera,slot=slot,first=first,index=index,plan=plan,texture=view.texture!=0,offscreen=frame.offscreen,inspection=view.inspection,wide=view.texture!=0?view.wide:.None}
    p.current=int(state.frames%2)
    p.previous=1-p.current
    zone=render_zone_begin(r,"view constants")
    begun:=view_begin(&p)
    base.profile_end(zone)
    if !begun {return false}
    output:=false
    stages:=STAGE_ZONES
    for index in plan.order[:plan.order_count] {
        pass:=&plan.passes[index]
        ok:=true
        render_zone(r,stages[pass.stage])
        switch pass.stage {
        case .Custom:      if !output || generate {custom_pass_record(&p,pass)}
        case .Geometry:    ok=pass_geometry(&p)
        case .Nested:      ok=pass_nested(&p)
        case .Shade:       pass_shade(&p)
        case .Lit:         if r.pass_count>0 && !view_inspected(p.inspection) {stage_run(&p,.Lit)}
        case .Transparency: pass_transparent(&p)
        case .Resolve:     pass_taa(&p)
        case .Output:      ok=pass_output(&p,frame,ui_written,!generate);output=true
        }
        if !ok {return false}
    }
    if generate {overlays_pass(&p,frame,ui_written,shown)}
    state.generated=shown
    state.prev_view_proj=p.unjittered
    state.prev_eye=p.camera.position
    state.prev_jitter=p.jitter
    state.prev_depth_plane=p.frame.depth_plane
    state.has_previous=true
    state.resources_frames+=1
    state.frames+=1
    state.turn+=1
    state.last_frame=r.frame
    return true
}

// The sun, the sky and the background of a frame in render units: scale per
// nit. disc: the angular radius of the disc of a sun that shows one. Under
// the air of an atmosphere, the sun is as bright above it as it has to be to
// give its illuminance on the ground when it stands overhead.
@(private)
frame_sun_sky :: proc(f: ^Gpu_Frame, sun: Sun_Desc, environment: Environment, scale, disc: f32, air, shadows: bool) {
	if sun.enabled {
		light := sun.color * (sun.illuminance / math.PI * scale)
		if air && environment.sky_atmosphere {light *= air_overhead(environment.air)}
		f.sun_direction = {sun.direction.x, sun.direction.y, sun.direction.z, 1 if shadows else SUN_UNSHADOWED}
		f.sun_color = {light.x, light.y, light.z, disc if sun.disc else 0}
		f.sun_shares = {sun.indirect, sun.scattering, 0, 0}
	}
	sky := environment.sky * scale
	f.sky_color = {sky.x, sky.y, sky.z, scale}
	background := environment.background * scale
	f.background = {background.x, background.y, background.z, 1 if environment.use_background else 0}
}

// A look of the sky as the frame names it: an atmosphere (y 1) once its
// tables are built, or an image, its slot in the texture table, its last
// level and 1, or zero for a gradient.
@(private)
sky_map :: proc(r: ^Renderer, texture: Texture_Handle, atmosphere: bool) -> Vec4 {
	if atmosphere && r.air.built {return {0, 1, 0, 0}}
	index := int(texture) - 1
	if index < 0 || index >= r.textures.count || r.textures.textures[index] == 0 {return {}}
	size := r.textures.sizes[index]
	return {f32(texture_entry(index)), 0, math.floor(math.log2(f32(max(size[0], size[1], 1)))), 1}
}

// The constants of the view and what it decides for all its passes.
@(private)
view_begin :: proc(p: ^Pass) -> bool {
	// A camera that draws a viewmodel sees as near as its parts are drawn.
	if viewmodel_fov(p.r, p.camera) > 0 {p.camera.near = min(p.camera.near, VIEWMODEL_NEAR)}
	r, cmd, t, camera := p.r, p.cmd, p.t, p.camera
	d := r.device
	s := &r.scene
	settings := &r.settings

	// The matrices of the view take a point from its eye (frame.camera_position,
	// view_clip of scene.slang): far from the origin a point near the eye keeps
	// what f32 holds of it, and the image does not shake.
	low, high := scene_box(r)
	reach := camera_reach(camera, low, high)
	view, proj, forward := camera_matrices(camera, f32(t.width) / f32(t.height), reach)
	view = matrix_from_eye(view)
	unjittered := proj * view
	phases := u32(0)
	switch p.plan.jitter {
	case .Resolve: if settings.taa && .Resolve in p.plan.stages {phases = TAA_JITTER_PHASES}
	case .None:
	case .Upscale: phases = upscale_jitter_phases(t.width, t.output_width)
	}
	jitter := taa_jitter(p.view.turn, phases) if phases > 0 else Vec2{}
	p.jitter_phases = phases
	// Sub-pixel offset applied in NDC (pixel y grows downwards, NDC y upwards).
	shift := Mat4(1)
	shift[0, 3] = 2 * jitter.x / f32(t.width)
	shift[1, 3] = -2 * jitter.y / f32(t.height)
	view_proj := shift * unjittered
	p.view_matrix, p.unjittered, p.jitter = view, unjittered, jitter
	f := Gpu_Frame{
		view = view, proj = proj, view_proj = view_proj, inv_view_proj = linalg.inverse(view_proj),
		view_proj_unjittered = unjittered,
		jitter = {jitter.x, jitter.y, p.view.prev_jitter.x, p.view.prev_jitter.y},
		camera_position = {camera.position.x, camera.position.y, camera.position.z, max(camera.near, 0.001)},
		camera_forward = {forward.x, forward.y, forward.z, reach},
		frustum = frustum_from_eye(unjittered, camera.position),
		resolution = {f32(t.width), f32(t.height)},
		inv_resolution = {1 / f32(t.width), 1 / f32(t.height)},
		time={r.time,r.previous_time,r.delta_time,0},
		frame_index = u32(p.view.turn),
		dynamic_lights = dynamic_lights_of(r),
		instance_count = u32(len(s.instances)),
		cut = {settings.geometry_detail, settings.object_size if settings.geometry_detail > 0 else 0, settings.wind_distance, 0},
		batches = {s.batch.slots, s.batch.groups.first, u32(len(s.batch.drawn)), 0},
		debug_view = DEBUG_VIEW_EXTENSION if p.inspection.mode == .None && p.inspection.record != nil else u32(p.inspection.mode),
		indirect = s.indirect,
		exposure = view_exposure(p),
		// Rendering below the output resolution samples the mips the output would use.
		texturing = {clamp(math.log2(f32(t.width) / f32(t.output_width)), -2, 0), 0, 0, 0},
	}
	frame_view_constants(&f, camera, view, shift * proj, proj, forward, f32(t.height))
	if viewmodel_shown(p) {f.own |= abi.FRAME_OWN_VIEWMODEL}
	// The detail is that of the views of the window, also those of a frame that captures it.
	if detail := r.frame_detail; detail.on && (!p.texture || p.offscreen) {
		_, chosen, _ := camera_matrices(detail.camera, f32(t.width) / f32(t.height), camera_reach(detail.camera, low, high))
		pixel := 2 / (abs(chosen[1, 1]) * f32(t.height))
		eye := detail.camera.position
		f.detail_eye = {eye.x, eye.y, eye.z, max(detail.camera.near, 0.001)}
		f.detail_footprint = {pixel * chosen[3, 3], -pixel * chosen[3, 2], 0, 0}
	}
	f.origin = origin_cells(r.origin)
	f.ground, f.ground_table = ground_frame(r)
	if !p.view.has_previous {p.view.prev_view_proj, p.view.prev_depth_plane, p.view.prev_eye = unjittered, f.depth_plane, camera.position}
	f.prev_view_proj, f.prev_depth_plane = p.view.prev_view_proj, p.view.prev_depth_plane
	f.prev_eye = {p.view.prev_eye.x, p.view.prev_eye.y, p.view.prev_eye.z, 0}
	// The clip plane of the view in place of the near one: what is all behind it is not drawn.
	if camera.clip_plane != {} {
		length := linalg.length(camera.clip_plane.xyz)
		if length > 1e-8 {f.frustum[5] = camera.clip_plane / length}
	}
	p.draw = len(s.items.rows) > 0 && s.items.buffer != 0 && s.geometry.indices.buffer != 0 && s.geometry.wanted_buffer != 0
	// Modes of inspection show the opaque scene alone.
	p.blend = .Transparency in p.plan.stages && !view_inspected(p.inspection) && stage_asked(r, .Blend)
	scale := s.light_scale if s.light_scale > 0 else 1
	frame_sun_sky(&f, s.sun, s.environment, scale, max(settings.sun_radius, SUN_RADIUS), r.air.built, !s.sun.shadowless)
	f.sky_map = sky_map(r, sky_image_of(r, 0, s.environment.sky_texture, s.environment.sky_program), s.environment.sky_atmosphere)
	f.sky_from_map = sky_map(r, sky_image_of(r, 1, s.environment.sky_from_texture, s.environment.sky_from_program), s.environment.sky_from_atmosphere)
	if s.environment.use_background {
		f.background_map = sky_map(r, s.environment.background_texture, false)
		f.background_map.y = 0 if s.environment.background_behind else 1
	}
	air_view(p, &f)
	tint := exposure_of_camera(r, camera).tint
	f.tint = {1, 1, 1, 0} if tint == {} else {tint.x, tint.y, tint.z, 0}
	orientation := s.environment.sky_orientation
	if orientation == {} {orientation = 1}
	f.sky_orientation = {imag(orientation), jmag(orientation), kmag(orientation), real(orientation)}
	if weight := clamp(s.environment.sky_from_weight, 0, 1); weight > 0 {
		from := s.environment.sky_from * scale
		f.sky_from = {from.x, from.y, from.z, weight}
	}
	if r.has_backdrop && !p.texture {
		backdrop := r.backdrop * scale
		f.background = {backdrop.x, backdrop.y, backdrop.z, 1}
		f.background_map = {}
	}
	if s.environment.ground_grid && !p.texture {f.flags |= FRAME_FLAG_GRID}
	p.decals = (p.draw && len(s.entries.decals.sorted) > 0 || stage_asked(r, .Decal)) && renderer_feature(r, .Decals)
	p.decal_emission = p.decals && (s.entries.emission || r.decal_emission_asked)
	p.decal_filter = p.decals && s.entries.filter
	if !decal_targets(r, t, p.decals) {return false}
	p.constants = rhi.frame_alloc(d, u64(r.frame_layout.size), 256)
	if p.constants.ptr == nil {
		set_error(r, "frame constants: %s", rhi.device_error(d))
		return false
	}
	p.frame = f
	frame_constants_write(p)

	rhi.cmd_timestamp(cmd, "upload")
	frame_exposure_copy(p, p.constants)
	if t.needs_clear {
		clear_textures(cmd, t.taa[0], t.taa[1], t.taa_frames[0], t.taa_frames[1], t.reactive, r.dummy_texture, r.dummy_uint, r.dummy_visibility, r.dummy_views)
		t.needs_clear = false
	}
	bind_scene_table(p)
	if !air_aerial(p) {return false}
	// The volume the view may have made just now.
	rhi.cmd_bind_texture(cmd, SLOT_AERIAL, t.aerial if t.aerial != 0 else r.dummy_volume)
	return true
}

// The constants of the view into the memory the frame gave them.
@(private)
frame_constants_write :: proc(p: ^Pass) {
	frame_constants_fill(p.r, p.constants.ptr, &p.frame)
}

// Constants of a frame into memory of the size the shaders in use ask for:
// what an extension keeps after them starts empty, and no nested view sees
// anything.
@(private)
frame_constants_fill :: proc(r: ^Renderer, to: rawptr, frame: ^Gpu_Frame) {
	layout := &r.frame_layout
	mem.copy(to, frame, size_of(Gpu_Frame))
	if layout.size > size_of(Gpu_Frame) {mem.zero(rawptr(uintptr(to) + size_of(Gpu_Frame)), layout.size - size_of(Gpu_Frame))}
	if layout.nested {
		blocks := ([^]Gpu_Nested)(rawptr(uintptr(to) + size_of(Gpu_Frame)))[:NESTED_VIEW_CAPACITY]
		for &block in blocks {block.eye = {1e30, 1e30, 1e30, 1}}
	}
}

// Constants for the passes of a frame that belong to no view.
@(private)
frame_constants :: proc(r: ^Renderer, frame: Gpu_Frame) -> rhi.Transient {
	frame := frame
	constants := rhi.frame_alloc(r.device, u64(r.frame_layout.size), 256)
	if constants.ptr != nil {frame_constants_fill(r, constants.ptr, &frame)}
	return constants
}

// The image of the view, in t.image: its light over the emission the resolve
// left there, the sky where nothing is, or what the mode of inspection of the
// view shows in their place.
@(private)
pass_shade :: proc(p: ^Pass) {
	r, cmd, t := p.r, p.cmd, p.t
	rhi.cmd_timestamp(cmd, "shade")
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Shade])
	rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.albedo)
	rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.normal)
	rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.surface)
	rhi.cmd_bind_texture(cmd, SLOT_PASS3, t.linear_depth)
	rhi.cmd_bind_texture(cmd, SLOT_PASS4, t.motion)
	rhi.cmd_bind_texture(cmd, SLOT_PASS5, t.image)
	rhi.cmd_dispatch(cmd, groups(t.width, 8), groups(t.height, 8))
	p.shown = t.image
	if p.inspection.record != nil {stage_inspect(p)}
}

// What is drawn over the lit opaque scene: the Blend stage of extensions.
@(private)
pass_transparent :: proc(p: ^Pass) {
	distortion_targets_settle(p.r, p.t)
	if p.blend {
		stage_run(p, .Blend)
		distortion_apply(p)
	}
	p.t.distorted = p.distortion_drawn
	// Without a Blend pass the mask of the frame is zero, as a pass that replaces the Resolve stage reads it.
	if p.blended {p.t.reactive_drawn = true} else if p.t.reactive_drawn {
		clear_textures(p.cmd, p.t.reactive)
		p.t.reactive_drawn = false
	}
}

// Temporal anti-aliasing and upscaling to the size the view is shown at.
@(private)
pass_taa :: proc(p: ^Pass) {
	r, cmd, t := p.r, p.cmd, p.t
	if !r.settings.taa {
		t.taa_valid = false
		return
	}
	rhi.cmd_timestamp(cmd, "taa")
	Params :: struct {history_valid, feedback, clip_gamma, reactive: f32}
	params := Params{history_valid = 1 if t.taa_valid else 0, feedback = 0.1, clip_gamma = 1.25, reactive = 1 if p.blended else 0}
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Taa])
	set_params(cmd, &params)
	rhi.cmd_bind_texture(cmd, SLOT_PASS0, p.shown)
	rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.motion)
	rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.linear_depth)
	rhi.cmd_bind_texture(cmd, SLOT_PASS3, t.taa[p.previous])
	rhi.cmd_bind_texture(cmd, SLOT_PASS4, t.taa[p.current])
	rhi.cmd_bind_texture(cmd, SLOT_PASS5, t.reactive)
	rhi.cmd_bind_texture(cmd, SLOT_PASS6, t.taa_frames[p.previous])
	rhi.cmd_bind_texture(cmd, SLOT_PASS7, t.taa_frames[p.current])
	rhi.cmd_dispatch(cmd, groups(t.output_width, 8), groups(t.output_height, 8))
	p.shown = t.taa[p.current]
	t.taa_valid = true
}

// The image of the view in t.ldr: the effects of the stack over the last image
// a pass wrote (Pass.shown), the tonemap, the outline of the highlighted
// instances and what is drawn over the finished image (the panels of the
// scene, the debug lines and the layers of the screen, in that order).
@(private)
// overlays: false leaves t.ldr without what is drawn over it, for the passes
// that generate a frame; overlays_pass draws it after them.
pass_output :: proc(p: ^Pass, frame: Frame_Desc, ui_written: ^int, overlays := true) -> bool {
	r, cmd, t := p.r, p.cmd, p.t
	s := &r.scene
	depth_probes_record(p)
	if p.first && !p.texture {effect_views_record(p, frame.effect_views)}
	if !pass_exposure(p) {return false}
	if r.pass_count > 0 && !view_inspected(p.inspection) {stage_run(p, .Post)}
	p.shown = postprocess_passes(p, p.shown, false)
	points := Vec2{f32(t.output_width), f32(t.output_height)} / ui_scale(r)
	highlight_bounds := Vec4{1, 1, 0, 0}
	outline := highlight_drawn_in(p) && highlight_outlined(r)
	glow := max(r.highlight.width, r.outlines.width)
	if s.highlighted > 0 && !p.texture {highlight_bounds = highlight_screen_bounds(s, &p.frame, points, {f32(t.highlight_width), f32(t.highlight_height)}, glow)}
	if outline {
		rhi.cmd_timestamp(cmd, "highlight filter")
		highlight_filter_pass(p, points, highlight_bounds)
	}
	if p.first && r.preview_count > 0 && !p.texture {
		rhi.cmd_timestamp(cmd, "previews")
		previews_pass(r, cmd, p.slot)
		bind_scene_table(p)
	}
	rhi.cmd_timestamp(cmd, "tonemap ui")
	coat := texture_or_dummy(r, t.highlight_filtered)
	thumbnails := r.thumbnails if r.thumbnails != 0 else r.dummy_texture
	ldr_pass := rhi.Render_Pass_Desc{color_count = 1, name = "tonemap"}
	ldr_pass.colors[0] = {texture = t.ldr, load = .Dont_Care, store = .Store}
	rhi.cmd_begin_render_pass(cmd, &ldr_pass)
	// One premultiplied editor coat sample per drawable pixel after TAA.
	tonemap := Tonemap_Params{outline = {1 if outline else 0, glow, points.x, points.y}, bounds = highlight_bounds}
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Tonemap])
	set_params(cmd, &tonemap)
	rhi.cmd_bind_texture(cmd, SLOT_PASS0, p.shown)
	rhi.cmd_bind_texture(cmd, SLOT_PASS1, coat)
	rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.linear_depth)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS3, p.view.exposure)
	rhi.cmd_draw(cmd, 3)
	// The UI goes in the pass of the tonemap, unless effects of the stack come between them.
	open := true
	if postprocess_active(p, true) && postprocess_limit(p.inspection, true) > 0 {
		rhi.cmd_end_render_pass(cmd)
		processed := postprocess_passes(p, t.ldr, true)
		if processed != t.ldr {
			rhi.cmd_timestamp(cmd, "postprocess copy")
			pass := rhi.Render_Pass_Desc{color_count = 1, name = "postprocess copy"}
			pass.colors[0] = {texture = t.ldr, load = .Dont_Care, store = .Store}
			rhi.cmd_begin_render_pass(cmd, &pass)
			rhi.cmd_bind_pipeline(cmd, r.pipelines[.Postprocess_Copy])
			params := [4]u32{}
			set_params(cmd, &params)
			rhi.cmd_bind_texture(cmd, SLOT_PASS0, processed)
			rhi.cmd_draw(cmd, 3)
			rhi.cmd_end_render_pass(cmd)
		}
		open = overlays && (!p.texture || len(frame.debug) > 0)
		if open {
			rhi.cmd_timestamp(cmd, "ui")
			ldr_pass.colors[0].load = .Load
			ldr_pass.name = "editor UI"
			rhi.cmd_begin_render_pass(cmd, &ldr_pass)
		}
	}
	if !p.texture && overlays {overlays_draw(p, frame, ui_written, points, thumbnails)}
	if p.texture && overlays {debug_lines_pass(r, cmd, t, p.slot, frame.debug)}
	if open {rhi.cmd_end_render_pass(cmd)}
	if p.wide != .None && p.view.wide != 0 {
		// The same tonemap again into the wide image, as the view asked for it.
		rhi.cmd_timestamp(cmd, "tonemap wide")
		wide_pass := rhi.Render_Pass_Desc{color_count = 1, name = "tonemap wide"}
		wide_pass.colors[0] = {texture = p.view.wide, load = .Dont_Care, store = .Store}
		rhi.cmd_begin_render_pass(cmd, &wide_pass)
		wide := Tonemap_Params{bounds = {1, 1, 0, 0}, wide = {f32(p.wide), 0, 0, 0}}
		rhi.cmd_bind_pipeline(cmd, r.pipelines[.Tonemap_Wide])
		set_params(cmd, &wide)
		rhi.cmd_bind_texture(cmd, SLOT_PASS0, p.shown)
		rhi.cmd_bind_texture(cmd, SLOT_PASS1, coat)
		rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.linear_depth)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS3, p.view.exposure)
		rhi.cmd_draw(cmd, 3)
		rhi.cmd_end_render_pass(cmd)
	}
	return true
}

// What is drawn over the finished image of a view: the panels of the scene,
// the debug lines and the layers of the screen, in that order. In the open
// pass of the target.
@(private)
overlays_draw :: proc(p: ^Pass, frame: Frame_Desc, ui_written: ^int, points: Vec2, thumbnails: rhi.Texture) {
	world_panels_pass(p.r, p.cmd, p.t, p.slot, ui_written, frame.panels, p.view_matrix, thumbnails, p.index)
	debug_lines_pass(p.r, p.cmd, p.t, p.slot, frame.debug)
	ui_layers_pass(p.r, p.cmd, ui_surface_of(p.t), p.slot, ui_written, frame.ui, points, ui_scale(p.r), thumbnails)
}

// The overlays of a view that generated a frame, over its image and, while
// the generated one is shown, over that too: the same in both.
@(private)
overlays_pass :: proc(p: ^Pass, frame: Frame_Desc, ui_written: ^int, generated: bool) {
	r, cmd, t := p.r, p.cmd, p.t
	thumbnails := r.thumbnails if r.thumbnails != 0 else r.dummy_texture
	points := Vec2{f32(t.output_width), f32(t.output_height)} / ui_scale(r)
	for image in 0 ..< (2 if generated else 1) {
		// The passes of the UI draw into t.ldr: over the generated image, it takes its place.
		if image == 1 {t.ldr, t.generated = t.generated, t.ldr}
		rhi.cmd_timestamp(cmd, "ui" if image == 0 else "generated ui")
		pass := rhi.Render_Pass_Desc{color_count = 1, name = "editor UI" if image == 0 else "generated UI"}
		pass.colors[0] = {texture = t.ldr, load = .Load, store = .Store}
		rhi.cmd_begin_render_pass(cmd, &pass)
		overlays_draw(p, frame, ui_written, points, thumbnails)
		rhi.cmd_end_render_pass(cmd)
		if image == 1 {t.ldr, t.generated = t.generated, t.ldr}
	}
}

@(private)
update_stats :: proc(r: ^Renderer) {
	info := rhi.device_info(r.device)
	s := &r.stats
	s.frame = r.frame
	s.backend = info.backend
	s.device_name = info.name
	s.device_type = info.type
	rendered, _ := renderer_window_views(r)
	s.render_width, s.render_height = rendered.x, rendered.y
	s.instances = u32(len(r.scene.instances))
	s.meshes = u32(mesh_count(r))
	s.triangles = r.scene.triangle_total
	s.materials = u32(len(r.scene.materials))
	s.textures = u32(r.textures.count)
	s.texture_bytes = r.textures.bytes
	s.view_target_bytes = r.texture_view_bytes
	s.geometry_bytes = pool_bytes(r, &r.scene.geometry.words) + pool_bytes(r, &r.scene.geometry.indices)
	s.geometry_held = geometry_bytes(r)
	s.geometry_loading = geometry_loading(r)
	s.textures_reduced = u32(r.textures.reduced + r.textures.residency.reduced)
	s.textures_pending = u32(r.textures.residency.pending)
	s.lights = u32(len(r.scene.lights))
	s.problem = ""
	memory := ""
	device := rhi.device_stats(r.device)
	s.transient_bytes, s.transient_ring_bytes = rhi.frame_transient_bytes(r.device)
	compiled := device.pipelines_made - device.pipelines_kept
	s.pipelines_compiled, r.pipelines_compiled = u32(max(compiled - r.pipelines_compiled, 0)), compiled
	if host := device.host_memory; host > 0 {
		memory = fmt.tprintf("%d resources of GPU memory went to system memory because the device memory was full, which slows the frames: a lower resolution or texture quality frees device memory", host)
	}
	waiting := fmt.tprintf("the pass of the stage %s is skipped while its pipeline is made", r.pipeline_waiting) if r.pipeline_waiting != "" else ""
	scene: [256]u8
	size := 0
	for problem in ([]string{scene_problem(r, scene[:]), memory, r.pipeline_problem, r.program_problem, waiting}) {
		if problem == "" {continue}
		size += len(fmt.bprintf(r.problem_buffer[size:], "%s%s", "; " if size > 0 else "", problem))
	}
	s.problem = string(r.problem_buffer[:size])
}

renderer_stats :: proc(r: ^Renderer) -> ^Stats {return &r.stats}

RENDER_GPU_SUBMISSIONS :: 8   // whose timings wait between two renderer_gpu_clear
RENDER_GPU_TIMINGS :: 1024

// The GPU timings of one submission of the device, copied out of it, which
// reuses its own at the next frame, with what the GPU counted of it.
Gpu_Submission :: struct {
	frame:   u64, // the rhi.frame_number it was
	timings: []rhi.Gpu_Timing,
	counted: bool, // counts holds its own
	counts:  Frame_Counts,
}

// What the GPU counted of a frame, as Stats has it once it is read back: what
// the cull of its first view of the window found in sight and drew.
Frame_Counts :: struct {
	copies, copies_drawn, draws, triangles: u32,
}

Gpu_Submissions :: struct {
	list:         [RENDER_GPU_SUBMISSIONS]Gpu_Submission,
	count:        int,
	timings:      [RENDER_GPU_TIMINGS]rhi.Gpu_Timing,
	names:        [RENDER_GPU_TIMINGS][rhi.MAX_TIMESTAMP_NAME_BYTES]u8,
	timing_count: int,
	kept_end:     u64, // one past the rhi frame of the last submission seen
}

// The submissions whose GPU timings came back since renderer_gpu_clear, in
// the order they were submitted. A host frame may submit several (captures,
// thumbnails); whoever accounts for each one takes them every frame and
// clears them. A submission that does not fit is left out.
renderer_gpu_submissions :: proc(r: ^Renderer) -> []Gpu_Submission {return r.submissions.list[:r.submissions.count]}

renderer_gpu_clear :: proc(r: ^Renderer) {r.submissions.count, r.submissions.timing_count = 0, 0}

@(private)
gpu_submission_keep :: proc(r: ^Renderer, counted: bool) {
	timings, frame, measured := rhi.frame_timings(r.device)
	g := &r.submissions
	// A frame_begin that fails before the device collects leaves the timings of the one before.
	if !measured || frame < g.kept_end {return}
	g.kept_end = frame + 1
	if g.count >= len(g.list) || g.timing_count + len(timings) > len(g.timings) {return}
	first := g.timing_count
	for timing, i in timings {
		k := first + i
		g.timings[k] = timing
		g.timings[k].name = string(g.names[k][:copy(g.names[k][:], timing.name)])
	}
	g.timing_count += len(timings)
	s := &r.stats
	counts := Frame_Counts{s.copies, s.copies_drawn, s.draws, s.triangles_drawn}
	g.list[g.count] = {frame, g.timings[first:g.timing_count], counted, counts if counted else {}}
	g.count += 1
}

// Stats with the counters of the last frame, which it reads back by the time
// a later frame needs its slot: for whoever has just read an image of that
// frame (renderer_capture, view_texture_capture), so the GPU is idle.
renderer_stats_of_last_frame :: proc(r: ^Renderer) -> ^Stats {
	if r.frame > 0 {read_stats(r, int((rhi.frame_number(r.device) + rhi.MAX_FRAMES_IN_FLIGHT - 1) % rhi.MAX_FRAMES_IN_FLIGHT))}
	return &r.stats
}

// Reads back the last presented LDR image (RGBA8, window resolution). Blocks
// until the GPU is idle; call between frames. The caller owns the pixels.
renderer_capture :: proc(r: ^Renderer, allocator := context.allocator) -> (pixels: []u8, width, height: int, ok: bool) {
	if r.frame == 0 {
		set_error(r, "capture: no frame has been drawn")
		return nil, 0, 0, false
	}
	return targets_capture(r, &r.main.targets, allocator)
}

// Reads back the image the window showed before the last presented one, which
// frame generation drew (Stats.generated); false when the last frame drew none.
renderer_capture_generated :: proc(r: ^Renderer, allocator := context.allocator) -> (pixels: []u8, width, height: int, ok: bool) {
	if !r.stats.generated {
		set_error(r, "capture: the last frame generated no image")
		return nil, 0, 0, false
	}
	t := r.main.targets
	t.ldr = t.generated
	return targets_capture(r, &t, allocator)
}

@(private)
targets_capture :: proc(r: ^Renderer, t: ^Targets, allocator: mem.Allocator) -> (pixels: []u8, width, height: int, ok: bool) {
	if t.ldr == 0 {
		set_error(r, "capture: the view has no image yet")
		return nil, 0, 0, false
	}
	width, height = int(t.output_width), int(t.output_height)
	memory: mem.Allocator_Error
	pixels, memory = make([]u8, width * height * 4, allocator)
	if memory != nil {
		set_error(r, "capture: no memory for %dx%d pixels", width, height)
		return nil, 0, 0, false
	}
	if !rhi.texture_read(r.device, t.ldr, pixels) {
		delete(pixels, allocator)
		set_error(r, "capture: %s", rhi.device_error(r.device))
		return nil, 0, 0, false
	}
	return pixels, width, height, true
}
