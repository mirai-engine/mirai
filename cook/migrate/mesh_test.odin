package migrate

import "core:mem"
import "core:os"
import "core:testing"
import "mirai:asset"
import "mirai:project"
import "mirai:std/base"

// One v15 cluster with a second material slot and a separate UV channel, its
// page stored as its words, the third corner of its triangle given.
@(private="file")
mesh_fixture :: proc(corner:u32) -> (bytes:[]u8,error:asset.Error) {
    doc:asset.Document
    asset.document_init(&doc,asset.KIND_MESH,{41,42})
    defer asset.document_destroy(&doc)
    doc.kind_version=15
    doc.owner={23,24}
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    info:=Mesh_Info_16{
        triangle_count=1,vertex_count=3,cluster_count=1,flags={.Has_Uv1,.Has_Colors},
        bounds_max={1,1,0},position_step=1,uv_step=1,uv1_step=1,
    }
    cluster:=Cluster_16{counts=2|1<<8|1<<16,size_xy=1|1<<16,parent_error=max(f32),child_page=max(u32)}
    level:=Mesh_Level_16{cluster_count=1,triangle_count=1,parent_error=max(f32)}
    words:=[19]u32{
        0,0,0,0,
        1,1<<16,0,0,
        1<<16,0,1,0,
        0,2,2<<16,
        0xff00ffff,0xff00ffff,0xff00ffff,
        1<<8|corner<<16,
    }
    encoder:asset.Stream_Encoder
    asset.stream_encoder_init(&encoder) or_return
    defer asset.stream_encoder_destroy(&encoder)
    data:=make([]u8,asset.pack_bound(size_of(words)))
    size:=asset.pack(&encoder,.Fast,.None,mem.slice_to_bytes(words[:]),data) or_return
    page:=Mesh_Page_16{cluster_count=1,vertex_count=3,triangle_words=1,words=len(words),data_bytes=u32(size)}
    slots:=[2]asset.Material_Slot{{id=8},{id=9,material={88,99}}}
    asset.document_put_row(&doc,&types,"mesh",&info) or_return
    asset.document_put(&doc,&types,"slots",slots[:]) or_return
    asset.document_put(&doc,&types,"levels",[]Mesh_Level_16{level}) or_return
    asset.document_put(&doc,&types,"clusters",[]Cluster_16{cluster},{.Bulk}) or_return
    asset.document_put(&doc,&types,"pages",[]Mesh_Page_16{page},{.Bulk}) or_return
    asset.document_put(&doc,&types,"page_data",data[:size],{.Bulk}) or_return
    return asset.document_bytes(&doc)
}

// A cluster of version 15 goes through version 16 into chains with the same
// material, colors and uvs; a triangle that names a vertex its cluster has
// not is refused.
@(test)
a_cluster_of_version_15_migrates_into_chains :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    for corner in ([]u32{2,3}) {
        before,err:=mesh_fixture(corner)
        if !testing.expect_value(t,err,asset.Error.None) {return}
        old,read:=asset.blob_open(before)
        if !testing.expect_value(t,read,asset.Error.None) {return}
        after,converted:=mesh_16(&old)
        if !testing.expect_value(t,converted,asset.Error.None) {return}
        between,opened:=asset.blob_open(after)
        if !testing.expect_value(t,opened,asset.Error.None) || !testing.expect_value(t,between.header.kind_version,u16(16)) {return}
        latest,again:=mesh_17(&between)
        if corner==3 {
            testing.expect_value(t,again,asset.Error.Corrupt)
            testing.expect(t,latest==nil)
            continue
        }
        if !testing.expect_value(t,again,asset.Error.None) {return}
        file:asset.Asset
        if !testing.expect_value(t,asset.asset_open(&file,latest),asset.Error.None) {return}
        defer asset.asset_close(&file)
        testing.expect_value(t,file.blob.header.id,old.header.id)
        testing.expect_value(t,file.blob.header.owner,old.header.owner)
        types:asset.Types
        asset.types_init(&types)
        defer asset.types_destroy(&types)
        view,loaded:=asset.mesh_view(&file,&types)
        if !testing.expect_value(t,loaded,asset.Error.None) {return}
        testing.expect(t,asset.mesh_check_indices(view))
        testing.expect(t,len(view.slots)==2 && view.slots[1].id==9 && view.slots[1].material=={88,99})
        vertices:[dynamic]asset.Vertex
        indices:[dynamic]u32
        if !testing.expect(t,asset.mesh_decode(view.geometry,&vertices,&indices) && len(indices)==3) {return}
        for at in indices {
            v:=vertices[at]
            testing.expect(t,v.material==1 && v.color==0xff00ffff && v.uv==v.position.xy && v.uv1==v.uv*2)
        }
    }
}

// A mesh cooked at version 16 with coded pages and a DAG of levels migrates
// once into chains whose finest levels hold the triangles of its level 0
// inside its bounds, with its streams.
@(test)
a_cooked_mesh_of_version_16_migrates_once :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    old:=#load("../../assets/fixtures/mesh-16.mesh")
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    before:asset.Asset
    if !testing.expect_value(t,asset.asset_for_migration(&before,old,asset.KIND_MESH,16),asset.Error.None) {return}
    defer asset.asset_close(&before)
    info,e1:=asset.asset_row(&before,&types,"mesh",Mesh_Info_16,whole=true)
    levels,e2:=asset.asset_rows(&before,&types,"levels","",Mesh_Level_16,whole=true)
    pages,e3:=asset.asset_rows(&before,&types,"pages","",Mesh_Page_16,whole=true)
    if !testing.expect(t,e1==.None && e2==.None && e3==.None) {return}
    coded:=false
    for page in pages {coded||=page.coded_bytes>0}
    testing.expect(t,coded && len(levels)>1,"the fixture has coded pages and coarser levels")
    root:=base.test_folder(t,"migrate-mesh-16")
    if root=="" {return}
    p:=project.Project{root=root}
    folder:=project.folder_path(root,.Assets)
    path:=project.path(folder,"fixture.mesh")
    if !testing.expect(t,os.make_directory_all(folder)==nil && os.write_entire_file(path,old)==nil) {return}
    count,problem:=run(&p)
    if !testing.expectf(t,count==1 && problem=="","migrates: %s",problem) {return}
    again,why:=run(&p)
    testing.expectf(t,again==0 && why=="","a second pass rewrites nothing: %s",why)
    a:asset.Asset
    if !testing.expect_value(t,asset.asset_load(&a,path),asset.Error.None) {return}
    defer asset.asset_close(&a)
    testing.expect(t,a.blob.header.kind_version==asset.MESH_VERSION && a.blob.header.id==before.blob.header.id)
    view,error:=asset.mesh_view(&a,&types)
    if !testing.expect_value(t,error,asset.Error.None) {return}
    testing.expect(t,asset.mesh_check_indices(view))
    testing.expect(t,(.Has_Colors in view.flags)==(.Has_Colors in info.flags) && (.Has_Uv1 in view.flags)==(.Has_Uv1 in info.flags))
    vertices:[dynamic]asset.Vertex
    indices:[dynamic]u32
    if !testing.expect(t,asset.mesh_decode(view.geometry,&vertices,&indices)) {return}
    testing.expect_value(t,len(indices),int(levels[0].triangle_count)*3)
    slack:=info.position_step
    for v in vertices {
        inside:=true
        for axis in 0..<3 {inside&&=v.position[axis]>=info.bounds_min[axis]-slack && v.position[axis]<=info.bounds_max[axis]+slack}
        if !testing.expectf(t,inside,"%v is inside the bounds of version 16",v.position) {break}
    }
}
