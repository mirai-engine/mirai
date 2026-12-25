package anim

import "core:mem"
import "mirai:core"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"

// The longest a socket switch (attach) takes, seconds.
ATTACH_BLEND_MAX :: 0.2

Attachment_Sample :: struct {
    offset:mm.Transform,
    bone:i32,
    valid:bool,
}

Attachment_Binding :: struct {
    entity:core.Entity,
    skeleton:base.Asset_Id,
    stamp:u64 `mirai:"transient"`, // of the row it was bound from, which a replay writes again
    revision,bone,bound:u64,
    asked:u64, // base.name_hash of the Attachment_Socket it is bound by; 0: none
    generation:u32,
    index:int,
    offset:mm.Transform,
    placed:mm.Transform, // where it last put its entity, in the world
    from:mm.Transform,   // where a switch starts: in the world until the first pose after it (from_world), then in the axes of its bone
    blend,blended:f32,   // seconds of the switch and of it gone
    placed_ok,from_world:bool,
    rest_blend:f32,             // Bone_Attachment.blend
    follow_span,follow_bone:u64, // base.name_hash of Bone_Attachment.follow_span and its bone; 0: none
    follow_index:int,            // follow_bone in the pose of the rig; -1: none
    follow:mm.Transform,         // where it holds through the span, in the axes of follow_bone
    following:bool,
    draw_previous,draw_current:Attachment_Sample,
}

// The socket a Bone_Attachment is at instead of its own, as attach asked: a drawn weapon. The end
// that decides the entity says it to the others, and to who joins later.
@(component,life="runtime",replicated,description="The socket attach asked this Bone_Attachment to be at instead of its own.")
Attachment_Socket :: struct {
    socket:[64]u8 `mirai:"text,readonly"`, // empty: back at its own
    blend:f32 `mirai:"readonly,unit=s"`,   // of the switch to it
}

Attach_Request :: struct {
    entity:core.Entity,
    socket:[64]u8,
    blend:f32,
}

// Moves the entity of a Bone_Attachment to socket of the skeleton of its rig (from the hip to the
// hand) over blend seconds, 0 to ATTACH_BLEND_MAX (0: at once), from where it is toward the socket
// as the bone moves; an empty socket takes it back to the bone or socket of its Bone_Attachment,
// which says where it rests. Asking for where it is does nothing, so a game may ask every tick. On
// a client, only for what it decides or what the body it predicts holds: the server says the rest.
attach :: proc(requests:^Animation_Requests,entity:core.Entity,socket:string,blend:f32=0) {
    if requests==nil {return}
    asked:=Attach_Request{entity=entity,blend=blend}
    if len(socket)>=len(asked.socket) {asked.blend=-1} else {base.text_set(asked.socket[:],socket)}
    core.push(&requests.attaches,asked)
}

// Takes the attach requests: the socket each Bone_Attachment is asked to be at. True when one
// changed.
@(private)
attaches_take :: proc(sockets:^core.Table(Attachment_Socket),requests:^Animation_Requests,
    attachments:^core.Table(Bone_Attachment,$A),remotes:^core.Table(core.Remote,.Read),
    hierarchy:core.Ref(core.Hierarchy),playing:bool,problems:^core.Problems) -> (changed:bool) {
    if sockets!=nil {
        for e in sockets.entities[:core.count(sockets)] {
            config,found:=core.get(attachments,e)
            if (!found || !config.enabled) && core.owned(remotes,e) {core.remove(sockets,e);changed=true}
        }
    }
    for asked in core.take(&requests.attaches) {
        if !(asked.blend>=0 && asked.blend<=ATTACH_BLEND_MAX) {
            core.report(problems,asked.entity,"animation.attach","attach was refused: its socket name is longer than 63 bytes or its blend %v is not 0 to %v seconds; ask with a shorter name and a blend in that range",asked.blend,ATTACH_BLEND_MAX)
            continue
        }
        config,found:=core.get(attachments,asked.entity)
        if !found {
            core.report(problems,asked.entity,"animation.attach","attach was asked of an entity without a Bone_Attachment; give it one, or ask for the entity that has it")
            continue
        }
        // What the editor previews does not reach the game.
        if !playing || !config.enabled || sockets==nil {continue}
        if !core.owned(remotes,asked.entity) && remote_above(remotes,hierarchy,config.rig) {continue}
        now,has:=core.peek(sockets,asked.entity)
        if has && now.socket==asked.socket || !has && asked.socket[0]==0 {continue}
        row:=Attachment_Socket{asked.socket,asked.blend}
        if has {
            core.staged(sockets,asked.entity)^=row
        } else if !core.add(sockets,asked.entity,row) {
            memory_problem(problems,asked.entity,"the socket attach asked")
            continue
        }
        changed=true
    }
    return
}

