package terrain

import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "mirai:asset"
import "mirai:core"
import render "mirai:engine/render"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"
import "base:runtime"

// Heightfield chunks at level 0 near the view raise the heights of the
// textures of their layers, as Terrain3D displaces its mesh near the camera.
// Such a chunk is built again with each cell split in 2^detail per side
// (chunk_detail_build), fewer the farther it is, and drawn through a
// deformable copy of that mesh, whose vertices a Geometry pass
// (terrain_displace.comp) moves along their normals once, when it is built or
// what it reads changes. Only what is drawn moves: the collider, the picking
// and the brushes keep the surface of the samples.
//
// The relief is measured from a place that follows the view by steps of
// DISPLACEMENT_STEP of Terrain_Settings.displacement_distance, and fades to
// nothing over the last DISPLACEMENT_FADE of that distance, or of the
// distance of the nearest chunk past DISPLACED_CAPACITY. A chunk is taken a
// step before the relief reaches it, so it comes and goes flat; a step moves
// the relief by a small part of it, and its chunks are written once a step,
// not each frame the view moves.
//
// Two displaced chunks build the side they share at the steps of the coarser
// of their details; a side shared with a chunk that is not displaced keeps
// the samples, and the displacement fades out within a cell of it. A
// displaced chunk shows only while each of its sides agrees with the chunk
// beside it, so no crack opens while a neighbor is built again.

DISPLACEMENT_MAX :: f32(4)   // metres a layer raises its highest texel over its lowest, at most
DISPLACED_CAPACITY :: 64     // chunks displaced at once: the nearest
DISPLACEMENT_CELL :: f32(0.125) // m: how wide the cells of a displaced chunk get near the view, the bumps its textures tell apart
DISPLACEMENT_CELLS :: 256    // on a side of a displaced chunk, the most its own detail gives it
DISPLACED_BUILDS :: 2        // displaced chunks built in a frame
DISPLACEMENT_FADE :: f32(0.5)    // the part of the distance over which the relief fades out
DISPLACEMENT_STEP :: f32(1.0/32) // the part of the distance the place it is measured from moves by

@(private)
Displaced :: struct {
    owner:core.Entity,
    coord:[3]i32,
    entity:core.Entity, // the chunk in the editor, its owner in Play
    extra:int, // one plus the index of the frame instance
    source:base.Asset_Id,
    change:u32,         // of the chunk in its source when it was built
    detail:u8,          // its cells split in 2^detail now
    built:u8,           // and as it was built
    fine:[4]u8,         // the detail of the sides it was built with, 0 for one that keeps the samples
    want:[4]u8,         // those it joins another displaced chunk with now
    mesh:base.Asset_Id, // the generated mesh it was built into
    control:base.Asset_Id, // the texture of its weights (Surface_Maps.control)
    size:[2]int,           // of that map
    rest:render.Mesh_Handle,
    copy:render.Pose_Handle,
    rest_min,rest_max:[3]f32,
    placement:Displace_Placement,
    params:Gpu_Displace, // what its vertices were last written with
    made:u64,            // of the vertex buffer they were written in
    settle:bool,         // written in the frame before: once more, so its motion stops
    distance:f32,
    shown:bool,
    seen:u64,
}

// terrain_displace.comp.slang
@(private)
Gpu_Displace_Layer :: struct {color:u32,scale,height_blend,displacement:f32}
@(private)
Gpu_Displace :: struct {
    written,rest,count,mesh:u32,
    rows:[3][4]f32,
    origin:[4]i32,
    anchor:[4]f32, // where the relief is measured from: in the world, relative to the origin when written
    size:[2]f32,
    reach:[2]f32,  // from where it fades out, to where it is gone, in metres of the world
    fade:f32,
    pinned:u32,
    spacing:f32,
    layer_count:u32,
    control:u32,
    map_size:u32,  // texels across and, from bit 16, down
    pad:[2]u32,
    layers:[LAYERS_MAX]Gpu_Displace_Layer,
}
#assert(size_of(Gpu_Displace)==656)

@(storage,life="host")
Terrain_Displacement :: struct {
    displaced:[DISPLACED_CAPACITY]Displaced,
    candidates:[2*DISPLACED_CAPACITY]Displace_Candidate,
    jobs:[DISPLACED_CAPACITY]Gpu_Displace,     // of this frame; rest holds the row of displaced until the pass is recorded
    job_count:int,
    frame:u64,
    pipeline:render.Pipeline,
    building:Chunk_Mesh,
    ready:bool,
    assets:^host.Assets,
}

