package ui

import "base:runtime"
import "core:fmt"
import "core:mem"
import std_anim "mirai:std/anim"
import mm "mirai:std/math"
import "core:reflect"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import "mirai:std/base"
import uf "mirai:std/ui_format"
import "mirai:std/serial"

// A .ui a document takes names from.
Doc_Lib :: struct {
    id:base.Asset_Id,
    name:string,
    data:Tree_Data,
    linked:Tree_Data, // linked with what it uses: its parameters, flat
}

DOCUMENT_NODE_KEYS :: [?]string{"name","kind","text","key","style","look","image","events","children","slot","multiline","read_only","selectable","vector"}

DOCUMENT_EVENTS :: [?]string{"shown","hidden","clicked","on_change","on_decrease","on_increase"}

DOC_STATES :: [?]struct{key:string,states:Style_States}{{"hover",{.Hovered}},{"focus",{.Focused}},{"pressed",{.Pressed}},{"disabled",{.Disabled}},{"selected",{.Selected}},{"over",{.Over}}}

// The fields a parameter of a widget can go to.
DOC_PARAM_FIELDS :: [Tree_Param_Field]string{
    .Text="text",.Style="style",.Data="data",.Bind_Value="bind_value",
    .Bind_Visible="bind_visible",.Bind_Selected="bind_selected",.Bind_Disabled="bind_disabled",
    .Bind_Items="bind_items",.Bind_Key="bind_key",.Bind_Image="bind_image",.Bind_Tint="bind_tint",
    .Bind_Variant="bind_variant",.Bind_Action="bind_action",.Bind_Watch="bind_watch",
    .Bind_Target="bind_target",.Bind_Position="bind_position",
    .Bind_Col="bind_col",.Bind_Row="bind_row",.Bind_Col_Span="bind_col_span",.Bind_Row_Span="bind_row_span",
    .Variant="variant",.Action="action",.Tag="tag",.Accepts="accepts",
}

// One reading of a document: the scratch its texts live in and, once it
// fails, what is wrong with it.
Reading :: struct {
    allocator:runtime.Allocator,
    raw:string,                // the text a malformed place is told in
    assets:serial.Text_Assets, // how a document names an asset by its path
    problem:string,
    failed:bool,
    internal:bool,             // what failed is not of the document: memory, the types of the build
}

// What a reading says when its allocator has no room left for what failed.
READING_MEMORY :: "the document could not be read: memory ran out"

reading_fail :: proc(reading:^Reading,message:string) {
    reading_failf(reading,"%s",message)
}

reading_failf :: proc(reading:^Reading,format:string,args:..any) {
    reading.failed,reading.internal=true,false
    problem,err:=strings.clone(fmt.tprintf(format,..args),reading.allocator)
    reading.problem=problem
    if err!=nil || problem=="" || problem==READING_MEMORY {reading.problem,reading.internal=READING_MEMORY,true}
}

reading_broke :: proc(reading:^Reading,message:string) {
    reading_fail(reading,message)
    reading.internal=true
}

reading_brokef :: proc(reading:^Reading,format:string,args:..any) {
    reading_failf(reading,format,..args)
    reading.internal=true
}

// A reader of text of a document: asset fields take a path as well as an id.
reading_reader :: proc(reading:^Reading,r:^serial.Text_Reader,text:string) {
    serial.text_reader_init(r,text,reading.allocator)
    r.loose_names=true
    r.assets=reading.assets
}

Doc_Source :: struct {
    asset:base.Asset_Id,
    user:rawptr,
    load:proc(user:rawptr,id:base.Asset_Id) -> (lib:Doc_Lib,problem:string),
}

@(private)
Doc_Args :: struct {
    using source:Doc_Source,
    reading:^Reading,
    keys,values:[dynamic]string,
    schema:^serial.Schema,
    libs:[]Doc_Lib,
    names:map[string]string,
}

// Append-only output of a single load. All slices belong to the caller's arena.
@(private)
Doc_Buffers :: struct {
    states,sets:[dynamic]Tree_State,
    nodes:[dynamic]Tree_Node,
    components:[dynamic]Tree_Component,
    styles:[dynamic]Node_Style,
    style_infos:[dynamic]Tree_Style_Info,
    variants:[dynamic]Tree_Style_Variant,
    overrides:[dynamic]Tree_Override,
    images:[dynamic]Tree_Image,
    anims:[dynamic]Tree_Anim,
    tracks:[dynamic]Tree_Track,
    keys:[dynamic]std_anim.Keyframe,
    parts:[dynamic]Anim,
    anim_sets:[dynamic]Anim_Set,
    fonts:[dynamic]Tree_Font,
    responsive:[dynamic]Responsive_Rule,
    grid_sizes:[dynamic]Size,
    grid_tracks:[dynamic]Grid_Tracks,
    text:[dynamic]u8,
    tokens:[dynamic]Tree_Token,
    token_uses:[dynamic]Tree_Token_Use,
    params:[dynamic]Tree_Param,
}

// Load source once, in declaration order within each table. The host supplies linked imports.
tree_source_read :: proc(reading:^Reading,source:Doc_Source={}) -> (data:Tree_Data,imports:[]Tree_Data,ok:bool) {
    if reading==nil {return}
    if reading.allocator.procedure==nil {reading.allocator=context.temp_allocator}
    reading.failed,reading.internal,reading.problem=false,false,""
    if !utf8.valid_string(reading.raw) {reading_fail(reading,"invalid UTF-8");return}
    allocator:=reading.allocator
    schema:serial.Schema
    serial.schema_init(&schema,allocator)
    names,memory:=make(map[string]string,0,allocator)
    if memory!=nil {reading_broke(reading,READING_MEMORY);return}
    args:=Doc_Args{source=source,reading=reading,schema=&schema,names=names}
    r:Doc_Buffers
    r.states.allocator,r.sets.allocator=allocator,allocator
    r.nodes.allocator=allocator
    r.components.allocator=allocator
    r.styles.allocator=allocator
    r.style_infos.allocator=allocator
    r.variants.allocator=allocator
    r.overrides.allocator=allocator
    r.images.allocator=allocator
    r.anims.allocator=allocator
    r.tracks.allocator=allocator
    r.keys.allocator=allocator
    r.parts.allocator=allocator
    r.anim_sets.allocator=allocator
    r.fonts.allocator=allocator
    r.grid_tracks.allocator,r.grid_sizes.allocator,r.responsive.allocator=allocator,allocator,allocator
    r.text.allocator=allocator
    r.tokens.allocator=allocator
    r.token_uses.allocator=allocator
    r.params.allocator=allocator
    if doc_style(&r,{})<0 {reading_broke(reading,READING_MEMORY);return}
    if !doc_load(&args,&r) || reading.failed {return}
    err:runtime.Allocator_Error
    imports,err=make([]Tree_Data,len(args.libs),allocator)
    if err!=nil {reading_broke(reading,READING_MEMORY);return}
    for &lib,i in args.libs {imports[i]=lib.linked}
    tree_settle(r.styles[:],r.style_infos[:],&r.variants,r.tokens[:],r.token_uses[:])
    tree_nodes_take_styles(r.nodes[:],r.style_infos[:])
    data={
        states=r.states[:],sets=r.sets[:],nodes=r.nodes[:],components=r.components[:],styles=r.styles[:],
        style_infos=r.style_infos[:],variants=r.variants[:],overrides=r.overrides[:],
        images=r.images[:],anims=r.anims[:],tracks=r.tracks[:],
        keys=r.keys[:],parts=r.parts[:],anim_sets=r.anim_sets[:],
        fonts=r.fonts[:],responsive=r.responsive[:],grid_sizes=r.grid_sizes[:],grid_tracks=r.grid_tracks[:],text=r.text[:],
        tokens=r.tokens[:],token_uses=r.token_uses[:],params=r.params[:],
    }
    if !tree_strings_valid(data) {reading_broke(reading,READING_MEMORY);return {},nil,false}
    return data,imports,true
}

@(private)
doc_style :: proc(r:^Doc_Buffers,info:Tree_Style_Info,style:Node_Style={}) -> int {
    if len(r.styles)>=int(max(u16)) {return -1}
    if _,err:=append(&r.styles,style);err!=nil {return -1}
    if _,err:=append(&r.style_infos,info);err!=nil {return -1}
    return len(r.styles)-1
}

@(private)
doc_default_style :: proc(r:^Doc_Buffers,kind:Node_Kind) -> int {
    for info,row in r.style_infos {if kind in info.defaults {return row}}
    look,has:=node_default_look(kind)
    if !has {return 0}
    return doc_style(r,{family=style_family(kind),defaults={kind}},look)
}

node_default :: proc "contextless" (kind:Node_Kind) -> Tree_Node {
    node:=Tree_Node{kind=kind,parent=-1}
    #partial switch kind {
    case .Progress:                node.layout.width,node.layout.height=fixed(120),fixed(8)
    case .Image,.View:             node.layout.width,node.layout.height=fixed(64),fixed(64)
    case .Slider:                  node.layout.width,node.layout.height,node.range=fixed(160),fixed(20),{0,1,0}
    case .Split_Pane:              node.layout.width,node.layout.height=GROW,GROW
    case .Color_Picker:            node.layout.width,node.layout.height=fixed(216),fixed(200)
    case .Field:                   node.layout.width,node.layout.height=fixed(160),fixed(24)
    case .Prompt:                  node.layout.height=fixed(28)
    case .List:                    node.count=3
    case .Scroll:                  node.layout.width,node.layout.height,node.layout.direction=fixed(240),fixed(160),.Column
    case .Tooltip:                 node.layout.padding,node.layout.direction=padding_all(6),.Column
    }
    return node
}

node_default_look :: proc(kind:Node_Kind) -> (look:Node_Style,has:bool) {
    text:=Text_Style{size=16,color={235,238,245,255}}
    #partial switch kind {
    case .Text,.Rich_Text,.Prompt,.Action_Bar,.WorldMarker:
        return {text=text},true
    case .Image,.View,.Particles:
        return {fill={255,255,255,255}},true
    case .Progress:
        return {fill={120,160,255,255},track={44,48,62,255},radius=4},true
    case .Color_Picker,.Button,.Checkbox,.Slider,.Field,.Number,.Selector,.Dropdown,.Radio:
        return {text=text,fill={30,36,52,255},stroke={90,110,150,255},stroke_width=1,track={52,58,76,255},knob={235,240,250,255},mark={120,160,255,255},radius=6},true
    }
    return
}

style_family :: proc(kind:Node_Kind) -> Style_Family {
    #partial switch kind {
    case .Text,.Rich_Text,.Prompt,.Action_Bar,.WorldMarker:                        return .Text
    case .Color_Picker,.Button,.Checkbox,.Slider,.Field,.Number,.Selector,.Dropdown,.Radio: return .Control
    }
    return .Box
}

@(private)
doc_node_named :: proc(r:^Doc_Buffers,name:string) -> ^Tree_Node {
    if name=="" {return nil}
    for &n in r.nodes {if serial.text_field(n.name[:])==name {return &n}}
    return nil
}

doc_param_default :: proc(n:^Tree_Node) -> (Tree_Param_Field,bool) {
    if n==nil {return .Text,false}
    #partial switch n.kind {
    case .Text,.Rich_Text,.Button,.WorldMarker: return .Text,true
    case .Field: return .Bind_Value,true
    case .Split_Pane,.Color_Picker,.Checkbox,.Number,.Slider,.Progress,.Selector,.Dropdown,.Radio: return .Bind_Value,true
    case .Image: return .Bind_Image,true
    case .List: return .Bind_Items,true
    }
    return .Text,false
}

