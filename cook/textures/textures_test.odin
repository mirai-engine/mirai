package textures

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:math"
import "core:testing"
import stbi "vendor:stb/image"
import "mirai:asset"
import "mirai:std/base"

@(private="file")
Png_Sink :: struct {bytes:[dynamic]u8,allocator:runtime.Allocator}

@(private="file")
png_sink :: proc "c" (user:rawptr,data:rawptr,size:c.int) {
    sink:=(^Png_Sink)(user)
    context=runtime.default_context()
    context.allocator=sink.allocator
    append(&sink.bytes,..([^]u8)(data)[:size])
}

@(private="file")
png_of :: proc(pixels:[]u8,width,height:int) -> []u8 {
    sink:=Png_Sink{allocator=context.allocator}
    stbi.write_png_to_func(png_sink,&sink,c.int(width),c.int(height),4,raw_data(pixels),c.ptrdiff_t(width*4))
    return sink.bytes[:]
}

@(private="file")
checker :: proc(size:int,low,high:u8) -> []u8 {
    pixels:=make([]u8,size*size*4)
    for y in 0..<size {
        for x in 0..<size {
            value:=low if (x+y)%2==0 else high
            at:=(y*size+x)*4
            pixels[at],pixels[at+1],pixels[at+2],pixels[at+3]=value,value,value,255
        }
    }
    return pixels
}

@(test)
chain_runs_down_to_one_texel_with_halving_sizes :: proc(t:^testing.T) {
    pixels:=make([]u8,5*3*4);defer delete(pixels)
    built,error:=build(rgba8(pixels,5,3),{encoding=.Uncompressed})
    defer built_destroy(&built)
    testing.expect_value(t,error,Error.None)
    testing.expect_value(t,len(built.mips),asset.texture_mip_count(5,3))
    sizes:=[3][2]int{{5,3},{2,1},{1,1}}
    for size,i in sizes {
        testing.expect_value(t,len(built.mips[i]),size.x*size.y*4)
    }
}

@(test)
an_image_wider_than_a_texture_holds_is_refused :: proc(t:^testing.T) {
    pixels:=make([]u8,(asset.TEXTURE_MAX_SIZE+1)*4);defer delete(pixels)
    _,error:=build(rgba8(pixels,asset.TEXTURE_MAX_SIZE+1,1),{encoding=.Uncompressed})
    testing.expect_value(t,error,Error.Too_Large)
    built,fits:=build(rgba8(pixels[:asset.TEXTURE_MAX_SIZE*4],asset.TEXTURE_MAX_SIZE,1),{encoding=.Uncompressed})
    defer built_destroy(&built)
    testing.expect(t,fits==.None && built.width==asset.TEXTURE_MAX_SIZE,"an image of the largest side is kept whole")
}

@(test)
a_linear_checker_keeps_its_average_in_every_level :: proc(t:^testing.T) {
    pixels:=checker(8,0,255);defer delete(pixels)
    built,error:=build(rgba8(pixels,8,8),{encoding=.Uncompressed})
    defer built_destroy(&built)
    testing.expect_value(t,error,Error.None)
    for level,i in built.mips[1:] {
        for at:=0;at<len(level);at+=4 {
            testing.expectf(t,abs(int(level[at])-128)<=1 && level[at+3]==255,"level %d texel %d is %d",i+1,at/4,level[at])
        }
    }
}

@(test)
an_srgb_checker_is_averaged_as_light :: proc(t:^testing.T) {
    pixels:=checker(8,0,255);defer delete(pixels)
    built,error:=build(rgba8(pixels,8,8),{srgb=true,encoding=.Uncompressed})
    defer built_destroy(&built)
    testing.expect_value(t,error,Error.None)
    testing.expect(t,.Srgb in built.flags)
    // Half the light of white is 0.5 linear, which sRGB writes as 188.
    for at:=0;at<len(built.mips[1]);at+=4 {testing.expectf(t,abs(int(built.mips[1][at])-188)<=1,"texel %d is %d",at/4,built.mips[1][at])}
}

