package editor

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:os"
import "core:reflect"
import "core:strings"
import "mirai:core"
import "mirai:editor/api"
import "mirai:editor/history"
import "mirai:editor/kit"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:ui"

// Panels describe what to edit. Details chooses how to edit it. A button resolves
// every target before writing, and Restore remembers each target's first value.
PANEL_EXTENSION :: ".mirai"
PANEL_CAPACITY :: 32
PANEL_ROWS :: 32
PANEL_BUTTONS :: 12
PANEL_SETS :: 12   // of a button
PANEL_ID_BYTES :: 48
PANEL_TITLE_BYTES :: 48
PANEL_NAME_BYTES :: 64
PANEL_FIELD_BYTES :: 96
PANEL_MATCH_BYTES :: 128
PANEL_VALUE_BYTES :: 160

@(private) PANELS_SCOPE :: ui.Id(0x70616e6c)

Panel_Row_Kind :: enum u8 {Heading,Component,Setting}

// A field of a component or a setting, and whose.
Panel_Target :: struct {
    kind:Panel_Row_Kind,
    target:[PANEL_NAME_BYTES]u8,  // the component or the setting
    field:[PANEL_FIELD_BYTES]u8,  // a field of it, a nested one by its path with dots
    entity:base.Entity_Id,        // zero picks the first unless match is set
    match:[PANEL_MATCH_BYTES]u8,  // where predicates by path, {} for all
}

Panel_Row :: struct {
    using place:Panel_Target,
    label:[PANEL_TITLE_BYTES]u8,  // a Heading: its text; otherwise the label of the field, or empty for its name
}

// A field a button sets, and the JSON of its value.
Panel_Set :: struct {
    using place:Panel_Target,
    value:[PANEL_VALUE_BYTES]u8,
}

Panel_Button :: struct {
    name:[PANEL_TITLE_BYTES]u8,
    sets:[PANEL_SETS]Panel_Set,
    set_count:int,
}

Project_Panel :: struct {
    id:[PANEL_ID_BYTES]u8,        // the name of its file, without the extension
    title:[PANEL_TITLE_BYTES]u8,
    buttons:[PANEL_BUTTONS]Panel_Button,
    button_count:int,
    rows:[PANEL_ROWS]Panel_Row,
    row_count:int,
    open:bool,
    attributes:bool,              // the Attributes section is unfolded
    scroll:[2]f32,
}

@(storage)
Project_Panels :: struct {
    list:[dynamic]Project_Panel, // by id
    root:u64,                    // the hash of the project folder they were read from, plus one
    kept:[dynamic]Panel_Kept,    // originals in order of first edit
    kept_bytes:[dynamic]u8,
    tweaks:[dynamic]Panel_Tweak,
    generation:int,              // kept offsets and tables belong to one library generation
    revision:u64,                // menu and panel definitions
    watched:[PANEL_ROWS+PANEL_BUTTONS*PANEL_SETS]Panel_Setting_Range,
    watch_count:int,
}

@(private)
Panel_Setting_Range :: struct {
    storage,offset,size:int,
}

// A field a panel changed, and what it was: of a component of an entity, or
// of a setting (table nil).
Panel_Kept :: struct {
    panel:u64, // the hash of its id
    table:^core.Table_Info,
    world:rawptr,
    entity_id:base.Entity_Id,
    storage:int,
    offset,size:int,
    at:int,    // in kept_bytes
}

project_panels_free :: proc(panels:^Project_Panels) {
    delete(panels.list)
    delete(panels.kept)
    delete(panels.kept_bytes)
    delete(panels.tweaks)
    panels^={}
}

@(private)
panel_folder :: proc(s:^Session) -> string {return project.folder_path(s.project_root,.Panels,context.temp_allocator)}

@(private)
panel_file :: proc(s:^Session,id:string) -> string {
    return project.path(panel_folder(s),fmt.tprintf("%s%s",id,PANEL_EXTENSION),allocator=context.temp_allocator)
}

@(private)
panel_find :: proc(panels:^Project_Panels,id:string) -> int {
    for &p,i in panels.list {
        if base.text_get(p.id[:])==id {return i}
    }
    return -1
}

// Reads the panels of the project folder once per folder: a file that does
// not read is left out and said in the console.
@(private)
panels_sync :: proc(s:^Session,panels:^Project_Panels) {
    root:=base.name_hash(s.project_root)+1
    if panels.root==root && panels.generation==s.library_generation {return}
    View :: struct {id:[PANEL_ID_BYTES]u8,open:bool,scroll:[2]f32}
    views:[PANEL_CAPACITY]View
    count:=0
    if panels.root==root {
        for &p in panels.list {
            views[count]={p.id,p.open,p.scroll}
            count+=1
        }
    }
    panels.generation=s.library_generation
    panels.revision+=1
    panels.watch_count=0
    clear(&panels.tweaks)
    panels.root=root
    clear(&panels.list)
    clear(&panels.kept)
    clear(&panels.kept_bytes)
    if s.project_root=="" {return}
    entries,error:=os.read_all_directory_by_path(panel_folder(s),context.temp_allocator)
    if error!=nil {return}
    for entry in entries {
        if entry.type!=.Regular || base.name_hidden(entry.name) || !strings.has_suffix(entry.name,PANEL_EXTENSION) {continue}
        id:=strings.trim_suffix(entry.name,PANEL_EXTENSION)
        if message:=panel_id_check(id);message!="" {
            log.warnf("%s: %s",entry.fullpath,message)
            continue
        }
        if len(panels.list)>=PANEL_CAPACITY {
            log.warnf("%s: a project holds %d panels",entry.fullpath,PANEL_CAPACITY)
            continue
        }
        text,read_error:=os.read_entire_file(entry.fullpath,context.temp_allocator)
        if read_error!=nil {
            log.warnf("%s: it cannot be read",entry.fullpath)
            continue
        }
        p:Project_Panel
        if message:=panel_read(string(text),&p);message!="" {
            log.warnf("%s: %s",entry.fullpath,message)
            continue
        }
        base.text_set(p.id[:],id)
        for view in views[:count] {
            if view.id==p.id {p.open,p.scroll=view.open,view.scroll;break}
        }
        if reserve(&panels.list,len(panels.list)+1)!=nil {log.warn("No memory for panels");break}
        panel_insert(panels,p)
    }
}

// Keeps the list in the order of the ids.
@(private)
panel_insert :: proc(panels:^Project_Panels,p:Project_Panel) -> int {
    p:=p
    at:=len(panels.list)
    for &other,i in panels.list {
        if strings.compare(base.text_get(p.id[:]),base.text_get(other.id[:]))<0 {at=i;break}
    }
    inject_at(&panels.list,at,p)
    return at
}

