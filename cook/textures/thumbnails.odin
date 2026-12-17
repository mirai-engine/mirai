package textures

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "mirai:asset"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/serial"
import stbi "vendor:stb/image"

THUMBNAIL_SIZE :: 64   // pixels of a small cell
THUMBNAIL_LARGE :: 256 // of a large one
THUMBNAIL_CAPTURED :: u64(0x63617074757265) // the key of a stored view of a scene

THUMBNAIL_FILE_MAGIC :: u32('M')|u32('T')<<8|u32('H')<<16|u32('B')<<24
THUMBNAIL_FILE_VERSION :: 3
THUMBNAIL_FILE_HEADER :: 24 // magic, version, key, side and the bytes of the stream of the image after it

// A stored preview as its file holds it, and the coders of its image.
Thumbnail_File :: struct {
    bytes:[dynamic]u8,
    decoder:asset.Stream_Decoder,
    encoder:asset.Stream_Encoder,
}

thumbnail_file_destroy :: proc(file:^Thumbnail_File) {
    delete(file.bytes)
    asset.stream_decoder_destroy(&file.decoder)
    asset.stream_encoder_destroy(&file.encoder)
    file^={}
}

// The thumbs folder of the project at root; "" without a root.
thumbnail_folder_of :: proc(root:string) -> string {
    if root=="" {return ""}
    return project.path(project.folder_path(root,.Generated,context.temp_allocator),project.THUMBNAIL_FOLDER,allocator=context.temp_allocator)
}

thumbnail_file :: proc(folder:string,id:base.Asset_Id,side:int) -> string {
    buffer:[base.ASSET_ID_TEXT]u8
    return fmt.tprintf("%s/%s-%d.thumb",folder,base.asset_id_format(id,buffer[:]),side)
}

// The stored preview of an asset under key, into image: false when its file
// is not there, has another key or cannot be read.
thumbnail_load :: proc(folder:string,id:base.Asset_Id,side:int,key:u64,file:^Thumbnail_File,image:^[dynamic]u8) -> bool {
    if side!=THUMBNAIL_SIZE && side!=THUMBNAIL_LARGE {return false}
    pixels:=side*side*4
    if resize(&file.bytes,THUMBNAIL_FILE_HEADER+asset.pack_bound(pixels))!=nil {return false}
    head,size,error:=serial.file_read_head(thumbnail_file(folder,id,side),file.bytes[:])
    if error!=.None || size!=i64(len(head)) {return false}
    return thumbnail_decode(head,side,key,file,image)
}

// The image of the bytes of a preview of side under key; false when they hold another.
thumbnail_decode :: proc(head:[]u8,side:int,key:u64,file:^Thumbnail_File,image:^[dynamic]u8) -> bool {
    if side!=THUMBNAIL_SIZE && side!=THUMBNAIL_LARGE {return false}
    pixels:=side*side*4
    if len(head)<THUMBNAIL_FILE_HEADER {return false}
    r:=serial.reader_init(head)
    if serial.read_u32(&r)!=THUMBNAIL_FILE_MAGIC || serial.read_u32(&r)!=THUMBNAIL_FILE_VERSION || serial.read_u64(&r)!=key || serial.read_u32(&r)!=u32(side) {return false}
    packed:=int(serial.read_u32(&r))
    if r.failed || packed!=len(head)-THUMBNAIL_FILE_HEADER {return false}
    if file.decoder.allocator.procedure==nil {
        if asset.stream_decoder_init(&file.decoder)!=.None {return false}
    }
    if resize(image,pixels)!=nil {return false}
    return asset.unpack(&file.decoder,head[THUMBNAIL_FILE_HEADER:],image[:])==.None
}

// Keeps the preview of an asset under key; false when it cannot be written.
thumbnail_save :: proc(folder:string,id:base.Asset_Id,side:int,key:u64,image:[]u8,file:^Thumbnail_File) -> bool {
    bytes:=thumbnail_encode(side,key,image,file)
    if bytes==nil {return false}
    if !os.is_dir(folder) && os.make_directory_all(folder)!=nil {return false}
    return serial.file_write_atomic(thumbnail_file(folder,id,side),bytes)==.None
}

// The bytes of a preview of side under key, in file.bytes; nil when it cannot be packed.
thumbnail_encode :: proc(side:int,key:u64,image:[]u8,file:^Thumbnail_File) -> []u8 {
    if side!=THUMBNAIL_SIZE && side!=THUMBNAIL_LARGE || len(image)!=side*side*4 {return nil}
    if file.encoder.allocator.procedure==nil {
        if asset.stream_encoder_init(&file.encoder)!=.None {return nil}
    }
    if resize(&file.bytes,THUMBNAIL_FILE_HEADER+asset.pack_bound(len(image)))!=nil {return nil}
    packed,error:=asset.pack(&file.encoder,.Fast,.Compressed,image,file.bytes[THUMBNAIL_FILE_HEADER:])
    if error!=.None {return nil}
    w:serial.Writer
    serial.writer_init(&w,allocator=context.temp_allocator)
    serial.write_u32(&w,THUMBNAIL_FILE_MAGIC)
    serial.write_u32(&w,THUMBNAIL_FILE_VERSION)
    serial.write_u64(&w,key)
    serial.write_u32(&w,u32(side))
    serial.write_u32(&w,u32(packed))
    copy(file.bytes[:THUMBNAIL_FILE_HEADER],serial.writer_bytes(&w))
    return file.bytes[:THUMBNAIL_FILE_HEADER+packed]
}

