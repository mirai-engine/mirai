package mirai_render

import "base:intrinsics"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:mem/virtual"
import "core:slice"
import "mirai:asset"
import "mirai:rhi"
import "mirai:std/base"
import mm "mirai:std/math"
import "mirai:std/spatial"
import "mirai:render/abi"

// GPU scene: one global vertex/index pool for every mesh, per-mesh BLAS (a
// software BVH always, a native acceleration structure when hardware ray
// queries are active), per-instance transforms, a material table and a TLAS.
// Geometry changes are load transactions; instance, material and light
// changes are uploaded inside the next frame through the transient ring.

Mesh_Handle :: distinct u32

// Live pose slot sharing topology/clusters/DAG with its source Mesh_Handle; 0 = static/unposed.
// A Pose_Slot and the generation it was made at: the handle of a pose that is gone names none.
Pose_Handle :: distinct base.Handle

// Row of the material table. 0 is the default material: white, rough, not
// metallic and without textures.
Material_Handle :: distinct u32

Mesh_Vertex :: struct {
	position: Vec3,
	normal:   Vec3,
	uv:       Vec2, // UV0, origin at the top left of the image, v downwards
	uv1:      Vec2, // UV1; importers copy UV0 when the second set is absent
	color:    Vec3, // multiplies the base color of the material; a program reads it instead (ctx.vertex_color)
	material: Material_Handle,
	slot: u32, // source slot 1..32; zero means no slot
	tangent:  Vec4, // MikkTSpace: xyz along u, w the sign of the bitangent sign * cross(normal, tangent)
}

// A row of the material table: the values a material stores, of which the
// renderer reads every one but the texture ids and the name of the program,
// with what it resolved of those two.
Material_Desc :: struct {
	using info:    asset.Material_Info,
	textures:      [asset.Material_Map_Kind]Texture_Handle,
	program_id:    u32, // compiled Surface program; 0: the standard model
	clear_exit:    b32, // of a solid of glass: its transmission and base color filter only the view that enters it; one that leaves from inside loses what the surface reflects
	custom_params: [16]Vec4,
}

DEFAULT_MATERIAL :: Material_Desc{info = asset.MATERIAL_DEFAULTS}

OVERLAY_CAPACITY :: 4
Overlay_Desc :: struct {id:u32,material:Material_Handle,blend:asset.Overlay_Blend,enabled:bool}
Instance_Overlays :: struct {count:u32,entries:[OVERLAY_CAPACITY]Overlay_Desc}

Instance_Desc :: struct {
	object_id: u64,
	mesh:      Mesh_Handle,
	pose:      Pose_Handle,     // 0: static/unposed; else live Pose_Slot sharing mesh's topology/DAG
	transform: Mat4,            // object to world, column vectors, relative to anchor
	// The place of the world transform is relative to; zero for one of the
	// world. What a camera carries comes from the place of the camera: f32
	// keeps it to the step of its size, not to that of the place of the world.
	anchor:    Vec3,
	material:  Material_Handle, // replaces the materials of the mesh's vertices; 0 keeps them
	tint:      Vec3,            // multiplies the base color
	emission:  Vec3,            // added to the emission of the material
	material_values: Instance_Material_Values, // over the rows of its materials, where it shows them
	hidden:    bool,
	highlight: u8,              // outline level: 0 none, then the editor's and the game's (HIGHLIGHT_LEVELS)
	copy_owner, copy_variant: u64, // distinguishes rendered copies; zero identifies the original
	replace_source: bool, // a visual frame instance hides the world mesh with the same object_id
	slot_materials: [32]u32, // row+1 per source slot; zero inherits global/model
	overlays: Instance_Overlays, // camera-only surface layers, reuse this instance
	uniform_color: bool,       // use tint without the mesh's vertex colors
	outline_only: bool,        // with a highlight: only its outline is drawn, as of something that is not there
	layers: u32,               // the layers it is in (16 of them), which a view draws or not; 0: the first one alone
	owner: u8,                 // 1 + the local slot whose body it is: a view of that slot that hides its body fades it out; 0: none
	viewmodel: bool,           // with an owner: of its viewmodel, which the view of that slot alone draws (viewmodel.odin)
	shadowless: bool,          // it casts no shadow: the rays that see surfaces meet it, the shadow rays and the maps do not
	water: bool,               // the surface of a body of water: a pixel shows its nearest one alone, over what lies under it (water.odin); an open mesh of one solid glass, else it is drawn as any other
	kind: Draw_Kind,           // what it is, for the counts of the frames
}

// Aggregate once over the slots, then union the sets the camera sees.
Surface_Need :: enum u8 {Layers, Transmission, Contact_Layers, Subsurface, Decals, Decal_Emission}
Surface_Needs :: bit_set[Surface_Need;u8]

// An instance whose materials affect the view lighting or decal passes.
Surface_Writer :: struct {
	instance: u32,
	needs:    Surface_Needs,
}

@(private)
Instance_List :: enum {Writers, Translucent, Materials, Relight, Reclassify}

// Slot and overlay links are one-based. A row can visit its users, and a
// replacement unlinks just its own slots without searching any other instance.
@(private)
Material_Link :: struct {
	row, instance: u32,
	prev, next:    u32, // within the row
	own:           u32, // within the instance, or the free list
}

@(private)
Material_Users :: struct {
	first: u32,
	lit:   u32, // next changed row, for emissive lights and batches
}

// Rendered copies retain the source object id without sharing its motion history.
Instance_Key :: struct {object, owner, variant: u64}

// A local light: a sphere, a capsule (a sphere drawn along a segment) or a
// rectangle that glows on one side. A sphere or a capsule gives its
// intensity, in candela, as a point light would: the illuminance far along
// its axis is the intensity over the square of the distance. A rectangle
// glows with a luminance, in nits, so a larger one gives more light.
Light_Desc :: struct {
	position:  Vec3,
	color:     Vec3,
	intensity: f32,  // candela; a rectangle: the luminance of its face, nits
	range:     f32,
	direction: Vec3, // spot lights: where the cone points; a rectangle: the side it lights
	cone:      f32,  // spot lights: half-angle in radians; 0 for point lights
	inner:     f32,  // spot lights: the share of cone it shines whole within, fading from there to its edge; 1 a hard edge, 0 from its axis
	radius:    f32,  // of the sphere, or of the capsule, that gives the light, metres
	axis:      Vec3, // a capsule: along its segment; a rectangle: along its width
	length:    f32,  // a capsule: of its segment, metres; 0: a sphere
	size:      Vec2, // a rectangle: its width and height, metres; zero: not one
	material:  Material_Handle, // a rectangle: the material whose emission colors it across, its texture mapped to it as to a unit quad (0: its color alone)
	texture:   Texture_Handle,  // a spot or a rectangle: the image its color is multiplied by across its cone or its face, in place of the emission of material (0: none)
	texture_axis: Vec3,         // a spot: the way the width of its texture runs across the cone, its right seen from the light
	indirect:  f32,  // what of its light the probes gather, and so bounces: 1 all of it, 0 none
	scattering: f32, // what of its light media scatter (fog, the volumes of particles): 1 all of it
	shadowless: bool, // it casts no shadows: its light goes through everything, with no shadow map or ray
}

Sun_Desc :: struct {
	direction:   Vec3, // towards the sun
	color:       Vec3,
	illuminance: f32,  // lux, on a surface that faces it
	enabled:   bool,
	disc:      bool, // it is seen in the sky
	indirect:  f32,  // what of its light the probes gather, as Light_Desc.indirect
	scattering: f32, // what of its light media scatter, as Light_Desc.scattering
	shadowless: bool, // it casts no shadows, as Light_Desc.shadowless
}

Environment :: struct {
	sky:            Vec3, // luminance of the sky, nits (it lights the scene through misses); with an image, what multiplies its values
	sky_texture:    Texture_Handle, // an image of the whole sky, twice as wide as tall; 0: a gradient of `sky`
	sky_program:    Sky_Program, // a Sky program that draws the image of the sky in place of sky_texture (sky_program.odin)
	sky_orientation: quaternion128, // the turn of the sky, that of its entity; zero is none
	sky_from:       Vec3, // a change on its way: the luminance the sky changes from, nits
	sky_from_texture: Texture_Handle, // and the image it changes from; 0: a gradient
	sky_from_program: Sky_Program, // or the Sky program that draws it, as sky_program
	sky_from_weight: f32, // how much of what it changes from still shows, 0 to 1
	sky_atmosphere: bool, // the sky is the air lit by the sun (air.odin), whose light it crosses: sky does not apply
	sky_from_atmosphere: bool, // and what it changes from, of the same air
	sky_tint, sky_from_tint: Vec3, // multipliers of atmospheric radiance for the two looks
	air:            Air,  // of an atmosphere
	sky_dimmed:     f32,  // 0 to 1, how much less of its light lights the scene than the view sees
	background:     Vec3, // luminance behind the scene, nits; with an image, what multiplies its values
	background_texture: Texture_Handle, // an image behind the scene, as sky_texture, turned as the sky; 0: background alone
	use_background: bool, // the view, mirrors and glass show the background in place of the sky, which keeps lighting the scene; false: they show the sky
	background_behind: bool, // the background shows only behind the scene, not in what reflects the sky: a studio, whose reflections show the light that shapes what it shows
	ground_grid:    bool, // display-only reference plane; never geometry or lighting
}

@(private) Mesh_Pool :: enum {Vertex,Index,Node,Triangle}
@(private) Pool_Range :: struct {first,count:u32}
@(private) Geometry_Copy :: struct {buffer:rhi.Buffer,offset:u64,bytes:[]u8}

// An instance with blended triangles, and how far it is from the camera.
Translucent :: struct {
	instance:        u32,
	mesh:            u32, // its handle
	distance:        f32,
	box:             mm.Aabb, // world bounds as drawn in the view (scene instance or batch instance)
	program:         u32, // its one blended Surface program (0: plain), when !multi_program
	slots:           u8,  // mesh slots, capped at MESH_MAX_SLOTS, for render-pass command budget
	multi_program:   bool, // more than one blended Surface program across its slots
	forward, glass:  bool, // a blended material of it lets no light through (lit or additive); one does (refracts)
	lit_blend:       bool, // a forward blended material of it is Alpha_Mode.Blend and not unlit: the forward pass lights it
	before:          bool, // of the view drawing it: nearer than every glass where it covers
	medium:          u32,  // the row plus one of a blended material of it with a medium (material_solid), 0 none: the camera can be in it
	water:           bool, // the surface of a body of water (Instance_Desc.water)
	single:          bool, // of the view drawing it: the pass of the water draws it (water.odin), not the glass layer
	transmits:       bool, // some glass of it may transmit diffusely (its own layers or its program's): layer.frag lights its back
	glows:           bool, // a blended material of it may give light of its own: additive, unlit, with emission or a program
	additive:        bool, // a forward blended material of it is Alpha_Mode.Additive (writes reactive)
	// Every material of it the glass layer (the forward pass) may draw shows
	// only its front faces (fragment_blended): the raster leaves their back
	// faces out (translucent_cull).
	glass_front, forward_front: bool,
	mirrored:        bool, // of the view drawing it: its transform mirrors its mesh, which turns the winding of its faces
	draw:            u32,  // of the view drawing it: its first draw (cluster_draws.odin), then one for each other blended program (translucent_programs)
}

// Where the light of the world changed since the GI last looked: spheres
// (center, radius), or everywhere. The probe volume traces again the probes
// they reach. With each, the box in which what a ray may meet changed (low,
// then high; low above high: none, only lights changed there): what the
// probes keep of the rays that cross it is traced again, and of the hits a
// sphere without a box holds, lit again (probe_changes_list). Past
// LIGHT_CHANGES_MAX places a change joins the place of its kind (with a box
// or without) whose sphere it grows least: the sphere around both, the box
// around both; with none of its kind, the two places of the other kind that
// grow least join and it takes the one freed. A joined place traces and
// lights again all that its parts did, and only probes near them wake.
LIGHT_CHANGES_MAX :: 128
// Metres of radius past which a joined place is everywhere: the probe volume
// of the default settings (16 probes 1 m apart, 6 cascades) is 512 m across,
// so a place that wide wakes every probe and its box meets every ray.
LIGHT_CHANGE_WIDEST :: f32(256)
Light_Changes :: struct {
	spheres: [LIGHT_CHANGES_MAX]Vec4,
	boxes:   [LIGHT_CHANGES_MAX][2]Vec4,
	count:   int,
	all:     bool,
	seen:    bool, // with all: what rays meet changed everywhere too, not only the lights
}
@(private)
LIGHT_CHANGE_NO_BOX :: [2]Vec4{{1, 1, 1, 0}, {-1, -1, -1, 0}}
// How far around an instance a change of its glow changes the light, metres;
// what it changes otherwise, by its shadow and the light it reflects, falls
// with the square of the distance over its size: LIGHT_CHANGE_SIZES of its
// radius (one hundredth of the light), and never further than the glow.
LIGHT_CHANGE_REACH :: f32(8)
LIGHT_CHANGE_SIZES :: f32(10)

// What casts shadows and changed since the frame before: each instance that
// moved, took another pose or shape, came or went, with the box it covers in
// both frames, and the lights that moved. The shadow passes mark what their
// rays meet of it (occluder_changed of trace.slang) and their histories start
// again there. Past its room an instance joins the box it grows least, which
// then stands for several (OCCLUDERS_MANY).
// Every shadow ray of a view reads `boxes`, so they are few. The probe volume
// checks what it keeps against `probe_boxes`, those that change it, which have
// room of their own: a joined box there traces again the rays between its parts.
OCCLUDER_CHANGES_MAX :: abi.OCCLUDER_CHANGES_MAX
PROBE_OCCLUDERS_MAX :: 128
LIGHT_MOVES_MAX :: abi.LIGHT_MOVES_MAX
OCCLUDERS_MANY :: abi.OCCLUDERS_MANY
Occluder_Change :: struct {
	low, high:  Vec3,
	instance:   u32,  // OCCLUDERS_MANY: several, or one that is gone
	probes_see: bool, // the rays of the probe volume meet it, or one of those it joins (instance_probes_see)
	medium:     bool, // the light changes along rays crossing this volume
}
Occluder_Changes :: struct {
	boxes:       [OCCLUDER_CHANGES_MAX]Occluder_Change,
	count:       int,
	probe_boxes: [PROBE_OCCLUDERS_MAX]Occluder_Change,
	probe_count: int,
	lights:      [LIGHT_MOVES_MAX]u32,
	light_count: int, // past LIGHT_MOVES_MAX every light counts as moved
	scatter:     [LIGHT_MOVES_MAX]Vec4,
	scatter_count: int, // past capacity, discard all local scattering history
	sun:         bool,
}

// An instance that casts shadows covered low to high in the frame before, or
// covers it now: the box it changed in grows by it for the samples.
@(private)
occluder_changed :: proc(s: ^Scene_State, instance: u32, low, high: Vec3, probes_see: bool, medium := false) {
	o := &s.occluders
	if !(low.x <= high.x && low.y <= high.y && low.z <= high.z) {return}
	change := Occluder_Change{low, high, instance, probes_see, medium}
	occluder_add(o.boxes[:], &o.count, change)
	if probes_see || medium {occluder_add(o.probe_boxes[:], &o.probe_count, change)}
}

@(private = "file")
occluder_add :: proc(boxes: []Occluder_Change, count: ^int, change: Occluder_Change) {
	low, high := change.low, change.high
	if change.instance != OCCLUDERS_MANY {
		#reverse for &box in boxes[:count^] {
			if box.instance != change.instance {continue}
			box.low, box.high = linalg.min(box.low, low), linalg.max(box.high, high)
			box.probes_see ||= change.probes_see
			box.medium ||= change.medium
			return
		}
	}
	if count^ < len(boxes) {
		boxes[count^] = change
		count^ += 1
		return
	}
	volume :: proc "contextless" (low, high: Vec3) -> f32 {e := high - low; return e.x * e.y * e.z}
	best, growth := 0, f32(max(f32))
	for box, i in boxes {
		grown := volume(linalg.min(box.low, low), linalg.max(box.high, high)) - volume(box.low, box.high)
		if grown < growth {best, growth = i, grown}
	}
	box := &boxes[best]
	box.low, box.high, box.instance = linalg.min(box.low, low), linalg.max(box.high, high), OCCLUDERS_MANY
	box.probes_see ||= change.probes_see
	box.medium ||= change.medium
}

// What an instance that came or went covers in the frame it is not there.
@(private)
INSTANCE_ABSENT :: Gpu_Instance{meta = {0, 0, 0, INSTANCE_FLAG_HIDDEN}, pose_slot = GPU_NONE}

// Whether a row holds no instance (scene_absent): one that does is in a layer or of a viewmodel.
@(private)
instance_absent :: proc "contextless" (inst: Gpu_Instance) -> bool {return inst.meta == INSTANCE_ABSENT.meta}

// An instance that changed what it covers: the box of the frame before, then
// the one now.
@(private)
occluder_moved :: proc(s: ^Scene_State, index: u32, before, after: Gpu_Instance) {
	if instance_casts(before) {occluder_changed(s, index, before.bounds_min.xyz, before.bounds_max.xyz, instance_probes_see(before))}
	if instance_casts(after) {occluder_changed(s, index, after.bounds_min.xyz, after.bounds_max.xyz, instance_probes_see(after))}
}

// Whether an instance is drawn in the depth of the maps of the shadows and stops their rays.
@(private)
instance_casts :: proc "contextless" (inst: Gpu_Instance) -> bool {
	return inst.meta.w & (INSTANCE_FLAG_HIDDEN | INSTANCE_FLAG_BLENDED) == 0 && inst.meta.x & INSTANCE_UNSHADOWED == 0
}

// A light of the set that moved or changed its shape: what it shades is new.
@(private)
occluder_light_moved :: proc(s: ^Scene_State, light: u32) {
	o := &s.occluders
	for moved in o.lights[:min(o.light_count, LIGHT_MOVES_MAX)] {if moved == light {return}}
	if o.light_count < LIGHT_MOVES_MAX {o.lights[o.light_count] = light}
	o.light_count += 1
}

// Radiance history depends on both ends of an edit, even when the shadow
// rays are unchanged or no current light reaches the old volume.
@(private)
scattering_changed :: proc(o: ^Occluder_Changes, light: Gpu_Light) {
	if o.scatter_count > len(o.scatter) || light_shares_of(light).y == 0 {return}
	for sphere in o.scatter[:o.scatter_count] {if sphere == light.position_range {return}}
	if o.scatter_count < len(o.scatter) {o.scatter[o.scatter_count] = light.position_range}
	o.scatter_count += 1
}

// What changed of the occluders and the lights, as the shaders of the frame read it.
@(private)
frame_occluders :: proc(f: ^Gpu_Frame, o: ^Occluder_Changes) {
	lights := min(o.light_count, LIGHT_MOVES_MAX)
	f.moved = {u32(o.count), u32(lights), (MOVED_SUN if o.sun else 0) | (MOVED_LIGHTS_ALL if o.light_count > LIGHT_MOVES_MAX else 0), u32(o.scatter_count)}
	for sphere, i in o.scatter[:min(o.scatter_count, len(o.scatter))] {f.scatter_changes[i] = sphere}
	for box, i in o.boxes[:o.count] {
		f.moved_boxes[i] = {{box.low.x, box.low.y, box.low.z, transmute(f32)box.instance}, {box.high.x, box.high.y, box.high.z, 0}}
	}
	for light, i in o.lights[:lights] {f.moved_lights[i / 4][i % 4] = light}
}

// The light changed everywhere, and what rays meet with it.
scene_changed :: proc(s: ^Scene_State) {s.changes.all, s.changes.seen = true, true}

// The lights changed everywhere (the sun, the sky, how the probes gather
// them): what rays meet is where it was.
scene_relit :: proc(s: ^Scene_State) {s.changes.all = true}

// Wake the probes affected by a change in transmission. A bounded
// change casts a coloured shadow but cannot move a geometric hit.
frame_medium_changed :: proc(r: ^Renderer, bounds: ^mm.Aabb = nil) {
	if r == nil {return}
	if bounds == nil {
		scene_relit(&r.scene)
		return
	}
	low, high := origin_point(bounds.min, r.origin), origin_point(bounds.max, r.origin)
	for i in 0 ..< 3 {if !(low[i] >= -max(f32) && low[i] <= high[i] && high[i] <= max(f32)) {return}}
	radius := 0.5 * linalg.length(high - low)
	if radius >= LIGHT_CHANGE_WIDEST {
		scene_relit(&r.scene)
		return
	}
	scene_changed_near(&r.scene, 0.5 * (low + high), radius)
	occluder_changed(&r.scene, OCCLUDERS_MANY, low, high, false, true)
}

// The lights changed within `radius` of `center`.
scene_changed_near :: proc(s: ^Scene_State, center: Vec3, radius: f32) {
	if s.changes.all {return}
	light_changes_add(&s.changes, {center.x, center.y, center.z, radius}, LIGHT_CHANGE_NO_BOX)
}

// What a ray may meet changed in the box low to high, and the light with it
// as far as `reach` around the box. A box is listed also once the lights
// changed everywhere.
scene_changed_seen :: proc(s: ^Scene_State, low, high: Vec3, reach: f32) {
	if s.changes.all && s.changes.seen {return}
	center := (low + high) * 0.5
	light_changes_add(&s.changes, {center.x, center.y, center.z, linalg.length(high - low) * 0.5 + reach}, {{low.x, low.y, low.z, 0}, {high.x, high.y, high.z, 0}})
}

@(private = "file")
light_changes_add :: proc(c: ^Light_Changes, sphere: Vec4, box: [2]Vec4) {
	boxed :: proc(box: [2]Vec4) -> bool {return box[0].x <= box[1].x && box[0].y <= box[1].y && box[0].z <= box[1].z}
	if c.count < LIGHT_CHANGES_MAX {
		c.spheres[c.count], c.boxes[c.count] = sphere, box
		c.count += 1
		return
	}
	at, other, growth := -1, -1, max(f32)
	for i in 0 ..< c.count {
		if boxed(c.boxes[i]) != boxed(box) {continue}
		if grown := spheres_around(c.spheres[i], sphere).w - c.spheres[i].w; grown < growth {at, growth = i, grown}
	}
	sphere, box := sphere, box
	if at < 0 {
		for i in 0 ..< c.count {
			for j in i + 1 ..< c.count {
				if boxed(c.boxes[i]) != boxed(c.boxes[j]) {continue}
				if grown := spheres_around(c.spheres[i], c.spheres[j]).w - max(c.spheres[i].w, c.spheres[j].w); grown < growth {at, other, growth = i, j, grown}
			}
		}
		if other < 0 {c.all, c.seen = true, true; return}
		sphere, box, c.spheres[other], c.boxes[other] = c.spheres[other], c.boxes[other], sphere, box
	}
	// Past the widest, or not finite, it is everywhere; with a box among the
	// joined (always so when the other kind made room), what rays meet too.
	joined := spheres_around(c.spheres[at], sphere)
	if !(joined.w <= LIGHT_CHANGE_WIDEST) {
		c.all = true
		c.seen ||= boxed(box) || other >= 0
		return
	}
	c.spheres[at] = joined
	if boxed(box) {c.boxes[at] = {linalg.min(c.boxes[at][0], box[0]), linalg.max(c.boxes[at][1], box[1])}}
}

// The smallest sphere (center, radius) around spheres a and b.
@(private = "file")
spheres_around :: proc(a, b: Vec4) -> Vec4 {
	apart := linalg.length(b.xyz - a.xyz)
	if apart + b.w <= a.w {return a}
	if apart + a.w <= b.w {return b}
	radius := (apart + a.w + b.w) * 0.5
	center := a.xyz + (b.xyz - a.xyz) * ((radius - a.w) / apart)
	return {center.x, center.y, center.z, radius}
}

scene_changed_box :: proc(s: ^Scene_State, low, high: Vec3) {scene_changed_seen(s, low, high, 0)}

