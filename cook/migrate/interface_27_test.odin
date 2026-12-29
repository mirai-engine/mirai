package migrate

import "core:testing"
import "mirai:asset"

@(test)
interface_27_keeps_the_columns_a_child_of_a_grid_took :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    Key_26 :: enum u8 {Columns,Span,Row_Span}
    Key_27 :: enum u8 {Columns,Col_Span,Row_Span,Col,Row}
    Layout_26 :: struct {columns:u16,span,row_span:u8}
    Layout_27 :: struct {columns,col,row:u16,col_span,row_span:u8}
    Before :: struct {layout:Layout_26,own:bit_set[Key_26;u32],key:Key_26,span:f32}
    After :: struct {layout:Layout_27,own:bit_set[Key_27;u32],key:Key_27,span:f32}
    types:asset.Types
    asset.types_init(&types)
    rows:=[?]Before{{{6,2,3},{.Span,.Row_Span},.Span,4},{{1,0,0},{.Columns},.Row_Span,0}}
    doc:asset.Document
    asset.document_init(&doc,asset.KIND_UI,{1,2})
    doc.kind_version=26
    _,put:=asset.document_put(&doc,&types,asset.UI_TABLE_NODES,rows[:])
    testing.expect_value(t,put,asset.Error.None)
    bytes,wrote:=asset.document_bytes(&doc)
    testing.expect_value(t,wrote,asset.Error.None)
    blob,opened:=asset.blob_open(bytes)
    testing.expect_value(t,opened,asset.Error.None)
    moved,error:=interface_27(&blob)
    if !testing.expect_value(t,error,asset.Error.None) {return}
    blob,opened=asset.blob_open(moved)
    testing.expect(t,opened==.None && blob.header.kind_version==27 && blob.header.id=={1,2})
    // Only the version of this build opens: the step after it changes nothing here.
    moved,error=interface_28(&blob)
    file:asset.Asset
    testing.expect(t,error==.None && asset.asset_open(&file,moved)==.None)
    got,read:=asset.asset_rows(&file,&types,asset.UI_TABLE_NODES,"",After)
    if !testing.expect(t,read==.None && len(got)==2) {return}
    testing.expect_value(t,got[0],After{{6,0,0,2,3},{.Col_Span,.Row_Span},.Col_Span,4})
    testing.expect_value(t,got[1],After{{1,0,0,0,0},{.Columns},.Row_Span,0})
}
