package mirai_render

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:strings"
import "mirai:rhi"
import "mirai:std/base"
import mm "mirai:std/math"
import "mirai:render/abi"

// What an extension of the renderer records with. A plugin reaches all of it
// through engine/render: it imports neither this package nor the RHI.

// Where in a frame an extension records passes of its own.
Frame_Stage :: enum u8 {
	Geometry, // once a frame, before its views: the vertices an extension deforms, and the data of the frame without a view (pass_extension_data) the vertex programs of surfaces read
	Instances, // each view, before its cull: the instances it draws of the batches the GPU fills (batch_reserve), which an extension writes (pass_batch_target)
	Simulate, // once a frame, with the first view of the window after visibility: what moves on the GPU against the depth of that view, the traced scene, its lights and probes
	Decal,    // each view, after its depth pyramid and the decals of the scene, before shading: what an extension changes of its surfaces before they are lit, into its decal targets (pass_decal_begin)
	Mask,     // each view, after visibility: the pixels of the nested views an extension adds to it
	Lit,      // each view, after composite and before what is blended: depth writers once, then effects on each side of glass
	Blend,    // each view, where blended surfaces go: over the lit image before the temporal resolve, on each side of glass (pass_blend_begin)
	Post,     // each view, as Output begins, after the exposure and before the PostProcess stack: dispatches over the resolved image, each writing the next one (Image_Next)
	Effect,   // each effect view of the frame (Effect_View) after Simulate: what goes into a texture an interface shows, over nothing (pass_blend_begin); Stage_Pass.texture names it
	Custom,   // a pass of a render pipeline, where the pipeline puts it: dispatches over the resources it declares (pass_resource)
	Inspect,  // the view whose View_Inspection names it, after composite: dispatches over its image (Image)
	Blended,  // each view, after what is blended and before the temporal resolve: dispatches over the image at the size it is drawn (Image, read and written in place), which the resolve and what takes its place read
}

// Lit splits the view at the nearest glass. Blend runs behind the glass layer
// and the water before they read the scene, then over the nearest. In a view without
// glass each runs once. Water_Depth bounds each interval (blend_depth.slang).
Glass_Side :: enum u8 {
	All,    // no glass in view
	Behind, // behind this layer, up to what is next behind it
	Front,  // in front of it
}

// What an extension records the passes of a stage with: the view they are
// for, and the pass of the renderer its procedures draw through. Geometry has
// no view: its size and its matrix are zero.
Stage_Pass :: struct {
	stage:           Frame_Stage,
	width, height:   u32,  // what the view draws this frame of its targets at the internal resolution, in pixels, from their top-left corner: dispatch over these
	target_width, target_height: u32, // what those targets are made at, the most a frame draws (dynamic resolution): sample them at a uv of what is drawn times width / target_width
	previous_width, previous_height: u32, // what the frame before drew of them; the same while !history
	light_scale:      f32, // render units per nit of the current view
	target_scale_min: f32, // of the targets, the least share of their width a frame of the view may draw: 1 without dynamic resolution
	sun_direction:   Vec3, // unit direction towards the sun in this view, zero when unlit
	eye:             Vec4, // where the view looks from; with w 0, the direction an orthographic one looks along
	view_projection: Mat4, // of the view, without its jitter, from its eye: it takes a place minus camera.position
	world:           u64,  // the world the frame draws (scene_world): an extension records what is of it alone
	origin:          Vec3, // what the places of the frame are relative to (origin.odin): eye and view_projection are, and what a pass writes for the GPU must be (origin_point and the others)
	view_index:      int,  // index of the view in the frame
	frame:           u64,  // the frame being recorded: what an extension uploads once a frame (pass_rows_upload) it uploads again when this changes
	time:            f32,  // seconds of the world shown
	glass:           Glass_Side, // Lit and Blend
	texture:         Texture_Handle, // Effect: the texture of the effect view
	pass:            ^Pass,
	uses:            []Render_Use, // what the node or the pass of a pipeline declared: all it binds (pass_resource)
	name:            string,       // of the node or the pass, for its errors
	node_index:      int,          // in registration order, for pass_post_finish
	output_width, output_height: u32, // the size of the image of Post: what the Resolve stage resolves it to, a pixel per point of the view (Targets.resolved_width); of a Custom pass after the Output stage, the size the view is shown at
	delta_time:      f32,  // seconds of the world since the frame before, over which the motion of the view went
	// Custom: what a pass in place of the Resolve stage resolves with.
	jitter, previous_jitter:     Vec2, // the offset of the projection in pixels, x right and y down, of this frame and of the frame before
	jitter_phases:   u32,  // of the sequence the jitter follows (Render_Jitter); 0: none
	camera:          Camera, // of the view, relative to origin as eye
	history:         bool, // the resources with history or kept hold what the frame before of the view left: false after a cut, a resize or another pipeline
	dispatched, output_bound, resolved, failed: bool, // outcome of the custom pass
	history_frames:  u32,  // the frames the view was drawn with them; 0 while !history
}

// The slots a custom pass binds (pass_resource, pass_constants): the first
// ten are SLOT_PASS0 to SLOT_PASS9, the rest the bindings of the tables of
// the scene, which the renderer binds again after the pass. A pass that binds
// those reads nothing of the scene. A shader declares a slot by its binding.
CUSTOM_PASS_SLOTS :: 24
@(rodata)
CUSTOM_PASS_BINDINGS := [CUSTOM_PASS_SLOTS]u32{
	SLOT_PASS0, SLOT_PASS1, SLOT_PASS2, SLOT_PASS3, SLOT_PASS4, SLOT_PASS5, SLOT_PASS6, SLOT_PASS7, SLOT_PASS8, SLOT_PASS9,
	SLOT_INSTANCES, SLOT_MESHES, SLOT_VERTICES, SLOT_INDICES, SLOT_MATERIALS, SLOT_LIGHTS, SLOT_LIGHT_TREE,
	SLOT_BLAS_NODES, SLOT_BLAS_TRIANGLES, SLOT_TLAS_NODES, SLOT_TLAS_REFS, SLOT_PROBES, SLOT_IRRADIANCE, SLOT_POINTS,
}

// The binding of a slot of a pass; false past those of its stage.
@(private)
pass_slot :: proc "contextless" (s: ^Stage_Pass, slot: u32) -> (u32, bool) {
	limit := u32(CUSTOM_PASS_SLOTS) if s.stage == .Custom else SLOT_PASS9 - SLOT_PASS0 + 1
	if slot >= limit {return 0, false}
	return CUSTOM_PASS_BINDINGS[slot], true
}

// Records the passes of an extension at a stage.
Stage_Proc :: #type proc(s: ^Stage_Pass, user: rawptr)

// A final, image-only Post may supply a fragment that also runs the preceding
// Post. It must be safe to skip its record in this view. Empty declines.
Post_After_Proc :: #type proc(world: u64, fragment: string, user: rawptr) -> string

// A writer of Media can bound visibility before geometry. The mean loss guides
// detail only. A positive opaque or faint distance must hold for every ray from the eye.
Media_Visibility :: struct {
	loss:   f32, // mean extinction per metre
	reach:  f32, // metres over which the estimate applies
	opaque: f32, // metres to complete extinction, or zero if unknown
	faint:  f32, // metres past which less than a hundredth of the light gets to the eye, or zero if unknown
}
Media_Visibility_Proc :: #type proc(eye: Vec3, user: rawptr) -> Media_Visibility

// A node of the next frame: what an extension records at a stage, and all it
// reads and writes there. Its passes bind those alone (pass_resource) and make
// the textures it writes (pass_texture_shape).
Node_Desc :: struct {
	stage:  Frame_Stage,
	name:   string,       // for its errors: up to NODE_NAME_CAPACITY - 1 bytes are kept
	uses:   []Render_Use, // at most RENDER_USE_CAPACITY (node_uses_valid)
	record: Stage_Proc,
	user:   rawptr,
	visibility: Media_Visibility_Proc,
	post_after: Post_After_Proc,
	box:    Maybe(mm.Aabb), // Blend with Water_Depth: where in the world it draws; nil: anywhere. What the water takes of its background costs a pass only while it may lie behind some
}

@(private)
Frame_Node :: struct {
	stage:     Frame_Stage,
	record:    Stage_Proc,
	user:      rawptr,
	visibility: Media_Visibility_Proc,
	post_after: Post_After_Proc,
	box:       Maybe(mm.Aabb),
	uses:      [RENDER_USE_CAPACITY]Render_Use,
	use_count: u8,
	name:      [NODE_NAME_CAPACITY]u8,
	name_size: u8,
}

FRAME_NODE_CAPACITY :: 32
NODE_NAME_CAPACITY :: 32
// Of the names extensions declare (resource_declare): Extension0 to Extension31.
EXTENSION_RESOURCE_CAPACITY :: 32
NESTED_VIEW_CAPACITY :: abi.NESTED_VIEW_CAPACITY

// A view drawn inside some pixels of another, with its projection and its
// jitter: what the camera of that view would see carried by a transform that
// keeps distances, rigid or a mirror. An extension adds it in the Mask stage
// of the view and draws its mask.
Nested_View :: struct {
	to_world:   Mat4,   // carries the camera of the view to the nested one; places of the world, as every one an extension gives
	previous:   Mat4,   // the same in the previous frame
	clip_plane: Vec4,   // of the world the nested view shows: nothing behind it is drawn
	layers:     u32,    // the instances it draws; 0: every one
	rect:       [4]i32, // the pixels of the view its mask may cover: x, y, width, height. Zero: any
	opening:    Vec4,   // the plane its mask is on, in the world of the view: what is drawn over the view (lines, panels) is in front of its pixels only in front of this. Zero: not known
}

// Asks the next frame to call `record` at a stage: every view for Instances,
// Decal, Mask, Lit, Blend and Post, every effect view for Effect, once for
// Geometry and Simulate. Nodes run in the order they were asked for; asking
// again for one the frame has (its stage, record and user) is asking once.
// False, with the error of the renderer for uses it may not declare, without
// room for another one or without record. A Custom pass goes in a render
// pipeline, and an Inspect one in the View_Inspection of a view.
frame_node :: proc(r: ^Renderer, desc: Node_Desc) -> bool {
	if desc.record == nil || desc.stage == .Custom || desc.stage == .Inspect {return false}
	if !node_uses_valid(r, desc.stage, desc.name, desc.uses) {return false}
	if desc.post_after != nil {
		used: bit_set[Render_Resource]
		for use in desc.uses {used += {use.resource}}
		used -= {.Opaque_Depth}
		if desc.stage != .Post || used != {.Image, .Image_Next} {
			set_error(r, "node %s: only an image Post with optional opaque depth can join another", desc.name)
			return false
		}
	}
	if desc.visibility != nil {
		writes := false
		for use in desc.uses {writes ||= use.resource == .Media && use.access == .Write}
		if desc.stage != .Lit || !writes {
			set_error(r, "node %s: only the Lit writer of Media can bound visibility", desc.name)
			return false
		}
	}
	for &node in r.nodes[:r.node_count] {
		if node.stage != desc.stage || node.record != desc.record || node.user != desc.user {continue}
		if node.box != desc.box {node.box = nil}
		return true
	}
	if r.node_count >= len(r.nodes) {return false}
	node := &r.nodes[r.node_count]
	node^ = {
		stage = desc.stage, record = desc.record, user = desc.user, use_count = u8(len(desc.uses)),
		visibility = desc.visibility, post_after = desc.post_after, box = desc.box,
	}
	copy(node.uses[:], desc.uses)
	node.name_size = u8(copy(node.name[:NODE_NAME_CAPACITY - 1], desc.name))
	r.node_count += 1
	r.node_stages += {desc.stage}
	for use in desc.uses {
		r.node_uses += {use.resource}
		if desc.stage == .Lit && use.access == .Write {r.lit_writes += {use.resource}}
		if desc.stage == .Blend && (use.resource == .Opaque_Depth || use.resource == .Depth) {
			r.blend_reads_opaque = true
		}
	}
	return true
}

