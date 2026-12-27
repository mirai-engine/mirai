package migrate

import "core:testing"
import "mirai:asset"
import "mirai:std/base"

@(test)
pcg_4_keeps_every_value_as_given_and_leaves_nothing_automatic :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    Tier :: enum u8 {Macro,Meso,Micro}
    Auto :: bit_set[enum u8 {Tier,Filler,Cull,Impostor};u8]
    Params_3 :: struct {id:u32,tier:Tier,asset:base.Asset_Id,cull_distance,fade_distance,impostor_distance:f32,filler:bool}
    Params_4 :: struct {id:u32,tier:Tier,auto:Auto,asset:base.Asset_Id,cull_distance,fade_distance,impostor_distance:f32,filler:bool}
    Before :: struct {params:Params_3,field_first,field_count:u32}
    After :: struct {params:Params_4,field_first,field_count:u32}
    Info_Before :: struct {seed:u32,cell_size:f32,next_layer:u32}
    Info_After :: struct {seed:u32,cell_size:f32,next_layer:u32,cell_auto:bool}
    Symbol_Before :: struct {unit_size:f32,asset:base.Asset_Id}
    Symbol_After :: struct {unit_size:f32,asset:base.Asset_Id,size:[2]f32}
    types:asset.Types
    asset.types_init(&types)
    info:=Info_Before{7,32,3}
    // Never gone and without an impostor; and distances of its own.
    layers:=[?]Before{{params={id=1,tier=.Macro,asset={3,4}}},{params={2,.Micro,{},100,70,40,true},field_count=5}}
    symbols:=[?]Symbol_Before{{2.5,{8,9}}}
    doc:asset.Document
    asset.document_init(&doc,PCG_KIND,{1,2})
    doc.kind_version=3
    _,e0:=asset.document_put_row(&doc,&types,"pcg",&info)
    _,e1:=asset.document_put(&doc,&types,"layers",layers[:])
    _,e2:=asset.document_put(&doc,&types,"symbols",symbols[:])
    testing.expect(t,e0==.None && e1==.None && e2==.None)
    bytes,wrote:=asset.document_bytes(&doc)
    testing.expect_value(t,wrote,asset.Error.None)
    blob,opened:=asset.blob_open(bytes)
    testing.expect_value(t,opened,asset.Error.None)
    moved,error:=pcg_4(&blob)
    if !testing.expect_value(t,error,asset.Error.None) {return}
    file:asset.Asset
    testing.expect_value(t,asset.asset_open(&file,moved),asset.Error.None)
    testing.expect(t,file.blob.header.kind_version==4 && file.blob.header.id=={1,2} && len(file.dependencies)==2)
    row,row_error:=asset.asset_row(&file,&types,"pcg",Info_After)
    testing.expect(t,row_error==.None && row^==Info_After{7,32,3,false})
    got,read:=asset.asset_rows(&file,&types,"layers","",After)
    if !testing.expect(t,read==.None && len(got)==2) {return}
    testing.expect_value(t,got[0],After{params={id=1,tier=.Macro,asset={3,4}}})
    testing.expect_value(t,got[1],After{params={2,.Micro,{},{},100,70,40,true},field_count=5})
    named,named_error:=asset.asset_rows(&file,&types,"symbols","",Symbol_After)
    testing.expect(t,named_error==.None && len(named)==1 && named[0]==Symbol_After{2.5,{8,9},{}})
}
