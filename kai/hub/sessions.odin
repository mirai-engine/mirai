package hub

import "core:crypto"
import "core:mem"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"

// The live sessions of the editor, as the server knows them: in memory alone,
// each on the slot of the watching connection of its host, so it ends with
// that connection. The server lists them to who has a role of its own in
// their repository, and introduces a guest to the host and the host to the
// guest (Session_Meet) with the addresses each named and the one its UDP came
// from (echo.odin): the session itself goes from one to the other, never
// through the server. Presence is the same memory: a member is online in an
// org while a connection of its device watches the org, however many do.

ECHO_SECONDS :: 15 // a token of the echo answers for this long

// What a slot hosts of a live session, and what its echo saw.
@(private)
Live :: struct {
    repo:kai.Repo_Id,       // of the session it hosts; zero: none
    revision:kai.Revision,  // what the host stands on
    dh:[32]u8,              // the key of its session
    own:[kai.SESSION_CANDIDATES-1]kai.Session_Candidate, // where it says it is reached
    token:[kai.ECHO_TOKEN]u8, // what its datagrams to the echo carry; zero: none
    token_until:time.Tick,
    echoed:kai.Session_Candidate, // where its last datagram came from; port zero: none
}

// Reads the candidates a request names: a count and as many, at most
// SESSION_CANDIDATES-1; false when the body is not that.
@(private)
candidates_read :: proc(r:^kai.Reader,out:^[kai.SESSION_CANDIDATES-1]kai.Session_Candidate) -> bool {
    count:=int(kai.read_value(r,u8))
    if r.short || count>len(out) {return false}
    for k in 0..<count {out[k]=kai.read_value(r,kai.Session_Candidate)}
    return !r.short
}

// Where one end is reached, the best first: its own network when the server
// sees both ends at one address, else what its echo saw; then the rest.
@(private)
candidates_of :: proc(x:^Slot,near:bool) -> (out:[kai.SESSION_CANDIDATES]kai.Session_Candidate,count:int) {
    add :: proc(out:^[kai.SESSION_CANDIDATES]kai.Session_Candidate,count:^int,c:kai.Session_Candidate) {
        if c.port==0 || count^==len(out) {return}
        for k in 0..<count^ {
            if out[k]==c {return}
        }
        out[count^]=c
        count^+=1
    }
    if near {add(&out,&count,x.live.own[0])}
    add(&out,&count,x.live.echoed)
    for c in x.live.own {add(&out,&count,c)}
    return
}

@(private)
candidates_bytes :: proc(w:^kai.Writer,list:[]kai.Session_Candidate) {
    kai.write_value(w,u8(len(list)))
    kai.write_bytes(w,mem.slice_to_bytes(list))
}

// The host whose session ends: those who read its repository are told.
@(private)
live_ended :: proc(sv:^Server,org:kai.Org_Id,repo:kai.Repo_Id) {
    if repo!={} {server_event(sv,org,.Sessions,repo)}
}

