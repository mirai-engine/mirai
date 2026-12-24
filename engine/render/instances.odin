package render

import "core:hash"
import "core:mem"
import "mirai:asset"
import "mirai:core"
import "mirai:host"
import mm "mirai:std/math"

// Many copies of the mesh of an entity at the cost of one: its Mesh_Renderer
// drawn at each instance the game gives it, by one batch of the renderer
// (batch_set), with the cull, visibility pass, shadow maps, rays and probe light of
// every batch. The game gives the instances of an entity in its own space
// (instances_set or instances_edit); instances_draw sets its batch again in
// the frames where they, the entity or what it shows changed, and in no
// other. Its Material_Values and Material_Slots apply to every instance, and
// each instance has its own place, turn, scale and tint (batch_color), and
// four numbers of its own the Surface programs of its materials read
// (Mirai_Surface_Context.custom: a tint, a phase, damage, a height). Slots
// that blend (Blend, Additive) are drawn forward, an instance at a time,
// sorted with the other blended surfaces of each view; glass (a blend with
// transmission) is not drawn by a batch.

@(component,description="Draws the Mesh_Renderer of this entity at each instance the game gives it, in place of once at the entity: thousands of copies of one mesh at the cost of one, with their shadows and indirect light. Its Material_Values and Material_Slots apply to every instance.")
Instances :: struct {
    rays:bool, // reflections, the indirect light and the probes meet them; shadows follow Mesh_Renderer.shadows
    fade_distance:f32 `mirai:"min=0,unit=m"`, // from the eye, where they start to fade out
    cull_distance:f32 `mirai:"min=0,unit=m"`, // from the eye, where they are gone; 0: never
    // What the vertex hook of the shaders of the project reads of them
    // (Batch_Desc.vertex), how far it moves a point of an instance at most,
    // which the boxes they are culled by grow by (Batch_Desc.reach), and how
    // far in the space of the mesh it sways a point in the wind, which shadows
    // follow (Batch_Desc.sway). Zero without a hook.
    vertex:[4]f32,
    reach:f32 `mirai:"min=0,unit=m"`,
    sway:f32 `mirai:"min=0,unit=m"`,
}

INSTANCES_DEFAULT :: Instances{rays=true}

// The instances the game gives each entity with Instances, in the space of
// the entity: run-time data, which the scene does not save. Shared: each
// library gives those of its own entities.
@(storage,shared)
Instance_Lists :: struct {
    lists:core.Entity_Map(Instance_Range),
    instances:core.Pool(Batch_Instance),
    colors:core.Pool(u32),
    custom:core.Pool([4]f32),
    revision:u64, // counts the lists given
}

Instance_Range :: struct {
    instances,colors,custom:int,
    revision:u64,
}

// Borrows the buffers until another list changes size.
Instance_List :: struct {
    instances:[]Batch_Instance,
    colors:[]u32,
    custom:[][4]f32,
    revision:u64,
}

@(private)
instances_view :: proc(lists:^Instance_Lists,e:core.Entity) -> Instance_List {
    if lists==nil {return {}}
    row:=core.entity_map_get(&lists.lists,e)
    if row==nil {return {}}
    return {core.pool_items(&lists.instances,row.instances),core.pool_items(&lists.colors,row.colors),
            core.pool_items(&lists.custom,row.custom),row.revision}
}

// Gives an entity its instances, in its own space (batch_instance), what
// each shows of its own (batch_color) or none, and four numbers of each for
// its Surface programs or none: its batch is set again in the frame. A list
// given again within the room it had allocates nothing. False, with what it
// had, for colors or custom numbers that are not one an instance, more than
// BATCH_INDICES_MAX instances, or without memory.
instances_set :: proc(lists:^Instance_Lists,e:core.Entity,instances:[]Batch_Instance,colors:[]u32=nil,custom:[][4]f32=nil) -> bool {
    if lists==nil || len(colors)!=0 && len(colors)!=len(instances) || len(custom)!=0 && len(custom)!=len(instances) || len(instances)>BATCH_INDICES_MAX {return false}
    list:=instances_list(lists,e)
    if list==nil || !core.pool_reserve(&lists.instances,list.instances,len(instances)) ||
        !core.pool_reserve(&lists.colors,list.colors,len(colors)) ||
        !core.pool_reserve(&lists.custom,list.custom,len(custom)) {return false}
    core.pool_resize(&lists.instances,&list.instances,len(instances))
    core.pool_resize(&lists.colors,&list.colors,len(colors))
    core.pool_resize(&lists.custom,&list.custom,len(custom))
    copy(core.pool_items(&lists.instances,list.instances),instances)
    copy(core.pool_items(&lists.colors,list.colors),colors)
    copy(core.pool_items(&lists.custom,list.custom),custom)
    lists.revision+=1
    list.revision=lists.revision
    return true
}

