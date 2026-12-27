package destruct

import "mirai:asset"
import "mirai:host"
import physics "plugins:physics/runtime"
import "mirai:std/base"
import "core:math/linalg"
import "mirai:std/geom"
import mm "mirai:std/math"

// A .fracture: the pieces of a mesh and the bonds between them, authored or baked.

Fracture_Info :: struct {source_mesh:base.Asset_Id}

Fracture_Piece :: struct {
    first_vertex,vertex_count,first_index,index_count:u32,
    anchor:bool,
}

Fracture_Connection :: struct {
    a,b:u32,
    area:f32, // m2 of face the two pieces share
    strength:f32, // m/s: speed change the bond carries before it breaks; 0 takes the Destructible's strength
}

Fracture_Desc :: struct {
    id:base.Asset_Id,
    source_mesh:base.Asset_Id,
    vertices:[]asset.Vertex,
    indices:[]u32, // local to the piece
    pieces:[]Fracture_Piece,
    connections:[]Fracture_Connection,
}

Fracture_View :: struct {
    info:^Fracture_Info,
    vertices:[]asset.Vertex,
    indices:[]u32,
    pieces:[]Fracture_Piece,
    connections:[]Fracture_Connection,
}

fracture_check :: proc(view:Fracture_View) -> bool {
    if view.info==nil || len(view.pieces)==0 {return false}
    vertices,indices:u64
    for piece in view.pieces {
        if u64(piece.first_vertex)!=vertices || u64(piece.first_index)!=indices || piece.vertex_count<4 || piece.index_count<12 || piece.index_count%3!=0 {return false}
        vertices+=u64(piece.vertex_count)
        indices+=u64(piece.index_count)
        if vertices>u64(len(view.vertices)) || indices>u64(len(view.indices)) {return false}
        points,error:=make([][3]f32,int(piece.vertex_count))
        if error!=nil {return false}
        valid:=true
        for vertex,at in view.vertices[piece.first_vertex:][:piece.vertex_count] {
            points[at]=vertex.position
            valid=valid && asset.finite(vertex.position.x,vertex.position.y,vertex.position.z,vertex.uv.x,vertex.uv.y,vertex.uv1.x,vertex.uv1.y) && vertex.material<asset.MESH_MAX_SLOTS
        }
        local:=view.indices[piece.first_index:][:piece.index_count]
        for index in local {valid=valid && index<piece.vertex_count}
        if valid {valid=geom.mesh_is_closed(points,local) && physics.breakable_piece_convex(points,local)}
        delete(points)
        if !valid {return false}
    }
    if vertices!=u64(len(view.vertices)) || indices!=u64(len(view.indices)) {return false}
    for connection,at in view.connections {
        if connection.a>=connection.b || int(connection.b)>=len(view.pieces) || !(connection.area>0) || connection.strength<0 || !asset.finite(connection.area,connection.strength) {return false}
        if at>0 {
            prior:=view.connections[at-1]
            if connection.a<prior.a || connection.a==prior.a && connection.b<=prior.b {return false}
        }
    }
    return true
}

// tangents, when given, takes those of the vertices, with the sign of the bitangent in w.
fracture_geometry :: proc(view:Fracture_View,out:^geom.Fracture,scale:=[3]f32{1,1,1},tangents:^[dynamic][4]f32=nil) -> asset.Error {
    if out==nil || !fracture_check(view) {return .Invalid}
    for axis in scale {if !(axis>0) || !asset.finite(axis) {return .Invalid}}
    mesh:=&out.mesh
    if reserve(&mesh.positions,len(view.vertices))!=nil || reserve(&mesh.normals,len(view.vertices))!=nil ||
       reserve(&mesh.uvs,len(view.vertices))!=nil || reserve(&mesh.colors,len(view.vertices))!=nil ||
       reserve(&mesh.indices,len(view.indices))!=nil || reserve(&mesh.materials,len(view.indices)/3)!=nil ||
       tangents!=nil && reserve(tangents,len(view.vertices))!=nil || reserve(&out.pieces,len(view.pieces))!=nil || reserve(&out.connections,len(view.connections))!=nil {return .Out_Of_Memory}
    geom.mesh_buffer_clear(mesh);clear(&out.pieces);clear(&out.connections)
    for vertex in view.vertices {
        append(&mesh.positions,vertex.position*scale)
        append(&mesh.normals,linalg.normalize0(mm.normal_unpack(vertex.normal)/scale))
        append(&mesh.uvs,vertex.uv);append(&mesh.colors,mm.rgba8_unpack(vertex.color))
        if tangents!=nil {
            // It lies on the surface, so it stretches with it; the normal, by the inverse, stays across it.
            tangent,sign:=mm.tangent_unpack(vertex.tangent)
            stretched:=linalg.normalize0(tangent*scale)
            append(tangents,[4]f32{stretched.x,stretched.y,stretched.z,sign})
        }
    }
    append(&mesh.indices,..view.indices)
    for piece,at in view.pieces {
        positions:=mesh.positions[piece.first_vertex:][:piece.vertex_count]
        indices:=mesh.indices[piece.first_index:][:piece.index_count]
        mass:=geom.mesh_mass_properties(positions,indices)
        append(&out.pieces,geom.Fracture_Piece{site=u32(at),first_vertex=piece.first_vertex,vertex_count=piece.vertex_count,
            first_index=piece.first_index,index_count=piece.index_count,volume=abs(mass.volume),center=mass.center})
        for triangle in 0..<len(indices)/3 {append(&mesh.materials,view.vertices[piece.first_vertex+indices[triangle*3]].material)}
    }
    area_scale:=max(scale.x*scale.y,scale.x*scale.z,scale.y*scale.z)
    for connection in view.connections {append(&out.connections,geom.Fracture_Connection{connection.a,connection.b,connection.area*area_scale})}
    return .None
}

