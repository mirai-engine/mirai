package migrate

import "core:mem"
import "mirai:asset"
import "mirai:std/base"
import "mirai:std/serial"

// The blur of what is behind a node is its style's, beside its fill: it was
// apart, in the info of the style, and drew the node in a layer of its own.
// That layer goes from the nodes that had it for the blur alone. A blur a node
// said itself goes to its style.
@(private)
interface_28 :: proc(old:^asset.Blob) -> (bytes:[]u8,error:asset.Error) {
    doc:asset.Document
    asset.document_for_migration(&doc,old.data,asset.KIND_UI,27) or_return
    defer asset.document_destroy(&doc)
    doc.kind_version=28
    for type in doc.schema.types {
        if type.kind!=.Enum && type.kind!=.Bit_Set {continue}
        keys:=false
        choices:=doc.schema.choices[type.first:][:type.count]
        for choice in choices {keys||=choice.name=="Layout_Transition"}
        if !keys {continue}
        for &choice in choices {if choice.name=="Blur" {rename(&doc.schema,&choice.name,"Backdrop_Blur") or_return}}
    }
    clear(&doc.hashes)
    if !serial.schema_hashes_update(&doc.schema,&doc.hashes) {return nil,.Out_Of_Memory}

    styles:=rows_of(&doc,asset.UI_TABLE_STYLES)
    if styles.count==0 {return asset.document_bytes(&doc)}
    blurs,no_room:=make([]f32,styles.count)
    if no_room!=nil {return nil,.Out_Of_Memory}
    defer delete(blurs)
    if infos:=rows_of(&doc,asset.UI_TABLE_STYLE_INFOS);infos.count>0 {
        if at:=place_of(&doc.schema,infos.type,"blur");at>=0 {
            for i in 0..<min(infos.count,styles.count) {blurs[i]=(^f32)(&infos.data[i*infos.size+at])^}
        }
    }
    if nodes:=rows_of(&doc,asset.UI_TABLE_NODES);nodes.count>0 {
        layer:=place_of(&doc.schema,nodes.type,"layer")
        style:=place_of(&doc.schema,nodes.type,"style")
        if layer>=0 && style>=0 {
            type:=field_type(&doc.schema,nodes.type,"layer")
            enabled,opacity:=place_of(&doc.schema,type,"enabled"),place_of(&doc.schema,type,"opacity")
            radius,blur:=place_of(&doc.schema,type,"radius"),place_of(&doc.schema,type,"backdrop_blur")
            if min(enabled,opacity,radius,blur)<0 {return nil,.Corrupt}
            for i in 0..<nodes.count {
                row:=nodes.data[i*nodes.size:][:nodes.size]
                said:=(^f32)(&row[layer+blur])^
                at:=int((^u16)(&row[style])^)
                if said==0 || at>=styles.count {continue}
                blurs[at]=said
                if (^f32)(&row[layer+opacity])^==1 && (^f32)(&row[layer+radius])^==0 {
                    row[layer+enabled]=0
                    (^f32)(&row[layer+opacity])^=0
                }
            }
        }
    }
    // The styles take one more field, at their end.
    schema:serial.Schema
    if serial.schema_clone(&schema,&doc.schema)!=.None {return nil,.Out_Of_Memory}
    defer serial.schema_destroy(&schema)
    row:=schema.types[styles.type]
    number,known:=serial.schema_add(&schema,f32)
    if !known {return nil,.Out_Of_Memory}
    stored:=serial.schema_fields(&schema,styles.type)
    fields,no_fields:=make([]serial.Field,len(stored)+1)
    if no_fields!=nil {return nil,.Out_Of_Memory}
    defer delete(fields)
    copy(fields,stored)
    place:=u32(mem.align_forward_int(int(row.size),size_of(f32)))
    fields[len(stored)]={name="backdrop_blur",name_hash=base.name_hash("backdrop_blur"),type=number,offset=place}
    grown:=serial.Type{kind=.Struct,name=row.name,was=row.was,align=max(row.align,align_of(f32))}
    grown.size=u32(mem.align_forward_int(int(place)+size_of(f32),int(grown.align)))
    type,added:=serial.schema_type_add(&schema,grown,fields)
    if !added {return nil,.Out_Of_Memory}
    asset.document_column_retype(&doc,styles.table,styles.column,&schema,type) or_return
    data:=doc.tables[styles.table].columns[styles.column].data
    for &blur,i in blurs {mem.copy(&data[i*int(grown.size)+int(place)],&blur,size_of(blur))}
    return asset.document_bytes(&doc)
}

@(private="file")
Rows :: struct {table,column,count,size:int,type:serial.Type_Index,data:[]u8}
@(private="file")
rows_of :: proc(doc:^asset.Document,name:string) -> (r:Rows) {
    table,found:=asset.document_table(doc,name)
    if !found {return}
    column,whole:=asset.document_column(doc,table,"")
    if !whole {return}
    c:=&doc.tables[table].columns[column]
    return {table,column,int(doc.tables[table].rows),int(doc.schema.types[c.type].size),c.type,c.data[:]}
}
// Where a field is in a struct; negative: it has none.
@(private="file")
place_of :: proc(s:^serial.Schema,type:serial.Type_Index,name:string) -> int {
    for field in serial.schema_fields(s,type) {if field.name==name {return int(field.offset)}}
    return -1
}
@(private="file")
field_type :: proc(s:^serial.Schema,type:serial.Type_Index,name:string) -> serial.Type_Index {
    for field in serial.schema_fields(s,type) {if field.name==name {return field.type}}
    return serial.TYPE_NONE
}