Scene_State :: struct {
	vertices:             [dynamic]u32, // the vertex pool (gpu_types.odin)
	indices:              [dynamic]u32, // the index pool
	meshes:               [dynamic]Mesh_Record,
	poses:                [dynamic]Pose_Slot,
	free_poses:           [dynamic]u32,
	pose_active:          [dynamic]Pose_Handle,
	skin_joints:          Skin_Pool(Skin_Joint),
	skin_influences:      Skin_Pool(Skin_Influence),
	morph_ranges:         Skin_Pool(Morph_Range),
	morph_deltas:         Skin_Pool(Morph_Delta),
	morph_weights:        Skin_Pool(Vec2),
	tangent_welds:        Skin_Pool([2]u32),
	tangent_accum:        rhi.Buffer,
	blas_nodes:           [dynamic]Gpu_Bvh_Node,
	blas_triangles:       [dynamic]Gpu_Bvh_Triangle,
	free_meshes:          [dynamic]u32,
	colors:               [dynamic]Pool_Range, // of the vertex pool, by Colors_Handle - 1; a count of 0 is free
	pool_regions:        [Mesh_Pool]base.Region, // CPU mirrors, committed with pool_room
	pool_free:           [Mesh_Pool][dynamic]Pool_Range,
	pool_dirty:          [Mesh_Pool][dynamic]Pool_Range,
	mesh_dirty:          [dynamic]Pool_Range,
	translucent:          [dynamic]Translucent, // each view puts its visible instances first
	decals:               [dynamic]Decal_Entry, // the decals of the scene, in the order they are drawn (decals.odin)
	decal_runs:           [dynamic]Decal_Run,   // its entries of one program in a row
	decals_stale:         bool, // an instance with a decal came, went or changed its mesh or materials, or the classes of rows did
	decal_emission:       bool, // a decal of the scene emits
	decal_batch_tables:   u64,  // the tables of the batches (Batches.tables) the list holds the slots of
	geometry_dirty:       bool,
	vertices_made:        u64, // times the vertex buffer was made again: what an extension wrote in it is gone
	primitive_revision:   u64, // sequence for mesh identities and page residency
	vertex_buffer:        rhi.Buffer,
	index_buffer:         rhi.Buffer,
	mesh_buffer:          rhi.Buffer,
	blas_node_buffer:     rhi.Buffer,
	blas_triangle_buffer: rhi.Buffer,
	geometry_staging:     [rhi.MAX_FRAMES_IN_FLIGHT + 1]rhi.Buffer, // one per frame in flight, which a frame writes while the GPU may still copy from that of the frame before, and the last for the copies waited for between frames
	pool_moves:           [Mesh_Pool]Pool_Move,
	pool_refused:         [Mesh_Pool]Pool_Refusal,
	migrating:            bool, // building native cuts while the software tracer still draws
	released:             u64, // bytes of meshes, batches, BLASes and textures let go: what the GPU refused may fit after
	refused:              Geometry_Refused,
	pool_bytes_max:       u64, // what the buffer of a pool may take, as if the GPU had no more; 0: what the GPU gives

	instances:            [dynamic]Gpu_Instance,
	instance_lists:       [dynamic][Instance_List]u32, // entry plus one in each list, 0 if absent
	instance_next:        [dynamic]i32,
	instance_prev:        [dynamic]i32, // the one before in the list of its mesh, -1 for the first: an instance leaves it at once
	instance_pose:        [dynamic]Pose_Handle, // parallel to instances; 0: static/unposed
	instance_pose_next:   [dynamic]i32, // intrusive list per Pose_Slot
	instance_pose_prev:   [dynamic]i32,
	overlays:             [dynamic]Instance_Overlays, // parallel to instances; never ray instances
	overlay_count:        int,
	writers:              [dynamic]Surface_Writer,
	materials:            [dynamic]Gpu_Material_Row, // the material table; row 0 is the default
	program_rows:         [POINTS_PROGRAM_CAPACITY]u32, // rows of the table of each Surface program, by id
	active_opaque_programs: [POINTS_PROGRAM_WORDS]u64, // opaque/masked Surface programs referenced by live non-hidden instances or batches
	active_gi_programs:     [POINTS_PROGRAM_WORDS]u64, // subset of active_opaque_programs that override diffuse/emissive GI output
	full_input_programs:    [POINTS_PROGRAM_WORDS]u64, // programs needing the full corner or row inputs
	active_opaque_count:    u32,
	active_gi_count:        u32,
	active_programs_dirty:  bool, // an instance shows other rows, values or mesh, or is hidden or shown: a move alone leaves the sets
	programs_used:        u32, // ids with rows there
	programs_arrived:     bool, // a program got its first row: the next frame asks for its pipelines (programs_ask)
	glass_arrived:        bool, // an instance with glass came: the next frame asks ahead for the pipelines of glass left for later (feature_ahead)
	programmed_rows:      u32, // rows with a Surface program
	mask_rows:            [POINTS_PROGRAM_CAPACITY]u32, // of program_rows, the masked ones
	mask_programmed:      u32, // how many mask_rows count
	mask_programs:        [abi.MASK_PROGRAM_SLOTS]u32, // the programs that cut their masked rows, by the slot of their raster bin (mask_programs_update)
	mask_program_count:   int,
	materials_dirty:      bool,                      // the whole table goes to the GPU
	material_ranges:      [dynamic]Pool_Range,       // else the rows that changed since the last upload
	material_capacity:    int,
	instance_keys:        [dynamic]Instance_Key,
	instance_revision:    u64, // counts the updates that gave an index another instance, or another number of them
	highlighted:          int,          // instances with a highlight level
	viewmodels:           [OWNER_SLOTS]f32, // the field of view of the viewmodel of each local slot (scene_set_viewmodels)
	viewmodel_instances:  [dynamic]Viewmodel_Instance, // viewmodel.odin
	viewmodel_cameras:    [OWNER_SLOTS]Camera, // of each local slot, the camera its viewmodel is placed for in this frame
	viewmodel_list:       rhi.Buffer, // the count and the instances of the viewmodel of the view being recorded (viewmodel_list)
	viewmodel_list_words: [dynamic]u32,
	displaced:            map[Instance_Key]Pose_Handle, // the displaced Pose_Slots of unposed instances whose material programs move their vertices (displace.odin)
	displaced_stale:      bool, // an instance may need a pose it lacks or have one it no longer needs: displaced_reconcile
	material_users:       [dynamic]Material_Users,
	material_links:       [dynamic]Material_Link,
	material_free:        u32,
	material_link_count:  int,
	material_versions:    [dynamic]u32, // of each row of the table, counted up whenever its values change
	material_epoch:       u64, // counted up whenever a row of the table changes values (materials_epoch)
	tlas_nodes:           [dynamic]Gpu_Bvh_Node,
	tlas_refs:            [dynamic]u32,
	tlas_off:             bool, // rays are traced by hardware: the tree of the instances is not kept, and stays stale until they are not
	tlas_items:           [dynamic]mm.Aabb,
	tlas_scratch:         [dynamic]mm.Aabb,         // the items of the instances and of the batches rays meet, while the tree is built
	tlas_scratch_refs:    [dynamic]u32,             // the reference of each of them
	hw_instances:         [dynamic]rhi.Tlas_Instance, // of the native TLAS, one by instance; their BLAS when it is built (tlas_instances_record)
	instances_dirty:      bool,
	alone:                [dynamic]u32, // instances to keep out of the batches that stand in for others, since engine/render last looked (scene_instance_alone)
	touched:              [dynamic]u64, // a bit by instance that goes to the GPU alone: changed since the last upload, or drawn in motion by it
	touched_count:        int,
	hidden_count:         int,          // instances of the set that are hidden, those absent too
	absent_count:         int,          // rows that hold no instance (scene_absent)
	absent_first:         u32,          // the first of them
	tlas_nodes_dirty:     bool,         // the nodes changed and the instances did not: a move
	tlas_refs_dirty:      bool,         // with them, their references: the tree was built again
	tlas_cost:            f32,          // of the tree when it was built: tlas_refit
	tlas_stale:           bool,         // instances came or went: the tree is built again before the frame uploads it (tlas_settle)
	tlas_moved:           bool,         // boxes changed: the tree is refit before the frame uploads it
	ray_builds:           Ray_Builds,   // of the frame so far, which update_stats takes
	instance_capacity:    int,
	candidate_capacity:   int, // of the candidates: one per instance and per slot of a batch, then one per group of slots
	tlas_node_capacity:   int,
	tlas_ref_capacity:    int,
	tlas_node_count:      int, // nodes of the tree in tlas_nodes
	instance_buffer:      rhi.Buffer,
	material_buffer:      rhi.Buffer,
	tlas_node_buffer:     rhi.Buffer,
	tlas_ref_buffer:      rhi.Buffer,
	cull_state_buffer:    rhi.Buffer, // Gpu_Cull_State of the view being culled: the draws of its phases and what its passes count
	chunk_buffer:         rhi.Buffer, // the chunks the instance pass hands the cluster pass
	visible_buffer:       rhi.Buffer, // the visible clusters of both phases by raster bin, which their draws read, with their programs: a region of visible_stride of them for the view, then one for each nested view of the most a view had
	visible_regions:      u32,
	visible_offset:       u64, // bytes to the region of the camera being recorded
	depth_buckets:        rhi.Buffer, // of each phase and tested raster bin, its clusters of each depth bucket, then where they start (cull_bins.comp); then the same of the triangles listed of them (raster_lists.slang)
	listed_buffer:        rhi.Buffer, // and as the cull listed them, with their bins
	raster_entries:       rhi.Buffer, // what each keeps between the passes that list its triangles for the raster (abi.RASTER_ENTRY_WORDS)
	visible_moved:        rhi.Buffer, // per-cluster hook values and a bounded stream of world positions
	raster_vertices:      rhi.Buffer, // the vertices the raster of the visibility target draws of them (raster_vertices.comp)
	raster_indices:       rhi.Buffer, // the triangles of them it draws, three of those vertices each (raster_triangles.comp)
	raster_ids:           rhi.Buffer, // and the word the visibility target names each by
	cluster_candidate_buffer: rhi.Buffer, // the clusters phase 0 found hidden

	shadow_groups:        rhi.Buffer, // the groups of slots of the batches the pass by batch of the cull of the maps of the shadows lists for each map
	shadow_chunks:        rhi.Buffer, // the chunks the instance pass of that cull hands its cluster pass
	shadow_entries:       rhi.Buffer, // the clusters each map of the shadows draws (shadow_cull.slang)
	shadow_raster_entries: rhi.Buffer, // what each keeps between the passes that list its triangles for the raster (abi.RASTER_ENTRY_WORDS)
	program_entries:      rhi.Buffer, // of the visible clusters, the rows of the slots of the programs that place theirs, then the entries of a round of each (raster_programs.comp)
	shadow_program_entries: rhi.Buffer, // and of the clusters the maps of the shadows draw
	cull_capacity:        [Cull_List]u32, // of those lists, in entries
	raster_share:         [2]u32, // of the vertices and the triangles of the raster, what a round of a view takes: the share of its own need, whatever a round of the maps grew them to
	raster_shadow_until:  u64, // first frame that can return to one atlas round
	raster_view_until:    u64, // first frame whose views can leave out the rounds for what finds no room (raster_view_open)
	raster_shadow_wanted: [2]u32, // peak since the capacity marks were set
	draws:                rhi.Buffer, // rhi.Draw_Indirect of each entry of the passes of the view drawn last that draw instances by themselves (cluster_draws.odin)
	draws_capacity:       u32, // of it, in draws
	draws_wanted:         u32, // the most a view asked for: it grows to it
	draw_clusters:        rhi.Buffer, // the clusters those draws draw (cluster_draws.comp)
	draw_clusters_capacity: u32, // of it, in clusters
	draw_clusters_wanted: u32, // the most a view asked for since the marks were set: it grows to it
	cull_wanted:          [Cull_List]u32, // what a frame that dropped asked for since the marks were set (renderer_capacity_marks_set): they grow to it
	candidate_buffer:     rhi.Buffer, // per instance and slot of a batch: rejected by the phase 0 occlusion test; then the groups of slots the cull lists
	batch:                Batch_State,
	tlas:                 rhi.Accel,
	tlas_capacity:        u32,
	tlas_members:         [dynamic]Tlas_Member,
	tlas_instance_buffer: rhi.Buffer, // rhi.Tlas_Instance of the native TLAS, tlas_capacity: those of the scene, then of the batches rays meet
	tlas_dirty:           bool,

	lights:               [dynamic]Gpu_Light,
	light_tree:           [dynamic]Gpu_Light_Node, // the lights by groups of neighbors (light_tree.odin)
	light_keys:           [dynamic]Light_Key,
	light_leaves:         [dynamic]u32, // of each light, its leaf in light_tree, or LIGHT_TREE_NONE
	light_shadowless:     [dynamic]bool, // of each light, whether it casts no shadows (Light_Desc.shadowless)
	light_tree_cost:      f64,          // of the tree now (light_tree_cost)
	light_tree_built:     f64,          // of the tree when it was built
	light_capacity:       int,
	dynamic_light_capacity: int, // lights the tail of light_buffer holds after its header, past light_capacity (frame_dynamic_lights)
	dynamic_grid:         bool, // the grid of those lights after them (dynamic_lights_grid) starts empty
	light_tree_capacity:  int,
	light_buffer:         rhi.Buffer,
	light_tree_buffer:    rhi.Buffer,
	light_grid:           Light_Grid,
	light_grid_buffer:    rhi.Buffer,
	light_grid_lists:     rhi.Texture, // R32 uint: the lists of the lights that cast no shadows of its cells (light_lists.slang)
	light_grid_list_rows: u32,         // of light_grid_lists, of LIGHT_GRID_LIST_WIDTH words
	light_grid_stale:     bool, // a light changed since the grid was placed
	light_grid_placed:    u64,  // counts the times the grid was placed
	light_grid_dirty:     bool, // the grid was placed again and the GPU fills it in the next frame (light_grid_record)
	lights_dirty:         bool,               // every light and node goes to the GPU
	light_ranges:         [dynamic]Pool_Range, // else the lights that changed since the last upload
	light_node_ranges:    [dynamic]Pool_Range, // and the nodes of the tree
	lights_changed:       bool, // a light came, went or changed since the last frame began
	lights_stale:         bool, // lights came, went or took another kind: the tree is built again (scene_lights_settle)
	light_refits:         int,  // lights refit one by one since the frame began
	light_flux:           f32,  // of the lights the probe volume holds, when they last changed (blackout.odin)
	flux_seen:            f32,  // of the whole scene in the frame before
	lights_scale:         f32,  // render units per nit the lights are in: the light scale, or the one before a world started without light
	light_revision:       u64,  // counts the sets of lights: an index means the same light while it holds
	light_scale:          f32,  // render units per nit (light_scale_of)
	light_key:            f32,  // what the strongest local light gives a white surface a metre away that faces it, nits
	exposure:             Exposure, // of the views whose camera has no exposure of its own (Exposure.own)
	display:              Display_Transform, // of every view of the scene (scene_set_display)
	indirect:             f32,      // what multiplies the light of the probe volume where the views take it (scene_set_indirect)
	changes:              Light_Changes, // where the light of the world changed since the GI last looked
	occluders:            Occluder_Changes, // what casts shadows and changed since the last frame drew the scene
	sun:                  Sun_Desc,
	environment:          Environment,

	bounds_min:           Vec3,
	bounds_max:           Vec3,
	has_bounds:           bool,
	bounds_stale:         bool, // instances came, went, moved or hid: bounds_settle updates bounds_min/max once
	triangle_total:       u64,
	ray_cut_eye:          Vec3, // where the eye was when the cuts rays trace were chosen (ray_cuts_update)
	ray_cut_frame:        u64,  // and the frame
	ray_cuts_stale:       bool, // the instances changed since
	tested_stale:         bool, // a row changed how rays see it since the meshes were laid out by the slots their rows test (meshes_tested_update)
	pages:                Pages_State, // the region of the pages of streamed meshes
	uploads:              Geometry_Uploads, // meshes whose geometry goes to the GPU over frames (geometry_uploads.odin)
}

// The tables of the scene grow in the allocator of the renderer. False
// without memory for the lists of a fixed size.
scene_init :: proc(r: ^Renderer) -> bool {
	s := &r.scene
	a := r.allocator
	// A GPU pool can grow to one storage binding. Its mirror grows in place,
	// without moving a scene worth of words for the inputs of one BLAS.
	pools_ok := true
	if r.device != nil {
		words := int(min(rhi.device_info(r.device).max_storage_range / 4, u64(max(u32))))
		v, i, n: bool
		s.vertices, v = base.region_dynamic(&s.pool_regions[.Vertex], u32, words)
		s.indices, i = base.region_dynamic(&s.pool_regions[.Index], u32, words)
		nodes := words * size_of(u32) / size_of(Gpu_Bvh_Node)
		s.blas_nodes, n = base.region_dynamic(&s.pool_regions[.Node], Gpu_Bvh_Node, nodes)
		pools_ok = v && i && n
	} else {
		s.vertices = make([dynamic]u32, a)
		s.indices = make([dynamic]u32, a)
		s.blas_nodes = make([dynamic]Gpu_Bvh_Node, a)
	}
	s.meshes = make([dynamic]Mesh_Record, a)
	s.poses = make([dynamic]Pose_Slot, a)
	s.free_poses = make([dynamic]u32, a)
	s.pose_active = make([dynamic]Pose_Handle, a)
	skin_pool_init(&s.skin_joints, a)
	skin_pool_init(&s.skin_influences, a)
	skin_pool_init(&s.morph_ranges, a)
	skin_pool_init(&s.morph_deltas, a)
	skin_pool_init(&s.morph_weights, a)
	skin_pool_init(&s.tangent_welds, a)
	s.blas_triangles = make([dynamic]Gpu_Bvh_Triangle, a)
	s.free_meshes = make([dynamic]u32,a)
	s.colors = make([dynamic]Pool_Range,a)
	s.pages.streamed = make([dynamic]u32, a)
	s.light_scale, s.lights_scale = 1, 1
	s.indirect = 1
	for &ranges in s.pool_free {ranges=make([dynamic]Pool_Range,a)}
	for &ranges in s.pool_dirty {ranges=make([dynamic]Pool_Range,a)}
	s.mesh_dirty=make([dynamic]Pool_Range,a)
	s.translucent = make([dynamic]Translucent, a)
	s.decals = make([dynamic]Decal_Entry, a)
	s.decal_runs = make([dynamic]Decal_Run, a)
	s.instances = make([dynamic]Gpu_Instance, a)
	s.instance_lists = make([dynamic][Instance_List]u32, a)
	s.instance_next=make([dynamic]i32,a)
	s.instance_prev=make([dynamic]i32,a)
	s.instance_pose=make([dynamic]Pose_Handle,a)
	s.instance_pose_next=make([dynamic]i32,a)
	s.instance_pose_prev=make([dynamic]i32,a)
	s.overlays = make([dynamic]Instance_Overlays, a)
	s.writers = make([dynamic]Surface_Writer, a)
	s.materials = make([dynamic]Gpu_Material_Row, a)
	errors: [3]mem.Allocator_Error
	s.material_ranges, errors[0] = make([dynamic]Pool_Range, 0, MATERIAL_RANGES_MAX + 1, a)
	s.instance_keys = make([dynamic]Instance_Key, a)
	s.displaced = make(map[Instance_Key]Pose_Handle, a)
	s.material_users = make([dynamic]Material_Users, a)
	s.material_links = make([dynamic]Material_Link, a)
	s.material_versions = make([dynamic]u32, a)
	s.tlas_nodes = make([dynamic]Gpu_Bvh_Node, a)
	s.tlas_refs = make([dynamic]u32, a)
	s.tlas_items = make([dynamic]mm.Aabb, a)
	s.tlas_scratch = make([dynamic]mm.Aabb, a)
	s.tlas_scratch_refs = make([dynamic]u32, a)
	batches_init(r)
	s.touched = make([dynamic]u64, a)
	s.alone = make([dynamic]u32, a)
	s.hw_instances = make([dynamic]rhi.Tlas_Instance, a)
	s.tlas_members = make([dynamic]Tlas_Member, a)
	s.lights = make([dynamic]Gpu_Light, a)
	s.light_tree = make([dynamic]Gpu_Light_Node, a)
	s.light_keys = make([dynamic]Light_Key, a)
	s.light_leaves = make([dynamic]u32, a)
	s.light_shadowless = make([dynamic]bool, a)
	// A refit adds a path of the tree before the ranges are counted.
	s.light_ranges, errors[1] = make([dynamic]Pool_Range, 0, LIGHT_RANGES_MAX + LIGHT_TREE_DEPTH + 1, a)
	s.light_node_ranges, errors[2] = make([dynamic]Pool_Range, 0, LIGHT_RANGES_MAX + LIGHT_TREE_DEPTH + 1, a)
	return pools_ok && errors == {}
}

// ---------------------------------------------------------------- materials

MATERIAL_RANGES_MAX :: 64 // rows that go to the GPU in ranges; past them the whole table goes

// Whether a row (its alpha_mode) is drawn over the lit scene by the passes of
// the blends, out of the visibility pass, the maps of the shadows and rays.
@(private)
alpha_blended :: proc "contextless" (mode: u32) -> bool {
	return mode <= u32(max(asset.Alpha_Mode)) && asset.alpha_blended(asset.Alpha_Mode(mode))
}

// Whether a row is drawn apart from the opaque scene: blended, or a decal
// (decals.odin). Out of the visibility pass, the maps of the shadows and rays.
@(private)
alpha_apart :: proc "contextless" (mode: u32) -> bool {
	return alpha_blended(mode) || mode == u32(asset.Alpha_Mode.Decal)
}

// A row of the table but for where its maps are placed.
@(private = "file")
gpu_material_values :: proc(r: ^Renderer, m: Material_Desc) -> Gpu_Material_Row {
	mode, opacity := m.alpha_mode, clamp(m.opacity, 0, 1)
	// Only glass lets light through: a cut-out or an additive surface has none.
	transmission := clamp(m.transmission, 0, 1) if mode == .Opaque || mode == .Blend else 0
	// The opacity of an opaque material is not its coverage: its glass covers whole.
	if transmission > 0 && mode == .Opaque {mode, opacity = .Blend, 1}
	result := Gpu_Material_Row{
		shared = {
			base_color = m.base_color, opacity = opacity,
			emission = m.emission, normal_scale = m.normal_scale,
			roughness = clamp(m.roughness, 0, 1), metallic = clamp(m.metallic, 0, 1),
			occlusion_strength = clamp(m.occlusion_strength, 0, 1), alpha_cutoff = clamp(m.alpha_cutoff, 0, 1),
			specular_color = linalg.clamp(m.specular_color, 0, 1), specular_factor = m.specular_factor,
			transmission = transmission, ior = max(m.ior, 1), thickness = max(m.thickness, 0), attenuation_distance = max(m.attenuation_distance, 0),
			attenuation_color = {clamp(m.attenuation_color.x, 0, 1), clamp(m.attenuation_color.y, 0, 1), clamp(m.attenuation_color.z, 0, 1)},
			alpha_mode = u32(mode), emission_mode = u32(m.emission_mode), program_id = m.program_id,
			two_sided = 1 if m.two_sided else 0,
		},
		custom_params = m.custom_params,
	}
	if transmission > 0 && m.thickness > 0 {result.volume.scatter = linalg.clamp(m.scatter_color, 0, 1)}
	if m.clear_exit {result.volume.flags |= abi.MATERIAL_CLEAR_EXIT}
	if mode == .Decal {
		order := u32(u16(i16(clamp(m.decal.order, i32(min(i16)), i32(max(i16))))))
		result.volume.flags |= u32(transmute(u8)(m.decal.writes & asset.DECAL_WRITES_ALL)) << abi.MATERIAL_DECAL_SHIFT | order << abi.MATERIAL_DECAL_ORDER_SHIFT
	}
	info := m.info
	layers := asset.material_layers(&info)
	// Only mirai_surface_standard inherits the row's subsurface weight.
	// A program starting from the default can still supply its own weight.
	if m.program_id != 0 {
		for program in renderer_programs(r) {
			if program.id != m.program_id || program.domain != .Surface {continue}
			if !program.standard {layers -= {.Subsurface}}
			// The row says unlit of its material alone: a program says it of each point.
			layers += program.layers - {.Unlit}
			if .Time in program.reads {result.volume.flags |= abi.MATERIAL_PROGRAM_CHANGING}

			if program.gi {result.volume.flags |= abi.MATERIAL_PROGRAM_GI}
			if program.vertex.declared {result.volume.flags |= abi.MATERIAL_PROGRAM_VERTEX}
			if program.vertex.declared && .Time in program.vertex.reads {result.volume.flags |= abi.MATERIAL_PROGRAM_VERTEX_TIMED}
		}
	}
	result.layers = transmute(u32)layers
	// The blocks of the layers it does not hold too: those an instance gives a weight take the rest from them.
	c, f, d, u := m.coat, m.fuzz, m.diffuse_transmission, m.subsurface
	result.coat = {color = linalg.clamp(c.color, 0, 1), weight = clamp(c.weight, 0, 1), roughness = clamp(c.roughness, 0, 1), ior = max(c.ior, 1), normal_scale = c.normal_scale}
	result.fuzz = {color = linalg.clamp(f.color, 0, 1), weight = clamp(f.weight, 0, 1), roughness = clamp(f.roughness, 0, 1)}
	result.anisotropy = {amount = clamp(m.anisotropy.amount, 0, 1), rotation = {math.cos(m.anisotropy.rotation), math.sin(m.anisotropy.rotation)}}
	result.diffuse_transmission = {color = linalg.clamp(d.color, 0, 1), weight = clamp(d.weight, 0, 1)}
	result.subsurface = {color = linalg.clamp(u.color, 0, 1), weight = clamp(u.weight, 0, 1), radius = clamp(u.radius, 0, asset.MATERIAL_SUBSURFACE_RADIUS_MAX)}
	result.stylized = {shade = linalg.clamp(m.stylized.shade, 0, 1), softness = clamp(m.stylized.softness, 0, 1)}
	for texture, kind in m.textures {result.textures[kind] = texture_index(r, texture)}
	if !material_mask_own(m) {result.textures[.Mask] = result.textures[.Base_Color]}
	// The usual packing of glTF: occlusion in the red of the metallic-roughness
	// texture. Placed the same way, the shader reads it from that sample.
	maps := m.maps
	placed := asset.material_maps(&maps)
	if packed := m.textures[.Occlusion]; packed != 0 && packed == m.textures[.Metallic_Roughness] && placed[.Occlusion] == placed[.Metallic_Roughness] {
		result.textures[.Occlusion] = GPU_OCCLUSION_PACKED
	}
	return result
}

// Whether a material has a mask map of its own; without one its mask is its
// base color map, placed the same way.
@(private = "file")
material_mask_own :: proc "contextless" (m: Material_Desc) -> bool {return m.textures[.Mask] != 0 || m.maps.mask.texture != {}}

@(private)
gpu_material :: proc(r: ^Renderer, m: Material_Desc) -> Gpu_Material_Row {
	result := gpu_material_values(r, m)
	maps := m.maps
	if !material_mask_own(m) {maps.mask = maps.base_color}
	for transform, kind in asset.material_maps(&maps) {
		// rotation * (scale * uv) + offset, as one matrix and one offset.
		sine, cosine := math.sin(transform.rotation), math.cos(transform.rotation)
		scale := transform.scale
		result.map_transforms[kind] = {
			linear = {cosine * scale.x, -sine * scale.y, sine * scale.x, cosine * scale.y},
			offset = transform.offset,
			uv_set = transform.uv_set,
			ray_lod = 0.5 * math.log2(max(abs(scale.x * scale.y), 1e-12)),
		}
	}
	return result
}

// Counts up whenever a row of the material table takes other values. What an
// instance shows of a row in place of it (the values it gives, instance_own_give)
// is a copy of the row as it was given: whoever gives those values gives them
// again when this changed.
materials_epoch :: proc "contextless" (r: ^Renderer) -> u64 {return r.scene.material_epoch}

