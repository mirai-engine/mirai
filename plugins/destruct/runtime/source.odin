package destruct

import "mirai:asset"
import render "mirai:engine/render"
import "mirai:host"
import "mirai:std/geom"

@(private)
prepare_authored :: proc(assets:^host.Assets,p:^Prepared,d:Destructible,static:render.Mesh_Renderer,scale:[3]f32,interior:u32) -> bool {
    file:asset.Asset
    if host.assets_file(assets,d.fracture,FRACTURE_KIND,&file)!=.None {return false}
    defer asset.asset_close(&file)
    view,error:=fracture_view(&file,&assets.types)
    if error!=.None {return false}
    if view.info.source_mesh!={} && view.info.source_mesh!=static.mesh {return false}
    f:=&p.fracture
    if fracture_geometry(view,f,scale)!=.None {return false}
    if reserve(&p.anchors,len(view.pieces))!=nil || reserve(&p.connection_strength,len(view.connections))!=nil {return false}
    for piece in view.pieces {append(&p.anchors,piece.anchor)}
    for connection in view.connections {append(&p.connection_strength,connection.strength)}
    p.desc.lo,p.desc.hi=geom.mesh_bounds(f.mesh.positions[:])
    p.interior=interior
    p.key={pieces=d.pieces,seed=d.seed,pattern=d.pattern,mesh=static.mesh,fracture=d.fracture,shape=static.shape,scale=scale,interior=interior}
    return true
}
