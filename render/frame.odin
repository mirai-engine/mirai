package mirai_render

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:time"
import "mirai:rhi"
import mm "mirai:std/math"
import "mirai:render/abi"
import "mirai:std/base"

// Binding slots.
SLOT_FRAME          :: abi.SLOT_FRAME
SLOT_PARAMS         :: abi.SLOT_PARAMS
SLOT_LINEAR_SAMPLER :: abi.SLOT_LINEAR_SAMPLER
SLOT_POINT_SAMPLER  :: abi.SLOT_POINT_SAMPLER
SLOT_INSTANCES      :: abi.SLOT_INSTANCES
SLOT_MESHES         :: abi.SLOT_MESHES
SLOT_VERTICES       :: abi.SLOT_VERTICES
SLOT_INDICES        :: abi.SLOT_INDICES
SLOT_MATERIALS      :: abi.SLOT_MATERIALS
SLOT_LIGHTS         :: abi.SLOT_LIGHTS
SLOT_LIGHT_TREE     :: abi.SLOT_LIGHT_TREE
SLOT_BLAS_NODES     :: abi.SLOT_BLAS_NODES
SLOT_BLAS_TRIANGLES :: abi.SLOT_BLAS_TRIANGLES
SLOT_TLAS_NODES     :: abi.SLOT_TLAS_NODES
SLOT_TLAS_REFS      :: abi.SLOT_TLAS_REFS
SLOT_MATERIAL_SAMPLER :: abi.SLOT_MATERIAL_SAMPLER
SLOT_PROBES         :: abi.SLOT_PROBES
SLOT_IRRADIANCE     :: abi.SLOT_IRRADIANCE
SLOT_POINTS         :: abi.SLOT_POINTS // the material points (points.odin)
SLOT_PASS0          :: abi.SLOT_PASS0
SLOT_PASS1          :: abi.SLOT_PASS1
SLOT_PASS2          :: abi.SLOT_PASS2
SLOT_PASS3          :: abi.SLOT_PASS3
SLOT_PASS4          :: abi.SLOT_PASS4
SLOT_PASS5          :: abi.SLOT_PASS5
SLOT_PASS6          :: abi.SLOT_PASS6
SLOT_PASS7          :: abi.SLOT_PASS7
SLOT_PASS8          :: abi.SLOT_PASS8
SLOT_PASS9          :: abi.SLOT_PASS9
SLOT_TLAS           :: abi.SLOT_TLAS
SLOT_SURFACE        :: abi.SLOT_SURFACE
SLOT_VIEWS          :: abi.SLOT_VIEWS
SLOT_LAYERS         :: abi.SLOT_LAYERS
SLOT_DISTANCE       :: abi.SLOT_DISTANCE
SLOT_LIGHT_LISTS    :: abi.SLOT_LIGHT_LISTS
SLOT_REST           :: abi.SLOT_REST
SLOT_AERIAL         :: abi.SLOT_AERIAL
SLOT_DIRECT_BLOCKERS :: abi.SLOT_DIRECT_BLOCKERS
SLOT_MEDIA          :: abi.SLOT_MEDIA
SLOT_GLASS_DEPTH    :: abi.SLOT_GLASS_DEPTH
// The clusters the draws of the passes that draw instances by themselves take (cluster_draws.odin).
SLOT_DRAW_CLUSTERS  :: abi.SLOT_DRAW_CLUSTERS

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
	invalid_access: bool, // an extension attempted an undeclared resource access
	texture:   bool, // drawn into a texture: nothing of the window goes over it
	offscreen: bool, // a frame no window shows: it leaves what lights the world to those that are
	settle_gi: bool, // with offscreen: updates the probe volume of the world shown without presenting
	inspection: View_Inspection,
	wide:      View_Wide, // of a view into a texture: its image is kept wide too
	view_matrix, unjittered: Mat4,
	jitter:    Vec2,
	jitter_phases: u32, // of the sequence the jitter of the view follows; 0: none
	use_gi, use_probes: bool,
	pyramid_previous: bool, // the depth pyramid of the frame before holds what the view drew then (pass_depth_pyramid)
	pyramid:          bool, // that of this frame holds what the view drew of the opaque scene
	gbuffer:        Gbuffer_Needs, // the attachments and lighting needed by this view
	decals:         bool, // the view can see a decal or an extension requests the Decal stage
	decal_emission: bool, // and one of them emits: the view has the emission target
	shade:          bool, // reconstruct direct and indirect light together in Composite
	classified:     bool, // the pixel tiles of the direct light have separate lists
	coat_tiles:     bool, // classify separates coat tiles from general layered tiles
	scattered:      bool, // the direct light of the view left the light of its subsurfaces in t.subsurface[0]
	maps:           bool, // the view drew the maps of the sun this frame (shadow_atlas_pass)
	instance_count: u32,
	batch_slots:    u32, // instance slots of the batches drawn, after the instances

	draw, draw_forward, draw_glass, draw_overlays: bool, // draw_glass: the glass layers, of glass and lit blends (translucent_in_layers)
	glass_refracts: bool, // a visible entry of the layers lets light through (Translucent.glass): the layers read the scene from a copy
	translucent: []Translucent, // visible prefix of the scene list for this view, sorted back to front
	draw_cursor, cluster_cursor: u32, // the draws and the clusters the passes of the view took so far of the lists of cluster_draws.odin
	blend_draw_room: int, // upper bound on Surface programs across the visible blended instances
	glass_transmits: bool, // a visible layer may take diffuse light from behind
	glass_material_layers: bool,
	glass_layers: int,          // the layers of glass it draws
	blend:   bool,       // the view runs the Blend stage of extensions
	blended: bool,       // a pass of it drew in reactive (Blend stage, additive forward blends): TAA reads the coverage drawn
	composed: bool,      // this view wrote Composition in a translucent pass
	glass:   Glass_Side, // of the Lit or Blend stage being recorded
	glass_layer: int, // the near face of a rear Blend pass
	wet_blend: bool, // effects may draw between an open medium and the scene
	media_fields: Media_Fields, // offered in Gbuffer and consumed by the media of this view
	distorted: bool,        // the Blend stage of this side drew into the distortion target (pass_distortion_begin)
	distortion_drawn: bool, // and that of some side of this frame
	glass_layered: bool, // the layers of glass were drawn before the Lit stage, which runs on each side of them
	glass_medium: u32, // instance plus one of the solid of glass the camera may be in (glass_layers), 0 none
	glass_medium_row: u32, // the row of the material of its medium
	glass_medium_top: f32, // the height of its surface over the camera: the top of its box, or what frame_solid_top said
	glass_cuts: Solid_Cuts, // from the frame's origin into the air spaces around the camera
	gi:    rhi.Texture, // the light of the probe volume at each point of contact.comp, or what a custom pass writes as Gi
	gathered: bool, // gi holds the light of the probe volume (pass_contact)
	shown: rhi.Texture, // the image so far: the Display or the Taa a pass last wrote, which the Output stage finishes
	nested:       [NESTED_VIEW_CAPACITY]Nested_View,
	nested_count: int,
	cost:         rhi.Buffer, // the count of a request the view adds to (cost.odin); 0: none
}

@(private)
or_dummy :: proc(r: ^Renderer, b: rhi.Buffer) -> rhi.Buffer {return b if b != 0 else r.dummy_buffer}

@(private)
texture_or_dummy :: proc(r: ^Renderer, t: rhi.Texture) -> rhi.Texture {return t if t != 0 else r.dummy_texture}

// A geometry stage can run before the first mesh arrives.
@(private)
bind_scene_geometry :: proc(p: ^Pass) {
	r, cmd := p.r, p.cmd
	s := &r.scene
	rhi.cmd_bind_sampler(cmd, SLOT_MATERIAL_SAMPLER, r.material_sampler)
	rhi.cmd_bind_buffer(cmd, SLOT_MESHES, or_dummy(r, s.mesh_buffer))
	rhi.cmd_bind_buffer(cmd, SLOT_VERTICES, or_dummy(r, s.vertex_buffer))
	rhi.cmd_bind_buffer(cmd, SLOT_INDICES, or_dummy(r, s.index_buffer))
}

// Binds the tables of the scene and the constants of the view. Public for
// the pass of an extension that bound other constants.
bind_scene_table :: proc(p: ^Pass) {
	r, cmd := p.r, p.cmd
	s := &r.scene
	rhi.cmd_bind_transient(cmd, SLOT_FRAME, p.constants)
	rhi.cmd_bind_sampler(cmd, SLOT_LINEAR_SAMPLER, r.linear_sampler)
	rhi.cmd_bind_sampler(cmd, SLOT_POINT_SAMPLER, r.point_sampler)
	rhi.cmd_bind_buffer(cmd, SLOT_INSTANCES, or_dummy(r, s.instance_buffer))
	bind_scene_geometry(p)
	rhi.cmd_bind_buffer(cmd, SLOT_MATERIALS, or_dummy(r, s.material_buffer))
	rhi.cmd_bind_texture(cmd, SLOT_SURFACE, texture_or_dummy(r, p.t.surface))
	rhi.cmd_bind_texture(cmd, SLOT_VIEWS, p.t.views if p.t.views != 0 else r.dummy_views)
	rhi.cmd_bind_texture(cmd, SLOT_LAYERS, p.t.layers if p.t.layers != 0 else r.dummy_layers)
	rhi.cmd_bind_texture(cmd, SLOT_REST, p.t.rest if p.t.rest != 0 else r.dummy_rest)
	// Without an atmosphere no pass reads the aerial perspective: any volume stands for it.
	rhi.cmd_bind_texture(cmd, SLOT_AERIAL, p.t.aerial if p.t.aerial != 0 else r.dummy_volume)
	rhi.cmd_bind_buffer(cmd, SLOT_LIGHTS, or_dummy(r, s.light_buffer))
	rhi.cmd_bind_buffer(cmd, SLOT_LIGHT_TREE, or_dummy(r, s.light_tree_buffer))
	rhi.cmd_bind_buffer(cmd, SLOT_BLAS_NODES, or_dummy(r, s.blas_node_buffer))
	rhi.cmd_bind_buffer(cmd, SLOT_BLAS_TRIANGLES, or_dummy(r, s.blas_triangle_buffer))
	rhi.cmd_bind_buffer(cmd, SLOT_TLAS_NODES, or_dummy(r, s.tlas_node_buffer))
	rhi.cmd_bind_buffer(cmd, SLOT_TLAS_REFS, or_dummy(r, s.tlas_ref_buffer))
	if r.hardware_rt && s.tlas != 0 {rhi.cmd_bind_accel(cmd, SLOT_TLAS, s.tlas)}
	g := &r.ddgi
	rhi.cmd_bind_buffer(cmd, SLOT_PROBES, g.probes if g.valid else r.dummy_buffer)
	rhi.cmd_bind_texture(cmd, SLOT_IRRADIANCE, g.irradiance if g.valid else r.dummy_texture)
	rhi.cmd_bind_texture(cmd, SLOT_DISTANCE, g.distance if g.valid else r.dummy_texture)
}

@(private)
set_params :: proc(cmd: ^rhi.Command_List, params: ^$T) {
	rhi.cmd_set_constants(cmd, SLOT_PARAMS, params, size_of(T))
}

@(private)
groups :: proc "contextless" (size, group: u32) -> u32 {return (size + group - 1) / group}

// The next camera reuses the cull state. Keep each camera's capacity demands,
// including those of a nested view whose draw counters are private.
@(private)
cull_stats_fold :: proc(r: ^Renderer, cmd: ^rhi.Command_List, nested: bool) {
	params := [4]u32{u32(nested), 0, 0, 0}
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Cull_Stats_Fold])
	set_params(cmd, &params)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS0, r.stats_buffer)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS1, r.scene.cull_state_buffer)
	rhi.cmd_dispatch(cmd, 1)
}

@(private)
read_stats :: proc(r: ^Renderer, slot: int) {
	if ptr := rhi.buffer_mapped(r.device, r.stats_readback[slot]); ptr != nil {
		stats := (cast(^Gpu_Cull_Stats)ptr)^
		r.stats.visible_instances = stats.visible_instances
		r.stats.visible_triangles = stats.visible_triangles
		r.stats.visible_clusters = stats.visible_clusters
		r.stats.visible_kinds = stats.kinds
		r.stats.tested_kinds = stats.tested
		r.stats.rastered_triangles, r.stats.small_triangles = stats.rastered, stats.small
		r.stats.visible_late = stats.late
		r.stats.cull_dropped = stats.most_dropped
		r.stats.raster_vertices, r.stats.raster_triangles, r.stats.raster_deferred = stats.raster[0], stats.raster[1], stats.raster[2]
		// A list that dropped grows for the frames after, by what it lacked.
		for dropped, list in stats.most_dropped {
			if dropped > 0 && list < .Raster_Vertices {r.scene.cull_wanted[list] = max(r.scene.cull_wanted[list], r.scene.cull_capacity[list] + dropped)}
		}
		most := CULL_MOST
		for &wanted, list in r.scene.cull_wanted {wanted = min(wanted, most[list])}
		// Those of the raster, which a view writes again in each of its rounds,
		// ask for a third of what the view that needs most would hold: it is
		// drawn in up to RASTER_ROUNDS of them.
		shadow_atlas_feedback(r, stats.shadow_need)
		for list, k in ([2]Cull_List{.Raster_Vertices, .Raster_Triangles}) {
			r.scene.cull_wanted[list] = max(r.scene.cull_wanted[list], raster_round_share(stats.most_raster_need[k]))
		}
		r.stats.culled_instances = stats.culled_instances
		r.stats.occluded_instances = stats.occluded_instances
		r.stats.probes_traced = stats.probes_traced
		r.stats.probe_rays_traced, r.stats.probe_hits_lit = stats.probe_rays[0], stats.probe_rays[1]
		r.stats.resolved_pixels, r.stats.resolve_helpers, r.stats.resolve_quads_again = stats.resolved[0], stats.resolved[1], stats.resolved[2]
		r.stats.light_lists = stats.lists
		r.stats.shadow = stats.views_shadow
		r.stats.shadow_rows = stats.shadow_rows
		r.probe.found = stats.probe
	}
	r.stats.timings, _, _ = rhi.frame_timings(r.device)
	r.stats.commands = rhi.frame_commands(r.device)
	total: f32
	for t in r.stats.timings {total += t.ms}
	r.stats.gpu_ms = total
}

// Whether the passes after the G-buffer light layers (their constant
// MIRAI_GBUFFER_NO_LAYERS off): those of the layers target, or a thin diffuse
// transmission the reflectance target holds.
@(private)
pass_lets_through :: proc "contextless" (p: ^Pass) -> bool {return .Layers in p.gbuffer || .Transmission in p.gbuffer}

@(private)
pass_coat_only :: proc "contextless" (p: ^Pass) -> bool {
	return p.nested_count == 0 && .Layers in p.gbuffer && .Beyond_Coat not_in p.gbuffer
}

@(private)
Gbuffer_Layout :: enum u8 {Plain, Reflectance, Layers, Compact}

@(private)
gbuffer_layout :: proc "contextless" (p: ^Pass, sparse := false) -> Gbuffer_Layout {
	if .Layers in p.gbuffer && !sparse {return .Compact if layers_format(p.gbuffer) == .R32_Uint else .Layers}
	return .Reflectance if .Reflectance in p.gbuffer else .Plain
}

// The targets of the G-buffer a view draws to: the reflectance and the
// layers only while a surface in sight needs them, then the instance ids
// while the shaders ask for them.
@(private)
gbuffer_targets :: proc(p: ^Pass, sparse := false) -> (targets: [8]rhi.Texture, count: int) {
	t := p.t
	targets = {t.albedo, t.normal, t.emission, t.motion, t.linear_depth, t.surface, t.layers, 0}
	count = 7 if .Layers in p.gbuffer && !sparse else 6 if .Reflectance in p.gbuffer else 5
	if p.r.frame_layout.instance_ids {targets[count] = t.instance; count += 1}
	return
}

