package upgrade

import "core:math"
import "core:mem"
import "core:strings"
import "mirai:asset"
import "mirai:std/base"
import "mirai:std/serial"

// UI 13 to 14: a linear gradient goes by an angle. The gradient of a style was
// Down or Right and is Linear or Radial, with gradient_angle in radians from
// down toward right: Down is Linear at 0, and a style that went Right is
// Linear at a quarter turn. The step renames the choice and gives the rows of
// the styles that went right the field of the angle; the rest of what 14 adds
// (fill3, fill4, stops, letter_spacing, the mode of an image) is read by its
// name as zero.
@(private)
ui_13 :: proc(doc:^asset.Document,c:^Context) -> asset.Error {
    error:=ui_13_styles(doc)
    // The layouts of the types changed: what equal layouts copy whole is told again.
    clear(&doc.hashes)
    if !serial.schema_hashes_update(&doc.schema,&doc.hashes) && error==.None {error=.Out_Of_Memory}
    return error
}
@(private="file")
ui_13_styles :: proc(doc:^asset.Document) -> asset.Error {
    table,found:=asset.document_table(doc,asset.UI_TABLE_STYLES)
    if !found {return .None}
    styles:=&doc.tables[table]
    if len(styles.columns)!=1 {return .Invalid}
    column:=&styles.columns[0]
    s:=&doc.schema
    type:=serial.schema_type(s,column.type)
    if type==nil || type.kind!=.Struct || type.size==0 || u64(styles.rows)*u64(type.size)!=u64(len(column.data)) {return .Invalid}
    stride,align,name:=int(type.size),int(max(type.align,4)),type.name
    gradient:=serial.schema_field(s,column.type,base.name_hash("gradient"))
    if gradient==nil {return .None}
    at:=int(gradient.offset)
    kind:=serial.schema_type(s,gradient.type)
    if kind==nil || kind.kind!=.Enum || kind.size!=1 || at+1>stride {return .Invalid}
    down,right:=-1,-1
    for &choice in serial.schema_choices(s,gradient.type) {
        switch choice.name {
        case "Down":
            linear,error:=strings.clone("Linear",s.allocator)
            if error!=nil {return .Out_Of_Memory}
            delete(choice.name,s.allocator)
            choice.name=linear
            down=int(choice.value)
        case "Right":
            right=int(choice.value)
        }
    }
    if down<0 || right<0 {return .None}
    turned:=0
    for row in 0..<styles.rows {turned+=int(int(column.data[row*stride+at])==right)}
    if turned==0 {return .None}
    if serial.schema_field(s,column.type,base.name_hash("gradient_angle"))!=nil {return .Invalid}

    // The struct of the styles with the angle after its fields.
    float:=serial.TYPE_NONE
    for t,i in s.types {
        if t.kind==.Float && t.size==4 {float=serial.Type_Index(i);break}
    }
    if float==serial.TYPE_NONE {
        added,ok:=serial.schema_type_add(s,{kind=.Float,size=4,align=4})
        if !ok {return .Out_Of_Memory}
        float=added
    }
    old_fields:=serial.schema_fields(s,column.type)
    fields,fields_error:=make([]serial.Field,len(old_fields)+1,doc.allocator)
    if fields_error!=nil {return .Out_Of_Memory}
    defer delete(fields,doc.allocator)
    copy(fields,old_fields)
    offset:=(stride+3)&~3
    fields[len(old_fields)]={name="gradient_angle",type=float,offset=u32(offset)}
    size:=(offset+4+align-1)/align*align
    grown,added:=serial.schema_type_add(s,{kind=.Struct,size=u32(size),align=u32(align),name=name},fields)
    if !added {return .Out_Of_Memory}

    data,data_error:=mem.alloc_bytes(styles.rows*size,max(column.alignment,align,16),doc.allocator)
    if data_error!=nil {return .Out_Of_Memory}
    for row in 0..<styles.rows {
        to:=data[row*size:][:size]
        copy(to,column.data[row*stride:][:stride])
        if int(to[at])==right {
            to[at]=u8(down)
            (^f32)(&to[offset])^=math.PI*0.5
        }
    }
    mem.free_bytes(raw_data(column.data)[:column.capacity],doc.allocator)
    column.data,column.capacity,column.size,column.type=data,len(data),size,grown
    column.alignment=max(column.alignment,align)
    return .None
}
