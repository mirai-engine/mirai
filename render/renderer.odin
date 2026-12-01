// Package render is Mirai's GPU renderer. It only talks to the GPU through
// package rhi, so it runs unchanged on Vulkan and Metal.
//
// What a frame records, in order:
//   uploads      what changed of the scene, its geometry and its textures
//   poses        skins, deformables and displaced instances
//   each view    its cull, the visibility target, the decals, the material of
//                each pixel into the G-buffer, its light, what extensions draw
//                over it, anti-aliasing, exposure, tonemap and the UI
//   present      the finished image into the swapchain
// The passes of a view are in frame.odin, cull.odin and visibility.odin.
package mirai_render

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "mirai:render/abi"
import "mirai:rhi"
import "mirai:std/base"
import "mirai:std/jobs"
import mm "mirai:std/math"

// What scales the cost of a frame with its quality.
Settings :: struct {
	resolution:             u32,  // the lines the views of the window aim for together, as a fraction of the lines they span, never above one pixel per point nor under RENDER_SCALE_MIN of one: the cost per pixel does not grow with the output; 0, native: the lines they span
	taa:                    bool, // temporal anti-aliasing / upscaling to the window resolution
	geometry_detail:        f32,  // pixels the error of a level of a mesh may span; 0: always the finest
	object_size:            f32,  // pixels across below which a copy of a mesh is gone
	geometry_memory:        u64,  // bytes of GPU memory of the levels of the meshes; 0: a share of that of the device
	wind_distance:          f32,  // metres from the eye within which what a vertex hook sways in the wind moves (Gpu_Frame.cut.z); 0: the wind moves nothing
	texture_max_size:       u32,  // larger images are loaded at the first mip level that fits
	texture_pool_megabytes: u32,  // GPU memory for textures; past it they load without their largest levels (0: no limit)
	ground_chunks:          u32,  // chunks of terrain that keep the color of their ground at once (ground.odin), up to GROUND_CHUNKS_MAX: GROUND_CHUNK_BYTES each
	sun_radius:             f32,  // angular radius of the sun, radians
	anisotropy:             u32,  // samples the material sampler spreads along the longer axis of a footprint
	// Of the light of the views (light.odin):
	sun_side:               u32,  // texels a side of a level of the maps of the sun; 0: it casts no shadow
	sun_distance:           f32,  // metres from the eye to the sides of the widest of them
	sun_soft:               bool, // its shadows have a penumbra
	contact_shadows:        bool, // the image casts those its maps leave out
	colored_shadows:        bool, // glass colors the sun
	light_atlas:            u32,  // the most texels a side of the maps of the local lights; 0: they cast no shadow
	light_pixels:           f32,  // radius in pixels from which a local light casts shadows, all of them at twice it
	ambient_slices:         u32,  // of the ambient occlusion; 0: none
	ambient_full:           bool, // it is at the resolution of the view
	sky_side:               u32,  // texels a side of the map of a direction of the sky; 0: none
	bounce:                 bool, // light comes back from what surrounds the eye and from the ground
	reflections:            u32,  // 0: of the sky; 1: of what surrounds the eye too; more: the steps of a ray over the image before
	refraction:             bool, // glass bends and spreads what shows through it
	subsurface:             bool, // light spreads under the surfaces that let it
}

// Outlines drawn after tonemapping around instances with an outline level:
// the editor's levels (Renderer.highlight) or the game's styles
// (Renderer.outlines), each indexed from 1. colors[level - 1]: rgb in display
// (sRGB) space, a = opacity. width is the glow radius in window points; 0
// draws none of the levels of the style. fill[level - 1] above 0 gives that
// level a flat coat of its color over the whole surface, at that opacity,
// instead of an outline. behind[level - 1] is what of the level shows where
// another surface is in front of it.
Highlight_Style :: struct {
	colors: [16]Vec4,
	width:  f32,
	fill:   [16]f32,
	behind: [16]f32,
}

DEFAULT_HIGHLIGHT_STYLE :: Highlight_Style{
	colors = {0={1, 0.71, 0.28, 1}, 1={1, 0.85, 0.63, 0.7}, 2={0.4, 0.88, 1, 1}, 3={0.43, 0.63, 1, 1}},
	width = 3,
	behind = {0 ..< 16 = 0.35},
}

DEFAULT_SETTINGS :: Settings{
	taa = true, geometry_detail = 3, object_size = 2, wind_distance = 60,
	texture_max_size = 2048, texture_pool_megabytes = 1024, anisotropy = 8,
	ground_chunks = 16, sun_radius = SUN_RADIUS, sun_side = 1024, sun_distance = 2048, sun_soft = true, contact_shadows = true, colored_shadows = true,
	light_atlas = 4096, light_pixels = 48, ambient_slices = 2, sky_side = 256, bounce = true, reflections = 16, refraction = true, subsurface = true,
}

// The sun as seen from the Earth: 0.27 degrees.
SUN_RADIUS :: f32(0.0047)

// Conservative budgets for software rasterizers (lavapipe, SwiftShader).
CPU_DEVICE_SETTINGS :: Settings{
	resolution = 360, taa = true, geometry_detail = 4, object_size = 3, wind_distance = 30,
	texture_max_size = 1024, texture_pool_megabytes = 256, anisotropy = 4,
	ground_chunks = 4, sun_radius = SUN_RADIUS, sun_side = 512, sun_distance = 512,
	light_atlas = 2048, light_pixels = 96, ambient_slices = 1, sky_side = 128,
}

// How a camera turns what is in front of it into an image.
Projection :: enum u8 {
	Perspective,  // fov_y
	Orthographic, // height
	Custom,       // custom
}

Camera :: struct {
	position, forward, up: Vec3, // forward: where it looks, of any length
	fov_y:                f32, // degrees
	near, far:            f32,  // far 0: none, a perspective sees to infinity (reversed depth in D32 keeps its precision) and an orthographic one to the far side of the scene
	projection:           Projection,
	height:               f32,  // Orthographic: metres the view covers from bottom to top
	shift:                Vec2, // where the center of the projection is, in halves of the view: an off-center frustum
	custom:               Mat4, // Custom: view space (x right, y up, looking down -z) to clip space, depth 1 at the nearest and 0 at the farthest, w a function of the view depth alone
	clip_plane:           Vec4, // world plane (normal, distance) nothing is drawn behind, whatever the projection; zero: none
	layers:               u32,  // it draws the instances that share a layer with these (16 of them); 0: every instance
	own:                  u8,   // 1 + the local slot whose body (INSTANCE_FLAG_OWNED) is its own; 0: none
	fade:                 f32,  // how much of its own body it leaves out: 1 all of it
	own_hidden:           u32,  // the layers of its own body it does not draw
	slot:                 u8,   // 1 + the local view it is, drawn with the effects of renderer_set_view_postprocesses; 0: those of renderer_set_postprocesses
	exposure:             Exposure,
}

Exposure_Mode :: enum u8 {
	Auto,   // meters the image (exposure.comp): the geometric mean of its luminance becomes middle gray
	Manual, // ev100
}

// How Auto comes to the exposure it meters (exposure_adapt.comp).
Exposure_Adaptation :: enum u8 {
	Time,  // exponentially: 95 % of any change in adaptation seconds when the light falls, half of that when it grows
	Speed, // adaptation seconds for each EV the light falls, a third of that for each it grows, and exponentially within 1.5 EV (Bevy)
}

// How a camera turns the luminance it sees into the scene-linear values of the
// display transform. At an exposure value EV100, a luminance of
// 2^EV100 * K / 100 nits (what a light meter of K = 12.5 calls average) gives
// middle gray, 0.18. The zero value meters the image and adapts at once.
Exposure :: struct {
	mode:            Exposure_Mode,
	ev100:           f32,    // Manual: the exposure value at ISO 100 (ev100_of)
	compensation:    f32,    // EV added to what the camera gives: +1 doubles the light of the image
	range:           [2]f32, // Auto: the lowest and highest EV100 it takes; {0, 0}: AUTO_EXPOSURE_RANGE
	adaptation:      f32,    // Auto: seconds, as adaptation_mode takes them; 0: at once
	adaptation_mode: Exposure_Adaptation,
	own:             bool,   // the camera has an exposure of its own, which replaces that of the scene (scene_set_exposure)
	tint:            [3]f32, // multiplies the image before the display; zero: none
}

// From dim interiors to snow under the sun.
AUTO_EXPOSURE_RANGE :: [2]f32{2, 16}
// The calibration of a reflected-light meter, cd/m^2 at ISO 100 and EV 0 times 100.
LIGHT_METER_K :: f32(12.5)
MIDDLE_GRAY :: abi.MIDDLE_GRAY
DYNAMIC_LIGHTS_MAX :: abi.DYNAMIC_LIGHTS_MAX
// The linear light the display shows for a card its meter takes as average,
// exposed with EXPOSURE_BIAS: the gray the brightness of scenes is calibrated to.
DISPLAY_GRAY :: f32(0.20894)
// What PBR Neutral takes from a midtone (pbr_neutral of display.slang).
DISPLAY_NEUTRAL_OFFSET :: f32(0.04)
// EV a view is exposed above what its meter or its camera gives, a bias of the
// middle gray: PBR Neutral, which shows a midtone less its offset, shows the card as DISPLAY_GRAY.
EXPOSURE_BIAS :: abi.EXPOSURE_BIAS

// The EV100 of a camera: an f-number, a shutter time in seconds and an ISO.
ev100_of :: proc "contextless" (aperture, shutter, iso: f32) -> f32 {
	return math.log2(aperture * aperture / max(shutter, 1e-9) * 100 / max(iso, 1e-9))
}