// An id is what names its file: lower case letters, digits, - and _.
@(private)
panel_id_check :: proc(id:string) -> string {
    if id=="" {return "the id is empty"}
    if len(id)>=PANEL_ID_BYTES {return fmt.tprintf("the id %q is longer than %d bytes",id,PANEL_ID_BYTES-1)}
    for c in transmute([]u8)id {
        switch c {
        case 'a'..='z','0'..='9','-','_':
        case: return fmt.tprintf("the id %q has %q: an id has lower case letters, digits, - and _",id,rune(c))
        }
    }
    return ""
}

// The id a title gives: its letters and digits in lower case, the rest as -.
@(private)
panel_id_of :: proc(title:string) -> string {
    out:=make([dynamic]u8,0,len(title),context.temp_allocator)
    for c in transmute([]u8)title {
        switch c {
        case 'a'..='z','0'..='9': append(&out,c)
        case 'A'..='Z':           append(&out,c-'A'+'a')
        case:                     if len(out)>0 && out[len(out)-1]!='-' {append(&out,'-')}
        }
        if len(out)>=PANEL_ID_BYTES-1 {break}
    }
    id:=strings.trim(string(out[:]),"-")
    return id!=""?id:"panel"
}

// ---------------------------------------------------------------- the file

// A panel as panels/<id>.mirai keeps it and panel.save takes it; its id is
// the name of its file.
Panel_File :: struct {
    title:[PANEL_TITLE_BYTES]u8 `mirai:"text"`,
    buttons:[]Panel_File_Button `mirai:"optional,label=Each a variant that sets fields of components or settings to values when pressed, on one entity or on every entity a where matches; those of the scene as one undo step"`,
    rows:[]Panel_File_Row `mirai:"optional,label=Headings, and fields the user tunes with the controls of Details: of one entity, of every entity a where matches, or of a setting"`,
}
Panel_File_Button :: struct {
    name:[PANEL_TITLE_BYTES]u8 `mirai:"text,label=Unique in the panel; what panel.apply takes as button"`,
    sets:[]Panel_File_Set `mirai:"label=The fields it sets: a component with entity, where or neither (the first entity that has it), or a setting"`,
}
Panel_File_Set :: struct {
    component:[PANEL_NAME_BYTES]u8 `mirai:"text,optional"`,
    setting:[PANEL_NAME_BYTES]u8 `mirai:"text,optional,label=A section of the settings"`,
    field:[PANEL_FIELD_BYTES]u8 `mirai:"text,label=A field of it, a nested one by its path with dots"`,
    entity:base.Entity_Id `mirai:"optional"`,
    match:serial.Json `mirai:"optional,name=where,label=The fields an entity must have; {} is every entity with the component"`,
    value:serial.Json `mirai:"label=The JSON the field takes"`,
}
Panel_File_Row :: struct {
    heading:[PANEL_TITLE_BYTES]u8 `mirai:"text,optional"`,
    component:[PANEL_NAME_BYTES]u8 `mirai:"text,optional"`,
    setting:[PANEL_NAME_BYTES]u8 `mirai:"text,optional"`,
    field:[PANEL_FIELD_BYTES]u8 `mirai:"text,optional"`,
    entity:base.Entity_Id `mirai:"optional"`,
    match:serial.Json `mirai:"optional,name=where"`,
    label:[PANEL_TITLE_BYTES]u8 `mirai:"text,optional,label=Of the field; its name when left out"`,
}

// Reads a panel from the text of its file; what is wrong with it, or "".
@(private)
panel_read :: proc(text:string,p:^Project_Panel) -> string {
    file:Panel_File
    if problem:=serial.text_decode(text,&file,context.temp_allocator);problem!="" {return problem}
    return panel_from_file(&file,p)
}

// A panel from its file. It checks the shape, not the names of components and
// fields: panel_check does.
@(private)
panel_from_file :: proc(file:^Panel_File,p:^Project_Panel) -> string {
    p^={title=file.title}
    if base.text_get(p.title[:])=="" {return "title is missing"}
    if len(file.buttons)==0 && len(file.rows)==0 {return "a panel has buttons, rows or both"}
    if len(file.buttons)>PANEL_BUTTONS {return fmt.tprintf("a panel has up to %d buttons",PANEL_BUTTONS)}
    if len(file.rows)>PANEL_ROWS {return fmt.tprintf("a panel has up to %d rows",PANEL_ROWS)}
    for &b,i in file.buttons {
        at:=fmt.tprintf("buttons[%d]",i)
        name:=base.text_get(b.name[:])
        if name=="" {return fmt.tprintf("%s: name is missing",at)}
        if len(b.sets)==0 {return fmt.tprintf("%s: sets is empty: a button sets at least one field",at)}
        if len(b.sets)>PANEL_SETS {return fmt.tprintf("%s: a button sets up to %d fields",at,PANEL_SETS)}
        for &other in p.buttons[:i] {
            if base.text_get(other.name[:])==name {return fmt.tprintf("%s: %q is the name of another button",at,name)}
        }
        button:=&p.buttons[i]
        button.name,button.set_count=b.name,len(b.sets)
        for &set,k in b.sets {
            set_at:=fmt.tprintf("%s.sets[%d]",at,k)
            if problem:=panel_target_of(&button.sets[k].place,false,"",base.text_get(set.component[:]),base.text_get(set.setting[:]),set.field,set.entity,string(set.match));problem!="" {return fmt.tprintf("%s: %s",set_at,problem)}
            value:=strings.trim_space(string(set.value))
            if value=="" {return fmt.tprintf("%s: value is missing: the JSON the field takes",set_at)}
            if len(value)>=PANEL_VALUE_BYTES {return fmt.tprintf("%s: value is longer than %d bytes of JSON",set_at,PANEL_VALUE_BYTES-1)}
            base.text_set(button.sets[k].value[:],value)
        }
    }
    p.button_count=len(file.buttons)
    for &r,i in file.rows {
        row:=&p.rows[i]
        heading:=base.text_get(r.heading[:])
        if heading!="" && r.label[0]!=0 {return fmt.tprintf("rows[%d]: a heading has only its text",i)}
        row.label=r.heading if heading!="" else r.label
        if problem:=panel_target_of(&row.place,true,heading,base.text_get(r.component[:]),base.text_get(r.setting[:]),r.field,r.entity,string(r.match));problem!="" {return fmt.tprintf("rows[%d]: %s",i,problem)}
    }
    p.row_count=len(file.rows)
    return ""
}