// What a node of a stage, or the pass of a mode of inspection, may declare:
// Lit depth writers draw once before glass, and those of Blend write a copy of their pass. Image is available in
// Lit, Blended and Inspect to read or write, and that of Post to read with
// Image_Next to write; Nested_Views to write in Mask; Media and the resources of resource_declare, to write (and read
// back) or read, also as the frame before left them (previous).
node_uses_valid :: proc(r: ^Renderer, stage: Frame_Stage, name: string, uses: []Render_Use) -> bool {
	if len(uses) > RENDER_USE_CAPACITY {
		set_error(r, "node %s of %v: it declares %d uses, at most %d", name, stage, len(uses), RENDER_USE_CAPACITY)
		return false
	}
	for use in uses {
		valid := false
		#partial switch use.resource {
		case .Ray_Scene:
			valid = use.access == .Read && !use.previous && stage != .Geometry
		case .Visibility:
			valid = stage == .Lit && use.access == .Read && !use.previous
		case .Depth:
			valid = !use.previous && (use.access == .Read || stage == .Lit || stage == .Blend)
		case .Normal, .Motion:
			valid = use.access == .Read && !use.previous &&
			        (stage == .Lit || stage == .Blended || stage == .Blend || stage == .Inspect ||
			         stage == .Post || stage == .Simulate && use.resource == .Normal)
		case .Opaque_Depth, .Direct, .Shadow_Atlas:
			valid = use.access == .Read && !use.previous
		case .Water_Depth:
			valid = use.access == .Read && !use.previous && (stage == .Lit || stage == .Blend || stage == .Effect || stage == .Inspect)
		case .Reactive:
			valid = !use.previous && (use.access == .Read && stage == .Post || use.access == .Write && stage == .Lit)
		case .Image:
			valid = !use.previous && (stage == .Lit || stage == .Blended || stage == .Inspect || stage == .Post && use.access == .Read)
		case .Image_Next:
			valid = stage == .Post && use.access == .Write && !use.previous
		case .Nested_Views:
			valid = stage == .Mask && use.access == .Write && !use.previous
		case .Media:
			valid = true
		case:
			valid = resource_declared(r, use.resource)
		}
		if !valid || use.access > max(Render_Access) {
			set_error(r, "node %s of %v: it may not declare %v %s%s", name, stage, use.resource, "written" if use.access == .Write else "read", " of the frame before" if use.previous else "")
			return false
		}
	}
	return true
}

// The resource of the textures extensions keep in each view under a name:
// the same for every extension that declares that name, which a node of one
// writes and a node of another reads. None, with the error of the renderer,
// without room for another name.
resource_declare :: proc(r: ^Renderer, name: string) -> Render_Resource {
	if name == "" {return .None}
	key := base.name_hash(name) | 1
	free := -1
	for held, at in r.resource_names {
		if held == key {return Render_Resource(int(Render_Resource.Extension0) + at)}
		if held == 0 && free < 0 {free = at}
	}
	if free < 0 {
		set_error(r, "resource %s: the renderer has no room for more than %d names", name, EXTENSION_RESOURCE_CAPACITY)
		return .None
	}
	r.resource_names[free] = key
	return Render_Resource(int(Render_Resource.Extension0) + free)
}

@(private)
resource_declared :: proc "contextless" (r: ^Renderer, resource: Render_Resource) -> bool {
	at := int(resource) - int(Render_Resource.Extension0)
	return at >= 0 && at < EXTENSION_RESOURCE_CAPACITY && r.resource_names[at] != 0
}

// Tells the next frame that an eye of its views, in the world as that of
// frame_solid_top, is this many metres under the surface of a body of
// frame_media: the meter of a view drawn from that eye takes the sky as what
// that water, as it is there, lets down to it (sky_card of
// exposure_adapt.comp), so it exposes for what is around it. A view whose eye
// was not given is in the air. Ask for each eye, in each frame it lasts; past
// EYE_MEDIA a frame, or not finite, ignored.
// clear: metres from that eye the bodies take and scatter nothing of what the
// view sees; the light that comes down through them stays. An eye in a dry
// room under the surface gives it with a depth of 0.
EYE_MEDIA :: VIEW_CAPACITY + 1 // the views of the window, and the camera of the frame, which a capture draws
Eye_Medium :: struct {
	eye:          Vec3,
	depth, clear: f32,
}
frame_eye_medium :: proc(r: ^Renderer, eye: Vec3, depth: f32, clear: f32 = 0) {
	medium := Eye_Medium{eye, depth if depth > 0 && depth < 1e30 else 0, clear if clear > 0 && clear < 1e30 else 0}
	if r.eye_medium_count >= EYE_MEDIA || eye - eye != {} || medium.depth + medium.clear == 0 {return}
	r.eye_media[r.eye_medium_count] = medium
	r.eye_medium_count += 1
}

// What frame_eye_medium said of the eye of a camera, from the origin of the
// frame: the nearest within SOLID_TOP_EYE, else the air.
@(private)
eye_medium_at :: proc "contextless" (r: ^Renderer, camera: Vec3) -> (medium: Eye_Medium) {
	nearest := SOLID_TOP_EYE
	for given in r.eye_media[:r.eye_medium_count] {
		gap := linalg.abs(origin_point(given.eye, r.origin) - camera)
		if most := max(gap.x, gap.y, gap.z); most < nearest {nearest, medium = most, given}
	}
	return
}

// The height of the surface of a solid of glass over an eye of the next
// frame, as the extension that shapes it knows it: a sheet whose top is not
// flat, as water on its waves, whose box reaches over the crests. A pass whose
// camera is at that eye takes it to be in that solid while under this height,
// not under the top of its box; the passes of other cameras (another view of a
// split screen, a portal) keep the top of the box. eye and top: in the world,
// not relative to the renderer's origin (the origin may move after the call).
// object and owner: those of its instance (Instance_Desc.object_id,
// copy_owner). Ask in each frame it lasts; past SOLID_TOPS a frame, or not
// finite, ignored.
SOLID_TOPS :: MEDIA_BODIES * EYE_MEDIA
SOLID_TOP_EYE :: f32(0.05) // m: how near a pass's camera is to the eye a top or a medium was given for to take it
// solid_cuts.slang.
Solid_Cuts :: struct {
	count: u32,
	pad:   [3]u32,
	cuts:  [MEDIA_CUTS]Gpu_Media_Place,
}
// Whether a cut holds a point, by the same places (place_holds).
@(private)
place_holds :: proc "contextless" (cut: Gpu_Media_Place, at: Vec3) -> bool {
	p: Vec3
	for row, k in cut.to_box {p[k] = linalg.dot(row.xyz, at) + row.w}
	if max(abs(p.x), abs(p.y), abs(p.z)) > 0.5 || at.y < cut.room.y {return false}
	fill := cut.room.x
	if fill < f32(Media_Shape.Cylinder) {return true}
	// The box is 1 across, and as tall as its proportions say.
	caps := fill >= f32(Media_Shape.Capsule)
	tall := fill - 2 if caps else 1
	return mm.revolution_depth({axis = {0, 1, 0}, radius = 0.5, half = 0.5 * tall - (0.5 if caps else 0), caps = b32(caps)}, {p.x, p.y * tall, p.z}) >= 0
}
Solid_Top :: struct {
	object, owner: u64,
	eye:           Vec3,
	top:           f32,
	cuts:          Solid_Cuts,
}
// openings: the dry bodies cut out of it (Media_Body without ior), at most MEDIA_CUTS.
frame_solid_top :: proc(r: ^Renderer, object, owner: u64, eye: Vec3, top: f32, openings: []Media_Body = nil) {
	if r.solid_top_count >= SOLID_TOPS || top - top != 0 || eye - eye != {} {return}
	cuts: Solid_Cuts
	if len(openings) > len(cuts.cuts) {return}
	for room in openings {
		for row in room.to_box {
			if row - row != {} || row.xyz == {} {return}
		}
		cuts.cuts[cuts.count] = media_place(room, {})
		cuts.count += 1
	}
	r.solid_tops[r.solid_top_count] = {object, owner, eye, top, cuts}
	r.solid_top_count += 1
}

