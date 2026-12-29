package ui

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:slice"
import "core:strconv"
import "core:strings"
import "mirai:std/base"
import "mirai:std/serial"
import uf "mirai:std/ui_format"

// How the nodes of a tree read the data of the game. A binding is a path: it
// names a source first (a component of the entity the tree is built for, or
// a storage), dots go into the structs it holds, a number after an array is
// its element ("Hotbar.slots.2.count"), and past a field of type Entity the
// next name is a component of that entity
// ("Player_Stats.target.Nameplate_Data.health"). Inside a List the paths of
// the node it holds start at its element: a field of it, or for an array of
// entities a component of the element. A List that names a component alone
// takes a row of its table per element. A text with paths in braces is a
// template: "HP {health:0}/{most}", whose names are fields of the node with
// the paths they show. After the colon, a format: digits are decimals, %
// shows a fraction as a percent (with its digits after it), mm:ss and
// hh:mm:ss show seconds as a clock and + shows the sign. A pattern such as
// #,##0.00 groups thousands and writes the point as the language does, a bool
// shows "Yes|No", an enum maps its names ("Sword=Espada|Bow=Arco") and a
// number takes the text of its plural category in the language
// ("one=# coin|other=# coins", # is the number). {{ and }} are braces.
//
// The instance resolves the paths once into a plan: the regions of the game
// it reads (a source, a component reached through an entity, the elements of
// an array) and of each the ranges of bytes the tree reads. Its copy holds
// only those ranges, packed; tree_values_refresh compares them with the game
// and copies those that differ, so a field nothing shows costs nothing, and
// keeps which of them changed until the tree is built: only the texts that
// read those are formatted again.

Binding :: uf.Binding
Bindings :: uf.Bindings

// A name kept in the strings of a tree.
Name_Ref :: struct {offset,length:u32}
TREE_PATH_CAPACITY :: 128 // bytes of a path a node binds, with its terminator

// What the bindings of a tree read of the game, as its host gives it.
Localize :: proc(user:rawptr,key:string) -> (text:string,stamp:u64)

Bind_Locale :: struct {texts:^base.Texts,language:string}
bind_localize :: proc(user:rawptr,key:string) -> (text:string,stamp:u64) {
    locale:=(^Bind_Locale)(user)
    generation:=locale.texts.generation if locale.texts!=nil else 0
    stamp=base.hash_combine(base.name_hash(locale.language),u64(generation))
    text=base.text(locale.texts,key,locale.language) or_else key
    return
}

Bind_Host :: struct {
    record_type:proc(user:rawptr,ref:typeid) -> ^runtime.Type_Info,
    record:proc(user:rawptr,ref:typeid,handle:rawptr) -> (data:rawptr,stamp:u64),
    text_type:typeid,
    // Borrowed for the instance lifetime. An empty key queries the generation.
    localize:Localize,
    localize_user:rawptr,
    user:rawptr,
    schema:^serial.Schema,
    // Resolve a read-only @namespace.path. fetch reads it by the hash of the full path.
    semantic:proc(user:rawptr,path:string) -> (type:serial.Type_Index,ok:bool),
    // The type of the source whose name has this name_hash, and whether it is a storage.
    source:proc(user:rawptr,name:u64) -> (type:serial.Type_Index,storage,ok:bool),
    // The bytes of a source of an entity (a storage takes none) and their
    // stamp, which moves when they change; 0: they are compared. nil: the
    // entity does not have it.
    fetch:proc(user:rawptr,name:u64,entity:base.Entity) -> (data:rawptr,stamp:u64),
    // The rows of the table of the component whose name has this name_hash,
    // one after the other: the bytes of the first, how many there are, how
    // far apart they start, and a stamp that moves when any of them changes
    // or rows come and go (0: they are compared). nil data: no rows.
    rows:proc(user:rawptr,name:u64) -> (data:rawptr,count,stride:int,stamp:u64),
    row_entities:proc(user:rawptr,name:u64) -> []base.Entity,
    // Return a writable source and mark it changed, or nil for an unowned row.
    edit:proc(user:rawptr,name:u64,entity:base.Entity) -> rawptr,
}

@(private)
Region_Kind :: enum u8 {Source,Hop,Record,Array,Rows,Local}

// A part of the game the copy of an instance reads.
@(private)
Bind_Region :: struct {
    kind:Region_Kind,
    ref:typeid,
    last_data:rawptr,
    local_start:u32,
    frame:i32,         // the Array in whose element it is packed; -1: the copy itself
    parent:i32,        // Hop: the region whose bytes hold its entity; Array: whose bytes hold the array (a Rows: the table)
    name:u64,          // Source, Hop, Rows: name_hash of the source or the component
    type:serial.Type_Index, // Source, Hop, Rows: of its bytes; Array: of its elements
    src:u32,           // Hop: where its entity is in the bytes of parent; Array: where the array is
    entity:u32,        // Hop or table row: where its entity is packed, in its frame
    count,stride:u32,  // Array: its elements, and their size in the game; Rows: the rows the table has now and how far apart
    dst:u32,           // where it is packed, in its frame
    size:u32,          // packed: of one element for an Array
    first,ranges:u32,  // in Tree_Instance.ranges
    stamp:u64,         // of the bytes copied last, outside arrays
    last:base.Entity,  // Hop outside arrays: the entity they came from
    unchanged:bool,    // outside arrays: its stamp did not move in the last refresh, so its bytes were not looked at
    pure:bool,         // Array: changes only with the inline bytes of its parent
    slice:bool,        // Array: backed by a []T or [dynamic]T header at parent+src
    live_offset:u32,   // Slice length (u32) in the enclosing frame
}
// Bytes of a region the tree reads: where they are in the game and in the
// copy. step: of an f32 shown only as its rounded multiples (floor: those at
// or under it), what it must move to change what is shown; 0: any change
// shows; -1: the bar of a Progress, exact until its pixels are known.
@(private)
Bind_Range :: struct {region:i32,src,dst,size:u32,step,start:f32,floor:bool}

// Where the paths of a node start.
@(private)
Field_Access :: struct {
    field:u32, // one-based index in schema.fields, stable as the schema grows
    readonly:bool,
}

@(private)
Bind_Scope :: struct {
    access:Field_Access,
    locals:Local_Scope,
    copies:u32,
    kind:enum u8 {Sources,Struct,Entity,Value},
    region:i32,  // Struct/Value: whose bytes hold it; Entity: whose bytes hold the entity
    offset:u32,  // in them
    type:serial.Type_Index, // Struct, Value, or Entity
}

// What failed when an instance did not take its tree: the node and what of it.
Bind_Failure :: struct {
    node:int,          // -1: none
    binding:Binding,
    reason:[240]u8,
    simple_path:bool,  // the author can diagnose a single path against the game schema
    template:bool,     // its text names in braces what failed
    capacity:bool,     // the lists of the tree need more than TREE_SLOTS slots, or memory ran out
}

@(private)
Bound :: struct {
    access:Field_Access,
    src:u32, // original offset before packing
    type:serial.Type_Index,
    first,ops:u32, // instructions, zero for a direct field
    local:[^]Local_Value,
    divisor:u32,
    offset,size:u32, // in the frame of the node, once the plan is made; till then, in the bytes of region
    region:i32,
    kind:serial.Type_Kind,
    unsigned_enum:bool,
    text:bool,    // an array of bytes holding NUL-terminated text
    bound:bool,
    count:u32,    // of an array: a color has 4
    elem:serial.Type_Kind,
    stride:u32,   // of an array of options: the size of each
    // Of an enum, or of the enums of an array of options, shown by name: found
    // again each time, because the schema moves its choices as it grows.
    choices_of:^serial.Schema,
    choices_type:serial.Type_Index,
}

