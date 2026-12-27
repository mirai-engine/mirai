package decals

import "core:slice"
import "mirai:asset"
import "mirai:core"
import render "mirai:engine/render"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"

// The box is that of the entity: its sides are its scale. The image lies
// across the local Y axis, facing up it. It changes the surface under it as a
// material of Alpha_Mode.Decal does, before the surface is lit: what it
// writes, by its coverage (the alpha of its color and image, by its fade).
@(component,description="Projects a material along local Y inside the entity's box.")
Decal :: struct {
    color:[4]f32 `mirai:"color"`,    // multiplies the image; its alpha is the opacity
    texture:base.Asset_Id,           // a color image with alpha; none: the plain color
    emission:[3]f32 `mirai:"color"`, // what the surface emits under it, with Emission in writes: a luminance, nits
    fade:f32 `mirai:"min=0,max=1"`,  // facing below which the decal fades; 0 disables the fade
    order:i32,                       // of two decals over each other, the higher one is on top
    normal_map:base.Asset_Id,        // with Normal in writes: turns the normal of the surface, x along local X and y along local Z
    writes:asset.Decal_Writes,       // what it changes of the surface: Surface gives it roughness, metallic and an occlusion of 1; none: what its other fields say (decal_writes)
    roughness:f32 `mirai:"min=0,max=1"`,
    metallic:f32 `mirai:"min=0,max=1"`,
}

DECAL_DEFAULT :: Decal{color={1,1,1,1},fade=0.35}

// What a decal changes of the surface: its writes, or without any, what its fields give a value to. The
// alpha of the color is the opacity of all it writes, so it names no channel. One with no value in any is
// a plain white one. A smooth surface of no metal is what those fields start at: only writes asks for it.
decal_writes :: proc "contextless" (d:Decal) -> (writes:asset.Decal_Writes) {
    if d.writes!={} {return d.writes&asset.DECAL_WRITES_ALL}
    if d.texture!={} || d.color.rgb!={1,1,1} {writes+={.Color}}
    if d.normal_map!={} {writes+={.Normal}}
    if d.roughness>0 || d.metallic>0 {writes+={.Surface}}
    if d.emission!={} {writes+={.Emission}}
    return writes!={}?writes:{.Color}
}

@(private)
Sorted :: struct {order:i32,entity:core.Entity,row:int}

// The decals of the frame as the renderer takes them: as many as the world
// has, the lower ones first.
@(storage,life="host")
Decals_Gpu :: struct {
    items:[dynamic]render.Projected_Decal,
    sorted:[dynamic]Sorted,
}

decals_gpu_free :: proc(state:^Decals_Gpu) {
    if state==nil {return}
    delete(state.items)
    delete(state.sorted)
    state^={}
}

// The decals of the world into the frame, the lower ones first. Each view of
// it draws those its frustum meets.
@(step="render",loops="game editor",after="render_sync")
decals_render :: proc(
    state:^Decals_Gpu,decals:^core.Table(Decal,.Read),
    worlds:^core.Table(core.World_Transform,.Read),hidden:^core.Table(render.Hidden,.Read),
    parents:^core.Table(core.Parent,.Read),assets:^host.Assets,renderer:^render.Renderer,
) {
    clear(&state.items)
    clear(&state.sorted)
    if assets==nil || core.count(decals)==0 {return}
    for row in 0..<core.count(decals) {
        e:=core.entity_at(decals,row)
        if !core.has(worlds,e) || render.is_hidden(hidden,parents,e) {continue}
        if _,error:=append(&state.sorted,Sorted{core.at(decals,row).order,e,row});error!=nil {break}
    }
    slice.sort_by(state.sorted[:],proc(a,b:Sorted) -> bool {
        return a.order<b.order || (a.order==b.order &&
            core.entity_index(a.entity)<core.entity_index(b.entity))
    })
    for item in state.sorted {
        decal:=core.at(decals,item.row)
        world,_:=core.get(worlds,item.entity)
        entry:=decal_projected(decal,world.transform,decal_texture(assets,decal.texture),decal_texture(assets,decal.normal_map))
        if entry.writes=={} {continue}
        if _,error:=append(&state.items,entry);error!=nil {break}
    }
    host.assets_commit(assets)
    render.frame_projected_decals(renderer,state.items[:])
}

// A decal where it is, with its images in the texture table (max(u32): none). It writes
// nothing in a box without volume, nor a normal without its map.
@(private)
decal_projected :: proc(d:Decal,place:mm.Transform,texture,normal_map:u32) -> (p:render.Projected_Decal) {
    writes:=decal_writes(d)
    if normal_map==max(u32) {writes-={.Normal}}
    if !(abs(place.scale.x*place.scale.y*place.scale.z)>=1e-12) {writes={}}
    return {
        to_world=mm.transform_matrix(place),color=d.color,emission=d.emission,fade=d.fade,
        texture=texture,normal_map=normal_map,
        roughness=clamp(d.roughness,0,1),metallic=clamp(d.metallic,0,1),writes=writes,
    }
}

@(private)
decal_texture :: proc(assets:^host.Assets,id:base.Asset_Id) -> u32 {
    if id=={} {return max(u32)}
    texture:=host.assets_texture_image(assets,id)
    if texture==nil || texture.handle==0 || texture.failed {return max(u32)}
    return render.texture_index(texture.handle)
}
