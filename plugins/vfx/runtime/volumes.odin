package vfx

import "core:math"
import "core:math/linalg"
import "core:slice"
import erender "mirai:engine/render"
import mm "mirai:std/math"

// The largest cell that can meet this box. A slice starting at depth d is
// (d + scale) * (ratio - 1) deep (media_grid.slang). Bound that along the
// longest ray of the view, and the footprint across it at the farthest face.
@(private)
volume_resolved :: proc(camera:erender.Pass_Camera,aspect:f32,grid:erender.Media_Grid,low,high:[3]f32,cell:f32) -> bool {
    if camera.projection==.Custom || !(aspect>0) || min(grid.cells.x,grid.cells.y,grid.cells.z)==0 ||
       !(grid.scale>0) || !(cell>0) {return false}
    forward:=linalg.normalize(camera.forward)
    center:=linalg.dot((low+high)*0.5,forward)
    half:=linalg.dot((high-low)*0.5,linalg.abs(forward))
    far:=center+half
    // The march clips at the near and far planes. The view integrates
    // from zero and out to the sky, including cells behind a finite far.
    if !(center-half>=max(camera.near,0.001) && far<=grid.distance) ||
       camera.far>0 && far>camera.far {return false}
    ratio:=math.pow(1+grid.distance/grid.scale,1/f32(grid.cells.z))
    along:=(far+grid.scale)*(ratio-1)
    height:=camera.height
    if camera.projection==.Perspective {
        slope:=math.tan(camera.fov_y*(math.PI/360))
        edge:=([2]f32{aspect,1}*slope)*(1+linalg.abs(camera.shift))
        along*=math.sqrt(1+linalg.dot(edge,edge))
        height=2*slope*min(far+along,grid.distance)
    }
    return height>0 && max(along,height/f32(grid.cells.y),height*aspect/f32(grid.cells.x))<=cell
}

// The grid of this view may leave some of these to the local march if it
// runs out of room, or all of them if it cannot make its passes.
@(private)
volumes_offer :: proc(sync:^Particle_Sync,pass:^erender.Pass) {
    grid:=erender.stage_media_grid(pass)
    if grid.cells.x==0 || pass.height==0 {return}
    frustum:=mm.frustum_from_matrix(pass.view_projection)
    buffer,base:=world_buffer(sync),grids_base(sync)
    for &entry,i in sync.grids.entries {
        if !entry.has_volume {continue}
        low:=erender.origin_cell(entry.first,f64(entry.cell_size),pass.origin)
        high:=low+[3]f32{f32(entry.cells.x),f32(entry.cells.y),f32(entry.cells.z)}*entry.cell_size
        a,b:=low-pass.camera.position,high-pass.camera.position
        if !mm.frustum_overlaps_aabb(frustum,{a,b}) ||
           !volume_resolved(pass.camera,f32(pass.width)/f32(pass.height),grid,a,b,entry.cell_size) {continue}
        v:=entry.volume
        erender.pass_media_field(pass,buffer,{
            id=u32(i),cells=entry.cells,phase=grid_phase(entry.first,entry.cells),layers=entry.layers,
            offset=base+entry.offset,parity=base+u32(i)*4,corner=low,cell_size=entry.cell_size,
            density=max(v.density,0),anisotropy=clamp(v.anisotropy,-0.95,0.95),albedo=v.albedo,emission=v.emission,
        })
    }
}

// The light of the volumes that need a march, once per world and frame.
@(private)
volumes_light :: proc(sync:^Particle_Sync,pass:^erender.Pass,at,cells,count:u32) -> bool {
    erender.pass_timestamp(pass,"particle volume light")
    erender.pass_pipeline(pass,sync.pipelines.volume_light)
    params:=Simulate_Params{count=cells,stage=at}
    if !erender.pass_params(pass,&params,size_of(params)) {return false}
    erender.pass_dispatch(pass,groups(cells,64),count)
    return true
}

// The media of the volumes, marched from the camera to the scene behind them.
@(private)
particles_volumes :: proc(pass:^erender.Pass,user:rawptr) {
    sync:=cast(^Particle_Sync)user
    pool:=&sync.pool
    if pass.world!=sync.world || pool.volume_count==0 || !pool_drawable(pass,sync) {return}
    draws:[GRID_CAPACITY]Pool_Draw
    count,index:=0,u32(0)
    buffer,shared:=erender.pass_media_fields(pass)
    if len(shared)>0 && buffer!=world_buffer(sync) {shared=nil}
    bound:=false
    frustum:=mm.frustum_from_matrix(pass.view_projection)
    for &entry,i in sync.grids.entries {
        if !entry.has_volume {continue}
        at:=pool.volumes_at+index*size_of(Gpu_Volume)
        index+=1
        if len(shared)>0 && shared[0].id==u32(i) {shared=shared[1:];continue}
        low:=erender.origin_cell(entry.first,f64(entry.cell_size),pass.origin)
        high:=low+[3]f32{f32(entry.cells.x),f32(entry.cells.y),f32(entry.cells.z)}*entry.cell_size
        low-=pass.camera.position
        high-=pass.camera.position
        if !mm.frustum_overlaps_aabb(frustum,{low,high}) {continue}
        if !entry.lit {
            if !bound {pool_bind_frame(pass,sync);bound=true}
            if !volumes_light(sync,pass,at,grid_cells(entry.cells),1) {continue}
            entry.lit=true
        }
        draws[count]={at,linalg.dot((low+high)*0.5,pass.camera.forward)}
        count+=1
    }
    if count==0 {return}
    slice.sort_by(draws[:count],proc(a,b:Pool_Draw) -> bool {return a.distance>b.distance})
    media:=erender.pass_media(pass,MEDIA_SLOT)
    erender.pass_blend_begin(pass,"particle volumes")
    pool_bind_frame(pass,sync)
    erender.pass_resource(pass,7,.Opaque_Depth)
    erender.pass_resource(pass,8,.Water_Depth)
    erender.pass_pipeline(pass,sync.pipelines.volume)
    Params :: struct {volume,pass:u32,pad:[2]u32,media:erender.Media_Grid}
    for draw in draws[:count] {
        params:=Params{volume=draw.slot,pass=u32(pass.glass),media=media}
        erender.pass_params(pass,&params,size_of(params))
        erender.pass_draw(pass,36)
    }
    erender.pass_end(pass)
}
