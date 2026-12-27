package vfx

import "core:math"
import "core:math/linalg"
import "mirai:asset"
import erender "mirai:engine/render"
import "mirai:host"
import "mirai:std/base"
import "mirai:std/geom"
import "plugins:vfx/runtime/effect"

// A sprite draws the convex outline of what its texture shows, found when its
// effect is resolved, instead of its whole quad: its transparent corners cost
// no fragments. It covers every frame of the flipbook, so frames that
// cross-fade share it, and grows on the GPU by the filter of the level each
// sprite samples (particle_outline of particle_programs.slang).

OUTLINE_CELLS :: 64      // of a tile along each axis: its points are corners of them
OUTLINE_POINTS :: 8
OUTLINE_LEVEL_MAX :: 1024 // side of the largest level read
OUTLINE_SAVED :: f32(0.15) // least share of the quad it leaves out: more vertices for less are not worth it
// Fragments a sprite must save to pay for the vertices of its outline: on an M6
// 100000 leaves gain from about 40 pixels across, round puffs from 70.
OUTLINE_FRAGMENTS :: f32(800)
OUTLINE_OUT :: 0x80      // of a coordinate: the filter grows it up, instead of down
#assert(OUTLINE_CELLS<OUTLINE_OUT)

Outline :: struct {
    points:[4]u32, // two bytes each, x right and y down in its tile, in the order of a fan
    count:u32,     // of points; 0: the quad
    saved:f32,     // share of the quad it leaves out
    aspect:f32,    // texels of a tile across, by those down; 0: no texels to filter
}

// The outline of an effect; none where what it covers is not known: a Surface
// program gives its alpha, a sprite flat on the ground samples levels its size
// does not tell, and frames that move farther leave their tile.
@(private)
outline_of :: proc(sync:^Particle_Sync,a:^host.Assets,m:^effect.Particle_Info) -> (outline:Outline) {
    if m.render!=.Billboard && m.render!=.Velocity {return}
    image:base.Asset_Id
    if m.material!={} {
        material:=host.assets_material(a,m.material)
        if material==nil || material.failed || material.info.program[0]!=0 {return}
        image=material.info.maps.base_color.texture
    }
    tiles:=[2]int{int(max(m.flipbook.x,1)),int(max(m.flipbook.y,1))}
    if image=={} {return outline_puff()}
    motion:=f32(0)
    if m.flipbook_motion!={} {motion=m.flipbook_motion_scale*(128.0/127)}
    // Unlit light of a black texel adds nothing, whatever its alpha.
    glows:=m.blend==.Additive && !m.lit
    record,found:=asset.registry_find(&a.registry,image)
    if !found || motion>=0.5 {return}
    key:=base.hash_combine(record.content_hash,u64(tiles.x)|u64(tiles.y)<<24|u64(glows)<<48)
    key=base.hash_combine(key,u64(transmute(u32)motion))
    if kept,known:=sync.outlines[key];known {return kept}
    outline=outline_texture(a,image,tiles,motion,glows)
    sync.outlines[key]=outline
    return
}

// Whether a view draws the sprites of an emitter by their outline: those of
// their middle size, as far as the emitter is, save OUTLINE_FRAGMENTS.
@(private)
sprites_outlined :: proc(pass:^erender.Pass,d:^Emitter_Desc,distance:f32) -> bool {
    if d.outline.count==0 {return false}
    m:=&d.info
    p:=pass.view_projection
    pixels:=linalg.length([3]f32{p[1,0],p[1,1],p[1,2]})*f32(pass.height)/2 // of a metre
    if pass.camera.projection==.Perspective {pixels/=max(distance,pass.camera.near)}
    side:=(m.size.x+m.size.y)/2*keys_at(m.size_over_life.times[:],m.size_over_life.values[:],0.5)*pixels
    scale:=effect.particle_scale(m)
    return d.outline.saved*side*side*scale.x*scale.y>=OUTLINE_FRAGMENTS
}

// Of the soft disc a sprite without a texture shows (particle_puff).
outline_puff :: proc "contextless" () -> Outline {
    disc:geom.Alpha_Polygon
    // The octagon around it: each corner cut where the diagonal touches it.
    cut:=math.floor(f32(OUTLINE_CELLS)*(1-math.SQRT_TWO/2))
    far:=f32(OUTLINE_CELLS)
    disc.vertices={{0,cut},{cut,0},{far-cut,0},{far,cut},{far,far-cut},{far-cut,far},{cut,far},{0,far-cut}}
    disc.count=8
    return outline_pack(disc,0)
}

