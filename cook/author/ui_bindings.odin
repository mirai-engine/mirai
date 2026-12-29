package author

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:strconv"
import "core:strings"
import "mirai:asset"
import "mirai:host/uitree"
import "mirai:core"
import inp "mirai:engine/input"
import "mirai:cook/records"
import "mirai:host"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:ui"
import "core:slice"

// The bindings of the nodes: a path of the data of the game (ui.tree_bind)
// for what a node shows or does, chosen with the icon next to the property it
// takes the place of. The lists walk the types of the world of the editor;
// whether the game has a path is what ui.tree_instance_init says: the
// resolver the game runs. After every build the .ui of the project are
// checked against the types of the game, and ui.check says what failed.

// What a binding takes: the kinds of fields its list offers.
BIND_KIND_TAKES :: [ui.Bind_Kind]string{
    .Shown  = "a number, a bool, an enum or a text",
    .Numeric = "an integer or float (use a Selector for an enum)",
    .Ratio = "a floating-point ratio",
    .Toggle = "a bool",
    .Buffer = "a writable text buffer of at least two bytes",
    .Number = "a number, a bool or an enum",
    .Asset  = "an Asset_Id",
    .Vector = "a vector of 2 to 4 f32 or a byte color",
    .Color  = "a color of 3 or 4 f32 or u8",
    .Name   = "an enum or a text",
    .Position = "a [3]f32 world position",
    .Entity = "an Entity",
    .Items  = "an array or slice",
    .Key    = "a whole number, an enum, an Entity or a text",
    .Options = "an array of texts or of enums",
    .Data   = "a struct or an Entity",
    .Any    = "a field of any type: the procedure that draws the node reads its bytes",
}

// Where a list of paths stands: the sources (the components of the entity
// and the storages), the fields of a struct, the components of an entity, or
// the element value of a scalar/array List.
Path_Scope_Kind :: enum u8 {Sources,Struct,Entity,Value,Provider}

PATH_SCOPE_NAMES :: [Path_Scope_Kind]string{.Sources="Sources",.Struct="Struct",.Entity="Entity",.Value="Value",.Provider="Provider"}

Path_Scope :: struct {
    kind:Path_Scope_Kind,
    info:^runtime.Type_Info, // Struct
    namespace:string, // Provider
}

Path_Entry :: struct {
    name:string,
    info:^runtime.Type_Info,
    storage,readonly:bool,
    next:Path_Scope, // where it leads, when it is navigable
    navigable:bool,
    fits:bool,       // the binding takes it
    game:bool,       // a source the game of the project declares
}

// Project declarations can come from another binary. Only inspect the shape needed by UI.
@(private)
binding_type :: proc(info:^runtime.Type_Info) -> (t:serial.Type,elem:^runtime.Type_Info) {
    t.size=u32(info.size)
    if info.id==core.Text {t.kind=.String;return}
    if info.id==base.Asset_Id {t.kind=.Asset;return}
    if info.id==base.Entity {t.kind=.Entity;return}
    #partial switch v in runtime.type_info_base(info).variant {
    case ^runtime.Type_Info_Boolean: t.kind=.Bool
    case ^runtime.Type_Info_Integer: t.kind=.Int if v.signed else .Uint
    case ^runtime.Type_Info_Float: t.kind=.Float
    case ^runtime.Type_Info_Enum: t.kind=.Enum
    case ^runtime.Type_Info_Struct: t.kind=.Struct
    case ^runtime.Type_Info_Array: t.kind,t.count,elem=.Array,u32(v.count),v.elem
    case ^runtime.Type_Info_Enumerated_Array:
        t.kind=.Array
        if !v.is_sparse {t.count,elem=u32(v.count),v.elem}
    case ^runtime.Type_Info_String: t.kind=.String
    case ^runtime.Type_Info_Slice: t.kind,elem=.Slice,v.elem
    case ^runtime.Type_Info_Dynamic_Array: t.kind,elem=.Slice,v.elem
    case: t.kind=.Json
    }
    return
}

type_fits :: proc(t:^runtime.Type_Info,kind:ui.Bind_Kind) -> bool {
    if t==nil {return false}
    field,next:=binding_type(t)
    elem,letter:serial.Type
    if next!=nil {elem,next=binding_type(next)}
    if next!=nil && kind==.Options {letter,_=binding_type(next)}
    return ui.binding_accepts(kind,field,elem,letter)
}

// Where a field leads: a struct to its fields, an entity to its components.
type_next :: proc(info:^core.World_Info,t:^runtime.Type_Info) -> (next:Path_Scope,navigable:bool) {
    if t==nil || t.id==base.Asset_Id {return}
    if index:=core.record_of_ref(info,t.id);index>=0 {return {kind=.Struct,info=info.records[index].info},true}
    if t.id==base.Entity {return {kind=.Entity},true}
    if _,is_struct:=runtime.type_info_base(t).variant.(^runtime.Type_Info_Struct);is_struct {return {kind=.Struct,info=t},true}
    return
}

