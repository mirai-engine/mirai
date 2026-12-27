package vfx

import "mirai:core"
import erender "mirai:engine/render"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"
import "plugins:vfx/runtime/effect"

// What an emitter reads besides its values: the surface its Surface shape
// starts particles on, and the resources its Vfx
// program declares (`//! resource name kind`), in rows the GPU finds through the emitter (its
// shape first, then those of its program in their order). A surface is the
// mesh an entity draws in the frame, as the renderer has it: a skin moves its
// triangles, and a particle that keeps one follows it.

RESOURCES :: erender.PROGRAM_RESOURCES
RESOURCE_ROWS :: 1+RESOURCES

@(component,description="The entity whose mesh a Surface emitter samples.")
Particle_Bindings :: struct {
    surface:core.Entity,
}

// One inline binding of a named Vfx program resource (`//! resource name kind`)
// to an entity or a world grid on a Particle_Emitter.
Binding :: struct {
    resource:[32]u8 `mirai:"text"`,
    entity:core.Entity,
    grid:[GRID_NAME_BYTES]u8 `mirai:"text"`,
}

// Sets or updates the inline binding for `resource` on `emitter`. False when
// `resource` is empty or all RESOURCES slots are occupied by other names.
binding_set :: proc(emitter:^Particle_Emitter,resource:string,entity:core.Entity=core.NONE,grid:string="") -> bool {
    if emitter==nil || resource=="" {return false}
    want:=base.name_hash(resource)
    free:=-1
    for &b,i in emitter.bindings {
        name:=base.text_get(b.resource[:])
        if name=="" {
            if free<0 {free=i}
            continue
        }
        if base.name_hash(name)==want {
            base.text_set(b.resource[:],resource)
            b.entity=entity
            base.text_set(b.grid[:],grid)
            return true
        }
    }
    if free<0 {return false}
    b:=&emitter.bindings[free]
    b^={}
    base.text_set(b.resource[:],resource)
    b.entity=entity
    base.text_set(b.grid[:],grid)
    return true
}

// Clears the inline binding for `resource` on `emitter`.
binding_clear :: proc(emitter:^Particle_Emitter,resource:string) {
    if emitter==nil || resource=="" {return}
    want:=base.name_hash(resource)
    for &b in emitter.bindings {
        name:=base.text_get(b.resource[:])
        if name!="" && base.name_hash(name)==want {b={}}
    }
}

// Looks up an inline binding on `emitter` by resource name hash. Reports
// vfx.binding if duplicate slots name the same resource.
binding_find :: proc(emitter:^Particle_Emitter,name_hash:u64,owner:core.Entity=core.NONE,problems:^core.Problems=nil) -> (found:Binding,ok:bool) {
    if emitter==nil || name_hash==0 {return}
    for &b in emitter.bindings {
        if b.resource[0]==0 {continue}
        name:=base.text_get(b.resource[:])
        if name=="" || base.name_hash(name)!=name_hash {continue}
        if ok {
            if problems!=nil {core.report(problems,owner,"vfx.binding","give emitter %v one binding for %s",owner,name)}
            continue
        }
        found,ok=b,true
    }
    return
}

Resource_Kind :: enum u32 {None,Surface,Channel,Grid,Bones,Transform}

// A resource of an emitter in a frame.
Resource_Desc :: struct {
    kind:Resource_Kind,
    mesh:erender.Mesh_Handle,       // a surface: the mesh of the scene it is
    pose_slot:u32,                  // a surface: its Gpu_Pose word in indices when posed is true
    posed:bool,                     // false: static mesh (max(u32) on GPU); zero-init safe
    triangles:u32,                  // and its triangles
    first,count:u32,                // a channel: its births among those of the frame; a grid: which of the world; bones: in Particle_Sync.bones
    transform,previous:mm.Mat4,     // where it is this frame, and the frame before
}

// A resource the program of an effect declares.
Resource_Need :: struct {
    name:u64, // base.name_hash of its name
    kind:Resource_Kind,
    channel:core.Birth_Channel, // a channel: the one of its name
}