@(private)
bound_choices :: proc(b:Bound) -> []serial.Choice {
    return serial.schema_choices(b.choices_of,b.choices_type) if b.choices_of!=nil else nil
}
@(private)
Node_Bound :: struct {
    control,field,draggable:bool,
    drag_name:u64,
    drop_mode:Drop_Mode,
    action_first,action_count:u32,
    radio:f64,
    options_first,options_count:int,
    value,visible,selected,disabled,image,tint,variant,action,watch,options,target,position:Bound,
    col,row,col_span,row_span:Bound,
}
// The array a List builds its node for.
@(private)
Node_Items :: struct {
    offset,stride:u32, // packed, in the frame of the List
    count:u32,  // elements of the array, the most rows of a table or slice; of a List that binds none, its count
    region:i32,
    bound:bool,
    rows:bool,  // of a table: as many elements as the table has rows now, up to count
    slice:bool, // of a slice/dynamic array: live length in the enclosing frame, up to count
    key:Bound,  // in the frame of an element: what tells its item apart, its key field or its entity; unbound, its index
}

@(private)
Format :: enum u8 {Default,Decimals,Percent,Clock,Clock_Hours,Pattern,Choice,Plural}
@(private)
Template_Part :: struct {
    literal:string, // shown as it is; empty for a field
    bound:Bound,
    format:Format,
    decimals:u8,    // Decimals, Percent; Pattern: the most it shows
    sign:bool,
    places:[2]u8,   // Pattern: the least digits before the point and after it
    grouped:bool,   // Pattern: thousands are grouped
    percent:bool,   // Pattern: a fraction shown as a percent
    spec:string,    // Choice and Plural: the texts it chooses from
}
// The parts of the text of a node, in parts of its instance.
@(private)
Template :: struct {first,count:u32,template:bool}

TREE_TEXT_KEPT :: 256 // bytes of the text a node formats that its instance keeps while values do not change

@(private)
Kept_Node :: struct {
    offset:u32,
    length:u16,
    valid:bool,
    known,truth:Bindings,
}

@(private)
predicate :: proc(inst:^Tree_Instance,index,copy:int,kind:Binding,b:Bound,values:rawptr) -> bool {
    kept:=&inst.kept[int(inst.slots[index])+copy]
    // A preceding control may have written a range during this very build.
    if kind not_in kept.known || inst.dirty_any && expr_dirty(inst,b) {
        kept.known+={kind}
        if expr_eval(inst,values,b,copy).number!=0 {kept.truth+={kind}} else {kept.truth-={kind}}
    }
    return kind in kept.truth
}

// The path a node binds, as the tree keeps it.
tree_binding :: proc "contextless" (tree:^Widget_Tree,node:^Node,binding:Binding) -> string {
    ref:=node.binds[binding]
    return string(tree.strings[ref.offset:][:ref.length])
}

// ---------------------------------------------------------------- the plan

// The frame whose copy holds the bytes of a region: the element of an
// Array, for what an Array holds; its frame otherwise.
@(private)
region_home :: proc(instance:^Tree_Instance,region:i32) -> i32 {
    if region<0 {return -1}
    r:=&instance.regions[region]
    return region if r.kind==.Array else r.frame
}

// The region with these keys, made the first time. -1: there is no host to
// make it with.
@(private)
bind_region :: proc(instance:^Tree_Instance,region:Bind_Region) -> i32 {
    for &r,i in instance.regions {
        if r.kind==region.kind && r.frame==region.frame && r.parent==region.parent && r.name==region.name && r.src==region.src && r.ref==region.ref {return i32(i)}
    }
    if instance.host==nil {return -1}
    if _,err:=append(&instance.regions,region);err!=nil {instance.failure.capacity=true;return -1}
    return i32(len(instance.regions)-1)
}

// The tree reads size bytes at src of region: the plan copies them.
@(private)
bind_want :: proc(instance:^Tree_Instance,region:i32,src,size:u32) -> bool {
    if instance.host==nil {
        // Without a host the plan is made: only what it holds is found.
        _,found:=bind_offset(instance,region,src,size)
        return found
    }
    if _,err:=append(&instance.ranges,Bind_Range{region=region,src=src,size=size});err!=nil {instance.failure.capacity=true;return false}
    return true
}

// Where the bytes at src of region are in the copy of its frame.
@(private)
bind_offset :: proc(instance:^Tree_Instance,region:i32,src,size:u32) -> (offset:u32,found:bool) {
    r:=&instance.regions[region]
    origin:=u32(0) if r.kind==.Array else r.dst
    for range in instance.ranges[r.first:][:r.ranges] {
        if src>=range.src && src+size<=range.src+range.size {return origin+range.dst+(src-range.src),true}
    }
    return
}

// The field a path names from scope: its region, where it is in the bytes
// of the region, and its type. Without a host only the regions the plan
// holds are found.
@(private)
bind_resolve :: proc(instance:^Tree_Instance,scope:Bind_Scope,path:string,text:^bool=nil,access:^Field_Access=nil) -> (region:i32,offset:u32,type:serial.Type_Index,ok:bool) {
    schema:=instance.schema
    if schema==nil || path=="" || len(path)>1 && strings.has_suffix(path,".") {return}
    host:=instance.host
    s:=scope
    if access!=nil {access^=scope.access}
    if path[0]=='@' {
        if scope.kind!=.Sources {return}
        source:=Bind_Region{kind=.Source,frame=-1,parent=-1,name=base.name_hash(path)}
        if host!=nil {
            if host.semantic==nil {return}
            source.type=host.semantic(host.user,path) or_return
        }
        at:=bind_region(instance,source)
        if at<0 {return}
        if access!=nil {access.readonly=true}
        return at,0,instance.regions[at].type,true
    }
    if path=="." {
        if s.kind==.Value || s.kind==.Struct || s.kind==.Entity && s.type!=0 {return s.region,s.offset,s.type,true}
        return
    }
    rest:=path
    for rest!="" {
        name:=rest
        if dot:=strings.index_byte(rest,'.');dot>=0 {name,rest=rest[:dot],rest[dot+1:]} else {rest=""}
        if name=="" {return}
        hash:=base.name_hash(name)
        switch s.kind {
        case .Sources,.Entity:
            source:=Bind_Region{kind=.Source,frame=-1,parent=-1,name=hash}
            if s.kind==.Entity {
                bind_want(instance,s.region,s.offset,size_of(base.Entity)) or_return
                source={kind=.Hop,frame=region_home(instance,s.region),parent=s.region,name=hash,src=s.offset}
            }
            if host!=nil {
                if host.source==nil {return}
                t,storage,found:=host.source(host.user,hash)
                if !found || storage && s.kind==.Entity {return}
                source.type=t
            }
            at:=bind_region(instance,source)
            if at<0 {return}
            s={kind=.Struct,region=at,offset=0,type=instance.regions[at].type}
        case .Value:
            t:=serial.schema_type(schema,s.type)
            element,parsed:=strconv.parse_uint(name,10)
            if t==nil || t.kind!=.Array || !parsed || element>=uint(t.count) {return}
            e:=serial.schema_type(schema,t.elem)
            if e==nil {return}
            s.offset+=u32(element)*e.size
            if rest=="" {return s.region,s.offset,t.elem,true}
            #partial switch e.kind {
            case .Struct: s.kind,s.type=.Struct,t.elem
            case .Entity: s.kind,s.type=.Entity,t.elem
            case:         s.type=t.elem
            }
        case .Struct:
            t0:=serial.schema_type(schema,s.type)
            if t0==nil {return}
            if host!=nil && host.record_type!=nil || host==nil {
                hop:=Bind_Region{kind=.Record,parent=s.region,frame=region_home(instance,s.region),src=s.offset,ref=t0.id}
                known:=host==nil
                size:=t0.size
                if host!=nil {
                    if row:=host.record_type(host.user,hop.ref);row!=nil {
                        hop.type=serial.schema_add_type_info(schema,row) or_return
                        known=true
                    }
                }
                if known {
                    at:=bind_region(instance,hop)
                    if at>=0 {
                        bind_want(instance,s.region,s.offset,size) or_return
                        if access!=nil {access.readonly=true}
                        s.region,s.offset,s.type=at,0,instance.regions[at].type
                    } else if host!=nil {return}
                }
            }
            field:=serial.schema_field(schema,s.type,hash)
            if field==nil {return}
            if access!=nil {
                access.field=u32(mem.ptr_sub(field,&schema.fields[0]))+1
                access.readonly||= .Read_Only in field.flags
            }
            type:=field.type
            t:=serial.schema_type(schema,type)
            s.offset+=field.offset
            // A number after an array names its element: "build.2.key".
            for t!=nil && t.kind==.Array && rest!="" {
                segment,after:=rest,""
                if dot:=strings.index_byte(rest,'.');dot>=0 {segment,after=rest[:dot],rest[dot+1:]}
                element,parsed:=strconv.parse_uint(segment,10)
                if !parsed {break}
                e:=serial.schema_type(schema,t.elem)
                if e==nil || element>=uint(t.count) {return}
                s.offset+=u32(element)*e.size
                type,t,rest=t.elem,e,after
            }
            if rest=="" {
                if text!=nil {text^= .Text in field.flags && serial.type_is_bytes(schema,type)}
                return s.region,s.offset,type,true
            }
            #partial switch t.kind {
            case .Struct: s.type=type
            case .Entity: s.kind,s.type=.Entity,type
            case:         return
            }
        }
    }
    // A path that stops at a source or a component names all of it.
    if s.kind==.Struct {return s.region,s.offset,s.type,true}
    return
}