// The target of a row or of a set; what is wrong, or "".
@(private)
panel_target_of :: proc(t:^Panel_Target,row:bool,heading,component,setting:string,field:[PANEL_FIELD_BYTES]u8,entity:base.Entity_Id,match:string) -> string {
    match:=strings.trim_space(match)
    if match=="null" {match=""}
    t.field=field
    t.entity=entity
    kinds:=int(heading!="")+int(component!="")+int(setting!="")
    if kinds!=1 {return row?"a row has one of heading, component or setting":"a set has one of component or setting"}
    if match!="" && !strings.has_prefix(match,"{") {return `where is an object of the fields an entity must have: {"<field>": <value>}`}
    if len(match)>=PANEL_MATCH_BYTES {return fmt.tprintf("where is longer than %d bytes of JSON",PANEL_MATCH_BYTES-1)}
    base.text_set(t.match[:],match)
    switch {
    case heading!="":
        t.kind=.Heading
        if field[0]!=0 || entity!=0 || match!="" {return "a heading has only its text"}
        return ""
    case component!="": t.kind=.Component;base.text_set(t.target[:],component)
    case:               t.kind=.Setting;base.text_set(t.target[:],setting)
    }
    what:=t.kind==.Component?"component":"setting"
    if field[0]==0 {return fmt.tprintf("field is missing: the field of the %s",what)}
    if t.kind==.Setting && (entity!=0 || match!="") {return "a setting is of the project, not of entities"}
    if entity!=0 && match!="" {return "entity and where name different entities: give one of them"}
    return ""
}

// The file of a panel, in temporary memory.
@(private)
panel_file_of :: proc(p:^Project_Panel,allocator:=context.temp_allocator) -> (file:Panel_File) {
    target :: proc(t:^Panel_Target,component,setting:^[PANEL_NAME_BYTES]u8) {
        if t.kind==.Component {component^=t.target} else {setting^=t.target}
    }
    file.title=p.title
    file.buttons=make([]Panel_File_Button,p.button_count,allocator)
    for &b,i in p.buttons[:p.button_count] {
        file.buttons[i]={name=b.name,sets=make([]Panel_File_Set,b.set_count,allocator)}
        for &set,k in b.sets[:b.set_count] {
            shown:=&file.buttons[i].sets[k]
            target(&set.place,&shown.component,&shown.setting)
            shown.field=set.field
            shown.entity=set.entity
            shown.match=serial.Json(strings.clone(base.text_get(set.match[:]),allocator))
            shown.value=serial.Json(strings.clone(base.text_get(set.value[:]),allocator))
        }
    }
    file.rows=make([]Panel_File_Row,p.row_count,allocator)
    for &row,i in p.rows[:p.row_count] {
        shown:=&file.rows[i]
        if row.kind==.Heading {
            shown.heading=row.label
            continue
        }
        target(&row.place,&shown.component,&shown.setting)
        shown.field=row.field
        shown.entity,shown.label=row.entity,row.label
        shown.match=serial.Json(strings.clone(base.text_get(row.match[:]),allocator))
    }
    return
}

// ---------------------------------------------------------------- fields and entities

// The field of a target in the value of its component or setting: its
// description, where it is in the value and its bytes.
@(private)
Panel_Field :: struct {
    field:serial.Field,
    offset:uintptr,
    size:int,
}

// A field by its path of names joined by dots, through nested structs, in
// the type of a value; problem says why there is none.
@(private)
panel_field_find :: proc(s:^serial.Schema,type:serial.Type_Index,owner,path:string) -> (found:Panel_Field,problem:string) {
    type:=type
    shown:=owner
    rest:=path
    for {
        name:=rest
        if dot:=strings.index_byte(rest,'.');dot>=0 {name,rest=rest[:dot],rest[dot+1:]} else {rest=""}
        if s==nil || s.types[type].kind!=.Struct {return {},fmt.tprintf("%s has no fields: it is a value",shown)}
        fields:=serial.schema_fields(s,type)
        at:=-1
        for field,i in fields {
            if field.name==name && field_shown(field) {at=i;break}
        }
        if at<0 {
            b:=strings.builder_make(context.temp_allocator)
            for field in fields {
                if !field_shown(field) {continue}
                if strings.builder_len(b)>0 {strings.write_string(&b,", ")}
                strings.write_string(&b,field.name)
            }
            return {},fmt.tprintf("%s has no field %q; its fields are %s",shown,name,strings.to_string(b))
        }
        found.field=fields[at]
        found.offset+=uintptr(fields[at].offset)
        type=fields[at].type
        if rest=="" {
            found.size=int(s.types[type].size)
            return found,""
        }
        shown=fmt.tprintf("%s.%s",shown,name)
    }
}

// The field of a target in the value of a component or a setting of type info.
@(private)
panel_field_of :: proc(w:core.World_Ref,info:^runtime.Type_Info,owner,path:string) -> (found:Panel_Field,problem:string) {
    s,type:=type_schema(w.info,info)
    return panel_field_find(s,type,owner,path)
}

@(private)
panel_component :: proc(s:^Session,t:^Panel_Target) -> (table:^core.Table_Info,problem:string) {
    name:=base.text_get(t.target[:])
    table=component_table(s,name)
    if table==nil || table.place!=.World || !inspector_listed(s,table) {return nil,fmt.tprintf("%s is not a component of this project; component.list lists the components",name)}
    return table,""
}

@(private)
panel_setting :: proc(s:^Session,t:^Panel_Target) -> (storage:int,problem:string) {
    name:=base.text_get(t.target[:])
    for &info,i in s.info.storages {
        if info.setting!=.None && info.name==name {return i,""}
    }
    return -1,fmt.tprintf("%s is not a setting of this project; settings.get lists them",name)
}

// The JSON of a value at a path of fields, as an object that names only it.
@(private)
panel_value_nest :: proc(path,value:string) -> string {
    b:=strings.builder_make(context.temp_allocator)
    depth:=0
    rest:=path
    for name in strings.split_iterator(&rest,".") {
        w:serial.Writer
        serial.writer_init(&w,len(name)+2,context.temp_allocator)
        serial.text_write_string(&w,name)
        strings.write_byte(&b,'{')
        strings.write_string(&b,string(serial.writer_bytes(&w)))
        strings.write_byte(&b,':')
        depth+=1
    }
    strings.write_string(&b,value)
    for _ in 0..<depth {strings.write_byte(&b,'}')}
    return strings.to_string(b)
}