// The copies go with the renderer.
terrain_displacement_free :: proc(d:^Terrain_Displacement) {
    for &entry in d.displaced {
        if d.assets==nil {continue}
        if entry.mesh!={} {host.assets_mesh_release(d.assets,entry.mesh)}
        if entry.control!={} {host.assets_texture_release(d.assets,entry.control)}
    }
    if d.ready {chunk_mesh_destroy(&d.building)}
    d^={}
}

// Its entity draws its own mesh again, and its meshes go.
@(private)
displaced_release :: proc(assets:^host.Assets,renderer:^render.Renderer,poses:^render.Posed_Meshes,entry:^Displaced) {
    displaced_unbuild(assets,renderer,poses,entry)
    entry^={}
}

@(private)
displaced_unbuild :: proc(
    assets:^host.Assets,renderer:^render.Renderer,poses:^render.Posed_Meshes,entry:^Displaced,
) {
    if entry.extra==0 {render.posed_drop(poses,entry.entity)}
    if entry.copy!=0 {render.pose_remove(renderer,entry.copy)}
    if entry.mesh!={} {host.assets_mesh_release(assets,entry.mesh)}
    if entry.control!={} {host.assets_texture_release(assets,entry.control)}
    entry.mesh,entry.control,entry.copy={},{},0
}

// The most a layer of a source raises or lowers a vertex.
@(private)
source_displacement :: proc "contextless" (s:^Source) -> (reach:f32) {
    if s.kind!=.Heightfield {return 0}
    for layer in s.layers[:min(s.layer_count,LAYERS_MAX)] {reach=max(reach,layer.displacement*0.5)}
    return
}

// The detail of a displaced chunk at distance of the place the relief is
// measured from: the finest in the nearest quarter of the distance, one less
// each time it doubles, at least 1.
@(private)
displaced_detail :: proc "contextless" (finest:u8,near,distance:f32) -> u8 {
    band:=max(distance*0.25,1e-3)
    fewer:=near>band?int(math.log2(near/band))+1:0
    return u8(clamp(int(finest)-fewer,1,int(finest)))
}

// The finest detail of the displaced chunks of a source: that of the settings, or without one, the splits
// that take its cells to DISPLACEMENT_CELL, within DISPLACEMENT_CELLS a side.
@(private)
displacement_detail_of :: proc "contextless" (detail:u32,cell:f32,chunk_cells:u32) -> u8 {
    if detail>0 {return u8(min(detail,DISPLACEMENT_DETAIL_MAX))}
    splits:=u32(1)
    for splits<DISPLACEMENT_DETAIL_MAX && cell/f32(u32(1)<<splits)>DISPLACEMENT_CELL && chunk_cells<<(splits+1)<=DISPLACEMENT_CELLS {splits+=1}
    return u8(splits)
}
@(private) DISPLACEMENT_DETAIL_MAX :: 4

@(private)
Displace_Placement :: struct {anchor:mm.Vec3,world:mm.Mat4}

@(private)
Displace_Candidate :: struct {
    entity,owner:core.Entity,
    extra:int,
    coord:[3]i32,
    source:base.Asset_Id,
    distance:f32,
    placement:Displace_Placement,
}