@(test)
a_normal_map_whose_green_points_down_is_turned_to_y_up :: proc(t:^testing.T) {
    // One texel tilted toward +Y as DirectX writes it: green below the middle.
    pixels:=[4*4]u8{}
    for at:=0;at<len(pixels);at+=4 {pixels[at],pixels[at+1],pixels[at+2],pixels[at+3]=128,64,220,255}
    built,error:=build(rgba8(pixels[:],2,2),{normal_map=true,green_down=true,encoding=.Uncompressed})
    defer built_destroy(&built)
    testing.expect_value(t,error,Error.None)
    level:=built.mips[0]
    testing.expect(t,level[0]==128 && level[1]==191 && level[2]==220,"green is inverted and the other channels stay")
    testing.expect_value(t,pixels[1],u8(64))
    plain:=Build_Options{normal_map=true}
    turned:=plain
    turned.green_down=true
    testing.expect(t,settings_hash(turned)!=settings_hash(plain),"the setting is part of what a texture is built with")
}

// A gloss map in red, as some games store it, becomes the roughness in the
// green of a metallic-roughness texture: inverted, with red and blue at 1.
@(test)
channels_make_a_roughness_texture_of_a_gloss_map :: proc(t:^testing.T) {
    pixels:=[4*4]u8{}
    for at:=0;at<len(pixels);at+=4 {pixels[at],pixels[at+1],pixels[at+2],pixels[at+3]=200,10,20,255}
    gloss:=Build_Options{encoding=.Uncompressed,channels={from={.One,.R,.One,.One},invert={1}}}
    built,error:=build(rgba8(pixels[:],2,2),gloss)
    defer built_destroy(&built)
    testing.expect_value(t,error,Error.None)
    level:=built.mips[0]
    testing.expectf(t,level[0]==255 && level[1]==55 && level[2]==255 && level[3]==255,"texel %v",level[:4])
    testing.expect_value(t,pixels[0],u8(200))
    testing.expect(t,settings_hash(gloss)!=settings_hash({encoding=.Uncompressed}),"the channels are part of what a texture is built with")
    // The zero value keeps the image's channels.
    kept,_:=build(rgba8(pixels[:],2,2),{encoding=.Uncompressed})
    defer built_destroy(&kept)
    testing.expect(t,kept.mips[0][0]==200 && kept.mips[0][1]==10)
}

@(test)
channels_can_remap_srgb_input_as_linear_data :: proc(t:^testing.T) {
    pixels:=[4]u8{128,128,128,128}
    options:=Build_Options{encoding=.Uncompressed,channels={from={.A,.R,.B,.A},invert={1}}}
    raw_key:=settings_hash(options)
    options.channels.decode_srgb=true
    built,error:=build(rgba8(pixels[:],1,1),options)
    defer built_destroy(&built)
    if !testing.expect_value(t,error,Error.None) {return}
    testing.expectf(t,built.mips[0][0]==128 && built.mips[0][1]==200 &&
        built.mips[0][2]==55 && built.mips[0][3]==128,"texel %v",built.mips[0][:4])
    testing.expect(t,raw_key!=settings_hash(options) && .Srgb not_in built.flags)
}

