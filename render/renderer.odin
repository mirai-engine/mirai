// Package render is Mirai's GPU renderer. It only talks to the GPU through
// package rhi, so it runs unchanged on Vulkan and Metal.
//
// Frame graph (all GPU work, recorded every frame):
//   upload      dirty instances/materials/lights/TLAS through the frame ring
//   cull        compute frustum culling -> indexed indirect draws + stats
//   gbuffer     indirect raster of the materials: base color + metallic,
//               normal + roughness, emission + occlusion, motion, linear depth
//   lighting    sun + local lights with ray traced shadows (RIS above budget),
//               reflected by the diffuse and GGX specular lobes of each pixel
//   ddgi        probe batch: trace -> irradiance/distance blend -> relocate
//   contact     short traced rays that darken the probe volume at contact
//   composite   direct + diffuse and specular indirect + emission, debug views
//   translucent blended surfaces: the nearest ones of each pixel as layers,
//               the ones behind them forward and back to front
//   glass       the layers once per pixel: lights, refraction
//   exposure    histogram of the luminance of the image, then the exposure the view adapts to
//   tonemap     exposure and PBR Neutral (sRGB) into the window-sized LDR target
//   ui          editor overlay (alpha blended)
//   present     LDR -> swapchain
package mirai_render

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:reflect"
import "core:slice"
import "core:sync"
import "core:thread"
import "core:time"
import "mirai:asset"
import "mirai:std/base"
import "mirai:std/jobs"
import mm "mirai:std/math"
import "mirai:rhi"
import "mirai:render/abi"

Trace_Mode :: enum u8 {Auto, Software, Hardware}

// Rays are traced by software only on Vulkan: Metal traces them by hardware
// alone, and its shaders have no code of the stages of the software tracer.
SOFTWARE_TRACER :: rhi.SHADER_FORMAT != .Msl

// Every effect has an explicit budget so cost scales with settings, not scene
// size alone.
Settings :: struct {
	gi_enabled:           bool,
	trace_mode:           Trace_Mode,
	resolution:           u32,    // the lines the views of the window aim for together, as a fraction of the lines they span, never above one pixel per point nor under RENDER_SCALE_MIN of one: the cost per pixel does not grow with the output; 0, automatic: render_scale of the lines they span (resolution_auto); RESOLUTION_NATIVE: the lines they span
	render_scale:         f32,    // of the lines of points views span, the share the automatic resolution draws, RENDER_SCALE_MIN to 1
	media:                Media_Quality, // the size of the cells of the media of a view (media_grid)
	taa:                  bool,   // temporal anti-aliasing / upscaling to the window resolution
	geometry_detail:      f32,    // the error a level of a chain may have, in metres per metre between the eye and the chain, the same in every view and wherever it looks (cut.slang); 0: always the finest
	frame_budget_ms:      f32,    // the time on the GPU a frame of the window should take: past it the views draw less of their targets (dynamic_resolution.odin), while the image is resolved in time (taa). 0: they draw all of them
	dynamic_least:        f32,    // under a frame budget, the least share of each side of their targets the views draw, DYNAMIC_LEAST_MIN to 1; DYNAMIC_SHOWN_LEAST of what they are shown at is the least of all (dynamic_resolution_least)
	probe_spacing:        f32,    // metres between the probes of the first cascade; each next one doubles it
	probe_grid:           u32,    // probes of a cascade along x and z (half that along y), even, 4 to PROBE_GRID_MAX
	probe_cascades:       u32,    // cascades of probes around the camera, 1 to VOLUME_CASCADES_MAX
	probe_rays:           u32,    // rays of a probe (multiple of 32, at most 256)
	probe_budget:         u32,    // probes traced at most per frame
	gi_max_distance:      f32,    // the farthest the view through glass goes, in meters
	light_budget:         u32,    // shadow rays of a point that traces its own (glass, overlays, the other side of a surface that lets light through; probes take theirs from it), each to a light or to a group of far ones that stands for them (at most LIGHT_CUT_MAX)
	direct_samples:       u32,    // samples of the direct light of a pixel, spread over the lights by what each gives it, one of them traced through the whole scene (1 to DIRECT_SAMPLES_MAX)
	direct_half_resolution: bool, // the samples of the direct light are taken at one pixel of each 2x2 and the filter takes them to the others by their surfaces
	texture_max_size:     u32,    // larger images are loaded at the first mip level that fits
	texture_pool_megabytes: u32,  // GPU memory for textures; past it they load without their largest levels (0: device limit only)
	geometry_memory:      u64,    // the most the levels of the meshes out of their roots take of the vertex pool as they come for what the views ask (levels.odin); 0: a share of the memory of the device
	sun_shadows:           bool, // rays go to the sun; off, it lights everything it faces
	local_shadows:         bool, // local lights trace shadows. Off puts them in the shadowless lists.
	contact_shadows:       bool, // the sun is darkened by a short march over the depth of the view toward it, which grounds what the maps and the rays do not hold, such as grass scattered on the GPU (direct_filter.comp)
	sun_distance:          f32,  // metres from the eye, across its light, the shadows of the sun reach in a view with its levels (shadow_sun_levels): every level is drawn again each frame, so what they hold is what a frame costs, and the atlas of a view holds as many as reach it (shadow_atlas_shape); past them the sun reaches a point whole. 0: as far as the scene and the camera
	glass_layers:          u32,  // nearest blended surfaces of a pixel lit once per pixel with refraction (1 to GLASS_LAYERS_MAX); the ones behind are drawn forward
	sun_radius:           f32, // angular radius of the sun, radians
	ground_chunks:        u32, // chunks of terrain that keep the color of their ground at once (ground.odin), up to GROUND_CHUNKS_MAX: GROUND_CHUNK_BYTES each
	wind_distance:        f32, // metres from the eye within which what a vertex hook sways in the wind moves (Gpu_Frame.cut.z); 0: the wind moves nothing
	contact_occlusion:    bool, // the light of the probe volume is darkened where surfaces meet (contact.comp) and gathered at the points of the direct light; off, each pixel takes the volume as it is (composite.comp)
	subsurface:           bool, // the light under a surface with a subsurface spreads across the view (subsurface.comp); off, no pass of it runs and it is lit as its base
	subsurface_coarse:    bool, // the spread takes half the taps over the same width
	detail_rays:          bool, // contact occlusion traces short rays, which see what the view does not show, besides searching the depth of the view (contact.comp), and the sun through what lets light through traces rays at its points, which take what it crosses; off, the depth of the view alone and the maps of the sun (direct_filter.comp), at a cost that does not grow with the scene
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
	gi_enabled = true, trace_mode = .Auto, resolution = RESOLUTION_NATIVE, render_scale = 1, media = MEDIA_QUALITY_DEFAULT, taa = true, geometry_detail = 0.008,
	probe_spacing = 1.0, probe_grid = 16, probe_cascades = 6, probe_rays = 128, probe_budget = 640,
	gi_max_distance = 1e4, sun_shadows = true, light_budget = 8, direct_samples = 15,
	local_shadows = true, contact_shadows = true, contact_occlusion = true, subsurface = true,
	texture_max_size = 2048,
	texture_pool_megabytes = 1024,
	glass_layers = 1,
	sun_radius = SUN_RADIUS,
	ground_chunks = 16,
	wind_distance = 120,
	detail_rays = true,
}

// The sun as seen from the Earth: 0.27 degrees.
SUN_RADIUS :: f32(0.0047)
// The samples of the direct light of a pixel at most (direct_samples.slang).
DIRECT_SAMPLES_MAX :: u32(127)

// Conservative budgets for software rasterizers (lavapipe, SwiftShader).
CPU_DEVICE_SETTINGS :: Settings{
	gi_enabled = true, trace_mode = .Auto, resolution = 360, render_scale = 1, media = {pixels = 16, slices = 64, far_slices = 16, megabytes = 16}, taa = true, geometry_detail = 0.008,
	probe_spacing = 1.5, probe_grid = 12, probe_cascades = 3, probe_rays = 64, probe_budget = 64,
	gi_max_distance = 1e4, sun_shadows = true, light_budget = 4, direct_samples = 7,
	local_shadows = true, contact_shadows = true, contact_occlusion = true, subsurface = true,
	texture_max_size = 1024,
	texture_pool_megabytes = 256, geometry_memory = 128 << 20,
	glass_layers = 1,
	sun_radius = SUN_RADIUS,
	ground_chunks = 4,
	wind_distance = 30,
	detail_rays = false,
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
	focus:                f32,  // metres ahead of position along forward to what it looks at (the pivot of an orbit camera): the probe volume of the first view centres there; 0: on position
}