// The raster of the visibility target of a round into depth, a draw of each
// raster bin, indexed by the triangles the round listed of its clusters
// (raster_round_record); a view with a clip plane draws nothing behind it.
// ids, depth: what the pass does first with the visibility target and depth.
@(private)
visibility_pass :: proc(p: ^Pass, round: u32, ids, depth: rhi.Load_Op, depth_target: rhi.Texture, keep_depth, clip: bool) {
	r, cmd, t := p.r, p.cmd, p.t
	s := &r.scene
	names := [abi.RASTER_ROUNDS]string{0 = "visibility", 1 = "visibility late"}
	pass := rhi.Render_Pass_Desc{color_count = 1, name = names[round] if names[round] != "" else "visibility of what found no room", area = {t.width, t.height}}
	pass.colors[0] = {texture = t.visibility, load = ids, store = .Store}
	pass.depth = {texture = depth_target, load = depth, store = .Store if keep_depth else .Dont_Care, clear = 0}
	rhi.cmd_begin_render_pass(cmd, &pass)
	if p.draw {
		rhi.cmd_bind_buffer(cmd, SLOT_PASS0, s.visible_buffer)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS1, s.raster_vertices)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS2, s.raster_ids)
		rhi.cmd_bind_index_buffer(cmd, s.raster_indices)
		first := Pipeline_Id.Visibility_Clip if clip && r.pipelines[.Visibility_Clip] != 0 else .Visibility
		for bin in 0 ..< RASTER_BINS {
			rhi.cmd_bind_pipeline(cmd, r.pipelines[Pipeline_Id(int(first) + bin)])
			rhi.cmd_draw_indexed_indirect(cmd, s.cull_state_buffer, u64(offset_of(Gpu_Cull_State, draws)) + u64(int(round) * RASTER_BINS + bin) * size_of(rhi.Draw_Indexed_Indirect), 1)
		}
	}
	rhi.cmd_end_render_pass(cmd)
}

// The G-buffer from the visibility target, in one pass: the depth of the
// Surface program of each pixel, then the resolve of each program the cull
// saw a cluster of, which runs where that depth is its own. A nested view
// resolves its own pixels over those of its view.
#assert(POINTS_PROGRAM_CAPACITY < 65534, "the 16-bit program depth holds a step for each program and one for none")
@(private)
resolve_pass :: proc(p: ^Pass, nested: bool) {
	r, cmd, t := p.r, p.cmd, p.t
	cull_stats_fold(r, cmd, nested)
	render_zone(r, "material resolve")
	s := &r.scene
	// A nested view, whose depth is not kept, shows its programs everywhere.
	details, detailed := program_details(r, cmd)
	detailed &&= !nested && s.programmed_rows > 0
	sparse := resolve_sparse(p, nested)
	targets, count := gbuffer_targets(p, sparse)
	pass := rhi.Render_Pass_Desc{color_count = count, name = "nested view resolve" if nested else "resolve", area = {t.width, t.height}}
	for target, i in targets[:count] {
		pass.colors[i] = {texture = target, load = .Load if nested else .Clear, store = .Store}
	}
	pass.depth = {texture = t.program_depth, load = .Clear, store = .Dont_Care, clear = 0}
	rhi.cmd_begin_render_pass(cmd, &pass)
	if p.draw {
		id := resolve_id(p, nested)
		classify := [Gbuffer_Layout]Pipeline_Id{
			.Plain = .Program_Depth_Plain, .Reflectance = .Program_Depth,
			.Layers = .Program_Depth_Layers, .Compact = .Program_Depth_Compact,
		}
		rhi.cmd_bind_pipeline(cmd, r.pipelines[classify[gbuffer_layout(p, sparse)]])
		Classify :: struct {detailed, pad0, pad1, pad2: u32}
		params := Classify{detailed = 1 if detailed else 0}
		set_params(cmd, &params)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS0, s.visible_buffer)
		rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.visibility)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS2, details if details != 0 else r.dummy_buffer)
		rhi.cmd_bind_texture(cmd, SLOT_PASS3, t.depth if detailed else r.dummy_texture)
		rhi.cmd_draw(cmd, 3)
		rhi.cmd_bind_pipeline(cmd, r.pipelines[id])
		rhi.cmd_bind_buffer(cmd, SLOT_PASS0, s.visible_buffer)
		rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.visibility)
		// A nested view counts with its cull, apart.
		rhi.cmd_bind_buffer(cmd, SLOT_PASS2, r.scratch_buffer if nested else r.stats_buffer, atomic = true)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS3, s.program_draws)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS4, s.visible_moved)
		// The decals of the view, which a nested view does not show.
		decals := p.decals && !nested
		textures, drawn := decal_textures(p)
		for texture, target in textures {
			rhi.cmd_bind_texture(cmd, SLOT_PASS5 + u32(target), texture if decals && target in drawn && texture != 0 else r.dummy_texture)
		}
		if sparse {rhi.cmd_bind_texture(cmd, SLOT_PASS9, t.layers)}
		textures_feedback_bind(r, cmd)
		resolve_programs_draw(p, id, decals, sparse)
	}
	rhi.cmd_end_render_pass(cmd)
}

// Where the vertex hook moved each pixel from where it rests (rest.comp),
// after the resolve of the view, while a batch gives the hook values.
@(private)
rest_pass :: proc(p: ^Pass) {
	r, cmd, t := p.r, p.cmd, p.t
	if !p.draw || t.rest == 0 || p.frame.flags & FRAME_FLAG_SWAY == 0 {return}
	rhi.cmd_timestamp(cmd, "rest")
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Rest])
	rhi.cmd_bind_buffer(cmd, SLOT_PASS0, r.scene.visible_buffer)
	rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.visibility)
	rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.linear_depth)
	rhi.cmd_bind_texture(cmd, SLOT_PASS3, t.rest)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS4, r.scene.visible_moved)
	rhi.cmd_dispatch(cmd, groups(t.width, 8), groups(t.height, 8))
}

// A storage image has only one writer in the pass. If a Surface program
// can write layers too, all draws use the layer attachment.
@(private)
resolve_sparse :: proc "contextless" (p: ^Pass, nested: bool) -> bool {
	return .Layers in p.gbuffer && !nested && .Program_Layers not_in p.gbuffer
}

// The stage of the Surface programs of this view. When the rows alone
// can write layers the programs write only through the reflectance target.
@(private)
resolve_id :: proc "contextless" (p: ^Pass, nested: bool) -> Pipeline_Id {
	ids := [2][Gbuffer_Layout]Pipeline_Id{
		{.Plain = .Resolve_Plain, .Reflectance = .Resolve,
		 .Layers = .Resolve_Layers, .Compact = .Resolve_Compact},
		{.Plain = .Resolve_Nested_Plain, .Reflectance = .Resolve_Nested,
		 .Layers = .Resolve_Nested_Layers, .Compact = .Resolve_Nested_Compact},
	}
	return ids[1 if nested else 0][gbuffer_layout(p, resolve_sparse(p, nested))]
}

// Where the pipeline of the resolve of stage id is kept, with what the decals
// of the view left applied: the stage the resolve of each Surface program is
// made from, which it falls back to.
@(private)
resolve_target :: proc(r: ^Renderer, id: Pipeline_Id, decals: bool) -> ^rhi.Pipeline {
	applied := rhi.Shader_Constants{VIS_RESOLVE_FRAG_DECALS} if decals else {}
	return pipeline_of(r, id, applied, lacking = applied)
}

// The resolve of the materials without a program, then that of each Surface
// program of the scene, with the stage of the program, or with that of
// `target` while the shaders in use have none. The draw of a program has an
// instance only when the cull of the view saw a cluster of it (cull_bins.comp).
// Off its feedback turn a program takes the pipeline without the recording,
// once it is made (textures_feedback_turn). decals: it applies what the
// decals of the view left (decal_buffer.slang), once its pipelines are made.
@(private)
resolve_programs_draw :: proc(p: ^Pass, id: Pipeline_Id, decals, sparse: bool) {
	r, cmd := p.r, p.cmd
	s := &r.scene
	applied := rhi.Shader_Constants{VIS_RESOLVE_FRAG_DECALS} if decals else {}
	optional := rhi.Shader_Constants{}
	if !textures_feedback_turn(r, 0) {optional += {VIS_RESOLVE_FRAG_QUIET}}
	if sparse && pass_coat_only(p) && .Surface_Maps not_in p.gbuffer {
		optional += {VIS_RESOLVE_FRAG_BASE}
	}
	rows := pipeline_of(r, .Resolve_Sparse if sparse else id, applied + optional, optional, applied)
	rhi.cmd_bind_pipeline(cmd, rows^)
	rhi.cmd_draw_indirect(cmd, s.program_draws, 0, 1, size_of(Gpu_Program_Draw))
	if s.active_opaque_count == 0 {return}
	target := resolve_target(r, id, decals)
	quiet := pipeline_of(r, id, applied + {VIS_RESOLVE_FRAG_QUIET}, optional = {VIS_RESOLVE_FRAG_QUIET}, lacking = applied)
	for program in renderer_programs(r) {
		// Only programs actually referenced by live opaque/masked instances or batches have pixels there.
		if program.domain != .Surface || program.id == 0 || program.id >= r.points.programs || !program_bit_has(&s.active_opaque_programs, program.id) {continue}
		selected := target if textures_feedback_turn(r, program.id) else quiet
		rhi.cmd_bind_pipeline(cmd, program_spared(r, target, selected, program.id))
		rhi.cmd_draw_indirect(cmd, s.program_draws, u64(program.id) * size_of(Gpu_Program_Draw), 1, size_of(Gpu_Program_Draw))
	}
}

// Editor selection mask: the highlighted instances alone, in full detail
// (the finest of level 0 the pools hold) and without the scene's occlusion,
// so the outline follows their complete silhouette. Its unjittered
// window-point mask is independent of TAA.
@(private)
highlight_pass :: proc(p: ^Pass) {
	r, cmd, t := p.r, p.cmd, p.t
	s := &r.scene
	// An entry for each program of each, in that order.
	entries := make([dynamic]Cluster_Entry, 0, s.highlighted, context.temp_allocator)
	for &inst, index in s.instances {
		if !highlight_drawn(inst.meta.w) || viewmodel_elsewhere(&p.frame, &inst) {continue}
		programs, count := instance_programs(s, u32(index), blended = true)
		room := cluster_room(s, inst.meta.x & INSTANCE_MESH_MASK)
		for program in programs[:count] {append(&entries, Cluster_Entry{instance = u32(index), filter = program, room = room})}
	}
	rows := cluster_rows(p, len(entries))
	for entry in entries {cluster_entry_add(&rows, entry.instance, entry.filter, entry.room)}
	first, listed := cluster_draws_record(p, rows, .Finest, false)
	pass := rhi.Render_Pass_Desc{color_count = 1, name = "highlight mask"}
	pass.colors[0] = {texture = t.highlight, load = .Clear, store = .Store}
	pass.depth = {texture = t.highlight_depth, load = .Clear, store = .Dont_Care, clear = 0}
	cluster_draws_bind(r, cmd)
	rhi.cmd_begin_render_pass(cmd, &pass)
	if listed {
		for entry, e in entries {
			rhi.cmd_bind_pipeline(cmd, program_graphics(r, &r.pipelines[.Highlight], entry.filter))
			cluster_draws_draw(r, cmd, first + u32(e), 1)
		}
	}
	rhi.cmd_end_render_pass(cmd)
}

// Outlines only sample within a few pixels of highlighted silhouettes. Use
// conservative projected world bounds to avoid running the neighborhood
// filter over the rest of the drawable. Camera motion changes only this
// small calculation, never the scene or its acceleration structures. The
// boxes are where the view of f draws them (drawn_box).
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

// Forward lighting reads the sun atlas when the view has cascades.
@(private)
bind_light_maps :: proc(p: ^Pass, maps: bool) {
	r, cmd, t := p.r, p.cmd, p.t
	rhi.cmd_bind_texture(cmd, SLOT_PASS5, t.shadow_atlas.depth if maps else r.dummy_texture)
}

// Farthest-depth mip chain of the depth target, as it holds it (reverse Z),
// up to DEPTH_PYRAMID_BATCH levels a dispatch (hiz.comp), each from the last
// level of the one before.
@(private)
build_depth_pyramid :: proc(p: ^Pass, pyramid: rhi.Texture) {
	r, cmd, t := p.r, p.cmd, p.t
	Params :: struct {source_size: [2]i32, levels, pad: u32, inv_extent, pad1: [2]f32}
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Hiz])
	source := [2]u32{t.width, t.height}
	side := rhi.texture_desc(r.device, pyramid)
	for first: u32 = 0; first < t.hiz_levels; first += DEPTH_PYRAMID_BATCH {
		count := min(DEPTH_PYRAMID_BATCH, t.hiz_levels - first)
		// The texels the gather normalizes by: those of the depth target as made, of which the frame draws source.
		extent := [2]u32{t.full_width, t.full_height} if first == 0 else [2]u32{max(side.width >> (first - 1), 1), max(side.height >> (first - 1), 1)}
		params := Params{source_size = {i32(source.x), i32(source.y)}, levels = count, inv_extent = 1 / [2]f32{f32(extent.x), f32(extent.y)}}
		set_params(cmd, &params)
		if first == 0 {rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.depth)} else {rhi.cmd_bind_texture(cmd, SLOT_PASS0, pyramid, i32(first - 1))}
		// The targets past the last level are bound to it, and not written.
		for k in 0 ..< u32(DEPTH_PYRAMID_BATCH) {rhi.cmd_bind_texture(cmd, SLOT_PASS1 + k, pyramid, i32(first + min(k, count - 1)))}
		top := [2]u32{(source.x + 1) / 2, (source.y + 1) / 2}
		rhi.cmd_dispatch(cmd, groups(top.x, 8), groups(top.y, 8))
		for &extent in source {extent = (extent + (1 << count) - 1) >> count}
	}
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

// A single viewport has its own LDR target when it covers part of the
// window. While the scene is still the screen UI can be composed over it.
@(private)
Kept_View :: struct {
    camera:Camera,
    rect:[4]i32,
    settings:Settings,
    sun:Sun_Desc,
    environment:Environment,
    exposure:Exposure,
    display:Display_Transform,
    indirect:f32,
    highlight,outlines:Highlight_Style,
    debug,pipelines:u64,
}

@(private)
Frame_Demand :: struct {
    view:Kept_View,
    ui,ui_revision:u64,
    ui_valid:bool,
    composed:bool, // the last submission kept the first window view for an overlay
    still:int,
}

@(private)
Frame_Work :: enum {Draw,Compose,Idle}

// Give the histories time to settle after a change, including feedback
// still in flight. Anything that can draw independently keeps its frames.
@(private)
frame_work :: proc(r:^Renderer,f:Frame_Desc) -> Frame_Work {
    d,s:=&r.demand,&r.scene
    previous,valid:=d.still,d.ui_valid
    d.still,d.ui_valid=0,false
    if !f.on_demand || f.offscreen || f.output!=0 || f.camera_cut || f.detail.on ||
       len(f.ui_textures)+len(f.texture_writes)+len(f.effect_views)+len(f.probes)>0 ||
       r.world_switched || r.has_backdrop || r.preview_count>0 || r.main_pipeline!=0 ||
       r.node_count>0 || dynamic_lights_active(r) || r.solid_top_count>0 || r.eye_taken!={} ||
       geometry_uploads_left(s) || r.textures.residency.pending>0 ||
       renderer_pipelines_pending(r)>0 {return .Draw}
    if f.ui_only {
        for view in f.views {if view.texture!=0 {return .Draw}}
        return .Idle if screen_unchanged(r,f.ui,valid && previous==0) else .Draw
    }
    if len(f.views)!=1 || r.view_count!=1 || !r.views[0].has_previous || r.textures.residency.added ||
       s.instances_dirty || s.touched_count>0 || s.materials_dirty || len(s.material_ranges)>0 ||
       s.lights_changed || s.geometry_dirty || s.batch.changed || len(s.batch.rows)>0 ||
       len(s.pose_active)>0 || s.programmed_rows>0 || s.levels.requested>0 ||
       renderer_gi_settling(r) || renderer_exposure_settling(r) {
        return .Draw
    }
    v:=f.views[0]
    if v.camera_cut || v.disabled || v.texture!=0 || v.pipeline!=0 || v.inspection!={} ||
       v.carried!={} || postprocess_list(r,v.camera).count>0 {return .Draw}
    key:=Kept_View{camera=v.camera,rect=v.rect,settings=r.settings,sun=s.sun,environment=s.environment,
        exposure=s.exposure,display=s.display,indirect=s.indirect,highlight=r.highlight,
        outlines=r.outlines,pipelines=renderer_pipelines_made(r)}
    for lines in f.debug {
        if lines.count<0 || lines.count>len(lines.vertices) {return .Draw}
        flags:=u64(lines.triangles)*2+u64(lines.depth_test)
        key.debug=base.hash64(mem.slice_to_bytes(lines.vertices[:lines.count]),key.debug~flags)
    }
    // The discs of lights and cameras share a shape table with the screen.
    // A change there can renumber a shape without changing the disc.
    for &panel in f.panels {
        flags:=u64(panel.view)*4+u64(panel.billboard)*2+u64(panel.depth_test)
        axes:=[3]Vec3{panel.origin,panel.right,panel.down}
        key.debug=base.hash64(mem.ptr_to_bytes(&axes),key.debug~flags)
        key.debug=base.hash64(mem.ptr_to_bytes(&panel.pivot),key.debug)
        for source in panel.vertices {
            vertex:=source
            if vertex.material==1 && r.font_pending.width>0 {return .Draw}
            if vertex.material>1 {
                index:=int(vertex.material~UI_MATERIAL_SHAPE_BIT)
                if index>=len(panel.shapes) || panel.shapes[index].params.y>2.5 {return .Draw}
                key.debug=base.hash64(mem.ptr_to_bytes(&panel.shapes[index]),key.debug)
                vertex.material=UI_MATERIAL_SHAPE_BIT
            }
            key.debug=base.hash64(mem.ptr_to_bytes(&vertex),key.debug)
        }
    }
    if d.view!=key {d.view=key;previous=0}
    SETTLE :: 16
    d.still=min(previous+1,SETTLE)
    if d.still<SETTLE {return .Draw}
    return .Idle if screen_unchanged(r,f.ui,valid && previous==SETTLE) else .Compose
}