// The bodies of media of the next frame, highest priority first: water under
// its surface, which takes of the light that crosses it, and the dry rooms
// that take it out of where they are (a cabin under the sea, of a higher
// priority than the sea). Every surface, medium and particle the sun lights
// takes what of the sun they let reach it (sun_through.slang), and the rays of
// lamps and probes what they let through on their way (medium_through). The
// pattern says how the surface of one of them gathers and spreads the light of
// the sun under it (its caustics), and the band where the waves of a plane
// displace its surface around the camera: under the band, the still surface.
// The zones say where that water is another (a murky lagoon, a dark cave of
// the same sea): in the order they apply, each changes what the wet bodies it
// lies in take of the light and scatter, by its weight at each point.
// Past MEDIA_BODIES of water, MEDIA_CUTS dry rooms or MEDIA_ZONES, or with places that are not
// finite, ignored; a pattern or a band without its textures or of a body not given, none. Ask in
// each frame they last.
MEDIA_BODIES :: abi.MEDIA_BODIES
MEDIA_CUTS :: abi.MEDIA_CUTS
MEDIA_ZONES :: abi.MEDIA_ZONES
MEDIA_PATTERN_PLANES :: abi.MEDIA_PATTERN_PLANES
// What a body fills of its box.
Media_Shape :: enum u32 {
	Box,      // all of it
	Plane,    // everything under still: the box bounds it only sideways
	Cylinder, // along the y of the box, as wide as it
	Capsule,  // the same, with round ends: a sphere when the box is a cube
}
// What a body fills of its box for the shaders (MEDIA_* of shape_interval.slang): its shape and, of a capsule, 2
// plus the height of the box over its width, by the rows into it. 3: a sphere.
media_fill :: proc "contextless" (to_box: [3]Vec4, shape: Media_Shape) -> f32 {
	if shape != .Capsule {return f32(shape)}
	return 2 + max(linalg.length(to_box[0].xyz) / max(linalg.length(to_box[1].xyz), 1e-20), 1)
}
Media_Body :: struct {
	to_box:        [3]Vec4, // rows: from the world to its box, whose sides are 1
	still:         f32,     // y of its still surface in the world
	shape:         Media_Shape,
	air_floor:     Maybe(f32), // of a dry body: y its air starts at in the world, where water came back into it; nil: all of it is air
	ior:           f32,     // of its top, over 0; 0: a dry body, which takes the bodies of lower priority out of itself
	loss:          Vec3,    // 1/m it takes of each colour of light that crosses it
	diffuse_share: f32,     // of loss, what diffuse light coming down takes (K / c)
	albedo:        Vec3,    // of loss, the share it scatters
	forward:       f32,     // share of scattered light that continues down
	reach:         f32,     // m its waves reach over its still surface
	optics:        Media_Map,
}
// What a water takes and scatters from place to place, seen from above, in place of its own: one
// look at each texture wherever its light is taken, under the zones. A map holds what it reads as:
// 0 to 1 in 8 or 16 bits (finer near 0 when stored as sRGB, whose alpha is linear), any in floats.
Media_Map :: struct {
	loss:    Texture_Handle, // rgb 1/m it takes of each colour, a what the sun pattern is times; 0: as the body
	scatter: Texture_Handle, // rgb 1/m of each colour it scatters, no more than it takes, a what the light of the sun is times; 0: the albedo of the body
	low:     [2]f32,         // m: x and z of the lowest corner in the world, where the first texel of the first row starts
	size:    [2]f32,         // m across x and z; past it, its border goes on. None: no map
}
Media_Zone :: struct {
	volume:        abi.Gpu_Volume, // where it is in the world and how it fades, no outline (engine/volume gpu_volume)
	loss:          Vec3, // 1/m its water takes of each colour
	diffuse_share: f32,  // as Media_Body
	scatter:       Vec3, // 1/m of each colour it scatters
	caustics:      f32,  // as Media_Pattern.strength
	sun_scale:     f32,  // what the light of the sun is times in it
	ambient_scale: f32,  // the same of the light around of the sky, where no probes hold it
}
Media_Pattern :: struct {
	body:       int,               // the body it lies under, in the order frame_media takes them
	planes:     [2]Texture_Handle, // square RGBA16F textures that repeat with the world: planes 0 to 3 in rgba, plane 4 in r
	depths:     [MEDIA_PATTERN_PLANES]f32, // m under the still surface of each plane, deeper each
	side:       f32,               // m of the world across one repeat, anchored at the origin of the world
	strength:   f32,               // what it changes of the sun: by 1 + (pattern - 1) strength
	patches:    f32,               // m of the patches that choose between it and a second reading turned by the angle of a 3-4-5 triangle; 0: one reading
	focus:      [2]Texture_Handle, // what scales it over a square of the world, laid out as planes; 0: nothing
	focus_low:  [2]f64,            // m: x and z of the lowest corner of that square in the world
	focus_side: f32,               // m across it
	shafts_even: bool,             // the media the sun lights take it without the pattern (the shafts of the sun under water)
}
Media_Band :: struct {
	body:    int,            // the plane whose waves it holds, in the order frame_media takes them
	texture: Texture_Handle, // RGBA16F over the square: r the height of the surface over its still height, gb x and z of its normal
	low:     [2]f64,         // m: x and z of the lowest corner of the square in the world
	side:    f32,            // m across it
	reach:   f32,            // m the waves reach over and under the still surface
}
frame_media :: proc(r: ^Renderer, bodies: []Media_Body, pattern: Media_Pattern = {}, band: Media_Band = {}, zones: []Media_Zone = nil) {
	r.media_count, r.media_zone_count = 0, 0
	for z in zones {
		if r.media_zone_count >= MEDIA_ZONES {break}
		finite := z.volume.shape - z.volume.shape == {} && z.loss - z.loss == {} && z.scatter - z.scatter == {}
		for v in ([4]f32{z.diffuse_share, z.caustics, z.sun_scale, z.ambient_scale}) {finite &&= v - v == 0}
		for row in z.volume.to_local {finite &&= row - row == {}}
		if !finite {continue}
		r.media_zones[r.media_zone_count] = z
		r.media_zone_count += 1
	}
	wet, dry := 0, 0
	for b in bodies {
		held, room := &wet, MEDIA_BODIES
		if !(b.ior > 0) {held, room = &dry, MEDIA_CUTS}
		if held^ >= room {continue}
		finite := b.still - b.still == 0 && b.reach - b.reach == 0 && b.albedo - b.albedo == {} && b.optics.low - b.optics.low == {} && b.optics.size - b.optics.size == {} && b.loss - b.loss == {} && b.ior - b.ior == 0 && b.diffuse_share - b.diffuse_share == 0
		finite &&= b.forward >= 0 && b.forward <= 1
		if floor, given := b.air_floor.?; given {finite &&= floor - floor == 0}
		for row in b.to_box {finite &&= row - row == {}}
		if !finite {continue}
		r.media[r.media_count] = b
		r.media_count += 1
		held^ += 1
	}
	r.media_pattern, r.media_band = pattern, band
	if pattern.body < 0 || pattern.body >= r.media_count || !(pattern.side > 0) || pattern.planes[0] == 0 || pattern.planes[1] == 0 {r.media_pattern = {}}
	if band.body < 0 || band.body >= r.media_count || r.media[band.body].shape != .Plane || !(band.side > 0) || band.texture == 0 {r.media_band = {}}
}

// The height the air of a dry body starts at: far under everything while all of it is air.
@(private)
media_floor :: proc "contextless" (b: Media_Body) -> f32 {return b.air_floor.? or_else -1e30}

// Where a body is, relative to an origin; body: 1 + where it goes among the wet ones, 0 for a dry one.
@(private)
media_place :: proc "contextless" (b: Media_Body, origin: Vec3, body: u32 = 0) -> Gpu_Media_Place {
	return place_relative({to_box = b.to_box, room = {media_fill(b.to_box, b.shape), b.still if body != 0 else media_floor(b), f32(body), 0}}, origin)
}

@(private)
place_relative :: proc "contextless" (p: Gpu_Media_Place, origin: Vec3) -> Gpu_Media_Place {
	return {to_box = origin_from_world(p.to_box, origin), room = {p.room.x, origin_point({0, p.room.y, 0}, origin).y, p.room.z, 0}}
}

// The bodies of media of a frame for the constants of its views, relative to the origin.
@(private)
media_frame :: proc(r: ^Renderer) -> (m: Gpu_Media) {
	origin := r.origin
	for b, i in r.media[:r.media_count] {
		if !(b.ior > 0) {
			m.places[i] = media_place(b, origin)
			continue
		}
		body := &m.bodies[m.counts.x]
		m.counts.x += 1
		m.places[i] = media_place(b, origin, m.counts.x)
		body^ = {
			surface = {m.places[i].room.y, max(b.reach, 0), mm.fresnel_diffuse_transmittance(b.ior), b.ior},
			loss    = {b.loss.x, b.loss.y, b.loss.z, b.diffuse_share},
			albedo  = {b.albedo.x, b.albedo.y, b.albedo.z, b.forward},
			maps    = {abi.MEDIA_MAP_NONE, abi.MEDIA_MAP_NONE, 0, 0},
		}
		if o := b.optics; o.size.x > 0 && o.size.y > 0 {
			for texture, k in ([2]Texture_Handle{o.loss, o.scatter}) {
				if texture_size(r, texture).x == 0 {continue}
				body.maps[k], m.band_texture.z = texture_index(r, texture), 1
				if r.textures.residency.recording {texture_demand(r, texture)}
			}
			body.map_place = {f32(f64(o.low.x) - f64(origin.x)), f32(f64(o.low.y) - f64(origin.z)), 1 / o.size.x, 1 / o.size.y}
		}
	}
	m.band_texture.w = u32(r.media_count)
	for z, i in r.media_zones[:r.media_zone_count] {
		m.zones[i] = {
			volume  = z.volume,
			loss    = {z.loss.x, z.loss.y, z.loss.z, z.diffuse_share},
			scatter = {z.scatter.x, z.scatter.y, z.scatter.z, z.caustics},
			light   = {z.sun_scale, z.ambient_scale, 0, 0},
		}
		m.zones[i].volume.to_local = origin_from_world(z.volume.to_local, origin)
	}
	// Until a view says which its rays can meet (media_zones_seen), all.
	m.band_texture.y = (1 << u32(r.media_zone_count) - 1) * 0x10001
	if p := r.media_pattern; p.planes[0] != 0 {
		texels := f32(texture_size(r, p.planes[0]).x)
		if texels > 0 && texture_size(r, p.planes[1]).x > 0 {
			// The texel of the origin where the world repeats the texture, in f64.
			x, z := f64(origin.x) / f64(p.side), f64(origin.z) / f64(p.side)
			m.pattern_map = {texels / p.side, f32(x - math.floor(x)) * texels, f32(z - math.floor(z)) * texels, p.strength}
			// Of the second reading, the texel of the origin where the turned grid repeats (5 repeats), and the
			// origin in turns of the patches.
			if p.patches > 0 {
				tx, tz := x / 5, z / 5
				px, pz := f64(origin.x) / f64(p.patches), f64(origin.z) / f64(p.patches)
				m.pattern_varied = {f32(tx - math.floor(tx)) * 5 * texels, f32(tz - math.floor(tz)) * 5 * texels, f32(px - math.floor(px)), f32(pz - math.floor(pz))}
			}
			m.pattern_depths = {p.depths[0], p.depths[1], p.depths[2], p.depths[3]}
			m.pattern_more = {p.depths[4], max(p.patches, 0), texels, 0}
			m.pattern_textures.xy = {texture_index(r, p.planes[0]), texture_index(r, p.planes[1])}
			if p.focus_side > 0 && texture_size(r, p.focus[0]).x > 0 && texture_size(r, p.focus[1]).x > 0 {
				m.pattern_textures.zw = {texture_index(r, p.focus[0]), texture_index(r, p.focus[1])}
				m.pattern_local = {f32(p.focus_low.x - f64(origin.x)), f32(p.focus_low.y - f64(origin.z)), p.focus_side, 0}
			}
			m.counts.y = u32(m.places[p.body].room.z)
			if p.shafts_even {m.counts.w |= abi.MEDIA_SHAFTS_EVEN}
		}
	}
	if b := r.media_band; texture_size(r, b.texture).x > 0 {
		m.band = {f32(b.low.x - f64(origin.x)), f32(b.low.y - f64(origin.z)), b.side, max(b.reach, 0)}
		m.band_texture.x = texture_index(r, b.texture)
		m.counts.z = u32(m.places[b.body].room.z)
	}
	return
}

#assert(MEDIA_ZONES <= 16) // of a half of Gpu_Media.band_texture.y

// Whether no zone the view can meet nor map changes a water of the frame: MIRAI_MEDIA_EVEN of its passes.
@(private)
media_even :: proc "contextless" (m: ^Gpu_Media) -> bool {return m.band_texture.y >> 16 == 0 && m.band_texture.z == 0}

// The optical depth past which a water lets under a thousandth of the light through.
@(private = "file")
MEDIA_DARK :: f32(7)
// m a zone is kept past where the view stops meeting it, for the waves that bend its ways.
@(private)
MEDIA_ZONE_SPARE :: f32(20)

// The box of a volume, from the place its rows are from; without end for a plane and the whole world.
@(private = "file")
media_zone_box :: proc "contextless" (v: abi.Gpu_Volume) -> (box: mm.Aabb, ends: bool) {
	if v.shape.xyz == {} {return}
	center, half: Vec3
	for row, j in v.to_local { // turned and moved, not scaled: its transpose goes back
		center -= row.xyz * row.w
		half += linalg.abs(row.xyz) * v.shape[j]
	}
	return {center - half, center + half}, true
}

