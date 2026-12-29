package migrate

import "core:testing"
import "mirai:asset"
import "mirai:std/base"

@(test)
particle_18_keeps_what_was_sorted_and_the_lights_that_were_none :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    Render :: enum u32 {Billboard,Velocity,Horizontal,Ribbon,Mesh,Beam,Light}
    Light :: struct {color:[3]f32,intensity,range:f32}
    Before :: struct {rate:f32,lit,sort:bool,render:Render,material:base.Asset_Id,light:Light}
    After :: struct {rate:f32,lit:bool,sort:Particle_Sort_18,render:Render,material:base.Asset_Id,light:Light}
    types:asset.Types
    asset.types_init(&types)
    rows:=[?]Before{
        {20,true,true,.Billboard,{3,4},{{1,0,0},50,2}},
        {5,true,false,.Velocity,{},{{},50,0}},
        {1,false,false,.Light,{},{{},50,0}},
    }
    doc:asset.Document
    asset.document_init(&doc,PARTICLE_KIND,{1,2})
    doc.kind_version=17
    _,put:=asset.document_put(&doc,&types,"particle",rows[:])
    testing.expect_value(t,put,asset.Error.None)
    bytes,wrote:=asset.document_bytes(&doc)
    testing.expect_value(t,wrote,asset.Error.None)
    blob,opened:=asset.blob_open(bytes)
    testing.expect_value(t,opened,asset.Error.None)
    moved,error:=particle_18(&blob)
    if !testing.expect_value(t,error,asset.Error.None) {return}
    file:asset.Asset
    testing.expect_value(t,asset.asset_open(&file,moved),asset.Error.None)
    testing.expect(t,file.blob.header.kind_version==18 && file.blob.header.id=={1,2})
    testing.expect_value(t,len(file.dependencies),1)
    got,read:=asset.asset_rows(&file,&types,"particle","",After,whole=true)
    if !testing.expect(t,read==.None && len(got)==3) {return}
    testing.expect_value(t,got[0],After{20,true,.On,.Billboard,{3,4},{{1,0,0},50,2}})
    testing.expect_value(t,got[1],After{5,true,.Auto,.Velocity,{},{{},0,0}})
    testing.expect_value(t,got[2],After{1,false,.Auto,.Light,{},{{},50,0}})
    next,loaded:=asset.blob_open(moved)
    if !testing.expect_value(t,loaded,asset.Error.None) {return}
    centered,step:=particle_19(&next)
    if !testing.expect_value(t,step,asset.Error.None) {return}
    latest:asset.Asset
    testing.expect_value(t,asset.asset_open(&latest,centered),asset.Error.None)
    Pivot :: struct {rate:f32,pivot:[2]f32}
    layers,result:=asset.asset_rows(&latest,&types,"particle","",Pivot)
    if !testing.expect(t,result==.None && len(layers)==len(got)) {return}
    for layer,i in layers {testing.expect_value(t,layer,Pivot{got[i].rate,{.5,.5}})}
}
