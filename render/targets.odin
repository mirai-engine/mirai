package mirai_render

import "mirai:rhi"

// A view shares a heap with views of the same shape and resource lifetimes.
// The renderer records one view after another. Within a view only targets
// whose inclusive lifetimes are disjoint may overlap in the heap.
Transient_Target :: enum u8 {
	Visibility, Decals,
	Direct_Blockers, Direct_Samples, Direct_Sun, Direct_Points, Direct,
	Contact_Raw, Contact, Contact_Back, Glass_Points, Glass_Probes, Glass_Effect, Composition,
	Post_Hdr, Post_Hdr_2, Post_Ldr, Subsurface, Subsurface_Spread,
	Glass_Surface, Glass_Meta, Glass_Depth, Glass_Layers,
	Glass_Surface_2, Glass_Meta_2, Glass_Depth_2, Glass_Layers_2,
	Water_Depth, Water_Surface, Water_Layers, Water_Points, Layer_Near, Layer_Far, Layer_Nearest,
}

// Raster attachment order. Only layered materials need the last target.
@(private)
GLASS_BASE_TARGETS :: 3
@(private)
GLASS_TARGETS :: [GLASS_LAYERS_MAX][GLASS_BASE_TARGETS + 1]Transient_Target{
	{.Glass_Surface, .Glass_Meta, .Glass_Depth, .Glass_Layers},
	{.Glass_Surface_2, .Glass_Meta_2, .Glass_Depth_2, .Glass_Layers_2},
}

// What a transient target is as large as: the scene, the points of the direct
// light (a point for each scale x scale pixels),
// the image TAA resolves (Targets.resolved_width) or what the view shows.
Transient_Extent :: enum u8 {Scene, Points, Half, Probe_Pair, Resolved, Output}

Transient_Desc :: struct {
	resource: Render_Resource,
	extent: Transient_Extent,
	format: rhi.Format,
	usage:  rhi.Texture_Usage,
	name:   string,
}

@(private)
TRANSIENT_DRAWN :: rhi.Texture_Usage{.Color_Target, .Sampled}
@(private)
TRANSIENT_WRITTEN :: rhi.Texture_Usage{.Sampled, .Storage}