// The value of a component (table not nil) or a setting with the JSON of one
// field read over current, or over the default without it: what scene.write and
// settings.set accept for that field.
@(private)
panel_value_read :: proc(w:core.World_Ref,table:^core.Table_Info,info:^runtime.Type_Info,current:rawptr,path,value,what:string) -> ([]u8,string) {
    schema,type:=type_schema(w.info,info)
    if schema==nil {return nil,fmt.tprintf("%s cannot be read from JSON",what)}
    r:serial.Text_Reader
    serial.text_reader_init(&r,panel_value_nest(path,value),context.temp_allocator)
    bytes,err:=make([]u8,info.size,context.temp_allocator)
    if err!=nil {return nil,"No memory for panel values"}
    if table!=nil {
        if message,ok:=component_value_read(w,table,current,schema,type,&r,bytes,what,context.temp_allocator);!ok {return nil,message}
        return bytes,""
    }
    if current!=nil {copy(bytes,([^]u8)(current)[:info.size])}
    if !serial.text_read(&r,schema,type,bytes) {
        code,_:=reflect.enum_name_from_value(r.error.code)
        words,_:=strings.replace_all(strings.to_lower(code,context.temp_allocator),"_"," ",context.temp_allocator)
        return nil,fmt.tprintf("%s: %s",what,words)
    }
    if message,valid:=api.value_check(schema,type,bytes,what,context.temp_allocator);!valid {return nil,message}
    return bytes,""
}

// Parse and type-check the predicates once, even when the table is empty.
@(private)
Panel_Match :: struct {offset:uintptr,bytes:[]u8}

@(private)
panel_match :: proc(w:core.World_Ref,table:^core.Table_Info,match:string) -> (fields:[dynamic]Panel_Match,problem:string) {
    if match=="" {return}
    fields=make([dynamic]Panel_Match,context.temp_allocator)
    r:serial.Text_Reader
    serial.text_reader_init(&r,match,context.temp_allocator)
    if !serial.text_accept(&r,'{') {return nil,"where must be an object"}
    if serial.text_accept(&r,'}') {return}
    for {
        key,named:=serial.text_string(&r)
        if !named || !serial.text_expect(&r,':') {return nil,"where is malformed"}
        path:=strings.clone(key,context.temp_allocator)
        serial.text_space(&r)
        start:=r.offset
        if !serial.text_skip(&r) {return nil,"where is malformed"}
        field,missing:=panel_field_of(w,table.info,table.name,path)
        if missing!="" {return nil,fmt.tprintf("where: %s",missing)}
        bytes,message:=panel_value_read(w,table,table.info,nil,path,r.text[start:r.offset],fmt.tprintf("where.%s",path))
        if message!="" {return nil,message}
        test:=Panel_Match{field.offset,bytes[field.offset:][:field.size]}
        if _,err:=append(&fields,test);err!=nil {return nil,"No memory for panel filters"}
        if serial.text_accept(&r,',') {continue}
        if !serial.text_expect(&r,'}') {return nil,"where is malformed"}
        return
    }
}

// The entities a target of a component names: its entity, every one its
// where matches, or the first that has the component.
@(private)
panel_entities :: proc(w:core.World_Ref,table:^core.Table_Info,t:^Panel_Target) -> (entities:[dynamic]core.Entity,problem:string) {
    entities=make([dynamic]core.Entity,context.temp_allocator)
    raw:=core.world_table_at(w,table)
    name:=base.text_get(t.target[:])
    if t.entity!=0 {
        e:=api_entity(w,t.entity)
        if e==core.NONE {return entities,fmt.tprintf("%016x is not an entity of the scene",u64(t.entity))}
        if core.raw_find(raw,table.info,e)==nil {return entities,fmt.tprintf("%s has no %s",entity_name(w,e),name)}
        if _,err:=append(&entities,e);err!=nil {return nil,"No memory for panel targets"}
        return
    }
    match:=base.text_get(t.match[:])
    fields,why:=panel_match(w,table,match)
    if why!="" {return nil,why}
    next: for e,i in raw.entities {
        if !entity_alive(w,e) {continue}
        for test in fields {
            current:=([^]u8)(core.raw_value(raw,table.info,i))
            if string(current[test.offset:][:len(test.bytes)])!=string(test.bytes) {continue next}
        }
        if _,err:=append(&entities,e);err!=nil {return nil,"No memory for panel targets"}
        if match=="" {break}
    }
    return
}

// Resolve the field even without matching entities: it can be saved now and
// edited when a match appears. The first value represents all the matches.
@(private)
panel_inspect :: proc(s:^Session,w:core.World_Ref,t:^Panel_Target,defaults:^[INSPECTOR_COMPONENT_BYTES]u8=nil) -> (c:Inspect,field:Panel_Field,problem:string) {
    switch t.kind {
    case .Heading: return
    case .Component:
        table:^core.Table_Info
        table,problem=panel_component(s,t)
        if problem!="" {return}
        c=inspect_component(s,w,table.type,nil)
    case .Setting:
        storage:int
        storage,problem=panel_setting(s,t)
        if problem!="" {return}
        c=setting_inspect(s,w,storage,defaults)
    }
    field,problem=panel_field_find(c.schema,c.of,base.text_get(t.target[:]),base.text_get(t.field[:]))
    if problem!="" || t.kind!=.Component {return}
    entities,missing:=panel_entities(w,c.t,t)
    if missing!="" {return {},{},missing}
    c.entities=entities[:]
    if len(entities)>0 {c.value=cast([^]u8)core.raw_find(c.table,c.t.info,entities[0])}
    return
}

// ---------------------------------------------------------------- buttons

// A field set to a value: where it goes and its bytes.
@(private)
Panel_Write :: struct {
    table:^core.Table_Info, // nil: a setting
    entity:core.Entity,
    storage:int,
    offset:int,
    bytes:[]u8,
}

