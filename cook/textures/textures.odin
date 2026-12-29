package textures

import "base:intrinsics"
import "base:runtime"
import "core:c"
import "core:fmt"
import "core:math"
import "core:mem"
import stbi "vendor:stb/image"
import "mirai:asset"
import "mirai:cook/movie"
import "mirai:std/base"
import "mirai:std/geom"
import "mirai:std/jobs"
import mm "mirai:std/math"

// Source texels to .tex records: decoding, the mip chain of every layer and
// what the renderer expects of each level, stored by what the texture is used
// for and by what its source holds (stored_format).

MAX_SOURCE_SIDE :: 1<<15
MAX_SOURCE_PIXELS :: 1<<28
// Changes when build would give other bytes for the same image and options.
BUILD_VERSION :: 18

RDO_LAMBDA_DEFAULT :: 30
RDO_LAMBDA_MAX :: 100

Error :: enum u8 {
    None,
    Unsupported, // not an image that can be decoded
    Too_Large,   // a side above asset.TEXTURE_MAX_SIZE
    Out_Of_Memory,
    Invalid,     // texels that do not fill the size and layers they claim
    Gpu,         // the cook shaders, device resources or dispatch failed
}

// An image as RGBA8 rows from the top, whatever the file holds: what the
// importers look at. The light of an OpenEXR is clipped to 0..1 under the sRGB
// curve.
Image :: struct {
    pixels:[]u8, // RGBA8, rows from the top
    width,height:int,
    allocator:mem.Allocator,
}

image_destroy :: proc(image:^Image) {
    delete(image.pixels,image.allocator)
    image^={}
}

image_decode :: proc(bytes:[]u8,allocator:=context.allocator) -> (image:Image,error:Error) {
    if movie.exr_is(bytes) {
        source:=source_decode(bytes,allocator) or_return
        defer source_destroy(&source)
        image={width=source.width,height=source.height,allocator=allocator}
        alloc_error:mem.Allocator_Error
        if image.pixels,alloc_error=make([]u8,image.width*image.height*4,allocator);alloc_error!=nil {return {},.Out_Of_Memory}
        transfer:=transfer_make(true)
        for at in 0..<image.width*image.height {texel_write(image.pixels,.RGBA8,at,texel_read(source.texels,source.format,at,&transfer),&transfer)}
        return image,.None
    }
    x,y:=image_size(bytes) or_return
    decoded:=stbi.load_from_memory(raw_data(bytes),c.int(len(bytes)),&x,&y,nil,4)
    if decoded==nil {return {},.Unsupported}
    defer stbi.image_free(decoded)
    count:=int(x)*int(y)*4
    pixels,alloc_error:=make([]u8,count,allocator)
    if alloc_error!=nil {return {},.Out_Of_Memory}
    copy(pixels,decoded[:count])
    return {pixels=pixels,width=int(x),height=int(y),allocator=allocator},.None
}

// Read dimensions before allocating pixels for a size-limited image that stb decodes.
image_size :: proc(bytes:[]u8) -> (x,y:c.int,error:Error) {
    if len(bytes)==0 || len(bytes)>int(max(c.int)) {return 0,0,.Unsupported}
    components:c.int
    if stbi.info_from_memory(raw_data(bytes),c.int(len(bytes)),&x,&y,&components)==0 {return 0,0,.Unsupported}
    if x<=0 || y<=0 || int(x)>MAX_SOURCE_SIDE || int(y)>MAX_SOURCE_SIDE || int(x)*int(y)>MAX_SOURCE_PIXELS {return 0,0,.Too_Large}
    return
}

// What the texels of a source hold, each texel RGBA.
Source_Format :: enum u8 {
    RGBA8,   // under Build_Options.srgb, the sRGB curve; else linear
    RGBA16,  // the same, in 16 bits
    RGBA16F, // linear half floats: HDR
    RGBA32F, // linear floats: HDR
}

SOURCE_TEXEL_BYTES :: [Source_Format]int{.RGBA8=4,.RGBA16=8,.RGBA16F=8,.RGBA32F=16}

// Texels a texture is built from.
Source :: struct {
    texels:[]u8, // rows from the top, image after image
    width,height:int,
    layers:int,  // images: 0 or 1 for one, those of an array, or six per cube
    format:Source_Format,
    cube:bool,   // its images are faces of cubes, as asset.Texture_Flag.Cube orders and turns them
    allocator:mem.Allocator, // of texels, when the source owns them
}

source_destroy :: proc(source:^Source) {
    if source.allocator.procedure!=nil {delete(source.texels,source.allocator)}
    source^={}
}

// The source of RGBA8 pixels, rows from the top, that it does not own.
rgba8 :: proc "contextless" (pixels:[]u8,width,height:int) -> Source {
    return {texels=pixels,width=width,height=height,layers=1}
}