// Reads the texels of an image once. The bytes go when it returns.
@(private="file")
outline_texture :: proc(a:^host.Assets,image:base.Asset_Id,tiles:[2]int,motion:f32,glows:bool) -> (outline:Outline) {
    file:asset.Asset
    if host.assets_file(a,image,asset.KIND_TEXTURE,&file)!=.None {return}
    defer asset.asset_close(&file)
    view,opened:=asset.texture_open(&file,&a.types)
    if opened!=.None || view.info.layers!=1 {return}
    level:=0
    for level+1<len(view.mips) && max(view.mips[level].width,view.mips[level].height)>OUTLINE_LEVEL_MAX {level+=1}
    if asset.texture_decode(&file,&a.types,&view,level,level+1)!=.None {return}
    width,height:=int(view.mips[level].width),int(view.mips[level].height)
    pixels,error:=make([]u8,width*height*4)
    if error!=nil {return}
    defer delete(pixels)
    if !asset.texture_level_rgba8(view.info.format,asset.texture_layer(view,level,0),width,height,pixels) {return}
    return outline_pixels(pixels,width,height,tiles,motion,glows)
}

// The outline of RGBA8 texels, rows from the top, of an image of tiles.
outline_pixels :: proc(pixels:[]u8,width,height:int,tiles:[2]int,motion:f32,glows:bool) -> Outline {
    if len(pixels)!=width*height*4 || tiles.x<1 || tiles.y<1 || width%tiles.x!=0 || height%tiles.y!=0 {return {}}
    side:=[2]int{width/tiles.x,height/tiles.y}
    if side.x==0 || side.y==0 {return {}}
    // The cells a texel reaches along an axis, with the half texel its filter
    // adds and how far the motion of the flipbook takes it.
    reach :: proc(texel,side:int,motion:f32) -> [2]int {
        low:=(f32(texel)-0.5)/f32(side)-motion
        high:=(f32(texel)+1.5)/f32(side)+motion
        return {max(int(math.floor(low*OUTLINE_CELLS)),0),min(int(math.ceil(high*OUTLINE_CELLS)),OUTLINE_CELLS)}
    }
    mask:[OUTLINE_CELLS*OUTLINE_CELLS]u8
    for y in 0..<side.y {
        rows:=reach(y,side.y,motion)
        for x in 0..<side.x {
            shows:=false
            for row in 0..<tiles.y {
                for column in 0..<tiles.x {
                    p:=pixels[((row*side.y+y)*width+column*side.x+x)*4:][:4]
                    shows||=p[3]!=0 && (!glows || p[0]|p[1]|p[2]!=0)
                }
            }
            if !shows {continue}
            columns:=reach(x,side.x,motion)
            for cy in rows[0]..<rows[1] {
                for &cell in mask[cy*OUTLINE_CELLS:][columns[0]:columns[1]] {cell=1}
            }
        }
    }
    polygon,ok:=geom.alpha_polygon(mask[:],OUTLINE_CELLS,OUTLINE_CELLS,max_vertices=OUTLINE_POINTS)
    if !ok {return {}}
    return outline_pack(polygon,f32(side.x)/f32(side.y))
}

// Each point grows out of the corner of the box its two edges cut.
@(private="file")
outline_pack :: proc "contextless" (polygon:geom.Alpha_Polygon,aspect:f32) -> (outline:Outline) {
    if polygon.count<3 {return}
    points,count:=polygon.vertices,polygon.count
    area:f32
    for p,i in points[:count] {
        q:=points[(i+1)%count]
        area+=(p.x*q.y-q.x*p.y)/2
    }
    saved:=1-area/(OUTLINE_CELLS*OUTLINE_CELLS)
    if saved<OUTLINE_SAVED {return}
    outline.count,outline.saved,outline.aspect=u32(count),saved,aspect
    for p,i in points[:count] {
        chord:=points[(i+1)%count]-points[(i+count-1)%count]
        out:=[2]f32{chord.y,-chord.x}
        packed:u32
        for value,axis in p {packed|=(u32(value)|(OUTLINE_OUT if out[axis]>0 else 0))<<(8*uint(axis))}
        outline.points[i/2]|=packed<<(16*uint(i%2))
    }
    return
}