@(test)
a_normal_map_stays_normalized_in_every_level :: proc(t:^testing.T) {
    size:=16
    pixels:=make([]u8,size*size*4);defer delete(pixels)
    for y in 0..<size {
        for x in 0..<size {
            angle:=f32(x*7+y*3)*0.37
            n:=[3]f32{math.cos(angle)*0.7,math.sin(angle)*0.7,0.5}
            n/=math.sqrt(n.x*n.x+n.y*n.y+n.z*n.z)
            at:=(y*size+x)*4
            for axis in 0..<3 {pixels[at+axis]=u8((n[axis]*0.5+0.5)*255+0.5)}
            pixels[at+3]=255
        }
    }
    built,error:=build(rgba8(pixels,size,size),{normal_map=true,encoding=.Uncompressed})
    defer built_destroy(&built)
    testing.expect_value(t,error,Error.None)
    testing.expect(t,.Normal_Map in built.flags)
    for level,i in built.mips[1:] {
        for at:=0;at<len(level);at+=4 {
            n:=[3]f32{f32(level[at])/255*2-1,f32(level[at+1])/255*2-1,f32(level[at+2])/255*2-1}
            length:=math.sqrt(n.x*n.x+n.y*n.y+n.z*n.z)
            testing.expectf(t,abs(length-1)<0.03,"level %d texel %d has length %v",i+1,at/4,length)
        }
    }
}

@(test)
a_masked_texture_keeps_the_coverage_of_its_cutoff :: proc(t:^testing.T) {
    size:=64
    pixels:=make([]u8,size*size*4);defer delete(pixels)
    for y in 0..<size {
        for x in 0..<size {
            at:=(y*size+x)*4
            pixels[at],pixels[at+1],pixels[at+2]=60,160,60
            blob:=0.5+0.5*math.sin(f32(x)*0.55)*math.cos(f32(y)*0.43)
            pixels[at+3]=u8(clamp(blob*blob*255+20,0,255))
        }
    }
    cutoff:f32=0.5
    wanted:=alpha_coverage_of(rgba8(pixels,size,size),cutoff,1)
    kept,error:=build(rgba8(pixels,size,size),{alpha_coverage=cutoff,encoding=.Uncompressed})
    defer built_destroy(&kept)
    testing.expect_value(t,error,Error.None)
    testing.expect_value(t,kept.alpha_coverage,cutoff)
    for level,i in kept.mips[1:4] {
        testing.expectf(t,abs(alpha_coverage_of(rgba8(level,len(level)/4,1),cutoff,1)-wanted)<=1.0/16,"level %d covers %v, the image %v",i+1,alpha_coverage_of(rgba8(level,len(level)/4,1),cutoff,1),wanted)
    }
    // Filled, what the mask left empty is the color of what it kept, never the black under it,
    // and the source is not touched.
    for &channel,at in pixels {
        if at%4!=3 && pixels[at-at%4+3]<128 {channel=0}
    }
    filled,fill_error:=build(rgba8(pixels,size,size),{alpha_fill=cutoff,encoding=.Uncompressed})
    defer built_destroy(&filled)
    testing.expect_value(t,fill_error,Error.None)
    for at:=0;at<len(pixels);at+=4 {
        if pixels[at+3]>=128 {continue}
        testing.expect(t,pixels[at]==0 && filled.mips[0][at+3]==pixels[at+3])
        if !testing.expectf(t,filled.mips[0][at]==60 && filled.mips[0][at+1]==160,"texel %d is not filled",at/4) {break}
    }
    testing.expect(t,settings_hash({alpha_fill=cutoff})!=settings_hash({}))
}

@(test)
a_png_decodes_and_a_broken_one_fails_cleanly :: proc(t:^testing.T) {
    pixels:=checker(4,10,200);defer delete(pixels)
    png:=png_of(pixels,4,4);defer delete(png)
    image,error:=image_decode(png)
    defer image_destroy(&image)
    testing.expect_value(t,error,Error.None)
    testing.expect(t,image.width==4 && image.height==4 && image.pixels[0]==10 && image.pixels[4]==200)

    _,bad:=image_decode(png[:20])
    testing.expect_value(t,bad,Error.Unsupported)
    garbage:=[]u8{1,2,3,4,5,6,7,8,9,10,11,12}
    _,bad=image_decode(garbage)
    testing.expect_value(t,bad,Error.Unsupported)
    _,bad=image_decode(nil)
    testing.expect_value(t,bad,Error.Unsupported)
    _,invalid:=build(rgba8(pixels[:8],4,4),{})
    testing.expect_value(t,invalid,Error.Invalid)
}

