package mirai_render

import "mirai:rhi"

// A view shares a heap with views of the same shape and resource lifetimes.
// The renderer records one view after another. Within a view only targets
// whose inclusive lifetimes are disjoint may overlap in the heap.
Transient_Target :: enum u8 {
	Visibility, Decal_Color, Decal_Normal, Decal_Surface, Decal_Emission,
	Direct_Blockers, Direct_Samples, Direct_Sun, Direct_Depth, Direct_Sun_Points, Direct_Spread, Direct_Points, Direct,
	Contact, Contact_Back, Glass_Points, Glass_Probes, Glass_Effect, Composition,
	Post_Hdr, Post_Hdr_2, Post_Ldr, Post_Ldr_2,
	Glass_Albedo, Glass_Normal, Glass_Emission, Glass_Ids, Glass_Depth, Glass_Surface, Glass_Layers,
	Glass_Albedo_2, Glass_Normal_2, Glass_Emission_2, Glass_Ids_2, Glass_Depth_2, Glass_Surface_2, Glass_Layers_2,
}

// The targets of each layer of glass, in the order of Glass_Layer and of the
// colors of its pass (glass_layers): the depth of the nearest is Water_Depth.
@(private)
GLASS_TARGETS :: [GLASS_LAYERS_MAX][7]Transient_Target{
	{.Glass_Albedo, .Glass_Normal, .Glass_Emission, .Glass_Ids, .Glass_Depth, .Glass_Surface, .Glass_Layers},
	{.Glass_Albedo_2, .Glass_Normal_2, .Glass_Emission_2, .Glass_Ids_2, .Glass_Depth_2, .Glass_Surface_2, .Glass_Layers_2},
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
	.Decal_Color       = {.Decals, .Scene, DECAL_FORMATS[.Color], TRANSIENT_DRAWN, "decal color"},
	.Decal_Normal      = {.Decals, .Scene, DECAL_FORMATS[.Normal], TRANSIENT_DRAWN, "decal normal"},
	.Decal_Surface     = {.Decals, .Scene, DECAL_FORMATS[.Surface], TRANSIENT_DRAWN, "decal surface"},
	.Decal_Emission    = {.Decals, .Scene, DECAL_FORMATS[.Emission], TRANSIENT_DRAWN, "decal emission"},
	.Direct_Blockers   = {.Direct_Work, .Points, .R32_Uint, TRANSIENT_WRITTEN, "direct blockers"},
	.Direct_Samples    = {.Direct_Work, .Points, .RGBA16_Float, TRANSIENT_WRITTEN, "direct samples"},
	.Direct_Sun        = {.Direct_Work, .Points, .R16_Float, TRANSIENT_WRITTEN, "direct sun"},
	.Direct_Depth      = {.Direct_Work, .Points, .RGBA16_Float, TRANSIENT_WRITTEN, "direct depth"},
	.Direct_Sun_Points = {.Light_Points, .Points, .R16_Float, TRANSIENT_WRITTEN, "direct sun points"},
	.Direct_Spread     = {.Direct_Work, .Points, .RG16_Float, TRANSIENT_WRITTEN, "direct spread"},
	.Direct            = {.Direct, .Scene, .RGBA16_Float, TRANSIENT_WRITTEN, "direct light"},
	.Direct_Points     = {.Light_Points, .Points, .RGBA16_Float, TRANSIENT_WRITTEN, "direct points"},
	.Contact           = {.Gi, .Points, .RG32_Float, TRANSIENT_WRITTEN, "contact"},
	.Contact_Back      = {.Gi, .Points, .RG32_Float, TRANSIENT_WRITTEN, "contact back"},
	.Composition       = {.Composition, .Scene, .RG8_Unorm, TRANSIENT_DRAWN + {.Storage}, "composition"},
	.Glass_Points      = {.Glass_Points, .Half, .RGBA16_Float, TRANSIENT_WRITTEN, "glass points"},
	.Glass_Probes      = {.Glass_Points, .Probe_Pair, .RGBA16_Float, TRANSIENT_WRITTEN, "glass probes"},
	.Glass_Effect      = {.Glass_Points, .Scene, .RGBA16_Float, TRANSIENT_WRITTEN, "wet effects"},
	.Post_Hdr          = {.Post_Hdr, .Resolved, .RGBA16_Float, TRANSIENT_DRAWN + {.Storage}, "post HDR"},
	.Post_Hdr_2        = {.Post_Hdr, .Resolved, .RGBA16_Float, TRANSIENT_DRAWN + {.Storage}, "post HDR 2"},
	.Post_Ldr          = {.Post_Ldr, .Output, .RGBA8_Unorm, TRANSIENT_DRAWN, "post LDR"},
	.Post_Ldr_2        = {.Post_Ldr, .Output, .RGBA8_Unorm, TRANSIENT_DRAWN, "post LDR 2"},
	.Glass_Albedo      = {.Glass, .Scene, .RGBA8_Srgb, TRANSIENT_DRAWN, "glass albedo"},
	.Glass_Normal      = {.Glass, .Scene, .RGBA16_Float, TRANSIENT_DRAWN, "glass normal"},
	.Glass_Emission    = {.Glass, .Scene, .RGBA16_Float, TRANSIENT_DRAWN, "glass emission"},
	.Glass_Ids         = {.Glass, .Scene, .RG32_Uint, TRANSIENT_DRAWN, "glass ids"},
	.Glass_Depth       = {.Water_Depth, .Scene, .R32_Float, TRANSIENT_DRAWN, "glass depth"},
	.Glass_Surface     = {.Glass, .Scene, .RGBA8_Srgb, TRANSIENT_DRAWN, "glass surface"},
	.Glass_Layers      = {.Glass, .Scene, .RGBA32_Uint, TRANSIENT_DRAWN, "glass material layers"},
	.Glass_Albedo_2    = {.Glass, .Scene, .RGBA8_Srgb, TRANSIENT_DRAWN, "glass albedo 2"},
	.Glass_Normal_2    = {.Glass, .Scene, .RGBA16_Float, TRANSIENT_DRAWN, "glass normal 2"},
	.Glass_Emission_2  = {.Glass, .Scene, .RGBA16_Float, TRANSIENT_DRAWN, "glass emission 2"},
	.Glass_Ids_2       = {.Glass, .Scene, .RG32_Uint, TRANSIENT_DRAWN, "glass ids 2"},
	.Glass_Depth_2     = {.Glass, .Scene, .R32_Float, TRANSIENT_DRAWN, "glass depth 2"},
	.Glass_Surface_2   = {.Glass, .Scene, .RGBA8_Srgb, TRANSIENT_DRAWN, "glass surface 2"},
	.Glass_Layers_2    = {.Glass, .Scene, .RGBA32_Uint, TRANSIENT_DRAWN, "glass material layers 2"},
}
#assert(len(Transient_Target) <= rhi.HEAP_TEXTURES)
#assert(GLASS_LAYERS_MAX == 2)