Bind_Kind :: enum u8 {Shown,Number,Numeric,Ratio,Toggle,Buffer,Asset,Color,Vector,Position,Name,Entity,Items,Key,Options,Data,Any}

// The kind of field each binding takes.
bind_kind :: proc "contextless" (binding:Binding,node:Node_Kind) -> Bind_Kind {
    switch binding {
    case .Value:
        #partial switch node {
        case .Field: return .Buffer
        case .View: return .Entity
        case .Draw,.Custom,.Box: return .Any
        case .Switcher,.Selector,.Dropdown: return .Shown
        case .Slider,.Number: return .Numeric
        case .Split_Pane: return .Ratio
        case .Color_Picker: return .Color
        case .Checkbox: return .Toggle
        }
        return .Number
    case .Visible,.Selected,.Disabled:  return .Number
    case .Items:                        return .Options if node==.Selector || node==.Dropdown else .Items
    case .Key:                          return .Key
    case .Image:                        return .Asset
    case .Tint:                         return .Color
    case .Variant,.Action:              return .Name
    case .Target: return .Entity
    case .Position: return .Position
    case .Watch:                        return .Number
    case .Col,.Row,.Col_Span,.Row_Span: return .Numeric
    }
    return .Shown
}

// Shared by the compiled field plan and the authoring path picker.
binding_accepts :: proc "contextless" (want:Bind_Kind,t,elem,letter:serial.Type) -> bool {
    if want==.Any {return t.size>0}
    if want==.Items {return elem.size>0 && (t.kind==.Slice || t.kind==.Array && t.count>0)}
    if want==.Options {
        return t.kind==.Array && elem.size>0 && (elem.kind==.Enum && (elem.size==1 || elem.size==2 || elem.size==4 || elem.size==8) ||
            elem.kind==.Array && letter.kind==.Uint && letter.size==1)
    }
    #partial switch t.kind {
    case .String: return want==.Shown || want==.Name
    case .Bool: return want==.Shown || want==.Number || want==.Toggle
    case .Int,.Uint: return want==.Shown || want==.Number || want==.Numeric || want==.Key
    case .Float: return (t.size==4 || t.size==8) && (want==.Shown || want==.Number || want==.Numeric || want==.Ratio)
    case .Enum: return want==.Shown || want==.Number || want==.Name || want==.Key
    case .Array:
        bytes:=elem.kind==.Uint && elem.size==1
        if want==.Position {return t.count==3 && elem.kind==.Float && elem.size==4}
        if want==.Vector && elem.kind==.Float && elem.size==4 {return t.count>=2 && t.count<=4}
        if want==.Color || want==.Vector {return (t.count==3 || t.count==4) && (bytes || elem.kind==.Float && elem.size==4)}
        return bytes && (want==.Shown || want==.Name || want==.Key || want==.Buffer && t.count>=2)
    case .Asset: return want==.Asset
    case .Entity: return want==.Entity || want==.Key || want==.Data
    case .Struct: return want==.Data
    }
    return false
}

binding_schema_accepts :: proc(schema:^serial.Schema,t:^serial.Type,want:Bind_Kind) -> bool {
    if t==nil {return false}
    elem,letter:serial.Type
    if t.kind==.Array || t.kind==.Slice {
        e:=serial.schema_type(schema,t.elem)
        if e==nil {return false}
        elem=e^
        if want==.Options && elem.kind==.Array {
            l:=serial.schema_type(schema,elem.elem)
            if l==nil {return false}
            letter=l^
        }
    }
    return binding_accepts(want,t^,elem,letter)
}

@(private)
tree_bind_field :: proc(instance:^Tree_Instance,scope:Bind_Scope,path:string,want:Bind_Kind) -> (bound:Bound,ok:bool) {
    if path=="" {return {},true}
    if path[0]=='$' {return local_bind(instance,scope,path[1:],want)}
    schema:=instance.schema
    access:Field_Access
    region,offset,field_type:=bind_resolve(instance,scope,path,access=&access) or_return
    t:=serial.schema_type(schema,field_type)
    if t!=nil && t.kind==.Struct && t.id!=nil && t.id==instance.text_type && want==.Shown {
        key:=serial.schema_field(schema,field_type,base.name_hash("key"))
        if key==nil {return}
        access.readonly=true
        offset+=key.offset
        t=serial.schema_type(schema,key.type)
    }
    if !binding_schema_accepts(schema,t,want) || t.size==0 {return}
    bound={access=access,src=offset,type=field_type,offset=offset,size=t.size,region=region,kind=t.kind,bound=true}
    if t.kind==.String {bound.text=true}
    if t.kind==.Enum {bind_enum(&bound,schema)}
    if t.kind==.Array && want!=.Any {
        bound.count,bound.elem=t.count,serial.schema_type(schema,t.elem).kind
        bound.text=want!=.Color && want!=.Vector && want!=.Position
    }
    bind_want(instance,region,offset,t.size) or_return
    return bound,true
}

// The wire schema records member values but no signedness.
@(private)
bind_enum :: proc(b:^Bound,schema:^serial.Schema) {
    b.choices_of,b.choices_type=schema,b.type
    for c in bound_choices(b^) {
        if b.size<8 && b.size>0 && c.value>=i64(1)<<(b.size*8-1) {b.unsigned_enum=true;break}
    }
}

// Writes value into the bytes of the text field b, without what it held.
@(private)
bound_write_text :: proc(values:rawptr,b:Bound,value:string) {
    if values==nil && b.local==nil || !b.bound || !b.text {return}
    bytes:=mem.byte_slice(bound_address(values,b),int(b.size))
    mem.zero_slice(bytes)
    copy(bytes[:len(bytes)-1],value)
}

// A numeric option must survive the trip through a Changed event and its field.
@(private)
choice_fits :: proc(b:Bound,v:f64) -> bool {
    if math.is_nan(v) || math.is_inf(v) {return false}
    if b.kind==.Float {return b.size==8 || !math.is_inf(f32(v))}
    if b.kind==.Bool {return v==0 || v==1}
    if math.trunc(v)!=v || math.abs(v)>9007199254740991 {return false}
    bits:=b.size*8
    if bits==0 || bits>64 {return false}
    if b.kind==.Uint || b.unsigned_enum {return v>=0 && (bits==64 || v<f64(u64(1)<<bits))}
    top:=f64(u64(1)<<(bits-1))
    return v>=-top && v<top
}

@(private)
choice_parse :: proc(b:Bound,word:string) -> (value:f64,ok:bool) {
    if b.kind==.Enum {
        for c in bound_choices(b) {
            if c.name==word {return f64(c.value),choice_fits(b,f64(c.value))}
        }
        return
    }
    if b.kind==.Bool {return f64(int(word=="true")),word=="true" || word=="false"}
    v,parsed:=strconv.parse_f64(word)
    return v,parsed && choice_fits(b,v)
}