TRANSIENT_TARGETS :: [Transient_Target]Transient_Desc{
	.Visibility        = {.Visibility, .Scene, .R32_Uint, TRANSIENT_DRAWN, "visibility"},
	.Decals            = {.Decals, .Scene, .RGBA8_Srgb, TRANSIENT_DRAWN, "decal layers"},
	.Direct_Blockers   = {.Direct_Work, .Points, .R32_Uint, TRANSIENT_WRITTEN, "direct blockers"},
	.Direct_Samples    = {.Direct_Work, .Points, .RGBA16_Float, TRANSIENT_WRITTEN, "direct samples"},
	.Direct_Sun        = {.Direct_Work, .Points, .R16_Float, TRANSIENT_WRITTEN, "direct sun"},
	.Direct            = {.Direct, .Scene, .RGBA16_Float, TRANSIENT_DRAWN + {.Storage}, "direct light"},
	.Direct_Points     = {.Light_Points, .Points, .RGBA16_Float, TRANSIENT_WRITTEN, "direct points"},
	.Contact_Raw       = {.Gi_Work, .Points, .RG32_Uint, TRANSIENT_WRITTEN, "contact raw"},
	.Contact           = {.Gi, .Points, .RG32_Float, TRANSIENT_WRITTEN, "contact"},
	.Contact_Back      = {.Gi, .Points, .RG32_Float, TRANSIENT_WRITTEN, "contact back"},
	.Composition       = {.Composition, .Scene, .RG8_Unorm, TRANSIENT_DRAWN + {.Storage}, "composition"},
	.Glass_Points      = {.Glass_Points, .Half, .RGBA16_Float, TRANSIENT_WRITTEN, "glass points"},
	.Glass_Probes      = {.Glass_Points, .Probe_Pair, .RGBA16_Float, TRANSIENT_WRITTEN, "glass probes"},
	.Glass_Effect      = {.Glass_Points, .Scene, .RGBA16_Float, TRANSIENT_WRITTEN, "wet effects"},
	.Post_Hdr          = {.Post_Hdr, .Resolved, .RGBA16_Float, TRANSIENT_DRAWN + {.Storage}, "post HDR"},
	.Post_Hdr_2        = {.Post_Hdr, .Resolved, .RGBA16_Float, TRANSIENT_DRAWN + {.Storage}, "post HDR 2"},
	.Post_Ldr          = {.Post_Ldr, .Output, .RGBA8_Unorm, TRANSIENT_DRAWN, "post LDR"},
	.Subsurface        = {.Subsurface, .Scene, .RGBA16_Float, TRANSIENT_WRITTEN, "subsurface light"},
	.Subsurface_Spread = {.Subsurface, .Scene, .RGBA16_Float, TRANSIENT_WRITTEN, "subsurface spread"},
	.Glass_Surface     = {.Glass, .Scene, .RGBA32_Uint, TRANSIENT_DRAWN, "glass surface"},
	.Glass_Meta        = {.Glass, .Scene, .RG32_Uint, TRANSIENT_DRAWN, "glass metadata"},
	.Glass_Depth       = {.Water_Depth, .Scene, .R32_Float, TRANSIENT_DRAWN, "glass depth"},
	.Glass_Layers      = {.Glass, .Scene, .RGBA32_Uint, TRANSIENT_DRAWN, "glass material layers"},
	.Glass_Surface_2   = {.Glass, .Scene, .RGBA32_Uint, TRANSIENT_DRAWN, "glass surface 2"},
	.Glass_Meta_2      = {.Glass, .Scene, .RG32_Uint, TRANSIENT_DRAWN, "glass metadata 2"},
	.Glass_Depth_2     = {.Glass, .Scene, .R32_Float, TRANSIENT_DRAWN, "glass depth 2"},
	.Glass_Layers_2    = {.Glass, .Scene, .RGBA32_Uint, TRANSIENT_DRAWN, "glass material layers 2"},
	.Water_Depth       = {.Water_Depth, .Scene, .R32_Float, TRANSIENT_DRAWN, "water depth"},
	.Water_Surface     = {.Glass_Points, .Half, .RGBA32_Uint, TRANSIENT_DRAWN, "water points surface"},
	.Water_Layers      = {.Glass_Points, .Half, .RGBA32_Uint, TRANSIENT_DRAWN, "water points layers"},
	.Water_Points      = {.Glass_Points, .Half, .R32_Float, TRANSIENT_DRAWN, "water points depth"},
	.Layer_Near        = {.Glass_Points, .Scene, .R32_Float, TRANSIENT_WRITTEN, "layer interval near"},
	.Layer_Far         = {.Glass_Points, .Scene, .RG32_Float, TRANSIENT_WRITTEN, "layer interval far"},
	.Layer_Nearest     = {.Water_Depth, .Scene, .R32_Float, TRANSIENT_WRITTEN, "nearest layer"},
}
#assert(len(Transient_Target) <= rhi.HEAP_TEXTURES)
#assert(GLASS_LAYERS_MAX == 2)

// What the transient targets of a view are made for: its sizes and the
// pixels across a point of the direct light.
Transient_Key :: struct {
	width, height, resolved_width, resolved_height, output_width, output_height, scale: u32,
	decal_layers: u32,
	glass_emission: bool,
	lives: [Transient_Target]Lifetime,
}

// A heap of the transient targets of the views of one key, with the views that hold it.
Transient_Heap :: struct {
	key:      Transient_Key,
	heap:     rhi.Heap,
	textures: [Transient_Target]rhi.Texture,
	users:    int,
}

// The window, its views and the views drawn into textures: one key each at most.
@(private)
TRANSIENT_HEAP_CAPACITY :: 1 + VIEW_CAPACITY + TEXTURE_VIEW_CAPACITY