@(private)
screen_unchanged :: proc(r:^Renderer,layers:[]Ui_Layer,valid:bool) -> bool {
    d:=&r.demand
    revision:=u64(len(layers))
    for layer in layers {
        if layer.revision==0 {revision=0;break}
        revision=base.hash_mix(revision,layer.revision)
    }
    if valid && revision!=0 && revision==d.ui_revision {
        d.ui_valid=true
        return r.font_pending.width==0
    }
    d.ui_revision=revision
    // The draw lists include focus, animation, plugin output and streaming
    // text. A texture or a UI program can also change behind the same list.
    ui:=u64(0)
    for layer in layers {
        ui=base.hash64(mem.slice_to_bytes(layer.vertices),ui)
        ui=base.hash64(mem.slice_to_bytes(layer.shapes),ui)
        ui=base.hash64(mem.slice_to_bytes(layer.effects),ui)
        ui=base.hash64(mem.slice_to_bytes(layer.draws),ui)
    }
    if valid && d.ui==ui {
        d.ui_valid=true
        return r.font_pending.width==0
    }
    d.ui=ui
    for layer in layers {
        for &vertex in layer.vertices {
            if vertex.material>UI_MATERIAL_THUMBNAIL && vertex.material&UI_MATERIAL_SHAPE_BIT==0 {return false}
        }
        for &shape in layer.shapes {if shape.params.y>2.5 {return false}}
    }
    d.ui_valid=true
    return false
}

// Records and submits one frame. Must be called outside any immediate
// transaction. False on an unchanged on-demand frame or when submission
// was skipped or failed; r.error holds any problem.
renderer_frame :: proc(r:^Renderer,frame:Frame_Desc) -> bool {
    // A renderer of UI alone has no pipelines of the scene to draw one with,
    // nor one whose tracer is being compiled (tracer_lacking).
    if (r.ui_only || r.tracer_waiting) && !frame.ui_only {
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
    geometry_uploads_install(r)
    residency_refresh(r)
    base.profile_end(zone)
    zone=render_zone_begin(r,"programs")
    pipelines_install(r,drawing=true)
    if r.scene.glass_arrived {
        r.scene.glass_arrived=false
        feature_ahead(r,.Glass)
    }
    base.profile_end(zone)
    // What the extensions asked of this frame lasts for it alone.
    defer {
        r.node_count=0;r.node_stages={};r.node_uses={};r.lit_writes={}
        r.blend_reads_depth=false
        r.main_pipeline=0;r.gbuffer_asked={};r.decal_emission_asked=false;r.eye_taken={};r.solid_top_count=0
        r.media_count=0;r.media_pattern={};r.media_band={}
        r.dynamic_lights.lingering=r.dynamic_lights.asked>0;r.dynamic_lights.asked=0
        r.antialiasing_offered=r.antialiasing
        r.antialiasing_offered_count=r.antialiasing_count
        r.antialiasing_count=0
    }
    work:=frame_work(r,frame)
    if work==.Idle {return false}
    // Only a successful submission leaves a view to compose over.
    still,valid:=r.demand.still,r.demand.ui_valid
    r.demand.still,r.demand.ui_valid=0,false
    r.previous_time,r.time=r.time,frame.time
    // After another world the time may jump by what loading it took: the
    // frame keeps the pace of the one before.
    switched:=r.world_switched
    if !switched {r.delta_time=max(r.time-r.previous_time,0)}
    // A world shown again (scene_world) has the light of the scene it was given since.
    if r.world_kept {r.scene.changes={}}
    r.world_switched,r.world_kept=false,false
    r.frame_changes={}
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
    if work==.Compose {frame.ui_only=true}
    if framed {
        displaced_prepare(r)
        skins_bounds(r)
    }
    base.profile_end(zone)
    if !framed {return false}
    // What changed for the shadows reaches the views of a frame that draws the scene.
    if !frame.ui_only {
        r.frame_occluders=r.scene.occluders
        r.scene.occluders={}
    }
    zone=render_zone_begin(r,"batches")
    batches_build(r)
    base.profile_end(zone)
    zone=render_zone_begin(r,"light tree")
    settled:=scene_lights_settle(r)
    base.profile_end(zone)
    // A refit or a tracer switch can grow the instance tree without changing instance count.
    zone=render_zone_begin(r,"instance tree")
    tlas_settle(&r.scene)
    base.profile_end(zone)
    zone=render_zone_begin(r,"scene capacity")
    settled=settled && ensure_scene_capacity(r)
    base.profile_end(zone)
    if !settled {return false}
    if !frame.offscreen && !frame.ui_only {
        // The cuts rays trace follow the eye of the first view of the window, as the probes.
        eye:=frame.camera.position
        for view in frame.views {if view.texture==0 && !view.disabled {eye=view.camera.position;break}}
        if frame.detail.on {eye=frame.detail.camera.position}
        zone=render_zone_begin(r,"ray cuts")
        ray_cuts_update(r,eye)
        base.profile_end(zone)
    }
    if r.settings.gi_enabled && (!frame.offscreen || frame.settle_gi) && !frame.ui_only {
        // The probes follow the focus of the first view of the window.
        focus:=camera_focus(frame.camera)
        for view in frame.views {if view.texture==0 && !view.disabled {focus=camera_focus(view.camera);break}}
        zone=render_zone_begin(r,"probes placed")
        if ddgi_ensure(r) {ddgi_place(r,focus,frame.views)}
        base.profile_end(zone)
    } else if !r.settings.gi_enabled && r.ddgi.valid {
        ddgi_release(r)
        probe_hits_release(r)
    }
    zone=render_zone_begin(r,"views prepared")
    // A frame no window shows that draws only into textures leaves the views
    // of the window as they are: it records those alone.
    alone:=frame.offscreen && len(frame.views)>0
    for view in frame.views {if view.texture==0 {alone=false}}
    prepared_ok:=(r.main.targets.ldr!=0 || create_targets(r,&r.main,r.window_width,r.window_height,window_render_scale(r,f32(r.window_height)),pixel_density(r),true)) &&
                 prepare_views(r,frame.views,alone) && (r.view_count>0 || alone || frame.ui_only || scene_targets(r,&r.main)) &&
                 (frame.ui_only || air_tables_ensure(r) && points_prepare(r))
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
    zone=render_zone_begin(r,"frame begin")
    waits:rhi.Frame_Waits
    cmd,began:=rhi.frame_begin(d,!frame.offscreen,&waits)
    base.profile_end(zone)
    if !began {
        gpu_submission_keep(r)
        set_error(r,"the device gave no frame to draw: %s",rhi.device_error(d)!=""?rhi.device_error(d):"the window is being resized or its image is not ready")
        return false
    }
    begun:=time.tick_now()
    slot:=int(rhi.frame_number(d)%rhi.MAX_FRAMES_IN_FLIGHT)
    zone=render_zone_begin(r,"readbacks")
    read_stats(r,slot)
    if !frame.ui_only && !alone {dynamic_resolution_apply(r,frame)}
    gpu_submission_keep(r)
    points_read(r,slot)
    levels_update(r,slot)
    base.profile_end(zone)
    zone=render_zone_begin(r,"readbacks")
    textures_feedback_read(r,slot)
    extension_counters_begin(r,cmd,slot)
    // A frame none of whose views culls reports no counts, not those of the last one that did.
    rhi.cmd_fill_buffer(cmd,r.stats_buffer,0,size_of(Gpu_Cull_Stats),0)
    cost_begin(r,cmd)
    depth_probes_begin(r,cmd,slot,frame.probes)
    extension_readbacks_take(r,slot)
    r.stats.counters=r.counters.counters[:r.counters.count]
    r.stats.ui_vertices_dropped,r.stats.debug_vertices_dropped=0,0
    r.stats.ui_shapes_dropped,r.stats.ui_layers_dropped=0,0
    r.ui_shape_written,r.ui_shape_cache_count,r.ui_vertex_cache_count=0,0,0
    ui_written:=0
    s:=&r.scene
    s.lights_changed=false
    base.profile_end(zone)
    zone=render_zone_begin(r,"uploads")
    {
        render_zone(r,"texture copies")
        rhi.cmd_timestamp(cmd,"texture copies")
        texture_uploads_record(r,cmd)
        texture_writes_record(r,cmd,frame.texture_writes)
    }
    recorded_ok:=renderer_commit_geometry(r,cmd,slot)
    rhi.cmd_timestamp(cmd,"scene setup")
    recorded_ok=recorded_ok && font_record(r,cmd,slot) && ground_table_record(r,cmd)
    base.profile_end(zone)
    zone=render_zone_begin(r,"scene tables")
    recorded_ok=recorded_ok && upload_scene(r,cmd,frame) && viewmodels_place(r,cmd,frame)
    if recorded_ok {
        if switched && .Layers not_in (gbuffer_needs(s,nil)+r.gbuffer_asked) {
            for view in views_all(r) {release_layer_targets(r, &view.targets)}
        }
        if r.scene.programs_arrived {programs_ask(r)}
    }
    base.profile_end(zone)
    zone=render_zone_begin(r,"decals and air")
    recorded_ok=recorded_ok && decals_order(r,cmd) && (frame.ui_only || air_frame(r,cmd) && sky_bakes_record(r,cmd))
    if recorded_ok {levels_record_begin(r,cmd)}
    recorded_ok=recorded_ok && textures_feedback_begin(r,cmd,frame)
    base.profile_end(zone)
    // The BLASes built frames ago become their compacted copies; the TLAS of this frame names those.
    if recorded_ok && r.hardware_rt {
        zone=render_zone_begin(r,"ray structures")
        if replaced,freed:=rhi.cmd_compact_blases(cmd);replaced>0 {s.tlas_dirty=true;geometry_released(s,freed)}
        base.profile_end(zone)
    }
    histories_rescale(r,cmd)
    if recorded_ok {
        zone=render_zone_begin(r,"ui textures")
        ui_textures_record(r,cmd,slot,&ui_written,frame.ui_textures)
        base.profile_end(zone)
    }
    if recorded_ok && !frame.ui_only {
        zone=render_zone_begin(r,"extensions")
        // The constants of the frame without a view: what extensions write in this stage, the vertex programs read.
        geometry:=Pass{r=r,cmd=cmd,slot=slot,constants=frame_constants(r,{time={r.time,r.previous_time,r.delta_time,0},resolution={f32(r.window_width),f32(r.window_height)}})}
        stage_run(&geometry,.Geometry)
        base.profile_end(zone)
        zone=render_zone_begin(r,"programs")
        recorded_ok=!geometry.invalid_access && geometry.constants.ptr!=nil && displaced_record(r,cmd,geometry.constants)
        base.profile_end(zone)
        zone=render_zone_begin(r,"ray structures")
        eyes:[VIEW_CAPACITY+TEXTURE_VIEW_CAPACITY+2]Vec3
        recorded_ok=recorded_ok && deformables_record(r,cmd,frame_eyes(frame,&eyes))
        base.profile_end(zone)
    }
    // The views drawn into a texture come first: those of the window may show
    // them. What runs once a frame goes with the first view of the window, or
    // with the first one of a frame alone.
    first:=alone
    for view in frame.views {
        if view.texture==0 || view.disabled || !recorded_ok || frame.ui_only {continue}
        state:=texture_view_find(r,view.texture)
        if state==nil {continue}
        recorded_ok=record_view(r,cmd,state,view,{debug=frame.debug if first else nil,offscreen=frame.offscreen,settle_gi=frame.settle_gi},slot,&ui_written,first)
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
        rhi.cmd_timestamp(cmd,"ui")
        compose_views(r,cmd,{ui=frame.ui,views=frame.views if work==.Compose else nil},slot,&ui_written)
        base.profile_end(zone)
    } else if recorded_ok && !alone && r.view_count==0 {
        r.stats.view_ev100_count=0
        single:=Frame_View{camera=frame.camera,camera_cut=frame.camera_cut,carried=frame.carried,inspection=frame.inspection}
        for view in frame.views {
            if view.texture==0 {single.camera,single.camera_cut,single.carried,single.pipeline,single.inspection=view.camera,view.camera_cut,view.carried,view.pipeline,view.inspection;break}
        }
        recorded_ok=record_view(r,cmd,&r.main,single,frame,slot,&ui_written,first)
        generated=recorded_ok && r.main.generated
    } else if recorded_ok && !alone {
        r.stats.view_ev100_count=0
        index:=0
        for view in frame.views {
            if view.texture!=0 {continue}
            state:=&r.views[index]
            index+=1
            if view.disabled {state.has_previous=false;continue}
            ok:=record_view(r,cmd,state,view,{panels=frame.panels,debug=frame.debug,effect_views=frame.effect_views,offscreen=frame.offscreen,settle_gi=frame.settle_gi},slot,&ui_written,first,index-1)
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
        if r.settings.gi_enabled {
            if r.ddgi.valid {
                rhi.cmd_copy_buffer(cmd,r.ddgi.chosen,0,r.stats_buffer,u64(offset_of(Gpu_Cull_Stats,probes_traced)),4)
                rhi.cmd_copy_buffer(cmd,r.ddgi.chosen,ddgi_counts_offset(&r.ddgi),r.stats_buffer,u64(offset_of(Gpu_Cull_Stats,probe_rays)),8)
            }
        }
        r.submissions.counted_end[slot]=rhi.frame_number(d)+1
        rhi.cmd_copy_buffer(cmd,r.stats_buffer,0,r.stats_readback[slot],0,size_of(Gpu_Cull_Stats))
        rhi.cmd_barrier_buffer(cmd,r.stats_readback[slot],.Host_Read)
        levels_record_end(r,cmd,slot)
        textures_feedback_end(r,cmd,slot)
        points_end(r,cmd,slot)
        extension_counters_end(r,cmd,slot)
        depth_probes_end(r,cmd,slot)
        cost_end(r,cmd)
    }
    r.cost.counting,r.cost.taken=false,false
	base.profile_end(zone)
	rhi.cmd_timestamp(cmd, "end")
	recorded := time.tick_now()
	zone = render_zone_begin(r, "submit")
	ok := rhi.frame_end(d, cmd, shown_generated)
	base.profile_end(zone)
	ended := time.tick_now()
	r.stats.cpu_prepare_ms = f32(time.duration_milliseconds(time.tick_diff(started, prepared)))
	r.stats.cpu_begin_ms = f32(time.duration_milliseconds(time.tick_diff(prepared, begun)))
	r.stats.waits = waits
	r.stats.cpu_record_ms = f32(time.duration_milliseconds(time.tick_diff(begun, recorded)))
	r.stats.cpu_end_ms = f32(time.duration_milliseconds(time.tick_diff(recorded, ended)))

	r.frame += 1
	texture_views_count(r)
	update_stats(r)
	if !ok {set_error(r, "the frame was not submitted: %s", rhi.device_error(d))}
	// A queue with no room drains. A failed request has nothing for a readback to wait for.
	if r.error != "" && r.pipeline_thread != nil && r.pipeline_thread.unqueued == r.frame {return false}
	if ok && recorded_ok && renderer_pipelines_pending(r) > 0 {r.pipeline_thread.late_frames += 1}
	r.demand.composed=ok && recorded_ok && work==.Compose
	if ok && recorded_ok {
		r.demand.still,r.demand.ui_valid=still,valid
		if r.demand.composed {r.stats.views_reused+=1}
	}
	return ok && recorded_ok
}

// What the histories of the views and the probe volume hold of light, in the
// units of a new light scale (Renderer.light_rescale): a change of units, not
// of light, keeps every history.
@(private)
histories_rescale :: proc(r: ^Renderer, cmd: ^rhi.Command_List) {
	if r.light_rescale <= 0 {return}
	Params :: struct {scale: f32, encoded: u32, pad: [2]u32} // encoded: 1 for the irradiance atlases of the probe volume
	params := Params{scale = r.light_rescale, encoded = 1}
	r.light_rescale = 0
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.History_Scale])
	scale :: proc(r: ^Renderer, cmd: ^rhi.Command_List, texture: rhi.Texture) {
		if texture == 0 {return}
		desc := rhi.texture_desc(r.device, texture)
		rhi.cmd_bind_texture(cmd, SLOT_PASS0, texture)
		rhi.cmd_dispatch(cmd, groups(desc.width, 8), groups(desc.height, 8))
	}
	if r.ddgi.valid && r.ddgi.needs_clear == .None {
		set_params(cmd, &params)
		scale(r, cmd, r.ddgi.irradiance);scale(r, cmd, r.ddgi.kept)
		// What the probes keep of the light of their hits is in the units before: they take it again.
		r.ddgi.lit_everywhere = u32(r.light_frame) + 1
	}
	params.encoded = 0
	set_params(cmd, &params)
	for view in views_all(r) {
		t := &view.targets
		for i in 0 ..< 2 {scale(r, cmd, t.taa[i])}
	}
}