// Where the light the renderer gathers around a camera centres: its focus.
@(private)
camera_focus :: proc "contextless" (c: Camera) -> Vec3 {
	length := math.sqrt(c.forward.x * c.forward.x + c.forward.y * c.forward.y + c.forward.z * c.forward.z)
	if c.focus <= 0 || length < 1e-8 {return c.position}
	return c.position + c.forward * (c.focus / length)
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

// How the display shows the exposed image: each one shows the card its meter
// takes as average as DISPLAY_GRAY, so a scene keeps its brightness with
// either; they differ in its colors (display.md#display-transform).
Display_Transform :: enum u8 {
	PBR_Neutral, // Khronos PBR Neutral: the colors of materials as authored up to their highlights, which roll off toward white
	AgX,         // AgX as Blender shows it by default: highlights roll off to white over more stops, bright saturated light keeping its hue on its way there; midtones lose contrast and chroma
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
// The input of the AgX curve the card takes (agx of display.slang).
AGX_CARD :: abi.AGX_CARD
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

// What a pose traced by hardware asks of its deformable BLAS in a frame:
// its first build, a refit over the moved vertices, or a build again every
// SKIN_REBUILD_INTERVAL refits (pose_blas_select).
Pose_Blas :: enum u8 {New, Refit, Rebuilt}

// Native ray structure operations recorded in the frame.
Ray_Builds :: struct {
	pose_blas: [Pose_Blas]u32,
	tlas:      u32,
	tlas_refit: u32,
}

Stats :: struct {
	frame:             u64,
	views_reused:      u64, // submitted frames that composed the UI over a kept view
	backend:           rhi.Backend,
	device_name:       string,
	device_type:       rhi.Device_Type,
	hardware_rt:       bool,
	render_width:      u32, // device pixels the views of the window draw the scene at together (renderer_window_views)
	render_height:     u32,
	instances:         u32,
	tlas_instances:    u32, // entries of the structure rays walk: of the native TLAS, or references of the software tree
	ray_builds:        Ray_Builds, // of the last frame: the native builds the renderer asked of the device
	visible_instances: u32,
	culled_instances:  u32, // outside the frustum
	occluded_instances: u32, // hidden by the depth pyramid
	visible_triangles: u32,
	visible_clusters:  u32,
	visible_kinds:     [Draw_Kind]Visible_Kind, // of the frame two frames ago, by kind of instance
	tested_kinds:      [Draw_Kind]Visible_Kind, // what its cull tested: instances, and the clusters the cuts of those visible gave, with their triangles
	rastered_triangles: [Draw_Kind]u32, // of the triangles of the clusters it drew, those its raster drew (raster_triangles by kind)
	small_triangles:   [Draw_Kind]u32, // of the triangles of the clusters it drew, those whose box spans less than a pixel each way
	commands:          rhi.Pass_Commands, // of the frame two frames ago: draws, dispatches and pipeline binds that reached the GPU (Gpu_Timing.commands splits them by pass)
	pipelines_compiled: u32, // pipelines the device compiled since the frame before, which the pipeline store did not hold
	host_memory:       int, // resources of GPU memory the device placed in system memory because device memory was full (rhi.Device_Stats.host_memory)
	transient_bytes:   u64, // of the last frame: the transient memory it took from its ring (rhi.frame_alloc), of transient_ring_bytes
	transient_ring_bytes: u64,
	visible_late:      Visible_Kind, // of those, what phase 1 of the occlusion drew
	cull_dropped:      [Cull_List]u32, // what passed the capacities of the lists of the cull, which then grow
	raster_vertices:   u32, // the vertices the raster of the visibility target drew, of abi.RASTER_VERTEX_WORDS each
	raster_triangles:  u32, // and its triangles, of those the cull found visible (visible_triangles): three indices and a word each
	raster_deferred:   u32, // the clusters a round of it left to the next, their lists full; 0 once the lists hold a frame in a round
	// While resolve_counted, what the resolve of the G-buffer of the last
	// view culled shaded: each pixel of a triangle once, the lanes of their
	// quads that ran only for derivatives, and the quads whose triangles do
	// not continue one another that a program evaluated again, once per triangle.
	resolved_pixels:   u32,
	resolve_helpers:   u32,
	resolve_quads_again: u32,
	meshes:            u32,
	triangles:         u64,
	materials:         u32,
	textures:          u32,
	texture_bytes:     u64,
	view_target_bytes: u64, // the GPU memory of the targets of the views drawn into textures, which the pool of the textures gives up
	geometry_bytes:    u64, // the GPU buffers of the pools of the geometry and of the table of meshes
	geometry_free:     u64, // of the pools: the bytes of the free ranges between their meshes
	geometry_free_largest: u64, // the bytes of the largest of those ranges
	ray_bytes:         u64, // the GPU memory of the acceleration structures
	level_bytes:       u64, // of the vertex pool, those of the levels of the meshes out of their roots (levels.odin)
	level_memory:      u64, // what level_bytes may reach: Settings.geometry_memory, or a share of the device
	levels_requested:  u32, // of the last frame: the levels the views, the batches and the ray cuts asked for that were not there
	levels_loaded:     u32, // the levels it loaded
	level_loaded_bytes: u64, // the bytes of their blocks, which the publication copies to the vertex pool
	levels_evicted:    u32, // the levels that left the pools to others
	levels_waiting:    u32, // the levels asked for that waited for the next frames
	textures_reduced:  u32, // held without the largest levels the frames sample, to fit the pool
	textures_pending:  u32, // streamed, whose levels are not yet those the frames sample
	lights:            u32,
	light_sets:        u64, // since the renderer began: lights came, went or changed kind, and the light tree was built for them again
	probes:            u32,
	probes_per_frame:  u32,
	probes_traced:     u32, // in the frame two frames ago
	probe_rays_traced: u32, // rays those probes traced: of one that keeps nothing of its rays, and those a change crossed (probe_hits.slang)
	probe_hits_lit:    u32, // hits they took the direct light of: of those rays, and where the lights of a kept hit changed
	rays_per_frame:    u64,
	gpu_ms:            f32, // of the last frame the GPU finished
	ev100:             f32, // the main view is exposed at, before its compensation: what its meter took, as read back, or what its camera gives
	view_ev100:        [VIEW_CAPACITY]f32, // per-view EV100 before compensation for each active window view
	view_ev100_count:  int, // number of active window views recorded in view_ev100
	exposure_settling: bool, // its auto exposure: nothing of its generation read back yet, or still coming to what it meters
	timings:           []rhi.Gpu_Timing,
	waits:             rhi.Frame_Waits, // part of cpu_begin_ms
	// Time of the calling thread in the parts of the last frame, in ms.
	cpu_prepare_ms:    f32, // geometry commit, capacities and targets
	cpu_begin_ms:      f32, // all of rhi.frame_begin, including slot cleanup and setup
	cpu_record_ms:     f32, // uploads and the commands of every pass
	cpu_end_ms:        f32, // rhi.frame_end: submit and present
	generated:         bool, // the frame drew an image the window shows before its own (frame generation)
	shadow:                 Shadow_Stats, // of the frame two frames ago: what the maps of its views drew
	shadow_rows:            [abi.SHADOW_SUN_MAPS]Shadow_Map_Stats, // and of them what each level of the sun drew in the last view that drew maps
	light_lists:            Light_List_Stats, // of the frame two frames ago: the lists of the lights without shadows of the cells of the grid
	ui_vertices_dropped:    u32, // of the last frame: UI vertices beyond the capacity
	ui_shapes_dropped:      u32,
	ui_layers_dropped:      u32,
	debug_vertices_dropped: u32, // of the last frame: debug line vertices beyond the capacity
	counters:               []Extension_Counter, // what the passes of extensions counted two frames ago (pass_counters)
	// What the renderer could not do in the last frame and why, and how to
	// avoid it; empty when nothing failed.
	problem:                string,
}

// One per stage: the tracer of its rays and the constants of its shaders
// (`//! constant`) make the pipelines a frame asks for (pipeline_of).
Pipeline_Id :: enum {
	Postprocess_Copy, Postprocess_Hdr, Postprocess_Ldr, Cull, Cull_Clusters, Cull_Bins,
	Cull_Stats_Fold, Bc_Reassemble, Cluster_Draws, Tlas_Batches,
	Raster_Round, Raster_Programs, Raster_Vertices, Raster_Vertices_Shadow, Raster_Starts, Raster_Triangles, // what the raster of the visibility target draws of the visible clusters, and the maps of the shadows of theirs, a round at a time (raster_lists.slang)
	Cull_Cost, Raster_Vertices_Cost, Raster_Vertices_Shadow_Cost, Shadow_Clusters_Cost,
	Cost_Pixels, Translucent_Cost,
	Light_Grid_Count, Light_Grid_Fill, Light_Grid_Weights, // the passes of the grid of the lights (light_grid.comp)
	Direct_Classify, // the classes of the tiles of the pixels of a view for direct_filter (direct_classify.comp)
	Dynamic_Lights, // the grid of the lights extensions write on the GPU (dynamic_lights.comp)
	Direct_Maps, Direct_Rays, Direct_Samples, Direct_Points, Direct_Spread, Direct_Filter, Shade,
	Ddgi_Trace, Ddgi_Light, Ddgi_Irradiance, Ddgi_Distance, Ddgi_Keep,
	Ground_Bake, // the color of the ground of a chunk (ground.odin)
	Ddgi_Transfer, Ddgi_Relocate, Ddgi_Select, Ddgi_Touch, Ddgi_Mark, Contact, Composite, Subsurface, Temporal_Sheet, Temporal_Mask, Taa, Hiz,
	Exposure_Histogram, Exposure_Adapt, Tonemap, Tonemap_Wide, Ui, Thumbnail, Thumbnail_Values,
	Impostor, Preview_Backdrop, Blit, Highlight, Highlight_Filter,
	Translucent,
	Decal, Decal_Emissive, // the decals of the scene (decals.odin): their pass without and with the emission target
	Shadow_Receivers, Shadow_Maps, Shadow_Clusters, Shadow_Map, Shadow_Map_Tested, // what the receivers of a view read of the maps of the sun, the cull of the maps by batch and instance and by cluster, the draws of the triangles their lists hold, those of masked materials apart
	Glass_Layer, Glass_Layer_Layers, Glass_Filter, Glass, Glass_Light, Glass_Mapped, Glass_Points, Glass_Levels, Glass_Inside,
	Glass_Overflow, // what lies past the glass layers, lit, where the layers draw the lit blends (translucent.frag with lit)
	Distortion, // the lit image displaced by what the Blend stage drew into the distortion target (distortion.odin)
	// The raster of the visibility target by raster bin (RASTER_BIN_*), then the same of a view with a clip plane.
	Visibility, Visibility_Two_Sided, Visibility_Tested, Visibility_Tested_Two_Sided,
	Visibility_Clip, Visibility_Two_Sided_Clip, Visibility_Tested_Clip, Visibility_Tested_Two_Sided_Clip,
	Program_Depth, Program_Depth_Plain, Program_Depth_Layers, // the depth of the Surface program of each pixel, which its resolve tests, in the pass of each Resolve*
	Resolve, Resolve_Plain, Resolve_Layers, // the G-buffer from the visibility target: with the reflectance target, without it, with the layers target
	Resolve_Sparse, // only the draw of rows without a Surface program writes layers
	Program_Depth_Compact, Resolve_Compact, Resolve_Nested_Compact,
	Resolve_Nested, Resolve_Nested_Plain, Resolve_Nested_Layers, // the same of the nested views of a view
	Rest, // where the vertex hook moved each pixel from where it rests (rest.comp)
	Ui_World, Ui_Program, Ui_Program_World, Ui_Thumbnail, Ui_Thumbnail_World,
	Ui_Composite, Ui_Blur, Debug_Lines, Debug_Triangles,
	Skin, Pose_Bounds, Pose_Tangents_Accum, Pose_Tangents_Resolve, Skin_Triangles, Skin_Refit,
	Nested_Prime, Nested_Reflectance, // of the nested views of a view
	Debug_Views,
	History_Scale,
	Air_Transmittance, Air_Scattering, Air_Sky, Air_Aerial,
	Depth_Probe, Ui_Particles,
	Points,
	Overlay_Alpha, Overlay_Additive, Overlay_Multiply, // the layers of an instance by their blend (overlays.odin)
}

// A pipeline of a stage that traces rays, or of one with constants: the
// tracer it is made for (Any: one that traces none) and its constants.
@(private)
Pipeline_Variant :: struct {
	id:        Pipeline_Id,
	rays:      Pipeline_Rays,
	constants: rhi.Shader_Constants,
	pipeline:  rhi.Pipeline,
	state:     Variant_State,
}

// Asked: of the pipeline thread, or made; Refused: the device did not make
// it, and it is not asked again until the shaders change.
@(private)
Variant_State :: enum u8 {None, Asked, Refused}

// Variants a renderer holds at most.
@(private)
PIPELINE_VARIANTS :: 64

// The textures of the targets of a view whose contents live within its
// frame: the view writes each before it reads it, and nothing reads them once
// it is recorded. Views are recorded one after another, so those of one size
// share them (shared_target), as the resources of a pipeline that are never
// in use at once share memory; those that live within one stage of the frame
// share a heap with those of the other stages too (targets.odin). Only
// textures: targets_frame reads a group as a list.
Frame_Targets :: struct {
	depth:                   rhi.Texture,
	visibility:              rhi.Texture, // R32 uint: the triangle nearest at each pixel (visibility.slang)
	program_depth:           rhi.Texture, // the depth of the Surface program of each pixel, which its resolve tests (vis_classify.frag)
	albedo:                  rhi.Texture,
	surface:                 rhi.Texture, // evaluated F0 as sRGB, encoded F90 in alpha; made when the scene first needs it
	using layer_targets: struct {
		layers:                  rhi.Texture, // material layers at the width the view needs (gbuffer.slang)
		other_layers:            rhi.Texture, // the other width, once the view has needed both
	},
	instance:                rhi.Texture, // R32 uint: the instance that drew each pixel + 1, while the shaders ask for it (Frame_Layout.instance_ids)
	rest:                    rhi.Texture, // RG32 uint: where the vertex hook moved each pixel from where it rests (gbuffer.slang), while a batch gives it values
	post_hdr,post_ldr:        [2]rhi.Texture, // transient targets of the PostProcess stack (targets.odin)
	normal:                  rhi.Texture,
	emission:                rhi.Texture,
	motion:                  rhi.Texture,
	linear_depth:            rhi.Texture,
	direct:                  rhi.Texture,
	display:                 rhi.Texture, // composite output shown by tonemap (debug views)
	scene_copy:              rhi.Texture, // a copy of display that a pass reads while it writes display: what a layer of glass is drawn over, with the levels that blur it (glass_levels.comp), and what distortion displaces (distortion.odin); made on first refraction or distortion
	distortion:              rhi.Texture, // RGBA16 float: how far the Blend stage displaces each pixel of display, in uv, and the depth of what displaces it by weight (pass_distortion_begin); made while the view distorts
	distortion_source:       rhi.Texture, // while a wet layer still needs the original scene copy
	subsurface:              [2]rhi.Texture, // of the pixels with a subsurface, the light to spread and that light spread across the view (subsurface.comp); made when the view first shows one
	nested_depth:            rhi.Texture, // the depth buffer of the nested views, which draw only the pixels their mask gave them
	views:                   rhi.Texture, // R8 uint: 1 + the nested view of each pixel, 0 the view itself (pass_nested_add)
	using contact_targets: struct {
		contact:                 rhi.Texture, // RG32 float: the irradiance of the probe volume by the contact occlusion and the light around the specular lobe at each point, packed (contact.comp)
		contact_back:            rhi.Texture, // RG32 float: the back-side irradiance and the light around the coat, as contact; made when the view first shows what lets light through
	},
	// What the decals give the surface of each pixel (decals.odin): transient targets (targets.odin).
	using decal_targets: struct {
		decal_color:             rhi.Texture,
		decal_normal:            rhi.Texture,
		decal_surface:           rhi.Texture,
		decal_emission:          rhi.Texture, // while a decal emits
	},
	using direct_targets: struct {
		direct_blockers:         rhi.Texture, // what stopped the ray each pixel traced for its direct light (direct_rays.comp)
		direct_samples:          rhi.Texture, // at each point (direct_points of direct_samples.slang), the light of the local lights with nothing in the way over its reflectance, and the part of it that got there
		direct_sun:              rhi.Texture, // at each point, how much of the sun gets there
		direct_depth:            rhi.Texture, // at each point, its linear depth (0 for none) and the radii of the penumbrae of the sun and of the local lights
		direct_points:           rhi.Texture, // what the window of the samples gives each point (direct_points.comp), its part spread over its penumbra (direct_spread.comp)
		direct_sun_points:       rhi.Texture, // the same of the part of the sun
		direct_spread:           rhi.Texture, // those parts spread along the rows (direct_spread.comp)
		direct_marks:            rhi.Texture, // 1 where a sample of the direct light met what changed, for TAA
	},
}

Targets :: struct {
	width, height:           u32, // internal 3D resolution: what this frame draws of the targets, from their top-left corner (dynamic resolution, Renderer.dynamic_resolution)
	full_width, full_height: u32, // what the targets at the internal resolution are made at: the most a frame draws of them
	output_width:            u32, // window resolution (LDR + UI)
	output_height:           u32,
	resolved_width:          u32, // what TAA resolves the image to and Post works at: a pixel per point of the output, never under the scene's size; the tonemap takes it to the output, under the UI of the output's pixels
	resolved_height:         u32,
	using frame:              Frame_Targets,
	taa:                     [2]rhi.Texture, // history at the resolved size
	taa_frames:              [2]rhi.Texture, // the frames the history of each of its pixels holds
	taa_valid:               bool,
	hiz:                     [2]rhi.Texture, // depth pyramids: this frame / last frame
	hiz_levels:              u32,
	hiz_valid:               bool, // the previous pyramid holds last frame's depth
	contact_scale:           u32, // the pixels across a point of contact
	transient:               int, // 1 + the heap of Renderer.transients its transient targets are in (targets.odin); 0: none
	ldr:                     rhi.Texture,
	generated:               rhi.Texture, // the image shown before ldr, while the pipeline generates frames: made with the first one
	ui_layers:               [UI_LAYER_DEPTH_CAPACITY]rhi.Texture,
	ui_blur:                 [2]rhi.Texture,
	highlight:               rhi.Texture, // editor selection mask: level and depth of highlighted surfaces
	highlight_depth:         rhi.Texture,
	shadow_atlas:            Shadow_Atlas,
	highlight_filtered:      rhi.Texture, // premultiplied editor coat, window-point resolution
	highlight_width, highlight_height: u32,
	gi_given:                rhi.Texture, // what a custom pass writes as Gi in place of the Indirect stage (Render_Resource.Gi); made when one first does
	needs_clear:             bool,
	glass:                   [GLASS_LAYERS_MAX]Glass_Layer,
	glass_count:             int,  // of those, the ones backed (transient_key): the most the view drew
	glass_materials:         bool, // the layers back the material layers of blended instances (Glass_Layer.layers)
	glass_wet:               bool, // the view has composited effects behind a water surface
	glass_effect:            rhi.Texture, // filtered background during blending, then the effect alone
	glass_zbuffer:           rhi.Texture,
	glass_points:            rhi.Texture, // the light of a layer of glass at one point of each 2x2 pixels (glass_points.comp)
	glass_probes:            rhi.Texture, // the light of the probe volume at those points (glass_probes_texel), made with the layers
	distorted:               bool, // the frame before of the view drew distortion: it keeps its targets
	direct_scale:            u32, // the pixels across a point of the direct targets
	direct_tiles:            rhi.Buffer, // point tiles for shadows, then pixel tiles for each material class
	reactive:                rhi.Texture, // the share of each pixel the Blend stage and additive materials drew over: TAA keeps less of its history there
	composition:             rhi.Texture, // RG8, total coverage and the nearest sheet's share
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
	worlds:                int, // worlds whose light it keeps, the one shown included (world_light.odin), 1 to WORLDS_MAX; 0: WORLDS_DEFAULT
	jobs:                  ^jobs.Job_System, // the levels of streamed meshes decode in its jobs, from the thread of its owner; nil: on the calling thread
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
	// editor and a game leave Previews, Debug, Glass and Decals, but what a shipped
	// game's assets draw.
	later:                 Render_Features,
	// Only screen UI over black, as a window that holds no scene (a project
	// launcher): it makes the pipelines of the UI alone (pipeline_ui), traces
	// no rays, has no features and every frame is Frame_Desc.ui_only.
	ui_only:               bool,
	// The texts of the lists of pipeline keys the runs of the project bound
	// (pipeline_keys.odin, renderer_pipeline_keys): it starts with those and
	// leaves the generic stages no key holds to the threads. None that is a
	// list: it starts with every stage, as it always did.
	pipeline_keys:         []string,
}

// The optional parts of the renderer (abi.Render_Feature).
Render_Feature :: abi.Render_Feature
Render_Features :: abi.Render_Features

// What one frame draws besides the scene.
// A camera that chooses, in place of the views of the window, the detail
// they draw: the levels of the meshes, the cuts rays trace and the levels of
// the textures. In a frame no window shows (a capture of what it shows) it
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
	// not shown: nothing reaches the window, and the probe volume keeps the
	// light of the world that is.
	offscreen: bool,
	// With offscreen: textures stream for what this frame sees, as for the
	// views of the window, until the next frame the window shows.
	streamed: bool,
	// With offscreen: the probe volume of the world shown gathers light as for a
	// frame of the window, without presenting or moving the origin.
	settle_gi: bool,
	// A texture the finished image is also copied into, the size of the
	// frame: the shared texture of a player another process shows.
	output: rhi.Texture,
	// Only the screen UI over black: what covers the scene (the editor while
	// its viewport shows the players of a game on the network) saves drawing it.
	ui_only: bool,
	on_demand: bool, // the previous presentation may stand while the view and screen UI are still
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
	resources_size:[6]u32, // the sizes of the targets the resources were made for
	resources_ready, resources_generate:bool,
	resources_frames:u32, // the frames drawn since its resources hold a history
	extension_textures:[EXTENSION_TEXTURE_CAPACITY]Extension_Texture, // of pass_texture_shape
	prev_view_proj:Mat4, // from prev_eye, as Gpu_Frame.prev_view_proj
	prev_eye:Vec3,
	prev_jitter:Vec2,
	prev_slot:u8, // the local view of the previous camera
	prev_resolution:Vec2, // what the frame before drew of the targets at the internal resolution, pixels
	has_previous:bool,
	generated:bool, // the frame being recorded generated the image shown before its own (Targets.generated)
	frames:u64, // it was drawn: the turn of its histories
	turn:u64,   // frames drawn since its last discontinuity (view_camera_cut): the turn of its jitter and of the pixels that share a ray, so what follows a cut does not depend on what was drawn before it
	glass_dispatch:rhi.Buffer, // indirect dispatch of the glass shading passes
	dispatch_start:rhi.Buffer, // {0,1,1,0}: copied over an indirect dispatch whose groups in x the GPU counts, to start it each frame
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
    v.ev100_known=false
    v.exposure_settling=true
    v.prev_jitter={}
    t:=&v.targets
    t.taa_valid=false
    t.hiz_valid=false
}

Renderer :: struct {
	demand:          Frame_Demand,
	transfers:       ^Transfer_Report, // only during a recording
	device:          ^rhi.Device,
	allocator:       runtime.Allocator,
	profile:         ^base.Profile, // Renderer_Desc.profile
	settings:        Settings,
	highlight:       Highlight_Style, // the editor's outline levels
	outlines:        Highlight_Style, // the game's outline styles: none drawn until it sets them
	probe:           Instance_Probe,  // the instance whose cull the frames read back (renderer_probe_set)
	pipelines:       [Pipeline_Id]rhi.Pipeline, // of each stage that traces no rays, without constants
	variants:        [PIPELINE_VARIANTS]Pipeline_Variant, // the others (pipeline_of)
	variant_count:   int,
	pipeline_waiting: string, // the stage whose pass the frame skipped while its pipeline is made (Stats.problem)
	pipeline_problem: string, // the variants the device refused, in pipeline_problem_buffer
	pipeline_problem_buffer: [256]u8,
	program_misses:  [PROGRAM_MISSES]Program_Miss, // renderer_programs_missing
	program_miss_count: int,
	program_problem: string, // the last program drawn as what its stages were not compiled for, in program_problem_buffer
	program_problem_buffer: [512]u8,
	stages_missing: string, // the stages passes asked for that the shaders in use lack, in stages_missing_buffer, until the shaders are loaded again
	stages_missing_buffer: [256]u8,
	stages_wanted:  abi.Deferred_Stages, // of those the shaders in use left without code, what a call or a frame asked for since they were loaded (renderer_stages_lack)
	tracer_deferred: bool, // rays are traced by hardware while those of software that settings ask for come (tracer_lacking)
	tracer_waiting:  bool, // no tracer while they come, on a device without hardware rays: frames draw their UI alone
	program_problem_names: [96]u8,
	shader_codes:    [Shader_Id]rhi.Shader_Code,
	shader_assets:   Shader_Assets,
	embedded:        []u8, // the code of the shaders the executable embeds, decoded when it runs them
	embedded_programs:[len(PROGRAM_SHADERS)]rhi.Shader_Code, // PROGRAM_SHADERS with their code in embedded
	postprocesses:   Postprocess_List, // of the views that are no local view (Camera.slot 0)
	view_postprocesses:[VIEW_CAPACITY]Postprocess_List, // of each local view, by Camera.slot - 1
	programs:        Program_Catalog, // of the shaders in use, read when first asked for
	program_details: rhi.Buffer, // f32 metres of each Surface program by its id, POINTS_PROGRAM_CAPACITY of them (program_details)
	time,previous_time,delta_time:f32,
	blit_format:     rhi.Format,
	linear_sampler:  rhi.Sampler,
	point_sampler:   rhi.Sampler,
	material_sampler: rhi.Sampler,
	dummy_buffer:    rhi.Buffer,
	dummy_texture:   rhi.Texture,
	dummy_layers:    rhi.Texture, // in place of the layers target (RGBA32 uint) while there is none
	dummy_uint:      rhi.Texture, // in place of a one-channel uint texture (instance ids, the lists of the lights) while there is none
	dummy_views:     rhi.Texture, // R8 uint, in place of the views target of a view that has none
	dummy_rest:      rhi.Texture, // in place of the rest target (RG32 uint) while there is none
	dummy_back:      rhi.Texture, // in place of contact_back (RG32 float storage) while no layers are drawn
	dummy_volume:    rhi.Texture, // in place of a volume (the aerial perspective) while there is none
	dfg:             rhi.Texture, // the split-sum table of the specular lobe, in the entry DFG_TEXTURE of the texture table
	ltc:             rhi.Texture, // the inverse transforms of the GGX lobe (ltc_build), in the entry LTC_TEXTURE of the texture table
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
	stats_buffer:    rhi.Buffer,
	scratch_buffer:  rhi.Buffer, // what a pass writes and nobody reads
	light_changes:        rhi.Buffer, // Scene_State.changes of the frame, for the probes
	probe_hits:           Probe_Hits, // what the probes of ddgi keep of their rays, and the changes they check it against
	frame_changes:        Light_Changes, // those of this frame, for the views after the first
	frame_occluders:      Occluder_Changes, // Scene_State.occluders of this frame, for every view
	gi_warm_spread:       u32, // frames left of warm updates: of a world shown anew or a blackout (blackout.odin)
	light_frame:          u64,  // next probe update, starting at 1. Probe.frames reserves 0 for never.
	gi_warm:              bool, // the frames from the next gather the light of the world shown from nothing (ddgi_warm_frames)
	light_rescale:        f32,  // what the histories of the views and the probes hold, by it, is in the light scale of the scene (0: they are)
	world_key:            u64,  // the world the light of ddgi is of (scene_world)
	origin:               Vec3, // what every place the renderer keeps is relative to (origin.odin), a multiple of ORIGIN_STEP
	frame_views:          [VIEW_CAPACITY + TEXTURE_VIEW_CAPACITY]Frame_View, // those of the frame being recorded, relative to the origin
	frame_detail:         Frame_Detail, // of the frame being recorded, relative to the origin
	world_known:          bool, // scene_world named one
	world_kept:           bool, // the world shown is shown again with its light: the scene it is given before the next frame changes none of it
	world_switched:       bool, // the next frame follows another world: it keeps the delta time of the one before
	kept:                 [WORLDS_MAX - 1]World_Light, // the light of the worlds not shown
	kept_count:           int,
	ground:               Ground, // the color of the ground under what reads it (ground.odin)
	points:               Material_Points, // where the passes of a frame need a material program evaluated (points.odin)
	vertex_stages:        Program_Computes, // of surface_vertices__<program>.comp, which move the vertices of instances (displace.odin)
	raster_stages:        [Raster_Program]Program_Computes, // of raster_vertices__<program>.comp, which place the vertices of the batches a program moves (raster_program)
	sky_bakes:            Sky_Bakes, // the images of the skies Sky programs draw (sky_program.odin)
	program_graphics:     [PROGRAM_GRAPHICS_CAPACITY]Program_Graphics, // the raster stages of Surface programs (program_stages.odin)
	pipeline_thread:      ^Pipeline_Thread, // makes the variants of the stages, and the pipelines of programs with pipelines_async; nil: where they are asked for
	pipelines_async:      bool, // Renderer_Desc.pipeline_thread
	pipeline_log:         ^Pipeline_Log, // what became of each pipeline asked for (pipeline_log.odin); nil: no memory for it, or a candidate of a reload
	later:                Render_Features, // of Renderer_Desc.later, those no frame needed yet (renderer_feature)
	ui_only:              bool, // Renderer_Desc.ui_only
	features_ready:       Render_Features, // whose pipelines a frame needs are made, until the pipelines go
	features_tried:       Render_Features, // renderer_feature made, ready or not: asked once until the pipelines go
	features_making:      Render_Features, // of features_tried, those whose pipelines the threads were asked for and are not all in place (feature_ask)
	features_short:       Render_Features, // of features_making, those with pipelines no job was free for, asked for again when one is (feature_ask sets it either way)
	pipelines_started:    int, // the pipelines renderer_init made, those of programs included
	startup:              Startup_Screen, // while renderer_init makes the pipelines (renderer_startup_frame)
	stats_readback:  [rhi.MAX_FRAMES_IN_FLIGHT]rhi.Buffer,
	cost:            Cost_State, // the count of a frame by mesh and material a request asked for (cost.odin)
	ui_offscreen:    Ui_Offscreen_State,
	using main:      View_State, // the view of a frame that has one
	views:           [VIEW_CAPACITY]View_State, // those of a frame that has several
	view_count:      int,
	texture_views:   [TEXTURE_VIEW_CAPACITY]View_State, // those drawn into a texture, at each size they were
	texture_view_bytes: u64, // what their targets held of the GPU when the last frame ended (texture_views_count)
	shared_targets:  [SHARED_TARGET_CAPACITY]Shared_Target, // the targets of a frame of the views (targets_frame)
	transients:      [TRANSIENT_HEAP_CAPACITY]Transient_Heap, // the heaps of the targets of a frame the stages of the views share (targets.odin)
	shadow_state:    rhi.Buffer, // Gpu_Cull_State for the sun levels
	shadow_receivers: rhi.Buffer, // what the receivers of the view being drawn read of its sun levels (abi.SHADOW_RECEIVER_WORDS, shadow_receivers_record)
	nodes:           [FRAME_NODE_CAPACITY]Frame_Node, // what extensions record in the next frame (frame_node)
	node_count:      int,
	node_stages:     bit_set[Frame_Stage],
	node_uses:       bit_set[Render_Resource],
	lit_writes:      bit_set[Render_Resource],
	blend_reads_depth: bool, // some Blend node can draw behind a glass layer
	use_log:         rhi.Access_Log, // what the stage of a view being recorded reaches (uses.odin)
	resource_names:  [EXTENSION_RESOURCE_CAPACITY]u64, // of resource_declare, by Extension0 on: the hash of each name; 0: free
	eye_taken:       Vec3, // frame_eye_medium of the next frame
	solid_tops:      [SOLID_TOPS]Solid_Top, // frame_solid_top of the next frame
	solid_top_count: int,
	media:           [MEDIA_BODIES]Media_Body, // frame_media of the next frame
	media_count:     int,
	media_pattern:   Media_Pattern,
	media_band:      Media_Band,
	frame_eye:       Vec3, // Frame_Desc.camera.position of the frame drawn: the views drawn from it are in that medium
	plans:           [RENDER_PIPELINE_CAPACITY]Render_Plan, // of the pipelines asked for
	standard_pipelines: [Standard_Pipeline]Render_Pipeline_Handle,
	main_pipeline:   Render_Pipeline_Handle, // of the views of the window in the next frame; 0: Full
	direct_every:    bool, // direct_maps.comp lists every tile for the passes after it, the work the tests compare its lists with
	antialiasing:    [ANTIALIASING_CAPACITY]Antialiasing_Desc, // the techniques extensions offer for the next frame
	antialiasing_count: int,
	antialiasing_offered: [ANTIALIASING_CAPACITY]Antialiasing_Desc, // those they offered for the last frame
	antialiasing_offered_count: int,
	view_textures_made: u64,
	frame_layout:    Frame_Layout, // of the constants of a view in the shaders in use
	stage_pipelines: [STAGE_PIPELINE_CAPACITY]Stage_Pipeline, // of the stages of extensions, from the shaders in use
	extension_keys:  [EXTENSION_KEYS]Extension_Key, // of rows of stage_pipelines, as a list of keys writes them (pipeline_keys.odin)
	extension_key_count: int,
	pipeline_keys:   [dynamic]Pipeline_Key, // of the list it started with, for the features left for later (feature_ask); none once the shaders change
	extension_buffers: [EXTENSION_BUFFER_CAPACITY]Extension_Buffer, // of pass_buffer, by world
	counters:        Extension_Counters, // of pass_counters
	readbacks:       [EXTENSION_READBACK_CAPACITY]Extension_Readback, // of pass_readback, by world
	gbuffer_asked:   Gbuffer_Needs, // of frame_gbuffer_mesh for the next frame
	decal_emission_asked: bool, // of frame_decal_emission for the next frame
	dynamic_lights:  Dynamic_Lights, // of frame_dynamic_lights and pass_dynamic_lights_copy
	quad_indices:    rhi.Buffer, // the six of a quad, for the draws of pass_quad_indices
	scene:           Scene_State,
	textures:        Texture_State,
	budget:          Residency_Budget,
	ddgi:            Ddgi_State,
	hardware_rt:     bool,
	hardware_rt_verified: bool,   // the startup self-test passed
	hardware_rt_note:     string, // why hardware ray tracing is off (points into note_buffer)
	note_buffer:          [256]u8,
	window_width:    u32, // drawable in device pixels
	window_height:   u32,
	views_span:      [2]u32, // device pixels the views of the window span together, width and height, as the last frame laid them out; 0 before the first
	ui_scale:        f32, // device pixels per window point; the UI is authored in points
	pixel_density:   f32, // device pixels per native window coordinate
	frame:           u64,
	stats:           Stats,
	pipelines_compiled: int, // of rhi.Device_Stats, those made but not kept, at the last update_stats
	resolve_counted: bool, // the resolve counts what it shades (Stats.resolved_pixels), an atomic per wave
	submissions:     Gpu_Submissions,
	error_buffer:    [512]u8,
	error:           string,
	problem_buffer:  [1024]u8, // of Stats.problem
	tlas_buffer:     [512]u8,  // of tlas_problem
	tlas_problem:    string,   // the native TLAS that was not built; "" when it was
	reload_stop:     ^bool, // a candidate of a reload makes no more pipelines once it is set (renderer_shader_reload_begin)
	dynamic_resolution: Dynamic_Resolution, // what the views of the window draw of their targets (Settings.frame_budget_ms)
}

@(private)
set_error :: proc(r: ^Renderer, format: string, args: ..any) {
	r.error = fmt.bprintf(r.error_buffer[:], format, ..args)
}

UI_VERTEX_CAPACITY :: 524288
DEBUG_VERTEX_CAPACITY :: 131072
MATERIAL_ANISOTROPY :: abi.MATERIAL_ANISOTROPY

// ---------------------------------------------------------------- lifecycle

renderer_init :: proc(r: ^Renderer, desc: Renderer_Desc) -> bool {
	device, width, height, settings, assets := desc.device, desc.width, desc.height, desc.settings, desc.shaders
	r.device = device
	r.allocator = desc.allocator if desc.allocator.procedure != nil else context.allocator
	scene_ready := scene_init(r)
	r.scene.levels.jobs = desc.jobs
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
	r.material_sampler = rhi.sampler_create(device, {filter = .Linear, mip_filter = .Linear, address = .Repeat, anisotropy = MATERIAL_ANISOTROPY, name = "material"})
	r.dummy_buffer = rhi.buffer_create(device, {size = 256, usage = {.Storage}, name = "dummy"})
	r.cost.stand_in = rhi.buffer_create(device, {size = 256, usage = {.Storage}, name = "cost stand-in"})
	r.frame_layout = frame_layout_of(&r.shader_assets)
	r.dummy_texture = rhi.texture_create(device, {width = 1, height = 1, format = .RGBA16_Float, usage = {.Sampled, .Storage, .Color_Target}, name = "dummy"})
	r.dummy_layers = rhi.texture_create(device, {width = 1, height = 1, format = .RGBA32_Uint, usage = {.Sampled, .Color_Target}, name = "dummy layers"})
	r.dummy_uint = rhi.texture_create(device, {width = 1, height = 1, format = .R32_Uint, usage = {.Sampled, .Color_Target}, name = "dummy uint"})
	r.dummy_views = rhi.texture_create(device, {width = 1, height = 1, format = .R8_Uint, usage = {.Sampled, .Color_Target}, name = "dummy views"})
	r.dummy_rest = rhi.texture_create(device, {width = 1, height = 1, format = .RG32_Uint, usage = {.Sampled, .Storage}, name = "dummy rest"})
	r.dummy_back = rhi.texture_create(device, {width = 1, height = 1, format = .RG32_Float, usage = {.Sampled, .Storage}, name = "dummy back"})
	r.dummy_volume = rhi.texture_create(device, {width = 1, height = 1, depth = 2, format = .RGBA16_Float, usage = {.Sampled, .Storage}, name = "dummy volume"})
	r.stats_buffer = rhi.buffer_create(device, {size = size_of(Gpu_Cull_Stats), usage = {.Storage}, name = "cull stats"})
	// Also the counts of a cull no frame reads (the nested views).
	r.scratch_buffer = rhi.buffer_create(device, {size = u64(max(256, size_of(Gpu_Cull_Stats))), usage = {.Storage}, name = "scratch"})
	r.glass_dispatch = rhi.buffer_create(device, {size = GLASS_DISPATCH_SIZE, usage = {.Storage, .Indirect}, name = "glass dispatch"})
	r.dispatch_start = rhi.buffer_create(device, {size = 16, usage = {.Storage}, name = "dispatch start"})
	r.light_changes = rhi.buffer_create(device, {size = LIGHT_CHANGES_MAX * size_of(Vec4), usage = {.Storage}, name = "light changes"})
	feedback := textures_feedback_reserve(r, rhi.TEXTURE_TABLE_FIRST)
	r.kept_count = clamp(desc.worlds if desc.worlds > 0 else WORLDS_DEFAULT, 1, WORLDS_MAX) - 1
	r.light_frame, r.gi_warm = 1, true
	for &b in r.stats_readback {b = rhi.buffer_create(device, {size = size_of(Gpu_Cull_Stats), memory = .Readback, name = "stats readback"})}
	r.ui_capacity = desc.ui_vertex_capacity if desc.ui_vertex_capacity > 0 else UI_VERTEX_CAPACITY
	for &b in r.ui_buffers {b = rhi.buffer_create(device, {size = u64(r.ui_capacity * size_of(Ui_Vertex)), usage = {.Storage}, memory = .Upload, name = "ui vertices"})}
	r.ui_shape_capacity=desc.ui_shape_capacity if desc.ui_shape_capacity>0 else UI_SHAPE_CAPACITY
	r.ui_layer_depth=clamp(desc.ui_layer_depth,1,UI_LAYER_DEPTH_CAPACITY) if desc.ui_layer_depth>0 else UI_LAYER_DEPTH_CAPACITY
	for &b in r.ui_shape_buffers {b=rhi.buffer_create(device,{size=u64(r.ui_shape_capacity*size_of(Ui_Shape)),usage={.Storage},memory=.Upload,name="ui shapes"})}
	r.debug_capacity = desc.debug_vertex_capacity if desc.debug_vertex_capacity > 0 else DEBUG_VERTEX_CAPACITY
	for &b in r.debug_buffers {b = rhi.buffer_create(device, {size = u64(r.debug_capacity * size_of(Debug_Vertex)), usage = {.Storage}, memory = .Upload, name = "debug lines"})}
	if r.ui_shape_buffers[0]==0 || r.ui_shape_buffers[1]==0 || r.ui_buffers[0] == 0 || r.ui_buffers[1] == 0 || r.debug_buffers[0] == 0 || r.debug_buffers[1] == 0 || r.linear_sampler == 0 || r.point_sampler == 0 || r.material_sampler == 0 || r.dummy_buffer == 0 || r.cost.stand_in == 0 || r.dummy_texture == 0 || r.dummy_layers == 0 || r.dummy_uint == 0 || r.dummy_views == 0 || r.dummy_rest == 0 || r.dummy_back == 0 || r.dummy_volume == 0 || r.stats_buffer == 0 || r.scratch_buffer == 0 || r.glass_dispatch == 0 || r.dispatch_start == 0 || r.light_changes == 0 || !feedback {
		set_error(r, "renderer resources: %s", rhi.device_error(device))
		return false
	}
	dispatch_start := [4]u32{0, 1, 1, 0}
	if !rhi.buffer_upload_slice(device, r.dispatch_start, 0, dispatch_start[:]) {
		set_error(r, "dispatch start: %s", rhi.device_error(device))
		return false
	}
	@(static, rodata)
	white := [4]u8{255, 255, 255, 255}
	if !renderer_set_font(r, white[:], 1, 1) {return false}
	if !extension_counters_init(r) || !ui_offscreen_init(r) {return false}
	if !rhi.words_shader_set(device, &r.shader_codes[.Buffer_Words_Comp]) {set_error(r, "fills and copies of buffers: %s", rhi.device_error(device)); return false}
	if info.features.ray_query && !r.ui_only {
		verified, note := hardware_rt_self_test(r)
		r.hardware_rt_verified = verified
		r.hardware_rt_note = string(r.note_buffer[:copy(r.note_buffer[:], note)])
	}
	when !SOFTWARE_TRACER {
		if !r.hardware_rt_verified && !r.ui_only {
			set_error(r, "Metal traces rays by hardware alone, and the GPU %s %s", info.name, fmt.tprintf("failed their self-test (%s): a newer macOS may pass it", r.hardware_rt_note) if info.features.ray_query else "does not trace them (MTLDevice.supportsRaytracing): it needs an Apple GPU that does")
			return false
		}
	}
	start_keys: Maybe([]Pipeline_Key)
	extensions := make([dynamic]Stage_Pipeline_Desc, context.temp_allocator)
	deferred := make([dynamic]Pipeline_Build, context.temp_allocator)
	if !r.ui_only {
		keys, listed, _ := pipeline_keys_resolve(r, desc.pipeline_keys, r.allocator, &extensions)
		if listed {start_keys, r.pipeline_keys = keys[:], keys} else {delete(keys)}
	}
	tracer := tracer_wanted(r, r.settings)
	ahead := Start_Ahead{extensions = extensions[:], tracer = tracer}
	created := create_pipelines(r, {.Any, tracer}, programs = !r.ui_only, progress = desc.on_pipelines, progress_user = desc.on_pipelines_user, started = &r.pipelines_started, keys = start_keys, later = &deferred, ahead = &ahead if start_keys != nil else nil)
	startup_screen_destroy(r)
	if !created || !pipelines_init(r) {return false}
	if !r.ui_only && (!dfg_build(r) || !ltc_build(r)) {return false}
	if !pipeline_ahead_settle(r, &ahead) {return false}
	r.scene.tlas_off = r.hardware_rt
	pipelines_deferred_ask(r, deferred[:])
	r.window_width = max(width, 1)
	r.window_height = max(height, 1)
	if !create_targets(r, &r.main, r.window_width, r.window_height, window_render_scale(r, f32(r.window_height)), pixel_density(r), true) {return false}
	r.scene.instances_dirty = true
	r.scene.lights_dirty = true
	r.scene.tlas_dirty = true
	return true
}

renderer_destroy :: proc(r: ^Renderer) {
	d := r.device
	if d == nil {return}
	rhi.device_wait_idle(d)
	pipeline_thread_destroy(r)
	delete(r.pipeline_keys)
	r.pipeline_keys = nil
	scene_destroy(r)
	extension_buffers_destroy(r)
	extension_counters_destroy(r)
	extension_readbacks_destroy(r)
	points_destroy(r)
	ground_destroy(r)
	sky_bakes_destroy(r)
	ui_offscreen_destroy(r)
	impostor_gpu_destroy(d, &r.impostor)
	textures_clear(r)
	textures_destroy(r)
	ddgi_release(r)
	probe_hits_release(r)
	world_light_destroy(r)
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
	for b in r.stats_readback {if b != 0 {rhi.buffer_destroy(d, b)}}
	cost_destroy(r)
	for b in ([]rhi.Buffer{r.stats_buffer, r.scratch_buffer, r.glass_dispatch, r.dispatch_start, r.dummy_buffer, r.shadow_state, r.shadow_receivers}) {if b != 0 {rhi.buffer_destroy(d, b)}}
	if r.light_changes != 0 {rhi.buffer_destroy(d, r.light_changes)}
	for t in ([]rhi.Texture{r.dummy_texture, r.dummy_layers, r.dummy_uint, r.dummy_views, r.dummy_rest, r.dummy_back, r.dummy_volume, r.dfg, r.ltc, r.font, r.thumbnails}) {if t != 0 {rhi.texture_destroy(d, t)}}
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

// Which rays a pipeline traces: the frames run those of one way only.
@(private)
Pipeline_Rays :: enum u8 {Any, Software, Hardware}

// A pipeline of create_pipelines, made into target: a compute one of
// shaders[0] with constants, or a graphics one of desc.
@(private)
Pipeline_Make :: struct {
	id:       Pipeline_Id,
	target:   ^rhi.Pipeline,
	shaders:  [2]Shader_Id,
	constants: rhi.Shader_Constants,
	fixed:    rhi.Shader_Constants, // of a compute one, those its shader is made with as this stage, besides those of a variant (the stages that count the cost)
	name:     string, // of a compute one
	rays:     Pipeline_Rays,
	clip:     bool, // it needs a device that clips by a plane
	required: bool, // the renderer fails without it
	graphics: bool,
	desc:     rhi.Graphics_Pipeline_Desc,
}

// A pipeline create_pipelines makes into target.
@(private)
Pipeline_Build :: struct {
	target:   ^rhi.Pipeline,
	graphics: rhi.Graphics_Pipeline_Desc,
	compute:  rhi.Compute_Pipeline_Desc, // made instead when it has a shader
	cost:     int, // bytes of its code: the driver takes longer with more
}

@(private)
Pipeline_List :: struct {
	items: [2 * len(Pipeline_Id) + PIPELINE_VARIANTS]Pipeline_Make, // a stage that traces rays lists one for each tracer; create_pipelines adds variants
	count: int,
}

// The pipelines of a renderer, or of the candidate of a reload, the same for
// every device: pipeline_possible says which this one makes.
@(private)
pipelines_list :: proc(r: ^Renderer, list: ^Pipeline_List) {
	list.count = 0
	// A stage that traces rays has a shader for each tracer (`//! variant hw`),
	// whose pipelines are kept as variants; one that only a tracer runs, in r.pipelines.
	compute :: proc(list: ^Pipeline_List, r: ^Renderer, id: Pipeline_Id, shader: Shader_Id, rays := Pipeline_Rays.Any, required := true, twin := false, constants := rhi.Shader_Constants{}, fixed := rhi.Shader_Constants{}) {
		pipeline_listed(list, {id = id, target = pipeline_slot(r, id, rays if twin else .Any, constants), shaders = {shader, shader}, constants = constants,
			fixed = fixed, name = reflect.enum_string(id), rays = rays, required = required && constants == {}})
	}
	traced :: proc(list: ^Pipeline_List, r: ^Renderer, id: Pipeline_Id, software, hardware: Shader_Id) {
		compute(list, r, id, software, .Software, twin = true)
		compute(list, r, id, hardware, .Hardware, twin = true)
	}
	graphics :: proc(list: ^Pipeline_List, r: ^Renderer, id: Pipeline_Id,
		desc: rhi.Graphics_Pipeline_Desc, rays := Pipeline_Rays.Any, required := true) {
		clip := pipeline_uses_clip_distance(id)
		pipeline_listed(list, {id = id, target = pipeline_slot(r, id, rays), shaders = {shader_of(r, desc.vertex), shader_of(r, desc.fragment)}, rays = rays,
			clip = clip, required = required && id != .Blit && !clip, graphics = true, desc = desc})
	}
	compute(list, r, .Cull, .Cull_Comp)
	compute(list, r, .Cull_Clusters, .Cull_Clusters_Comp)
	// The variants a pass has no stage to fall back to while they are made
	// (pipeline_of without them `optional`) are listed: made with the stages.
	compute(list, r, .Cull, .Cull_Comp, constants = {CULL_COMP_VIEWMODEL})
	compute(list, r, .Cull_Clusters, .Cull_Clusters_Comp, constants = {CULL_CLUSTERS_COMP_CANDIDATES})
	compute(list, r, .Cull_Bins, .Cull_Bins_Comp)
	compute(list, r, .Cull_Stats_Fold, .Cull_Stats_Fold_Comp)
	compute(list, r, .Bc_Reassemble, .Bc_Reassemble_Comp)
	compute(list, r, .Cluster_Draws, .Cluster_Draws_Comp)
	compute(list, r, .Raster_Round, .Raster_Round_Comp)
	compute(list, r, .Raster_Programs, .Raster_Programs_Comp)
	compute(list, r, .Raster_Vertices, .Raster_Vertices_Comp)
	compute(list, r, .Raster_Vertices_Shadow, .Raster_Vertices_Shadow_Comp)
	compute(list, r, .Raster_Starts, .Raster_Starts_Comp)
	compute(list, r, .Raster_Triangles, .Raster_Triangles_Comp)
	// Those that count the cost: the stages with their constant cost.
	compute(list, r, .Cull_Cost, .Cull_Comp, required = false, fixed = {CULL_COMP_COST})
	compute(list, r, .Raster_Vertices_Cost, .Raster_Vertices_Comp, required = false, fixed = {RASTER_VERTICES_COMP_COST})
	compute(list, r, .Raster_Vertices_Shadow_Cost, .Raster_Vertices_Shadow_Comp, required = false, fixed = {RASTER_VERTICES_COMP_COST})
	compute(list, r, .Shadow_Clusters_Cost, .Shadow_Clusters_Comp, required = false, fixed = {SHADOW_CLUSTERS_COMP_COST})
	compute(list, r, .Cost_Pixels, .Cost_Pixels_Comp, required = false)
	compute(list, r, .Tlas_Batches, .Tlas_Batches_Comp, .Hardware)
	compute(list, r, .Light_Grid_Count, .Light_Grid_Comp)
	compute(list, r, .Light_Grid_Fill, .Light_Grid_Fill_Comp)
	compute(list, r, .Light_Grid_Weights, .Light_Grid_Weights_Comp)
	compute(list, r, .Direct_Classify, .Direct_Classify_Comp)
	compute(list, r, .Dynamic_Lights, .Dynamic_Lights_Comp)
	compute(list, r, .Direct_Maps, .Direct_Maps_Comp)
	compute(list, r, .Direct_Rays, .Direct_Rays_Comp, .Software)
	traced(list, r, .Direct_Samples, .Direct_Samples_Comp, .Direct_Samples_Hw_Comp)
	compute(list, r, .Direct_Points, .Direct_Points_Comp)
	compute(list, r, .Direct_Spread, .Direct_Spread_Comp)
	compute(list, r, .Direct_Filter, .Direct_Filter_Comp)
	compute(list, r, .Shade, .Direct_Filter_Shade_Comp)
	traced(list, r, .Ddgi_Trace, .Ddgi_Trace_Comp, .Ddgi_Trace_Hw_Comp)
	traced(list, r, .Ddgi_Light, .Ddgi_Light_Comp, .Ddgi_Light_Hw_Comp)
	traced(list, r, .Ground_Bake, .Ground_Bake_Comp, .Ground_Bake_Hw_Comp)
	compute(list, r, .Ddgi_Irradiance, .Ddgi_Irradiance_Comp)
	compute(list, r, .Ddgi_Keep, .Ddgi_Keep_Comp)
	compute(list, r, .Ddgi_Transfer, .Ddgi_Transfer_Comp)
	compute(list, r, .Ddgi_Distance, .Ddgi_Distance_Comp)
	compute(list, r, .Ddgi_Relocate, .Ddgi_Relocate_Comp)
	compute(list, r, .Ddgi_Select, .Ddgi_Select_Comp)
	compute(list, r, .Ddgi_Touch, .Ddgi_Touch_Comp)
	compute(list, r, .Ddgi_Mark, .Ddgi_Mark_Comp)
	traced(list, r, .Contact, .Contact_Comp, .Contact_Hw_Comp)
	compute(list, r, .Rest, .Rest_Comp)
	compute(list, r, .Composite, .Composite_Comp)
	compute(list, r, .Subsurface, .Subsurface_Comp)
	compute(list, r, .Taa, .Taa_Comp)
	compute(list, r, .Hiz, .Hiz_Comp)
	compute(list, r, .Exposure_Histogram, .Exposure_Histogram_Comp)
	compute(list, r, .Exposure_Adapt, .Exposure_Adapt_Comp)
	compute(list, r, .History_Scale, .History_Scale_Comp)
	compute(list, r, .Air_Transmittance, .Air_Transmittance_Comp)
	compute(list, r, .Air_Scattering, .Air_Scattering_Comp)
	compute(list, r, .Air_Sky, .Air_Sky_Comp)
	compute(list, r, .Air_Aerial, .Air_Aerial_Comp)
	compute(list, r, .Glass_Levels, .Glass_Levels_Comp)
	compute(list, r, .Points, .Points_Comp)
	compute(list, r, .Skin, .Skin_Comp)
	compute(list, r, .Pose_Bounds, .Pose_Bounds_Comp)
	compute(list, r, .Pose_Tangents_Accum, .Pose_Tangents_Accum_Comp)
	compute(list, r, .Pose_Tangents_Resolve, .Pose_Tangents_Resolve_Comp)
	// Only rays traced by software run them: they walk or refit the software BVH.
	compute(list, r, .Skin_Triangles, .Skin_Triangles_Comp, .Software)
	compute(list, r, .Skin_Refit, .Skin_Refit_Comp, .Software)
	compute(list, r, .Debug_Views, .Debug_Views_Comp, required = false)
	ids := r.frame_layout.instance_ids
	// The raster of the visibility target: the id of the nearest triangle, by
	// the depth test; the back faces of what is not two-sided are left out.
	for id in Pipeline_Id.Visibility ..= Pipeline_Id.Visibility_Tested_Two_Sided_Clip {
		at := int(id) - int(Pipeline_Id.Visibility)
		bin, clip := at % RASTER_BINS, at >= RASTER_BINS
		tested := bin & RASTER_BIN_TESTED != 0
		vertices := [2][2]Shader_Id{{.Vis_Raster_Vert, .Vis_Raster_Clip_Vert}, {.Vis_Raster_Tested_Vert, .Vis_Raster_Tested_Clip_Vert}}
		vertex := vertices[1 if tested else 0][1 if clip else 0]
		graphics(list, r, id, {
			vertex = &r.shader_codes[vertex], fragment = &r.shader_codes[.Vis_Raster_Tested_Frag if tested else .Vis_Raster_Frag],
			color_formats = {0 = .R32_Uint}, color_count = 1,
			depth_format = .D32_Float, depth_test = true, depth_write = true, depth_compare = .Greater,
			cull = .None if bin & RASTER_BIN_TWO_SIDED != 0 else .Back, name = "visibility",
		})
	}
	// The G-buffer each program resolves where the program depth is its own.
	gbuffer := rhi.Graphics_Pipeline_Desc{
		vertex = &r.shader_codes[.Vis_Resolve_Vert], fragment = &r.shader_codes[.Vis_Resolve_Frag],
		color_formats = {0 = .RGBA8_Srgb, 1 = .RGBA16_Float, 2 = .RGBA16_Float, 3 = .RG16_Float, 4 = .R32_Float, 5 = .RGBA8_Srgb}, color_count = 6,
		depth_format = .D16_Unorm, depth_test = true, depth_write = false, depth_compare = .Equal,
		name = "resolve",
	}
	plain := gbuffer
	plain.fragment, plain.color_count, plain.name = &r.shader_codes[.Vis_Resolve_Plain_Frag], 5, "resolve without reflectance"
	layered := gbuffer
	layered.fragment, layered.name = &r.shader_codes[.Vis_Resolve_Layers_Frag], "resolve with layers"
	layered.color_formats[6], layered.color_count = .RGBA32_Uint, 7
	compact := layered
	compact.color_formats[6], compact.name = .R32_Uint, "resolve with compact layers"
	// The program depth is drawn first in the pass of the resolve, into none of its targets.
	Classify :: struct {id: Pipeline_Id, desc: ^rhi.Graphics_Pipeline_Desc}
	for classify in ([]Classify{{.Program_Depth, &gbuffer}, {.Program_Depth_Plain, &plain},
	                           {.Program_Depth_Layers, &layered}, {.Program_Depth_Compact, &compact}}) {
		desc := gbuffer_ids(classify.desc^, ids)
		desc.vertex, desc.fragment, desc.name = &r.shader_codes[.Fullscreen_Vert], &r.shader_codes[.Vis_Classify_Frag], "program depth"
		desc.depth_write, desc.depth_compare = true, .Always
		for &blend in desc.blend[:desc.color_count] {blend = .Keep}
		graphics(list, r, classify.id, desc)
	}
	graphics(list, r, .Resolve, gbuffer_ids(gbuffer, ids))
	graphics(list, r, .Resolve_Plain, gbuffer_ids(plain, ids))
	graphics(list, r, .Resolve_Layers, gbuffer_ids(layered, ids))
	graphics(list, r, .Resolve_Compact, gbuffer_ids(compact, ids))
	sparse := gbuffer
	sparse.fragment, sparse.name = &r.shader_codes[.Vis_Resolve_Sparse_Frag], "resolve with sparse layers"
	graphics(list, r, .Resolve_Sparse, gbuffer_ids(sparse, ids))
	for &desc in ([]^rhi.Graphics_Pipeline_Desc{&gbuffer, &plain, &layered}) {desc.fragment_constants = {VIS_RESOLVE_FRAG_NESTED}}
	gbuffer.name, plain.name, layered.name = "resolve of a nested view", "resolve of a nested view, without reflectance", "resolve of a nested view, with layers"
	graphics(list, r, .Resolve_Nested, gbuffer_ids(gbuffer, ids))
	graphics(list, r, .Resolve_Nested_Plain, gbuffer_ids(plain, ids))
	graphics(list, r, .Resolve_Nested_Layers, gbuffer_ids(layered, ids))
	compact.fragment_constants, compact.name = layered.fragment_constants, "nested resolve with compact layers"
	graphics(list, r, .Resolve_Nested_Compact, gbuffer_ids(compact, ids))
	graphics(list, r, .Nested_Prime, {
		vertex = &r.shader_codes[.Fullscreen_Vert], fragment = &r.shader_codes[.Nested_Prime_Frag],
		depth_format = .D32_Float, depth_test = true, depth_write = true, depth_compare = .Always, name = "nested view pixels",
	})
	graphics(list, r, .Nested_Reflectance, {
		vertex = &r.shader_codes[.Fullscreen_Vert], fragment = &r.shader_codes[.Nested_Reflectance_Frag],
		color_formats = {0 = .RGBA8_Srgb}, color_count = 1, name = "reflectance of a view before its nested views",
	})
	compute(list, r, .Glass, .Glass_Comp)
	compute(list, r, .Glass_Mapped, .Glass_Light_Mapped_Comp)
	traced(list, r, .Glass_Light, .Glass_Light_Comp, .Glass_Light_Hw_Comp)
	traced(list, r, .Glass_Points, .Glass_Points_Comp, .Glass_Points_Hw_Comp)
	compute(list, r, .Glass_Inside, .Glass_Inside_Comp)
	graphics(list, r, .Glass_Layer, {
		vertex = &r.shader_codes[.Gbuffer_Vert], fragment = &r.shader_codes[.Glass_Layer_Frag],
		color_formats = {0 = .RGBA8_Srgb, 1 = .RGBA16_Float, 2 = .RGBA16_Float, 3 = .RG32_Uint, 4 = .R32_Float, 5 = .RGBA8_Srgb}, color_count = 6,
		depth_format = .D32_Float, depth_test = true, depth_write = true, depth_compare = .Greater, cull = .None,
		name = "glass layer",
	})
	graphics(list, r, .Glass_Layer_Layers, {
		vertex = &r.shader_codes[.Gbuffer_Vert], fragment = &r.shader_codes[.Glass_Layer_Layers_Frag],
		color_formats = {0 = .RGBA8_Srgb, 1 = .RGBA16_Float, 2 = .RGBA16_Float, 3 = .RG32_Uint, 4 = .R32_Float, 5 = .RGBA8_Srgb, 6 = .RGBA32_Uint}, color_count = 7,
		depth_format = .D32_Float, depth_test = true, depth_write = true, depth_compare = .Greater, cull = .None,
		name = "glass layer with layers",
	})
	translucent := rhi.Graphics_Pipeline_Desc{
		vertex = &r.shader_codes[.Gbuffer_Vert], fragment = &r.shader_codes[.Glass_Filter_Frag],
		color_formats = {0 = .RGBA16_Float, 1 = .R8_Unorm, 2 = .RG8_Unorm}, color_count = 3,
		blend = {0 = .Multiply, 1 = .Additive, 2 = .Premultiplied},
		depth_format = .D32_Float, depth_test = true, depth_compare = .Greater_Equal,
		cull = .None, name = "translucent",
	}
	graphics(list, r, .Glass_Filter, translucent)
	translucent.vertex = &r.shader_codes[.Translucent_Vert]
	// The stage itself sends emission alone (the additive blends), and what
	// lies past the layers is lit with the glass (Glass_Overflow): a program
	// compiles no lighting for its additive blends. Overflow glass emits zero
	// alpha, so the target adds its light too.
	translucent.fragment = &r.shader_codes[.Translucent_Frag]
	translucent.blend = {0 = .Premultiplied, 1 = .Additive, 2 = .Premultiplied}
	graphics(list, r, .Translucent, translucent)
	overflow := translucent
	overflow.fragment_constants, overflow.name = {TRANSLUCENT_FRAG_LIT}, "glass overflow"
	graphics(list, r, .Glass_Overflow, overflow)
	translucent.fragment_constants = {TRANSLUCENT_FRAG_COST}
	graphics(list, r, .Translucent_Cost, translucent, required = false)
	decal := rhi.Graphics_Pipeline_Desc{
		vertex = &r.shader_codes[.Decal_Vert], fragment = &r.shader_codes[.Decal_Frag],
		color_formats = {0 = .RGBA8_Srgb, 1 = .RGBA16_Float, 2 = .RGBA8_Unorm}, color_count = 3,
		blend = {0 = .Premultiplied, 1 = .Premultiplied, 2 = .Premultiplied},
		depth_format = .D32_Float, depth_test = true, depth_compare = .Greater_Equal, cull = .None,
		name = "decals",
	}
	graphics(list, r, .Decal, decal)
	decal.fragment, decal.name = &r.shader_codes[.Decal_Emissive_Frag], "decals with emission"
	decal.color_formats[3], decal.blend[3], decal.color_count = .RGBA16_Float, .Premultiplied, 4
	graphics(list, r, .Decal_Emissive, decal)
	graphics(list, r, .Highlight, {
		vertex = &r.shader_codes[.Gbuffer_Vert], vertex_constants = {GBUFFER_VERT_HIGHLIGHT}, fragment = &r.shader_codes[.Highlight_Frag],
		color_formats = {0 = .RG32_Float}, color_count = 1,
		depth_format = .D32_Float, depth_test = true, depth_write = true, depth_compare = .Greater, cull = .None,
		name = "highlight mask",
	})
	compute(list, r, .Highlight_Filter, .Highlight_Filter_Comp)
	// The triangles the lists of the raster hold of the clusters of each page,
	// both faces, as a shadow ray meets them.
	graphics(list, r, .Shadow_Map, {
		vertex = &r.shader_codes[.Vis_Raster_Shadow_Vert], fragment = &r.shader_codes[.Shadow_Map_Frag],
		depth_format = .D32_Float, depth_test = true, depth_write = true, depth_compare = .Greater, cull = .None, name = "shadow maps",
	})
	graphics(list, r, .Shadow_Map_Tested, {
		vertex = &r.shader_codes[.Vis_Raster_Shadow_Tested_Vert], fragment = &r.shader_codes[.Shadow_Map_Tested_Frag],
		depth_format = .D32_Float, depth_test = true, depth_write = true, depth_compare = .Greater, cull = .None, name = "shadow maps of masked materials",
	})
	compute(list, r, .Shadow_Receivers, .Shadow_Receivers_Comp)
	compute(list, r, .Shadow_Maps, .Shadow_Maps_Comp)
	compute(list, r, .Shadow_Clusters, .Shadow_Clusters_Comp)
	graphics(list, r, .Temporal_Sheet, {
		vertex = &r.shader_codes[.Fullscreen_Vert], fragment = &r.shader_codes[.Temporal_Sheet_Frag],
		color_formats = {0 = .RG16_Float}, color_count = 1, depth_format = .D32_Float,
		depth_test = true, depth_write = true, depth_compare = .Always, name = "temporal sheet",
	})
	graphics(list, r, .Temporal_Mask, {
		vertex = &r.shader_codes[.Fullscreen_Vert], fragment = &r.shader_codes[.Temporal_Mask_Frag],
		color_formats = {0 = .R8_Unorm}, color_count = 1, blend = {0 = .Premultiplied}, name = "temporal mask",
	})
	graphics(list, r, .Tonemap, {
		vertex = &r.shader_codes[.Fullscreen_Vert], fragment = &r.shader_codes[.Tonemap_Frag],
		color_formats = {0 = .RGBA8_Unorm}, color_count = 1, name = "tonemap",
	})
	graphics(list, r, .Tonemap_Wide, {
		vertex = &r.shader_codes[.Fullscreen_Vert], fragment = &r.shader_codes[.Tonemap_Frag],
		color_formats = {0 = .RGBA32_Float}, color_count = 1, name = "tonemap wide",
	})
	graphics(list, r, .Postprocess_Copy, {vertex=&r.shader_codes[.Fullscreen_Vert],fragment=&r.shader_codes[.Blit_Frag],color_formats={0=.RGBA8_Unorm},color_count=1,name="postprocess copy"})
	graphics(list, r, .Distortion, {vertex=&r.shader_codes[.Fullscreen_Vert],fragment=&r.shader_codes[.Distortion_Frag],color_formats={0=.RGBA16_Float,1=.R8_Unorm},color_count=2,blend={0=.Opaque,1=.Additive},name="distortion"})
	for id in ([]Pipeline_Id{.Postprocess_Hdr,.Postprocess_Ldr}) {
		graphics(list,r,id,{vertex=&r.shader_codes[.Fullscreen_Vert],fragment=&r.shader_codes[.Postprocess_Frag],color_formats={0=.RGBA8_Unorm if id==.Postprocess_Ldr else .RGBA16_Float},color_count=1,name="postprocess"})
	}
	for ui in ([]struct {screen, world: Pipeline_Id, fragment: Shader_Id, name: string}{
		{.Ui, .Ui_World, .Ui_Frag, "ui"},
		{.Ui_Program, .Ui_Program_World, .Ui_Program_Frag, "ui program"},
		{.Ui_Thumbnail, .Ui_Thumbnail_World, .Ui_Thumbnail_Frag, "ui material preview"},
	}) {
		desc := rhi.Graphics_Pipeline_Desc{
			vertex = &r.shader_codes[.Ui_Vert], fragment = &r.shader_codes[ui.fragment],
			color_formats = {0 = .RGBA8_Unorm}, color_count = 1, blend = {0 = .Alpha}, name = ui.name,
		}
		graphics(list, r, ui.screen, desc)
		desc.vertex_constants, desc.fragment_constants = {UI_VERT_WORLD}, {UI_FRAG_WORLD}
		graphics(list, r, ui.world, desc)
	}
	graphics(list, r, .Ui_Composite, {vertex=&r.shader_codes[.Fullscreen_Vert],fragment=&r.shader_codes[.Ui_Composite_Frag],color_formats={0=.RGBA8_Unorm},color_count=1,blend={0=.Premultiplied},name="ui layer composite"})
	graphics(list, r, .Ui_Blur, {vertex=&r.shader_codes[.Fullscreen_Vert],fragment=&r.shader_codes[.Ui_Blur_Frag],color_formats={0=.RGBA8_Unorm},color_count=1,name="ui backdrop blur"})
	graphics(list, r, .Ui_Particles, {vertex=&r.shader_codes[.Fullscreen_Vert],fragment=&r.shader_codes[.Ui_Particles_Frag],color_formats={0=.RGBA8_Unorm},color_count=1,name="particle view resolve"})
	compute(list, r, .Depth_Probe, .Depth_Probe_Comp)
    graphics(list, r, .Thumbnail, {
        vertex = &r.shader_codes[.Thumbnail_Vert], fragment = &r.shader_codes[.Thumbnail_Frag],
        color_formats = {0 = .RGBA8_Unorm}, color_count = 1, blend = {0 = .Premultiplied},
        depth_format = .D32_Float, depth_test = true, depth_write = true, depth_compare = .Greater, cull = .None,
        name = "thumbnail studio",
    })
    graphics(list, r, .Thumbnail_Values, {
        vertex = &r.shader_codes[.Thumbnail_Vert], fragment = &r.shader_codes[.Thumbnail_Values_Frag],
        color_formats = {0 = .RGBA8_Unorm, 1 = .RGBA32_Float, 2 = .RGBA32_Float, 3 = .RGBA32_Float, 4 = .RGBA32_Float, 5 = .RGBA32_Float},
        color_count = 1 + len(Thumbnail_Target), blend = {0 = .Premultiplied},
        depth_format = .D32_Float, depth_test = true, depth_write = true, depth_compare = .Greater, cull = .None,
        name = "material capture",
    })
    graphics(list, r, .Impostor, {
        vertex = &r.shader_codes[.Thumbnail_Vert], fragment = &r.shader_codes[.Thumbnail_Impostor_Frag],
        color_formats = {0 = .RGBA8_Srgb, 1 = .RGBA8_Unorm, 2 = .RGBA8_Unorm, 3 = .RGBA8_Unorm}, color_count = 4,
        depth_format = .D32_Float, depth_test = true, depth_write = true, depth_compare = .Greater, cull = .None,
        name = "impostor capture",
    })
    graphics(list, r, .Preview_Backdrop, {
        vertex = &r.shader_codes[.Fullscreen_Vert], fragment = &r.shader_codes[.Preview_Backdrop_Frag],
        color_formats = {0 = .RGBA8_Unorm}, color_count = 1, depth_format = .D32_Float, name = "preview backdrop",
    })
	graphics(list, r, .Debug_Lines, {
		vertex = &r.shader_codes[.Debug_Vert], fragment = &r.shader_codes[.Debug_Frag],
		color_formats = {0 = .RGBA8_Unorm}, color_count = 1, blend = {0 = .Alpha}, topology = .Lines, name = "debug lines",
	})
	graphics(list, r, .Debug_Triangles, {
		vertex = &r.shader_codes[.Debug_Vert], fragment = &r.shader_codes[.Debug_Frag],
		color_formats = {0 = .RGBA8_Unorm}, color_count = 1, blend = {0 = .Alpha}, cull = .Back, name = "debug triangles",
	})
	overlay_pipelines_list(r, list)
}

@(private)
pipeline_listed :: proc(list: ^Pipeline_List, item: Pipeline_Make) {
	list.items[list.count] = item
	list.count += 1
}

// The index of a code of r.shader_codes.
@(private)
shader_of :: proc(r: ^Renderer, code: ^rhi.Shader_Code) -> Shader_Id {
	return Shader_Id(int(min(Shader_Id)) + int((uintptr(code) - uintptr(&r.shader_codes[min(Shader_Id)])) / size_of(rhi.Shader_Code)))
}

// Where the pipeline of a stage with constants for a tracer is kept: in
// r.pipelines for one of no tracer without constants, else its variant, a new
// one when it has none. nil without room for another.
@(private)
pipeline_slot :: proc(r: ^Renderer, id: Pipeline_Id, rays: Pipeline_Rays, constants: rhi.Shader_Constants = {}) -> ^rhi.Pipeline {
	if rays == .Any && constants == {} {return &r.pipelines[id]}
	for &v in r.variants[:r.variant_count] {
		if v.id == id && v.rays == rays && v.constants == constants {return &v.pipeline}
	}
	if r.variant_count == len(r.variants) {return nil}
	r.variants[r.variant_count] = {id = id, rays = rays, constants = constants}
	r.variant_count += 1
	return &r.variants[r.variant_count - 1].pipeline
}

// Where the pipeline a frame runs for a stage with constants is kept, for the
// tracer in use when the stage traces rays. A frame does not wait for one the
// pipeline thread makes, unless the renderer has no pipelines_async: while it
// is made the pass takes the stage without the constants of `optional` (those
// that only spare work: the image is the same, and the variant does not count
// in renderer_pipelines_pending), else without those of `lacking` (what the
// pass shows without them is a stand-in, which counts), or skips, with
// Stats.problem. One the device refused holds 0 until the shaders change, and
// the refusal is reported once. A generic one renderer_init left to the
// threads (pipeline_deferrable) is waited for where a pass would take it, or,
// when the pass falls back to it, the variant it asked for, which the driver
// makes sooner; waits false: neither is, nor is a variant marked needed
// (who only looks).
@(private)
pipeline_of :: proc(r: ^Renderer, id: Pipeline_Id, constants: rhi.Shader_Constants = {}, optional: rhi.Shader_Constants = {}, lacking: rhi.Shader_Constants = {}, waits := true) -> ^rhi.Pipeline {
	tracer := Pipeline_Rays.Hardware if r.hardware_rt else .Software
	if constants == {} && r.pipelines[id] != 0 {return &r.pipelines[id]}
	spare := constants & optional != {}
	for &v in r.variants[:r.variant_count] {
		if v.id != id || v.constants != constants || v.rays != .Any && v.rays != tracer {continue}
		if v.pipeline != 0 {return &v.pipeline}
		// Asked for and not there, every frame until it is, or for good once
		// refused: the stage the pass takes meanwhile, without listing the
		// stages to find it.
		if v.state == .Refused || v.state == .Asked && pipeline_asked(r, &v.pipeline, needed = !spare && waits) {
			if spare || constants & lacking != {} {return pipeline_stand_in(r, id, &v.pipeline, constants, optional, lacking, waits)}
		}
		break
	}
	list: Pipeline_List
	pipelines_list(r, &list)
	for item in list.items[:list.count] {
		if item.id != id || item.rays != .Any && item.rays != tracer || item.target == nil {continue}
		target := pipeline_slot(r, id, .Any if item.target == &r.pipelines[id] else item.rays, constants)
		if target == nil {
			set_error(r, "pipeline %s: more than %d variants of stages", pipeline_name(r, item), PIPELINE_VARIANTS)
			break
		}
		v := variant_of(r, target)
		if v == nil {
			if target^ != 0 || !waits || !pipeline_deferrable(id) {return target}
			// Left to the threads at the start, or dropped by them since (the
			// shaders of programs changed): made now.
			if pipeline_asked(r, target, needed = true) {renderer_pipelines_wait(r, target)}
			else {
				graphics, compute := pipeline_desc(r, item)
				pipeline_make(r, target, graphics, compute, now = true, asker = .Deferred)
			}
			return target
		}
		if v.state == .None {
			graphics, compute := pipeline_desc(r, item, constants)
			if pipeline_make(r, target, graphics, compute, spare = spare) {v.state = .Asked}
		}
		if v.state == .Asked && target^ == 0 && !pipeline_asked(r, target, needed = !spare && waits) {
			v.state = .Refused
			names: [rhi.MAX_SHADER_CONSTANTS]string
			count := 0
			for name, at in r.shader_codes[item.shaders[1]].constants {
				if at < rhi.MAX_SHADER_CONSTANTS && at in constants {names[count] = name; count += 1}
			}
			r.pipeline_problem = fmt.bprintf(r.pipeline_problem_buffer[:], "the device refused the pipeline %s with the constants %v (%s): its pass is skipped until the shaders change; a newer GPU driver may make it", pipeline_name(r, item), names[:count], rhi.device_error(r.device))
			set_error(r, "%s", r.pipeline_problem)
		}
		if target^ != 0 {return target}
		if spare || constants & lacking != {} {return pipeline_stand_in(r, id, target, constants, optional, lacking, waits)}
		if constants == {} && waits && v.state == .Asked && pipeline_asked(r, target, needed = true) {
			renderer_pipelines_wait(r, target)
			if target^ != 0 {return target}
		}
		if v.state == .Asked {r.pipeline_waiting = pipeline_name(r, item)}
		return target
	}
	return &r.pipelines[id]
}

// The stage a pass takes while the variant of target, a stage with
// constants, is made: without those of optional when it spares work with
// them, else without those of lacking. When that one is a generic the
// threads have not made yet (pipeline_deferrable), the variant is waited for
// instead, unless waits is false.
@(private = "file")
pipeline_stand_in :: proc(r: ^Renderer, id: Pipeline_Id, target: ^rhi.Pipeline, constants, optional, lacking: rhi.Shader_Constants, waits: bool) -> ^rhi.Pipeline {
	spare := constants & optional != {}
	fewer := constants - optional if spare else constants - lacking
	stand_in := pipeline_of(r, id, fewer, lacking = lacking if spare else {}, waits = false)
	if stand_in^ != 0 || !waits {return stand_in}
	if pipeline_asked(r, target, needed = true) {renderer_pipelines_wait(r, target)}
	return target if target^ != 0 else pipeline_of(r, id, fewer, lacking = lacking if spare else {})
}

// The variant whose pipeline is kept in target; nil for one kept elsewhere.
@(private)
variant_of :: proc(r: ^Renderer, target: ^rhi.Pipeline) -> ^Pipeline_Variant {
	for &v in r.variants[:r.variant_count] {if &v.pipeline == target {return &v}}
	return nil
}

// What makes the pipeline an item of the list describes with more constants:
// a graphics one, or a compute one when it has a shader.
@(private)
pipeline_desc :: proc(r: ^Renderer, item: Pipeline_Make, constants: rhi.Shader_Constants = {}) -> (graphics: rhi.Graphics_Pipeline_Desc, compute: rhi.Compute_Pipeline_Desc) {
	if item.graphics {
		graphics = item.desc
		graphics.fragment_constants += constants
		return
	}
	return {}, {shader = &r.shader_codes[item.shaders[0]], constants = item.fixed + item.constants + constants, name = item.name}
}

// The pipelines of a renderer and their variants.
@(private)
pipelines_destroy :: proc(r: ^Renderer) {
	for p in r.pipelines {if p != 0 {rhi.pipeline_destroy(r.device, p)}}
	for v in r.variants[:r.variant_count] {if v.pipeline != 0 {rhi.pipeline_destroy(r.device, v.pipeline)}}
	r.pipelines, r.variant_count, r.pipeline_problem = {}, 0, ""
	r.features_ready, r.features_tried, r.features_making, r.features_short = {}, {}, {}, {}
}

// Whether the stages of a pipeline have code in the shaders in use (an absent
// stage has none to need): a shipped game has none of those of the tools, and
// a generation for development leaves some for when they are asked for
// (renderer_stages_lack). pipeline_make makes none without.
@(private)
pipeline_coded :: proc "contextless" (graphics: rhi.Graphics_Pipeline_Desc, compute: rhi.Compute_Pipeline_Desc) -> bool {
	for code in ([3]^rhi.Shader_Code{compute.shader, graphics.vertex, graphics.fragment}) {
		if code == nil {continue}
		when rhi.SHADER_FORMAT == .Msl {if len(code.msl) == 0 {return false}} else {if len(code.spirv) == 0 {return false}}
	}
	return true
}

// Of kinds, those the shaders in use left without code (abi.Deferred_Stage),
// which are asked for: an editor generates them then (renderer_stages_wanted).
renderer_stages_lack :: proc(r: ^Renderer, kinds: abi.Deferred_Stages) -> abi.Deferred_Stages {
	lack := r.shader_assets.deferred & kinds
	r.stages_wanted += lack
	return lack
}

// What calls and frames asked for since the shaders in use were loaded of
// what they left without code.
renderer_stages_wanted :: proc(r: ^Renderer) -> abi.Deferred_Stages {return r.stages_wanted}

@(private)
pipeline_possible :: proc(info: ^rhi.Device_Info, item: Pipeline_Make) -> bool {
	return (item.rays != .Hardware || info.features.ray_query) && (item.rays != .Software || SOFTWARE_TRACER) && (!item.clip || info.features.clip_distance)
}

// What create_pipelines makes, into builds, with list as pipelines_list
// leaves it less the items it does not take: the pipelines r lacks of the
// rays wanted, those of the feature alone or every one not left for later,
// with those of the stages of the Surface programs when `programs`, of the
// programs of `only` alone when it is given. One the threads were asked for
// and have not put in place is not among them. With keys (pipeline_keys.odin)
// the stages of programs are those of the keys, with the variants they hold,
// and the generic pipelines of the stages pipeline_deferrable names that no
// key holds go into deferred instead. False without memory for them: what is
// in builds and deferred is listed, and nothing else (pipeline_unlisted).
@(private)
pipeline_builds :: proc(r: ^Renderer, list: ^Pipeline_List, builds: ^[dynamic]Pipeline_Build, wanted: bit_set[Pipeline_Rays], programs: bool, feature: Maybe(Render_Feature),
	only: ^[POINTS_PROGRAM_WORDS]u64 = nil, keys: Maybe([]Pipeline_Key) = nil, deferred: ^[dynamic]Pipeline_Build = nil) -> bool {
	pipelines_list(r, list)
	info := rhi.device_info(r.device)
	for &item in list.items[:list.count] {
		of, optional := pipeline_feature(item.id)
		if pipeline_later(r, item.id) || feature != nil && (!optional || of != feature.?) {item.target = nil}
	}
	listed, keyed := keys.?
	for item in list.items[:list.count] {
		if item.target == nil || item.rays not_in wanted || item.target^ != 0 || !pipeline_possible(info, item) || pipeline_asked(r, item.target) {continue}
		graphics, compute := pipeline_desc(r, item)
		into := builds
		if keyed && deferred != nil && item.constants == {} && pipeline_deferrable(item.id) && !pipeline_stage_listed(listed, item.id, pipeline_item_rays(r, item), {}) {into = deferred}
		if _, error := append(into, Pipeline_Build{item.target, graphics, compute, pipeline_cost(graphics, compute)}); error != nil {
			return false
		}
		if v := variant_of(r, item.target); v != nil {v.state = .Asked}
	}
	if keyed && !pipeline_keys_listed(r, list, builds, wanted, listed) {return false}
	return !programs || programs_listed(r, list, wanted, builds, only, stages = !keyed || feature != nil)
}

// Makes the pipelines of r of the rays wanted that it lacks and the device
// can, the costliest first: the driver compiles each one for up to minutes.
// The variants of the stages that only spare work are left for the frames
// that ask for them (pipeline_of).
// programs: those of the stages of every Surface program of the shaders too
// (programs_listed), so no frame draws a program as its row while they are
// made. A transaction that may allocate. Once r.reload_stop is set, from any
// thread, none more is made. They are made on threads of their own, as many at
// once as cores and memory allow (Pipeline_Memory), while the calling one
// reports with progress how many are (Renderer_Desc.on_pipelines), after the
// pipeline of the screen UI, made first so it can draw
// (renderer_startup_frame). False when one the renderer needs is not there;
// those of rays traced by hardware are not needed (tracer_missing). Those of
// the features left for later are not made (pipeline_later); feature: those
// of that one alone. started: how many it was to make. One the threads still
// make (feature_ask) is left to them: it is not refused, and no call waits
// here for the compiles of the threads. ahead: what a start with a list asks
// of the threads once each of its own is taken (pipeline_ahead_ask), which
// then share with these the compiles at once (Pipeline_Thread.memory): the
// last of the start leave cores to them, and none is oversubscribed.
@(private)
create_pipelines :: proc(r: ^Renderer, wanted: bit_set[Pipeline_Rays], programs := false, progress: proc(user: rawptr, made, total: int) = nil, progress_user: rawptr = nil, feature: Maybe(Render_Feature) = nil, started: ^int = nil, asker := Pipeline_Asker.Start,
	keys: Maybe([]Pipeline_Key) = nil, later: ^[dynamic]Pipeline_Build = nil, ahead: ^Start_Ahead = nil) -> bool {
	who := Pipeline_Asker.Feature if feature != nil else asker
	list: Pipeline_List
	builds, no_builds := make([dynamic]Pipeline_Build, 0, len(list.items), r.allocator)
	if no_builds != nil {
		set_error(r, "pipelines: out of memory for their list")
		return false
	}
	defer delete(builds)
	own: [dynamic]Pipeline_Build
	own.allocator = r.allocator
	defer delete(own)
	deferred := later if later != nil else &own
	if progress != nil && feature == nil && r.pipelines[.Ui] == 0 {
		pipelines_list(r, &list)
		for item in list.items[:list.count] {
			if item.target != &r.pipelines[.Ui] || pipeline_later(r, item.id) {continue}
			graphics, compute := pipeline_desc(r, item)
			pipeline_make(r, item.target, graphics, compute, now = true, asker = who, feature = feature)
		}
	}
	if !pipeline_builds(r, &list, &builds, wanted, programs, feature, keys = keys, deferred = deferred) {
		set_error(r, "pipelines: out of memory for their list")
		#reverse for build in builds {pipeline_unlisted(r, build.target)}
		#reverse for build in deferred {pipeline_unlisted(r, build.target)}
		clear(deferred)
		return false
	}
	info := rhi.device_info(r.device)
	if started != nil {started^ = len(builds)}
	slice.sort_by(builds[:], proc(a, b: Pipeline_Build) -> bool {return a.cost > b.cost})
	// Threads of their own, owned by this call: a reload makes them on a
	// thread that is not the owner of r.jobs. Each takes the costliest build
	// left once there is room for it (Pipeline_Memory); this one watches what
	// they take and reports. With ahead they take room from the memory of
	// the threads of the renderer, under its lock.
	Work :: struct {
		r:      ^Renderer,
		builds: []Pipeline_Build,
		next:   int, // the build taken next (lock)
		made:   int, // atomic
		lock:   ^sync.Mutex,
		room:   ^sync.Cond, // a compile ended or what they take was sampled
		memory: ^Pipeline_Memory, // lock
		ended:  sync.Sema, // a thread ended
		asker:   Pipeline_Asker, // as the record of each says
		feature: Maybe(Render_Feature),
	}
	own_lock: sync.Mutex
	own_room: sync.Cond
	own_memory := pipeline_memory_init(len(builds))
	work := Work{r = r, builds = builds[:], lock = &own_lock, room = &own_room, memory = &own_memory, asker = who, feature = feature}
	shared := r.pipeline_thread if ahead != nil else nil
	if shared != nil {work.lock, work.room, work.memory = &shared.mutex, &shared.asked, &shared.memory}
	run :: proc(work: ^Work) {
		r := work.r
		sync.mutex_lock(work.lock)
		for work.next < len(work.builds) && !(r.reload_stop != nil && sync.atomic_load(r.reload_stop)) {
			if !pipeline_memory_take(work.memory, work.builds[work.next].cost) {
				sync.cond_wait_with_timeout(work.room, work.lock, PIPELINE_MEMORY_POLL)
				continue
			}
			build := work.builds[work.next]
			work.next += 1
			sync.mutex_unlock(work.lock)
			started := time.tick_now()
			pipeline_make(r, build.target, build.graphics, build.compute, now = true, asker = work.asker, feature = work.feature)
			took := time.tick_since(started)
			sync.atomic_add(&work.made, 1)
			sync.mutex_lock(work.lock)
			pipeline_memory_end(work.memory, build.cost, took)
			sync.cond_broadcast(work.room)
		}
		sync.mutex_unlock(work.lock)
		sync.sema_post(&work.ended, 1)
	}
	threads: [PIPELINE_THREADS_MAX]^thread.Thread
	count := 0
	for _ in 0 ..< min(work.memory.cores, len(builds)) {
		threads[count] = thread.create_and_start_with_poly_data(&work, run)
		if threads[count] == nil {break}
		count += 1
	}
	if count == 0 && len(builds) > 0 {run(&work)}
	for ended := 0; ended < count; {
		if sync.sema_wait_with_timeout(&work.ended, PIPELINE_PROGRESS_INTERVAL if progress != nil else PIPELINE_MEMORY_POLL) {
			ended += 1
			continue
		}
		sync.mutex_lock(work.lock)
		pipeline_memory_watch(work.memory)
		sync.cond_broadcast(work.room)
		taken := work.next == len(work.builds)
		sync.mutex_unlock(work.lock)
		if shared != nil && taken {pipeline_ahead_ask(r, ahead)}
		if progress != nil {progress(progress_user, sync.atomic_load(&work.made), len(builds))}
	}
	for worker in threads[:count] {
		thread.join(worker)
		thread.destroy(worker)
	}
	// Left for later: of the threads, by whoever passed them, or now.
	if later == nil {pipelines_deferred_ask(r, deferred[:])}
	for item in list.items[:list.count] {
		if item.rays == .Hardware || item.rays not_in wanted || !item.required || !pipeline_possible(info, item) || item.target == nil || item.target^ != 0 || pipeline_asked(r, item.target) {continue}
		left := false
		for build in deferred {left ||= build.target == item.target}
		if left {continue}
		set_error(r, "pipeline %s: %s", pipeline_name(r, item), rhi.device_error(r.device))
		return false
	}
	return true
}

// Whether target is the variant of a generic a list of keys left for later
// that the threads were not asked for yet (renderer_init asks after the tracer
// is settled).
@(private)
pipeline_deferred :: proc(r: ^Renderer, target: ^rhi.Pipeline) -> bool {
	v := variant_of(r, target)
	return v != nil && v.state == .Asked && v.constants == {} && target^ == 0 && pipeline_deferrable(v.id)
}

// The generic pipelines a list of keys left for later (pipeline_builds), of
// the threads behind every other job (pipeline_job_next); without a job free,
// now.
@(private)
pipelines_deferred_ask :: proc(r: ^Renderer, deferred: []Pipeline_Build) {
	for build in deferred {
		if !pipeline_make(r, build.target, build.graphics, build.compute, early = true, asker = .Deferred) {
			pipeline_make(r, build.target, build.graphics, build.compute, now = true, asker = .Deferred)
		}
	}
}

// Bytes of the code of the shaders of a pipeline: the driver takes longer with more.
@(private)
pipeline_cost :: proc(graphics: rhi.Graphics_Pipeline_Desc, compute: rhi.Compute_Pipeline_Desc) -> (cost: int) {
	if compute.shader != nil {return len(rhi.shader_code_bytes(compute.shader^))}
	if graphics.vertex != nil {cost += len(rhi.shader_code_bytes(graphics.vertex^))}
	if graphics.fragment != nil {cost += len(rhi.shader_code_bytes(graphics.fragment^))}
	return
}

// Threads that make the pipelines of a renderer at most, with the one that asks.
@(private)
PIPELINE_THREADS_MAX :: 16

// How often create_pipelines reports to Renderer_Desc.on_pipelines: a frame.
@(private)
PIPELINE_PROGRESS_INTERVAL :: 16 * time.Millisecond

@(private)
pipeline_name :: proc(r: ^Renderer, item: Pipeline_Make) -> string {
	return item.desc.name if item.graphics else item.name
}

// The name of a pipeline the rays of tracer need that the device can make and
// r lacks; "" when it has them all. One of a feature the threads were asked
// for (feature_ask) is not lacking while they make it, or while it waits for
// a job of theirs: the frames go without the feature until then
// (renderer_feature), and the tracer stays.
@(private)
tracer_missing :: proc(r: ^Renderer, tracer: Pipeline_Rays) -> string {
	list: Pipeline_List
	pipelines_list(r, &list)
	info := rhi.device_info(r.device)
	for item in list.items[:list.count] {
		if item.rays != tracer || !item.required || pipeline_later(r, item.id) || !pipeline_possible(info, item) || item.target != nil && item.target^ != 0 {continue}
		// Asked of the threads: by a feature, or left for later by the start (pipelines_deferred_ask).
		if of, optional := pipeline_feature(item.id); r.pipeline_thread != nil && (optional && of in r.features_making & r.features_short || item.target != nil && (pipeline_asked(r, item.target) || pipeline_deferred(r, item.target))) {continue}
		return pipeline_name(r, item)
	}
	return ""
}

// The feature a stage is of; optional false for one every frame may run.
@(private)
pipeline_feature :: proc "contextless" (id: Pipeline_Id) -> (feature: Render_Feature, optional: bool) {
	#partial switch id {
	case .Thumbnail, .Thumbnail_Values, .Preview_Backdrop, .Ui_Thumbnail, .Ui_Thumbnail_World:
		return .Previews, true
	case .Debug_Views, .Cull_Cost, .Raster_Vertices_Cost, .Raster_Vertices_Shadow_Cost, .Shadow_Clusters_Cost, .Cost_Pixels,
	     .Translucent_Cost:
		return .Debug, true
	case .Glass_Layer, .Glass_Layer_Layers, .Glass_Filter, .Glass, .Glass_Light, .Glass_Mapped, .Glass_Points, .Glass_Levels, .Glass_Inside, .Glass_Overflow:
		return .Glass, true
	case .Decal, .Decal_Emissive:
		return .Decals, true
	case .Resolve_Nested, .Resolve_Nested_Plain, .Resolve_Nested_Layers, .Resolve_Nested_Compact, .Nested_Prime, .Nested_Reflectance:
		return .Nested, true
	case .Distortion:
		return .Distortion, true
	}
	return {}, false
}

// Whether the pipelines of a stage wait for a frame that needs them: those
// of a feature left for later, those of the nested views where the shaders
// in use have none, and those of distortion until a frame distorts.
@(private)
pipeline_later :: proc(r: ^Renderer, id: Pipeline_Id) -> bool {
	if id == .Ui_Program || id == .Ui_Program_World {return true} // first programmed triangle
	if r.ui_only {return !pipeline_ui(id)}
	feature, optional := pipeline_feature(id)
	return optional && (feature in r.later || feature == .Nested && !r.frame_layout.nested || feature == .Distortion && .Distortion not_in r.features_tried)
}

// The stages a frame of a renderer of UI alone runs (Renderer_Desc.ui_only):
// the copy that clears the window and the screen layers. Blit is made when
// the frame first presents (ensure_blit_pipeline).
@(private)
pipeline_ui :: proc "contextless" (id: Pipeline_Id) -> bool {
	#partial switch id {case .Postprocess_Copy, .Ui, .Ui_Program, .Ui_Composite, .Ui_Blur: return true}
	return false
}

// Whether a feature can draw: the shaders in use have it and the device made
// the pipelines it cannot go without, else r.error says which it refused.
// The first time a frame or a call needs it after the pipelines were made,
// it makes those it lacks, with those of the stages of every Surface program
// for it: the pipelines of a feature left for later (Renderer_Desc.later).
// Without pipelines_async, or with `now` (a call that reads its result back
// at once), that frame waits for the driver, which makes those of every
// Surface program. With it those the device keeps across runs are made in
// that frame and the threads compile the others (feature_ask), of the
// programs of the rows of the scene: it is false, its passes left out, until
// all are in place, and no frame waits for a compile, whether the threads
// have a job free for each or not. A transaction that may allocate then;
// afterwards it only reads.
renderer_feature :: proc(r: ^Renderer, feature: Render_Feature, now := false) -> bool {
	if r.ui_only {return false}
	if feature == .Nested && !r.frame_layout.nested {return false}
	if feature in r.features_ready {return true}
	tracer := Pipeline_Rays.Hardware if r.hardware_rt else .Software
	threads := r.pipelines_async && r.pipeline_thread != nil
	if feature in r.features_making {
		if now {renderer_pipelines_wait(r, feature = feature)}
		if feature_pending(r, feature, needed = true) {return false}
		if feature in r.features_short {
			// Those asked for are in place: what no job was free for is made
			// now, by this call or by the threads once one is.
			if now {create_pipelines(r, {.Any, tracer}, programs = true, feature = feature)}
			else if sync.atomic_load(&r.pipeline_thread.busy) == PIPELINE_JOBS {
				r.pipeline_thread.unqueued = r.frame + 1
				return false
			} else if feature_ask(r, feature) {return false}
		}
		r.features_making -= {feature}
	} else {
		if feature in r.features_tried {return false}
		if now || !threads {
			r.features_tried += {feature}
			r.later -= {feature}
			keys: Maybe([]Pipeline_Key)
			if len(r.pipeline_keys) > 0 {keys = r.pipeline_keys[:]}
			create_pipelines(r, {.Any, tracer}, programs = true, feature = feature, keys = keys)
		} else if feature_ask(r, feature) {
			return false
		}
	}
	return feature_ready(r, feature, tracer)
}

@(private)
feature_ready :: proc(r: ^Renderer, feature: Render_Feature, tracer: Pipeline_Rays) -> bool {
	list: Pipeline_List
	pipelines_list(r, &list)
	info := rhi.device_info(r.device)
	for item in list.items[:list.count] {
		of, optional := pipeline_feature(item.id)
		if !optional || of != feature || !item.required || item.rays != .Any && item.rays != tracer || !pipeline_possible(info, item) {continue}
		if item.target == nil || item.target^ == 0 {return false}
	}
	r.features_ready += {feature}
	return true
}

// With pipelines_async: the pipelines renderer_feature makes for a feature,
// asked for as a frame asks for any (pipeline_make): those the driver has to
// compile of the threads, which no frame then waits for. early: ahead of the
// frames that draw it, behind what frames go without, all of the threads. Of
// the Surface programs, those of the rows of the scene the feature draws
// (feature_programs), and with the decals what the resolve applies them with
// (resolve_decals_listed): what the first frame that draws the feature takes,
// asked for at once, so the driver has it all together and that frame asks
// for nothing more. True while the feature is not all there: the threads have
// some to make (renderer_feature says when they are in place), no job was
// free for some, which are asked for again when one is (features_short), or
// there was no memory to list them, and the next frame that needs the feature
// asks again. A transaction that may allocate.
@(private)
feature_ask :: proc(r: ^Renderer, feature: Render_Feature, early := false) -> bool {
	// The list leaves out the features left for later.
	later := feature in r.later
	r.later -= {feature}
	list: Pipeline_List
	builds, no_builds := make([dynamic]Pipeline_Build, 0, len(list.items), context.temp_allocator)
	only := feature_programs(r, feature)
	wanted := bit_set[Pipeline_Rays]{.Any, .Hardware if r.hardware_rt else .Software}
	listed := no_builds == nil && pipeline_builds(r, &list, &builds, wanted, true, feature, &only)
	// What the runs bound of it (pipeline_keys.odin) comes with it.
	listed &&= len(r.pipeline_keys) == 0 || pipeline_keys_listed(r, &list, &builds, wanted, r.pipeline_keys[:])
	listed &&= feature != .Decals || resolve_decals_listed(r, &list, &builds)
	asked := 0
	if listed {
		for build in builds {
			if !pipeline_make(r, build.target, build.graphics, build.compute, early = early, asker = .Ahead if early else .Feature, feature = feature) {break}
			asked += 1
		}
	}
	// What was listed and not asked for is as it was before, the last listed
	// first: whoever lists it again asks for it.
	#reverse for build in builds[asked:] {pipeline_unlisted(r, build.target)}
	if !listed {
		if !early {
			r.pipeline_thread.unqueued = r.frame + 1
			set_error(r, "pipelines: out of memory listing %v", feature)
		}
		if later {r.later += {feature}}
		return true
	}
	r.features_tried += {feature}
	if asked < len(builds) {r.features_short += {feature}} else {r.features_short -= {feature}}
	if asked == len(builds) && !feature_pending(r, feature) {return false}
	r.features_making += {feature}
	return true
}

// A pipeline listed to be made into target (pipeline_builds,
// resolve_decals_listed) that is not asked for after all: its variant, the
// entry of the stage of a program or the stage of its points or vertices is
// as before it was listed. Those listed after it went first, so an entry that
// goes is the last of its run in the table.
@(private)
pipeline_unlisted :: proc(r: ^Renderer, target: ^rhi.Pipeline) {
	if v := variant_of(r, target); v != nil {v.state = .None; return}
	if at := uintptr(target) - uintptr(&r.program_graphics); at < size_of(r.program_graphics) {
		r.program_graphics[at / size_of(Program_Graphics)] = {}
		return
	}
	for table in ([4]^Program_Computes{&r.points.stages, &r.vertex_stages, &r.raster_stages[.View], &r.raster_stages[.Shadow]}) {
		if at := uintptr(target) - uintptr(&table.pipelines); at < size_of(table.pipelines) {table.asked[at / size_of(rhi.Pipeline)] = false}
	}
}

// With the decals, into builds: the resolve that applies what they leave,
// for the targets a view of the scene may have (resolve_id: reflectance or
// layers only where an instance has them) and for each Surface program of its
// opaque materials. list: scratch. False when builds has no memory: what is
// in builds is listed, and nothing else (pipeline_unlisted).
@(private)
resolve_decals_listed :: proc(r: ^Renderer, list: ^Pipeline_List, builds: ^[dynamic]Pipeline_Build) -> bool {
	s := &r.scene
	needs := gbuffer_needs(s, nil) + r.gbuffer_asked
	compact := layers_format(needs) == .R32_Uint
	pipelines_list(r, list)
	for item in list.items[:list.count] {
		#partial switch item.id {
		case .Resolve_Plain:
		case .Resolve:        if .Reflectance not_in needs {continue}
		case .Resolve_Layers:  if compact || .Layers not_in needs {continue}
		case .Resolve_Compact: if !compact {continue}
		case .Resolve_Sparse: if .Program_Layers in needs || .Layers not_in needs {continue}
		case:                 continue
		}
		target := pipeline_slot(r, item.id, .Any, {VIS_RESOLVE_FRAG_DECALS}) if item.target == &r.pipelines[item.id] else nil
		v := variant_of(r, target) if target != nil else nil
		if v == nil || v.state != .None {continue}
		graphics, _ := pipeline_desc(r, item, v.constants)
		if _, error := append(builds, Pipeline_Build{target = target, graphics = graphics, cost = pipeline_cost(graphics, {})}); error != nil {return false}
		v.state = .Asked
		if item.id == .Resolve_Sparse {continue}
		for program in renderer_programs(r) {
			if program.domain != .Surface || !program_bit_has(&s.active_opaque_programs, program.id) {continue}
			entry, found := program_graphics_entry(r, target, program.id)
			code := program_stage(r, graphics.fragment, program.id, report = false)
			if entry == nil || found || code == nil {continue}
			entry^ = {target = target, program = program.id, code = code}
			desc := graphics
			desc.fragment, desc.name = code, code.name
			if _, error := append(builds, Pipeline_Build{target = &entry.pipeline, graphics = desc, cost = pipeline_cost(desc, {})}); error != nil {
				entry^ = {}
				return false
			}
		}
	}
	return true
}

