package mirai_render

import "core:fmt"
import "core:hash"
import "core:mem"
import "mirai:rhi"

// A render pipeline: the passes that make the image of a view, in the order
// they are declared. Each pass says what it reads and writes; the stages of
// the renderer bring their own declaration. Compiling a pipeline checks that
// every pass finds what it reads written before it, leaves out the passes
// whose results nothing reads, and works out when the resources of the
// pipeline itself are in use, so those that never are at once share memory.

// The work of a view, in the stages of the renderer, and the passes of a
// pipeline of its own.
Render_Stage :: enum u8 {
	Custom,       // a pass of the pipeline: record dispatches over the resources it declares
	Geometry,     // culling, depth pyramid, decals, G-buffer, the Decal, Simulate and Gbuffer stages of extensions and the selection mask
	Nested,       // the Mask passes of extensions and the G-buffers of the nested views they add
	Direct,       // the sun and the local lights
	World,        // the probe volume, with the first view of the window
	Indirect,     // the light of the probe volume at each pixel, with its contact occlusion
	Composite,    // direct and indirect light, emission
	Lit,          // the Lit passes of extensions: what lies between the eye and the lit opaque scene
	Transparency, // overlays, glass and the Blend stage of extensions
	Resolve,      // temporal anti-aliasing and upscaling
	Output,       // PostProcess stack, tonemap, selection outline and what is drawn over the image
}

// What the passes of a pipeline and the nodes of extensions (frame_node) read
// and write. Custom0 to Custom47 are made by the pipeline that declares them,
// for each view drawn with it. Where the linear depth is empty (nothing
// drawn), Albedo, Normal, Emission and Reflectance hold nothing defined; the
// motion there is 0. Those after Custom47 are of nodes alone (pass_resource).
Render_Resource :: enum u8 {
	None,
	Depth,        // the depth buffer, reversed (1 nearest): stages write it, a custom pass reads it
	Exposure,     // the buffer of the exposure of the view (Gpu_Exposure), as the Output stage of the frame before left it
	Albedo,       // base color, metallic in alpha
	Normal,       // world normal, roughness in alpha
	Emission,     // emission, occlusion in alpha
	Motion,       // motion vectors: the offset of each pixel to the previous frame in UV
	Opaque_Depth, // distance along the view to the opaque scene; negative in a nested view: what fog, absorption, refraction and occlusion measure against
	Reflectance,  // F0 and F90 of surfaces that reflect unlike the default
	Hiz,          // the depth pyramid
	Reactive,     // light or color changes the motion of a pixel cannot explain (R8)
	Composition,  // RG8, accumulated transparent coverage and the nearest sheet's contribution
	Highlight,    // the selection mask
	Direct,       // reflected direct light
	Gi,           // the light of the probe volume at each point of the direct light (a point for each scale x scale pixels): around the normal by its contact occlusion and around the specular lobe, packed (light_pack); written by a custom pass in place of the Indirect stage, the diffuse indirect light itself (rgb, RGBA32_Float), which the composite takes in place of the probe volume's and which keeps what the pass left in the frame before
	Probes,       // the irradiance of the probe volume, shared by every view
	Display,      // the image before temporal resolve
	Taa,          // the resolved image at output size, kept for the next frame
	Ldr,          // the final image; for the passes after the Output stage, without what is drawn over it
	Generated,    // the image shown between the frame before and this one, at output size: the passes after the Output stage write it
	Custom0, Custom1, Custom2, Custom3, Custom4, Custom5, Custom6, Custom7,
	Custom8, Custom9, Custom10, Custom11, Custom12, Custom13, Custom14, Custom15,
	Custom16, Custom17, Custom18, Custom19, Custom20, Custom21, Custom22, Custom23,
	Custom24, Custom25, Custom26, Custom27, Custom28, Custom29, Custom30, Custom31,
	Custom32, Custom33, Custom34, Custom35, Custom36, Custom37, Custom38, Custom39,
	Custom40, Custom41, Custom42, Custom43, Custom44, Custom45, Custom46, Custom47,
	Instance,     // the instance that drew each pixel + 1 (R32 uint; 0: none, or a surface of the Gbuffer stage) while the shaders in use ask for it (`//! mirai needs instance_ids`); 0 everywhere without
	Water_Depth,  // from Lit on, the linear depth of the nearest layer of water or glass (0 where there is none; nothing without them in view): a pass of Lit or Blend behind it draws only behind, one in front only in front; what depth of field focuses on
	Shadow_Atlas, // the depth of the shadow maps of the view
	Image,        // Lit and Inspect: the image of the view to read and write (rgba16f), as pass_resource tells; Post: the image so far, to read
	Image_Next,   // Post: the next image, to write, which is the image from then on (pass_resource)
	Media,        // the media of the view (media.odin), which the extension that has media writes in Lit
	Nested_Views, // indices of extra cameras, written by Mask nodes that call pass_nested_add
	Glass,        // the layers of glass of the view but the depth of the nearest (Water_Depth): the stages alone
	Glass_Dispatch, // indirect work for glass, from culling
	Meter,          // exposure histogram
	Change,       // 1 where the light changed without motion (a moving shadow caster), for a temporal resolve: the stages alone
	Visibility, Decals, Direct_Work, Light_Points, Glass_Points, Post_Hdr, Post_Ldr,
	Extension0, Extension1, Extension2, Extension3, Extension4, Extension5, Extension6, Extension7,
	Extension8, Extension9, Extension10, Extension11, Extension12, Extension13, Extension14, Extension15,
	Extension16, Extension17, Extension18, Extension19, Extension20, Extension21, Extension22, Extension23,
	Extension24, Extension25, Extension26, Extension27, Extension28, Extension29, Extension30, Extension31,
}

// Write: the pass or node writes it, and may read what it wrote.
Render_Access :: enum u8 {Read, Write}

Render_Use :: struct {
	resource: Render_Resource,
	access:   Render_Access,
	previous: bool, // what a resource with history held at the end of the previous frame of the view
}

// Of a resource of a pipeline: its size follows the view.
Render_Size :: enum u8 {
	Full,   // the internal resolution of the view
	Output, // the size of the image the Resolve stage resolves (Targets.resolved_width), a pixel per point; of a resource first used after the Output stage, the size the view is shown at
	Fixed,  // width and height
}