// The fields of a struct, those of its using fields among them.
struct_fields :: proc(info:^core.World_Info,t:^runtime.Type_Info,list:^[dynamic]Path_Entry,kind:ui.Bind_Kind,parent_readonly:=false) {
    v,ok:=runtime.type_info_base(t).variant.(^runtime.Type_Info_Struct)
    if !ok {return}
    for i in 0..<int(v.field_count) {
        // A HUD can bind live values that never go into a saved scene.
        tagged,_:=serial.field_tag(v.tags[i])
        if .Hidden in tagged.flags {continue}
        readonly:=parent_readonly || .Read_Only in tagged.flags
        if .Using in v.field_flags[i] {struct_fields(info,v.types[i],list,kind,readonly);continue}
        next,navigable:=type_next(info,v.types[i])
        append(list,Path_Entry{name=v.names[i],readonly=readonly,info=v.types[i],next=next,navigable=navigable,fits=type_fits(v.types[i],kind)})
    }
}

// Preserve table order for the picker. A hash matched by multiple rows is ambiguous.
@(private)
Bind_Names :: struct {
    ordered:[]string,
    unique:map[u64]bool,
}

@(private)
Bind_Rows :: struct {
    assets:Assets,
    files:[]records.Table_File,
    by_type:map[typeid]Bind_Names,
    problem:string,
}

@(private)
bind_rows :: proc(r:^Bind_Rows,info:^core.World_Info,ref:typeid) -> Bind_Names {
    index:=core.record_of_ref(info,ref)
    if index<0 || r.assets.registry==nil || r.assets.types==nil {return {}}
    if r.by_type==nil {
        r.files=records.tables_scan(r.assets.registry,r.assets.types)
        r.by_type=make(map[typeid]Bind_Names,context.temp_allocator)
    }
    if rows,ok:=r.by_type[ref];ok {return rows}
    ordered:=make([dynamic]string,context.temp_allocator)
    unique:=make(map[u64]bool,context.temp_allocator)
    for file in r.files {
        if file.type!=info.records[index].name {continue}
        _,names,ok:=records.rows_read(r.assets.registry,r.assets.types,file.id)
        if !ok {continue}
        for &row in names {
            name:=base.text_get(row[:])
            key:=base.name_hash(name)
            unique[key]=key not_in unique
            append(&ordered,name)
        }
    }
    rows:=Bind_Names{ordered[:],unique}
    r.by_type[ref]=rows
    return rows
}

// What a list of paths offers in scope: the game's components first.
path_entries :: proc(info:^core.World_Info,scope:Path_Scope,kind:ui.Bind_Kind,assets:Assets={}) -> []Path_Entry {
    list:=make([dynamic]Path_Entry,context.temp_allocator)
    switch scope.kind {
    case .Sources,.Entity:
        if info==nil {break}
        if scope.kind==.Sources {
            for root in host.ui_bind_roots(info) {
                append(&list,Path_Entry{name=fmt.tprintf("@%s",root),readonly=true,
                    next={kind=.Provider,namespace=root},navigable=true})
            }
        }
        // A storage is the game's when its library declares a component of the game.
        game_library :: proc(info:^core.World_Info,library:string) -> bool {
            for &t in info.tables {if t.game && t.library==library {return true}}
            return false
        }
        for game in ([2]bool{true,false}) {
            for &t in info.tables {
                if t.place!=.World || t.game!=game {continue}
                append(&list,Path_Entry{name=t.name,info=t.info,next={kind=.Struct,info=t.info},navigable=true,fits=kind==.Data,game=game})
            }
            if scope.kind!=.Sources {continue}
            for &s in info.storages {
                if s.place!=.World || s.by_world || game_library(info,s.library)!=game {continue}
                append(&list,Path_Entry{name=s.name,info=s.info,storage=true,next={kind=.Struct,info=s.info},navigable=true,fits=kind==.Data,game=game})
            }
        }
    case .Provider:
        if info==nil {break}
        catalog:=Bind_Rows{assets=assets}
        offer :: proc(info:^core.World_Info,scope:Path_Scope,kind:ui.Bind_Kind,list:^[dynamic]Path_Entry,name:string) {
            binding,ok:=host.ui_bind_resolve(info,fmt.tprintf("@%s.%s",scope.namespace,name))
            if !ok {return}
            leaf:=host.ui_bind_type(binding)
            append(list,Path_Entry{name=name,info=leaf,readonly=true,fits=type_fits(leaf,kind)})
        }
        for &s in info.storages {
            p,ok:=host.ui_bind_provider(&s)
            if !ok || p.namespace!=scope.namespace || p.paths==nil {continue}
            for entry in p.paths(info) {
                if entry.record==nil {offer(info,scope,kind,&list,entry.path);continue}
                rows:=bind_rows(&catalog,info,entry.record)
                for name in rows.ordered {
                    if !rows.unique[base.name_hash(name)] {continue}
                    leaf:=fmt.tprintf("'%s'",name) if strings.index_any(name," -")>=0 else name
                    offer(info,scope,kind,&list,path_join(entry.path,leaf))
                }
            }
        }
    case .Struct:
        struct_fields(info,scope.info,&list,kind)
    case .Value:
    }
    return list[:]
}

// Where a path stops being one of the game: the scope it was walked to and
// the name that scope lacks, or, with leaf, the one the path goes on past
// though it leads nowhere.
Path_Stop :: struct {
    scope:Path_Scope,
    name:string,
    leaf:^runtime.Type_Info,
}