// The scene-linear value of one nit at an exposure value, with the bias of a transform.
exposure_of_ev100 :: proc "contextless" (ev100: f32, bias: f32 = EXPOSURE_BIAS) -> f32 {
	return MIDDLE_GRAY * 100 / LIGHT_METER_K * math.pow(2, bias - ev100)
}

// The manual exposure the tests that read an image take, whatever the image holds: a render
// unit becomes 2^(EXPOSURE_BIAS - 1) scene-linear units.
UNIT_EXPOSURE :: Exposure{mode = .Manual, ev100 = 1.5260688, own = true}

// UI vertex in points of the window, or of its panel (layout shared with the ui package).
Ui_Vertex :: struct {
	position: Vec3,
	color:    Vec4,
	material: u32, // 0 = plain color; 1 = font atlas; UI_MATERIAL_THUMBNAIL = asset previews; UI_MATERIAL_PREVIEW_BIT | material-table row = studio thumbnail; ui_image(texture) = an image
	uv:       Vec2,
}
UI_MATERIAL_PREVIEW_BIT :: u32(1) << 31
UI_MATERIAL_THUMBNAIL :: u32(2)

Stats :: struct {
	frame:             u64,
	backend:           rhi.Backend,
	device_name:       string,
	device_type:       rhi.Device_Type,
	render_width:      u32, // device pixels the views of the window draw the scene at together (renderer_window_views)
	render_height:     u32,
	instances:         u32,
	// Of the first view of the window two frames ago: the copies its cull
	// found in sight, those it drew, its draws and their triangles.
	copies:            u32,
	copies_drawn:      u32,
	draws:             u32,
	triangles_drawn:   u32,
	commands:          rhi.Pass_Commands, // of the frame two frames ago: draws, dispatches and pipeline binds that reached the GPU (Gpu_Timing.commands splits them by pass)
	pipelines_compiled: u32, // pipelines the device compiled since the frame before, which the pipeline store did not hold
	transient_bytes:   u64, // of the last frame: the transient memory it took from its ring (rhi.frame_alloc), of transient_ring_bytes
	transient_ring_bytes: u64,
	meshes:            u32,
	triangles:         u64,
	materials:         u32,
	textures:          u32,
	texture_bytes:     u64,
	view_target_bytes: u64, // the GPU memory of the targets of the views drawn into textures, which the pool of the textures gives up
	geometry_bytes:    u64, // the GPU buffers of the geometry
	geometry_held:     u64, // of them, the bytes of the levels there
	geometry_loading:  bool, // levels the views asked for are still on their way
	textures_reduced:  u32, // held without the largest levels the frames sample, to fit the pool
	textures_pending:  u32, // streamed, whose levels are not yet those the frames sample
	lights:            u32,
	gpu_ms:            f32, // of the last frame the GPU finished
	ev100:             f32, // the main view is exposed at, before its compensation: what its meter took, as read back, or what its camera gives
	exposure_settling: bool, // its auto exposure: nothing of its generation read back yet, or still coming to what it meters
	timings:           []rhi.Gpu_Timing,
	// Time of the calling thread in the parts of the last frame, in ms.
	cpu_prepare_ms:    f32, // geometry commit, capacities and targets
	cpu_begin_ms:      f32, // rhi.frame_begin: the wait for a frame slot and for the image
	cpu_record_ms:     f32, // uploads and the commands of every pass
	cpu_end_ms:        f32, // rhi.frame_end: submit and present
	generated:         bool, // the frame drew an image the window shows before its own (frame generation)
	ui_vertices_dropped:    u32, // of the last frame: UI vertices beyond the capacity
	ui_shapes_dropped:      u32,
	ui_layers_dropped:      u32,
	debug_vertices_dropped: u32, // of the last frame: debug line vertices beyond the capacity
	counters:               []Extension_Counter, // what the passes of extensions counted two frames ago (pass_counters)
	// What the renderer could not do in the last frame and why, and how to
	// avoid it; empty when nothing failed.
	problem:                string,
}

// The textures of the targets of a view whose contents live within its
// frame: the view writes each before it reads it, and nothing reads them once
// it is recorded. Views are recorded one after another, so those of one size
// share them (shared_target), as the resources of a pipeline that are never
// in use at once share memory; those that live within one stage of the frame
// share a heap with those of the other stages too (targets.odin). Only
// textures: targets_frame reads a group as a list.
Frame_Targets :: struct {
	depth:                   rhi.Texture,
	visibility:              rhi.Texture, // RG32 uint: the copy and the triangle nearest at each pixel (visibility.slang)
	program_depth:           rhi.Texture, // D16: the class of each pixel (program_depth.frag)
	image:                   rhi.Texture, // the light of each pixel: its emission until the shade adds the rest (shade.comp)
	albedo:                  rhi.Texture, // the G-buffer (gbuffer.slang)
	normal:                  rhi.Texture,
	surface:                 rhi.Texture,
	extra:                   rhi.Texture,
	motion:                  rhi.Texture,
	linear_depth:            rhi.Texture,
	post_hdr, post_ldr:      [2]rhi.Texture, // transient targets of the PostProcess stack (targets.odin)
	scene_copy:              rhi.Texture, // a copy of image that distortion displaces (distortion.odin); made while the view distorts
	distortion:              rhi.Texture, // RGBA16 float: how far the Blend stage displaces each pixel of image, in uv, and the depth of what displaces it by weight (pass_distortion_begin); made while the view distorts
	// Of what blends over the lit image (blend.odin), made while something of it is in view: how far its nearest surface is, the depth buffer that finds it, and the linear depth before it.
	blend_depth, blend_test, linear_depth_behind: rhi.Texture,
	subsurface:              [2]rhi.Texture, // of the pixels of a subsurface, the light to spread and that light spread across the view (subsurface.comp); made while the scene has one
	ambient:                 [2]rhi.Texture, // at half the size, what of the light around it reaches each pixel (ambient.comp), and before its blur
	ambient_depth:           rhi.Texture,
	nested_depth:            rhi.Texture, // the depth buffer of the nested views, which draw only the pixels their mask gave them
	views:                   rhi.Texture, // R8 uint: 1 + the nested view of each pixel, 0 the view itself (pass_nested_add)
	// What the decals give the surface of each pixel (decals.odin): transient targets (targets.odin).
	using decal_targets: struct {
		decal_color:             rhi.Texture,
		decal_normal:            rhi.Texture,
		decal_surface:           rhi.Texture,
		decal_emission:          rhi.Texture, // while a decal emits
		decal_filter:            rhi.Texture, // while a layer multiplies
	},
}

Targets :: struct {
	width, height:           u32, // internal 3D resolution
	output_width:            u32, // window resolution (LDR + UI)
	output_height:           u32,
	using frame:              Frame_Targets,
	taa:                     [2]rhi.Texture, // output-resolution history
	taa_frames:              [2]rhi.Texture, // the frames the history of each of its pixels holds
	taa_valid:               bool,
	hiz:                     [2]rhi.Texture, // depth pyramids: this frame / last frame
	hiz_levels:              u32,
	hiz_valid:               bool, // the previous pyramid holds last frame's depth
	transient:               int, // 1 + the heap of Renderer.transients its transient targets are in (targets.odin); 0: none
	ldr:                     rhi.Texture,
	generated:               rhi.Texture, // the image shown before ldr, while the pipeline generates frames: made with the first one
	ui_layers:               [UI_LAYER_DEPTH_CAPACITY]rhi.Texture,
	ui_blur:                 [2]rhi.Texture,
	highlight:               rhi.Texture, // editor selection mask: level and depth of highlighted surfaces
	highlight_depth:         rhi.Texture,
	highlight_filtered:      rhi.Texture, // premultiplied editor coat, window-point resolution
	highlight_width, highlight_height: u32,
	needs_clear:             bool,
	distorted:               bool, // the frame before of the view drew distortion: it keeps its targets
	scene_before:            rhi.Texture, // the lit opaque image of the frame before, with its depths, which a reflection sees (scene_before.comp); made by the first frame that is lit
	scene_before_depth:      rhi.Texture,
	scene_before_valid:      bool,
	reactive:                rhi.Texture, // the share of each pixel the Blend stage drew over: TAA keeps less of its history there
	reactive_drawn:          bool,        // reactive was drawn in since it was last cleared
	aerial:                  rhi.Texture, // the aerial perspective of an atmosphere (air.odin), made when the sky first is one
	aerial_key:              Air_Aerial_Key, // what it was computed for
}

Renderer_Desc :: struct {
	device:        ^rhi.Device,
	width, height: u32,             // drawable in device pixels
	settings:      Maybe(Settings), // the defaults of the device type when unset
	shaders:       ^Shader_Assets,  // a loaded generation, which the renderer takes; nil: the embedded one
	allocator:     runtime.Allocator, // of the scene tables; context.allocator when unset
	ui_vertex_capacity:    int, // UI vertices of a frame, screen layers and world panels together; 0: UI_VERTEX_CAPACITY
	ui_shape_capacity:     int, // 0: UI_SHAPE_CAPACITY
	ui_layer_depth:        int, // 0: UI_LAYER_DEPTH_CAPACITY; maximum 8
	debug_vertex_capacity: int, // debug line vertices of a frame; 0: DEBUG_VERTEX_CAPACITY
	jobs:                  ^jobs.Job_System, // the levels of the meshes decode in its jobs, from the thread of its owner; nil: on the calling thread
	// The pipelines of the stages of Surface programs are made on a thread of
	// the renderer, and the frames draw the materials of a program as their
	// rows until its pipelines are made (pipeline_thread.odin). False: they
	// are made in the frame that first asks for them.
	pipeline_thread:       bool,
	profile:               ^base.Profile, // the zones of the stages of a frame go to its ring jobs.OWNER while it records; nil: none
	// While the pipelines it starts with are made (from seconds to minutes when
	// the driver has none of them compiled), called on the calling thread at
	// the pace of a frame with how many are: it may draw the window with
	// renderer_startup_frame. nil: renderer_init makes them on the calling
	// thread too.
	on_pipelines:          proc(user: rawptr, made, total: int),
	on_pipelines_user:     rawptr,
	// The optional features whose pipelines, and those of the stages of
	// Surface programs for them, it does not start with: the first frame or
	// call that needs one makes them (renderer_feature). {}: every one; the
	// editor and a game leave Previews and Decals, but what a shipped game's
	// assets draw.
	later:                 Render_Features,
	// Only screen UI over black, as a window that holds no scene (a project
	// launcher): it makes the pipelines of the UI alone (pipeline_ui), has no
	// features and every frame is Frame_Desc.ui_only.
	ui_only:               bool,
}