tree_malformed :: proc(reading:^Reading,r:^serial.Text_Reader) -> bool {
    line,column:=serial.text_position(reading.raw,r.offset)
    reading_failf(reading,"malformed JSON at line %d column %d",line,column)
    return false
}

// The keys of an object and the texts of their values, as many as it has: a
// document of many objects keeps no more than they say. A key without escapes
// is a part of text.
tree_object :: proc(reading:^Reading,text:string,what:string) -> (keys,values:[dynamic]string,ok:bool) {
    r:serial.Text_Reader
    serial.text_reader_init(&r,text,reading.allocator)
    if !serial.text_accept(&r,'{') {reading_failf(reading,"%s must be an object",what);return}
    count:=0
    for counter:=r;serial.text_skip(&counter) && serial.text_accept(&counter,':') && serial.text_skip(&counter);count+=1 {
        if !serial.text_accept(&counter,',') {count+=1;break}
    }
    memory:runtime.Allocator_Error
    keys,memory=make([dynamic]string,0,count,reading.allocator)
    if memory==nil {values,memory=make([dynamic]string,0,count,reading.allocator)}
    if memory!=nil {reading_brokef(reading,"%s could not be read: memory ran out",what);return}
    if serial.text_accept(&r,'}') {return keys,values,serial.text_end(&r) || tree_malformed(reading,&r)}
    for {
        key,read:=serial.text_string(&r)
        if !read || !serial.text_accept(&r,':') {return keys,values,tree_malformed(reading,&r)}
        if len(r.scratch)>0 {
            key,memory=strings.clone(key,reading.allocator)
            if memory!=nil {reading_broke(reading,READING_MEMORY);return}
        }
        serial.text_space(&r)
        start:=r.offset
        if !serial.text_skip(&r) {return keys,values,tree_malformed(reading,&r)}
        if slice.contains(keys[:],key) {reading_failf(reading,"%s: duplicate key '%s'",what,key);return}
        if _,error:=append(&keys,key);error!=nil {reading_brokef(reading,"%s could not be read: memory ran out",what);return}
        if _,error:=append(&values,text[start:r.offset]);error!=nil {reading_brokef(reading,"%s could not be read: memory ran out",what);return}
        if serial.text_accept(&r,',') {continue}
        if !serial.text_accept(&r,'}') || !serial.text_end(&r) {return keys,values,tree_malformed(reading,&r)}
        return keys,values,true
    }
}

// The text of the value of a key; empty and false when the params lack it.
@(private)
tree_arg :: proc(args:^Doc_Args,key:string) -> (text:string,found:bool) {
    for k,i in args.keys {if k==key {return args.values[i],true}}
    return
}

// A string value of a key; found false when absent, ok false after failing the reading.
@(private)
tree_arg_string :: proc(args:^Doc_Args,key:string) -> (value:string,found,ok:bool) {
    text,present:=tree_arg(args,key)
    if !present {return "",false,true}
    read:bool
    value,read=doc_string(args.reading,text)
    if !read {reading_failf(args.reading,"%s must be a string",key);return "",true,false}
    return value,true,true
}

// The names of the fields of a type, for an error.
tree_field_names :: proc(types:^serial.Schema,index:serial.Type_Index,skip:[]string) -> string {
    t:=types.types[index]
    b:=strings.builder_make(context.temp_allocator)
    for f in types.fields[t.first:][:t.count] {
        if slice.contains(skip,f.name) {continue}
        if strings.builder_len(b)>0 {strings.write_string(&b,", ")}
        strings.write_string(&b,f.name)
    }
    return strings.to_string(b)
}

tree_fields_read :: proc(reading:^Reading,types:^serial.Schema,$T:typeid,value:^T,text,what:string) -> bool {
    keys,values:=tree_object(reading,text,what) or_return
    for key,i in keys {
        if !doc_field(reading,types,value,key,values[i],what) {return false}
    }
    return true
}

doc_field :: proc(reading:^Reading,types:^serial.Schema,value:^$T,key,text,what:string) -> bool {
    index,known:=serial.schema_add_type_info(types,type_info_of(T))
    if !known {reading_broke(reading,READING_MEMORY);return false}
    skip:[]string
    when T==Tree_Node {
        refused,why:=TREE_NODE_REFUSED,TREE_NODE_WHY
        if at,taken:=slice.linear_search(refused[:],key);taken {return doc_failed(reading,"%s.%s: %s",what,key,why[at])}
        skip=refused[:]
    }
    for f in serial.schema_fields(types,index) {
        if f.name!=key {continue}
        bytes:=mem.ptr_to_bytes(value)[f.offset:]
        r:serial.Text_Reader
        reading_reader(reading,&r,text)
        kind:=types.types[f.type]
        // A scalar can specify every element of a numeric array.
        broadcast:=kind.kind==.Array && len(text)>0 && (text[0]=='-' || text[0]>='0' && text[0]<='9')
        if broadcast {
            broadcast=types.types[kind.elem].kind in bit_set[serial.Type_Kind]{.Int,.Uint,.Float}
        }
        target:=kind.elem if broadcast else f.type
        if !serial.text_read(&r,types,target,bytes,.Text in f.flags) {
            return doc_failed(reading,"%s",serial.text_error_message(&r,fmt.tprintf("%s.%s",what,key),reading.allocator))
        }
        if broadcast {
            size:=int(types.types[target].size)
            for i in 1..<int(kind.count) {copy(bytes[i*size:],bytes[:size])}
        }
        return true
    }
    return doc_failed(reading,"%s has no field '%s'; it has %s",what,key,tree_field_names(types,index,skip))
}

// What a node does not give by the keys of a document, with where it goes instead.
TREE_NODE_REFUSED :: [?]string{"parent","anims","component"}

TREE_NODE_WHY :: [?]string{
    "what a node holds goes in its children",
    "give what it plays with the key events",
    "a use names its widget by the name of its file in kind",
}
// The kinds an array of names gives, each taking a style of family; false
// after failing the reading.
tree_kinds_read :: proc(reading:^Reading,text:string,family:Style_Family) -> (kinds:Node_Kinds,ok:bool) {
    items:=doc_items(reading,text,"defaults",`kinds of node, as ["Button"]`) or_return
    for item in items {
        name,read:=doc_string(reading,item)
        if !read {reading_fail(reading,"defaults must be an array of kinds of node, as [\"Button\"]");return}
        kind:=tree_kind(reading,name) or_return
        if style_family(kind)!=family {reading_failf(reading,"defaults: a %s takes a style of family %s, and this style is of family %s",fmt.tprintf("%v",kind),fmt.tprintf("%v",style_family(kind)),fmt.tprintf("%v",family));return}
        kinds+={kind}
    }
    return kinds,true
}

tree_kind :: proc(reading:^Reading,name:string) -> (kind:Node_Kind,ok:bool) {
    for k in Node_Kind {if k!=.Component && fmt.tprintf("%v",k)==name {return k,true}}
    reading_failf(reading,"kind '%s' is none of Box, Text, Image, Button, Progress, Checkbox, Slider, Field, Number, Selector, Dropdown, Radio, Rich_Text, Prompt, Action_Bar, Scroll, List, Switcher, Popup, Modal, Context_Menu, Radial, Tooltip, View, Particles, Draw, Custom, Split_Pane, Color_Picker, Spacer, or the name of the file of a widget the document uses",name)
    return
}

// The row of the style named name; -1: none.
@(private)
tree_style_row :: proc(r:^Doc_Buffers,name:string) -> int {
    for &info,i in r.style_infos {if serial.text_field(info.name[:])==name {return i}}
    return -1
}

// Reads the tracks of a clip: each a property and its keys, put in time order.
tree_tracks_read :: proc(reading:^Reading,types:^serial.Schema,text:string,tracks:^[dynamic]Tree_Track,keys:^[dynamic]std_anim.Keyframe) -> bool {
    items:=doc_items(reading,text,"tracks","{property, keys}") or_return
    for item,count in items {
        if count>=TREE_CLIP_TRACKS {reading_failf(reading,"a clip has at most %d tracks",TREE_CLIP_TRACKS);return false}
        what:=fmt.tprintf("tracks[%d]",count)
        object_keys,object_values:=tree_object(reading,item,what) or_return
        track:=Tree_Track{first_key=u32(len(keys))}
        has_property:=false
        for key,i in object_keys {
            switch key {
            case "property":
                name,_:=doc_string(reading,object_values[i])
                for p in Anim_Property {if fmt.tprintf("%v",p)==name {track.property,has_property=p,true}}
                if !has_property {reading_failf(reading,"%s.property '%s' is none of Offset, Scale, Rotation, Opacity, Color, Width, Height, Value, Frame, Reveal",what,name);return false}
            case "keys":
                key_items:=doc_items(reading,object_values[i],fmt.tprintf("%s.keys",what),"{time, value, ease, interpolation}") or_return
                for key_item,k in key_items {
                    key:std_anim.Keyframe
                    if !tree_fields_read(reading,types,std_anim.Keyframe,&key,key_item,fmt.tprintf("%s.keys[%d]",what,k)) {return false}
                    if key.time<0 || key.time-key.time!=0 {reading_failf(reading,"%s.keys[%d].time must be a finite number of seconds, 0 or more",what,k);return false}
                    if _,err:=append(keys,key);err!=nil {return doc_failed(reading,READING_MEMORY)}
                }
            case:
                reading_failf(reading,"%s has no '%s'; a track has property and keys",what,key)
                return false
            }
        }
        if !has_property {reading_failf(reading,"%s.property is required",what);return false}
        track.key_count=u32(len(keys))-track.first_key
        run:=keys[track.first_key:]
        slice.sort_by(run,proc(a,b:std_anim.Keyframe) -> bool {return a.time<b.time})
        if _,err:=append(tracks,track);err!=nil {return doc_failed(reading,READING_MEMORY)}
    }
    return true
}
doc_failed :: proc(reading:^Reading,format:string,args:..any) -> bool {
    reading_failf(reading,format,..args)
    return false
}

doc_color_parse :: proc(text:string) -> (color:Color,ok:bool) {
    digits:=len(text)-1
    if len(text)<2 || text[0]!='#' || digits!=6 && digits!=8 {return}
    value,parsed:=strconv.parse_u64_of_base(text[1:],16)
    if !parsed {return}
    if digits==6 {value=value<<8|0xff}
    return Color{u8(value>>24),u8(value>>16),u8(value>>8),u8(value)},true
}

// The text of a JSON string, or empty and false.
doc_string :: proc(reading:^Reading,text:string) -> (value:string,ok:bool) {
    trimmed:=strings.trim_space(text)
    if trimmed=="" || trimmed[0]!='"' {return "",false}
    r:serial.Text_Reader
    serial.text_reader_init(&r,trimmed,reading.allocator)
    read:string
    read,ok=serial.text_string(&r)
    if !ok || !serial.text_end(&r) {return "",false}
    if len(r.scratch)==0 {return read,true}
    copy,err:=strings.clone(read,reading.allocator)
    if err!=nil {reading_broke(reading,READING_MEMORY);return "",false}
    return copy,true
}

doc_number :: proc(text:string) -> (value:f32,ok:bool) {
    return strconv.parse_f32(strings.trim_space(text))
}

doc_bool :: proc(text:string) -> (value,ok:bool) {
    switch strings.trim_space(text) {
    case "true":  return true,true
    case "false": return false,true
    }
    return false,false
}