// What the transient targets of a view are made for: its sizes and the
// pixels across a point of the direct light.
Transient_Key :: struct {
	width, height, resolved_width, resolved_height, output_width, output_height, scale: u32,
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
	case .Contact:           return &t.contact
	case .Contact_Back:      return &t.contact_back
	case .Composition:       return &t.composition
	case .Glass_Points:      return &t.glass_points
	case .Glass_Probes:      return &t.glass_probes
	case .Glass_Effect:      return &t.glass_effect
	case .Decal_Color:       return &t.decal_color
	case .Decal_Normal:      return &t.decal_normal
	case .Decal_Surface:     return &t.decal_surface
	case .Decal_Emission:    return &t.decal_emission
	case .Direct_Blockers:   return &t.direct_blockers
	case .Direct_Samples:    return &t.direct_samples
	case .Direct_Sun:        return &t.direct_sun
	case .Direct_Depth:      return &t.direct_depth
	case .Direct_Sun_Points: return &t.direct_sun_points
	case .Direct_Spread:     return &t.direct_spread
	case .Post_Hdr:          return &t.post_hdr[0]
	case .Post_Hdr_2:        return &t.post_hdr[1]
	case .Post_Ldr:          return &t.post_ldr[0]
	case .Post_Ldr_2:        return &t.post_ldr[1]
	case .Glass_Albedo, .Glass_Albedo_2:     return &t.glass[0 if target == .Glass_Albedo else 1].albedo
	case .Glass_Normal, .Glass_Normal_2:     return &t.glass[0 if target == .Glass_Normal else 1].normal
	case .Glass_Emission, .Glass_Emission_2: return &t.glass[0 if target == .Glass_Emission else 1].emission
	case .Glass_Ids, .Glass_Ids_2:           return &t.glass[0 if target == .Glass_Ids else 1].ids
	case .Glass_Depth, .Glass_Depth_2:       return &t.glass[0 if target == .Glass_Depth else 1].depth
	case .Glass_Surface, .Glass_Surface_2:   return &t.glass[0 if target == .Glass_Surface else 1].surface
	case .Glass_Layers, .Glass_Layers_2:     return &t.glass[0 if target == .Glass_Layers else 1].layers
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
	if p.decals || t.decal_color != 0 && len(r.scene.decals) != 0 {
		active += {.Decal_Color, .Decal_Normal, .Decal_Surface}
		if p.decal_emission || t.decal_emission != 0 && r.scene.decal_emission {active += {.Decal_Emission}}
	}
	if !p.shade {active += {.Direct}}
	if .Direct in plan.stages {
		active += {.Direct_Samples, .Direct_Sun, .Direct_Depth, .Direct_Sun_Points, .Direct_Spread, .Direct_Points}
		if !r.hardware_rt {active += {.Direct_Blockers}}
	}
	if .Indirect in plan.stages && p.use_gi && r.settings.contact_occlusion {
		active += {.Contact}
		// Keep the heap when the last coat or transmitting surface leaves sight.
		if t.contact_back != 0 || pass_lets_through(p) || .Nested in plan.stages && nested_requested(r) {
			active += {.Contact_Back}
		}
	}
	// Only Transparency draws glass, even when Lit starts its layers early.
	// Keep the peak capacity when panes leave sight so the heap stays in use.
	if .Transparency in plan.stages {
		glass := GLASS_TARGETS
		for layer in glass[:t.glass_count] {
			active += {layer[0], layer[1], layer[2], layer[3], layer[4], layer[5]}
			if t.glass_materials {active += {layer[6]}}
		}
		if t.glass_count > 0 {active += {.Glass_Points, .Glass_Probes}}
		if t.glass_wet {active += {.Glass_Effect}}
		if t.glass_count > 0 || t.composition != 0 || p.draw_forward || .Composition in plan.custom_uses {active += {.Composition}}
	}
	if postprocess_active(p, false) || .Image_Next in r.node_uses {active += {.Post_Hdr, .Post_Hdr_2}}
	if postprocess_active(p, true) {active += {.Post_Ldr, .Post_Ldr_2}}
	for desc, target in TRANSIENT_TARGETS {
		key.lives[target] = plan.lifetime[desc.resource] if target in active else Lifetime{-1, -1}
	}
	if !p.shade && (.Direct in r.node_uses || .Direct in plan.custom_uses) {
		key.lives[.Direct].last = max(key.lives[.Direct].last, plan.output)
	}
	return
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
		descs[target] = {width = extent.x, height = extent.y, format = desc.format, usage = desc.usage, name = desc.name}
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