@(private)
choice_error :: proc(failure:^Bind_Failure,index:int,b:Bound,word:string) -> bool {
    failure^={node=index,binding=.Value}
    message:=fmt.tprintf("invalid choice or option '%s' for %v",word,b.kind)
    if b.kind==.Enum {
        if _,numeric:=strconv.parse_int(word);numeric {message=fmt.tprintf("%s; use the member name from the original enum",message)}
        names:=make([dynamic]string,context.temp_allocator)
        for c in bound_choices(b) {append(&names,c.name)}
        message=fmt.tprintf("%s, expected one of %s",message,strings.join(names[:],", ",context.temp_allocator))
    }
    tree_text_set(failure.reason[:],message)
    return false
}

// Labels are presentation. Resolve values against the binding once, even for
// sparse enums and labels whose order differs from the order of the members.
@(private)
choices_plan :: proc(instance:^Tree_Instance,tree:^Widget_Tree,node:^Node,index:int) -> bool {
    plan:=&instance.bounds[index]
    b:=plan.value
    if !b.bound {return true}
    if node.kind==.Radio {
        ref:=node.value
        word:=string(tree.strings[ref.offset:][:ref.length])
        v,ok:=choice_parse(b,word)
        if !ok {return choice_error(&instance.failure,index,b,word)}
        plan.radio=v
        return true
    }
    if node.kind==.Slider || node.kind==.Number {
        for limit in node.range[:2] {
            if !choice_fits(b,f64(limit)) {
                instance.failure={node=index,binding=.Value}
                tree_text_set(instance.failure.reason[:],fmt.tprintf("range endpoint %v does not fit %v (%d bits)",limit,b.kind,b.size*8))
                return false
            }
        }
        return true
    }
    if node.kind!=.Selector && node.kind!=.Dropdown {return true}
    spec:=string(tree.strings[node.text_offset:][:node.text_length])
    if plan.options.bound && (b.kind==.Enum || b.text) {return choice_error(&instance.failure,index,b,"bind_items requires an index")}
    if plan.options.bound || b.kind!=.Enum && strings.index_byte(spec,'=')<0 {
        last:=int(plan.options.count)-1 if plan.options.bound else strings.count(spec,"|")
        if last>0 && !choice_fits(b,f64(last)) {return choice_error(&instance.failure,index,b,fmt.tprintf("option index %d",last))}
        return true
    }
    plan.options_first=len(instance.option_values)
    // Translated labels come from a key and follow declaration order.
    inferred:=(spec=="" || .Localized in node.flags) && b.kind==.Enum
    choices:=bound_choices(b)
    count:=len(choices) if inferred else strings.count(spec,"|")+1
    rest:=spec
    for i in 0..<count {
        word:string
        if inferred {word=choices[i].name} else {
            entry,_,next:=strings.partition(rest,"|")
            rest=next
            if eq:=strings.index_byte(entry,'=');eq>=0 {
                word=strings.trim_space(entry[eq+1:])
            } else if b.kind==.Enum {word=strings.trim_space(entry)}
        }
        if b.text {
            if word=="" || len(word)>=int(b.size) {return choice_error(&instance.failure,index,b,word)}
            continue
        }
        v,valid:=choice_parse(b,word)
        if !valid {return choice_error(&instance.failure,index,b,word)}
        if b.kind==.Float && b.size==4 {v=f64(f32(v))}
        if _,err:=append(&instance.option_values,v);err!=nil {instance.failure={node=index,capacity=true};return false}
        plan.options_count+=1
    }
    return true
}

// The position in options, "Label=Value|...", of the one whose value the field holds; -1: none.
@(private)
tree_option_chosen :: proc(values:rawptr,b:Bound,options:string) -> int {
    rest:=options
    for i:=0;;i+=1 {
        bar:=strings.index_byte(rest,'|')
        entry:=rest if bar<0 else rest[:bar]
        if equal:=strings.index_byte(entry,'=');equal>=0 {
            value:=strings.trim_space(entry[equal+1:])
            matches:=bound_bytes(values,b)==value
            if matches {return i}
        }
        if bar<0 {return -1}
        rest=rest[bar+1:]
    }
}

// The array a Selector or a Dropdown takes its options from: of texts, or
// of enums shown by the names of their values.
@(private)
tree_bind_options :: proc(instance:^Tree_Instance,scope:Bind_Scope,path:string) -> (bound:Bound,ok:bool) {
    if path=="" {return {},true}
    schema:=instance.schema
    region,offset,field_type:=bind_resolve(instance,scope,path) or_return
    t:=serial.schema_type(schema,field_type)
    if !binding_schema_accepts(schema,t,.Options) {return}
    e:=serial.schema_type(schema,t.elem)
    bound={offset=offset,size=t.size,region=region,kind=.Array,bound=true,count=t.count,elem=e.kind,stride=e.size,text=e.kind==.Array}
    if e.kind==.Enum {bound.choices_of,bound.choices_type=schema,t.elem}
    bind_want(instance,region,offset,t.size) or_return
    return bound,true
}

// The array a List names, and where the paths of the node it holds start:
// its element, a struct or an entity. A component named alone, outside
// lists, is its table: up to rows elements, one per row, each that struct.
@(private)
tree_bind_items :: proc(instance:^Tree_Instance,scope:Bind_Scope,path:string,rows:u32) -> (items:Node_Items,element:Bind_Scope,ok:bool) {
    schema:=instance.schema
    if scope.kind==.Sources && schema!=nil && strings.index_byte(path,'.')<0 {
        named:=base.name_hash(path)
        table:=Bind_Region{kind=.Rows,frame=-1,parent=-1,name=named}
        found:=true
        if host:=instance.host;host!=nil {
            if host.source==nil {return}
            t,storage,known:=host.source(host.user,named)
            found=known && !storage && host.rows!=nil
            table.type=t
        }
        if at:=bind_region(instance,table) if found else -1;at>=0 {
            type:=instance.regions[at].type
            e:=serial.schema_type(schema,type)
            if e==nil || e.size==0 || e.kind!=.Struct {return}
            array:=bind_region(instance,{kind=.Array,frame=-1,parent=at,type=type,count=rows,stride=e.size})
            if array<0 {return}
            return {count=rows,region=array,bound=true,rows=true},{kind=.Struct,region=array,type=type},true
        }
    }
    access:Field_Access
    region,offset,field_type:=bind_resolve(instance,scope,path,access=&access) or_return
    t:=serial.schema_type(schema,field_type)
    if !binding_schema_accepts(schema,t,.Items) {return}
    e:=serial.schema_type(schema,t.elem)
    is_slice:=t.kind==.Slice
    count:=rows if is_slice else t.count
    if count==0 {return}
    array:=bind_region(instance,{kind=.Array,frame=region_home(instance,region),parent=region,type=t.elem,src=offset,count=count,stride=e.size,slice=is_slice})
    if array<0 {return}
    items={count=count,region=array,bound=true,slice=is_slice}
    #partial switch e.kind {
    case .Struct:
        element={kind=.Struct,region=array,offset=0,type=t.elem}
    case .Entity:
        element={kind=.Entity,region=array,offset=0,type=t.elem}
        bind_want(instance,array,0,size_of(base.Entity)) or_return
        items.key={size=size_of(base.Entity),region=array,kind=.Entity,bound=true}
    case:
        element={kind=.Value,region=array,offset=0,type=t.elem}
    }
    element.access=access
    return items,element,true
}

