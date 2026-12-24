// What a machine asks of a Kai server (kai/hub): one connection, opened by
// whoever needs it and closed when it is done, on which it asks and is
// answered. Nothing here listens, and nothing runs between two calls: with
// the server away every call fails at once with Unreachable, and whatever
// needs no server (kai) goes on.
package remote

import "base:runtime"
import "core:crypto"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:store"

REQUEST_SECONDS :: 60 // a server silent for this long after a request is unreachable
RECEIVE_SLICE :: 200*time.Millisecond
EVENTS_HELD :: 16 // events a watching session keeps while a request waits for its answer
EVENT_BYTES :: 1+size_of(kai.Team_Id)+size_of(kai.Key)+kai.NOTE_MAX // largest kept event: a Note

// One connection to a server.
Session :: struct {
    c:^kai.Conn,
    buffer:[]u8,          // one message
    raw:[]u8,             // store.CHUNK_MAX bytes: a chunk being checked
    next:u32,             // the id of the next request
    cancel:^bool,         // set by another thread: every wait ends
    refusal:kai.Refusal,  // why the server refused the last call that failed
    room:u64,             // the bytes the server said it still takes where it last asked what is missing
    why:string,           // and what it said to do, "" when the failure is not its refusal
    why_bytes:[512]u8,
    holder:kai.Key,       // of a refusal Locked: who stands behind the lock in the way
    holder_path:string,   // and its path, in holder_path_bytes
    holder_path_bytes:[kai.PATH_MAX]u8,
    progress:^Progress,   // counts what a push or a pull moves, when given
    server:string,        // host:port#key, in allocator: a large download opens more connections to it
    identity:kai.Identity,
    token_team:kai.Team_Id, // the team of the token this session bears (token_use), zero for none
    token:[32]u8,         // its secret, which the connections a download adds bear too
    patience:time.Duration, // the other end silent for this long after a request is gone; 0: REQUEST_SECONDS
    deadline:time.Tick, // one deadline across all calls restoring a watch
    ddc:^DDC_Receive, // direct cache downloads only
    unpacked:bool, // the server's bucket has nothing for this session, or failed it: it is not asked again (packed_get)
    relay:Relay_Hook,
    held:^Held,           // from a watch on: the events that came while a request waited, in allocator
    allocator:runtime.Allocator,
}

// What sends the datagrams of a live session over this connection
// (Session_Data), of whoever gives it; none while close is nil.
Relay_Hook :: struct {
    data:rawptr,
    close:proc(data:rawptr,l:^Session), // its sender stops, before the connection is freed or replaced; it leaves the hook empty
    open:proc(data:rawptr,l:^Session,team:kai.Team_Id) -> kai.Error, // sends again, on the connection a watch was restored on
}

@(private)
relay_close :: proc(l:^Session) {
    if l.relay.close!=nil {l.relay.close(l.relay.data,l)}
}

// The events a watching session received while a request waited for its
// answer, which event_wait gives first, oldest first.
@(private)
Held :: struct {
    team:kai.Team_Id,
    live:Announcement,
    id:u32, // of the Watch: each event carries it
    events:[EVENTS_HELD][EVENT_BYTES]u8,
    lengths:[EVENTS_HELD]int,
    first,count:int,
    lost:bool, // one came while EVENTS_HELD were kept, and was let go
}

// What a push or a pull moved so far, read by another thread (atomics).
Progress :: struct {
    chunks:i64,  // moved
    bytes:i64,   // of them, as files hold them
    total:i64,   // chunks to move in all, as known so far
    began:time.Tick,
}

// Connects to server (host:port#key) as identity and refuses any other key
// there. Invalid_Argument when server names no key; Unreachable when nothing
// answers; Unauthorized when what answers is not that server; Version when
// it speaks another wire.
session_open :: proc(l:^Session,server:string,identity:kai.Identity,cancel:^bool=nil,allocator:=context.allocator,within:time.Duration=0) -> kai.Error {
    l^={cancel=cancel,allocator=allocator}
    address,key,ok:=kai.server_parse(server)
    if !ok {return .Invalid_Argument}
    carrier,_:=kai.server_carrier(server)
    c,e:=kai.conn_dial(address,identity,key,cancel,within,carrier)
    if e!=.None {return e}
    return session_named(l,c,server,identity,cancel,allocator)
}

// Opens in x one more session to the server of l, on the link of l when it has
// one (kai.conn_again): what is long goes there and l answers meanwhile. It
// bears the token l does. Another thread may use l, and may not close it.
session_beside :: proc(x,l:^Session,cancel:^bool=nil,allocator:=context.allocator) -> kai.Error {
    x^={cancel=cancel,allocator=allocator}
    address,_,ok:=kai.server_parse(l.server)
    if !ok || l.c==nil {return .Unreachable}
    c,e:=kai.conn_again(l.c,address,l.identity,cancel)
    if e!=.None {return e}
    session_named(x,c,l.server,l.identity,cancel,allocator) or_return
    if l.token_team=={} {return .None}
    _,e=token_use(x,l.token_team,l.token)
    if e!=.None {session_close(x)}
    return e
}

@(private)
session_named :: proc(l:^Session,c:^kai.Conn,server:string,identity:kai.Identity,cancel:^bool,allocator:runtime.Allocator) -> kai.Error {
    session_of(l,c,cancel,allocator) or_return
    se:runtime.Allocator_Error
    if l.server,se=strings.clone(server,allocator);se!=nil {
        session_close(l)
        return .Out_Of_Memory
    }
    l.identity=identity
    return .None
}