// The pixels across a point of the direct light.
@(private)
transient_scale :: proc "contextless" (r: ^Renderer) -> u32 {return 2 if r.settings.direct_half_resolution else 1}

// Where the targets of a view keep a transient target.
@(private)
transient_slot :: proc "contextless" (t: ^Targets, target: Transient_Target) -> ^rhi.Texture {
	switch target {
	case .Visibility:        return &t.visibility
	case .Direct:            return &t.direct
	case .Direct_Points:     return &t.direct_points
	case .Contact_Raw:       return &t.contact_raw
	case .Contact:           return &t.contact
	case .Contact_Back:      return &t.contact_back
	case .Composition:       return &t.composition
	case .Glass_Points:      return &t.glass_points
	case .Glass_Probes:      return &t.glass_probes
	case .Glass_Effect:      return &t.glass_effect
	case .Decals:            return &t.decals
	case .Direct_Blockers:   return &t.direct_blockers
	case .Direct_Samples:    return &t.direct_samples
	case .Direct_Sun:        return &t.direct_sun
	case .Post_Hdr:          return &t.post_hdr[0]
	case .Post_Hdr_2:        return &t.post_hdr[1]
	case .Post_Ldr:          return &t.post_ldr
	case .Subsurface:        return &t.subsurface[0]
	case .Subsurface_Spread: return &t.subsurface[1]
	case .Glass_Surface, .Glass_Surface_2:   return &t.glass[int(target == .Glass_Surface_2)].surface
	case .Glass_Meta, .Glass_Meta_2:         return &t.glass[int(target == .Glass_Meta_2)].meta
	case .Glass_Depth, .Glass_Depth_2:       return &t.glass[int(target == .Glass_Depth_2)].depth
	case .Glass_Layers, .Glass_Layers_2:     return &t.glass[int(target == .Glass_Layers_2)].layers
	case .Water_Depth:       return &t.water_depth
	case .Water_Surface:     return &t.water_points[0]
	case .Water_Layers:      return &t.water_points[1]
	case .Water_Points:      return &t.water_points[2]
	case .Layer_Near:        return &t.layer_near
	case .Layer_Far:         return &t.layer_far
	case .Layer_Nearest:     return &t.layer_nearest
	}
	return nil
}