// The zones of the frame the shading of a view can meet, a bit each. The probes and the fog keep
// them all, so what they hold over frames stays as the camera turns. A zone counts in three places:
// in itself; under it along the bent light of the sun, as far as the water leaves any or the scene
// goes; and over it, up to its image in the surface, where a ray the surface bends or turns back
// into it leaves the frustum. Under the water it also has to be nearer than the water hides.
@(private)
media_zones_seen :: proc(r: ^Renderer, f: ^Gpu_Frame, eye: Eye_Medium) {
	m := &f.media
	all := m.band_texture.y & 0xffff
	// The nested views share the constants of their shaders with the view.
	if all == 0 || nested_requested(r) {return}
	least :: proc "contextless" (v: Vec3) -> f32 {return min(v.x, v.y, v.z)}
	top, loss, ior := -max(f32), max(f32), max(f32)
	for b in m.bodies[:m.counts.x] {
		top, ior = max(top, b.surface.x + b.surface.y), min(ior, b.surface.w)
		loss = min(loss, least(b.loss.xyz) if b.maps.x == abi.MEDIA_MAP_NONE else 0)
	}
	for z in m.zones[:r.media_zone_count] {
		if z.volume.kind.y == 0 {loss = min(loss, least(z.loss.xyz))}
	}
	reach := MEDIA_DARK / max(loss, 1e-6)
	sun := f.sun_direction.xyz
	bent := Vec3{sun.x, 0, sun.z} / ior
	bent.y = math.sqrt(max(1 - linalg.dot(bent, bent), 0.04))
	seen: u32
	for z, i in m.zones[:r.media_zone_count] {
		box, ends := media_zone_box(z.volume)
		if ends && m.counts.x != 0 {
			low, high := box.min, box.max
			if sun.y > 0 {
				under := bent * min(reach, max(high.y - f.scene_box[0].y, 0) / bent.y)
				box.min, box.max = linalg.min(low, low - under), linalg.max(high, high - under)
			}
			box.max.y = max(box.max.y, 2 * top - low.y)
			box.min, box.max = box.min - MEDIA_ZONE_SPARE, box.max + MEDIA_ZONE_SPARE
			away := linalg.length(linalg.max(linalg.max(box.min - f.camera_position.xyz, f.camera_position.xyz - box.max), Vec3{}))
			if !mm.frustum_overlaps_aabb(transmute(mm.Frustum)f.frustum, box) || eye.depth > 0 && away > eye.clear + reach {continue}
		}
		seen |= 1 << u32(i)
	}
	m.band_texture.y = all | seen << 16
}

// The lights an extension writes on the GPU, at most DYNAMIC_LIGHTS_MAX of a
// frame: they cast no shadows and light what the lights without shadows light
// (lists of opaque tiles and of blended cells, glass, media, the probes and
// lit particles), with no tree and nothing on the CPU. They live in the tail
// of the buffer of the lights (frame.dynamic_lights): a header, whose first
// word says how many there are, then the lights, which a pass of the Simulate
// stage copies there from a buffer of its own (pass_dynamic_lights_copy), each
// a Gpu_Light in render units. After the Simulate stage a pass lists them in
// a grid of the world after them (dynamic_lights_grid), which every point reads
// for those that may reach it; the grid of the frame before stays for what changed.
// Passes before the copy of a frame see those of the frame before, while it
// copied them in the same world and the origin did not move; else none.
@(private)
Dynamic_Lights :: struct {
	asked:     u32,  // of frame_dynamic_lights, for this frame alone
	lingering: bool, // the frame before asked: this one lists none, for what they lit to change
	copied:    u64,  // the frame of the last copy + 1; 0: none, or the tail was made again
	origin:    Vec3, // of the renderer at that copy
	world:     u64,
}

// Tells the next frame that an extension writes up to `capacity` lights on
// the GPU (clamped to DYNAMIC_LIGHTS_MAX); 0, as a frame that does not ask,
// gives none, at no cost after the frame that follows one that asked. Reserving
// more is a load transaction: the tail grows and stays. Ask in each frame that has them.
frame_dynamic_lights :: proc(r: ^Renderer, capacity: u32) {
	r.dynamic_lights.asked = max(r.dynamic_lights.asked, min(capacity, abi.DYNAMIC_LIGHTS_MAX))
}

// Whether the frame has the lights extensions write: it asked, or the one before did.
@(private)
dynamic_lights_active :: proc "contextless" (r: ^Renderer) -> bool {
	return r.dynamic_lights.asked > 0 || r.dynamic_lights.lingering
}

// The frame.dynamic_lights of a view: none while the frame has none.
@(private)
dynamic_lights_of :: proc(r: ^Renderer) -> [4]u32 {
	s := &r.scene
	if !dynamic_lights_active(r) || s.dynamic_light_capacity <= 0 || !s.dynamic_grid {return {}}
	count := min(int(r.dynamic_lights.asked), s.dynamic_light_capacity)
	return {u32(s.light_capacity), u32(count), u32(s.light_capacity + 1), u32(s.light_capacity + 1 + s.dynamic_light_capacity)}
}

// In Simulate, after the dispatches that wrote them, copies the header and
// `capacity` lights from a buffer of the world at offset (bytes) into the tail
// of the buffer of the lights: the views after it light with them. False in
// another stage, when the frame did not ask for lights, for a buffer the world
// does not hold with that size, or when they do not fit in it.
pass_dynamic_lights_copy :: proc(s: ^Stage_Pass, desc: Extension_Buffer_Desc, offset: u64, capacity: u32) -> bool {
	r := s.pass.r
	scene := &r.scene
	count := min(capacity, r.dynamic_lights.asked, u32(scene.dynamic_light_capacity))
	if s.stage != .Simulate || count == 0 || scene.light_buffer == 0 {return false}
	bytes := u64(1 + count) * size_of(Gpu_Light)
	if offset % 4 != 0 || offset + bytes > desc.size {return false}
	entry := extension_buffer_find(r, s.world, desc)
	if entry == nil {return false}
	rhi.cmd_copy_buffer(s.pass.cmd, entry.buffer, offset, scene.light_buffer, u64(scene.light_capacity) * size_of(Gpu_Light), bytes)
	r.dynamic_lights.copied, r.dynamic_lights.origin, r.dynamic_lights.world = r.frame + 1, r.origin, s.world
	return true
}

// The header of the lights extensions write says none from the start of a
// frame, unless the frame before copied them in this world and origin. Empties
// their grid the first time in a buffer.
@(private)
dynamic_lights_settle :: proc(r: ^Renderer, cmd: ^rhi.Command_List) {
	s, d := &r.scene, &r.dynamic_lights
	if !dynamic_lights_active(r) || s.dynamic_light_capacity == 0 || s.light_buffer == 0 {return}
	if !s.dynamic_grid {
		rhi.cmd_fill_buffer(cmd, s.light_buffer, u64(s.light_capacity + 1 + s.dynamic_light_capacity) * size_of(Gpu_Light), abi.DYNAMIC_LIGHT_GRID_LIGHTS * size_of(Gpu_Light), 0)
		s.dynamic_grid = true
	}
	if d.copied == r.frame && d.origin == r.origin && d.world == r.world_key {return}
	rhi.cmd_fill_buffer(cmd, s.light_buffer, u64(s.light_capacity) * size_of(Gpu_Light), size_of(Gpu_Light), 0)
	d.copied = 0
}

// After the Simulate stage of the first view, lists the lights extensions
// wrote in a grid over that of the frame before last, which it makes that of
// this frame: the one it was stays that of the frame before (dynamic_lights.comp).
@(private)
dynamic_lights_grid :: proc(p: ^Pass) {
	r, cmd, s := p.r, p.cmd, &p.r.scene
	if p.frame.dynamic_lights.x == 0 || !s.dynamic_grid {return}
	rhi.cmd_timestamp(cmd, "dynamic lights")
	rhi.cmd_bind_pipeline(cmd, r.pipelines[.Dynamic_Lights])
	rhi.cmd_bind_buffer(cmd, SLOT_PASS0, s.light_buffer)
	rhi.cmd_dispatch(cmd, 1, 1, 1)
}

// A technique of anti-aliasing an extension resolves, by a pipeline whose
// pass stands in place of the Resolve stage: a choice of the graphics settings.
Antialiasing_Desc :: struct {
	name:  [ANTIALIASING_NAME_BYTES]u8, // what the graphics settings keep
	label: [ANTIALIASING_NAME_BYTES]u8, // what a menu shows
}
ANTIALIASING_CAPACITY :: 8
ANTIALIASING_NAME_BYTES :: 24
// The names of the techniques of the renderer, which no extension offers.
ANTIALIASING_OFF :: "off"
ANTIALIASING_TAA :: "taa"

// Offers a technique for the next frame; an extension offers it in every
// frame it can resolve it. False without room, with a name or a label of
// ANTIALIASING_NAME_BYTES or more, one of the renderer or one offered already.
antialiasing_offer :: proc(r: ^Renderer, name, label: string) -> bool {
	if r.antialiasing_count >= len(r.antialiasing) || name == "" || len(name) >= ANTIALIASING_NAME_BYTES || len(label) >= ANTIALIASING_NAME_BYTES {return false}
	if name == ANTIALIASING_OFF || name == ANTIALIASING_TAA {return false}
	for &offered in r.antialiasing[:r.antialiasing_count] {
		if base.text_get(offered.name[:]) == name {return false}
	}
	d := &r.antialiasing[r.antialiasing_count]
	d^ = {}
	base.text_set(d.name[:], name)
	base.text_set(d.label[:], label if label != "" else name)
	r.antialiasing_count += 1
	return true
}

// The techniques extensions offered for the last frame, besides Off and TAA.
renderer_antialiasing :: proc(r: ^Renderer) -> []Antialiasing_Desc {
	return r.antialiasing_offered[:r.antialiasing_offered_count]
}

@(private)
stage_pass :: proc(p: ^Pass, stage: Frame_Stage) -> (s: Stage_Pass) {
	s = {stage = stage, pass = p, world = p.r.world_key, origin = p.r.origin, frame = p.r.frame, time = p.r.time, glass = p.glass}
	if p.view != nil {
		s.width, s.height, s.eye, s.view_projection, s.camera = p.t.width, p.t.height, p.frame.eye, p.unjittered, p.camera
		stage_pass_targets(&s, p)
		s.output_width, s.output_height, s.delta_time = p.t.resolved_width, p.t.resolved_height, p.r.delta_time
		s.view_index = p.index
		s.light_scale = p.r.scene.light_scale if p.r.scene.light_scale > 0 else 1
		s.jitter, s.previous_jitter, s.jitter_phases = p.jitter, p.view.prev_jitter, p.jitter_phases
		if p.view.has_previous && p.view.resources_frames > 0 {
			s.history, s.history_frames = true, p.view.resources_frames
		} else {
			s.previous_width, s.previous_height, s.previous_jitter = s.width, s.height, {}
		}
		if p.frame.sun_direction.w > 0 && p.frame.sun_color.xyz != {} {s.sun_direction = p.frame.sun_direction.xyz}
	}
	return
}

// The sizes of the targets of the view of a pass, and those the frame before drew of them.
@(private)
stage_pass_targets :: proc(s: ^Stage_Pass, p: ^Pass) {
	t := p.t
	s.target_width, s.target_height = t.full_width, t.full_height
	s.previous_width, s.previous_height = t.width, t.height
	if p.view.has_previous {s.previous_width, s.previous_height = u32(p.view.prev_resolution.x), u32(p.view.prev_resolution.y)}
	s.target_scale_min = view_scale_min(p.r, p.view)
}

// Whether an extension asked for a node of the stage in this frame.
@(private)
stage_asked :: proc(r: ^Renderer, stage: Frame_Stage) -> bool {
	return stage in r.node_stages
}

// Wind and world textures use Mask for per-view data without adding eyes.
@(private)
nested_requested :: proc "contextless" (r: ^Renderer) -> bool {
	return r.frame_layout.nested && .Nested_Views in r.node_uses
}

@(private)
stage_reads :: proc(r: ^Renderer, stage: Frame_Stage, resource: Render_Resource) -> bool {
	for &node in r.nodes[:r.node_count] {
		if node.stage != stage {continue}
		for use in node.uses[:node.use_count] {
			if use.resource == resource && use.access == .Read {return true}
		}
	}
	return false
}

@(private)
node_writes :: proc(node: ^Frame_Node, resource: Render_Resource) -> bool {
	for use in node.uses[:node.use_count] {
		if use.resource == resource && use.access == .Write {return true}
	}
	return false
}

