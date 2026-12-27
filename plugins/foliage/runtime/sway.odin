package foliage

import "core:hash"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "mirai:core"
import render "mirai:engine/render"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"

// A mesh entity placed by hand that sways in the wind as foliage does: its
// Mesh_Renderer is drawn as an instance of a batch at its place, with the
// hook, the wind, the swaying shadow and the rays at rest of a foliage type of
// the same wind, while the entity is Drawn_Elsewhere. The entity stays what
// it was: its transform, collider and picking are its own, and an outline it
// is given is drawn around its mesh at rest.
@(component,description="Sways the mesh of this entity in the wind as foliage sways: what stands over its origin bends toward the wind by the red of its vertex colors, and its leaves flutter on top by the red and the green. The entity keeps its transform, collider and selection.")
Foliage_Sway :: struct {
    wind:f32 `mirai:"min=0"`,    // how much the wind moves it, as the wind of a foliage type
    flutter:f32 `mirai:"min=0"`, // how much the wind flutters its leaves, as the flutter of a foliage type
}

FOLIAGE_SWAY_DEFAULT :: Foliage_Sway{wind=1}

// m: the side of the squares of the ground whose swaying entities of one look share a batch
SWAY_CELL :: f32(64)
// The scales an instance of a batch holds (a half float along each axis): an
// entity scaled past them, mirrored or flat along an axis is drawn by a batch
// of its own, exactly as its transform says.
SWAY_SCALE_MIN :: f32(1.0/8192)
SWAY_SCALE_MAX :: f32(65504)
// Assets the swaying entities show that changed since a frame, past which every one is looked at.
@(private) SWAY_ASSETS_CHANGED :: 16

// What a swaying entity was drawn with: it is drawn again when any of it changes.
Sway_Key :: struct {
    transform:mm.Transform,
    renderer:render.Mesh_Renderer,
    slots:u64, // hash of its Material_Slots; 0 without them
    mesh:render.Mesh_Handle, // of the renderer, which a reload of its asset changes
    sway:Foliage_Sway,
    values:u64, // hash of its Material_Values; 0 without them
    layers:u32,
    zone:i32,
    hidden:bool,
}

// A swaying entity: the group whose batch draws it, with the handle of that
// batch once it is set; group 0 while it is not drawn (hidden, or its mesh
// not loaded). drawn: it is Drawn_Elsewhere.
Resident_Sway :: struct {
    handle:render.Batch_Handle,
    key:Sway_Key,
    group:u32, // its index in Sway_Groups.items, plus 1
    slot:u32,  // where it is among the members of its group
    pass:u32,  // the Sway_Groups.pass that looked at it last
    drawn:bool,
}

// What the swaying entities of a batch share: what they show and how, the
// wind they sway in, and the square of the ground they stand on. alone: the
// one entity whose transform no instance of a batch holds.
Sway_Group_Key :: struct {
    renderer:render.Mesh_Renderer,
    slots,values:u64,
    mesh:render.Mesh_Handle,
    sway:Foliage_Sway,
    layers:u32,
    zone:i32,
    cell:[2]i32,
    alone:core.Entity,
}

// A batch of swaying entities, an instance each. One entity alone is drawn
// exactly as its transform says, by the basis of its batch, and gives it its
// object id; several are packed as instances. stale: its batch is set again,
// or goes with its last member, at the end of the frame.
Sway_Group :: struct {
    key:Sway_Group_Key,
    hash:u64, // where by_key holds it
    handle:render.Batch_Handle,
    members:[dynamic]core.Entity,
    stale,used:bool,
}

Sway_Groups :: struct {
    items:[dynamic]Sway_Group,
    free:[dynamic]u32,
    by_key:map[u64]u32, // by the hash of its key, the next on a collision
    stale:[dynamic]u32, // the groups whose batch waits to be set
    stale_all:bool,     // stale had no room: every group is looked at
    // The meshes and materials the entities name, loaded or not: a change of
    // the structure of the assets that names none of them is of something
    // else (a piece of terrain). Made again with every look at all of them.
    assets:map[base.Asset_Id]bool,
    instances:[dynamic]render.Batch_Instance, // scratch of a batch
    looked:u64, // counts the entities looked at
    pass:u32,   // counts the frames: an entity several changes reach is looked at once in each
}