// The optional parts of the renderer (abi.Render_Feature).
Render_Feature :: abi.Render_Feature
Render_Features :: abi.Render_Features

// What one frame draws besides the scene.
// A camera that chooses, in place of the views of the window, the detail
// they draw: the levels of the meshes and of the textures. In a frame no window shows (a capture of what it shows) it
// is that of every view. What a paused game saw keeps its detail while the eye of the
// editor looks at it from elsewhere.
Frame_Detail :: struct {
	camera: Camera,
	on:     bool,
}

Frame_Desc :: struct {
	camera: Camera,
	detail: Frame_Detail,
	camera_cut:bool,
	carried: Mat4, // as Frame_View.carried, for the camera of a frame without views
	inspection: View_Inspection, // as Frame_View.inspection, for the view of a frame without views
	time:   f32, // seconds of the world shown: what programs and the passes of extensions animate with
	views:  []Frame_View,
	ui:     []Ui_Layer,    // screen UI, drawn in order: the game's first, the editor's over it
	panels: []World_Panel, // UI placed in the scene, under the screen UI
	ui_textures:    []Ui_Texture_Draw, // world panels drawn into textures, before the views
	effect_views:   []Effect_View,     // what extensions draw into textures (the Effect stage), before the UI that shows them
	probes:         []Depth_Probe,     // pixels whose depth goes back to the CPU (renderer_depth_probes)
	texture_writes: []Texture_Write,   // rows of dynamic textures, written before every pass of the frame
	debug:  []Debug_Lines, // line and triangle batches, over the panels and under the screen UI; of a frame alone, over its first view
	// Drawn only into the image renderer_capture reads, for a world that is
	// not shown: nothing reaches the window.
	offscreen: bool,
	// With offscreen: textures stream for what this frame sees, as for the
	// views of the window, until the next frame the window shows.
	streamed: bool,
	// A texture the finished image is also copied into, the size of the
	// frame: the shared texture of a player another process shows.
	output: rhi.Texture,
	// Only the screen UI over black: what covers the scene (the editor while
	// its viewport shows the players of a game on the network) saves drawing it.
	ui_only: bool,
	// The refresh of the display the frame is shown on, Hz: the time a frame
	// paces the work that waits by; 0: 60.
	refresh_hz: f32,
}

VIEW_CAPACITY :: abi.VIEW_CAPACITY
// Views drawn into a texture that the renderer keeps targets for, counting
// every size each one is drawn at.
TEXTURE_VIEW_CAPACITY :: 16

Frame_View :: struct {
	camera:Camera,
	camera_cut:bool,
	rect:[4]i32, // where in the drawable; for a view into a texture, z and w are its size
	disabled:bool,
	texture:Texture_Handle, // of view_texture_add: the view is drawn into it, before those of the window
	pipeline:Render_Pipeline_Handle, // 0: the main pipeline of the frame for a view of the window, Full for one drawn into a texture
	carried:Mat4, // the rigid transform that carried the camera since its last frame, keeping what it sees: its histories stay. Zero: none
	inspection:View_Inspection, // what it shows instead of its lit image; changing it keeps its targets and histories
	readback:bool, // of a view into a texture: its image comes back to the CPU without waiting for the GPU (view_texture_pixels)
	wide:View_Wide, // of a view into a texture: its image is also kept at 32-bit float a channel (view_texture_wide)
}

// The image of a view kept wide, besides its 8-bit one: what a recording of
// the view writes to a file.
View_Wide :: enum u8 {
	None,
	Display, // after the tonemap: the display encoding of the window, without its dither or the outline of the editor
	Scene,   // before the tonemap: linear Rec.709, exposed and tinted as the tonemap receives it, unclipped
}

// What a view keeps from one frame to the next: its targets, with their
// histories, and the camera it was last drawn from.
View_State :: struct {
	targets:Targets,
	pipeline:Render_Pipeline_Handle, // the one it was last drawn with
	resources:[CUSTOM_RESOURCE_CAPACITY]View_Resource, // of that pipeline
	resources_size:[4]u32, // the sizes of the targets the resources were made for
	resources_made:bool, // some resource of that pipeline was made in this frame: those with history hold nothing of the frame before
	resources_frames:u32, // the frames drawn since its resources hold a history
	extension_textures:[EXTENSION_TEXTURE_CAPACITY]Extension_Texture, // of pass_texture
	prev_view_proj:Mat4, // from prev_eye, as Gpu_Frame.prev_view_proj
	prev_eye:Vec3,
	prev_jitter:Vec2,
	has_previous:bool,
	generated:bool, // the frame being recorded generated the image shown before its own (Targets.generated)
	frames:u64, // it was drawn: the turn of its histories
	turn:u64,   // frames drawn since its last discontinuity (view_camera_cut): the turn of its jitter, so what follows a cut does not depend on what was drawn before it
	prev_depth_plane:Vec4,
	texture:Texture_Handle, // of a view drawn into a texture
	wide:rhi.Texture,       // RGBA32 float: its image as the last frame that asked for it kept it (Frame_View.wide)
	last_frame:u64,         // of the renderer, when it was last drawn
	exposure:rhi.Buffer,    // Gpu_Exposure the view adapts, which its tonemap reads
	exposure_histogram:rhi.Buffer, // EXPOSURE_BINS counts of the luminance of its last image, and of its pixels of sky
	exposure_readback:[rhi.MAX_FRAMES_IN_FLIGHT]rhi.Buffer, // Gpu_Exposure of the frame of each slot, for the CPU
	ev100:f32,              // read back from a frame before: what the view was exposed at
	ev100_known:bool,
	exposure_settling:bool, // nothing of its generation read back yet, or it was still coming to what it metered (EXPOSURE_SETTLED)
	exposure_generation:u32, // counts its discontinuities (view_camera_cut): the first image after one takes the metered exposure at once
	exposure_adapted:Exposure_Adapted, // what its last exposure pass adapted with
}

renderer_camera_cut :: proc(r:^Renderer) {
    for &v in r.scene.viewmodel_instances {v.drawn={}}
    view_camera_cut(&r.main)
    for &view in r.views {view_camera_cut(&view)}
    for &view in r.texture_views {view_camera_cut(&view)}
}

@(private)
view_camera_cut :: proc(v:^View_State) {
    v.has_previous=false
    v.turn=0
    v.exposure_generation+=1
    v.exposure_settling=true
    v.prev_jitter={}
    t:=&v.targets
    t.taa_valid=false
    t.hiz_valid=false
}