// What a feature left for later draws arrived in the scene (glass, with what
// loads near the views): with pipelines_async its pipelines are asked for
// ahead of the first frame that has it in view, which would draw without it
// while the driver makes them.
@(private)
feature_ahead :: proc(r: ^Renderer, feature: Render_Feature) {
	if feature in r.later && feature not_in r.features_tried && r.pipelines_async && r.pipeline_thread != nil && !r.ui_only {feature_ask(r, feature, early = true)}
}

// The pipelines renderer_init made, those of the stages of programs included:
// fewer with Renderer_Desc.later.
renderer_pipelines_started :: proc(r: ^Renderer) -> int {return r.pipelines_started}

// The tracer settings ask for: hardware where the device has ray queries
// that passed the self-test and they do not ask for software.
@(private)
tracer_wanted :: proc(r: ^Renderer, settings: Settings) -> Pipeline_Rays {
	return .Hardware if rhi.device_info(r.device).features.ray_query && r.hardware_rt_verified && settings.trace_mode != .Software else .Software
}

// Makes the pipelines of the tracer settings ask for that r lacks: a
// transaction that may allocate. Rays are traced by hardware when it is wanted and its pipelines
// are made, and otherwise by software; then r.hardware_rt_note says why.
// retry: the hardware ones that were refused are asked for again. False, with
// r.error, when the software ones are not made.
@(private)
tracer_settle :: proc(r: ^Renderer, settings: Settings, retry: bool) -> (hardware: bool, ok: bool) {
	if r.ui_only {return false, true}
	r.tracer_deferred, r.tracer_waiting = false, false
	if tracer_wanted(r, settings) == .Hardware {
		if retry && tracer_missing(r, .Hardware) != "" {create_pipelines(r, {.Hardware}, programs = true, asker = .Tracer)}
		missing := tracer_missing(r, .Hardware)
		if missing == "" {r.hardware_rt_note = ""; return true, true}
		r.hardware_rt_note = fmt.bprintf(r.note_buffer[:], "the pipeline %s of rays traced by hardware was not made (%s): rays are traced by software. A newer GPU driver may make it", missing, rhi.device_error(r.device))
	}
	when !SOFTWARE_TRACER {
		if settings.trace_mode == .Software {set_error(r, "rays are traced by software only on Vulkan: on Metal Settings.trace_mode is Auto or Hardware")}
		else {set_error(r, "Metal traces rays by hardware alone, and the pipeline %s of them was not made (%s): a newer macOS may make it", tracer_missing(r, .Hardware), rhi.device_error(r.device))}
		return false, false
	}
	if tracer_missing(r, .Software) == "" {return false, true}
	if hardware, lacking := tracer_lacking(r, rhi.device_info(r.device).features.ray_query && r.hardware_rt_verified); lacking {return hardware, true}
	if !create_pipelines(r, {.Software}, programs = true, asker = .Tracer) || tracer_missing(r, .Software) != "" {
		set_error(r, "the pipeline %s of rays traced by software was not made (%s). Freeing GPU memory or a newer GPU driver may make it", tracer_missing(r, .Software), rhi.device_error(r.device))
		return false, false
	}
	return false, true
}