// Mips of a texture down to one texel.
RENDER_MIPS_ALL :: u8(255)

Render_Resource_Desc :: struct {
	id:            Render_Resource, // Custom0 to Custom47
	format:        rhi.Format,      // a texture: one a compute shader can write (R8, RG8 and RGBA8 unorm, R8 uint, RG16 sint, 16 and 32 bit floats and uints)
	size:          Render_Size,
	width, height: u32,
	shift:         u8,   // Full and Output: halved this many times, rounded up
	align:         u16,  // Full and Output: each side then rounded up to a multiple of it
	mips:          u8,   // of a texture; 0 or 1: one, RENDER_MIPS_ALL: down to one texel
	bytes:         u32,  // a buffer of this many bytes, a multiple of 4, instead of a texture
	pixel_bytes:   u32,  // a buffer of this many bytes, a multiple of 4, for each pixel of its size, instead of a texture
	history:       bool, // two copies that take turns, the one of the frame before read with Render_Use.previous; they start at zero
	kept:          bool, // one copy the passes read and write in place, which keeps what one frame leaves for the next; it starts at zero
}

// The sub-pixel offset of the projection, which a temporal resolve gathers.
Render_Jitter :: enum u8 {
	Resolve, // as the Resolve stage asks: 16 phases while the TAA is on, none without it
	None,
	Upscale, // for a temporal upscaler of the pipeline: 8 phases at the output size, times the square of how much smaller the view is drawn
}

Render_Pass_Desc :: struct {
	stage:  Render_Stage,
	name:   string,       // Custom: for its timing and its errors
	uses:   []Render_Use, // Custom: everything it reads and writes; a stage of the renderer declares its own
	record: Stage_Proc,   // Custom
	user:   rawptr,       // Custom: given to record
}

// Custom passes after the Output stage generate a frame: they read Ldr
// before the Output stage draws over it what it draws over the image and
// write Generated, which a window shows half a frame before Ldr (frame
// generation). They run only for the views of the window of a frame that
// presents; the Output stage then draws the same over both images.
Render_Pipeline_Desc :: struct {
	passes:    []Render_Pass_Desc,
	resources: []Render_Resource_Desc,
	jitter:    Render_Jitter,
}

// A pipeline the renderer compiled. 0: the default one.
Render_Pipeline_Handle :: distinct u64

// The pipelines of the renderer, which are always there.
Standard_Pipeline :: enum u8 {
	Full,  // everything the settings ask for
	Light, // without contact occlusion or traced reflections: for views shown small
}

RENDER_PIPELINE_CAPACITY :: 16
RENDER_PASS_CAPACITY :: 40
RENDER_USE_CAPACITY :: 24
CUSTOM_RESOURCE_CAPACITY :: 48
RENDER_PASS_NAME_CAPACITY :: 32

@(private)
Plan_Pass :: struct {
	stage:     Render_Stage,
	record:    Stage_Proc,
	user:      rawptr,
	uses:      [RENDER_USE_CAPACITY]Render_Use,
	optional:  [RENDER_USE_CAPACITY]bool, // a stage reads it when a pass before wrote it, and does without it otherwise
	use_count: int,
	name:      [RENDER_PASS_NAME_CAPACITY]u8,
	name_size: int,
	late:      bool, // part of frame generation
	temporal:  bool, // belongs to a custom resolve or frame generation
	writes:    bit_set[Render_Resource],
}

@(private)
Lifetime :: struct {first, last: i8} // inclusive positions in execution order, -1 when unused

@(private)
overlap :: proc "contextless" (a, b: Lifetime) -> bool {
	return a.first <= b.last && b.first <= a.last
}

@(private)
Render_Plan :: struct {
	generation:  u32,
	alive:       bool,
	standard:    bool, // one of Standard_Pipeline: never retired
	key:         u64,  // the hash of the description it was compiled from
	asked:       u64,  // the last frame that asked for it
	passes:      [RENDER_PASS_CAPACITY]Plan_Pass,
	pass_count:  int,
	order:       [RENDER_PASS_CAPACITY]u8, // the passes recorded, in their order
	order_count: int,
	stages:      bit_set[Render_Stage],
	jitter:      Render_Jitter,
	generates:   bool, // passes after the Output stage write Generated
	gi_given:    bool, // a custom pass writes Gi
	resources:   [CUSTOM_RESOURCE_CAPACITY]Render_Resource_Desc,
	declared:    bit_set[0 ..< CUSTOM_RESOURCE_CAPACITY],
	lifetime:    [Render_Resource]Lifetime,
	owner:       [CUSTOM_RESOURCE_CAPACITY]u8, // the resource whose allocation each one uses
	custom_uses: bit_set[Render_Resource],
	custom_previous: bit_set[Render_Resource],
	resolve_inputs: bit_set[Render_Resource], // inputs of the passes producing the temporal outputs
	output:      i8, // position in execution order
}

@(private)
plan_pass_name :: proc(pass: ^Plan_Pass) -> string {
	if pass.stage != .Custom {return fmt.tprint(pass.stage)}
	return string(pass.name[:pass.name_size])
}

@(private)
custom_index :: proc "contextless" (id: Render_Resource) -> int {return int(id) - int(Render_Resource.Custom0)}

// Of Custom0 to Custom47.
@(private)
custom_resource :: proc "contextless" (id: Render_Resource) -> bool {return id >= .Custom0 && id <= .Custom47}

// The resources with a copy of the previous frame.
@(private)
builtin_history :: proc "contextless" (id: Render_Resource) -> bool {return id == .Taa || id == .Hiz}

