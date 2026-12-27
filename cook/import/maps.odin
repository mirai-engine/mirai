package importer

import "core:fmt"
import "core:math"
import "core:mem"
import "mirai:asset"
import "mirai:cook/textures"
import "mirai:std/jobs"
import "mirai:std/serial"

// The maps a source gives in another packing than Material_Maps, for every
// format: a value in a channel of its own, a gloss for a roughness, heights
// for a normal map. An image that only moves channels is built from its file
// (Imported_Image.channels); only what joins two images is made here.

// An image a source names: its bytes, where the source holds them (key tells
// it apart from its others), else its path.
Map_Source :: struct {
    path:string,
    bytes:[]u8,
    key,name:string,
}

// A value of a material read from one channel of an image.
Scalar_Map :: struct {
    source:Map_Source,
    channel:textures.Channel,
    invert:bool, // the value is one minus the channel
    mapping:asset.Material_Map,
}

// The row of the image of a source, -1 for one that names none.
map_image :: proc(r:^Reader,source:Map_Source,srgb,normal_map:bool,channels:=textures.Channels{}) -> int {
    if len(source.bytes)>0 {return image_embedded(r,source.key,source.name,source.bytes,srgb,normal_map,channels)}
    if source.path=="" {return -1}
    return image_file(r,source.path,srgb,normal_map,channels)
}

map_same :: proc(a,b:Map_Source) -> bool {
    if len(a.bytes)>0 || len(b.bytes)>0 {return len(a.bytes)>0 && len(b.bytes)>0 && a.key==b.key}
    return a.path!="" && a.path==b.path
}

@(private="file")
map_bytes :: proc(r:^Reader,source:Map_Source) -> (bytes:[]u8,ok:bool) {
    if len(source.bytes)>0 {return source.bytes,true}
    if source.path=="" || unsafe_path(source.path) {return}
    data,error:=serial.file_read(source.path,context.temp_allocator,limit=MAX_SOURCE_BYTES)
    return data,error==.None && len(data)>0
}

@(private="file")
map_decode :: proc(r:^Reader,source:Map_Source) -> (decoded:textures.Source,ok:bool) {
    bytes:=map_bytes(r,source) or_return
    error:textures.Error
    decoded,error=textures.source_decode(bytes,context.temp_allocator)
    return decoded,error==.None
}

// What is made of a file has its texels alone: the file is one the source is read from.
@(private="file")
map_file_read :: proc(r:^Reader,source:Map_Source) {
    if len(source.bytes)==0 {append(&r.files,normalize_path(r,source.path))}
}

@(private="file")
texel_near :: proc(source:textures.Source,x,y,width,height:int,transfer:^textures.Transfer) -> [4]f32 {
    sx,sy:=min(x*source.width/width,source.width-1),min(y*source.height/height,source.height-1)
    return textures.texel_read(source.texels,source.format,sy*source.width+sx,transfer)
}

// A map in channel `slot` of a texture from one channel of its image; the others are 1.
scalar_channels :: proc "contextless" (slot:int,m:Scalar_Map) -> (channels:textures.Channels) {
    channels.from={.One,.One,.One,.One}
    channels.from[slot]=m.channel
    if m.invert {channels.invert+={slot}}
    return
}

// The map of a value the engine reads from channel `slot` of a texture.
scalar_map :: proc(r:^Reader,info:^asset.Material_Info,images:^[asset.Material_Map_Kind]int,kind:asset.Material_Map_Kind,slot:int,m:Scalar_Map) -> bool {
    channels:=scalar_channels(slot,m) if m.invert || int(m.channel)!=int(textures.Channel.R)+slot else textures.Channels{}
    row:=map_image(r,m.source,false,false,channels)
    if row<0 {return false}
    images[kind]=row
    material_map(info,kind)^=m.mapping
    return true
}

// The roughness and the metalness of a material, either or both, in the green
// and the blue of one texture as the engine reads them. False, with a warning,
// when they cannot be in one: their values stay.
metal_rough_maps :: proc(r:^Reader,info:^asset.Material_Info,images:^[asset.Material_Map_Kind]int,name,key:string,rough,metal:Maybe(Scalar_Map)) -> bool {
    a,roughened:=rough.?
    b,metalled:=metal.?
    if !roughened && !metalled {return false}
    if roughened && metalled && a.mapping!=b.mapping {
        warn(r,"material %s: its roughness and metalness textures differ in UV set or transform; their values are imported",name)
        return false
    }
    row:=-1
    if !roughened || !metalled || map_same(a.source,b.source) {
        channels:=textures.Channels{from={.One,.One,.One,.One}}
        if roughened {channels.from[1]=a.channel}
        if metalled {channels.from[2]=b.channel}
        if roughened && a.invert {channels.invert+={1}}
        if metalled && b.invert {channels.invert+={2}}
        // The packing of the engine, where a channel without a map multiplies nothing, is the image itself.
        if channels.invert=={} && (roughened ? a.channel==.G : info.roughness==0) && (metalled ? b.channel==.B : info.metallic==0) {channels={}}
        row=map_image(r,a.source if roughened else b.source,false,false,channels)
    } else {
        first,first_read:=map_decode(r,a.source)
        second,second_read:=map_decode(r,b.source)
        if !first_read || !second_read {
            warn(r,"material %s: its roughness or metalness texture cannot be read; their values are imported",name)
            return false
        }
        map_file_read(r,a.source);map_file_read(r,b.source)
        width,height:=max(first.width,second.width),max(first.height,second.height)
        pixels:=make([]u8,width*height*4,context.temp_allocator)
        linear:=textures.transfer_make(false)
        from,to:=scalar_channels(1,a),scalar_channels(2,b)
        for y in 0..<height {
            for x in 0..<width {
                value:=[4]f32{1,1,1,1}
                value[1]=textures.channels_apply(from,texel_near(first,x,y,width,height,&linear))[1]
                value[2]=textures.channels_apply(to,texel_near(second,x,y,width,height,&linear))[2]
                textures.texel_write(pixels,.RGBA8,y*width+x,value,&linear)
            }
        }
        row=image_pixels(r,key,fmt.tprintf("%s metallic roughness",name),textures.rgba8(pixels,width,height),false,false)
    }
    if row<0 {return false}
    images[.Metallic_Roughness]=row
    material_map(info,.Metallic_Roughness)^=a.mapping if roughened else b.mapping
    return true
}