Renderer :: struct {
	device:          ^rhi.Device,
	allocator:       runtime.Allocator,
	profile:         ^base.Profile, // Renderer_Desc.profile
	settings:        Settings,
	highlight:       Highlight_Style, // the editor's outline levels
	outlines:        Highlight_Style, // the game's outline styles: none drawn until it sets them
	probe:           Instance_Probe,  // the instance whose cull the frames read back (renderer_probe_set)
	pipelines:       [Pipeline_Id]rhi.Pipeline, // of each stage, without constants
	variants:        [PIPELINE_VARIANTS]Pipeline_Variant, // the others (pipeline_of)
	variant_count:   int,
	pipeline_waiting: string, // the stage whose pass the frame skipped while its pipeline is made (Stats.problem)
	pipeline_problem: string, // the variants the device refused, in pipeline_problem_buffer
	pipeline_problem_buffer: [256]u8,
	program_misses:  [PROGRAM_MISSES]Program_Miss, // renderer_programs_missing
	program_miss_count: int,
	program_problem: string, // the last program drawn as what its stages were not compiled for, in program_problem_buffer
	program_problem_buffer: [512]u8,
	program_problem_names: [96]u8,
	shader_codes:    [Shader_Id]rhi.Shader_Code,
	shader_assets:   Shader_Assets,
	embedded:        []u8, // the code of the shaders the executable embeds, decoded when it runs them
	embedded_programs:[len(PROGRAM_SHADERS)]rhi.Shader_Code, // PROGRAM_SHADERS with their code in embedded
	postprocesses:   Postprocess_List, // of the views that are no local view (Camera.slot 0)
	view_postprocesses:[VIEW_CAPACITY]Postprocess_List, // of each local view, by Camera.slot - 1
	programs:        Program_Catalog, // of the shaders in use, read when first asked for
	program_details: rhi.Buffer, // f32 metres of each Surface program by its id, PROGRAM_CAPACITY of them (program_details)
	time,previous_time,delta_time:f32,
	blit_format:     rhi.Format,
	linear_sampler:  rhi.Sampler,
	point_sampler:   rhi.Sampler,
	material_sampler: rhi.Sampler,
	exposure_bias:   f32, // renderer_set_exposure_bias
	dummy_buffer:    rhi.Buffer,
	dummy_texture:   rhi.Texture,
	dummy_uint:      rhi.Texture, // in place of the extra target (RGBA32 uint) while there is none
	dummy_visibility: rhi.Texture, // in place of the visibility target (RG32 uint) while there is none
	dummy_views:     rhi.Texture, // R8 uint, in place of the views target of a view that has none
	dummy_volume:    rhi.Texture, // in place of a volume (the aerial perspective) while there is none
	dfg:             rhi.Texture, // the split-sum table of the specular lobe, in the entry DFG_TEXTURE of the texture table
	air:             Air_State,   // the tables of the air of an atmosphere (air.odin)
	font:            rhi.Texture,
	font_size:       [2]int,
	font_pending:    rhi.Texture_Region, // texels of the atlas the next frame copies; zero: none
	font_pixels:     []u8,               // the atlas they come from, borrowed until that frame records
	font_staging:    [rhi.MAX_FRAMES_IN_FLIGHT]rhi.Buffer,
	thumbnails:      rhi.Texture, // cached GPU previews of editor assets; 0 until it has one
	impostor:        Impostor_GPU, // what impostor_capture keeps from one capture to the next
	previews:        [PREVIEW_CAPACITY]Preview_Request, // images the next frame draws before its UI
	preview_count:   int,
	backdrop:        Vec3, // linear; shown behind the scene instead of the environment's background
	has_backdrop:    bool,
	ui_buffers:      [rhi.MAX_FRAMES_IN_FLIGHT]rhi.Buffer,
	ui_capacity:     int,
	ui_shape_buffers:[rhi.MAX_FRAMES_IN_FLIGHT]rhi.Buffer,
	ui_shape_capacity,ui_layer_depth:int,
	ui_shape_written,ui_shape_cache_count:int,
	ui_shape_cache:[256]Ui_Shape_Upload,
	ui_vertex_cache_count:int,
	ui_vertex_cache:[64]Ui_Shape_Upload, // vertices uploaded in this frame: drawn again over a generated image, they are not copied twice
	debug_buffers:   [rhi.MAX_FRAMES_IN_FLIGHT]rhi.Buffer,
	debug_capacity:  int,
	class_draws:     rhi.Buffer, // Gpu_Draw of each class of the programs (program_depth.frag), which the views of a frame share
	light_rescale:        f32,  // what the histories of the views hold, by it, is in the light scale of the scene (0: they are)
	world_key:            u64,  // the world shown (scene_world)
	origin:               Vec3, // what every place the renderer keeps is relative to (origin.odin), a multiple of ORIGIN_STEP
	frame_views:          [VIEW_CAPACITY + TEXTURE_VIEW_CAPACITY]Frame_View, // those of the frame being recorded, relative to the origin
	frame_detail:         Frame_Detail, // of the frame being recorded, relative to the origin
	world_known:          bool, // scene_world named one
	world_switched:       bool, // the next frame follows another world: it keeps the delta time of the one before
	ground:               Ground, // the color of the ground under what reads it (ground.odin)
	vertex_stages:        Program_Computes, // of surface_vertices__<program>.comp, which move the vertices of instances (displace.odin)
	sky_bakes:            Sky_Bakes, // the images of the skies Sky programs draw (sky_program.odin)
	program_graphics:     [PROGRAM_GRAPHICS_CAPACITY]Program_Graphics, // the raster stages of Surface programs (program_stages.odin)
	pipeline_thread:      ^Pipeline_Thread, // makes the variants of the stages, and the pipelines of programs with pipelines_async; nil: where they are asked for
	pipelines_async:      bool, // Renderer_Desc.pipeline_thread
	later:                Render_Features, // of Renderer_Desc.later, those no frame needed yet (renderer_feature)
	ui_only:              bool, // Renderer_Desc.ui_only
	features_ready:       Render_Features, // whose pipelines a frame needs are made, until the pipelines go
	features_tried:       Render_Features, // renderer_feature made, ready or not: asked once until the pipelines go
	pipelines_started:    int, // the pipelines renderer_init made, those of programs included
	startup:              Startup_Screen, // while renderer_init makes the pipelines (renderer_startup_frame)
	ui_offscreen:    Ui_Offscreen_State,
	using main:      View_State, // the view of a frame that has one
	views:           [VIEW_CAPACITY]View_State, // those of a frame that has several
	view_count:      int,
	texture_views:   [TEXTURE_VIEW_CAPACITY]View_State, // those drawn into a texture, at each size they were
	texture_view_bytes: u64, // what their targets held of the GPU when the last frame ended (texture_views_count)
	shared_targets:  [SHARED_TARGET_CAPACITY]Shared_Target, // the targets of a frame of the views (targets_frame)
	transients:      [TRANSIENT_HEAP_CAPACITY]Transient_Heap, // the heaps of the targets of a frame the stages of the views share (targets.odin)
	passes:          [FRAME_PASS_CAPACITY]Frame_Pass, // what extensions record in the next frame
	pass_count:      int,
	eye_taken:       Vec3, // frame_eye_medium of the next frame
	frame_eye:       Vec3, // Frame_Desc.camera.position of the frame drawn: the views drawn from it are in that medium
	plans:           [RENDER_PIPELINE_CAPACITY]Render_Plan, // of the pipelines asked for
	standard_pipelines: [Standard_Pipeline]Render_Pipeline_Handle,
	main_pipeline:   Render_Pipeline_Handle, // of the views of the window in the next frame; 0: Full
	antialiasing:    [ANTIALIASING_CAPACITY]Antialiasing_Desc, // the techniques extensions offer for the next frame
	antialiasing_count: int,
	antialiasing_offered: [ANTIALIASING_CAPACITY]Antialiasing_Desc, // those they offered for the last frame
	antialiasing_offered_count: int,
	view_textures_made: u64,
	frame_layout:    Frame_Layout, // of the constants of a view in the shaders in use
	stage_pipelines: [STAGE_PIPELINE_CAPACITY]Stage_Pipeline, // of the stages of extensions, from the shaders in use
	extension_buffers: [EXTENSION_BUFFER_CAPACITY]Extension_Buffer, // of pass_buffer, by world
	counters:        Extension_Counters, // of pass_counters
	readbacks:       [EXTENSION_READBACK_CAPACITY]Extension_Readback, // of pass_readback, by world
	decal_emission_asked: bool, // of frame_decal_emission for the next frame
	dynamic_lights:  Dynamic_Lights, // of frame_dynamic_lights and pass_dynamic_lights_copy
	quad_indices:    rhi.Buffer, // the six of a quad, for the draws of pass_indices
	scene:           Scene_State,
	textures:        Texture_State,
	window_width:    u32, // drawable in device pixels
	window_height:   u32,
	views_span:      [2]u32, // device pixels the views of the window span together, width and height, as the last frame laid them out; 0 before the first
	ui_scale:        f32, // device pixels per window point; the UI is authored in points
	pixel_density:   f32, // device pixels per native window coordinate
	frame:           u64,
	stats:           Stats,
	pipelines_compiled: int, // of rhi.Device_Stats, those made but not kept, at the last update_stats
	submissions:     Gpu_Submissions,
	error_buffer:    [512]u8,
	error:           string,
	problem_buffer:  [1024]u8, // of Stats.problem
	reload_stop:     ^bool, // a candidate of a reload makes no more pipelines once it is set (renderer_shader_reload_begin)
}

@(private)
set_error :: proc(r: ^Renderer, format: string, args: ..any) {
	r.error = fmt.bprintf(r.error_buffer[:], format, ..args)
}

UI_VERTEX_CAPACITY :: 524288
DEBUG_VERTEX_CAPACITY :: 131072

// ---------------------------------------------------------------- lifecycle