// While the stages of rays traced by software that settings ask for have no
// code (a generation for development left them, as the runs of the project
// traced by hardware): they are asked for (renderer_stages_lack), and until a
// reload brings them (renderer_publish_shader_reload) rays are traced by
// hardware where the device can, with the same image, and otherwise frames
// draw their UI and no scene (tracer_waiting). lacking false: they have code.
@(private)
tracer_lacking :: proc(r: ^Renderer, hardware_possible: bool) -> (hardware, lacking: bool) {
	if renderer_stages_lack(r, {.Software_Rays}) == {} {return false, false}
	if hardware_possible {
		if tracer_missing(r, .Hardware) != "" {create_pipelines(r, {.Hardware}, programs = true, asker = .Tracer)}
		if tracer_missing(r, .Hardware) == "" {
			r.tracer_deferred = true
			r.hardware_rt_note = "the stages of rays traced by software are being compiled: rays are traced by hardware until they are"
			return true, true
		}
	}
	r.tracer_waiting = true
	r.hardware_rt_note = "the stages of rays traced by software are being compiled: frames draw no scene until they are"
	return false, true
}

// The stages of r that none of the pipelines its frames run now is made of:
// those of the rays it does not trace and of pipelines the device does not
// make. A generation that changes only these
// leaves the image as it is.
renderer_shaders_idle :: proc(r: ^Renderer) -> (idle: [Shader_Id]bool) {
	list: Pipeline_List
	pipelines_list(r, &list)
	busy: [Shader_Id]bool
	// A keyed variant can draw while the generic pipeline is still queued.
	variants: [Pipeline_Id]bit_set[Pipeline_Rays]
	for v in r.variants[:r.variant_count] {
		if v.pipeline != 0 {variants[v.id] += {v.rays}}
	}
	tracer := Pipeline_Rays.Hardware if r.hardware_rt else .Software
	for item in list.items[:list.count] {
		made := item.target != nil && item.target^ != 0 || pipeline_item_rays(r, item) in variants[item.id]
		used := made && (item.rays == .Any || item.rays == tracer)
		for id in item.shaders {
			if used {busy[id] = true} else {idle[id] = true}
		}
	}
	for id in Shader_Id {idle[id] &&= !busy[id]}
	return
}