// What the stages of the renderer read and write.
@(private)
stage_contract :: proc(stage: Render_Stage, pass: ^Plan_Pass) -> bool {
	use :: proc(pass: ^Plan_Pass, resource: Render_Resource, access: Render_Access, previous := false, optional := false) {
		if pass.use_count >= len(pass.uses) {pass.use_count = len(pass.uses) + 1; return}
		pass.uses[pass.use_count] = {resource, access, previous}
		pass.optional[pass.use_count] = optional
		pass.use_count += 1
	}
	reads :: proc(pass: ^Plan_Pass, resources: ..Render_Resource) {for resource in resources {use(pass, resource, .Read)}}
	writes :: proc(pass: ^Plan_Pass, resources: ..Render_Resource) {for resource in resources {use(pass, resource, .Write)}}
	optional :: proc(pass: ^Plan_Pass, resources: ..Render_Resource) {for resource in resources {use(pass, resource, .Read, optional = true)}}
	#partial switch stage {
	case .Geometry:
		use(pass, .Hiz, .Read, previous = true)
		writes(pass, .Depth, .Albedo, .Normal, .Emission, .Motion, .Opaque_Depth, .Reflectance, .Instance, .Hiz, .Highlight, .Shadow_Atlas, .Glass_Dispatch, .Visibility, .Decals)
	case .Nested:
		reads(pass, .Depth, .Motion, .Opaque_Depth, .Exposure)
		use(pass, .Hiz, .Read, previous = true, optional = true)
		writes(pass, .Depth, .Albedo, .Normal, .Emission, .Motion, .Opaque_Depth, .Reflectance, .Instance, .Visibility, .Decals)
	case .Direct:
		reads(pass, .Normal, .Opaque_Depth, .Albedo, .Motion)
		optional(pass, .Reflectance, .Shadow_Atlas)
		writes(pass, .Direct, .Change, .Direct_Work, .Light_Points)
	case .World:
		optional(pass, .Normal, .Opaque_Depth)
		writes(pass, .Probes)
	case .Indirect:
		reads(pass, .Normal, .Opaque_Depth, .Motion, .Exposure)
		optional(pass, .Reflectance, .Probes)
		writes(pass, .Gi)
	case .Composite:
		reads(pass, .Albedo, .Normal, .Emission, .Opaque_Depth, .Motion, .Direct)
		optional(pass, .Reflectance, .Gi, .Probes, .Instance, .Shadow_Atlas, .Light_Points)
		// The light of subsurfaces spread across the view is direct light.
		writes(pass, .Display, .Direct, .Change)
	case .Lit:
		reads(pass, .Opaque_Depth, .Display)
		optional(pass, .Depth, .Normal, .Reflectance, .Albedo, .Emission, .Hiz)
		// With glass in view its layers are drawn first, which the Lit stage runs on each side of.
		writes(pass, .Display, .Glass, .Water_Depth, .Reactive)
	case .Transparency:
		reads(pass, .Depth, .Opaque_Depth, .Normal, .Display)
		optional(pass, .Probes, .Media, .Shadow_Atlas, .Reflectance, .Glass, .Water_Depth, .Albedo, .Emission, .Hiz, .Change)
		writes(pass, .Depth, .Motion, .Display, .Reactive, .Composition, .Glass, .Water_Depth, .Glass_Dispatch, .Glass_Points)
	case .Resolve:
		reads(pass, .Display, .Motion, .Opaque_Depth)
		optional(pass, .Reactive, .Composition, .Change, .Water_Depth)
		use(pass, .Taa, .Read, previous = true, optional = true)
		writes(pass, .Taa)
	case .Output:
		reads(pass, .Display, .Opaque_Depth, .Motion, .Normal)
		optional(pass, .Taa, .Highlight, .Water_Depth)
		writes(pass, .Ldr, .Exposure, .Meter, .Post_Hdr, .Post_Ldr)
	}
	return pass.use_count <= len(pass.uses)
}

// Of the resources of the renderer, those a pass of a pipeline may write: the
// ones a compute shader can.
@(private)
custom_writable :: proc "contextless" (id: Render_Resource) -> bool {
	#partial switch id {
	case .Direct, .Gi, .Display, .Taa, .Generated: return true
	}
	return id >= .Custom0
}

@(private)
custom_format_valid :: proc "contextless" (format: rhi.Format) -> bool {
	#partial switch format {
	case .R8_Unorm, .RG8_Unorm, .RGBA8_Unorm, .R8_Uint, .RG16_Sint, .R16_Float, .RG16_Float, .RGBA16_Float, .R32_Float, .RG32_Float, .RGBA32_Float, .R32_Uint, .RG32_Uint, .RGBA32_Uint: return true
	}
	return false
}