// shaders/particles.slang: Particle_Resource.
Gpu_Resource :: struct {
    head:[4]u32, // kind; a surface: mesh, first triangle in the surfaces, triangles; a channel: 0, first birth, births; a grid: bytes to its row; bones: bytes to the first, 0, bones; transform: 0
    world,previous:[3][4]f32,
    extra:[4]u32, // x: pose_slot word in indices (max(u32) = static)
}
#assert(size_of(Gpu_Resource)==128)

// The resources an emitter reads in this frame: the surface of its shape and
// those its program needs, from what the entity binds inline on Particle_Emitter
// or, bound to nothing, from the entity they can only mean.
// A resource without a source has kind None: the program reads nothing from it.
@(private)
emitter_resources :: proc(
    sync:^Particle_Sync,shown:^Emitter_Shown,emitter:^Particle_Emitter,bindings:^Particle_Bindings,
    e:core.Entity,extras:[]erender.Instance_Desc,drawn:^erender.Render_Sync,meshes:^core.Table(erender.Mesh_Renderer,.Read),worlds:^core.Table(core.World_Transform,.Read),id:core.World_Id,frame:core.Frame_Time,assets:^host.Assets,renderer:^erender.Renderer,problems:^core.Problems=nil,
    hierarchy:core.Ref(core.Hierarchy)={},names:^core.Table(core.Name,.Read)=nil,
) -> (resources:[RESOURCE_ROWS]Resource_Desc) {
    // The surface of an entity, or without one named, of the nearest of the
    // emitter and those it hangs from that draws one.
    surface :: proc(source,e:core.Entity,hierarchy:core.Ref(core.Hierarchy),sync:^Particle_Sync,extras:[]erender.Instance_Desc,drawn:^erender.Render_Sync,meshes:^core.Table(erender.Mesh_Renderer,.Read),worlds:^core.Table(core.World_Transform,.Read),id:core.World_Id,assets:^host.Assets,renderer:^erender.Renderer) -> (found:Resource_Desc) {
        if source!=core.NONE {return entity_surface(sync,extras,drawn,meshes,worlds,id,assets,renderer,source)}
        for at:=e;at!=core.NONE && found.kind==.None;at=core.parent_of(hierarchy,at) {
            found=entity_surface(sync,extras,drawn,meshes,worlds,id,assets,renderer,at)
        }
        return
    }
    shape:=shown.desc.info.shape if shown.desc.spec!=nil else effect.Particle_Shape.Point
    if shape==.Surface {resources[0]=surface(bindings.surface,e,hierarchy,sync,extras,drawn,meshes,worlds,id,assets,renderer)}
    for need,at in shown.needs.resources {
        source,named:=core.NONE,""
        if bound,found:=binding_find(emitter,need.name,e,problems);found {
            source,named=bound.entity,base.text_get(bound.grid[:])
        }
        // A grid: that of the entity the emitter binds, or of the name it binds; else, the
        // first its stages go over, that of its own entity, and that of the world of its name.
        if need.kind==.Grid {
            grid:=-1
            switch {
            case source!=core.NONE: grid=grid_of_entity(&sync.grids,source)
            case named!="": grid=grid_find(&sync.grids,base.name_hash(named))
            case:
                if first_over(&shown.needs)==at {grid=grid_of_entity(&sync.grids,e)}
                if grid<0 {grid=grid_find(&sync.grids,need.name)}
            }
            if grid>=0 {resources[1+at]={kind=.Grid,first=u32(grid)}}
            continue
        }
        // A channel: the births of the channel of its name in this frame.
        if need.kind==.Channel {
            resources[1+at].kind=.Channel
            for region in sync.regions {
                if region.name==need.channel {resources[1+at].first,resources[1+at].count=region.first,region.count}
            }
            continue
        }
        // One bound to nothing: the entity of its name around the emitter, if there is one.
        if source==core.NONE && need.kind!=.None {source=resource_named(hierarchy,names,e,need.name)}
        if need.kind==.Bones {
            for near:=source if source!=core.NONE else e;near!=core.NONE && resources[1+at].kind==.None;near=core.parent_of(hierarchy,near) {
                resources[1+at]=bones_resource(sync,extras,drawn,meshes,id,assets,renderer,near,shown.resource_previous[1+at],shown.resource_placed[1+at])
                if source!=core.NONE {break}
            }
            continue
        }
        if need.kind==.Transform && source!=core.NONE {
            if world,placed:=core.get(worlds,source);placed {
                pose:=erender.drawn_transform(world,frame) if shown.resource_placed[1+at] else world.transform
                resources[1+at]={kind=.Transform,transform=mm.transform_matrix(pose)}
            }
            continue
        }
        if need.kind==.Surface {resources[1+at]=surface(source,e,hierarchy,sync,extras,drawn,meshes,worlds,id,assets,renderer)}
    }
    // Where each was the frame before: the first frame, where it is.
    for &resource,row in resources {
        if resource.kind!=.Surface && resource.kind!=.Transform && resource.kind!=.Bones {shown.resource_placed[row]=false;continue}
        resource.previous=shown.resource_previous[row] if shown.resource_placed[row] else resource.transform
        shown.resource_previous[row],shown.resource_placed[row]=resource.transform,true
    }
    return
}