renderer_init :: proc(r: ^Renderer, desc: Renderer_Desc) -> bool {
	device, width, height, settings, assets := desc.device, desc.width, desc.height, desc.settings, desc.shaders
	r.device = device
	r.allocator = desc.allocator if desc.allocator.procedure != nil else context.allocator
	scene_ready := scene_init(r)
	r.scene.geometry.jobs = desc.jobs
	r.profile = desc.profile
	pipeline_thread_start(r)
	r.pipelines_async = desc.pipeline_thread
	r.later = desc.later
	r.ui_only = desc.ui_only
	textures_init(r)
	if !scene_ready {set_error(r, "scene tables: out of memory");return false}
	if assets!=nil && assets.owned {
		r.shader_assets=assets^;r.shader_codes=assets.codes;assets^={}
	} else {
		embedded,problem:=embedded_shaders_decode(&r.shader_codes,&r.embedded_programs,r.allocator)
		if problem!="" {set_error(r,"%s",problem);return false}
		r.embedded=embedded
	}
	info := rhi.device_info(device)
	if s, ok := settings.?; ok {r.settings = s} else {r.settings = CPU_DEVICE_SETTINGS if info.type == .CPU else DEFAULT_SETTINGS}
	r.highlight = DEFAULT_HIGHLIGHT_STYLE
	r.linear_sampler = rhi.sampler_create(device, {filter = .Linear, mip_filter = .Linear, name = "linear clamp"})
	r.point_sampler = rhi.sampler_create(device, {filter = .Nearest, mip_filter = .Nearest, name = "point clamp"})
	r.material_sampler = material_sampler_create(device, r.settings)
	r.dummy_buffer = rhi.buffer_create(device, {size = 256, usage = {.Storage}, name = "dummy"})
	r.frame_layout = frame_layout_of(&r.shader_assets)
	r.dummy_texture = rhi.texture_create(device, {width = 1, height = 1, format = .RGBA16_Float, usage = {.Sampled, .Storage, .Color_Target}, name = "dummy"})
	r.dummy_uint = rhi.texture_create(device, {width = 1, height = 1, format = .RGBA32_Uint, usage = {.Sampled, .Color_Target}, name = "dummy uint"})
	r.dummy_visibility = rhi.texture_create(device, {width = 1, height = 1, format = VISIBILITY_FORMAT, usage = {.Sampled, .Color_Target}, name = "dummy visibility"})
	r.dummy_views = rhi.texture_create(device, {width = 1, height = 1, format = .R8_Uint, usage = {.Sampled, .Color_Target}, name = "dummy views"})
	r.dummy_volume = rhi.texture_create(device, {width = 1, height = 1, depth = 2, format = .RGBA16_Float, usage = {.Sampled, .Storage}, name = "dummy volume"})
	feedback := textures_feedback_reserve(r, rhi.TEXTURE_TABLE_FIRST)
	r.ui_capacity = desc.ui_vertex_capacity if desc.ui_vertex_capacity > 0 else UI_VERTEX_CAPACITY
	for &b in r.ui_buffers {b = rhi.buffer_create(device, {size = u64(r.ui_capacity * size_of(Ui_Vertex)), usage = {.Storage}, memory = .Upload, name = "ui vertices"})}
	r.ui_shape_capacity=desc.ui_shape_capacity if desc.ui_shape_capacity>0 else UI_SHAPE_CAPACITY
	r.ui_layer_depth=clamp(desc.ui_layer_depth,1,UI_LAYER_DEPTH_CAPACITY) if desc.ui_layer_depth>0 else UI_LAYER_DEPTH_CAPACITY
	for &b in r.ui_shape_buffers {b=rhi.buffer_create(device,{size=u64(r.ui_shape_capacity*size_of(Ui_Shape)),usage={.Storage},memory=.Upload,name="ui shapes"})}
	r.debug_capacity = desc.debug_vertex_capacity if desc.debug_vertex_capacity > 0 else DEBUG_VERTEX_CAPACITY
	for &b in r.debug_buffers {b = rhi.buffer_create(device, {size = u64(r.debug_capacity * size_of(Debug_Vertex)), usage = {.Storage}, memory = .Upload, name = "debug lines"})}
	made := feedback
	for b in ([]rhi.Buffer{r.ui_shape_buffers[0], r.ui_shape_buffers[1], r.ui_buffers[0], r.ui_buffers[1], r.debug_buffers[0], r.debug_buffers[1], r.dummy_buffer}) {made &&= b != 0}
	for t in ([]rhi.Texture{r.dummy_texture, r.dummy_uint, r.dummy_visibility, r.dummy_views, r.dummy_volume}) {made &&= t != 0}
	made &&= r.linear_sampler != 0 && r.point_sampler != 0 && r.material_sampler != 0
	white := [4]u8{255, 255, 255, 255}
	if !made {
		set_error(r, "renderer resources: %s", rhi.device_error(device))
		return false
	}
	if !renderer_set_font(r, white[:], 1, 1) {return false}
	if !extension_counters_init(r) || !ui_offscreen_init(r) {return false}
	created := create_pipelines(r, programs = !r.ui_only, progress = desc.on_pipelines, progress_user = desc.on_pipelines_user, started = &r.pipelines_started)
	startup_screen_destroy(r)
	if !created || !pipelines_init(r) {return false}
	if !r.ui_only && !dfg_build(r) {return false}
	r.window_width = max(width, 1)
	r.window_height = max(height, 1)
	if !create_targets(r, &r.main, r.window_width, r.window_height, window_render_scale(r, f32(r.window_height)), true) {return false}
	r.scene.instances_dirty = true
	r.scene.lights_dirty = true
	return true
}

renderer_destroy :: proc(r: ^Renderer) {
	d := r.device
	if d == nil {return}
	rhi.device_wait_idle(d)
	pipeline_thread_destroy(r)
	scene_destroy(r)
	extension_buffers_destroy(r)
	extension_counters_destroy(r)
	extension_readbacks_destroy(r)
	program_computes_destroy(r, &r.vertex_stages)
	if r.class_draws != 0 {rhi.buffer_destroy(r.device, r.class_draws)}
	ground_destroy(r)
	sky_bakes_destroy(r)
	ui_offscreen_destroy(r)
	impostor_gpu_destroy(d, &r.impostor)
	textures_clear(r)
	textures_destroy(r)
	destroy_view_targets(r)
	for &view in r.texture_views {view_state_destroy(r, &view)}
	destroy_targets(r, &r.main.targets)
	view_resources_free(r, &r.main)
	extension_textures_release(r, &r.main, all = true)
	view_exposure_release(r, &r.main)
	pipelines_destroy(r)
	program_graphics_destroy(r)
	stage_pipelines_destroy(r)
	for b in r.ui_buffers {if b != 0 {rhi.buffer_destroy(d, b)}}
	for b in r.ui_shape_buffers {if b!=0 {rhi.buffer_destroy(d,b)}}
	for b in r.debug_buffers {if b != 0 {rhi.buffer_destroy(d, b)}}
	for b in r.font_staging {if b != 0 {rhi.buffer_destroy(d, b)}}
	if r.dummy_buffer != 0 {rhi.buffer_destroy(d, r.dummy_buffer)}
	for t in ([]rhi.Texture{r.dummy_texture, r.dummy_uint, r.dummy_visibility, r.dummy_views, r.dummy_volume, r.dfg, r.font, r.thumbnails}) {if t != 0 {rhi.texture_destroy(d, t)}}
	air_destroy(r)
	if r.linear_sampler != 0 {rhi.sampler_destroy(d, r.linear_sampler)}
	if r.point_sampler != 0 {rhi.sampler_destroy(d, r.point_sampler)}
	if r.material_sampler != 0 {rhi.sampler_destroy(d, r.material_sampler)}
	if r.program_details != 0 {rhi.buffer_destroy(d, r.program_details)}
	program_catalog_destroy(&r.programs)
	shader_assets_destroy(&r.shader_assets)
	delete(r.embedded,r.allocator)
	r^ = {}
}

// DFG_SIZE and DFG_TEXTURE of brdf.slang.
DFG_SIZE :: abi.DFG_SIZE
DFG_TEXTURE :: abi.DFG_TEXTURE

// The split-sum table of the specular lobe (dfg.comp), built once into the
// last entry of the texture table, which materials leave free.
@(private)
dfg_build :: proc(r: ^Renderer) -> bool {
	d := r.device
	pipeline := rhi.pipeline_create_compute(d, {shader = &r.shader_codes[.Dfg_Comp], name = "dfg"})
	defer if pipeline != 0 {rhi.pipeline_destroy(d, pipeline)}
	table := rhi.buffer_create(d, {size = DFG_SIZE * DFG_SIZE * 4, usage = {.Storage, .Transfer_Src}, name = "dfg table"})
	defer if table != 0 {rhi.buffer_destroy(d, table)}
	r.dfg = rhi.texture_create(d, {width = DFG_SIZE, height = DFG_SIZE, format = .RG16_Float, usage = {.Sampled}, name = "dfg"})
	if pipeline == 0 || table == 0 || r.dfg == 0 {
		set_error(r, "dfg table: %s", rhi.device_error(d))
		return false
	}
	cmd := rhi.immediate_begin(d)
	if cmd == nil {
		set_error(r, "dfg table: %s", rhi.device_error(d))
		return false
	}
	rhi.cmd_bind_pipeline(cmd, pipeline)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS0, table)
	rhi.cmd_dispatch(cmd, groups(DFG_SIZE, 8), groups(DFG_SIZE, 8))
	rhi.cmd_copy_buffer_to_texture(cmd, table, 0, r.dfg)
	rhi.cmd_barrier_texture(cmd, r.dfg, .Shader_Read)
	if !rhi.immediate_end(d, cmd) || !rhi.texture_table_set(d, DFG_TEXTURE, r.dfg) {
		set_error(r, "dfg table: %s", rhi.device_error(d))
		return false
	}
	return true
}

renderer_set_font :: proc(r: ^Renderer, pixels: []u8, width, height: int, changed := rhi.Texture_Region{}) -> bool {
	d := r.device
	// An atlas of the same size has the texels that changed copied by the
	// frame that records next, without waiting for the GPU: pixels must stay
	// valid until then.
	if r.font != 0 && r.font_size == {width, height} && len(pixels) >= width * height {
		region, inside := rhi.texture_region_resolve({width = u32(width), height = u32(height), format = .R8_Unorm}, 0, changed)
		if !inside {set_error(r, "font atlas: the region %v is not inside it", changed); return false}
		if p := r.font_pending; p.width > 0 && p.height > 0 {
			x0, y0 := min(p.x, region.x), min(p.y, region.y)
			x1, y1 := max(p.x + p.width, region.x + region.width), max(p.y + p.height, region.y + region.height)
			region = {x0, y0, x1 - x0, y1 - y0}
		}
		r.font_pending, r.font_pixels = region, pixels
		return true
	}
	r.font_pending, r.font_pixels = {}, nil
	texture := rhi.texture_create(d, {width = u32(width), height = u32(height), format = .R8_Unorm, usage = {.Sampled}, name = "font atlas"})
	if texture == 0 || !rhi.texture_upload(d, texture, pixels, u32(width)) {
		set_error(r, "font atlas: %s", rhi.device_error(d))
		if texture != 0 {rhi.texture_destroy(d, texture)}
		return false
	}
	if r.font != 0 {rhi.texture_destroy(d, r.font)}
	r.font, r.font_size = texture, {width, height}
	return true
}

// Copies the texels renderer_set_font left for this frame into the atlas,
// before anything samples it.
@(private)
font_record :: proc(r: ^Renderer, cmd: ^rhi.Command_List, slot: int) -> bool {
	region := r.font_pending
	if region.width == 0 || region.height == 0 || r.font == 0 {return true}
	r.font_pending = {}
	width := r.font_size.x
	if ok, _ := ensure_buffer(r, &r.font_staging[slot], u64(region.width * region.height), {.Transfer_Src}, "font staging", .Upload); !ok {
		set_error(r, "font staging: %s", rhi.device_error(r.device))
		return false
	}
	staging := cast([^]u8)rhi.buffer_mapped(r.device, r.font_staging[slot])
	if staging == nil {set_error(r, "font staging is not mapped"); return false}
	for row in 0 ..< int(region.height) {
		copy(staging[row * int(region.width):][:region.width], r.font_pixels[(int(region.y) + row) * width + int(region.x):][:region.width])
	}
	rhi.cmd_copy_buffer_to_texture(cmd, r.font_staging[slot], 0, r.font, 0, region)
	return true
}