// Bytes the texels of a source hold.
source_bytes :: proc "contextless" (source:Source) -> int {
    sizes:=SOURCE_TEXEL_BYTES
    return source.width*source.height*max(source.layers,1)*sizes[source.format]
}

// Float texels: values of light, above 1 too.
source_hdr :: proc "contextless" (format:Source_Format) -> bool {return format==.RGBA16F || format==.RGBA32F}

// The texels of an image file: an OpenEXR (movie.exr_decode), with its alpha
// and finite, and a Radiance .hdr as RGBA32F, a PNG of 16 bits per channel as RGBA16, any
// other image stb decodes as RGBA8.
source_decode :: proc(bytes:[]u8,allocator:=context.allocator) -> (source:Source,error:Error) {
    if movie.exr_is(bytes) {
        pixels,width,height,read_error:=movie.exr_decode(bytes,allocator)
        #partial switch read_error {
        case .None:
            // As the half floats they are stored as: one NaN or infinity would spread to every level below.
            for &value in pixels {value=0 if value!=value else clamp(value,-movie.EXR_HALF_MAX,movie.EXR_HALF_MAX)}
            return {texels=mem.slice_to_bytes(pixels),width=width,height=height,layers=1,format=.RGBA32F,allocator=allocator},.None
        case .Too_Large:     return {},.Too_Large
        case .Out_Of_Memory: return {},.Out_Of_Memory
        case:                return {},.Unsupported
        }
    }
    x,y:=image_size(bytes) or_return
    size:=c.int(len(bytes))
    format:Source_Format
    raw:rawptr
    switch {
    case stbi.is_hdr_from_memory(raw_data(bytes),size)!=0:
        format,raw=.RGBA32F,stbi.loadf_from_memory(raw_data(bytes),size,&x,&y,nil,4)
    case stbi.is_16_bit_from_memory(raw_data(bytes),size)!=0:
        format,raw=.RGBA16,stbi.load_16_from_memory(raw_data(bytes),size,&x,&y,nil,4)
    case:
        format,raw=.RGBA8,stbi.load_from_memory(raw_data(bytes),size,&x,&y,nil,4)
    }
    if raw==nil {return {},.Unsupported}
    defer stbi.image_free(raw)
    source={width=int(x),height=int(y),layers=1,format=format,allocator=allocator}
    alloc_error:mem.Allocator_Error
    source.texels,alloc_error=make([]u8,source_bytes(source),allocator)
    if alloc_error!=nil {return {},.Out_Of_Memory}
    copy(source.texels,([^]u8)(raw)[:len(source.texels)])
    return source,.None
}

// Whether an image file holds more than 8 bits per channel: what source_decode
// keeps and image_decode rounds.
source_wide :: proc(bytes:[]u8) -> bool {
    if movie.exr_is(bytes) {return true}
    if len(bytes)==0 || len(bytes)>int(max(c.int)) {return false}
    size:=c.int(len(bytes))
    return stbi.is_hdr_from_memory(raw_data(bytes),size)!=0 || stbi.is_16_bit_from_memory(raw_data(bytes),size)!=0
}

// How the texels of a format of a source become linear values: the sRGB
// curve of 8 and 16 bits under srgb.
Transfer :: struct {
    srgb:bool,
    table:[256]f32, // of each 8-bit value
}

transfer_make :: proc "contextless" (srgb:bool) -> (transfer:Transfer) {
    transfer.srgb=srgb
    for &value,i in transfer.table {
        value=f32(i)/255
        if srgb {value=mm.srgb_to_linear_det(value)}
    }
    return
}

// The linear value of texel `at`.
texel_read :: proc "contextless" (texels:[]u8,format:Source_Format,at:int,transfer:^Transfer) -> (value:[4]f32) #no_bounds_check {
    switch format {
    case .RGBA8:
        t:=texels[at*4:]
        return {transfer.table[t[0]],transfer.table[t[1]],transfer.table[t[2]],f32(t[3])/255}
    case .RGBA16:
        for c in 0..<4 {value[c]=f32(u16(texels[at*8+c*2])|u16(texels[at*8+c*2+1])<<8)/65535}
        if transfer.srgb {value.rgb={mm.srgb_to_linear_det(value.r),mm.srgb_to_linear_det(value.g),mm.srgb_to_linear_det(value.b)}}
    case .RGBA16F:
        for c in 0..<4 {value[c]=f32(transmute(f16)(u16(texels[at*8+c*2])|u16(texels[at*8+c*2+1])<<8))}
    case .RGBA32F:
        #assert(ODIN_ENDIAN==.Little)
        intrinsics.mem_copy_non_overlapping(&value,&texels[at*16],size_of(value))
    }
    return
}