// Replaces the material table: materials[i] becomes row i + 1, and row 0 stays
// the default material. Vertices and instances name rows, so while meshes are
// resident the table only grows or changes the values of its rows. Only the
// rows whose values differ go to the GPU, with the next frame, and they keep
// the TLAS, the light list and the BLASes but those of the meshes whose slots
// a row starts or stops testing (meshes_tested_update). False without
// memory for the rows: the table stays as it was.
materials_set :: proc(r: ^Renderer, materials: []Material_Desc) -> bool {
	s := &r.scene
	// Rows that vertices may still name keep existing, as the default material.
	rows := max(len(s.materials), len(materials) + 1)
	if !materials_grow(r, rows) {return false}
	changes: Material_Changes
	for row in 1 ..< rows {
		material_store(s, u32(row), gpu_material(r, materials[row - 1] if row <= len(materials) else DEFAULT_MATERIAL), &changes)
	}
	materials_changed(r, changes)
	return true
}

// Gives some rows of the table the values they have in materials, as
// materials_set reads it: row n takes materials[n - 1]. The other rows are
// not looked at. False without memory for the rows: the table stays as it was.
materials_update :: proc(r: ^Renderer, materials: []Material_Desc, rows: []u32) -> bool {
	s := &r.scene
	last := 0
	for row in rows {if row > 0 && int(row) <= len(materials) {last = max(last, int(row))}}
	if !materials_grow(r, last + 1) {return false}
	changes: Material_Changes
	for row in rows {
		if row == 0 || int(row) > len(materials) {continue}
		material_store(s, row, gpu_material(r, materials[row - 1]), &changes)
	}
	materials_changed(r, changes)
	return true
}

// What some rows that changed values change for the rest of the scene.
@(private = "file")
Material_Changes :: struct {
	rows, relight, reclassify: u32, // heads of changed rows and affected instance lists
	class, reached:            bool,
}

@(private = "file")
material_mark :: proc(s: ^Scene_State, changes: ^Material_Changes, row: u32, lit, class: bool) {
	if !lit && !class {return}
	// A list head holds index + 1. The next link holds head + 1 so that
	// even the last member is marked while waiting for the other rows.
	push :: proc(head, next: ^u32, index: u32) {
		if next^ != 0 {return}
		next^, head^ = head^ + 1, index + 1
	}
	users := &s.material_users[row]
	if lit {push(&changes.rows, &users.lit, row)}
	changes.class ||= class
	for at := users.first; at != 0; {
		link := s.material_links[at - 1]
		lists := &s.instance_lists[link.instance]
		if lit {push(&changes.relight, &lists[.Relight], link.instance)}
		if class {push(&changes.reclassify, &lists[.Reclassify], link.instance)}
		at = link.next
	}
}

// The table holds at least rows rows: the new ones are the default material.
// False without memory for them, with the error set and the table as it was.
@(private = "file")
materials_grow :: proc(r: ^Renderer, rows: int) -> bool {
	s := &r.scene
	if len(s.materials) >= rows {return true}
	if rows > cap(s.materials) && reserve(&s.materials, max(rows, 2 * cap(s.materials))) != nil ||
	   resize(&s.material_users, rows) != nil || resize(&s.material_versions, rows) != nil {
		set_error(r, "material table of %d rows: out of memory", rows)
		return false
	}
	if len(s.materials) == 0 {
		append(&s.materials, gpu_material(r, DEFAULT_MATERIAL))
		s.materials_dirty = true
	}
	for len(s.materials) < rows {
		material_range_add(s, u32(len(s.materials)))
		append(&s.materials, gpu_material(r, DEFAULT_MATERIAL))
	}
	return true
}

// One row takes a value. Equal values change nothing; other ones go to the
// GPU alone, as a range of the table.
@(private = "file")
material_store :: proc(s: ^Scene_State, row: u32, value: Gpu_Material_Row, changes: ^Material_Changes) {
	held := &s.materials[row]
	if held^ == value {return}
	material_mark(s, changes, row, material_lit(held^) != material_lit(value), material_class(held^) != material_class(value))
	changes.reached ||= value.volume.flags & abi.MATERIAL_PROGRAM_VERTEX != 0 && held.custom_params != value.custom_params
	if held.program_id != value.program_id || held.alpha_mode != value.alpha_mode {
		program_rows_count(s, held^, false)
		program_rows_count(s, value, true)
	}
	held^ = value
	if int(row) < len(s.material_versions) {s.material_versions[row] += 1}
	s.material_epoch += 1
	material_range_add(s, row)
}

@(private = "file")
program_rows_count :: proc(s: ^Scene_State, row: Gpu_Material_Row, added: bool) {
	program := row.program_id
	if program == 0 {return}
	if added {s.programmed_rows += 1} else {s.programmed_rows -= 1}
	if program >= POINTS_PROGRAM_CAPACITY {return}
	if added {s.program_rows[program] += 1} else {s.program_rows[program] -= 1}
	if row.alpha_mode == u32(asset.Alpha_Mode.Mask) {
		if added {s.mask_rows[program] += 1;s.mask_programmed += 1} else {s.mask_rows[program] -= 1;s.mask_programmed -= 1}
	}
	if s.program_rows[program] == (1 if added else 0) {
		if added {s.programs_used += 1} else {s.programs_used -= 1}
		s.programs_arrived ||= added
	}
}

// Past MATERIAL_RANGES_MAX ranges the whole table goes, which costs less.
@(private = "file")
material_range_add :: proc(s: ^Scene_State, row: u32) {
	if s.materials_dirty {return}
	if len(s.material_ranges) == MATERIAL_RANGES_MAX {
		s.materials_dirty = true
		clear(&s.material_ranges)
		return
	}
	range_add(&s.material_ranges, {row, 1})
}

@(private)
material_users_unlink :: proc(s: ^Scene_State, index: u32) {
	first := &s.instance_lists[index][.Materials]
	for first^ != 0 {
		at := first^
		link := &s.material_links[at - 1]
		if link.prev == 0 {s.material_users[link.row].first = link.next} else {s.material_links[link.prev - 1].next = link.next}
		if link.next != 0 {s.material_links[link.next - 1].prev = link.prev}
		first^, link.own, s.material_free = link.own, s.material_free, at
		s.material_link_count -= 1
	}
}

// scene_update reserved one link per slot and overlay before writing.
@(private = "file")
material_users_link :: proc(s: ^Scene_State, index: u32) {
	add :: proc(s: ^Scene_State, index, row: u32) {
		head := &s.material_users[row].first
		own := &s.instance_lists[index][.Materials]
		at := s.material_free
		if at != 0 {
			s.material_free = s.material_links[at - 1].own
		} else {
			append(&s.material_links, Material_Link{})
			at = u32(len(s.material_links))
		}
		if head^ != 0 {s.material_links[head^ - 1].prev = at}
		s.material_links[at - 1] = {row = row, instance = index, next = head^, own = own^}
		head^, own^ = at, at
		s.material_link_count += 1
	}
	inst := &s.instances[index]
	mesh := &s.meshes[inst.meta.x & INSTANCE_MESH_MASK]
	palette := instance_slots(s, inst.material_values)
	for packed in s.indices[mesh.slot_word:][:mesh.slot_count] {
		add(s, index, instance_row(packed, inst.meta.y, palette))
	}
	for layer in s.overlays[index].entries[:s.overlays[index].count] {
		if layer.enabled {add(s, index, u32(layer.material))}
	}
}

// The row of the table a material word of a mesh names in an instance: its
// slot in the palette of the instance (instance_slots), else the material
// that replaces those of the mesh (GPU_NONE: none), else the row of the word.
@(private)
instance_row :: #force_inline proc "contextless" (packed, material: u32, palette: []u32) -> u32 {
	slot := packed >> 24
	if slot > 0 && int(slot) <= len(palette) && palette[slot - 1] != 0 {return palette[slot - 1] - 1}
	if material != GPU_NONE {return material}
	return packed & 0xffffff
}

// What the light of the world sees of a row: all of it but what only a view
// reads, the strength of its occlusion and, without a program, its normal map,
// which the diffuse rays of the GI average away.
@(private = "file")
material_lit :: proc "contextless" (row: Gpu_Material_Row) -> Gpu_Material_Row {
	seen := row
	seen.occlusion_strength = 0
	if seen.program_id == 0 {
		seen.normal_scale = 0
		seen.textures[.Normal] = GPU_NONE
		seen.map_transforms[.Normal] = {}
	}
	return seen
}

// What of a row decides how the instances that show it are traced and drawn (instance_alpha).
@(private = "file")
Material_Class :: struct {
	alpha_mode, program_id, layers: u32,
	transmissive, solid:            bool,
	decal:                          u32, // what a decal writes and its order
}

@(private = "file")
material_class :: proc "contextless" (row: Gpu_Material_Row) -> Material_Class {
	return {
		alpha_mode = row.alpha_mode, program_id = row.program_id, layers = row.layers,
		transmissive = row.transmission > 0, solid = row.transmission > 0 && row.thickness > 0,
		decal = row.volume.flags >> abi.MATERIAL_DECAL_SHIFT,
	}
}

// Grows the table with the default material up to row, as the slots of a mesh that name rows past it ask.
// False without memory for them, with the error set and the table as it was.
@(private)
materials_reach :: proc(r: ^Renderer, row: u32) -> bool {
	return materials_grow(r, int(row) + 1)
}

@(private = "file")
materials_changed :: proc(r: ^Renderer, changes: Material_Changes) {
	s := &r.scene
	for at := changes.relight; at != 0; {
		i := at - 1
		next := &s.instance_lists[i][.Relight]
		at, next^ = next^ - 1, 0
		inst := &s.instances[i]
		if inst.meta.w & INSTANCE_FLAG_HIDDEN == 0 {
			scene_changed_seen(s, inst.bounds_min.xyz, inst.bounds_max.xyz, LIGHT_CHANGE_REACH)
		}
	}
	if changes.rows != 0 {
		for light in s.lights {
			if row, rect := light_emission_row(light); rect && int(row) < len(s.materials) && s.material_users[row].lit != 0 {
				scene_changed_near(s, light.position_range.xyz, light.position_range.w)
			}
		}
		for &record in s.batch.records {
			if record.filled || !batch_drawable(r, &record) {continue}
			desc := &record.desc
			mesh := &s.meshes[desc.mesh]
			material := u32(desc.material) if desc.material != 0 && int(desc.material) < len(s.materials) else GPU_NONE
			slots := desc.slot_materials
			for &row in slots {if row > u32(len(s.materials)) {row = 0}}
			for packed in s.indices[mesh.slot_word:][:mesh.slot_count] {
				row := instance_row(packed, material, slots[:min(int(mesh.slot_count), len(slots))])
				if s.material_users[row].lit != 0 {
					batch_changed_near(r, &record)
					break
				}
			}
		}
		for at := changes.rows; at != 0; {
			next := &s.material_users[at - 1].lit
			at, next^ = next^ - 1, 0
		}
	}
	if changes.class {
		s.decals_stale, s.active_programs_dirty = true, true
		for at := changes.reclassify; at != 0; {
			i := at - 1
			next := &s.instance_lists[i][.Reclassify]
			at, next^ = next^ - 1, 0
			instance_classify(s, i)
		}
		s.displaced_stale, s.tested_stale, s.geometry_dirty = true, true, true
	}
	// The rows of the batches take the classes of their materials, and the
	// reach of their functions vertex, when they are built.
	if changes.class || changes.reached {s.batch.built = false}
}

// The texture of the table at `entry` goes: what rays meet changes around
// what shows a row whose light reads it (material_lit), in a map or in a
// texture of its program, as when that row changes. The next texture added
// may take its handle under the same rows.
@(private)
materials_texture_gone :: proc(r: ^Renderer, entry: u32) {
	changes: Material_Changes
	for row, i in r.scene.materials {
		seen := material_lit(row)
		reads := program_names_texture(r, &seen, entry)
		for texture in seen.textures {reads ||= texture == entry}
		if !reads {continue}
		material_mark(&r.scene, &changes, u32(i), true, false)
	}
	materials_changed(r, changes)
}

// Both lists have room for every instance. An edit can keep its slot even
// when the payload changes. Only removal moves another instance.
@(private)
instance_lists_set :: proc(s: ^Scene_State, index: u32, a: Instance_Alpha) {
	listed :: proc(s: ^Scene_State, list: ^[dynamic]$T, which: Instance_List, entry: T, wanted: bool) {
		slot := &s.instance_lists[entry.instance][which]
		switch {
		case wanted && slot^ != 0:
			list[slot^ - 1] = entry
		case wanted:
			append(list, entry)
			slot^ = u32(len(list))
		case slot^ != 0:
			i := slot^ - 1
			unordered_remove(list, i)
			if int(i) < len(list) {s.instance_lists[list[i].instance][which] = slot^}
			slot^ = 0
		}
	}
	inst := &s.instances[index]
	shown := inst.meta.w & INSTANCE_FLAG_HIDDEN == 0
	listed(s, &s.writers, .Writers, Surface_Writer{index, a.needs}, shown && a.needs != {})
	entry := a.translucent
	entry.instance, entry.mesh = index, inst.meta.x & INSTANCE_MESH_MASK
	entry.water = inst.meta.x & INSTANCE_WATER != 0 && entry.slots == 1 && entry.glass && entry.medium != 0 && s.meshes[entry.mesh].flags & MESH_FLAG_CLOSED == 0
	listed(s, &s.translucent, .Translucent, entry, shown && a.blended)
	s.glass_arrived ||= shown && a.blended && entry.glass
}

// The instances that reflect and those with glass, and how rays see each, from
// their materials and whether they are hidden.
@(private = "file")
instances_classify :: proc(s: ^Scene_State) {
	s.decals_stale = true
	s.active_programs_dirty = true
	clear(&s.translucent)
	clear(&s.writers)
	for _, i in s.instances {
		s.instance_lists[i][.Writers], s.instance_lists[i][.Translucent] = 0, 0
		instance_classify(s, u32(i))
	}
	overlay_count_update(s)
}

@(private)
instance_classify :: proc(s: ^Scene_State, i: u32) {
	inst := &s.instances[i]
	if instance_absent(inst^) || int(inst.meta.x & INSTANCE_MESH_MASK) >= len(s.meshes) {return}
	mesh := s.meshes[inst.meta.x & INSTANCE_MESH_MASK]
	a := instance_alpha(s, mesh, inst.meta.y, inst.material_values)
	instance_lists_set(s, i, a)
	flags := (inst.meta.w &~ (INSTANCE_FLAG_ALPHA_TESTED | INSTANCE_FLAG_BLENDED | INSTANCE_FLAG_TRANSLUCENT)) | alpha_flags(a)
	word := inst.meta.x &~ (INSTANCE_FLAG_GLASS | INSTANCE_FLAG_DECAL) | instance_word_flags(a)
	mask_flags := tlas_mask_flags(ray_class(word, flags), a.tested, mesh.tested)
	if flags != inst.meta.w || word != inst.meta.x || a.tested != inst.tested || mask_flags != s.hw_instances[i].mask_flags {
		if (inst.meta.w ~ flags) & INSTANCE_FLAG_TRANSLUCENT != 0 && flags & INSTANCE_FLAG_HIDDEN == 0 {
			for layer in s.overlays[i].entries[:s.overlays[i].count] {
				if layer.enabled {s.overlay_count += 1 if flags & INSTANCE_FLAG_TRANSLUCENT == 0 else -1}
			}
		}
		before := inst^
		inst.meta.x, inst.meta.w, inst.tested = word, flags, a.tested
		// What its values made glass, or fade, the maps draw again where it is.
		if !instance_shades_same(before, inst^) {occluder_moved(s, i, before, inst^)}
		s.hw_instances[i].mask_flags = mask_flags
		instance_touch(s, i)
		s.tlas_dirty = true
	}
}

@(private)
program_bit_set :: proc "contextless" (bits: ^[POINTS_PROGRAM_WORDS]u64, id: u32) -> bool {
	if id == 0 || id >= POINTS_PROGRAM_CAPACITY {return false}
	mask := u64(1) << (id & 63)
	slot := &bits[id >> 6]
	if slot^ & mask != 0 {return false}
	slot^ |= mask
	return true
}

@(private)
program_bit_has :: proc "contextless" (bits: ^[POINTS_PROGRAM_WORDS]u64, id: u32) -> bool {
	if id == 0 || id >= POINTS_PROGRAM_CAPACITY {return false}
	return bits[id >> 6] & (u64(1) << (id & 63)) != 0
}

@(private)
program_mask_count :: proc "contextless" (bits: ^[POINTS_PROGRAM_WORDS]u64) -> (count: u32) {
	if bits == nil {return 0}
	for word in bits {count += u32(intrinsics.count_ones(word))}
	return
}

// Opaque/masked Surface programs referenced by a single live instance (e.g. a
// terrain chunk for ground_bake).
@(private)
instance_opaque_program_mask :: proc "contextless" (s: ^Scene_State, index: u32) -> (mask: [POINTS_PROGRAM_WORDS]u64) {
	if s.programmed_rows == 0 || int(index) >= len(s.instances) {return}
	inst := &s.instances[index]
	if inst.meta.w & (INSTANCE_FLAG_HIDDEN | INSTANCE_FLAG_BLENDED) != 0 {return}
	mesh_id := inst.meta.x & INSTANCE_MESH_MASK
	if int(mesh_id) >= len(s.meshes) {return}
	mesh := s.meshes[mesh_id]
	if mesh.slot_count == 0 {return}
	palette := instance_slots(s, inst.material_values)
	for packed in s.indices[mesh.slot_word:][:mesh.slot_count] {
		row := instance_row(packed, inst.meta.y, palette)
		if int(row) >= len(s.materials) {continue}
		values := instance_material(s, inst.material_values, row)
		if alpha_apart(values.alpha_mode) {continue}
		program_bit_set(&mask, values.program_id)
	}
	return
}

// Rebuilds the sets of opaque/masked Surface programs (and GI-overriding subset)
// referenced by live non-hidden instances and batches. Called only when scene
// instances, batches, or materials changed; static frames do no work.
@(private)
scene_active_programs_update :: proc(s: ^Scene_State) {
	s.active_opaque_programs = {}
	s.full_input_programs = {}
	s.active_gi_programs = {}
	s.active_opaque_count = 0
	s.active_gi_count = 0
	s.active_programs_dirty = false
	if s.programmed_rows == 0 {return}
	record_instance :: proc "contextless" (s: ^Scene_State, inst: ^Gpu_Instance) {
		if inst.meta.w & (INSTANCE_FLAG_HIDDEN | INSTANCE_FLAG_BLENDED) != 0 {return}
		mesh_id := inst.meta.x & INSTANCE_MESH_MASK
		if int(mesh_id) >= len(s.meshes) {return}
		mesh := s.meshes[mesh_id]
		if mesh.slot_count == 0 {return}
		full := inst.pose_slot != GPU_NONE || mesh.flags & MESH_FLAG_SURFACE != 0 ||
		        len(instance_block_rows(instance_material_values_block(s, inst.material_values))) > 0
		palette := instance_slots(s, inst.material_values)
		for packed in s.indices[mesh.slot_word:][:mesh.slot_count] {
			row := instance_row(packed, inst.meta.y, palette)
			if int(row) >= len(s.materials) {continue}
			values := instance_material(s, inst.material_values, row)
			if alpha_apart(values.alpha_mode) {continue}
			pid := values.program_id
			if pid == 0 || pid >= POINTS_PROGRAM_CAPACITY {continue}
			if program_bit_set(&s.active_opaque_programs, pid) {s.active_opaque_count += 1}
			if full || values.textures[.Normal] != GPU_NONE ||
			   values.textures[.Coat_Normal] != GPU_NONE || .Anisotropy in transmute(asset.Material_Layers)values.layers {
				program_bit_set(&s.full_input_programs, pid)
			}
			held := &s.materials[row]
			if pid != held.program_id || held.volume.flags & abi.MATERIAL_PROGRAM_GI != 0 {
				if program_bit_set(&s.active_gi_programs, pid) {s.active_gi_count += 1}
			}
		}
	}
	for &inst in s.instances {record_instance(s, &inst)}
	for &inst in s.batch.rows {record_instance(s, &inst)}
}

// What the materials of an instance make of how it is traced and drawn.
// tested: the slots whose materials rays and the maps of the shadows ask, a
// bit each (Gpu_Instance.tested); blended: some of its triangles are
// blended; glass: all slots are blended or decals. Opaque layers select lighting work.
@(private)
Instance_Alpha :: struct {
	tested, decals: u32,
	blended, glass: bool,
	needs: Surface_Needs,
	translucent: Translucent,
}

// material is the row that replaces those of the mesh, or GPU_NONE; given:
// what the instance alone shows (Gpu_Instance.material_values): the rows of
// its slots and what it gives its rows.
@(private)
instance_alpha :: proc(s: ^Scene_State, mesh: Mesh_Record, material: u32, given: u32 = 0) -> (a: Instance_Alpha) {
    palette:=instance_slots(s,given)
    a.glass = mesh.slot_count > 0
    a.translucent.glass_front, a.translucent.forward_front = true, true
    a.translucent.slots = u8(max(mesh.slot_count, 1))
    blended_seen := false
    // A fade leaves out, by a pattern, what rays and the maps of the shadows meet of every row.
    faded:=instance_values_fade(s,given)>0
    for packed, k in s.indices[mesh.slot_word:][:mesh.slot_count] {
        row:=instance_row(packed,material,palette)
        m:=asset.Alpha_Mode.Opaque
        if int(row)<len(s.materials) {
            values:=instance_material(s,given,row)
            m=asset.Alpha_Mode(values.alpha_mode)
            decal:=m==.Decal
            held:=&s.materials[row]
            layers:=transmute(asset.Material_Layers)values.layers
            lit:=layers-{.Unlit}
            if asset.alpha_blended(m) {
                if !blended_seen {
                    a.translucent.program = values.program_id
                    blended_seen = true
                } else if values.program_id != a.translucent.program {
                    a.translucent.multi_program = true
                }
                a.translucent.glows ||= m == .Additive || .Unlit in layers || values.emission != {} || values.program_id != 0
                if values.transmission > 0 {
                    a.translucent.glass = true
                    a.translucent.glass_front &&= values.thickness > 0
                    if a.translucent.medium == 0 && values.thickness > 0 {a.translucent.medium = row + 1}
                    a.translucent.transmits ||= .Diffuse_Transmission in lit
                } else {
                    a.translucent.forward = true
                    a.translucent.forward_front &&= values.two_sided == 0
                    a.translucent.additive ||= m == .Additive
                    a.translucent.lit_blend ||= m == .Blend && .Unlit not_in layers
                }
            } else if decal {
                a.decals |= 1 << u32(k)
                a.needs += {.Decals}
                if decal_emits(held.volume.flags) {a.needs += {.Decal_Emission}}
            } else {
                if lit!={} {a.needs+={.Layers}}
                if lit & {.Coat,.Anisotropy,.Diffuse_Transmission}!={} {a.needs+={.Contact_Layers}}
                if .Diffuse_Transmission in lit {a.needs+={.Transmission}}
                if .Subsurface in lit {a.needs+={.Subsurface}}
            }
        }
        if m != .Opaque || faded {a.tested |= 1 << u32(k)}
        a.blended ||= asset.alpha_blended(m)
        a.glass &&= asset.alpha_blended(m) || m == .Decal
    }
    return
}

// The slots of a mesh whose own rows rays ask, a bit each: the BLASes of its
// cuts hold their triangles apart from the others (table_partition).
@(private)
mesh_tested :: proc "contextless" (s: ^Scene_State, m: Mesh_Record) -> (tested: u32) {
	for packed, k in s.indices[m.slot_word:][:m.slot_count] {
		row := packed & 0xffffff
		if int(row) < len(s.materials) && s.materials[row].alpha_mode != u32(asset.Alpha_Mode.Opaque) {tested |= 1 << u32(k)}
	}
	return
}

@(private)
alpha_flags :: proc "contextless" (a: Instance_Alpha) -> u32 {
	return (INSTANCE_FLAG_ALPHA_TESTED if a.tested != 0 else 0) | (INSTANCE_FLAG_TRANSLUCENT if a.blended else 0) | (INSTANCE_FLAG_BLENDED if a.glass else 0)
}

// The flags of Gpu_Instance.meta.x its materials give an instance: one of
// them is glass, whose sight turns on its passes (cull.comp); one is a decal.
@(private)
instance_word_flags :: proc "contextless" (a: Instance_Alpha) -> u32 {
	return (INSTANCE_FLAG_GLASS if a.translucent.glass else 0) | (INSTANCE_FLAG_DECAL if a.decals != 0 else 0)
}

// Whether an instance whose mesh box is low to high is small under a
// transform: the half diagonal of that box scaled by the lengths of the axes
// of the transform, which a rotation leaves, so turning never changes the
// class (the box in the world grows and shrinks as it turns).
@(private)
instance_small :: proc "contextless" (m: [3]Vec4, low, high: Vec3) -> bool {
	scale := Vec3{linalg.length(Vec3{m[0].x, m[1].x, m[2].x}), linalg.length(Vec3{m[0].y, m[1].y, m[2].y}), linalg.length(Vec3{m[0].z, m[1].z, m[2].z})}
	reach := linalg.length((high - low) * 0.5 * scale)
	return reach <= SMALL_INSTANCE_REACH
}

// Whether an instance is small, moved or not: the probes take nothing of its glow (small_instance of ddgi_trace.comp).
@(private)
instance_sized_small :: proc "contextless" (s: ^Scene_State, inst: Gpu_Instance) -> bool {
	mesh := &s.meshes[inst.meta.x & INSTANCE_MESH_MASK]
	return instance_small(inst.world, mesh.bounds_min, mesh.bounds_max)
}

// The class of rays an instance that moves meets follows its mesh box and the scale of its transform.
@(private)
instance_resized :: proc(s: ^Scene_State, index: int, transform: Mat4, low, high: Vec3) {
	inst := &s.instances[index]
	inst.meta.w = (inst.meta.w & ~u32(INSTANCE_FLAG_SMALL)) | (INSTANCE_FLAG_SMALL if instance_small(rows_3x4(transform), low, high) else 0)
	s.hw_instances[index].mask_flags = instance_tlas_flags(s, inst^)
}