@(private)
stage_run :: proc(p: ^Pass, stage: Frame_Stage, opaque := false) {
	s := stage_pass(p, stage)
	ran := false
	if stage == .Lit && stage_asked(p.r, stage) {
		light_grid_record(p.r, p.cmd)
		rhi.cmd_bind_texture(p.cmd, SLOT_LIGHT_LISTS, light_grid_lists(p.r))
	}
	for &node, i in p.r.nodes[:p.r.node_count] {
		if node.stage != stage {continue}
		if stage == .Lit && node_writes(&node, .Depth) != opaque {continue}
		// Inside a nested view, only what opens more of them.
		if p.nested_camera != 0 && !node_writes(&node, .Nested_Views) {continue}
		s.node_index = i
		s.uses, s.name = node.uses[:node.use_count], string(node.name[:node.name_size])
		// What a node binds, pass_resource checks.
		logged := p.cmd.access_log
		rhi.cmd_access_log(p.cmd, nil)
		node.record(&s, node.user)
		rhi.cmd_access_log(p.cmd, logged)
		ran = true
		if stage == .Post && p.post_finish != 0 {break}
	}
	// The passes of an extension bind what they need over the tables of the scene.
	if ran && p.view != nil {bind_scene_table(p)}
}

// The pass of the mode of inspection an extension shows in this view.
@(private)
stage_inspect :: proc(p: ^Pass) {
	rhi.cmd_timestamp(p.cmd, "inspection")
	s := stage_pass(p, .Inspect)
	s.uses, s.name = p.inspection.uses[:clamp(p.inspection.use_count, 0, RENDER_USE_CAPACITY)], "inspection"
	logged := p.cmd.access_log
	rhi.cmd_access_log(p.cmd, nil)
	p.inspection.record(&s, p.inspection.user)
	rhi.cmd_access_log(p.cmd, logged)
	bind_scene_table(p)
}

// Binds a resource the node or the pass of a pipeline declared (Stage_Pass.uses)
// at a slot of its stage (SLOT_PASS0 + slot; of a Custom pass, of
// CUSTOM_PASS_SLOTS): a texture, or a buffer of a pipeline; of a texture with
// mips, one of them to write, or all of them to read (-1). One it did not
// declare so is an error of the renderer. Of a node:
// - Image in Lit: the lit image of the opaque scene in render units, before
//   exposure, which glass, the Blend stage and the temporal resolve take next;
//   in front of glass (Glass_Side), that image with the lit glass over it. In
//   Blended, that image with all that is blended over it, as the temporal
//   resolve takes it, at the size of the targets of the view. In Inspect, that image or the one of View_Inspection.mode, in linear values
//   shown clamped to [0, 1], without exposure or display transform. In Post,
//   the image so far, to read: at first the resolved image, in render units
//   before exposure, which the temporal resolve keeps as its history.
// - Image_Next in Post: the next image (rgba16f, output_width by
//   output_height) to write, every pixel of it, which is the Image from then
//   on: for the passes after it, the PostProcess stack and the tonemap. Bind
//   the Image it reads before it. False without room for it.
// - Post reads what the Output stage does (stage_contract): Opaque_Depth,
//   Motion, Normal and Reactive, at the size of the targets of the view.
// - Direct in Lit holds the reflected direct light in rgb and visibility of
//   the sun on the front face in alpha. Depth (reversed: 1 nearest, 0 where
//   nothing is) is what the Decal stage reads before surface evaluation.
// - Media and those of resource_declare: the texture of the view that a node
//   made this frame (pass_texture_shape); false, binding nothing, while none did.
//   With previous, the copy of a texture with history the frame before wrote.
pass_resource :: proc(s: ^Stage_Pass, slot: u32, resource: Render_Resource, previous := false, mip: i32 = -1) -> (success: bool) {
	defer if !success && s.stage == .Custom {s.failed = true}
	binding, ok := pass_slot(s, slot)
	if !ok {return false}
	p := s.pass
	access, used := pass_use(s, resource, previous)
	if !used {return false}
	if s.stage == .Custom {
		texture, buffer := pass_resource_of(p, resource, previous)
		if texture != 0 {
			rhi.cmd_bind_texture(p.cmd, binding, texture, mip)
			s.output_bound ||= access == .Write && (resource == .Taa || resource == .Generated)
			return true
		}
		if buffer != 0 {rhi.cmd_bind_buffer(p.cmd, binding, buffer); return true}
		return false
	}
	if p.view == nil {return false}
	t, dummy := p.t, p.r.dummy_texture
	texture: rhi.Texture
	#partial switch resource {
	case .Visibility:
		// Nested pixels refer to other lists. Check signed opaque depth before indexing.
		next, fits := pass_slot(s, slot + 1)
		if !fits || mip >= 0 || t.visibility == 0 || p.r.scene.visible_buffer == 0 {return false}
		rhi.cmd_bind_buffer(p.cmd, binding, p.r.scene.visible_buffer)
		rhi.cmd_bind_texture(p.cmd, next, t.visibility)
		return true
	case .Depth:        texture = t.opaque_depth if s.stage == .Effect else t.depth
	case .Normal:       texture = t.normal
	case .Motion:       texture = t.motion
	case .Opaque_Depth: texture = t.opaque_depth
	case .Direct:       texture = t.direct
	case .Water_Depth:
		texture = p.layer_near if s.glass != .All && p.layer_near != 0 else dummy
		if s.stage == .Blend || s.stage == .Effect {
			// The other end of the interval, and where the fog in front of the layers starts.
			rhi.cmd_bind_texture(p.cmd, SLOT_GLASS_DEPTH, p.layer_limit if s.glass == .Behind && p.layer_limit != 0 else texture)
		}
	case .Reactive:
		if s.stage == .Lit {
			if t.reactive == 0 {return false}
			if !p.blended {clear_textures(p.cmd, t.reactive)}
			p.blended = true
		}
		texture = t.reactive if t.reactive != 0 else dummy
	case .Shadow_Atlas: texture = t.shadow_atlas.depth if p.frame.sun_maps.x != 0 else dummy
	case .Image:
		if s.stage == .Post {texture = p.shown} else if s.stage == .Lit || s.stage == .Blended || s.stage == .Inspect {texture = t.display}
	case .Image_Next:
		if s.stage != .Post {return false}
		texture = postprocess_next(p.t, p.shown, false)
		if texture == 0 {return false}
		p.shown = texture
	case:
		mips: u32
		texture, mips = extension_texture_held(p, resource, previous)
		if mip >= i32(mips) {return false}
	}
	if texture == 0 {return false}
	rhi.cmd_bind_texture(p.cmd, binding, texture, mip)
	return true
}

// How the node or the pass declared a resource.
@(private)
pass_use :: proc(s: ^Stage_Pass, resource: Render_Resource, previous: bool, write := false) -> (Render_Access, bool) {
	for use in s.uses {
		if use.resource == resource && use.previous == previous && (!write || use.access == .Write) {return use.access, true}
	}
	// Callers can decline an unavailable texture. A missing declaration is a contract error.
	if p := s.pass; p != nil {
		p.invalid_access = true
		if p.r != nil {
			set_error(p.r, "%s %s %v%s, which it does not declare", s.name, "writes" if write else "binds", resource, " of the frame before" if previous else "")
		}
	}
	return .Read, false
}

// Scaling and HDR readers need an intermediate image. Only a compatible
// final pair may skip the image between them.
@(private)
post_finish_fragment :: proc(s: ^Stage_Pass, fragment: string) -> string {
	if fragment == "" || s == nil || s.stage != .Post || s.pass == nil {return ""}
	p := s.pass
	if p.r == nil || p.t == nil || s.node_index < 0 || s.node_index >= p.r.node_count {return ""}
	if p.post_finish != 0 || p.wide != .None || view_inspected(p.inspection) || p.inspection.postprocess.limited {return ""}
	t := p.t
	if t.resolved_width != t.output_width || t.resolved_height != t.output_height {return ""}
	// Without a resolve or an earlier Post, Image may still be the render-sized display.
	if p.shown == t.display && (t.full_width != t.resolved_width || t.full_height != t.resolved_height) {return ""}
	if postprocess_active(p, false) {return ""}
	next: ^Frame_Node
	for &node in p.r.nodes[s.node_index + 1:p.r.node_count] {
		if node.stage != .Post {continue}
		if next != nil || node.post_after == nil {return ""}
		next = &node
	}
	if next != nil {return next.post_after(s.world, fragment, next.user)}
	return fragment
}

// Before binding Image_Next, offer a fragment that runs this Post and then
// tonemap.slang. Image is SLOT_PASS0, opaque depth SLOT_PASS2 and an optional
// extension texture SLOT_PASS4. On success, return from the node. Otherwise
// dispatch the same pixel function normally.
pass_post_finish :: proc(
	s: ^Stage_Pass, fragment: string, source := Render_Resource.None, values := [2]Vec4{},
) -> bool {
	shader := post_finish_fragment(s, fragment)
	if shader == "" {return false}
	for resource in ([2]Render_Resource{.Image, .Image_Next}) {
		if _, ok := pass_use(s, resource, false, resource == .Image_Next); !ok {return false}
	}
	if source != .None {
		if !resource_declared(s.pass.r, source) {return false}
		if _, ok := pass_use(s, source, false); !ok {return false}
		texture, _ := extension_texture_held(s.pass, source, false)
		if texture == 0 {return false}
	}
	pipe := pass_stage_pipeline(s, {stage = .Post, shader = shader, fragment = shader, name = shader})
	if pipe == 0 {return false}
	s.pass.post_finish, s.pass.post_source, s.pass.post_values = pipe, source, values
	return true
}

// A pipeline of an extension for the passes of a stage, from the stages
// <shader>.vert and <shader>.frag of the shaders in use, or <shader>.comp for
// Geometry, Instances, Simulate, Lit, Post, Custom and Inspect. Without a <shader>.vert
// its vertices are those of one triangle over the view, drawn with three
// vertices. One of Mask draws in pass_mask_begin; one of Decal blends into the
// decal targets it names (pass_decal_targets), in their order, in
// pass_decal_begin; one of Blend into the lit image with blend and into the
// coverage TAA reads, adding, in pass_blend_begin, or with distortion into
// the distortion target in pass_distortion_begin.
// A compute stage that traces rays declares the variant hw (//! variant) and its node reads .Ray_Scene.
// The renderer binds the corresponding ray structures with the scene.
// A graphics stage whose source marks it `//! per surface program` draws the
// materials of a Surface program with the fragment stage of that program:
// program names it (pass_material_program), 0 for those without one.
Stage_Pipeline_Desc :: struct {
	stage:   Frame_Stage,
	shader:  string,
	targets: Decal_Targets, // Decal: those of the view it draws into
	blend:   rhi.Blend_Mode,
	cull:    rhi.Cull_Mode, // of a graphics stage: the faces it leaves out; None draws both, as billboards need
	name:    string,
	fragment:string, // <fragment>.frag instead of <shader>.frag. In Post, the fullscreen fragment of pass_post_finish.
	program: u32, // of a graphics stage: the Surface program of the materials its draws show
	distortion: bool, // of Blend: it adds into the distortion target in pass_distortion_begin (rgba16f) with blend Additive, not into the lit image
	depth:      bool, // of Blend: it writes depth, so what its pass draws covers what the pass draws behind it, in any order; its node declares .Depth to write
}

STAGE_PIPELINE_BUCKETS :: 2048
STAGE_PIPELINE_CAPACITY :: STAGE_PIPELINE_BUCKETS + STAGE_PIPELINE_BUCKETS / 64