// Writes a linear value to texel `at`: 8 and 16 bits clamp to 0..1 (with the
// sRGB curve under transfer), half floats to their range, and a NaN is 0.
texel_write :: proc "contextless" (texels:[]u8,format:Source_Format,at:int,value:[4]f32,transfer:^Transfer) #no_bounds_check {
    value:=value
    for &v in value {if v!=v {v=0}}
    if transfer.srgb && (format==.RGBA8 || format==.RGBA16) {value.rgb={mm.linear_to_srgb_det(value.r),mm.linear_to_srgb_det(value.g),mm.linear_to_srgb_det(value.b)}}
    switch format {
    case .RGBA8:
        for c in 0..<4 {texels[at*4+c]=to_byte(value[c])}
    case .RGBA16:
        for c in 0..<4 {
            bits:=u16(clamp(value[c],0,1)*65535+0.5)
            texels[at*8+c*2],texels[at*8+c*2+1]=u8(bits),u8(bits>>8)
        }
    case .RGBA16F:
        for c in 0..<4 {
            bits:=transmute(u16)f16(clamp(value[c],-movie.EXR_HALF_MAX,movie.EXR_HALF_MAX))
            texels[at*8+c*2],texels[at*8+c*2+1]=u8(bits),u8(bits>>8)
        }
    case .RGBA32F:
        #assert(ODIN_ENDIAN==.Little)
        intrinsics.mem_copy_non_overlapping(&texels[at*16],&value,size_of(value))
    }
}

Encoding :: enum u8 {
    Blocks,       // BC1, BC5, BC6H or BC7 by use (stored_format)
    Uncompressed, // RGBA8, RGBA16 or RGBA16F, by what the source holds
    Auto_Data,    // keep small lookup tables at source precision, otherwise blocks
}

// Where a channel of a built texture comes from: the same channel of the
// image, another of its channels, or a constant.
Channel :: enum u8 {Same,R,G,B,A,Zero,One}

// The channels of a built texture made of those of its image, each inverted
// (1 - x) when invert holds it: a gloss map in red becomes the roughness in
// the green of a metallic-roughness texture with {from={.One,.R,.One,.One},
// invert={1}}. The zero value keeps the image's channels.
Channels :: struct {
    from:[4]Channel,
    invert:bit_set[0..<4;u8],
    decode_srgb:bool, // linearize source RGB before remapping, without changing alpha
}

Build_Options :: struct {
    srgb:bool,           // color: averaged as light, stored as sRGB in the formats of 8 bits
    normal_map:bool,     // averaged as vectors and renormalized
    green_down:bool,     // of a normal map whose green points down the image, as DirectX writes them: inverted, so that +Y points up as the renderer reads it
    vectors:bool,        // a linear vector in red and green, 128 of 255 zero (flipbook motion): stored in BC5, which keeps them apart and 128 exact, levels averaged as they are
    alpha_coverage:f32,  // above 0: the cutoff of a masked material whose coverage every level keeps
    // Above 0: texels whose alpha is below it take the color of the nearest
    // texel of their layer (of their cell, of an atlas) whose alpha is not,
    // their alpha as it was: the
    // color an opaque outline of what a mask kept shows where the mask was
    // empty, and what the levels average at its edge.
    alpha_fill:f32,
    keep_precision:bool, // a source of 16 bits or floats is stored uncompressed whatever the encoding: heights, displacement, data floats
    encoding:Encoding,
    rdo_lambda:int,      // of blocks, up to RDO_LAMBDA_MAX: how much error the rate-distortion optimization trades for blocks that compress smaller. 0: RDO_LAMBDA_DEFAULT; below 0: none, the least error
    channels:Channels,   // what each channel is made of, before anything else; the zero value keeps them
    // Of an atlas: the columns and rows of its cells, each a picture of its
    // own (sprites, the masks of the flowers of a meadow), whose sides are
    // multiples of ATLAS_CELL_MIN texels; zero: not an atlas. No level nor
    // block of 4x4 texels mixes two cells: the chain ends at the last level
    // whose cells are a multiple of ATLAS_CELL_MIN on a side, and a masked one
    // (alpha_coverage) keeps the coverage of each cell.
    cells:[2]int,
}

// The side of a cell of an atlas, in texels, its last level keeps at least:
// a block of the compressed formats, which no block then straddles.
ATLAS_CELL_MIN :: 4

// Whether an image of width and height divides into `cells`, an atlas
// (Build_Options.cells): whole cells of blocks of 4x4 texels.
atlas_valid :: proc "contextless" (width,height:int,cells:[2]int) -> bool {
    return cells.x>0 && cells.y>0 && width>0 && height>0 && width%cells.x==0 && height%cells.y==0 &&
        (width/cells.x)%ATLAS_CELL_MIN==0 && (height/cells.y)%ATLAS_CELL_MIN==0
}

