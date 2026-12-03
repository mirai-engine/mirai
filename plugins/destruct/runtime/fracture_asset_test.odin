package destruct

import "mirai:asset"
import "core:math/linalg"
import "core:testing"
import "mirai:std/serial"
import "mirai:std/geom"
import mm "mirai:std/math"

@(private="file")
Test_Fracture :: struct {
    info:Fracture_Info,
    vertices:[8]asset.Vertex,
    indices:[24]u32,
    pieces:[2]Fracture_Piece,
    connections:[1]Fracture_Connection,
}

@(private="file")
test_fracture :: proc(s:^Test_Fracture) -> Fracture_Desc {
    tetra:=[4][3]f32{{0,0,0},{1,0,0},{0,1,0},{0,0,1}}
    triangles:=[12]u32{0,2,1,0,1,3,0,3,2,1,2,3}
    for part in 0..<2 {
        for point,at in tetra {s.vertices[part*4+at]={position=point+[3]f32{f32(part)*1.1,0,0},color=0xffffffff}}
        copy(s.indices[part*12:][:12],triangles[:])
        s.pieces[part]={u32(part*4),4,u32(part*12),12,part==0}
    }
    s.info.source_mesh={42,3}
    s.connections[0]={0,1,0.1,3}
    return {id={42,2},source_mesh=s.info.source_mesh,vertices=s.vertices[:],indices=s.indices[:],pieces=s.pieces[:],connections=s.connections[:]}
}

@(test)
fracture_preserves_authored_geometry_and_proximity_graph :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    storage:Test_Fracture
    desc:=test_fracture(&storage)
    doc:asset.Document
    if !testing.expect_value(t,fracture_document(&doc,&types,desc),asset.Error.None) {return}
    defer asset.document_destroy(&doc)
    writer:serial.Writer;serial.writer_init(&writer);defer serial.writer_destroy(&writer)
    testing.expect_value(t,asset.document_write(&doc,&writer),asset.Error.None)
    a:asset.Asset
    if !testing.expect_value(t,asset.asset_open(&a,serial.writer_bytes(&writer)),asset.Error.None) {return}
    defer asset.asset_close(&a)
    view,error:=fracture_view(&a,&types)
    if !testing.expect_value(t,error,asset.Error.None) {return}
    testing.expect_value(t,view.info.source_mesh,desc.source_mesh)
    testing.expect_value(t,view.vertices[7],desc.vertices[7])
    testing.expect_value(t,view.pieces[0].anchor,true)
    testing.expect_value(t,view.connections[0],Fracture_Connection{0,1,0.1,3})
    testing.expect_value(t,a.blob.header.kind,FRACTURE_KIND)
    testing.expect_value(t,a.blob.header.kind_version,FRACTURE_VERSION)
}

@(test)
fracture_refuses_bad_piece_ranges_indices_and_connections :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    storage:Test_Fracture
    desc:=test_fracture(&storage)
    view:=Fracture_View{info=&storage.info,vertices=desc.vertices,indices=desc.indices,pieces=desc.pieces,connections=desc.connections}
    testing.expect(t,fracture_check(view))
    storage.pieces[1].first_vertex=max(u32)
    testing.expect(t,!fracture_check(view))
    storage.pieces[1].first_vertex=4
    storage.indices[23]=4
    testing.expect(t,!fracture_check(view))
    storage.indices[23]=3
    storage.connections[0].b=2
    testing.expect(t,!fracture_check(view))
    storage.connections[0].b=1
    storage.connections[0].strength=-1
    testing.expect(t,!fracture_check(view))
    storage.connections[0].strength=0
    testing.expect(t,fracture_check(view),"a bond without strength takes the Destructible's")
    storage.vertices[0].position.x=transmute(f32)u32(0x7fc00000)
    testing.expect(t,!fracture_check(view))
}

// A file cut anywhere does not open; one with damaged bytes opens or not,
// and its view either holds together or is refused.
@(test)
fracture_reader_refuses_every_truncated_prefix_and_survives_damaged_bytes :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    storage:Test_Fracture
    doc:asset.Document
    if !testing.expect_value(t,fracture_document(&doc,&types,test_fracture(&storage)),asset.Error.None) {return}
    defer asset.document_destroy(&doc)
    writer:serial.Writer;serial.writer_init(&writer);defer serial.writer_destroy(&writer)
    testing.expect_value(t,asset.document_write(&doc,&writer),asset.Error.None)
    data:=serial.writer_bytes(&writer)
    for length in 0..<len(data) {
        a:asset.Asset
        testing.expect(t,asset.asset_open(&a,data[:length])!=.None)
        asset.asset_close(&a)
    }
    damaged:=make([]u8,len(data),context.temp_allocator)
    state:=u64(0x9e3779b97f4a7c15)
    for round in 0..<400 {
        copy(damaged,data)
        state=state*6364136223846793005+1442695040888963407
        damaged[int((state>>33)%u64(len(damaged)))]=u8(state>>24)
        a:asset.Asset
        if asset.asset_open(&a,damaged)!=.None {continue}
        if view,error:=fracture_view(&a,&types);error==.None {testing.expectf(t,fracture_check(view),"round %d",round)}
        asset.asset_close(&a)
    }
}