@(test)
a_built_texture_is_saved_and_read_back_by_asset :: proc(t:^testing.T) {
    pixels:=checker(8,0,255);defer delete(pixels)
    png:=png_of(pixels,8,8);defer delete(png)
    built,error:=from_bytes(png,{srgb=true,encoding=.Uncompressed})
    defer built_destroy(&built)
    testing.expect_value(t,error,Error.None)
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    folder:=base.test_folder(t,"textures")
    if folder=="" {return}
    path:=fmt.tprintf("%s/texture.tex",folder)
    desc:=built_desc(&built,base.Asset_Id{7,1},nil)
    testing.expect_value(t,asset.texture_save(path,&types,desc),asset.Error.None)
    a:asset.Asset
    testing.expect_value(t,asset.asset_load(&a,path),asset.Error.None)
    defer asset.asset_close(&a)
    view,view_error:=asset.texture_view(&a,&types)
    testing.expect_value(t,view_error,asset.Error.None)
    testing.expect(t,view.info.width==8 && view.info.height==8 && view.info.mip_count==4 && view.info.format==.RGBA8 && .Srgb in view.info.flags)
    testing.expect_value(t,len(asset.texture_mip(view,0)),8*8*4)
    testing.expect_value(t,asset.texture_mip(view,0)[4],u8(255))
}

@(test)
small_data_tables_use_blocks_only_when_requested :: proc(t:^testing.T) {
    pixels:[65*4]u8
    for &value in pixels {value=255}
    for c in ([]struct{w,h:int,encoding:Encoding,alpha:u8,format:asset.Texture_Format}{
        {16,4,.Auto_Data,0,.RGBA8},
        {8,8,.Auto_Data,255,.RGBA8},
        {13,5,.Auto_Data,0,.BC7},
        {13,5,.Auto_Data,255,.BC1},
        {16,4,.Blocks,0,.BC7},
        {8,8,.Blocks,255,.BC1},
        {13,5,.Uncompressed,0,.RGBA8},
    }) {
        pixels[3]=c.alpha
        source:=rgba8(pixels[:c.w*c.h*4],c.w,c.h)
        testing.expect_value(t,stored_format(source,{encoding=c.encoding}),c.format)
    }
    testing.expect(t,settings_hash({encoding=.Auto_Data})!=settings_hash({encoding=.Blocks}))
}

