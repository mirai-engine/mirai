package animation_editor

import "base:runtime"
import "core:slice"
import "core:strings"
import "mirai:asset"
import "mirai:core"
import "mirai:editor"
import "mirai:host"
import "mirai:std/base"
import lib "mirai:std/anim"
import anim "plugins:animation/runtime"

// The names of what animates that fields take (names= in their tag): of the entity that has the
// field, those of the .character or .anim it plays and of its skeleton; of a row of game data, which
// no entity owns, those of every asset of the project.
Names_Kind :: enum u8 {
    Action,    // of a .character; of a weapon, which plays an .anim, its clips
    Clip,
    Marker,    // any marker of a clip
    Span,      // a marker with a duration
    Bone,      // the parts of the body (@head) and the bones by path
    Bone_Name, // the parts of the body and the bones by name
    Socket,
    Point,     // a socket, a part of the body or a bone by name
}
@(private)
NAMES_KINDS :: [Names_Kind]string{.Action="action",.Clip="clip",.Marker="marker",.Span="span",.Bone="bone",.Bone_Name="bone_name",.Socket="socket",.Point="point"}

@(storage)
Animation_Names :: struct {provider:editor.Names_Provider}
ANIMATION_NAMES_DEFAULT :: Animation_Names{provider={list=animation_names}}

// The names read: those of each file by its content, so a change of one reads that one alone, and
// the lists fields asked for last, each until a file of the project changes.
@(storage)
Animation_Names_Made :: struct {
    allocator:runtime.Allocator,
    files:map[u64]Names_List,
    lists:[NAMES_LISTS]Names_List,
    next:int,
}
NAMES_LISTS :: 16
NAMES_FILES :: 4096 // past them they are read again
Names_List :: struct {key:u64,names:[]string,text:[]u8}

animation_names_made_free :: proc(m:^Animation_Names_Made) {
    for list in m.lists {names_list_free(list,m.allocator)}
    for _,list in m.files {names_list_free(list,m.allocator)}
    delete(m.files)
    m^={}
}
@(private)
names_list_free :: proc(list:Names_List,allocator:runtime.Allocator) {
    delete(list.names,allocator)
    delete(list.text,allocator)
}

@(private)
animation_names :: proc(q:editor.Names_Query) -> (names:[]string,ok:bool) {
    s:=q.session
    if s.app==nil || s.app.assets==nil {return}
    if q.kind=="locomotion_mode" {return mode_names(s.info),true}
    kind,known:=names_kind(q.kind)
    if !known {return}
    sources:[]base.Asset_Id
    if q.entity!=core.NONE {
        source:=names_source(q,kind)
        if source=={} {return}
        sources=slice.clone([]base.Asset_Id{source},context.temp_allocator)
    }
    return names_with(s,kind,sources,q.current),true
}

// names_from, with current too when it is another way to name one of its bones: by path or by name.
names_with :: proc(s:^editor.Session,kind:Names_Kind,sources:[]base.Asset_Id,current:string) -> []string {
    names:=names_from(s,kind,sources)
    // or_chain_phi: a set and not `||` (docs/ODIN_WORKAROUNDS.md).
    if kind not_in (bit_set[Names_Kind]{.Bone,.Bone_Name,.Point}) || current=="" || slice.contains(names,current) {return names}
    if !slice.contains(names_from(s,.Point if kind==.Bone else .Bone,sources),current) {return names}
    return slice.concatenate([][]string{{current},names},context.temp_allocator)
}

@(private)
names_kind :: proc(name:string) -> (kind:Names_Kind,known:bool) {
    for text,each in NAMES_KINDS {if text==name {return each,true}}
    return
}

// The names of the locomotion modes, each at its bit.
mode_names :: proc(info:^core.World_Info) -> []string {
    names:=make([]string,32,context.temp_allocator)
    for mode in anim.locomotion_modes(info) {if mode.value>=0 && int(mode.value)<len(names) {names[mode.value]=mode.name}}
    return names
}