// The type a path names from scope, and where the paths after it go. The
// paths of a widget that start with @ start at data. A path the game does not
// have leaves in stop where it ends.
path_walk :: proc(info:^core.World_Info,scope:Path_Scope,path:string,data:Path_Scope={},stop:^Path_Stop=nil,direct:^bool=nil) -> (next:Path_Scope,leaf:^runtime.Type_Info,ok:bool) {
    s:=scope
    rest:=path
    if strings.has_prefix(path,"@") && scope.kind==.Sources {
        roots:=host.ui_bind_roots(info)
        if ui.tree_semantic_path(rest,roots) {
            binding:=host.ui_bind_resolve(info,path) or_return
            if direct!=nil {direct^=false}
            leaf=host.ui_bind_type(binding)
            return {kind=.Value,info=leaf},leaf,true
        }
    }
    if strings.has_prefix(rest,"@") {
        if data.kind==.Sources {return}
        s,rest=data,strings.trim_prefix(rest[1:],".")
        if rest=="" {return s,s.info,true}
    }
    if rest=="." {
        if s.kind==.Sources {return}
        return s,s.info,true
    }
    for rest!="" {
        name:=rest
        if dot:=strings.index_byte(rest,'.');dot>=0 {name,rest=rest[:dot],rest[dot+1:]} else {rest=""}
        if s.kind==.Value {
            array,is_array:=runtime.type_info_base(s.info).variant.(^runtime.Type_Info_Array)
            element,parsed:=strconv.parse_uint(name,10)
            if !is_array || !parsed || element>=uint(array.count) {
                if stop!=nil {stop^={scope=s,name=name,leaf=s.info}}
                return s,nil,false
            }
            leaf=array.elem
            if next_scope,navigable:=type_next(info,leaf);navigable {s=next_scope} else {s={kind=.Value,info=leaf}}
            continue
        }
        found:=false
        for &e in path_entries(info,s,.Data) {
            if e.name!=name {continue}
            if s.kind==.Entity && e.storage {break}
            if direct!=nil {
                if s.kind==.Sources {direct^=true}
                if e.readonly {direct^=false}
            }
            leaf,found=e.info,true
            // A number after an array names its element.
            for rest!="" && leaf.id!=base.Asset_Id {
                array,is_array:=runtime.type_info_base(leaf).variant.(^runtime.Type_Info_Array)
                if !is_array {break}
                segment,after:=rest,""
                if dot:=strings.index_byte(rest,'.');dot>=0 {segment,after=rest[:dot],rest[dot+1:]}
                element,parsed:=strconv.parse_uint(segment,10)
                if !parsed {break}
                if element>=uint(array.count) {
                    if stop!=nil {stop^={scope=s,name=segment,leaf=leaf}}
                    return s,nil,false
                }
                name,leaf,rest=segment,array.elem,after
            }
            if direct!=nil && core.record_of_ref(info,leaf.id)>=0 {direct^=false}
            next_scope,navigable:=type_next(info,leaf)
            if rest!="" && !navigable {
                if stop!=nil {stop^={scope=s,name=name,leaf=leaf}}
                return s,nil,false
            }
            s=next_scope
            break
        }
        if !found {
            if stop!=nil {stop^={scope=s,name=name}}
            return
        }
    }
    return s,leaf,true
}

// Where the paths of a node of a list start: the elements of each List around it.
node_scope :: proc(info:^core.World_Info,nodes:[]ui.Tree_Node,text:[]u8,row:int,data:Path_Scope={},direct:^bool=nil) -> (scope:Path_Scope,ok:bool) {
    lists:[ui.TREE_DEPTH]int
    count:=0
    for parent:=int(nodes[row].parent) if row>=0 && row<len(nodes) else -1;parent>=0;parent=int(nodes[parent].parent) {
        if nodes[parent].kind==.List && count<len(lists) {lists[count]=parent;count+=1}
    }
    scope={kind=.Sources}
    #reverse for list in lists[:count] {
        items:=ui.tree_string(text,nodes[list].bind_items)
        if items=="" {return {},false}
        writable:=false
        _,leaf:=path_walk(info,scope,items,data,direct=&writable) or_return
        if direct!=nil {
            shape,_:=binding_type(leaf)
            direct^=count==1 && writable && (shape.kind==.Array || shape.kind==.Slice)
        }
        // A component named alone, outside lists, is its table: each row that struct.
        if scope.kind==.Sources && info!=nil && strings.index_byte(items,'.')<0 {
            table:=false
            for &t in info.tables {table||=t.place==.World && t.name==items}
            if table {if direct!=nil {direct^=count==1};scope={kind=.Struct,info=leaf};continue}
        }
        elem:^runtime.Type_Info
        #partial switch v in runtime.type_info_base(leaf).variant {
        case ^runtime.Type_Info_Array:            elem=v.elem
        case ^runtime.Type_Info_Enumerated_Array: if !v.is_sparse {elem=v.elem}
        case ^runtime.Type_Info_Slice:            elem=v.elem
        case ^runtime.Type_Info_Dynamic_Array:    elem=v.elem
        }
        if elem==nil || elem.size==0 {return {},false}
        if next_scope,navigable:=type_next(info,elem);navigable {
            if direct!=nil && core.record_of_ref(info,elem.id)>=0 {direct^=false}
            scope=next_scope
        } else {
            scope={kind=.Value,info=elem}
        }
    }
    return scope,true
}