// Whether another end decides an entity or something it hangs from.
@(private)
remote_above :: proc(remotes:^core.Table(core.Remote,.Read),hierarchy:core.Ref(core.Hierarchy),e:core.Entity) -> bool {
    for at:=e;at!=core.NONE;at=core.parent_of(hierarchy,at) {if !core.owned(remotes,at) {return true}}
    return false
}

// Whether an action rig plays is inside a span of that name of its clip, from its Span_Begin to its
// Span_End (a window of the action): what gameplay holds or allows while a swing lasts.
in_span :: proc(actions:core.Ref(Action_Runtime),rig:core.Entity,name:string) -> bool {
    return name!="" && span_open(actions.ptr,rig,base.name_hash(name))
}

@(private)
span_open :: proc(actions:^Action_Runtime,rig:core.Entity,name:u64) -> bool {
    state:=action_state(actions,rig)
    if state==nil || name==0 {return false}
    for &slot in state.slots {if action_window_open(actions,&slot,name) {return true}}
    return false
}

// The offset an attachment takes this tick from the bone it is on: toward its own along a switch,
// which starts where it was. dt: seconds of the tick.
@(private)
attachment_offset :: proc(attachment:^Attachment_Binding,bone:mm.Transform,dt:f32) -> mm.Transform {
    if !(attachment.blended<attachment.blend) {return attachment.offset}
    if attachment.from_world {
        local,ok:=mm.transform_relative(attachment.from,bone)
        if !ok {attachment.blended=attachment.blend;return attachment.offset}
        attachment.from,attachment.from_world=local,false
    }
    attachment.blended=min(attachment.blended+dt,attachment.blend)
    return mm.transform_interpolate(attachment.from,attachment.offset,mm.smoothstep(0,1,attachment.blended/attachment.blend))
}