// The previews of assets the UI draws with UI_MATERIAL_THUMBNAIL: RGBA with
// premultiplied alpha, always of the same size. changed: the pixels that
// changed since the last call, all of them when zero or on the first one.
// Between frames.
renderer_set_thumbnails :: proc(r: ^Renderer, pixels: []u8, width, height: int, changed := rhi.Texture_Region{}) -> bool {
	d := r.device
	changed := changed
	if r.thumbnails == 0 {
		r.thumbnails = rhi.texture_create(d, {width = u32(width), height = u32(height), format = .RGBA8_Unorm, usage = {.Sampled}, name = "asset previews"})
		changed = {}
	}
	stride := width * 4
	first := int(changed.y) * stride + int(changed.x) * 4
	if r.thumbnails == 0 || first >= len(pixels) || !rhi.texture_upload(d, r.thumbnails, pixels[first:], u32(stride), 0, changed) {
		set_error(r, "asset previews: %s", rhi.device_error(d))
		return false
	}
	return true
}

@(private)
material_sampler_create :: proc(device: ^rhi.Device, settings: Settings) -> rhi.Sampler {
	return rhi.sampler_create(device, {filter = .Linear, mip_filter = .Linear, address = .Repeat, anisotropy = f32(clamp(settings.anisotropy, 1, 16)), name = "material"})
}

@(private)
settings_valid :: proc "contextless" (s: Settings) -> bool {
	return s.wind_distance >= 0 && s.geometry_detail >= 0 && s.object_size >= 0 && s.sun_distance >= 0 && s.light_pixels >= 0 && s.anisotropy >= 1 && s.anisotropy <= 16 &&
		s.sun_side <= 4096 && s.light_atlas <= 8192 && s.sky_side <= 512 && s.ambient_slices <= 4 && s.reflections <= 64
}

// Changes settings between frames. Returns false (and keeps the old settings)
// when the request is invalid. A change starts again only what was made with
// the fields that changed: histories and targets that do not depend on them
// stay.
renderer_apply_settings :: proc(r: ^Renderer, settings: Settings) -> bool {
	if !settings_valid(settings) {return false}
	old := r.settings
	r.settings = settings
	if old.texture_max_size != settings.texture_max_size || old.texture_pool_megabytes != settings.texture_pool_megabytes {r.textures.residency.retarget = true}
	sampled, sized := old.anisotropy == settings.anisotropy, old.resolution == settings.resolution && old.ambient_full == settings.ambient_full
	if sampled && sized && old.light_atlas <= settings.light_atlas {return true}
	// What a frame in flight may still read.
	rhi.device_wait_idle(r.device)
	if !sampled {
		made := material_sampler_create(r.device, settings)
		if made == 0 {r.settings.anisotropy = old.anisotropy} else {
			rhi.sampler_destroy(r.device, r.material_sampler)
			r.material_sampler = made
		}
	}
	local_lights_trim(r)
	if sized {return true}
	// The views of several are made again at their next frame, at the scale it gives them.
	if old.ambient_full != settings.ambient_full {for &view in r.views {destroy_targets(r, &view.targets)}}
	destroy_targets(r, &r.main.targets)
	return create_targets(r, &r.main, r.window_width, r.window_height, window_render_scale(r, f32(r.window_height)), true)
}

// The color a view shows behind the scene whatever the environment of the
// scene says, as an editor does; the sky keeps lighting the scene and what
// reflects it.
renderer_set_backdrop :: proc(r: ^Renderer, color: Vec3, enabled: bool = true) {
	r.backdrop, r.has_backdrop = color, enabled
}

// The outline of the editor's levels. Rejects non-finite or out of range values.
renderer_set_highlight_style :: proc(r: ^Renderer, style: Highlight_Style) -> bool {
	if !highlight_style_valid(style) {return false}
	r.highlight = style
	return true
}

// The outline of the game's styles. Rejects non-finite or out of range values.
renderer_set_outline_style :: proc(r: ^Renderer, style: Highlight_Style) -> bool {
	if !highlight_style_valid(style) {return false}
	r.outlines = style
	return true
}

@(private)
highlight_style_valid :: proc(style: Highlight_Style) -> bool {
	if !(style.width >= 0 && style.width <= 16) {return false}
	for c in style.colors {for v in c {if !(v >= 0 && v <= 1) {return false}}}
	for v in style.fill {if !(v >= 0 && v <= 1) {return false}}
	for v in style.behind {if !(v >= 0 && v <= 1) {return false}}
	return true
}

// ---------------------------------------------------------------- targets

@(private)
FRAME_TARGETS :: size_of(Frame_Targets) / size_of(rhi.Texture)
// The textures of Frame_Targets or of a group of it.
@(private)
targets_frame :: proc(group: ^$T) -> []rhi.Texture {
	return ([^]rhi.Texture)(group)[:size_of(T) / size_of(rhi.Texture)]
}

// The other textures of the targets of a view, made or not: its own, which
// what frees them and what counts their memory read from this one list.
@(private)
TARGET_TEXTURES :: 32
@(private)
targets_textures :: proc(t: ^Targets) -> (all: [TARGET_TEXTURES]rhi.Texture) {
	fixed := [?]rhi.Texture{
		t.taa[0], t.taa[1], t.taa_frames[0], t.taa_frames[1], t.hiz[0], t.hiz[1], t.ldr, t.generated,
		t.highlight, t.highlight_depth, t.highlight_filtered, t.reactive, t.scene_before, t.scene_before_depth, t.aerial, t.ui_blur[0], t.ui_blur[1],
	}
	#assert(len(fixed) + UI_LAYER_DEPTH_CAPACITY <= TARGET_TEXTURES)
	copy(all[:], fixed[:])
	copy(all[len(fixed):], t.ui_layers[:])
	return
}

// A texture of the frame of views, with the views that hold it.
@(private)
Shared_Target :: struct {
	desc:    rhi.Texture_Desc,
	texture: rhi.Texture,
	users:   int,
}

@(private)
SHARED_TARGET_CAPACITY :: 512

// The texture of a description for a target of the frame of a view: the one
// a view of the same size holds, or a new one (made). The targets of one view
// differ in their names.
@(private)
shared_target :: proc(r: ^Renderer, desc: rhi.Texture_Desc) -> (texture: rhi.Texture, made: bool) {
	free := -1
	for &entry, i in r.shared_targets {
		if entry.texture == 0 {
			if free < 0 {free = i}
		} else if entry.desc == desc {
			entry.users += 1
			return entry.texture, false
		}
	}
	if free < 0 {set_error(r, "%s: the %d targets the views share are in use", desc.name, SHARED_TARGET_CAPACITY); return}
	texture = rhi.texture_create(r.device, desc)
	if texture == 0 {set_error(r, "%s: %s", desc.name, rhi.device_error(r.device)); return}
	r.shared_targets[free] = {desc, texture, 1}
	return texture, true
}

@(private)
shared_target_release :: proc(r: ^Renderer, texture: rhi.Texture) {
	for &entry in r.shared_targets {
		if entry.texture != texture {continue}
		entry.users -= 1
		if entry.users == 0 {
			rhi.texture_destroy(r.device, texture)
			entry = {}
		}
		return
	}
}

// The targets of the frame of a view in a list go back to the views that share them.
@(private)
shared_targets_release :: proc(r: ^Renderer, textures: []rhi.Texture) {
	for &texture in textures {
		if texture != 0 {shared_target_release(r, texture)}
		texture = 0
	}
}

@(private)
destroy_targets :: proc(r: ^Renderer, t: ^Targets) {
	d := r.device
	for tex in targets_textures(t) {if tex != 0 {rhi.texture_destroy(d, tex)}}
	transient_release(r, t)
	shared_targets_release(r, targets_frame(&t.frame))
	out_w, out_h := t.output_width, t.output_height
	t^ = {}
	t.output_width, t.output_height = out_w, out_h
}

// A target a view makes the first time it needs it. clear: a history, which
// its first temporal read must not find uninitialized (NaNs would persist).
// shared: a target of the frame (targets_frame).
@(private)
target :: proc(r: ^Renderer, cmd: ^rhi.Command_List, texture: ^rhi.Texture, width, height: u32, format: rhi.Format, usage: rhi.Texture_Usage, name: string, clear := false, shared := false) -> bool {
	if texture^ != 0 {return true}
	desc := rhi.Texture_Desc{width = width, height = height, format = format, usage = usage, name = name}
	made := true
	if shared {
		texture^, made = shared_target(r, desc)
		if texture^ == 0 {return false}
	} else {
		texture^ = rhi.texture_create(r.device, desc)
		if texture^ == 0 {set_error(r, "%s: %s", name, rhi.device_error(r.device)); return false}
	}
	if clear && made {clear_textures(cmd, texture^)}
	return true
}

@(private)
HISTORY_USAGE :: rhi.Texture_Usage{.Sampled, .Storage, .Color_Target}

// The image a view shows before its own while its pipeline generates frames.
@(private)
ensure_generated_target :: proc(r: ^Renderer, t: ^Targets) -> bool {
	return target(r, nil, &t.generated, t.output_width, t.output_height, .RGBA8_Unorm, {.Color_Target, .Sampled, .Storage, .Transfer_Src}, "generated")
}