// The items of a JSON array, each the text of its value. of: what it is an
// array of, for the error.
doc_items :: proc(reading:^Reading,text,what:string,of:="") -> (items:[dynamic]string,ok:bool) {
    items.allocator=reading.allocator
    r:serial.Text_Reader
    serial.text_reader_init(&r,text,reading.allocator)
    if !serial.text_accept(&r,'[') {return items,doc_failed(reading,"%s must be an array%s%s",what," of " if of!="" else "",of)}
    for at:=0;!serial.text_accept(&r,']');at+=1 {
        if at>0 && !serial.text_accept(&r,',') {return items,tree_malformed(reading,&r)}
        serial.text_space(&r)
        start:=r.offset
        if !serial.text_skip(&r) {return items,tree_malformed(reading,&r)}
        if _,err:=append(&items,text[start:r.offset]);err!=nil {return items,doc_failed(reading,READING_MEMORY)}
    }
    return items,true
}

// A number or a size in a style or a node: "grow", "fit", "50%", a number
// for fixed, or the object of a Size. A style may give the name of a token
// (token not empty).
@(private)
doc_size_read :: proc(args:^Doc_Args,text,what:string,size:^Size) -> (token:string,ok:bool) {
    trimmed:=strings.trim_space(text)
    if value,is_number:=doc_number(trimmed);is_number {
        size^=fixed(value)
        return "",true
    }
    if word,is_text:=doc_string(args.reading,trimmed);is_text {
        switch word {
        case "grow":  size^=GROW;return "",true
        case "fit":   size^=FIT;return "",true
        }
        if strings.has_suffix(word,"%") {
            value,parsed:=doc_number(word[:len(word)-1])
            if !parsed {return "",doc_failed(args.reading,"%s: '%s' is no size: give a number for fixed, \"grow\", \"fit\" or \"50%%\"",what,word)}
            size^=percent(value/100)
            return "",true
        }
        return word,true
    }
    return "",tree_fields_read(args.reading,args.schema,Size,size,trimmed,what)
}

@(private)
doc_track :: proc(args:^Doc_Args,item,key:string) -> (size:Size,ok:bool) {
    reading:=args.reading
    if strings.has_prefix(strings.trim_space(item),"{") {
        names,values:=tree_object(reading,item,key) or_return
        if len(names)==1 && names[0]=="minmax" {
            ends:=doc_items(reading,values[0],"minmax") or_return
            if len(ends)!=2 {return {},doc_failed(reading,"minmax needs two sizes")}
            low,number:=doc_number(ends[0])
            if !number || low<0 {return {},doc_failed(reading,"minmax needs a nonnegative minimum")}
            if word,quoted:=doc_string(reading,ends[1]);quoted && word=="grow" {return grow(low),true}
            high,valid:=doc_number(ends[1])
            if !valid || high<low || high<=0 {return {},doc_failed(reading,"minmax needs grow or a positive maximum at least as large as the minimum")}
            return grow(low,high),true
        }
    }
    token:=doc_size_read(args,item,key,&size) or_return
    if token!="" {return {},doc_failed(reading,"%s takes sizes, got '%s'",key,token)}
    return size,true
}

// An enum of a document: the name of a member of type, in any case, into
// the byte of value.
doc_enum_read :: proc(reading:^Reading,text,what:string,type:typeid,value:rawptr) -> bool {
    names:=reflect.enum_field_names(type)
    if word,is_text:=doc_string(reading,text);is_text {
        values:=reflect.enum_field_values(type)
        for name,i in names {
            if strings.equal_fold(name,word) {(^u8)(value)^=u8(values[i]);return true}
        }
    }
    lower:=make([dynamic]string,context.temp_allocator)
    for name in names {append(&lower,strings.to_lower(name,context.temp_allocator))}
    return doc_failed(reading,"%s: give one of %s",what,strings.join(lower[:],", ",context.temp_allocator))
}

doc_enum_text :: proc(value:$E) -> string {return strings.to_lower(fmt.tprintf("%v",value),context.temp_allocator)}

// The sides of a padding: a number, [x, y] or [left, top, right, bottom].
doc_padding_read :: proc(reading:^Reading,text,what:string,padding:^[4]f32) -> (token:string,ok:bool) {
    trimmed:=strings.trim_space(text)
    if value,is_number:=doc_number(trimmed);is_number {padding^=padding_all(value);return "",true}
    if word,is_text:=doc_string(reading,trimmed);is_text {return word,true}
    items:=doc_items(reading,trimmed,what) or_return
    values:[4]f32
    for item,i in items {
        if i>=4 {return "",doc_failed(reading,"%s: at most four numbers: left, top, right and bottom",what)}
        values[i],ok=doc_number(item)
        if !ok {return "",doc_failed(reading,"%s: give numbers",what)}
    }
    switch len(items) {
    case 2: padding^=padding_xy(values[0],values[1])
    case 4: padding^=values
    case:   return "",doc_failed(reading,"%s: give a number, [x, y] or [left, top, right, bottom]",what)
    }
    return "",true
}

doc_lib_of :: proc(libs:[]Doc_Lib,id:base.Asset_Id) -> ^Doc_Lib {
    for &lib in libs {if lib.id==id {return &lib}}
    return nil
}

// The file a kind names, of those a document takes names from; none: no kind.
@(private)
doc_use_find :: proc(args:^Doc_Args,name:string) -> base.Asset_Id {
    for &lib in args.libs {if lib.name==name {return lib.id}}
    return {}
}

@(private)
doc_token_find :: proc(r:^Doc_Buffers,libs:[]Doc_Lib,name:string) -> (token:^Tree_Token) {
    for &t in r.tokens {if serial.text_field(t.name[:])==name {return &t}}
    for &lib in libs {
        for &t in lib.data.tokens {if serial.text_field(t.name[:])==name {return &t}}
    }
    return nil
}

// The row of the style called name: of this file, one that names a file it
// takes styles from (made the first time), or -1.
@(private)
doc_style_row :: proc(args:^Doc_Args,r:^Doc_Buffers,name:string) -> int {
    if row:=tree_style_row(r,name);row>=0 {return row}
    for &lib,i in args.libs {
        for &info in lib.data.style_infos {
            if serial.text_field(info.name[:])!=name {continue}
            row:=doc_style(r,{from=u16(i+1)})
            if row<0 {return -1}
            tree_text_set(r.style_infos[row].name[:],name)
            return row
        }
    }
    return -1
}

// The color a key gives: #rrggbb, #rrggbbaa, or the name of a token of a color.
@(private)
doc_color_value :: proc(args:^Doc_Args,r:^Doc_Buffers,text,what:string) -> (color:Color,token:string,ok:bool) {
    reading:=args.reading
    word,is_text:=doc_string(reading,text)
    if !is_text {return {},"",doc_failed(reading,"%s must be a color: #rrggbb, #rrggbbaa or the name of a token",what)}
    if len(word)>0 && word[0]=='#' {
        parsed:bool
        color,parsed=doc_color_parse(word)
        if !parsed {return {},"",doc_failed(reading,"%s: '%s' is no color: write #rrggbb or #rrggbbaa",what,word)}
        return color,"",true
    }
    t:=doc_token_find(r,args.libs,word)
    if t==nil {return {},"",doc_failed(reading,"%s names the token '%s', which is not declared in tokens or in a file this one uses",what,word)}
    if t.numeric {return {},"",doc_failed(reading,"%s names '%s', a token of a number",what,word)}
    return t.color,word,true
}

// The value of the token of a number that a key names.
@(private)
doc_number_token :: proc(args:^Doc_Args,r:^Doc_Buffers,word,what:string) -> (number:f32,ok:bool) {
    t:=doc_token_find(r,args.libs,word)
    if t==nil || !t.numeric {return 0,doc_failed(args.reading,"%s names '%s', which is no number token",what,word)}
    return t.number,true
}

// The number a key gives; a style (r) can give the name of a token of a
// number, a node (r nil) cannot.
@(private)
doc_number_value :: proc(args:^Doc_Args,r:^Doc_Buffers,text,what:string) -> (number:f32,token:string,ok:bool) {
    if value,is_number:=doc_number(text);is_number {return value,"",true}
    if r==nil {return 0,"",doc_failed(args.reading,"%s must be a number",what)}
    word,is_text:=doc_string(args.reading,text)
    if !is_text {return 0,"",doc_failed(args.reading,"%s must be a number or the name of a token",what)}
    number,ok=doc_number_token(args,r,word,what)
    return number,word,ok
}

// The key a name is: by itself, or with group a part of that object.
doc_key_find :: proc(group,name:string) -> (key:Style_Key,ok:bool) {
    for k,which in STYLE_KEYS {
        if k.group==group && k.name==name {return which,true}
    }
    return
}

// The names a document has for the values of a style, or with rule of a
// state: its keys and the objects of the others; with group, the parts of it.
doc_key_names :: proc(group:string,rule:bool) -> string {
    names:=make([dynamic]string,context.temp_allocator)
    for k in STYLE_KEYS {
        if rule && !k.rule {continue}
        name:=k.name if k.group==group else k.group if group=="" else ""
        if name!="" && !slice.contains(names[:],name) {append(&names,name)}
    }
    return strings.join(names[:],", ",context.temp_allocator)
}

// The group of fields of an instance or an override a field of a parameter is in.
doc_param_group :: proc(field:Tree_Param_Field) -> Node_Field {
    #partial switch field {
    case .Text:    return .Text
    case .Style:   return .Style
    case .Variant: return .Variant
    case .Action:  return .Action
    case .Tag,.Accepts: return .Drag
    }
    return .Bindings
}

// The text field of a node that a parameter of bind or data goes to; nil for text and style.
doc_param_slot :: proc(n:^Tree_Node,field:Tree_Param_Field) -> ^Tree_String {
    #partial switch field {
    case .Data:          return &n.data
    case .Bind_Value:    return &n.bind_value
    case .Bind_Visible:  return &n.bind_visible
    case .Bind_Selected: return &n.bind_selected
    case .Bind_Disabled: return &n.bind_disabled
    case .Bind_Items:    return &n.bind_items
    case .Bind_Key:      return &n.bind_key
    case .Bind_Image:    return &n.bind_image
    case .Bind_Tint:     return &n.bind_tint
    case .Bind_Variant:  return &n.bind_variant
    case .Bind_Action:   return &n.bind_action
    case .Bind_Watch:    return &n.bind_watch
    case .Bind_Target:   return &n.bind_target
    case .Bind_Position: return &n.bind_position
    case .Bind_Col:      return &n.bind_col
    case .Bind_Row:      return &n.bind_row
    case .Bind_Col_Span: return &n.bind_col_span
    case .Bind_Row_Span: return &n.bind_row_span
    case .Variant:       return &n.variant
    case .Action:        return &n.action
    case .Tag:           return &n.tag
    case .Accepts:       return &n.accepts
    }
    return nil
}

// Prefixes the error of the reading with where it happened; false.
document_failed :: proc(reading:^Reading,what:string) -> bool {
    if !reading.internal {reading_failf(reading,"%s: %s",what,reading.problem)}
    return false
}

