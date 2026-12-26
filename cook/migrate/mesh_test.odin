package migrate

import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "core:testing"
import "mirai:asset"
import "mirai:project"
import "mirai:std/base"
import mm "mirai:std/math"

// A mesh of version 15 of the geometry g, its pages stored as their words of
// version 15 (Mesh_Page.coded_bytes 0), with truncated pages short of their
// last byte.
@(private="file")
mesh_15 :: proc(t:^testing.T,types:^asset.Types,g:asset.Mesh_Geometry,truncated:=false) -> (bytes:[]u8,ok:bool) {
    doc:asset.Document
    if !testing.expect_value(t,asset.mesh_document(&doc,types,{id={0x15,0x16},geometry=g}),asset.Error.None) {return}
    defer asset.document_destroy(&doc)
    encoder:asset.Stream_Encoder
    if !testing.expect_value(t,asset.stream_encoder_init(&encoder),asset.Error.None) {return}
    defer asset.stream_encoder_destroy(&encoder)
    pages:=make([]asset.Mesh_Page,len(g.pages))
    data:=make([dynamic]u8)
    for page,k in g.pages {
        l:=layout_15(g.flags,page.vertex_count,page.triangle_words)
        block:=make([]u32,l.words)
        for i in 0..<page.vertex_count {
            v:=g.vertices[page.first_vertex+i]
            normal,tangent,sign:=mm.frame_unpack(v.frame)
            packed:=mm.normal_pack(normal)
            _,along,across:=mm.tangent_axes(packed)
            turns:=math.atan2(linalg.dot(tangent,across),linalg.dot(tangent,along))/math.TAU
            turns-=math.floor(turns)
            angle:=u32(math.round(turns*32768))&0x7fff|(0x8000 if sign<0 else 0)
            copy(block[i*VERTEX_WORDS_15:],[]u32{v.xy,v.z_u,u32(v.v)|angle<<16,packed})
        }
        stream :: proc(block:[]u32,at:u32,values:[]$T,first,n:u32) {
            copy(mem.slice_to_bytes(block[at:]),mem.slice_to_bytes(values[first:][:n]))
        }
        if .Has_Uv1 in g.flags {stream(block,l.uv1s,g.uv1s,page.first_vertex,page.vertex_count)}
        if .Has_Colors in g.flags {stream(block,l.colors,g.colors,page.first_vertex,page.vertex_count)}
        copy(block[l.triangles:],g.triangles[page.first_triangle:][:page.triangle_words])
        packed:=make([]u8,asset.pack_bound(int(l.words)*4))
        size,error:=asset.pack(&encoder,.Fast,.None,mem.slice_to_bytes(block),packed)
        if !testing.expect_value(t,error,asset.Error.None) {return}
        if truncated {size-=1}
        pages[k]=page
        pages[k].words,pages[k].data_offset,pages[k].data_bytes,pages[k].coded_bytes=l.words,u32(len(data)),u32(size),0
        append(&data,..packed[:size])
    }
    for name in ([]string{"pages","page_data"}) {
        if table,found:=asset.document_table(&doc,name);found {asset.document_table_remove(&doc,table)}
    }
    _,error:=asset.document_put(&doc,types,"pages",pages,{.Bulk},asset.MESH_BULK_ALIGNMENT)
    if error==.None {_,error=asset.document_put(&doc,types,"page_data",data[:],{.Bulk},asset.MESH_BULK_ALIGNMENT)}
    if !testing.expect_value(t,error,asset.Error.None) {return}
    doc.kind_version=15
    bytes,error=asset.document_bytes(&doc)
    return bytes,testing.expect_value(t,error,asset.Error.None)
}

// A sheet of side cells with a normal and a tangent that turn across it.
@(private="file")
mesh_sheet :: proc(side:int,flags:asset.Mesh_Flags,dag:bool) -> (g:asset.Mesh_Geometry,ok:bool) {
    vertices:=make([dynamic]asset.Vertex)
    indices:=make([dynamic]u32)
    for z in 0..=side {
        for x in 0..=side {
            n:=linalg.normalize([3]f32{math.sin(f32(x)*0.3),1,math.cos(f32(z)*0.2)-0.5})
            tangent:=linalg.normalize(linalg.cross([3]f32{0,0,1},n))
            uv:=[2]f32{f32(x),f32(z)}/f32(side)
            append(&vertices,asset.Vertex{position={f32(x),0.1*f32(x*z%7),f32(z)},normal=mm.normal_pack(n),uv=uv,uv1=uv.yx,
                color=mm.rgba8_pack({uv.x,uv.y,0.5,1}),tangent=mm.tangent_pack(tangent,-1 if x%3==0 else 1)})
        }
    }
    row:=u32(side+1)
    for z in 0..<u32(side) {
        for x in 0..<u32(side) {
            a:=z*row+x
            append(&indices,a,a+row,a+1,a+1,a+row,a+row+1)
        }
    }
    if dag {ok=asset.mesh_build_dag({vertices=vertices[:],flags=flags},indices[:],&g)}
    else {ok=asset.mesh_build({vertices=vertices[:],flags=flags},indices[:],&g)}
    return
}