// The mask of the highlighted instances and its filtered coat, in window
// points: independent of scene downscaling and of TAA.
@(private)
ensure_highlight_targets :: proc(r: ^Renderer, t: ^Targets) -> bool {
	if t.highlight != 0 {return true}
	t.highlight_width = max(u32(f32(t.output_width) / ui_scale(r) + 0.5), 8)
	t.highlight_height = max(u32(f32(t.output_height) / ui_scale(r) + 0.5), 8)
	w, h := t.highlight_width, t.highlight_height
	ok := target(r, nil, &t.highlight, w, h, .RG32_Float, {.Color_Target, .Sampled}, "highlight mask")
	ok &&= target(r, nil, &t.highlight_depth, w, h, .D32_Float, {.Depth_Target}, "highlight depth")
	ok &&= target(r, nil, &t.highlight_filtered, w, h, .RGBA8_Unorm, {.Sampled, .Storage}, "highlight filtered")
	return ok
}

// The isolated layers of UI and the scratch of its backdrop blur, of the size
// of what it is drawn into: made with the window, and for a UI texture the
// first time its UI composes a layer.
@(private)
ui_layer_targets :: proc(r: ^Renderer, layers, blur: []rhi.Texture, width, height: u32) -> bool {
	if layers[0] != 0 {return true}
	d := r.device
	attachment := rhi.Texture_Usage{.Color_Target, .Sampled}
	for &tex in layers[:r.ui_layer_depth] {tex = rhi.texture_create(d, {width = width, height = height, format = .RGBA8_Unorm, usage = attachment, name = "ui isolated layer"})}
	for &tex in blur {tex = rhi.texture_create(d, {width = width, height = height, format = .RGBA8_Unorm, usage = attachment, name = "ui blur scratch"})}
	made := true
	for tex in layers[:r.ui_layer_depth] {made &&= tex != 0}
	for tex in blur {made &&= tex != 0}
	if made {return true}
	// None or all: a pass composes layers only while the first one is there.
	set_error(r, "UI layer targets: %s", rhi.device_error(d))
	for &tex in layers {if tex != 0 {rhi.texture_destroy(d, tex)}; tex = 0}
	for &tex in blur {if tex != 0 {rhi.texture_destroy(d, tex)}; tex = 0}
	return false
}

// Of the device pixels of the window, what its views are drawn at. height: the
// device pixels the views span from top to bottom.
@(private)
window_render_scale :: proc(r: ^Renderer, height: f32) -> f32 {
	return views_render_scale(r.settings.resolution, height, pixel_density(r))
}

// Of the device pixels of views that span `height` of them, what a target of
// lines draws the scene at; 0 lines, native: a pixel per point.
views_render_scale :: proc "contextless" (lines: u32, height, density: f32) -> f32 {
	if height <= 0 || lines == 0 {return 1 / density}
	return min(max(f32(lines) / height, RENDER_SCALE_MIN / density), 1 / density)
}

// The least of a pixel per point the views of the window are drawn at.
RENDER_SCALE_MIN :: f32(0.25)

// The device pixels views that span `shown` of them together draw the scene
// at, width and height, for a target of lines (Settings.resolution).
views_render_size :: proc "contextless" (lines: u32, shown: [2]u32, density: f32) -> [2]u32 {
	scale := views_render_scale(lines, f32(shown.y), density)
	return {render_extent(shown.x, scale), render_extent(shown.y, scale)}
}

// What the views of the window draw the scene at and what they span, which
// is the size their image is shown at, in device pixels: the window's until a
// frame lays them out.
renderer_window_views :: proc(r: ^Renderer) -> (rendered, shown: [2]u32) {
	shown = r.views_span if r.views_span.x > 0 && r.views_span.y > 0 else {r.window_width, r.window_height}
	return views_render_size(r.settings.resolution, shown, pixel_density(r)), shown
}

@(private)
render_extent :: proc "contextless" (output: u32, scale: f32) -> u32 {return max(u32(f32(output) * scale + 0.5), 8)}

// The targets of a view: what it shows and, but for the main view, those
// every frame of its scene writes (scene_targets); those of an effect are
// made when the view first runs it. width and height: what the view shows, in
// device pixels, and scale what the scene is drawn at of them:
// window_render_scale for a view of the window, 1 for one drawn into a
// texture. main: the view the UI of the screen is composed on, which holds its
// isolated layers and draws a scene only while the window has no views.
@(private)
create_targets :: proc(r: ^Renderer, v: ^View_State, width, height: u32, scale: f32, main := false) -> bool {
	t := &v.targets
	d := r.device
	t.output_width = width
	t.output_height = height
	t.width = render_extent(width, scale)
	t.height = render_extent(height, scale)
	t.ldr = rhi.texture_create(d, {width = t.output_width, height = t.output_height, format = .RGBA8_Unorm, usage = {.Color_Target, .Sampled, .Transfer_Src}, name = "ldr"})
	if t.ldr == 0 {set_error(r, "render targets: %s", rhi.device_error(d)); return false}
	if main {return ui_layer_targets(r, t.ui_layers[:], t.ui_blur[:], t.output_width, t.output_height)}
	return scene_targets(r, v)
}

// The targets the surfaces of a view are drawn into, of the sizes it has.
@(private)
geometry_targets :: proc(r: ^Renderer, t: ^Targets, around := false) -> bool {
	full :: proc(r: ^Renderer, t: ^Targets, texture: ^rhi.Texture, format: rhi.Format, usage: rhi.Texture_Usage, name: string) -> bool {
		return target(r, nil, texture, t.width, t.height, format, usage, name, shared = true)
	}
	attachment := rhi.Texture_Usage{.Color_Target, .Sampled}
	ok := full(r, t, &t.depth, .D32_Float, {.Depth_Target, .Sampled}, "around depth" if around else "depth") // sampled: a custom pass of a pipeline reads it
	ok &&= full(r, t, &t.visibility, VISIBILITY_FORMAT, attachment + {.Transfer_Src}, "around visibility" if around else "visibility") // read back by renderer_cost
	ok &&= full(r, t, &t.program_depth, PROGRAM_DEPTH_FORMAT, {.Depth_Target}, "around program depth" if around else "program depth")
	ok &&= full(r, t, &t.image, .RGBA16_Float, HISTORY_USAGE + {.Transfer_Src}, "around image" if around else "image") // copied into scene_copy
	formats, names := GBUFFER_FORMATS, GBUFFER_NAMES
	if around {names = AROUND_NAMES}
	for target, kind in ([Gbuffer_Target]^rhi.Texture{.Image = nil, .Albedo = &t.albedo, .Normal = &t.normal, .Surface = &t.surface, .Extra = &t.extra, .Motion = &t.motion, .Linear_Depth = &t.linear_depth}) {
		if target != nil {ok &&= full(r, t, target, formats[kind], attachment, names[kind])}
	}
	return ok
}

// The targets every frame of the scene of a view writes, of the sizes
// create_targets gave it: the main view makes them the first frame it draws
// the scene (main_scene_release).
@(private)
scene_targets :: proc(r: ^Renderer, v: ^View_State) -> bool {
	t := &v.targets
	d := r.device
	if t.taa[0] != 0 {return true}
	if !geometry_targets(r, t) {return false}
	for i in 0 ..< 2 {t.taa[i] = rhi.texture_create(d, {width = t.output_width, height = t.output_height, format = .RGBA16_Float, usage = HISTORY_USAGE, name = "taa history"})}
	for i in 0 ..< 2 {t.taa_frames[i] = rhi.texture_create(d, {width = t.output_width, height = t.output_height, format = .R16_Float, usage = HISTORY_USAGE, name = "taa frames"})}
	t.taa_valid = false
	// Level 0 covers the view in texels of 2x2 pixels, each level above it
	// those of the one below, to a single texel (hiz.comp): levels of powers
	// of two hold each of them.
	side := [2]u32{1, 1}
	for &extent, axis in side {for extent < (([2]u32{t.width, t.height}[axis] + 1) / 2) {extent *= 2}}
	levels: u32 = 1
	for (max(side.x, side.y) >> levels) > 0 && levels < rhi.MAX_TEXTURE_MIPS {levels += 1}
	t.hiz_levels = levels
	for i in 0 ..< 2 {t.hiz[i] = rhi.texture_create(d, {width = side.x, height = side.y, mip_levels = levels, format = .R32_Float, usage = {.Sampled, .Storage}, name = "depth pyramid"})}
	t.hiz_valid = false
	t.reactive = rhi.texture_create(d, {width = t.width, height = t.height, format = .R8_Unorm, usage = {.Color_Target, .Sampled}, name = "blended coverage"})
	t.needs_clear = true
	v.has_previous = false
	all := []rhi.Texture{t.taa[0], t.taa[1], t.taa_frames[0], t.taa_frames[1], t.hiz[0], t.hiz[1], t.reactive}
	for tex in all {if tex == 0 {set_error(r, "render targets: %s", rhi.device_error(d)); return false}}
	return true
}

// While views of their own draw the window, the main view keeps only what
// shows them and its UI: what it drew its scene with goes, histories too. A
// transaction of the frame the views change.
@(private)
main_scene_release :: proc(r: ^Renderer) {
	t := &r.main.targets
	if t.taa[0] == 0 && t.depth == 0 {return}
	kept := t^
	t.ldr, t.generated, t.ui_layers, t.ui_blur = 0, 0, {}, {}
	destroy_targets(r, t)
	t.width, t.height = kept.width, kept.height
	t.ldr, t.generated, t.ui_layers, t.ui_blur = kept.ldr, kept.generated, kept.ui_layers, kept.ui_blur
	r.main.has_previous = false
}

@(private)
ui_scale :: proc "contextless" (r: ^Renderer) -> f32 {return r.ui_scale if r.ui_scale > 0 else 1}
@(private)
pixel_density :: proc "contextless" (r: ^Renderer) -> f32 {return r.pixel_density if r.pixel_density > 0 else 1}