// Public release reads need no account, saved device or team membership.
// An ephemeral identity still proves possession of the Noise session key.
session_open_guest :: proc(l:^Session,server:string,cancel:^bool=nil,
                           allocator:=context.allocator) -> kai.Error {
    return session_open(l,server,kai.identity_make(),cancel,allocator)
}

// Makes l the session of a connection, which is freed when memory runs out.
@(private)
session_of :: proc(l:^Session,c:^kai.Conn,cancel:^bool,allocator:runtime.Allocator) -> kai.Error {
    l^={cancel=cancel,allocator=allocator}
    buffer,be:=make([]u8,kai.FRAME_MAX+kai.NOISE_TAG,allocator)
    raw,re:=make([]u8,store.CHUNK_MAX,allocator)
    if be!=nil || re!=nil {
        delete(buffer,allocator)
        delete(raw,allocator)
        kai.conn_free(c)
        return .Out_Of_Memory
    }
    kai.conn_patience(c,RECEIVE_SLICE)
    l.c,l.buffer,l.raw=c,buffer,raw
    return .None
}

session_close :: proc(l:^Session) {
    if l.c==nil {return}
    relay_close(l)
    kai.conn_free(l.c)
    delete(l.buffer,l.allocator)
    delete(l.raw,l.allocator)
    delete(l.server,l.allocator)
    free(l.held,l.allocator)
    crypto.zero_explicit(&l.identity,size_of(kai.Identity))
    crypto.zero_explicit(&l.token,size_of(l.token))
    l^={}
}

// What goes wrong beyond a refusal ends the session: every call after it is Unreachable.
session_fail :: proc(l:^Session,e:kai.Error) -> kai.Error {
    if l.c!=nil {kai.conn_close(l.c)}
    l.refusal,l.why=.None,""
    return e
}

// Sends a request; its id.
ask :: proc(l:^Session,kind:kai.Msg,body:[]u8,more:[]u8=nil) -> (id:u32,error:kai.Error) {
    if l.c==nil {return 0,.Unreachable}
    l.next+=1
    id=l.next
    if l.ddc!=nil && kind==.Get {
        r:=kai.Reader{data=body,at=size_of(kai.Team_Id)+size_of(kai.Repo_Id)}
        for a in kai.addresses_read(&r) {l.ddc.requested[a]=id}
    }
    head:=transmute([4]u8)u32le(id)
    if !kai.conn_send(l.c,kind,head[:],body,more) {return 0,session_fail(l,.Unreachable)}
    return id,.None
}

// What the chunks a request is answered with go to.
@(private)
Sink :: struct {
    s:^store.Store,
    lacking:^[dynamic]store.Hash,
    most:int, // chunks the request asked for, which its answer never passes; 0: any
}

// A request in flight, which the other end answers when it can: the ids of
// several match their answers, in whatever order they come.
@(private)
Flight :: struct {
    id:u32, // 0: none
    sink:Sink,
    came:int, // chunks and lacks so far
}

// Waits for the answer to id: its body, in the session's buffer until the next
// call. The chunks that come before it are kept in sink's store.
answer_wait :: proc(l:^Session,id:u32,sink:Sink={}) -> (body:[]u8,error:kai.Error) {
    flights:=[1]Flight{{id=id,sink=sink}}
    _,body,error=answer_any(l,flights[:])
    return
}

