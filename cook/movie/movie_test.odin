package movie

import "core:c"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:testing"
import stbi "vendor:stb/image"
import "mirai:std/base"

@(private="file")
gradient :: proc(width,height:int,scale:f32) -> []f32 {
    pixels:=make([]f32,width*height*4,context.temp_allocator)
    for y in 0..<height {
        for x in 0..<width {
            at:=(y*width+x)*4
            pixels[at]=f32(x)/f32(width-1)*scale
            pixels[at+1]=f32(y)/f32(height-1)*scale
            pixels[at+2]=f32(x+y)/f32(width+height-2)*scale
            pixels[at+3]=1
        }
    }
    return pixels
}

@(test)
an_exr_keeps_each_channel_as_a_half_beyond_one :: proc(t:^testing.T) {
    width,height:=37,21
    pixels:=gradient(width,height,40)
    pixels[0]=1e9
    pixels[5]=f32(math.nan_f32())
    // A smooth image ZIP compresses; noise it stores as is: both paths of the reader.
    noisy:=gradient(width,height,1)
    seed:=u32(12345)
    for &value in noisy {seed=seed*1664525+1013904223;value=f32(seed>>8)/f32(1<<24)*3}
    for source in ([2][]f32{pixels,noisy}) {
        out,error:=exr_encode(source,width,height,allocator=context.temp_allocator)
        testing.expect_value(t,error,Error.None)
        decoded,w,h,decode_error:=exr_decode(out[:],context.temp_allocator)
        if !testing.expect_value(t,decode_error,Error.None) {return}
        testing.expect_value(t,w,width)
        testing.expect_value(t,h,height)
        for i in 0..<width*height {
            for channel in 0..<3 {
                value,wanted:=decoded[i*4+channel],source[i*4+channel]
                if math.is_nan(wanted) {wanted=0}
                wanted=min(wanted,EXR_HALF_MAX)
                if abs(value-wanted)>abs(wanted)*1e-3+1e-4 {testing.expectf(t,false,"pixel %d channel %d is %f, not %f",i,channel,value,wanted);return}
            }
            testing.expect_value(t,decoded[i*4+3],f32(1))
        }
    }
}

// Each hostile file is refused with its reason and without reading past its end.
@(test)
an_exr_that_is_cut_short_or_out_of_bounds_is_refused :: proc(t:^testing.T) {
    width,height:=20,40
    good,_:=exr_encode(gradient(width,height,2),width,height,allocator=context.temp_allocator)
    find :: proc(bytes:[]u8,name:string) -> int {
        for i in 0..<len(bytes)-len(name) {
            if string(bytes[i:][:len(name)])==name {return i}
        }
        return -1
    }
    // The four numbers of the box of dataWindow, after its name, type and size.
    window:=find(good[:],"dataWindow")+len("dataWindow")+1+len("box2i")+1+4
    compression:=find(good[:],"compression")+2*(len("compression")+1)+4
    Case :: struct {name:string,edit:proc(bytes:[]u8,window,compression:int) -> []u8,wanted:Error}
    cases:=[]Case{
        {"empty",proc(b:[]u8,w,c:int) -> []u8 {return b[:0]},.Malformed},
        {"bad magic",proc(b:[]u8,w,c:int) -> []u8 {b[0]=0;return b},.Malformed},
        {"header cut",proc(b:[]u8,w,c:int) -> []u8 {return b[:w]},.Malformed},
        {"pixels cut",proc(b:[]u8,w,c:int) -> []u8 {return b[:len(b)-40]},.Malformed},
        {"tiled",proc(b:[]u8,w,c:int) -> []u8 {b[5]|=0x02;return b},.Unsupported},
        {"PIZ",proc(b:[]u8,w,c:int) -> []u8 {b[c]=4;return b},.Unsupported},
        {"huge",proc(b:[]u8,w,c:int) -> []u8 {b[w+8],b[w+9],b[w+10],b[w+11]=0xff,0xff,0xff,0x7f;return b},.Too_Large},
        {"inverted",proc(b:[]u8,w,c:int) -> []u8 {b[w+8],b[w+9],b[w+10],b[w+11]=0,0,0,0x80;return b},.Malformed},
        {"offset past the end",proc(b:[]u8,w,c:int) -> []u8 {
            table:=find(b,"screenWindowWidth")+len("screenWindowWidth")+1+len("float")+1+4+4+1
            b[table+6]=0x7f
            return b
        },.Malformed},
    }
    for c in cases {
        bytes:=make([]u8,len(good),context.temp_allocator)
        copy(bytes,good[:])
        _,_,_,error:=exr_decode(c.edit(bytes,window,compression),context.temp_allocator)
        testing.expectf(t,error==c.wanted,"%s: %v, not %v",c.name,error,c.wanted)
    }
}

@(test)
a_png16_holds_sixteen_bits_a_channel :: proc(t:^testing.T) {
    width,height:=29,13
    pixels:=gradient(width,height,1)
    out,error:=png16_encode(pixels,width,height,context.temp_allocator)
    testing.expect_value(t,error,Error.None)
    w,h,channels:c.int
    image:=stbi.load_16_from_memory(raw_data(out),c.int(len(out)),&w,&h,&channels,3)
    if !testing.expect(t,image!=nil) {return}
    defer stbi.image_free(image)
    testing.expect_value(t,int(w),width)
    testing.expect_value(t,int(h),height)
    for y in 0..<height {
        for x in 0..<width {
            for channel in 0..<3 {
                wanted:=u16(pixels[(y*width+x)*4+channel]*65535+0.5)
                testing.expect_value(t,image[(y*width+x)*3+channel],wanted)
            }
        }
    }
}

@(test)
a_wav_written_in_parts_says_how_long_it_is :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"movie")
    if folder=="" {return}
    path,_:=filepath.join({folder,"mirai_movie_test.wav"},context.temp_allocator)
    w:Wav_Writer
    testing.expect_value(t,wav_open(&w,path,48000,2),Error.None)
    part:=[?]f32{0.5,-0.5,0.25,-0.25}
    testing.expect_value(t,wav_append(&w,part[:]),Error.None)
    testing.expect_value(t,wav_append(&w,part[:]),Error.None)
    testing.expect_value(t,wav_close(&w),Error.None)
    data,read_error:=os.read_entire_file(path,context.temp_allocator)
    testing.expect(t,read_error==nil)
    testing.expect_value(t,len(data),WAV_HEADER+8*4)
    le :: proc(b:[]u8) -> u32 {return u32(b[0])|u32(b[1])<<8|u32(b[2])<<16|u32(b[3])<<24}
    testing.expect_value(t,string(data[0:4]),"RIFF")
    testing.expect_value(t,le(data[4:]),u32(len(data)-8))
    testing.expect_value(t,le(data[46:]),4)  // frames, in fact
    testing.expect_value(t,le(data[54:]),32) // bytes of data
    testing.expect_value(t,transmute(f32)le(data[WAV_HEADER+4:]),-0.5)
}

@(test)
an_exr_keeps_the_alpha_it_is_asked_to :: proc(t:^testing.T) {
    width,height:=5,19
    pixels:=gradient(width,height,3)
    for i in 0..<width*height {pixels[i*4+3]=1.75-f32(i)/64}
    out,error:=exr_encode(pixels,width,height,true,context.temp_allocator)
    testing.expect_value(t,error,Error.None)
    decoded,_,_,decode_error:=exr_decode(out[:],context.temp_allocator)
    if !testing.expect_value(t,decode_error,Error.None) {return}
    for value,i in decoded {testing.expect(t,abs(value-pixels[i])<=abs(pixels[i])*1e-3+1e-4)}
}