// Whether the rays of the probe volume meet an instance (probes_see_ray_class):
// a change of one they do not meet leaves what the probes keep.
@(private)
instance_probes_see :: proc "contextless" (inst: Gpu_Instance) -> bool {
	return probes_see_ray_class(u32(ray_class(inst.meta.x, inst.meta.w)))
}

// The mask and the flags of an instance of the native TLAS.
@(private)
instance_tlas_flags :: proc "contextless" (s: ^Scene_State, inst: Gpu_Instance) -> u32 {
	mesh := int(inst.meta.x & INSTANCE_MESH_MASK)
	return tlas_mask_flags(ray_class(inst.meta.x, inst.meta.w), inst.tested, s.meshes[mesh].tested if mesh < len(s.meshes) else 0)
}

@(private = "file")
ray_class :: proc "contextless" (mesh_word, flags: u32) -> u8 {
	if flags & (INSTANCE_FLAG_HIDDEN | INSTANCE_FLAG_BLENDED) != 0 || mesh_word & INSTANCE_VIEWMODEL != 0 {return 0}
	if mesh_word & INSTANCE_UNSHADOWED != 0 {return RAY_UNSHADOWED}
	// A local body still casts direct shadows but must never bury a probe at the eye.
	return RAY_SMALL if flags & (INSTANCE_FLAG_SMALL | INSTANCE_FLAG_OWNED) != 0 else RAY_SOLID
}

// ---------------------------------------------------------------- meshes

// Drops every mesh (scene reload). Instances referencing old handles must be
// replaced with scene_update before the next frame.
meshes_clear :: proc(r: ^Renderer) {
	s := &r.scene
	scene_changed(s)
	for &tree in r.ui_offscreen.trees {mesh_rays_destroy(&tree.rays); tree = {}}
	for &p in s.poses {
		if !p.alive {continue}
		if p.blas != 0 && r.device != nil {rhi.accel_destroy(r.device, p.blas)}
		delete(p.traced, p.allocator)
		delete(p.traced_morph, p.allocator)
		skin_binding_release(r, p.binding)
	}
	// The slots stay, each past the generation of the pose it held.
	clear(&s.free_poses)
	for &p, i in s.poses {
		p = {first_instance = -1, generation = p.generation + 1 if p.alive else p.generation}
		append(&s.free_poses, u32(i))
	}
	clear(&s.pose_active)
	for &m in s.meshes {
		mesh_stream_free(m.stream)
		skin_binding_release(r, m.skin_binding)
		for ray in m.rays[:m.ray_count] {if ray.blas != 0 {rhi.accel_destroy(r.device, ray.blas)}}
	}
	skin_pool_clear(&s.skin_joints)
	skin_pool_clear(&s.skin_influences)
	skin_pool_clear(&s.morph_ranges)
	skin_pool_clear(&s.morph_deltas)
	skin_pool_clear(&s.morph_weights)
	skin_pool_clear(&s.tangent_welds)
	scene_instances_clear(s)
	jobs := s.pages.jobs
	pages_destroy(r)
	s.pages.jobs = jobs
	s.pages.streamed = make([dynamic]u32, r.allocator)
	clear(&s.vertices)
	clear(&s.indices)
	for &region in s.pool_regions {
		if region.committed == 0 {continue}
		virtual.decommit(raw_data(region.data), uint(region.committed))
		region.committed = 0
	}
	s.pool_refused, s.refused = {}, {}
	clear(&s.meshes)
	clear(&s.displaced)
	clear(&s.blas_nodes)
	clear(&s.blas_triangles)
	clear(&s.free_meshes)
	clear(&s.colors)
	for &ranges in s.pool_free {clear(&ranges)}
	for &ranges in s.pool_dirty {clear(&ranges)}
	clear(&s.mesh_dirty)
	geometry_uploads_cancel(r)
	batches_clear(s)
	s.triangle_total = 0
	s.geometry_dirty = true
	s.instances_dirty = true
	s.tlas_dirty = true
}

mesh_count :: proc(r: ^Renderer) -> int {return len(r.scene.meshes)-len(r.scene.free_meshes)}

// Grows a GPU buffer geometrically; reports whether it was recreated (its
// previous contents are gone and must be uploaded again).
@(private)
ensure_buffer :: proc(r: ^Renderer, buffer: ^rhi.Buffer, size: u64, usage: rhi.Buffer_Usage, name: string,memory:rhi.Memory=.GPU) -> (ok, recreated: bool) {
	needed := max(size, 256)
	if buffer^ != 0 && rhi.buffer_size(r.device, buffer^) >= needed {return true, false}
	if buffer^ != 0 {rhi.buffer_destroy(r.device, buffer^)}
	buffer^ = rhi.buffer_create(r.device, {size = needed + needed / 2, usage = usage, memory = memory, name = name})
	return buffer^ != 0, true
}

@(private)
slice_bytes :: proc(data: []$T) -> []u8 {
	return ([^]u8)(raw_data(data))[:len(data) * size_of(T)]
}

@(private)
geometry_copies_add :: proc(r:^Renderer,copies:^[dynamic]Geometry_Copy,buffer:rhi.Buffer,data:[]$T,dirty:[]Pool_Range,offset:u64=0) -> bool {
    #assert(size_of(T)%4==0)
    for range in dirty {
        first,count:=int(range.first),int(range.count)
        if first>=len(data) {continue}
        count=min(count,len(data)-first)
        if _,error:=append(copies,Geometry_Copy{buffer,offset+u64(first*size_of(T)),slice_bytes(data[first:][:count])});error!=nil {set_error(r,"geometry copy allocation failed");return false}
    }
    return true
}

@(private)
geometry_mesh_copies_add :: proc(r:^Renderer,copies:^[dynamic]Geometry_Copy) -> bool {
    s:=&r.scene
    for range in s.mesh_dirty {
        first,count:=int(range.first),int(range.count)
        if first>=len(s.meshes) {continue}
        count=min(count,len(s.meshes)-first)
        rows,error:=make([]Gpu_Mesh,count,context.temp_allocator)
        if error!=nil {set_error(r,"geometry mesh rows allocation failed");return false}
        for m,i in s.meshes[first:][:count] {
            rows[i]=gpu_mesh(m)
        }
        if !geometry_copies_add(r,copies,s.mesh_buffer,rows,{{0,u32(count)}},u64(first*size_of(Gpu_Mesh))) {return false}
    }
    return true
}

@(private)
geometry_blases_discard :: proc(r:^Renderer,pending:[]rhi.Accel) {
    s:=&r.scene
    for &mesh in s.meshes {
        for &ray in mesh.rays[:mesh.ray_count] {
            for blas in pending {if ray.blas==blas {rhi.accel_destroy(r.device,blas);ray.blas=0;break}}
        }
    }
}

// A large switch keeps drawing with the software trees until all live meshes
// have native coverage. Small switches still fit the next publication.
@(private)
geometry_migrate :: proc(r: ^Renderer, hardware: bool) -> bool {
	s := &r.scene
	if !hardware {
		if s.migrating || r.hardware_rt {
			for &e in s.uploads.entries {
				if !e.active || !e.inputs {continue}
				if e.refinement {
					transfer_event(r, .Mesh_Cancelled, u32(e.request.mesh), 0, e.request.serial, e.start)
					e = {}
					continue
				}
				// A joined transfer can still have geometry ahead of the native inputs.
				for range, i in e.ranges[:e.count] {
					if range.fill == .Inputs {e.count = i;break}
				}
				e.inputs, e.done = false, e.at >= e.count
			}
			shown := false
			for &m, index in s.meshes {
				for &ray in m.rays[:m.ray_count] {blas_input_free(s, &ray)}
				if m.blas_retry == 0 && !m.blas_waiting {continue}
				m.blas_retry, m.blas_waiting = 0, false
				if mesh_shown(r, u32(index)) {shown = true}
			}
			if shown {mesh_visibility_changed(r)}
			s.refused.blases, s.uploads.builds_left = 0, false
			if s.migrating {r.hardware_rt_note = ""}
			s.migrating = false
		}
		return false
	}
	if r.hardware_rt {return true}
	missing, bytes := 0, 0
	for &m, index in s.meshes {
		if m.vertex_count == 0 || mesh_rays_wait(m) || ray_cut_traceable(m, ray_cut_always(m), true) {continue}
		missing += 1
		// A primitive word and twelve input words per triangle. Existing
		// tables may still be partial after a cancelled migration.
		bytes += int(m.triangle_count) * 13 * size_of(u32) + size_of(Gpu_Mesh)
		if s.migrating || m.rays[0].table_count > 0 || mesh_transfer(s, u32(index)) != nil ||
		   missing > GEOMETRY_UPLOADS || bytes > UPLOAD_FRAME_BYTES {
			s.migrating, s.geometry_dirty = true, true
			r.hardware_rt_note = "building native ray structures while tracing by software"
			return false
		}
	}
	s.migrating = false
	return true
}

// A refusal belongs to this mesh. Another, smaller build can still fit. Without a place in the
// device for one more structure, the next one that goes leaves it, whatever its bytes.
@(private)
blas_refuse :: proc(s: ^Scene_State, m: ^Mesh_Record, triangles: int, full := false) {
	m.blas_retry = s.released + (1 if full else max(u64(triangles) * BLAS_TRIANGLE_BYTES, POOL_RETRY_BYTES))
}

// Reserve the native inputs before the pools are published. A deferred mesh
// keeps streaming its inputs in the same slot. Large refinements can stream
// too, since the mandatory cut covers them. Whether another publication is due.
@(private)
geometry_blas_inputs :: proc(r: ^Renderer, frame: bool) -> (left: bool) {
	s := &r.scene
	if !r.hardware_rt && !s.migrating {return}
	if s.migrating && !frame {return true}
	render_zone(r, "ray inputs")
	triangles := 0
	room := geometry_upload_budget(s)
	for &e in s.uploads.entries {
		if e.draw {room -= min(room, first_draw_bytes(r, &e) + size_of(Gpu_Mesh))}
	}
	for &m, index in s.meshes {
		if m.vertex_count == 0 || m.upload_waiting || m.blas_retry > s.released {continue}
		staged := mesh_transfer(s, u32(index))
		if staged != nil && !staged.done && !staged.draw {
			if frame {
				if staged.at != 0 || staged.sent != 0 || s.migrating {continue}
				bytes := upload_bytes(staged) + u64(blas_inputs_cost(r, &m)) * BLAS_INPUT_BYTES + size_of(Gpu_Mesh)
				if bytes > room {continue}
				room -= bytes
			}
			mesh_filled(s, u32(index))
		}
		missing, ready := false, false
		for ray, k in m.rays[:m.ray_count] {
			missing ||= ray.blas == 0 && ray.input_indices == 0 && ray_cut_wanted(r, m, k)
			ready ||= ray.blas == 0 && ray.input_indices != 0
		}
		if !missing || inputs_queued(s, u32(index)) {continue}
		// A new refinement must not queue a second decode of inputs that
		// already reached the GPU and only await a build.
		if frame && s.uploads.builds_left && ready {left = true;continue}
		required := !ray_cut_traceable(m, ray_cut_always(m), true)
		tables := m.rays[0].table_count > 0
		cost := blas_inputs_cost(r, &m) if tables else int(m.triangle_count)
		if tables && cost == 0 {continue}
		if frame && (!required || s.migrating) && triangles > 0 &&
		   triangles + cost > BLAS_BUILD_TRIANGLES {left = true;continue}
		queued := frame && (staged != nil || s.migrating || m.blas_retry != 0 || !required)
		if queued && staged == nil && !mesh_upload_room(r) {left = true;continue}
		if !tables && !mesh_rays_complete(r, u32(index), false) {
			blas_refuse(s, &m, cost)
			continue
		}
		// A first draw can request new optional cuts after its reservation.
		mandatory := staged != nil && staged.draw
		words, ok := blas_inputs_add(r, &m, queued, mandatory = mandatory)
		if mandatory && ok && words / 12 < cost {left = true}
		if !ok {
			// Keep new tables on the CPU until the migration can queue their inputs.
			if s.migrating && !tables {
				for ray in m.rays[:m.ray_count] {
					range_remove(&s.pool_dirty[.Index], {ray.table_word, ray.table_count})
				}
			}
			blas_refuse(s, &m, cost)
			continue
		}
		serial: u64
		if queued {serial = blas_inputs_queue(r, u32(index), staged, !tables || s.migrating)}
		if t := r.transfers; t != nil {
			t.input_triangles += words / 12
			transfer_event(r, .Inputs_Queued if queued else .Inputs, u32(index), u64(words) * 4, serial)
		}
		triangles += max(words / 12, 1)
		range_add(&s.mesh_dirty, {u32(index), 1})
	}
	return
}

// The meshes whose rows test other slots than their BLASes hold apart
// (Mesh_Record.tested) take them, and their BLASes and inputs go, to be built
// again with them; until then their instances that ask other slots than the
// mesh make every triangle a candidate. A mesh whose inputs still go to the
// GPU waits for the publication after.
@(private)
meshes_tested_update :: proc(r:^Renderer) {
    s:=&r.scene
    if !s.tested_stale {return}
    s.tested_stale=false
    changed:=false
    for &m,index in s.meshes {
        if m.vertex_count==0 {continue}
        tested:=mesh_tested(s,m)
        if tested==m.tested {continue}
        if inputs_queued(s,u32(index)) {s.tested_stale=true;continue}
        m.tested=tested
        for &ray in m.rays[:m.ray_count] {
            if ray.blas!=0 {
                rhi.accel_destroy(r.device,ray.blas)
                ray.blas=0
                geometry_released(s,u64(ray.table_count)*BLAS_TRIANGLE_BYTES)
            }
            blas_input_free(s,&ray)
            if ray.posed_index_count>0 {pool_release(&s.indices,&s.pool_free[.Index],ray.posed_index_word,ray.posed_index_count)}
            ray.posed_index_word,ray.posed_index_count=0,0
        }
        poses_source_tested_changed(r, Mesh_Handle(index))
        range_add(&s.mesh_dirty,{u32(index),1})
        changed=true
    }
    if !changed {return}
    instances_classify(s)
    s.batch.built=false
    s.ray_cuts_stale,s.tlas_dirty=true,true
}

// A skipped frame can lose its reservation. A refused native cut
// can also withdraw geometry already included in the scene.
@(private)
mesh_hide :: proc(s: ^Scene_State, m: ^Mesh_Record) -> (changed: bool) {
	for at := m.first_instance; at >= 0; at = s.instance_next[at] {
		inst := &s.instances[at]
		if inst.meta.w & INSTANCE_FLAG_HIDDEN != 0 {
			if inst.meta.w & INSTANCE_FLAG_OUTLINE_ONLY == 0 {continue}
		} else {
			s.hidden_count += 1
		}
		before := inst^
		inst.meta.w |= INSTANCE_FLAG_HIDDEN | INSTANCE_FLAG_COLLAPSED
		occluder_moved(s, u32(at), before, inst^)
		s.hw_instances[at].mask_flags = 0
		instance_touch(s, u32(at))
		changed = true
	}
	return
}

@(private)
geometry_blases_prepare :: proc(r: ^Renderer, pending: ^[dynamic]rhi.Accel,
                                 create: type_of(rhi.blas_create) = rhi.blas_create) -> bool {
	s := &r.scene
	// Late changes to unrelated mesh rows may have used the last
	// bytes. No incomplete upload can participate in this draw.
	changed, withdrawn := false, false
	for &e in s.uploads.entries {
		if !e.draw || e.done {continue}
		e.draw, withdrawn = false, true
		if mesh_hide(s, &s.meshes[e.request.mesh]) {changed = true}
	}
	if changed {mesh_visibility_changed(r)}
	if withdrawn {
		s.batch.built = false
		batches_build(r)
	}
	s.uploads.builds_left = false
	if !r.hardware_rt && !s.migrating {return true}
	render_zone(r, "BLAS create")
	s.refused.blases = 0
	budget: Blas_Budget
	changed = false
	for &m, index in s.meshes {
		if m.vertex_count == 0 || inputs_queued(s, u32(index)) {continue}
		waited := m.blas_waiting
		m.blas_waiting = false
		for &ray, k in m.rays[:m.ray_count] {
			if ray.blas != 0 || ray.input_indices == 0 || m.blas_retry > s.released {continue}
			// Inputs may have taken several frames to arrive.
			if !ray_cut_wanted(r, m, k) {blas_input_free(s, &ray);continue}
			if !blas_build_take(&budget, ray.input_indices / 3) {
				s.uploads.builds_left = true
				if r.hardware_rt && k == ray_cut_always(m) {m.blas_waiting = true}
				continue
			}
			bytes := u64(ray.table_count) * BLAS_TRIANGLE_BYTES
			blas: rhi.Accel
			if s.pool_bytes_max == 0 || bytes <= s.pool_bytes_max {
				blas = create(r.device, blas_desc(r, m, ray))
			}
			if blas == 0 {
				blas_refuse(s, &m, int(ray.table_count), rhi.accels_full(r.device) > 0)
				continue
			}
			if _, error := append(pending, blas); error != nil {
				rhi.accel_destroy(r.device, blas)
				set_error(r, "geometry BLAS list allocation failed")
				return false
			}
			ray.blas = blas
			residency_spend(r, bytes)
			transfer_event(r, .Blas, u32(index), u64(ray.input_indices + ray.input_vertices) * 4)
			s.ray_cuts_stale = true
		}
		if m.blas_waiting {
			if m.blas_retry <= s.released {m.blas_retry = 0}
			if e := mesh_transfer(s, u32(index)); e != nil {e.draw = false}
			if mesh_hide(s, &m) {changed = true}
		} else if waited && m.blas_retry == 0 {
			if mesh_shown(r, u32(index)) {changed = true}
		}
		if m.blas_retry == 0 {continue}
		missing := 0
		for ray, k in m.rays[:m.ray_count] {
			if ray.blas == 0 && ray_cut_wanted(r, m, k) {missing += 1}
		}
		s.refused.blases += missing
		if missing == 0 {
			m.blas_retry = 0
			if !mesh_pending(s, u32(index)) && mesh_shown(r, u32(index)) {changed = true}
			continue
		}
		if !r.hardware_rt || ray_cut_traceable(m, ray_cut_always(m), true) {continue}
		if mesh_hide(s, &m) {changed = true}
	}
	if changed {mesh_visibility_changed(r)}
	if !s.batch.built {batches_build(r)}
	if s.refused.blases > 0 || s.uploads.builds_left {
		for at in s.batch.drawn {
			if mesh_pending(s, u32(s.batch.records[at].desc.mesh)) {
				s.batch.built = false
				batches_build(r)
				break
			}
		}
	}
	return true
}

// Copies the ranges through the staging buffer of the slot and builds the
// BLASes: in cmd, the list of the frame, whose passes read them after it; or,
// without one, in a list of their own that the CPU waits for, through the
// staging buffer no frame in flight reads.
@(private)
geometry_copies_commit :: proc(r:^Renderer,copies:[]Geometry_Copy,pending:[]rhi.Accel,cmd:^rhi.Command_List=nil,slot:=0) -> bool {
    s:=&r.scene
    staging:=&s.geometry_staging[slot if cmd!=nil else rhi.MAX_FRAMES_IN_FLIGHT]
    required:u64
    for copy in copies {
        if required>max(u64)-15 {set_error(r,"geometry staging size overflow");return false}
        required=(required+15)&~u64(15)
        if u64(len(copy.bytes))>max(u64)-required {set_error(r,"geometry staging size overflow");return false}
        required+=u64(len(copy.bytes))
    }
    // The staging of a load as large as a level lives in the memory of the
    // host, and goes once a publication needs a quarter of it.
    if staging^!=0 && rhi.buffer_size(r.device,staging^)>max(4*required,GEOMETRY_STAGING_KEPT) {rhi.buffer_destroy(r.device,staging^);staging^=0}
    if required>0 {
        before:=rhi.buffer_size(r.device,staging^) if staging^!=0 else 0
        if ok,grown:=ensure_buffer(r,staging,required,{.Transfer_Src},"geometry staging",.Staging);!ok {set_error(r,"geometry staging: %s",rhi.device_error(r.device));return false} else if grown && r.transfers!=nil {r.transfers.staging_growth+=rhi.buffer_size(r.device,staging^)-before}
        render_zone(r,"geometry staging")
        mapped:=rhi.buffer_mapped(r.device,staging^)
        if mapped==nil {set_error(r,"geometry staging is not mapped");return false}
        at:u64
        for copy in copies {
            at=(at+15)&~u64(15)
            mem.copy(rawptr(uintptr(mapped)+uintptr(at)),raw_data(copy.bytes),len(copy.bytes))
            at+=u64(len(copy.bytes))
        }
    }
    if len(copies)==0 && len(pending)==0 && !pool_moves_pending(s) && s.pages.move.words==0 {return true}
    immediate:=cmd==nil
    list:=immediate?rhi.immediate_begin(r.device):cmd
    if list==nil {set_error(r,"geometry publication: %s",rhi.device_error(r.device));return false}
    render_zone(r,"geometry commands")
    if pool_moves_pending(s) {
        rhi.cmd_timestamp(list,"pool moves")
        pool_moves_record(r,list)
    }
    pages_move_record(r,list)
    if len(copies)>0 {rhi.cmd_timestamp(list,"geometry copies")}
    at:u64
    for copy in copies {
        at=(at+15)&~u64(15)
        rhi.cmd_copy_buffer(list,staging^,at,copy.buffer,copy.offset,u64(len(copy.bytes)))
        at+=u64(len(copy.bytes))
    }
    if len(pending)>0 {
        rhi.cmd_timestamp(list,"BLAS build")
        builds:=make([]rhi.Blas_Build,len(pending),context.temp_allocator)
        for blas,k in pending {builds[k]={accel=blas}}
        rhi.cmd_build_blases(list,builds)
    }
    if t:=r.transfers;t!=nil {
        t.geometry_copies+=len(copies)
        t.blases+=len(pending)
        for c in copies {t.geometry_bytes+=u64(len(c.bytes))}
    }
    if immediate {
        render_zone(r,"geometry submit and wait")
        if !rhi.immediate_end(r.device,list) {set_error(r,"geometry publication: %s",rhi.device_error(r.device));return false}
        return true
    }
    return true
}

// Bytes of a staging buffer of the geometry kept however little a publication uploads.
GEOMETRY_STAGING_KEPT :: u64(64) << 20

// Uploads changed ranges and builds new native BLASes: at the start of the
// list of a frame (cmd, with the slot of its staging), which the CPU does
// not wait for, or between frames, waiting. A pool that grew copies its old
// buffer first (pool_room). The inputs of the BLASes the publication before
// built go back to the pools first: the GPU took them in its list. What the
// pools could not make room for waits, and the rest is published. What goes
// over frames goes with the budget of a frame; between frames all of it
// goes, and shows when it returns.
renderer_commit_geometry :: proc(r: ^Renderer, cmd: ^rhi.Command_List = nil, slot := 0) -> bool {
	s := &r.scene
	if cmd != nil {return geometry_publish(r, cmd, slot)}
	uploads_admit(r, false)
	// Between frames the caller needs every build before it can draw.
	for {
		if !geometry_publish(r, nil, 0) {return false}
		if !s.uploads.builds_left {return true}
	}
}

@(private)
geometry_publish :: proc(r: ^Renderer, cmd: ^rhi.Command_List, slot: int) -> bool {
	s := &r.scene
	dirty := s.geometry_dirty
	// Words written in place (the values of an instance) go without a BLAS or TLAS to build.
	written := len(s.skin_influences.dirty) > 0 || len(s.morph_ranges.dirty) > 0 || len(s.morph_deltas.dirty) > 0 || s.skin_influences.dirty_all || s.morph_ranges.dirty_all || s.morph_deltas.dirty_all
	for ranges in s.pool_dirty {written ||= len(ranges) > 0}
	if !dirty && !written && !s.uploads.builds_left && !geometry_uploads_left(s) {return true}
	d := r.device
	{
		render_zone(r, "ray changes")
		blas_inputs_release(r)
		meshes_tested_update(r)
		poses_blas_inputs_ensure(r)
	}
	left := geometry_blas_inputs(r, cmd != nil)
	zone := render_zone_begin(r, "geometry buffers")
	held: [Mesh_Pool]int
	for pool in Mesh_Pool {
		pool_room(r, pool, 0)
		buffer, count, element, _, _ := pool_gpu(s, pool)
		held[pool] = min(count, int(rhi.buffer_size(d, buffer^) / u64(element))) if buffer^ != 0 else 0
	}
	ok, new_meshes := ensure_buffer(r, &s.mesh_buffer, u64(len(s.meshes) * size_of(Gpu_Mesh)), {.Storage}, "meshes")
	base.profile_end(zone)
	if !ok {set_error(r, "geometry buffers: %s", rhi.device_error(d)); return false}
	if new_meshes {clear(&s.mesh_dirty);range_add(&s.mesh_dirty,{0,u32(len(s.meshes))})}
	copies:=make([dynamic]Geometry_Copy,context.temp_allocator)
	if !geometry_copies_add(r,&copies,s.vertex_buffer,s.vertices[:held[.Vertex]],s.pool_dirty[.Vertex][:]) ||
	   !pages_copies_add(r,&copies,held[.Vertex]) ||
	   !geometry_copies_add(r,&copies,s.index_buffer,s.indices[:held[.Index]],s.pool_dirty[.Index][:]) ||
	   !geometry_mesh_copies_add(r,&copies) ||
	   !geometry_copies_add(r,&copies,s.blas_node_buffer,s.blas_nodes[:held[.Node]],s.pool_dirty[.Node][:]) ||
	   !geometry_copies_add(r,&copies,s.blas_triangle_buffer,s.blas_triangles[:held[.Triangle]],s.pool_dirty[.Triangle][:]) ||
	   !skin_pool_copies_add(r,&copies,&s.skin_influences,"skin influences") ||
	   !skin_pool_copies_add(r,&copies,&s.morph_ranges,"morph ranges") ||
	   !skin_pool_copies_add(r,&copies,&s.morph_deltas,"morph deltas") ||
	   !skin_pool_copies_add(r,&copies,&s.tangent_welds,"tangent welds") {return false}
	queued: Geometry_Uploads = ---
	sending:=geometry_uploads_left(s)
	if sending {
		queued=s.uploads
		budget:=geometry_upload_budget(s) if cmd!=nil else max(u64)
		// The mesh table was staged above. Leave room for every copied row,
		// charging just the rows of this queue to streamed geometry.
		rows: u64
		for range in s.mesh_dirty {
			budget -= min(budget, u64(range.count) * size_of(Gpu_Mesh))
			for &e in s.uploads.entries {
				if !e.active {continue}
				at := u32(e.request.mesh)
				if at >= range.first && at - range.first < range.count {rows += size_of(Gpu_Mesh)}
			}
		}
		spent,taken:=geometry_uploads_take(r,&copies,held,budget,cmd!=nil)
		if !taken {s.uploads=queued;return false}
		if r.transfers!=nil {r.transfers.deferred_bytes+=spent+rows}
	}
	s.uploads.textures_spent=0
	pending:=make([dynamic]rhi.Accel,context.temp_allocator)
	if !geometry_blases_prepare(r,&pending) || !geometry_copies_commit(r,copies[:],pending[:],cmd,slot) {
		geometry_blases_discard(r,pending[:])
		if sending {s.uploads=queued}
		return false
	}
	if s.refused.blases > 0 {
		// The submission owns its staging copy now. A failed submission above
		// restores the upload cursor and still needs these same input ranges.
		for &m, index in s.meshes {
			if m.blas_retry == 0 || inputs_queued(s, u32(index)) {continue}
			for &ray in m.rays[:m.ray_count] {
				if ray.blas == 0 {blas_input_free(s, &ray)}
			}
		}
	}
	clear(&s.mesh_dirty)
	pages_copies_sent(r, held[.Vertex])
	for &ranges, pool in s.pool_dirty {
		// What lies past the buffer of a pool that could not grow waits for room.
		_, count, _, _, _ := pool_gpu(s, pool)
		if held[pool] < count {pool_ranges_keep_past(&ranges, u32(held[pool]))} else {clear(&ranges)}
	}
	// Meshes whose BLAS waits for the budget of a frame come in the next one.
	s.geometry_dirty = left || s.uploads.builds_left
	// What goes over frames alone is of meshes nothing draws yet.
	if dirty {s.tlas_dirty = true}
	if sending || cmd == nil {geometry_uploads_retire(r, drawing = cmd != nil)}
	return true
}