// Edit the current instances in place. To change their count, call instances_set.
instances_edit :: proc(lists:^Instance_Lists,e:core.Entity) -> Instance_List {
    if lists==nil {return {}}
    list:=core.entity_map_get(&lists.lists,e)
    if list==nil {return {}}
    lists.revision+=1
    list.revision=lists.revision
    return instances_view(lists,e)
}

// Takes the instances of an entity away, with their memory: its batch goes in
// the frame. False for an entity without them.
instances_clear :: proc(lists:^Instance_Lists,e:core.Entity) -> bool {
    if lists==nil {return false}
    list:=core.entity_map_get(&lists.lists,e)
    if list==nil {return false}
    core.pool_resize(&lists.instances,&list.instances,0)
    core.pool_resize(&lists.colors,&list.colors,0)
    core.pool_resize(&lists.custom,&list.custom,0)
    core.entity_map_remove(&lists.lists,e)
    lists.revision+=1
    return true
}

// The list of e, made empty when it has none; that of an older entity of its
// index goes first, with its memory.
@(private="file")
instances_list :: proc(lists:^Instance_Lists,e:core.Entity) -> ^Instance_Range {
    if list:=core.entity_map_get(&lists.lists,e);list!=nil {return list}
    if held:=core.entity_map_held(&lists.lists,e);held!=core.NONE {instances_clear(lists,held)}
    list,_:=core.entity_map_put(&lists.lists,e,Instance_Range{})
    return list
}

// Instances given in the space of an entity, in the world: the entity's
// place, turn and scale before their own, into out, which keeps its memory.
// Exact for an entity of one scale on every axis, or for instances turned
// square to its axes. False without memory.
instances_place :: proc(world:mm.Transform,local:[]Batch_Instance,out:^[dynamic]Batch_Instance) -> bool {
    if resize(out,len(local))!=nil {return false}
    if world==mm.TRANSFORM_IDENTITY {
        copy(out[:],local)
        return true
    }
    for given,i in local {
        rotation,scale:=batch_instance_unpack(given)
        out[i]=batch_instance(world.position+mm.quat_rotate(world.rotation,given.position*world.scale),world.rotation*rotation,scale*world.scale)
    }
    return true
}

// The batches of the entities with Instances of a world, by entity: each
// world sets its own and takes them with it when it is freed.
@(storage,life="world_host")
Instances_Drawn :: struct {
    renderer:^Renderer, // that holds its batches
    held:core.Entity_Map(Instances_Held),
    seen:Instances_Seen,
    revision:u64,  // of Instance_Lists when they were drawn
    epoch:u64,     // of the batches of the renderer (batches_epoch)
    structure:u64, // of the assets, when the meshes of the batches were resolved
    placed:[dynamic]Batch_Instance, // scratch: the instances of a batch in the world
}

Instances_Held :: struct {
    handle:Batch_Handle,
    key:Instances_Key, // what its batch was set from; zero: to be set again
    elsewhere:bool,    // the entity was given Drawn_Elsewhere here
}

// What the batch of an entity is made of: another one sets it again.
Instances_Key :: struct {
    transform:mm.Transform,
    renderer:Mesh_Renderer,
    instances:Instances,
    mesh:Mesh_Handle,
    values,slots:u64, // hashes of its Material_Values and Material_Slots; 0: none
    list:u64,         // revision of its list; 0: none
    layers:u32,
    hidden:bool,
}

Instances_Seen :: struct {instances,meshes,slots,values,worlds,hidden,parents,layers:core.Seen}

instances_drawn_free :: proc(drawn:^Instances_Drawn) {
    if drawn.renderer!=nil {for held in drawn.held.values {if held.handle!=0 {batch_remove(drawn.renderer,held.handle)}}}
    core.entity_map_destroy(&drawn.held)
    delete(drawn.placed)
    drawn^={}
}