// What a button writes, read before anything is written.
@(private)
panel_writes :: proc(s:^Session,w:core.World_Ref,b:^Panel_Button) -> (writes:[dynamic]Panel_Write,problem:string) {
    writes=make([dynamic]Panel_Write,context.temp_allocator)
    for &set,i in b.sets[:b.set_count] {
        at:=fmt.tprintf("sets[%d]",i)
        target:=base.text_get(set.target[:])
        path:=base.text_get(set.field[:])
        value:=base.text_get(set.value[:])
        what:=fmt.tprintf("%s.%s",target,path)
        switch set.kind {
        case .Heading:
        case .Component:
            table,missing:=panel_component(s,&set.place)
            if missing!="" {return writes,fmt.tprintf("%s: %s",at,missing)}
            field,no_field:=panel_field_of(w,table.info,target,path)
            if no_field!="" {return writes,fmt.tprintf("%s: %s",at,no_field)}
            entities,unknown:=panel_entities(w,table,&set.place)
            if unknown!="" {return writes,fmt.tprintf("%s: %s",at,unknown)}
            raw:=core.world_table_at(w,table)
            if section_refused(s,..entities[:]) {return nil,"A preset target is locked"}
            for e in entities {
                bytes,message:=panel_value_read(w,table,table.info,core.raw_find(raw,table.info,e),path,value,what)
                if message!="" {return writes,fmt.tprintf("%s: %s",at,message)}
                write:=Panel_Write{table=table,entity=e,offset=int(field.offset),bytes=bytes[field.offset:][:field.size]}
                if _,err:=append(&writes,write);err!=nil {return nil,"No memory for panel writes"}
            }
        case .Setting:
            if !collab_can_configure(s) {return writes,COLLAB_FIXED_SETTINGS}
            storage,missing:=panel_setting(s,&set.place)
            if missing!="" {return writes,fmt.tprintf("%s: %s",at,missing)}
            info:=&s.info.storages[storage]
            field,no_field:=panel_field_of(w,info.info,target,path)
            if no_field!="" {return writes,fmt.tprintf("%s: %s",at,no_field)}
            bytes,message:=panel_value_read(w,nil,info.info,setting_data(s,storage),path,value,what)
            if message!="" {return writes,fmt.tprintf("%s: %s",at,message)}
            if why:=setting_problem(s,info.info,raw_data(bytes));why!="" {return nil,why}
            write:=Panel_Write{storage=storage,offset=int(field.offset),bytes=bytes[field.offset:][:field.size]}
            if _,err:=append(&writes,write);err!=nil {return nil,"No memory for panel writes"}
        }
    }
    return
}

// Presses a button: every value is read before any is written, so one that
// fails changes nothing. The fields of the scene are one step of the history;
// those of settings change as in the settings dialog. changed counts the
// entities and settings it wrote.
@(private)
panel_press :: proc(s:^Session,p:^Project_Panel,button:int) -> (changed:int,problem:string) {
    if button<0 || button>=p.button_count {return 0,"no such button"}
    b:=&p.buttons[button]
    w:=editing_world(s)
    writes,message:=panel_writes(s,w,b)
    if message!="" {return 0,message}
    if playing(s) && !s.edits.open {
        if problem=panel_preview(s,w,writes[:]);problem!="" {return 0,problem}
        return len(writes),""
    }
    if s.panels!=nil {
        size:=0
        for write in writes {size+=len(write.bytes)}
        if !panel_reserve(s.panels,len(writes),size) {return 0,"No memory for Restore"}
        for &write in writes {
            value:rawptr
            if t:=write.table;t!=nil {
                value=core.raw_find(core.world_table_at(w,t),t.info,write.entity)
            } else {
                value=setting_data(s,write.storage)
            }
            panel_keep(s.panels,p,w,write.table,write.entity,write.storage,write.offset,
                       len(write.bytes),value)
        }
    }
    opened,ready:=false,true
    one:[1]core.Entity
    for &write in writes {
        if write.table==nil {continue}
        if !opened && !s.edits.open {opened,ready=edit_open(s,fmt.tprintf("%s: %s",base.text_get(p.title[:]),base.text_get(b.name[:])))}
        if !ready {return 0,history.edits_error_text(s.edits.error)}
        one[0]=write.entity
        field_write(s,write.table,one[:],write.offset,write.bytes)
    }
    edit_close(s,opened)
    for &write in writes {
        if write.table==nil {setting_write(s,write.storage,write.offset,write.bytes)}
    }
    return len(writes),""
}

@(private)
panel_reserve :: proc(panels:^Project_Panels,count,size:int) -> bool {
    return reserve(&panels.kept,len(panels.kept)+count)==nil &&
           reserve(&panels.kept_bytes,len(panels.kept_bytes)+size)==nil
}

// Keeps what a field was before a panel first changes it; a part of a field
// already kept is not kept again.
@(private)
panel_keep :: proc(panels:^Project_Panels,p:^Project_Panel,w:core.World_Ref,
                   table:^core.Table_Info,entity:core.Entity,storage,offset,size:int,value:rawptr) {
    if value==nil || size<=0 {return}
    id:base.Entity_Id
    if table!=nil {
        id=api_entity_id(w,entity)
        if id==0 {return}
    }
    key:=base.name_hash(base.text_get(p.id[:]))
    for k in panels.kept {
        if k.panel==key && k.world==w.data && k.table==table && k.entity_id==id &&
           k.storage==storage && offset>=k.offset && offset+size<=k.offset+k.size {return}
    }
    append(&panels.kept,Panel_Kept{panel=key,world=w.data,table=table,entity_id=id,
        storage=storage,offset=offset,size=size,at=len(panels.kept_bytes)})
    append(&panels.kept_bytes,..([^]u8)(value)[offset:][:size])
}

// Keeps what a row of a panel is about to write over.
@(private)
panel_keep_row :: proc(c:^Inspect,offset,size:int) -> bool {
    panels:=c.s.panels
    if c.storage>0 && !collab_can_configure(c.s) {notify(c.s,COLLAB_FIXED_SETTINGS);return false}
    if c.t!=nil && section_refused(c.s,..c.entities) {return false}
    count:=max(1,len(c.entities))
    if !panel_reserve(panels,count,count*size) {notify(c.s,"No memory for Restore");return false}
    if c.storage>0 {
        panel_keep(panels,c.project_panel,c.w,nil,core.NONE,c.storage-1,offset,size,c.value)
    }
    for e in c.entities {
        panel_keep(panels,c.project_panel,c.w,c.t,e,0,offset,size,core.raw_find(c.table,c.t.info,e))
    }
    return true
}

@(private)
panel_kept_count :: proc(s:^Session,p:^Project_Panel) -> (count:int) {
    key:=base.name_hash(base.text_get(p.id[:]))
    for k in s.panels.kept {if k.panel==key && k.world==s.edit_world {count+=1}}
    return
}

@(private)
panel_forget :: proc(panels:^Project_Panels,key:u64=0,world:rawptr=nil) {
    if panels==nil {return}
    kept,used:=0,0
    for k in panels.kept {
        if (key==0 || k.panel==key) && (world==nil || k.world==world) {continue}
        k:=k
        copy(panels.kept_bytes[used:][:k.size],panels.kept_bytes[k.at:][:k.size])
        k.at=used
        used+=k.size
        panels.kept[kept]=k
        kept+=1
    }
    resize(&panels.kept,kept)
    resize(&panels.kept_bytes,used)
}