Sway_Seen :: struct {sways,meshes,slots,values,worlds,hidden,parents,layers,highlights,outlines:core.Seen}

// The outline instance, of its mesh at rest, of each swaying entity at a
// level that shows (highlight_levels_shown), given to every frame as they
// are and made again only after a batch, a Highlight, an Outline or the
// levels that show changed. Each is of its entity alone, whatever batch
// draws it.
Sway_Outlines :: struct {
    instances:[dynamic]render.Instance_Desc,
    levels:render.Highlight_Levels, // that showed when they were made
    stale:bool,
}

// The mesh entities that sway are drawn by batches they share with those of
// the same look near them, set again where what they show, their place or
// their wind changes; their outline, while they have one, is that of their
// mesh at rest. Only the entities the rows written since reach are looked at.
@(step="late",loops="game editor",stage="end",after="foliage_render")
foliage_sway_render :: proc(
    resident:^Foliage_Resident,sways:^core.Table(Foliage_Sway,.Read),meshes:^core.Table(render.Mesh_Renderer,.Read),slots:^core.Table(render.Material_Slots,.Read),values:^core.Table(render.Material_Values,.Read),
    worlds:^core.Table(core.World_Transform,.Read),hidden:^core.Table(render.Hidden,.Read),parents:^core.Table(core.Parent,.Read),layers:^core.Table(render.Layers,.Read),
    elsewhere:^core.Table(render.Drawn_Elsewhere,.Read),highlights:^core.Table(render.Highlight,.Read),outlines:^core.Table(render.Outline,.Read),hierarchy:core.Ref(core.Hierarchy),
    commands:core.Commands,id:core.World_Id,app:^host.App,problems:^core.Problems,
) {
    if resident==nil || app.renderer==nil || app.assets==nil {return}
    if core.count(sways)==0 && len(resident.sways.entities)==0 {return}
    context.allocator=app.allocator
    resident.app,resident.world=app,id
    forgot:=resident.sway_epoch!=render.batches_epoch(app.renderer)
    if forgot {
        // The renderer forgot every batch: each is made anew.
        for &held in resident.sways.values {held.handle=0}
        for &group,index in resident.sway_groups.items {
            if !group.used {continue}
            group.handle=0
            sway_group_stale(&resident.sway_groups,index)
        }
        resident.sway_epoch=render.batches_epoch(app.renderer)
    }
    t:=Sway_Tables{sways,meshes,slots,values,worlds,hidden,parents,layers,elsewhere}
    sway_sync(resident,t,hierarchy,commands,problems,forgot)
    sway_flush(resident,t,id,problems)
    sway_outlines(resident,highlights,outlines,parents,render.highlight_levels_shown(app.renderer),problems)
    if o:=&resident.sway_outlines;len(o.instances)>0 {render.instance_add(&app.extras,..o.instances[:])}
}

@(private)
Sway_Tables :: struct {
    sways:^core.Table(Foliage_Sway,.Read),
    meshes:^core.Table(render.Mesh_Renderer,.Read),
    slots:^core.Table(render.Material_Slots,.Read),
    values:^core.Table(render.Material_Values,.Read),
    worlds:^core.Table(core.World_Transform,.Read),
    hidden:^core.Table(render.Hidden,.Read),
    parents:^core.Table(core.Parent,.Read),
    layers:^core.Table(render.Layers,.Read),
    elsewhere:^core.Table(render.Drawn_Elsewhere,.Read),
}