// Waits for the answer to any of flights: which it was, no longer in flight,
// and its body as answer_wait gives it. What belongs to the others meanwhile
// goes to their sinks. at is -1 when the session ended; with a refusal the
// others are still to be answered. An answer to none of them is Corrupt.
@(private)
answer_any :: proc(l:^Session,flights:[]Flight) -> (at:int,body:[]u8,error:kai.Error) {
    if l.c==nil {return -1,nil,.Unreachable}
    for {
        wait:=l.patience>0?l.patience:REQUEST_SECONDS*time.Second
        kind,bytes,ok:=kai.conn_receive(l.c,l.buffer,l.cancel,wait,l.deadline)
        if !ok {return -1,nil,session_fail(l,.Unreachable)}
        if len(bytes)<4 {return -1,nil,session_fail(l,.Corrupt)}
        got:=u32(bytes[0])|u32(bytes[1])<<8|u32(bytes[2])<<16|u32(bytes[3])<<24
        rest:=bytes[4:]
        if kind==.Event {
            if !event_keep(l,got,rest) {return -1,nil,session_fail(l,.Corrupt)}
            continue
        }
        at=-1
        for f,k in flights {
            if got!=0 && f.id==got {at=k}
        }
        if at<0 {return -1,nil,session_fail(l,.Corrupt)}
        f:=&flights[at]
        #partial switch kind {
        case .Ok:
            l.refusal,l.why=.None,""
            f.id=0
            return at,rest,.None
        case .Fail:
            if len(rest)<1 || rest[0]==0 || rest[0]>u8(max(kai.Refusal)) {return -1,nil,session_fail(l,.Corrupt)}
            l.refusal=kai.Refusal(rest[0])
            if l.refusal==.Locked {
                r:=kai.Reader{data=rest[1:]}
                l.holder=kai.read_value(&r,kai.Key)
                path:=kai.read_sized(&r)
                if r.short || r.at!=len(r.data) || !kai.path_valid(path) {return -1,nil,session_fail(l,.Corrupt)}
                l.holder_path=string(l.holder_path_bytes[:copy(l.holder_path_bytes[:],path)])
                l.why=""
            } else {
                // What a server says is shown as it is said, save what would steer a terminal.
                n:=copy(l.why_bytes[:],rest[1:])
                for &c in l.why_bytes[:n] {
                    if c<' ' || c==0x7f {c='?'}
                }
                l.why=string(l.why_bytes[:n])
            }
            f.id=0
            return at,nil,refusal_error(l.refusal)
        case .Chunks:
            if f.sink.s==nil || len(rest)<2 {return -1,nil,session_fail(l,.Corrupt)}
            f.came+=int(rest[0])|int(rest[1])<<8
            if f.sink.most>0 && f.came>f.sink.most {return -1,nil,session_fail(l,.Corrupt)}
            r:=kai.Reader{data=rest}
            if l.ddc!=nil && !ddc_frame(l.ddc,got,rest) {return -1,nil,session_fail(l,.Corrupt)}
            chunks,size,e:=kai.chunks_take(f.sink.s,&r,l.raw)
            if l.progress!=nil {
                sync.atomic_add(&l.progress.chunks,i64(chunks))
                sync.atomic_add(&l.progress.bytes,size)
            }
            if e!=.None {return -1,nil,session_fail(l,e)}
        case .Lack:
            if f.sink.lacking==nil {return -1,nil,session_fail(l,.Corrupt)}
            r:=kai.Reader{data=rest}
            lacking:=kai.addresses_read(&r)
            f.came+=len(lacking)
            if r.short || r.at!=len(r.data) || f.sink.most>0 && f.came>f.sink.most {return -1,nil,session_fail(l,.Corrupt)}
            append(f.sink.lacking,..lacking)
        case: return -1,nil,session_fail(l,.Corrupt)
        }
    }
}

// Asks and waits for the answer.
call :: proc(l:^Session,kind:kai.Msg,body:[]u8) -> (answer:[]u8,error:kai.Error) {
    id:=ask(l,kind,body) or_return
    return answer_wait(l,id)
}

@(private)
refusal_error :: proc(r:kai.Refusal) -> kai.Error {
    switch r {
    case .None: return .None
    case .Invalid,.Exists: return .Invalid_Argument
    case .Unauthorized: return .Unauthorized
    case .Missing: return .Missing
    case .Expired: return .Expired
    case .Moved: return .Stale
    case .Locked: return .Locked
    case .Busy: return .Unreachable
    case .Full: return .No_Space
    case .Failed: return .Io
    case .Diverged,.Stale: return .Stale
    case .Gone: return .Missing
    }
    return .Io
}

// What to tell whoever asked, in the temp allocator: the server's words when
// it refused, else what the error means here.
session_why :: proc(l:^Session,e:kai.Error) -> string {
    if l.why!="" {return l.why}
    #partial switch e {
    case .Version:
        return "Kai protocol mismatch: upgrade the client and server to "+kai.NOISE_PROLOGUE
    case .Unreachable: return "the team's server does not answer: check the network; what needs no server (commit, undo, a pull of what an earlier one brought) goes on"
    case .Unauthorized: return "the server at that address is not the one this machine knows, or this device has no right there: check the server's name (host:port#key)"
    }
    return kai.error_text(e)
}

body_make :: proc(team:kai.Team_Id) -> kai.Writer {
    w:=kai.writer_make(context.temp_allocator)
    kai.write_value(&w,team)
    return w
}

send :: proc(l:^Session,kind:kai.Msg,w:^kai.Writer) -> (answer:[]u8,error:kai.Error) {
    if w.failed {return nil,.Out_Of_Memory}
    return call(l,kind,w.data[:])
}

// --- The team ---

// Makes a team on the server with this device its first admin. operator: the
// secret of who runs the server, zero on a server open to anyone.
team_create :: proc(l:^Session,team:kai.Team_Id,name,person,device:string,operator:[32]u8) -> kai.Error {
    w:=body_make(team)
    kai.write_sized(&w,name)
    kai.write_sized(&w,person)
    kai.write_sized(&w,device)
    kai.write_value(&w,operator)
    _,e:=send(l,.Team_Create,&w)
    return e
}

// The team as this device may see it, in allocator; doc: the bytes it was read
// from, which the team's texts point into.
team_read :: proc(l:^Session,team:kai.Team_Id,allocator:=context.temp_allocator) -> (o:authority.Team,doc:[]u8,error:kai.Error) {
    w:=body_make(team)
    answer:=send(l,.Team_Read,&w) or_return
    me:runtime.Allocator_Error
    if doc,me=make([]u8,len(answer),allocator);me!=nil {return {},nil,.Out_Of_Memory}
    copy(doc,answer)
    ae:authority.Error
    if o,ae=authority.team_of_bytes(doc,allocator);ae!=.None {return {},nil,session_fail(l,.Corrupt)}
    return o,doc,.None
}

team_usage :: proc(l:^Session,team:kai.Team_Id) -> (usage:kai.Team_Usage,error:kai.Error) {
    w:=body_make(team)
    data:=send(l,.Team_Usage,&w) or_return
    r:=kai.Reader{data=data}
    usage=kai.read_value(&r,kai.Team_Usage)
    if r.short || r.at!=len(data) || usage.repo_limit<=0 || usage.cache_limit<0 ||
       usage.repo_bytes<0 || usage.cache_bytes<0 {return {},session_fail(l,.Corrupt)}
    return
}