// A mesh of version 15 migrates once to one of version 16 that reads the same
// vertices, normals and tangents within the steps of the frame, with its
// streams and triangles as they were; one whose page does not decode stays
// as it was and says why.
@(test)
mesh_16_codes_the_vertices_of_version_15_again :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    Case :: struct {name:string,side:int,flags:asset.Mesh_Flags,dag,truncated:bool}
    for c in ([]Case{
        {"plain",6,{},false,false},
        {"colors and uv1",9,{.Has_Colors,.Has_Uv1},false,false},
        {"a DAG of many pages",160,{.Has_Colors},true,false},
        {"a page short of its bytes",6,{},false,true},
    }) {
        g,built:=mesh_sheet(c.side,c.flags,c.dag)
        if !testing.expectf(t,built,"%s builds",c.name) {continue}
        old,made:=mesh_15(t,&types,g,c.truncated)
        if !made {continue}
        root:=base.test_folder(t,"migrate-mesh")
        if root=="" {return}
        p:=project.Project{root=root}
        folder:=project.folder_path(root,.Assets)
        path:=project.path(folder,"sheet.mesh")
        if !testing.expect(t,os.make_directory_all(folder)==nil && os.write_entire_file(path,old)==nil) {return}
        stale:asset.Asset
        testing.expect_value(t,asset.asset_open(&stale,old),asset.Error.Version)
        count,problem:=run(&p)
        if c.truncated {
            testing.expectf(t,count==0 && problem!="","%s: refused, %s",c.name,problem)
            after,_:=os.read_entire_file(path,context.allocator)
            testing.expectf(t,mem.compare(after,old)==0,"%s: the file stays as it was",c.name)
            continue
        }
        if !testing.expectf(t,count==1 && problem=="","%s: %s",c.name,problem) {continue}
        again,why:=run(&p)
        testing.expectf(t,again==0 && why=="","%s: a second pass rewrites nothing: %s",c.name,why)
        a:asset.Asset
        if !testing.expect_value(t,asset.asset_load(&a,path),asset.Error.None) {continue}
        defer asset.asset_close(&a)
        testing.expect(t,a.blob.header.kind_version==asset.MESH_VERSION && a.blob.header.id==base.Asset_Id{0x15,0x16})
        view,error:=asset.mesh_view(&a,&types)
        if !testing.expectf(t,error==.None,"%s reads: %v",c.name,error) {continue}
        if !testing.expect(t,len(view.vertices)==len(g.vertices) && len(view.pages)==len(g.pages) && asset.mesh_check_indices(view)) {continue}
        testing.expect(t,mem.compare(mem.slice_to_bytes(view.triangles),mem.slice_to_bytes(g.triangles))==0,"the triangles are as they were")
        testing.expect(t,mem.compare(mem.slice_to_bytes(view.colors),mem.slice_to_bytes(g.colors))==0 && mem.compare(mem.slice_to_bytes(view.uv1s),mem.slice_to_bytes(g.uv1s))==0,"so are the streams")
        degrees :: proc(a,b:[3]f32) -> f32 {return math.to_degrees(math.acos(clamp(linalg.dot(a,b),-1,1)))}
        for v,at in view.vertices {
            want:=g.vertices[at]
            normal,tangent,sign:=mm.frame_unpack(v.frame)
            wanted_normal,wanted_tangent,wanted_sign:=mm.frame_unpack(want.frame)
            if !testing.expectf(t,v.xy==want.xy && v.z_u==want.z_u && v.v==want.v && sign==wanted_sign &&
                degrees(normal,wanted_normal)<=0.085 && degrees(tangent,wanted_tangent)<=0.44,"%s: vertex %d is as it was",c.name,at) {break}
        }
        for page,k in view.pages {
            testing.expect_value(t,page.words,asset.mesh_page_layout(view.flags,page.vertex_count,page.triangle_words).words)
            testing.expect(t,page.first_vertex==g.pages[k].first_vertex && page.level==g.pages[k].level)
        }
    }
}