@(private)
doc_assignments :: proc(reading:^Reading,raw:string,out:^[dynamic]Tree_State,state:bool) -> bool {
    label:="state" if state else "set"
    keys,values:=tree_object(reading,raw,label) or_return
    if !state && len(keys)==0 {return doc_failed(reading,"set needs a destination")}
    for key,i in keys {
        a:Tree_State
        if len(key)>=len(a.path) || strings.index_byte(key,0)>=0 {return doc_failed(reading,"invalid %s path",label)}
        tree_text_set(a.path[:],key)
        if word,ok:=doc_string(reading,values[i]);ok {
            if len(word)>=len(a.value.text) || strings.index_byte(word,0)>=0 {return doc_failed(reading,"%s.%s takes up to 255 bytes",label,key)}
            a.value.kind=.Text
            tree_text_set(a.value.text[:],word)
        } else if on,ok:=doc_bool(values[i]);ok {
            a.value.number=f64(int(on))
        } else if number,ok:=strconv.parse_f64(values[i]);ok {
            a.value.kind,a.value.number=.Number,number
        } else if !state && strings.has_prefix(values[i],"[") {
            channels:=doc_items(reading,values[i],key) or_return
            if len(channels)<2 || len(channels)>4 {return doc_failed(reading,"set needs 2 to 4 vector elements")}
            a.value.kind,a.value.number=.Vector,f64(len(channels))
            for channel,j in channels {
                v,valid:=strconv.parse_f64(channel)
                if !valid || !tree_finite(f32(v)) {return doc_failed(reading,"expected a finite vector element")}
                a.value.vector[j]=f32(v)
            }
        } else {return doc_failed(reading,"%s.%s needs a boolean, number or string",label,key)}
        if !uf.assignment_valid(&a,state) {return doc_failed(reading,"invalid %s entry '%s'",label,key)}
        if _,err:=append(out,a);err!=nil {reading_broke(reading,READING_MEMORY);return false}
    }
    return true
}

@(private)
doc_load :: proc(args:^Doc_Args,r:^Doc_Buffers) -> (ok:bool) {
    reading:=args.reading
    keys,values:=tree_object(reading,reading.raw,"document") or_return
    if !slice.contains(keys[:],"version") {return doc_failed(reading,"the interface has no version")}
    if !slice.contains(keys[:],"id") {return doc_failed(reading,"the interface has no id")}
    use,params,tokens,styles,anims,nodes:string
    for key,i in keys {
        switch key {
        case "version":
            if values[i]!=fmt.tprint(uf.SOURCE_VERSION) {return doc_failed(reading,"unsupported interface version")}
        case "id":
            word,read:=doc_string(reading,values[i])
            id,valid:=base.asset_id_parse(word)
            if !read || !valid || id=={} || args.asset!={} && id!=args.asset {
                reading_fail(reading,"id must match the interface being loaded")
                return
            }
            args.asset=id
        case "state": doc_assignments(reading,values[i],&r.states,true) or_return
        case "use":        use=values[i]
        case "params":     params=values[i]
        case "tokens":     tokens=values[i]
        case "styles":     styles=values[i]
        case "animations": anims=values[i]
        case "nodes":      nodes=values[i]
        case "components":
            reading_fail(reading,"document has no 'components': a component is a widget, a .ui of its own; write it as a file and name it in use")
            return
        case:
            reading_failf(reading,"document has no '%s'; it has version, id, use, state, params, tokens, styles, animations and nodes",key)
            return
        }
    }
    if use!="" {
        items:=doc_items(reading,use,"use") or_return
        libs,err:=make([]Doc_Lib,len(items),reading.allocator)
        if err!=nil {reading_broke(reading,READING_MEMORY);return}
        for item,i in items {
            path,is_text:=doc_string(reading,item)
            if !is_text {return doc_failed(reading,"use[%d] must be the path of a .ui",i)}
            named:=reading.assets
            if named.resolve==nil || args.load==nil {return doc_failed(reading,"use[%d]: no project to read '%s' from",i,path)}
            id,problem:=named.resolve(named.user,path,".ui")
            if problem!="" {return doc_failed(reading,"use[%d]: %s",i,problem)}
            if id==args.asset {return doc_failed(reading,"use[%d]: a .ui takes names from other files, not from itself",i)}
            if doc_lib_of(args.libs,id)!=nil {continue}
            lib,why:=args.load(args.user,id)
            if why!="" {return doc_failed(reading,"use[%d] '%s': %s",i,path,why)}
            if lib.id!=id || lib.name=="" || len(lib.name)>=TREE_NAME_CAPACITY || len(args.libs)>=int(max(u16)) {
                return doc_failed(reading,"use[%d]: invalid widget '%s'",i,path)
            }
            for k in Node_Kind {if fmt.tprintf("%v",k)==lib.name {return doc_failed(reading,"use[%d]: a node kind goes by the name '%s'; give the file another",i,lib.name)}}
            if doc_use_find(args,lib.name)!={} {return doc_failed(reading,"use[%d]: another widget is called '%s'",i,lib.name)}
            c:=Tree_Component{widget=id}
            tree_text_set(c.name[:],lib.name)
            if _,e:=append(&r.components,c);e!=nil {reading_broke(reading,READING_MEMORY);return}
            libs[len(args.libs)]=lib
            args.libs=libs[:len(args.libs)+1]
        }
    }
    if tokens!="" && !doc_tokens_read(reading,r,tokens) {return}
    if styles!="" {
        names,bodies:=tree_object(reading,styles,"styles") or_return
        // A style can extend a later declaration.
        for name in names {
            if name=="" || len(name)>=TREE_NAME_CAPACITY {return doc_failed(reading,"styles.%s: a style has a name shorter than %d bytes",name,TREE_NAME_CAPACITY)}
            info:Tree_Style_Info
            tree_text_set(info.name[:],name)
            if doc_style(r,info)<0 {return doc_failed(reading,"the .ui holds no more styles")}
        }
        for name,i in names {
            what:=fmt.tprintf("styles.%s",name)
            style:=args^
            style.keys,style.values=tree_object(reading,bodies[i],what) or_return
            if !doc_style_read(&style,r,i+1,true) {return document_failed(reading,what)}
        }
    }
    if anims!="" {
        names,bodies:=tree_object(reading,anims,"animations") or_return
        for name,i in names {
            if !doc_anim(args,r,name,bodies[i]) {return document_failed(reading,fmt.tprintf("animations.%s",name))}
        }
    }
    if nodes!="" && !doc_nodes_read(args,r,nodes,-1,"nodes") {return}
    for &n in r.nodes {
        if n.style!=0 && r.style_infos[n.style].name[0]!=0 {r.style_infos[n.style].family=style_family(n.kind)}
    }
    if params!="" && !doc_params_read(args,r,params) {return}
    return doc_widget_shape(reading,r)
}

@(private)
doc_tokens_read :: proc(reading:^Reading,r:^Doc_Buffers,text:string) -> bool {
    keys,values:=tree_object(reading,text,"tokens") or_return
    for name,i in keys {
        value:=values[i]
        token:Tree_Token
        if name=="" || len(name)>=TREE_NAME_CAPACITY {reading_failf(reading,"tokens.%s: a token has a name shorter than %d bytes",name,TREE_NAME_CAPACITY);return false}
        tree_text_set(token.name[:],name)
        if number,is_number:=doc_number(value);is_number {
            token.numeric,token.number=true,number
        } else if word,is_text:=doc_string(reading,value);is_text {
            color,parsed:=doc_color_parse(word)
            if !parsed {reading_failf(reading,"tokens.%s: '%s' is no color: write #rrggbb or #rrggbbaa",name,word);return false}
            token.color=color
        } else {
            reading_failf(reading,"tokens.%s must be a number or a color, #rrggbb or #rrggbbaa",name)
            return false
        }
        if _,err:=append(&r.tokens,token);err!=nil {return doc_failed(reading,READING_MEMORY)}
    }
    return true
}

// Both keys represent one choice. An explicit choice replaces any inherited sizing mode.
@(private)
doc_grid :: proc(reading:^Reading,layout:^Layout,own:^Style_Keys,tracks:[2]string={}) -> bool {
    auto:=.Auto_Fit_Min in own^
    if auto && (tracks[0]!="" || .Columns in own^) {
        return doc_failed(reading,"choose one of auto_fit_min, tracks or columns")
    }
    if auto || tracks!={} {
        if .Direction in own^ && layout.direction!=.Grid {return doc_failed(reading,"tracks and auto_fit_min require grid direction")}
        layout.direction=.Grid
        own^+={.Direction}
    }
    if auto || tracks[0]!="" || .Columns in own^ {own^+={.Auto_Fit_Min,.Columns}}
    return true
}

@(private)
doc_responsive :: proc(args:^Doc_Args,r:^Doc_Buffers,text:string) -> (run:Style_Rules,ok:bool) {
    reading:=args.reading
    items:=doc_items(reading,text,"responsive") or_return
    run={u32(len(r.responsive)),u32(len(items))}
    for item,i in items {
        what:=fmt.tprintf("responsive[%d]",i)
        keys,values:=tree_object(reading,item,what) or_return
        rule:=Responsive_Rule{high={max(f32),max(f32),max(f32)}}
        info:Tree_Style_Info
        bounds:=false
        for key,k in keys {
            value:=values[k]
            switch key {
            case "scope":
                if !doc_enum_read(reading,value,what,Responsive_Scope,&rule.scope) {return {},false}
            case "min_width","max_width","min_height","max_height","min_aspect","max_aspect":
                number,valid:=doc_number(value)
                if !valid || number<0 {return {},doc_failed(reading,"%s.%s must be nonnegative",what,key)}
                axis:=0 if key[4:]=="width" else 1 if key[4:]=="height" else 2
                if key[:3]=="min" {rule.low[axis]=number} else {rule.high[axis]=number}
                bounds=true
            case:
                if !doc_style_value_read(args,r,-1,&rule.values,&info,&rule.keys,"",{},key,value) {
                    return {},document_failed(reading,what)
                }
            }
        }
        rule.layout=info.layout
        doc_grid(reading,&rule.layout,&rule.keys) or_return
        if !bounds || !responsive_rule_valid(&rule) {
            return {},doc_failed(reading,"%s needs ordered bounds and layout or look properties, excluding program",what)
        }
        if _,err:=append(&r.responsive,rule);err!=nil {return {},doc_failed(reading,READING_MEMORY)}
    }
    return run,true
}