// The asset whose names a field of an entity takes: what the rig the component names plays, or the
// nearest Animation at or above the entity, and for bones the skeleton it poses.
@(private)
names_source :: proc(q:editor.Names_Query,kind:Names_Kind) -> base.Asset_Id {
    s,w:=q.session,q.world
    rig:=component_rig(q)
    parents:=core.world_table_of(w,core.Parent)
    animation:anim.Animation
    for depth:=0;;depth+=1 {
        value,has:=editor.entity_get(w,rig,anim.Animation)
        if has {animation=value;break}
        if depth>=anim.CUE_ANCESTORS || parents==nil {break}
        parent,found:=core.get(parents,rig)
        if !found {break}
        rig=parent.entity
    }
    #partial switch kind {
    case .Bone,.Bone_Name,.Socket,.Point: return rig_skeleton(s,w,rig)
    case .Action: return animation.asset
    }
    if animation.library!={} {return animation.library}
    record,found:=asset.registry_find(&s.app.assets.registry,animation.asset)
    if !found || record.kind!=anim.CHARACTER_KIND {return animation.asset}
    file:asset.Asset
    if host.assets_file(s.app.assets,animation.asset,anim.CHARACTER_KIND,&file)!=.None {return {}}
    defer asset.asset_close(&file)
    set,error:=anim.character_view(&file,&s.app.assets.types)
    return set.info.animation if error==.None else {}
}

// The entity a component says it follows (rig, source), or its own.
@(private)
component_rig :: proc(q:editor.Names_Query) -> core.Entity {
    if q.value==nil || q.component==nil {return q.entity}
    fields,ok:=runtime.type_info_base(type_info_of(q.component)).variant.(^runtime.Type_Info_Struct)
    if !ok {return q.entity}
    for i in 0..<int(fields.field_count) {
        if fields.types[i].id!=core.Entity || fields.names[i]!="rig" && fields.names[i]!="source" {continue}
        rig:=(^core.Entity)(rawptr(uintptr(q.value)+fields.offsets[i]))^
        return rig if rig!=core.NONE else q.entity
    }
    return q.entity
}

// The names of a kind that assets have, each once and in order: those of sources, or of every asset
// of the project that has names of that kind when it is empty. Valid until the end of the frame.
names_from :: proc(s:^editor.Session,kind:Names_Kind,sources:[]base.Asset_Id) -> []string {
    m:=core.world_storage_of(core.world_ref(s.editor_world,s.info,.Editor),Animation_Names_Made)
    return names_made(m,s.app,kind,sources)
}

@(private)
names_made :: proc(m:^Animation_Names_Made,app:^host.App,kind:Names_Kind,sources:[]base.Asset_Id) -> []string {
    a:=app.assets
    key:=base.hash_combine(a.registry.revision,u64(a.registry.memory_time))
    key=base.hash_combine(key,u64(kind)+1)
    for id in sources {key=base.hash_combine(key,base.hash_combine(id[0],id[1]))}
    if m!=nil {
        m.allocator=app.allocator
        for list in m.lists {if list.key==key {return list.names}}
    }
    found:=make([dynamic]string,context.temp_allocator)
    if len(sources)>0 {
        for id in sources {
            if record,has:=asset.registry_find(&a.registry,id);has {names_file(m,a,record,kind,&found)}
        }
    } else {
        for &record in a.registry.files {
            // The clips of an .anim are actions only for what plays it without a .character.
            if kind==.Action && record.kind==asset.KIND_ANIMATION && character_plays(a,record.id) {continue}
            names_file(m,a,&record,kind,&found)
        }
    }
    // Bones and parts keep the order of the skeleton, root first; the rest reads by name.
    #partial switch kind {
    case .Bone,.Bone_Name,.Point:
    case: slice.sort(found[:])
    }
    seen:=make(map[string]bool,context.temp_allocator)
    count:=0
    for name in found {
        if name=="" || seen[name] {continue}
        seen[name]=true
        found[count]=name
        count+=1
    }
    names:=found[:count]
    if m==nil {return names}
    kept,ok:=names_kept(names,m.allocator)
    if !ok {return names}
    kept.key=key
    list:=&m.lists[m.next]
    names_list_free(list^,m.allocator)
    list^=kept
    m.next=(m.next+1)%len(m.lists)
    return kept.names
}