// These need a device that clips by a plane a vertex shader writes.
@(private)
pipeline_uses_clip_distance :: proc(id:Pipeline_Id)->bool {
    #partial switch id {
    case .Visibility_Clip,.Visibility_Two_Sided_Clip,.Visibility_Tested_Clip,.Visibility_Tested_Two_Sided_Clip,.Resolve_Nested,.Resolve_Nested_Plain,.Resolve_Nested_Layers,.Resolve_Nested_Compact,.Nested_Prime,.Nested_Reflectance: return true
    }
    return false
}

@(private)
ensure_blit_pipeline :: proc(r: ^Renderer, format: rhi.Format) -> bool {
	if r.pipelines[.Blit] != 0 && r.blit_format == format {return true}
	if r.pipelines[.Blit] != 0 {rhi.pipeline_destroy(r.device, r.pipelines[.Blit])}
	r.pipelines[.Blit] = rhi.pipeline_create_graphics(r.device, {
		vertex = &r.shader_codes[.Fullscreen_Vert], fragment = &r.shader_codes[.Blit_Frag],
		color_formats = {0 = format}, color_count = 1, name = "present blit",
	})
	r.blit_format = format
	return r.pipelines[.Blit] != 0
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
	r.demand = {} // the atlas also supplies glyphs of world panels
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
	r.demand.ui_valid = false
	return true
}