// A style as the document declares it, at row: what it extends, its values,
// states, variants and rules. named false for a look of a node.
@(private)
doc_style_read :: proc(args:^Doc_Args,r:^Doc_Buffers,row:int,named:bool) -> bool {
    reading:=args.reading
    info:=&r.style_infos[row]
    style:=&r.styles[row]
    for key,i in args.keys {
        value:=args.values[i]
        switch key {
        case "responsive":
            info.responsive=doc_responsive(args,r,value) or_return
        case "family":
            if !named {reading_fail(reading,"family: a look is of the family of its node");return false}
            text,_,read:=tree_arg_string(args,"family")
            if !read {return false}
            known:=false
            for f in Style_Family {if fmt.tprintf("%v",f)==text {info.family,known=f,true}}
            if !known {reading_failf(reading,"family '%s' is none of Box, Text, Control",text);return false}
        case "extends":
            word,is_text:=doc_string(reading,value)
            if !is_text {reading_fail(reading,"extends must be the name of a style");return false}
            tree_text_set(info.extends[:],word)
        case "defaults","hover","focus","pressed","disabled","selected","over","variants","rules":
        case:
            if !doc_style_value_read(args,r,row,style,info,&info.sets,"",{},key,value) {return false}
        }
    }
    doc_grid(reading,&info.layout,&info.sets) or_return
    if ext:=serial.text_field(info.extends[:]);ext!="" {
        if doc_style_row(args,r,ext)<0 {reading_failf(reading,"extends: '%s' is no style of this file or of a file it uses",ext);return false}
        info=&r.style_infos[row]
    }
    if text,found:=tree_arg(args,"defaults");found {
        kinds,read:=tree_kinds_read(reading,text,info.family)
        if !read {return false}
        for &other in r.style_infos {other.defaults-=kinds}
        info.defaults=kinds
    }
    for s in DOC_STATES {
        text,found:=tree_arg(args,s.key)
        if !found {continue}
        rule_keys,rule_values:=tree_object(reading,text,s.key) or_return
        rule:=doc_rule_row(r,row,"",s.states)
        if !doc_rule_read(args,r,row,rule,rule_keys,rule_values,s.key) {return document_failed(reading,s.key)}
    }
    if text,found:=tree_arg(args,"variants");found {
        keys,values:=tree_object(reading,text,"variants") or_return
        for name,i in keys {
            what:=fmt.tprintf("variants.%s",name)
            rule_keys,rule_values:=tree_object(reading,values[i],what) or_return
            rule:=doc_rule_row(r,row,name,{})
            if !doc_rule_read(args,r,row,rule,rule_keys,rule_values,what) {return document_failed(reading,what)}
        }
    }
    if text,found:=tree_arg(args,"rules");found {
        items:=doc_items(reading,text,"rules") or_return
        for item,at in items {
            what:=fmt.tprintf("rules[%d]",at)
            rule_keys,rule_values:=tree_object(reading,item,what) or_return
            rule_args:=args^
            rule_args.keys,rule_args.values=rule_keys,rule_values
            variant,_,variant_ok:=tree_arg_string(&rule_args,"variant")
            if !variant_ok {return false}
            states:Style_States
            if states_text,has:=tree_arg(&rule_args,"states");has {
                names:=doc_items(reading,states_text,what) or_return
                for name_item in names {
                    state_name,is_text:=doc_string(reading,name_item)
                    known:=false
                    for state in Style_State {if is_text && fmt.tprintf("%v",state)==state_name {states+={state};known=true}}
                    if !known {reading_failf(reading,"%s.states: '%s' is none of Selected, Hovered, Focused, Over, Pressed, Disabled",what,state_name);return false}
                }
            }
            rule:=doc_rule_row(r,row,variant,states)
            if !doc_rule_read(args,r,row,rule,rule_keys,rule_values,what,true) {return document_failed(reading,what)}
        }
    }
    return true
}

// The rule of a style for a variant and states, made the first time.
@(private)
doc_rule_row :: proc(r:^Doc_Buffers,style:int,variant:string,states:Style_States) -> int {
    for &v,i in r.variants {
        if int(v.style)==style && v.states==states && serial.text_field(v.variant[:])==variant {return i}
    }
    rule:=Tree_Style_Variant{style=u16(style),states=states}
    tree_text_set(rule.variant[:],variant)
    if _,err:=append(&r.variants,rule);err!=nil {return -1}
    return len(r.variants)-1
}

// The keys of a state, a variant or a rule of the style at row.
@(private)
doc_rule_read :: proc(args:^Doc_Args,r:^Doc_Buffers,style,rule:int,keys,values:[dynamic]string,what:string,combined:=false) -> bool {
    reading:=args.reading
    if rule<0 {return doc_failed(reading,READING_MEMORY)}
    own:Style_Keys
    v:=&r.variants[rule]
    variant:=serial.text_field(v.variant[:])
    states:=v.states
    for key,i in keys {
        if combined && (key=="variant" || key=="states") {continue}
        if key=="extends" {
            word,is_text:=doc_string(reading,values[i])
            found:Style_States
            ok:=false
            for s in DOC_STATES {if is_text && s.key==word {found,ok=s.states,true}}
            if !ok {reading_failf(reading,"extends: '%s' is no state; it has hover, focus, pressed, disabled, selected and over",word);return false}
            r.variants[rule].extends=found
            continue
        }
        if !doc_style_value_read(args,r,style,&r.variants[rule].patch.values,nil,&own,variant,states,key,values[i]) {return false}
    }
    v=&r.variants[rule]
    if v.extends!={} {
        found:=false
        for &other in r.variants {found||=int(other.style)==style && other.states==v.extends && other.variant==v.variant}
        if !found {reading_failf(reading,"extends: the style has no rule for that state; declare it in the same document");return false}
    }
    v.own=own
    v.patch.fields=style_keys_fields(own)
    return true
}

// One key of a look by the name a document gives it, or the object of its
// parts: those it does not name stay as the base has them. own gets what it sets.
@(private)
doc_style_value_read :: proc(args:^Doc_Args,r:^Doc_Buffers,row:int,style:^Node_Style,info:^Tree_Style_Info,own:^Style_Keys,variant:string,states:Style_States,key,value:string) -> bool {
    reading:=args.reading
    is_rule:=info==nil
    if which,found:=doc_key_find("",key);found {
        return doc_style_key_read(args,r,row,style,info,own,variant,states,which,key,value)
    }
    parts:=doc_key_names(key,false)
    if parts=="" {
        if is_rule {
            reading_failf(reading,"a state has no '%s'; it has %s and extends",key,doc_key_names("",true))
            return false
        }
        reading_failf(reading,"a style has no '%s'; it has extends, %s, hover, focus, pressed, disabled, selected, over, variants and rules",key,doc_key_names("",false))
        return false
    }
    keys,values:=tree_object(reading,value,key) or_return
    for part,i in keys {
        which,found:=doc_key_find(key,part)
        if !found {
            reading_failf(reading,"%s has no '%s'; it has %s",key,part,parts)
            return false
        }
        if !doc_style_key_read(args,r,row,style,info,own,variant,states,which,fmt.tprintf("%s.%s",key,part),values[i]) {return false}
    }
    return true
}

// One value of a look, by its key. what: where the document says it.
@(private)
doc_style_key_read :: proc(args:^Doc_Args,r:^Doc_Buffers,row:int,style:^Node_Style,info:^Tree_Style_Info,own:^Style_Keys,variant:string,states:Style_States,key:Style_Key,what,value:string) -> bool {
    if info==nil && !STYLE_KEYS[key].rule {
        reading_failf(args.reading,"a state does not set %s: it goes in the style",what)
        return false
    }
    own^+={key}
    token:=doc_key_read(args,r,key,what,value,style_value(style,info,key)) or_return
    if key==.Shadow_Color {style.shadow=style.shadow_color[3]>0}

    if token!="" && row>=0 {
        use:=Tree_Token_Use{style=u16(row),states=states,key=key}
        tree_text_set(use.variant[:],variant)
        tree_text_set(use.token[:],token)
        if _,err:=append(&r.token_uses,use);err!=nil {return doc_failed(args.reading,READING_MEMORY)}
    }
    return true
}
// One value by its key, into its bytes: of a style (r), which can give the
// name of a token of a number or of a color and says so in token, or of a
// node (r nil), which cannot. False after failing the reading.
@(private)
doc_key_read :: proc(args:^Doc_Args,r:^Doc_Buffers,key:Style_Key,what,text:string,value:[]u8) -> (token:string,ok:bool) {
    reading:=args.reading
    k:=STYLE_KEYS[key]
    p:=raw_data(value)
    trimmed:=strings.trim_space(text)
    switch k.kind {
    case .Number:
        number:f32
        number,token=doc_number_value(args,r,trimmed,what) or_return
        if key==.Auto_Fit_Min && !(number>0) {return "",doc_failed(reading,"%s must be positive",what)}
        if key==.Backdrop_Blur && !(number>=0) {return "",doc_failed(reading,"%s must be nonnegative",what)}
        (^f32)(p)^=number
    case .Color:
        color:Color
        color,token=doc_color_value(args,r,trimmed,what) or_return
        (^Color)(p)^=color
    case .Enum:
        return "",doc_enum_read(reading,trimmed,what,k.type,p)
    case .Flag:
        on,is_bool:=doc_bool(trimmed)
        if !is_bool {return "",doc_failed(reading,"%s must be true or false",what)}
        (^bool)(p)^=on
    case .Signed:
        number,valid:=strconv.parse_int(trimmed,10)
        if !valid || number<int(min(i16)) || number>int(max(i16)) {return "",doc_failed(reading,"%s must be an integer from -32768 to 32767",what)}
        (^i16)(p)^=i16(number)
    case .Count:
        most:=f32(max(u16)) if k.size==size_of(u16) else f32(max(u8))
        number,is_number:=doc_number(trimmed)
        if !is_number || number<0 || number>most || number!=f32(int(number)) {return "",doc_failed(reading,"%s must be a whole number from 0 to %g",what,most)}
        if k.size==size_of(u16) {(^u16)(p)^=u16(number)} else {(^u8)(p)^=u8(number)}
    case .Cell:
        number,valid:=strconv.parse_int(trimmed,10)
        if !valid || number<0 || number>=int(max(Grid_At)) {return "",doc_failed(reading,"%s must be a whole number from 0, the first one, to %d",what,int(max(Grid_At))-1)}
        (^Grid_At)(p)^=grid_at(number)
    case .Corners:
        corners:=(^[4]f32)(p)
        if number,is_number:=doc_number(trimmed);is_number {
            corners^={number,number,number,number}
        } else if word,is_text:=doc_string(reading,trimmed);is_text {
            number:=doc_number_token(args,r,word,what) or_return
            corners^,token={number,number,number,number},word
        } else {
            items:=doc_items(reading,trimmed,what) or_return
            if len(items)!=4 {return "",doc_failed(reading,"%s: give a number, a token or four numbers",what)}
            for item,i in items {
                number,is_number:=doc_number(item)
                if !is_number {return "",doc_failed(reading,"%s: give numbers",what)}
                corners[i]=number
            }
        }
        for v in corners^ {
            if v<0 {return "",doc_failed(reading,"%s needs nonnegative lengths",what)}
        }
    case .Sides:
        sides:=(^[4]f32)(p)
        word:=doc_padding_read(reading,trimmed,what,sides) or_return
        if word!="" {
            if r==nil {return "",doc_failed(reading,"%s: '%s': on a node give numbers; a token goes in a style",what,word)}
            number:=doc_number_token(args,r,word,what) or_return
            sides^,token=padding_all(number),word
        }
    case .Size:
        size:=(^Size)(p)
        word:=doc_size_read(args,trimmed,what,size) or_return
        if word!="" {
            if r==nil {return "",doc_failed(reading,"%s: '%s' is no size: on a node give a number, \"grow\", \"fit\" or \"50%%\"; a token goes in a style",what,word)}
            number:=doc_number_token(args,r,word,what) or_return
            size^,token=fixed(number),word
        }
    case .Font:
        word,is_text:=doc_string(reading,trimmed)
        if !is_text {return "",doc_failed(reading,"%s must be regular, medium, semibold, mono, or the path of a .font",what)}
        font:=(^u8)(p)
        if index,builtin:=uf.builtin_font(word);builtin {
            font^=index
        } else {
            named:=reading.assets
            if named.resolve==nil {return "",doc_failed(reading,"%s: no project to read '%s' from",what,word)}
            id,problem:=named.resolve(named.user,word,".font")
            if problem!="" {return "",doc_failed(reading,"%s: %s",what,problem)}
            at:=-1
            for &f,i in r.fonts {if f.font==id {at=i}}
            if at<0 {
                if FONT_TREE+len(r.fonts)>int(max(u8)) {return "",doc_failed(reading,"too many fonts")}
                if _,err:=append(&r.fonts,Tree_Font{font=id});err!=nil {return "",doc_failed(reading,READING_MEMORY)}
                at=len(r.fonts)-1
            }
            font^=u8(FONT_TREE+at)
        }
    case .Program:
        word,is_text:=doc_string(reading,trimmed)
        if !is_text || len(word)>=len(value) || strings.index_byte(word,0)>=0 {
            return "",doc_failed(reading,"%s needs a UI program name of at most %d bytes",what,len(value)-1)
        }
        tree_text_set(value,word)
    case .Numbers:
        numbers:=(^[4]f32)(p)
        items:=doc_items(reading,trimmed,what) or_return
        if len(items)>len(numbers) {return "",doc_failed(reading,"%s takes at most four numbers",what)}
        for item,i in items {
            number,is_number:=doc_number(item)
            if !is_number || !tree_finite(number) {return "",doc_failed(reading,"%s: give finite numbers",what)}
            numbers[i]=number
        }
    case .Sounds:
        sounds:=(^[Sound_Cue]base.Asset_Id)(p)
        cues,paths:=tree_object(reading,trimmed,what) or_return
        for name,i in cues {
            cue:Sound_Cue
            known:=false
            for c in Sound_Cue {if doc_enum_text(c)==name {cue,known=c,true}}
            if !known {return "",doc_failed(reading,"%s has no '%s'; it has show, hide, hover, focus, press and change",what,name)}
            path,_:=doc_string(reading,paths[i])
            named:=reading.assets
            if named.resolve==nil {return "",doc_failed(reading,"%s.%s: no project to read '%s' from",what,name,path)}
            id,problem:=named.resolve(named.user,path,".sound")
            if problem!="" {return "",doc_failed(reading,"%s.%s: %s",what,name,problem)}
            sounds[cue]=id
        }
    }
    return token,true
}

