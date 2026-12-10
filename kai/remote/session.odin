// What a machine asks of a Kai server (kai/hub): one connection, opened by
// whoever needs it and closed when it is done, on which it asks and is
// answered. Nothing here listens, and nothing runs between two calls: with
// the server away every call fails at once with Unreachable, and whatever
// needs no server (kai) goes on.
package remote

import "base:runtime"
import "core:crypto"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:store"

REQUEST_SECONDS :: 60 // a server silent for this long after a request is unreachable
RECEIVE_SLICE :: 200*time.Millisecond
EVENTS_HELD :: 16 // events a watching session keeps while a request waits for its answer
EVENT_BYTES :: 1+size_of(kai.Org_Id)+size_of(kai.Key)+kai.NOTE_MAX // the largest event after its id: a Note

// One connection to a server.
Session :: struct {
    c:^kai.Conn,
    buffer:[]u8,          // one message
    raw:[]u8,             // store.CHUNK_MAX bytes: a chunk being checked
    next:u32,             // the id of the next request
    cancel:^bool,         // set by another thread: every wait ends
    refusal:kai.Refusal,  // why the server refused the last call that failed
    room:u64,             // the bytes the server said the org's quota leaves where it last asked what is missing
    why:string,           // and what it said to do, "" when the failure is not its refusal
    why_bytes:[512]u8,
    holder:kai.Key,       // of a refusal Locked: who stands behind the hold in the way
    holder_path:string,   // and its path, in holder_path_bytes
    holder_path_bytes:[kai.PATH_MAX]u8,
    progress:^Progress,   // counts what a push or a pull moves, when given
    server:string,        // host:port#key, in allocator: a large download opens more connections to it
    identity:kai.Identity,
    token_org:kai.Org_Id, // the org of the token this session bears (token_use), zero for none
    token:[32]u8,         // its secret, which the connections a download adds bear too
    operator:[32]u8,      // the server's operator's secret, once orgs_list proved it: the connections a download adds prove it too; zero: none
    patience:time.Duration, // the other end silent for this long after a request is gone; 0: REQUEST_SECONDS
    held:^Held,           // from a watch on: the events that came while a request waited, in allocator
    allocator:runtime.Allocator,
}

// The events a watching session received while a request waited for its
// answer, which event_wait gives first, oldest first.
@(private)
Held :: struct {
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
    c,e:=kai.conn_dial(address,identity,key,cancel,within)
    if e!=.None {return e}
    session_of(l,c,cancel,allocator) or_return
    se:runtime.Allocator_Error
    if l.server,se=strings.clone(server,allocator);se!=nil {
        session_close(l)
        return .Out_Of_Memory
    }
    l.identity=identity
    return .None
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
    kai.conn_free(l.c)
    delete(l.buffer,l.allocator)
    delete(l.raw,l.allocator)
    delete(l.server,l.allocator)
    free(l.held,l.allocator)
    crypto.zero_explicit(&l.identity,size_of(kai.Identity))
    crypto.zero_explicit(&l.token,size_of(l.token))
    crypto.zero_explicit(&l.operator,size_of(l.operator))
    l^={}
}

// What goes wrong beyond a refusal ends the session: every call after it is Unreachable.
@(private)
session_fail :: proc(l:^Session,e:kai.Error) -> kai.Error {
    if l.c!=nil {kai.conn_close(l.c)}
    l.refusal,l.why=.None,""
    return e
}