// The levels of an atlas of `cells` (Build_Options.cells): halved while the
// cells stay a multiple of ATLAS_CELL_MIN texels on a side.
atlas_levels :: proc "contextless" (width,height:int,cells:[2]int) -> int {
    if cells.x<=0 || cells.y<=0 {return asset.texture_mip_count(width,height)}
    w,h,count:=width/cells.x,height/cells.y,1
    for w>0 && h>0 && w%(2*ATLAS_CELL_MIN)==0 && h%(2*ATLAS_CELL_MIN)==0 {w,h,count=w/2,h/2,count+1}
    return count
}

// A rect of texels of each layer of a level: x, y, width and height.
Texel_Rect :: [4]int

// The rect of cell i of a level of an atlas of `cells` columns and rows.
@(private="file")
atlas_cell :: proc "contextless" (level:Source,cells:[2]int,i:int) -> Texel_Rect {
    w,h:=level.width/cells.x,level.height/cells.y
    return {i%cells.x*w,i/cells.x*h,w,h}
}

// The lambda of the RDO of options, 0 for none.
rdo_lambda :: proc "contextless" (options:Build_Options) -> int {
    if options.rdo_lambda<0 {return 0}
    return options.rdo_lambda if options.rdo_lambda>0 else RDO_LAMBDA_DEFAULT
}

Built :: struct {
    width,height:int, // of the first level
    layers:int,       // of every level
    format:asset.Texture_Format,
    flags:asset.Texture_Flags,
    alpha_coverage:f32,
    mips:[][]u8,      // level 0 first, in format, each with its layers
    allocator:mem.Allocator,
}

built_destroy :: proc(built:^Built) {
    for level in built.mips {delete(level,built.allocator)}
    delete(built.mips,built.allocator)
    built^={}
}

// The description asset.texture_save takes; the levels stay owned by built.
built_desc :: proc(built:^Built,id:base.Asset_Id,source:^asset.Import_Info) -> asset.Texture_Desc {
    return {id=id,width=built.width,height=built.height,layers=built.layers,format=built.format,
        flags=built.flags,alpha_coverage=built.alpha_coverage,mips=built.mips,source=source}
}

// The settings hash an import records.
settings_hash :: proc(options:Build_Options) -> u64 {
    kind:=u64(options.srgb)|u64(options.normal_map)<<1|u64(options.encoding)<<2|u64(options.green_down)<<4|u64(options.keep_precision)<<5|u64(options.vectors)<<6|u64(BUILD_VERSION)<<8
    hash:=base.hash_combine(kind,u64(transmute(u32)options.alpha_coverage))
    if options.alpha_fill>0 {hash=base.hash_combine(hash,u64(transmute(u32)options.alpha_fill)|1<<32)}
    hash=base.hash_combine(hash,u64(rdo_lambda(options)))
    if options.encoding!=.Uncompressed {hash=base.hash_combine(hash,base.name_hash("gpu-bcn"))}
    if options.cells!={} {hash=base.hash_combine(hash,u64(options.cells.x)|u64(options.cells.y)<<32)}
    if options.channels!={} {
        c:=options.channels
        packed:=u64(c.from[0])|u64(c.from[1])<<8|u64(c.from[2])<<16|u64(c.from[3])<<24|u64(transmute(u8)c.invert)<<32|u64(c.decode_srgb)<<40
        hash=base.hash_combine(hash,packed)
    }
    return hash
}

// The format a texture is stored in, by what it is used for and what its
// source, with its channels as options make them, holds. Uncompressed (or a source of more than 8 bits that keeps its
// precision) stores what the source holds: RGBA8, RGBA16, or RGBA16F for
// floats. In blocks: a normal map keeps its two first channels (BC5, the
// shader rebuilds the third); floats are HDR, BC6H unless some texel is not
// opaque or has a negative channel, which BC6H cannot keep (RGBA16F).
// LDR color and data maps with non-opaque alpha use BC7; opaque data maps use BC1.
stored_format :: proc(source:Source,options:Build_Options) -> asset.Texture_Format {
    // A block can span unrelated rows of a lookup table. At 64 texels RGBA8 costs only 256 B.
    tiny:=options.encoding==.Auto_Data && source.width*source.height<=64
    if tiny || options.encoding==.Uncompressed || options.keep_precision && source.format!=.RGBA8 {
        switch source.format {
        case .RGBA8: return .RGBA8
        case .RGBA16: return .RGBA16
        case .RGBA16F,.RGBA32F: return .RGBA16F
        }
    }
    if options.normal_map || options.vectors {return .BC5}
    hdr:=source_hdr(source.format)
    if !hdr && options.srgb {return .BC7}
    transfer:=transfer_make(false)
    count:=source.width*source.height*max(source.layers,1)
    for at in 0..<count {
        value:=texel_read(source.texels,source.format,at,&transfer)
        if value.a<1 || hdr && (value.r<0 || value.g<0 || value.b<0) {return .RGBA16F if hdr else .BC7}
    }
    return .BC6H if hdr else .BC1
}