@(test)
color_and_data_with_alpha_are_bc7_opaque_data_is_bc1_and_hdr_is_bc6h :: proc(t:^testing.T) {
    opaque:=[]u8{10,20,30,255,40,50,60,255}
    cutout:=[]u8{10,20,30,255,40,50,60,0}
    stored :: proc(texels:[]u8,format:Source_Format,options:Build_Options) -> asset.Texture_Format {
        return stored_format({texels=texels,width=2,height=1,format=format},options)
    }
    testing.expect_value(t,stored(opaque,.RGBA8,{srgb=true}),asset.Texture_Format.BC7)
    testing.expect_value(t,stored(cutout,.RGBA8,{srgb=true}),asset.Texture_Format.BC7)
    testing.expect_value(t,stored(opaque,.RGBA8,{}),asset.Texture_Format.BC1)
    testing.expect_value(t,stored(cutout,.RGBA8,{}),asset.Texture_Format.BC7)
    testing.expect_value(t,stored(cutout,.RGBA8,{srgb=true,normal_map=true}),asset.Texture_Format.BC5)
    testing.expect_value(t,stored(opaque,.RGBA8,{srgb=true,keep_precision=true}),asset.Texture_Format.BC7)
    testing.expect_value(t,stored(opaque,.RGBA8,{encoding=.Uncompressed}),asset.Texture_Format.RGBA8)

    floats :: proc(values:[2][4]f32) -> []u8 {
        texels:=make([]u8,32,context.temp_allocator)
        linear:=transfer_make(false)
        for value,at in values {texel_write(texels,.RGBA32F,at,value,&linear)}
        return texels
    }
    bright:=floats({{40,2,0.5,1},{0,0,0,1}})
    testing.expect_value(t,stored(bright,.RGBA32F,{srgb=true}),asset.Texture_Format.BC6H)
    testing.expect_value(t,stored(floats({{40,2,0.5,0.5},{0,0,0,1}}),.RGBA32F,{}),asset.Texture_Format.RGBA16F)
    testing.expect_value(t,stored(floats({{40,-2,0.5,1},{0,0,0,1}}),.RGBA32F,{}),asset.Texture_Format.RGBA16F)
    testing.expect_value(t,stored(bright,.RGBA32F,{keep_precision=true}),asset.Texture_Format.RGBA16F)
    testing.expect_value(t,stored(bright,.RGBA32F,{normal_map=true}),asset.Texture_Format.BC5)
    wide:=make([]u8,16,context.temp_allocator)
    for &b in wide {b=0xff}
    testing.expect_value(t,stored(wide,.RGBA16,{}),asset.Texture_Format.BC1)
    testing.expect_value(t,stored(wide,.RGBA16,{keep_precision=true}),asset.Texture_Format.RGBA16)
    testing.expect_value(t,stored(wide,.RGBA16,{encoding=.Uncompressed}),asset.Texture_Format.RGBA16)
}

// The cells of an atlas stay apart at every level: the chain ends where a
// cell is ATLAS_CELL_MIN texels on a side, no level takes a texel of
// another cell, and each keeps the coverage of its own mask, a sparse one
// beside a dense one. Cells that do not divide the image, or whose sides are
// not a multiple of ATLAS_CELL_MIN, are refused.
@(test)
the_cells_of_an_atlas_keep_apart_and_keep_their_own_coverage :: proc(t:^testing.T) {
    CELL :: 16
    width,height:=2*CELL,CELL
    pixels:=make([]u8,width*height*4);defer delete(pixels)
    for y in 0..<height {
        for x in 0..<width {
            at:=(y*width+x)*4
            left:=x<CELL
            // Red and sparse on the left, blue and dense on the right.
            if left {pixels[at]=255} else {pixels[at+2]=255}
            d:=math.sqrt(math.pow(f32(x%CELL)-7.5,2)+math.pow(f32(y)-7.5,2))
            reach:=f32(4) if left else 9
            pixels[at+3]=u8(clamp((reach-d)*128+128,0,255))
        }
    }
    cutoff:f32=0.5
    options:=Build_Options{alpha_coverage=cutoff,encoding=.Uncompressed,cells={2,1}}
    image:=rgba8(pixels,width,height)
    wanted:=[2]f32{alpha_coverage_of(image,cutoff,1,{0,0,CELL,CELL}),alpha_coverage_of(image,cutoff,1,{CELL,0,CELL,CELL})}
    testing.expect(t,wanted[0]<0.3 && wanted[1]>0.7)
    built,error:=build(image,options)
    defer built_destroy(&built)
    testing.expect_value(t,error,Error.None)
    testing.expect_value(t,len(built.mips),3)
    for level,i in built.mips {
        w,h:=width>>uint(i),height>>uint(i)
        for at in 0..<w*h {
            texel:=[4]u8{level[at*4],level[at*4+1],level[at*4+2],level[at*4+3]}
            left:=at%w<w/2
            testing.expectf(t,texel.g==0 && (left ? texel.b==0 : texel.r==0),"level %d texel %d keeps its cell: %v",i,at,texel)
        }
        for cell in 0..<2 {
            covered:=alpha_coverage_of(rgba8(level,w,h),cutoff,1,{cell*w/2,0,w/2,h})
            testing.expectf(t,abs(covered-wanted[cell])<=1.0/8,"level %d cell %d covers %v, its image %v",i,cell,covered,wanted[cell])
        }
    }
    refused:=[?]struct{cells:[2]int,width,height:int}{
        {{3,1},width,height},
        {{2,0},width,height},
        {{-2,1},width,height},
        {{2,1},12,8}, // cells of 6 texels
    }
    for c,i in refused {
        _,refusal:=build(rgba8(pixels[:c.width*c.height*4],c.width,c.height),{encoding=.Uncompressed,cells=c.cells})
        testing.expectf(t,refusal==.Invalid,"case %d is refused",i)
    }
    testing.expect_value(t,atlas_levels(24,8,{2,1}),1)
    testing.expect_value(t,atlas_levels(64,64,{}),asset.texture_mip_count(64,64))
}