member_set :: proc(l:^Session,team:kai.Team_Id,member:authority.Member) -> kai.Error {
    w:=body_make(team)
    kai.write_value(&w,member.key)
    kai.write_value(&w,u8(member.role))
    kai.write_sized(&w,member.name)
    kai.write_sized(&w,member.device)
    _,e:=send(l,.Member_Set,&w)
    return e
}

member_remove :: proc(l:^Session,team:kai.Team_Id,key:kai.Key) -> kai.Error {
    w:=body_make(team)
    kai.write_value(&w,key)
    _,e:=send(l,.Member_Remove,&w)
    return e
}

repo_set :: proc(l:^Session,team:kai.Team_Id,repo:authority.Repo) -> kai.Error {
    w:=body_make(team)
    kai.write_value(&w,repo.id)
    kai.write_value(&w,repo.access)
    kai.write_value(&w,repo.min_role)
    kai.write_sized(&w,repo.name)
    kai.write_value(&w,u16le(len(repo.roles)))
    for x in repo.roles {
        kai.write_value(&w,x.key)
        kai.write_value(&w,x.role)
    }
    _,e:=send(l,.Repo_Set,&w)
    return e
}

// Takes repo out of team: an admin's.
repo_remove :: proc(l:^Session,team:kai.Team_Id,repo:kai.Repo_Id) -> kai.Error {
    w:=body_make(team)
    kai.write_value(&w,repo)
    _,e:=send(l,.Repo_Remove,&w)
    return e
}

// Makes an invite of role for person, good for seconds: its secret, which the
// server keeps only the hash of and says once.
invite_make :: proc(l:^Session,team:kai.Team_Id,role:kai.Role,person:string,seconds:u32) -> (secret:[32]u8,error:kai.Error) {
    w:=body_make(team)
    kai.write_value(&w,u8(role))
    kai.write_value(&w,u32le(seconds))
    kai.write_sized(&w,person)
    return secret_of(l,send(l,.Invite_Make,&w))
}

// Joins team with an invite's secret: the role it gives this device.
invite_redeem :: proc(l:^Session,team:kai.Team_Id,secret:[32]u8,person,device:string) -> (role:kai.Role,error:kai.Error) {
    w:=body_make(team)
    kai.write_value(&w,secret)
    kai.write_sized(&w,person)
    kai.write_sized(&w,device)
    answer:=send(l,.Invite_Redeem,&w) or_return
    if len(answer)!=1 || answer[0]>u8(max(kai.Role)) {return {},session_fail(l,.Corrupt)}
    return kai.Role(answer[0]),.None
}

invite_drop :: proc(l:^Session,team:kai.Team_Id,hash:[32]u8) -> kai.Error {
    w:=body_make(team)
    kai.write_value(&w,hash)
    _,e:=send(l,.Invite_Drop,&w)
    return e
}

// Makes a token of scopes, good for seconds: its secret, said once.
token_make :: proc(l:^Session,team:kai.Team_Id,scopes:authority.Scopes,label:string,seconds:u32) -> (secret:[32]u8,error:kai.Error) {
    w:=body_make(team)
    kai.write_value(&w,transmute(u8)scopes)
    kai.write_value(&w,u32le(seconds))
    kai.write_sized(&w,label)
    return secret_of(l,send(l,.Token_Make,&w))
}

// Gives this connection what a token allows in team.
token_use :: proc(l:^Session,team:kai.Team_Id,secret:[32]u8) -> (scopes:authority.Scopes,error:kai.Error) {
    w:=body_make(team)
    kai.write_value(&w,secret)
    answer:=send(l,.Token_Use,&w) or_return
    if len(answer)!=1 {return {},session_fail(l,.Corrupt)}
    scopes=transmute(authority.Scopes)answer[0]
    if scopes-authority.SCOPES_ALL!={} {return {},session_fail(l,.Corrupt)}
    l.token_team,l.token=team,secret
    return scopes,.None
}

token_drop :: proc(l:^Session,team:kai.Team_Id,hash:[32]u8) -> kai.Error {
    w:=body_make(team)
    kai.write_value(&w,hash)
    _,e:=send(l,.Token_Drop,&w)
    return e
}

@(private)
secret_of :: proc(l:^Session,answer:[]u8,e:kai.Error) -> (secret:[32]u8,error:kai.Error) {
    if e!=.None {return {},e}
    if len(answer)!=32 {return {},session_fail(l,.Corrupt)}
    copy(secret[:],answer)
    return secret,.None
}

// --- Refs and locks ---

// The branches of a repository, the head each device pushed and the paths
// that are locked, in allocator; doc: the bytes they were read from.
refs_read :: proc(l:^Session,team:kai.Team_Id,repo:kai.Repo_Id,allocator:=context.temp_allocator) -> (refs:authority.Refs,doc:[]u8,error:kai.Error) {
    w:=body_make(team)
    kai.write_value(&w,repo)
    answer:=send(l,.Refs_Read,&w) or_return
    me:runtime.Allocator_Error
    if doc,me=make([]u8,len(answer),allocator);me!=nil {return {},nil,.Out_Of_Memory}
    copy(doc,answer)
    ae:authority.Error
    if refs,ae=authority.refs_of_bytes(doc,allocator);ae!=.None {return {},nil,session_fail(l,.Corrupt)}
    return refs,doc,.None
}