// Checks a description and makes the plan of what a view records with it. The
// error says what is wrong and how to put it right.
@(private)
plan_compile :: proc(plan: ^Render_Plan, desc: Render_Pipeline_Desc, buffer: []u8) -> (ok: bool, error: string) {
	fail :: proc(buffer: []u8, format: string, args: ..any) -> (bool, string) {
		return false, fmt.bprintf(buffer, format, ..args)
	}
	if len(desc.passes) == 0 || len(desc.passes) > RENDER_PASS_CAPACITY {
		return fail(buffer, "render pipeline: it has %d passes; it needs between 1 and %d", len(desc.passes), RENDER_PASS_CAPACITY)
	}
	if len(desc.resources) > CUSTOM_RESOURCE_CAPACITY {
		return fail(buffer, "render pipeline: it declares %d resources; at most %d (Custom0 to Custom47)", len(desc.resources), CUSTOM_RESOURCE_CAPACITY)
	}
	for resource in desc.resources {
		if resource.id < .Custom0 || int(resource.id) > int(Render_Resource.Custom47) {
			return fail(buffer, "render pipeline: it declares %v; a pipeline declares Custom0 to Custom47, and the renderer makes the others", resource.id)
		}
		index := custom_index(resource.id)
		if index in plan.declared {return fail(buffer, "render pipeline: %v is declared twice", resource.id)}
		if resource.bytes > 0 && resource.pixel_bytes > 0 {
			return fail(buffer, "render pipeline: %v has bytes and pixel_bytes; a buffer has a size of its own (bytes) or one that follows the view (pixel_bytes)", resource.id)
		}
		if resource.size == .Fixed && (resource.shift > 0 || resource.align > 1) {
			return fail(buffer, "render pipeline: %v is Fixed with a shift or an align; those shape a size that follows the view, Full or Output", resource.id)
		}
		if resource.shift > 13 {return fail(buffer, "render pipeline: %v has shift %d; at most 13", resource.id, resource.shift)}
		if resource.history && resource.kept {return fail(buffer, "render pipeline: %v is history and kept; history keeps two copies that take turns, kept one that the passes change in place", resource.id)}
		if bytes := max(resource.bytes, resource.pixel_bytes); bytes > 0 {
			if bytes % 4 != 0 {return fail(buffer, "render pipeline: %v has %d bytes; a buffer has a multiple of 4", resource.id, bytes)}
			if resource.pixel_bytes > 0 && resource.size == .Fixed {
				return fail(buffer, "render pipeline: %v has pixel_bytes and a Fixed size; give it bytes, or a size that follows the view", resource.id)
			}
			if resource.mips > 1 {return fail(buffer, "render pipeline: %v is a buffer with mips; only a texture has them", resource.id)}
		} else {
			if !custom_format_valid(resource.format) {
				return fail(buffer, "render pipeline: %v has format %v; use R8_Unorm, RGBA8_Unorm or a format of 16 or 32 bit floats or uints, which a compute shader can write, or give it bytes to make it a buffer", resource.id, resource.format)
			}
			if resource.size == .Fixed && (resource.width == 0 || resource.height == 0 || resource.width > 16384 || resource.height > 16384) {
				return fail(buffer, "render pipeline: %v is %dx%d; a Fixed size is between 1 and 16384 on each side", resource.id, resource.width, resource.height)
			}
		}
		plan.resources[index] = resource
		plan.declared += {index}
	}
	seen: bit_set[Render_Stage]
	output_at := -1
	for &pass, at in desc.passes {
		target := &plan.passes[at]
		if pass.stage > max(Render_Stage) {return fail(buffer, "render pipeline: pass %d has an unknown stage", at)}
		target.stage = pass.stage
		if pass.stage != .Custom {
			if pass.stage in seen {return fail(buffer, "render pipeline: pass %d is a second %v stage; a pipeline has each stage once", at, pass.stage)}
			if len(pass.uses) > 0 || pass.record != nil {
				return fail(buffer, "render pipeline: pass %d is the %v stage, which declares its own resources and records itself; leave uses and record empty", at, pass.stage)
			}
			seen += {pass.stage}
			if pass.stage == .Output {output_at = at}
			if !stage_contract(pass.stage, target) {
				return fail(buffer, "render pipeline: stage %v exceeds the capacity of %d uses", pass.stage, RENDER_USE_CAPACITY)
			}
			continue
		}
		if pass.record == nil {return fail(buffer, "render pipeline: custom pass %d (%s) has no record procedure", at, pass.name)}
		if len(pass.name) == 0 || len(pass.name) >= RENDER_PASS_NAME_CAPACITY {
			return fail(buffer, "render pipeline: custom pass %d needs a name of 1 to %d bytes", at, RENDER_PASS_NAME_CAPACITY - 1)
		}
		if len(pass.uses) == 0 || len(pass.uses) > RENDER_USE_CAPACITY {
			return fail(buffer, "render pipeline: custom pass %s declares %d uses; it needs between 1 and %d", pass.name, len(pass.uses), RENDER_USE_CAPACITY)
		}
		for use in pass.uses {
			if use.access > max(Render_Access) {return fail(buffer, "render pipeline: custom pass %s has unknown access", pass.name)}
			if use.resource == .None || int(use.resource) > int(Render_Resource.Custom47) {return fail(buffer, "render pipeline: custom pass %s uses an unknown resource", pass.name)}
			if use.resource >= .Custom0 && custom_index(use.resource) not_in plan.declared {
				return fail(buffer, "render pipeline: custom pass %s uses %v, which the pipeline does not declare in resources", pass.name, use.resource)
			}
			if use.resource == .Depth && use.access == .Write {return fail(buffer, "render pipeline: custom pass %s writes Depth, which only stages write; read it, or write Opaque_Depth in a resource of its own", pass.name)}
			if use.resource == .Exposure && use.access == .Write {return fail(buffer, "render pipeline: custom pass %s writes Exposure, which the Output stage measures; read it", pass.name)}
			if use.access == .Write && !custom_writable(use.resource) {
				return fail(buffer, "render pipeline: custom pass %s writes %v, which a custom pass can only read; it may write Direct, Gi, Display, Taa, Generated or a resource of its own", pass.name, use.resource)
			}
			after := output_at >= 0
			if use.access == .Write && after && use.resource < .Custom0 && use.resource != .Generated {
				return fail(buffer, "render pipeline: custom pass %s comes after the Output stage and writes %v; a pass after Output generates a frame, and writes only Generated and resources of its own", pass.name, use.resource)
			}
			if use.resource == .Generated && use.access == .Write && !after {
				return fail(buffer, "render pipeline: custom pass %s writes Generated before the Output stage; the passes that generate a frame come after Output, which leaves them Ldr", pass.name)
			}
			if use.previous {
				history := builtin_history(use.resource) if use.resource < .Custom0 else plan.resources[custom_index(use.resource)].history
				if !history || use.access == .Write {
					return fail(buffer, "render pipeline: custom pass %s reads the previous %v; only Taa, Hiz and resources declared with history have one, and it is read only", pass.name, use.resource)
				}
			}
		}
		target.record, target.user = pass.record, pass.user
		target.use_count = copy(target.uses[:], pass.uses)
		target.name_size = copy(target.name[:], pass.name)
	}
	if .Geometry not_in seen || .Composite not_in seen || .Output not_in seen {
		return fail(buffer, "render pipeline: it has no %v stage; every pipeline draws its view with Geometry, lights it in Composite and finishes it in Output", .Geometry not_in seen ? Render_Stage.Geometry : .Composite not_in seen ? Render_Stage.Composite : Render_Stage.Output)
	}
	if desc.jitter == .Resolve && .Resolve not_in seen {
		writes_taa := false
		for &pass in plan.passes[:len(desc.passes)] {
			for use in pass.uses[:pass.use_count] {writes_taa ||= pass.stage == .Custom && use.resource == .Taa && use.access == .Write}
		}
		if writes_taa {return fail(buffer, "render pipeline: a custom pass writes Taa in place of the Resolve stage, and the pipeline asks for the jitter of that stage; give it jitter Upscale for a temporal upscaler, or None", )}
	}
	plan.jitter = desc.jitter
	plan.pass_count = len(desc.passes)
	// What each pass reads is written before it, or is the previous frame's.
	for &pass, at in plan.passes[:plan.pass_count] {
		for use, u in pass.uses[:pass.use_count] {
			if use.access != .Read || use.previous || use.resource == .Probes || use.resource == .Exposure || pass.optional[u] {continue}
			if custom_resource(use.resource) && plan.resources[custom_index(use.resource)].kept {continue}
			if plan_writer(plan, use.resource, at) < 0 {
				return fail(buffer, "render pipeline: pass %d (%s) reads %v, which no pass before it writes; declare a pass that writes it earlier", at, plan_pass_name(&pass), use.resource)
			}
		}
	}
	// A previous-frame edge can point forward. Follow each producer once,
	// including its own inputs, even when it is part of a history cycle.
	Pass_Set :: bit_set[0 ..< RENDER_PASS_CAPACITY]
	needed: Pass_Set
	pending := Pass_Set{output_at}
	for &pass, at in plan.passes[:plan.pass_count] {
		for use in pass.uses[:pass.use_count] {
			if use.access == .Write {pass.writes += {use.resource}}
		}
		if .Generated in pass.writes {pending += {at}}
	}
	for pending != {} {
		batch := pending
		needed += batch
		pending = {}
		for at in batch {
			pass := &plan.passes[at]
			for use in pass.uses[:pass.use_count] {
				if use.access != .Read {continue}
				kept := custom_resource(use.resource) && plan.resources[custom_index(use.resource)].kept
				if !use.previous {
					if writer := plan_writer(plan, use.resource, at); writer >= 0 {pending += {writer}}
				}
				if use.previous || kept {
					if writer := plan_writer(plan, use.resource, plan.pass_count); writer >= 0 {pending += {writer}}
				}
			}
		}
		pending -= needed
	}
	for &pass, at in plan.passes[:plan.pass_count] {
		if at not_in needed {continue}
		if at == output_at {plan.output = i8(plan.order_count)}
		pass.late = at > output_at
		plan.order[plan.order_count] = u8(at)
		plan.order_count += 1
		plan.stages += {pass.stage}
		plan.generates ||= .Generated in pass.writes
		if pass.stage == .Custom {
			for use in pass.uses[:pass.use_count] {
				plan.custom_uses += {use.resource}
				if use.previous {plan.custom_previous += {use.resource}}
			}
			if .Gi in pass.writes {
				if .Indirect in seen {return fail(buffer, "render pipeline: custom pass %s writes Gi and the pipeline has the Indirect stage, which writes it too; leave the Indirect stage out to give Gi", plan_pass_name(&pass))}
				plan.gi_given = true
			}
		}
	}
	// Follow the private inputs of both temporal writers. An adjacent pass
	// producing Display or lighting remains an independent part of the scene.
	for place := plan.order_count - 1; place >= 0; place -= 1 {
		at := plan.order[place]
		pass := &plan.passes[at]
		if pass.stage != .Custom {continue}
		pass.temporal ||= pass.late || .Taa in pass.writes
		if !pass.temporal {continue}
		for use in pass.uses[:pass.use_count] {
			if use.access != .Read {continue}
			if !custom_resource(use.resource) {plan.resolve_inputs += {use.resource}; continue}
			if use.previous {continue}
			if writer := plan_writer(plan, use.resource, int(at)); writer >= 0 {
				plan.passes[writer].temporal = true
			}
		}
	}
	for &life in plan.lifetime {life = {-1, -1}}
	for index, place in plan.order[:plan.order_count] {
		pass := &plan.passes[index]
		if pass.stage == exposure_meter_stage(plan) {
			if pass.use_count >= len(pass.uses) {
				return fail(buffer, "render pipeline: stage %v has no room for the exposure meter", pass.stage)
			}
			pass.uses[pass.use_count] = {resource = .Meter, access = .Write}
			pass.writes += {.Meter}
			pass.use_count += 1
		}
		for use in pass.uses[:pass.use_count] {
			life := &plan.lifetime[use.resource]
			if life.first < 0 {life.first = i8(place)}
			life.last = i8(place)
		}
	}
	// Descriptions with the same extent and format can share a handle,
	// including when their declaration order differs from their use order.
	for index in plan.declared {
		desc := plan.resources[index]
		life := plan.lifetime[desc.id]
		plan.owner[index] = u8(index)
		if life.first < 0 || desc.kept || desc.history {continue}
		for prior in 0 ..< index {
			if prior not_in plan.declared || plan.owner[prior] != u8(prior) {continue}
			other := plan.resources[prior]
			start := plan.lifetime[other.id].first
			other.id = desc.id
			if start < 0 || other != desc || (start > plan.output) != (life.first > plan.output) {continue}
			free := true
			for sharer in prior ..< index {
				if sharer not_in plan.declared || plan.owner[sharer] != u8(prior) {continue}
				if overlap(plan.lifetime[plan.resources[sharer].id], life) {free = false; break}
			}
			if free {plan.owner[index] = u8(prior); break}
		}
	}
	return true, ""
}