@(step="render",loops="game editor",before="render_sync")
terrain_displace :: proc(
    d:^Terrain_Displacement,data:core.Ref(Terrain_Data),settings:Terrain_Settings,terrains:^core.Table(Terrain,.Read),chunks:^core.Table(Terrain_Chunk,.Read),
    meshes:^core.Table(render.Mesh_Renderer,.Read),generated:^core.Table(render.Generated_Mesh,.Read),worlds:^core.Table(core.World_Transform,.Read),parents:^core.Table(core.Parent,.Read),hidden:^core.Table(render.Hidden,.Read),
    locals:^core.Table(core.Transform,.Read),cameras:^core.Table(render.Camera,.Read),
    draws:core.Ref(render.Draw_Transforms),visual:core.Ref(Terrain_Visual),app:^host.App,
    offsets:^core.Table(render.Draw_Offset,.Read),assets:^host.Assets,renderer:^render.Renderer,allocator:runtime.Allocator,frame:core.Frame_Time,view:core.View,poses:^render.Posed_Meshes,
) {
    if renderer==nil || assets==nil {return}
    d.assets=assets
    d.frame+=1
    d.job_count=0
    if !d.ready {chunk_mesh_init(&d.building,allocator);d.ready=true}
    distance:=settings.displacement_distance
    d.pipeline=distance>0?render.stage_pipeline(renderer,{stage=.Geometry,shader="terrain_displace",name="terrain displace"}):0
    // Where the relief is measured from: the view, by steps, so it moves seldom.
    step:=max(distance*DISPLACEMENT_STEP,1e-3)
    anchor:=linalg.round(view.position/step)*step
    reach:=distance
    // The chunks within the distance, nearest first.
    // Keep one more than can be drawn: it sets the distance where relief fades out.
    nearer :: proc(a,b:Displace_Candidate) -> bool {return a.distance<b.distance}
    room:=d.candidates[:]
    candidates:=room[:0]
    source_data:=data.ptr
    count:=core.count(chunks)
    if visual.ptr!=nil && len(visual.draws)>0 {source_data,count=&visual.data,len(visual.draws)}
    if d.pipeline!=0 {
        for row in 0..<count {
            e:core.Entity
            chunk:Terrain_Chunk
            origin:mm.Vec3
            extra:=0
            if source_data!=data.ptr {
                draw:=&visual.draws[row]
                chunk,e,origin,extra=draw.chunk,draw.chunk.owner,draw.mesh.origin,draw.index+1
            } else {
                chunk,e=core.at(chunks,row),core.entity_at(chunks,row)
                if _,shown:=render.mesh_of(meshes,generated,e,origin=&origin);!shown {continue}
            }
            if chunk.depth!=0 || chunk.lod.level!=0 || chunk.joined {continue}
            marker,found:=core.get(terrains,chunk.owner)
            if !found {continue}
            entry:=data_find(source_data,marker.source)
            if entry==nil || source_displacement(&entry.source)<=0 {continue}
            world,placed:=core.get(worlds,e)
            if !placed {continue}
            eye,m:=render.instance_place(world,frame,offsets,parents,worlds,locals,cameras,e,
                draws,origin)
            near:=chunk_view_distance(&entry.source,chunk.coord,m,anchor-eye)
            if near>distance+step {continue}
            if len(candidates)==len(room) {
                slice.sort_by(candidates,nearer)
                candidates=candidates[:DISPLACED_CAPACITY+1]
            }
            room[len(candidates)]={e,chunk.owner,extra,chunk.coord,marker.source,near,{eye,m}}
            candidates=room[:len(candidates)+1]
        }
        slice.sort_by(candidates,nearer)
        if len(candidates)>DISPLACED_CAPACITY {reach=candidates[DISPLACED_CAPACITY].distance}
    }
    kept:=candidates[:min(len(candidates),DISPLACED_CAPACITY)]
    for &candidate in kept {
        if item:=displaced_find(d,candidate.owner,candidate.coord);item!=nil &&
           item.entity==candidate.entity && item.source==candidate.source {item.seen=d.frame}
    }
    for &item in d.displaced {if item.entity!=core.NONE && item.seen!=d.frame {displaced_release(assets,renderer,poses,&item)}}
    for &candidate in kept {
        item:=displaced_find(d,candidate.owner,candidate.coord)
        if item==nil {
            for &free in d.displaced {if free.entity==core.NONE {item=&free;break}}
            if item==nil {continue}
            item.entity,item.owner,item.coord=candidate.entity,candidate.owner,candidate.coord
        }
        item.extra=candidate.extra
        item.source,item.distance,item.seen=candidate.source,candidate.distance,d.frame
        if entry:=data_find(source_data,candidate.source);entry!=nil {
            finest:=displacement_detail_of(settings.displacement_detail,entry.source.cell,entry.source.chunk_cells)
            item.detail=displaced_detail(finest,candidate.distance,distance)
        }
        if item.placement!=candidate.placement {
            item.placement=candidate.placement
            item.params={}
        }
    }
    // Each side joins another displaced chunk of its terrain at the coarser of their details, or keeps the samples.
    for &item in d.displaced {
        if item.entity==core.NONE {continue}
        for side in 0..<4 {
            neighbor:=displaced_find(d,item.owner,item.coord+SIDE_STEPS[side])
            item.want[side]=neighbor!=nil?min(item.detail,neighbor.detail):0
        }
    }
    builds:=0
    for &item in d.displaced {
        if item.entity==core.NONE {continue}
        entry:=data_find(source_data,item.source)
        if entry==nil {continue}
        index:=chunk_index(&entry.source,item.coord)
        if index<0 || index>=len(entry.versions) {continue}
        if item.mesh!={} && item.change==entry.versions[index] && item.built==item.detail && item.fine==item.want {continue}
        if builds>=DISPLACED_BUILDS {continue}
        builds+=1
        displaced_unbuild(assets,renderer,poses,&item)
        item.params={}
        item.rest,item.made,item.settle=0,0,false
        if !chunk_detail_build(&entry.source,item.coord,{},item.detail,item.want,&d.building) || !chunk_render_prepare(&d.building,host.assets_limits(assets)) {continue}
        mesh,ok:=chunk_publish(assets,&d.building)
        if !ok {continue}
        m:=&d.building.maps
        control,made:=host.assets_texture_generate(assets,mem.slice_to_bytes(m.control[:]),m.size.x,m.size.y,false,"terrain displaced control",texels=true)
        if !made {host.assets_mesh_release(assets,mesh);continue}
        item.mesh,item.control,item.size,item.change,item.built,item.fine=mesh,control,m.size,entry.versions[index],item.detail,item.want
    }
    for &item in d.displaced {item.shown=item.entity!=core.NONE && item.mesh!={} && item.fine==item.want && item.built==item.detail}
    // A chunk whose side was built for a neighbor that does not show displaced at that detail waits.
    for changed:=true;changed; {
        changed=false
        for &item in d.displaced {
            if !item.shown {continue}
            for side in 0..<4 {
                if item.fine[side]==0 {continue}
                neighbor:=displaced_find(d,item.owner,item.coord+SIDE_STEPS[side])
                if neighbor==nil || !neighbor.shown || neighbor.fine[side~1]!=item.fine[side] {item.shown,changed=false,true;break}
            }
        }
    }
    made:=render.vertices_made(renderer)
    for &item,at in d.displaced {
        if item.entity==core.NONE {continue}
        e:=item.entity
        entry:=data_find(source_data,item.source)
        rest:=host.assets_mesh(assets,item.mesh)
        // One not shown draws the mesh of its entity.
        if !item.shown || entry==nil || rest==nil || rest.handle==host.ASSETS_MESH_NONE || render.is_hidden(hidden,parents,e) {
            if item.extra==0 {render.posed_drop(poses,e)}
            continue
        }
        if item.copy==0 || item.rest!=rest.handle {
            if item.copy!=0 {
                if item.extra==0 {render.posed_drop(poses,e)}
                render.pose_remove(renderer,item.copy)
                item.copy=0
            }
            low,high,known:=render.mesh_bounds(renderer,rest.handle)
            if !known {continue}
            copy,created:=render.deformable_create(renderer,rest.handle)
            if !created {continue}
            item.params={}
            item.rest,item.copy,item.rest_min,item.rest_max,item.made=rest.handle,copy,low,high,0
        }
        finest:=displacement_detail_of(settings.displacement_detail,entry.source.cell,entry.source.chunk_cells)
        params:=displace_params(renderer,assets,&entry.source,&item,finest,anchor,reach)
        if params!=item.params || made!=item.made || item.settle {
            m:=item.placement.world
            stretch:=linalg.length(mm.Vec3{m[0,1],m[1,1],m[2,1]})
            lift:=source_displacement(&entry.source)/max(stretch,1e-6)
            if render.deformable_update(renderer,item.copy,item.rest_min-lift,item.rest_max+lift) {
                item.settle=params!=item.params || made!=item.made
                item.params=params
                item.made=made
                params.rest=u32(at)
                d.jobs[d.job_count]=params
                d.job_count+=1
            } else {if item.extra==0 {render.posed_drop(poses,e)};continue}
        }
        if item.extra>0 {
            instance:=&app.extras.instances[item.extra-1]
            instance.pose,instance.mesh=item.copy,item.rest
        } else if !render.posed_set(poses,e,{pose=item.copy,source=item.rest,replace_source=true}) {
            render.posed_drop(poses,e)
        }
    }
    if d.job_count>0 {render.frame_node(renderer,{stage=.Geometry,name="terrain displace",record=terrain_displace_record,user=d})}
}

