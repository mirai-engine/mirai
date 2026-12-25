package anim

import "mirai:core"
import mm "mirai:std/math"
import erender "mirai:engine/render"

// Of worlds that ask no attach.
@(private)
no_sockets :: proc() -> ^core.Table(Attachment_Socket,.Read) {return nil}

// Gives a state built by hand outside a Playback a World pose of its own, in the temp allocator, as
// rig_poses_layout gives one in Rig_Poses: at first its Local pose.
@(private)
test_state_world :: proc(state:^Playing) {
    if state.shared_topology==nil {pose_topology_link(&state.owned_topology)}
    state.world=make([]mm.Transform,state.pose_count,context.temp_allocator)
    copy(state.world,playing_pose(state,.Local))
}

// Moves the topology a state built by hand owns into a shared one with these sockets, as
// skeleton_bind gives a rig of a skeleton asset.
@(private)
test_state_sockets :: proc(state:^Playing,sockets:..Topology_Socket) {
    topology:=new(Skeleton_Topology)
    topology.allocator,topology.refs,topology.data=context.allocator,1,state.owned_topology
    state.owned_topology={}
    append(&topology.sockets,..sockets)
    state.shared_topology=topology
}