// What a server answers a move of a ref with.
Moved :: struct {
    lacking:int,       // objects the target reaches that the server does not hold: nothing moved
    held:kai.Revision, // where the ref is now: the target when it moved
}

@(private)
moved_of :: proc(l:^Session,answer:[]u8,e:kai.Error) -> (m:Moved,error:kai.Error) {
    if e!=.None {return {},e}
    if len(answer)!=4+size_of(kai.Revision) {return {},session_fail(l,.Corrupt)}
    m.lacking=int(u32(answer[0])|u32(answer[1])<<8|u32(answer[2])<<16|u32(answer[3])<<24)
    copy(m.held[:],answer[4:])
    return m,.None
}

// Adds a head of this device to a repository at target, which the server holds
// whole, and ends its heads ended that target stands in for, in one write. With
// a zero target it ends them as they are, with one at each of kept, commits
// they reached, in their place.
head_set :: proc(l:^Session,team:kai.Team_Id,repo:kai.Repo_Id,target:kai.Revision,ended:[]kai.Revision=nil,kept:[]kai.Revision=nil) -> (m:Moved,error:kai.Error) {
    w:=body_make(team)
    kai.write_value(&w,repo)
    kai.write_value(&w,target)
    kai.addresses_write(&w,ended)
    if target=={} {kai.addresses_write(&w,kept)}
    return moved_of(l,send(l,.Head_Set,&w))
}

// Moves the branch name of a repository from expect, where this machine
// saw it last (zero: nowhere), to next, which comes from expect (zero: it goes,
// which main and a protected branch do not): held is next when it moved, else
// where another machine moved it meanwhile. force: it goes though main does not
// reach it, which is Stale otherwise.
branch_move :: proc(l:^Session,team:kai.Team_Id,repo:kai.Repo_Id,name:string,expect,next:kai.Revision,force:=false) -> (m:Moved,error:kai.Error) {
    w:=body_make(team)
    kai.write_value(&w,repo)
    kai.write_value(&w,expect)
    kai.write_value(&w,next)
    kai.write_value(&w,u8(force))
    kai.write_sized(&w,name)
    return moved_of(l,send(l,.Branch_Move,&w))
}

// Protects the branch name, or ends that: an admin's. A protected branch stays
// when main takes it in, and nobody removes it.
branch_protect :: proc(l:^Session,team:kai.Team_Id,repo:kai.Repo_Id,name:string,protected:=true) -> kai.Error {
    w:=body_make(team)
    kai.write_value(&w,repo)
    kai.write_value(&w,u8(protected))
    kai.write_sized(&w,name)
    _,e:=send(l,.Branch_Protect,&w)
    return e
}

// The heads the server keeps of the device key (zero: of this one), oldest
// backup first, in the temp allocator.
heads_list :: proc(l:^Session,team:kai.Team_Id,repo:kai.Repo_Id,key:kai.Key={}) -> (heads:[]authority.Head,error:kai.Error) {
    refs,_:=refs_read(l,team,repo) or_return
    whose:=key=={}?l.identity.key:key
    out:=make([dynamic]authority.Head,context.temp_allocator)
    for h in refs.heads {
        if h.key!=whose {continue}
        if _,e:=append(&out,h);e!=nil {return nil,.Out_Of_Memory}
    }
    slice.sort_by(out[:],proc(a,b:authority.Head) -> bool {return a.at<b.at})
    return out[:],.None
}

// Ends the heads at targets (at most authority.HEADS_DEVICE_MAX) of the device
// key (zero: this one), whatever reaches them: another device's, for an admin.
head_retire :: proc(l:^Session,team:kai.Team_Id,repo:kai.Repo_Id,targets:[]kai.Revision,key:kai.Key={}) -> (retired:int,error:kai.Error) {
    if len(targets)>authority.HEADS_DEVICE_MAX {return 0,.Too_Large}
    w:=body_make(team)
    kai.write_value(&w,repo)
    kai.write_value(&w,key=={}?l.identity.key:key)
    kai.addresses_write(&w,targets)
    answer:=send(l,.Head_Retire,&w) or_return
    if len(answer)!=2 {return 0,session_fail(l,.Corrupt)}
    return int(answer[0])|int(answer[1])<<8,.None
}

// The last limit lines of the log of what changed in a team, oldest first, in
// allocator: an admin's. A line that does not read as one is left out.
audit_read :: proc(l:^Session,team:kai.Team_Id,limit:int,allocator:=context.temp_allocator) -> (entries:[]authority.Audit_Entry,error:kai.Error) {
    w:=body_make(team)
    kai.write_value(&w,u16le(clamp(limit,1,int(max(u16)))))
    answer:=send(l,.Audit_Read,&w) or_return
    text,me:=make([]u8,len(answer),allocator)
    if me!=nil {return nil,.Out_Of_Memory}
    copy(text,answer)
    out:=make([dynamic]authority.Audit_Entry,allocator)
    rest:=string(text)
    for line in strings.split_lines_iterator(&rest) {
        entry,ok:=authority.audit_parse(line)
        if !ok {continue}
        if _,e:=append(&out,entry);e!=nil {return nil,.Out_Of_Memory}
    }
    return out[:],.None
}

