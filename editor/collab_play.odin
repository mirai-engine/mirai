package editor

import "core:os"
import "mirai:asset"
import wire "mirai:net"
import "mirai:std/serial"
import "mirai:transport"

@(private)
collab_host_seen :: proc(st:^Collab_State) -> bool {
    if st==nil || st.role!=.Guest || st.phase!=.Joined {return false}
    host:=&st.peers[0]
    return host.used && host.has_pose && collab_now(st)-host.seen<=COLLAB_PRESENCE_SEEN
}

// A guest: whether it is in a session, and whether it hears the host now.
collab_host_heard :: proc(s:^Session) -> (joined,heard:bool) {
    st:=collab_state(s)
    return st!=nil && st.role==.Guest && st.phase==.Joined,collab_host_seen(st)
}

// What this editor tells its guests of the game of a plugin it serves (Play_Provider.offer); 0: none.
@(private)
collab_offer :: proc(s:^Session,out:[]u8) -> int {
    p:=providers(s)
    if !p.plays || p.play.offer==nil {return 0}
    return clamp(p.play.offer(s,out),0,len(out))
}

// The host's game offer, and where this guest reaches the host: nowhere while
// the server relays. The offer is borrowed until the next update.
collab_host_offer :: proc(s:^Session) -> (offer:[]u8,at:transport.Address,ok:bool) {
    st:=collab_state(s)
    // The game runs the host's build: a guest still building it cannot join.
    if !collab_host_seen(st) || !st.peers[0].serving || live_waiting(s) {return}
    host:=&st.peers[0]
    if stats,here:=wire.connection_stats(&st.host,host.connection);here && !stats.relayed {at=stats.address}
    return host.offer[:host.offer_size],at,true
}

// Even a guest present at Play needs the host's exact scene id and bytes.
// The edit stream may already be ahead of the game by the time it joins.
collab_play_scene :: proc(s:^Session,game:u32) -> bool {
    st:=collab_state(s)
    if st==nil || st.role!=.Guest || st.phase!=.Joined || game==0 || live_waiting(s) {return false}
    w:serial.Writer
    collab_begin(&w,.Play_Scene_Request,8)
    serial.write_scalar(&w,game)
    collab_queue(&st.peers[0],serial.writer_bytes(&w))
    return true
}

// The Play scene the game on the network runs as its server read it, checked
// as the one a guest receives; the edits since do not reach it.
play_copy_open :: proc(s:^Session,source:^asset.Asset) -> bool {
    data,error:=os.read_entire_file(play_copy_file(s,PLAY_SCENE),context.temp_allocator)
    return error==nil && len(data)>0 && collab_snapshot_open(s,source,data)
}

// An empty reply ends the wait if the game or its file is gone.
@(private)
collab_play_scene_send :: proc(s:^Session,peer:^Collab_Peer,game:u32) {
    p:=providers(s)
    data:[]u8
    if p.plays && p.play.game!=nil && game!=0 && p.play.game(s)==game {
        if bytes,error:=os.read_entire_file(play_copy_file(s,PLAY_SCENE),context.temp_allocator);error==nil {data=bytes}
    }
    w:serial.Writer
    collab_begin(&w,.Play_Scene,len(data)+8)
    serial.write_scalar(&w,game)
    serial.write_bytes(&w,data)
    collab_queue(peer,serial.writer_bytes(&w))
}

@(private)
collab_play_scene_take :: proc(s:^Session,r:^serial.Reader) {
    game:=serial.read_u32(r)
    data:=serial.read_bytes(r,serial.reader_remaining(r))
    p:=providers(s)
    if r.failed || !p.plays || p.play.scene_arrived==nil || !collab_in_game(s) {return}
    source:asset.Asset
    defer asset.asset_close(&source)
    ok:=len(data)>0 && collab_snapshot_open(s,&source,data)
    p.play.scene_arrived(s,game,ok?&source:nil)
}
