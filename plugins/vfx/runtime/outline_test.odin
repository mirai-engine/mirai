package vfx

import "core:fmt"
import "core:testing"
import "mirai:asset"
import "mirai:host"
import "mirai:std/base"
import "plugins:vfx/runtime/effect"

@(private="file")
outline_point :: proc(o:Outline,at:u32) -> [2]f32 {
    word:=o.points[at/2]>>(16*(at%2))
    return {f32(word&0x7f),f32(word>>8&0x7f)}
}

// Whether a place of the tile, from 0 to 1, is inside the outline.
@(private="file")
outline_holds :: proc(o:Outline,p:[2]f32) -> bool {
    for i in 0..<o.count {
        a,b:=outline_point(o,i),outline_point(o,(i+1)%o.count)
        d:=p*OUTLINE_CELLS-a
        if (b.x-a.x)*d.y-(b.y-a.y)*d.x< -1e-3 {return false}
    }
    return true
}

// Each texel some frame shows is inside the outline with the half texel its
// filter adds, and what leaves out too little keeps the quad.
@(test)
an_outline_covers_what_every_frame_shows :: proc(t:^testing.T) {
    SIDE :: 32
    pixels:=make([]u8,2*SIDE*SIDE*4,context.temp_allocator)
    fill :: proc(pixels:[]u8,frames:int,shape:proc(x,y,frame:int) -> [4]u8) -> []u8 {
        for y in 0..<SIDE {
            for x in 0..<frames*SIDE {
                texel:=shape(x%SIDE,y,x/SIDE)
                copy(pixels[(y*frames*SIDE+x)*4:],texel[:])
            }
        }
        return pixels[:frames*SIDE*SIDE*4]
    }
    diagonal :: proc(x,y,frame:int) -> [4]u8 {return {255,255,255,1 if abs(x-y+4*frame)<3 else 0}}
    glow :: proc(x,y,frame:int) -> [4]u8 {return {u8(abs(x-y)<3),0,0,255}}
    Case :: struct {name:string,frames:int,shape:proc(x,y,frame:int) -> [4]u8,motion:f32,glows:bool,outlined:bool}
    for c in ([]Case{
        {"a frame",1,diagonal,0,false,true},
        {"two frames",2,diagonal,0,false,true},
        {"frames that move",2,diagonal,0.05,false,true},
        {"frames that move too far",2,diagonal,0.4,false,false},
        {"a glow over black",1,glow,0,true,true},
        {"black that covers",1,glow,0,false,false},
    }) {
        o:=outline_pixels(fill(pixels,c.frames,c.shape),c.frames*SIDE,SIDE,{c.frames,1},c.motion,c.glows)
        testing.expectf(t,(o.count>0)==c.outlined,"%s: %v",c.name,o)
        if o.count==0 {continue}
        testing.expectf(t,o.saved>=OUTLINE_SAVED && o.aspect==1,"%s: %v",c.name,o)
        for frame in 0..<c.frames {
            for y in 0..<SIDE {
                for x in 0..<SIDE {
                    texel:=c.shape(x,y,frame)
                    if texel.a==0 || c.glows && texel.r==0 {continue}
                    for corner in ([4][2]f32{{-0.5,-0.5},{1.5,-0.5},{1.5,1.5},{-0.5,1.5}}) {
                        for side in ([2]f32{-1,1}) {
                            p:=([2]f32{f32(x),f32(y)}+corner)/SIDE+side*c.motion
                            p={clamp(p.x,0,1),clamp(p.y,0,1)}
                            if !testing.expectf(t,outline_holds(o,p),"%s: %v of frame %d",c.name,p,frame) {return}
                        }
                    }
                }
            }
        }
    }
    puff:=outline_puff()
    testing.expect(t,puff.count==8 && puff.aspect==0)
    testing.expect(t,outline_holds(puff,{0,0.5}) && outline_holds(puff,{0.1465,0.1465}) && !outline_holds(puff,{0.05,0.05}))
    testing.expect_value(t,outline_pixels(pixels[:SIDE*SIDE*4],SIDE,SIDE,{3,1},0,false),Outline{})
}

// The outline of an effect comes from the image of its material, once for each
// image; what a sprite shows without one that is known keeps its quad.
@(test)
effects_find_their_outline_in_the_image_of_their_material :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"vfx-outline")
    assets:host.Assets
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    SIDE :: 64
    pixels:=make([]u8,SIDE*SIDE*4,context.temp_allocator)
    for i in 0..<SIDE*SIDE {if abs(i%SIDE-SIDE/2)<4 {pixels[i*4+3]=255}}
    levels:=[1][]u8{pixels}
    IMAGE,PLAIN,PROGRAM :: base.Asset_Id{1,1},base.Asset_Id{1,2},base.Asset_Id{1,3}
    testing.expect_value(t,asset.texture_save(fmt.tprintf("%s/kelp.tex",folder),&types,{id=IMAGE,width=SIDE,height=SIDE,format=.RGBA8,flags={.Srgb},mips=levels[:]}),asset.Error.None)
    material:=asset.MATERIAL_DEFAULTS
    material.maps.base_color.texture=IMAGE
    testing.expect_value(t,asset.material_save(fmt.tprintf("%s/kelp.mat",folder),&types,{id=PLAIN,info=material}),asset.Error.None)
    base.text_set(material.program[:],"Some_Surface")
    testing.expect_value(t,asset.material_save(fmt.tprintf("%s/program.mat",folder),&types,{id=PROGRAM,info=material}),asset.Error.None)
    if !testing.expect(t,host.assets_init(&assets,{root=folder})) {return}
    defer host.assets_destroy(&assets)
    sync:=new(Particle_Sync)
    defer free(sync)
    defer particle_sync_free(sync)
    kelp:=effect.PARTICLE_DEFAULTS
    kelp.material=PLAIN
    first:=outline_of(sync,&assets,&kelp)
    testing.expect(t,first.count>=4 && first.saved>0.7)
    loads:=assets.stats.loads
    testing.expect_value(t,outline_of(sync,&assets,&kelp),first)
    testing.expect(t,assets.stats.loads==loads,"the image is read once")
    Case :: struct {name:string,render:effect.Particle_Render,material:base.Asset_Id,motion:base.Asset_Id,points:bool}
    for c in ([]Case{
        {"a soft puff",.Billboard,{},{},true},
        {"a stretched sprite",.Velocity,PLAIN,{},true},
        {"a Surface program",.Billboard,PROGRAM,{},false},
        {"a ribbon",.Ribbon,PLAIN,{},false},
        {"a beam",.Beam,{},{},false},
        {"a sprite on the ground",.Horizontal,PLAIN,{},false},
        {"a motion over a whole tile",.Billboard,PLAIN,IMAGE,false},
    }) {
        info:=effect.PARTICLE_DEFAULTS
        info.render,info.material,info.flipbook_motion=c.render,c.material,c.motion
        testing.expectf(t,(outline_of(sync,&assets,&info).count>0)==c.points,"%s",c.name)
    }
}
