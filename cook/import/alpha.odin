package importer

import "core:fmt"
import "core:mem"
import "mirai:asset"
import "mirai:cook/textures"

// What the alpha of the materials of a model is once it is read, before their
// masked cards are cut (cutout.odin). Sources blend what they could mask: glTF
// exporters write BLEND for any texture with alpha, and FBX and MTL have no
// masks at all. A blended leaf casts no shadow, rays do not see it and it is
// drawn back to front, so a material whose reader leaves its alpha open
// (Imported_Material.alpha_open) becomes masked when its alpha only cuts
// holes and opaque when it is solid everywhere: Import_Settings.blend keeps
// it blended.

// Of the alpha of a texel: below and above these it is empty or solid.
@(private="file")
CUT_LOW :: f32(0.1)
@(private="file")
CUT_HIGH :: f32(0.9)
// A texel between them is the edge of a hole when both are this near.
@(private="file")
CUT_EDGE :: 2
// One of this many texels that are not empty may be soft and not an edge.
@(private="file")
CUT_SOFT :: 100

// How an alpha shows whole: opaque when every texel is solid; masked when it
// only cuts holes: texels empty and solid, and between them their smoothed
// edges, which are less than what is solid; else blended.
@(private)
alpha_shows :: proc(source:textures.Source,channels:textures.Channels) -> asset.Alpha_Mode {
    Kind :: enum u8 {Empty,Between,Solid}
    w,h:=source.width,source.height
    if w<=0 || h<=0 || source.layers>1 {return .Blend}
    kinds,no_room:=make([]Kind,w*h,context.temp_allocator)
    if no_room!=nil {return .Blend}
    counts:[Kind]int
    lowest:=f32(1)
    transfer:=textures.transfer_make(false)
    for &kind,at in kinds {
        alpha:=image_alpha_at(source,channels,at,&transfer)
        kind=.Empty if alpha<CUT_LOW else .Solid if alpha>CUT_HIGH else .Between
        counts[kind]+=1
        lowest=min(lowest,alpha)
    }
    if lowest>1-0.5/255 {return .Opaque}
    if counts[.Empty]==0 || counts[.Solid]==0 || counts[.Between]>counts[.Solid] {return .Blend}
    soft:=0
    for kind,at in kinds {
        if kind!=.Between {continue}
        near:[Kind]bool
        for dy in -CUT_EDGE..=CUT_EDGE {
            for dx in -CUT_EDGE..=CUT_EDGE {
                near[kinds[(at/w+dy+h*CUT_EDGE)%h*w+(at%w+dx+w*CUT_EDGE)%w]]=true
            }
        }
        if near[.Empty] && near[.Solid] {continue}
        soft+=1
        if soft*CUT_SOFT>counts[.Between]+counts[.Solid] {return .Blend}
    }
    return .Mask
}

// The alpha the texture of an image keeps at texel `at` of its source.
@(private)
image_alpha_at :: #force_inline proc(source:textures.Source,channels:textures.Channels,at:int,transfer:^textures.Transfer) -> f32 {
    value:=textures.texel_read(source.texels,source.format,at,transfer)
    return value.a if channels=={} else textures.channels_apply(channels,value).a
}

// The texels of an image of the model as its source holds them, in the temp allocator.
@(private)
image_source :: proc(r:^Reader,image:int) -> (source:textures.Source,ok:bool) {
    from:=r.images[image]
    bytes,made:=image_bytes(from) or_return
    switch {
    case from.make!=nil:
        source=from.make(bytes,context.temp_allocator,r.options.worker) or_return
    case made.width>0:
        source=made
    case:
        error:textures.Error
        source,error=textures.source_decode(bytes,context.temp_allocator)
        if error!=.None {return}
    }
    return source,source.width>0 && source.height>0 && len(source.texels)>=textures.source_bytes(source)
}

@(private)
model_alphas :: proc(r:^Reader) {
    modes:=make(map[int]asset.Alpha_Mode,context.temp_allocator)
    for &m,row in r.materials {
        if !m.alpha_open || m.info.alpha_mode!=.Blend || m.info.opacity<1 || m.info.transmission>0 || r.options.settings.blend==.Keep {continue}
        image,_:=material_mask_image(&m)
        if image<0 || !material_vertices_opaque(r,row) {continue}
        mode,known:=modes[image]
        if !known {
            // The texels of an image that stays blended are not needed again.
            scratch:mem.Dynamic_Arena
            mem.dynamic_arena_init(&scratch,block_size=1<<20,out_band_size=1<<20)
            defer mem.dynamic_arena_destroy(&scratch)
            {
                context.temp_allocator=mem.dynamic_arena_allocator(&scratch)
                source,read:=image_source(r,image)
                mode=alpha_shows(source,r.images[image].channels) if read else .Blend
            }
            modes[image]=mode
        }
        if mode==.Blend {continue}
        m.info.alpha_mode=mode
        if mode==.Opaque {continue}
        m.info.alpha_cutoff=0.5
        warn(r,"material %s: its alpha only cuts holes, so it is masked and not blended; import it with --blend keep to blend it",m.name)
    }
    for &m,row in r.materials {
        if m.images[.Mask]<0 || !m.alpha_open {continue}
        // An opaque material reads no opacity.
        if alpha_mode:=m.info.alpha_mode;asset.alpha_blended(alpha_mode) {opacity_merge(r,&m,row)} else if alpha_mode==.Opaque {
            mask:=m.images[.Mask]
            m.images[.Mask],m.info.maps.mask=-1,asset.MATERIAL_MAP_DEFAULT
            images_drop(r,mask)
        }
    }
}