// ---------------------------------------------------------------- instances and lights

@(private)
rows_3x4 :: proc "contextless" (m: Mat4) -> [3]Vec4 {
	return {{m[0, 0], m[0, 1], m[0, 2], m[0, 3]}, {m[1, 0], m[1, 1], m[1, 2], m[1, 3]}, {m[2, 0], m[2, 1], m[2, 2], m[2, 3]}}
}

@(private)
transform_bounds :: proc "contextless" (m: Mat4, bmin, bmax: Vec3) -> (Vec3, Vec3) {
	center := (bmin + bmax) * 0.5
	extent := (bmax - bmin) * 0.5
	world_center := Vec3{
		m[0, 0] * center.x + m[0, 1] * center.y + m[0, 2] * center.z + m[0, 3],
		m[1, 0] * center.x + m[1, 1] * center.y + m[1, 2] * center.z + m[1, 3],
		m[2, 0] * center.x + m[2, 1] * center.y + m[2, 2] * center.z + m[2, 3],
	}
	world_extent := Vec3{
		abs(m[0, 0]) * extent.x + abs(m[0, 1]) * extent.y + abs(m[0, 2]) * extent.z,
		abs(m[1, 0]) * extent.x + abs(m[1, 1]) * extent.y + abs(m[1, 2]) * extent.z,
		abs(m[2, 0]) * extent.x + abs(m[2, 1]) * extent.y + abs(m[2, 2]) * extent.z,
	}
	return world_center - world_extent, world_center + world_extent
}

// The inverse of an instance's transform and its box. Without an inverse (a
// zero scale, or a transform that is not finite) the inverse is zero and the
// box finite: rays could not enter the mesh, and the instance is hidden.
@(private = "file")
instance_placement :: proc "contextless" (m: Mat4, low, high: Vec3) -> (inverse: Mat4, bmin, bmax: Vec3, invertible: bool) {
	finite :: proc "contextless" (v: f32) -> bool {return abs(v) <= max(f32)}
	inverse = linalg.inverse(m)
	bmin, bmax = transform_bounds(m, low, high)
	invertible = inverse != {}
	for row in 0 ..< 3 {for col in 0 ..< 4 {invertible &&= finite(m[row, col]) && finite(inverse[row, col])}}
	if invertible {return}
	inverse = {}
	for axis in 0 ..< 3 {if !finite(bmin[axis]) || !finite(bmax[axis]) {bmin, bmax = {}, {}}}
	return
}

// The tree of nothing, which rays miss: its root names itself as its children.
TLAS_EMPTY :: Gpu_Bvh_Node{bounds_min = {1, 1, 1}, bounds_max = {-1, -1, -1}}

TLAS_REFIT_SLACK :: 1.5 // how much worse than when it was built a refit tree may get before it is built again

// The tree of the instances from tlas_items,
// and of the batches drawn that rays meet, from their boxes: a reference past
// the instances names such a batch (tlas_item), whose own tree trace.slang walks.
@(private)
tlas_build :: proc(s: ^Scene_State) {
	if s.tlas_off {
		s.tlas_stale = true
		return
	}
	s.tlas_stale, s.tlas_moved = false, false
	items := s.tlas_items[:]
	batches := s.batch.built && s.batch.built_instances == len(s.instances) && len(s.batch.traced) > 0
	// The instances of the viewmodels are in no ray structure (viewmodel.odin), nor are the rows without one.
	apart := len(s.viewmodel_instances) > 0 || s.absent_count > 0
	if batches || apart {
		clear(&s.tlas_scratch)
		clear(&s.tlas_scratch_refs)
		for item, i in s.tlas_items {
			if apart && (s.instances[i].meta.x & INSTANCE_VIEWMODEL != 0 || instance_absent(s.instances[i])) {continue}
			append(&s.tlas_scratch, item)
			append(&s.tlas_scratch_refs, u32(i))
		}
		if batches {
			for drawn in s.batch.traced {
				append(&s.tlas_scratch, s.batch.boxes[drawn])
				append(&s.tlas_scratch_refs, u32(len(s.instances)) + u32(drawn))
			}
		}
		items = s.tlas_scratch[:]
	}
	built := bvh_build(items, 2, &s.tlas_nodes, &s.tlas_refs)
	if built && (batches || apart) {
		for &ref in s.tlas_refs {ref = s.tlas_scratch_refs[ref]}
	}
	if !built {
		clear(&s.tlas_nodes)
		append(&s.tlas_nodes, TLAS_EMPTY)
		clear(&s.tlas_refs)
		append(&s.tlas_refs, 0)
	}
	s.tlas_node_count = len(s.tlas_nodes)
	// Without memory for the tree rays meet nothing, and the next frame builds it again.
	if !built && len(items) > 0 {
		s.tlas_stale, s.tlas_cost = true, 0
		return
	}
	s.tlas_cost = tlas_refit(s)
}

// Gives every node of the tree the bounds of what is under it now and keeps
// its shape: for instances that moved since it was built. The boxes of the
// glass instances follow them. Returns what the tree costs the rays that
// cross the scene: the surface of every node, by its instances in a leaf.
// It grows as the nodes stretch over what moved apart.
@(private = "file")
tlas_refit :: proc(s: ^Scene_State) -> f32 {
	nodes := s.tlas_nodes[:s.tlas_node_count]
	// What the tree holds is what it was built over, not what the scene has
	// now: the tree of nothing is TLAS_EMPTY, an inner root without children.
	if len(nodes) == 0 || nodes[0].count == 0 && nodes[0].left_first == 0 {return 0}
	total: f64
	// Children are stored after their parent.
	#reverse for &node, i in nodes {
		if i == BVH_UNUSED_NODE {continue}
		weight := f64(1)
		if node.count > 0 {
			bmin, bmax := Vec3{1e30, 1e30, 1e30}, Vec3{-1e30, -1e30, -1e30}
			for ref in s.tlas_refs[node.left_first:][:node.count] {
				item := tlas_item(s, ref)
				bmin, bmax = linalg.min(bmin, item.min), linalg.max(bmax, item.max)
			}
			node.bounds_min, node.bounds_max = bmin, bmax
			weight = f64(node.count)
		} else {
			left, right := &nodes[node.left_first], &nodes[node.left_first + 1]
			node.bounds_min, node.bounds_max = linalg.min(left.bounds_min, right.bounds_min), linalg.max(left.bounds_max, right.bounds_max)
		}
		total += f64(spatial.aabb_area({node.bounds_min, node.bounds_max})) * weight
	}
	for &node in s.tlas_nodes[s.tlas_node_count:] {
		inst := &s.instances[node.left_first]
		node.bounds_min, node.bounds_max = inst.bounds_min.xyz, inst.bounds_max.xyz
	}
	return f32(total)
}

// Moves instances of the scene, which stays as it is otherwise: descs are
// their indices and transforms where each one is now. The transform an instance had becomes its previous one, so the next
// frame draws its motion. Nothing else of the scene is touched: the lists of
// the set, the materials, the lights and the temporal history stay. The tree
// of the instances is refit, not built: it holds the same instances in other
// boxes than a build would give them, so rays find the same surfaces. A
// transform without an inverse hides the instance, and one with it shows it
// again, as scene_update would (INSTANCE_FLAG_COLLAPSED). anchors: what each
// transform is relative to (Instance_Desc.anchor), or none for the world.
// False, with nothing changed, when the lists differ in length or name an
// instance that the scene does not have.
scene_move :: proc(r: ^Renderer, descs: []u32, transforms: []Mat4, anchors: []Vec3 = nil) -> bool {
	s := &r.scene
	if len(descs) != len(transforms) || anchors != nil && len(anchors) != len(descs) {return false}
	for desc in descs {
		if int(desc) >= len(s.instances) {return false}
	}
	moved, collapsed := false, false
	for index, at in descs {
		inst := &s.instances[index]
		transform := origin_matrix(transforms[at], r.origin - (anchors[at] if anchors != nil else 0))
		world := rows_3x4(transform)
		if inst.world == world {continue}
		mesh := &s.meshes[inst.meta.x & INSTANCE_MESH_MASK]
		low, high := mesh.bounds_min, mesh.bounds_max
		if inst.pose_slot != GPU_NONE {
			low, high = pose_bounds_of(s, mesh^, s.instance_pose[index])
		}
		inverse, bmin, bmax, invertible := instance_placement(transform, low, high)
		before := inst^
		inst.prev_world = inst.world
		inst.world = world
		inst.world_inv = rows_3x4(inverse)
		inst.bounds_min = bmin
		inst.bounds_max = {bmax.x, bmax.y, bmax.z, inst.bounds_max.w}
		if !invertible && inst.meta.w & INSTANCE_FLAG_HIDDEN == 0 {
			inst.meta.w |= INSTANCE_FLAG_HIDDEN | INSTANCE_FLAG_COLLAPSED
			s.hidden_count += 1
			collapsed = true
		} else if invertible && instance_uncollapse(s, u32(index)) {
			collapsed = true
		}
		instance_resized(s, int(index), transform, mesh.bounds_min, mesh.bounds_max)
		// A move from or to a class the probes meet (small to solid) changes what they see.
		if instance_probes_see(before) || instance_probes_see(inst^) {
			low, high := before.bounds_min.xyz, before.bounds_max.xyz
			if mm.aabb_overlaps({low, high}, {bmin, bmax}) {
				// What moves less than its size takes one place, not two.
				scene_changed_box(s, linalg.min(low, bmin), linalg.max(high, bmax))
			} else {
				scene_changed_box(s, low, high)
				scene_changed_box(s, bmin, bmax)
			}
		}
		occluder_moved(s, u32(index), before, inst^)
		s.tlas_items[index] = {bmin, bmax}
		s.hw_instances[index].transform = world if invertible else {}
		instance_touch(s, u32(index))
		moved = true
	}
	// What a hidden instance leaves out of the lists, a move that hides or shows one changes.
	if collapsed {instances_classify(s)}
	if moved {instances_moved(s)}
	return true
}

// Shows an instance hidden only because it could not be drawn yet
// (INSTANCE_FLAG_COLLAPSED), once its transform has an inverse and the
// geometry of its mesh is on the GPU. An outline-only one stays hidden.
// Whether it changed.
@(private)
instance_uncollapse :: proc(s: ^Scene_State, index: u32) -> bool {
	inst := &s.instances[index]
	if inst.meta.w & INSTANCE_FLAG_COLLAPSED == 0 || inst.world_inv == {} || mesh_pending(s, inst.meta.x & INSTANCE_MESH_MASK) {return false}
	inst.meta.w &~= INSTANCE_FLAG_COLLAPSED
	if inst.meta.w & INSTANCE_FLAG_OUTLINE_ONLY == 0 {
		inst.meta.w &~= INSTANCE_FLAG_HIDDEN
		s.hidden_count -= 1
	}
	s.hw_instances[index].mask_flags = instance_tlas_flags(s, inst^)
	return true
}

// A mesh whose geometry went to the GPU over frames shows at once: its
// instances, as a move shows one whose transform has an inverse again, and
// its batches, which are built again. The light changes around them.
@(private)
mesh_shown :: proc(r: ^Renderer, handle: u32) -> (shown: bool) {
	s := &r.scene
	if int(handle) >= len(s.meshes) || s.meshes[handle].vertex_count == 0 {return}
	m := &s.meshes[handle]
	// The boxes of its instances follow any poses referencing it.
	if m.pose_refs > 0 {
		for ph in s.pose_active {
			if p := pose_get(s, ph); p != nil && p.source == Mesh_Handle(handle) {p.bounds_dirty = true}
		}
	}
	// An instance whose programs move its vertices takes its pose once its mesh is there.
	s.displaced_stale = true
	s.batch.built = false
	// The next publication can recycle the native build inputs.
	s.geometry_dirty = true
	for index := m.first_instance; index >= 0; index = s.instance_next[index] {
		inst := &s.instances[index]
		before := inst^
		if !instance_uncollapse(s, u32(index)) {continue}
		instance_changed_near(s, inst)
		occluder_moved(s, u32(index), before, inst^)
		instance_touch(s, u32(index))
		shown = true
	}
	return
}

// Classify the scene and refit its tree once for all meshes published together.
@(private)
mesh_visibility_changed :: proc(r: ^Renderer) {
	render_zone(r, "mesh visibility")
	instances_classify(&r.scene)
	instances_moved(&r.scene)
	r.scene.ray_cuts_stale = true
}

// The bounds of the scene and the tree of the instances once some instances
// have other boxes. The tree keeps its shape, refit, until it fits them too badly.
@(private)
instances_moved :: proc(s: ^Scene_State) {
	bounds_settle(s)
	// A move is one call a frame: the tree is refit now, unless it is off or to be built again anyway.
	if !s.tlas_off && !s.tlas_stale {
		if tlas_refit(s) > s.tlas_cost * TLAS_REFIT_SLACK {
			tlas_build(s)
			s.tlas_refs_dirty = true
		}
		s.tlas_nodes_dirty = true
	}
	s.tlas_dirty = true
}

// The box of the instances shown, from those of each.
@(private)
bounds_settle :: proc(s: ^Scene_State) {
	s.has_bounds, s.bounds_stale = false, false
	s.bounds_min = {1e30, 1e30, 1e30}
	s.bounds_max = {-1e30, -1e30, -1e30}
	if s.hidden_count == 0 {
		for &item in s.tlas_items {
			s.bounds_min, s.bounds_max = linalg.min(s.bounds_min, item.min), linalg.max(s.bounds_max, item.max)
		}
		s.has_bounds = len(s.tlas_items) > 0
	} else {
		for &inst, i in s.instances {
			if inst.meta.w & INSTANCE_FLAG_HIDDEN != 0 {continue}
			item := &s.tlas_items[i]
			s.bounds_min, s.bounds_max = linalg.min(s.bounds_min, item.min), linalg.max(s.bounds_max, item.max)
			s.has_bounds = true
		}
	}
}

// Rebuild the tree when instances come or go, refit when boxes move.
// Software rays read visibility from each instance, independent of its box.
@(private)
tlas_settle :: proc(s: ^Scene_State) {
	// Instances that came, went, moved or were hidden by scene_update: the box of the scene follows.
	if s.bounds_stale {bounds_settle(s)}
	if s.tlas_off {
		s.tlas_moved = false
		return
	}
	if s.tlas_stale {
		tlas_build(s)
		s.tlas_nodes_dirty, s.tlas_refs_dirty = true, true
		return
	}
	if s.tlas_moved {
		s.tlas_moved = false
		if tlas_refit(s) > s.tlas_cost * TLAS_REFIT_SLACK {
			tlas_build(s)
			s.tlas_refs_dirty = true
		}
		s.tlas_nodes_dirty = true
	}
}

// Gives instances of the scene another tint and emission and, with values,
// other values over the rows of their materials, and nothing else: descs are
// their indices. It touches each instance alone: no row of the material
// table, no texture, no other instance. False, with nothing changed, when the
// lists differ in length or name an instance that the set did not have.
// A value that changes how it is traced or drawn reclassifies that instance.
scene_tint :: proc(r: ^Renderer, descs: []u32, tints, emissions: []Vec3, values: []Instance_Material_Values = nil) -> bool {
	s := &r.scene
	if len(descs) != len(tints) || len(descs) != len(emissions) || values != nil && len(descs) != len(values) {return false}
	for desc in descs {
		if int(desc) >= len(s.instances) {return false}
	}
	for index, at in descs {
		inst := &s.instances[index]
		own := instance_own(s, inst.material_values)
		glowed := own.emission != emissions[at] || instance_material_values_glow(s, inst.material_values)
		own.tint, own.emission = tints[at], emissions[at]
		given: ^Instance_Material_Values
		mesh := s.meshes[inst.meta.x & INSTANCE_MESH_MASK]
		was: Instance_Alpha
		fade: f32
		if values != nil {
			given = &values[at]
			was = instance_alpha(s, mesh, inst.meta.y, inst.material_values)
			fade = instance_values_fade(s, inst.material_values)
		}
		changes, _ := instance_own_give(r, inst, own, given)
		if values != nil {
			if instance_alpha(s, mesh, inst.meta.y, inst.material_values) != was {
				s.decals_stale, s.active_programs_dirty = true, true
				instance_classify(s, index)
			}
			// The pattern of its fade is in the maps of the shadows that hold it.
			if fade != instance_values_fade(s, inst.material_values) {occluder_moved(s, u32(index), inst^, inst^)}
		}
		if changes == {} {continue}
		s.active_programs_dirty ||= changes & {.Slots, .Values} != {}
		// The glow of a small one is not of the light the probes keep.
		if changes != {.Emission} || !instance_sized_small(s, inst^) {instance_changed_near(s, inst, glowed || instance_material_values_glow(s, inst.material_values))}
		instance_touch(s, u32(index))
	}
	return true
}

// What an instance alone shows in the index pool
// (Gpu_Instance.material_values): its header, the rows of its slots and the
// rows it shows otherwise than the table holds them; none for 0.
@(private)
instance_material_values_block :: proc "contextless" (s: ^Scene_State, values: u32) -> []u32 {
	if values == 0 || int(values) + INSTANCE_VALUES_HEADER - 1 > len(s.indices) {return nil}
	slots, rows := instance_block_counts(s.indices[values - 1])
	size := INSTANCE_VALUES_HEADER + slots + rows * INSTANCE_ROW_WORDS
	if int(values) - 1 + size > len(s.indices) {return nil}
	return s.indices[values - 1:][:size]
}
// The slots and the rows a block holds, by its first word.
@(private = "file")
instance_block_counts :: #force_inline proc "contextless" (head: u32) -> (slots, rows: int) {
	return int(min(head >> abi.INSTANCE_SLOTS_SHIFT, asset.MESH_MAX_SLOTS)), int(min(head & (1 << abi.INSTANCE_SLOTS_SHIFT - 1), INSTANCE_VALUES_MAX))
}
// The row an instance shows in each slot of its mesh, plus one (0: that of
// its mesh), up to the last slot it gives one: instance_row reads them. In
// the pool: whoever holds them adds nothing to it meanwhile.
@(private)
instance_slots :: proc "contextless" (s: ^Scene_State, values: u32) -> []u32 {
	block := instance_material_values_block(s, values)
	if len(block) == 0 {return nil}
	slots, _ := instance_block_counts(block[0])
	return block[INSTANCE_VALUES_HEADER:][:slots]
}
// Of a block, the rows it shows otherwise than the table holds them, INSTANCE_ROW_WORDS each.
@(private)
instance_block_rows :: proc "contextless" (block: []u32) -> []u32 {
	if len(block) == 0 {return nil}
	slots, _ := instance_block_counts(block[0])
	return block[INSTANCE_VALUES_HEADER + slots:]
}
// The tint, the emission and the rows of the slots an instance alone shows:
// white, none and those of its mesh without a block.
@(private)
instance_own :: proc "contextless" (s: ^Scene_State, values: u32) -> (own: Instance_Own) {
	own.tint = {1, 1, 1}
	block := instance_material_values_block(s, values)
	if len(block) == 0 {return}
	own.tint = (cast(^Vec3)&block[abi.INSTANCE_TINT_WORD])^
	own.emission = (cast(^Vec3)&block[abi.INSTANCE_EMISSION_WORD])^
	copy(own.slots[:], instance_slots(s, values))
	return
}
// The light an instance adds to that of its materials.
@(private)
instance_emission :: proc "contextless" (s: ^Scene_State, values: u32) -> Vec3 {
	block := instance_material_values_block(s, values)
	return (cast(^Vec3)&block[abi.INSTANCE_EMISSION_WORD])^ if len(block) > 0 else {}
}

// The words of a row as an instance shows it, in its block: the values
// shading holds, the blocks of its layers and its parameters; none for a row
// it shows as the table holds it.
@(private)
instance_row_words :: proc "contextless" (s: ^Scene_State, values, row: u32) -> []u32 {
	rows := instance_block_rows(instance_material_values_block(s, values))
	for at := 0; at < len(rows); at += INSTANCE_ROW_WORDS {
		if rows[at] == row {return rows[at + 1:][:INSTANCE_ROW_WORDS - 1]}
	}
	return nil
}

// The values of a row shading holds as an instance shows them, as the
// shaders read them (material_row(row, block)): its own of the row, and the
// fade of a blended one.
@(private)
instance_material :: proc "contextless" (s: ^Scene_State, values, row: u32) -> (m: Gpu_Material) {
	m = s.materials[row].shared
	if shown := instance_row_words(s, values, row); shown != nil {m = (cast(^Gpu_Material)raw_data(shown))^}
	if alpha_apart(m.alpha_mode) {m.opacity *= 1 - instance_values_fade(s, values)}
	return
}

// How much an instance fades out by its values (Instance_Material_Values.fade).
@(private)
instance_values_fade :: proc "contextless" (s: ^Scene_State, values: u32) -> f32 {
	block := instance_material_values_block(s, values)
	return transmute(f32)block[1] if len(block) > 0 else 0
}

// Whether what an instance gives changes the emission of a row it shows: its glow reaches as far as that of a tint.
@(private = "file")
instance_material_values_glow :: proc "contextless" (s: ^Scene_State, values: u32) -> bool {
	rows := instance_block_rows(instance_material_values_block(s, values))
	for at := 0; at < len(rows); at += INSTANCE_ROW_WORDS {
		if row := rows[at]; int(row) < len(s.materials) && (cast(^Gpu_Material)&rows[at + 1]).emission != s.materials[row].emission {return true}
	}
	return false
}

// Holds for an instance what `given` differs in from `shown`, the values of
// the row `row` its points show, as the table holds them (gpu_material): up
// to four words of the row from each that differs. What does not fit in
// `held` is left out.
instance_material_values_hold :: proc(r: ^Renderer, held: ^Instance_Material_Values, row: u32, shown, given: Material_Desc) {
	from, to := gpu_material_values(r, shown), gpu_material_values(r, given)
	a, b := (cast([^]u32)&from)[:size_of(from) / 4], (cast([^]u32)&to)[:size_of(to) / 4]
	each: for word := 0; word < len(b); word += 1 {
		if a[word] == b[word] {continue}
		count := min(4, len(b) - word)
		entry := Instance_Material_Value{row = row, word = u32(word) | u32(count) << INSTANCE_VALUE_COUNT_SHIFT}
		copy(entry.words[:], b[word:][:count])
		word += count - 1
		// The slots that show one row give it the same once.
		for other in held.entries[:min(int(held.count), len(held.entries))] {if other == entry {continue each}}
		if int(held.count) < len(held.entries) {
			held.entries[held.count] = entry
			held.count += 1
		}
	}
}

// What an instance is given over its rows as the pool holds it, in `rows`:
// each row it changes whole, as the table holds it now with the words the
// instance gives in place of its own, so that a shader reads the row of an
// instance as it reads one of the table. Nothing for one that gives nothing.
// A row the table changes after is the instance's to be given again.
@(private = "file")
instance_material_values_rows :: proc "contextless" (s: ^Scene_State, given: ^Instance_Material_Values, rows: []u32) -> []u32 {
	size := 0
	for &entry in given.entries[:min(int(given.count), len(given.entries))] {
		if int(entry.row) >= len(s.materials) {continue}
		at := 0
		for at < size && rows[at] != entry.row {at += INSTANCE_ROW_WORDS}
		words := rows[at + 1:][:INSTANCE_ROW_WORDS - 1]
		if at == size {
			held := cast([^]u32)&s.materials[entry.row]
			rows[at] = entry.row
			copy(words, held[:PARAMETERS_AT])
			copy(words[PARAMETERS_AT:], held[abi.MATERIAL_PARAMETERS_WORD:][:PROGRAM_PARAMETER_BYTES / 4])
			size += INSTANCE_ROW_WORDS
		}
		for word, c in entry.words[:min(entry.word >> INSTANCE_VALUE_COUNT_SHIFT, 4)] {
			// Of a row, an instance shows its own of what the shaders read of it by the point: not where its maps are placed.
			to := int(entry.word & (1 << INSTANCE_VALUE_COUNT_SHIFT - 1)) + c
			if to >= abi.MATERIAL_PARAMETERS_WORD {to -= abi.MATERIAL_PARAMETERS_WORD - PARAMETERS_AT} else if to >= PARAMETERS_AT {continue}
			if to < len(words) {words[to] = word}
		}
	}
	return rows[:size]
}
// Where the parameters of the program of a row start in the words an instance holds of it.
@(private)
PARAMETERS_AT :: abi.MATERIAL_WORDS + abi.MATERIAL_BLOCK_WORDS