// The entity a resource names by its own name ("Muzzle Tip" is muzzle_tip): the
// only one of that name under the emitter, else under what it hangs from, and so
// on up. NONE when two there have it, or none among the NAMED_SEEN nearest.
NAMED_SEEN :: 256
@(private)
resource_named :: proc "contextless" (hierarchy:core.Ref(core.Hierarchy),names:^core.Table(core.Name,.Read),e:core.Entity,name:u64) -> core.Entity {
    if names==nil {return core.NONE}
    seen,below:=0,core.NONE
    for root:=e;root!=core.NONE;root=core.parent_of(hierarchy,root) {
        found:=core.NONE
        for at:=root;at!=core.NONE; {
            if seen+=1;seen>NAMED_SEEN {return core.NONE}
            // The emitter means another, and the branch the search came up from had none.
            searched:=at==below
            if row:=core.row_of(names,at);row>=0 && !searched && at!=e {
                text:=names.values[row].text
                for &c in text {
                    if c>='A' && c<='Z' {c+='a'-'A'} else if c==' ' {c='_'}
                }
                if base.name_hash(base.text_get(text[:]))==name {
                    if found!=core.NONE {return core.NONE}
                    found=at
                }
            }
            at=core.subtree_next(hierarchy,root,at,!searched)
        }
        if found!=core.NONE {return found}
        below=root
    }
    return core.NONE
}

// The first grid resource the stages of a program go over; -1: none.
@(private)
first_over :: proc "contextless" (needs:^Program_Needs) -> int {
    first:=-1
    for stage in needs.stages {
        if stage.kind==.Cells && (first<0 || int(stage.over)<first) {first=int(stage.over)}
    }
    return first
}

// The mesh, pose handle and world transform an entity draws in the frame, from
// extras or the renderer's scene instances. False when not drawn in this world.
@(private)
entity_drawn_pose :: proc(sync:^Particle_Sync,extras:[]erender.Instance_Desc,drawn:^erender.Render_Sync,id:core.World_Id,renderer:^erender.Renderer,e:core.Entity) -> (mesh:erender.Mesh_Handle,pose:erender.Pose_Handle,transform:mm.Mat4,ok:bool) {
    if drawn==nil || drawn.world!=id {return}
    if sync.surface_frame!=sync.frame {
        clear(&sync.surface_extras)
        for &extra,i in extras {
            if extra.replace_source && extra.object_id!=0 {
                if _,err:=map_insert(&sync.surface_extras,extra.object_id,i);err!=nil {
                    break
                }
            }
        }
        sync.surface_frame=sync.frame
    }
    if i,found:=sync.surface_extras[u64(e)];found {
        extra:=&extras[i]
        return extra.mesh,extra.pose,extra.transform,true
    }
    if at:=core.entity_map_index(&drawn.drawn,e);at>=0 {
        if m,tr,held:=erender.instance_placed(renderer,at);held {
            return m,erender.instance_pose(renderer,at),tr,true
        }
    }
    return
}