// Sends a request; its id.
@(private)
ask :: proc(l:^Session,kind:kai.Msg,body:[]u8,more:[]u8=nil) -> (id:u32,error:kai.Error) {
    if l.c==nil {return 0,.Unreachable}
    l.next+=1
    id=l.next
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

// Waits for the answer to id: its body, in the session's buffer until the next
// call. The chunks that come before it are kept in sink's store.
@(private)
answer_wait :: proc(l:^Session,id:u32,sink:Sink={}) -> (body:[]u8,error:kai.Error) {
    came:=0
    for {
        kind,bytes,ok:=kai.conn_receive(l.c,l.buffer,l.cancel,l.patience>0?l.patience:REQUEST_SECONDS*time.Second)
        if !ok {return nil,session_fail(l,.Unreachable)}
        if len(bytes)<4 {return nil,session_fail(l,.Corrupt)}
        got:=u32(bytes[0])|u32(bytes[1])<<8|u32(bytes[2])<<16|u32(bytes[3])<<24
        rest:=bytes[4:]
        #partial switch kind {
        case .Event:
            if !event_keep(l,got,rest) {return nil,session_fail(l,.Corrupt)}
        case .Ok:
            if got!=id {return nil,session_fail(l,.Corrupt)}
            l.refusal,l.why=.None,""
            return rest,.None
        case .Fail:
            if got!=id || len(rest)<1 || rest[0]==0 || rest[0]>u8(max(kai.Refusal)) {return nil,session_fail(l,.Corrupt)}
            l.refusal=kai.Refusal(rest[0])
            if l.refusal==.Locked {
                r:=kai.Reader{data=rest[1:]}
                l.holder=kai.read_value(&r,kai.Key)
                path:=kai.read_sized(&r)
                if r.short || r.at!=len(r.data) || !kai.path_valid(path) {return nil,session_fail(l,.Corrupt)}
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
            return nil,refusal_error(l.refusal)
        case .Chunks:
            if got!=id || sink.s==nil || len(rest)<2 {return nil,session_fail(l,.Corrupt)}
            came+=int(rest[0])|int(rest[1])<<8
            if sink.most>0 && came>sink.most {return nil,session_fail(l,.Corrupt)}
            r:=kai.Reader{data=rest}
            chunks,size,e:=kai.chunks_take(sink.s,&r,l.raw)
            if l.progress!=nil {
                sync.atomic_add(&l.progress.chunks,i64(chunks))
                sync.atomic_add(&l.progress.bytes,size)
            }
            if e!=.None {return nil,session_fail(l,e)}
        case .Lack:
            if got!=id || sink.lacking==nil {return nil,session_fail(l,.Corrupt)}
            r:=kai.Reader{data=rest}
            lacking:=kai.addresses_read(&r)
            came+=len(lacking)
            if r.short || r.at!=len(r.data) || sink.most>0 && came>sink.most {return nil,session_fail(l,.Corrupt)}
            append(sink.lacking,..lacking)
        case: return nil,session_fail(l,.Corrupt)
        }
    }
}

// Asks and waits for the answer.
@(private)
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
    case .Locked,.Mounted: return .Locked
    case .Busy: return .Unreachable
    case .Full: return .No_Space
    case .Failed: return .Io
    case .Diverged,.Stale: return .Stale
    case .Gone: return .Missing
    case .Read_Only: return .Unauthorized
    }
    return .Io
}

// What to tell whoever asked, in the temp allocator: the server's words when
// it refused, else what the error means here.
session_why :: proc(l:^Session,e:kai.Error) -> string {
    if l.why!="" {return l.why}
    #partial switch e {
    case .Unreachable: return "the org's server does not answer: check the network; what needs no server (commit, undo, a pull of what an earlier one brought) goes on"
    case .Unauthorized: return "the server at that address is not the one this machine knows, or this device has no right there: check the server's name (host:port#key)"
    }
    return kai.error_text(e)
}

@(private)
body_make :: proc(org:kai.Org_Id) -> kai.Writer {
    w:=kai.writer_make(context.temp_allocator)
    kai.write_value(&w,org)
    return w
}

@(private)
send :: proc(l:^Session,kind:kai.Msg,w:^kai.Writer) -> (answer:[]u8,error:kai.Error) {
    if w.failed {return nil,.Out_Of_Memory}
    return call(l,kind,w.data[:])
}

// --- The org ---

// Makes an org on the server with this device its first admin. operator: the
// secret of who runs the server, zero on a server open to anyone.
org_create :: proc(l:^Session,org:kai.Org_Id,name,person,device:string,operator:[32]u8) -> kai.Error {
    w:=body_make(org)
    kai.write_sized(&w,name)
    kai.write_sized(&w,person)
    kai.write_sized(&w,device)
    kai.write_value(&w,operator)
    _,e:=send(l,.Org_Create,&w)
    return e
}

// The org as this device may see it, in allocator; doc: the bytes it was read
// from, which the org's texts point into.
org_read :: proc(l:^Session,org:kai.Org_Id,allocator:=context.temp_allocator) -> (o:authority.Org,doc:[]u8,error:kai.Error) {
    w:=body_make(org)
    answer:=send(l,.Org_Read,&w) or_return
    me:runtime.Allocator_Error
    if doc,me=make([]u8,len(answer),allocator);me!=nil {return {},nil,.Out_Of_Memory}
    copy(doc,answer)
    ae:authority.Error
    if o,ae=authority.org_of_bytes(doc,allocator);ae!=.None {return {},nil,session_fail(l,.Corrupt)}
    return o,doc,.None
}

