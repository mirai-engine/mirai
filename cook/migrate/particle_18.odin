package migrate

import "core:mem"
import "mirai:asset"
import "mirai:std/serial"

@(private)
Particle_Sort_18 :: enum u32 {Auto,On,Off}

// sort takes three values: a layer that asked for it keeps it and the others
// leave it to the engine. A light without a range, which was none, has no
// intensity: its range is now that of its intensity. That of a Light layer may
// come from its program, as before.
@(private)
particle_18 :: proc(old:^asset.Blob) -> (bytes:[]u8,error:asset.Error) {
    file:asset.Asset
    asset.asset_open(&file,old.data) or_return
    defer asset.asset_close(&file)
    doc:asset.Document
    asset.document_from_asset(&doc,&file) or_return
    defer asset.document_destroy(&doc)
    doc.kind_version=18
    table,found:=asset.document_table(&doc,"particle")
    if !found {return nil,.Corrupt}
    column,whole:=asset.document_column(&doc,table,"")
    if !whole {return nil,.Corrupt}
    schema:serial.Schema
    if serial.schema_clone(&schema,&doc.schema)!=.None {return nil,.Out_Of_Memory}
    defer serial.schema_destroy(&schema)
    row:=schema.types[doc.tables[table].columns[column].type]
    if row.kind!=.Struct {return nil,.Corrupt}
    choice,chosen:=serial.schema_add(&schema,Particle_Sort_18)
    if !chosen {return nil,.Out_Of_Memory}
    stored:=serial.schema_fields(&schema,doc.tables[table].columns[column].type)
    fields,no_fields:=make([]serial.Field,len(stored))
    if no_fields!=nil {return nil,.Out_Of_Memory}
    defer delete(fields)
    place:=u32(mem.align_forward_int(int(row.size),align_of(Particle_Sort_18)))
    fields[len(stored)-1]={name="sort",type=choice,offset=place}
    kept:=0
    sorted,render,range,intensity:=-1,-1,-1,-1
    for field in stored {
        if field.name!="sort" {
            if kept+1==len(fields) {return nil,.Corrupt}
            fields[kept]=field
            kept+=1
        }
        switch field.name {
        case "sort":
            if schema.types[field.type].kind!=.Bool {return nil,.Corrupt}
            sorted=int(field.offset)
        case "render": render=int(field.offset)
        case "light":
            for part in serial.schema_fields(&schema,field.type) {
                switch part.name {
                case "range": range=int(field.offset+part.offset)
                case "intensity": intensity=int(field.offset+part.offset)
                }
            }
        }
    }
    if sorted<0 || render<0 || range<0 || intensity<0 {return nil,.Corrupt}
    target:=&doc.tables[table].columns[column]
    count:=doc.tables[table].rows
    size:=int(row.size)
    asked,no_room:=make([]bool,count)
    if no_room!=nil {return nil,.Out_Of_Memory}
    defer delete(asked)
    LIGHT :: u32(6) // Particle_Render.Light
    for &on,i in asked {
        values:=target.data[i*size:][:size]
        on=values[sorted]!=0
        if (^u32)(&values[render])^!=LIGHT && (^f32)(&values[range])^==0 {(^f32)(&values[intensity])^=0}
    }
    grown:=serial.Type{kind=.Struct,name=row.name,was=row.was,align=max(row.align,align_of(Particle_Sort_18))}
    grown.size=u32(mem.align_forward_int(int(place)+size_of(Particle_Sort_18),int(grown.align)))
    type,added:=serial.schema_type_add(&schema,grown,fields)
    if !added {return nil,.Out_Of_Memory}
    asset.document_column_retype(&doc,table,column,&schema,type) or_return
    target=&doc.tables[table].columns[column]
    for on,i in asked {
        value:=Particle_Sort_18.On if on else .Auto
        mem.copy(&target.data[i*int(grown.size)+int(place)],&value,size_of(value))
    }
    return asset.document_bytes(&doc)
}
