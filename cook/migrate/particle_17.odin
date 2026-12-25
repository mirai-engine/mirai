package migrate

import "core:mem"
import "mirai:asset"
import "mirai:std/serial"

PARTICLE_KIND :: asset.Fourcc(u32('P')|u32('A')<<8|u32('R')<<16|u32('T')<<24)

// Each layer says where its shape is from its entity: at it, as before. The other
// fields stay as the file has them.
@(private)
particle_17 :: proc(old:^asset.Blob) -> (bytes:[]u8,error:asset.Error) {
    file:asset.Asset
    asset.asset_open(&file,old.data) or_return
    defer asset.asset_close(&file)
    doc:asset.Document
    asset.document_from_asset(&doc,&file) or_return
    defer asset.document_destroy(&doc)
    doc.kind_version=17
    table,found:=asset.document_table(&doc,"particle")
    if !found {return nil,.Corrupt}
    column,whole:=asset.document_column(&doc,table,"")
    if !whole {return nil,.Corrupt}
    schema:serial.Schema
    if serial.schema_clone(&schema,&doc.schema)!=.None {return nil,.Out_Of_Memory}
    defer serial.schema_destroy(&schema)
    row:=schema.types[doc.tables[table].columns[column].type]
    if row.kind!=.Struct {return nil,.Corrupt}
    place,placed:=serial.schema_add(&schema,[3]f32)
    stored:=serial.schema_fields(&schema,doc.tables[table].columns[column].type)
    fields,no_fields:=make([]serial.Field,len(stored)+1)
    if !placed || no_fields!=nil {return nil,.Out_Of_Memory}
    defer delete(fields)
    copy(fields,stored)
    fields[len(stored)]={name="shape_offset",type=place,offset=row.size}
    grown:=serial.Type{kind=.Struct,name=row.name,was=row.was,align=row.align}
    grown.size=u32(mem.align_forward_int(int(row.size)+size_of([3]f32),int(row.align)))
    type,added:=serial.schema_type_add(&schema,grown,fields)
    if !added {return nil,.Out_Of_Memory}
    asset.document_column_retype(&doc,table,column,&schema,type) or_return
    return asset.document_bytes(&doc)
}