// Packs the ranges the tree reads, by region, and places the regions in
// the frames of the copy; every bound then reads its offset in its frame.
// A range keeps the alignment it has in the game.
@(private)
bind_plan :: proc(instance:^Tree_Instance) -> bool {
    locals_init(instance) or_return
    wanted:=instance.ranges[:]
    slice.sort_by(wanted,proc(a,b:Bind_Range) -> bool {return a.region<b.region || a.region==b.region && a.src<b.src})
    merged:=0
    for range in wanted {
        if merged>0 {
            last:=&wanted[merged-1]
            if last.region==range.region && range.src<=last.src+last.size {
                same:=last.src==range.src && last.size==range.size
                // Two bars reading a field can have different scales and widths.
                if same && (last.step<0 || last.step!=range.step || last.floor!=range.floor) {last.step,last.floor=0,false}
                if same {continue}
                // A field shown by its steps is a range of its own.
                if (last.step!=0 || range.step!=0) && range.src==last.src+last.size {wanted[merged]=range;merged+=1;continue}
                last.size=max(last.size,range.src+range.size-last.src)
                last.step,last.floor=0,false
                continue
            }
        }
        wanted[merged]=range
        merged+=1
    }
    base.truncate(&instance.ranges,merged)
    // An array that reaches entities or reads through a slice pointer changes independently of its parent's inline bytes.
    for &r in instance.regions {r.pure=r.kind==.Array && !r.slice}
    for r in instance.regions {
        if r.kind!=.Hop && r.kind!=.Record && !r.slice {continue}
        for frame:=r.frame;frame>=0;frame=instance.regions[frame].frame {instance.regions[frame].pure=false}
    }
    for &r in instance.regions {r.first,r.ranges=0,0}
    for range,i in instance.ranges {
        r:=&instance.regions[range.region]
        if r.ranges==0 {r.first=u32(i)}
        r.ranges+=1
    }
    // Ranges of a region from at, keeping the alignment they have in the game.
    place :: proc(instance:^Tree_Instance,region:i32,at:u32) -> u32 {
        at:=at
        r:=&instance.regions[region]
        origin:=u32(0) if r.kind==.Array else r.dst
        for &range in instance.ranges[r.first:][:r.ranges] {
            at+=(range.src-at)&7
            range.dst=at-origin
            at+=range.size
        }
        return at
    }
    pack :: proc(instance:^Tree_Instance,frame:i32) -> (size:u32,ok:bool) {
        at:=u32(0)
        if frame>=0 {
            at=place(instance,frame,0)
            r:=&instance.regions[frame]
            if instance.regions[r.parent].kind==.Rows {
                r.entity=(at+7)&~u32(7)
                at=r.entity+size_of(base.Entity)
            }
        }
        for i in 0..<len(instance.regions) {
            r:=&instance.regions[i]
            if r.frame!=frame || r.kind==.Array && i32(i)==frame {continue}
            if r.kind==.Local {continue}
            if at>max(u32)-7 {return}
            at+=(8-at&7)&7
            if r.slice {
                if at>max(u32)-8 {return}
                r.live_offset=at
                at+=8 // Keep the first element aligned.
            }
            r.dst=at
            if r.kind==.Array {
                element:=pack(instance,i32(i)) or_return
                if element>max(u32)-7 {return}
                element=(element+7)&~u32(7)
                r=&instance.regions[i]
                r.size=element
                total:=u64(element)*u64(r.count)
                if u64(at)+total>u64(max(u32)) {return}
                at+=u32(total)
            } else {
                at=place(instance,i32(i),at)
                r=&instance.regions[i]
                r.size=at-r.dst
            }
        }
        return at,true
    }
    size:=pack(instance,-1) or_return
    for &r in instance.regions {
        if r.kind==.Record {r.entity,_=bind_offset(instance,r.parent,r.src,1)}
        if r.kind==.Hop {r.entity,_=bind_offset(instance,r.parent,r.src,size_of(base.Entity))}
    }
    // Every bound reads from the copy of its frame.
    rebase :: proc(instance:^Tree_Instance,b:^Bound) {
        if !b.bound || b.ops>0 {return}
        if r:=&instance.regions[b.region];r.kind==.Local {b.local=raw_data(instance.locals[r.local_start:])}
        b.offset,_=bind_offset(instance,b.region,b.offset,b.size)
    }
    for &op in instance.code {rebase(instance,&op.field)}
    for &action in instance.actions {rebase(instance,&action.field);rebase(instance,&action.expr)}
    for &node in instance.bounds {
        rebase(instance,&node.value);rebase(instance,&node.visible);rebase(instance,&node.selected)
        rebase(instance,&node.disabled);rebase(instance,&node.image);rebase(instance,&node.tint);rebase(instance,&node.variant);rebase(instance,&node.options)
        rebase(instance,&node.target);rebase(instance,&node.position)
        rebase(instance,&node.col);rebase(instance,&node.row);rebase(instance,&node.col_span);rebase(instance,&node.row_span)
        rebase(instance,&node.action);rebase(instance,&node.watch)
    }
    for &part in instance.parts {rebase(instance,&part.bound)}
    for &items in instance.items {
        if !items.bound {continue}
        r:=&instance.regions[items.region]
        items.offset,items.stride=r.dst,r.size
        rebase(instance,&items.key)
    }
    e:[3]runtime.Allocator_Error
    instance.values,e[0]=make([]u8,size,instance.allocator)
    instance.sources,e[1]=make([]rawptr,len(instance.regions),instance.allocator)
    instance.dirty,e[2]=make([]bool,len(instance.ranges),instance.allocator)
    return e=={}
}

// Marks every range overlapping b dirty so sibling texts/templates reading the
// same field re-format after a control edits values directly.
@(private)
bound_mark_dirty :: proc(instance:^Tree_Instance,b:Bound) {
    if !b.bound || b.region<0 || int(b.region)>=len(instance.regions) {return}
    r:=&instance.regions[b.region]
    origin:=u32(0) if r.kind==.Array else r.dst
    for range,i in instance.ranges[r.first:][:r.ranges] {
        at:=origin+range.dst
        if b.offset<at+range.size && b.offset+b.size>at {
            instance.dirty[int(r.first)+i]=true
            instance.dirty_any=true
        }
    }
}

// Whether a range a bound reads changed since the tree was built last.
@(private)
bound_dirty :: proc(instance:^Tree_Instance,b:Bound) -> bool {
    if !b.bound || b.region<0 || int(b.region)>=len(instance.regions) {return false}
    r:=&instance.regions[b.region]
    origin:=u32(0) if r.kind==.Array else r.dst
    for range,i in instance.ranges[r.first:][:r.ranges] {
        at:=origin+range.dst
        if b.offset<at+range.size && b.offset+b.size>at && instance.dirty[int(r.first)+i] {return true}
    }
    return false
}

// The range that holds exactly the field a bound reads; nil when none does.
@(private)
bound_range :: proc(instance:^Tree_Instance,b:Bound) -> ^Bind_Range {
    if !b.bound || b.region<0 || int(b.region)>=len(instance.regions) {return nil}
    r:=&instance.regions[b.region]
    origin:=u32(0) if r.kind==.Array else r.dst
    for &range in instance.ranges[r.first:][:r.ranges] {
        if origin+range.dst==b.offset && range.size==b.size {return &range}
    }
    return nil
}

// Every range of a region changed, and those of the regions packed in its elements.
@(private)
region_dirty :: proc(instance:^Tree_Instance,region:i32) {
    r:=&instance.regions[region]
    for i in r.first..<r.first+r.ranges {instance.dirty[i]=true}
    instance.dirty_any=true
    if r.kind!=.Array {return}
    for inner,i in instance.regions {
        if inner.frame==region && i32(i)!=region {region_dirty(instance,i32(i))}
    }
}

// Brings the copy of the instance up to date with the game: of each region,
// the ranges the tree reads are compared and copied where they differ, and
// the ranges that changed are kept for the next build. A source, a table or
// an entity reached outside arrays whose stamp did not move is not looked at,
// nor the arrays in it that reach no entity, unless all is. root: the entity
// whose components the paths name first. changed: a byte of the copy
// changed; missing: the name_hash of a source the paths name that root does
// not have, 0 when it has them all.
tree_values_refresh :: proc(instance:^Tree_Instance,host:^Bind_Host,root:base.Entity,all:=false) -> (changed:bool,missing:u64) {
    if instance.translates && instance.localize!=nil {
        _,stamp:=instance.localize(instance.localize_user,"")
        if stamp==0 || stamp!=instance.locale_stamp {
            instance.locale_stamp=stamp
            instance.locale_dirty,instance.dirty_any,changed=true,true,true
        }
    }
    if len(instance.regions)==0 || host==nil || host.fetch==nil {return}
    values_copy(instance,host,-1,raw_data(instance.values),nil,root,all,instance.sources,&changed,&missing)
    return
}