@(private)
doc_anim :: proc(args:^Doc_Args,r:^Doc_Buffers,name,text:string) -> bool {
    reading:=args.reading
    if name=="" || len(name)>=TREE_NAME_CAPACITY || len(r.anims)>=int(max(u16))-1 {return doc_failed(reading,"invalid animation name or capacity")}
    anim:Tree_Anim
    tree_text_set(anim.name[:],name)
    keys,values:=tree_object(reading,text,"animation") or_return
    seconds:=f32(0.2)
    ease:mm.Ease
    tracks,parts:string
    anim.first=u32(len(r.tracks))
    for key,i in keys {
        value:=values[i]
        switch key {
        case "kind": if !doc_enum_read(reading,value,key,Anim_Kind,&anim.kind) {return false}
        case "loop": if !doc_enum_read(reading,value,key,std_anim.Loop,&anim.loop) {return false}
        case "ease": if !doc_enum_read(reading,value,key,mm.Ease,&ease) {return false}
        case "seconds":
            number,ok:=doc_number(value)
            if !ok || number<0 {return doc_failed(reading,"seconds must be a non-negative number")}
            seconds=number
        case "tracks": tracks=value
        case "parts": parts=value
        case:
            property:Anim_Property
            known:=false
            for p in Anim_Property {if doc_enum_text(p)==key {property,known=p,true}}
            if !known {return doc_failed(reading,"an animation has no '%s'",key)}
            items:=doc_items(reading,value,key) or_return
            if len(items)!=2 {return doc_failed(reading,"%s must be [from, to]",key)}
            track:=Tree_Track{property=property,first_key=u32(len(r.keys)),key_count=2}
            for item in items {
                v:=doc_vector_read(reading,item,property) or_return
                if _,err:=append(&r.keys,std_anim.Keyframe{value=v});err!=nil {return doc_failed(reading,READING_MEMORY)}
            }
            if _,err:=append(&r.tracks,track);err!=nil {return doc_failed(reading,READING_MEMORY)}
        }
    }
    if anim.kind==.Clip {
        if parts!="" {return doc_failed(reading,"a Clip takes tracks, not parts")}
        if tracks!="" {
            if int(anim.first)!=len(r.tracks) {return doc_failed(reading,"give tracks or shorthand properties")}
            if !tree_tracks_read(reading,args.schema,tracks,&r.tracks,&r.keys) {return false}
        } else {
            if int(anim.first)==len(r.tracks) {return doc_failed(reading,"tracks is required for a new Clip")}
            for track in r.tracks[anim.first:] {
                k:=&r.keys[track.first_key+1]
                k.time,k.ease=seconds,ease
            }
        }
        anim.count=u32(len(r.tracks))-anim.first
    } else {
        if parts=="" || tracks!="" || int(anim.first)!=len(r.tracks) {return doc_failed(reading,"a Sequence or Parallel takes parts")}
        items:=doc_items(reading,parts,"parts","names") or_return
        anim.first=u32(len(r.parts))
        for item in items {
            part,read:=doc_string(reading,item)
            played:Anim
            for &a,i in r.anims {if read && serial.text_field(a.name[:])==part {played=Anim(i+1);break}}
            if played==0 {return doc_failed(reading,"parts: '%s' is not an animation made before '%s'",part,name)}
            if _,err:=append(&r.parts,played);err!=nil {return doc_failed(reading,READING_MEMORY)}
        }
        anim.count=u32(len(items))
    }
    if _,err:=append(&r.anims,anim);err!=nil {return doc_failed(reading,READING_MEMORY)}
    return true
}

doc_vector_read :: proc(reading:^Reading,text:string,property:Anim_Property) -> (v:[4]f32,ok:bool) {
    trimmed:=strings.trim_space(text)
    if number,is_number:=doc_number(trimmed);is_number {
        v={number,0,0,0}
        if property==.Scale {v[1]=number}
        return v,true
    }
    items:=doc_items(reading,trimmed,"the value") or_return
    for item,i in items {
        if i>=4 {break}
        n,parsed:=doc_number(item)
        if !parsed {reading_fail(reading,"give numbers");return v,false}
        v[i]=n
    }
    return v,true
}

// Reads the nodes of an array in pre-order, each after the node that holds it.
@(private)
doc_nodes_read :: proc(args:^Doc_Args,r:^Doc_Buffers,text:string,parent:int,path:string) -> bool {
    reading:=args.reading
    items:=doc_items(reading,text,path,"nodes") or_return
    for item,at in items {
        place:=fmt.tprintf("%s[%d]",path,at)
        node_args:=args^
        ok:bool
        node_args.keys,node_args.values,ok=tree_object(reading,item,place)
        if !ok {return false}
        name,_,named:=tree_arg_string(&node_args,"name")
        if !named {return document_failed(reading,place)}
        if len(name)>=TREE_NAME_CAPACITY || strings.index_byte(name,0)>=0 {return doc_failed(reading,"%s: invalid node name",place)}
        if _,has_widget:=tree_arg(&node_args,"widget");has_widget {reading_failf(reading,"%s.widget: name the file in use and the widget by the name of its file in kind",place);return false}
        kind_text,has_kind,kind_ok:=tree_arg_string(&node_args,"kind")
        if !kind_ok {return document_failed(reading,place)}
        if !has_kind {reading_failf(reading,"%s: kind is required: a Node_Kind or the name of a widget the document uses",place);return false}
        kind:Node_Kind
        widget:base.Asset_Id
        known:bool
        for k in Node_Kind {if k!=.Component && fmt.tprintf("%v",k)==kind_text {kind,known=k,true}}
        if !known {
            widget=doc_use_find(args,kind_text)
            if widget=={} {
                reading_failf(reading,"%s: kind '%s' is no Node_Kind and no widget of a file this one uses; use names a file, and its name without folder or extension is the kind",place,kind_text)
                return false
            }
            kind=.Component
        }

        row:=len(r.nodes)
        if name!="" {
            if first,exists:=args.names[name];exists {
                return doc_failed(reading,"%s.name: '%s' is declared twice, first at %s; names are unique in a file: rename one of them (as '%s_2')",place,name,first,name)
            }
            if _,err:=map_insert(&args.names,name,place);err!=nil {return doc_failed(reading,READING_MEMORY)}
        }
        if parent>=0 {
            kind:=r.nodes[parent].kind
            if kind!=.Component && !node_kind_holds(kind) {return doc_failed(reading,"%s: parent: a %v holds no nodes",place,kind)}
            if kind==.List && at>0 {return doc_failed(reading,"%s: parent: a List holds one node, the one it builds per element; put a Box there to hold more",place)}
        }
        n:=node_default(kind)
        n.parent=i32(parent)
        tree_text_set(n.name[:],name)
        if kind==.Component {
            for &lib,i in args.libs {if lib.id==widget {n.component=u16(i+1);break}}
        }
        if _,err:=append(&r.nodes,n);err!=nil {return doc_failed(reading,READING_MEMORY)}
        if !doc_node(&node_args,r,row) {return document_failed(reading,place)}
        if children,found:=tree_arg(&node_args,"children");found {
            if !doc_nodes_read(args,r,children,row,fmt.tprintf("%s.children",place)) {return false}
        }
        if kind==.Split_Pane && !uf.child_count_valid(r.nodes[:],row) {
            return doc_failed(reading,"%s: Split_Pane requires two children",place)
        }
    }
    return true
}

// The Node_Field a flat key of an instance sets.
doc_instance_field :: proc(key:string) -> (field:Node_Field,ok:bool) {
    switch key {
    case "text":  return .Text,true
    case "style","look":   return .Style,true
    case "image":          return .Image,true
    case "events":         return .Animations,true
    case "float":          return .Float,true
    case "layer":          return .Layer,true
    case "clip":           return .Clip,true
    case "block":          return .Block,true
    case "selected","disabled": return .Visibility,true
    case "variant":        return .Variant,true
    case "signal","set","index","count","segments","value","back","limit","delay","range","particle","draw": return .Values,true
    case "action","hold":  return .Action,true
    case "nav","order","flags": return .Focus,true
    case "tag","accepts","ghost","drop_mode": return .Drag,true
    case "bind_value","bind_visible","bind_selected","bind_disabled","bind_items","bind_key",
         "bind_image","bind_tint","bind_variant","bind_action","bind_watch","bind_target","bind_position",
         "bind_col","bind_row","bind_col_span","bind_row_span","data":
        return .Bindings,true
    }
    if _,is_layout:=doc_layout_key(key);is_layout {return .Layout,true}
    return .Text,false
}

// The key of a layout a name is: width and the others, of a node or a style.
doc_layout_key :: proc(name:string) -> (which:Style_Key,ok:bool) {
    which=doc_key_find("",name) or_return
    return which,which in LAYOUT_KEYS
}

@(private)
doc_node :: proc(args:^Doc_Args,r:^Doc_Buffers,row:int) -> bool {
    reading:=args.reading
    n:=&r.nodes[row]
    if !doc_node_keys_read(args,r,n,row) {return false}
    _,has_style:=tree_arg(args,"style")
    if look,found:=tree_arg(args,"look");found {
        if has_style {return doc_failed(reading,"look: a node has a style or a look; a look that changes a style names it in extends")}
        info:=Tree_Style_Info{family=style_family(n.kind)}
        style:=doc_style(r,info)
        if style<0 {reading_broke(reading,"the .ui holds no more styles");return false}
        look_args:=args^
        ok:bool
        look_args.keys,look_args.values,ok=tree_object(reading,look,"look")
        if !ok {return false}
        if !doc_style_read(&look_args,r,style,false) {return document_failed(reading,"look")}
        if (n.kind==.Image || n.kind==.View || n.kind==.Particles) && r.style_infos[style].extends[0]==0 && .Fill not_in r.style_infos[style].sets {
            r.styles[style].fill=WHITE
        }
        r.nodes[row].style=u16(style)
    } else if !has_style && n.kind!=.Component {
        style:=doc_default_style(r,n.kind)
        if style<0 {return doc_failed(reading,"the .ui holds no more styles")}
        n.style=u16(style)
    }
    return true
}