@(private)
Stage_Pipeline :: struct {
	key:      u64,
	pipeline: rhi.Pipeline, // 0: the shaders in use have no such stages, or that of a program is not made yet
	asked:    bool,
	program:  u32, // the Surface program whose fragment stage it draws with (pipeline_thread.odin)
	code:     ^rhi.Shader_Code, // and that stage
}

// The trailing rows track probes through slots cleared by a program reload.
@(private)
stage_pipeline_entry :: proc(r: ^Renderer, key: u64) -> (entry: ^Stage_Pipeline, found: bool) {
	home := int(base.hash_u64(key) & (STAGE_PIPELINE_BUCKETS - 1))
	free := -1
	for probe in 0..<STAGE_PIPELINE_BUCKETS {
		at := (home + probe) & (STAGE_PIPELINE_BUCKETS - 1)
		row := &r.stage_pipelines[at]
		if row.asked {
			if row.key == key {return row, true}
			continue
		}
		if free < 0 {free = at}
		marked := &r.stage_pipelines[STAGE_PIPELINE_BUCKETS + at / 64].key
		if marked^ & (u64(1) << u32(at % 64)) == 0 {break}
	}
	if free < 0 {return nil, false}
	r.stage_pipelines[STAGE_PIPELINE_BUCKETS + free / 64].key |= u64(1) << u32(free % 64)
	row := &r.stage_pipelines[free]
	row.key, row.asked = key, true
	return row, false
}

// Makes the pipeline of a stage of an extension into its row: where it is
// asked for, which waits for the driver, or with pipelines_async by the
// threads, the passes that ask for it going without it until it is in place.
// One the device refuses where it is asked for says so in r.error; the row
// goes when no job is free, and the next frame asks again.
@(private)
stage_pipeline_make :: proc(r: ^Renderer, row: ^Stage_Pipeline, shader: string, graphics: rhi.Graphics_Pipeline_Desc = {}, compute: rhi.Compute_Pipeline_Desc = {}, early := false) {
	if !pipeline_make(r, &row.pipeline, graphics, compute, early = early, asker = .Ahead if early else .Frame) {
		row^ = {}
		return
	}
	if row.pipeline == 0 && !pipeline_asked(r, &row.pipeline) {set_error(r, "stage pipeline %s: %s", shader, rhi.device_error(r.device))}
}

// The pipeline of a row asked for before: while the threads make it the
// extension goes without it, or with `plain` for one of a program, which
// counts in renderer_pipelines_pending for each frame that asks.
@(private)
stage_pipeline_found :: proc(r: ^Renderer, row: ^Stage_Pipeline, plain: rhi.Pipeline) -> rhi.Pipeline {
	if row.pipeline != 0 {return row.pipeline}
	pipeline_asked(r, &row.pipeline, needed = true)
	return plain
}

@(private)
stage_compute_code :: proc(r: ^Renderer, name: string) -> ^rhi.Shader_Code {
	buf: [192]u8
	if r.hardware_rt {
		if code := extension_shader(r, fmt.bprintf(buf[:], "%s_hw.comp", name)); code != nil {return code}
	}
	return extension_shader(r, fmt.bprintf(buf[:], "%s.comp", name))
}

// A scene roughness read can survive compilation even when the shader never
// loads the normal itself. Both are provided by the Normal declaration.
stage_compute_reads_normal :: proc(r: ^Renderer, name: string, slot: u32) -> bool {
	if r == nil || slot > SLOT_PASS9 - SLOT_PASS0 {return false}
	if code := stage_compute_code(r, name); code != nil {
		for b in code.bindings {
			if b.kind != .Texture_Table && b.slot == CUSTOM_PASS_BINDINGS[slot] {return true}
		}
	}
	return false
}

// The pipeline of a description. The renderer makes it the first time it is
// asked for and keeps it until the shaders change, so an extension asks for it
// in every frame it draws and owns nothing. 0 while the shaders in use do not
// have its stages, or without room for another one. With a program, that of
// the description without it until the one of the program is made
// (pipeline_thread.odin): the materials of the program are drawn as their rows.
// Both are asked for at once, so the driver has them together.
stage_pipeline :: proc(r: ^Renderer, desc: Stage_Pipeline_Desc) -> rhi.Pipeline {return stage_pipeline_of(r, desc)}

// The same; early: asked for ahead of the frames (pipeline_make), as
// renderer_init asks for the keys of a list (pipeline_keys.odin).
@(private)
stage_pipeline_of :: proc(r: ^Renderer, desc: Stage_Pipeline_Desc, early := false, opaque: ^Pass = nil) -> rhi.Pipeline {
	// A Lit key with a fragment identifies a forward draw and its attachments.
	// Recover the same cache slot a live pass requests without formatting on a hit.
	suffix := [4]string{"", "_motion", "_normal", "_motion_normal"}
	variant := -1
	if opaque != nil {
		variant = int(opaque.motion) + 2 * int(opaque.export_normal)
	} else if early && desc.stage == .Lit && desc.fragment != "" {
		if !strings.has_prefix(desc.fragment, desc.shader) {return 0}
		for ending, i in suffix {
			if desc.fragment[len(desc.shader):] == ending {variant = i; break}
		}
		if variant < 0 {return 0}
	}
	finish := desc.stage == .Post && desc.fragment != ""
	compute := variant < 0 && !finish && desc.stage != .Mask && desc.stage != .Blend &&
	           desc.stage != .Effect && desc.stage != .Decal
	hardware := compute && r.hardware_rt
	program := desc.program if !compute && desc.program != GPU_NONE else 0
	plain: rhi.Pipeline
	if program != 0 {
		without := desc
		without.program = 0
		plain = stage_pipeline_of(r, without, early, opaque)
	}
	desc := desc
	if variant >= 0 {desc.fragment = ""}
	key := base.name_hash(desc.shader) ~ base.name_hash(desc.fragment) * 31 ~ (u64(desc.stage) + 1) << 56 ~ u64(transmute(u8)desc.targets) << 48 ~ u64(desc.blend) << 40 ~ u64(hardware) << 39 ~ u64(desc.depth && desc.stage == .Blend) << 38 ~ u64(compute) << 37 ~ u64(desc.distortion && desc.stage == .Blend) << 36 ~ u64(program) * 0x9E3779B97F4A7C15
	if !compute {key ~= u64(desc.cull) << 32}
	if variant >= 0 {key ~= u64(variant) << 34}
	free, found := stage_pipeline_entry(r, key)
	if found {return stage_pipeline_found(r, free, plain)}
	if free == nil {set_error(r, "no room for the pipeline of the stage %s", desc.shader); return plain}
	variant_name: [192]u8
	if variant >= 0 {
		desc.fragment = fmt.bprintf(variant_name[:], "%s%s", desc.shader, suffix[variant])
	}
	extension_key_keep(r, free, desc)
	names: [2][192]u8
	switch {
	case compute:
		if code := stage_compute_code(r, desc.shader); code != nil {
			stage_pipeline_make(r, free, desc.shader, compute = {shader = code, name = desc.name}, early = early)
		} else {stage_missing(r, fmt.bprintf(names[0][:], "%s.comp", desc.shader), early)}
	case:
		vertex := extension_shader(r, fmt.bprintf(names[0][:], "%s.vert", desc.shader))
		fragment_name := fmt.bprintf(names[1][:], "%s.frag", desc.fragment if desc.fragment != "" else desc.shader)
		if variant >= 0 && vertex == nil {
			stage_missing(r, fmt.bprintf(names[0][:], "%s.vert", desc.shader), early)
			break
		}
		fragment := extension_shader(r, fragment_name)
		if finish || vertex == nil {vertex = &r.shader_codes[.Fullscreen_Vert]}
		if fragment == nil {stage_missing(r, fragment_name, early); break}
		made := rhi.Graphics_Pipeline_Desc{vertex = vertex, fragment = fragment, cull = desc.cull, name = desc.name}
		if variant >= 0 {
			made.color_formats[0], made.color_count = .RGBA16_Float, 1
			if variant & 1 != 0 {made.color_formats[made.color_count] = .RG16_Float; made.color_count += 1}
			if variant & 2 != 0 {made.color_formats[made.color_count] = .R32_Uint; made.color_count += 1}
			made.depth_format, made.depth_test, made.depth_write, made.depth_compare = .D32_Float, true, true, .Greater
		} else if finish {
			made.color_formats, made.color_count = {0 = .RGBA8_Unorm}, 1
		} else if desc.stage == .Mask {
			made.color_formats, made.color_count = {0 = .R8_Uint}, 1
			made.depth_format, made.depth_test, made.depth_write, made.depth_compare = .D32_Float, true, true, .Greater
		} else if desc.stage == .Blend && desc.distortion {
			made.color_formats, made.color_count, made.blend = {0 = .RGBA16_Float}, 1, {0 = .Additive}
			made.depth_format, made.depth_test, made.depth_compare = .D32_Float, true, .Greater
		} else if desc.stage == .Blend || desc.stage == .Effect {
			made.color_formats, made.color_count, made.blend = {0 = .RGBA16_Float, 1 = .R8_Unorm}, 2, {0 = desc.blend, 1 = .Additive}
			made.depth_format, made.depth_test, made.depth_compare = .D32_Float, true, .Greater
			made.depth_write = desc.depth && desc.stage == .Blend
		} else {
			for target in desc.targets {
				made.color_formats[made.color_count], made.blend[made.color_count] = decal_format(.Emission in desc.targets), desc.blend
				made.color_count += 1
			}
		}
		if program == 0 {
			stage_pipeline_make(r, free, desc.shader, graphics = made, early = early)
			break
		}
		free.program, free.code = program, program_stage(r, fragment, program)
		if free.code == nil {break}
		made.fragment = free.code
		if !pipeline_make(r, &free.pipeline, graphics = made, early = early) {free^ = {}}
	}
	return free.pipeline if free.pipeline != 0 else plain
}

// The same, in a pass. 0, and the problem said, for one that writes depth of a
// node that does not declare it.
pass_stage_pipeline :: proc(s: ^Stage_Pass, desc: Stage_Pipeline_Desc) -> rhi.Pipeline {
	if desc.depth && desc.stage == .Blend {
		if _, ok := pass_use(s, .Depth, false, true); !ok {return 0}
	}
	return stage_pipeline(s.pass.r, desc)
}

// With the GPU idle: when the shaders they were made from go, and with the renderer.
@(private)
stage_pipelines_destroy :: proc(r: ^Renderer) {
	for entry in r.stage_pipelines {if entry.pipeline != 0 {rhi.pipeline_destroy(r.device, entry.pipeline)}}
	r.stage_pipelines, r.extension_key_count, r.stages_missing = {}, 0, ""
}

// A pass asked for a stage the shaders in use lack: it is skipped, and the
// problem of the frame names the stage until they are loaded again. Not for a
// pipeline asked for ahead of the frames, from a list an earlier run kept.
@(private)
stage_missing :: proc(r: ^Renderer, name: string, early: bool) {
	if early {return}
	rest := r.stages_missing
	for listed in strings.split_iterator(&rest, ", ") {if listed == name {return}}
	if r.stages_missing == "" {
		r.stages_missing = string(r.stages_missing_buffer[:copy(r.stages_missing_buffer[:], name)])
		return
	}
	tail := fmt.bprintf(r.stages_missing_buffer[len(r.stages_missing):], ", %s", name)
	r.stages_missing = string(r.stages_missing_buffer[:len(r.stages_missing) + len(tail)])
}