// Has each swaying entity in the group its rows say, looking only at those
// the rows written since the last call reach: one whose own Foliage_Sway,
// Mesh_Renderer, Material_Slots, Material_Values, Layers or World_Transform
// changed, those under an entity whose Hidden or Parent did, and those that
// show an asset whose structure changed. all, or a table or the assets that
// did not keep what changed, zones of wind that moved, or a tree that cannot
// be walked: every one is looked at.
@(private)
sway_sync :: proc(resident:^Foliage_Resident,t:Sway_Tables,hierarchy:core.Ref(core.Hierarchy),commands:core.Commands,problems:^core.Problems,all:=false) {
    context.allocator=resident.app.allocator
    a:=resident.app.assets
    s:=&resident.sway_seen
    groups:=&resident.sway_groups
    groups.pass+=1
    cw:=core.changes(t.worlds,&s.worlds)
    cs,cm,cl:=core.changes(t.sways,&s.sways),core.changes(t.meshes,&s.meshes),core.changes(t.slots,&s.slots)
    cv,cy:=core.changes(t.values,&s.values),core.changes(t.layers,&s.layers)
    ch,cp:=core.changes(t.hidden,&s.hidden),core.changes(t.parents,&s.parents)
    full:=all || cw.all || cs.all || cm.all || cl.all || cv.all || cy.all || ch.all || cp.all || resident.sway_zones!=resident.zones_revision
    under:=ch.written || len(ch.gone)>0 || cp.written || len(cp.gone)>0
    full||=under && (hierarchy.ptr==nil || len(hierarchy.cut)>0)
    ids:[SWAY_ASSETS_CHANGED]base.Asset_Id
    count:=0
    if !full && resident.sway_structure!=a.structure {
        changes,complete:=host.assets_structure_changes(a,resident.sway_structure)
        full=!complete
        for change in changes {
            if full {break}
            if change.id=={} || count==len(ids) {
                full=true
            } else if change.id in groups.assets && !slice.contains(ids[:count],change.id) {
                ids[count]=change.id
                count+=1
            }
        }
    }
    resident.sway_structure,resident.sway_zones=a.structure,resident.zones_revision
    if full {
        clear(&groups.assets)
        resident.sway_outlines.stale=true
        for i:=len(resident.sways.entities)-1;i>=0;i-=1 {
            if e:=resident.sways.entities[i];!core.has(t.sways,e) {sway_drop(resident,t,commands,e)}
        }
        for row in 0..<core.count(t.sways) {sway_update(resident,t,commands,core.entity_at(t.sways,row),problems)}
        return
    }
    sway_rows(resident,t,commands,problems,t.sways,cs)
    sway_rows(resident,t,commands,problems,t.meshes,cm)
    sway_rows(resident,t,commands,problems,t.slots,cl)
    sway_rows(resident,t,commands,problems,t.values,cv)
    sway_rows(resident,t,commands,problems,t.layers,cy)
    for row in core.each_changed(t.worlds,&cw) {
        if e:=core.entity_at(t.worlds,row);core.has(t.sways,e) {sway_look(resident,t,commands,e,problems)}
    }
    for e in cw.gone {sway_look(resident,t,commands,e,problems)}
    sway_under(resident,t,hierarchy,commands,problems,t.hidden,ch,false)
    // An Outline above reaches what hangs from it.
    sway_under(resident,t,hierarchy,commands,problems,t.parents,cp,true)
    if count>0 {
        for i:=len(resident.sways.entities)-1;i>=0;i-=1 {
            // Which materials its slots name is not kept: it is looked at.
            key:=&resident.sways.values[i].key
            if key.slots!=0 || slice.contains(ids[:count],key.renderer.mesh) || slice.contains(ids[:count],key.renderer.material) {
                sway_look(resident,t,commands,resident.sways.entities[i],problems)
            }
        }
    }
}

// Looks at an entity if it sways or swayed.
@(private)
sway_look :: proc(resident:^Foliage_Resident,t:Sway_Tables,commands:core.Commands,e:core.Entity,problems:^core.Problems) -> bool {
    held:=core.entity_map_get(&resident.sways,e)
    if held==nil && !core.has(t.sways,e) {return false}
    if held!=nil && held.pass==resident.sway_groups.pass {return true}
    sway_update(resident,t,commands,e,problems)
    return true
}