// What a node declares, written into n: its text, style name, image, events
// and flat fields; a use of a widget also its parameters.
@(private)
doc_node_keys_read :: proc(args:^Doc_Args,r:^Doc_Buffers,n:^Tree_Node,row:int) -> bool {
    reading:=args.reading
    lib:^Doc_Lib
    if n.component!=0 {lib=&args.libs[n.component-1]}
    params:=lib.linked.params if lib!=nil else nil
    use_name:=lib.name if lib!=nil else ""
    reserved:=DOCUMENT_NODE_KEYS
    is_instance:=n.kind==.Component
    slot:=false
    grid_text:[2]string
    for key,i in args.keys {
        if key=="segments" {
            if n.kind!=.Progress && n.kind!=.Component {return doc_failed(reading,"segments needs a Progress")}
            if _,ok:=doc_key_read(args,nil,.Segments,key,args.values[i],mem.ptr_to_bytes(&n.segments));!ok {return false}
            n.segments=max(n.segments,1) // an explicit zero overrides a segmented style
            if is_instance {n.component_fields+={.Values}}
            continue
        }
        if key=="min_pane" {
            value,ok:=doc_number(args.values[i])
            if n.kind!=.Split_Pane || !ok || value<0 {return doc_failed(reading,"min_pane needs a Split_Pane and a nonnegative size")}
            n.range.x=value
            continue
        }
        if key=="responsive" {
            n.responsive=doc_responsive(args,r,args.values[i]) or_return
            continue
        }
        if key=="tracks" || key=="row_tracks" {grid_text[int(key=="row_tracks")]=args.values[i];continue}
        if key=="slot" {
            on,is_bool:=doc_bool(args.values[i])
            if !is_bool {return doc_failed(reading,"slot must be true or false")}
            slot=on
            continue
        }
        if slice.contains(reserved[:],key) {continue}
        is_param:=false
        for &p in params {
            if serial.text_field(p.name[:])==key {is_param=true;break}
        }
        if is_param {continue}
        if which,is_layout:=doc_layout_key(key);is_layout {
            n.layout_own+={which}
            if _,read:=doc_key_read(args,nil,which,key,args.values[i],layout_key_value(&n.layout,which));!read {return false}
            if is_instance {n.component_fields+={.Layout}}
            continue
        }
        if is_instance {
            field,known:=doc_instance_field(key)
            if !known {
                names:=make([dynamic]string,context.temp_allocator)
                for &p in params {append(&names,serial.text_field(p.name[:]))}
                return doc_failed(reading,"%s has no parameter '%s'; it has %s, and the keys of a node",use_name,key,strings.join(names[:],", ",context.temp_allocator))
            }
            n.component_fields+={field}
        }
        if key=="locals" || key=="set_first" || key=="set_count" {return doc_failed(reading,"internal node field '%s'",key)}
        switch key {
        case "marker":
            return doc_failed(reading,"use individual WorldMarker properties")
        case "world_offset","clamp_to_screen","margin","show_distance","max_distance","fade_distance":
            if n.kind!=.WorldMarker {return doc_failed(reading,"%s needs a WorldMarker",key)}
            if key=="world_offset" && !strings.has_prefix(args.values[i],"[") {
                return doc_failed(reading,"world_offset needs [x,y,z] in meters")
            }
            doc_field(reading,args.schema,&n.marker,key,args.values[i],"WorldMarker") or_return
            continue
        case "signal":
            if !is_instance && n.kind!=.Button {return doc_failed(reading,"signal needs a Button")}
            keys,values:=tree_object(reading,args.values[i],key) or_return
            for field,j in keys {
                switch field {
                case "action": n.signal.enabled=true
                case "index": n.signal.indexed=true
                case "component":
                case: return doc_failed(reading,"unknown signal field '%s'",field)
                }
                doc_field(reading,args.schema,&n.signal,field,values[j],"signal") or_return
            }
            if !n.signal.enabled {return doc_failed(reading,"signal needs an action")}
            continue
        }
        if key=="set" {
            if n.kind!=.Component && n.kind!=.Button {return doc_failed(reading,"set needs a Button")}
            n.set_first=u32(len(r.sets))
            doc_assignments(reading,args.values[i],&r.sets,false) or_return
            n.set_count=u32(len(r.sets))-n.set_first
            continue
        }
        if key=="value" {
            if n.kind!=.Component && n.kind!=.Radio {return doc_failed(reading,"value needs a Radio")}
            raw:=args.values[i]
            if word,ok:=doc_string(reading,raw);ok {
                if word=="" || strings.index_byte(word,0)>=0 {return doc_failed(reading,"empty Radio value")}
                raw=word
            } else if _,ok:=doc_bool(raw);!ok {
                if _,number:=strconv.parse_f64(raw);!number {return doc_failed(reading,"expected a scalar value")}
            }
            n.value=tree_string_add(&r.text,raw)
            continue
        }
        if slot:=node_string_slot(n,key);slot!=nil {
            value,read:=doc_string(reading,args.values[i])
            if !read || strings.index_byte(value,0)>=0 {return doc_failed(reading,"%s must be a string",key)}
            if (key=="bind_target" || key=="bind_position") && value=="" {
                return doc_failed(reading,"%s needs a nonempty path",key)
            }
            slot^=tree_string_add(&r.text,value)
            continue
        }
        if key=="nav" {
            items:=doc_items(reading,args.values[i],key) or_return
            if len(items)>4 {return doc_failed(reading,"%s takes up to four entries",key)}
            for item,at in items {
                value,read:=doc_string(reading,item)
                if !read {return doc_failed(reading,"nav takes names")}
                n.nav[at]=tree_string_add(&r.text,value)
            }
            continue
        }
        if key=="layout" || key=="layout_own" || key=="component_fields" {return doc_failed(reading,"the node has no field '%s'; use individual node properties",key)}
        if !doc_field(reading,args.schema,n,key,args.values[i],"the node") {return false}
        if .Localized in n.flags {return doc_failed(reading,"flags: a node is Localized by its key; give key and leave Localized out")}
    }
    for opt in ([?]struct{key:string,flag:Node_Flag}{
        {"multiline",.Multiline},{"read_only",.Read_Only},{"selectable",.Selectable},
    }) {
        if raw,found:=tree_arg(args,opt.key);found {
            on,ok:=doc_bool(raw)
            if !ok {return doc_failed(reading,"%s must be true or false",opt.key)}
            if opt.flag==.Selectable {
                if n.kind!=.Text && n.kind!=.Rich_Text {return doc_failed(reading,"selectable needs Text or Rich_Text")}
            } else if n.kind!=.Field {return doc_failed(reading,"%s needs Field",opt.key)}
            if on {n.flags+={opt.flag}} else {n.flags-={opt.flag}}
        }
    }
    has_columns:=.Columns in n.layout_own
    doc_grid(reading,&n.layout,&n.layout_own,grid_text) or_return
    if is_instance && grid_text!={} {n.component_fields+={.Layout}}
    for text,axis in grid_text {
        if text=="" {continue}
        key:="tracks" if axis==0 else "row_tracks"
        sizes:=doc_items(reading,text,key) or_return
        if len(sizes)==0 || len(sizes)>int(max(u16)) || len(r.grid_tracks)>=int(max(u16)) {
            return doc_failed(reading,"%s needs 1 to 65535 sizes and a free track row",key)
        }
        if axis==0 {
            if has_columns && int(n.layout.columns)!=len(sizes) {return doc_failed(reading,"columns must match tracks")}
            n.layout.columns=u16(len(sizes))
        }
        grid:=Grid_Tracks{u32(len(r.grid_sizes)),u32(len(sizes))}
        for item in sizes {
            size:Size
            size=doc_track(args,item,key) or_return
            if _,err:=append(&r.grid_sizes,size);err!=nil {return doc_failed(reading,READING_MEMORY)}
        }
        if _,err:=append(&r.grid_tracks,grid);err!=nil {return doc_failed(reading,READING_MEMORY)}
        if axis==1 {n.layout.row_tracks=u16(len(r.grid_tracks))} else {n.layout.tracks=u16(len(r.grid_tracks))}
    }
    text,has_text:=tree_arg_string(args,"text") or_return
    key,localized:=tree_arg_string(args,"key") or_return
    if localized {
        if key=="" || len(key)>=TREE_NAME_CAPACITY {return doc_failed(reading,"a localized node needs a key shorter than %d bytes",TREE_NAME_CAPACITY)}
        text=key
        n.flags+={.Localized}
    }
    n.text=tree_string_add(&r.text,text)
    if is_instance && (localized || has_text) {n.component_fields+={.Text}}
    if _,bound:=tree_arg(args,"bind_action");bound {
        if _,fixed:=tree_arg(args,"action");fixed || n.bind_action.length==0 {
            return doc_failed(reading,"give action or a nonempty bind_action")
        }
    } else if n.kind==.Prompt && n.action.length==0 {
        return doc_failed(reading,"Prompt needs a nonempty action or bind_action")
    }
    if style,found,ok:=tree_arg_string(args,"style");!ok {return false} else if found {
        if style=="" {
            n.style=0
        } else {
            at:=doc_style_row(args,r,style)
            if at<0 {return doc_failed(reading,"style: '%s' is no style of this file or of a file it uses; styles declares one, and use takes a file",style)}
            n.style=u16(at)
        }
        if is_instance {n.component_fields+={.Style}}
    }
    if _,has_look:=tree_arg(args,"look");has_look && is_instance {n.component_fields+={.Style}}
    if vector,found:=tree_arg(args,"vector");found {
        if _,texture:=tree_arg(args,"image");texture || n.kind!=.Image && n.kind!=.WorldMarker || n.bind_image.length!=0 {
            return doc_failed(reading,"vector needs an Image or WorldMarker without image or bind_image")
        }
        if len(r.images)>=int(max(u16)) {return doc_failed(reading,"the .ui holds no more images")}
        entry:Tree_Image
        doc_path_read(args,r,&entry,vector) or_return
        if _,err:=append(&r.images,entry);err!=nil {return doc_failed(reading,READING_MEMORY)}
        n.image=u16(len(r.images))
    }
    if image,found:=tree_arg(args,"image");found {
        if strings.trim_space(image)=="null" {
            n.image=0
        } else {
            if len(r.images)>=int(max(u16)) {return doc_failed(reading,"the .ui holds no more images")}
            entry:Tree_Image
            if !doc_image_read(args,&entry,image) {return false}
            if _,err:=append(&r.images,entry);err!=nil {return doc_failed(reading,READING_MEMORY)}
            n.image=u16(len(r.images))
        }
        if is_instance {n.component_fields+={.Image}}
    }
    if events,found:=tree_arg(args,"events");found {
        if !doc_node_events_read(args,r,n,events) {return false}
        if is_instance {n.component_fields+={.Animations}}
    }
    if slot {n.flags+={.Slot}}
    return lib==nil || doc_inputs_read(args,r,row,lib)
}