PATH_WHY_NAMES :: 24 // names a reason lists of what the game has

// Why the game does not take path from scope for a binding of kind: the name
// it lacks with those it has there, or the type it has that the binding
// does not take.
path_why :: proc(info:^core.World_Info,scope:Path_Scope,path:string,kind:ui.Bind_Kind) -> string {
    takes:=BIND_KIND_TAKES
    stop:Path_Stop
    _,leaf,walked:=path_walk(info,scope,path,{},&stop)
    if walked {
        if leaf==nil || type_fits(leaf,kind) {return fmt.tprintf("the game cannot show it there: this binding takes %s",takes[kind])}
        return fmt.tprintf("it is a %v, and this binding takes %s",leaf,takes[kind])
    }
    if ui.tree_semantic_path(path,host.ui_bind_roots(info)) {return "check the @provider path, its name and the enabled plugins"}
    if stop.name=="" {return "the game does not have it"}
    if stop.leaf!=nil {
        if array,is_array:=runtime.type_info_base(stop.leaf).variant.(^runtime.Type_Info_Array);is_array {
            if _,number:=strconv.parse_uint(stop.name,10);number {return fmt.tprintf("the array has %d elements: %s is past the last, %d",array.count,stop.name,array.count-1)}
        }
        return fmt.tprintf("'%s' is a %v, which has no fields for the path to go on to",stop.name,stop.leaf)
    }
    names:=make([dynamic]string,context.temp_allocator)
    entries:=path_entries(info,stop.scope,.Data)
    game:=false
    for &e in entries {game||=e.game}
    more:=0
    for &e in entries {
        if game && !e.game || stop.scope.kind==.Entity && e.storage {continue}
        if len(names)<PATH_WHY_NAMES {append(&names,e.name)} else {more+=1}
    }
    has:=strings.join(names[:],", ",context.temp_allocator) if len(names)>0 else "none"
    if more>0 {has=fmt.tprintf("%s and %d more",has,more)}
    switch stop.scope.kind {
    case .Sources: return fmt.tprintf("the game has no component or storage '%s'; %s %s",stop.name,"it declares" if game else "there are",has)
    case .Entity:  return fmt.tprintf("the game has no component '%s' for an Entity to lead to; %s %s",stop.name,"it declares" if game else "there are",has)
    case .Value:   return fmt.tprintf("the list element is a %v; bind '.' to read the element itself",stop.scope.info)
    case .Provider: return "check the provider name and its available paths"
    case .Struct:
    }
    return fmt.tprintf("%v has no field '%s'; it has %s",stop.scope.info,stop.name,has)
}

// ---------------------------------------------------------------- the resolver of the game

// The sources of the world of the editor for ui.tree_instance_init: by
// name, in a schema of their own, made again when the world is another.
Bind_Types :: struct {
    schema:serial.Schema,
    ready:bool,
    info:^core.World_Info,
    sources:[dynamic]Bind_Type,
    rows:^Bind_Rows,
}
Bind_Type :: struct {name:u64,index:serial.Type_Index,storage:bool,info:^runtime.Type_Info}

bind_types_free :: proc(b:^Bind_Types) {
    if b.ready {serial.schema_destroy(&b.schema)}
    delete(b.sources)
    b^={}
}

bind_types_host :: proc(b:^Bind_Types,info:^core.World_Info,allocator:runtime.Allocator) -> ui.Bind_Host {
    if !b.ready || b.info!=info {
        if b.ready {serial.schema_destroy(&b.schema)}
        serial.schema_init(&b.schema,allocator)
        b.schema.unsized=true
        if b.sources.allocator.procedure==nil {b.sources=make([dynamic]Bind_Type,allocator)}
        clear(&b.sources)
        b.ready,b.info=true,info
    }
    // A List that names a component binds the rows of its table, as in the game: none here.
    rows :: proc(user:rawptr,name:u64) -> (data:rawptr,count,stride:int,stamp:u64) {return}
    record_type :: proc(user:rawptr,ref:typeid) -> ^runtime.Type_Info {
        info:=(^Bind_Types)(user).info
        index:=core.record_of_ref(info,ref)
        return info.records[index].info if index>=0 else nil
    }
    localize :: proc(user:rawptr,key:string) -> (string,u64) {return key,0}
    add :: proc(b:^Bind_Types,name:u64,info:^runtime.Type_Info,storage:bool) -> (index:serial.Type_Index,ok:bool) {
        index=serial.schema_add_type_info(&b.schema,info) or_return
        _,err:=append(&b.sources,Bind_Type{name,index,storage,info})
        return index,err==nil
    }
    semantic :: proc(user:rawptr,path:string) -> (type:serial.Type_Index,ok:bool) {
        b:=(^Bind_Types)(user)
        binding:=host.ui_bind_resolve(b.info,path) or_return
        if binding.record!=nil && b.rows!=nil {
            rows:=bind_rows(b.rows,b.info,binding.record)
            if !rows.unique[binding.name] {
                b.rows.problem=fmt.tprintf("'%s' needs a unique existing record row",path)
                return
            }
        }
        name:=base.name_hash(path)
        for known in b.sources {if known.name==name {return known.index,true}}
        return add(b,name,host.ui_bind_type(binding),false)
    }
    return {user=b,schema=&b.schema,rows=rows,record_type=record_type,text_type=core.Text,localize=localize,semantic=semantic,source=proc(user:rawptr,name:u64) -> (type:serial.Type_Index,storage,ok:bool) {
        b:=(^Bind_Types)(user)
        for known in b.sources {if known.name==name {return known.index,known.storage,true}}
        if b.info==nil {return}
        found:^runtime.Type_Info
        for &t in b.info.tables {if t.place==.World && base.name_hash(t.name)==name {found=t.info;break}}
        if found==nil {
            for &s in b.info.storages {
                if s.place==.World && !s.by_world && base.name_hash(s.name)==name {found,storage=s.info,true;break}
            }
        }
        if found==nil {return}
        type,ok=add(b,name,found,storage)
        return
    }}
}

