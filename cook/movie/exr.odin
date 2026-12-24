package movie

import "base:runtime"
import "core:compress"
import "core:compress/deflate"
import "core:math"
import "core:os"

// The lines of a block of the ZIP compression of OpenEXR.
@(private)
EXR_BLOCK_LINES :: 16
EXR_MAGIC :: "\x76\x2f\x31\x01"
@(private)
EXR_HALF_MAX :: f32(65504)

// An OpenEXR scanline image of half channels (B, G and R, as the format orders
// them, after A with alpha), ZIP compressed, in the primaries of Rec.709 that
// OpenEXR takes when it names none. A value beyond what a half holds is kept at
// the largest one; one that is not a number, at zero.
exr_write :: proc(path:string,pixels:[]f32,width,height:int,alpha:=false) -> Error {
    bytes,error:=exr_encode(pixels,width,height,alpha)
    defer delete(bytes)
    if error!=.None {return error}
    if os.write_entire_file(path,bytes[:])!=nil {return .Write_Failed}
    return .None
}

exr_encode :: proc(pixels:[]f32,width,height:int,alpha:=false,allocator:=context.allocator) -> (out:[dynamic]u8,error:Error) {
    out=make([dynamic]u8,allocator)
    if width<=0 || height<=0 || len(pixels)!=width*height*4 {return out,.Invalid}
    append(&out,0x76,0x2f,0x31,0x01, 2,0,0,0)
    attribute :: proc(out:^[dynamic]u8,name,type:string,size:int) {
        append(out,..transmute([]u8)name);append(out,0)
        append(out,..transmute([]u8)type);append(out,0)
        put_u32_le(out,u32(size))
    }
    order:=[4]int{3,2,1,0} // the channels of a texel as the file keeps them, by name
    channels:=order[:] if alpha else order[1:]
    names:=[4]u8{'R','G','B','A'}
    attribute(&out,"channels","chlist",len(channels)*18+1)
    for channel in channels {
        append(&out,names[channel],0)
        put_u32_le(&out,1) // HALF
        append(&out,0,0,0,0)
        put_u32_le(&out,1);put_u32_le(&out,1)
    }
    append(&out,0)
    attribute(&out,"compression","compression",1);append(&out,3) // ZIP, blocks of 16 lines
    for name in ([2]string{"dataWindow","displayWindow"}) {
        attribute(&out,name,"box2i",16)
        put_u32_le(&out,0);put_u32_le(&out,0);put_u32_le(&out,u32(width-1));put_u32_le(&out,u32(height-1))
    }
    attribute(&out,"lineOrder","lineOrder",1);append(&out,0)
    attribute(&out,"pixelAspectRatio","float",4);put_u32_le(&out,transmute(u32)f32(1))
    attribute(&out,"screenWindowCenter","v2f",8);put_u32_le(&out,0);put_u32_le(&out,0)
    attribute(&out,"screenWindowWidth","float",4);put_u32_le(&out,transmute(u32)f32(1))
    append(&out,0)
    blocks:=(height+EXR_BLOCK_LINES-1)/EXR_BLOCK_LINES
    table:=len(out)
    if resize(&out,len(out)+blocks*8)!=nil {return out,.Out_Of_Memory}
    raw,raw_error:=make([]u8,EXR_BLOCK_LINES*width*len(channels)*2,allocator)
    defer delete(raw,allocator)
    packed,packed_error:=make([]u8,len(raw),allocator)
    defer delete(packed,allocator)
    if raw_error!=nil || packed_error!=nil {return out,.Out_Of_Memory}
    zipped:=make([dynamic]u8,allocator)
    defer delete(zipped)
    for block in 0..<blocks {
        y0:=block*EXR_BLOCK_LINES
        lines:=min(EXR_BLOCK_LINES,height-y0)
        n:=lines*width*len(channels)*2
        at:=0
        for y in y0..<y0+lines {
            row:=pixels[y*width*4:][:width*4]
            for channel in channels {
                for x in 0..<width {
                    half:=transmute(u16)exr_half(row[x*4+channel])
                    raw[at],raw[at+1]=u8(half),u8(half>>8)
                    at+=2
                }
            }
        }
        // The predictor of ZIP over the bytes split in halves.
        half_of:=(n+1)/2
        for i in 0..<n {
            if i%2==0 {packed[i/2]=raw[i]} else {packed[half_of+i/2]=raw[i]}
        }
        previous:=int(packed[0])
        for i in 1..<n {
            value:=int(packed[i])
            packed[i]=u8(value-previous+128+256)
            previous=value
        }
        clear(&zipped)
        if !deflate_append(&zipped,packed[:n]) {return out,.Out_Of_Memory}
        offset:=u64(len(out))
        for i in 0..<8 {out[table+block*8+i]=u8(offset>>(u64(i)*8))}
        put_u32_le(&out,u32(y0))
        // Stored as is when compressing does not make it smaller.
        if len(zipped)<n {
            put_u32_le(&out,u32(len(zipped)))
            append(&out,..zipped[:])
        } else {
            put_u32_le(&out,u32(n))
            append(&out,..raw[:n])
        }
    }
    return out,.None
}

