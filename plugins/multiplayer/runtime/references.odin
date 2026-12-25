package multiplayer

import "mirai:core"
import "mirai:engine/scene"
import "mirai:std/base"
import wire "mirai:net"

// An Entity field that names a part of a replicated entity (the mesh of a body, a seat inside its
// prefab) travels as the object the part hangs from and the names of the path down to it, which
// the copies of a prefab or a scene have alike on every end. Its bits:
//
//   63      wire.REFERENCE_NAME
//   56..62  how many parts with the same key come before it, in the order of the tree
//   32..55  the index of the object
//   0..31   its key: a hash of the object and of the names of the path
//
// A part is what hangs from a replicated entity without an object of its own in between.

@(private) REFERENCE_DEPTH :: 16 // levels from the object down to the part
@(private) REFERENCE_TWINS :: 127 // all the bits would read as wire.UNREPLICATED

@(private)
part_name :: proc "contextless" (names:^core.Table(core.Name),e:core.Entity) -> u64 {
    if names==nil {return 0}
    name:=(^core.Name)(core.raw_find(core.raw(names),type_info_of(core.Name),e))
    return name==nil?0:base.name_hash(base.text_get(name.text[:]))
}

// The part of root with a key: part itself, or, for NONE, the one after twin others. before: how
// many with the key come before it in the order of the tree.
@(private)
part_find :: proc(s:^Net_Session,root:core.Entity,object:Object,key:u32,part:core.Entity,twin:int) -> (found:core.Entity,before:int) {
    h:=core.ref(core.world_storage_of(s.world,core.Hierarchy))
    names:=core.world_table_of(s.world,core.Name)
    keys:[REFERENCE_DEPTH+1]u64
    keys[0]=u64(object)
    at,depth,enter:=root,0,true
    for {
        next:=core.first_child(h,at) if enter && depth<REFERENCE_DEPTH else core.NONE
        if next!=core.NONE {depth+=1}
        for next==core.NONE {
            if at==root {return core.NONE,before}
            next=core.next_sibling(h,at)
            if next==core.NONE {at=core.parent_of(h,at);depth-=1}
        }
        at=next
        enter=wire.object_of_user(&s.host,u64(at))==0
        if !enter {continue}
        keys[depth]=base.hash_combine(keys[depth-1],part_name(names,at))
        if u32(keys[depth])!=key {continue}
        if at==part || part==core.NONE && before==twin {return at,before}
        before+=1
    }
}

// wire.References.name: what an entity without an object travels as.
@(private)
reference_name :: proc(data:rawptr,user:u64) -> u64 {
    s:=(^Net_Session)(data)
    e:=core.Entity(user)
    if s.world.data==nil || !core.alive(core.world_entities(s.world),e) {return wire.UNREPLICATED}
    h:=core.ref(core.world_storage_of(s.world,core.Hierarchy))
    path:[REFERENCE_DEPTH]core.Entity
    count,root,object:=0,e,Object(0)
    for object==0 {
        if count==len(path) {return wire.UNREPLICATED}
        path[count]=root
        count+=1
        root=core.parent_of(h,root)
        if root==core.NONE {return wire.UNREPLICATED}
        object=wire.object_of_user(&s.host,u64(root))
    }
    names:=core.world_table_of(s.world,core.Name)
    key:=u64(object)
    #reverse for part in path[:count] {key=base.hash_combine(key,part_name(names,part))}
    found,twin:=part_find(s,root,object,u32(key),e,-1)
    index:=object_index(object)
    if found!=e || twin>=REFERENCE_TWINS || index>=1<<24 {return wire.UNREPLICATED}
    return wire.REFERENCE_NAME|u64(twin)<<56|u64(index)<<32|u64(u32(key))
}

// wire.References.user: the entity a name is of here; 0 while there is none.
@(private)
reference_user :: proc(data:rawptr,name:u64) -> u64 {
    s:=(^Net_Session)(data)
    if s.world.data==nil {return 0}
    index,object:=int(name>>32&0xffffff),Object(0)
    if s.mode==.Server {
        if index<len(s.server.objects) {object=s.server.objects[index].object}
    } else if index<len(s.client.replicas) {object=s.client.replicas[index].object}
    root:=core.Entity(wire.object_user(&s.host,object)) if object!=0 else core.NONE
    if root==core.NONE {return 0}
    part,_:=part_find(s,root,object,u32(name),core.NONE,int(name>>56&0x7f))
    return u64(part)
}

// Whether a component of an entity stays as this end has it, but for what mask can still write:
// each field that names what the other end could not say, or a part this end does not find, names
// here something alive without an object, as its own prefab or scene placed it. One that names an
// object, or nothing, is of something else.
@(private)
references_kept :: proc(s:^Net_Session,w:core.World_Ref,command:^wire.Command,fragment:int,row:rawptr,pending:u64) -> bool {
    es:=core.world_entities(w)
    for &leaf in s.protocol.types[command.type].leaves {
        if leaf.kind!=.Object || int(leaf.fragment)!=fragment || pending&(u64(1)<<leaf.bit)==0 {continue}
        value:=u64(command.words[leaf.word])|u64(command.words[leaf.word+1])<<32
        here:=(^core.Entity)(uintptr(row)+uintptr(leaf.source))^
        if value==0 || wire.object_user_named(&s.host,value) {continue}
        if value&wire.REFERENCE_NAME==0 || !core.alive(es,here) || wire.object_of_user(&s.host,u64(here))!=0 {return false}
    }
    return true
}

// Server: a component names an entity no client can know: one made in play that neither replicates
// nor hangs from what does. What the scene brought the clients have from their own copy of it.
@(private)
references_check :: proc(s:^Net_Session,w:core.World_Ref,objects:^core.Table(Replicate),e:core.Entity,type:wire.Type_Id,fragment:int,name:string,value:rawptr) {
    if !s.follows {return}
    es:=core.world_entities(w)
    hierarchy:=core.ref(core.world_storage_of(w,core.Hierarchy))
    members:=core.world_table_of(w,scene.Section_Member)
    for &leaf in s.protocol.types[type].leaves {
        if leaf.kind!=.Object || int(leaf.fragment)!=fragment {continue}
        named:=(^core.Entity)(uintptr(value)+uintptr(leaf.source))^
        if named==core.NONE || !core.alive(es,named) || wire.object_of_user(&s.host,u64(named))!=0 || replicated(w,objects,named) {continue}
        if core.entity_map_get(&s.server.root,named)!=nil || members!=nil && core.raw_row(core.raw(members),named)>=0 {continue}
        if replicated_ancestor(w,hierarchy,objects,named)!=core.NONE {continue}
        core.report(s.problems,e,"net.reference","its %s names entity %v, which was made in play and the clients cannot tell: neither it nor what it hangs from has Replicate, so each keeps what its own copy of the prefab names there, or lacks the component; give Replicate to that entity or to one above it",name,named)
        return
    }
}