// The optional work a view actually runs determines which of the plan's
// resources need backing. Mask nodes can add transmitting surfaces later.
@(private)
transient_key :: proc(p: ^Pass) -> (key: Transient_Key) {
	r, t, plan := p.r, p.t, p.plan
	key.width, key.height = t.full_width, t.full_height
	key.resolved_width, key.resolved_height = t.resolved_width, t.resolved_height
	key.output_width, key.output_height, key.scale = t.output_width, t.output_height, transient_scale(r)
	active := bit_set[Transient_Target]{.Visibility}
	// A camera crossing a decal boundary toggles the pass without rebuilding the heap.
	// Give its space back once the last possible writer leaves the scene.
	if p.decals || t.decals != 0 && len(r.scene.decals) != 0 {
		active += {.Decals}
		key.decal_layers = 3
		if p.decal_emission || t.decals != 0 && r.scene.decal_emission && rhi.texture_desc(r.device, t.decals).layers == 4 {
			key.decal_layers = 4
		}
	}
	if .Direct in r.node_uses || .Direct in plan.custom_uses || plan.unlit || p.inspection.record != nil {active += {.Direct}}
	if .Direct in plan.stages &&
	   (t.direct_points != 0 && direct_rays_needed(r, p.camera.projection) ||
	    direct_points_needed(p)) {
		active += {.Direct_Samples, .Direct_Points, .Direct_Sun}
		if !r.hardware_rt {active += {.Direct_Blockers}}
	}
	if .Indirect in plan.stages && p.use_gi {
		active += {.Contact}
		if r.settings.contact_occlusion {active += {.Contact_Raw}}
		// Keep the heap when the last coat or transmitting surface leaves sight.
		if t.contact_back != 0 || .Contact_Layers in p.surface_needs || .Nested in plan.stages && nested_requested(r) {
			active += {.Contact_Back}
		}
	}
	// Only Transparency draws glass, even when Lit starts its layers early.
	// Keep the peak capacity when panes leave sight so the heap stays in use.
	if .Transparency in plan.stages {
		glass := GLASS_TARGETS
		count := GLASS_BASE_TARGETS + int(t.glass_materials)
		for &layer in glass[:t.glass_count] {
			for target in layer[:count] {active += {target}}
		}
		key.glass_emission = t.glass_emission && t.glass_count > 0
		if t.glass_count > 0 || t.water {active += {.Glass_Points, .Glass_Probes}}
		if t.water {active += {.Water_Depth, .Water_Surface, .Water_Layers, .Water_Points}}
		if t.water && t.glass_count > 0 {active += {.Layer_Near, .Layer_Far, .Layer_Nearest}}
		if t.glass_wet {active += {.Glass_Effect}}
		if t.glass_count > 0 || t.water || t.composition != 0 || p.draw_forward || .Composition in plan.custom_uses {active += {.Composition}}
	}
	if postprocess_active(p, false) || .Image_Next in r.node_uses {active += {.Post_Hdr, .Post_Hdr_2}}
	if postprocess_active(p, true) {active += {.Post_Ldr}}
	// The heap stays for the shot once a subsurface shows. A nested view can
	// show the first one after the heap is made.
	if .Subsurface in p.surface_needs || subsurface_allowed(p) &&
	   (t.subsurface[0] != 0 || .Nested in plan.stages && nested_requested(r)) {
		active += {.Subsurface, .Subsurface_Spread}
	}
	for desc, target in TRANSIENT_TARGETS {
		key.lives[target] = plan.lifetime[desc.resource] if target in active else Lifetime{-1, -1}
	}
	if (.Direct in r.node_uses || .Direct in plan.custom_uses) {
		key.lives[.Direct].last = max(key.lives[.Direct].last, plan.output)
	}
	// Lit nodes can run again in Transparency, in front of glass.
	if .Visibility in r.node_uses && .Lit in plan.stages {
		key.lives[.Visibility].last = max(key.lives[.Visibility].last, plan.lifetime[.Glass].last)
	}
	return
}

// The format of a target of a key. The metadata of the glass widens to hold
// emission beside its ids: a binding more would not fit glass_light.comp.
// The decal layers widen for the emission of a decal (decal_format).
@(private)
transient_format :: proc "contextless" (key: Transient_Key, target: Transient_Target) -> rhi.Format {
	if key.glass_emission && (target == .Glass_Meta || target == .Glass_Meta_2) {return .RGBA32_Uint}
	if target == .Decals {return decal_format(key.decal_layers == 4)}
	descs := TRANSIENT_TARGETS
	return descs[target].format
}

@(private)
transient_layout :: proc(d: ^rhi.Device, key: Transient_Key) -> (descs: [Transient_Target]rhi.Texture_Desc, size: u64, ok: bool) {
	points := [2]u32{(key.width + key.scale - 1) / key.scale, (key.height + key.scale - 1) / key.scale}
	extents := [Transient_Extent][2]u32{
		.Scene = {key.width, key.height}, .Points = points,
		.Half = {(key.width + 1) / 2, (key.height + 1) / 2},
		.Probe_Pair = {2 * ((key.width + 1) / 2), (key.height + 1) / 2},
		.Resolved = {key.resolved_width, key.resolved_height}, .Output = {key.output_width, key.output_height},
	}
	length, alignment: [Transient_Target]u64
	for desc, target in TRANSIENT_TARGETS {
		if key.lives[target].first < 0 {continue}
		extent := extents[desc.extent]
		descs[target] = {width = extent.x, height = extent.y, format = transient_format(key, target), usage = desc.usage, name = desc.name}
		#partial switch target {
		case .Decals:     descs[target].layers = key.decal_layers
		case .Subsurface: descs[target].layers = SUBSURFACE_SLICES
		}
		length[target], alignment[target] = rhi.texture_placement(d, descs[target])
		if length[target] == 0 || alignment[target] == 0 {return}
	}
	offsets: [Transient_Target]u64
	offsets, size = transient_place(key.lives, length, alignment)
	for &desc, target in descs {desc.offset = offsets[target]}
	return descs, size, true
}