@(private)
values_copy :: proc(instance:^Tree_Instance,host:^Bind_Host,frame:i32,dst:[^]u8,element:rawptr,root:base.Entity,all:bool,sources:[]rawptr,changed:^bool,missing:^u64) {
    if frame>=0 {
        sources[frame]=element
        ranges_copy(instance,frame,dst,element,changed)
    }
    for i in 0..<len(instance.regions) {
        r:=&instance.regions[i]
        if r.frame!=frame || r.kind==.Array && i32(i)==frame {continue}
        r.unchanged=false
        switch r.kind {
        case .Local: continue
        case .Source,.Hop,.Record:
            entity:=root
            if r.kind==.Hop {entity=(cast(^base.Entity)&dst[r.entity])^}
            data:rawptr
            stamp:u64
            if r.kind==.Record {
                if host.record!=nil {data,stamp=host.record(host.user,r.ref,&dst[r.entity])}
            } else if r.kind==.Source || entity!=0 {data,stamp=host.fetch(host.user,r.name,entity)}
            sources[i]=data
            if data==nil {
                if r.kind==.Source && missing^==0 {missing^=r.name}
                if values_zero(dst[r.dst:][:r.size],changed) {region_dirty(instance,i32(i))}
                r.stamp,r.last=0,0
                continue
            }
            // Outside arrays a stamp that did not move says the bytes did not.
            if frame<0 && !all && stamp!=0 && stamp==r.stamp && entity==r.last && (r.kind!=.Record || data==r.last_data) {r.unchanged=true;continue}
            if frame<0 {r.stamp,r.last,r.last_data=stamp,entity,data}
            ranges_copy(instance,i32(i),dst[r.dst:],data,changed)
        case .Rows:
            data:rawptr
            count,stride:int
            stamp:u64
            if host.rows!=nil {data,count,stride,stamp=host.rows(host.user,r.name)}
            if data==nil {count=0}
            sources[i]=data
            rows:=u32(clamp(count,0,int(max(u32))))
            if rows!=r.count {changed^=true}
            r.unchanged=!all && stamp!=0 && stamp==r.stamp && rows==r.count && u32(stride)==r.stride
            r.stamp,r.count,r.stride=stamp,rows,u32(max(stride,0))
        case .Array:
            parent:=sources[r.parent]
            from:=&instance.regions[r.parent]
            if r.pure && from.unchanged {continue}
            base_ptr:=rawptr(uintptr(parent)+uintptr(r.src)) if parent!=nil else nil
            live,stride:=r.count,r.stride
            owners:[]base.Entity
            if from.kind==.Rows {
                if host.row_entities!=nil {owners=host.row_entities(host.user,from.name)}
                live,stride=min(from.count,r.count),from.stride
            } else if r.slice {
                if base_ptr!=nil {
                    raw:=(^runtime.Raw_Slice)(base_ptr)^
                    base_ptr=raw.data
                    live=u32(clamp(raw.len,0,int(r.count)))
                } else {
                    live=0
                }
                length:=(^u32)(&dst[r.live_offset])
                if live!=length^ {
                    length^=live
                    changed^=true
                }
            }
            invalidate:=false
            for k in 0..<r.count {
                at:=dst[r.dst+k*r.size:]
                if base_ptr==nil || k>=live {
                    if values_zero(at[:r.size],changed) {invalidate=true}
                    continue
                }
                if from.kind==.Rows {
                    owner:=owners[k] if int(k)<len(owners) else 0
                    previous:=(^base.Entity)(&at[r.entity])
                    if previous^!=owner {
                        previous^=owner
                        changed^=true
                        invalidate=true
                    }
                }
                values_copy(instance,host,i32(i),at,rawptr(uintptr(base_ptr)+uintptr(k*stride)),root,all,sources,changed,missing)
            }
            if invalidate {region_dirty(instance,i32(i))}
        }
    }
}

@(private)
ranges_copy :: proc(instance:^Tree_Instance,region:i32,dst:[^]u8,src:rawptr,changed:^bool) {
    r:=&instance.regions[region]
    for range,i in instance.ranges[r.first:][:r.ranges] {
        from:=rawptr(uintptr(src)+uintptr(range.src))
        to:=rawptr(&dst[range.dst])
        if mem.compare_ptrs(to,from,int(range.size))!=0 {
            if range.step>0 && range_same_step(range,(^f32)(to)^,(^f32)(from)^) {continue}
            mem.copy(to,from,int(range.size))
            changed^=true
            instance.dirty[int(r.first)+i]=true
            instance.dirty_any=true
        }
    }
}

// Whether two values of an f32 range show the same: the same step of it.
@(private)
range_same_step :: proc "contextless" (range:Bind_Range,a,b:f32) -> bool {
    if a-a!=0 || b-b!=0 {return false} // NaN or infinite: always shown anew
    half:=f64(0) if range.floor else 0.5
    start:=f64(range.start)
    return math.floor((f64(a)-start)/f64(range.step)+half)==math.floor((f64(b)-start)/f64(range.step)+half)
}

// True when bytes held something, now zero.
@(private)
values_zero :: proc(bytes:[]u8,changed:^bool) -> bool {
    for b in bytes {if b!=0 {mem.zero_slice(bytes);changed^=true;return true}}
    return false
}

// A conditional consumes its own colon before a format starts.
template_end :: proc(text:string) -> (end,colon:int) {
    colon=-1
    quote:u8
    pending:=0
    for c,i in transmute([]u8)text {
        if quote!=0 {if c==quote {quote=0};continue}
        if c=='}' {return i,colon}
        if colon>=0 {continue}
        switch c {
        case '"','\'': quote=c
        case '?': pending+=1
        case ':': if pending>0 {pending-=1} else {colon=i}
        }
    }
    return -1,-1
}

@(private)
tree_template_parse :: proc(parts:^[dynamic]Template_Part,text:string,instance:^Tree_Instance,scope:Bind_Scope) -> (template,ok:bool) {
    defer if !ok && instance.failure.reason[0]==0 {
        tree_text_set(instance.failure.reason[:],"invalid interpolation: check braces, expression and format")
    }
    if text=="" {return false,true}
    if strings.index_byte(text,'{')<0 && strings.index_byte(text,'}')<0 {
        return false,true
    }
    literal_start:=0
    i:=0
    flush :: proc(parts:^[dynamic]Template_Part,text:string) {
        if text!="" {append(parts,Template_Part{literal=text})}
    }
    for i<len(text) {
        c:=text[i]
        if (c=='{' || c=='}') && i+1<len(text) && text[i+1]==c {
            flush(parts,text[literal_start:i+1])
            i+=2
            literal_start=i
            continue
        }
        if c!='{' {i+=1;continue}
        close,colon:=template_end(text[i+1:])
        if close<0 {return true,false}
        flush(parts,text[literal_start:i])
        inside:=text[i+1:][:close]
        name,spec:=inside,""
        if colon>=0 {name,spec=inside[:colon],inside[colon+1:]}
        path:=strings.trim_space(name)
        part:Template_Part
        part.bound=expr_bind(instance,scope,path,.Shown) or_return
        if !part.bound.bound {return true,false}
        if strings.has_prefix(spec,"+") {part.sign=true;spec=spec[1:]}
        kind:=part.bound.kind
        number:=kind==.Int || kind==.Uint || kind==.Float
        switch {
        case spec=="":
        case kind==.Bool && strings.index_byte(spec,'|')>=0:
            part.format,part.spec=.Choice,spec
        case kind==.Enum && strings.index_byte(spec,'=')>=0:
            part.format,part.spec=.Choice,spec
            if !format_names_valid(spec,bound_choices(part.bound)) {return true,false}
        case number && strings.index_byte(spec,'=')>=0:
            part.format,part.spec=.Plural,spec
            if !format_names_valid(spec,nil) {return true,false}
        case number_pattern(&part,spec):
        case spec=="mm:ss":    part.format=.Clock
        case spec=="hh:mm:ss": part.format=.Clock_Hours
        case strings.has_prefix(spec,"%"):
            part.format=.Percent
            if len(spec)>1 {
                digits,digits_ok:=strconv.parse_int(spec[1:])
                if !digits_ok || digits<0 || digits>9 {return true,false}
                part.decimals=u8(digits)
            }
        case:
            digits,digits_ok:=strconv.parse_int(spec)
            if !digits_ok || digits<0 || digits>9 {return true,false}
            part.format,part.decimals=.Decimals,u8(digits)
        }
        // An f32 that only a number of it shows changes the text by its shown steps.
        if instance.host!=nil && kind==.Float && part.bound.size==4 && len(instance.ranges)>0 {
            last:=&instance.ranges[len(instance.ranges)-1]
            #partial switch part.format {
            case .Default:          last.step=0.01
            case .Decimals,.Pattern:last.step=f32(math.pow(10,-f64(part.decimals)))
            case .Percent:          last.step=f32(math.pow(10,-f64(part.decimals)-2))
            case .Clock,.Clock_Hours:last.step,last.floor=1,true
            }
        }
        append(parts,part)
        i+=close+2
        literal_start=i
    }
    flush(parts,text[literal_start:])
    return true,true
}

