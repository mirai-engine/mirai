package online

import "core:mem"
import "core:slice"
import "mirai:kai"
import "mirai:kai/remote"
import "mirai:store"

// Asks, before anything is built or sent, whether this device may publish a game
// whose packages take size bytes in all. No_Space says why in l.why.
release_room :: proc(l:^remote.Session,game:Game_Id,size:i64) -> kai.Error {
    if game=={} || size<=0 {return .Invalid_Argument}
    q:struct #packed {game:Game_Id,size:i64le}={game,i64le(size)}
    return release_write(l,.Release_Room,mem.ptr_to_bytes(&q))
}

@(private)
release_write :: proc(l:^remote.Session,kind:Msg,body:[]u8=nil,more:[]u8=nil) -> kai.Error {
    id:=ask(l,kind,body,more) or_return
    reply:=remote.answer_wait(l,id) or_return
    if len(reply)!=0 {return remote.session_fail(l,.Corrupt)}
    return .None
}

// Publishes m, whose folders are in s but for those an earlier release of the game
// has too: sends the chunks of them the server lacks and then the manifest.
release_publish :: proc(l:^remote.Session,s:^store.Store,m:^Release_Manifest) -> kai.Error {
    manifest:=release_manifest_encode(m) or_return
    if m.signing_key!=l.identity.key {return .Unauthorized}
    span:=kai.span_make()
    seen:=make(map[store.Hash]struct{},context.temp_allocator)
    chunks:=make([dynamic]store.Hash,context.temp_allocator)
    for &a in m.artifacts[:m.artifact_count] {
        if store.chunk_has(s,a.tree) {kai.tree_chunks(s,&span,a.tree,&seen,&chunks) or_return}
    }
    // What was there may go while the rest is sent: then it is sent again.
    for _ in 0..<3 {
        if len(chunks)>0 {remote.push_release(l,s,chunks[:]) or_return}
        reply:=call(l,.Release_Commit,manifest) or_return
        if len(reply)!=4 {return remote.session_fail(l,.Corrupt)}
        if (^u32le)(raw_data(reply))^==0 {return .None}
    }
    return .Missing
}

@(private)
Release_Query :: struct #packed {
    game:Game_Id,
    id:Release_Id,
}

release_get :: proc(l:^remote.Session,game:Game_Id,id:Release_Id={}) -> (
    manifest:Release_Manifest,error:kai.Error,
) {
    if game=={} {return {},.Invalid_Argument}
    q:=Release_Query{game,id}
    bytes:=call(l,.Release_Resolve,mem.ptr_to_bytes(&q)) or_return
    m,e:=release_manifest_decode(bytes)
    if e==.Version {return {},e}
    if e!=.None {return {},remote.session_fail(l,e)}
    if m.game_id!=game || id!={} && id!=m.release_id {return {},remote.session_fail(l,.Corrupt)}
    return m,.None
}

// Takes a game of this account out of the server, with all its releases. With the
// operator's secret, anyone's, whose id stays barred until allow lifts it.
release_remove :: proc(l:^remote.Session,game:Game_Id,operator:=[32]u8{},allow:=false) -> kai.Error {
    if game=={} {return .Invalid_Argument}
    q:struct #packed {game:Game_Id,operator:[32]u8,allow:u8}={game,operator,u8(allow)}
    return release_write(l,.Release_Remove,mem.ptr_to_bytes(&q))
}

// Brings the chunks at addresses, which are of the files of m for target, into s.
release_get_chunks :: proc(l:^remote.Session,s:^store.Store,m:^Release_Manifest,target:Release_Target,addresses:[]store.Hash) -> kai.Error {
    head:struct #packed {game:Game_Id,id:Release_Id,target:Release_Target}={m.game_id,m.release_id,target}
    door:=remote.Door{kai.Msg(Msg.Release_Get),kai.Msg(Msg.Release_Packed),mem.ptr_to_bytes(&head)}
    lacking:=make([dynamic]store.Hash,context.temp_allocator)
    remote.door_get(l,s,&door,addresses,&lacking) or_return
    return len(lacking)==0?.None:.Missing
}

release_rollback :: proc(l:^remote.Session,game:Game_Id,id:Release_Id) -> kai.Error {
    if game=={} || id=={} {return .Invalid_Argument}
    q:=Release_Query{game,id}
    return release_write(l,.Release_Rollback,mem.ptr_to_bytes(&q))
}

release_list :: proc(l:^remote.Session,game:Game_Id) -> (
    head:Release_Id,ids:[]Release_Id,error:kai.Error,
) {
    if game=={} {return {},nil,.Invalid_Argument}
    g:=game
    reply:=call(l,.Release_List,g[:]) or_return
    r:=kai.Reader{data=reply}
    head=kai.read_value(&r,Release_Id)
    n:=int(kai.read_value(&r,u16le))
    if n<1 || n>RELEASES_MAX {return {},nil,remote.session_fail(l,.Corrupt)}
    out,me:=make([]Release_Id,n,context.temp_allocator)
    if me!=nil {return {},nil,.Out_Of_Memory}
    for &id,i in out {
        id=kai.read_value(&r,Release_Id)
        if id=={} || slice.contains(out[:i],id) {return {},nil,remote.session_fail(l,.Corrupt)}
    }
    if r.short || r.at!=len(reply) || !slice.contains(out,head) {
        return {},nil,remote.session_fail(l,.Corrupt)
    }
    return head,out,.None
}