// The channel an image that only says "opacity" has it in: its alpha where it
// has one, else its red (a gray image).
opacity_channel :: proc(r:^Reader,source:Map_Source) -> textures.Channel {
    decoded,read:=map_decode(r,source)
    if !read {return .R}
    linear:=textures.transfer_make(false)
    for at in 0..<decoded.width*decoded.height {
        if textures.texel_read(decoded.texels,decoded.format,at,&linear).a<1 {return .A}
    }
    return .R
}

// The opacity of a material in an image apart from its base color: its mask
// map, placed as the source places it. A material that blends has it in its
// base color once read (model_alphas), the one alpha the renderer blends by.
opacity_map :: proc(r:^Reader,info:^asset.Material_Info,images:^[asset.Material_Map_Kind]int,m:Scalar_Map) -> bool {
    row:=map_image(r,m.source,false,false,scalar_channels(3,m))
    if row<0 {return false}
    images[.Mask]=row
    info.maps.mask=m.mapping
    return true
}

// How deep a height of 1 is over the side of its image: neither OBJ nor FBX
// says it, and their strength multiplies this one.
BUMP_DEPTH :: f32(1.0/64)
@(private="file")
GRAY_TOLERANCE :: f32(8.0/255) // between channels: what JPEG leaves of a gray image
@(private="file")
GRAY_COLORED :: 100            // one texel of this many may be out of it

// The image of a bump statement as a normal map: the slope of its heights when
// it is gray, else the image itself, which exporters write there as well.
bump_map :: proc(r:^Reader,source:Map_Source) -> int {
    decoded,read:=map_decode(r,source)
    if !read || !image_gray(decoded) {return map_image(r,source,false,true)}
    bytes:=map_bytes(r,source) or_else nil
    map_file_read(r,source)
    if len(source.bytes)>0 {return image_made(r,fmt.tprintf("%s#bump",source.key),source.name,bytes,bump_normals,false,true)}
    path:=normalize_path(r,source.path)
    return image_made(r,fmt.tprintf("%s#bump",path),source.name,bytes,bump_normals,false,true)
}

@(private="file")
image_gray :: proc(source:textures.Source) -> bool {
    linear:=textures.transfer_make(false)
    count:=source.width*source.height
    colored:=0
    for at in 0..<count {
        v:=textures.texel_read(source.texels,source.format,at,&linear)
        if max(v.r,v.g,v.b)-min(v.r,v.g,v.b)<=GRAY_TOLERANCE {continue}
        colored+=1
        if colored*GRAY_COLORED>count {return false}
    }
    return true
}

// Image_Make of heights from 0 to 1: their normal map, +Y up the image, whose
// edges continue at the opposite ones as the sampler repeats it.
@(private="file")
bump_normals :: proc(data:[]u8,allocator:mem.Allocator,worker:jobs.Worker_Ref) -> (made:textures.Source,ok:bool) {
    heights,error:=textures.source_decode(data,context.temp_allocator)
    if error!=.None {return}
    w,h:=heights.width,heights.height
    pixels,no_room:=make([]u8,w*h*4,allocator)
    if no_room!=nil {return}
    linear:=textures.transfer_make(false)
    height :: proc(s:textures.Source,x,y:int,linear:^textures.Transfer) -> f32 {
        return textures.texel_read(s.texels,s.format,(y+s.height)%s.height*s.width+(x+s.width)%s.width,linear).r
    }
    depth:=f32(max(w,h))*BUMP_DEPTH
    for y in 0..<h {
        for x in 0..<w {
            right:=(height(heights,x+1,y,&linear)-height(heights,x-1,y,&linear))*0.5*depth
            up:=(height(heights,x,y-1,&linear)-height(heights,x,y+1,&linear))*0.5*depth
            scale:=0.5/math.sqrt(right*right+up*up+1)
            textures.texel_write(pixels,.RGBA8,y*w+x,{0.5-right*scale,0.5-up*scale,0.5+scale,1},&linear)
        }
    }
    made=textures.rgba8(pixels,w,h)
    made.allocator=allocator
    return made,true
}
