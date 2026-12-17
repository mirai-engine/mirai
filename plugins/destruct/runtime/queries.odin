package destruct

import "mirai:core"
import phys "plugins:physics/runtime"
import "mirai:std/geom"
import mm "mirai:std/math"

// A body of a destructible: the one it was made as (group 0, its own entity), one that came off (the
// entity of its Destructible_Group), or debris (no entity).
Group_Info :: struct {
    group:u32,
    entity:core.Entity,
    body:phys.Body_Handle,
    center:[3]f32,         // world, of mass of its pieces
    rotation:quaternion128, // the axes of the destructible as the body turned them
    linear,angular:[3]f32,  // m/s of its center of mass, rad/s
    awake,debris:bool,
    remaining_ticks:u32,
    expires:bool,
}

// What the queries of the destructibles read, for a step to receive in one parameter.
@(params)
Destruct_View :: struct {
    physics:core.Ref(phys.Physics_State),
    states:^core.Table(Destructible_State,.Read),
    groups:^core.Table(Destructible_Group,.Read),
    cache:core.Ref(Destruct_Cache),
}

// The destructible e is part of: itself, or the one a body that broke off it
// belongs to; none when it is neither.
owner :: proc(v:Destruct_View,e:core.Entity) -> core.Entity {
    if group,has:=core.get(v.groups,e);has {return group.owner}
    return core.has(v.states,e)?e:core.NONE
}

pieces :: proc(v:Destruct_View,e:core.Entity,out:[]phys.Piece_Info) -> int {
    state,has:=core.get(v.states,e)
    return has?phys.breakable_pieces(v.physics,state.handle,out):0
}

// The bodies of a broken destructible as the last tick found them, debris included; its own body alone
// while it is whole. Returns how many there are, which may be more than out holds.
groups :: proc(v:Destruct_View,e:core.Entity,out:[]Group_Info) -> int {
    state,has:=core.get(v.states,e)
    if !has || !phys.breakable_valid(v.physics,state.handle) {return 0}
    fill :: proc(v:Destruct_View,handle:phys.Breakable_Handle,b:Body_Draw,out:[]Group_Info,at:int) -> bool {
        info:=phys.body_info(v.physics,b.body) or_return
        if at<len(out) {
            ticks,expires:=phys.breakable_body_remaining_ticks(v.physics,handle,b.body)
            center:=info.pose.position+mm.quat_rotate(info.pose.rotation,b.center)
            out[at]={b.group,b.entity,b.body,center,info.pose.rotation,info.linear,info.angular,info.awake,b.debris,ticks,expires}
        }
        return true
    }
    entry:=entry_find(v.cache.ptr,e)
    if !state.broken || entry==nil || len(entry.bodies)==0 {
        whole:=Body_Draw{body=phys.breakable_body(v.physics,state.handle),entity=e}
        if info,ok:=phys.body_info(v.physics,whole.body);ok {whole.center=info.center}
        return int(fill(v,state.handle,whole,out,0))
    }
    count:=0
    for b in entry.bodies {
        if fill(v,state.handle,b,out,count) {count+=1}
    }
    return count
}

// Compare per handle after destruct_step, even when no applied event arrived.
// Advance the reader's counter only after it has queued a complete base.
resync_version :: proc(physics:core.Ref(phys.Physics_State),state:Destructible_State) -> u32 {
    return state.lost_applied+phys.breakable_lost_events(physics,state.handle)
}

// What a recording of a destructible keeps: its state, again each time
// state_version changes, with debris, and the poses of its bodies by group.
// state_replay and poses_replay play them back.
state_version :: proc(v:Destruct_View,e:core.Entity) -> u32 {
    state,has:=core.get(v.states,e)
    return has?phys.breakable_state_version(v.physics,state.handle):0
}

state_size :: proc(v:Destruct_View,e:core.Entity) -> int {
    state,has:=core.get(v.states,e)
    return has?phys.breakable_state_size(v.physics,state.handle):0
}

state_write :: proc(v:Destruct_View,e:core.Entity,out:[]u8,debris:=false) -> int {
    state,has:=core.get(v.states,e)
    return has?phys.breakable_state_write(v.physics,state.handle,out,debris):0
}

poses :: proc(v:Destruct_View,e:core.Entity,out:[]Group_Pose) -> int {
    state,has:=core.get(v.states,e)
    return has?phys.breakable_poses(v.physics,state.handle,out):0
}

poses_blend :: phys.breakable_poses_blend

// The geometry of a piece of a destructible, in the frame of its body.
piece_geometry :: proc(cache:core.Ref(Destruct_Cache),e:core.Entity,id:i32,out:^geom.Mesh_Buffer) -> bool {
    if out==nil {return false}
    entry:=entry_find(cache.ptr,e)
    if entry==nil {return false}
    visual,_:=visual_find(cache.ptr,entry,id)
    if visual==nil {return false}
    mesh:=visual_mesh(entry,visual)
    if !geom.mesh_is_valid(mesh) || len(mesh.indices)==0 {return false}
    if reserve(&out.positions,len(mesh.positions))!=nil || reserve(&out.normals,len(mesh.normals))!=nil ||
       reserve(&out.uvs,len(mesh.uvs))!=nil || reserve(&out.colors,len(mesh.colors))!=nil ||
       reserve(&out.indices,len(mesh.indices))!=nil || reserve(&out.materials,len(mesh.materials))!=nil {return false}
    geom.mesh_buffer_clear(out)
    append(&out.positions,..mesh.positions);append(&out.normals,..mesh.normals)
    append(&out.uvs,..mesh.uvs);append(&out.colors,..mesh.colors)
    append(&out.indices,..mesh.indices);append(&out.materials,..mesh.materials)
    return true
}