// Takes the lock of path for this device, standing on the version of the
// file at base (its address where this machine stands on main; zero: none):
// Stale when main has another. force: an admin's, over another's lock.
// Locked names the lock in the way in l.holder and l.holder_path.
lock_set :: proc(l:^Session,team:kai.Team_Id,repo:kai.Repo_Id,path:string,base:store.Hash,force:=false) -> kai.Error {
    return lock_send(l,team,repo,{path=path,kind=.Taken,holders={l.identity.key}},base,force)
}

// Protects path: its holders change it, and who has min_role (None: nobody by
// role). An admin's; it outlives every publish until dropped.
path_protect :: proc(l:^Session,team:kai.Team_Id,repo:kai.Repo_Id,path:string,min_role:kai.Role,holders:[]kai.Key,force:=false) -> kai.Error {
    return lock_send(l,team,repo,{path=path,kind=.Protected,min_role=min_role,holders=holders},{},force)
}

@(private)
lock_send :: proc(l:^Session,team:kai.Team_Id,repo:kai.Repo_Id,h:authority.Lock,base:store.Hash,force:bool) -> kai.Error {
    w:=body_make(team)
    kai.write_value(&w,repo)
    kai.write_value(&w,h.kind)
    kai.write_value(&w,h.min_role)
    kai.write_value(&w,u8(force))
    kai.write_value(&w,base)
    kai.write_sized(&w,h.path)
    kai.write_value(&w,u16le(len(h.holders)))
    for k in h.holders {kai.write_value(&w,k)}
    _,e:=send(l,.Lock_Set,&w)
    return e
}

// Drops the locks of paths this device may drop: its own; an admin's,
// protected paths too, and with force another's.
lock_drop :: proc(l:^Session,team:kai.Team_Id,repo:kai.Repo_Id,paths:[]string,force:=false) -> (dropped:int,error:kai.Error) {
    w:=body_make(team)
    kai.write_value(&w,repo)
    kai.write_value(&w,u8(force))
    kai.write_value(&w,u16le(len(paths)))
    for p in paths {kai.write_sized(&w,p)}
    answer:=send(l,.Lock_Drop,&w) or_return
    if len(answer)!=2 {return 0,session_fail(l,.Corrupt)}
    return int(answer[0])|int(answer[1])<<8,.None
}

// Removes objects (at most authority.OBLITERATED_MAX) from a repository for
// good: an admin's. added: how many were not removed before.
obliterate :: proc(l:^Session,team:kai.Team_Id,repo:kai.Repo_Id,objects:[]store.Hash) -> (added:int,error:kai.Error) {
    if len(objects)>authority.OBLITERATED_MAX {return 0,.Too_Large}
    w:=body_make(team)
    kai.write_value(&w,repo)
    kai.write_value(&w,u16le(len(objects)))
    for o in objects {kai.write_value(&w,o)}
    answer:=send(l,.Obliterate,&w) or_return
    if len(answer)!=2 {return 0,session_fail(l,.Corrupt)}
    return int(answer[0])|int(answer[1])<<8,.None
}

// --- The cache ---

// The output the team's cache keeps for each key, zero for a miss, into outputs.
// shader: only what was put as one, which this machine runs on its GPU; without
// it none of them is given, and a member (cache_peer_open) never gives one.
cache_get :: proc(l:^Session,team:kai.Team_Id,keys:[]store.Hash,outputs:[]store.Hash,shader:=false) -> kai.Error {
    if shader && l.ddc!=nil {return .Unauthorized}
    for at:=0;at<len(keys);at+=kai.WANT_MAX {
        part:=keys[at:min(len(keys),at+kai.WANT_MAX)]
        w:=body_make(team)
        kai.addresses_write(&w,part)
        kai.write_value(&w,u8(shader))
        answer:=send(l,.Cache_Get,&w) or_return
        if len(answer)!=len(part)*size_of(store.Hash) {return session_fail(l,.Corrupt)}
        copy(outputs[at:],mem.slice_data_cast([]store.Hash,answer))
    }
    return .None
}

// Names output as what key builds, once the server holds its chunks: the
// output that stands, which is another when a machine named one first. shader:
// it is a shader others will run, which only an admin of the team or a token
// that writes its cache puts.
cache_put :: proc(l:^Session,team:kai.Team_Id,key,output:store.Hash,shader:=false) -> (stands:store.Hash,error:kai.Error) {
    w:=body_make(team)
    kai.write_value(&w,key)
    kai.write_value(&w,output)
    kai.write_value(&w,u8(shader))
    answer:=send(l,.Cache_Put,&w) or_return
    if len(answer)!=size_of(store.Hash) {return {},session_fail(l,.Corrupt)}
    copy(stands[:],answer)
    return stands,.None
}

// What a team's cache holds: the bytes of its packs and its keys.
Cache_Stats :: struct {bytes:u64,entries:int}

cache_stats :: proc(l:^Session,team:kai.Team_Id) -> (stats:Cache_Stats,error:kai.Error) {
    w:=body_make(team)
    answer:=send(l,.Cache_Stats,&w) or_return
    if len(answer)!=8+4 {return {},session_fail(l,.Corrupt)}
    r:=kai.Reader{data=answer}
    stats.bytes=u64(kai.read_value(&r,u64le))
    stats.entries=int(kai.read_value(&r,u32le))
    return stats,.None
}