// Changes settings between frames. Returns false (and keeps the old settings)
// when the request is invalid, or when the device does not make the pipelines
// of the tracer it switches to: r.error says which. A change starts again only
// what was made with the fields that changed: histories, probes and targets
// that do not depend on them stay.
renderer_apply_settings :: proc(r: ^Renderer, settings: Settings) -> bool {
	if settings.probe_spacing <= 0 {return false}
	if settings.probe_grid < 4 || settings.probe_grid > PROBE_GRID_MAX || settings.probe_grid % 2 != 0 || settings.probe_cascades < 1 || settings.probe_cascades > VOLUME_CASCADES_MAX {return false}
	if settings.light_budget > LIGHT_CUT_MAX || settings.glass_layers < 1 || settings.glass_layers > GLASS_LAYERS_MAX {return false}
	if !(settings.wind_distance >= 0) || !(settings.sun_distance >= 0) || !(settings.geometry_detail >= 0) {return false}
	hardware, made := tracer_settle(r, settings, retry = settings.trace_mode != r.settings.trace_mode)
	if !made {return false}
	hardware = geometry_migrate(r, hardware)
	old := r.settings
	r.settings = settings
	if old.texture_max_size != settings.texture_max_size || old.texture_pool_megabytes != settings.texture_pool_megabytes {r.textures.residency.retarget = true}
	// The probe volume: its layout, or what its rays see of the sun.
	volume := old.probe_spacing != settings.probe_spacing || old.probe_grid != settings.probe_grid || old.probe_cascades != settings.probe_cascades || old.probe_rays != settings.probe_rays || old.probe_budget != settings.probe_budget
	volume ||= old.sun_shadows != settings.sun_shadows
	// The light the probes gather, in the volume they have.
	// Whether the local lights cast shadows: the tree of the lights is built again, those without in a tree of their own.
	local := old.local_shadows != settings.local_shadows
	if local {r.scene.lights_stale = true}
	gathered := old.light_budget != settings.light_budget || old.sun_radius != settings.sun_radius || local
	if volume {ddgi_release(r)} else if gathered {scene_relit(&r.scene)}
	// The worlds not shown kept light gathered with the settings before.
	if volume || gathered {world_light_destroy(r)}
	traced := old.sun_shadows != settings.sun_shadows || local
	layers := old.glass_layers != settings.glass_layers
	resolution := old.resolution != settings.resolution || old.render_scale != settings.render_scale
	// The targets of a pass turned off go.
	unscattered := old.subsurface && !settings.subsurface
	// Targets a frame in flight may still read.
	if layers || resolution || unscattered {rhi.device_wait_idle(r.device)}
	for view in views_all(r) {
		t := &view.targets
		if traced {t.taa_valid = false}
		if layers {destroy_glass_targets(r, t)}
		if unscattered {shared_targets_release(r, t.subsurface[:])}
	}
	if hardware != r.hardware_rt {
		r.hardware_rt = hardware
		// The features are asked for again with the pipelines of the other tracer.
		r.features_ready, r.features_tried, r.features_making, r.features_short = {}, {}, {}, {}
		// The poses refit only the structures the rays use: those of the others are as old as the switch.
		// The tables of the batches list the instances of a native TLAS only while rays are traced by hardware.
		for handle in r.scene.pose_active {if p := pose_get(&r.scene, handle); p != nil {p.dirty, p.retrace = true, true}}
		r.scene.batch.built = false
		r.scene.tlas_off, r.scene.tlas_stale = r.hardware_rt, true
		r.scene.instances_dirty = true
		r.scene.geometry_dirty = true
		if r.hardware_rt {
			// A mesh registered while rays were traced by software has no native structure yet: the next publication builds it.
			r.scene.tlas_dirty, r.scene.instance_capacity = true, 0
		} else {
			// A mesh registered while rays were traced by hardware has no software trees yet.
			for m, index in r.scene.meshes {
				if m.rays[0].bvh_node_count == 0 && m.vertex_count > 0 && !mesh_rays_complete(r, u32(index)) {
					set_error(r, "the software BVH of mesh %d", index)
					return false
				}
			}
			for handle in r.scene.pose_active {
				if p := pose_get(&r.scene, handle); p != nil && p.bvh_node_count == 0 {
					if !pose_sw_bvh_init(r, p) {
						set_error(r, "the software BVH of pose %d", handle)
						return false
					}
				}
			}
			batches_trees_build(r)
		}
	}
	// The views of several are made again at their next frame, at the scale it gives them.
	if resolution {
		destroy_targets(r, &r.main.targets, shadows = true)
		if !create_targets(r, &r.main, r.window_width, r.window_height, window_render_scale(r, f32(r.window_height)), pixel_density(r), true) {return false}
	}
	return true
}