// One view of the frame, from its G-buffer to its image in t.ldr. frame: what
// is drawn over the image of a view of the window.
@(private)
record_view :: proc(r:^Renderer,cmd:^rhi.Command_List,state:^View_State,view:Frame_View,frame:Frame_Desc,slot:int,ui_written:^int,first:bool,index:=0) -> bool {
    render_zone(r,"view")
    continuous:=state.last_frame+1==r.frame || r.demand.composed && state==&r.views[0]
    if view.camera_cut || !state.has_previous || !continuous || state.prev_slot!=view.camera.slot {view_camera_cut(state)}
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
    // The passes after the Output stage generate the image shown before this
    // one, for a view of a window whose device presents it; with a history, it
    // is shown. Without a window nobody would see it: they do not run.
    generate:=plan.generates && view.texture==0 && !frame.offscreen && rhi.swapchain_generated_texture(r.device)!=0
    planned:=view_pipeline_prepare(r,state,handle,plan,generate)
    base.profile_end(zone)
    if !planned {return false}
    shown:=generate && state.resources_frames>0
    if generate && !ensure_generated_target(r,&state.targets) {return false}
    extension_textures_release(r,state)
    p:=Pass{r=r,cmd=cmd,view=state,t=&state.targets,camera=view.camera,slot=slot,first=first,index=index,plan=plan,texture=view.texture!=0,offscreen=frame.offscreen,settle_gi=frame.settle_gi,inspection=view.inspection,wide=view.texture!=0?view.wide:.None}
    p.cost=cost_take(r,first,view.texture!=0,state.targets.hiz_valid)
    p.current=int(state.frames%2)
    p.previous=1-p.current
    zone=render_zone_begin(r,"view constants")
    begun:=view_begin(&p)
    base.profile_end(zone)
    if !begun {return false}
    failed:=false
    stages:=STAGE_ZONES
    for index in plan.order[:plan.order_count] {
        pass:=&plan.passes[index]
        ok:=true
        render_zone(r,stages[pass.stage])
        if pass.stage!=.Custom {uses_check_begin(&p)}
        switch pass.stage {
        case .Custom:
            if !failed && (!pass.late || generate) && !custom_pass_record(&p,pass) {
                if !pass.temporal {view_camera_cut(state);return false}
                failed,shown=true,false
                // A native encoder may decline a size or fail before it writes.
                // A partial render rectangle still needs a full, current output.
                if !pass.late {
                    p.shown=p.t.display
                    p.t.taa_valid=false
                    if p.t.width!=p.t.resolved_width || p.t.height!=p.t.resolved_height ||
                       p.t.full_width!=p.t.width || p.t.full_height!=p.t.height {
                        ok=target(r,cmd,&p.t.taa_frames[0],p.t.resolved_width,p.t.resolved_height,.R16_Float,HISTORY_USAGE,"spatial frames")
                        if ok {pass_taa(&p,true)}
                    }
                }
            }
        case .Geometry:    ok=pass_gbuffer(&p)
        case .Nested:      ok=pass_nested(&p)
        case .Direct:      ok=pass_direct(&p)
        case .World:       ok=pass_world_lighting(&p)
        case .Indirect:    ok=pass_indirect(&p)
        case .Composite:   pass_composite(&p)
        case .Lit:         if r.node_count>0 && !view_inspected(p.inspection) {lit_run(&p)}
        case .Transparency: ok=pass_transparent(&p)
        case .Resolve:     pass_taa(&p)
        case .Output:      ok=pass_output(&p,frame,ui_written,!generate)
        }
        if ok && pass.stage==exposure_meter_stage(plan) {ok=exposure_meter(&p)}
        if pass.stage!=.Custom && !uses_check_end(&p,pass) {ok=false}
        if !ok || p.invalid_access {view_camera_cut(state);return false}
    }
    if generate {overlays_pass(&p,frame,ui_written,shown)}
    state.generated=shown
    state.prev_view_proj=p.unjittered
    state.prev_eye=p.camera.position
    state.prev_jitter=p.jitter
    state.prev_resolution={f32(p.t.width),f32(p.t.height)}
    state.prev_depth_plane=p.frame.depth_plane
    state.prev_slot=p.camera.slot
    state.has_previous=true
    if failed {
        state.resources_frames=0
        state.targets.taa_valid=false
    } else if state.resources_frames<max(u32) {state.resources_frames+=1}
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

// Tighten the camera's far plane only. The projection, the scene that rays
// trace and the shadow caster lists still reach the whole world.
@(private)
media_visibility :: proc(p: ^Pass, f: ^Gpu_Frame) {
	r := p.r
	if .Media not_in r.node_uses || .Lit not_in p.plan.stages || view_inspected(p.inspection) ||
	   p.camera.projection == .Orthographic || nested_requested(r) {return}
	eye := f.camera_position.xyz
	for &node in r.nodes[:r.node_count] {
		if node.visibility == nil {continue}
		v := node.visibility(eye + r.origin, node.user)
		if v.loss > 0 && v.loss <= max(f32) && v.reach > 0 && v.reach <= max(f32) && f.detail_eye.xyz == eye {
			f.detail_footprint.zw = {v.loss, v.reach}
		}
		// A displaced sample can read a different ray behind a refractor.
		if p.glass_refracts || p.glass_medium != 0 || !(v.opaque > 0) {continue}
		if far := media_opaque_depth(v.opaque, r.settings.media); far > f.camera_position.w && far < f.camera_forward.w {
			axis := f.camera_forward.xyz
			f.frustum[4] = {-axis.x, -axis.y, -axis.z, linalg.dot(axis, eye) + far}
		}
	}
}

// The constants of the view and what it decides for all its passes.
@(private)
view_begin :: proc(p: ^Pass) -> bool {
	// A camera that draws a viewmodel sees as near as its parts are drawn.
	if viewmodel_fov(p.r, p.camera) > 0 {p.camera.near = min(p.camera.near, VIEWMODEL_NEAR)}
	r, cmd, t, camera := p.r, p.cmd, p.t, p.camera
	d := r.device
	s := &r.scene
	g := &r.ddgi
	settings := &r.settings
	p.use_gi = settings.gi_enabled
	p.use_probes = p.use_gi && g.valid

	// The matrices of the view take a point from its eye (frame.camera_position,
	// view_clip of scene.slang): far from the origin a point near the eye keeps
	// what f32 holds of it, and the image does not shake.
	low, high := scene_box(r)
	reach := camera_reach(camera, low, high)
	// The shape of the targets, not of what this frame draws of them, which
	// rounds each side apart: the projection holds still while that changes.
	view, proj, forward := camera_matrices(camera, f32(t.full_width) / f32(t.full_height), reach)
	view = matrix_from_eye(view)
	unjittered := proj * view
	phases := u32(0)
	switch p.plan.jitter {
	case .Resolve: if settings.taa && .Resolve in p.plan.stages {phases = TAA_JITTER_PHASES}
	case .None:
	case .Upscale: phases = upscale_jitter_phases(t.full_width, t.resolved_width)
	}
	turn := u64(p.view.resources_frames) if p.plan.jitter == .Upscale else p.view.turn
	jitter := taa_jitter(turn, phases) if phases > 0 else Vec2{}
	p.jitter_phases = phases
	// Sub-pixel offset applied in NDC (pixel y grows downwards, NDC y upwards).
	shift := Mat4(1)
	shift[0, 3] = 2 * jitter.x / f32(t.width)
	shift[1, 3] = -2 * jitter.y / f32(t.height)
	view_proj := shift * unjittered
	p.view_matrix, p.unjittered, p.jitter = view, unjittered, jitter
	light_grid, light_cells := light_grid_frame(s.light_grid)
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
		light_nodes = u32(len(s.light_tree)),
		shadowless_lights = light_tree_shadowless(s.light_tree[:]),
		light_grid = light_grid, light_cells = light_cells,
		dynamic_lights = dynamic_lights_of(r),
		instance_count = u32(len(s.instances)),
		cut = {settings.geometry_detail, 0, settings.wind_distance, 0},
		batches = {s.batch.slots, s.batch.groups.first, u32(len(s.batch.drawn)), u32(len(s.batch.traced))},
		debug_view = DEBUG_VIEW_EXTENSION if p.inspection.mode == .None && p.inspection.record != nil else u32(p.inspection.mode),
		indirect = s.indirect,
		exposure = view_exposure(p),
		// Rendering below the resolved resolution samples the mips the resolved image would use.
		texturing = {clamp(math.log2(f32(t.width) / f32(t.resolved_width)), -2, 0), 0, 0, 0},
	}
	if !p.view.has_previous {p.view.prev_resolution = f.resolution}
	share := target_share(t)
	f.screen = {share.x, share.y, p.view.prev_resolution.x, p.view.prev_resolution.y}
	frame_view_constants(&f, camera, view, shift * proj, proj, forward, f32(t.height))
	// The levels of detail follow the pixels of the targets as made, not what this frame draws of them.
	f.detail_footprint.xy *= f32(t.height) / f32(max(t.full_height, 1))
	// The detail is that of the views of the window, also those of a frame that captures it.
	if detail := r.frame_detail; detail.on && (!p.texture || p.offscreen) {
		_, chosen, _ := camera_matrices(detail.camera, f32(t.full_width) / f32(t.full_height), camera_reach(detail.camera, low, high))
		pixel := 2 / (abs(chosen[1, 1]) * f32(t.full_height))
		eye := detail.camera.position
		f.detail_eye = {eye.x, eye.y, eye.z, max(detail.camera.near, 0.001)}
		f.detail_footprint = {pixel * chosen[3, 3], -pixel * chosen[3, 2], 0, 0}
	}
	f.origin = origin_cells(r.origin)
	f.ground, f.ground_table = ground_frame(r)
	f.media = media_frame(r)
	f.scene_box = {{low.x, low.y, low.z, 0}, {high.x, high.y, high.z, 0}}
	if !p.view.has_previous {p.view.prev_view_proj, p.view.prev_depth_plane, p.view.prev_eye = unjittered, f.depth_plane, camera.position}
	f.prev_view_proj, f.prev_depth_plane = p.view.prev_view_proj, p.view.prev_depth_plane
	f.prev_eye = {p.view.prev_eye.x, p.view.prev_eye.y, p.view.prev_eye.z, 0}
	// The clip plane of the view in place of the near one: what is all behind it is not drawn.
	if camera.clip_plane != {} {
		length := linalg.length(camera.clip_plane.xyz)
		if length > 1e-8 {f.frustum[5] = camera.clip_plane / length}
	}
	p.instance_count, p.batch_slots = u32(len(s.instances)), s.batch.slots
	p.draw = p.instance_count + p.batch_slots > 0 && s.index_buffer != 0
	// Modes of inspection show the opaque scene alone.
	transparency := .Transparency in p.plan.stages && !view_inspected(p.inspection)
	if p.draw && transparency {
		translucency_in_frustum(p, &f)
		if p.draw_glass && !ensure_glass_targets(p) {return false}
	}
	p.draw_overlays = p.draw && transparency && s.overlay_count > 0
	p.blend = transparency && stage_asked(r, .Blend)
	p.wet_blend &&= p.draw_glass && r.blend_reads_depth && f.media.counts.x != 0 &&
	                (p.glass_refracts || p.glass_medium != 0)
	t.glass_wet ||= p.wet_blend
	if p.draw {media_visibility(p, &f)}
	scale := s.light_scale if s.light_scale > 0 else 1
	frame_sun_sky(&f, s.sun, s.environment, scale, max(settings.sun_radius, SUN_RADIUS), r.air.built, settings.sun_shadows && !s.sun.shadowless)
	f.sky_map = sky_map(r, sky_image_of(r, 0, s.environment.sky_texture, s.environment.sky_program), s.environment.sky_atmosphere)
	f.sky_from_map = sky_map(r, sky_image_of(r, 1, s.environment.sky_from_texture, s.environment.sky_from_program), s.environment.sky_from_atmosphere)
	if s.environment.use_background {
		f.background_map = sky_map(r, s.environment.background_texture, false)
		f.background_map.y = 0 if s.environment.background_behind else 1
	}
	air_view(p, &f)
	tint := exposure_of_camera(r, camera).tint
	f.tint = {1, 1, 1, 0} if tint == {} else {tint.x, tint.y, tint.z, 0}
	f.tint.w = f32(s.display)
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
	if p.use_gi {f.flags |= FRAME_FLAG_GI}
	if p.use_gi && p.plan.gi_given {f.flags |= FRAME_FLAG_GI_GIVEN}
	if r.hardware_rt {f.flags |= FRAME_FLAG_HW_RT}
	if s.environment.ground_grid && !p.texture {f.flags |= FRAME_FLAG_GRID}
	if r.resolve_counted {f.flags |= FRAME_FLAG_RESOLVE_COUNTED}
	p.gbuffer = gbuffer_needs(s, &f)
	if p.inspection.mode != .None || !settings.subsurface {p.gbuffer -= {.Subsurface}}
	p.scattered = false
	if stage_asked(r, .Gbuffer) {p.gbuffer += r.gbuffer_asked}
	// The Mask stage can add cameras after the parent has written its layers.
	// Its children may need all four words of that same attachment.
	if layers_format(p.gbuffer) == .R32_Uint && .Nested in p.plan.stages && nested_requested(r) &&
	   .Wide in gbuffer_needs(s, nil) {p.gbuffer += {.Wide}}
	if .Reflectance in p.gbuffer && !ensure_surface_target(r, t) {return false}
	if .Layers in p.gbuffer && !ensure_layers_target(p) {return false}
	if .Subsurface in p.gbuffer && !subsurface_targets(r, t) {return false}
	p.decals = (p.draw && .Decals in p.gbuffer || stage_asked(r, .Decal)) && renderer_feature(r, .Decals)
	p.decal_emission = p.decals && (p.draw && .Decal_Emission in p.gbuffer || r.decal_emission_asked)
	p.shade = .Direct in p.plan.stages && !p.plan.gi_given && .Subsurface not_in p.gbuffer &&
	          !view_inspected(p.inspection) && .Direct not_in p.plan.custom_uses && .Direct not_in r.node_uses
	if !transient_targets(p) {return false}
	if r.frame_layout.instance_ids && !ensure_instance_target(r, t) {return false}
	if s.batch.hooked && !ensure_rest_target(r, t) {return false}
	if .Reflectance in p.gbuffer {f.flags |= FRAME_FLAG_REFLECTANCE}
	if s.batch.hooked {f.flags |= FRAME_FLAG_SWAY}
	// The function vertex of each program of the batches drawn moves them once its stages are made.
	f.vertex_programs = batch_programs_ready(r, resolve_target(r, resolve_id(p, false), p.decals))
	if p.use_probes {ddgi_frame_constants(r, &f)}
	frame_occluders(&f, &r.frame_occluders)
	p.constants = rhi.frame_alloc(d, u64(r.frame_layout.size), 256)
	if p.constants.ptr == nil {
		set_error(r, "frame constants: %s", rhi.device_error(d))
		return false
	}
	p.frame = f
	frame_constants_write(p)

	rhi.cmd_timestamp(cmd, "upload")
	if !view_exposure_buffers(r, cmd, p.view) {return false}
	frame_exposure_copy(p, p.constants)
	if !resolve_targets(p) {return false}
	if t.needs_clear {
		clear_textures(cmd, t.reactive, r.dummy_texture, r.dummy_layers, r.dummy_uint, r.dummy_views)
		t.needs_clear = false
	}
	bind_scene_table(p)
	if !air_aerial(p) {return false}
	// The volume the view may have made just now.
	rhi.cmd_bind_texture(cmd, SLOT_AERIAL, t.aerial if t.aerial != 0 else r.dummy_volume)

	// What the stages a pipeline may leave out give the ones after them.
	p.gi, p.gathered = r.dummy_texture, false
	if p.plan.gi_given {
		if !target(r, cmd, &t.gi_given, t.full_width, t.full_height, .RGBA32_Float, HISTORY_USAGE, "given gi", true) {return false}
		p.gi = t.gi_given
	}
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

// The parameters of the cull passes (Params_Block of cull_common.slang).
@(private)
Cull_Params :: struct {
	phase, occlusion, hiz_levels, programs: u32,
	glass_groups: [4]u32,
	test_capacity, visible_capacity, candidate_capacity: u32,
	probe: u32, // the instance whose cull the stats keep, plus one (Instance_Probe); 0: none
}

// The state of the cull of a view as each starts: the draws of its phases
// and bins with no triangles, and nothing counted. Phase 0 of the instance
// pass starts the rest (cull.comp).
@(private)
cull_reset :: proc(r: ^Renderer, cmd: ^rhi.Command_List, instances: u32) -> bool {
	start := [1]Gpu_Cull_State{{test_dispatch = {0, 0, 1}, candidate_dispatch = {0, 1, 1}, bins_dispatch = {{0, 1, 1}, {0, 1, 1}}, raster_dispatch = {0, 0, 1}, raster_pending = {GPU_NONE, 0}, instance_dispatch = {groups(instances, 64), 1, 1}}}
	return upload_transient(r, cmd, start[:], r.scene.cull_state_buffer)
}

// Of each phase and tested raster bin, a word per depth bucket for its
// clusters and one for the cursor they take their places with; then, of
// each tested bin, a word per bucket for the triangles a round of the raster
// lists of it and one for where they start (raster_lists.slang).
DEPTH_BUCKET_WORDS :: 2 * 2 * 2 * RASTER_DEPTH_BUCKETS + 2 * 2 * RASTER_DEPTH_BUCKETS

// The pass of cull_bins.comp after the cull of a phase: it places the
// clusters it listed in their raster bins, the list the draws of the phase
// read.
@(private)
cull_bins_dispatch :: proc(r: ^Renderer, cmd: ^rhi.Command_List, phase: u32) {
	s := &r.scene
	Params :: struct {phase, capacity, pad0, pad1: u32}
	params := Params{phase = phase, capacity = s.cull_capacity[.Visible]}
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Cull_Bins])
	set_params(cmd, &params)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS0, s.cull_state_buffer)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS1, s.listed_buffer)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS2, s.visible_buffer)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS3, s.visible_moved)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS4, s.depth_buckets)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS5, s.raster_entries)
	rhi.cmd_dispatch_indirect(cmd, s.cull_state_buffer, u64(offset_of(Gpu_Cull_State, bins_dispatch)) + u64(phase) * size_of([3]u32))
}