// The last pass before `before` that writes a resource; -1: none.
@(private)
plan_writer :: proc(plan: ^Render_Plan, resource: Render_Resource, before: int) -> int {
	for at := before - 1; at >= 0; at -= 1 {
		pass := &plan.passes[at]
		for use in pass.uses[:pass.use_count] {
			if use.resource == resource && use.access == .Write {return at}
		}
	}
	return -1
}

@(private)
pipeline_key :: proc(desc: Render_Pipeline_Desc) -> u64 {
	h := hash.fnv64a(nil)
	mix :: proc(h: u64, bytes: []u8) -> u64 {return hash.fnv64a(bytes, h)}
	value :: proc(h: u64, v: ^$T) -> u64 {return hash.fnv64a(([^]u8)(v)[:size_of(T)], h)}
	for &pass in desc.passes {
		h = value(h, &pass.stage)
		h = mix(h, transmute([]u8)pass.name)
		for &use in pass.uses {h = value(h, &use)}
		record := rawptr(pass.record)
		h = value(h, &record)
		h = value(h, &pass.user)
	}
	for &resource in desc.resources {h = value(h, &resource)}
	jitter := desc.jitter
	h = value(h, &jitter)
	return h
}

@(private)
plan_handle :: proc(r: ^Renderer, index: int) -> Render_Pipeline_Handle {
	return Render_Pipeline_Handle(u64(r.plans[index].generation) << 32 | u64(index + 1))
}

@(private)
plan_find :: proc(r: ^Renderer, handle: Render_Pipeline_Handle) -> ^Render_Plan {
	index := int(u32(u64(handle))) - 1
	if index < 0 || index >= len(r.plans) {return nil}
	plan := &r.plans[index]
	if !plan.alive || plan.generation != u32(u64(handle) >> 32) {return nil}
	return plan
}