// Every level down to 1x1 of each layer of a source, with the rules of its
// kind: color is averaged in linear light, normal maps as vectors that are
// renormalized, and a masked texture keeps the share of texels above its
// cutoff (of each cell of an atlas). A level is reduced from the one above in the format of the source
// and stored (stored_format) from it. Open block cooks use the supplied GPU
// context or create one for this call.
build :: proc(
    source:Source,options:Build_Options,allocator:=context.allocator,
    worker:=jobs.Worker_Ref{},gpu:^Gpu_Context=nil,
) -> (built:Built,error:Error) {
    layers:=max(source.layers,1)
    if source.width<=0 || source.height<=0 || source.layers<0 || source.format>max(Source_Format) || !(options.alpha_coverage>=0 && options.alpha_coverage<=1) || !(options.alpha_fill>=0 && options.alpha_fill<=1) || options.rdo_lambda>RDO_LAMBDA_MAX {return {},.Invalid}
    flags:=asset.Texture_Flags{}
    if source.cube {flags+={.Cube}}
    if !asset.texture_layers_valid(layers,source.width,source.height,flags) || len(source.texels)<source_bytes(source) {return {},.Invalid}
    if source.width>asset.TEXTURE_MAX_SIZE || source.height>asset.TEXTURE_MAX_SIZE {return {},.Too_Large}
    // The whole image is one cell, unless it is an atlas whose cells divide it.
    grid:=options.cells
    if grid=={} {grid={1,1}} else if !atlas_valid(source.width,source.height,grid) {return {},.Invalid}
    transfer:=transfer_make(options.srgb && !source_hdr(source.format))
    level:=source
    level.layers,level.allocator=layers,{}
    level.texels=source.texels[:source_bytes(level)]
    whole:[1]f32
    coverage:=whole[:]
    if options.alpha_coverage>0 && grid.x*grid.y>1 {
        alloc_error:mem.Allocator_Error
        if coverage,alloc_error=make([]f32,grid.x*grid.y,allocator);alloc_error!=nil {return {},.Out_Of_Memory}
    }
    defer if len(coverage)>1 {delete(coverage,allocator)}
    owned:Source
    defer source_destroy(&owned)
    if options.channels!={} {
        if options.channels.from[0]>max(Channel) || options.channels.from[1]>max(Channel) || options.channels.from[2]>max(Channel) || options.channels.from[3]>max(Channel) {return {},.Invalid}
        alloc_error:mem.Allocator_Error
        owned=level
        owned.allocator=allocator
        if owned.texels,alloc_error=make([]u8,len(level.texels),allocator);alloc_error!=nil {
            return {},.Out_Of_Memory
        }
        input:=transfer_make(options.channels.decode_srgb)
        output:=transfer_make(options.channels.decode_srgb && transfer.srgb)
        for at in 0..<owned.width*owned.height*layers {
            value:=channels_apply(options.channels,texel_read(level.texels,level.format,at,&input))
            texel_write(owned.texels,owned.format,at,value,&output)
        }
        level=owned
    }
    // Of the alpha the texture has, which channels may take from another one.
    if options.alpha_coverage>0 {
        for &c,i in coverage {c=alpha_coverage_of(level,options.alpha_coverage,1,atlas_cell(level,grid,i))}
    }
    if options.alpha_fill>0 {
        previous:=owned
        defer source_destroy(&previous)
        if !alpha_fill(&owned,level,options.alpha_fill,grid,allocator) {return {},.Out_Of_Memory}
        level=owned
    }
    if options.green_down {
        alloc_error:mem.Allocator_Error
        previous:=owned
        defer source_destroy(&previous)
        owned=level
        owned.allocator=allocator
        if owned.texels,alloc_error=make([]u8,len(level.texels),allocator);alloc_error!=nil {
            return {},.Out_Of_Memory
        }
        copy(owned.texels,level.texels)
        linear:=transfer_make(false)
        for at in 0..<owned.width*owned.height*layers {
            value:=texel_read(owned.texels,owned.format,at,&linear)
            value.g=1-value.g
            texel_write(owned.texels,owned.format,at,value,&linear)
        }
        level=owned
    }
    next :: proc(level:Source,transfer:^Transfer,options:Build_Options,grid:[2]int,coverage:[]f32,allocator:mem.Allocator) -> (reduced:Source,ok:bool) {
        reduced={width=max(level.width/2,1),height=max(level.height/2,1),layers=level.layers,format=level.format,cube=level.cube,allocator=allocator}
        alloc_error:mem.Allocator_Error
        if reduced.texels,alloc_error=make([]u8,source_bytes(reduced),allocator);alloc_error!=nil {return {},false}
        reduce(level,reduced,transfer,options.normal_map)
        if options.alpha_coverage>0 {
            for wanted,i in coverage {alpha_coverage_keep(reduced,options.alpha_coverage,wanted,atlas_cell(reduced,grid,i))}
        }
        return reduced,true
    }
    built.width,built.height,built.layers=level.width,level.height,layers
    built.format=stored_format(level,options)
    use_gpu:=asset.texture_block_bytes(built.format)>0
    count:=atlas_levels(level.width,level.height,options.cells)
    mips,alloc_error:=make([][]u8,count,allocator)
    if alloc_error!=nil {return {},.Out_Of_Memory}
    committed:=false
    defer if !committed {
        for mip in mips {delete(mip,allocator)}
        delete(mips,allocator)
    }
    levels:[asset.TEXTURE_MAX_MIPS]Source
    defer if use_gpu {
        for &image in levels[1:count] {source_destroy(&image)}
    }
    for i in 0..<count {
        if use_gpu {
            levels[i]=level
        } else {
            encode_zone:=jobs.worker_zone_begin(worker,"texture.encode")
            store_error:Error
            mips[i],store_error=level_store(level,built.format,&transfer,allocator)
            base.profile_end(encode_zone)
            if store_error!=.None {return {},store_error}
        }
        if i+1==count {break}
        mips_zone:=jobs.worker_zone_begin(worker,"texture.mips")
        reduced,ok:=next(level,&transfer,options,grid,coverage,allocator)
        base.profile_end(mips_zone)
        if !ok {return {},.Out_Of_Memory}
        if !use_gpu {
            source_destroy(&owned)
            owned=reduced
        }
        level=reduced
    }
    if use_gpu {
        encode_zone:=jobs.worker_zone_begin(worker,"texture.encode")
        store_error:=gpu_chain(gpu,levels[:count],mips,built.format,options,allocator)
        base.profile_end(encode_zone)
        if store_error!=.None {return {},store_error}
    }
    built.mips,built.allocator=mips,allocator
    committed=true
    built.alpha_coverage=options.alpha_coverage
    built.flags=flags
    if options.srgb {built.flags+={.Srgb}}
    if options.normal_map {built.flags+={.Normal_Map}}
    if options.vectors {built.flags+={.Vectors}}
    return built,.None
}