// How far a device may move a corner of a triangle as it places it on the
// grid of its raster, in pixels: a step of that grid, and what the float
// that holds a pixel of a view loses (raster_triangle_shows).
@(private)
raster_margin :: proc "contextless" (subpixel_bits: u32) -> f32 {
	return 1 / f32(u32(1) << clamp(subpixel_bits, 4, 16)) + 1.0 / 512
}

// What a round of the passes of raster_lists.slang reads and writes: the
// state of its cull, the list of its clusters and what each keeps between
// the passes. shadow: of a round of the maps of the shadows, its parameters,
// which raster_vertices.comp places the vertices with for the squares of the
// atlas (shadow_cull.slang); nil for the view.
@(private)
Raster_Round_Lists :: struct {
	state, visible, entries: rhi.Buffer,
	programs:                rhi.Buffer, // the entries of the round of each slot of a program (raster_programs.comp)
	shadow:                  ^Shadow_Params,
}

// The entries of a round that the stages of programs place, listed apart by
// slot (raster_programs.comp): begin, count, offsets and scatter, over the
// `slots` of the frame (batch_programs_ready).
@(private)
raster_programs_list :: proc(r: ^Renderer, cmd: ^rhi.Command_List, l: ^Raster_Round_Lists, slots: u32) {
	Params :: struct {mode, slots, pad0, pad1: u32}
	for mode in u32(0) ..< 4 {
		params := Params{mode = mode, slots = slots}
		rhi.cmd_bind_pipeline(cmd, r.pipelines[.Raster_Programs])
		set_params(cmd, &params)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS0, l.state)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS5, l.entries)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS9, l.programs)
		// Begin and offsets are one group; count and scatter a thread an entry of the round.
		if mode % 2 == 0 {rhi.cmd_dispatch(cmd, 1)} else {rhi.cmd_dispatch_indirect(cmd, l.programs, abi.RASTER_PROGRAM_DISPATCH * size_of(u32))}
	}
}

// A round of the passes of raster_lists.slang: it takes the clusters of the
// list no round listed yet, those cull_bins.comp placed since the round
// before (or the cull of the maps listed) and those that found no room in
// it, and writes their vertices, which of their triangles show, where the
// triangles of each raster bin and depth bucket go, and the triangles
// themselves, which the draws of the round read. last: no round follows, so
// what finds no room is left out and counted. stats: what counts the
// vertices and the triangles written, the clusters left to the next round
// and what was left out. lists: those of the view where nil.
@(private)
raster_round_record :: proc(r: ^Renderer, cmd: ^rhi.Command_List, round: u32, last: bool, stats: rhi.Buffer, lists: ^Raster_Round_Lists = nil, cost: rhi.Buffer = 0) {
	render_zone(r, "raster round")
	s := &r.scene
	view := Raster_Round_Lists{state = s.cull_state_buffer, visible = s.visible_buffer, entries = s.raster_entries, programs = s.program_entries}
	l := lists if lists != nil else &view
	groups := u64(offset_of(Gpu_Cull_State, raster_dispatch))
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Raster_Round])
	rhi.cmd_bind_buffer(cmd, SLOT_PASS0, l.state)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS4, s.depth_buckets)
	rhi.cmd_dispatch(cmd, 1)
	margin := raster_margin(rhi.device_info(r.device).subpixel_bits)
	Vertices_Params :: struct {round, last, vertex_capacity, triangle_capacity: u32, margin: f32, slot: u32, pad: [2]u32}
	// The stage of the engine, which leaves out the entries of the slots of
	// programs, then, while the function vertex of programs moves batches,
	// the stage of each of those programs over the entries of its slot that
	// raster_programs.comp lists (raster_vertices.comp); of a frame that
	// counts the cost, the stage that counts it once it is made, and of the
	// others the stand-in of the count, which they write nothing to.
	vertices :: proc(r: ^Renderer, cmd: ^rhi.Command_List, l: ^Raster_Round_Lists, round: u32, last: bool, margin: f32, stats, cost: rhi.Buffer, pipeline: rhi.Pipeline, slot: u32) {
		s := &r.scene
		if l.shadow != nil {
			params := l.shadow^
			params.round, params.last, params.margin, params.slot = round, u32(last), margin, slot
			params.vertex_capacity, params.triangle_capacity = s.cull_capacity[.Raster_Vertices], s.cull_capacity[.Raster_Triangles]
			rhi.cmd_bind_pipeline(cmd, pipeline)
			set_params(cmd, &params)
		} else {
			// A round of a view takes its share of the lists, whatever a round of the
			// maps grew them to: what finds no room is drawn by the round after, over
			// the depth of those before.
			params := Vertices_Params{round = round, last = u32(last), margin = margin, slot = slot}
			params.vertex_capacity = min(s.raster_share[0], s.cull_capacity[.Raster_Vertices])
			params.triangle_capacity = min(s.raster_share[1], s.cull_capacity[.Raster_Triangles])
			rhi.cmd_bind_pipeline(cmd, pipeline)
			set_params(cmd, &params)
			rhi.cmd_bind_buffer(cmd, SLOT_PASS6, s.visible_moved)
		}
		rhi.cmd_bind_buffer(cmd, SLOT_PASS0, l.state)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS1, stats, atomic = true) // raster_vertices.comp only counts into it
		rhi.cmd_bind_buffer(cmd, SLOT_PASS2, l.visible)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS3, s.raster_vertices)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS4, s.depth_buckets)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS5, l.entries)
		cost_bind(r, cmd, SLOT_PASS8, cost)
		if slot == 0 {
			rhi.cmd_dispatch_indirect(cmd, l.state, u64(offset_of(Gpu_Cull_State, raster_dispatch)))
		} else {
			rhi.cmd_bind_buffer(cmd, SLOT_PASS9, l.programs)
			rhi.cmd_dispatch_indirect(cmd, l.programs, u64(slot * abi.RASTER_PROGRAM_ROW_WORDS + abi.RASTER_PROGRAM_DISPATCH) * size_of(u32))
		}
	}
	shadow := l.shadow != nil
	slots := s.batch.ready[:s.batch.ready_count]
	if len(slots) > 0 {raster_programs_list(r, cmd, l, u32(len(slots)))}
	engine := r.pipelines[(.Raster_Vertices_Shadow_Cost if cost != 0 else .Raster_Vertices_Shadow) if shadow else (.Raster_Vertices_Cost if cost != 0 else .Raster_Vertices)]
	vertices(r, cmd, l, round, last, margin, stats, cost, engine, 0)
	for id, i in slots {
		program := program_of_id(r, id)
		if program == nil {continue}
		pipeline := raster_program(r, program^, .Shadow if shadow else .View)
		if cost != 0 {
			if counted := raster_program(r, program^, .Shadow_Cost if shadow else .Cost); counted != 0 {pipeline = counted}
		}
		if pipeline != 0 {vertices(r, cmd, l, round, last, margin, stats, cost, pipeline, u32(i + 1))}
	}
	Params :: struct {round, ids, pad0, pad1: u32}
	params := Params{round = round, ids = 0 if l.shadow != nil else 1}
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Raster_Starts])
	set_params(cmd, &params)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS0, l.state)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS4, s.depth_buckets)
	rhi.cmd_dispatch(cmd, 1)
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Raster_Triangles])
	set_params(cmd, &params)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS0, l.state)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS2, l.visible)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS3, s.raster_indices)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS4, s.depth_buckets)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS5, l.entries)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS6, s.raster_ids)
	rhi.cmd_dispatch_indirect(cmd, l.state, groups)
}

@(private)
cull_bind :: proc(p: ^Pass, params: Cull_Params, hiz: rhi.Texture, stats: rhi.Buffer) {
	r, cmd := p.r, p.cmd
	s := &r.scene
	params := params
	params.test_capacity, params.visible_capacity, params.candidate_capacity = s.cull_capacity[.Tests], s.cull_capacity[.Visible], s.cull_capacity[.Candidates]
	params.programs = r.points.programs
	params.probe = r.probe.instance
	set_params(cmd, &params)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS0, s.cull_state_buffer)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS1, stats)
	rhi.cmd_bind_texture(cmd, SLOT_PASS2, hiz)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS5, s.test_buffer)
	// The instance pass asks for the levels of the chains of streamed meshes (levels.odin).
	rhi.cmd_bind_buffer(cmd, SLOT_PASS7, or_dummy(r, s.levels.wanted_buffer))
	rhi.cmd_bind_buffer(cmd, SLOT_PASS8, or_dummy(r, 0))
	rhi.cmd_bind_buffer(cmd, SLOT_PASS9, s.program_draws)
}

// The passes of a phase of the cull: before phase 0, by batch, which lists
// the slots of the batches the view draws; by instance, which hands the
// clusters of their cuts over, a test each; and by cluster over the tests.
@(private)
cull_record :: proc(p: ^Pass, params: Cull_Params, hiz: rhi.Texture, stats, glass: rhi.Buffer, cost: rhi.Buffer = 0, viewmodel := false) {
	r, cmd := p.r, p.cmd
	render_zone(r, "cull")
	s := &r.scene
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Cull_Cost if cost != 0 else .Cull])
	cull_bind(p, params, hiz, stats)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS3, s.candidate_buffer)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS4, glass)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS6, s.depth_buckets)
	if params.phase == 0 {
		batches := params
		batches.phase = abi.CULL_PHASE_BATCHES
		cull_bind(p, batches, hiz, stats)
		rhi.cmd_dispatch(cmd, groups(max(u32(len(s.batch.drawn)), 1), 64))
		cull_bind(p, params, hiz, stats)
	}
	// After cull_bind, which binds nothing in its place.
	cost_bind(r, cmd, SLOT_PASS8, cost)
	rhi.cmd_dispatch_indirect(cmd, s.cull_state_buffer, u64(offset_of(Gpu_Cull_State, instance_dispatch)))
	// The viewmodel of the view, from its list, in front of all that could hide it (viewmodel.odin).
	if viewmodel {
		// Without room in the transient ring (set_error says so) the view draws none.
		count, listed := viewmodel_list(p)
		if pipeline := pipeline_of(r, .Cull, {CULL_COMP_VIEWMODEL})^; listed && count > 0 && pipeline != 0 {
			rhi.cmd_bind_pipeline(cmd, pipeline)
			viewmodel := params
			viewmodel.occlusion = 0
			cull_bind(p, viewmodel, hiz, stats)
			rhi.cmd_bind_buffer(cmd, SLOT_PASS3, s.viewmodel_list)
			rhi.cmd_bind_buffer(cmd, SLOT_PASS4, glass)
			rhi.cmd_bind_buffer(cmd, SLOT_PASS6, s.depth_buckets)
			cost_bind(r, cmd, SLOT_PASS8, 0)
			rhi.cmd_dispatch(cmd, groups(count, 64))
		}
	}
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Cull_Clusters])
	cull_bind(p, params, hiz, stats)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS3, s.cluster_candidate_buffer)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS6, s.listed_buffer)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS4, s.depth_buckets)
	rhi.cmd_dispatch_indirect(cmd, s.cull_state_buffer, u64(offset_of(Gpu_Cull_State, test_dispatch)))
}