// Looks at the entities of the rows of a table among its changes, and of those that left it.
@(private)
sway_rows :: proc(resident:^Foliage_Resident,t:Sway_Tables,commands:core.Commands,problems:^core.Problems,table:^core.Table($T,.Read),c:core.Changes) {
    c:=c
    for row in core.each_changed(table,&c) {sway_look(resident,t,commands,core.entity_at(table,row),problems)}
    for e in c.gone {sway_look(resident,t,commands,e,problems)}
}

// Looks at what sways under the entities of the rows of a table among its
// changes and of those that left it, themselves among them. outlined: the
// outlines of those are made again.
@(private)
sway_under :: proc(resident:^Foliage_Resident,t:Sway_Tables,h:core.Ref(core.Hierarchy),commands:core.Commands,problems:^core.Problems,table:^core.Table($T,.Read),c:core.Changes,outlined:bool) {
    walk :: proc(resident:^Foliage_Resident,t:Sway_Tables,h:core.Ref(core.Hierarchy),commands:core.Commands,problems:^core.Problems,root:core.Entity,outlined:bool) {
        for at:=root;at!=core.NONE;at=core.subtree_next(h,root,at) {
            if sway_look(resident,t,commands,at,problems) && outlined {resident.sway_outlines.stale=true}
        }
    }
    c:=c
    for row in core.each_changed(table,&c) {walk(resident,t,h,commands,problems,core.entity_at(table,row),outlined)}
    for e in c.gone {walk(resident,t,h,commands,problems,e,outlined)}
}

// Whether an instance of a batch holds a scale: above 0, as a half float keeps it.
@(private)
sway_packs :: proc "contextless" (scale:[3]f32) -> bool {
    for value in scale {
        if !(value>=SWAY_SCALE_MIN && value<=SWAY_SCALE_MAX) {return false}
    }
    return true
}

@(private)
sway_group_hash :: proc "contextless" (k:Sway_Group_Key) -> u64 {
    words:=[?]u64{
        k.renderer.mesh[0],k.renderer.mesh[1],k.renderer.material[0],k.renderer.material[1],u64(k.renderer.shape)|u64(k.renderer.shadows)<<32,
        k.slots,k.values,u64(k.mesh)|u64(k.layers)<<32,u64(transmute(u32)k.sway.wind)|u64(transmute(u32)k.sway.flutter)<<32,
        u64(u32(k.zone)),u64(u32(k.cell.x))|u64(u32(k.cell.y))<<32,u64(k.alone),
    }
    h:=u64(0xcbf29ce484222325)
    for word in words {h=base.hash_mix(h,word)}
    return h
}

// The group of a key, and where by_key holds it or would: -1 without one.
@(private)
sway_group_find :: proc(groups:^Sway_Groups,key:Sway_Group_Key) -> (h:u64,index:int) {
    h=sway_group_hash(key)
    for {
        at,found:=groups.by_key[h]
        if !found {return h,-1}
        if groups.items[at].key==key {return h,int(at)}
        h=base.hash_mix(h,0x9e3779b97f4a7c15)
    }
}

@(private)
sway_group_stale :: proc(groups:^Sway_Groups,index:int) {
    group:=&groups.items[index]
    if group.stale {return}
    group.stale=true
    if _,error:=append(&groups.stale,u32(index));error!=nil {groups.stale_all=true}
}

// Puts an entity in the group of a key, made for the first. False without memory.
@(private)
sway_join :: proc(resident:^Foliage_Resident,e:core.Entity,key:Sway_Group_Key) -> bool {
    groups:=&resident.sway_groups
    h,index:=sway_group_find(groups,key)
    if index<0 {
        if len(groups.free)>0 {
            index=int(pop(&groups.free))
        } else {
            if _,error:=append(&groups.items,Sway_Group{});error!=nil {return false}
            index=len(groups.items)-1
        }
        if _,error:=map_insert(&groups.by_key,h,u32(index));error!=nil {
            if _,kept:=append(&groups.free,u32(index));kept!=nil {groups.items[index]={}}
            return false
        }
        groups.items[index]={key=key,hash=h,used=true,members=make([dynamic]core.Entity,resident.app.allocator)}
    }
    group:=&groups.items[index]
    sway_group_stale(groups,index)
    if _,error:=append(&group.members,e);error!=nil {return false}
    held:=core.entity_map_get(&resident.sways,e)
    held.group,held.slot=u32(index+1),u32(len(group.members)-1)
    return true
}