@(private)
modifier_attachments_prepare :: proc(runtime:^Modifier_Runtime,attachments:^core.Table(Bone_Attachment,$A),
    sockets:^core.Table(Attachment_Socket,$B),
    skeletons:^Skeleton_Assets,playback:^Playback,loaded:^host.Assets,allocator:mem.Allocator,
    problems:^core.Problems) -> bool {
    for &row in runtime.rigs {
        rig:=modifier_view(runtime,&row)
        #reverse for &binding,i in rig.attachments {
            config,found:=core.get(attachments,binding.entity)
            if !found || !config.enabled || config.rig!=rig.entity {
                attachment_remove(runtime,&rig,i)
            }
        }
    }
    for row in 0..<core.count(attachments) {
        entity:=core.entity_at(attachments,row)
        config:=core.at(attachments,row)
        if !config.enabled {continue}
        rig:=modifier_rig(core.ref(runtime),config.rig)
        current:=-1
        if rig.row!=nil {
            for &binding,i in rig.attachments {if binding.entity==entity {current=i;break}}
        }
        shown:=rig_find(playback,config.rig)
        if shown<0 {
            if current>=0 {attachment_remove(runtime,&rig,current)}
            core.report(problems,entity,"animation.attachment_rig",
                "this Bone_Attachment needs a rig that shows a skinned mesh")
            continue
        }
        definition:=skeleton_content(skeletons,loaded,allocator,playback.rigs[shown].skeleton)
        if definition==nil {if current>=0 {attachment_remove(runtime,&rig,current)};continue}
        stamp:=core.stamp(attachments,row)
        asked,switched:=core.peek(sockets,entity)
        at:=base.name_hash(base.text_get(asked.socket[:])) if asked.socket[0]!=0 else 0
        if current>=0 {
            cached:=&rig.attachments[current]
            if cached.stamp==stamp && cached.skeleton==definition.id &&
                cached.revision==definition.revision && cached.asked==at {continue}
        }
        binding:=Attachment_Binding{entity=entity,stamp=stamp,revision=definition.revision,
            skeleton=definition.id,offset=config.offset,index=-1,asked=at,follow_index=-1,
            rest_blend=clamp(config.blend,0,ATTACH_BLEND_MAX) if config.blend>0 else 0}
        if config.follow_span[0]!=0 {
            binding.follow_span=base.name_hash(base.text_get(config.follow_span[:]))
            binding.follow_bone,_=bone_ref_hash(config.follow_bone)
        }
        if current>=0 {
            // A switch starts where it was; bound again for another reason, it goes on.
            was:=rig.attachments[current]
            binding.placed,binding.placed_ok=was.placed,was.placed_ok
            if binding.skeleton==was.skeleton && binding.revision==was.revision {
                binding.draw_current=was.draw_current
            }
            if binding.follow_span==was.follow_span && binding.follow_bone==was.follow_bone {
                binding.follow,binding.following=was.follow,was.following
            }
            if was.asked!=at && switched && asked.blend>0 && was.placed_ok {
                binding.from,binding.from_world,binding.blend=was.placed,true,asked.blend
            } else if was.asked==at {
                binding.from,binding.from_world,binding.blend,binding.blended=was.from,was.from_world,was.blend,was.blended
            }
        }
        if at!=0 {
            for &socket in definition.sockets {
                if socket.name!=asked.socket {continue}
                binding.bone=bone_ref_hash({socket.bone})
                binding.offset=socket.offset
                break
            }
            if binding.bone==0 {
                core.report(problems,entity,"animation.attach_socket",
                    "attach asked for the socket %s, which the skeleton of its rig does not have, so it stays at the bone or socket of its Bone_Attachment; ask for a socket of that skeleton (skeleton.socket.set)",base.text_get(asked.socket[:]))
            }
        }
        if binding.bone==0 && config.bone!={} {
            if config.socket[0]==0 {binding.bone=bone_ref_hash(config.bone)}
        } else if binding.bone==0 {
            for &socket in definition.sockets {
                if socket.name!=config.socket {continue}
                binding.bone=bone_ref_hash({socket.bone})
                binding.offset=mm.transform_compose(socket.offset,config.offset)
                break
            }
        }
        if binding.bone==0 {
            if current>=0 {attachment_remove(runtime,&rig,current)}
            core.report(problems,entity,"animation.attachment_target",
                "this Bone_Attachment needs one valid bone or socket of its rig; set one and clear the other")
            continue
        }
        if current>=0 && binding.rest_blend>0 {
            // Moved to another socket by its component, it switches as attach does.
            was:=rig.attachments[current]
            if was.asked==at && was.placed_ok && (binding.bone!=was.bone || binding.offset!=was.offset) {
                binding.from,binding.from_world,binding.blend,binding.blended=was.placed,true,binding.rest_blend,0
            }
        }
        if rig.row==nil {rig=modifier_view(runtime,modifier_rig_add(runtime,config.rig))}
        if rig.row==nil {return false}
        if current>=0 {rig.attachments[current]=binding}
        else if !attachment_add(runtime,rig.row,binding) {return false}
    }
    return true
}

@(private)
attachment_remove :: proc(runtime:^Modifier_Runtime,rig:^Modifier_View,index:int) {
    last:=len(rig.attachments)-1
    rig.attachments[index]=rig.attachments[last]
    core.pool_resize(&runtime.attachments,&rig.groups.attachments,last)
    rig.attachments=rig.attachments[:last]
}

@(private)
attachment_add :: proc(runtime:^Modifier_Runtime,rig:^Modifier_Rig,binding:Attachment_Binding) -> bool {
    return core.pool_append(&runtime.attachments,&rig.groups.attachments,binding)
}