@(private)
names_kept :: proc(names:[]string,allocator:runtime.Allocator) -> (list:Names_List,ok:bool) {
    bytes:=0
    for name in names {bytes+=len(name)}
    error,text_error:runtime.Allocator_Error
    list.names,error=make([]string,len(names),allocator)
    list.text,text_error=make([]u8,bytes,allocator)
    if error!=nil || text_error!=nil {names_list_free(list,allocator);return {},false}
    at:=0
    for name,i in names {
        copy(list.text[at:],name)
        list.names[i]=string(list.text[at:][:len(name)])
        at+=len(name)
    }
    return list,true
}

// Adds the names of a kind a file has, read once for its content.
@(private)
names_file :: proc(m:^Animation_Names_Made,a:^host.Assets,record:^asset.Registry_File,kind:Names_Kind,names:^[dynamic]string) {
    takes:bool
    switch kind {
    case .Action:                         takes=record.kind==anim.CHARACTER_KIND || record.kind==asset.KIND_ANIMATION
    case .Clip,.Marker,.Span:             takes=record.kind==asset.KIND_ANIMATION
    case .Bone,.Bone_Name,.Socket,.Point: takes=record.kind==asset.KIND_SKELETON
    }
    if !takes {return}
    if m==nil {names_read(a,record,kind,names);return}
    key:=base.hash_combine(base.hash_combine(record.content_hash,record.id[0]~record.id[1]),u64(kind)+1)
    if list,read:=m.files[key];read {append(names,..list.names);return}
    first:=len(names)
    names_read(a,record,kind,names)
    if m.files==nil {m.files=make(map[u64]Names_List,m.allocator)}
    if len(m.files)>=NAMES_FILES {
        for _,list in m.files {names_list_free(list,m.allocator)}
        clear(&m.files)
    }
    if list,ok:=names_kept(names[first:],m.allocator);ok {m.files[key]=list}
}

@(private)
character_plays :: proc(a:^host.Assets,animation:base.Asset_Id) -> bool {
    for file in asset.registry_dependents(&a.registry,animation) {if a.registry.files[file].kind==anim.CHARACTER_KIND {return true}}
    return false
}

@(private)
names_read :: proc(a:^host.Assets,record:^asset.Registry_File,kind:Names_Kind,names:^[dynamic]string) {
    add :: proc(names:^[dynamic]string,text:[]u8) {append(names,strings.clone(base.text_get(text),context.temp_allocator))}
    file:asset.Asset
    if host.assets_file(a,record.id,record.kind,&file)!=.None {return}
    defer asset.asset_close(&file)
    switch record.kind {
    case anim.CHARACTER_KIND:
        set,error:=anim.character_view(&file,&a.types)
        if error!=.None {return}
        for &action in set.actions.actions {add(names,action.name[:])}
    case asset.KIND_ANIMATION:
        view,error:=asset.animation_view(&file,&a.types)
        if error!=.None {return}
        #partial switch kind {
        case .Clip,.Action: for &clip in view.clips {add(names,clip.name[:])}
        case: for &marker in view.markers {if kind==.Marker || marker.duration>0 {add(names,marker.name[:])}}
        }
    case asset.KIND_SKELETON:
        view,error:=asset.skeleton_view(&file,&a.types)
        if error!=.None {return}
        if kind==.Socket || kind==.Point {for &socket in view.sockets {add(names,socket.name[:])}}
        if kind==.Socket {return}
        for part in view.body_parts {
            label:=anim.bone_ref_part(part.part)
            add(names,label.path[:])
        }
        for &bone in view.bones {
            if kind==.Bone {add(names,bone.path[:])} else {add(names,bone.name[:])}
        }
    }
}
