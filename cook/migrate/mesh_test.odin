package migrate

import "core:mem"
import "core:testing"
import "mirai:asset"

// One v15 cluster with a second material slot and a separate UV channel.
@(private)
mesh_fixture :: proc(corner:u32) -> (bytes:[]u8,error:asset.Error) {
    doc:asset.Document
    asset.document_init(&doc,asset.KIND_MESH,{41,42})
    defer asset.document_destroy(&doc)
    doc.kind_version=15
    doc.owner={23,24}
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    info:=Mesh_Info{
        triangle_count=1,vertex_count=3,cluster_count=1,flags={.Has_Uv1,.Has_Colors},
        bounds_max={1,1,0},position_step=1,uv_step=1,uv1_step=1,
    }
    cluster:=Cluster{counts=2|1<<8|1<<16,size_xy=1|1<<16,parent_error=max(f32),child_page=max(u32)}
    level:=Mesh_Level{cluster_count=1,triangle_count=1,parent_error=max(f32)}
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
    page:=Mesh_Page{cluster_count=1,vertex_count=3,triangle_words=1,words=len(words),data_bytes=u32(size)}
    slots:=[2]asset.Material_Slot{{id=8},{id=9,material={88,99}}}
    asset.document_put_row(&doc,&types,"mesh",&info) or_return
    asset.document_put(&doc,&types,"slots",slots[:]) or_return
    asset.document_put(&doc,&types,"levels",[]Mesh_Level{level}) or_return
    asset.document_put(&doc,&types,"clusters",[]Cluster{cluster},{.Bulk}) or_return
    asset.document_put(&doc,&types,"pages",[]Mesh_Page{page},{.Bulk}) or_return
    asset.document_put(&doc,&types,"page_data",data[:size],{.Bulk}) or_return
    return asset.document_bytes(&doc)
}

@(test)
a_cluster_migrates_into_chains_with_the_same_material_and_attributes :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    for corner in ([]u32{2,3}) {
        before,err:=mesh_fixture(corner)
        if !testing.expect_value(t,err,asset.Error.None) {return}
        old,read:=asset.blob_open(before)
        if !testing.expect_value(t,read,asset.Error.None) {return}
        after,converted:=mesh_16(&old)
        if corner==3 {
            testing.expect_value(t,converted,asset.Error.Corrupt)
            testing.expect(t,after==nil)
            continue
        }
        if !testing.expect_value(t,converted,asset.Error.None) {return}
        // The step after it makes the levels again from the finest ones, as the current version.
        between,opened:=asset.blob_open(after)
        if !testing.expect_value(t,opened,asset.Error.None) || !testing.expect_value(t,between.header.kind_version,u16(16)) {return}
        latest,again:=mesh_17(&between)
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