// Forgets the keys of the team's cache set or asked for since since (ns; 0:
// ever): an admin's. removed: how many.
cache_purge :: proc(l:^Session,team:kai.Team_Id,since:i64) -> (removed:int,error:kai.Error) {
    w:=body_make(team)
    kai.write_value(&w,i64le(since))
    answer:=send(l,.Cache_Purge,&w) or_return
    if len(answer)!=4 {return 0,session_fail(l,.Corrupt)}
    return int(transmute(u32le)[4]u8{answer[0],answer[1],answer[2],answer[3]}),.None
}

// Sets who writes the team's cache: an admin's.
cache_policy :: proc(l:^Session,team:kai.Team_Id,policy:authority.Cache_Policy) -> kai.Error {
    w:=body_make(team)
    kai.write_value(&w,policy)
    _,e:=send(l,.Team_Policy,&w)
    return e
}

// --- Watching ---

// What a server tells a connection that watches a team.
Event :: struct {
    kind:kai.Event_Kind,
    team:kai.Team_Id,   // what moved is of this team
    repo:kai.Repo_Id, // of Refs and Sessions
    from:kai.Key,     // of a Note, and the member whose presence moved (Presence)
    note:[]u8,        // in the session's buffer until the next call
    meet:Meeting,     // of a Meet
    guest:Live_Peer,  // of a Session_Meet (collab.odin)
    dh:[32]u8,        // the authenticated route of a Session_Data
    packet:[]u8,      // a sealed datagram, in the session's buffer until the next call
    lost:bool,        // with kind None: events came while the session kept EVENTS_HELD, and were let go
}

// A member the server introduces to this machine, to fetch from it the files
// of a revision this machine said it holds.
Meeting :: struct #packed {
    key:kai.Key,
    ip:kai.Ip,
    port:u16le,
    repo:kai.Repo_Id,
    revision:kai.Revision,
}

// Asks the server to tell this connection whenever the refs of a repository
// it reads or the members of team move, and what its members send this device
// (note). The session keeps up to EVENTS_HELD events that come while a later
// request waits for its answer, so it asks and watches on one connection.
watch :: proc(l:^Session,team:kai.Team_Id) -> kai.Error {
    if l.held==nil {
        me:runtime.Allocator_Error
        if l.held,me=new(Held,l.allocator);me!=nil {return .Out_Of_Memory}
    }
    w:=body_make(team)
    if w.failed {return .Out_Of_Memory}
    id:=ask(l,.Watch,w.data[:]) or_return
    // Its events may come before its answer.
    l.held^={id=id}
    answer:=answer_wait(l,id) or_return
    if len(answer)!=0 {return session_fail(l,.Corrupt)}
    l.held.team=team
    return .None
}

// Keeps an event of the watch id that came while a request waited: false when
// the session does not watch, the event is of another or longer than any.
@(private)
event_keep :: proc(l:^Session,id:u32,bytes:[]u8) -> bool {
    h:=l.held
    if h==nil {return false}
    // Datagrams can be retransmitted. They never evict membership events, and
    // one of the watch before may come late (kai.conn_send_datagram).
    if len(bytes)>0 && bytes[0]==u8(kai.Event_Kind.Session_Data) {
        event:Event
        return live_packet_read(&event,bytes)
    }
    if id!=h.id || len(bytes)>EVENT_BYTES {return false}
    if h.count==EVENTS_HELD {
        h.lost=true
        return true
    }
    at:=(h.first+h.count)%EVENTS_HELD
    h.lengths[at]=copy(h.events[at][:],bytes)
    h.count+=1
    return true
}