BIND_PROBLEMS :: 16 // problems a check of one .ui reports at most

// What fails: a path the game does not have, a name in braces of a text, a
// widget it uses, records that do not load, or a name of a style, a token, a
// component or a parameter that resolves to nothing.
Bind_Fault :: enum u8 {Path,Template,Widget,Load,Name}

// What the paths of a .ui fail at, against the types of the world: a node
// of its records whose binding the game does not have, or why it does not load.
Bind_Problem :: struct {
    asset:base.Asset_Id,
    row:int,              // of its nodes; -1: a node of a widget it uses, or the tree as a whole
    use:int,              // of its nodes: the use of the widget the node is inside; -1: none
    node:int,             // of the tree as it loads; -1: it does not load
    name:[ui.TREE_NAME_CAPACITY*2]u8, // of that node; inside a widget, instance/node
    binding:ui.Binding,
    reason:[240]u8,
    takes:ui.Bind_Kind,      // Path: what that binding takes at that node
    fault:Bind_Fault,
    path:[ui.TREE_PATH_CAPACITY]u8, // Path: what it binds; Widget, Load and Name: why
}

@(private)
Checked_Interface :: struct {
    linked:ui.Tree_Data,
    tree:ui.Widget_Tree,
    instance:ui.Tree_Instance,
    ready:bool,
}

@(private)
checked_interface_destroy :: proc(c:^Checked_Interface) {
    if c.ready {ui.tree_instance_destroy(&c.instance)}
    if c.tree.allocator.procedure!=nil {ui.tree_destroy(&c.tree)}
}

// Checks the records of a .ui, linked with the widgets they use (imports, as
// host.ui_tree_imports gives them): what fails goes to out, each binding the
// game does not have once. Returns how many.
bind_check :: proc(types:^Bind_Types,allocator:runtime.Allocator,a:Assets,info:^core.World_Info,
                   data:ui.Tree_Data,imports:[]ui.Tree_Data,imported:bool,out:[]Bind_Problem,
                   id:base.Asset_Id={},warnings:io.Writer={},check_actions:=false) -> (count:int) {
    checked:Checked_Interface
    defer checked_interface_destroy(&checked)
    return interface_prepare(&checked,types,allocator,a,info,data,imports,imported,out,id,
                             warnings,check_actions,nil)
}

@(private)
interface_prepare :: proc(c:^Checked_Interface,types:^Bind_Types,allocator:runtime.Allocator,
                          a:Assets,info:^core.World_Info,data:ui.Tree_Data,imports:[]ui.Tree_Data,
                          imported:bool,out:[]Bind_Problem,id:base.Asset_Id,warnings:io.Writer,
                          check_actions:bool,texts:^base.Texts) -> (count:int) {
    if len(out)==0 {return}
    fail :: proc(out:[]Bind_Problem,fault:Bind_Fault,why:string) -> int {
        out[0]={row=-1,use=-1,node=-1,fault=fault}
        ui.tree_text_set(out[0].path[:],why)
        return 1
    }
    if !imported {return fail(out,.Widget,"a widget it uses does not load")}
    data:=data
    data.provider_roots=host.ui_bind_roots(info)
    linked,linked_ok:=ui.tree_link(data,imports)
    if !linked_ok {return fail(out,.Widget,"a widget it uses has no single root")}
    c.linked=linked
    tree:=&c.tree
    textures:=make([]u32,len(linked.images),context.temp_allocator)
    fonts:=make([]u8,len(linked.fonts),context.temp_allocator)
    if !ui.tree_load(tree,linked,{textures=textures,fonts=fonts},context.temp_allocator) {return fail(out,.Load,load_why(a,data,imports))}
    if warnings.procedure!=nil {tree_warnings(warnings,doc_path(a,id),data.style_infos,linked,tree)}
    if check_actions && info!=nil {count=action_names_check(info,linked,tree,out)}
    host_of:=bind_types_host(types,info,allocator)
    local:=Bind_Rows{assets=a}
    previous:=types.rows
    catalog:=previous if previous!=nil else &local
    if a.registry!=nil && a.types!=nil {types.rows=catalog}
    defer types.rows=previous
    // A use can supply data even when its widget declares no named parameters.
    widget:=len(data.params)>0
    for &n in data.nodes {widget||=.Slot in n.flags}
    if id!={} && a.registry!=nil {
        for at in asset.registry_dependents(a.registry,id) {
            if a.registry.files[at].kind==asset.KIND_UI {widget=true;break}
        }
    }
    for {
        catalog.problem=""
        if ui.tree_instance_init(&c.instance,tree,&host_of,texts,"",context.temp_allocator) {
            c.ready=true
            return
        }
        failure:=c.instance.failure
        if failure.capacity || failure.node<0 || failure.node>=tree.node_count {return}
        node:=&tree.nodes[failure.node]
        // Only a widget use knows its relative data.
        if catalog.problem=="" && bind_late(tree,node,failure,widget,data.provider_roots) {
            clear_failed_binding(tree,node,failure)
            continue
        }
        problem:=Bind_Problem{reason=failure.reason,row=-1,use=-1,node=failure.node,binding=failure.binding,takes=ui.bind_kind(failure.binding,node.kind),fault=.Template if failure.template else .Path}
        if failure.simple_path {problem.reason={}}
        if catalog.problem!="" {ui.tree_text_set(problem.reason[:],catalog.problem)}
        if failure.template {ui.tree_text_set(problem.path[:],ui.tree_text(tree,node,texts,""))}
        else {ui.tree_text_set(problem.path[:],ui.tree_binding(tree,node,failure.binding))}
        // The row of the records it comes from, as the preview counts them.
        at:=0
        for n,row in linked.nodes {
            nodes:=tree_node_count(linked,n,0)
            if failure.node<at+nodes {
                if n.kind!=.Component {problem.row=row} else {problem.use=row}
                bind_problem_name(&problem,linked,row,node.name)
                break
            }
            at+=nodes
        }
        if count==len(out) {return}
        out[count]=problem
        count+=1
        clear_failed_binding(tree,node,failure)
    }
}