// Serves a request about a live session.
@(private)
request_session :: proc(se:^Caller,kind:kai.Msg,id:u32,org:kai.Org_Id,r:^kai.Reader) -> bool {
    sv:=se.sv
    #partial switch kind {
    case .Session_Echo_Token:
        if !whole(r) {return false}
        if x,_:=session_standing(se,org);!x.member {return settle(se,id,.Unauthorized)}
        token:[kai.ECHO_TOKEN]u8
        for token=={} {crypto.rand_bytes(token[:])}
        sync.mutex_lock(&sv.lock)
        live:=&sv.slots[se.slot].live
        live.token,live.token_until,live.echoed=token,time.tick_add(time.tick_now(),ECHO_SECONDS*time.Second),{}
        sync.mutex_unlock(&sv.lock)
        return answer(se,id,token[:])
    case .Session_Open:
        repo:=kai.read_value(r,kai.Repo_Id)
        revision:=kai.read_value(r,kai.Revision)
        dh:=kai.read_value(r,[32]u8)
        own:[kai.SESSION_CANDIDATES-1]kai.Session_Candidate
        if !candidates_read(r,&own) || !whole(r) {return false}
        if repo=={} || revision=={} || dh=={} {return refuse(se,id,.Invalid,"a session names its repository, its revision and its key")}
        o,e:=authority.org_read(sv.backing,org)
        if e!=.None {return settle(se,id,e)}
        if !authority.org_repo_peer(&o,repo,se.key) || authority.org_repo_role(&o,repo,se.key)<.Writer {
            return refuse(se,id,.Unauthorized,"a live session is hosted by who writes in the repository: ask an admin for the role of writer")
        }
        sync.mutex_lock(&sv.lock)
        x:=&sv.slots[se.slot]
        watching:=x.watching && x.watch_org==org
        before:kai.Repo_Id
        if watching {
            before=x.live.repo
            x.live.repo,x.live.revision,x.live.dh,x.live.own=repo,revision,dh,own
        }
        sync.mutex_unlock(&sv.lock)
        if !watching {return refuse(se,id,.Invalid,"a session lives on a connection that watches its org: watch the org first")}
        if before!=repo {live_ended(sv,org,before)}
        server_event(sv,org,.Sessions,repo)
        return answer(se,id)
    case .Session_Close:
        if !whole(r) {return false}
        sync.mutex_lock(&sv.lock)
        x:=&sv.slots[se.slot]
        repo:=x.watch_org==org?x.live.repo:{}
        if repo!={} {x.live.repo,x.live.dh={},{}}
        sync.mutex_unlock(&sv.lock)
        live_ended(sv,org,repo)
        return answer(se,id)
    case .Session_List:
        repo:=kai.read_value(r,kai.Repo_Id)
        if !whole(r) {return false}
        o,e:=authority.org_read(sv.backing,org)
        if e!=.None {return settle(se,id,e)}
        if _,member:=authority.org_role(&o,se.key);!member {return settle(se,id,.Unauthorized)}
        Listed :: struct #packed {repo:kai.Repo_Id,host:kai.Key,revision:kai.Revision}
        list:=make([dynamic]Listed,context.temp_allocator)
        sync.mutex_lock(&sv.lock)
        for &x in sv.slots {
            if len(list)==255 {break}
            if !x.open || !x.watching || x.watch_org!=org || x.c==nil || x.live.repo=={} || repo!={} && x.live.repo!=repo {continue}
            if !authority.org_repo_peer(&o,x.live.repo,se.key) || authority.org_repo_role(&o,x.live.repo,x.c.peer)<.Writer {continue}
            append(&list,Listed{x.live.repo,x.c.peer,x.live.revision})
        }
        sync.mutex_unlock(&sv.lock)
        return answer(se,id,{u8(len(list))},mem.slice_to_bytes(list[:]))
    case .Session_Join:
        repo:=kai.read_value(r,kai.Repo_Id)
        host:=kai.read_value(r,kai.Key)
        dh:=kai.read_value(r,[32]u8)
        own:[kai.SESSION_CANDIDATES-1]kai.Session_Candidate
        if !candidates_read(r,&own) || !whole(r) {return false}
        if dh=={} {return refuse(se,id,.Invalid,"a guest names the key of its session")}
        o,e:=authority.org_read(sv.backing,org)
        if e!=.None {return settle(se,id,e)}
        // Members with a role of their own alone: who reads a public repository as anyone does joins none of its sessions.
        if !authority.org_repo_peer(&o,repo,se.key) {
            return refuse(se,id,.Unauthorized,"the live sessions of a repository are for the members of its org with a role in it: ask an admin for one")
        }
        role:=authority.org_repo_role(&o,repo,se.key)
        out:=kai.writer_make(context.temp_allocator)
        sync.mutex_lock(&sv.lock)
        guest:=&sv.slots[se.slot]
        guest.live.own=own
        found:=false
        for &x in sv.slots {
            if !x.open || !x.watching || x.watch_org!=org || x.c==nil || x.c.peer!=host || x.live.repo!=repo || x.c.peer==se.key {continue}
            if authority.org_repo_role(&o,repo,host)<.Writer {continue}
            near:=x.address==guest.address
            theirs,count:=candidates_of(guest,near)
            meet:=kai.writer_make(context.temp_allocator)
            kai.write_value(&meet,repo)
            kai.write_value(&meet,se.key)
            kai.write_value(&meet,u8(role))
            kai.write_value(&meet,dh)
            candidates_bytes(&meet,theirs[:count])
            if !event_put(&x,org,.Session_Meet,meet.data[:]) {continue}
            ours,n:=candidates_of(&x,near)
            kai.write_value(&out,u8(role))
            kai.write_value(&out,x.live.revision)
            kai.write_value(&out,x.live.dh)
            candidates_bytes(&out,ours[:n])
            found=true
            break
        }
        sync.mutex_unlock(&sv.lock)
        if !found {return refuse(se,id,.Missing,"that member hosts no session of the repository now: it ended, or it was never open")}
        if out.failed {return refuse(se,id,.Failed,"the server ran out of memory: try again later")}
        return answer(se,id,out.data[:])
    }
    return false
}