// The offsets of the targets of positive length in one heap, and its size.
// Large targets go first. Each conflict moves the start past at least one
// earlier allocation. Equal endpoints mean both are used in that pass.
@(private)
transient_place :: proc "contextless" (lives: [Transient_Target]Lifetime, length, alignment: [Transient_Target]u64) -> (offsets: [Transient_Target]u64, size: u64) {
	order: [len(Transient_Target)]Transient_Target
	count := 0
	for target in Transient_Target {
		if length[target] == 0 || lives[target].first < 0 {continue}
		at := count
		for at > 0 && length[order[at - 1]] < length[target] {
			order[at] = order[at - 1]
			at -= 1
		}
		order[at] = target
		count += 1
	}
	for target, i in order[:count] {
		offset, align := u64(0), max(alignment[target], 1)
		for {
			start := offset
			for earlier in order[:i] {
				if !overlap(lives[target], lives[earlier]) {continue}
				lo := offsets[earlier]
				hi := lo + length[earlier]
				if offset < hi && lo < offset + length[target] {offset = (hi + align - 1) / align * align}
			}
			if start == offset {break}
		}
		offsets[target] = offset
		size = max(size, offset + length[target])
	}
	return
}

@(private)
transient_targets :: proc(p: ^Pass) -> bool {
	r, t, key := p.r, p.t, transient_key(p)
	if t.transient > 0 && r.transients[t.transient - 1].key != key {transient_release(r, t)}
	free := -1
	for &entry, i in r.transients {
		if t.transient > 0 {break}
		if entry.heap == 0 {
			if free < 0 {free = i}
		} else if entry.key == key {
			entry.users += 1
			t.transient = i + 1
		}
	}
	if t.transient == 0 {
		if free < 0 {set_error(r, "transient targets: the %d heaps the views share are in use", TRANSIENT_HEAP_CAPACITY); return false}
		if !transient_heap_make(r, &r.transients[free], key) {return false}
		t.transient = free + 1
	}
	// Every frame: a view whose glass went (destroy_glass_targets) finds it again in the heap it keeps.
	for texture, target in r.transients[t.transient - 1].textures {transient_slot(t, target)^ = texture}
	return true
}

@(private)
transient_heap_make :: proc(r: ^Renderer, entry: ^Transient_Heap, key: Transient_Key) -> bool {
	d := r.device
	descs, size, laid := transient_layout(d, key)
	if !laid {set_error(r, "transient targets: %s", rhi.device_error(d)); return false}
	made := Transient_Heap{key = key, users = 1}
	made.heap = rhi.heap_create(d, {size = size, name = "transient targets"})
	ok := made.heap != 0
	for &desc, target in descs {
		if !ok {break}
		if desc.width == 0 {continue}
		desc.heap = made.heap
		made.textures[target] = rhi.texture_create(d, desc)
		ok = made.textures[target] != 0
	}
	if !ok {
		set_error(r, "transient targets: %s", rhi.device_error(d))
		transient_heap_destroy(r, &made)
		return false
	}
	entry^ = made
	return true
}

@(private)
transient_heap_destroy :: proc(r: ^Renderer, entry: ^Transient_Heap) {
	for texture in entry.textures {if texture != 0 {rhi.texture_destroy(r.device, texture)}}
	if entry.heap != 0 {rhi.heap_destroy(r.device, entry.heap)}
	entry^ = {}
}

// The transient targets of a view go back to the heap of their key, which
// goes with the last view that holds it.
@(private)
transient_release :: proc(r: ^Renderer, t: ^Targets) {
	if t.transient == 0 {return}
	entry := &r.transients[t.transient - 1]
	entry.users -= 1
	if entry.users == 0 {transient_heap_destroy(r, entry)}
	for target in Transient_Target {transient_slot(t, target)^ = 0}
	t.transient = 0
}