// Leave what failed out of the next check, including controls that rely on its list scope.
@(private)
clear_failed_binding :: proc(tree:^ui.Widget_Tree,node:^ui.Node,failure:ui.Bind_Failure) {
    switch {
    case failure.template: node.text_length=0
    case failure.binding==.Items && node.kind==.List:
        for &inner in tree.nodes[failure.node:][:int(node.subtree)+1] {
            inner.binds={};inner.text_length=0;inner.drop_mode=.None;inner.set_count=0
        }
    case:
        node.binds[failure.binding]={}
        if failure.binding==.Watch || failure.binding==.Value {node.anims=0}
        if failure.binding==.Value {node.set_count=0;node.drop_mode=.None}
    }
}

// A provider path has a type even before the widget is used.
bind_late :: proc(tree:^ui.Widget_Tree,node:^ui.Node,failure:ui.Bind_Failure,widget:bool,roots:[]string) -> bool {
    text:=ui.tree_binding(tree,node,failure.binding)
    if failure.template {text=string(tree.strings[node.text_offset:][:node.text_length])}
    for c,i in text {
        if c!='@' || ui.tree_semantic_path(text[i:],roots) {continue}
        if widget || ui.tree_path_root(text[i:])=="" {return true}
    }
    return false
}

// Names a problem after the node it failed at: the row of its records, or
// instance/node for one inside a widget.
bind_problem_name :: proc(problem:^Bind_Problem,linked:ui.Tree_Data,row:int,node:u64) {
    outer:=&linked.nodes[row]
    name:=serial.text_field(outer.name[:])
    if outer.kind==.Component {
        for &inner in data_template(linked,int(outer.component)) {
            if inner_name:=serial.text_field(inner.name[:]);inner_name!="" && base.name_hash(fmt.tprintf("%s/%s",name,inner_name))==node {name=fmt.tprintf("%s/%s",name,inner_name);break}
        }
    }
    ui.tree_text_set(problem.name[:],name)
}

// Why records of a .ui do not load, for a person: a validation failure from
// ui.tree_validate, an override that names a node its widget does not have, or
// records that contradict themselves.
load_why :: proc(a:Assets,data:ui.Tree_Data,imports:[]ui.Tree_Data) -> string {
    if problem,valid:=ui.tree_validate(data.nodes,data.text);!valid {return ui.tree_problem_text(data.nodes,data.text,problem)}
    linked,ok:=ui.tree_link(data,imports)
    if !ok {return "a widget it uses has no single root"}
    if expanded,pool,expanded_ok:=ui.tree_expand(linked,context.temp_allocator);expanded_ok {
        if problem,valid:=ui.tree_validate(expanded,pool[:]);!valid {return ui.tree_problem_text(expanded,pool[:],problem)}
    }
    for &o in data.overrides {
        name:=serial.text_field(o.node[:])
        if int(o.instance)>=len(data.nodes) || data.nodes[o.instance].kind!=.Component {return fmt.tprintf("the override of '%s' is of a node that is not an instance",name)}
        instance:=&data.nodes[o.instance]
        found:=false
        for &n in data_template(linked,int(instance.component)) {found|=serial.text_field(n.name[:])==name}
        if found {continue}
        c:=int(instance.component)-1
        widget:=data.components[c].widget if c>=0 && c<len(data.components) else {}
        return fmt.tprintf("%s sets '%s', which %s does not have",serial.text_field(instance.name[:]),name,file_name_of(a,widget,"missing") if a.registry!=nil else "its widget")
    }
    return "its records contradict themselves"
}