// Puts back what a panel changed, as it was before the panel first changed
// it: the fields of the scene as one step of the history, of entities that
// still have them, and the settings as the settings dialog. restored counts
// the fields.
@(private)
panel_restore :: proc(s:^Session,p:^Project_Panel) -> (restored:int,problem:string) {
    panels:=s.panels
    if panels==nil {return}
    key:=base.name_hash(base.text_get(p.id[:]))
    w:=edited_world(s)
    opened,ready:=false,true
    one:[1]core.Entity
    for k in panels.kept {
        if k.panel!=key || k.world!=w.data {continue}
        if k.table==nil {
            if !collab_can_configure(s) {return 0,COLLAB_FIXED_SETTINGS}
        } else if e:=api_entity(w,k.entity_id);e!=core.NONE && section_refused(s,e) {
            return 0,"A restore target is locked"
        }
    }
    #reverse for k in panels.kept {
        if k.panel!=key || k.world!=w.data {continue}
        bytes:=panels.kept_bytes[k.at:][:k.size]
        if k.table==nil {
            setting_write(s,k.storage,k.offset,bytes)
            restored+=1
            continue
        }
        e:=api_entity(w,k.entity_id)
        if e==core.NONE {continue}
        if core.raw_find(core.world_table_at(w,k.table),k.table.info,e)==nil {continue}
        if !opened && !s.edits.open {opened,ready=edit_open(s,fmt.tprintf("%s: Restore",base.text_get(p.title[:])))}
        if !ready {return 0,history.edits_error_text(s.edits.error)}
        one[0]=e
        field_write(s,k.table,one[:],k.offset,bytes)
        restored+=1
    }
    edit_close(s,opened)
    panel_forget(panels,key,w.data)
    return
}

// Whether the rows and buttons of a panel name what this project has, before
// it is saved: components and settings with those fields, the entities, the
// fields a where names and every value. A component no entity has yet, or a
// where no entity matches yet, waits for one.
@(private)
panel_check :: proc(s:^Session,p:^Project_Panel) -> string {
    w:=edited_world(s)
    for &row,i in p.rows[:p.row_count] {
        if _,_,problem:=panel_inspect(s,w,&row.place);problem!="" {return fmt.tprintf("rows[%d]: %s",i,problem)}
    }
    for &b,i in p.buttons[:p.button_count] {
        for &set,j in b.sets[:b.set_count] {
            at:=fmt.tprintf("buttons[%d].sets[%d]",i,j)
            target:=base.text_get(set.target[:])
            path:=base.text_get(set.field[:])
            what:=fmt.tprintf("%s.%s",target,path)
            if set.kind==.Setting {
                storage,missing:=panel_setting(s,&set.place)
                if missing!="" {return fmt.tprintf("%s: %s",at,missing)}
                info:=&s.info.storages[storage]
                if _,problem:=panel_field_of(w,info.info,target,path);problem!="" {return fmt.tprintf("%s: %s",at,problem)}
                if _,problem:=panel_value_read(w,nil,info.info,setting_data(s,storage),path,base.text_get(set.value[:]),what);problem!="" {return fmt.tprintf("%s.value: %s",at,problem)}
                continue
            }
            table,missing:=panel_component(s,&set.place)
            if missing!="" {return fmt.tprintf("%s: %s",at,missing)}
            if _,problem:=panel_field_of(w,table.info,target,path);problem!="" {return fmt.tprintf("%s: %s",at,problem)}
            if _,problem:=panel_value_read(w,table,table.info,nil,path,base.text_get(set.value[:]),what);problem!="" {return fmt.tprintf("%s.value: %s",at,problem)}
            if match:=base.text_get(set.match[:]);match!="" {
                if _,problem:=panel_match(w,table,match);problem!="" {return fmt.tprintf("%s.%s",at,problem)}
            }
            if set.entity!=0 {
                if _,problem:=panel_entities(w,table,&set.place);problem!="" {return fmt.tprintf("%s: %s",at,problem)}
            }
        }
    }
    return panel_variants_check(p)
}

// Buttons are variants pressed in any order, so each one that sets fields of
// a target sets all the fields that the others set there; otherwise a field
// one of them set (an intensity of 0) stays after another is pressed.
@(private)
panel_variants_check :: proc(p:^Project_Panel) -> string {
    same_place :: proc(a,b:^Panel_Target) -> bool {
        return a.kind==b.kind && a.entity==b.entity && base.text_get(a.target[:])==base.text_get(b.target[:]) && base.text_get(a.match[:])==base.text_get(b.match[:])
    }
    for &b,i in p.buttons[:p.button_count] {
        for &other,j in p.buttons[:p.button_count] {
            if i==j {continue}
            for &want in other.sets[:other.set_count] {
                touches,sets:=false,false
                for &set in b.sets[:b.set_count] {
                    if !same_place(&set.place,&want.place) {continue}
                    touches=true
                    if base.text_get(set.field[:])==base.text_get(want.field[:]) {sets=true;break}
                }
                if touches && !sets {
                    return fmt.tprintf("buttons[%d] (%s) sets %s but not its %s, which buttons[%d] (%s) sets: buttons are variants pressed in any order, so give it the value of %s it should have",i,base.text_get(b.name[:]),base.text_get(want.target[:]),base.text_get(want.field[:]),j,base.text_get(other.name[:]),base.text_get(want.field[:]))
                }
            }
        }
    }
    return ""
}

// Writes a panel to its file and puts it in the list, in place of the one
// with its id.
@(private)
panel_store :: proc(s:^Session,panels:^Project_Panels,p:Project_Panel) -> (at:int,problem:string) {
    if !collab_can_open(s) {return -1,COLLAB_HOST_FILES}
    p:=p
    id:=base.text_get(p.id[:])
    text,encoded:=serial.text_encode(panel_file_of(&p),.Pretty,context.temp_allocator,sparse=true)
    if !encoded {return -1,"the panel does not fit in memory"}
    existing:=panel_find(panels,id)
    if existing<0 && reserve(&panels.list,len(panels.list)+1)!=nil {return -1,"No memory for panels"}
    _=os.make_directory_all(panel_folder(s))
    if serial.file_write_atomic(panel_file(s,id),text)!=.None {return -1,fmt.tprintf("%s cannot be written",panel_file(s,id))}
    panels.revision+=1
    if existing>=0 {
        p.scroll,p.attributes=panels.list[existing].scroll,panels.list[existing].attributes
        panels.list[existing]=p
        return existing,""
    }
    return panel_insert(panels,p),""
}

@(private)
panel_delete :: proc(s:^Session,panels:^Project_Panels,at:int) -> bool {
    if !collab_can_open(s) {return false}
    id:=base.text_get(panels.list[at].id[:])
    path:=panel_file(s,id)
    if os.exists(path) && os.remove(path)!=nil {return false}
    panel_forget(panels,base.name_hash(id))
    ordered_remove(&panels.list,at)
    panels.revision+=1
    return true
}