// The surface an entity draws in the frame: the mesh a visual instance draws
// in its place, or that of its own instance (its pose, when a library poses
// it), where the renderer draws it. Without the scene of its world in the
// renderer, its Mesh_Renderer where it is.
@(private)
entity_surface :: proc(sync:^Particle_Sync,extras:[]erender.Instance_Desc,drawn:^erender.Render_Sync,meshes:^core.Table(erender.Mesh_Renderer,$A),worlds:^core.Table(core.World_Transform,$B),id:core.World_Id,assets:^host.Assets,renderer:^erender.Renderer,e:core.Entity) -> (result:Resource_Desc) {
    if mesh,pose,transform,ok:=entity_drawn_pose(sync,extras,drawn,id,renderer,e);ok {
        return surface_of(renderer,mesh,pose,transform)
    }
    shown,has_mesh:=core.get(meshes,e)
    world,placed:=core.get(worlds,e)
    if !has_mesh || !placed {return}
    entry:=shown.mesh!={}?host.assets_mesh(assets,shown.mesh):host.assets_shape(assets,shown.shape)
    if entry==nil {return}
    return surface_of(renderer,entry.handle,0,mm.transform_matrix(world.transform))
}

@(private)
surface_of :: proc(renderer:^erender.Renderer,mesh:erender.Mesh_Handle,pose:erender.Pose_Handle,transform:mm.Mat4) -> (result:Resource_Desc) {
    count,ok:=erender.mesh_primitive_count(renderer,mesh)
    if !ok || count==0 {return}
    word:=erender.pose_header_word(renderer,pose)
    if pose!=0 && word!=max(u32) {erender.pose_mark_external_read(renderer,pose)}
    return {kind=.Surface,mesh=mesh,pose_slot=word,posed=word!=max(u32),triangles=count,transform=transform}
}

// The surface sampling data of a world: static alias columns and posed area sums.
Surfaces :: struct {
    entries:[dynamic]Surface_Entry,
    capacity:u32,      // words of the buffer
    used:u32,          // words the entries take
}

Surface_Entry :: struct {
    mesh:erender.Mesh_Handle,
    pose_slot:u32,
    first,count:u32,
    alias:[]Surface_Alias,
    revision:u64,
    built:bool,
    frame:u64,        // the last frame of the pool that read it
}

SURFACES_MIN :: 1<<16

surfaces_free :: proc(s:^Surfaces) {
    for entry in s.entries {delete(entry.alias,s.entries.allocator)}
    delete(s.entries)
    s^={}
}


@(private)
surface_find :: proc(s:^Surfaces,mesh:erender.Mesh_Handle,pose_slot,count:u32) -> ^Surface_Entry {
    for &entry in s.entries {
        if entry.mesh==mesh && entry.pose_slot==pose_slot && entry.count==count {return &entry}
    }
    return nil
}

@(private)
surface_words :: proc "contextless" (pose_slot,count:u32) -> u32 {
    return count*2 if pose_slot==max(u32) else count
}

// Reserves a surface before packing any rows that name the layout.
@(private)
surface_place :: proc(s:^Surfaces,mesh:erender.Mesh_Handle,pose_slot,count:u32,frame:u64) {
    // The shader addresses the world buffer in bytes with a u32.
    MAX_WORDS :: 1<<29
    if count==0 || count>MAX_WORDS/2 {return}
    if entry:=surface_find(s,mesh,pose_slot,count);entry!=nil {entry.frame=frame;return}
    words:=surface_words(pose_slot,count)
    if s.used+words>s.capacity {
        kept:=0
        s.used=0
        for entry in s.entries {
            if entry.frame+2<frame {delete(entry.alias,s.entries.allocator);continue}
            s.entries[kept]=entry
            if s.entries[kept].first!=s.used {
                s.entries[kept].first,s.entries[kept].built=s.used,false
            }
            s.used+=surface_words(entry.pose_slot,entry.count)
            kept+=1
        }
        base.truncate(&s.entries,kept)
        need:=s.used+words
        if need>MAX_WORDS {return}
        if need>s.capacity {
            capacity:=max(s.capacity,SURFACES_MIN)
            for capacity<need {capacity*=2}
            s.capacity=capacity
        }
    }
    if _,error:=append(&s.entries,Surface_Entry{mesh=mesh,pose_slot=pose_slot,first=s.used,count=count,frame=frame});error!=nil {return}
    s.used+=words
}
