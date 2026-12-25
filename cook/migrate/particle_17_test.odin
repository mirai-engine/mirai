package migrate

import "core:testing"
import "mirai:asset"
import "mirai:std/base"

@(test)
particle_17_keeps_the_layers_and_leaves_their_shape_at_the_entity :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    Shape_16 :: enum u32 {Point,Sphere,Surface}
    Shape_17 :: enum u32 {Point,Sphere,Surface,Cylinder}
    Before :: struct {rate:f32,shape:Shape_16,material:base.Asset_Id,local:bool}
    After :: struct {rate:f32,shape:Shape_17,shape_offset:[3]f32,material:base.Asset_Id,local:bool}
    Name :: struct {name:[8]u8 `mirai:"text"`}
    types:asset.Types
    asset.types_init(&types)
    rows:=[?]Before{{20,.Sphere,{3,4},true},{5,.Surface,{},false}}
    names:=[?]Name{{}}
    base.text_set(names[0].name[:],"heat")
    doc:asset.Document
    asset.document_init(&doc,PARTICLE_KIND,{1,2})
    doc.kind_version=16
    _,put:=asset.document_put(&doc,&types,"particle",rows[:])
    testing.expect_value(t,put,asset.Error.None)
    _,put=asset.document_put(&doc,&types,"parameters",names[:])
    testing.expect_value(t,put,asset.Error.None)
    bytes,wrote:=asset.document_bytes(&doc)
    testing.expect_value(t,wrote,asset.Error.None)
    blob,opened:=asset.blob_open(bytes)
    testing.expect_value(t,opened,asset.Error.None)
    moved,error:=particle_17(&blob)
    if !testing.expect_value(t,error,asset.Error.None) {return}
    file:asset.Asset
    testing.expect_value(t,asset.asset_open(&file,moved),asset.Error.None)
    testing.expect(t,file.blob.header.kind_version==17 && file.blob.header.id=={1,2})
    testing.expect_value(t,len(file.dependencies),1)
    // Whole: a file of 17 stores every field of its rows.
    got,read:=asset.asset_rows(&file,&types,"particle","",After,whole=true)
    if !testing.expect(t,read==.None && len(got)==2) {return}
    testing.expect_value(t,got[0],After{20,.Sphere,{},{3,4},true})
    testing.expect_value(t,got[1],After{5,.Surface,{},{},false})
    kept,kept_error:=asset.asset_rows(&file,&types,"parameters","",Name)
    testing.expect(t,kept_error==.None && len(kept)==1 && kept[0]==names[0])
}