@(test)
fracture_builder_preserves_attributes_and_cooks_exact_gap_proximity :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    cube:geom.Mesh_Buffer;geom.mesh_buffer_init(&cube);defer geom.mesh_buffer_destroy(&cube)
    geom.cube_build(&cube)
    for _ in 0..<len(cube.indices)/3 {append(&cube.materials,1)}
    for _ in cube.positions {append(&cube.colors,{.2,.5,.8,1})}
    b:Fracture_Builder;fracture_builder_init(&b);defer fracture_builder_destroy(&b)
    _,error:=fracture_piece_add(&b,geom.mesh_buffer_view(&cube),anchor=true)
    testing.expect_value(t,error,asset.Error.None)
    _,error=fracture_piece_add(&b,geom.mesh_buffer_view(&cube),{{1.06,0,0},1,{1,1,1}})
    testing.expect_value(t,error,asset.Error.None)
    testing.expect_value(t,fracture_connect_proximity(&b,.04,12),asset.Error.None)
    testing.expect_value(t,len(b.connections),0)
    testing.expect_value(t,fracture_connect_proximity(&b,.07,12),asset.Error.None)
    if !testing.expect_value(t,len(b.connections),1) {return}
    testing.expect(t,b.connections[0].a==0 && b.connections[0].b==1 && abs(b.connections[0].area-1)<1e-4 && b.connections[0].strength==12)
    testing.expect(t,b.pieces[0].anchor && !b.pieces[1].anchor)
    info:=Fracture_Info{}
    view:=Fracture_View{info=&info,vertices=b.vertices[:],indices=b.indices[:],pieces=b.pieces[:],connections=b.connections[:]}
    f:geom.Fracture;geom.fracture_init(&f);defer geom.fracture_destroy(&f)
    testing.expect_value(t,fracture_geometry(view,&f,{2,1,.5}),asset.Error.None)
    testing.expect_value(t,f.mesh.positions[36],b.vertices[36].position*[3]f32{2,1,.5})
    testing.expect_value(t,f.mesh.materials[0],u32(1))
    testing.expect(t,abs(f.mesh.colors[0].g-.5)<.005)
    testing.expect(t,abs(f.connections[0].area-2)<1e-3)
    testing.expect_value(t,fracture_connect_proximity(&b,-1),asset.Error.Invalid)
    testing.expect_value(t,fracture_connect_proximity(&b,.1,-1),asset.Error.Invalid)
    testing.expect_value(t,fracture_geometry(view,&f,{-1,1,1}),asset.Error.Invalid)
}

// The area of a bond is the face two pieces share, whichever their sizes: an
// edge or a corner that touches shares none and bonds nothing, nor does a face
// behind the plane of the other.
@(test)
fracture_proximity_bonds_pieces_by_the_area_they_share :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    cube:geom.Mesh_Buffer;geom.mesh_buffer_init(&cube);defer geom.mesh_buffer_destroy(&cube)
    geom.cube_build(&cube)
    Case :: struct {name:string,offset,size:[3]f32,distance:f32,bonded:bool,area:f32,first:[3]f32}
    for c in ([?]Case{
        {"face",{1,0,0},1,0,true,1,1},
        {"face across a gap",{1.02,0,0},1,.03,true,1,1},
        {"half a face",{1,.5,0},1,0,true,.5,1},
        {"a smaller cube on a face",{.75,0,0},{.5,.5,.5},0,true,.25,1},
        {"a turned face",{1,0,0},1,0,true,1,1},
        {"edge",{1,1,0},1,.01,false,0,1},
        {"corner",{1,1,1},1,.01,false,0,1},
        {"far",{3,0,0},1,.1,false,0,1},
        // The far faces of two slabs thinner than distance face each other from behind: inside, not shared.
        {"thin slabs",{0,.01,0},{1,.01,1},.03,true,1,{1,.01,1}},
    }) {
        b:Fracture_Builder;fracture_builder_init(&b);defer fracture_builder_destroy(&b)
        _,first:=fracture_piece_add(&b,geom.mesh_buffer_view(&cube),{{},mm.QUAT_IDENTITY,c.first})
        rotation:=mm.QUAT_IDENTITY
        // Turned a quarter about the axis across the shared face: its triangles cross those of the first.
        if c.name=="a turned face" {rotation=quaternion128(quaternion(w=0.70710678,x=0.70710678,y=0,z=0))}
        _,second:=fracture_piece_add(&b,geom.mesh_buffer_view(&cube),{c.offset,rotation,c.size})
        if !testing.expectf(t,first==.None && second==.None,"%s: pieces",c.name) {continue}
        testing.expect_value(t,fracture_connect_proximity(&b,c.distance),asset.Error.None)
        if !c.bonded {
            testing.expectf(t,len(b.connections)==0,"%s: bonded with %v",c.name,b.connections[:])
            continue
        }
        if !testing.expectf(t,len(b.connections)==1,"%s: %d bonds",c.name,len(b.connections)) {continue}
        testing.expectf(t,abs(b.connections[0].area-c.area)<1e-4 && b.connections[0].strength==0,"%s: area %v, not %v",c.name,b.connections[0].area,c.area)
    }
}