member_set :: proc(l:^Session,org:kai.Org_Id,member:authority.Member) -> kai.Error {
    w:=body_make(org)
    kai.write_value(&w,member.key)
    kai.write_value(&w,u8(member.role))
    kai.write_sized(&w,member.name)
    kai.write_sized(&w,member.device)
    _,e:=send(l,.Member_Set,&w)
    return e
}

member_remove :: proc(l:^Session,org:kai.Org_Id,key:kai.Key) -> kai.Error {
    w:=body_make(org)
    kai.write_value(&w,key)
    _,e:=send(l,.Member_Remove,&w)
    return e
}

repo_set :: proc(l:^Session,org:kai.Org_Id,repo:authority.Repo) -> kai.Error {
    w:=body_make(org)
    kai.write_value(&w,repo.id)
    kai.write_value(&w,repo.access)
    kai.write_value(&w,repo.min_role)
    kai.write_value(&w,repo.owner_repo)
    kai.write_sized(&w,repo.name)
    kai.write_value(&w,u16le(len(repo.roles)))
    for x in repo.roles {
        kai.write_value(&w,x.key)
        kai.write_value(&w,x.role)
    }
    _,e:=send(l,.Repo_Set,&w)
    return e
}

// Takes repo out of org: an admin's. force: also while a bookmark of another
// repository mounts it, whose mount is then absent everywhere.
repo_remove :: proc(l:^Session,org:kai.Org_Id,repo:kai.Repo_Id,force:=false) -> kai.Error {
    w:=body_make(org)
    kai.write_value(&w,repo)
    kai.write_value(&w,u8(force))
    _,e:=send(l,.Repo_Remove,&w)
    return e
}

// Makes an invite of role for person, good for seconds: its secret, which the
// server keeps only the hash of and says once.
invite_make :: proc(l:^Session,org:kai.Org_Id,role:kai.Role,person:string,seconds:u32) -> (secret:[32]u8,error:kai.Error) {
    w:=body_make(org)
    kai.write_value(&w,u8(role))
    kai.write_value(&w,u32le(seconds))
    kai.write_sized(&w,person)
    return secret_of(l,send(l,.Invite_Make,&w))
}

// Joins org with an invite's secret: the role it gives this device.
invite_redeem :: proc(l:^Session,org:kai.Org_Id,secret:[32]u8,person,device:string) -> (role:kai.Role,error:kai.Error) {
    w:=body_make(org)
    kai.write_value(&w,secret)
    kai.write_sized(&w,person)
    kai.write_sized(&w,device)
    answer:=send(l,.Invite_Redeem,&w) or_return
    if len(answer)!=1 || answer[0]>u8(max(kai.Role)) {return {},session_fail(l,.Corrupt)}
    return kai.Role(answer[0]),.None
}

invite_drop :: proc(l:^Session,org:kai.Org_Id,hash:[32]u8) -> kai.Error {
    w:=body_make(org)
    kai.write_value(&w,hash)
    _,e:=send(l,.Invite_Drop,&w)
    return e
}

// Makes a token of scopes, good for seconds: its secret, said once.
token_make :: proc(l:^Session,org:kai.Org_Id,scopes:authority.Scopes,label:string,seconds:u32) -> (secret:[32]u8,error:kai.Error) {
    w:=body_make(org)
    kai.write_value(&w,transmute(u8)scopes)
    kai.write_value(&w,u32le(seconds))
    kai.write_sized(&w,label)
    return secret_of(l,send(l,.Token_Make,&w))
}

// Gives this connection what a token allows in org.
token_use :: proc(l:^Session,org:kai.Org_Id,secret:[32]u8) -> (scopes:authority.Scopes,error:kai.Error) {
    w:=body_make(org)
    kai.write_value(&w,secret)
    answer:=send(l,.Token_Use,&w) or_return
    if len(answer)!=1 {return {},session_fail(l,.Corrupt)}
    scopes=transmute(authority.Scopes)answer[0]
    if scopes-authority.SCOPES_ALL!={} {return {},session_fail(l,.Corrupt)}
    l.token_org,l.token=org,secret
    return scopes,.None
}