@(private)
bound_number :: proc(values:rawptr,b:Bound) -> f64 {
    p:=bound_address(values,b)
    #partial switch serial.Type_Kind.Uint if b.unsigned_enum else b.kind {
    case .Bool:return 1 if (cast(^u8)p)^!=0 else 0
    case .Float:return f64((cast(^f32)p)^) if b.size==4 else (cast(^f64)p)^
    case .Int,.Enum:
        switch b.size {
        case 1:return f64((cast(^i8)p)^)
        case 2:return f64((cast(^i16)p)^)
        case 4:return f64((cast(^i32)p)^)
        case 8:return f64((cast(^i64)p)^)
        }
    case .Uint:
        switch b.size {
        case 1:return f64((cast(^u8)p)^)
        case 2:return f64((cast(^u16)p)^)
        case 4:return f64((cast(^u32)p)^)
        case 8:return f64((cast(^u64)p)^)
        }
    }
    return 0
}

// Writes a number into the field b, as its type holds it.
@(private)
bound_write :: proc(values:rawptr,b:Bound,value:f64) {
    if values==nil && b.local==nil || !b.bound {return}
    p:=bound_address(values,b)
    #partial switch serial.Type_Kind.Uint if b.unsigned_enum else b.kind {
    case .Bool:(cast(^bool)p)^=value!=0
    case .Float:if b.size==4 {(cast(^f32)p)^=f32(value)} else {(cast(^f64)p)^=value}
    case .Int,.Enum:
        v:=i64(math.round(value))
        switch b.size {
        case 1:(cast(^i8)p)^=i8(v)
        case 2:(cast(^i16)p)^=i16(v)
        case 4:(cast(^i32)p)^=i32(v)
        case 8:(cast(^i64)p)^=v
        }
    case .Uint:
        v:=u64(max(math.round(value),0))
        switch b.size {
        case 1:(cast(^u8)p)^=u8(v)
        case 2:(cast(^u16)p)^=u16(v)
        case 4:(cast(^u32)p)^=u32(v)
        case 8:(cast(^u64)p)^=v
        }
    }
}

@(private)
bound_bytes :: proc(values:rawptr,b:Bound) -> string {
    if b.kind==.String {return (^string)(bound_address(values,b))^}
    bytes:=mem.byte_slice(bound_address(values,b),int(b.size))
    length:=0
    for length<len(bytes) && bytes[length]!=0 {length+=1}
    return string(bytes[:length])
}

// The name of the value of an enum; empty for one without a name.
@(private)
bound_choice :: proc(values:rawptr,b:Bound) -> string {
    value:=i64(bound_number(values,b))
    for choice in bound_choices(b) {if choice.value==value {return choice.name}}
    return ""
}

// A part of a template, written into buffer in a language, by its code.
@(private)
template_part_write :: proc(buffer:^strings.Builder,v:Expr_Value,part:^Template_Part,language:string) {
    if part.literal!="" {strings.write_string(buffer,part.literal);return}
    b:=part.bound
    switch part.format {
    case .Choice:
        if b.kind==.Enum {
            strings.write_string(buffer,option_shown(part.spec,v.text))
            return
        }
        bar:=strings.index_byte(part.spec,'|')
        if v.number!=0 {strings.write_string(buffer,part.spec[:bar])} else {strings.write_string(buffer,part.spec[bar+1:])}
        return
    case .Plural:
        value:=v.number
        locale:=number_locale(language)
        text:=format_plural(part.spec,plural_of(locale,value))
        for c in transmute([]u8)text {
            if c=='#' {number_write(buffer,value,1,0,2 if b.kind==.Float else 0,true,locale)} else {strings.write_byte(buffer,c)}
        }
        return
    case .Pattern:
        value:=v.number
        if part.sign && value>=0 {strings.write_byte(buffer,'+')}
        number_write(buffer,value*100 if part.percent else value,int(part.places[0]),int(part.places[1]),int(part.decimals),part.grouped,number_locale(language))
        if part.percent {strings.write_byte(buffer,'%')}
        return
    case .Default,.Decimals,.Percent,.Clock,.Clock_Hours:
    }
    if b.text || b.kind==.Bool || b.kind==.Enum && len(bound_choices(b))>0 && part.format==.Default {
        text:string
        switch {
        case b.text:        text=v.text
        case b.kind==.Bool: text="On" if v.number!=0 else "Off"
        case:               text=v.text
        }
        strings.write_string(buffer,text)
        return
    }
    value:=v.number
    if part.sign && value>=0 {strings.write_byte(buffer,'+')}
    digits:[64]u8
    switch part.format {
    case .Default:
        strings.write_string(buffer,number_format(digits[:],value,2 if b.kind==.Float else 0))
    case .Decimals:
        strings.write_string(buffer,strconv.write_float(digits[:],value,'f',int(part.decimals),64)[1 if value>=0 else 0:])
    case .Percent:
        strings.write_string(buffer,strconv.write_float(digits[:],value*100,'f',int(part.decimals),64)[1 if value>=0 else 0:])
        strings.write_byte(buffer,'%')
    case .Pattern,.Choice,.Plural:
    case .Clock,.Clock_Hours:
        if value<0 {strings.write_byte(buffer,'-')}
        seconds:=int(math.floor(abs(value)))
        two :: proc(buffer:^strings.Builder,n:int) {
            strings.write_byte(buffer,u8('0'+n/10%10));strings.write_byte(buffer,u8('0'+n%10))
        }
        if part.format==.Clock_Hours {
            two(buffer,seconds/3600)
            strings.write_byte(buffer,':')
            two(buffer,seconds/60%60)
        } else {
            minutes:=seconds/60
            if minutes>=100 {strings.write_int(buffer,minutes)} else {two(buffer,minutes)}
        }
        strings.write_byte(buffer,':')
        two(buffer,seconds%60)
    }
}

// A template with the values of now, in the text of the frame.
@(private)
template_text :: proc(ctx:^Context,instance:^Tree_Instance,values:rawptr,copy:int,parts:[]Template_Part) -> string {
    buffer:=text_reserve(ctx,TREE_TEXT_KEPT*4)
    if buffer==nil {return ""}
    b:=strings.builder_from_bytes(buffer)
    template_write(&b,instance,values,copy,parts,ctx.game.language)
    return text_commit(ctx,strings.to_string(b))
}

@(private)
template_write :: proc(b:^strings.Builder,instance:^Tree_Instance,values:rawptr,copy:int,parts:[]Template_Part,language:string) {
    for &part in parts {
        v:Expr_Value
        if part.bound.bound {v=expr_eval(instance,values,part.bound,copy)}
        template_part_write(b,v,&part,language)
    }
}

// A color field as a display color: floats are linear.
@(private)
bound_color :: proc(values:rawptr,b:Bound) -> Color {
    c:=bound_rgba(values,b)
    return rgb_color(c.rgb,u8(c.a*255+0.5))
}

@(private)
bound_rgba :: proc(values:rawptr,b:Bound) -> (color:[4]f32) {
    color.a=1
    p:=uintptr(bound_address(values,b))
    for i in 0..<min(int(b.count),4) {
        if b.elem==.Float {
            v:=(cast(^f32)rawptr(p+uintptr(i*4)))^
            color[i]=clamp(v,0,1) if tree_finite(v) else 0
        } else {color[i]=f32((cast(^u8)rawptr(p+uintptr(i)))^)/255}
    }
    if b.elem==.Float {color.rgb=display_color(color.rgb)}
    return
}

