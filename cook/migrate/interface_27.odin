package migrate

import "core:strings"
import "mirai:asset"
import "mirai:std/base"
import "mirai:std/serial"

// The columns a child of a grid takes are its col_span, beside its row_span:
// the layouts and the keys of styles that said span keep it under that name.
@(private)
interface_27 :: proc(old:^asset.Blob) -> (bytes:[]u8,error:asset.Error) {
    doc:asset.Document
    asset.document_for_migration(&doc,old.data,asset.KIND_UI,26) or_return
    defer asset.document_destroy(&doc)
    s:=&doc.schema
    for type in s.types {
        #partial switch type.kind {
        case .Struct:
            fields:=s.fields[type.first:][:type.count]
            rows:=false
            for field in fields {rows||=field.name=="row_span"}
            if !rows {continue}
            for &field in fields {
                if field.name!="span" {continue}
                rename(s,&field.name,"col_span") or_return
                field.name_hash=base.name_hash("col_span")
            }
        case .Enum,.Bit_Set:
            choices:=s.choices[type.first:][:type.count]
            rows:=false
            for choice in choices {rows||=choice.name=="Row_Span"}
            if !rows {continue}
            for &choice in choices {if choice.name=="Span" {rename(s,&choice.name,"Col_Span") or_return}}
        }
    }
    // The types are the same under other names: their hashes start again.
    clear(&doc.hashes)
    if !serial.schema_hashes_update(s,&doc.hashes) {return nil,.Out_Of_Memory}
    doc.kind_version=27
    return asset.document_bytes(&doc)
}

// Gives a type, a field or a choice of a schema another name.
@(private)
rename :: proc(s:^serial.Schema,name:^string,to:string) -> asset.Error {
    copied,err:=strings.clone(to,s.allocator)
    if err!=nil {return .Out_Of_Memory}
    delete(name^,s.allocator)
    name^=copied
    return .None
}