fracture_document :: proc(doc:^asset.Document,types:^asset.Types,desc:Fracture_Desc,allocator:=context.allocator) -> asset.Error {
    info:=Fracture_Info{desc.source_mesh}
    view:=Fracture_View{info=&info,vertices=desc.vertices,indices=desc.indices,pieces=desc.pieces,connections=desc.connections}
    if !fracture_check(view) {return .Invalid}
    asset.document_init(doc,FRACTURE_KIND,desc.id,allocator)
    doc.kind_version=FRACTURE_VERSION
    error:=fracture_tables(doc,types,view)
    if error!=.None {asset.document_destroy(doc)}
    return error
}

@(private="file")
fracture_tables :: proc(doc:^asset.Document,types:^asset.Types,view:Fracture_View) -> asset.Error {
    asset.document_put_row(doc,types,"fracture",view.info) or_return
    asset.document_put(doc,types,"pieces",view.pieces) or_return
    asset.document_put(doc,types,"connections",view.connections) or_return
    asset.document_put(doc,types,"vertices",view.vertices,{.Bulk},asset.MESH_BULK_ALIGNMENT) or_return
    asset.document_put(doc,types,"indices",view.indices,{.Bulk},asset.MESH_BULK_ALIGNMENT) or_return
    return .None
}

fracture_save :: proc(path:string,types:^asset.Types,desc:Fracture_Desc,allocator:=context.allocator) -> asset.Error {
    doc:asset.Document
    fracture_document(&doc,types,desc,allocator) or_return
    defer asset.document_destroy(&doc)
    return asset.document_save(&doc,path)
}

// How many pieces and connections a .fracture has, without looking at its geometry; none when it does not open.
fracture_size :: proc(assets:^host.Assets,types:^asset.Types,id:base.Asset_Id) -> (pieces,connections:int) {
    file:asset.Asset
    if host.assets_file(assets,id,FRACTURE_KIND,&file)!=.None {return}
    defer asset.asset_close(&file)
    if asset.kind_check(&file,FRACTURE_KIND,FRACTURE_VERSION)!=.None {return}
    piece_rows,_:=asset.asset_rows(&file,types,"pieces","",Fracture_Piece)
    connection_rows,_:=asset.asset_rows(&file,types,"connections","",Fracture_Connection)
    return len(piece_rows),len(connection_rows)
}

fracture_view :: proc(a:^asset.Asset,types:^asset.Types) -> (view:Fracture_View,error:asset.Error) {
    asset.kind_check(a,FRACTURE_KIND,FRACTURE_VERSION) or_return
    view.info=asset.asset_row(a,types,"fracture",Fracture_Info) or_return
    view.pieces=asset.asset_rows(a,types,"pieces","",Fracture_Piece) or_return
    view.connections=asset.asset_rows(a,types,"connections","",Fracture_Connection) or_return
    view.vertices=asset.asset_rows(a,types,"vertices","",asset.Vertex) or_return
    view.indices=asset.asset_rows(a,types,"indices","",u32) or_return
    if !fracture_check(view) {return {},.Corrupt}
    return view,.None
}