// Puts what an instance alone shows in the index pool in place of what it
// had: over it when it is as much, else in room of its own, and nothing for
// one that shows its mesh as it is, untinted. given: what it gives over its
// rows; nil: what it gave. A slot is given a row of the table or none.
// Returns what of it changed; nothing, and refused, without room for it
// (stats.problem says what is missing): the instance keeps what it had.
@(private)
instance_own_give :: proc(r: ^Renderer, inst: ^Gpu_Instance, own: Instance_Own, given: ^Instance_Material_Values) -> (changes: Instance_Changes, refused: bool) {
	s := &r.scene
	words: [INSTANCE_VALUES_HEADER + asset.MESH_MAX_SLOTS + INSTANCE_VALUES_MAX * INSTANCE_ROW_WORDS]u32 = ---
	own := own
	for &row in own.slots {if row > u32(len(s.materials)) {row = 0}}
	slots := len(own.slots)
	for slots > 0 && own.slots[slots - 1] == 0 {slots -= 1}
	held := instance_material_values_block(s, inst.material_values)
	was := instance_own(s, inst.material_values)
	rows := words[INSTANCE_VALUES_HEADER + slots:][:0]
	fade: f32
	if given != nil {
		rows = instance_material_values_rows(s, given, words[INSTANCE_VALUES_HEADER + slots:])
		fade = min(given.fade, 1) if given.fade > 0 else 0
	} else if len(held) > 0 {
		kept := instance_block_rows(held)
		rows = words[INSTANCE_VALUES_HEADER + slots:][:len(kept)]
		copy(rows, kept)
		fade = transmute(f32)held[1]
	}
	block: []u32
	if own.tint != {1, 1, 1} || own.emission != {} || slots > 0 || len(rows) > 0 || fade != 0 {
		words[0], words[1] = u32(len(rows) / INSTANCE_ROW_WORDS) | u32(slots) << abi.INSTANCE_SLOTS_SHIFT, transmute(u32)fade
		(cast(^Vec3)&words[abi.INSTANCE_TINT_WORD])^, (cast(^Vec3)&words[abi.INSTANCE_EMISSION_WORD])^ = own.tint, own.emission
		copy(words[INSTANCE_VALUES_HEADER:], own.slots[:slots])
		block = words[:INSTANCE_VALUES_HEADER + slots + len(rows)]
	}
	if slice.equal(held, block) {return}
	if was.tint != own.tint {changes += {.Tint}}
	if was.emission != own.emission {changes += {.Emission}}
	if was.slots != own.slots {changes += {.Slots}}
	if !slice.equal(instance_block_rows(held), rows) || fade != instance_values_fade(s, inst.material_values) {changes += {.Values}}
	if len(held) == len(block) {
		copy(held, block)
		range_add(&s.pool_dirty[.Index], {inst.material_values - 1, u32(len(held))})
		return
	}
	stored: u32
	if len(block) > 0 {
		if !pool_room(r, .Index, len(block)) || reserve(&s.indices, len(s.indices) + len(block)) != nil {
			s.refused.values += 1
			return {}, true
		}
		first := u32(len(s.indices))
		append(&s.indices, ..block)
		stored = pool_store(&s.indices, &s.pool_free[.Index], &s.pool_dirty[.Index], first) + 1
	}
	instance_material_values_release(s, inst)
	inst.material_values = stored
	return
}

// Gives back the words of what an instance alone shows: it shows its mesh as it is after.
@(private)
instance_material_values_release :: proc(s: ^Scene_State, inst: ^Gpu_Instance) {
	if block := instance_material_values_block(s, inst.material_values); len(block) > 0 {
		pool_release(&s.indices, &s.pool_free[.Index], inst.material_values - 1, u32(len(block)))
	}
	inst.material_values = 0
}

// An instance of the scene described again at another index: `descriptor`
// is what `from` was, and takes where that one was drawn as its previous
// transform, so the next frame draws its motion, whether it moves (INSTANCE_FLAG_SMALL), and what extensions gave it
// (scene_set_instance_wet, scene_set_instance_colors). For whoever closes the
// gap an instance leaves with another, before it truncates the scene. False
// for a descriptor the scene does not have.
scene_instance_was :: proc(r: ^Renderer, descriptor, from: u32) -> bool {
	s := &r.scene
	if int(descriptor) >= len(s.instances) || int(from) >= len(s.instances) {return false}
	// A replacement published while closing the gap has no history to inherit.
	if s.instance_keys[descriptor] != s.instance_keys[from] {return true}
	was, inst := s.instances[from], &s.instances[descriptor]
	inst.prev_world, inst.wet = was.world, was.wet
	if was.meta.w & INSTANCE_FLAG_SMALL != 0 {
		inst.meta.w |= INSTANCE_FLAG_SMALL
		s.hw_instances[descriptor].mask_flags = instance_tlas_flags(s, inst^)
	}
	if was.color_count == s.meshes[inst.meta.x & INSTANCE_MESH_MASK].vertex_count {inst.colors, inst.color_count = was.colors, was.color_count}
	instance_touch(s, descriptor)
	return true
}

// The mesh an instance of the scene shows, the one its description named,
// and where it is: its transform into the world. False for a descriptor the
// scene does not have.
scene_instance_placed :: proc(r: ^Renderer, descriptor: u32) -> (mesh: Mesh_Handle, transform: Mat4, ok: bool) {
	s := &r.scene
	if int(descriptor) >= len(s.instances) || instance_absent(s.instances[descriptor]) {return}
	inst := &s.instances[descriptor]
	mesh = Mesh_Handle(inst.meta.x & INSTANCE_MESH_MASK)
	rows := origin_to_world(inst.world, -r.origin)
	transform = 1
	for row in 0 ..< 3 {for col in 0 ..< 4 {transform[row, col] = rows[row][col]}}
	return mesh, transform, true
}

// The descriptor of the instance at a place among those the scene holds,
// which does not count the rows without one: one run of them (scene_absent).
scene_instance_at :: proc(r: ^Renderer, place: u32) -> u32 {
	return place if place < r.scene.absent_first else place + u32(r.scene.absent_count)
}

// Whether the row of an instance still shows the mesh and the pose of the
// description it was last given: removing either leaves the row without it,
// and a new one may take the handle. False for a descriptor without one.
scene_instance_held :: proc(r: ^Renderer, descriptor: u32, desc: Instance_Desc) -> bool {
	s := &r.scene
	if int(descriptor) >= len(s.instances) || instance_absent(s.instances[descriptor]) {return false}
	mesh := s.instances[descriptor].meta.x & INSTANCE_MESH_MASK
	linked := s.instance_prev[descriptor] >= 0 || int(mesh) < len(s.meshes) && s.meshes[mesh].first_instance == i32(descriptor)
	return linked && mesh == u32(desc.mesh) && (desc.pose == 0 || s.instance_pose[descriptor] == desc.pose)
}

scene_instance_pose :: proc(r: ^Renderer, descriptor: u32) -> Pose_Handle {
	s := &r.scene
	if int(descriptor) >= len(s.instance_pose) {return 0}
	return s.instance_pose[descriptor]
}

// The rows of the material table an instance of the scene shows, as its
// description named them: its material, those of its slots and its layers.
// False for a descriptor the scene does not have.
scene_instance_materials :: proc(r: ^Renderer, descriptor: u32) -> (material: Material_Handle, slots: [asset.MESH_MAX_SLOTS]u32, overlays: Instance_Overlays, ok: bool) {
	s := &r.scene
	if int(descriptor) >= len(s.instances) {return}
	index := descriptor
	inst := &s.instances[index]
	if inst.meta.y != GPU_NONE {material = Material_Handle(inst.meta.y)}
	copy(slots[:], instance_slots(s, inst.material_values))
	return material, slots, s.overlays[index], true
}

// How wet an instance is, 0 dry to 1 soaked, by the descriptor of the
// instance: the materials read it (Mirai_Surface_Context.wet) and the
// renderer darkens and smooths by it what is not metal, glass or unlit. It
// stays while the instance keeps its identity, and changes
// neither its light nor its rays. False for a descriptor the scene does not
// have or a value that is not finite; others are clamped to 0..1.
scene_set_instance_wet :: proc(r:^Renderer,descriptor:u32,wet:f32) -> bool {
    s:=&r.scene
    if int(descriptor)>=len(s.instances) || wet!=wet || wet-wet!=0 {return false}
    index:=descriptor
    inst:=&s.instances[index]
    if value:=clamp(wet,0,1);inst.wet!=value {
        if inst.wet==0 {scene_instance_alone(r,descriptor)}
        inst.wet=value
        instance_touch(s, u32(index))
    }
    return true
}

// What extensions gave an instance, which it keeps with its identity, and
// the words it holds in the index pool (Gpu_Instance.material_values), which
// what it is given next is written over.
@(private)
Instance_Given :: struct {wet:f32,colors,color_count,held:u32,moves:bool}

@(private)
instance_given :: proc "contextless" (inst:Gpu_Instance) -> Instance_Given {return {inst.wet,inst.colors,inst.color_count,inst.material_values,inst.meta.w&INSTANCE_FLAG_SMALL!=0}}

// Room for count instances in every table that holds one of each, and in
// those of what rays and glass need of them. False without memory.
@(private="file")
instances_reserve :: proc(s:^Scene_State,count:int) -> bool {
    // A stream of individual arrivals would otherwise copy every table on each append.
    count:=cap(s.instances) if count<=cap(s.instances) else count+max(16,count/4)
    return reserve(&s.instances,count)==nil && reserve(&s.instance_next,count)==nil && reserve(&s.instance_prev,count)==nil &&
           reserve(&s.instance_pose,count)==nil && reserve(&s.instance_pose_next,count)==nil && reserve(&s.instance_pose_prev,count)==nil &&
           reserve(&s.overlays,count)==nil && reserve(&s.instance_keys,count)==nil && reserve(&s.tlas_items,count)==nil &&
           reserve(&s.hw_instances,count)==nil && reserve(&s.touched,(count+63)/64)==nil &&
           reserve(&s.instance_lists,count)==nil && reserve(&s.translucent,count)==nil && reserve(&s.writers,count)==nil &&
           reserve(&s.tlas_nodes,count*2+1)==nil && reserve(&s.tlas_refs,max(count,1))==nil
}

// The tables with rows up to count, which are to be written. False, as they were, without memory.
@(private="file")
instances_resize :: proc(s:^Scene_State,count:int) -> bool {
    before:=len(s.instances)
    if resize(&s.instances,count)!=nil || resize(&s.instance_next,count)!=nil || resize(&s.instance_prev,count)!=nil ||
       resize(&s.instance_pose,count)!=nil || resize(&s.instance_pose_next,count)!=nil || resize(&s.instance_pose_prev,count)!=nil ||
       resize(&s.overlays,count)!=nil || resize(&s.instance_keys,count)!=nil || resize(&s.tlas_items,count)!=nil ||
       resize(&s.instance_lists,count)!=nil || resize(&s.hw_instances,count)!=nil || resize(&s.touched,(count+63)/64)!=nil {
        base.truncate(&s.instances,before);base.truncate(&s.instance_next,before);base.truncate(&s.instance_prev,before)
        base.truncate(&s.instance_pose,before);base.truncate(&s.instance_pose_next,before);base.truncate(&s.instance_pose_prev,before)
        base.truncate(&s.overlays,before);base.truncate(&s.instance_keys,before);base.truncate(&s.tlas_items,before)
        base.truncate(&s.instance_lists,before);base.truncate(&s.hw_instances,before);base.truncate(&s.touched,(before+63)/64)
        return false
    }
    for i in before..<count {s.instance_pose_next[i],s.instance_pose_prev[i]=-1,-1}
    return true
}

// False when the instance is past the tables and they have no room for it
// (instances_reserve makes it): nothing is written. changes: what of what
// it alone shows is other than given.held held.
@(private)
instance_write :: proc(r:^Renderer,index:u32,desc:Instance_Desc,previous:Mat4,given:Instance_Given) -> (changes:Instance_Changes,ok:bool) {
    s:=&r.scene
    desc:=desc
    // An unposed instance whose material programs move its vertices shows its displaced Pose_Slot.
    pose_handle:=displaced_pose(r,desc)
    if int(index)>=len(s.instances) && !instances_resize(s,int(index)+1) {return {},false}
		mesh := s.meshes[desc.mesh]
		pose := pose_get(s, pose_handle)
		// The cut rays trace an instance with stays while it shows the same mesh
		// (ray_cuts_update) and, of a streamed mesh, has its pages in the pools.
		cut: u32
		if pose != nil {
			cut = pose.ray_cut << INSTANCE_RAY_SHIFT
		} else {
			was := s.instances[index].meta.x >> INSTANCE_RAY_SHIFT & 3
			kept := s.instances[index].meta.x & INSTANCE_MESH_MASK == u32(desc.mesh) && int(desc.mesh) < len(s.meshes) && was < max(mesh.ray_count, 1) && (mesh.stream == nil || mesh.stream.cut_missing[was] == 0)
			cut = was << INSTANCE_RAY_SHIFT if kept else u32(ray_cut_always(mesh)) << INSTANCE_RAY_SHIFT
		}
		if desc.shadowless {cut |= INSTANCE_UNSHADOWED}
		if desc.water {cut |= INSTANCE_WATER}
		// A viewmodel is in no layer and casts no shadow: no view, map or ray meets it but by its list (viewmodel.odin).
		viewmodel := desc.owner != 0 && desc.viewmodel && viewmodel_keep(s, index, true)
		if !viewmodel {viewmodel_keep(s, index, false)}
		if viewmodel {cut |= INSTANCE_VIEWMODEL | INSTANCE_UNSHADOWED}
		local_min, local_max := pose_bounds_of(s, mesh, pose_handle)
		inverse, bmin, bmax, invertible := instance_placement(desc.transform, local_min, local_max)
		key := Instance_Key{desc.object_id, desc.copy_owner, desc.copy_variant}

		// Its mesh is drawn once all its geometry is on the GPU.
		pending := mesh_pending(s, u32(desc.mesh))
		hidden := desc.hidden || desc.outline_only || !invertible || pending
		flags: u32 = INSTANCE_FLAG_HIDDEN if hidden else 0
		if !desc.hidden && (pending || !invertible && !desc.outline_only) {flags |= INSTANCE_FLAG_COLLAPSED}
		if desc.outline_only {flags |= INSTANCE_FLAG_OUTLINE_ONLY}
		if desc.uniform_color {flags |= INSTANCE_FLAG_UNIFORM_COLOR}
		flags |= highlight_flags(desc.highlight)
		if !viewmodel {flags |= (desc.layers & LAYERS_ALL if desc.layers & LAYERS_ALL != 0 else 1) << INSTANCE_LAYERS_SHIFT}
		if desc.owner != 0 {flags |= (u32(desc.owner - 1) & 3) << INSTANCE_OWNER_SHIFT | (0 if viewmodel else INSTANCE_FLAG_OWNED)}
		if desc.highlight != 0 {s.highlighted += 1}
		if hidden {s.hidden_count += 1}
		material := u32(desc.material) if desc.material != 0 && int(desc.material) < len(s.materials) else GPU_NONE
		// Of the mesh box, not the pose, which changes as it plays (instance_small).
		// One that has not moved since it came stays solid to the probes: a panel of a wall.
		if (given.moves || previous != desc.transform) && instance_small(rows_3x4(desc.transform), mesh.bounds_min, mesh.bounds_max) {flags |= INSTANCE_FLAG_SMALL}
		s.instances[index]=Gpu_Instance{
			world = rows_3x4(desc.transform),
			world_inv = rows_3x4(inverse),
			prev_world = rows_3x4(previous),
			meta = {u32(desc.mesh) | cut, material, u32(desc.object_id), flags},
			bounds_min = bmin,
			bounds_max = {bmax.x, bmax.y, bmax.z, transmute(f32)u32(Draw_Kind.Skinned if desc.kind == .Static && pose != nil else desc.kind)},
			wet = given.wet,
			material_values = given.held,
			pose_slot = pose.header_word if pose != nil else GPU_NONE,
		}
		// Colors of another mesh than the one it shows now are not its own.
		if given.color_count == mesh.vertex_count {s.instances[index].colors, s.instances[index].color_count = given.colors, given.color_count}
		// Without room for what it alone shows it keeps what it held (stats.problem says what is missing).
		// A slot its mesh does not have shows nothing.
		own := Instance_Own{tint = desc.tint, emission = desc.emission}
		copy(own.slots[:], desc.slot_materials[:min(int(mesh.slot_count), len(desc.slot_materials))])
		values_given := desc.material_values
		changes, _ = instance_own_give(r, &s.instances[index], own, &values_given)
		if .Values in changes && instance_material_values_glow(s, s.instances[index].material_values) {instance_changed_near(s, &s.instances[index], true)}
		a := instance_alpha(s, mesh, material, s.instances[index].material_values)
		flags |= alpha_flags(a)
		s.instances[index].meta.x |= instance_word_flags(a)
		s.instances[index].meta.w, s.instances[index].tested = flags, a.tested
		instance_lists_set(s, index, a)
		head:=s.meshes[desc.mesh].first_instance
		s.instance_next[index],s.instance_prev[index]=head,-1
		if head>=0 {s.instance_prev[head]=i32(index)}
		s.uploads.waiting ||= mesh.upload_waiting
		s.geometry_dirty ||= mesh.rays_on_show && mesh.rays[0].blas==0
		s.meshes[desc.mesh].first_instance=i32(index)
		pose_link_instance(s, index, pose_handle)
		layers:=desc.overlays
		layers.count=min(layers.count,OVERLAY_CAPACITY)
		for &layer in layers.entries[:layers.count] {
			if int(layer.material)>=len(s.materials) || layer.material==0 {layer.enabled=false}
			if layer.enabled && !hidden && !a.blended {s.overlay_count+=1}
		}
		s.overlays[index]=layers
		s.instance_keys[index]=key
		s.tlas_items[index]={bmin, bmax}
		s.hw_instances[index]=rhi.Tlas_Instance{transform = rows_3x4(desc.transform) if invertible else {}, custom_index = index, mask_flags = instance_tlas_flags(s, s.instances[index])}
		if !hidden {
			s.bounds_min = linalg.min(s.bounds_min, bmin)
			s.bounds_max = linalg.max(s.bounds_max, bmax)
			s.has_bounds = true
		}
    return changes,true
}

@(private)
instance_unlink :: proc(s:^Scene_State,index:u32) {
    inst:=s.instances[index]
    mesh:=&s.meshes[inst.meta.x&INSTANCE_MESH_MASK]
    before,after:=s.instance_prev[index],s.instance_next[index]
    if before>=0 {s.instance_next[before]=after} else if mesh.first_instance==i32(index) {mesh.first_instance=after}
    if after>=0 {s.instance_prev[after]=before}
    pose_unlink_instance(s,index)
    if inst.meta.w&INSTANCE_FLAG_HIDDEN!=0 {s.hidden_count-=1}
    if instance_absent(inst) {s.absent_count-=1}
    if inst.meta.w&INSTANCE_HIGHLIGHT_MASK!=0 {s.highlighted-=1}
    if inst.meta.w&(INSTANCE_FLAG_HIDDEN|INSTANCE_FLAG_TRANSLUCENT)==0 {
        for layer in s.overlays[index].entries[:s.overlays[index].count] {if layer.enabled {s.overlay_count-=1}}
    }
}

// What the scene keeps of an instance that goes, before its row does or holds none.
@(private="file")
instance_gone :: proc(s:^Scene_State,index:u32) {
    inst:=&s.instances[index]
    if inst.meta.x&INSTANCE_FLAG_DECAL!=0 {s.decals_stale=true}
    occluder_moved(s,OCCLUDERS_MANY,inst^,INSTANCE_ABSENT)
    instance_changed_near(s,inst)
    if pose_displaced(s,s.instance_pose[index]) {s.displaced_stale=true}
    if inst.meta.x&INSTANCE_VIEWMODEL!=0 {viewmodel_keep(s,index,false)}
    instance_unlink(s,index)
    material_users_unlink(s,index)
    instance_lists_set(s,index,{})
    instance_material_values_release(s,inst)
}

// The rows from first to before end hold no instance: nothing draws them and
// no ray meets them, until scene_update gives them one. They keep the index
// of what comes after them, and so the rows of the batches, while the
// instances before them come and go. False without memory, or with first past
// the instances: nothing changes.
scene_absent :: proc(r:^Renderer,first,end:u32) -> bool {
    s:=&r.scene
    old:=len(s.instances)
    if int(first)>old {return false}
    if int(end)>old && !(instances_reserve(s,int(end)) && instances_resize(s,int(end))) {
        set_error(r,"scene of %d instances: out of memory",end)
        return false
    }
    changed:=false
    for index in first..<end {
        if int(index)<old {
            if instance_absent(s.instances[index]) {continue}
            instance_gone(s,index)
            instance_touch(s,index)
        }
        changed=true
        s.instances[index]=INSTANCE_ABSENT
        s.instance_next[index],s.instance_prev[index]=-1,-1
        s.overlays[index],s.instance_keys[index],s.tlas_items[index]={},{},{}
        s.hw_instances[index]={custom_index=index}
        s.hidden_count+=1
        s.absent_count+=1
    }
    s.absent_first=first
    if !changed {return true}
    s.instance_revision+=1
    s.instances_dirty||=len(s.instances)!=old
    s.ray_cuts_stale,s.tlas_stale,s.tlas_dirty,s.bounds_stale,s.active_programs_dirty=true,true,true,true,true
    return true
}

// Replaces a range of the instances, optionally appending or truncating its
// suffix: the index of an instance is the place it was given at. An instance
// given again as it is changes nothing and goes nowhere, for what it costs to
// make it again (scene_instance_held spares it). An instance
// given again with its identity (object, copy owner and variant) at its index
// is drawn in motion from where it was. False for a mesh the scene does not
// have, and without memory for the instances it appends: none is changed.
scene_update :: proc(r:^Renderer,first:u32,instances:[]Instance_Desc,truncate:bool=false) -> bool {
    s:=&r.scene
    old:=len(s.instances)
    if int(first)>old || len(instances)>max(int)-int(first) {return false}
    links,peak:=s.material_link_count,s.material_link_count
    for desc,at in instances {
        if int(desc.mesh)>=len(s.meshes) || s.meshes[desc.mesh].vertex_count==0 {return false}
        if i:=int(first)+at;i<old && s.instance_lists[i][.Materials]!=0 {
            links-=int(s.meshes[s.instances[i].meta.x&INSTANCE_MESH_MASK].slot_count)
            for layer in s.overlays[i].entries[:s.overlays[i].count] {if layer.enabled {links-=1}}
        }
        links+=int(s.meshes[desc.mesh].slot_count)+min(int(desc.overlays.count),OVERLAY_CAPACITY)
        peak=max(peak,links)
        if desc.pose!=0 {
            p:=pose_get(s,desc.pose)
            if p==nil || p.source!=desc.mesh {return false}
        } else if s.meshes[desc.mesh].retired {
            return false
        }
    }
    end:=int(first)+len(instances)
    if len(instances)==0 && (!truncate || end==old) {return true}
    spatial,classification,ray_properties:bool
    if end>old && !instances_reserve(s,end) || peak>int(max(u32)) ||
       peak>cap(s.material_links) && reserve(&s.material_links,peak+peak/2)!=nil {
        set_error(r,"scene of %d instances: out of memory",end)
        return false
    }
    written,identities:=true,false
    for given,at in instances {
        desc:=given
        desc.transform=origin_matrix(given.transform,r.origin-given.anchor)
        index:=first+u32(at)
        previous:=desc.transform
        flags:u32
        given:Instance_Given
        before:Gpu_Instance
        before_pose:Pose_Handle
        layers:Instance_Overlays
        glowed,replaced:bool
        if int(index)<old {
            inst:=s.instances[index]
            before=inst
            before_pose=s.instance_pose[index]
            layers=s.overlays[index]
            flags=inst.meta.w
            glowed=instance_emission(s,inst.material_values)!={}
            // The tree of the rays has no reference to a row that held none.
            held:=!instance_absent(inst)
            if !held {s.tlas_stale,s.tlas_dirty=true,true}
            if held && s.instance_keys[index]==(Instance_Key{desc.object_id,desc.copy_owner,desc.copy_variant}) {
                for row in 0..<3 {for col in 0..<4 {previous[row,col]=s.instances[index].world[row][col]}}
                given=instance_given(inst)
            } else {
                // Another instance keeps nothing of what this one held: without room for its own it shows its mesh as it is.
                identities,replaced=true,true
                instance_material_values_release(s,&s.instances[index])
            }
            instance_unlink(s,index)
        }
        // Only an instance past the old ones takes room, and it was reserved.
        changes,wrote:=instance_write(r,index,desc,previous,given)
        if !wrote {written=false;break}
        after:=&s.instances[index]
        if int(index)>=old || replaced || .Slots in changes || layers!=s.overlays[index] ||
           before.meta.y!=after.meta.y || (before.meta.x~after.meta.x)&INSTANCE_MESH_MASK!=0 ||
           s.instance_lists[index][.Materials]==0 {
            material_users_unlink(s,index)
            material_users_link(s,index)
        }
        // What it held in the pool is written over or gone: what it showed is in `changes`.
        before.material_values=s.instances[index].material_values
        if int(index)<old && before==s.instances[index] && changes=={} && layers==s.overlays[index] {continue}
        s.ray_cuts_stale=true
        // The light changes around one that comes or shows something else, where it was and where it is.
        if int(index)>=old || !instance_lit_same(before,s.instances[index]) || changes&{.Tint,.Emission,.Slots}!={} || layers!=s.overlays[index] {
            if int(index)<old {instance_changed_around(s,&before,glowed)}
            instance_changed_near(s,&s.instances[index])
        }
        if int(index)<old {
            mesh:=s.instances[index].meta.x&INSTANCE_MESH_MASK
            spatial||=before.meta.x&INSTANCE_MESH_MASK!=mesh || before.pose_slot!=s.instances[index].pose_slot || before.world!=s.instances[index].world
            // A displaced pose its instance no longer shows goes.
            if before_pose!=s.instance_pose[index] && pose_displaced(s,before_pose) {s.displaced_stale=true}
        }
        if int(index)>=old {before=INSTANCE_ABSENT}
        if !instance_decals_same(before,s.instances[index]) || changes&{.Slots,.Values}!={} {s.decals_stale=true}
        if !instance_shades_same(before,s.instances[index]) || .Slots in changes {occluder_moved(s,index,before,s.instances[index])}
        changed:=flags~s.instances[index].meta.w
        classification||=changed&(INSTANCE_FLAG_BLENDED|INSTANCE_FLAG_HIDDEN)!=0
        s.active_programs_dirty||=changed&(INSTANCE_FLAG_BLENDED|INSTANCE_FLAG_HIDDEN)!=0 || changes&{.Slots,.Values}!={} || (before.meta.x~s.instances[index].meta.x)&INSTANCE_MESH_MASK!=0 || before.meta.y!=s.instances[index].meta.y
        ray_properties||=classification || changed&INSTANCE_FLAG_ALPHA_TESTED!=0 || before.tested!=s.instances[index].tested || (before.meta.x~s.instances[index].meta.x)&(INSTANCE_UNSHADOWED|INSTANCE_VIEWMODEL)!=0 || before.pose_slot!=s.instances[index].pose_slot
        instance_touch(s, index)
    }
    if truncate && end<old {
        for index in end..<old {instance_gone(s,u32(index))}
        s.ray_cuts_stale=true
        base.truncate(&s.instances,end);base.truncate(&s.instance_next,end);base.truncate(&s.instance_prev,end)
        base.truncate(&s.instance_lists,end)
        base.truncate(&s.instance_pose,end);base.truncate(&s.instance_pose_next,end);base.truncate(&s.instance_pose_prev,end)
        base.truncate(&s.overlays,end);base.truncate(&s.instance_keys,end);base.truncate(&s.tlas_items,end);base.truncate(&s.hw_instances,end)
        touched_trim(s,end)
    }
    if identities || len(s.instances)!=old {s.instance_revision+=1}
    if len(s.instances)!=old {
        s.tlas_stale,s.instances_dirty,s.bounds_stale,s.active_programs_dirty=true,true,true,true
    } else {
        s.tlas_moved||=spatial
        s.bounds_stale||=classification || spatial
    }
    s.tlas_dirty||=spatial || ray_properties || len(s.instances)!=old
    return written
}

