package destruct

import "mirai:asset"
import physics "plugins:physics/runtime"
import "core:math/linalg"
import "mirai:std/base"
import "mirai:std/geom"
import mm "mirai:std/math"

Fracture_Builder :: struct {
    vertices:[dynamic]asset.Vertex,
    indices:[dynamic]u32,
    pieces:[dynamic]Fracture_Piece,
    connections:[dynamic]Fracture_Connection,
}

fracture_builder_init :: proc(b:^Fracture_Builder,allocator:=context.allocator) {
    b.vertices=make([dynamic]asset.Vertex,allocator);b.indices=make([dynamic]u32,allocator)
    b.pieces=make([dynamic]Fracture_Piece,allocator);b.connections=make([dynamic]Fracture_Connection,allocator)
}

fracture_builder_destroy :: proc(b:^Fracture_Builder) {
    delete(b.vertices);delete(b.indices);delete(b.pieces);delete(b.connections)
    b^={}
}

fracture_piece_add :: proc(b:^Fracture_Builder,mesh:geom.Mesh,pose:=mm.TRANSFORM_IDENTITY,anchor:=false) -> (piece:u32,error:asset.Error) {
    if !geom.mesh_is_valid(mesh) || !geom.mesh_is_closed(mesh.positions,mesh.indices) {return 0,.Invalid}
    if !physics.breakable_piece_convex(mesh.positions,mesh.indices) {return 0,.Invalid}
    if !asset.finite(pose.position.x,pose.position.y,pose.position.z,pose.scale.x,pose.scale.y,pose.scale.z,pose.rotation.x,pose.rotation.y,pose.rotation.z,pose.rotation.w) ||
       pose.scale.x<=0 || pose.scale.y<=0 || pose.scale.z<=0 {return 0,.Invalid}
    if u64(len(b.vertices))+u64(len(mesh.indices))>u64(max(u32)) || u64(len(b.indices))+u64(len(mesh.indices))>u64(max(u32)) {return 0,.Invalid}
    if reserve(&b.vertices,len(b.vertices)+len(mesh.indices))!=nil || reserve(&b.indices,len(b.indices)+len(mesh.indices))!=nil || reserve(&b.pieces,len(b.pieces)+1)!=nil {return 0,.Out_Of_Memory}
    rotation:=pose.rotation==0?mm.QUAT_IDENTITY:linalg.normalize(pose.rotation)
    corners,failed:=make([][4]f32,len(mesh.indices),context.temp_allocator)
    if failed!=nil || !geom.corner_tangents(mesh.positions,mesh.normals,mesh.uvs,mesh.indices,corners) {return 0,.Out_Of_Memory}
    first_vertex,first_index:=u32(len(b.vertices)),u32(len(b.indices))
    for triangle in 0..<len(mesh.indices)/3 {
        a,c,d:=mesh.positions[mesh.indices[triangle*3]],mesh.positions[mesh.indices[triangle*3+1]],mesh.positions[mesh.indices[triangle*3+2]]
        face:=linalg.normalize0(linalg.cross(c-a,d-a))
        for corner in 0..<3 {
            index:=mesh.indices[triangle*3+corner]
            normal:=len(mesh.normals)>0?mesh.normals[index]:face
            vertex:=asset.Vertex{position=pose.position+mm.quat_rotate(rotation,mesh.positions[index]*pose.scale),
                normal=mm.normal_pack(mm.quat_rotate(rotation,linalg.normalize0(normal/pose.scale))),color=0xffffffff}
            tangent:=corners[triangle*3+corner]
            vertex.tangent=mm.tangent_pack(mm.quat_rotate(rotation,linalg.normalize0(tangent.xyz*pose.scale)),tangent.w)
            if len(mesh.uvs)>0 {vertex.uv=mesh.uvs[index]}
            if len(mesh.colors)>0 {vertex.color=mm.rgba8_pack(mesh.colors[index])}
            if len(mesh.materials)>0 {vertex.material=mesh.materials[triangle]}
            append(&b.vertices,vertex);append(&b.indices,u32(triangle*3+corner))
        }
    }
    piece=u32(len(b.pieces))
    append(&b.pieces,Fracture_Piece{first_vertex,u32(len(mesh.indices)),first_index,u32(len(mesh.indices)),anchor})
    return piece,.None
}

// Faces of two pieces that touch closer than this cosine of opposite share area; a slanted one does not.
@(private="file")
FRACTURE_CONTACT_FACING :: 0.9
@(private="file")
FRACTURE_CONTACT_AREA_MIN :: 1e-6 // m2: less is an edge or a corner that touches
@(private="file")
FRACTURE_CONTACT_SLACK :: 1e-5 // m: of a face to the plane of the other, beyond distance