// ---------------------------------------------------------------- the panels

@(step="ui",after="editor_panels")
panels_build :: proc(s:^Session,g:^Editor_Ui,panels:^Project_Panels) {
    if !g.begun || playing(s) && !panel_can_preview(s) {return}
    panels_sync(s,panels)
    if s.viewport.pick.active || scene_covered(s) {return}
    removed:=-1
    for &p,i in panels.list {
        if p.open && panel_build(s,&p) {removed=i}
    }
    if removed>=0 {
        title:=strings.clone(base.text_get(panels.list[removed].title[:]),context.temp_allocator)
        if panel_delete(s,panels,removed) {notify(s,fmt.tprintf("Deleted %s",title))} else {notify(s,fmt.tprintf("%s cannot be deleted",title))}
    }
}

// An open panel; true when its delete button was clicked.
@(private)
panel_build :: proc(s:^Session,p:^Project_Panel) -> (deleted:bool) {
    g:=s.gui
    ctx:=g.ctx
    s.panels.watch_count=0
    id:=ui.id_derive(ctx,PANELS_SCOPE,base.text_get(p.id[:]))
    float:=tool_panel(g,id)
    width:=float.width.value-float.padding[0]-float.padding[2]
    height:=ctx.size.y-float.offset.y-ui.metric(ctx,"margin")-float.padding[1]-float.padding[3]
    if ui.panel(ctx,id,float) {
        // Leave room for the mixed indicator and the color channel disclosure.
        labels:=ui.metric(ctx,"label_width")
        extra:=ui.text_width(&ctx.font," (mixed)",ui.metric(ctx,"font_small"))
        ui.metric_set(ctx,"label_width",max(labels,min(width*0.42,labels+extra)))
        defer ui.metric_set(ctx,"label_width",labels)
        ui.id_push(ctx,id)
        defer ui.id_pop(ctx)
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(24),align_y=.Center,gap=2}) {
            ui.label(ctx,base.text_get(p.title[:]),ui.metric(ctx,"font"),ui.tone(ctx,"text"),0,font=ui.FONT_SEMIBOLD,fade=true)
            if !playing(s) && panel_kept_count(s,p)>0 {
                if ui.button(ctx,ui.id(ctx,"restore"),{label="Restore",icon=.Revert,icon_size=12,size=ui.metric(ctx,"font_label"),height=22,padding=5}).clicked {
                    if _,problem:=panel_restore(s,p);problem!="" {notify(s,problem)}
                }
            }
            if !playing(s) {deleted=ui.button(ctx,ui.id(ctx,"delete"),{disabled=!collab_can_open(s),icon=ui.icon_user(u8(User_Icon.Trash)),icon_color=ui.tone(ctx,"text_muted"),variant="ghost",width=22,height=22,icon_size=12}).clicked}
            if ui.button(ctx,ui.id(ctx,"close"),{icon=.Cross,width=22,height=22,icon_size=12}).clicked {p.open=false}
        }
        if playing(s) {
            count:=len(s.panels.tweaks)
            label:="Preview only until Stop" if count==0 else fmt.tprintf("Keep in scene (%d)",count)
            if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=4}) {
                keep:=ui.button(ctx,ui.id(ctx,"keep"),{label=label,variant="send",width=-1,center=true,disabled=count==0}).clicked
                if keep || count>0 && ui.button(ctx,ui.id(ctx,"revert"),{label="Revert",variant="field"}).clicked {
                    if why:=panel_finish_preview(s,keep);why!="" {notify(s,why)}
                }
            }
        }
        for first:=0;first<p.button_count;first+=2 {
            if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=6}) {
                for button in first..<min(first+2,p.button_count) {
                    name:=base.text_get(p.buttons[button].name[:])
                    if ui.button(ctx,ui.id(ctx,"button",button+1),{label=name,variant="field",width=-1,center=true}).clicked {
                        changed,problem:=panel_press(s,p,button)
                        if problem!="" {notify(s,problem)} else if changed==0 {notify(s,fmt.tprintf("%s: no entity matches",name))}
                    }
                }
            }
        }
        w:=shown_world(s)
        if p.row_count>0 || p.button_count>0 {
            button_rows:=(p.button_count+1)/2+int(playing(s))
            room:=height-24-float.gap-(ui.metric(ctx,"row")+float.gap)*f32(button_rows)
            if ui.scroll_area(ctx,ui.id(ctx,"rows"),&p.scroll,{width=ui.GROW,height=ui.FIT,max_height=max(room,80),direction=.Column,gap=3}) {
                for &row,i in p.rows[:p.row_count] {
                    ui.id_push(ctx,ui.id(ctx,"row",i+1))
                    defer ui.id_pop(ctx)
                    if row.kind==.Heading {
                        kit.section(ctx,base.text_get(row.label[:]))
                        continue
                    }
                    panel_target_row(s,w,p,&row.place,base.text_get(row.label[:]),width)
                }
                if p.button_count>0 {panel_attributes(s,w,p,width)}
            }
        }
    }
    return
}

// The row of a field of its entities or a setting, or why there is none; its
// label says when the entities differ.
@(private)
panel_target_row :: proc(s:^Session,w:core.World_Ref,p:^Project_Panel,t:^Panel_Target,label:string,width:f32,attribute:=false) {
    ctx:=s.gui.ctx
    defaults:[INSPECTOR_COMPONENT_BYTES]u8
    c:Inspect
    field:Panel_Field
    problem:string
    if playing(s) && t.kind==.Setting {problem="Edit only"} else {c,field,problem=panel_inspect(s,w,t,&defaults)}
    if attribute {
        caption:=base.text_get(t.target[:])
        if match:=base.text_get(t.match[:]);match!="" {
            if problem=="" {
                caption=fmt.tprintf(len(c.entities)==1?"%s, %d entity":"%s, %d entities",caption,len(c.entities))
            } else {caption=fmt.tprintf("%s where %s",caption,strings.trim_space(strings.trim(match,"{} ")))}
        }
        ui.label(ctx,caption,ui.metric(ctx,"font_small"),ui.tone(ctx,"text_muted"),0,fade=true)
    }
    if problem=="" && t.kind==.Component && len(c.entities)==0 {problem="No matching entities"}
    if problem!="" {
        readonly_row(ctx,label!=""?label:readable(base.text_get(t.field[:])),problem)
        return
    }
    c.width=width
    if c.storage>0 {
        panels:=s.panels
        panels.watched[panels.watch_count]={c.storage-1,int(field.offset),field.size}
        panels.watch_count+=1
    }
    c.project_panel=p
    c.held=base.hash_combine(base.name_hash(base.text_get(p.id[:])),u64(uintptr(t)-uintptr(p)))|1
    held_take(&c)
    shown:=label if label!="" else field_label(field.field)
    for e in c.entities[min(1,len(c.entities)):] {
        other:=([^]u8)(core.raw_find(c.table,c.t.info,e))
        if string(other[field.offset:][:field.size])!=string(c.value[field.offset:][:field.size]) {
            full:=fmt.tprintf("%s (mixed)",shown)
            room:=ui.metric(ctx,"label_width")-14
            shown=full if ui.text_width(&ctx.font,full,ui.metric(ctx,"font_small"))<=room else fmt.tprintf("(mixed) %s",shown)
            break
        }
    }
    field_row(&c,field.field,shown,field.offset,0)
}

