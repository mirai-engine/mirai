package migrate

import "core:mem"
import "mirai:asset"
import "mirai:std/serial"

// Add a field to every row without importing the plugin or restating the other fields.
@(private)
append_field :: proc(old:^asset.Blob,version:u16,name,field:string,value:$T) -> (bytes:[]u8,error:asset.Error) {
    file:asset.Asset
    asset.asset_open(&file,old.data) or_return
    defer asset.asset_close(&file)
    doc:asset.Document
    asset.document_from_asset(&doc,&file) or_return
    defer asset.document_destroy(&doc)
    doc.kind_version=version
    table,found:=asset.document_table(&doc,name)
    if !found {return nil,.Corrupt}
    column,whole:=asset.document_column(&doc,table,"")
    if !whole {return nil,.Corrupt}
    schema:serial.Schema
    if serial.schema_clone(&schema,&doc.schema)!=.None {return nil,.Out_Of_Memory}
    defer serial.schema_destroy(&schema)
    row:=schema.types[doc.tables[table].columns[column].type]
    if row.kind!=.Struct {return nil,.Corrupt}
    place,placed:=serial.schema_add(&schema,T)
    stored:=serial.schema_fields(&schema,doc.tables[table].columns[column].type)
    fields,no_fields:=make([]serial.Field,len(stored)+1)
    if !placed || no_fields!=nil {return nil,.Out_Of_Memory}
    defer delete(fields)
    copy(fields,stored)
    fields[len(stored)]={name=field,type=place,offset=row.size}
    grown:=serial.Type{kind=.Struct,name=row.name,was=row.was,align=row.align}
    grown.size=u32(mem.align_forward_int(int(row.size)+size_of(T),int(row.align)))
    type,added:=serial.schema_type_add(&schema,grown,fields)
    if !added {return nil,.Out_Of_Memory}
    asset.document_column_retype(&doc,table,column,&schema,type) or_return
    value:=value
    data:=doc.tables[table].columns[column].data
    for i in 0..<doc.tables[table].rows {
        mem.copy(&data[i*int(grown.size)+int(row.size)],&value,size_of(T))
    }
    return asset.document_bytes(&doc)
}
