package mirai_render

import "mirai:rhi"

// The targets of the frame of a view that live within one stage of it: the
// stage writes each before it reads it and nothing reads them after it. The
// targets of each stage take ranges of one heap from its start, so the heap
// holds the stage that needs most and the others share its memory
// (rhi.Heap). The views of one size share it, as they share the other
// targets of the frame (shared_target), and record one after another.
Transient_Stage :: enum u8 {
	Decals, // drawn before the resolve, which reads them (decals.odin)
	Post,   // the effects of the PostProcess stack and the Post stage (postprocess.odin)
}

Transient_Target :: enum u8 {
	Decal_Color, Decal_Normal, Decal_Surface, Decal_Emission, Decal_Filter,
	Post_Hdr, Post_Hdr_2, Post_Ldr, Post_Ldr_2,
}

// What a transient target is as large as: the scene, or what the view shows.
Transient_Extent :: enum u8 {Scene, Output}

Transient_Desc :: struct {
	stage:  Transient_Stage,
	extent: Transient_Extent,
	format: rhi.Format,
	usage:  rhi.Texture_Usage,
	name:   string,
}

@(private)
TRANSIENT_DRAWN :: rhi.Texture_Usage{.Color_Target, .Sampled}

TRANSIENT_TARGETS :: [Transient_Target]Transient_Desc{
	.Decal_Color    = {.Decals, .Scene, DECAL_FORMATS[.Color], TRANSIENT_DRAWN, "decal color"},
	.Decal_Normal   = {.Decals, .Scene, DECAL_FORMATS[.Normal], TRANSIENT_DRAWN, "decal normal"},
	.Decal_Surface  = {.Decals, .Scene, DECAL_FORMATS[.Surface], TRANSIENT_DRAWN, "decal surface"},
	.Decal_Emission = {.Decals, .Scene, DECAL_FORMATS[.Emission], TRANSIENT_DRAWN, "decal emission"},
	.Decal_Filter   = {.Decals, .Scene, DECAL_FORMATS[.Filter], TRANSIENT_DRAWN, "decal filter"},
	.Post_Hdr       = {.Post, .Output, .RGBA16_Float, TRANSIENT_DRAWN + {.Storage}, "post HDR"},
	.Post_Hdr_2     = {.Post, .Output, .RGBA16_Float, TRANSIENT_DRAWN + {.Storage}, "post HDR 2"},
	.Post_Ldr       = {.Post, .Output, .RGBA8_Unorm, TRANSIENT_DRAWN, "post LDR"},
	.Post_Ldr_2     = {.Post, .Output, .RGBA8_Unorm, TRANSIENT_DRAWN, "post LDR 2"},
}
#assert(len(Transient_Target) <= rhi.HEAP_TEXTURES)

// What the transient targets of a view are made for: its sizes.
Transient_Key :: struct {width, height, output_width, output_height: u32}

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


// Where the targets of a view keep a transient target.
@(private)
transient_slot :: proc "contextless" (t: ^Targets, target: Transient_Target) -> ^rhi.Texture {
	switch target {
	case .Decal_Color:       return &t.decal_color
	case .Decal_Normal:      return &t.decal_normal
	case .Decal_Surface:     return &t.decal_surface
	case .Decal_Emission:    return &t.decal_emission
	case .Decal_Filter:      return &t.decal_filter
	case .Post_Hdr:          return &t.post_hdr[0]
	case .Post_Hdr_2:        return &t.post_hdr[1]
	case .Post_Ldr:          return &t.post_ldr[0]
	case .Post_Ldr_2:        return &t.post_ldr[1]
	}
	return nil
}

// The description of each transient target of a key, in its heap: the
// targets of each stage one after another from the start. size: the bytes
// of the heap, those of the stage that needs most.
@(private)
transient_layout :: proc(d: ^rhi.Device, key: Transient_Key) -> (descs: [Transient_Target]rhi.Texture_Desc, size: u64, ok: bool) {
	extents := [Transient_Extent][2]u32{.Scene = {key.width, key.height}, .Output = {key.output_width, key.output_height}}
	for stage in Transient_Stage {
		staged: [len(Transient_Target)]rhi.Texture_Desc
		targets: [len(Transient_Target)]Transient_Target
		count := 0
		for desc, target in TRANSIENT_TARGETS {
			if desc.stage != stage {continue}
			extent := extents[desc.extent]
			staged[count] = {width = extent.x, height = extent.y, format = desc.format, usage = desc.usage, name = desc.name}
			targets[count] = target
			count += 1
		}
		offsets: [len(Transient_Target)]u64
		bytes := rhi.texture_places(d, staged[:count], offsets[:]) or_return
		for target, i in targets[:count] {
			descs[target] = staged[i]
			descs[target].offset = offsets[i]
		}
		size = max(size, bytes)
	}
	return descs, size, true
}

// The transient targets of a view, in the heap of its key: the one a view
// of the same key holds, or one made the first time a stage needs it, and
// again when the key changes.
@(private)
transient_targets :: proc(r: ^Renderer, t: ^Targets) -> bool {
	key := Transient_Key{t.width, t.height, t.output_width, t.output_height}
	if t.transient > 0 && r.transients[t.transient - 1].key != key {transient_release(r, t)}
	if t.transient == 0 {
		free := -1
		for &entry, i in r.transients {
			if entry.heap == 0 {
				if free < 0 {free = i}
			} else if entry.key == key {
				entry.users += 1
				t.transient = i + 1
				break
			}
		}
		if t.transient == 0 {
			if free < 0 {set_error(r, "transient targets: the %d heaps the views share are in use", TRANSIENT_HEAP_CAPACITY); return false}
			if !transient_heap_make(r, &r.transients[free], key) {return false}
			t.transient = free + 1
		}
	}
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