// The batches of the entities with Instances as their rows and lists are now:
// those whose entity, look or list changed set again, and those of entities
// that lost them removed. A frame where nothing changed looks at no row.
@(step="late",loops="game editor",stage="end")
instances_draw :: proc(
    drawn:^Instances_Drawn,instances:^core.Table(Instances,.Read),lists:core.Ref(Instance_Lists),
    meshes:^core.Table(Mesh_Renderer,.Read),slots:^core.Table(Material_Slots,.Read),values:^core.Table(Material_Values,.Read),
    worlds:^core.Table(core.World_Transform,.Read),hidden:^core.Table(Hidden,.Read),parents:^core.Table(core.Parent,.Read),
    layers:^core.Table(Layers,.Read),elsewhere:^core.Table(Drawn_Elsewhere,.Read),
    commands:core.Commands,id:core.World_Id,app:^host.App,problems:^core.Problems,
) {
    if drawn==nil || app==nil || app.renderer==nil || app.assets==nil {return}
    if core.count(instances)==0 && len(drawn.held.entities)==0 {return}
    drawn.renderer=app.renderer
    t:=Instances_Tables{instances,lists.ptr,meshes,slots,values,worlds,hidden,parents,layers,elsewhere}
    s:=&drawn.seen
    cw:=core.changes(worlds,&s.worlds)
    revision:=lists.ptr!=nil?lists.ptr.revision:0
    epoch:=batches_epoch(app.renderer)
    full:=cw.all || drawn.epoch!=epoch || drawn.structure!=app.assets.structure || drawn.revision!=revision
    full|=core.touched(instances,&s.instances) | core.touched(meshes,&s.meshes) | core.touched(slots,&s.slots) | core.touched(values,&s.values)
    full|=core.touched(hidden,&s.hidden) | core.touched(parents,&s.parents) | core.touched(layers,&s.layers)
    if drawn.epoch!=epoch {
        // The renderer forgot every batch: each is made anew.
        for &held in drawn.held.values {held.handle,held.key=0,{}}
    }
    drawn.epoch,drawn.structure,drawn.revision=epoch,app.assets.structure,revision
    if full {
        for i:=len(drawn.held.entities)-1;i>=0;i-=1 {
            if e:=drawn.held.entities[i];!core.has(instances,e) {instances_drop(drawn,t,commands,e)}
        }
        for row in 0..<core.count(instances) {instances_update(drawn,t,commands,core.entity_at(instances,row),id,app,problems)}
    } else if cw.written || len(cw.gone)>0 {
        for row in core.each_changed(worlds,&cw) {
            if e:=core.entity_at(worlds,row);core.has(instances,e) {instances_update(drawn,t,commands,e,id,app,problems)}
        }
        for e in cw.gone {if core.entity_map_get(&drawn.held,e)!=nil {instances_update(drawn,t,commands,e,id,app,problems)}}
    }
}

@(private="file")
Instances_Tables :: struct {
    instances:^core.Table(Instances,.Read),
    lists:^Instance_Lists,
    meshes:^core.Table(Mesh_Renderer,.Read),
    slots:^core.Table(Material_Slots,.Read),
    values:^core.Table(Material_Values,.Read),
    worlds:^core.Table(core.World_Transform,.Read),
    hidden:^core.Table(Hidden,.Read),
    parents:^core.Table(core.Parent,.Read),
    layers:^core.Table(Layers,.Read),
    elsewhere:^core.Table(Drawn_Elsewhere,.Read),
}