// The image of side pixels the tile of the project at folder shows, into
// image: the PNG its manifest names as its thumbnail, else the view an editor
// of it kept of its start scene in its thumbs folder, else the PNG its
// manifest names as its window/desktop icon. False for none.
project_thumbnail :: proc(folder:string,m:^project.Manifest,side:int,file:^Thumbnail_File,image:^[dynamic]u8) -> bool {
    if thumbnail:=base.text_get(m.thumbnail[:]);thumbnail!="" {
        if thumbnail_image_read(folder,thumbnail,side,image) {return true}
    }
    if thumbnail_scene_read(folder,base.text_get(m.start_scene[:]),side,file,image) {return true}
    if icon:=base.text_get(m.icon[:]);icon!="" {
        if thumbnail_image_read(folder,icon,side,image) {return true}
    }
    return false
}

@(private="file")
thumbnail_image_read :: proc(folder,rel:string,side:int,image:^[dynamic]u8) -> bool {
    bytes,read_error:=os.read_entire_file(project.path(folder,rel,allocator=context.temp_allocator),context.temp_allocator)
    if read_error!=nil {return false}
    picture,error:=image_decode(bytes,context.temp_allocator)
    if error!=.None || picture.width<=0 || picture.height<=0 {return false}
    return image_cover(picture,side,image)
}

@(private="file")
thumbnail_scene_read :: proc(folder,scene:string,side:int,file:^Thumbnail_File,image:^[dynamic]u8) -> bool {
    if scene=="" {return false}
    path:=project.path(project.folder_path(folder,.Assets,context.temp_allocator),scene,
                       allocator=context.temp_allocator)
    header,header_error:=asset.header_load(path)
    if header_error!=.None || header.kind!=asset.KIND_SCENE {return false}
    return thumbnail_scene(thumbnail_folder_of(folder),header.id,side,file,image)
}

// Captures are opaque. Use either valid resolution if a write was interrupted.
thumbnail_scene :: proc(folder:string,id:base.Asset_Id,side:int,file:^Thumbnail_File,
                        image:^[dynamic]u8) -> bool {
    if folder=="" || side<=0 || side>THUMBNAIL_LARGE {return false}
    first:=side==THUMBNAIL_SIZE?THUMBNAIL_SIZE:THUMBNAIL_LARGE
    for source in ([2]int{first,THUMBNAIL_SIZE+THUMBNAIL_LARGE-first}) {
        if !thumbnail_load(folder,id,source,THUMBNAIL_CAPTURED,file,image) {continue}
        if source==side {return true}
        src,err:=make([]u8,len(image^),context.temp_allocator)
        if err!=nil {return false}
        copy(src,image[:])
        return image_cover({pixels=src,width=source,height=source},side,image)
    }
    return false
}

// The middle square of a picture, averaged to side pixels with its alpha
// premultiplied; false when image cannot hold them.
image_cover :: proc(picture:Image,side:int,image:^[dynamic]u8) -> bool {
    if side<=0 || side>THUMBNAIL_LARGE || picture.width<=0 || picture.height<=0 ||
       picture.width>MAX_SOURCE_SIDE || picture.height>MAX_SOURCE_SIDE ||
       len(picture.pixels)!=picture.width*picture.height*4 {return false}
    if resize(image,side*side*4)!=nil {return false}
    square:=min(picture.width,picture.height)
    left,top:=(picture.width-square)/2,(picture.height-square)/2
    span :: proc(at,side,square:int) -> (first,last:int) {return at*square/side,max((at+1)*square/side,at*square/side+1)}
    for y in 0..<side {
        y0,y1:=span(y,side,square)
        for x in 0..<side {
            x0,x1:=span(x,side,square)
            sum:[4]u64
            for py in top+y0..<top+y1 {
                for px in left+x0..<left+x1 {
                    pixel:=picture.pixels[(py*picture.width+px)*4:][:4]
                    alpha:=u64(pixel[3])
                    for channel in 0..<3 {sum[channel]+=u64(pixel[channel])*alpha/255}
                    sum[3]+=alpha
                }
            }
            count:=u64((y1-y0)*(x1-x0))
            for channel in 0..<4 {image[(y*side+x)*4+channel]=u8(sum[channel]/count)}
        }
    }
    return true
}

// Converts a premultiplied square in place and writes its straight-alpha PNG to out.
thumbnail_png :: proc(image:[]u8,side:int,out:^[dynamic]u8) -> bool {
    if side<=0 || side>THUMBNAIL_LARGE || len(image)!=side*side*4 {return false}
    // PNG holds straight alpha; the preview is premultiplied.
    for i:=0;i+3<len(image);i+=4 {
        a:=int(image[i+3])
        if a==0 || a==255 {continue}
        for c in 0..<3 {image[i+c]=u8(min(255,(int(image[i+c])*255+a/2)/a))}
    }
    Png_Out :: struct {out:^[dynamic]u8,failed:bool}
    sink:=Png_Out{out=out}
    write :: proc "c" (user:rawptr,data:rawptr,size:c.int) {
        context=runtime.default_context()
        o:=(^Png_Out)(user)
        if _,e:=append(o.out,..([^]u8)(data)[:size]);e!=nil {o.failed=true}
    }
    clear(out)
    ok:=stbi.write_png_to_func(write,&sink,c.int(side),c.int(side),4,raw_data(image),c.ptrdiff_t(side*4))!=0
    return ok && !sink.failed
}