// The pipeline of a description. The renderer compiles it the first time it
// is asked for and keeps it while it is asked for; one that a frame did not
// ask for makes room for another. 0 and the reason when the description is
// wrong. The procedures and user pointers of its passes are part of it.
renderer_pipeline :: proc(r: ^Renderer, desc: Render_Pipeline_Desc) -> (Render_Pipeline_Handle, string) {
	key := pipeline_key(desc)
	place := -1
	for &plan, index in r.plans {
		if plan.alive && plan.key == key {
			plan.asked = r.frame
			return plan_handle(r, index), ""
		}
		if plan.standard {continue}
		// A free place, or the one asked for longest ago, but not by this frame.
		if !plan.alive {
			if place < 0 || r.plans[place].alive {place = index}
		} else if plan.asked < r.frame && (place < 0 || r.plans[place].alive && plan.asked < r.plans[place].asked) {
			place = index
		}
	}
	if place < 0 {return 0, fmt.bprintf(r.error_buffer[:], "render pipeline: the %d places are in use in this frame", RENDER_PIPELINE_CAPACITY)}
	plan := &r.plans[place]
	generation := plan.generation + 1
	plan^ = {generation = generation}
	ok, error := plan_compile(plan, desc, r.error_buffer[:])
	if !ok {
		plan^ = {generation = generation}
		r.error = error
		return 0, error
	}
	plan.alive, plan.key, plan.asked = true, key, r.frame
	return plan_handle(r, place), ""
}

// The passes of a standard pipeline.
standard_pipeline_passes :: proc(kind: Standard_Pipeline) -> []Render_Pass_Desc {
	@(static, rodata) full := [?]Render_Pass_Desc{
		// Indirect reads the probes before the update of the frame, which waits on no part of it.
		{stage = .Geometry}, {stage = .Nested}, {stage = .Direct}, {stage = .Indirect},
		{stage = .World}, {stage = .Composite}, {stage = .Lit}, {stage = .Transparency}, {stage = .Resolve}, {stage = .Output},
	}
	@(static, rodata) light := [?]Render_Pass_Desc{
		{stage = .Geometry}, {stage = .Nested}, {stage = .Direct}, {stage = .World},
		{stage = .Composite}, {stage = .Lit}, {stage = .Transparency}, {stage = .Resolve}, {stage = .Output},
	}
	switch kind {
	case .Full:       return full[:]
	case .Light:      return light[:]
	}
	return nil
}

@(private)
pipelines_init :: proc(r: ^Renderer) -> bool {
	for kind in Standard_Pipeline {
		handle, error := renderer_pipeline(r, {passes = standard_pipeline_passes(kind)})
		if handle == 0 {set_error(r, "standard pipeline %v: %s", kind, error); return false}
		plan_find(r, handle).standard = true
		r.standard_pipelines[kind] = handle
	}
	return true
}

renderer_standard_pipeline :: proc(r: ^Renderer, kind: Standard_Pipeline) -> Render_Pipeline_Handle {return r.standard_pipelines[kind]}

// The pipeline of the views of the window in the next frame; 0: Full. It
// lasts for that frame alone, as the passes of extensions do.
renderer_main_pipeline :: proc(r: ^Renderer, pipeline: Render_Pipeline_Handle) -> bool {
	if pipeline != 0 && plan_find(r, pipeline) == nil {return false}
	r.main_pipeline = pipeline
	return true
}

// The passes replacing Resolve in a window, and optionally generating the image
// between frames. The last pass of each chain confirms its result with pass_resolved.
Resolve_Desc :: struct {
	passes, after_output: []Render_Pass_Desc,
	resources:            []Render_Resource_Desc,
}

renderer_resolve :: proc(r: ^Renderer, desc: Resolve_Desc) -> (Render_Pipeline_Handle, string) {
	if r.main_pipeline != 0 {return 0, "the window already has a pipeline for this frame"}
	standard := standard_pipeline_passes(.Full)
	passes: [RENDER_PASS_CAPACITY]Render_Pass_Desc
	room := len(passes) - len(standard) + 1
	if len(desc.passes) == 0 || len(desc.passes) > room || len(desc.after_output) > room - len(desc.passes) {
		return 0, fmt.bprintf(r.error_buffer[:], "resolve needs at least one pass and at most %d including frame generation", room)
	}
	for chain, k in ([2][]Render_Pass_Desc{desc.passes, desc.after_output}) {
		target: Render_Resource = .Taa if k == 0 else .Generated
		for &pass, at in chain {
			if pass.stage != .Custom {return 0, "resolve accepts only custom passes"}
			writes := 0
			for use in pass.uses {
				if use.access != .Write || custom_resource(use.resource) {continue}
				if use.resource != target {return 0, "resolve passes can only write their own resources and the final image"}
				writes += 1
			}
			if writes != (1 if at == len(chain) - 1 else 0) {
				return 0, fmt.bprintf(r.error_buffer[:], "only the final pass must write %v, once", target)
			}
		}
	}
	count := 0
	for pass in standard {
		if pass.stage == .Resolve {
			count += copy(passes[count:], desc.passes)
		} else {
			passes[count] = pass
			count += 1
		}
	}
	count += copy(passes[count:], desc.after_output)
	handle, problem := renderer_pipeline(r, {passes = passes[:count], resources = desc.resources, jitter = .Upscale})
	if handle != 0 {renderer_main_pipeline(r, handle)}
	return handle, problem
}

// The plan a view is drawn with: its own, or the main one of the frame for a
// view of the window, or Full.
@(private)
view_plan :: proc(r: ^Renderer, pipeline: Render_Pipeline_Handle, window: bool) -> (Render_Pipeline_Handle, ^Render_Plan) {
	handle := pipeline
	if handle == 0 && window {handle = r.main_pipeline}
	if plan := plan_find(r, handle); plan != nil {return handle, plan}
	handle = r.standard_pipelines[.Full]
	return handle, plan_find(r, handle)
}

// A provider that never samples the previous output needs just one image.
@(private)
taa_output :: proc "contextless" (t: ^Targets, at: int) -> rhi.Texture {
	return t.taa[at if t.taa[1] != 0 else 0]
}