// Decodes the bytes of an image file (source_decode) and builds its levels.
from_bytes :: proc(
    bytes:[]u8,options:Build_Options,allocator:=context.allocator,
    worker:=jobs.Worker_Ref{},gpu:^Gpu_Context=nil,
) -> (built:Built,error:Error) {
    decode_zone:=jobs.worker_zone_begin(worker,"image.decode")
    source,decode_error:=source_decode(bytes,allocator)
    base.profile_end(decode_zone)
    if decode_error!=.None {return {},decode_error}
    defer source_destroy(&source)
    return build(source,options,allocator,worker,gpu)
}

// A level of a source, every layer, in the format it is stored in: the
// 8-bit format uses transfer, and the wide formats are linear.
@(private)
level_store :: proc(
    level:Source,format:asset.Texture_Format,transfer:^Transfer,allocator:mem.Allocator,
) -> (out:[]u8,error:Error) {
    alloc_error:mem.Allocator_Error
    switch format {
    case .RGBA8: out,alloc_error=level_convert(level,.RGBA8,transfer,transfer,allocator)
    case .RGBA16:
        linear:=transfer_make(false)
        out,alloc_error=level_convert(level,.RGBA16,transfer,&linear,allocator)
    case .RGBA16F: out,alloc_error=level_convert(level,.RGBA16F,transfer,transfer,allocator)
    case .R8,.BC1,.BC5,.BC6H,.BC7:
        return nil,.Invalid
    }
    if alloc_error!=nil {return nil,.Out_Of_Memory}
    return out,.None
}

// One image of a source as RGBA8 rows from the top, to look at: with the
// sRGB curve under srgb, and light above 1 clipped.
source_image_rgba8 :: proc(source:Source,layer:int,srgb:bool,allocator:=context.allocator) -> (pixels:[]u8,error:mem.Allocator_Error) {
    image:=source
    image.layers=1
    size:=source_bytes(image)
    image.texels=source.texels[layer*size:][:size]
    from,to:=transfer_make(srgb && !source_hdr(source.format)),transfer_make(srgb)
    return level_convert(image,.RGBA8,&from,&to,allocator)
}

// The texels of a level in another format, from linear values: to's
// transfer writes them. A level already in that format with the same
// transfer is copied.
@(private)
level_convert :: proc(level:Source,format:Source_Format,from,to:^Transfer,allocator:mem.Allocator) -> (out:[]u8,error:mem.Allocator_Error) {
    target:=level
    target.format=format
    out=make([]u8,source_bytes(target),allocator) or_return
    if level.format==format && (from.srgb==to.srgb || format==.RGBA16F || format==.RGBA32F) {
        copy(out,level.texels[:len(out)])
        return
    }
    for at in 0..<level.width*level.height*max(level.layers,1) {texel_write(out,format,at,texel_read(level.texels,level.format,at,from),to)}
    return
}

@(private="file")
to_byte :: proc "contextless" (value:f32) -> u8 {return u8(clamp(value,0,1)*255+0.5)}