// --- Presence ---

// Whether a's device may know of b's in o: a member of role Reader or more
// knows every member, one of role None those it works with in a repository
// (as Org_Read shows them).
@(private)
member_knows :: proc(o:^authority.Org,a,b:kai.Key) -> bool {
    role,member:=authority.org_role(o,a)
    if _,other:=authority.org_role(o,b);!member || !other {return false}
    if role>=.Reader || a==b {return true}
    for x in o.repos {
        if authority.org_repo_peer(o,x.id,a) && authority.org_repo_peer(o,x.id,b) {return true}
    }
    return false
}

// The connections of key that watch org now. Under the server's lock.
@(private)
watchers_of :: proc(sv:^Server,org:kai.Org_Id,key:kai.Key) -> (count:int) {
    for &x in sv.slots {
        if x.open && x.watching && x.watch_org==org && x.c!=nil && x.c.peer==key {count+=1}
    }
    return
}

// Tells the watchers of org that know key that it went online or offline:
// its first connection began to watch, or its last one ended.
@(private)
presence_moved :: proc(sv:^Server,org:kai.Org_Id,key:kai.Key) {
    if org=={} {return}
    o,e:=authority.org_read(sv.backing,org)
    if e!=.None {return}
    k:=key
    sync.mutex_lock(&sv.lock)
    defer sync.mutex_unlock(&sv.lock)
    for &x in sv.slots {
        if x.c==nil || x.watch_org!=org || x.c.peer==key || !member_knows(&o,x.c.peer,key) {continue}
        event_put(&x,org,.Presence,k[:])
    }
}

// Serves Presence: the members with a role of their own in a repository, and
// how many connections of each watch its org, for who has one there too.
@(private)
request_presence :: proc(se:^Caller,id:u32,org:kai.Org_Id,r:^kai.Reader) -> bool {
    sv:=se.sv
    repo:=kai.read_value(r,kai.Repo_Id)
    if !whole(r) {return false}
    if repo=={} {return refuse(se,id,.Invalid,"presence names a repository of the org")}
    o,e:=authority.org_read(sv.backing,org)
    if e!=.None {return settle(se,id,e)}
    if !authority.org_repo_peer(&o,repo,se.key) {
        return refuse(se,id,.Unauthorized,"who is online in a repository is shown to the members with a role of their own in it: ask an admin for one")
    }
    Listed :: struct #packed {key:kai.Key,connections:u8}
    list:=make([dynamic]Listed,0,len(o.members),context.temp_allocator)
    for m in o.members {
        if m.key!=se.key && authority.org_repo_peer(&o,repo,m.key) && len(list)<int(max(u16)) {append(&list,Listed{key=m.key})}
    }
    sync.mutex_lock(&sv.lock)
    for &x in list {x.connections=u8(min(watchers_of(sv,org,x.key),255))}
    sync.mutex_unlock(&sv.lock)
    count:=transmute([2]u8)u16le(len(list))
    return answer(se,id,count[:],mem.slice_to_bytes(list[:]))
}