// The light changes around an instance that comes, goes or shows something
// else: its box and the reach of its glow, or of its shadow and color.
@(private)
instance_changed_near :: proc(s: ^Scene_State, inst: ^Gpu_Instance, glowed := false) {
	instance_changed_around(s, inst, glowed || instance_emission(s, inst.material_values) != {})
}
// The same of an instance as it was, whose words in the pool are no longer its own: glows says whether it glowed.
@(private = "file")
instance_changed_around :: proc(s: ^Scene_State, inst: ^Gpu_Instance, glows: bool) {
	if !instance_probes_see(inst^) {return}
	radius := linalg.length(inst.bounds_max.xyz - inst.bounds_min.xyz) * 0.5
	reach := LIGHT_CHANGE_REACH if glows && !instance_sized_small(s, inst^) else min(LIGHT_CHANGE_REACH, LIGHT_CHANGE_SIZES * radius)
	scene_changed_seen(s, inst.bounds_min.xyz, inst.bounds_max.xyz, reach)
}

// Whether two instances give the decals of the scene the same entries: none
// of either, or the same slots of the same mesh with the same materials, as
// far as their rows of the instance table say: what each alone shows is in
// the pool (Instance_Changes), as for the next two.
@(private = "file")
instance_decals_same :: proc(a, b: Gpu_Instance) -> bool {
	if (a.meta.x | b.meta.x) & INSTANCE_FLAG_DECAL == 0 {return true}
	CLASS :: INSTANCE_FLAG_BLENDED | INSTANCE_FLAG_TRANSLUCENT
	return a.meta.x & (INSTANCE_MESH_MASK | INSTANCE_FLAG_DECAL) == b.meta.x & (INSTANCE_MESH_MASK | INSTANCE_FLAG_DECAL) && a.meta.y == b.meta.y &&
	       a.meta.w & CLASS == b.meta.w & CLASS && a.tested == b.tested && a.material_values == b.material_values
}

// Whether two instances cast the same shadows.
@(private = "file")
instance_shades_same :: proc(a, b: Gpu_Instance) -> bool {
	FLAGS :: INSTANCE_FLAG_HIDDEN | INSTANCE_FLAG_BLENDED | INSTANCE_FLAG_ALPHA_TESTED
	return a.world == b.world && a.meta.x == b.meta.x && a.meta.y == b.meta.y && a.meta.w & FLAGS == b.meta.w & FLAGS
}

// Whether two instances give the scene the same light: what a highlight
// changes is drawn over the image and leaves it.
@(private = "file")
instance_lit_same :: proc(a, b: Gpu_Instance) -> bool {
	return a.world == b.world && a.meta.x & (INSTANCE_MESH_MASK | INSTANCE_UNSHADOWED) == b.meta.x & (INSTANCE_MESH_MASK | INSTANCE_UNSHADOWED) && a.meta.y == b.meta.y && a.meta.w &~ INSTANCE_HIGHLIGHT_MASK == b.meta.w &~ INSTANCE_HIGHLIGHT_MASK
}

// Lighting runs in render units: a luminance in nits by the light scale of
// the scene, with the irradiance of a light as the luminance of the white
// Lambert surface it lights (lux over pi), and every light enters them here:
// local lights in scene_light_update, the sun, the sky and the background in the
// constants of each frame, emission in the shaders (frame.sky_color.w). The
// scale is a power of two that brings the strongest light near one, so the
// half floats of the targets hold a sunlit scene and a night one alike.
LIGHT_SCALE_KEEP :: f32(16) // the scale holds while the strongest light stays within this factor of one

@(private)
luminance_of :: proc "contextless" (c: Vec3) -> f32 {return c.x * 0.2126 + c.y * 0.7152 + c.z * 0.0722}

// The light scale for the strongest light of the scene, `key`, given the one
// in use; one without lights.
light_scale_of :: proc "contextless" (current, key: f32) -> f32 {
	if !(key > 0) || key > 1e30 {return 1}
	if current > 0 && key * current >= 1 / LIGHT_SCALE_KEEP && key * current <= LIGHT_SCALE_KEEP {return current}
	return math.pow(2, -math.round(math.log2(key)))
}

// Whether a local light gives light: a strength, a color and a range.
light_gives :: proc "contextless" (l: Light_Desc) -> bool {
	return l.intensity > 0 && luminance_of(l.color) > 0 && l.range > 0
}

// The shares of the light of a light the probes gather and media scatter, as
// the GPU keeps them in the w of the axis of its Gpu_Light: two halves, the
// first in the low bits (light_shares of common.slang).
light_shares :: proc "contextless" (indirect, scattering: f32) -> f32 {
	half :: proc "contextless" (share: f32) -> u32 {return u32(transmute(u16)f16(light_share(share)))}
	return transmute(f32)(half(indirect) | half(scattering) << 16)
}

// A share as the renderer takes it: from 0 to the largest half, 0 for NaN.
@(private)
light_share :: proc "contextless" (share: f32) -> f32 {return clamp(share, 0, 65504) if share == share else 0}

// The shares a light keeps: what the probes gather (x) and media scatter (y).
light_shares_of :: proc "contextless" (l: Gpu_Light) -> Vec2 {
	bits := transmute(u32)l.axis.w
	return {f32(transmute(f16)u16(bits & 0xffff)), f32(transmute(f16)u16(bits >> 16))}
}

// The image word of a light (Gpu_Light.size.w): the entry of the texture it
// projects with GPU_LIGHT_TEXTURE, or else the material row whose emission a
// rectangle shows; 0: none.
light_image :: proc "contextless" (texture: Texture_Handle, material: Material_Handle) -> u32 {
	if texture != 0 {return GPU_LIGHT_TEXTURE | texture_entry(int(texture) - 1)}
	return u32(material)
}

// The bits of size.z of a spot: the right of the texture it projects across
// its cone (octahedral, 12 bits an axis; 0 without one) and, in the top
// byte, the share of its half-angle it shines whole within
// (Light_Desc.inner), as light_spot_inner and lighting.slang read them.
light_spot_bits :: proc "contextless" (right: Vec3, inner: f32) -> u32 {
	share := u32(math.round(clamp(inner, 0, 1) * 255)) if inner == inner else 0
	if right == {} {return share << 24}
	p := mm.octahedral_encode(right)
	axis :: proc "contextless" (v: f32) -> u32 {return u32(math.round((clamp(v, -1, 1) * 0.5 + 0.5) * 4095))}
	return axis(p.x) | axis(p.y) << 12 | share << 24
}

// The share of its half-angle a spot shines whole within.
light_spot_inner :: proc "contextless" (l: Gpu_Light) -> f32 {return f32(transmute(u32)l.size.z >> 24) / 255}

// The material row whose emission a rectangle that projects no texture
// shows (0: none); false for the other lights.
light_emission_row :: proc "contextless" (l: Gpu_Light) -> (row: u32, rect: bool) {
	image := transmute(u32)l.size.w
	return image, l.direction_cone.w == GPU_LIGHT_RECT && image & GPU_LIGHT_TEXTURE == 0
}

// A local light that gives light in render units.
@(private = "file")
gpu_light :: proc(l: Light_Desc, scale: f32) -> Gpu_Light {
	power := l.intensity / math.PI * scale
	if l.size.x > 0 && l.size.y > 0 {power *= l.size.x * l.size.y}
	shares := light_shares(l.indirect, l.scattering)
	light := Gpu_Light{position_range = {l.position.x, l.position.y, l.position.z, l.range}, color_intensity = {l.color.x, l.color.y, l.color.z, power}, direction_cone = {0, 0, 0, GPU_LIGHT_POINT}, size = {max(l.radius, abi.LIGHT_RADIUS_MIN), 0, 0, 0}, axis = {0, 0, 0, shares}}
	facing := linalg.length(l.direction) > 1e-6
	along := l.axis - linalg.dot(l.axis, l.direction) / max(linalg.dot(l.direction, l.direction), 1e-12) * l.direction
	switch {
	case l.size.x > 0 && l.size.y > 0 && facing && linalg.length(along) > 1e-6:
		normal, width := linalg.normalize(l.direction), linalg.normalize(along)
		light.direction_cone = {normal.x, normal.y, normal.z, GPU_LIGHT_RECT}
		light.size = {0, l.size.x * 0.5, l.size.y * 0.5, transmute(f32)light_image(l.texture, l.material)}
		light.axis = {width.x, width.y, width.z, shares}
	case l.cone > 0 && facing:
		direction := linalg.normalize(l.direction)
		light.direction_cone = {direction.x, direction.y, direction.z, math.cos(clamp(l.cone, 0.001, math.PI * 0.5))}
		// The right of its texture across the cone: without one, no texture.
		right := l.texture_axis - linalg.dot(l.texture_axis, direction) * direction
		projects := l.texture != 0 && linalg.length(right) > 1e-6
		light.size.z = transmute(f32)light_spot_bits(linalg.normalize(right) if projects else {}, l.inner)
		if projects {light.size.w = transmute(f32)light_image(l.texture, 0)}
	}
	if l.length > 0 && linalg.length(l.axis) > 1e-6 && light.direction_cone.w != GPU_LIGHT_RECT {
		axis := linalg.normalize(l.axis)
		light.size.y = l.length * 0.5
		light.axis = {axis.x, axis.y, axis.z, shares}
	}
	return light
}

// Whether two lights send their shadow rays the same way: from the same
// place, the same shape, turned the same way. Their color and strength do not.
@(private = "file")
light_placed_same :: proc "contextless" (a, b: Gpu_Light) -> bool {
	return a.position_range.xyz == b.position_range.xyz && a.direction_cone.xyz == b.direction_cone.xyz && a.size.xyz == b.size.xyz && a.axis.xyz == b.axis.xyz
}

// The most changed lights refit one by one, each up its path of the tree;
// more refit the whole tree.
LIGHT_REFITS_MAX :: 32
// Ranges of lights, or of nodes of their tree, that go to the GPU one by one;
// with more, the whole tables go.
LIGHT_RANGES_MAX :: 64

// One local light of the scene at index: one past the last is added, any
// other is replaced. A light keeps its index until it is removed, when the
// last takes its place (scene_light_remove); while the lights keep their
// number and each keeps its kind (spot or rectangle, or not; with a place or
// without one; with shadows or without) its path of the tree is refit and it
// goes to the GPU alone, and scene_lights_settle builds the tree again once a
// frame otherwise. False
// for an index past the last, a light that gives none (light_gives) or
// without memory for it: nothing changes.
scene_light_update :: proc(r: ^Renderer, index: u32, desc: Light_Desc) -> bool {
	s := &r.scene
	added := int(index) == len(s.lights)
	if int(index) > len(s.lights) || !light_gives(desc) {return false}
	if added && !lights_reserve(s, len(s.lights) + 1) {
		set_error(r, "%d lights: out of memory", len(s.lights) + 1)
		return false
	}
	l := desc
	l.position = origin_point(l.position, r.origin)
	light := gpu_light(l, s.lights_scale)
	if added {
		append(&s.lights, light)
		append(&s.light_shadowless, desc.shadowless)
		s.lights_stale = true
		occluder_light_moved(s, index)
	} else {
		before := s.lights[index]
		Bits :: [size_of(Gpu_Light) / 4]u32
		if transmute(Bits)before == transmute(Bits)light && s.light_shadowless[index] == desc.shadowless {return true}
		scattering_changed(&s.occluders, before)
		scene_changed_near(s, before.position_range.xyz, before.position_range.w)
		s.lights[index] = light
		s.lights_stale ||= light_directed(before) != light_directed(light) || light_reach_class(before) != light_reach_class(light) || light_placed(before) != light_placed(light) || s.light_shadowless[index] != desc.shadowless
		s.light_shadowless[index] = desc.shadowless
		if !light_placed_same(before, light) {occluder_light_moved(s, index)}
		light_refit(s, index)
	}
	scattering_changed(&s.occluders, light)
	scene_changed_near(s, light.position_range.xyz, light.position_range.w)
	s.lights_changed = true
	return true
}

// The leaf of the light at index and the groups above it as it is now, while
// the set holds; past LIGHT_REFITS_MAX in a frame the whole tree is refit
// once (scene_lights_settle).
@(private = "file")
light_refit :: proc(s: ^Scene_State, index: u32) {
	if s.lights_stale {return}
	// The cells list those without shadows too, down their tree.
	s.light_grid_stale = true
	s.light_refits += 1
	if s.light_refits > LIGHT_REFITS_MAX {s.lights_dirty = true;return}
	if !s.lights_dirty {range_add(&s.light_ranges, {index, 1})}
	if leaf := s.light_leaves[index]; leaf != LIGHT_TREE_NONE {
		s.light_tree_cost += light_tree_refit(s.light_tree[:], s.lights[:], leaf, nil if s.lights_dirty else &s.light_node_ranges, light_reach_cut(s.lights_scale))
	}
	if len(s.light_ranges) > LIGHT_RANGES_MAX || len(s.light_node_ranges) > LIGHT_RANGES_MAX {s.lights_dirty = true}
}

// Takes out the light at index: the last takes its place. Nothing for an
// index past the last.
scene_light_remove :: proc(r: ^Renderer, index: u32) {
	s := &r.scene
	if int(index) >= len(s.lights) {return}
	gone := s.lights[index]
	scattering_changed(&s.occluders, gone)
	scene_changed_near(s, gone.position_range.xyz, gone.position_range.w)
	unordered_remove(&s.lights, int(index))
	unordered_remove(&s.light_shadowless, int(index))
	s.lights_stale, s.lights_changed = true, true
	// What it lit is new, wherever: every light counts as moved.
	s.occluders.light_count = LIGHT_MOVES_MAX + 1
}

// The lights once a frame, whatever the updates before it were: the units of
// the strongest (scene_light_scale), a blackout, and their tree built again
// when lights came, went or took another kind, or it costs too much
// (LIGHT_TREE_REFIT_SLACK). False without memory for the tree: the lights
// stay as the GPU has them.
@(private)
scene_lights_settle :: proc(r: ^Renderer) -> bool {
	s := &r.scene
	if s.lights_changed {
		s.light_key, s.light_flux = 0, 0
		for l in s.lights {
			s.light_key = max(s.light_key, l.color_intensity.w * luminance_of(l.color_intensity.xyz) / s.lights_scale)
			if light_in_volume(&r.ddgi, l) {s.light_flux += light_flux(l)}
		}
		scene_light_scale(r, s.sun, s.environment)
	}
	// A blackout: how much the light of the whole scene changed since the frame before, as a sum.
	flux := sky_flux(s.sun, s.environment, s.lights_scale) + s.light_flux
	if abs(flux - s.flux_seen) > GI_BLACKOUT_SHARE * max(flux, s.flux_seen) {
		scene_relit(s)
		// The distance field and the geometry of cached hits still stand.
		if r.ddgi.valid && r.ddgi.needs_clear == .None && flux < GI_BLACKOUT_RETAIN * s.flux_seen {
			r.ddgi.needs_clear = .Light
		}
		r.gi_warm_spread = max(r.gi_warm_spread, ddgi_warm_frames(&r.ddgi, GI_BLACKOUT_UPDATES))
	}
	s.flux_seen = flux
	if s.light_refits > LIGHT_REFITS_MAX && !s.lights_stale {s.light_tree_cost = light_tree_refit_all(s.light_tree[:], s.lights[:], light_reach_cut(s.lights_scale))}
	s.light_refits = 0
	if s.lights_stale || s.light_tree_cost > s.light_tree_built * LIGHT_TREE_REFIT_SLACK {
		if !light_tree_rebuild(s, !r.settings.local_shadows) {set_error(r, "light tree of %d lights: out of memory", len(s.lights));return false}
		// An index names the same light only while the set holds.
		if s.lights_stale {s.light_revision += 1}
		s.lights_stale, s.lights_dirty = false, true
	}
	if s.lights_dirty {
		clear(&s.light_ranges)
		clear(&s.light_node_ranges)
	}
	return true
}

// Room for count lights and their tree: with it scene_lights_settle does not
// run out of memory. False without memory.
@(private = "file")
lights_reserve :: proc(s: ^Scene_State, count: int) -> bool {
	count := cap(s.lights) if count <= cap(s.lights) else count + max(16, count / 4)
	return reserve(&s.lights, count) == nil && reserve(&s.light_shadowless, count) == nil && light_tree_reserve(&s.light_tree, &s.light_keys, &s.light_leaves, count)
}

// Builds the tree of the lights again, every one without shadows while
// unshadowed. False without memory: it stays as it was.
@(private = "file")
light_tree_rebuild :: proc(s: ^Scene_State, unshadowed: bool) -> bool {
	built := light_tree_build(&s.light_tree, &s.light_keys, &s.light_leaves, s.lights[:], s.light_shadowless[:], unshadowed, light_reach_cut(s.lights_scale)) or_return
	s.light_tree_built, s.light_tree_cost = built, built
	return true
}

// The light scale for the local lights of the scene with a sun and an
// environment. A new one, which only a change of many times in the strongest
// light gives, is a change of units: what the histories hold of light
// (radiance, probes) is brought to it in the next frame
// (histories_rescale), and none starts over.
@(private)
scene_light_scale :: proc(r: ^Renderer, sun: Sun_Desc, environment: Environment) -> f32 {
	s := &r.scene
	key := max(s.light_key, luminance_of(environment.sky))
	if sun.enabled {key = max(key, sun.illuminance * luminance_of(sun.color) / math.PI)}
	scale := light_scale_of(s.light_scale, key)
	if scale != s.lights_scale {
		ratio := scale / s.lights_scale
		for &l in s.lights {l.color_intensity.w *= ratio}
		s.light_flux *= ratio
		s.flux_seen *= ratio
		if !s.lights_stale {s.light_tree_cost = light_tree_refit_all(s.light_tree[:], s.lights[:], light_reach_cut(scale))}
		s.lights_dirty = true
	}
	if s.light_scale > 0 && scale != s.light_scale {r.light_rescale = (r.light_rescale if r.light_rescale > 0 else 1) * scale / s.light_scale}
	s.light_scale, s.lights_scale = scale, scale
	return scale
}

// What multiplies all the indirect light the views and media take: the light
// of the probe volume, or of the sky that stands for it without GI. The probes
// gather without it, so a change shows in the frame it is made.
scene_set_indirect :: proc(r: ^Renderer, scale: f32) {r.scene.indirect = light_share(scale)}

// Changes the view environment without uploading geometry or rebuilding the
// TLAS. A preview lighting toggle can discard radiance history in-place.
scene_set_environment :: proc(r:^Renderer,sun:Sun_Desc,environment:Environment,reset_history:bool=false) {
    // The previous world's strongest local light is stale until scene_lights_settle.
    if !r.scene.lights_changed {scene_light_scale(r,sun,environment)}
    normalized:=sun
    if linalg.length(normalized.direction)>1e-6 {normalized.direction=linalg.normalize(normalized.direction)} else {normalized.enabled=false}
    normalized.indirect,normalized.scattering=light_share(sun.indirect),light_share(sun.scattering)
    if r.scene.sun!=normalized || r.scene.environment!=environment {scene_relit(&r.scene)}
    // A sun that turns by less than its radius moves its shadows by less than their penumbra.
    before:=r.scene.sun
    if normalized.enabled && (!before.enabled || before.shadowless!=normalized.shadowless || linalg.dot(before.direction,normalized.direction)<math.cos(max(r.settings.sun_radius,SUN_RADIUS))) {r.scene.occluders.sun=true}
    r.scene.sun=normalized;r.scene.environment=environment
    if reset_history {
        renderer_reset_history(r)
    }
}

// Discard temporal radiance after a document reset or an environment change.
// A reset camera also discards the previous motion-vector matrices.
renderer_reset_history :: proc(r:^Renderer,reset_camera:bool=false) {
    ddgi_release(r)
    scene_changed(&r.scene)
    r.gi_warm=true
    for view in views_all(r) {
        view.targets.taa_valid=false
        view.targets.hiz_valid=false
        if reset_camera {view.has_previous=false}
    }
}

@(private)
highlight_flags :: proc "contextless" (level: u8) -> u32 {return (u32(level) << INSTANCE_HIGHLIGHT_SHIFT) & INSTANCE_HIGHLIGHT_MASK}

// The most the lists that grow asked for (the lists of the cull and the
// material points): a list that dropped asked for what it held and what it
// dropped; one that did not, for no more than the mark it started from; the
// lists of the raster of the visibility target, for what the rounds of a
// frame wrote; the clusters of the instances drawn by themselves, for what a
// view drew. The host keeps them by scene, so that a scene seen again starts
// its lists there and drops nothing the first time.
Capacity_Marks :: struct {
	cull:          [Cull_List]u32,
	points:        u32,
	draw_clusters: u32,
}

// The most a mark asks of a list of the cull, in entries: one read from
// elsewhere past it is taken at it.
CULL_MARK_MAX :: 1 << 24

renderer_capacity_marks :: proc "contextless" (r: ^Renderer) -> Capacity_Marks {
	return {r.scene.cull_wanted, r.points.wanted, r.scene.draw_clusters_wanted}
}

// The lists grow to marks before the next frame, as after a frame that asked
// for them, and keep what they hold beyond them; what they ask for from now
// on counts from marks.
renderer_capacity_marks_set :: proc "contextless" (r: ^Renderer, marks: Capacity_Marks) {
	most := CULL_MOST
	for &wanted, list in r.scene.cull_wanted {wanted = min(marks.cull[list], most[list])}
	r.scene.raster_shadow_until, r.scene.raster_shadow_wanted = 0, {}
	raster_view_hold(r)
	r.points.wanted = min(marks.points, POINTS_MAX)
	r.scene.draw_clusters_wanted = min(marks.draw_clusters, DRAW_CLUSTERS_MAX)
}

// Keep the active TLAS if either allocation for a replacement fails.
@(private)
tlas_room :: proc(r: ^Renderer, extra: int) -> bool {
	s, d := &r.scene, r.device
	count := max(len(s.instances) + s.batch.hw_count + extra, 1)
	if count <= int(s.tlas_capacity) {return true}
	capacity := max(count + count / 2, 64)
	tlas := rhi.tlas_create(d, u32(capacity), "scene tlas")
	if tlas == 0 {return false}
	buffer := rhi.buffer_create(d, {size = u64(capacity) * size_of(rhi.Tlas_Instance),
	                              usage = {.Storage}, name = "tlas instances"})
	if buffer == 0 {rhi.accel_destroy(d, tlas);return false}
	if s.tlas != 0 {rhi.accel_destroy(d, s.tlas)}
	if s.tlas_instance_buffer != 0 {rhi.buffer_destroy(d, s.tlas_instance_buffer)}
	s.tlas, s.tlas_instance_buffer, s.tlas_capacity = tlas, buffer, u32(capacity)
	s.tlas_dirty = true
	return true
}