// What a problem says, for a person or an agent.
bind_problem_text :: proc(a:Assets,problem:^Bind_Problem) -> string {
    file:=file_name_of(a,problem.asset,"missing")
    switch problem.fault {
    case .Widget,.Load: return fmt.tprintf("%s does not load: %s",file,serial.text_field(problem.path[:]))
    case .Name:         return fmt.tprintf("%s: %s",file,serial.text_field(problem.path[:]))
    case .Template:
        if problem.reason[0]!=0 {return fmt.tprintf("%s: node '%s': %s",file,serial.text_field(problem.name[:]),serial.text_field(problem.reason[:]))}
        if problem.path[0]!=0 {return fmt.tprintf("%s: node '%s': cannot resolve text '%s'",file,serial.text_field(problem.name[:]),serial.text_field(problem.path[:]))}
        return fmt.tprintf("%s: node '%s' has a text expression the game cannot resolve",file,serial.text_field(problem.name[:]))
    case .Path:
    }
    if problem.reason[0]!=0 {return fmt.tprintf("%s: node '%s': %s",file,serial.text_field(problem.name[:]),serial.text_field(problem.reason[:]))}
    takes:=BIND_KIND_TAKES
    return fmt.tprintf("%s: node '%s' cannot bind '%s' for %v; expected %s",file,serial.text_field(problem.name[:]),serial.text_field(problem.path[:]),problem.binding,takes[problem.takes])
}

@(private)
tree_warnings :: proc(out:io.Writer,file:string,styles:[]ui.Tree_Style_Info,linked:ui.Tree_Data,tree:^ui.Widget_Tree) {
    contrast :: proc(out:io.Writer,file,kind,name:string,unpaired:ui.Style_States) {
        for state in ui.DOC_STATES {
            if state.states&unpaired!={} {
                fmt.wprintfln(out,"%s: %s '%s': warning: %s overrides selected fill but keeps selected color. Set color in %s to preserve contrast.",file,kind,name,state.key,state.key)
            }
        }
    }
    seen,err:=make([]bool,len(styles),context.temp_allocator)
    if err!=nil {fmt.wprintfln(out,"%s: could not check styles (out of memory)",file);return}
    at:=0
    for n,row in linked.nodes {
        end:=at+tree_node_count(linked,n,0)
        for ;at<end && at<tree.node_count;at+=1 {
            node:=&tree.nodes[at]
            shadow,unpaired:=ui.tree_style_warnings(tree,node.style,node.variant,node.kind==.Text)
            if int(node.style)<len(seen) {seen[node.style]=true}
            lost:=ui.tree_cell_ignored(tree,at)
            if !shadow && unpaired=={} && !lost {continue}
            problem:Bind_Problem
            bind_problem_name(&problem,linked,row,node.name)
            name:=serial.text_field(problem.name[:])
            if lost {
                fmt.wprintfln(out,"%s: node '%s': warning: col, row and their spans need a parent with direction grid.",file,name)
            }
            if shadow {
                fmt.wprintfln(out,"%s: node '%s': warning: shadow draws a box behind transparent Text. Use text_shadow for glyphs.",file,name)
            }
            contrast(out,file,"node",name,unpaired)
        }
    }
    // A shared theme can declare styles without any nodes of its own.
    for &info,i in styles {
        if seen[i] || info.from!=0 || info.name[0]==0 {continue}
        _,unpaired:=ui.tree_style_warnings(tree,u16(i),0,false)
        contrast(out,file,"style",serial.text_field(info.name[:]),unpaired)
    }
}

// Checks one .ui of the project: its problems go to problems.
bind_check_file :: proc(problems:^[dynamic]Bind_Problem,types:^Bind_Types,allocator:runtime.Allocator,a:Assets,info:^core.World_Info,id:base.Asset_Id,warnings:io.Writer={}) {
    checked:Checked_Interface
    defer checked_interface_destroy(&checked)
    interface_prepare_file(&checked,problems,types,allocator,a,info,id,warnings,nil)
}

@(private)
interface_prepare_file :: proc(c:^Checked_Interface,problems:^[dynamic]Bind_Problem,
                               types:^Bind_Types,allocator:runtime.Allocator,a:Assets,
                               info:^core.World_Info,id:base.Asset_Id,warnings:io.Writer,
                               texts:^base.Texts) {
    found:[BIND_PROBLEMS]Bind_Problem
    count:int
    data,imports,why:=uitree.read_checked(a.registry,a.types,id,host.ui_bind_roots(info))
    if why=="" {
        count=draw_names_check(info,&data,found[:])
        count+=interface_prepare(c,types,allocator,a,info,data,imports,true,found[count:],id,
                                 warnings,true,texts)
    } else {
        found[0]={row=-1,use=-1,node=-1,fault=.Load}
        ui.tree_text_set(found[0].path[:],why)
        count=1
    }
    for &problem in found[:count] {
        problem.asset=id
        append(problems,problem)
    }
}