// Takes an entity out of its group, whose batch is set again without it.
@(private)
sway_leave :: proc(resident:^Foliage_Resident,held:^Resident_Sway) {
    if held.group==0 {return}
    groups:=&resident.sway_groups
    index:=int(held.group-1)
    group:=&groups.items[index]
    last:=len(group.members)-1
    if int(held.slot)!=last {
        moved:=group.members[last]
        group.members[held.slot]=moved
        if other:=core.entity_map_get(&resident.sways,moved);other!=nil {other.slot=held.slot}
    }
    pop(&group.members)
    held.group,held.slot,held.handle=0,0,0
    sway_group_stale(groups,index)
}

// The group of a swaying entity as its rows are now: joined, left for
// another, or left. A world copied with its entities (Play) keeps their
// Drawn_Elsewhere, which this one takes as its own.
@(private)
sway_update :: proc(resident:^Foliage_Resident,t:Sway_Tables,commands:core.Commands,e:core.Entity,problems:^core.Problems) {
    groups:=&resident.sway_groups
    groups.looked+=1
    sway,swaying:=core.get(t.sways,e)
    static,has_mesh:=core.get(t.meshes,e)
    world,placed:=core.get(t.worlds,e)
    if !swaying || !has_mesh || !placed {
        sway_drop(resident,t,commands,e)
        return
    }
    held:=core.entity_map_get(&resident.sways,e)
    if held==nil {
        put,kept:=core.entity_map_put(&resident.sways,e,Resident_Sway{})
        if !kept {
            memory_problem(problems,e,"this Foliage_Sway, which does not sway")
            return
        }
        held=put
    }
    held.pass=groups.pass
    key:=Sway_Key{transform=world.transform,renderer=static,sway=sway,hidden=render.is_hidden(t.hidden,t.parents,e)}
    named:=[2]base.Asset_Id{static.mesh,static.material}
    for id in named {
        if id!={} && id not_in groups.assets {groups.assets[id]=true}
    }
    if given,slotted:=core.get(t.slots,e);slotted {
        key.slots=hash.fnv64a(mem.ptr_to_bytes(&given))|1
        for id in given.materials {
            if id!={} && id not_in groups.assets {groups.assets[id]=true}
        }
    }
    if shown,has_values:=core.get(t.values,e);has_values {key.values=hash.fnv64a(mem.ptr_to_bytes(&shown))|1}
    key.layers=1
    if in_layers,has_layers:=core.get(t.layers,e);has_layers {key.layers=in_layers.mask}
    key.zone=wind_zone_at(resident,world.transform.position)
    known:bool
    key.mesh,known=render.mesh_handle(resident.app.assets,static)
    if !held.drawn {
        if !core.has(t.elsewhere,e) {core.commands_add(commands,e,render.Drawn_Elsewhere{})}
        held.drawn=true
    }
    if held.key==key && (held.group!=0 || key.hidden) {
        // A batch the renderer refused is asked for again.
        if held.group!=0 && held.handle==0 {sway_group_stale(groups,int(held.group-1))}
        return
    }
    resident.sway_outlines.stale=true
    held.key=key
    // A mesh still loading is drawn once the assets say it came.
    if key.hidden || !known {
        sway_leave(resident,held)
        return
    }
    place:=world.transform
    shared:=Sway_Group_Key{
        renderer=static,slots=key.slots,values=key.values,mesh=key.mesh,sway=sway,layers=key.layers,zone=key.zone,
        cell={i32(linalg.floor(place.position.x/SWAY_CELL)),i32(linalg.floor(place.position.z/SWAY_CELL))},
    }
    if !sway_packs(place.scale) {shared.alone=e}
    if held.group!=0 && groups.items[held.group-1].key==shared {
        sway_group_stale(groups,int(held.group-1))
        return
    }
    sway_leave(resident,held)
    if !sway_join(resident,e,shared) {
        held.key={}
        memory_problem(problems,e,"the batch of this Foliage_Sway, which is not drawn")
    }
}