@(private)
resolve_targets :: proc(p: ^Pass) -> bool {
	r, t, plan := p.r, p.t, p.plan
	native := .Resolve in plan.stages && r.settings.taa
	pair := native || .Taa in plan.custom_previous
	output := pair || .Taa in plan.custom_uses
	for i in 0 ..< 2 {
		if pair || i == 0 && output {
			if !target(r, p.cmd, &t.taa[i], t.resolved_width, t.resolved_height, .RGBA16_Float, HISTORY_USAGE, "taa output", clear = pair) {return false}
		} else if t.taa[i] != 0 {
			rhi.texture_destroy(r.device, t.taa[i])
			t.taa[i] = 0
		}
		if native {
			if !target(r, p.cmd, &t.taa_frames[i], t.resolved_width, t.resolved_height, .R16_Float, HISTORY_USAGE, "taa frames", clear = true) {return false}
		} else if t.taa_frames[i] != 0 && (t.taa_frames[1] != 0 || !output) {
			rhi.texture_destroy(r.device, t.taa_frames[i])
			t.taa_frames[i] = 0
		}
	}
	if !native {t.taa_valid = false}
	return true
}

// The resources of a pipeline in a view: two of each with history.
@(private)
View_Resource :: struct {
	textures:    [2]rhi.Texture,
	buffers:     [2]rhi.Buffer,
	owned:       bool, // made for it; otherwise it shares those of an earlier resource whose uses end before its own begin
	needs_clear: bool,
}

@(private)
view_resources_free :: proc(r: ^Renderer, view: ^View_State) {
	view.resources_ready = false
	for &resource in view.resources {
		if resource.owned {
			for texture in resource.textures {if texture != 0 {rhi.texture_destroy(r.device, texture)}}
			for buffer in resource.buffers {if buffer != 0 {rhi.buffer_destroy(r.device, buffer)}}
		}
		resource = {}
	}
}

// Draws a view with a pipeline from now on: one that changes starts its
// histories again and makes the resources of the new one.
@(private)
view_pipeline_prepare :: proc(r: ^Renderer, view: ^View_State, handle: Render_Pipeline_Handle, plan: ^Render_Plan, generate: bool) -> (ok: bool) {
	t := &view.targets
	size := [6]u32{t.full_width, t.full_height, t.resolved_width, t.resolved_height, t.output_width, t.output_height}
	if view.pipeline != handle || view.resources_size != size || view.resources_generate != generate {
		view_resources_free(r, view)
		if view.pipeline != 0 && view.has_previous {view_camera_cut(view)}
		view.pipeline, view.resources_size, view.resources_generate = handle, size, generate
	}
	if view.resources_ready && view.has_previous && view.resources_frames > 0 {return true}
	defer if !ok {view_resources_free(r, view)}
	for index in plan.declared {
		desc := plan.resources[index]
		first := plan.lifetime[desc.id].first
		late := first > plan.output
		if first < 0 || late && !generate {continue}
		resource := &view.resources[index]
		if view.resources_ready {
			resource.needs_clear = desc.history || desc.kept
			continue
		}
		if owner := plan.owner[index]; owner != u8(index) {
			resource.textures, resource.buffers = view.resources[owner].textures, view.resources[owner].buffers
			continue
		}
		resource.owned, resource.needs_clear = true, desc.history || desc.kept
		width, height := resource_size(t, desc, late)
		for at in 0 ..< (2 if desc.history else 1) {
			if bytes := u64(desc.bytes) if desc.bytes > 0 else u64(desc.pixel_bytes) * u64(width) * u64(height); bytes > 0 {
				resource.buffers[at] = rhi.buffer_create(r.device, {size = bytes, usage = {.Storage, .Transfer_Dst}, name = "pipeline buffer"})
				if resource.buffers[at] == 0 {set_error(r, "pipeline buffer %v: %s", desc.id, rhi.device_error(r.device)); return false}
				continue
			}
			mips := u32(max(desc.mips, 1))
			if desc.mips == RENDER_MIPS_ALL {mips = mip_count(width, height)}
			mips = min(mips, mip_count(width, height))
			resource.textures[at] = rhi.texture_create(r.device, {width = width, height = height, mip_levels = mips, format = desc.format, usage = HISTORY_USAGE, name = "pipeline texture"})
			if resource.textures[at] == 0 {set_error(r, "pipeline texture %v: %s", desc.id, rhi.device_error(r.device)); return false}
		}
	}
	view.resources_ready = true
	view.resources_frames = 0
	return true
}

// The size of a resource of a pipeline in a view, in pixels. late: the
// passes that use it come after the Output stage.
@(private)
resource_size :: proc "contextless" (t: ^Targets, desc: Render_Resource_Desc, late := false) -> (width, height: u32) {
	width, height = desc.width, desc.height
	switch desc.size {
	case .Full:   width, height = t.full_width, t.full_height
	case .Output:
		width, height = t.resolved_width, t.resolved_height
		if late {width, height = t.output_width, t.output_height}
	case .Fixed:  return
	}
	if desc.shift > 0 {
		width, height = (width + (1 << desc.shift) - 1) >> desc.shift, (height + (1 << desc.shift) - 1) >> desc.shift
	}
	if align := u32(max(desc.align, 1)); align > 1 {
		width, height = (width + align - 1) / align * align, (height + align - 1) / align * align
	}
	return max(width, 1), max(height, 1)
}

// The mips of a texture down to one texel.
@(private)
mip_count :: proc "contextless" (width, height: u32) -> u32 {
	levels := u32(1)
	for max(width, height) >> levels > 0 && levels < rhi.MAX_TEXTURE_MIPS {levels += 1}
	return levels
}

// A resource of a view in the pass being recorded; one the view does not
// hold now that a stage may read anyway is the dummy texture.
@(private)
pass_resource_of :: proc(p: ^Pass, resource: Render_Resource, previous: bool) -> (rhi.Texture, rhi.Buffer) {
	texture, buffer := view_resource(p.r, p.view, p.plan, resource, p.previous if previous else p.current, p.gi)
	#partial switch resource {
	case .Reflectance, .Highlight, .Probes: texture = texture_or_dummy(p.r, texture)
	}
	return texture, buffer
}