// The batch of an entity as its rows and list are now: set, set again or removed.
@(private="file")
instances_update :: proc(drawn:^Instances_Drawn,t:Instances_Tables,commands:core.Commands,e:core.Entity,id:core.World_Id,app:^host.App,problems:^core.Problems) {
    given,has:=core.get(t.instances,e)
    static,has_mesh:=core.get(t.meshes,e)
    world,placed:=core.get(t.worlds,e)
    if !has || !has_mesh || !placed {
        instances_drop(drawn,t,commands,e)
        return
    }
    held:=core.entity_map_get(&drawn.held,e)
    if held==nil {
        put,kept:=core.entity_map_put(&drawn.held,e,Instances_Held{})
        if !kept {
            core.report(problems,e,"render.instances","these Instances are not drawn: there is no memory for them; fewer entities with Instances avoid it")
            return
        }
        held=put
    }
    // The batch draws the mesh: the entity is not drawn at its own place.
    if !held.elsewhere && !core.has(t.elsewhere,e) {
        core.commands_add(commands,e,Drawn_Elsewhere{})
        held.elsewhere=true
    }
    list:=instances_view(t.lists,e)
    key:=Instances_Key{transform=world.transform,renderer=static,instances=given,hidden=is_hidden(t.hidden,t.parents,e),layers=1}
    key.list=list.revision
    shown:=MATERIAL_VALUES_DEFAULT
    if own,valued:=core.get(t.values,e);valued {
        shown=own
        key.values=hash.fnv64a(mem.ptr_to_bytes(&shown))|1
        values_lost_report(problems,e,&shown)
    }
    chosen,slotted:=core.get(t.slots,e)
    if slotted {key.slots=hash.fnv64a(mem.ptr_to_bytes(&chosen))|1}
    if in_layers,layered:=core.get(t.layers,e);layered {key.layers=in_layers.mask}
    key.mesh,_=mesh_handle(app.assets,static)
    if held.handle!=0 && held.key==key {return}
    if key.hidden || len(list.instances)==0 {
        if held.handle!=0 {batch_remove(app.renderer,held.handle)}
        held.handle=0
        held.key=key
        return
    }
    desc,known:=batch_desc(app.assets,static,shown,chosen)
    if !known {
        if held.handle!=0 {batch_remove(app.renderer,held.handle)}
        held.handle=0
        // A mesh still loading is drawn once the assets change.
        held.key={}
        return
    }
    if instances_glass(app.assets,static,chosen,desc) {
        core.report(problems,e,"render.instances_glass","a slot of the material of these Instances is glass (a blend with transmission), which the instances of a batch do not draw; give it no transmission, or draw the glass with a Mesh_Renderer per entity")
    }
    desc.flags={}
    if static.shadows {desc.flags+={.Casts_Shadow}}
    if given.rays {desc.flags+={.Ray_Visible}}
    desc.layers,desc.object_id,desc.kind=key.layers,u64(e),.Static
    desc.fade_distance,desc.cull_distance=given.fade_distance,given.cull_distance
    desc.vertex,desc.reach,desc.sway=given.vertex,given.reach,given.sway
    if !instances_place(world.transform,list.instances[:],&drawn.placed) {
        core.report(problems,e,"render.instances","these Instances are not drawn: there is no memory to place them")
        return
    }
    next,error:=batch_set(app.renderer,id,held.handle,desc,drawn.placed[:],list.colors[:],list.custom[:])
    if error!="" {
        if held.handle!=0 {batch_remove(app.renderer,held.handle)}
        held.handle,held.key=0,{}
        core.report(problems,e,"render.instances","these Instances are not drawn: %s",error)
        return
    }
    held.handle,held.key=next,key
}

// An entity that no longer has Instances: its batch goes, and its own mesh draws it again.
@(private="file")
instances_drop :: proc(drawn:^Instances_Drawn,t:Instances_Tables,commands:core.Commands,e:core.Entity) {
    held:=core.entity_map_get(&drawn.held,e)
    if held==nil {return}
    if held.handle!=0 {batch_remove(drawn.renderer,held.handle)}
    if held.elsewhere && core.has(t.elsewhere,e) {core.commands_remove(commands,e,Drawn_Elsewhere)}
    core.entity_map_remove(&drawn.held,e)
}

// Whether a slot a batch of desc draws shows glass (a blended material with
// transmission), which the instances of a batch leave out.
@(private="file")
instances_glass :: proc(a:^host.Assets,static:Mesh_Renderer,slots:Material_Slots,desc:Batch_Desc) -> bool {
    mesh:=static.mesh!={}?host.assets_mesh(a,static.mesh):host.assets_shape(a,static.shape)
    if mesh==nil {return false}
    for slot in 0..<max(int(mesh.slot_count),1) {
        row:=u32(desc.material)
        if mesh.slot_count>0 {
            if desc.slot_materials[slot]>0 {row=desc.slot_materials[slot]-1} else if desc.material==0 {row=host.assets_material_row(a,slot_material(static,slots,mesh,slot))}
        }
        if values:=host.assets_material_values(a,row);asset.alpha_blended(values.alpha_mode) && values.transmission>0 {return true}
    }
    return false
}