// Allocate first so a refused reservation leaves the previous draw intact.
@(private)
scene_table_room :: proc(r: ^Renderer, buffer: ^rhi.Buffer, held: ^int, count, stride: int,
                         name: string, minimum := 64, dirty: ^bool = nil) -> bool {
	if count <= held^ && buffer^ != 0 {return true}
	capacity := max(count + count / 2, minimum)
	next := rhi.buffer_create(r.device, {size = u64(capacity * stride), usage = {.Storage}, name = name})
	if next == 0 {return false}
	if buffer^ != 0 {rhi.buffer_destroy(r.device, buffer^)}
	buffer^, held^ = next, capacity
	if dirty != nil {dirty^ = true}
	return true
}

// A staged block needs a row, a candidate per slot and per group, and at
// most one leaf of the software TLAS. Only a draw writes the rows.
@(private)
instance_tables_room :: proc(r: ^Renderer, preparing: bool) -> bool {
	s, b := &r.scene, &r.scene.batch
	rows := len(b.records) - len(b.free) if preparing else len(b.rows)
	count := len(s.instances) + rows
	candidates := len(s.instances) + int(b.slots) + int(b.slots) / BATCH_GROUP
	if !scene_table_room(r, &s.instance_buffer, &s.instance_capacity, count, size_of(Gpu_Instance),
	                     "instances", dirty = &s.instances_dirty) ||
	   !scene_table_room(r, &s.candidate_buffer, &s.candidate_capacity, candidates, size_of(u32),
	                     "occlusion candidates") {return false}
	if r.hardware_rt {return true}
	nodes, refs := len(s.tlas_nodes), len(s.tlas_refs)
	if preparing {nodes, refs = max(nodes, 2 * count), max(refs, count)}
	return scene_table_room(r, &s.tlas_node_buffer, &s.tlas_node_capacity, nodes,
	                        size_of(Gpu_Bvh_Node), "tlas nodes", 128, &s.instances_dirty) &&
	       scene_table_room(r, &s.tlas_ref_buffer, &s.tlas_ref_capacity, refs,
	                        size_of(u32), "tlas refs", 128, &s.instances_dirty)
}

// A view shares one round's worth of positions across its cull phases and
// overflow rounds. Clusters beyond that budget use their original hook values.
MOVED_POSITION_WORDS :: 3 * CULL_START[.Raster_Vertices]

// The clusters from the region of a camera in the visible list to the next: their
// capacity, up to where a storage buffer may be bound from.
@(private)
visible_stride :: proc "contextless" (capacity: u32) -> u32 {return (capacity + 63) &~ 63}

// The region a nested view (from 0) lists its clusters in; that of the view is the first.
@(private)
visible_region :: proc "contextless" (s: ^Scene_State, nested: int) -> u64 {
	return u64(visible_stride(s.cull_capacity[.Visible])) * u64(nested + 1) * size_of(Gpu_Visible_Cluster)
}

// Room for the regions of so many nested views. The view, and those before,
// listed theirs in this frame already: a larger list takes them over.
@(private)
visible_regions_ensure :: proc(r: ^Renderer, cmd: ^rhi.Command_List, nested: int) -> bool {
	s := &r.scene
	if u32(nested) < s.visible_regions {return true}
	next := rhi.buffer_create(r.device, {size = visible_region(s, nested), usage = {.Storage}, name = "visible clusters"})
	if next == 0 {set_error(r, "visible clusters of the nested views: %s", rhi.device_error(r.device)); return false}
	rhi.cmd_copy_buffer(cmd, s.visible_buffer, 0, next, 0, rhi.buffer_size(r.device, s.visible_buffer))
	rhi.buffer_destroy(r.device, s.visible_buffer)
	s.visible_buffer, s.visible_regions = next, u32(nested) + 1
	return true
}

// Ensures GPU capacity for the current instance/light sets (between frames).
@(private)
ensure_scene_capacity :: proc(r: ^Renderer) -> bool {
	s := &r.scene
	d := r.device
	if !materials_grow(r, 1) {return false}
	if len(s.materials) > s.material_capacity || s.material_buffer == 0 {
		capacity := max(len(s.materials) + len(s.materials) / 2, 32)
		if s.material_buffer != 0 {rhi.buffer_destroy(d, s.material_buffer)}
		s.material_buffer = rhi.buffer_create(d, {size = u64(capacity * size_of(Gpu_Material_Row)), usage = {.Storage}, name = "materials"})
		s.material_capacity = capacity
		s.materials_dirty = true
	}
	if !instance_tables_room(r, false) {
		set_error(r, "instance tables: %s", rhi.device_error(d))
		return false
	}
	// The lists of the cull of a view: what passes their capacity is dropped
	// and counted, and they grow to what the frame that dropped asked for.
	if s.cull_state_buffer == 0 {
		s.cull_state_buffer = rhi.buffer_create(d, {size = size_of(Gpu_Cull_State), usage = {.Storage, .Indirect}, name = "cull state"})
	}
	if s.depth_buckets == 0 {
		s.depth_buckets = rhi.buffer_create(d, {size = DEPTH_BUCKET_WORDS * size_of(u32), usage = {.Storage}, name = "depth buckets of the tested bins"})
	}
	// The region of the pages grows for those that found no room.
	pages_region_need(r)
	start, most := CULL_START, CULL_MOST
	for list in Cull_List {
		buffer := [Cull_List]^rhi.Buffer{.Chunks = &s.chunk_buffer, .Visible = &s.visible_buffer, .Candidates = &s.cluster_candidate_buffer, .Shadow_Groups = &s.shadow_groups, .Shadow_Chunks = &s.shadow_chunks, .Shadow_Entries = &s.shadow_entries, .Raster_Vertices = &s.raster_vertices, .Raster_Triangles = &s.raster_indices}[list]
		wanted := s.cull_wanted[list]
		// The same lists hold a round of the view or a round of the maps.
		if list >= .Raster_Vertices {
			k := int(list) - int(Cull_List.Raster_Vertices)
			if s.raster_share[k] == 0 || wanted > s.raster_share[k] {s.raster_share[k] = max(wanted + wanted / RASTER_LIST_SLACK, start[list], s.raster_share[k])}
			shadow := raster_round_share(s.raster_shadow_wanted[k])
			wanted = max(s.raster_share[k], shadow + shadow / RASTER_LIST_SLACK)
		}
		wanted = min(wanted, most[list])
		if buffer^ != 0 && wanted <= s.cull_capacity[list] {continue}
		// Every list grows by half again, the raster too: a few more clusters each
		// frame would otherwise remake its lists of tens of megabytes over and over.
		capacity := min(max(wanted + wanted / 2, start[list], s.cull_capacity[list]), most[list])
		if buffer^ != 0 {rhi.buffer_destroy(d, buffer^)}
		names := [Cull_List]string{.Chunks = "cull chunks", .Visible = "visible clusters", .Candidates = "cluster occlusion candidates", .Shadow_Groups = "shadow map batch groups", .Shadow_Chunks = "shadow map chunks", .Shadow_Entries = "shadow map clusters", .Raster_Vertices = "vertices of the raster", .Raster_Triangles = "triangles of the raster"}
		entries := [Cull_List]u64{.Chunks = size_of([2]u32), .Visible = size_of(Gpu_Visible_Cluster), .Candidates = size_of([2]u32), .Shadow_Groups = size_of(u32), .Shadow_Chunks = size_of([4]u32), .Shadow_Entries = size_of(Gpu_Visible_Cluster), .Raster_Vertices = abi.RASTER_VERTEX_WORDS * size_of(u32), .Raster_Triangles = size_of([3]u32)}
		size := u64(capacity) * entries[list]
		if list == .Visible {
			s.visible_regions = max(s.visible_regions, 1)
			size = u64(visible_stride(capacity)) * entries[list] * u64(s.visible_regions)
		}
		buffer^ = rhi.buffer_create(d, {size = size, usage = {.Storage, .Index} if list == .Raster_Triangles else {.Storage}, name = names[list]})
		made := buffer^ != 0
		// What a list holds besides, an entry for each of its own.
		// header: bytes before those entries.
		also: [4]struct {buffer: ^rhi.Buffer, entry: u64, name: string, header: u64}
		rows :: u64(abi.RASTER_PROGRAM_WORDS * size_of(u32))
		#partial switch list {
		case .Visible:
			also = {{&s.listed_buffer, size_of([4]u32), "visible clusters as listed", 0}, {&s.raster_entries, abi.RASTER_ENTRY_WORDS * size_of(u32), "visible clusters for the raster", 0}, {&s.program_entries, size_of(u32), "visible clusters by vertex program", rows}, {}}
			// Only a project with a batch hook declares this binding.
			for binding in r.shader_codes[.Cull_Bins_Comp].bindings {
				if binding.slot == SLOT_PASS3 {
					also[3] = {&s.visible_moved, abi.MOVED_CLUSTER_WORDS * size_of(u32), "visible batch deformation", u64(MOVED_POSITION_WORDS) * size_of(u32)}
					break
				}
			}
		case .Shadow_Entries: also[0], also[1] = {&s.shadow_raster_entries, abi.RASTER_ENTRY_WORDS * size_of(u32), "shadow map clusters for the raster", 0}, {&s.shadow_program_entries, size_of(u32), "shadow map clusters by vertex program", rows}
		case .Raster_Triangles: also[0] = {&s.raster_ids, size_of(u32), "triangles of the visibility raster by name", 0}
		}
		for other in also {
			if other.buffer == nil {continue}
			if other.buffer^ != 0 {rhi.buffer_destroy(d, other.buffer^)}
			other.buffer^ = rhi.buffer_create(d, {size = other.header + u64(capacity) * other.entry, usage = {.Storage, .Indirect} if other.header != 0 else {.Storage}, name = other.name})
			made &&= other.buffer^ != 0
		}
		s.cull_capacity[list] = capacity if made else 0
	}
	drawn := cluster_draws_ensure(r)
	// The native TLAS holds the instances and those of the batches rays meet.
	if r.hardware_rt && !tlas_room(r, s.batch.reserved_rays) && s.batch.reserved_rays > 0 {
		tlas_room(r, 0)
	}
	lights := max(len(s.lights), 1)
	// The lights extensions write on the GPU keep the tail, after a header and before their grid: it grows and stays.
	tail_lights := max(s.dynamic_light_capacity, int(r.dynamic_lights.asked))
	if lights > s.light_capacity || tail_lights > s.dynamic_light_capacity || s.light_buffer == 0 {
		capacity := max(lights + lights / 2, 32) if lights > s.light_capacity || s.light_buffer == 0 else s.light_capacity
		tail := 1 + tail_lights + abi.DYNAMIC_LIGHT_GRID_LIGHTS if tail_lights > 0 else 0
		if s.light_buffer != 0 {rhi.buffer_destroy(d, s.light_buffer)}
		s.light_buffer = rhi.buffer_create(d, {size = u64((capacity + tail) * size_of(Gpu_Light)), usage = {.Storage}, name = "lights"})
		s.light_capacity, s.dynamic_light_capacity, s.dynamic_grid = capacity, tail_lights, false
		s.lights_dirty = true
		r.dynamic_lights.copied = 0
	}
	if len(s.light_tree) > s.light_tree_capacity || s.light_tree_buffer == 0 {
		capacity := max(len(s.light_tree) + len(s.light_tree) / 2, 64)
		if s.light_tree_buffer != 0 {rhi.buffer_destroy(d, s.light_tree_buffer)}
		s.light_tree_buffer = rhi.buffer_create(d, {size = u64(capacity * size_of(Gpu_Light_Node)), usage = {.Storage}, name = "light tree"})
		s.light_tree_capacity = capacity
		s.lights_dirty = true
	}
	ok := s.material_buffer != 0 && s.cull_state_buffer != 0 && s.chunk_buffer != 0 && s.visible_buffer != 0 && s.listed_buffer != 0 && s.raster_entries != 0 && s.cull_capacity[.Visible] != 0 && s.program_entries != 0 && s.raster_vertices != 0 && s.raster_indices != 0 && s.raster_ids != 0 && drawn && s.depth_buckets != 0 && s.cluster_candidate_buffer != 0 && s.light_buffer != 0 && s.light_tree_buffer != 0
	if !ok {set_error(r, "scene buffers: %s", rhi.device_error(d))}
	return ok
}

@(private)
upload_transient :: proc(r: ^Renderer, cmd: ^rhi.Command_List, data: []$T, target: rhi.Buffer, offset: u64 = 0) -> bool {
	if len(data) == 0 {return true}
	bytes := slice_bytes(data)
	t := rhi.frame_alloc(r.device, u64(len(bytes)), 16)
	if t.ptr == nil {set_error(r, "transient ring exhausted uploading %d bytes", len(bytes)); return false}
	copy(([^]u8)(t.ptr)[:len(bytes)], bytes)
	rhi.cmd_copy_buffer(cmd, t.buffer, t.offset, target, offset, u64(len(bytes)))
	return true
}

// Marks an instance of the table to go to the GPU alone with the next frame.
@(private)
instance_touch :: proc(s: ^Scene_State, index: u32) {
	word, bit := &s.touched[index >> 6], u64(1) << (index & 63)
	if word^ & bit != 0 {return}
	word^ |= bit
	s.touched_count += 1
}

// The next run of touched instances that starts at `from` or after it. False past the last one.
@(private)
touched_range :: proc(s: ^Scene_State, from: u32) -> (range: Pool_Range, ok: bool) {
	words := u32(len(s.touched))
	first := from
	for {
		if first >> 6 >= words {return}
		if rest := s.touched[first >> 6] >> (first & 63); rest != 0 {
			first += u32(intrinsics.count_trailing_zeros(rest))
			break
		}
		first = ((first >> 6) + 1) << 6
	}
	end := first
	for end >> 6 < words {
		// The bits the shift brings in are not of the word: without a clear one the run goes on in the next.
		if rest := ~s.touched[end >> 6] >> (end & 63); rest != 0 {
			end += u32(intrinsics.count_trailing_zeros(rest))
			break
		}
		end = ((end >> 6) + 1) << 6
	}
	return {first, end - first}, true
}

// The table keeps `count` instances: those past them are touched no more.
@(private)
touched_trim :: proc(s: ^Scene_State, count: int) {
	for range, ok := touched_range(s, u32(count)); ok; range, ok = touched_range(s, range.first + range.count) {s.touched_count -= int(range.count)}
	words := (count + 63) / 64
	base.truncate(&s.touched, words)
	if count & 63 != 0 && words <= len(s.touched) {s.touched[words - 1] &= (u64(1) << uint(count & 63)) - 1}
}

// The touched instances, each run of them to its place in the table.
@(private = "file")
upload_touched :: proc(r: ^Renderer, cmd: ^rhi.Command_List) -> bool {
	s := &r.scene
	size := u64(size_of(Gpu_Instance))
	t := rhi.frame_alloc(r.device, u64(s.touched_count) * size, 16)
	if t.ptr == nil {set_error(r, "transient ring exhausted uploading %d instances", s.touched_count); return false}
	at := u64(0)
	for range, ok := touched_range(s, 0); ok; range, ok = touched_range(s, range.first + range.count) {
		bytes := slice_bytes(s.instances[range.first:][:range.count])
		mem.copy(rawptr(uintptr(t.ptr) + uintptr(at)), raw_data(bytes), len(bytes))
		rhi.cmd_copy_buffer(cmd, t.buffer, t.offset + at, s.instance_buffer, u64(range.first) * size, u64(len(bytes)))
		at += u64(len(bytes))
	}
	return true
}

// The rows of data in ranges, each to its place in target past base rows.
@(private)
upload_ranges :: proc(r: ^Renderer, cmd: ^rhi.Command_List, data: []$T, ranges: []Pool_Range, target: rhi.Buffer, base := 0) -> bool {
	rows := 0
	for range in ranges {rows += int(range.count)}
	if rows == 0 {return true}
	size := u64(size_of(T))
	t := rhi.frame_alloc(r.device, u64(rows) * size, 16)
	if t.ptr == nil {set_error(r, "transient ring exhausted uploading %d rows", rows); return false}
	at := u64(0)
	for range in ranges {
		bytes := slice_bytes(data[range.first:][:range.count])
		mem.copy(rawptr(uintptr(t.ptr) + uintptr(at)), raw_data(bytes), len(bytes))
		rhi.cmd_copy_buffer(cmd, t.buffer, t.offset + at, target, u64(base + int(range.first)) * size, u64(len(bytes)))
		at += u64(len(bytes))
	}
	return true
}

// After an upload: what was drawn in motion is at rest in the next frame,
// previous = current, and goes once more; what was at rest is done.
@(private)
touched_settle :: proc(s: ^Scene_State) {
	for range, ok := touched_range(s, 0); ok; range, ok = touched_range(s, range.first + range.count) {
		for index in range.first ..< range.first + range.count {
			inst := &s.instances[index]
			if inst.prev_world != inst.world {
				inst.prev_world = inst.world
				continue
			}
			s.touched[index >> 6] &~= u64(1) << (index & 63)
			s.touched_count -= 1
		}
	}
}

// Records uploads of dirty scene data and the hardware TLAS build.
@(private)
upload_scene :: proc(r: ^Renderer, cmd: ^rhi.Command_List, frame: Frame_Desc, trace: bool) -> bool {
	s := &r.scene
	zone := render_zone_begin(r, "poses")
	posed := poses_record(r, cmd, frame, trace)
	base.profile_end(zone)
	if !posed {return false}
	rhi.cmd_timestamp(cmd, "scene tables")
	// What the frame's transient memory has no room for stays dirty and goes
	// with the next frame: the GPU never falls behind the scene unnoticed.
	if s.active_programs_dirty || s.materials_dirty || len(s.material_ranges) > 0 || s.instances_dirty || s.batch.changed {
		scene_active_programs_update(s)
	}
	ok := true
	if s.materials_dirty {
		if upload_transient(r, cmd, s.materials[:], s.material_buffer) {
			s.materials_dirty = false
			clear(&s.material_ranges)
		} else {ok = false}
	} else if len(s.material_ranges) > 0 {
		if upload_ranges(r, cmd, s.materials[:], s.material_ranges[:], s.material_buffer) {clear(&s.material_ranges)} else {ok = false}
	}
	// Only rays traced by software walk the tree of instances.
	tree := !r.hardware_rt
	if s.instances_dirty {
		if upload_transient(r, cmd, s.instances[:], s.instance_buffer) && batches_upload(r, cmd, true) && (!tree || upload_transient(r, cmd, s.tlas_nodes[:], s.tlas_node_buffer) && upload_transient(r, cmd, s.tlas_refs[:], s.tlas_ref_buffer)) {
			s.instances_dirty = false
			s.tlas_nodes_dirty, s.tlas_refs_dirty = false, false
			touched_settle(s)
		} else {ok = false}
	} else {
		if !batches_upload(r, cmd, false) {ok = false}
		if s.touched_count > 0 {
			if upload_touched(r, cmd) {touched_settle(s)} else {ok = false}
		}
		if s.tlas_nodes_dirty {
			if !tree || upload_transient(r, cmd, s.tlas_nodes[:], s.tlas_node_buffer) && (!s.tlas_refs_dirty || upload_transient(r, cmd, s.tlas_refs[:], s.tlas_ref_buffer)) {
				s.tlas_nodes_dirty, s.tlas_refs_dirty = false, false
			} else {ok = false}
		}
	}
	if s.lights_dirty {s.light_grid_stale = true}
	if s.lights_dirty {
		if upload_transient(r, cmd, s.lights[:], s.light_buffer) && upload_transient(r, cmd, s.light_tree[:], s.light_tree_buffer) {
			s.lights_dirty = false
			clear(&s.light_ranges)
			clear(&s.light_node_ranges)
		} else {ok = false}
	} else if len(s.light_ranges) > 0 || len(s.light_node_ranges) > 0 {
		if upload_ranges(r, cmd, s.lights[:], s.light_ranges[:], s.light_buffer) && upload_ranges(r, cmd, s.light_tree[:], s.light_node_ranges[:], s.light_tree_buffer) {
			clear(&s.light_ranges)
			clear(&s.light_node_ranges)
		} else {ok = false}
	}
	dynamic_lights_settle(r, cmd)
	zone = render_zone_begin(r, "light grid")
	ok &&= light_grid_update(r)
	base.profile_end(zone)
	return ok
}

// The trees of the poses that changed, once the extensions wrote their
// vertices, and the native TLAS over them.
@(private)
deformables_record :: proc(r: ^Renderer, cmd: ^rhi.Command_List, eyes: []Vec3, trace: bool) -> bool {
	s := &r.scene
	if !poses_refit(r, cmd, eyes, trace) {return false}
	// Keep the dirty instance list until a frame actually reads it.
	if trace && r.hardware_rt && s.tlas_dirty && s.tlas != 0 {
		rhi.cmd_timestamp(cmd, "tlas build")
		instances, same := tlas_instances_record(r, cmd)
		refit, built: bool
		if instances >= 0 {
			refit, built = rhi.cmd_build_tlas(cmd, s.tlas, s.tlas_instance_buffer, 0, u32(instances), same)
		}
		if built {
			if refit {s.ray_builds.tlas_refit += 1} else {s.ray_builds.tlas += 1}
			s.tlas_dirty = false
			r.tlas_problem = ""
		} else {
			clear(&s.tlas_members)
			// It stays dirty: the next frame tries again, and rays traced by
			// hardware meet nothing until one builds it.
			r.tlas_problem = fmt.bprintf(r.tlas_buffer[:], "the native TLAS of %d instances was not built (%s): rays traced by hardware meet nothing until it is. Fewer instances of batches that rays meet (Casts_Shadow, Ray_Visible), or rays traced by software (Settings.trace_mode = .Software), avoid it", len(s.hw_instances) + s.batch.hw_count, rhi.device_error(r.device))
		}
	}
	// Rays traced by software walk the tree of instances, uploaded with them:
	// nothing waits for a native one. Turning hardware rays on marks it again.
	if !r.hardware_rt {s.tlas_dirty = false}
	return true
}

scene_destroy :: proc(r: ^Renderer) {
	s := &r.scene
	d := r.device
	batches_destroy(r)
	for &p in s.poses {
		if !p.alive {continue}
		if p.blas != 0 && d != nil {rhi.accel_destroy(d, p.blas)}
		delete(p.traced, p.allocator)
		delete(p.traced_morph, p.allocator)
		skin_binding_release(r, p.binding)
	}
	for &m in s.meshes {skin_binding_release(r, m.skin_binding); mesh_stream_free(m.stream); for ray in m.rays[:m.ray_count] {if ray.blas != 0 {rhi.accel_destroy(d, ray.blas)}}}
	skin_pool_destroy(d, &s.skin_joints)
	skin_pool_destroy(d, &s.skin_influences)
	skin_pool_destroy(d, &s.morph_ranges)
	skin_pool_destroy(d, &s.morph_deltas)
	skin_pool_destroy(d, &s.morph_weights)
	skin_pool_destroy(d, &s.tangent_welds)
	if s.tangent_accum != 0 {rhi.buffer_destroy(d, s.tangent_accum)}
	pages_destroy(r)
	if s.light_grid_lists != 0 {rhi.texture_destroy(d, s.light_grid_lists)}
	if s.tlas != 0 {rhi.accel_destroy(d, s.tlas)}
	for b in s.geometry_staging {if b != 0 {rhi.buffer_destroy(d, b)}}
	for move in s.pool_moves {if move.from != 0 {rhi.buffer_destroy(d, move.from)}}
	for b in ([]rhi.Buffer{s.vertex_buffer, s.index_buffer, s.mesh_buffer, s.blas_node_buffer, s.blas_triangle_buffer, s.instance_buffer, s.material_buffer, s.tlas_node_buffer, s.tlas_ref_buffer, s.viewmodel_list, s.cull_state_buffer, s.chunk_buffer, s.visible_buffer, s.listed_buffer, s.raster_entries, s.visible_moved, s.raster_vertices, s.raster_indices, s.raster_ids, s.draws, s.draw_clusters, s.depth_buckets, s.cluster_candidate_buffer, s.shadow_groups, s.shadow_chunks, s.shadow_entries, s.shadow_raster_entries, s.program_entries, s.shadow_program_entries, s.candidate_buffer, s.light_buffer, s.light_tree_buffer, s.light_grid_buffer, s.tlas_instance_buffer}) {
		if b != 0 {rhi.buffer_destroy(d, b)}
	}
	if s.pool_regions[.Vertex].data != nil {base.region_release(&s.pool_regions[.Vertex])} else {delete(s.vertices)}
	if s.pool_regions[.Index].data != nil {base.region_release(&s.pool_regions[.Index])} else {delete(s.indices)}
	delete(s.meshes)
	delete(s.poses)
	delete(s.free_poses)
	delete(s.pose_active)
	if s.pool_regions[.Node].data != nil {base.region_release(&s.pool_regions[.Node])} else {delete(s.blas_nodes)}
	delete(s.blas_triangles)
	delete(s.free_meshes);delete(s.mesh_dirty);delete(s.colors)
	for ranges in s.pool_free {delete(ranges)}
	for ranges in s.pool_dirty {delete(ranges)}
	delete(s.translucent)
	delete(s.decals)
	delete(s.decal_runs)
	delete(s.instances)
	delete(s.instance_lists)
	delete(s.viewmodel_instances)
	delete(s.viewmodel_list_words)
	delete(s.instance_next)
	delete(s.instance_prev)
	delete(s.instance_pose)
	delete(s.instance_pose_next)
	delete(s.instance_pose_prev)
	delete(s.overlays)
	delete(s.writers)
	delete(s.materials)
	delete(s.material_ranges)
	delete(s.instance_keys)
	delete(s.displaced)
	delete(s.material_versions)
	delete(s.material_users)
	delete(s.material_links)
	delete(s.tlas_nodes)
	delete(s.tlas_refs)
	delete(s.tlas_items)
	delete(s.tlas_scratch)
	delete(s.tlas_scratch_refs)
	delete(s.touched)
	delete(s.alone)
	delete(s.hw_instances)
	delete(s.tlas_members)
	delete(s.lights)
	delete(s.light_tree)
	delete(s.light_keys)
	delete(s.light_leaves)
	delete(s.light_shadowless)
	delete(s.light_ranges)
	delete(s.light_node_ranges)
	s^ = {}
}