// Culling and the G-buffer. Phase 0 rasters into the visibility target what
// last frame's depth pyramid says is visible; the pyramid of this frame then
// rescues occlusion-rejected instances and clusters that are visible after
// all (phase 1), so the result is exact with no popping. The material of each
// pixel then runs once (resolve_pass). The pyramid is built before any nested
// view is drawn: it holds the depths of the view alone.
@(private)
pass_gbuffer :: proc(p: ^Pass) -> bool {
	r, cmd, t := p.r, p.cmd, p.t
	s := &r.scene
	threads := p.instance_count + p.batch_slots
	occlusion := threads > 0
	// The classify of the resolve reads the depth where a program has a detail.
	_, detailed := program_details(r, cmd)
	keep_depth := occlusion || p.decals || p.draw_glass || p.draw_overlays || p.blend ||
	              stage_asked(r, .Gbuffer) || .Depth in r.node_uses || .Depth in p.plan.custom_uses ||
	              .Nested in p.plan.stages && nested_requested(r) || detailed && s.programmed_rows > 0
	clip := p.camera.clip_plane != {}
	glass_groups := [4]u32{groups(t.width, 8), groups(t.height, 8), groups((t.width + 1) / 2, 8), groups((t.height + 1) / 2, 8)} if p.draw_glass else {}
	p.pyramid_previous = t.hiz_valid
	if r.probe.instance > 0 {r.probe.eye = p.camera.position}
	// The batches the GPU fills draw what the Instances stage of this view writes alone.
	if len(s.batch.counts) > 0 && s.index_buffer != 0 {
		for word in s.batch.counts {rhi.cmd_fill_buffer(cmd, s.index_buffer, u64(word) * 4, 4, 0)}
		if stage_asked(r, .Instances) {stage_run(p, .Instances)}
	}
	rhi.cmd_timestamp(cmd, "cull")
	rhi.cmd_fill_buffer(cmd, r.stats_buffer, 0, u64(offset_of(Gpu_Cull_Stats, most_dropped)), 0)
	rhi.cmd_fill_buffer(cmd, p.view.glass_dispatch, 0, GLASS_DISPATCH_SIZE, 0)
	if !cull_reset(r, cmd, p.instance_count) {return false}
	if threads > 0 {
		cull_record(p, {phase = 0, occlusion = 1 if occlusion && t.hiz_valid else 0, hiz_levels = t.hiz_levels, glass_groups = glass_groups}, t.hiz[p.previous], r.stats_buffer, p.view.glass_dispatch, p.cost, viewmodel = true)
	}
	cull_bins_dispatch(r, cmd, 0)
	rhi.cmd_timestamp(cmd, "visible triangles")
	if p.draw {raster_round_record(r, cmd, 0, false, r.stats_buffer, cost = p.cost)}
	rhi.cmd_timestamp(cmd, "visibility")
	visibility_pass(p, 0, .Clear, .Clear, t.depth, keep_depth, clip)
	if occlusion && p.draw {
		rhi.cmd_timestamp(cmd, "occlusion")
		build_depth_pyramid(p, t.hiz[p.current])
		// Phase 1 hands its own tests over, from none: a dispatch of x 0, y 0
		// and z 1 (a fill writes bytes, so z is uploaded as a word); its
		// clusters go to the visible list after those of phase 0.
		restart := [4]u32{0, 0, 1, 0}
		if !upload_transient(r, cmd, restart[:], s.cull_state_buffer, u64(offset_of(Gpu_Cull_State, test_dispatch))) {return false}
		params := Cull_Params{phase = 1, occlusion = 1, hiz_levels = t.hiz_levels, glass_groups = glass_groups}
		cull_record(p, params, t.hiz[p.current], r.stats_buffer, p.view.glass_dispatch, p.cost)
		if candidates := pipeline_of(r, .Cull_Clusters, {CULL_CLUSTERS_COMP_CANDIDATES})^; candidates != 0 {
			rhi.cmd_bind_pipeline(cmd, candidates)
			cull_bind(p, params, t.hiz[p.current], r.stats_buffer)
			rhi.cmd_dispatch_indirect(cmd, s.cull_state_buffer, u64(offset_of(Gpu_Cull_State, candidate_dispatch)))
		}
		cull_bins_dispatch(r, cmd, 1)
		rhi.cmd_timestamp(cmd, "visible triangles late")
		raster_round_record(r, cmd, 1, false, r.stats_buffer, cost = p.cost)
		rhi.cmd_timestamp(cmd, "visibility late")
		visibility_pass(p, 1, .Load, .Load, t.depth, keep_depth, clip)
		// What found no room in the lists of the rounds of both phases.
		rhi.cmd_timestamp(cmd, "visibility rest")
		for round in u32(2) ..< abi.RASTER_ROUNDS {
			raster_round_record(r, cmd, round, round == abi.RASTER_ROUNDS - 1, r.stats_buffer, cost = p.cost)
			visibility_pass(p, round, .Load, .Load, t.depth, keep_depth, clip)
		}
		// The pyramid the next frame tests against holds what both phases drew:
		// what phase 1 rescued hides what is behind it from the next phase 0.
		rhi.cmd_timestamp(cmd, "depth pyramid")
		build_depth_pyramid(p, t.hiz[p.current])
		t.hiz_valid, p.pyramid = true, true
	} else {
		t.hiz_valid = false
	}
	// The maps of the sun, before what moves on the GPU in this view reads
	// them (pass_resource .Shadow_Atlas); the direct light takes them after.
	if .Direct in p.plan.stages {
		zone := render_zone_begin(r, "shadow maps")
		p.maps = shadow_atlas_pass(p)
		base.profile_end(zone)
	}
	if p.cost != 0 && p.draw {cost_pixels(p)}
	if p.decals {pass_decals(p)}
	rhi.cmd_timestamp(cmd, "resolve")
	resolve_pass(p, false)
	rest_pass(p)
	if p.first && stage_asked(r, .Simulate) {stage_run(p, .Simulate)}
	if p.first {dynamic_lights_grid(p)}
	if stage_asked(r, .Gbuffer) {stage_run(p, .Gbuffer)}

	if !p.texture && s.highlighted > 0 && ensure_highlight_targets(r, t) {
		rhi.cmd_timestamp(cmd, "highlight")
		highlight_pass(p)
	}
	return true
}

// The masks extensions draw in the Mask stage and the G-buffers of the nested
// views they add.
@(private)
pass_nested :: proc(p: ^Pass) -> bool {
	if !stage_asked(p.r, .Mask) {return true}
	stage_run(p, .Mask)
	return nested_targets(p) && nested_views_record(p)
}

// What the view sees of the world through a nested view: its frustum carried
// by the transform of the nested view, behind its clip plane.
@(private)
nested_frustum :: proc(frustum: [6]Vec4, nested: ^Nested_View) -> (carried: [6]Vec4) {
	inverse := linalg.inverse(nested.to_world)
	for plane, i in frustum {carried[i] = plane_carried(plane, inverse)}
	if length := linalg.length(nested.clip_plane.xyz); length > 1e-8 {carried[5] = nested.clip_plane / length}
	return
}

// The reflectance and the layers targets the nested views need besides
// those of the view, known once the Mask stage added them. A view whose
// G-buffer was drawn without its reflectance target gets it, with what its
// own pixels reflect, and its constants say from then on that the G-buffer
// keeps it: every pass that reads it comes after.
@(private)
nested_targets :: proc(p: ^Pass) -> bool {
	r, cmd, t := p.r, p.cmd, p.t
	if p.nested_count == 0 || .Layers in p.gbuffer {return true}
	original := p.gbuffer
	f: Gpu_Frame
	for &nested in p.nested[:p.nested_count] {
		f.frustum = nested_frustum(p.frame.frustum, &nested)
		f.layers = nested.layers & LAYERS_ALL if nested.layers & LAYERS_ALL != 0 else LAYERS_ALL
		p.gbuffer += gbuffer_needs(&r.scene, &f) - {.Subsurface}
	}
	if .Layers in p.gbuffer && !ensure_layers_target(p) {return false}
	if .Reflectance not_in p.gbuffer || .Reflectance in original {return true}
	if !ensure_surface_target(r, t) {return false}
	rhi.cmd_timestamp(cmd, "nested view reflectance")
	fill := rhi.Render_Pass_Desc{color_count = 1, name = "reflectance of the view", area = {t.width, t.height}}
	fill.colors[0] = {texture = t.surface, load = .Dont_Care, store = .Store}
	rhi.cmd_begin_render_pass(cmd, &fill)
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Nested_Reflectance])
	rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.albedo)
	rhi.cmd_draw(cmd, 3)
	rhi.cmd_end_render_pass(cmd)
	p.frame.flags |= FRAME_FLAG_REFLECTANCE
	(^Gpu_Frame)(p.constants.ptr).flags = p.frame.flags
	return true
}

// The G-buffers of the nested views an extension added in the Mask stage.
// Each one is drawn from its own camera into the targets of the view, with a
// depth buffer that lets through the pixels its mask gave it and no other.
@(private)
nested_views_record :: proc(p: ^Pass) -> bool {
	if p.nested_count == 0 {return true}
	r, cmd, t := p.r, p.cmd, p.t
	d := r.device
	s := &r.scene
	if !target(r, nil, &t.nested_depth, t.full_width, t.full_height, .D32_Float, {.Depth_Target}, "nested view depth", shared = true) {return false}
	rhi.cmd_timestamp(cmd, "nested views")
	for &nested, at in p.nested[:p.nested_count] {
		index := u32(at + 1)
		inverse := linalg.inverse(nested.to_world)
		inverse_previous := linalg.inverse(nested.previous)
		f := p.frame
		// The matrices take a point from the eye, which the transform carries with the camera.
		turn, turn_previous := matrix_from_eye(inverse), matrix_from_eye(inverse_previous)
		f.view = f.view * turn
		f.view_proj = f.view_proj * turn
		f.view_proj_unjittered = f.view_proj_unjittered * turn
		f.inv_view_proj = matrix_from_eye(nested.to_world) * f.inv_view_proj
		f.prev_view_proj = f.prev_view_proj * turn_previous
		prev_eye := point_carried(nested.previous, f.prev_eye.xyz)
		f.prev_eye = {prev_eye.x, prev_eye.y, prev_eye.z, 0}
		position := point_carried(nested.to_world, f.camera_position.xyz)
		forward := vector_carried(nested.to_world, f.camera_forward.xyz)
		f.camera_position = {position.x, position.y, position.z, f.camera_position.w}
		f.camera_forward = {forward.x, forward.y, forward.z, f.camera_forward.w}
		f.frustum = nested_frustum(p.frame.frustum, &nested)
		for row in ([]^Vec4{&f.eye_du, &f.eye_dv, &f.ray_origin, &f.ray_du, &f.ray_dv}) {
			v := vector_carried(nested.to_world, row.xyz)
			row^ = {v.x, v.y, v.z, 0}
		}
		origin := point_carried(nested.to_world, f.eye_origin.xyz)
		f.eye_origin = {origin.x, origin.y, origin.z, 0}
		eye := point_carried(nested.to_world, f.eye.xyz) if f.eye.w > 0.5 else vector_carried(nested.to_world, f.eye.xyz)
		f.eye = {eye.x, eye.y, eye.z, f.eye.w}
		f.depth_plane = plane_carried(f.depth_plane, inverse)
		f.prev_depth_plane = plane_carried(f.prev_depth_plane, inverse_previous)
		f.clip_plane = nested.clip_plane
		f.layers = nested.layers & LAYERS_ALL if nested.layers & LAYERS_ALL != 0 else LAYERS_ALL
		// A mirror or a portal shows the body its view hides.
		f.own = 0
		constants := rhi.frame_alloc(d, u64(r.frame_layout.size), 256)
		if constants.ptr == nil {set_error(r, "nested view constants: %s", rhi.device_error(d)); return false}
		mem.copy(constants.ptr, p.constants.ptr, r.frame_layout.size)
		mem.copy(constants.ptr, &f, size_of(Gpu_Frame))
		frame_exposure_copy(p, constants)
		rhi.cmd_bind_transient(cmd, SLOT_FRAME, constants)

		// What the nested camera sees, without the pyramid of the view: its depths are of another camera.
		if !cull_reset(r, cmd, p.instance_count) {return false}
		cull_record(p, {phase = 0, hiz_levels = t.hiz_levels}, t.hiz[p.previous], r.scratch_buffer, r.scratch_buffer)
		cull_bins_dispatch(r, cmd, 0)
		if p.draw {raster_round_record(r, cmd, 0, false, r.scratch_buffer)}

		// Its pixels alone pass the depth test of its draws: the farthest depth where the mask named it, the nearest elsewhere.
		prime := rhi.Render_Pass_Desc{name = "nested view pixels", area = {t.width, t.height}}
		prime.depth = {texture = t.nested_depth, load = .Clear, store = .Store, clear = 1}
		rhi.cmd_begin_render_pass(cmd, &prime)
		Prime_Params :: struct {index, pad0, pad1, pad2: u32}
		prime_params := Prime_Params{index = index}
		rhi.cmd_bind_pipeline(cmd, r.pipelines[.Nested_Prime])
		set_params(cmd, &prime_params)
		rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.views)
		if nested.rect.z > 0 && nested.rect.w > 0 {
			x, y := clamp(nested.rect.x, 0, i32(t.width)), clamp(nested.rect.y, 0, i32(t.height))
			rhi.cmd_set_scissor(cmd, x, y, u32(clamp(nested.rect.z, 0, i32(t.width) - x)), u32(clamp(nested.rect.w, 0, i32(t.height) - y)))
		}
		rhi.cmd_draw(cmd, 3)
		rhi.cmd_end_render_pass(cmd)

		// Its visibility target holds its own pixels alone, which it resolves over those of the view.
		visibility_pass(p, 0, .Clear, .Load, t.nested_depth, p.draw, true)
		// It has one phase: the rounds after it take what found no room in its lists.
		if p.draw {
			for round in u32(1) ..< abi.RASTER_ROUNDS - 1 {
				last := round == abi.RASTER_ROUNDS - 2
				raster_round_record(r, cmd, round, last, r.scratch_buffer)
				visibility_pass(p, round, .Load, .Load, t.nested_depth, !last, true)
			}
		}
		resolve_pass(p, true)
	}
	bind_scene_table(p)
	return true
}

// The tiles of the direct light a view that draws maps takes after
// direct_maps.comp (abi.DIRECT_TILES_REGIONS).
DIRECT_TILE           :: abi.DIRECT_TILE
DIRECT_SPREAD_RUN     :: abi.DIRECT_SPREAD_RUN
DIRECT_TILES_SAMPLES  :: abi.DIRECT_TILES_SAMPLES
DIRECT_TILES_RAYS     :: abi.DIRECT_TILES_RAYS
DIRECT_TILES_SPREAD   :: abi.DIRECT_TILES_SPREAD
DIRECT_TILES_SIMPLE   :: abi.DIRECT_TILES_SIMPLE
DIRECT_TILES_LAYERED  :: abi.DIRECT_TILES_LAYERED
DIRECT_TILES_COAT     :: abi.DIRECT_TILES_COAT
DIRECT_TILES_HEADER   :: abi.DIRECT_TILES_HEADER
DIRECT_TILE_LIMIT     :: 65535
DIRECT_TILES_REGIONS  :: abi.DIRECT_TILES_REGIONS

// Shadow rays at a hit of a ray of the probe volume: what it gathers is
// blurred over many rays and probes.
PROBE_LIGHT_BUDGET :: u32(4)

// Half-resolution points use nine different strata in the 3x3 filter.
// Bound repeated rays to the same light without reducing light selection.
@(private)
direct_light_rays :: proc "contextless" (samples: u32, half: bool) -> u32 {
	n := clamp(samples, 1, DIRECT_SAMPLES_MAX)
	return min((n + 8) / 9 if half else n, 4)
}