// -X, +X, -Z, +Z: side ~ 1 is the one across.
@(private,rodata)
SIDE_STEPS:=[4][3]i32{{-1,0,0},{1,0,0},{0,0,-1},{0,0,1}}

@(private)
displaced_find :: proc(d:^Terrain_Displacement,owner:core.Entity,coord:[3]i32) -> ^Displaced {
    for &item in d.displaced {if item.entity!=core.NONE && item.owner==owner && item.coord==coord {return &item}}
    return nil
}

// How far a place of the world is from the box of a chunk, in metres of the world.
@(private)
chunk_view_distance :: proc "contextless" (s:^Source,coord:[3]i32,world:matrix[4,4]f32,eye:[3]f32) -> f32 {
    inverse:=linalg.inverse(world)
    local:=(inverse*[4]f32{eye.x,eye.y,eye.z,1}).xyz
    size:=f32(s.chunk_cells)*s.cell
    low,high,_:=chunk_region(s,coord)
    bottom,top:=source_point(s,low).y,source_point(s,low).y
    for z in low.z..=high.z {for x in low.x..=high.x {h:=grid_get(&s.field,x,z);bottom,top=min(bottom,h),max(top,h)}}
    lift:=source_displacement(s)
    nearest:=[3]f32{clamp(local.x,0,size),clamp(local.y,bottom-lift,top+lift),clamp(local.z,0,size)}
    return linalg.length((world*[4]f32{nearest.x,nearest.y,nearest.z,1}).xyz-eye)
}