@(private)
bound_write_rgba :: proc(values:rawptr,b:Bound,color:[4]f32,display:=true) {
    p:=uintptr(bound_address(values,b))
    c:=color
    if display && b.elem==.Float {c.rgb=linear_color(c.rgb)}
    for i in 0..<min(int(b.count),4) {
        if b.elem==.Float {(^f32)(p+uintptr(i*4))^=c[i]}
        else {(^u8)(p+uintptr(i))^=u8(c[i]*255+0.5)}
    }
}

@(private)
bound_asset :: proc(values:rawptr,b:Bound) -> base.Asset_Id {
    return (cast(^base.Asset_Id)rawptr(uintptr(values)+uintptr(b.offset)))^
}
@(private)
bound_position :: proc(values:rawptr,b:Bound) -> [3]f32 {
    return (cast(^[3]f32)rawptr(uintptr(values)+uintptr(b.offset)))^
}
@(private)
bound_entity :: proc(values:rawptr,b:Bound) -> base.Entity {
    return (cast(^base.Entity)rawptr(uintptr(values)+uintptr(b.offset)))^
}

// A text, or the name of an enum value.
@(private)
bound_name :: proc(values:rawptr,b:Bound) -> string {
    return bound_bytes(values,b) if b.text else bound_choice(values,b)
}

// ---------------------------------------------------------------- formats of a language

// How a language writes numbers and chooses its plurals, by its code (that of
// a translation, as a .strings names it). A region without a row writes as
// its language (es-AR as es), and a language without one as the first. Groups of French and Russian take a
// no-break space, which the font has, in place of their narrow one.
@(private)
Number_Locale :: struct {
    code:string,
    group,point:string,
    least_group:u8, // digits a number has before it is grouped, past the first group (CLDR minimumGroupingDigits)
    plural:Plural_Rule,
    millions:bool,  // a whole number of millions is many
}
@(private)
Plural_Rule :: enum u8 {
    One,         // one: 1, whole
    Zero_Or_One, // one: up to 1
    Slavic,      // one: 1, 21; few: 2 to 4, 22; many: 0, 5 to 20; other: fractions
}
@(private)
NUMBER_LOCALES :: [?]Number_Locale{
    {"en",",",".",1,.One,false},
    {"ru","\u00a0",",",1,.Slavic,false},
    {"es",".",",",2,.One,true},
    {"es-419",",",".",1,.One,true},
    {"de",".",",",1,.One,false},
    {"fr","\u00a0",",",1,.Zero_Or_One,true},
    {"pt-BR",".",",",1,.Zero_Or_One,true},
    {"it",".",",",1,.One,true},
}
@(private)
number_locale :: proc(language:string) -> Number_Locale {
    locales:=NUMBER_LOCALES
    for code:=language;code!="";code=code[:max(strings.last_index_byte(code,'-'),0)] {
        for locale in locales {if locale.code==code {return locale}}
    }
    return locales[0]
}

// The categories of plurals (CLDR).
@(private)
Plural :: enum u8 {Zero,One,Two,Few,Many,Other}
@(private)
PLURAL_NAMES :: [Plural]string{.Zero="zero",.One="one",.Two="two",.Few="few",.Many="many",.Other="other"}

@(private)
plural_of :: proc(locale:Number_Locale,value:f64) -> Plural {
    n:=abs(value)
    i:=math.floor(n)
    whole:=n==i
    switch locale.plural {
    case .One:if whole && i==1 {return .One}
    case .Zero_Or_One:if i<=1 {return .One}
    case .Slavic:
        if !whole {return .Other}
        k:=u64(i)
        if k%10==1 && k%100!=11 {return .One}
        if k%10>=2 && k%10<=4 && (k%100<12 || k%100>14) {return .Few}
        return .Many
    }
    if locale.millions && whole && i!=0 && math.mod(i,1e6)==0 {return .Many}
    return .Other
}

// The text a plural format gives a category: its own, or that of other, or
// the first one.
@(private)
format_plural :: proc(spec:string,category:Plural) -> string {
    names:=PLURAL_NAMES
    found,other,first:string
    rest:=spec
    for index:=0;rest!="";index+=1 {
        bar:=strings.index_byte(rest,'|')
        entry:=rest if bar<0 else rest[:bar]
        if equal:=strings.index_byte(entry,'=');equal>=0 {
            name,text:=entry[:equal],entry[equal+1:]
            if index==0 {first=text}
            if name==names[category] {found=text}
            if name=="other" {other=text}
        }
        if bar<0 {break}
        rest=rest[bar+1:]
    }
    return found if found!="" else other if other!="" else first
}

// Whether every "name=" of a format names a value of the enum, or with no
// choices a category of plurals.
@(private)
format_names_valid :: proc(spec:string,choices:[]serial.Choice) -> bool {
    names:=PLURAL_NAMES
    rest:=spec
    for rest!="" {
        bar:=strings.index_byte(rest,'|')
        entry:=rest if bar<0 else rest[:bar]
        equal:=strings.index_byte(entry,'=')
        if equal<0 {return false}
        name:=entry[:equal]
        known:=false
        if choices!=nil {
            for choice in choices {if choice.name==name {known=true;break}}
        } else {
            for plural in names {if plural==name {known=true;break}}
        }
        if !known {return false}
        if bar<0 {break}
        rest=rest[bar+1:]
    }
    return true
}

// Reads a pattern of number such as #,##0.00 or 0.0%: zeros are digits
// always shown, # digits shown when they are not zero, a comma before the
// point groups thousands. False when spec is not one.
@(private)
number_pattern :: proc(part:^Template_Part,spec:string) -> bool {
    body:=spec
    percent:=strings.has_suffix(body,"%")
    if percent {body=body[:len(body)-1]}
    if body=="" || strings.index_any(body,"#,.")<0 && !(len(body)>1 && body[0]=='0') {return false}
    point:=strings.index_byte(body,'.')
    whole,fraction:=body,""
    if point>=0 {whole,fraction=body[:point],body[point+1:]}
    least_whole:=0
    for c in transmute([]u8)whole {
        switch c {
        case '0':least_whole+=1
        case '#',',':
        case:return false
        }
    }
    least,most:=0,0
    for c in transmute([]u8)fraction {
        switch c {
        case '0':
            if most>least {return false}
            least+=1;most+=1
        case '#':most+=1
        case:return false
        }
    }
    if most>9 || least_whole>32 {return false}
    part.format,part.percent,part.grouped=.Pattern,percent,strings.index_byte(whole,',')>=0
    part.places,part.decimals={u8(least_whole),u8(least)},u8(most)
    return true
}

// A number as a language writes it: at least digits before the point, from
// least to most digits after it, and its thousands grouped.
@(private)
number_write :: proc(buffer:^strings.Builder,value:f64,digits,least,most:int,grouped:bool,locale:Number_Locale) {
    if math.is_nan(value) || math.is_inf(value) {
        scratch:[8]u8
        strings.write_string(buffer,number_format(scratch[:],value))
        return
    }
    scratch:[96]u8
    text:=strconv.write_float(scratch[:],abs(value),'f',clamp(most,0,9),64)
    if len(text)>0 && text[0]=='+' {text=text[1:]}
    whole,fraction:=text,""
    if point:=strings.index_byte(text,'.');point>=0 {whole,fraction=text[:point],text[point+1:]}
    for len(fraction)>least && fraction[len(fraction)-1]=='0' {fraction=fraction[:len(fraction)-1]}
    if value<0 && strings.trim_left(whole,"0")!="" || value<0 && strings.trim_right(fraction,"0")!="" {strings.write_byte(buffer,'-')}
    if whole=="0" && digits==0 {whole=""}
    count:=max(len(whole),digits)
    group:=grouped && count>=3+int(max(locale.least_group,1))
    for i in 0..<count {
        if group && i>0 && (count-i)%3==0 {strings.write_string(buffer,locale.group)}
        pad:=count-len(whole)
        strings.write_byte(buffer,'0' if i<pad else whole[i-pad])
    }
    if fraction!="" {
        strings.write_string(buffer,locale.point)
        strings.write_string(buffer,fraction)
    }
}