// Source texels a destination texel covers along one axis, with the share of
// each. A level is half the one above, rounded down: an odd size leaves every
// texel covering a little more than two.
@(private="file")
Taps :: struct {
    first,count:int,
    weights:[3]f32,
}

@(private="file")
reduce_taps :: #force_inline proc(source,target,index:int) -> (taps:Taps) {
    if source==2*target {return {2*index,2,{0.5,0.5,0}}}
    scale:=f32(source)/f32(target)
    start:=f32(index)*scale
    end:=start+scale
    taps.first=int(start)
    last:=min(int(math.ceil(end))-1,source-1)
    taps.count=min(last-taps.first+1,len(taps.weights))
    for i in 0..<taps.count {
        lo:=max(f32(taps.first+i),start)
        hi:=min(f32(taps.first+i+1),end)
        taps.weights[i]=max(hi-lo,0)/scale
    }
    return
}

// The next level of each layer of src into dst, of the same format and layers.
// Halving both sides, each texel is the mean of four, in the order of the taps.
@(private="file")
reduce :: proc(src,dst:Source,transfer:^Transfer,normal_map:bool) {
    sw,sh,dw,dh:=src.width,src.height,dst.width,dst.height
    half:=sw==2*dw && sh==2*dh
    for layer in 0..<max(src.layers,1) {
        from,to:=layer*sw*sh,layer*dw*dh
        for y in 0..<dh {
            rows:=reduce_taps(sh,dh,y)
            for x in 0..<dw {
                sum:[4]f32
                if half {
                    at:=from+2*y*sw+2*x
                    sum+=texel_read(src.texels,src.format,at,transfer)*0.25
                    sum+=texel_read(src.texels,src.format,at+1,transfer)*0.25
                    sum+=texel_read(src.texels,src.format,at+sw,transfer)*0.25
                    sum+=texel_read(src.texels,src.format,at+sw+1,transfer)*0.25
                } else {
                    columns:=reduce_taps(sw,dw,x)
                    for j in 0..<rows.count {
                        for i in 0..<columns.count {
                            sum+=texel_read(src.texels,src.format,from+(rows.first+j)*sw+columns.first+i,transfer)*(rows.weights[j]*columns.weights[i])
                        }
                    }
                }
                if normal_map {
                    n:=[3]f32{sum.r,sum.g,sum.b}*2-1
                    length:=math.sqrt(n.x*n.x+n.y*n.y+n.z*n.z)
                    n=n/length if length>1e-6 else [3]f32{0,0,1}
                    sum.r,sum.g,sum.b=n.x*0.5+0.5,n.y*0.5+0.5,n.z*0.5+0.5
                }
                texel_write(dst.texels,dst.format,to+y*dw+x,sum,transfer)
            }
        }
    }
}

// Into owned, a copy of level whose texels below cutoff in alpha have the
// color of the nearest of their cell of grid that are not (Build_Options.alpha_fill).
// False without memory.
@(private="file")
alpha_fill :: proc(owned:^Source,level:Source,cutoff:f32,grid:[2]int,allocator:mem.Allocator) -> bool {
    owned^=level
    owned.allocator=allocator
    alloc_error:mem.Allocator_Error
    if owned.texels,alloc_error=make([]u8,len(level.texels),allocator);alloc_error!=nil {
        owned^={}
        return false
    }
    copy(owned.texels,level.texels)
    sizes:=SOURCE_TEXEL_BYTES
    texel:=sizes[level.format]
    color:=texel*3/4
    size:=atlas_cell(level,grid,0).zw
    covered,no_covered:=make([]bool,size.x*size.y,context.temp_allocator)
    nearest,no_nearest:=make([]u32,size.x*size.y,context.temp_allocator)
    if no_covered!=nil || no_nearest!=nil {return false}
    linear:=transfer_make(false)
    for layer in 0..<max(level.layers,1) {
        for i in 0..<grid.x*grid.y {
            cell:=atlas_cell(level,grid,i)
            first:=(layer*level.height+cell.y)*level.width+cell.x
            for &cover,at in covered {cover=texel_read(level.texels,level.format,first+at/size.x*level.width+at%size.x,&linear).a>=cutoff}
            if !geom.grid_nearest(covered,size.x,size.y,0,nearest) {return false}
            for from,at in nearest {
                if covered[at] || from==max(u32) {continue}
                to:=first+at/size.x*level.width+at%size.x
                source:=first+int(from)/size.x*level.width+int(from)%size.x
                copy(owned.texels[to*texel:][:color],level.texels[source*texel:][:color])
            }
        }
    }
    return true
}