// An entity that no longer sways: it leaves its batch, and its own mesh draws it again.
@(private)
sway_drop :: proc(resident:^Foliage_Resident,t:Sway_Tables,commands:core.Commands,e:core.Entity) {
    held:=core.entity_map_get(&resident.sways,e)
    if held==nil {return}
    sway_leave(resident,held)
    if held.drawn && core.has(t.elsewhere,e) {core.commands_remove(commands,e,render.Drawn_Elsewhere)}
    core.entity_map_remove(&resident.sways,e)
    resident.sway_outlines.stale=true
}

// Sets the batch of each group whose members changed, and lets go of the
// groups left without one. Without a renderer nothing is drawn.
@(private)
sway_flush :: proc(resident:^Foliage_Resident,t:Sway_Tables,id:core.World_Id,problems:^core.Problems) {
    groups:=&resident.sway_groups
    app:=resident.app
    count:=groups.stale_all?len(groups.items):len(groups.stale)
    for k in 0..<count {
        index:=groups.stale_all?k:int(groups.stale[k])
        group:=&groups.items[index]
        if !group.used || !group.stale {continue}
        group.stale=false
        if len(group.members)==0 {
            sway_group_free(resident,index)
            continue
        }
        if app.renderer==nil {continue}
        desc,instances,known:=sway_group_batch(resident,t,group)
        failed:=""
        if known {
            next,error:=render.batch_set(app.renderer,id,group.handle,desc,instances)
            if error=="" {group.handle=next} else {failed=error}
        }
        if !known || failed!="" {
            if group.handle!=0 {render.batch_remove(app.renderer,group.handle)}
            group.handle=0
            if failed!="" {core.report(problems,group.members[0],"foliage.sway","the mesh of this Foliage_Sway is not drawn: %s",failed)}
        }
        for e in group.members {
            if held:=core.entity_map_get(&resident.sways,e);held!=nil {held.handle=group.handle}
        }
    }
    clear(&groups.stale)
    groups.stale_all=false
}

// The batch of a group as its members are: what the first shows, which all
// do, the farthest the hook moves any, and an instance each. One member alone
// is drawn exactly as its transform says: its rotation and scale whole in the
// basis of the batch, not packed in its instance, and the batch gives its
// entity as object id. instances is valid until the next call. False while
// its mesh is not loaded, or without memory.
@(private)
sway_group_batch :: proc(resident:^Foliage_Resident,t:Sway_Tables,group:^Sway_Group) -> (desc:render.Batch_Desc,instances:[]render.Batch_Instance,ok:bool) {
    app:=resident.app
    groups:=&resident.sway_groups
    first:=group.members[0]
    static,_:=core.get(t.meshes,first)
    given,_:=core.get(t.slots,first)
    shown:=render.MATERIAL_VALUES_DEFAULT
    if own,has_values:=core.get(t.values,first);has_values {shown=own}
    desc=render.batch_desc(app.assets,static,shown,given) or_return
    kind:=Look{wind=group.key.sway.wind,flutter=group.key.sway.flutter,casts_shadow=static.shadows}
    desc.flags={.Ray_Visible}
    if static.shadows {desc.flags+={.Casts_Shadow}}
    desc.layers,desc.kind=group.key.layers,.Foliage
    desc.vertex=hook_vertex(kind)
    low,high,bounded:=render.mesh_bounds(app.renderer,desc.mesh)
    alone:=len(group.members)==1
    at:[3]f32
    clear(&groups.instances)
    for e,i in group.members {
        held:=core.entity_map_get(&resident.sways,e)
        if held==nil {continue}
        place:=held.key.transform
        if i==0 {at=place.position}
        if bounded {
            // How high its farthest point stands over its origin in the world,
            // and how far it lies from it: the hook bends what stands over it.
            top,size:=f32(0),f32(0)
            for corner in 0..<8 {
                p:=[3]f32{corner&1!=0?high.x:low.x,corner&2!=0?high.y:low.y,corner&4!=0?high.z:low.z}
                q:=mm.quat_rotate(place.rotation,p*place.scale)
                top,size=max(top,q.y),max(size,linalg.length(q))
            }
            scale:=max(abs(place.scale.x),abs(place.scale.y),abs(place.scale.z),1e-6)
            desc.reach=max(desc.reach,hook_reach(kind,top))
            desc.sway=max(desc.sway,shadow_sway(kind,top/scale,size))
        }
        instance:=render.batch_instance(place.position,1,1)
        if alone {
            desc.object_id=u64(e)
            m:=mm.quat_to_mat3(place.rotation)
            for r in 0..<3 {for c in 0..<3 {desc.basis[r,c]=m[r,c]*place.scale[c]}}
        } else {
            instance=render.batch_instance(place.position,place.rotation,place.scale)
        }
        if _,error:=append(&groups.instances,instance);error!=nil {return}
    }
    if desc.sway>0 {desc.wind=wind_zone_take(resident,group.key.zone,at)}
    return desc,groups.instances[:],true
}