// Waits up to wait for the next event of a watching connection, those it
// kept first: none when nothing came, Unreachable once the connection ended.
// With grace, a dropped watch is restored and lost signals a refresh of state.
event_wait :: proc(l:^Session,wait:time.Duration,grace:time.Duration=0) -> (
    event:Event,error:kai.Error,
) {
    if l.c==nil || l.cancel!=nil && sync.atomic_load(l.cancel) {return {},.Unreachable}
    bytes:[]u8
    if h:=l.held;h!=nil && h.count>0 {
        bytes=l.buffer[:copy(l.buffer,h.events[h.first][:h.lengths[h.first]])]
        h.first=(h.first+1)%EVENTS_HELD
        h.count-=1
    } else if h!=nil && h.lost {
        h.lost=false
        return {lost=true},.None
    } else {
        started:=time.tick_now()
        kind,body,ok:=kai.conn_receive(l.c,l.buffer,l.cancel,wait)
        if !ok {
            // A wait that ran out is no failure; anything sooner is the connection's end.
            if !sync.atomic_load(&l.c.closed) && time.tick_since(started)>=wait && !(l.cancel!=nil && sync.atomic_load(l.cancel)) {return {},.None}
            session_fail(l,.Unreachable)
            if grace<=0 || l.held==nil || l.held.team=={} || l.server=="" {return {},.Unreachable}
            watch_reconnect(l,grace) or_return
            return {lost=true,team=l.held.team},.None
        }
        if kind!=.Event || len(body)<4 || l.held==nil {return {},session_fail(l,.Corrupt)}
        bytes=body[4:]
        if u32(body[0])|u32(body[1])<<8|u32(body[2])<<16|u32(body[3])<<24!=l.held.id {
            // A datagram of the watch before that comes late is no event of this one.
            if len(bytes)==0 || bytes[0]!=u8(kai.Event_Kind.Session_Data) {return {},session_fail(l,.Corrupt)}
            return {},.None
        }
    }
    if len(bytes)<1+size_of(kai.Team_Id) || bytes[0]==0 || bytes[0]>u8(max(kai.Event_Kind)) {return {},session_fail(l,.Corrupt)}
    event.kind=kai.Event_Kind(bytes[0])
    copy(event.team[:],bytes[1:])
    rest:=bytes[1+size_of(kai.Team_Id):]
    #partial switch event.kind {
    case .Team:
        if len(rest)!=0 {return {},session_fail(l,.Corrupt)}
    case .Refs,.Sessions:
        if len(rest)!=size_of(kai.Repo_Id) {return {},session_fail(l,.Corrupt)}
        copy(event.repo[:],rest)
    case .Session_Meet:
        if !live_meet_parse(rest,&event.guest) {return {},session_fail(l,.Corrupt)}
        event.repo=event.guest.repo
    case .Session_Data:
        if !live_packet_read(&event,bytes) {return {},session_fail(l,.Corrupt)}
    case .Presence:
        if len(rest)!=size_of(kai.Key) {return {},session_fail(l,.Corrupt)}
        copy(event.from[:],rest)
    case .Note:
        if len(rest)<size_of(kai.Key) || len(rest)>size_of(kai.Key)+kai.NOTE_MAX {return {},session_fail(l,.Corrupt)}
        copy(event.from[:],rest)
        event.note=rest[size_of(kai.Key):]
    case .Meet:
        if len(rest)!=size_of(Meeting) {return {},session_fail(l,.Corrupt)}
        mem.copy(&event.meet,raw_data(rest),size_of(Meeting))
    }
    return event,.None
}

// Sends bytes to the connections of member to that watch team: how many took it.
note :: proc(l:^Session,team:kai.Team_Id,to:kai.Key,bytes:[]u8) -> (delivered:int,error:kai.Error) {
    if len(bytes)>kai.NOTE_MAX {return 0,.Too_Large}
    w:=body_make(team)
    kai.write_value(&w,to)
    kai.write_bytes(&w,bytes)
    answer:=send(l,.Note,&w) or_return
    if len(answer)!=1 {return 0,session_fail(l,.Corrupt)}
    return int(answer[0]),.None
}

// Only subscriptions are replayed. The caller refreshes what may have
// changed during the gap. Authentication and protocol failures are terminal.
@(private)
watch_reconnect :: proc(l:^Session,grace:time.Duration) -> (error:kai.Error) {
    address,key,valid:=kai.server_parse(l.server)
    if !valid {return .Invalid_Argument}
    team,live,relay:=l.held.team,l.held.live,l.relay
    // What did not go over UDP at first does not try it again within the grace.
    carrier,_:=kai.server_carrier(l.server)
    if l.c.stream==nil {carrier=.Tcp}
    relay_close(l)
    started:=time.tick_now()
    l.deadline=time.tick_add(started,grace)
    defer {
        l.deadline={}
        if error!=.None {
            l.held.team={}
            kai.conn_close(l.c)
            relay_close(l)
        } else {kai.conn_patience(l.c,RECEIVE_SLICE)}
    }
    delay:=25*time.Millisecond
    for {
        if l.cancel!=nil && sync.atomic_load(l.cancel) {return .Unreachable}
        left:=grace-time.tick_since(started)
        if left<time.Millisecond {return .Unreachable}
        c,e:=kai.conn_dial(address,l.identity,key,l.cancel,min(left,kai.DIAL_SECONDS*time.Second),carrier)
        if e==.None {
            kai.conn_free(l.c)
            l.c,l.next=c,0
            kai.conn_patience(c,min(left,25*time.Millisecond))
            e=watch_restore(l,team,&live,relay)
            if e==.None {
                if time.tick_since(started)>=grace || l.cancel!=nil && sync.atomic_load(l.cancel) {
                    return .Unreachable
                }
                return .None
            }
            kai.conn_close(c)
            // A guest may arrive before its host has restored the announcement.
            if e==.Missing && live.host!={} && l.held.team==team {
                e=.Unreachable
            } else if l.refusal!=.None && l.refusal!=.Busy {return e}
        }
        if e!=.Unreachable {return e}
        until:=min(grace,time.tick_since(started)+delay)
        for {
            if l.cancel!=nil && sync.atomic_load(l.cancel) {return .Unreachable}
            remaining:=until-time.tick_since(started)
            if remaining<=0 {break}
            time.sleep(min(remaining,10*time.Millisecond))
        }
        delay=min(2*delay,500*time.Millisecond)
    }
}

@(private)
watch_restore :: proc(l:^Session,team:kai.Team_Id,live:^Announcement,relay:Relay_Hook) -> kai.Error {
    if l.token_team!={} {_,e:=token_use(l,l.token_team,l.token);e or_return}
    watch(l,team) or_return
    if live.repo=={} {return .None}
    own:=live.own[:live.count]
    if live.host=={} {return live_open(l,team,live.repo,live.revision,live.dh,own)}
    peer:=live_join(l,team,live.repo,live.host,live.dh,own) or_return
    if peer.dh!=live.peer {return .Stale}
    if relay.open!=nil {return relay.open(relay.data,l,team)}
    return .None
}
