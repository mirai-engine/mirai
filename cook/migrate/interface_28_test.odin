package migrate

import "core:testing"
import "mirai:asset"

@(test)
interface_28_gives_the_styles_the_blur_of_what_is_behind :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    Key_27 :: enum u8 {Layout_Transition,Blur}
    Key_28 :: enum u8 {Layout_Transition,Backdrop_Blur}
    Layer_27 :: struct {enabled:bool,opacity,radius,backdrop_blur:f32}
    Layer_28 :: struct {enabled:bool,opacity,radius:f32}
    Node_27 :: struct {layer:Layer_27,style:u16}
    Node_28 :: struct {layer:Layer_28,style:u16}
    Style_27 :: struct {scale:f32,shadow:bool}
    Style_28 :: struct {scale,backdrop_blur:f32,shadow:bool}
    Info :: struct {sets:bit_set[Key_27;u32],blur:f32}
    After :: struct {sets:bit_set[Key_28;u32]}
    types:asset.Types
    asset.types_init(&types)
    nodes:=[?]Node_27{{{true,1,0,12},1},{{true,0.5,8,6},2},{{true,1,4,0},0},{{},3}}
    styles:=[?]Style_27{{1,false},{2,true},{3,true},{4,false}}
    infos:=[?]Info{{},{{.Blur},12},{},{{.Blur},9}}
    doc:asset.Document
    asset.document_init(&doc,asset.KIND_UI,{1,2})
    doc.kind_version=27
    _,a:=asset.document_put(&doc,&types,asset.UI_TABLE_NODES,nodes[:])
    _,b:=asset.document_put(&doc,&types,asset.UI_TABLE_STYLES,styles[:])
    _,c:=asset.document_put(&doc,&types,asset.UI_TABLE_STYLE_INFOS,infos[:])
    testing.expect(t,a==.None && b==.None && c==.None)
    bytes,wrote:=asset.document_bytes(&doc)
    testing.expect_value(t,wrote,asset.Error.None)
    blob,opened:=asset.blob_open(bytes)
    testing.expect_value(t,opened,asset.Error.None)
    moved,error:=interface_28(&blob)
    if !testing.expect_value(t,error,asset.Error.None) {return}
    file:asset.Asset
    testing.expect_value(t,asset.asset_open(&file,moved),asset.Error.None)
    testing.expect_value(t,file.blob.header.kind_version,u16(28))
    got_styles,read_styles:=asset.asset_rows(&file,&types,asset.UI_TABLE_STYLES,"",Style_28)
    if !testing.expect(t,read_styles==.None && len(got_styles)==4) {return}
    for want,i in ([]Style_28{{1,0,false},{2,12,true},{3,6,true},{4,9,false}}) {testing.expect_value(t,got_styles[i],want)}
    got_nodes,read_nodes:=asset.asset_rows(&file,&types,asset.UI_TABLE_NODES,"",Node_28)
    if !testing.expect(t,read_nodes==.None && len(got_nodes)==4) {return}
    // The layer only the blur asked for is gone; those with a look of their own stay.
    for want,i in ([]Node_28{{{},1},{{true,0.5,8},2},{{true,1,4},0},{{},3}}) {testing.expect_value(t,got_nodes[i],want)}
    got,read:=asset.asset_rows(&file,&types,asset.UI_TABLE_STYLE_INFOS,"",After)
    testing.expect(t,read==.None && len(got)==4 && got[1].sets=={.Backdrop_Blur})
}