hardware_ray_tracing_active :: proc(r: ^Renderer) -> bool {return r.hardware_rt}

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

// The other textures of the targets of a view but the depth of its glass
// (glass_zbuffer), made or not: its own, which what frees them and what
// counts their memory read from this one list.
@(private)
TARGET_TEXTURES :: 32
@(private)
targets_textures :: proc(t: ^Targets) -> (all: [TARGET_TEXTURES]rhi.Texture) {
	fixed := [?]rhi.Texture{
		t.taa[0], t.taa[1], t.taa_frames[0], t.taa_frames[1], t.hiz[0], t.hiz[1], t.ldr, t.generated,
		t.highlight, t.highlight_depth, t.highlight_filtered, t.gi_given, t.reactive, t.aerial, t.ui_blur[0], t.ui_blur[1],
		t.shadow_atlas.depth,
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

// shadows: the maps of the shadows stay, for the view made again at another
// size, whose tiles lie in the world.
@(private)
destroy_targets :: proc(r: ^Renderer, t: ^Targets, shadows := false) {
	d := r.device
	kept: Shadow_Atlas
	if shadows {
		kept = t.shadow_atlas
		t.shadow_atlas = {}
	}
	defer t.shadow_atlas = kept
	for tex in targets_textures(t) {if tex != 0 {rhi.texture_destroy(d, tex)}}
	if t.direct_tiles != 0 {rhi.buffer_destroy(d, t.direct_tiles)}
	transient_release(r, t)
	shared_targets_release(r, targets_frame(&t.frame))
	destroy_glass_targets(r, t)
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

// The sixth target of the G-buffer: F0 as a color and the grazing reflectance
// (specular_pack in brdf.slang). It exists while a surface needs it.
@(private)
ensure_surface_target :: proc(r: ^Renderer, t: ^Targets) -> bool {
	return target(r, nil, &t.surface, t.full_width, t.full_height, .RGBA8_Srgb, {.Color_Target, .Sampled}, "surface reflectance", shared = true)
}

// Only the ordinary rows can write layers as a sparse RGBA32 storage image.
// An attachment also written by Surface programs can fit in a single word.
@(private)
layers_format :: proc "contextless" (needs: Gbuffer_Needs) -> rhi.Format {
	return .R32_Uint if {.Layers, .Program_Layers} <= needs && .Wide not_in needs else .RGBA32_Uint
}

@(private)
release_layer_targets :: proc(r: ^Renderer, t: ^Targets) {
	shared_targets_release(r, targets_frame(&t.layer_targets))
	// Let the next transient key drop the back channel unless this world needs it.
	t.contact_back = 0
}

@(private)
ensure_layers_target :: proc(p: ^Pass) -> bool {
	r, t := p.r, p.t
	format := layers_format(p.gbuffer)
	if t.layers != 0 && rhi.texture_desc(r.device, t.layers).format == format {return true}
	usage := rhi.Texture_Usage{.Color_Target, .Sampled}
	if format == .RGBA32_Uint {usage += {.Storage}}
	if !target(r, nil, &t.other_layers, t.full_width, t.full_height, format, usage, "material layers", shared = true) {return false}
	t.layers, t.other_layers = t.other_layers, t.layers
	return true
}

// A pipeline of the G-buffer with the target of the instance ids after its
// others, while the shaders ask for it.
@(private)
gbuffer_ids :: proc(desc: rhi.Graphics_Pipeline_Desc, ids: bool) -> rhi.Graphics_Pipeline_Desc {
	desc := desc
	if ids {desc.color_formats[desc.color_count] = .R32_Uint; desc.color_count += 1}
	return desc
}

@(private)
ensure_instance_target :: proc(r: ^Renderer, t: ^Targets) -> bool {
	return target(r, nil, &t.instance, t.full_width, t.full_height, .R32_Uint, {.Color_Target, .Sampled}, "instance ids", shared = true)
}

// Where the vertex hook moved each pixel from where it rests, which the
// resolve writes while a batch gives the hook values (gbuffer.slang).
@(private)
ensure_rest_target :: proc(r: ^Renderer, t: ^Targets) -> bool {
	return target(r, nil, &t.rest, t.full_width, t.full_height, .RG32_Uint, {.Storage, .Sampled}, "rest", shared = true)
}

// The tile list follows the number of points. The full-size change mask
// survives a change of scale, and is cleared on first allocation.
@(private)
ensure_direct_targets :: proc(r: ^Renderer, cmd: ^rhi.Command_List, t: ^Targets, scale: u32) -> bool {
	if t.direct_scale != scale && t.direct_tiles != 0 {
		rhi.buffer_destroy(r.device, t.direct_tiles)
		t.direct_tiles = 0
	}
	t.direct_scale = scale
	width, height := (t.full_width + scale - 1) / scale, (t.full_height + scale - 1) / scale
	if !target(r, cmd, &t.direct_marks, t.full_width, t.full_height, .R8_Unorm, HISTORY_USAGE, "direct marks", true, true) {return false}
	if t.direct_tiles == 0 {
		points := DIRECT_TILES_REGIONS * direct_tile_count(width, height)
		pixels := min(direct_tile_count(t.full_width, t.full_height), DIRECT_TILE_LIMIT)
		words := DIRECT_TILES_HEADER + max(points, 2 * pixels)
		t.direct_tiles = rhi.buffer_create(r.device, {size = u64(words) * size_of(u32), usage = {.Storage, .Indirect}, name = "direct tiles"})
		if t.direct_tiles == 0 {set_error(r, "direct tiles: %s", rhi.device_error(r.device)); return false}
	}
	return true
}

// The tiles of DIRECT_TILE points a side across points of the direct light.
@(private)
direct_tile_count :: proc(width, height: u32) -> u32 {
	return ((width + DIRECT_TILE - 1) / DIRECT_TILE) * ((height + DIRECT_TILE - 1) / DIRECT_TILE)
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
	return views_render_scale(r.settings.resolution, height, pixel_density(r), r.settings.render_scale)
}

// Of the device pixels of views that span `height` of them, what a target of
// lines draws the scene at; 0 lines, automatic: resolution_auto of the points
// they span at share.
views_render_scale :: proc "contextless" (lines: u32, height, density: f32, share: f32) -> f32 {
	if height <= 0 {return 1 / density}
	target := f32(lines) if lines != 0 else f32(resolution_auto(height / density, share))
	return min(max(target / height, RENDER_SCALE_MIN / density), 1 / density)
}

// The lines of Settings.resolution a pixel per point always reaches: views draw those they span.
RESOLUTION_NATIVE :: u32(16384)

// The lines the automatic resolution draws views that span `points` lines
// of points: share of them (Settings.render_scale), within RENDER_SCALE_MIN
// and 1; a share that is not a number is 1.
resolution_auto :: proc "contextless" (points: f32, share: f32) -> u32 {
	share := clamp(share, RENDER_SCALE_MIN, 1) if share == share else 1
	return max(u32(points * share + 0.5), 1)
}

// The least of a pixel per point the views of the window are drawn at.
RENDER_SCALE_MIN :: f32(0.25)

// The device pixels views that span `shown` of them together draw the scene
// at, width and height, for a target of lines (Settings.resolution).
views_render_size :: proc "contextless" (lines: u32, shown: [2]u32, density: f32, share: f32) -> [2]u32 {
	scale := views_render_scale(lines, f32(shown.y), density, share)
	return {render_extent(shown.x, scale), render_extent(shown.y, scale)}
}

// What the views of the window draw the scene at and what they span, which
// is the size their image is shown at, in device pixels: the window's until a
// frame lays them out.
renderer_window_views :: proc(r: ^Renderer) -> (rendered, shown: [2]u32) {
	shown = r.views_span if r.views_span.x > 0 && r.views_span.y > 0 else {r.window_width, r.window_height}
	t := &r.main.targets
	if r.view_count == 1 {t = &r.views[0].targets}
	if t.output_width == shown.x && t.output_height == shown.y && t.width > 0 && t.height > 0 {
		return {t.width, t.height}, shown
	}
	// Before layout, or for tiles that span only part of the window, the
	// span has no target of its own. All tiles draw the same share. A capture
	// draws the full targets even while the controller remembers a smaller scale.
	rendered = views_render_size(r.settings.resolution, shown, pixel_density(r), r.settings.render_scale)
	if r.view_count > 1 && (t.width < t.full_width || t.height < t.full_height) {
		scale := r.dynamic_resolution.scale
		rendered = {drawn_extent(rendered.x, scale), drawn_extent(rendered.y, scale)}
	}
	return
}

@(private)
render_extent :: proc "contextless" (output: u32, scale: f32) -> u32 {return max(u32(f32(output) * scale + 0.5), 8)}

// Of the targets of a view at the internal resolution, the share of their
// width and height a frame draws (Gpu_Frame.screen): 1 but under dynamic resolution.
target_share :: proc "contextless" (t: ^Targets) -> [2]f32 {
	return {f32(t.width) / f32(max(t.full_width, 1)), f32(t.height) / f32(max(t.full_height, 1))}
}

// Of a side of `output` device pixels drawn at `rendered`, what the image is
// resolved at: a pixel per point, never under what is drawn nor over the output;
// the tonemap then scales it up to the device pixels.
@(private)
resolved_extent :: proc "contextless" (output, rendered: u32, density: f32) -> u32 {
	return clamp(render_extent(output, 1 / max(density, 1)), rendered, output)
}

// The targets of a view: what it shows and, but for the main view, those
// every frame of its scene writes (scene_targets); those of an effect are
// made when the view first runs it. width and height: what the view shows, in
// device pixels, and scale what the scene is drawn at of them:
// window_render_scale for a view of the window, 1 for one drawn into a
// texture; density: its device pixels per point, pixel_density for a view of
// the window, 1 for a texture. main: the view the UI of the screen is
// composed on, which holds its isolated layers and draws a scene only while
// the window has no views.
@(private)
create_targets :: proc(r: ^Renderer, v: ^View_State, width, height: u32, scale, density: f32, main := false) -> bool {
	t := &v.targets
	d := r.device
	t.output_width = width
	t.output_height = height
	t.full_width = render_extent(width, scale)
	t.full_height = render_extent(height, scale)
	t.width, t.height = t.full_width, t.full_height
	t.resolved_width = resolved_extent(width, t.full_width, density)
	t.resolved_height = resolved_extent(height, t.full_height, density)
	t.ldr = rhi.texture_create(d, {width = t.output_width, height = t.output_height, format = .RGBA8_Unorm, usage = {.Color_Target, .Sampled, .Transfer_Src}, name = "ldr"})
	if t.ldr == 0 {set_error(r, "render targets: %s", rhi.device_error(d)); return false}
	if main {return ui_layer_targets(r, t.ui_layers[:], t.ui_blur[:], t.output_width, t.output_height)}
	return scene_targets(r, v)
}

// The targets every frame of the scene of a view writes, of the sizes
// create_targets gave it: the main view makes them the first frame it draws
// the scene (main_scene_release).
@(private)
scene_targets :: proc(r: ^Renderer, v: ^View_State) -> bool {
	t := &v.targets
	d := r.device
	if t.reactive != 0 && t.hiz[0] != 0 && t.hiz[1] != 0 {return true}
	full :: proc(r: ^Renderer, t: ^Targets, texture: ^rhi.Texture, format: rhi.Format, usage: rhi.Texture_Usage, name: string) -> bool {
		return target(r, nil, texture, t.full_width, t.full_height, format, usage, name, shared = true)
	}
	attachment := rhi.Texture_Usage{.Color_Target, .Sampled}
	ok := full(r, t, &t.depth, .D32_Float, {.Depth_Target, .Sampled}, "depth") // sampled: a custom pass of a pipeline reads it
	// sRGB keeps dark base colors free of banding in 8 bits; its alpha (metallic) stays linear.
	ok &&= full(r, t, &t.program_depth, .D16_Unorm, {.Depth_Target, .Transient}, "program depth") // lives within the pass of the resolve
	ok &&= full(r, t, &t.albedo, .RGBA8_Srgb, attachment, "gbuffer albedo")
	ok &&= full(r, t, &t.normal, .RGBA16_Float, attachment, "gbuffer normal")
	ok &&= full(r, t, &t.emission, .RGBA16_Float, attachment, "gbuffer emission")
	ok &&= full(r, t, &t.motion, .RG16_Float, attachment, "gbuffer motion")
	ok &&= full(r, t, &t.linear_depth, .R32_Float, attachment, "gbuffer depth")
	ok &&= full(r, t, &t.display, .RGBA16_Float, HISTORY_USAGE + {.Transfer_Src}, "display") // copied into scene_copy
	if !ok {return false}
	// Level 0 covers the view in texels of 2x2 pixels, each level above it
	// those of the one below, to a single texel (hiz.comp): levels of powers
	// of two hold each of them.
	side := [2]u32{1, 1}
	for &extent, axis in side {for extent < (([2]u32{t.full_width, t.full_height}[axis] + 1) / 2) {extent *= 2}}
	levels: u32 = 1
	for (max(side.x, side.y) >> levels) > 0 && levels < rhi.MAX_TEXTURE_MIPS {levels += 1}
	t.hiz_levels = levels
	for i in 0 ..< 2 {if t.hiz[i] != 0 {continue}; t.hiz[i] = rhi.texture_create(d, {width = side.x, height = side.y, mip_levels = levels, format = .R32_Float, usage = {.Sampled, .Storage}, name = "depth pyramid"})}
	t.hiz_valid = false
	if !target(r, nil, &t.reactive, t.full_width, t.full_height, .R8_Unorm, attachment + {.Storage}, "blended coverage") {return false}
	t.needs_clear = true
	v.has_previous = false
	all := []rhi.Texture{t.hiz[0], t.hiz[1], t.reactive}
	for tex in all {if tex == 0 {set_error(r, "render targets: %s", rhi.device_error(d)); return false}}
	return true
}

// While views of their own draw the window, the main view keeps only what
// shows them and its UI: what it drew its scene with goes, histories and maps
// of the shadows too. A transaction of the frame the views change.
@(private)
main_scene_release :: proc(r: ^Renderer) {
	t := &r.main.targets
	if t.depth == 0 {return}
	kept := t^
	t.ldr, t.generated, t.ui_layers, t.ui_blur = 0, 0, {}, {}
	destroy_targets(r, t)
	t.width, t.height, t.full_width, t.full_height = kept.width, kept.height, kept.full_width, kept.full_height
	t.resolved_width, t.resolved_height = kept.resolved_width, kept.resolved_height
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
	r.demand = {}
	r.window_width = width
	r.window_height = height
	r.ui_scale = scale
	r.pixel_density = density
	rhi.device_wait_idle(r.device)
	destroy_view_targets(r)
	destroy_targets(r, &r.main.targets, shadows = true)
	create_targets(r, &r.main, width, height, window_render_scale(r, f32(height)), density, true)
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

// The same camera layer, owner and fade test for ordinary and blended instances.
// Viewmodels have no layer and use the box placed for their own camera.
@(private)
instance_view_box :: proc(s: ^Scene_State, f: ^Gpu_Frame, index: u32) -> (box: mm.Aabb, draws: bool) {
	inst := &s.instances[index]
	if instance_values_fade(s, inst.material_values) >= 1 {return}
	if inst.meta.x & INSTANCE_VIEWMODEL != 0 {return viewmodel_drawn(s, f, index)}
	flags := inst.meta.w
	layers := flags >> INSTANCE_LAYERS_SHIFT
	owner := f.own & 0xff
	own := owner != 0 && flags & INSTANCE_FLAG_OWNED != 0 && (flags >> INSTANCE_OWNER_SHIFT) & 3 == owner - 1
	if layers & f.layers & LAYERS_ALL == 0 || own && (layers & (f.layers >> 16) != 0 || f.own >> 16 == 65535) {return}
	return {inst.bounds_min.xyz, inst.bounds_max.xyz}, true
}

// A nil frame asks what to prewarm for the entire scene. The attachments of
// a draw depend only on its visible writers. Ray hits keep the world tables.
@(private)
gbuffer_needs :: proc(s: ^Scene_State, f: ^Gpu_Frame) -> (needs: Gbuffer_Needs) {
	for entry in s.writers {
		if entry.needs <= needs {continue}
		if f != nil {
			box, draws := instance_view_box(s, f, entry.instance)
			if !draws || !mm.frustum_overlaps_aabb(transmute(mm.Frustum)f.frustum, box) {continue}
		}
		needs += entry.needs
	}
	for entry in s.batch.writers {
		if entry.needs <= needs {continue}
		if f != nil {
			layers := s.batch.rows[entry.instance].meta.w >> INSTANCE_LAYERS_SHIFT
			if layers & f.layers & LAYERS_ALL == 0 ||
			   !mm.frustum_overlaps_aabb(transmute(mm.Frustum)f.frustum, s.batch.boxes[entry.instance]) {continue}
		}
		needs += entry.needs
	}
	return
}