// Folded at first: the fields the buttons set, each once, as rows; one a
// where names says how many entities match now.
@(private)
panel_attributes :: proc(s:^Session,w:core.World_Ref,p:^Project_Panel,width:f32) {
    ctx:=s.gui.ctx
    if !kit.collapsible(ctx,ui.id(ctx,"attributes"),"Attributes",&p.attributes).open {return}
    shown:[PANEL_BUTTONS*PANEL_SETS]^Panel_Target
    count:=0
    for &b in p.buttons[:p.button_count] {
        next: for &set in b.sets[:b.set_count] {
            for other in shown[:count] {if other^==set.place {continue next}}
            shown[count]=&set.place
            count+=1
            ui.id_push(ctx,ui.id(ctx,"attribute",count))
            panel_target_row(s,w,p,&set.place,"",width,attribute=true)
            ui.id_pop(ctx)
        }
    }
}

// Shows a panel in place of Details, alone: the other panels and the tool of
// a plugin close. at -1 or on false closes the one shown.
panel_show :: proc(s:^Session,panels:^Project_Panels,at:int,on:bool) {
    if panels==nil {return}
    for &p,i in panels.list {p.open=on && i==at}
    if !on || at<0 {return}
    if s.viewport.plugin_tool!=0 {tool_leave(s)}
}

panel_shown :: proc(panels:^Project_Panels) -> ^Project_Panel {
    if panels==nil {return nil}
    for &p in panels.list {if p.open {return &p}}
    return nil
}

// Only the value the person entered travels back. A later simulation tick
// may have already changed the same field in the running game.
@(private)
Panel_Tweak :: struct {
    id:base.Entity_Id,
    table:^core.Table_Info,
    offset,size:int,
    before,after,initial_play:[64]u8,
}

@(private)
panel_can_preview :: proc(s:^Session) -> bool {
    return !watching(s) && run_find(s,0)!=nil && !play_plugin_active(s) && !s.edits.open
}

@(private)
panel_preview :: proc(s:^Session,w:core.World_Ref,writes:[]Panel_Write) -> string {
    if !panel_can_preview(s) || w.data==s.edit_world {return "Use local Play to preview values"}
    doc:=edited_world(s)
    changes,err:=make([]Panel_Tweak,len(writes),context.temp_allocator)
    if err!=nil {return "No memory for previews"}
    for write,i in writes {
        if write.table==nil {return "Change project settings in Edit"}
        c:=&changes[i]
        c.id,c.table,c.offset,c.size=api_entity_id(w,write.entity),write.table,write.offset,len(write.bytes)
        if c.size>len(c.after) || c.offset<0 || c.size==0 || c.offset+c.size>c.table.info.size || len(entity_offsets(c.table.info))>0 {
            return "Choose a small value on a component without entity references"
        }
        e:=api_entity(doc,c.id)
        if c.id==0 || e==core.NONE {return "Choose an entity saved in the scene"}
        ptr:=core.raw_find(core.world_table_at(doc,c.table),c.table.info,e)
        if ptr==nil {return "This component is only in the running game"}
        copy(c.before[:],([^]u8)(ptr)[c.offset:][:c.size])
        live:=core.raw_find(core.world_table_at(w,c.table),c.table.info,write.entity)
        if live==nil {return "The preview target disappeared"}
        copy(c.initial_play[:],([^]u8)(live)[c.offset:][:c.size])
        copy(c.after[:],write.bytes)
    }
    tweaks:=&s.panels.tweaks
    if reserve(tweaks,len(tweaks^)+len(changes))!=nil {return "No memory for previews"}
    for &c,i in changes {
        one:=[1]core.Entity{writes[i].entity}
        if !field_write(s,c.table,one[:],c.offset,c.after[:c.size]) {return "This field cannot be edited in Play"}
        found:=false
        for &old in tweaks^ {
            if old.id!=c.id || old.table!=c.table {continue}
            // A swatch writes the full color, its channel controls write one float.
            lo,hi:=max(old.offset,c.offset),min(old.offset+old.size,c.offset+c.size)
            if lo>=hi {continue}
            copy(old.after[lo-old.offset:][:hi-lo],c.after[lo-c.offset:][:hi-lo])
            if lo==c.offset && hi==c.offset+c.size {found=true}
        }
        if !found {append(tweaks,c)}
    }
    return ""
}

@(private)
panel_finish_preview :: proc(s:^Session,keep:bool) -> string {
    if !panel_can_preview(s) {return "Finish the current edit first"}
    if !keep {
        w:=shown_world(s)
        #reverse for &c in s.panels.tweaks {
            e:=api_entity(w,c.id)
            if e!=core.NONE {field_write(s,c.table,{e},c.offset,c.initial_play[:c.size])}
        }
        clear(&s.panels.tweaks)
        return ""
    }
    doc:=edited_world(s)
    for &c in s.panels.tweaks {
        e:=api_entity(doc,c.id)
        if e==core.NONE || section_of(doc,e)!=core.NONE {return "A target disappeared or is locked"}
        ptr:=core.raw_find(core.world_table_at(doc,c.table),c.table.info,e)
        if ptr==nil || string(([^]u8)(ptr)[c.offset:][:c.size])!=string(c.before[:c.size]) {return "A scene value changed since the preview"}
    }
    opened,ok:=edit_open(s,"Keep Play adjustments",document=true)
    if !ok {return "The scene is not editable"}
    defer edit_close(s,opened)
    for &c in s.panels.tweaks {
        one:=[1]core.Entity{api_entity(doc,c.id)}
        field_write(s,c.table,one[:],c.offset,c.after[:c.size])
    }
    clear(&s.panels.tweaks)
    return ""
}
