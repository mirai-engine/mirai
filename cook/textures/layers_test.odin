package textures

import "core:slice"
import "core:testing"
import "mirai:asset"
import "mirai:cook/movie"

@(test)
a_cube_keeps_the_levels_of_each_face_apart :: proc(t:^testing.T) {
    SIDE :: 8
    faces:=make([]u8,SIDE*SIDE*4*6,context.temp_allocator)
    for face in 0..<6 {
        for at in 0..<SIDE*SIDE {
            texel:=faces[(face*SIDE*SIDE+at)*4:]
            texel[0],texel[1],texel[2],texel[3]=u8(face*40),u8(255-face*40),u8(at%2*255),255
        }
    }
    built,error:=build({texels=faces,width=SIDE,height=SIDE,layers=6,cube=true},{encoding=.Uncompressed})
    defer built_destroy(&built)
    testing.expect_value(t,error,Error.None)
    testing.expect(t,built.layers==6 && .Cube in built.flags && len(built.mips)==4)
    for level,i in built.mips {
        side:=max(SIDE>>uint(i),1)
        testing.expect_value(t,len(level),side*side*4*6)
        for face in 0..<6 {
            texel:=level[face*side*side*4:]
            testing.expectf(t,texel[0]==u8(face*40) && texel[1]==u8(255-face*40),"level %d of face %d keeps its color",i,face)
            if i>0 {testing.expectf(t,abs(int(texel[2])-128)<=1,"level %d of face %d is the mean of its own texels",i,face)}
        }
    }
    _,refused:=build({texels=faces,width=SIDE,height=SIDE,layers=5,cube=true},{})
    testing.expect_value(t,refused,Error.Invalid)
    _,short:=build({texels=faces[:len(faces)-1],width=SIDE,height=SIDE,layers=6,cube=true},{})
    testing.expect_value(t,short,Error.Invalid)
}

@(test)
images_of_16_bits_and_radiance_keep_what_they_hold :: proc(t:^testing.T) {
    heights:=[]f32{0,1000.0/65535,0.5,1}
    png,png_error:=heightmap_encode(heights,2,2,context.temp_allocator)
    testing.expect_value(t,png_error,Error.None)
    testing.expect(t,source_wide(png))
    source,error:=source_decode(png,context.temp_allocator)
    testing.expect(t,error==.None && source.format==.RGBA16 && source.width==2)
    testing.expect(t,source.texels[8]==u8(1000&0xff) && source.texels[9]==u8(1000>>8),"the second texel keeps its 16 bits")
    built,_:=from_bytes(png,{encoding=.Uncompressed})
    defer built_destroy(&built)
    testing.expect(t,built.format==.RGBA16 && built.mips[0][8]==u8(1000&0xff) && built.mips[0][9]==u8(1000>>8))
    testing.expect_value(t,stored_format(source,{}),asset.Texture_Format.BC1)

    // Radiance, flat: a mantissa and an exponent stand for the middle of their step, (200+0.5)/2 and (128+0.5)/512.
    hdr:=make([dynamic]u8,context.temp_allocator)
    append(&hdr,"#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y 1 +X 2\n")
    append(&hdr,200,200,200,135,128,128,128,127)
    testing.expect(t,source_wide(hdr[:]))
    light,light_error:=source_decode(hdr[:],context.temp_allocator)
    testing.expect(t,light_error==.None && light.format==.RGBA32F)
    linear:=transfer_make(false)
    testing.expect_value(t,texel_read(light.texels,light.format,0,&linear),[4]f32{100.25,100.25,100.25,1})
    testing.expect_value(t,texel_read(light.texels,light.format,1,&linear),[4]f32{128.5/512.0,128.5/512.0,128.5/512.0,1})
    testing.expect_value(t,stored_format(light,{}),asset.Texture_Format.BC6H)

    // OpenEXR: light and alpha above 1, exact in half floats.
    exact:=[]f32{2.5,0.25,4,1.75,0,-1,0.5,0}
    exr,exr_error:=movie.exr_encode(exact,2,1,true,context.temp_allocator)
    testing.expect_value(t,exr_error,movie.Error.None)
    testing.expect(t,source_wide(exr[:]))
    data,data_error:=from_bytes(exr[:],{encoding=.Uncompressed})
    defer built_destroy(&data)
    if testing.expect(t,data_error==.None && data.format==.RGBA16F && data.width==2 && data.height==1) {
        for i in 0..<2 {testing.expect_value(t,texel_read(data.mips[0],.RGBA16F,i,&linear),[4]f32{exact[i*4],exact[i*4+1],exact[i*4+2],exact[i*4+3]})}
    }
    seen,seen_error:=image_decode(exr[:],context.temp_allocator)
    testing.expect(t,seen_error==.None && seen.width==2 && seen.pixels[0]==255 && seen.pixels[1]==137 && seen.pixels[3]==255 && seen.pixels[7]==0,"as 8 bits it is clipped under the sRGB curve")
    // What is not a finite number counts as the half float it is stored as, in the levels below too.
    fours:=[16]f32{0..<16=4}
    whole,_:=movie.exr_encode(fours[:],2,2,true,context.temp_allocator)
    table:=0
    for table+16<len(whole) && int(whole[table])|int(whole[table+1])<<8|int(whole[table+2])<<16!=table+8 {table+=1}
    // Its one block, stored as is: the two lines of A, B, G and R, the first texel NaN, -infinity, infinity and NaN.
    block:=[20]u16{2=32,4..<20=0x4400}
    block[4],block[6],block[8],block[10]=0x7e00,0xfc00,0x7c00,0x7e00
    broken:=make([dynamic]u8,context.temp_allocator)
    append(&broken,..whole[:table+8]);append(&broken,..slice.to_bytes(block[:]))
    levels,levels_error:=from_bytes(broken[:],{encoding=.Uncompressed})
    defer built_destroy(&levels)
    if testing.expect(t,levels_error==.None && len(levels.mips)==2) {
        testing.expect_value(t,texel_read(levels.mips[0],.RGBA16F,0,&linear),[4]f32{0,65504,-65504,0})
        testing.expect_value(t,texel_read(levels.mips[1],.RGBA16F,0,&linear),[4]f32{3,16376,-16376,3})
    }
    lost,_:=source_decode(broken[:],context.temp_allocator)
    testing.expect_value(t,stored_format(lost,{}),asset.Texture_Format.RGBA16F)
    _,cut:=source_decode(exr[:len(exr)-8],context.temp_allocator)
    testing.expect_value(t,cut,Error.Unsupported)
    free_all(context.temp_allocator)
}