// What the mask of a cell left empty takes the color of its own cell, never of
// the one beside it, however near; a cell without a texel kept stays as it was.
@(test)
the_fill_of_an_atlas_stays_inside_each_cell :: proc(t:^testing.T) {
    CELL :: 8
    pixels:[3*CELL*CELL*4]u8
    for at in 0..<3*CELL*CELL {
        x,cell:=at%(3*CELL),at%(3*CELL)/CELL
        // A column kept at the left of the first cell and at the left of the second; the third is empty.
        kept:=cell<2 && x%CELL==0
        pixels[at*4+cell]=255 if kept else 10
        pixels[at*4+3]=255 if kept else 0
    }
    options:=Build_Options{alpha_fill=0.5,encoding=.Uncompressed,cells={3,1}}
    built,error:=build(rgba8(pixels[:],3*CELL,CELL),options)
    defer built_destroy(&built)
    if !testing.expect_value(t,error,Error.None) {return}
    for at in 0..<3*CELL*CELL {
        cell:=at%(3*CELL)/CELL
        wanted:[3]u8
        wanted[cell]=255 if cell<2 else 10
        got:=[3]u8{built.mips[0][at*4],built.mips[0][at*4+1],built.mips[0][at*4+2]}
        if !testing.expectf(t,got==wanted,"texel %d of cell %d: %v",at,cell,got) {return}
    }
    options.cells={}
    whole,_:=build(rgba8(pixels[:],3*CELL,CELL),options)
    defer built_destroy(&whole)
    testing.expect_value(t,whole.mips[0][(CELL-1)*4+1],u8(255))
}

// The alpha a mask is held against is the one the channels give the texture:
// its coverage and the format that keeps it are of that one.
@(test)
the_coverage_and_the_format_are_of_the_alpha_the_channels_give :: proc(t:^testing.T) {
    SIDE :: 32
    pixels:[SIDE*SIDE*4]u8
    for at in 0..<SIDE*SIDE {
        x,y:=at%SIDE,at/SIDE
        // One texel of four in red, and an alpha that says nothing.
        pixels[at*4]=255 if x%2==0 && y%2==0 else 0
        pixels[at*4+3]=255
    }
    image:=rgba8(pixels[:],SIDE,SIDE)
    channels:=Channels{from={.One,.One,.One,.R}}
    built,error:=build(image,{alpha_coverage=0.5,encoding=.Uncompressed,channels=channels})
    defer built_destroy(&built)
    if !testing.expect_value(t,error,Error.None) {return}
    testing.expect_value(t,alpha_coverage_of(rgba8(built.mips[0],SIDE,SIDE),0.5,1),f32(0.25))
    // Every texel of the next level is the same mean, a quarter: with the coverage of the opaque
    // alpha of the source all of them would pass at once, and with none, none.
    kept:=alpha_coverage_of(rgba8(built.mips[1],SIDE/2,SIDE/2),0.5,1)
    testing.expectf(t,kept>=0.25,"the level covers %v",kept)
    testing.expect_value(t,stored_format(rgba8(built.mips[0],SIDE,SIDE),{}),asset.Texture_Format.BC7)
}