// Lets go of a group without members, and of its batch.
@(private)
sway_group_free :: proc(resident:^Foliage_Resident,index:int) {
    resident.winds_dirty=true
    groups:=&resident.sway_groups
    group:=&groups.items[index]
    if group.handle!=0 && resident.app!=nil {render.batch_remove(resident.app.renderer,group.handle)}
    delete(group.members)
    if at,found:=groups.by_key[group.hash];found && int(at)==index {delete_key(&groups.by_key,group.hash)}
    group^={}
    append(&groups.free,u32(index))
}

// The outlines of the swaying entities at the levels that show, made again
// if anything they show changed: of each entity with a level alone, at its
// own place, whatever group draws it.
@(private)
sway_outlines :: proc(resident:^Foliage_Resident,highlights:^core.Table(render.Highlight,.Read),outlines:^core.Table(render.Outline,.Read),parents:^core.Table(core.Parent,.Read),levels:render.Highlight_Levels,problems:^core.Problems) {
    o:=&resident.sway_outlines
    o.stale|=core.touched(highlights,&resident.sway_seen.highlights) | core.touched(outlines,&resident.sway_seen.outlines) | (levels!=o.levels)
    if !o.stale {return}
    o.stale,o.levels=false,levels
    clear(&o.instances)
    // Without a Highlight or an Outline in the world none has a level.
    if core.count(highlights)==0 && core.count(outlines)==0 {return}
    for e,i in resident.sways.entities {
        held:=resident.sways.values[i]
        if held.group==0 {continue}
        level:=render.instance_outline(highlights,outlines,parents,e)
        if level==0 || int(level) not_in levels {continue}
        instance,ok:=render.mesh_instance(resident.app.assets,held.key.renderer,mm.transform_matrix(held.key.transform))
        if !ok {continue}
        instance.object_id,instance.copy_owner=u64(e),SWAY_OUTLINE_OWNER
        instance.highlight,instance.outline_only,instance.layers=level,true,held.key.layers
        if _,error:=append(&o.instances,instance);error!=nil {
            memory_problem(problems,e,"the outline of this Foliage_Sway")
            o.stale=true
            break
        }
    }
}

SWAY_OUTLINE_OWNER :: u64(0x5357415900000001) // the copy an outline of a swaying entity is drawn as

// Whether a swaying entity sways in a zone of wind.
@(private)
sway_zone_used :: proc(resident:^Foliage_Resident,zone:i32) -> bool {
    for &group in resident.sway_groups.items {
        if group.used && group.handle!=0 && group.key.zone==zone {return true}
    }
    return false
}

sways_free :: proc(resident:^Foliage_Resident) {
    groups:=&resident.sway_groups
    for &group in groups.items {
        if group.handle!=0 && resident.app!=nil {render.batch_remove(resident.app.renderer,group.handle)}
        delete(group.members)
    }
    delete(groups.items);delete(groups.free);delete(groups.by_key);delete(groups.stale);delete(groups.assets);delete(groups.instances)
    groups^={}
    core.entity_map_destroy(&resident.sways)
    delete(resident.sway_outlines.instances)
    resident.sway_outlines={}
}