// An image: its texture by path and the fields of Tree_Image.
@(private)
doc_image_read :: proc(args:^Doc_Args,image:^Tree_Image,text:string) -> bool {
    keys,values:=tree_object(args.reading,text,"image") or_return
    for key,i in keys {
        if key=="texture" {
            path,is_text:=doc_string(args.reading,values[i])
            if named:=args.reading.assets;is_text && named.resolve!=nil {
                id,problem:=named.resolve(named.user,path,".tex")
                if problem!="" {return doc_failed(args.reading,"image.texture: %s",problem)}
                image.texture=id
                continue
            }
            if is_text {
                if id,is_id:=serial.text_parse_asset_id(path);is_id {image.texture=id;continue}
                return doc_failed(args.reading,"image.texture: no project to read '%s' from",path)
            }
        }
        if key=="vector" {return doc_failed(args.reading,"vector belongs on the Image node")}
        if !doc_field(args.reading,args.schema,image,key,values[i],"image") {return false}
    }
    return true
}

// What plays on the triggers of a node, by the names of the animations.
@(private)
doc_node_events_read :: proc(args:^Doc_Args,r:^Doc_Buffers,n:^Tree_Node,events:string) -> bool {
    reading:=args.reading
    keys,values:=tree_object(reading,events,"events") or_return
    if len(r.anim_sets)>=int(max(u16)) {return doc_failed(reading,"the .ui holds no more sets of events")}
    if _,err:=append(&r.anim_sets,Anim_Set{});err!=nil {return doc_failed(reading,READING_MEMORY)}
    n.anims=u16(len(r.anim_sets))
    set:=&r.anim_sets[n.anims-1]
    names:=DOCUMENT_EVENTS
    #assert(size_of(Anim_Set)==len(DOCUMENT_EVENTS)*size_of(Anim))
    slots:=(^[len(DOCUMENT_EVENTS)]Anim)(set)
    for key,i in keys {
        name,read:=doc_string(reading,values[i])
        if !read {return doc_failed(reading,"events.%s must be the name of an animation",key)}
        played:Anim
        if name!="" {
            for &a,row in r.anims {if serial.text_field(a.name[:])==name {played=Anim(row+1);break}}
            if played==0 {return doc_failed(reading,"events.%s: the .ui has no animation named '%s'; animations declares it",key,name)}
        }
        slot:=-1
        for event,j in names {if event==key {slot=j}}
        if slot<0 {
            return doc_failed(reading,"unknown trigger '%s'. Supported events are %s.",
                              key,strings.join(names[:],", ",context.temp_allocator))
        }
        slots[slot]=played
    }
    return true
}

// Resolve named inputs to the instance or a grouped override of an expanded child.
@(private)
doc_inputs_read :: proc(args:^Doc_Args,r:^Doc_Buffers,row:int,lib:^Doc_Lib) -> bool {
    reading:=args.reading
    expanded:[]Tree_Node
    pool:[dynamic]u8
    start:=len(r.overrides)
    for &p in lib.linked.params {
        key:=serial.text_field(p.name[:])
        value_text,given:=tree_arg(args,key)
        if !given {continue}
        value,is_text:=doc_string(reading,value_text)
        if !is_text {return doc_failed(reading,"%s must be a string",key)}
        node:=serial.text_field(p.node[:])
        group:=doc_param_group(p.field)
        target:=&r.nodes[row]
        if node=="" {
            target.component_fields+={group}
        } else {
            if expanded==nil {
                resolved:bool
                expanded,pool,resolved=tree_expand(lib.linked,reading.allocator)
                if !resolved {return doc_failed(reading,"could not expand widget '%s'",lib.name)}
            }
            o:^Tree_Override
            for &entry in r.overrides[start:] {if entry.node==p.node {o=&entry;break}}
            if o==nil {
                if _,err:=append(&r.overrides,Tree_Override{instance=u32(row),node=p.node});err!=nil {return doc_failed(reading,READING_MEMORY)}
                o=&r.overrides[len(r.overrides)-1]
            }
            target=&o.values
            if group not_in o.fields {
                found:=false
                for &inner in expanded {
                    if inner.name!=p.node {continue}
                    // Binding overrides are sparse. Inherited paths keep their widget scope.
                    if group==.Bindings {found=true;break}
                    // Keep the other inputs in this group, relocating their pooled strings.
                    defaults:Tree_Node
                    tree_node_patch(&defaults,{group},&inner)
                    for ref in tree_string_refs(&defaults) {ref^=tree_string_add(&r.text,tree_string(pool[:],ref^))}
                    tree_node_patch(target,{group},&defaults)
                    found=true
                    break
                }
                if !found {return doc_failed(reading,"%s goes to node '%s', which its widget does not have",key,node)}
                o.fields+={group}
            }
        }
        #partial switch p.field {
        case .Style:
            style:=doc_style_row(args,r,value)
            if style<0 {return doc_failed(reading,"%s: '%s' is no style of this file or of a file it uses",key,value)}
            target.style=u16(style)
        case .Text: target.text=tree_string_add(&r.text,value)
        case: doc_param_slot(target,p.field)^=tree_string_add(&r.text,value)
        }
    }
    return true
}

@(private)
doc_param_collision :: proc(r:^Doc_Buffers,key:string) -> bool {
    n:=doc_node_named(r,key)
    _,ok:=doc_param_default(n)
    return ok && n!=&r.nodes[0]
}

// The parameters the widget of this file takes, as the document declares
// them; what the keys of a node name goes by another: each says where it
// goes, a field of a node or, past a use, a parameter of its widget.
@(private)
doc_params_read :: proc(args:^Doc_Args,r:^Doc_Buffers,text:string) -> bool {
    reading:=args.reading
    keys,values:=tree_object(reading,text,"params") or_return
    fields:=DOC_PARAM_FIELDS
    for param,i in keys {
        place:=fmt.tprintf("params.%s",param)
        if len(param)>=TREE_NAME_CAPACITY || param=="" {return doc_failed(reading,"%s: give a name shorter than %d bytes",place,TREE_NAME_CAPACITY)}
        target,is_text:=doc_string(reading,values[i])
        if !is_text {return doc_failed(reading,"%s must say where it goes: node.field, node.parameter of a use, or field for its root",place)}
        node,last:=target,""
        if dot:=strings.last_index_byte(target,'.');dot>=0 {node,last=target[:dot],target[dot+1:]} else {node,last="",target}
        field:Tree_Param_Field
        is_field:=false
        for f in Tree_Param_Field {if fields[f]==last {field,is_field=f,true}}
        if is_field && target==last && doc_param_collision(r,last) {
            child_field,_:=doc_param_default(doc_node_named(r,last))
            return doc_failed(reading,"%s: ambiguous '%s'. Use .%s for the root or %s.%s for the child",place,last,last,last,fields[child_field])
        }
        if !is_field && target==last {
            field,is_field=doc_param_default(doc_node_named(r,last))
            if is_field {node=last}
        }
        p:Tree_Param
        tree_text_set(p.name[:],param)
        if node!="" {
            n:=doc_node_named(r,node)
            if n==nil {
                names:=make([dynamic]string,context.temp_allocator)
                for &each in r.nodes {if name:=serial.text_field(each.name[:]);name!="" {append(&names,name)}}
                return doc_failed(reading,"%s: this file has no node '%s'; it has %s. To reach inside a use give its parameter: node.parameter",place,node,strings.join(names[:],", ",context.temp_allocator))
            }
            tree_text_set(p.node[:],node)
            if !is_field {
                inner:=doc_lib_of(args.libs,r.components[n.component-1].widget) if n.kind==.Component && int(n.component)>0 && int(n.component)<=len(r.components) else nil
                found:=false
                names:=make([dynamic]string,context.temp_allocator)
                if inner!=nil {for &q in inner.linked.params {append(&names,serial.text_field(q.name[:]));found||=serial.text_field(q.name[:])==last}}
                if !found {return doc_failed(reading,"%s: '%s' is no field a parameter can give and no parameter of '%s' (it has %s)",place,last,node,strings.join(names[:],", ",context.temp_allocator))}
                tree_text_set(p.param[:],last)
                is_field=true
            }
        }
        if !is_field {
            names:=make([dynamic]string,context.temp_allocator)
            for f in Tree_Param_Field {append(&names,fields[f])}
            return doc_failed(reading,"%s: '%s' is no field a parameter can give: %s",place,last,strings.join(names[:],", ",context.temp_allocator))
        }
        p.field=field
        reserved:=DOCUMENT_NODE_KEYS
        _,is_node:=doc_instance_field(param)
        if slice.contains(reserved[:],param) || is_node {return doc_failed(reading,"%s: A node has a key of that name; give the parameter another",place)}
        if _,err:=append(&r.params,p);err!=nil {return doc_failed(reading,READING_MEMORY)}
    }
    return true
}

// A file that declares parameters or a slot is a widget: one root, and the
// slot the last node of it.
@(private)
doc_widget_shape :: proc(reading:^Reading,r:^Doc_Buffers) -> bool {
    slot:=-1
    for &n,i in r.nodes {if .Slot in n.flags {slot=i;break}}
    if len(r.params)==0 && slot<0 {return true}
    roots:=0
    for &n in r.nodes {roots+=int(n.parent<0)}
    if roots!=1 {return doc_failed(reading,"nodes: a file with params or a slot is a widget: it has one root and has %d",roots)}
    if slot>=0 {
        for &n in r.nodes[slot+1:] {if int(n.parent)<slot {return doc_failed(reading,"nodes: a node after the slot; the slot is the last of its file")}}
        for &n,i in r.nodes {if i!=slot && .Slot in n.flags {return doc_failed(reading,"nodes: two nodes are slots; a widget has one")}}
    }
    return true
}

// Scalar string keys in the source document. Text and value use their own syntax.
node_string_slot :: proc(n:^Tree_Node,key:string) -> ^Tree_String {
    switch key {
    case "ghost": return &n.ghost
    case "draw": return &n.draw
    }
    names:=DOC_PARAM_FIELDS
    for field in Tree_Param_Field {if names[field]==key {return doc_param_slot(n,field)}}
    return nil
}

@(private)
doc_path_read :: proc(args:^Doc_Args,r:^Doc_Buffers,image:^Tree_Image,text:string) -> bool {
    reading:=args.reading
    keys,values:=tree_object(reading,text,"vector") or_return
    v:=&image.vector
    v.view={24,24}
    has_fill:=false
    for key,i in keys {
        value:=values[i]
        switch key {
        case "path":
            s,ok:=doc_string(reading,value)
            if !ok || s=="" {return doc_failed(reading,"vector.path needs a path string")}
            v.path=tree_string_add(&r.text,s)
        case "view":
            items:=doc_items(reading,value,key) or_return
            if len(items)!=2 && len(items)!=4 {return doc_failed(reading,"vector.view needs [w,h] or [x,y,w,h]")}
            for item,j in items {
                n,ok:=doc_number(item)
                if !ok {return doc_failed(reading,"vector.view needs numbers")}
                if j<len(items)-2 {v.origin[j]=n} else {v.view[j+2-len(items)]=n}
            }
        case "stroke","fill":
            if key=="fill" {has_fill=true}
            doc_field(reading,args.schema,v,key,value,"vector") or_return
        case: return doc_failed(reading,"unknown vector property '%s'",key)
        }
    }
    if !has_fill {v.fill=v.stroke==0}
    if v.path.length==0 || !uf.vector_valid(v^,len(r.text)) {return doc_failed(reading,"invalid vector path, view, fill or stroke")}
    return true
}