// A fracture a tool saves with the codecs of a project is the file the cook's
// repack writes of it: the same chunks compressed the same way.
@(test)
a_saved_fracture_is_what_the_repack_of_the_cook_writes :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    types.codecs=.Compressed
    storage:Test_Fracture
    doc:asset.Document
    if !testing.expect_value(t,fracture_document(&doc,&types,test_fracture(&storage)),asset.Error.None) {return}
    defer asset.document_destroy(&doc)
    saved,error:=asset.document_bytes(&doc,context.temp_allocator)
    if !testing.expect_value(t,error,asset.Error.None) {return}
    repacked,repack_error:=asset.document_repack(saved,.Fast,.Compressed,context.temp_allocator)
    testing.expect_value(t,repack_error,asset.Error.None)
    testing.expect(t,string(saved)==string(repacked),"a save and a repack write other bytes")
}

// Faces that coincide up to rounding, the hostile case of the clip of one by the other: every bond is
// found or not without writing past what the clip holds, and its area is at most the face.
@(test)
fracture_proximity_of_faces_that_coincide_up_to_rounding_stays_in_bounds :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    state:=u64(0x9e3779b97f4a7c15)
    next :: proc(state:^u64) -> f32 {
        state^=state^*6364136223846793005+1442695040888963407
        return f32(state^>>40)/f32(1<<24)*2-1
    }
    // A tetrahedron of a face and an apex, its triangles facing out.
    tetra :: proc(points:[4][3]f32,indices:^[12]u32) {
        faces:=[4][4]u32{{0,1,2,3},{0,1,3,2},{0,2,3,1},{1,2,3,0}}
        for f,at in faces {
            normal:=linalg.cross(points[f[1]]-points[f[0]],points[f[2]]-points[f[0]])
            flip:=linalg.dot(normal,points[f[3]]-points[f[0]])>0
            indices[at*3],indices[at*3+1],indices[at*3+2]=f[0],flip?f[2]:f[1],flip?f[1]:f[2]
        }
    }
    bonded:=0
    for round in 0..<20000 {
        face:[3][3]f32
        for &point in face {point={next(&state),next(&state),0}}
        if abs(linalg.cross(face[1]-face[0],face[2]-face[0]).z)<0.05 {continue}
        // From none to a few ulps of the coordinates, and beyond.
        jitters:=[4]f32{0,1e-8,1e-7,1e-6}
        jitter:=jitters[round%4]
        a,b:[4][3]f32
        for point,at in face {
            a[at]=point
            b[(at+round)%3]=point+{next(&state)*jitter,next(&state)*jitter,next(&state)*jitter}
        }
        a[3],b[3]={0,0,-1},{0,0,1}
        ia,ib:[12]u32
        tetra(a,&ia);tetra(b,&ib)
        builder:Fracture_Builder;fracture_builder_init(&builder);defer fracture_builder_destroy(&builder)
        _,first:=fracture_piece_add(&builder,{positions=a[:],indices=ia[:]})
        _,second:=fracture_piece_add(&builder,{positions=b[:],indices=ib[:]})
        if first!=.None || second!=.None {continue}
        if !testing.expect_value(t,fracture_connect_proximity(&builder,1e-4),asset.Error.None) {return}
        area:=0.5*abs(linalg.cross(face[1]-face[0],face[2]-face[0]).z)
        for bond in builder.connections {
            bonded+=1
            testing.expectf(t,bond.area<=area*(1+1e-3),"round %v: %v shared of a face of %v",round,bond.area,area)
        }
    }
    testing.expect(t,bonded>0,"faces that coincide are bonded")
}