token_drop :: proc(l:^Session,org:kai.Org_Id,hash:[32]u8) -> kai.Error {
    w:=body_make(org)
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

// An address of the server's web view that signs a browser in as this
// device, once and within minutes, in allocator: there it sees what this
// device's role in each org of the server lets it see. The device is a member
// of one of them.
web_link :: proc(l:^Session,allocator:=context.temp_allocator) -> (link:string,error:kai.Error) {
    w:=kai.writer_make(context.temp_allocator)
    answer:=send(l,.Web_Link,&w) or_return
    r:=kai.Reader{data=answer}
    text:=kai.read_sized(&r)
    // A link is a web address of printable ASCII, so a terminal shows it as it is.
    web:=strings.has_prefix(text,"http://") || strings.has_prefix(text,"https://")
    for c in transmute([]u8)text {web&&=c>' ' && c<0x7f}
    if r.short || r.at!=len(r.data) || !web {return "",session_fail(l,.Corrupt)}
    clone,ce:=strings.clone(text,allocator)
    if ce!=nil {return "",.Out_Of_Memory}
    return clone,.None
}

// The orgs the server keeps, in allocator: what a server that follows it
// asks, with the secret of who runs it, which lets this connection read all of
// every org from then on and watch them all (watch of no org).
orgs_list :: proc(l:^Session,operator:[32]u8,allocator:=context.temp_allocator) -> (orgs:[]kai.Org_Id,error:kai.Error) {
    w:=kai.writer_make(context.temp_allocator)
    kai.write_value(&w,operator)
    answer:=send(l,.Orgs_List,&w) or_return
    r:=kai.Reader{data=answer}
    count:=int(kai.read_value(&r,u16le))
    if r.short || len(answer)!=2+count*size_of(kai.Org_Id) {return nil,session_fail(l,.Corrupt)}
    me:runtime.Allocator_Error
    if orgs,me=make([]kai.Org_Id,count,allocator);me!=nil {return nil,.Out_Of_Memory}
    copy(mem.slice_to_bytes(orgs),answer[2:])
    l.operator=operator
    return orgs,.None
}

// --- Refs and holds ---

// The bookmarks of a repository, the head each device pushed and the paths
// that are held, in allocator; doc: the bytes they were read from.
refs_read :: proc(l:^Session,org:kai.Org_Id,repo:kai.Repo_Id,allocator:=context.temp_allocator) -> (refs:authority.Refs,doc:[]u8,error:kai.Error) {
    w:=body_make(org)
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

// Moves this device's head of a repository to target, which the server holds whole.
head_set :: proc(l:^Session,org:kai.Org_Id,repo:kai.Repo_Id,target:kai.Revision) -> (m:Moved,error:kai.Error) {
    w:=body_make(org)
    kai.write_value(&w,repo)
    kai.write_value(&w,target)
    return moved_of(l,send(l,.Head_Set,&w))
}

// Moves the bookmark name of a repository from expect, where this machine
// saw it last (zero: nowhere), to next, which comes from expect: held is next
// when it moved, else where another machine moved it meanwhile. why: Publish,
// or Revert when next holds the files of a place the bookmark was at before.
bookmark_move :: proc(l:^Session,org:kai.Org_Id,repo:kai.Repo_Id,name:string,expect,next:kai.Revision,why:=authority.Move_Why.Publish) -> (m:Moved,error:kai.Error) {
    w:=body_make(org)
    kai.write_value(&w,repo)
    kai.write_value(&w,expect)
    kai.write_value(&w,next)
    kai.write_value(&w,why)
    kai.write_sized(&w,name)
    return moved_of(l,send(l,.Bookmark_Move,&w))
}

// The last limit lines of the log of what changed in an org, oldest first, in
// allocator: an admin's. A line that does not read as one is left out.
audit_read :: proc(l:^Session,org:kai.Org_Id,limit:int,allocator:=context.temp_allocator) -> (entries:[]authority.Audit_Entry,error:kai.Error) {
    w:=body_make(org)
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
// Stale when main has another. force: an admin's, over another's hold.
// Locked names the hold in the way in l.holder and l.holder_path.
lock_set :: proc(l:^Session,org:kai.Org_Id,repo:kai.Repo_Id,path:string,base:store.Hash,force:=false) -> kai.Error {
    return hold_set(l,org,repo,{path=path,kind=.Lock,holders={l.identity.key}},base,force)
}

// Sets the rule of path: who changes it besides its holders, by role (None:
// nobody by role). An admin's; it outlives every publish until dropped.
rule_set :: proc(l:^Session,org:kai.Org_Id,repo:kai.Repo_Id,path:string,min_role:kai.Role,holders:[]kai.Key,force:=false) -> kai.Error {
    return hold_set(l,org,repo,{path=path,kind=.Rule,min_role=min_role,holders=holders},{},force)
}

@(private)
hold_set :: proc(l:^Session,org:kai.Org_Id,repo:kai.Repo_Id,h:authority.Hold,base:store.Hash,force:bool) -> kai.Error {
    w:=body_make(org)
    kai.write_value(&w,repo)
    kai.write_value(&w,h.kind)
    kai.write_value(&w,h.min_role)
    kai.write_value(&w,u8(force))
    kai.write_value(&w,base)
    kai.write_sized(&w,h.path)
    kai.write_value(&w,u16le(len(h.holders)))
    for k in h.holders {kai.write_value(&w,k)}
    _,e:=send(l,.Hold_Set,&w)
    return e
}

// Drops the holds of paths this device may drop: its own locks; an admin's,
// rules too, and with force another's locks.
hold_drop :: proc(l:^Session,org:kai.Org_Id,repo:kai.Repo_Id,paths:[]string,force:=false) -> (dropped:int,error:kai.Error) {
    w:=body_make(org)
    kai.write_value(&w,repo)
    kai.write_value(&w,u8(force))
    kai.write_value(&w,u16le(len(paths)))
    for p in paths {kai.write_sized(&w,p)}
    answer:=send(l,.Hold_Drop,&w) or_return
    if len(answer)!=2 {return 0,session_fail(l,.Corrupt)}
    return int(answer[0])|int(answer[1])<<8,.None
}

// Removes objects (at most authority.OBLITERATED_MAX) from a repository for
// good: an admin's. added: how many were not removed before.
obliterate :: proc(l:^Session,org:kai.Org_Id,repo:kai.Repo_Id,objects:[]store.Hash) -> (added:int,error:kai.Error) {
    if len(objects)>authority.OBLITERATED_MAX {return 0,.Too_Large}
    w:=body_make(org)
    kai.write_value(&w,repo)
    kai.write_value(&w,u16le(len(objects)))
    for o in objects {kai.write_value(&w,o)}
    answer:=send(l,.Obliterate,&w) or_return
    if len(answer)!=2 {return 0,session_fail(l,.Corrupt)}
    return int(answer[0])|int(answer[1])<<8,.None
}

// --- The cache ---

// The output the org's cache keeps for each key, zero for a miss, into outputs.
cache_get :: proc(l:^Session,org:kai.Org_Id,keys:[]store.Hash,outputs:[]store.Hash) -> kai.Error {
    for at:=0;at<len(keys);at+=kai.WANT_MAX {
        part:=keys[at:min(len(keys),at+kai.WANT_MAX)]
        w:=body_make(org)
        kai.addresses_write(&w,part)
        answer:=send(l,.Cache_Get,&w) or_return
        if len(answer)!=len(part)*size_of(store.Hash) {return session_fail(l,.Corrupt)}
        copy(outputs[at:],mem.slice_data_cast([]store.Hash,answer))
    }
    return .None
}

// Names output as what key builds, once the server holds its chunks: the
// output that stands, which is another when a machine named one first.
cache_put :: proc(l:^Session,org:kai.Org_Id,key,output:store.Hash) -> (stands:store.Hash,error:kai.Error) {
    w:=body_make(org)
    kai.write_value(&w,key)
    kai.write_value(&w,output)
    answer:=send(l,.Cache_Put,&w) or_return
    if len(answer)!=size_of(store.Hash) {return {},session_fail(l,.Corrupt)}
    copy(stands[:],answer)
    return stands,.None
}

// What an org's cache holds: the bytes of its packs and its keys.
Cache_Stats :: struct {bytes:u64,entries:int}

cache_stats :: proc(l:^Session,org:kai.Org_Id) -> (stats:Cache_Stats,error:kai.Error) {
    w:=body_make(org)
    answer:=send(l,.Cache_Stats,&w) or_return
    if len(answer)!=8+4 {return {},session_fail(l,.Corrupt)}
    r:=kai.Reader{data=answer}
    stats.bytes=u64(kai.read_value(&r,u64le))
    stats.entries=int(kai.read_value(&r,u32le))
    return stats,.None
}

// Forgets the keys of the org's cache set or asked for since since (ns; 0:
// ever): an admin's. removed: how many.
cache_purge :: proc(l:^Session,org:kai.Org_Id,since:i64) -> (removed:int,error:kai.Error) {
    w:=body_make(org)
    kai.write_value(&w,i64le(since))
    answer:=send(l,.Cache_Purge,&w) or_return
    if len(answer)!=4 {return 0,session_fail(l,.Corrupt)}
    return int(transmute(u32le)[4]u8{answer[0],answer[1],answer[2],answer[3]}),.None
}

// Sets who writes the org's cache: an admin's.
cache_policy :: proc(l:^Session,org:kai.Org_Id,policy:authority.Cache_Policy) -> kai.Error {
    w:=body_make(org)
    kai.write_value(&w,policy)
    _,e:=send(l,.Org_Policy,&w)
    return e
}

// --- Watching ---

// What a server tells a connection that watches an org.
Event :: struct {
    kind:kai.Event_Kind,
    org:kai.Org_Id,   // what moved is of this org
    repo:kai.Repo_Id, // of Refs and Sessions
    from:kai.Key,     // of a Note
    note:[]u8,        // in the session's buffer until the next call
    meet:Meeting,     // of a Meet
    guest:Live_Peer,  // of a Session_Meet (collab.odin)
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
// it reads or the members of org move, and what its members send this device
// (note); of no org, on a session that proved the operator's secret
// (orgs_list), whenever any org or the refs of any of its repositories move.
// The session keeps up to EVENTS_HELD events that come while a later request
// waits for its answer, so it asks and watches on one connection.
watch :: proc(l:^Session,org:kai.Org_Id) -> kai.Error {
    if l.held==nil {
        me:runtime.Allocator_Error
        if l.held,me=new(Held,l.allocator);me!=nil {return .Out_Of_Memory}
    }
    w:=body_make(org)
    if w.failed {return .Out_Of_Memory}
    id:=ask(l,.Watch,w.data[:]) or_return
    // Its events may come before its answer.
    l.held.id=id
    _,e:=answer_wait(l,id)
    return e
}

// Keeps an event of the watch id that came while a request waited: false when
// the session does not watch, the event is of another or longer than any.
@(private)
event_keep :: proc(l:^Session,id:u32,bytes:[]u8) -> bool {
    h:=l.held
    if h==nil || id!=h.id || len(bytes)>EVENT_BYTES {return false}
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
event_wait :: proc(l:^Session,wait:time.Duration) -> (event:Event,error:kai.Error) {
    if l.c==nil {return {},.Unreachable}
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
            if time.tick_since(started)>=wait && !(l.cancel!=nil && sync.atomic_load(l.cancel)) {return {},.None}
            return {},session_fail(l,.Unreachable)
        }
        if kind!=.Event || len(body)<4 || l.held==nil || u32(body[0])|u32(body[1])<<8|u32(body[2])<<16|u32(body[3])<<24!=l.held.id {return {},session_fail(l,.Corrupt)}
        bytes=body[4:]
    }
    if len(bytes)<1+size_of(kai.Org_Id) || bytes[0]==0 || bytes[0]>u8(max(kai.Event_Kind)) {return {},session_fail(l,.Corrupt)}
    event.kind=kai.Event_Kind(bytes[0])
    copy(event.org[:],bytes[1:])
    rest:=bytes[1+size_of(kai.Org_Id):]
    #partial switch event.kind {
    case .Org:
        if len(rest)!=0 {return {},session_fail(l,.Corrupt)}
    case .Refs,.Sessions:
        if len(rest)!=size_of(kai.Repo_Id) {return {},session_fail(l,.Corrupt)}
        copy(event.repo[:],rest)
    case .Session_Meet:
        if !live_meet_parse(rest,&event.guest) {return {},session_fail(l,.Corrupt)}
        event.repo=event.guest.repo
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

// Sends bytes to the connections of member to that watch org: how many took it.
note :: proc(l:^Session,org:kai.Org_Id,to:kai.Key,bytes:[]u8) -> (delivered:int,error:kai.Error) {
    if len(bytes)>kai.NOTE_MAX {return 0,.Too_Large}
    w:=body_make(org)
    kai.write_value(&w,to)
    kai.write_bytes(&w,bytes)
    answer:=send(l,.Note,&w) or_return
    if len(answer)!=1 {return 0,session_fail(l,.Corrupt)}
    return int(answer[0]),.None
}