// What the vertices of a displaced chunk are written with, but where they
// are in the pool and in the world, which the pass gives. The level of the
// textures follows the vertices of the finest detail, so chunks of other
// details read the same heights where they meet.
@(private)
displace_params :: proc(renderer:^render.Renderer,a:^host.Assets,s:^Source,item:^Displaced,finest:u8,anchor:[3]f32,reach:f32) -> (p:Gpu_Displace) {
    size:=f32(s.chunk_cells)*s.cell
    p.size,p.fade=size,s.cell
    p.spacing=s.cell/f32(int(1)<<finest)
    p.anchor={anchor.x,anchor.y,anchor.z,0}
    p.reach={reach*(1-DISPLACEMENT_FADE),reach}
    for side in 0..<4 {if item.fine[side]==0 {p.pinned|=1<<uint(side)}}
    p.control=max(u32)
    if texture:=host.assets_texture(a,item.control);texture!=nil && !texture.failed && texture.handle!=0 {p.control=render.texture_index(texture.handle)}
    p.map_size=u32(item.size.x)|u32(item.size.y)<<16
    p.layer_count=min(s.layer_count,LAYERS_MAX)
    for i in 0..<int(p.layer_count) {
        layer:=s.layers[i]
        color:=max(u32)
        if material:=host.assets_material(a,layer.material);material!=nil && !material.failed {
            maps:=asset.material_maps(&material.info.maps)
            if texture:=host.assets_texture(a,maps[.Base_Color].texture);texture!=nil && !texture.failed && texture.handle!=0 {
                color=render.texture_index(texture.handle)
                // The level layer_height reads.
                level:=math.log2(max(p.spacing*layer_scale(layer.tiling)*f32(max(texture.width,texture.height)),1))
                render.texture_demand(renderer,texture.handle,u8(level))
            }
        }
        p.layers[i]={color,layer_scale(layer.tiling),layer.height_blend,layer.displacement}
    }
    return
}

@(private)
terrain_displace_record :: proc(pass:^render.Pass,user:rawptr) {
    d:=cast(^Terrain_Displacement)user
    if !render.pass_vertices_begin(pass,"terrain displace") {return}
    bound:=false
    for &job in d.jobs[:d.job_count] {
        item:=&d.displaced[job.rest]
        written,rest,count,mesh,known:=render.pass_deformable(pass,item.copy)
        if !known {continue}
        if !bound {render.pass_pipeline(pass,d.pipeline);bound=true}
        world:=render.origin_matrix(item.placement.world,pass.origin-item.placement.anchor)
        for row in 0..<3 {job.rows[row]={world[row,0],world[row,1],world[row,2],world[row,3]}}
        steps:=pass.origin/render.ORIGIN_STEP
        job.origin={i32(steps.x),i32(steps.y),i32(steps.z),0}
        anchor:=render.origin_point(job.anchor.xyz,pass.origin)
        job.anchor={anchor.x,anchor.y,anchor.z,0}
        job.written,job.rest,job.count,job.mesh=written,rest,count,mesh
        if render.pass_params(pass,&job,size_of(Gpu_Displace)) {render.pass_dispatch(pass,(count+63)/64)}
    }
}