// The sun levels list the tiles that need samples. Hardware traces each
// sample inline. Software first gathers likely blockers per 2x2 points.
// The filter reconstructs light at each pixel from the sampled points.
@(private)
pass_direct :: proc(p: ^Pass) -> bool {
	r, cmd, t := p.r, p.cmd, p.t
	s := &r.scene
	settings := &r.settings
	scale := u32(2) if settings.direct_half_resolution else 1
	if !ensure_direct_targets(r, cmd, t, scale) {return false}
	light_grid_record(r, cmd)
	if lights_listed(p.frame) {light_grid_stats_record(r, cmd)}
	// traced: thin surfaces that let light through take the sun by the rays of
	// their points, which take what they cross, also where the maps hold it.
	Params :: struct {every, samples: u32, sun_radius: f32, scale, hard, skip_rays, rays, contact: u32, traced, pad4, pad5, pad6: u32}
	params := Params{
		every       = 1 if r.direct_every else 0,
		scale       = scale,
		samples     = clamp(settings.direct_samples, 1, DIRECT_SAMPLES_MAX),
		rays        = direct_light_rays(settings.direct_samples, settings.direct_half_resolution),
		sun_radius  = settings.sun_radius,
		hard        = clamp(settings.light_budget, 1, LIGHT_CUT_MAX),
		skip_rays   = 1 if r.hardware_rt else 0,
		contact     = 1 if settings.contact_shadows else 0,
		traced      = 1 if settings.detail_rays else 0,
	}
	points := [2]u32{(t.width + scale - 1) / scale, (t.height + scale - 1) / scale}
	grid := or_dummy(r, s.light_grid_buffer)
	maps := p.maps
	atlas := t.shadow_atlas.depth if maps else r.dummy_texture
	unlayered := rhi.Shader_Constants{} if pass_lets_through(p) else {DIRECT_SAMPLES_COMP_UNLAYERED}
	#assert(DIRECT_SAMPLES_COMP_UNLAYERED == DIRECT_FILTER_COMP_UNLAYERED)
	tiles := t.direct_tiles
	tiles_across := [2]u32{groups(points.x, DIRECT_TILE), groups(points.y, DIRECT_TILE)}
	// Indirect X must fit the portable workgroup limit.
	classify := pass_lets_through(p) && lights_listed(p.frame) && !r.direct_every &&
	            direct_tile_count(t.width, t.height) <= DIRECT_TILE_LIMIT
	p.coat_tiles = classify && .Coat_Only in p.gbuffer && !pass_coat_only(p)
	if maps || classify {
		rhi.cmd_timestamp(cmd, "direct tiles")
		header := [DIRECT_TILES_HEADER]u32{
			DIRECT_TILES_SAMPLES + 1 = 1, DIRECT_TILES_SAMPLES + 2 = 1,
			DIRECT_TILES_RAYS + 1 = 1, DIRECT_TILES_RAYS + 2 = 1,
			DIRECT_TILES_SPREAD + 1 = DIRECT_SPREAD_RUN, DIRECT_TILES_SPREAD + 2 = 1,
			DIRECT_TILES_SIMPLE + 1 = 1, DIRECT_TILES_SIMPLE + 2 = 1,
			DIRECT_TILES_LAYERED + 1 = 1, DIRECT_TILES_LAYERED + 2 = 1,
			DIRECT_TILES_COAT + 1 = 1, DIRECT_TILES_COAT + 2 = 1,
		}
		if !upload_transient(r, cmd, header[:], tiles) {return false}
	}
	if maps {
		region := u64(tiles_across.x * tiles_across.y) * size_of(u32)
		run := u32(DIRECT_SPREAD_RUN / DIRECT_TILE)
		if !r.hardware_rt {
			rays := u64(groups(tiles_across.x, 2) * groups(tiles_across.y, 2)) * size_of(u32)
			rhi.cmd_fill_buffer(cmd, tiles, DIRECT_TILES_HEADER * size_of(u32), rays, 0)
		}
		rhi.cmd_fill_buffer(cmd, tiles, DIRECT_TILES_HEADER * size_of(u32) + region, u64(groups(tiles_across.x, run) * groups(tiles_across.y, run)) * size_of(u32), 0)
		rhi.cmd_timestamp(cmd, "direct maps")
		rhi.cmd_bind_pipeline(cmd, r.pipelines[.Direct_Maps])
		set_params(cmd, &params)
		rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.normal)
		rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.linear_depth)
		rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.direct_points)
		rhi.cmd_bind_texture(cmd, SLOT_PASS5, t.direct_depth)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS6, grid)
		rhi.cmd_bind_texture(cmd, SLOT_PASS7, t.direct_sun_points)
		rhi.cmd_bind_texture(cmd, SLOT_PASS8, atlas)
		rhi.cmd_bind_texture(cmd, SLOT_PASS9, t.direct_samples)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS4, tiles)
		rhi.cmd_dispatch(cmd, tiles_across.x, tiles_across.y)
	}
	// A thread for each square of 2x2 points, and a group of the samples for
	// each 4x4 of them (direct_group_pixel), a tile. HWRT skips direct_rays.
	squares := (points.x + 1) / 2
	if !r.hardware_rt {
		rhi.cmd_timestamp(cmd, "direct rays")
		rhi.cmd_bind_pipeline(cmd, r.pipelines[.Direct_Rays])
		set_params(cmd, &params)
		rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.normal)
		rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.linear_depth)
		rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.direct_blockers)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS6, grid)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS4, tiles)
		if maps {
			rhi.cmd_dispatch_indirect(cmd, tiles, DIRECT_TILES_RAYS * size_of(u32))
		} else {
			rhi.cmd_dispatch(cmd, groups(squares, 8), groups((points.y + 1) / 2, 8))
		}
	}
	rhi.cmd_timestamp(cmd, "direct samples")
	rhi.cmd_bind_pipeline(cmd, pipeline_of(r, .Direct_Samples, unlayered, {DIRECT_SAMPLES_COMP_UNLAYERED})^)
	set_params(cmd, &params)
	rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.normal)
	rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.linear_depth)
	rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.direct_samples)
	rhi.cmd_bind_texture(cmd, SLOT_PASS3, t.albedo)
	if !r.hardware_rt {rhi.cmd_bind_texture(cmd, SLOT_DIRECT_BLOCKERS, t.direct_blockers)}
	rhi.cmd_bind_buffer(cmd, SLOT_PASS4, tiles)
	rhi.cmd_bind_texture(cmd, SLOT_PASS5, t.direct_depth)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS6, grid)
	rhi.cmd_bind_texture(cmd, SLOT_PASS7, t.direct_sun)
	if maps {
		rhi.cmd_dispatch_indirect(cmd, tiles, DIRECT_TILES_SAMPLES * size_of(u32))
	} else {
		rhi.cmd_dispatch(cmd, groups(squares, 4), groups(points.y, 8))
	}
	// What the window of the pattern gives each point (single pass, no copy-back).
	rhi.cmd_timestamp(cmd, "direct points")
	Window :: struct {scale, samples, traced, pad1: u32}
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Direct_Points])
	window := Window{scale = scale, samples = params.rays, traced = params.traced}
	set_params(cmd, &window)
	rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.normal)
	rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.linear_depth)
	rhi.cmd_bind_buffer(cmd, SLOT_PASS2, tiles)
	rhi.cmd_bind_texture(cmd, SLOT_PASS3, t.direct_depth)
	rhi.cmd_bind_texture(cmd, SLOT_PASS4, t.direct_samples)
	rhi.cmd_bind_texture(cmd, SLOT_PASS5, t.direct_sun)
	rhi.cmd_bind_texture(cmd, SLOT_PASS6, t.direct_points)
	rhi.cmd_bind_texture(cmd, SLOT_PASS7, t.direct_sun_points)
	if maps {
		rhi.cmd_dispatch_indirect(cmd, tiles, DIRECT_TILES_SAMPLES * size_of(u32))
	} else {
		rhi.cmd_dispatch(cmd, groups(points.x, 8), groups(points.y, 8))
	}
	rhi.cmd_timestamp(cmd, "direct spread")
	Spread :: struct {axis, scale, samples, even: u32}
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Direct_Spread])
	for axis in u32(0) ..< 2 {
		spread := Spread{axis = axis, scale = scale, samples = params.rays, even = 1 if maps else 0}
		set_params(cmd, &spread)
		rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.normal)
		rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.linear_depth)
		rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.direct_spread)
		rhi.cmd_bind_texture(cmd, SLOT_PASS3, t.direct_points)
		rhi.cmd_bind_texture(cmd, SLOT_PASS4, t.direct_sun_points)
		rhi.cmd_bind_texture(cmd, SLOT_PASS6, t.direct_depth)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS5, tiles)
		// A group for each run along the axis of each block of
		// DIRECT_SPREAD_RUN points a side.
		if maps {
			rhi.cmd_dispatch_indirect(cmd, tiles, DIRECT_TILES_SPREAD * size_of(u32))
		} else {
			rhi.cmd_dispatch(cmd, groups(points.x, DIRECT_SPREAD_RUN), DIRECT_SPREAD_RUN, groups(points.y, DIRECT_SPREAD_RUN))
		}
	}
	// The class of each tile of pixels (direct_classify.comp), for the batches of the pixels.
	if classify {
		rhi.cmd_timestamp(cmd, "direct classify")
		Classify :: struct {tiles: [2]u32, coat, pad: u32}
		classes := Classify{
			tiles = {groups(t.width, DIRECT_TILE), groups(t.height, DIRECT_TILE)},
			coat = u32(p.coat_tiles),
		}
		rhi.cmd_bind_pipeline(cmd, r.pipelines[.Direct_Classify])
		set_params(cmd, &classes)
		rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.normal)
		rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.linear_depth)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS4, tiles)
		rhi.cmd_dispatch(cmd, classes.tiles.x, classes.tiles.y)
	}
	p.classified = classify
	if !p.shade {pass_direct_pixels(p)}
	return true
}

@(private)
pass_direct_pixels :: proc(p: ^Pass) {
	r, cmd, t := p.r, p.cmd, p.t
	s, settings := &r.scene, &r.settings
	classify, tiles := p.classified, t.direct_tiles
	atlas := t.shadow_atlas.depth if p.maps else r.dummy_texture
	unlayered := rhi.Shader_Constants{} if pass_lets_through(p) else {DIRECT_FILTER_COMP_UNLAYERED}
	rhi.cmd_timestamp(cmd, "shade" if p.shade else "direct pixels")
	filter := unlayered + ({} if lights_listed(p.frame) else {DIRECT_FILTER_COMP_UNLISTED})
	if p.shade && p.gathered && compact_lights(&p.frame, len(s.lights), &s.light_grid) {
		filter += {DIRECT_FILTER_COMP_COMPACT}
	}
	// A nested view can see lights outside the main frustum.
	if p.nested_count == 0 && !shadowed_lights_reach(s.light_tree[:], transmute(mm.Frustum)p.frame.frustum) {
		filter += {DIRECT_FILTER_COMP_NO_LOCAL}
	}
	Filter :: struct {scale, hard, contact, gathered, batch: u32, pad: [3]u32}
	pixels := Filter{
		scale = t.direct_scale, hard = clamp(settings.light_budget, 1, LIGHT_CUT_MAX),
		contact = u32(settings.contact_shadows), gathered = u32(p.gathered),
	}
	lists := light_grid_lists(r)
	offsets := [3]u32{DIRECT_TILES_SIMPLE, DIRECT_TILES_LAYERED, DIRECT_TILES_COAT}
	batches := 3 if p.coat_tiles else 2 if classify else 1
	for offset in offsets[:batches] {
		constants := filter
		simple := classify && offset == DIRECT_TILES_SIMPLE
		if simple {constants += {DIRECT_FILTER_COMP_UNLAYERED}}
		coat := offset == DIRECT_TILES_COAT || !simple && pass_coat_only(p)
		if coat {constants += {DIRECT_FILTER_COMP_COAT}}
		// Shade has no scatter target. Only the split filter specializes this constant.
		if !p.shade && (simple || coat || .Subsurface not_in p.gbuffer) {
			constants += {DIRECT_FILTER_COMP_UNSCATTERED}
		}
		pixels.batch = offset if classify else 0
		rhi.cmd_bind_pipeline(cmd, pipeline_of(r, .Shade if p.shade else .Direct_Filter, constants, {DIRECT_FILTER_COMP_UNLAYERED, DIRECT_FILTER_COMP_UNLISTED, DIRECT_FILTER_COMP_UNSCATTERED, DIRECT_FILTER_COMP_NO_LOCAL, DIRECT_FILTER_COMP_COMPACT, DIRECT_FILTER_COMP_COAT})^)
		set_params(cmd, &pixels)
		rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.normal)
		rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.linear_depth)
		rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.display if p.shade else t.direct)
		rhi.cmd_bind_texture(cmd, SLOT_PASS3, t.albedo)
		rhi.cmd_bind_texture(cmd, SLOT_PASS4, t.direct_sun_points)
		rhi.cmd_bind_texture(cmd, SLOT_PASS5, t.direct_marks)
		if p.shade {
			rhi.cmd_bind_texture(cmd, SLOT_PASS6, t.emission)
			rhi.cmd_bind_texture(cmd, SLOT_DIRECT_BLOCKERS, p.gi)
			rhi.cmd_bind_texture(cmd, SLOT_GLASS_DEPTH, t.contact_back if p.gathered && pass_lets_through(p) else r.dummy_texture)
		} else {
			rhi.cmd_bind_texture(cmd, SLOT_PASS6, t.subsurface[0] if .Subsurface in p.gbuffer else r.dummy_texture)
		}
		rhi.cmd_bind_texture(cmd, SLOT_PASS7, t.direct_points)
		rhi.cmd_bind_texture(cmd, SLOT_PASS8, atlas)
		rhi.cmd_bind_texture(cmd, SLOT_LIGHT_LISTS, lists)
		rhi.cmd_bind_buffer(cmd, SLOT_PASS9, tiles)
		if classify {
			rhi.cmd_dispatch_indirect(cmd, tiles, u64(offset) * size_of(u32))
		} else {
			rhi.cmd_dispatch(cmd, groups(t.width, DIRECT_TILE), groups(t.height, DIRECT_TILE))
		}
	}
	p.scattered = .Subsurface in p.gbuffer
}

// Updates over PROBE_WARM_BUDGET probes that gather the light of a world shown
// anew (Renderer.gi_warm), each a bounce more, taken over the frames after
// within the budget of each (ddgi_warm_frames).
GI_WARM_UPDATES :: 64

// What lights the world whatever the view: the probe volume, updated once a
// frame with its first view, within the budget of a frame: no frame, the
// first of a world either, traces more than another may, whatever else the
// GPU runs. A world shown anew and a blackout gather their light over the
// frames after, each update taking every probe in turn (whole).
@(private)
pass_world_lighting :: proc(p: ^Pass) -> bool {
	r, cmd := p.r, p.cmd
	g := &r.ddgi
	changes := &r.scene.changes
	update_gi := p.first && (!p.offscreen || p.settle_gi)
	if p.first {ground_bake(p)}
	if update_gi && p.use_gi {
		if r.gi_warm {r.gi_warm_spread = max(r.gi_warm_spread, ddgi_warm_frames(g, GI_WARM_UPDATES))}
		r.gi_warm = false
		warm := r.gi_warm_spread > 0
		if warm {r.gi_warm_spread -= 1}
		if p.use_probes && g.valid {
			light_grid_record(r, cmd)
			rhi.cmd_timestamp(cmd, "ddgi")
			if !ddgi_focus_views(p) || !ddgi_update(p, warm) {return false}
			ddgi_hold(g)
		}
		r.light_frame += 1
	}
	if p.use_probes && update_gi {
		// Later passes sample the updated atlases through the scene table.
		rhi.cmd_bind_texture(cmd, SLOT_IRRADIANCE, g.irradiance)
		rhi.cmd_bind_texture(cmd, SLOT_DISTANCE, g.distance)
	}
	if update_gi {
		r.frame_changes = changes^
		changes^ = {}
	}
	return true
}

// The light around each pixel beside the probe volume, which the composition
// reads at each pixel: its contact occlusion. Without it (Settings.contact_occlusion)
// each pixel takes the light of the volume as it is.
@(private)
pass_indirect :: proc(p: ^Pass) -> bool {
	if !p.use_gi {
		p.gi = p.r.dummy_texture
		return true
	}
	if !p.r.settings.contact_occlusion {return true}
	return pass_contact(p)
}

// The light of the probe volume at each point of the direct light by its
// contact occlusion (contact.comp), which the composition takes to the pixels
// in p.gi. It reads the probes as the atlases hold them, with the place of the
// cascades they were updated for (ddgi_frame_constants), which before the
// update of the frame are those of the frame before.
// Rays of each point.
CONTACT_RAYS :: abi.CONTACT_RAYS
@(private)
pass_contact :: proc(p: ^Pass) -> bool {
	r, cmd, t := p.r, p.cmd, p.t
	// A point for each 2x2 pixels with the direct light at half resolution.
	scale := transient_scale(r)
	t.contact_scale = scale
	points := [2]u32{(t.width + scale - 1) / scale, (t.height + scale - 1) / scale}
	through := pass_lets_through(p)
	held := p.use_probes && r.ddgi.valid
	if held {
		constants := rhi.frame_alloc(r.device, u64(r.frame_layout.size), 256)
		if constants.ptr == nil {
			set_error(r, "contact constants: %s", rhi.device_error(r.device))
			return false
		}
		mem.copy(constants.ptr, p.constants.ptr, r.frame_layout.size)
		ddgi_frame_constants(r, (^Gpu_Frame)(constants.ptr), held = true)
		frame_exposure_copy(p, constants)
		rhi.cmd_bind_transient(cmd, SLOT_FRAME, constants)
	}
	Params :: struct {scale, pad0, pad1, pad2: u32}
	params := Params{scale = scale}
	rhi.cmd_timestamp(cmd, "contact")
	constants := rhi.Shader_Constants{} if r.settings.detail_rays else {CONTACT_COMP_SCREEN}
	if !through {constants += {CONTACT_COMP_UNLAYERED}}
	if pass_coat_only(p) {constants += {CONTACT_COMP_COAT}}
	// Without its rays a point sees less, so the screen search waits for its
	// own pipeline: a stand-in with rays would cost what they do meanwhile.
	rhi.cmd_bind_pipeline(cmd, pipeline_of(r, .Contact, constants, {CONTACT_COMP_UNLAYERED, CONTACT_COMP_COAT})^)
	set_params(cmd, &params)
	rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.normal)
	rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.linear_depth)
	rhi.cmd_bind_texture(cmd, SLOT_PASS3, t.contact)
	rhi.cmd_bind_texture(cmd, SLOT_PASS4, t.contact_back if through else r.dummy_back)
	rhi.cmd_dispatch(cmd, groups(points.x, CONTACT_GROUP), groups(points.y, CONTACT_GROUP))
	if held {rhi.cmd_bind_transient(cmd, SLOT_FRAME, p.constants)}
	p.gi, p.gathered = t.contact, true
	return true
}

// The points across a group of contact.comp.
CONTACT_GROUP :: 16