// What the shaders in use do without: the programs and stages that failed
// when they were generated (Shader_Assets.failed), and the stages passes
// asked for that they lack. "" each when nothing is missing.
renderer_shaders_missing :: proc(r: ^Renderer) -> (failed, missing: string) {
	if r == nil {return}
	return r.shader_assets.failed, r.stages_missing
}

@(private)
nested_block :: proc "contextless" (constants: rhi.Transient, at: int) -> ^Gpu_Nested {
	return cast(^Gpu_Nested)rawptr(uintptr(constants.ptr) + uintptr(size_of(Gpu_Frame) + at * size_of(Gpu_Nested)))
}

// A Mask node declaring a write of Nested_Views adds a camera outside
// a pass. Returns the index its mask writes for its pixels into the
// views target; 0 when the view has no room for another, or the shaders in use
// do not know nested views. The first one of a frame clears the views target,
// which the view reads from then on (FRAME_FLAG_NESTED).
pass_nested_add :: proc(s: ^Stage_Pass, nested: Nested_View) -> u32 {
	if _, ok := pass_use(s, .Nested_Views, false, true); !ok {return 0}
	p := s.pass
	t := p.t
	if p.view == nil || p.nested_count >= NESTED_VIEW_CAPACITY || !renderer_feature(p.r, .Nested) {return 0}
	if p.nested_count == 0 {
		if !target(p.r, nil, &t.views, t.full_width, t.full_height, .R8_Uint, {.Color_Target, .Sampled}, "nested views", shared = true) {return 0}
		clear_textures(p.cmd, t.views)
		p.frame.flags |= FRAME_FLAG_NESTED
		if p.constants.ptr != nil {(^Gpu_Frame)(p.constants.ptr).flags = p.frame.flags}
	}
	nested := nested
	nested.to_world = origin_transform(nested.to_world, p.r.origin)
	nested.previous = origin_transform(nested.previous, p.r.origin)
	nested.clip_plane = origin_plane(nested.clip_plane, p.r.origin)
	nested.opening = origin_plane(nested.opening, p.r.origin)
	eye := point_carried(nested.to_world, p.frame.eye.xyz) if p.frame.eye.w > 0.5 else vector_carried(nested.to_world, p.frame.eye.xyz)
	if p.nested_camera != 0 {
		// Of the view all the same: what carries its camera goes through both openings, and it looks into the first.
		outer := &p.nested[p.nested_camera - 1]
		nested.to_world, nested.previous, nested.opening = nested.to_world * outer.to_world, nested.previous * outer.previous, outer.opening
	}
	p.nested[p.nested_count] = nested
	p.nested_count += 1
	index := u32(p.nested_count)
	if p.constants.ptr != nil {
		block := nested_block(p.constants, p.nested_count - 1)
		block.to_world = rows_3x4(nested.to_world)
		block.from_world_previous = rows_3x4(linalg.inverse(nested.previous))
		block.eye = {eye.x, eye.y, eye.z, p.frame.eye.w}
		block.opening = nested.opening
		block.clusters.x = u32(visible_region(&p.r.scene, p.nested_count - 1) / size_of(Gpu_Visible_Cluster))
	}
	return index
}

// What an extension keeps in the constants of the view being recorded: the
// bytes of the struct it declared for them, zero until it writes them. Empty
// when the shaders in use do not have it.
pass_extension_data :: proc(s: ^Stage_Pass, name: string) -> []u8 {
	p := s.pass
	if p.constants.ptr == nil {return nil}
	for extension in p.r.frame_layout.extensions[:p.r.frame_layout.extension_count] {
		if extension.name == name {return ([^]u8)(p.constants.ptr)[extension.offset:][:extension.size]}
	}
	return nil
}

// Begins the pass in which an extension draws the mask of its nested views:
// over the views target (the index pass_nested_add gave), with the depth
// buffer of the camera the node records for, the view or a nested one, which
// the mask also writes: what is in front of it stays, and what is behind it is
// not of that camera any longer. Ends with pass_end. False, with no pass begun, while the view has no nested view.
pass_mask_begin :: proc(s: ^Stage_Pass, name := "nested view mask") -> bool {
	p := s.pass
	t := p.t
	if p.nested_count == 0 {return false}
	if _, ok := pass_use(s, .Nested_Views, false, true); !ok {return false}
	rhi.cmd_timestamp(p.cmd, name)
	pass := rhi.Render_Pass_Desc{color_count = 1, name = name, area = {t.width, t.height}}
	pass.colors[0] = {texture = t.views, load = .Load, store = .Store}
	pass.depth = {texture = t.aux_depth if p.nested_camera != 0 else t.depth, load = .Load, store = .Store}
	rhi.cmd_begin_render_pass(p.cmd, &pass)
	return true
}

// The decal targets of a view (decals.odin): what the decals give the
// surface of each pixel, premultiplied, their coverage in alpha. Color: the
// base color; Normal: the difference of the shading normal of a decal from
// the normal of the surface under it, as decal_turn_encode of
// decal_normal.slang writes it; Surface: roughness, metallic and occlusion; Emission: in render units, while a decal of the frame emits.
Decal_Target :: enum u8 {Color, Normal, Surface, Emission}
Decal_Targets :: bit_set[Decal_Target;u8]

// The decal targets the view has, in the Decal stage: the emission target
// while the scene has a decal that emits or an extension asked for it
// (frame_decal_emission).
pass_decal_targets :: proc(s: ^Stage_Pass) -> Decal_Targets {
	if s.stage != .Decal {return {}}
	targets := Decal_Targets{.Color, .Normal, .Surface}
	if s.pass.decal_emission {targets += {.Emission}}
	return targets
}

// Tells the next frame that its Decal stage draws decals that emit: every
// view has the emission target. Ask in each frame that draws them.
frame_decal_emission :: proc(r: ^Renderer) {r.decal_emission_asked = true}

// Opaque Lit draws load the scene and replace the color and requested attributes
// only where they win reversed Z. Slots 5, 7 and 8 supply parameters, grid and atlas.
@(private)
opaque_pass :: proc(p: ^Pass, name: string) -> (pass: rhi.Render_Pass_Desc) {
	t := p.t
	pass = {name = name, area = {t.width, t.height}}
	pass.depth = {texture = t.depth, load = .Load, store = .Store}
	for texture in ([3]rhi.Texture{t.display, t.motion, t.normal}) {
		if texture == 0 {continue}
		pass.colors[pass.color_count] = {texture = texture, load = .Load, store = .Store}
		pass.color_count += 1
	}
	return
}

pass_opaque_begin :: proc(s: ^Stage_Pass, name := "opaque") -> bool {
	p := s.pass
	if s.stage != .Lit || !node_writes(&p.r.nodes[s.node_index], .Depth) {return false}
	rhi.cmd_timestamp(p.cmd, name)
	params := [4]u32{p.r.settings.light_budget, u32(exposure_of_camera(p.r, p.camera).mode == .Auto), 0, 0}
	if !rhi.cmd_set_constants(p.cmd, SLOT_PASS5, &params, size_of(params)) {return false}
	rhi.cmd_bind_buffer(p.cmd, SLOT_PASS7, or_dummy(p.r, p.r.scene.light_grid_buffer))
	if !pass_resource(s, 8, .Shadow_Atlas) {return false}
	textures_feedback_bind(p.r, p.cmd)
	pass := opaque_pass(p, name)
	rhi.cmd_begin_render_pass(p.cmd, &pass)
	return true
}

// The view selects the fragment variant for the attributes its readers request.
pass_opaque_pipeline :: proc(s: ^Stage_Pass, shader: string, name := "", program := u32(0), cull := rhi.Cull_Mode.None) -> rhi.Pipeline {
	if s.stage != .Lit {return 0}
	return stage_pipeline_of(s.pass.r, {stage = .Lit, shader = shader, name = name, program = program, cull = cull},
	                         opaque = s.pass)
}

// In the Lit stage, binds at SLOT_PASS0 + slot, to read with all its
// levels, a depth pyramid of the view (include/pyramid.slang tests a box
// against it): of each texel, the farthest depth drawn over it, as the depth
// target holds it (the least reverse Z, 0 where nothing is). That of
// this frame holds what the scene drew and what pass_depth_pyramid_build took
// since; previous, that of the frame before, what the view drew then. levels:
// of the pyramid. False, with an empty texture bound there, in another stage
// and without complete depth (empty, cut, resized or early occluders only).
pass_depth_pyramid :: proc(s: ^Stage_Pass, slot: u32, previous := false) -> (levels: u32, ok: bool) {
	if slot > SLOT_PASS9 - SLOT_PASS0 {return}
	p := s.pass
	ok = s.stage == .Lit && (p.pyramid_previous if previous else p.t.hiz_valid)
	rhi.cmd_bind_texture(p.cmd, SLOT_PASS0 + slot, p.t.hiz[p.previous if previous else p.current] if ok else p.r.dummy_texture)
	return p.t.hiz_levels if ok else 0, ok
}

// In the Lit stage, outside a pass of surfaces, builds the depth pyramid
// of this frame again from the depth of the view: it then holds what the
// passes drew since, for those after it and the frame after. False in
// another stage, and in a view that does not draw the scene.
pass_depth_pyramid_build :: proc(s: ^Stage_Pass) -> bool {
	p := s.pass
	if s.stage != .Lit || !p.draw {return false}
	rhi.cmd_timestamp(p.cmd, "depth pyramid")
	build_depth_pyramid(p, p.t.hiz[p.current])
	p.t.hiz_valid, p.t.hiz_partial = true, false
	return true
}

// What a node writes stays in its pass: TAA, the lens and the blends after it
// find the depth of the opaque scene.
@(private)
extension_blend_depth :: proc(s: ^Stage_Pass) -> rhi.Texture {
	t := s.pass.t
	if s.stage == .Effect {return t.depth}
	for use in s.uses {
		if use.resource == .Depth && use.access == .Write {
			rhi.cmd_copy_texture(s.pass.cmd, t.depth, t.aux_depth)
			s.pass.depth_copied = false
			return t.aux_depth
		}
	}
	for use in s.uses {
		if use.resource == .Depth || use.resource == .Opaque_Depth && t.opaque_depth == t.depth {
			return blend_depth(s.pass, t.depth)
		}
	}
	return t.depth
}

// Begins the pass in which an extension blends into the lit image of the
// view, in the Blend stage: in render units before exposure, with the
// coverage TAA reads (the share of each pixel drawn over, which keeps less of
// its history) and the depth buffer of the view to test against: a copy of it
// for a node that declares .Depth to write, for its pipelines with depth. Ends
// with pass_end.
pass_blend_begin :: proc(s: ^Stage_Pass, name := "blended") {
	p := s.pass
	t := p.t
	rhi.cmd_timestamp(p.cmd, name)
	target := rhi.Render_Pass_Desc{color_count = 2, name = name, area = {t.width, t.height}}
	target.colors[0] = {texture = t.display, load = .Load, store = .Store}
	target.colors[1] = {texture = t.reactive, load = .Load if p.blended else .Clear, store = .Store}
	target.depth = {texture = extension_blend_depth(s), load = .Load, store = .Store}
	rhi.cmd_begin_render_pass(p.cmd, &target)
	p.blended = true
}

// Begins a pass over the decal targets of the view in the Decal stage, which
// its fragments blend into: all it has (pass_decal_targets), in the order of
// Decal_Target. The depth buffer is not attached, so a shader of the pass may
// read it (pass_resource .Depth): only visibility is ready. Ends
// with pass_end.
pass_decal_begin :: proc(s: ^Stage_Pass, name := "decals") {
	p := s.pass
	rhi.cmd_timestamp(p.cmd, name)
	pass := decal_pass(p, name)
	rhi.cmd_begin_render_pass(p.cmd, &pass)
}