// The area two pieces share: each triangle of a that faces the other way of a
// triangle of b lying within distance of its plane, clipped by it seen across
// that plane. Faces that touch on an edge or a corner share none.
@(private="file")
fracture_contact_area :: proc(b:^Fracture_Builder,first,second:Fracture_Piece,distance:f32) -> f32 {
    corners :: proc(b:^Fracture_Builder,piece:Fracture_Piece,triangle:int) -> [3]mm.Vec3 {
        local:=b.indices[piece.first_index:][:piece.index_count]
        at:=piece.first_vertex
        return {b.vertices[at+local[triangle*3]].position,b.vertices[at+local[triangle*3+1]].position,b.vertices[at+local[triangle*3+2]].position}
    }
    limit:=distance+FRACTURE_CONTACT_SLACK
    total:f32
    for ta in 0..<int(first.index_count)/3 {
        a:=corners(b,first,ta)
        normal:=linalg.normalize0(linalg.cross(a[1]-a[0],a[2]-a[0]))
        if normal=={} {continue}
        for tb in 0..<int(second.index_count)/3 {
            other:=corners(b,second,tb)
            facing:=linalg.normalize0(linalg.cross(other[1]-other[0],other[2]-other[0]))
            if linalg.dot(normal,facing)> -FRACTURE_CONTACT_FACING {continue}
            near:=true
            for &point in other {
                // In front of the face of a, which points out of it: a face behind it is inside a.
                height:=linalg.dot(normal,point-a[0])
                near=near && height>=-FRACTURE_CONTACT_SLACK && height<=limit
                point-=normal*height
            }
            if !near {continue}
            // a clipped by the three edges of other, on the plane of a.
            turn:=linalg.dot(linalg.cross(other[1]-other[0],other[2]-other[0]),normal)
            if turn==0 {continue}
            winding:f32=turn>0?1:-1
            polygon,clipped:[9]mm.Vec3
            count:=3
            polygon[0],polygon[1],polygon[2]=a[0],a[1],a[2]
            for edge in 0..<3 {
                from,to:=other[edge],other[(edge+1)%3]
                side :: proc(from,to,point,normal:mm.Vec3,winding:f32) -> f32 {return linalg.dot(linalg.cross(to-from,point-from),normal)*winding}
                kept:=0
                for at in 0..<count {
                    p,q:=polygon[at],polygon[(at+1)%count]
                    sp,sq:=side(from,to,p,normal,winding),side(from,to,q,normal,winding)
                    if sp>=0 && kept<len(clipped) {clipped[kept]=p;kept+=1}
                    if (sp<0)!=(sq<0) && kept<len(clipped) {clipped[kept]=p+(q-p)*(sp/(sp-sq));kept+=1}
                }
                count=kept
                polygon=clipped
                if count<3 {break}
            }
            for at in 1..<count-1 {total+=linalg.dot(linalg.cross(polygon[at]-polygon[0],polygon[at+1]-polygon[0]),normal)*.5}
        }
    }
    return total
}

// Bonds every two pieces closer than distance (m) that share a face, with the
// area they share. strength is in m/s; 0 takes the Destructible's.
fracture_connect_proximity :: proc(b:^Fracture_Builder,distance:f32,strength:f32=0) -> asset.Error {
    if distance<0 || strength<0 || !asset.finite(distance,strength) {return .Invalid}
    bounds,error:=make([]mm.Aabb,len(b.pieces))
    if error!=nil {return .Out_Of_Memory}
    defer delete(bounds)
    for piece,at in b.pieces {
        if u64(piece.first_vertex)+u64(piece.vertex_count)>u64(len(b.vertices)) || u64(piece.first_index)+u64(piece.index_count)>u64(len(b.indices)) || piece.vertex_count==0 || piece.index_count%3!=0 {return .Invalid}
        vertices:=b.vertices[piece.first_vertex:][:piece.vertex_count]
        low,high:=asset.mesh_bounds(vertices)
        bounds[at]={low,high}
        for index in b.indices[piece.first_index:][:piece.index_count] {if index>=piece.vertex_count {return .Invalid}}
    }
    count:=u64(len(b.pieces))
    if count>u64(max(u32)) || count*(count-1)/2>u64(max(int)) {return .Invalid}
    needed:=int(count*(count-1)/2) if count>0 else 0
    if reserve(&b.connections,needed)!=nil {return .Out_Of_Memory}
    clear(&b.connections)
    for a in 0..<len(b.pieces) {
        for c in a+1..<len(b.pieces) {
            gap:=linalg.max(linalg.max(bounds[a].min-bounds[c].max,bounds[c].min-bounds[a].max),mm.Vec3{})
            if linalg.dot(gap,gap)>distance*distance {continue}
            area:=fracture_contact_area(b,b.pieces[a],b.pieces[c],distance)
            if area>FRACTURE_CONTACT_AREA_MIN && asset.finite(area) {append(&b.connections,Fracture_Connection{u32(a),u32(c),area,strength})}
        }
    }
    return .None
}

fracture_builder_desc :: proc(b:^Fracture_Builder,id:base.Asset_Id,source_mesh:base.Asset_Id={}) -> Fracture_Desc {
    return {id=id,source_mesh=source_mesh,vertices=b.vertices[:],indices=b.indices[:],pieces=b.pieces[:],connections=b.connections[:]}
}