// Share of the texels of a rect of every layer (all of each without one)
// whose alpha, scaled, reaches the cutoff.
alpha_coverage_of :: proc(level:Source,cutoff,scale:f32,rect:=Texel_Rect{}) -> f32 {
    r:=rect if rect.z>0 else {0,0,level.width,level.height}
    covered,count:=0,0
    linear:=transfer_make(false)
    for layer in 0..<max(level.layers,1) {
        for y in r.y..<r.y+r.w {
            row:=(layer*level.height+y)*level.width
            for at in row+r.x..<row+r.x+r.z {
                count+=1
                if level.format==.RGBA8 {
                    // As alpha_coverage_keep stores it.
                    if f32(u8(min(f32(level.texels[at*4+3])*scale+0.5,255)))>=cutoff*255 {covered+=1}
                } else if texel_read(level.texels,level.format,at,&linear).a*scale>=cutoff {covered+=1}
            }
        }
    }
    return f32(covered)/f32(max(count,1))
}

// Averaging thins a cutout: fewer texels of each smaller level pass the test,
// and foliage or a fence fades away with distance. Scaling the alpha of the
// level brings its coverage back to the one of the image.
@(private="file")
alpha_coverage_keep :: proc(level:Source,cutoff,wanted:f32,rect:Texel_Rect) {
    lo,hi:=f32(0),f32(8)
    for _ in 0..<12 {
        scale:=(lo+hi)*0.5
        if alpha_coverage_of(level,cutoff,scale,rect)<wanted {lo=scale} else {hi=scale}
    }
    // The least scale found to reach it: one between may fall short by a texel.
    scale:=hi
    linear:=transfer_make(false)
    for layer in 0..<max(level.layers,1) {
        for y in rect.y..<rect.y+rect.w {
            row:=(layer*level.height+y)*level.width
            for at in row+rect.x..<row+rect.x+rect.z {
                if level.format==.RGBA8 {
                    level.texels[at*4+3]=u8(min(f32(level.texels[at*4+3])*scale+0.5,255))
                    continue
                }
                value:=texel_read(level.texels,level.format,at,&linear)
                value.a=min(value.a*scale,1)
                texel_write(level.texels,level.format,at,value,&linear)
            }
        }
    }
}

// The texture of an asset that stores RGBA8, in the blocks of its use
// (stored_format): each of its levels and layers compressed as it is, so the
// chain is the one the asset has. Only RGBA8 textures can be encoded here. Without
// RDO it encodes with the least error, for a game that compresses nothing.
blocks_of :: proc(
    view:asset.Texture_View,allocator:=context.allocator,worker:=jobs.Worker_Ref{},
    rdo:=true,gpu:^Gpu_Context=nil,
) -> (built:Built,error:Error) {
    info:=view.info
    if info==nil || info.format!=.RGBA8 || len(view.mips)==0 ||
        len(view.mips)>asset.TEXTURE_MAX_MIPS {return {},.Invalid}
    layers:=int(info.layers)
    levels:[asset.TEXTURE_MAX_MIPS]Source
    for mip,i in view.mips {
        w,h:=int(mip.width),int(mip.height)
        texels:=asset.texture_mip(view,i)
        if w<=0 || h<=0 || w>asset.TEXTURE_MAX_SIZE || h>asset.TEXTURE_MAX_SIZE ||
            layers<1 || layers>asset.TEXTURE_MAX_LAYERS || len(texels)!=w*h*layers*4 {
            return {},.Invalid
        }
        levels[i]={texels=texels,width=w,height=h,layers=layers,format=.RGBA8,
            cube=.Cube in info.flags}
    }
    options:=Build_Options{srgb=.Srgb in info.flags,normal_map=.Normal_Map in info.flags,vectors=.Vectors in info.flags,
        alpha_coverage=info.alpha_coverage,rdo_lambda=0 if rdo else -1}
    format:=stored_format(levels[0],options)
    built={width=int(info.width),height=int(info.height),layers=layers,format=format,flags=info.flags,alpha_coverage=info.alpha_coverage,allocator=allocator}
    alloc_error:mem.Allocator_Error
    if built.mips,alloc_error=make([][]u8,len(view.mips),allocator);alloc_error!=nil {
        return {},.Out_Of_Memory
    }
    encode_zone:=jobs.worker_zone_begin(worker,"texture.encode")
    error=gpu_chain(gpu,levels[:len(view.mips)],built.mips,format,options,allocator)
    base.profile_end(encode_zone)
    if error!=.None {
        built_destroy(&built)
        return {},error
    }
    return built,.None
}

// A texel of an image as Channels make it.
channels_apply :: proc "contextless" (c:Channels,value:[4]f32) -> (out:[4]f32) {
    for i in 0..<4 {
        switch c.from[i] {
        case .Same: out[i]=value[i]
        case .R: out[i]=value[0]
        case .G: out[i]=value[1]
        case .B: out[i]=value[2]
        case .A: out[i]=value[3]
        case .Zero: out[i]=0
        case .One: out[i]=1
        }
        if i in c.invert {out[i]=1-out[i]}
    }
    return
}