pass_end :: proc(s: ^Stage_Pass) {rhi.cmd_end_render_pass(s.pass.cmd)}

// Begins the dispatches with which an extension writes the vertices of its
// deformables, in the Geometry stage: every pipeline bound after it has the
// vertex pool of the scene (words, gpu_types.odin) at SLOT_VERTICES, and the
// index pool and the mesh table at SLOT_INDICES and SLOT_MESHES, which
// geometry.slang reads. False while the scene has no vertices.
pass_vertices_begin :: proc(s: ^Stage_Pass, name := "vertices") -> bool {
	scene := &s.pass.r.scene
	if s.stage != .Geometry || scene.vertex_buffer == 0 || scene.index_buffer == 0 || scene.mesh_buffer == 0 {return false}
	rhi.cmd_timestamp(s.pass.cmd, name)
	return true
}

// Where the vertices of a deformable Pose_Slot are in the vertex pool of the
// scene, in words (deformable_vertices): Gpu_Posed_Vertex each, read and
// written with posed.slang, and its source row of the mesh table.
pass_deformable :: proc(s: ^Stage_Pass, handle: Pose_Handle) -> (written, input, count, mesh: u32, ok: bool) {
	written, input, count, mesh, ok = deformable_vertices(s.pass.r, handle)
	if ok {
		if p := pose_get(&s.pass.r.scene, handle); p != nil {p.external_written = true}
	}
	return
}

// Whether a Pose_Slot is active and dirty this frame (e.g. skinning updated its
// posed vertices so post-skin external deformers must re-apply cleanly).
pass_pose_dirty :: proc(s: ^Stage_Pass, handle: Pose_Handle) -> bool {
	if s == nil || s.pass == nil || s.pass.r == nil {return false}
	p := pose_get(&s.pass.r.scene, handle)
	return p != nil && p.dirty && p.active_frame
}

// Whether a Pose_Slot passed visibility/distance gating for the current frame.
pass_pose_active :: proc(s: ^Stage_Pass, handle: Pose_Handle) -> bool {
	if s == nil || s.pass == nil || s.pass.r == nil {return false}
	return pose_active_frame(s.pass.r, handle)
}

// Binds the scene's persistent GPU bone transform buffer (Skin_Joint array) at
// SLOT_PASS0 + slot for VFX or extension compute shaders. False for a scene without one yet:
// the slot holds a buffer of nothing then, for a shader that reads no bone to run with.
pass_skin_bones_bind :: proc(s: ^Stage_Pass, slot: u32) -> bool {
	if slot > SLOT_PASS9 - SLOT_PASS0 {return false}
	buf := skin_bones_buffer(s.pass.r)
	rhi.cmd_bind_buffer(s.pass.cmd, SLOT_PASS0 + slot, or_dummy(s.pass.r, buf))
	return buf != 0
}

// Binds a pipeline of stage_pipeline for what the pass draws or dispatches next.
pass_pipeline :: proc(s: ^Stage_Pass, pipeline: rhi.Pipeline) {
	if s.stage == .Custom && pipeline == 0 {s.failed = true; return}
	rhi.cmd_bind_pipeline(s.pass.cmd, pipeline)
	if s.stage == .Geometry {bind_scene_geometry(s.pass)}
}

// The parameters of the next draw or dispatch, at SLOT_PARAMS. False when the
// memory of the frame has no room for them: nothing is to be drawn with them.
pass_params :: proc(s: ^Stage_Pass, params: rawptr, size: int) -> (success: bool) {
	defer if !success && s.stage == .Custom {s.failed = true}
	return rhi.cmd_set_constants(s.pass.cmd, SLOT_PARAMS, params, size)
}

// Copies the rows a pass reads into the memory of the frame and binds them at
// a slot of the pass (CUSTOM_PASS_SLOTS): the extension keeps no buffer for
// them. False when they do not fit.
pass_upload :: proc(s: ^Stage_Pass, slot: u32, data: rawptr, size: int) -> (success: bool) {
	defer if !success && s.stage == .Custom {s.failed = true}
	binding, ok := pass_slot(s, slot)
	if !ok || data == nil || size <= 0 {return false}
	rows := rhi.frame_alloc(s.pass.r.device, u64(size), 16)
	if rows.ptr == nil {return false}
	mem.copy(rows.ptr, data, size)
	rhi.cmd_bind_transient(s.pass.cmd, binding, rows)
	return true
}

// A block of constants (a cbuffer) the next draws or dispatches read at a
// slot of the pass, in the memory of the frame. False when it does not fit.
pass_constants :: proc(s: ^Stage_Pass, slot: u32, data: rawptr, size: int) -> (success: bool) {
	defer if !success && s.stage == .Custom {s.failed = true}
	binding, ok := pass_slot(s, slot)
	return ok && data != nil && size > 0 && rhi.cmd_set_constants(s.pass.cmd, binding, data, size)
}

// The pixels the next draws of the pass reach: x, y, width, height. Without
// size, those of the whole view.
pass_scissor :: proc(s: ^Stage_Pass, rect: [4]i32) {
	if rect.z > 0 && rect.w > 0 {
		rhi.cmd_set_scissor(s.pass.cmd, rect.x, rect.y, u32(rect.z), u32(rect.w))
	} else {
		rhi.cmd_set_scissor(s.pass.cmd, 0, 0, s.width, s.height)
	}
}

pass_draw :: proc(s: ^Stage_Pass, vertices: u32, instances: u32 = 1) {rhi.cmd_draw(s.pass.cmd, vertices, instances)}

pass_dispatch :: proc(s: ^Stage_Pass, x: u32, y: u32 = 1, z: u32 = 1) {
	if s.failed {return}
	if s.stage == .Custom {
		if x == 0 || y == 0 || z == 0 {s.failed = true; return}
		s.dispatched = true
	}
	rhi.cmd_dispatch(s.pass.cmd, x, y, z)
}

// The GPU time of what the pass records from here on counts under this name
// in the timings of the frame, up to the next pass that names its own.
pass_timestamp :: proc(s: ^Stage_Pass, name: string) {rhi.cmd_timestamp(s.pass.cmd, name)}

// A texture of a view that an extension keeps between frames: 2D, or 3D with
// a depth above 1, in a format a compute shader writes. Its resource tells the
// textures of a view apart; asking for one under that resource with another
// format, size or mips makes it again.
Pass_Texture_Desc :: struct {
	resource:             Render_Resource, // Media, or one of resource_declare
	format:               rhi.Format, // RGBA8_Unorm, or of 16 or 32 bit floats or uints
	width, height, depth: u32,        // depth 0 or 1: a 2D texture
	layers:               u32,       // more than one: a 2D array
	history:              bool,       // two copies that take turns: the one of this frame and the one of the frame before
	mips:                 u8,         // of a 2D texture; 0 or 1: one, RENDER_MIPS_ALL: down to one texel
}

EXTENSION_TEXTURE_CAPACITY :: 16

@(private)
Extension_Texture :: struct {
	resource: Render_Resource, // None: a free place
	desc:     rhi.Texture_Desc,
	history:  bool,
	textures: [2]rhi.Texture,
	asked:    u64,  // the frame of the view (View_State.frames) that last asked for it
	kept:     bool, // in that frame, its previous copy holds what the frame before wrote
}

// Makes the texture of the view being recorded that a node declares it
// writes, for a stage with a view, which pass_resource then binds. The
// renderer makes it the first time a node asks for it, keeps it while the
// nodes of the view ask for it in each frame and frees it after a frame of
// the view without them. kept: the previous copy, or the texture itself
// without history, holds what the nodes of the view wrote in its frame
// before; false the first time, after a cut and after a frame without them.
// What a texture holds before something writes it is not known. False for a resource the node does not declare it writes, a
// description no compute shader writes, or without room for another texture
// in the view.
pass_texture_shape :: proc(s: ^Stage_Pass, desc: Pass_Texture_Desc) -> (ok: bool, kept: bool) {
	p := s.pass
	view := p.view
	if _, used := pass_use(s, desc.resource, false, write = true); !used {return}
	if desc.resource != .Media && !resource_declared(p.r, desc.resource) {
		p.invalid_access = true
		set_error(p.r, "%s makes an unregistered texture %v", s.name, desc.resource)
		return
	}
	if view == nil || !custom_format_valid(desc.format) {return}
	if desc.width == 0 || desc.height == 0 || desc.width > 16384 || desc.height > 16384 ||
	   desc.depth > 2048 || desc.depth > 1 && (desc.mips > 1 || desc.layers > 1) {return}
	mips := mip_count(desc.width, desc.height) if desc.mips == RENDER_MIPS_ALL else min(u32(max(desc.mips, 1)), mip_count(desc.width, desc.height))
	want := rhi.Texture_Desc{
		width = desc.width, height = desc.height, depth = desc.depth if desc.depth > 1 else 0,
		layers = desc.layers, mip_levels = mips, format = desc.format,
		usage = {.Sampled, .Storage}, name = "extension texture",
	}
	entry, free: ^Extension_Texture
	for &place in view.extension_textures {
		if place.resource == desc.resource {entry = &place; break}
		if place.resource == .None && free == nil {free = &place}
	}
	if entry != nil {
		made := entry.desc
		if made.width != want.width || made.height != want.height || made.depth != want.depth ||
		   made.layers != want.layers || made.mip_levels != want.mip_levels ||
		   made.format != want.format || entry.history != desc.history {
			extension_texture_free(p.r, entry)
			free = entry
			entry = nil
		}
	}
	if entry == nil {
		if free == nil {set_error(p.r, "extension texture %v: the view has no room for more than %d", desc.resource, EXTENSION_TEXTURE_CAPACITY); return}
		entry = free
		entry^ = {resource = desc.resource, desc = want, history = desc.history, asked = view.frames}
		for at in 0 ..< (2 if desc.history else 1) {
			entry.textures[at] = rhi.texture_create(p.r.device, want)
			if entry.textures[at] == 0 {
				set_error(p.r, "extension texture %v: %s", desc.resource, rhi.device_error(p.r.device))
				extension_texture_free(p.r, entry)
				return
			}
		}
	} else if entry.asked != view.frames {
		entry.kept = view.has_previous && entry.asked + 1 == view.frames
		entry.asked = view.frames
	}
	return true, entry.kept
}

// The texture the nodes of the view made this frame for a resource: of a
// pair, the one of this frame, or with previous that of the frame before, and
// its mips; 0 if none made it.
@(private)
extension_texture_held :: proc(p: ^Pass, resource: Render_Resource, previous := false) -> (rhi.Texture, u32) {
	view := p.view
	if view == nil || resource == .None {return 0, 0}
	for &entry in view.extension_textures {
		if entry.resource != resource || entry.asked != view.frames || previous && !entry.history {continue}
		return entry.textures[(p.previous if previous else p.current) if entry.history else 0], entry.desc.mip_levels
	}
	return 0, 0
}

@(private)
extension_texture_free :: proc(r: ^Renderer, entry: ^Extension_Texture) {
	for texture in entry.textures {if texture != 0 {rhi.texture_destroy(r.device, texture)}}
	entry^ = {}
}

// Frees the textures of extensions that the frame of the view before did not
// ask for, or every one.
@(private)
extension_textures_release :: proc(r: ^Renderer, view: ^View_State, all := false) {
	for &entry in view.extension_textures {
		if entry.resource != .None && (all || entry.asked + 1 < view.frames) {extension_texture_free(r, &entry)}
	}
}