// A resource of a pipeline in a view, of the copy `at` of those with
// history; gi: what holds Gi in the frame. Zeros: the view does not hold it.
@(private)
view_resource :: proc(r: ^Renderer, view: ^View_State, plan: ^Render_Plan, resource: Render_Resource, at: int, gi: rhi.Texture) -> (rhi.Texture, rhi.Buffer) {
	t := &view.targets
	at := at
	#partial switch resource {
	case .Depth:        return t.depth, 0
	case .Exposure:     return 0, view.exposure
	case .Albedo:       return t.albedo, 0
	case .Normal:       return t.normal, 0
	case .Emission:     return t.emission, 0
	case .Motion:       return t.motion, 0
	case .Opaque_Depth: return t.linear_depth, 0
	case .Reflectance:  return t.surface, 0
	case .Hiz:          return t.hiz[at], 0
	case .Reactive:     return t.reactive, 0
	case .Composition:  return t.composition, 0
	case .Highlight:    return t.highlight, 0
	case .Direct:       return t.direct, 0
	case .Gi:           return gi, 0
	case .Probes:       return r.ddgi.irradiance if r.ddgi.valid else 0, 0
	case .Display:      return t.display, 0
	case .Taa:          return taa_output(t, at), 0
	case .Ldr:          return t.ldr, 0
	case .Generated:    return t.generated, 0
	}
	if !custom_resource(resource) {return 0, 0}
	index := custom_index(resource)
	if !plan.resources[index].history {at = 0}
	own := &view.resources[index]
	return own.textures[at], own.buffers[at]
}

// A pass of a pipeline: its resources with history are cleared the first time.
@(private)
custom_pass_record :: proc(p: ^Pass, pass: ^Plan_Pass) -> bool {
	if p.view.resources_frames == 0 {
		for index in p.plan.declared {
			resource := &p.view.resources[index]
			if !resource.needs_clear {continue}
			for texture in resource.textures {if texture != 0 {clear_textures(p.cmd, texture)}}
			for buffer in resource.buffers {if buffer != 0 {rhi.cmd_fill_buffer(p.cmd, buffer, 0, rhi.buffer_size(p.r.device, buffer), 0)}}
			resource.needs_clear = false
		}
	}
	s := stage_pass(p, .Custom)
	s.name, s.uses = string(pass.name[:pass.name_size]), pass.uses[:pass.use_count]
	if pass.late {s.output_width, s.output_height = p.t.output_width, p.t.output_height}
	rhi.cmd_timestamp(p.cmd, s.name)
	pass.record(&s, pass.user)
	bind_scene_table(p)
	if s.failed {return false}
	if .Taa in pass.writes || .Generated in pass.writes {
		if !s.resolved {return false}
		if .Taa in pass.writes {p.shown = taa_output(p.t, p.current)}
	} else {
		if pass.temporal && !s.dispatched {return false}
		if .Display in pass.writes {p.shown = p.t.display}
	}
	return true
}

// Call only after encoding the complete output, including a native resolve.
// A declined pass leaves the current scene visible and invalidates its history.
pass_resolved :: proc(s: ^Stage_Pass) {
	if s.stage != .Custom || s.pass == nil || s.failed {return}
	s.resolved = s.output_bound && s.dispatched
	if !s.resolved {s.failed = true}
}

// For a platform service that records a pass of a pipeline itself (MetalFX):
// the native command buffer of the frame, with no encoder open
// (rhi.cmd_native); nil outside a Custom pass. The renderer binds its tables
// again after the pass.
pass_native :: proc(s: ^Stage_Pass) -> rawptr {
	if s.stage != .Custom || s.pass == nil {return nil}
	command := rhi.cmd_native(s.pass.cmd)
	s.dispatched ||= command != nil
	return command
}

// The native object of a texture the pass declares (rhi.texture_native); nil
// for one it does not declare, a buffer or none.
pass_native_texture :: proc(s: ^Stage_Pass, resource: Render_Resource, previous := false) -> rawptr {
	if s.stage != .Custom || s.pass == nil {return nil}
	access, used := pass_use(s, resource, previous)
	if !used {s.failed = true; return nil}
	texture, _ := pass_resource_of(s.pass, resource, previous)
	object := rhi.texture_native(s.pass.r.device, texture) if texture != 0 else nil
	s.output_bound ||= object != nil && access == .Write && (resource == .Taa || resource == .Generated)
	return object
}

// The native device of the renderer, for a platform service (rhi.device_native).
renderer_native_device :: proc(r: ^Renderer) -> rawptr {return rhi.device_native(r.device)}

// Zeroes a resource of the pipeline the pass declares it writes: a texture's
// first mip, or a buffer. False for another.
pass_clear :: proc(s: ^Stage_Pass, resource: Render_Resource) -> (success: bool) {
	defer if !success && s.stage == .Custom {s.failed = true}
	_, used := pass_use(s, resource, false, write = true)
	if s.stage != .Custom || resource < .Custom0 || !used {return false}
	texture, buffer := pass_resource_of(s.pass, resource, false)
	if texture != 0 {clear_textures(s.pass.cmd, texture)}
	if buffer != 0 {rhi.cmd_fill_buffer(s.pass.cmd, buffer, 0, rhi.buffer_size(s.pass.r.device, buffer), 0)}
	return texture != 0 || buffer != 0
}

// Writes bytes into a buffer of the pipeline the pass declares it writes, from
// the memory of the frame: what it then keeps, as the weights of a network,
// is written once, while !history. False when they do not fit in the buffer
// or in the memory of the frame.
pass_resource_write :: proc(s: ^Stage_Pass, resource: Render_Resource, offset: u64, data: rawptr, size: int) -> (success: bool) {
	defer if !success && s.stage == .Custom {s.failed = true}
	_, used := pass_use(s, resource, false, write = true)
	if s.stage != .Custom || resource < .Custom0 || !used || data == nil || size <= 0 {return false}
	_, buffer := pass_resource_of(s.pass, resource, false)
	if buffer == 0 {return false}
	bytes := rhi.buffer_size(s.pass.r.device, buffer)
	if offset > bytes || u64(size) > bytes - offset {return false}
	rows := rhi.frame_alloc(s.pass.r.device, u64(size), 16)
	if rows.ptr == nil {return false}
	mem.copy(rows.ptr, data, size)
	rhi.cmd_copy_buffer(s.pass.cmd, rows.buffer, rows.offset, buffer, offset, u64(size))
	return true
}