// Whether the vertices drawn with a material are opaque in their color.
@(private="file")
material_vertices_opaque :: proc(r:^Reader,material:int) -> bool {
    for &mesh in r.meshes {
        for sub in mesh.submeshes {
            if int(sub.slot)>=len(mesh.slots) || mesh.slots[sub.slot].material!=material {continue}
            for index in mesh.indices[sub.first_index:][:sub.index_count] {
                if mesh.vertices[index].color>>24!=255 {return false}
            }
        }
    }
    return true
}

// Moves the opacity a blended material has in an image of its own to the
// alpha of its base color, which is where blending reads it.
@(private="file")
opacity_merge :: proc(r:^Reader,m:^Imported_Material,row:int) {
    mask,base:=m.images[.Mask],m.images[.Base_Color]
    placed:=m.info.maps.mask
    m.images[.Mask],m.info.maps.mask=-1,asset.MATERIAL_MAP_DEFAULT
    if base<0 {
        m.images[.Base_Color],m.info.maps.base_color=mask,placed
        return
    }
    if placed!=m.info.maps.base_color {
        warn(r,"material %s: its opacity texture is placed apart from its base color, which a blended material cannot be; it is not imported",m.name)
        opacity_leave(r,m,mask)
        return
    }
    color,color_read:=image_source(r,base)
    opacity,opacity_read:=image_source(r,mask)
    if !color_read || !opacity_read {
        warn(r,"material %s: its base color or its opacity texture cannot be read; the opacity is not imported",m.name)
        opacity_leave(r,m,mask)
        return
    }
    width,height:=max(color.width,opacity.width),max(color.height,opacity.height)
    pixels:=make([]u8,width*height*4,context.temp_allocator)
    raw:=textures.transfer_make(false)
    from,by:=r.images[base],r.images[mask]
    for y in 0..<height {
        for x in 0..<width {
            at:=y*color.height/height*color.width+x*color.width/width
            over:=y*opacity.height/height*opacity.width+x*opacity.width/width
            value:=textures.texel_read(color.texels,color.format,at,&raw)
            if from.channels!={} {value=textures.channels_apply(from.channels,value)}
            value.a=image_alpha_at(opacity,by.channels,over,&raw)
            textures.texel_write(pixels,.RGBA8,y*width+x,value,&raw)
        }
    }
    for image in ([2]Imported_Image{from,by}) {if image.path!="" {append(&r.files,image.path)}}
    m.images[.Base_Color]=image_pixels(r,fmt.tprintf("%s#opacity%d",r.path,row),from.name,textures.rgba8(pixels,width,height),from.srgb,false)
    images_drop(r,max(mask,base),min(mask,base))
}

// A material left without its opacity texture blends only for what else it says.
@(private="file")
opacity_leave :: proc(r:^Reader,m:^Imported_Material,mask:int) {
    if m.info.opacity>=1 && m.info.transmission<=0 {m.info.alpha_mode=.Opaque}
    images_drop(r,mask)
}

// Lets go of the images no material shows any more, given from the last row.
@(private="file")
images_drop :: proc(r:^Reader,rows:..int) {
    for row in rows {
        used:=false
        for &m in r.materials {
            for image in m.images {used||=image==row}
            for image in m.parameter_images {used||=image==row}
        }
        if used {continue}
        ordered_remove(&r.images,row)
        for &m in r.materials {
            for &image in m.images {if image>row {image-=1}}
            for &image in m.parameter_images {if image>row {image-=1}}
        }
    }
}

// The cutoff the alpha of a masked material's mask image is held against, its
// opacity taken out of it; 0 for one that keeps all of it, or nothing.
@(private)
material_threshold :: proc "contextless" (info:^asset.Material_Info) -> f32 {
    if info.alpha_mode!=.Mask || !(info.opacity>0) {return 0}
    threshold:=info.alpha_cutoff/info.opacity
    return threshold if threshold>0 && threshold<=1 else 0
}

// Two cutoffs an alpha of 8 bits does not tell apart.
@(private)
threshold_same :: proc "contextless" (a,b:f32) -> bool {return abs(a-b)<0.5/255}

// Masked materials ask the image of their mask to keep the coverage of their
// cutoff at every level: one image each cutoff it is held against.
@(private)
model_coverage :: proc(r:^Reader) {
    first:=len(r.images)
    of:=make([dynamic]int,context.temp_allocator) // of each image from first, the one it is a variant of
    for &m in r.materials {
        image,_:=material_mask_image(&m)
        threshold:=material_threshold(&m.info)
        if image<0 || threshold==0 {continue}
        if r.images[image].alpha_cutoff==0 {r.images[image].alpha_cutoff=threshold}
        if threshold_same(r.images[image].alpha_cutoff,threshold) {continue}
        row:=-1
        for from,at in of {
            if from==image && threshold_same(r.images[first+at].alpha_cutoff,threshold) {row=first+at;break}
        }
        if row<0 {
            variant:=r.images[image]
            variant.alpha_cutoff=threshold
            row=len(r.images)
            append(&r.images,variant)
            append(&of,image)
        }
        // The base color map too, where both are one: a masked material reads them from one texture.
        for &shown in m.images {if shown==image {shown=row}}
    }
}