// The lit image of the opaque scene, in t.display, where the mode
// of inspection of the view replaces it.
@(private)
pass_composite :: proc(p: ^Pass) {
	r, cmd, t := p.r, p.cmd, p.t
	if p.shade {
		pass_direct_pixels(p)
		p.shown = t.display
		return
	}
	rhi.cmd_timestamp(cmd, "composite")
	constants := ({} if pass_lets_through(p) else rhi.Shader_Constants{COMPOSITE_COMP_UNLAYERED}) + ({} if .Subsurface in p.gbuffer else {COMPOSITE_COMP_UNSCATTERED})
	rhi.cmd_bind_pipeline(cmd, pipeline_of(r, .Composite, constants, {COMPOSITE_COMP_UNLAYERED, COMPOSITE_COMP_UNSCATTERED})^)
	Params :: struct {gathered, scattered, scale, pad: u32}
	params := Params{gathered = u32(p.gathered), scattered = u32(p.scattered), scale = max(t.contact_scale, 1)}
	set_params(cmd, &params)
	rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.albedo)
	rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.normal)
	rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.emission)
	rhi.cmd_bind_texture(cmd, SLOT_PASS3, t.linear_depth)
	rhi.cmd_bind_texture(cmd, SLOT_PASS4, t.direct)
	rhi.cmd_bind_texture(cmd, SLOT_PASS5, p.gi)
	rhi.cmd_bind_texture(cmd, SLOT_PASS6, t.subsurface[0] if .Subsurface in p.gbuffer else r.dummy_texture)
	rhi.cmd_bind_texture(cmd, SLOT_PASS7, t.motion)
	rhi.cmd_bind_texture(cmd, SLOT_PASS8, t.display)
	rhi.cmd_bind_texture(cmd, SLOT_PASS9, t.contact_back if p.gathered && pass_lets_through(p) else r.dummy_texture)
	rhi.cmd_dispatch(cmd, groups(t.width, 8), groups(t.height, 8))
	if .Subsurface in p.gbuffer {pass_subsurface(p)}
	p.shown = t.display
	debug_views_pass(p)
	if p.inspection.record != nil {stage_inspect(p)}
}

// The Lit stage of extensions over the lit opaque scene. With glass in view
// the layers of glass are drawn first, and the stage runs on each side of the
// nearest one as Blend does: behind it here, before the glass reads what it
// has behind, and in front of it over the lit glass (pass_transparent).
@(private)
lit_run :: proc(p: ^Pass) {
	if p.draw_glass && stage_asked(p.r, .Lit) {
		glass_layers(p)
		p.glass_layered = p.draw_glass
	}
	if p.glass_layered {side_run(p, .Lit, .Behind)} else {stage_run(p, .Lit)}
}

// What is drawn over the lit opaque scene: overlays, glass and the Blend
// stage of extensions. Each glass layer reads what was blended between it
// and the next one. The rest goes over the nearest layer, after the
// Lit stage in front of the glass and what the solid the camera is in takes.
@(private)
pass_transparent :: proc(p: ^Pass) -> bool {
	if p.draw_overlays {overlay_pass(p)}
	distortion_targets_settle(p.r, p.t)
	if p.draw_glass && !p.glass_layered {glass_layers(p)}
	if p.draw_glass {
		if !glass_shade(p) {return false}
		if p.glass_layered {side_run(p, .Lit, .Front)}
		glass_inside(p)
		translucent_forward(p, 0, p.t.glass[0].depth)
		if p.blend {side_run(p, .Blend, .Front)}
	} else {
		glass_inside(p)
		translucent_forward(p, 0, 0)
		if p.blend {side_run(p, .Blend, .All)}
	}
	if !p.composed && .Composition in p.plan.custom_uses {clear_textures(p.cmd, p.t.composition)}
	p.t.distorted = p.distortion_drawn
	if p.r.node_count > 0 && !view_inspected(p.inspection) {stage_run(p, .Blended)}
	if p.plan.resolve_inputs != {} {temporal_inputs(p)}
	// A mask that has gone idle must not retain the last frame's coverage.
	if p.blended {p.t.reactive_drawn = true} else if p.t.reactive_drawn {
		clear_textures(p.cmd, p.t.reactive)
		p.t.reactive_drawn = false
	}
	return true
}

@(private)
side_run :: proc(p: ^Pass, stage: Frame_Stage, side: Glass_Side, layer := 0) {
	p.glass, p.glass_layer = side, layer
	stage_run(p, stage)
	if stage == .Blend {distortion_apply(p)}
	p.glass, p.glass_layer = .All, 0
}

// The same sheet decision that TAA takes while loading a tile, for a
// resolve that receives depth and motion as textures. Only dominant sheets
// replace them, after the last pass that tests against opaque depth.
@(private)
temporal_inputs :: proc(p: ^Pass) {
	r, cmd, t := p.r, p.cmd, p.t
	uses := p.plan.resolve_inputs
	if p.draw_glass && p.glass_refracts && (.Depth in uses || .Motion in uses) {
		rhi.cmd_timestamp(cmd, "temporal sheet")
		pass := rhi.Render_Pass_Desc{color_count = 1, name = "temporal sheet", area = {t.width, t.height}}
		pass.colors[0] = {texture = t.motion, load = .Load, store = .Store}
		pass.depth = {texture = t.depth, load = .Load, store = .Store}
		rhi.cmd_begin_render_pass(cmd, &pass)
		rhi.cmd_bind_pipeline(cmd, r.pipelines[.Temporal_Sheet])
		rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.glass[0].depth)
		rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.composition)
		rhi.cmd_draw(cmd, 3)
		rhi.cmd_end_render_pass(cmd)
	}
	if .Reactive not_in uses {return}
	marks := .Direct in p.plan.stages && t.direct_marks != 0
	combine := .Composition not_in uses && p.composed
	if !marks && !combine {return}
	rhi.cmd_timestamp(cmd, "temporal mask")
	pass := rhi.Render_Pass_Desc{color_count = 1, name = "temporal mask", area = {t.width, t.height}}
	pass.colors[0] = {texture = t.reactive, load = .Load if p.blended else .Clear, store = .Store}
	rhi.cmd_begin_render_pass(cmd, &pass)
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Temporal_Mask])
	params := [4]u32{u32(marks), u32(combine), 0, 0}
	set_params(cmd, &params)
	rhi.cmd_bind_texture(cmd, SLOT_PASS0, t.direct_marks if marks else r.dummy_texture)
	rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.composition if combine else r.dummy_texture)
	rhi.cmd_draw(cmd, 3)
	rhi.cmd_end_render_pass(cmd)
	p.blended = true
}

// Temporal anti-aliasing and upscaling to the resolved size of the view, a pixel per point.
@(private)
pass_taa :: proc(p: ^Pass, spatial := false) {
	r, cmd, t := p.r, p.cmd, p.t
	if !spatial && !r.settings.taa {
		t.taa_valid = false
		return
	}
	rhi.cmd_timestamp(cmd, "taa")
	Params :: struct {history_valid, feedback, clip_gamma, reactive, shadows: f32, glass, composed, pad: u32}
	// Of the Direct stage of this frame: a custom pass in its place leaves none.
	marks := .Direct in p.plan.stages && t.direct_marks != 0
	params := Params{history_valid = 1 if t.taa_valid else 0, feedback = 0.1, clip_gamma = 1.25, reactive = 1 if p.blended else 0, shadows = 1 if marks else 0}
	params.glass, params.composed = u32(p.draw_glass), u32(p.composed)
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Taa])
	set_params(cmd, &params)
	rhi.cmd_bind_texture(cmd, SLOT_PASS0, p.shown)
	rhi.cmd_bind_texture(cmd, SLOT_PASS1, t.motion)
	rhi.cmd_bind_texture(cmd, SLOT_PASS2, t.linear_depth)
	output := taa_output(t, p.current)
	rhi.cmd_bind_texture(cmd, SLOT_PASS3, r.dummy_texture if spatial else t.taa[p.previous])
	rhi.cmd_bind_texture(cmd, SLOT_PASS4, output)
	rhi.cmd_bind_texture(cmd, SLOT_PASS5, t.reactive)
	rhi.cmd_bind_texture(cmd, SLOT_PASS6, r.dummy_texture if spatial else t.taa_frames[p.previous])
	rhi.cmd_bind_texture(cmd, SLOT_PASS7, t.taa_frames[0 if spatial else p.current])
	rhi.cmd_bind_texture(cmd, SLOT_PASS8, t.direct_marks if marks else r.dummy_texture)
	rhi.cmd_bind_texture(cmd, SLOT_DIRECT_BLOCKERS, t.composition if p.composed else r.dummy_texture)
	rhi.cmd_bind_texture(cmd, SLOT_GLASS_DEPTH, t.glass[0].depth if p.draw_glass else r.dummy_texture)
	rhi.cmd_dispatch(cmd, groups(t.resolved_width, 8), groups(t.resolved_height, 8))
	p.shown = output
	t.taa_valid = !spatial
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
	if r.node_count > 0 && !view_inspected(p.inspection) {stage_run(p, .Post)}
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
	t := &r.main.targets
	s.frame = r.frame
	s.backend = info.backend
	s.device_name = info.name
	s.device_type = info.type
	s.hardware_rt = r.hardware_rt
	rendered, _ := renderer_window_views(r)
	s.render_width, s.render_height = rendered.x, rendered.y
	s.instances = u32(len(r.scene.instances))
	s.tlas_instances = u32(len(r.scene.hw_instances) + r.scene.batch.hw_count) if r.hardware_rt else u32(len(r.scene.tlas_refs))
	s.ray_builds, r.scene.ray_builds = r.scene.ray_builds, {}
	s.meshes = u32(len(r.scene.meshes))
	s.triangles = r.scene.triangle_total
	s.materials = u32(len(r.scene.materials))
	s.textures = u32(r.textures.count)
	s.texture_bytes = r.textures.bytes
	s.view_target_bytes = r.texture_view_bytes
	s.geometry_bytes = geometry_pool_bytes(r)
	s.geometry_free, s.geometry_free_largest = geometry_pool_free(&r.scene)
	s.ray_bytes, _ = rhi.accel_memory(r.device)
	s.textures_reduced = u32(r.textures.reduced + r.textures.residency.reduced)
	s.textures_pending = u32(r.textures.residency.pending)
	s.lights = u32(len(r.scene.lights))
	s.light_sets = r.scene.light_revision
	levels_stats(r, s)
	geometry := geometry_refused_problem(r, r.problem_buffer[:])
	s.problem = geometry
	memory := ""
	device := rhi.device_stats(r.device)
	s.transient_bytes, s.transient_ring_bytes = rhi.frame_transient_bytes(r.device)
	compiled := device.pipelines_made - device.pipelines_kept
	s.pipelines_compiled, r.pipelines_compiled = u32(max(compiled - r.pipelines_compiled, 0)), compiled
	s.host_memory = device.host_memory
	if host := device.host_memory; host > 0 {
		memory = fmt.tprintf("%d resources of GPU memory went to system memory because the device memory was full, which slows the frames: a lower resolution or texture quality frees device memory", host)
	}
	waiting := fmt.tprintf("the pass of the stage %s is skipped while its pipeline is made", r.pipeline_waiting) if r.pipeline_waiting != "" else ""
	failed := fmt.tprintf("the shaders in use were generated without what failed of them, which the log of their generation explains: %s", r.shader_assets.failed) if r.shader_assets.failed != "" else ""
	missing := fmt.tprintf("passes are skipped for stages the shaders in use lack: %s", r.stages_missing) if r.stages_missing != "" else ""
	for other in ([]string{r.error, failed, missing, r.tlas_problem, levels_problem(r), memory, r.pipeline_problem, r.program_problem, waiting}) {
		if other == "" {continue}
		if s.problem == "" {s.problem = string(r.problem_buffer[:copy(r.problem_buffer[:], other)]); continue}
		// The problems before are at the start of problem_buffer: this one follows them.
		if raw_data(s.problem) != raw_data(r.problem_buffer[:]) {s.problem = string(r.problem_buffer[:copy(r.problem_buffer[:], s.problem)])}
		tail := fmt.bprintf(r.problem_buffer[len(s.problem):], "; %s", other)
		s.problem = string(r.problem_buffer[:len(s.problem) + len(tail)])
	}
	s.probes = r.ddgi.total if r.ddgi.valid else 0
	s.probes_per_frame = r.ddgi.budget if r.ddgi.valid else 0
	pixels := u64(t.width) * u64(t.height)
	points :: proc(t: ^Targets, scale: u32) -> u64 {
		scale := max(scale, 1)
		return u64((t.width + scale - 1) / scale) * u64((t.height + scale - 1) / scale)
	}
	// A point traces its samples, and a square of 2x2 points a ray.
	samples := u64(clamp(r.settings.direct_samples, 1, DIRECT_SAMPLES_MAX))
	rays := points(t, t.direct_scale) * (4 * samples + 1) / 4
	if r.settings.gi_enabled {
		// The rays the probes traced, and the sun and the lights of its cut at each hit they lit.
		rays += u64(s.probe_rays_traced) + u64(s.probe_hits_lit) * u64(1 + min(s.lights, PROBE_LIGHT_BUDGET))
		// The contact occlusion: CONTACT_RAYS short rays of each point.
		rays += points(t, t.contact_scale) * CONTACT_RAYS
	}
	s.rays_per_frame = rays
}

renderer_stats :: proc(r: ^Renderer) -> ^Stats {return &r.stats}

// Current CPU placement. The list counters in Stats are delayed GPU readbacks.
renderer_light_grid :: proc(r: ^Renderer) -> (grid: Light_Grid, placements: u64) {
	return r.scene.light_grid, r.scene.light_grid_placed
}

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
// the cull of its last view tested and drew by kind and why it left out the
// rest, the triangles its raster drew and those smaller than a pixel, and what
// the maps of the shadows of its views drew.
Frame_Counts :: struct {
	tested, visible:                                      [Draw_Kind]Visible_Kind,
	rastered_triangles, small_triangles:                  [Draw_Kind]u32,
	culled_instances, occluded_instances:                  u32,
	shadow:                                               Shadow_Stats,
}

Gpu_Submissions :: struct {
	list:         [RENDER_GPU_SUBMISSIONS]Gpu_Submission,
	count:        int,
	timings:      [RENDER_GPU_TIMINGS]rhi.Gpu_Timing,
	names:        [RENDER_GPU_TIMINGS][rhi.MAX_TIMESTAMP_NAME_BYTES]u8,
	timing_count: int,
	kept_end:     u64, // one past the rhi frame of the last submission seen
	counted_end: [rhi.MAX_FRAMES_IN_FLIGHT]u64, // one past the submission that wrote each readback
}

// The submissions whose GPU timings came back since renderer_gpu_clear, in
// the order they were submitted. A host frame may submit several (captures,
// thumbnails); whoever accounts for each one takes them every frame and
// clears them. A submission that does not fit is left out.
renderer_gpu_submissions :: proc(r: ^Renderer) -> []Gpu_Submission {return r.submissions.list[:r.submissions.count]}

renderer_gpu_clear :: proc(r: ^Renderer) {r.submissions.count, r.submissions.timing_count = 0, 0}

// Collect the same readbacks as the next frame would, without updating the renderer
// or growing cull lists. The timings last until the next collection.
renderer_gpu_finish :: proc(r: ^Renderer, frame: u64) -> (Gpu_Submission, bool) {
    timings, ok := rhi.frame_timings_take(r.device, frame)
    if !ok {return {}, false}
    return gpu_submission(r, frame, timings), true
}

@(private)
gpu_submission :: proc(r: ^Renderer, frame: u64, timings: []rhi.Gpu_Timing) -> (s: Gpu_Submission) {
    s.frame, s.timings = frame, timings
    slot := int(frame % rhi.MAX_FRAMES_IN_FLIGHT)
    if r.submissions.counted_end[slot] != frame + 1 {return}
    if ptr := rhi.buffer_mapped(r.device, r.stats_readback[slot]); ptr != nil {
        c := cast(^Gpu_Cull_Stats)ptr
        s.counts = {c.tested, c.kinds, c.rastered, c.small, c.culled_instances, c.occluded_instances, c.views_shadow}
        s.counted = true
    }
    return
}

@(private)
gpu_submission_keep :: proc(r: ^Renderer) {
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
	g.list[g.count] = gpu_submission(r, frame, g.timings[first:g.timing_count])
	g.count += 1
}

// Stats with the counters of the last frame, which it reads back by the time
// a later frame needs its slot: for whoever has just read an image of that
// frame (renderer_capture, view_texture_capture), so the GPU is idle.
renderer_stats_of_last_frame :: proc(r: ^Renderer) -> ^Stats {
	if r.frame > 0 {
		last := int((rhi.frame_number(r.device) + rhi.MAX_FRAMES_IN_FLIGHT - 1) % rhi.MAX_FRAMES_IN_FLIGHT)
		read_stats(r, last)
		read_exposure_stats(r, last)
	}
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