// The drawable is in device pixels; the two scales refer to UI points and native window coordinates.
renderer_resize :: proc(r: ^Renderer, requested_width, requested_height: u32, ui_scale: f32 = 1, pixel_density: f32 = 1) {
	width, height := max(requested_width, 1), max(requested_height, 1)
	scale := clamp(ui_scale, 0.5, 4)
	density := clamp(pixel_density, 0.5, 4) if pixel_density>0 else f32(1)
	if width == r.window_width && height == r.window_height && scale == r.ui_scale && density == r.pixel_density {return}
	r.window_width = width
	r.window_height = height
	r.ui_scale = scale
	r.pixel_density = density
	rhi.device_wait_idle(r.device)
	destroy_view_targets(r)
	destroy_targets(r, &r.main.targets)
	create_targets(r, &r.main, width, height, window_render_scale(r, f32(height)), true)
	rhi.swapchain_resize(r.device, width, height)
}

// Clears history-like textures with an empty render pass so the first
// temporal reads never see uninitialized memory (NaNs would persist).
@(private)
clear_textures :: proc(cmd: ^rhi.Command_List, textures: ..rhi.Texture) {
	for tex in textures {
		if tex == 0 {continue}
		pass := rhi.Render_Pass_Desc{color_count = 1, name = "clear"}
		pass.colors[0] = {texture = tex, load = .Clear, store = .Store}
		rhi.cmd_begin_render_pass(cmd, &pass)
		rhi.cmd_end_render_pass(cmd)
	}
}

// ---------------------------------------------------------------- camera

@(private)
// reach: how far an orthographic camera without a far plane sees (camera_reach).
camera_matrices :: proc(c: Camera, aspect: f32, reach: f32 = 0) -> (view, proj: Mat4, forward: Vec3) {
	// Degenerate cameras (target on the eye, forward parallel to up) would
	// produce NaN matrices that poison every temporal history.
	_, right, along := mm.look_basis(c.forward, c.up)
	forward = along
	up := linalg.cross(right, forward)
	view = Mat4(1)
	for i in 0 ..< 3 {
		view[0, i] = right[i]
		view[1, i] = up[i]
		view[2, i] = -forward[i]
	}
	view[0, 3] = -linalg.dot(right, c.position)
	view[1, 3] = -linalg.dot(up, c.position)
	view[2, 3] = linalg.dot(forward, c.position)
	near := max(c.near, 0.001)
	far := max(c.far if c.far > 0 else reach, near + 1)
	proj = Mat4{}
	// A matrix of its own serves while the rays of its pixels can be told from it.
	custom := c.projection == .Custom && c.custom[3, 0] == 0 && c.custom[3, 1] == 0 && abs(c.custom[0, 0] * c.custom[1, 1] - c.custom[0, 1] * c.custom[1, 0]) > 1e-12
	switch {
	case custom:
		proj = c.custom
	case c.projection == .Orthographic && c.height > 0:
		// Reversed-Z: near maps to depth 1, far to 0.
		proj[0, 0] = 2 / (c.height * aspect)
		proj[1, 1] = 2 / c.height
		proj[0, 3] = c.shift.x
		proj[1, 3] = c.shift.y
		proj[2, 2] = 1 / (far - near)
		proj[2, 3] = far / (far - near)
		proj[3, 3] = 1
	case:
		// Reversed-Z perspective: near maps to depth 1, far to 0, and without a far plane infinity does.
		f := 1 / math.tan(c.fov_y * math.PI / 360)
		proj[0, 0] = f / aspect
		proj[1, 1] = f
		if c.shift != {} {
			proj[0, 2] = -c.shift.x
			proj[1, 2] = -c.shift.y
		}
		proj[2, 2] = near / (far - near) if c.far > 0 else 0
		proj[2, 3] = far * near / (far - near) if c.far > 0 else near
		proj[3, 2] = -1
	}
	return
}

// How far from the eye of a camera what it shows goes: its far plane, or
// without one the farthest corner of the box of the scene (low above high:
// none), and at least a metre past its near plane. What the shaders take as
// its far plane (camera_forward.w), and an orthographic one sees to.
@(private)
camera_reach :: proc "contextless" (c: Camera, low, high: Vec3) -> f32 {
	near := max(c.near, 0.001)
	if c.far > 0 {return max(c.far, near + 1)}
	reach: f32
	if low.x <= high.x && low.y <= high.y && low.z <= high.z {
		for corner in 0 ..< 8 {
			p := Vec3{high.x if corner & 1 != 0 else low.x, high.y if corner & 2 != 0 else low.y, high.z if corner & 4 != 0 else low.z}
			reach = max(reach, linalg.length(p - c.position))
		}
	}
	return max(reach, near + 1)
}

// What the constants of a view say of how its pixels look at the world: the
// ray of each pixel, the eye, the plane that gives a linear depth, the size of
// a pixel and what the view draws. view: world to view space; proj: with the
// jitter of the frame, and unjittered without it.
@(private)
frame_view_constants :: proc(f: ^Gpu_Frame, c: Camera, view, proj, unjittered: Mat4, forward: Vec3, height: f32) {
	right := Vec3{view[0, 0], view[0, 1], view[0, 2]}
	up := Vec3{view[1, 0], view[1, 1], view[1, 2]}
	// With clip w = a z + b, the view-space xy of the point at linear depth d
	// that projects to ndc solve M xy = (b ndc - c3) + d (c2 - a ndc): affine
	// in ndc, for a perspective, a parallel or an off-center projection alike.
	det := proj[0, 0] * proj[1, 1] - proj[0, 1] * proj[1, 0]
	g0 := (right * proj[1, 1] - up * proj[1, 0]) / det
	g1 := (up * proj[0, 0] - right * proj[0, 1]) / det
	a, b := proj[3, 2], proj[3, 3]
	c2 := g0 * proj[0, 2] + g1 * proj[1, 2]
	c3 := g0 * proj[0, 3] + g1 * proj[1, 3]
	v4 :: proc "contextless" (v: Vec3, w: f32) -> Vec4 {return {v.x, v.y, v.z, w}}
	f.eye_origin = v4(c.position - c3 - g0 * b + g1 * b, 0)
	f.eye_du = v4(g0 * (2 * b), 0)
	f.eye_dv = v4(g1 * (-2 * b), 0)
	f.ray_origin = v4(forward + c2 + g0 * a - g1 * a, 0)
	f.ray_du = v4(g0 * (-2 * a), 0)
	f.ray_dv = v4(g1 * (2 * a), 0)
	f.eye = v4(-forward, 0) if a == 0 else v4(c.position, 1)
	f.depth_plane = v4(forward, -linalg.dot(forward, c.position))
	pixel := 2 / (abs(unjittered[1, 1]) * height)
	f.footprint = {pixel * b, -pixel * a}
	f.detail_eye = {c.position.x, c.position.y, c.position.z, max(c.near, 0.001)}
	f.detail_footprint = {f.footprint.x, f.footprint.y, 0, 0}
	f.clip_plane = c.clip_plane
	f.layers = c.layers & LAYERS_ALL if c.layers & LAYERS_ALL != 0 else LAYERS_ALL
	if c.own != 0 {
		f.layers |= (c.own_hidden & LAYERS_ALL) << 16
		f.own = u32(c.own) | u32(clamp(c.fade, 0, 1) * 65535 + 0.5) << 16
	} else {f.own = 0}
}

// A transform without its translation: a view matrix, or what carries one,
// for points taken from the eye.
@(private)
matrix_from_eye :: proc "contextless" (m: Mat4) -> Mat4 {
	m := m
	m[0, 3], m[1, 3], m[2, 3] = 0, 0, 0
	return m
}

// The planes of the frustum of a view-projection matrix that takes a point
// from the eye, as planes of the places relative to the origin.
@(private)
frustum_from_eye :: proc(view_projection: Mat4, eye: Vec3) -> [6]Vec4 {
	planes := transmute([6]Vec4)mm.frustum_from_matrix(view_projection)
	for &plane in planes {plane = origin_plane(plane, -eye)}
	return planes
}

// A plane (normal, distance) of a space, in the one `to` carries it to: inverse is that of `to`.
@(private)
plane_carried :: proc "contextless" (plane: Vec4, inverse: Mat4) -> Vec4 {
	return linalg.transpose(inverse) * plane
}

@(private)
point_carried :: proc "contextless" (m: Mat4, p: Vec3) -> Vec3 {
	v := m * Vec4{p.x, p.y, p.z, 1}
	return v.xyz
}

@(private)
vector_carried :: proc "contextless" (m: Mat4, p: Vec3) -> Vec3 {
	v := m * Vec4{p.x, p.y, p.z, 0}
	return v.xyz
}

// Low-discrepancy sub-pixel offsets for TAA (Halton bases 2 and 3).
@(private)
halton :: proc "contextless" (index, base: u32) -> f32 {
	f: f32 = 1
	r: f32 = 0
	i := index
	for i > 0 {
		f /= f32(base)
		r += f * f32(i % base)
		i /= base
	}
	return r
}

@(private)
TAA_JITTER_PHASES :: u32(16)

// The offset of a frame in a sequence of phases, in pixels: Halton (2, 3).
taa_jitter :: proc "contextless" (frame: u64, phases: u32) -> Vec2 {
	i := u32(frame % u64(max(phases, 1))) + 1
	return {halton(i, 2) - 0.5, halton(i, 3) - 0.5}
}

// The phases of the jitter of a temporal upscaler: 8 at the output size,
// times the square of how much smaller the view is drawn.
upscale_jitter_phases :: proc "contextless" (width, output_width: u32) -> u32 {
	if width == 0 {return 1}
	ratio := f32(output_width) / f32(width)
	return max(u32(8 * ratio * ratio), 1)
}