bind_check_all :: proc(problems:^[dynamic]Bind_Problem,types:^Bind_Types,allocator:runtime.Allocator,a:Assets,info:^core.World_Info,warnings:io.Writer={}) {
    clear(problems)
    catalog:=Bind_Rows{assets=a}
    if a.registry!=nil && a.types!=nil {types.rows=&catalog}
    defer types.rows=nil
    for &file in a.registry.files {
        if file.kind!=asset.KIND_UI || file.id=={} {continue}
        bind_check_file(problems,types,allocator,a,info,file.id,warnings)
    }
}

// Action_Bar takes the actions of the expanded Buttons, including widget overrides.
@(private)
action_names_check :: proc(info:^core.World_Info,linked:ui.Tree_Data,tree:^ui.Widget_Tree,
                           out:[]Bind_Problem) -> (count:int) {
    actions:=core.names_of(info,inp.Action)
    at:=0
    for n,row in linked.nodes {
        end:=at+tree_node_count(linked,n,0)
        for ;at<end && at<tree.node_count;at+=1 {
            node:=&tree.nodes[at]
            names:[ui.RICH_SPANS+1]string=---
            total:=0
            if node.action!=0 {
                names[0]=ui.tree_action_name(tree,node)
                total=1
            }
            if node.kind==.Rich_Text && .Localized not_in node.flags {
                text:=string(tree.strings[node.text_offset:][:node.text_length])
                total+=ui.rich_prompt_names(text,names[total:])
            }
            for name in names[:total] {
                if count>=len(out) {return}
                known:=false
                for a in actions {
                    if a.name==name && a.value>=0 && a.value<inp.ACTION_CAPACITY {known=true;break}
                }
                if known {continue}
                problem:=&out[count]
                problem^={row=row,use=-1,node=at,fault=.Name}
                if n.kind==.Component {problem.row,problem.use=-1,row}
                bind_problem_name(problem,linked,row,node.name)
                ui.tree_text_set(problem.path[:],fmt.tprintf(
                    "unknown input action '%s' on %v '%s' (node %d). Check @(actions).",
                    name,node.kind,serial.text_field(problem.name[:]),at))
                count+=1
            }
        }
    }
    return
}

// The Draw nodes of the records of a .ui whose procedure the game does not
// declare: without it the node shows nothing. How many went to out.
draw_names_check :: proc(info:^core.World_Info,r:^ui.Tree_Data,out:[]Bind_Problem) -> (count:int) {
    if info==nil {return}
    for &n in r.nodes {
        if n.kind!=.Draw && n.kind!=.Custom || count>=len(out) {continue}
        name:=ui.tree_string(r.text,n.draw)
        known:=false
        for d in info.draws {known||=d.name==name && d.build==(n.kind==.Custom)}
        if known {continue}
        out[count]={row=-1,use=-1,node=-1,fault=.Name}
        node:=serial.text_field(n.name[:])
        attr:="ui" if n.kind==.Custom else "draw"
        if name=="" {
            ui.tree_text_set(out[count].path[:],fmt.tprintf("%v '%s' has no draw: name the @(%s) procedure",n.kind,node,attr))
        } else {
            ui.tree_text_set(out[count].path[:],fmt.tprintf("%v '%s' names '%s': write @(%s=\"%s\") on a procedure of game/ and build",n.kind,node,name,attr,name))
        }
        count+=1
    }
    return
}

// Where the @ paths of the .ui id start, as widget_scope says.
widget_scope_of :: proc(a:Assets,info:^core.World_Info,id:base.Asset_Id) -> Path_Scope {
    if a.registry==nil {return {}}
    for at in asset.registry_dependents(a.registry,id) {
        file:=&a.registry.files[at]
        if file.kind!=asset.KIND_UI || file.id=={} || file.id==id {continue}
        data,_,ok:=uitree.read(a.registry,a.types,file.id)
        if !ok {continue}
        for &template,component in data.components {
            if template.widget!=id {continue}
            for &n,row in data.nodes {
                path:=ui.tree_string(data.text,n.data)
                if n.kind!=.Component || int(n.component)!=component+1 || path=="" || strings.has_prefix(path,"@") {continue}
                scope,ok:=node_scope(info,data.nodes[:],data.text[:],row)
                if !ok {continue}
                if next,_,walked:=path_walk(info,scope,path);walked && next.kind!=.Sources {return next}
            }
        }
    }
    return {}
}

path_join :: proc(prefix,name:string) -> string {
    if prefix=="" {return name}
    if prefix=="@" {return fmt.tprintf("@%s",name)}
    return fmt.tprintf("%s.%s",prefix,name)
}

// The names in braces of a text, once each, in order: "{coins}", "{time:mm:ss}".
text_field_names :: proc(text:string) -> []string {
    names:=make([dynamic]string,context.temp_allocator)
    for i:=0;i<len(text);i+=1 {
        if text[i]!='{' {continue}
        if i+1<len(text) && text[i+1]=='{' {i+=1;continue}
        end:=i+1
        for end<len(text) && text[end]!='}' && text[end]!=':' {end+=1}
        name:=strings.trim_space(text[i+1:end])
        if name!="" && !slice.contains(names[:],name) {append(&names,name)}
        for end<len(text) && text[end]!='}' {end+=1}
        i=end
    }
    return names[:]
}