@(private)
exr_half :: proc "contextless" (v:f32) -> f16 {
    if math.is_nan(v) {return 0}
    return f16(clamp(v,-EXR_HALF_MAX,EXR_HALF_MAX))
}

// What exr_decode takes, as its errors say it.
EXR_READS :: "it reads scanline images of half or float R, G, B and optional A channels, uncompressed or ZIP compressed"

// The largest image exr_decode takes: a side, and pixels in all.
EXR_MAX_SIDE :: 16384
EXR_MAX_PIXELS :: 8192*8192

// Whether a file starts as an OpenEXR does.
exr_is :: proc "contextless" (bytes:[]u8) -> bool {return len(bytes)>=4 && string(bytes[:4])==EXR_MAGIC}

exr_read :: proc(path:string,allocator:=context.allocator) -> (pixels:[]f32,width,height:int,error:Error) {
    bytes,read_error:=os.read_entire_file(path,allocator)
    if read_error!=nil {return nil,0,0,.Unreadable}
    defer delete(bytes,allocator)
    return exr_decode(bytes,allocator)
}

// An OpenEXR scanline image of half or float channels, uncompressed or ZIP
// compressed (one line or 16 a block), as RGBA 32-bit float rows from the
// top: R, G, B and A from the channels of those names, alpha 1 without one. A
// value that is not finite stays as it is.
exr_decode :: proc(bytes:[]u8,allocator:=context.allocator) -> (pixels:[]f32,width,height:int,error:Error) {
    Reader :: struct {bytes:[]u8,at:int,failed:bool}
    take :: proc(r:^Reader,n:int) -> []u8 {
        if n<0 || r.at+n>len(r.bytes) {r.failed=true;return nil}
        part:=r.bytes[r.at:][:n]
        r.at+=n
        return part
    }
    u32_of :: proc(r:^Reader) -> u32 {
        b:=take(r,4)
        if b==nil {return 0}
        return u32(b[0])|u32(b[1])<<8|u32(b[2])<<16|u32(b[3])<<24
    }
    text :: proc(r:^Reader) -> string {
        for i in r.at..<min(len(r.bytes),r.at+256) {
            if r.bytes[i]==0 {
                s:=string(r.bytes[r.at:i])
                r.at=i+1
                return s
            }
        }
        r.failed=true
        return ""
    }
    Channel :: struct {name:string,type:u32,offset:int}
    r:=Reader{bytes=bytes}
    if !exr_is(take(&r,4)) {return nil,0,0,.Malformed}
    version:=u32_of(&r)
    if r.failed || version&0xff!=2 {return nil,0,0,.Malformed}
    if version&(0x200|0x800|0x1000)!=0 {return nil,0,0,.Unsupported} // tiled, deep or multipart
    channels:[16]Channel
    count:=0
    compression:=-1
    window:[4]i32
    has_window:=false
    for {
        name:=text(&r)
        if r.failed {return nil,0,0,.Malformed}
        if name=="" {break}
        type:=text(&r)
        size:=int(u32_of(&r))
        value:=take(&r,size)
        if r.failed {return nil,0,0,.Malformed}
        v:=Reader{bytes=value}
        switch {
        case name=="channels" && type=="chlist":
            for {
                channel:=text(&v)
                if v.failed {return nil,0,0,.Malformed}
                if channel=="" {break}
                pixel_type:=u32_of(&v)
                _=take(&v,4)
                x_sampling,y_sampling:=u32_of(&v),u32_of(&v)
                if v.failed || pixel_type>2 {return nil,0,0,.Malformed}
                if x_sampling!=1 || y_sampling!=1 || pixel_type==0 {return nil,0,0,.Unsupported}
                if count==len(channels) {return nil,0,0,.Unsupported}
                channels[count]={name=channel,type=pixel_type}
                count+=1
            }
        case name=="compression" && type=="compression":
            if len(value)!=1 {return nil,0,0,.Malformed}
            compression=int(value[0])
        case name=="dataWindow" && type=="box2i":
            for &corner in window {corner=i32(u32_of(&v))}
            if v.failed {return nil,0,0,.Malformed}
            has_window=true
        }
    }
    if !has_window || count==0 || compression<0 {return nil,0,0,.Malformed}
    if compression!=0 && compression!=2 && compression!=3 {return nil,0,0,.Unsupported}
    w64,h64:=i64(window[2])-i64(window[0])+1,i64(window[3])-i64(window[1])+1
    if w64<=0 || h64<=0 {return nil,0,0,.Malformed}
    if w64>EXR_MAX_SIDE || h64>EXR_MAX_SIDE || w64*h64>EXR_MAX_PIXELS {return nil,0,0,.Too_Large}
    width,height=int(w64),int(h64)
    // Where R, G, B and A are in a line: the channels in the order of the file, each a run of width samples.
    line:=0
    places:=[4]int{-1,-1,-1,-1}
    for &channel in channels[:count] {
        channel.offset=line
        line+=width*(channel.type==1?2:4)
        for wanted,i in ([4]string{"R","G","B","A"}) {
            if channel.name==wanted {places[i]=int(channel.offset)}
        }
    }
    if places[0]<0 || places[1]<0 || places[2]<0 {return nil,0,0,.Unsupported}
    lines:=compression==3?EXR_BLOCK_LINES:1
    blocks:=(height+lines-1)/lines
    table:=take(&r,blocks*8)
    if r.failed {return nil,0,0,.Malformed}
    alloc_error:runtime.Allocator_Error
    if pixels,alloc_error=make([]f32,width*height*4,allocator);alloc_error!=nil {return nil,0,0,.Out_Of_Memory}
    raw,raw_error:=make([]u8,lines*line,allocator)
    defer delete(raw,allocator)
    unpacked:=make([dynamic]u8,allocator)
    defer delete(unpacked)
    if raw_error!=nil {delete(pixels,allocator);return nil,0,0,.Out_Of_Memory}
    fail :: proc(pixels:[]f32,allocator:runtime.Allocator,error:Error) -> ([]f32,int,int,Error) {
        delete(pixels,allocator)
        return nil,0,0,error
    }
    channel_types:[4]u32
    for place,i in places {
        for channel in channels[:count] {
            if channel.offset==place {channel_types[i]=channel.type}
        }
    }
    for block in 0..<blocks {
        offset:u64
        for i in 0..<8 {offset|=u64(table[block*8+i])<<(u64(i)*8)}
        if offset>u64(len(bytes)) {return fail(pixels,allocator,.Malformed)}
        c:=Reader{bytes=bytes,at=int(offset)}
        y:=i64(i32(u32_of(&c)))-i64(window[1])
        size:=int(u32_of(&c))
        data:=take(&c,size)
        if c.failed || y<0 || y>=h64 || y%i64(lines)!=0 {return fail(pixels,allocator,.Malformed)}
        first:=int(y)
        n:=min(lines,height-first)*line
        switch {
        case size==n:
            copy(raw,data)
        case compression==0 || size>n:
            return fail(pixels,allocator,.Malformed)
        case:
            clear(&unpacked)
            if deflate.decompress_zlib(&unpacked,data,n,compress.Options{max_output_size=n})!=nil || len(unpacked)!=n {return fail(pixels,allocator,.Malformed)}
            packed:=unpacked[:]
            for i in 1..<n {packed[i]=u8(int(packed[i-1])+int(packed[i])-128)}
            half_of:=(n+1)/2
            for i in 0..<n {raw[i]=i%2==0?packed[i/2]:packed[half_of+i/2]}
        }
        for row in 0..<n/line {
            source:=raw[row*line:][:line]
            target:=pixels[(first+row)*width*4:][:width*4]
            for place,channel in places {
                if place<0 {
                    for x in 0..<width {target[x*4+channel]=1}
                } else if channel_types[channel]==1 {
                    for x in 0..<width {
                        at:=place+x*2
                        target[x*4+channel]=f32(transmute(f16)(u16(source[at])|u16(source[at+1])<<8))
                    }
                } else {
                    for x in 0..<width {
                        at:=place+x*4
                        target[x*4+channel]=transmute(f32)(u32(source[at])|u32(source[at+1])<<8|u32(source[at+2])<<16|u32(source[at+3])<<24)
                    }
                }
            }
        }
    }
    return pixels,width,height,.None
}
