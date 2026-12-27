package authority

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:slice"
import "core:strings"
import "mirai:kai"
import "mirai:store"

// What a repository's server holds beside its objects, in one document. Where
// each shared branch is, moved only from where its mover saw it (compare and
// swap, so of two publishes at once one holds and the other is told where the
// branch went), with who moved it there and when; its caller lets it move
// only to what comes from where it is, so what is published is never taken
// back. The heads each device
// pushed, one for each line of its work no branch has yet, which only that
// device adds and ends. The paths that are
// locked, each with what lies under it: a lock is one member's until it
// publishes that path to main or drops it, or an admin drops it, with no clock; a
// protected path is changed by whom an admin says, until an admin ends that. A move of a
// branch that changes a path under a lock that does not let its mover is
// refused in the same write that would move it, so what one holds nobody
// else publishes. The last MOVES_MAX moves of its branches, its journal, and
// the objects removed from it for good.

Branch :: struct {
    name:string,
    target:kai.Revision,
    by:kai.Key, // who moved it there
    at:i64,     // ns
    protected:bool, // it stays when main takes it in and nobody removes it, until an admin ends that
}

// The newest commit of a line a device backed up: what keeps its objects on
// the server without moving a branch.
Head :: struct {
    key:kai.Key,
    target:kai.Revision,
    at:i64, // ns when it was backed up
}

Move_Why :: enum u8 {
    Publish,
    Create,     // the move that made the branch, whatever its mover said
    Obliterate,
    Merge,      // main took the branch in, which removed it
}

// One move of a branch: zero from made it, zero to removed it.
Move :: struct {
    name:string,
    from,to:kai.Revision,
    by:kai.Key,
    at:i64, // ns
    why:Move_Why,
}

Lock_Kind :: enum u8 {
    Taken,     // one member edits the path
    Protected, // the path changes by its holders and by who has min_role (None: nobody by role)
}

Lock :: struct {
    path:string,
    kind:Lock_Kind,
    min_role:kai.Role, // of a Protected one; None in a Taken one
    by:kai.Key,        // who set it
    at:i64,            // ns
    holders:[]kai.Key, // sorted, each once; a Taken one has the one that holds it
}

// An object removed from the repository for good.
Obliterated :: struct {
    object:store.Hash,
    by:kai.Key,
    at:i64, // ns
}

Refs :: struct {
    private_overlay:kai.Revision, // never a root of the public store
    branches:[dynamic]Branch,      // sorted by name, each once
    heads:[dynamic]Head,              // sorted by key and target, each once
    locks:[dynamic]Lock,              // sorted by path, each once
    moves:[dynamic]Move,              // the last MOVES_MAX, oldest first
    obliterated:[dynamic]Obliterated, // sorted by object, each once
}

@(private)
head_id :: proc(h:^Head) -> [2][32]u8 {return {([32]u8)(h.key),([32]u8)(h.target)}}
@(private)
published_id :: proc(h:^Published) -> [2][32]u8 {return head_id(&h.head)}
@(private)
obliterated_id :: proc(o:^Obliterated) -> store.Hash {return o.object}
@(private)
text_of :: proc{branch_text,lock_text}
@(private)
branch_text :: proc(b:^Branch) -> string {return b.name}
@(private)
lock_text :: proc(h:^Lock) -> string {return h.path}

@(private)
refs_make :: proc(allocator:runtime.Allocator) -> Refs {
    return {
        branches=make([dynamic]Branch,allocator),
        heads=make([dynamic]Head,allocator),
        locks=make([dynamic]Lock,allocator),
        moves=make([dynamic]Move,allocator),
        obliterated=make([dynamic]Obliterated,allocator),
    }
}

// Where the branch name is; zero when there is none.
refs_branch :: proc(r:^Refs,name:string) -> kai.Revision {
    at,found:=place_text(r.branches[:],name)
    return found?r.branches[at].target:{}
}

// Moves the branch name from expect to next, as by at now, and keeps the
// move in the journal, whose oldest goes when it is full: zero expect makes
// it, zero next removes it. Moved, with where it is, when it is not at expect.
refs_branch_move :: proc(r:^Refs,name:string,expect,next:kai.Revision,by:kai.Key,now:i64,why:=Move_Why.Publish) -> (held:kai.Revision,error:Error) {
    if !branch_valid(name) || by=={} {return {},.Invalid_Argument}
    at,found:=place_text(r.branches[:],name)
    if found {held=r.branches[at].target}
    if held!=expect {return held,.Moved}
    switch {
    case next==held: return next,.None
    case next=={} && r.branches[at].protected: return held,.Protected
    case next=={}: ordered_remove(&r.branches,at)
    case found: r.branches[at]={r.branches[at].name,next,by,now,r.branches[at].protected}
    case: insert(&r.branches,at,Branch{name=name,target=next,by=by,at=now},BRANCHES_MAX) or_return
    }
    if len(r.moves)>=MOVES_MAX {ordered_remove(&r.moves,0)}
    if _,e:=append(&r.moves,Move{name,expect,next,by,now,expect=={}?.Create:why});e!=nil {return {},.Out_Of_Memory}
    return next,.None
}

// The objects removed from r for good, sorted, in allocator.
refs_obliterated :: proc(r:^Refs,allocator:=context.temp_allocator) -> (objects:[]store.Hash,error:Error) {
    e:runtime.Allocator_Error
    if objects,e=make([]store.Hash,len(r.obliterated),allocator);e!=nil {return nil,.Out_Of_Memory}
    for o,i in r.obliterated {objects[i]=o.object}
    return
}

// A head that a root (a branch or another head of its device) reaches.
Covered :: struct {
    head,by:kai.Revision,
}

// Ends the heads ended of the device key, and those of covered whose root
// stands after it, and adds one at target, unless it is zero. A device at
// HEADS_DEVICE_MAX, or in a repository at HEADS_MAX, gives up the oldest it
// backed up, evicted, so what it works on now is always taken; Too_Large when
// the repository is full of other devices' heads.
refs_head_set :: proc(r:^Refs,key:kai.Key,target:kai.Revision,ended:[]kai.Revision,now:i64,covered:[]Covered=nil) -> (evicted:kai.Revision,error:Error) {
    drop :: proc(r:^Refs,key:kai.Key,target:kai.Revision) {
        h:=Head{key=key,target=target}
        if at,found:=place(r.heads[:],head_id(&h));found {ordered_remove(&r.heads,at)}
    }
    for x in ended {drop(r,key,x)}
    for x in covered {
        stands:=x.by==target && target!={}
        for b in r.branches {stands||=b.target==x.by}
        if x.by!=x.head {
            root:=Head{key=key,target=x.by}
            _,found:=place(r.heads[:],head_id(&root))
            stands||=found
        }
        if stands {drop(r,key,x.head)}
    }
    if target=={} {return}
    next:=Head{key,target,now}
    at,found:=place(r.heads[:],head_id(&next))
    if found {
        r.heads[at]=next
        return
    }
    count,oldest:=0,-1
    for h,i in r.heads {
        if h.key!=key {continue}
        count+=1
        if oldest<0 || h.at<r.heads[oldest].at {oldest=i}
    }
    if count>=HEADS_DEVICE_MAX || count>0 && len(r.heads)>=HEADS_MAX {
        evicted=r.heads[oldest].target
        ordered_remove(&r.heads,oldest)
        if oldest<at {at-=1}
    }
    return evicted,insert(&r.heads,at,next,HEADS_MAX)
}

// Who stands behind a lock: its holder, or the admin that protected the path.
lock_holder :: proc(h:^Lock) -> kai.Key {
    return h.kind==.Taken?h.holders[0]:h.by
}

// Whether h lets who, of role in the repository, change its path.
lock_lets :: proc(h:^Lock,who:kai.Key,role:kai.Role) -> bool {
    if h.kind==.Taken {return h.holders[0]==who}
    _,listed:=place(h.holders,who)
    return listed || h.min_role!=.None && role>=h.min_role
}

// The lock of r on path, or on a folder above it, that does not let who, of
// role, change path; -1 when none.
refs_lock_against :: proc(r:^Refs,path:string,who:kai.Key,role:kai.Role) -> int {
    for end in 1..=len(path) {
        if end<len(path) && path[end]!='/' {continue}
        if at,found:=place_text(r.locks[:],path[:end]);found && !lock_lets(&r.locks[at],who,role) {return at}
    }
    return -1
}

// Sets h on r as who, of role, at now, or leaves the lock it has; changed
// says whether r did. A Taken one names who alone and goes on a path no other
// lock keeps from who, over none another took under it; a Protected one goes
// over any of its path but one another took. force (an admin's) sets either over
// any lock. Locked, with the lock in the way, otherwise. Its path and holders
// are made in allocator.
refs_lock_set :: proc(r:^Refs,h:Lock,who:kai.Key,role:kai.Role,force:bool,now:i64,allocator:runtime.Allocator) -> (stands:Lock,changed:bool,error:Error) {
    if !path_valid(h.path) || who=={} || h.kind>max(Lock_Kind) || !role_valid(h.min_role) || len(h.holders)>HOLDERS_MAX {return {},false,.Invalid_Argument}
    if h.kind==.Taken && (len(h.holders)!=1 || h.holders[0]!=who || h.min_role!=.None) {return {},false,.Invalid_Argument}
    for i in 0..<len(h.holders) {
        if h.holders[i]=={} || i>0 && bytes.compare(h.holders[i-1][:],h.holders[i][:])>=0 {return {},false,.Invalid_Argument}
    }
    at,found:=place_text(r.locks[:],h.path)
    if !force {
        if found {
            x:=&r.locks[at]
            if x.kind==.Taken && x.holders[0]==who && h.kind==.Taken {return x^,false,.None}
            if x.kind==.Taken && x.holders[0]!=who || x.kind==.Protected && h.kind==.Taken {return x^,false,.Locked}
        }
        if h.kind==.Taken {
            if against:=refs_lock_against(r,h.path,who,role);against>=0 {return r.locks[against],false,.Locked}
            under:=strings.concatenate({h.path,"/"},context.temp_allocator)
            for i,_:=place_text(r.locks[:],under);i<len(r.locks) && strings.has_prefix(r.locks[i].path,under);i+=1 {
                if x:=&r.locks[i];x.kind==.Taken && x.holders[0]!=who {return x^,false,.Locked}
            }
        }
    }
    kept:=h
    kept.by,kept.at=who,now
    e1,e2:runtime.Allocator_Error
    kept.path,e1=strings.clone(h.path,allocator)
    kept.holders,e2=slice.clone(h.holders,allocator)
    if e1!=nil || e2!=nil {return {},false,.Out_Of_Memory}
    if found {
        r.locks[at]=kept
    } else {
        insert(&r.locks,at,kept,LOCKS_MAX) or_return
    }
    return kept,true,.None
}

// Drops among paths the locks who, of role, may drop: its own; an
// admin's, protected paths too, and with force another's. Those it dropped
// go to dropped.
refs_lock_drop :: proc(r:^Refs,paths:[]string,who:kai.Key,role:kai.Role,force:bool,dropped:^[dynamic]Lock) -> Error {
    for path in paths {
        at,found:=place_text(r.locks[:],path)
        if !found {continue}
        x:=r.locks[at]
        own:=x.kind==.Taken && x.holders[0]==who
        if !own && (role!=.Admin || x.kind==.Taken && !force) {continue}
        if _,e:=append(dropped,x);e!=nil {return .Out_Of_Memory}
        ordered_remove(&r.locks,at)
    }
    return .None
}

// Whether who, of role, moves the branch name, which changes the files of
// changed (sorted): -1 when no lock keeps any from it, else the lock that keeps
// one from it. A move of main drops the locks of who on those paths: a lock is
// of the version main has, which no other branch changes.
refs_locks_pass :: proc(r:^Refs,name:string,changed:[]string,who:kai.Key,role:kai.Role) -> (against:int) {
    if len(r.locks)==0 {return -1}
    for path in changed {
        if against=refs_lock_against(r,path,who,role);against>=0 {return}
    }
    if name!=kai.BRANCH_DEFAULT {return -1}
    for path in changed {
        if at,found:=place_text(r.locks[:],path);found && r.locks[at].kind==.Taken {ordered_remove(&r.locks,at)}
    }
    return -1
}

@(private)
refs_encode :: proc(r:^Refs,allocator:runtime.Allocator) -> (w:kai.Writer) {
    w=doc_writer(.Refs,allocator)
    kai.write_value(&w,u16le(len(r.branches)))
    kai.write_value(&w,u16le(len(r.heads)))
    kai.write_value(&w,u16le(len(r.locks)))
    kai.write_value(&w,u16le(len(r.moves)))
    kai.write_value(&w,u16le(len(r.obliterated)))
    for b in r.branches {
        kai.write_sized(&w,b.name)
        kai.write_value(&w,b.target)
        kai.write_value(&w,b.by)
        kai.write_value(&w,i64le(b.at))
        kai.write_value(&w,u8(b.protected))
    }
    for h in r.heads {
        kai.write_value(&w,h.key)
        kai.write_value(&w,h.target)
        kai.write_value(&w,i64le(h.at))
    }
    for h in r.locks {
        kai.write_sized(&w,h.path)
        kai.write_value(&w,h.kind)
        kai.write_value(&w,h.min_role)
        kai.write_value(&w,h.by)
        kai.write_value(&w,i64le(h.at))
        kai.write_value(&w,u16le(len(h.holders)))
        for k in h.holders {kai.write_value(&w,k)}
    }
    for m in r.moves {
        kai.write_sized(&w,m.name)
        kai.write_value(&w,m.from)
        kai.write_value(&w,m.to)
        kai.write_value(&w,m.by)
        kai.write_value(&w,i64le(m.at))
        kai.write_value(&w,m.why)
    }
    for o in r.obliterated {
        kai.write_value(&w,o.object)
        kai.write_value(&w,o.by)
        kai.write_value(&w,i64le(o.at))
    }
    // The optional suffix leaves existing documents with no overlay unchanged.
    if r.private_overlay!={} {kai.write_value(&w,r.private_overlay)}
    return
}

// The refs of a document's body, whose texts stay in body.
@(private)
refs_decode :: proc(body:[]u8,allocator:runtime.Allocator) -> (refs:Refs,error:Error) {
    r:=kai.Reader{data=body}
    branches:=int(kai.read_value(&r,u16le))
    heads:=int(kai.read_value(&r,u16le))
    locks:=int(kai.read_value(&r,u16le))
    moves:=int(kai.read_value(&r,u16le))
    obliterated:=int(kai.read_value(&r,u16le))
    if r.short || branches>BRANCHES_MAX || heads>HEADS_MAX || locks>LOCKS_MAX || moves>MOVES_MAX || obliterated>OBLITERATED_MAX {return {},.Corrupt}
    refs=refs_make(allocator)
    for _ in 0..<branches {
        b:=Branch{name=kai.read_sized(&r),target=kai.read_value(&r,kai.Revision),by=kai.read_value(&r,kai.Key),at=i64(kai.read_value(&r,i64le))}
        protected:=kai.read_value(&r,u8)
        b.protected=protected==1
        at,found:=place_text(refs.branches[:],b.name)
        if r.short || found || at!=len(refs.branches) || b.target=={} || b.by=={} || protected>1 || !branch_valid(b.name) {return {},.Corrupt}
        if _,e:=append(&refs.branches,b);e!=nil {return {},.Out_Of_Memory}
    }
    for _ in 0..<heads {
        h:=Head{key=kai.read_value(&r,kai.Key),target=kai.read_value(&r,kai.Revision),at=i64(kai.read_value(&r,i64le))}
        at,found:=place(refs.heads[:],head_id(&h))
        if r.short || found || at!=len(refs.heads) || h.key=={} || h.target=={} {return {},.Corrupt}
        if _,e:=append(&refs.heads,h);e!=nil {return {},.Out_Of_Memory}
    }
    for _ in 0..<locks {
        h:=Lock{path=kai.read_sized(&r),kind=kai.read_value(&r,Lock_Kind),min_role=kai.read_value(&r,kai.Role),by=kai.read_value(&r,kai.Key),at=i64(kai.read_value(&r,i64le))}
        count:=int(kai.read_value(&r,u16le))
        if r.short || count>HOLDERS_MAX || h.kind>max(Lock_Kind) || !role_valid(h.min_role) || h.by=={} || !path_valid(h.path) {return {},.Corrupt}
        if h.kind==.Taken && (count!=1 || h.min_role!=.None) {return {},.Corrupt}
        holders,e:=make([dynamic]kai.Key,0,count,allocator)
        if e!=nil {return {},.Out_Of_Memory}
        for _ in 0..<count {
            k:=kai.read_value(&r,kai.Key)
            to,held:=place(holders[:],k)
            if r.short || held || to!=len(holders) || k=={} {return {},.Corrupt}
            append(&holders,k)
        }
        h.holders=holders[:]
        at,found:=place_text(refs.locks[:],h.path)
        if found || at!=len(refs.locks) {return {},.Corrupt}
        if _,ae:=append(&refs.locks,h);ae!=nil {return {},.Out_Of_Memory}
    }
    for _ in 0..<moves {
        m:=Move{name=kai.read_sized(&r),from=kai.read_value(&r,kai.Revision),to=kai.read_value(&r,kai.Revision),by=kai.read_value(&r,kai.Key),at=i64(kai.read_value(&r,i64le)),why=kai.read_value(&r,Move_Why)}
        // An obliterate moves no branch: it is kept where main stood.
        if r.short || (m.from==m.to)!=(m.why==.Obliterate) || m.by=={} || m.why>max(Move_Why) || !branch_valid(m.name) {return {},.Corrupt}
        if _,e:=append(&refs.moves,m);e!=nil {return {},.Out_Of_Memory}
    }
    for _ in 0..<obliterated {
        o:=Obliterated{object=kai.read_value(&r,store.Hash),by=kai.read_value(&r,kai.Key),at=i64(kai.read_value(&r,i64le))}
        at,found:=place(refs.obliterated[:],o.object)
        if r.short || found || at!=len(refs.obliterated) || o.object=={} || o.by=={} {return {},.Corrupt}
        if _,e:=append(&refs.obliterated,o);e!=nil {return {},.Out_Of_Memory}
    }
    if len(r.data)-r.at==size_of(kai.Revision) {
        refs.private_overlay=kai.read_value(&r,kai.Revision)
        if refs.private_overlay=={} {return {},.Corrupt}
    }
    if r.short || r.at!=len(r.data) {return {},.Corrupt}
    return refs,.None
}

// A repository with no document yet has no branch, head or lock.
@(private)
refs_load :: proc(b:Backing,repo:kai.Repo_Id,allocator:runtime.Allocator) -> (refs:Refs,version:Version,error:Error) {
    name:[DOC_NAME]u8
    body,held,e:=load(b,repo_doc("refs",repo,name[:]),.Refs,allocator)
    if e==.Missing {return refs_make(allocator),{},.None}
    if e!=.None {return {},{},e}
    refs=refs_decode(body,allocator) or_return
    return refs,held,.None
}

@(private)
refs_save :: proc(b:Backing,repo:kai.Repo_Id,refs:^Refs,expect:Version,allocator:runtime.Allocator) -> Error {
    w:=refs_encode(refs,allocator)
    name:[DOC_NAME]u8
    return save(b,repo_doc("refs",repo,name[:]),&w,expect)
}

@(private)
require_role :: proc(b:Backing,repo:kai.Repo_Id,actor:kai.Key,need:kai.Role,allocator:runtime.Allocator) -> (role:kai.Role,owner:[16]u8,error:Error) {
    return require_role_as(b,repo,user_of(b,actor),need,allocator)
}

require_role_as :: proc(b:Backing,repo:kai.Repo_Id,actor:kai.Principal_Id,need:kai.Role,allocator:runtime.Allocator) -> (role:kai.Role,owner:[16]u8,error:Error) {
    doc:=repo_read(b,repo,allocator) or_return
    role=repo_role(b,&doc,actor)
    if role<need {return {},{},.Unauthorized}
    return role,doc.owner.id,.None
}

// --- What a server calls, in allocator, which the caller frees at once.

// The refs of a repository: of who reads it (repo_role; who is zero for
// a reader with no key), or of a caller that vouches for a token that reads
// the team (scoped). Who writes nothing there is told of no head of a device,
// its owner's work, published or not. Who reads a public repository as anyone
// does, with no role of its own in it, is given its branches and no more: no
// lock and no journal, which name its members.
refs_read :: proc(b:Backing,repo:kai.Repo_Id,who:kai.Key,scoped:=false,allocator:=context.temp_allocator) -> (refs:Refs,error:Error) {
    who_id,revoked:=device_lookup(b,who)
    if revoked {return {},.Unauthorized}
    return refs_read_as(b,repo,who_id,scoped,allocator)
}

refs_read_as :: proc(b:Backing,repo:kai.Repo_Id,who_id:kai.Principal_Id,scoped:=false,allocator:=context.temp_allocator) -> (refs:Refs,error:Error) {
    doc:=repo_read(b,repo,allocator) or_return
    member:=repo_is_member(b,&doc,who_id)
    whole,writes:=scoped,scoped
    if !scoped {
        role:=repo_role(b,&doc,who_id)
        if role<.Reader {return {},.Unauthorized}
        whole=member
        writes=role>=.Writer
    }
    refs,_=refs_load(b,repo,allocator) or_return
    if !member {refs.private_overlay={}}
    if !writes {refs.heads=nil}
    if !whole {refs.locks,refs.moves=nil,nil}
    return
}

// The hub checks completeness and ancestry in the private store. A concurrent
// move returns its winner so the caller can merge and retry.
private_move :: proc(b:Backing,repo:kai.Repo_Id,actor:kai.Key,expect,next:kai.Revision,allocator:=context.temp_allocator) -> (held:kai.Revision,error:Error) {
    require_role(b,repo,actor,.Writer,allocator) or_return
    if next=={} {return {},.Invalid_Argument}
    for _ in 0..<UPDATE_TRIES {
        refs,version:=refs_load(b,repo,allocator) or_return
        if refs.private_overlay!=expect {return refs.private_overlay,.Moved}
        refs.private_overlay=next
        if e:=refs_save(b,repo,&refs,version,allocator);e!=.Conflict {return next,e}
    }
    return {},.Busy
}

// Moves a branch of a repository from expect to next: a writer's. The
// caller checked that every object next reaches is on the server, so a
// branch never names what the server lacks, and that next comes from
// expect, so what is published only moves forward. Moved gives where it is.
// ids: the commit ids of expect and next, which the log names them by.
// changed: the paths whose files differ from expect to next, sorted; Locked,
// with the lock in stands, when one keeps a path of them from actor
// (refs_holds_pass), and a move of main drops actor's locks of them.
// Zero next removes the branch, which main and a protected one refuse: its
// objects stay until a sweep finds nothing else that reaches them. alone: the
// caller found main not to reach expect, so the branch may be all that holds
// it, and its mover did not force it: Unmerged. main only moves forward, so
// what it reached as the caller looked it reaches still.
// taken: the branches main takes in with the move, which go in the same write,
// each if it is still there: one published to since stays, as a protected one.
branch_move :: proc(b:Backing,repo:kai.Repo_Id,actor:kai.Key,name:string,expect,next:kai.Revision,now:i64,ids:=[2]kai.Commit_Id{},changed:[]string=nil,stands:^Lock=nil,taken:[]Branch=nil,alone:=false,allocator:=context.temp_allocator,principal:=kai.Principal_Id{},journal:=kai.Key{}) -> (held:kai.Revision,error:Error) {
    user,by:=principal,journal
    if user=={} {user,by=user_of(b,actor),actor}
    role,owner:=require_role_as(b,repo,user,.Writer,allocator) or_return
    if next=={} && name==kai.BRANCH_DEFAULT {return {},.Invalid_Argument}
    for _ in 0..<UPDATE_TRIES {
        refs,version:=refs_load(b,repo,allocator) or_return
        moved:Error
        if held,moved=refs_branch_move(&refs,name,expect,next,by,now);moved!=.None || next==expect {return held,moved}
        if next=={} && alone {return expect,.Unmerged}
        if against:=refs_locks_pass(&refs,name,changed,actor,role);against>=0 {
            if stands!=nil {stands^=refs.locks[against]}
            return expect,.Locked
        }
        gone:=make([dynamic]string,allocator)
        for x in taken {
            at,found:=place_text(refs.branches[:],x.name)
            if !found || refs.branches[at].target!=x.target || refs.branches[at].protected {continue}
            refs_branch_move(&refs,x.name,x.target,{},by,now,.Merge) or_return
            if _,e:=append(&gone,x.name);e!=nil {return {},.Out_Of_Memory}
        }
        if e:=refs_save(b,repo,&refs,version,allocator);e!=.Conflict {
            from,to:=ids[0],ids[1]
            for x in gone {e=logged_as(e,b,owner,repo,{device=actor,principal=user},now,allocator,"branch %s removed: main holds all of it",x)}
            switch {
            case expect=={}: return held,logged_as(e,b,owner,repo,{device=actor,principal=user},now,allocator,"branch %s made at %s",name,short(to[:]))
            case next=={}: return held,logged_as(e,b,owner,repo,{device=actor,principal=user},now,allocator,"branch %s removed, from %s",name,short(from[:]))
            }
            return held,logged_as(e,b,owner,repo,{device=actor,principal=user},now,allocator,"branch %s moved from %s to %s: push",name,short(from[:]),short(to[:]))
        }
    }
    return {},.Busy
}

// Protects the branch name of a repository, or ends that: an admin's. One
// protected stays when main takes it in, and nobody removes it. main is never
// removed: Invalid_Argument.
branch_protect :: proc(b:Backing,repo:kai.Repo_Id,actor:kai.Key,name:string,protected:bool,now:i64,allocator:=context.temp_allocator) -> Error {
    _,owner:=require_role(b,repo,actor,.Admin,allocator) or_return
    if !branch_valid(name) || name==kai.BRANCH_DEFAULT {return .Invalid_Argument}
    for _ in 0..<UPDATE_TRIES {
        refs,version:=refs_load(b,repo,allocator) or_return
        at,found:=place_text(refs.branches[:],name)
        if !found {return .Missing}
        if refs.branches[at].protected==protected {return .None}
        refs.branches[at].protected=protected
        if e:=refs_save(b,repo,&refs,version,allocator);e!=.Conflict {
            return logged(e,b,owner,repo,actor,now,allocator,"branch %s %s",name,protected?"protected":"no longer protected")
        }
    }
    return .Busy
}

// Adds a head of actor's device at target (zero: none) and at each of kept, and
// ends its heads ended, and those of covered, in the same write: a writer's,
// and only its own. The log names one that went to make room (refs_head_set).
head_set :: proc(b:Backing,repo:kai.Repo_Id,actor:kai.Key,target:kai.Revision,now:i64,ended:[]kai.Revision=nil,covered:[]Covered=nil,kept:[]kai.Revision=nil,allocator:=context.temp_allocator) -> Error {
    _,owner:=require_role(b,repo,actor,.Writer,allocator) or_return
    for _ in 0..<UPDATE_TRIES {
        refs,version:=refs_load(b,repo,allocator) or_return
        gone:=make([dynamic]kai.Revision,allocator)
        evicted:=refs_head_set(&refs,actor,target,ended,now,covered) or_return
        if evicted!={} {append(&gone,evicted)}
        for x in kept {
            evicted=refs_head_set(&refs,actor,x,nil,now) or_return
            if evicted!={} {append(&gone,evicted)}
        }
        e:=refs_save(b,repo,&refs,version,allocator)
        if e==.Conflict {continue}
        for &x in gone {
            e=logged(e,b,owner,repo,actor,now,allocator,"backup %s ended: a device keeps its newest %d",short(x[:]),HEADS_DEVICE_MAX)
        }
        return e
    }
    return .Busy
}

// Ends the heads of the device key at targets, whatever reaches them: its own
// as a writer, another's (a machine that is lost, lines nobody goes on with)
// as an admin, which the log says. retired: how many there were.
head_retire :: proc(b:Backing,repo:kai.Repo_Id,actor,key:kai.Key,targets:[]kai.Revision,now:i64,allocator:=context.temp_allocator) -> (retired:int,error:Error) {
    _,owner:=require_role(b,repo,actor,key==actor?.Writer:.Admin,allocator) or_return
    for _ in 0..<UPDATE_TRIES {
        refs,version:=refs_load(b,repo,allocator) or_return
        before:=len(refs.heads)
        refs_head_set(&refs,key,{},targets,now) or_return
        retired=before-len(refs.heads)
        if retired==0 {return 0,.None}
        e:=refs_save(b,repo,&refs,version,allocator)
        if e==.Conflict {continue}
        k:=key
        if key!=actor {e=logged(e,b,owner,repo,actor,now,allocator,"%d backups of device %s ended",retired,short(k[:]))}
        return retired,e
    }
    return 0,.Busy
}

// Sets the lock h of a repository as actor at now (refs_lock_set): a Taken one
// is a writer's and names actor alone, a Protected one an admin's, and force too.
// main: where the branch main stood when the caller checked h against
// its file there; Moved when it moved since, for the check to be made again.
// Locked gives the lock in the way in stands. A Protected one, and one set over
// another's, goes in the team's log.
lock_set :: proc(b:Backing,repo:kai.Repo_Id,actor:kai.Key,h:Lock,now:i64,force:=false,main:=kai.Revision{},allocator:=context.temp_allocator) -> (stands:Lock,error:Error) {
    role,owner:=require_role(b,repo,actor,.Writer,allocator) or_return
    if (force || h.kind==.Protected) && role!=.Admin {return {},.Unauthorized}
    for _ in 0..<UPDATE_TRIES {
        refs,version:=refs_load(b,repo,allocator) or_return
        if h.kind==.Taken && refs_branch(&refs,kai.BRANCH_DEFAULT)!=main {return {},.Moved}
        was:Lock
        if at,found:=place_text(refs.locks[:],h.path);found {was=refs.locks[at]}
        changed:bool
        set:Error
        if stands,changed,set=refs_lock_set(&refs,h,actor,role,force,now,allocator);set!=.None || !changed {return stands,set}
        e:=refs_save(b,repo,&refs,version,allocator)
        if e==.Conflict {continue}
        other:=was.by!={} && lock_holder(&was)!=actor
        switch {
        case h.kind==.Protected: return stands,logged(e,b,owner,repo,actor,now,allocator,"protected path %s: %s",h.path,protected_text(&stands,allocator))
        case other: return stands,logged(e,b,owner,repo,actor,now,allocator,"lock of %s taken over",h.path)
        }
        return stands,e
    }
    return {},.Busy
}

// Drops the locks among paths actor may drop (refs_lock_drop): its own;
// an admin's, protected paths too, and with force another's. How many it
// dropped; those that were not actor's own locks go in the team's log.
lock_drop :: proc(b:Backing,repo:kai.Repo_Id,actor:kai.Key,paths:[]string,now:i64,force:=false,allocator:=context.temp_allocator) -> (count:int,error:Error) {
    return lock_drop_as(b,repo,user_of(b,actor),paths,now,force,allocator,actor)
}

lock_drop_as :: proc(b:Backing,repo:kai.Repo_Id,user:kai.Principal_Id,paths:[]string,now:i64,force:=false,allocator:=context.temp_allocator,actor:=kai.Key{}) -> (count:int,error:Error) {
    role,owner:=require_role_as(b,repo,user,.Writer,allocator) or_return
    if force && role!=.Admin {return 0,.Unauthorized}
    for _ in 0..<UPDATE_TRIES {
        refs,version:=refs_load(b,repo,allocator) or_return
        dropped:=make([dynamic]Lock,allocator)
        refs_lock_drop(&refs,paths,actor,role,force,&dropped) or_return
        if len(dropped)==0 {return 0,.None}
        e:=refs_save(b,repo,&refs,version,allocator)
        if e==.Conflict {continue}
        for &x in dropped {
            if x.kind==.Taken && x.holders[0]==actor {continue}
            e=logged_as(e,b,owner,repo,{device=actor,principal=user},now,allocator,"%s %s dropped",x.kind==.Protected?"protected path":"lock of",x.path)
        }
        return len(dropped),e
    }
    return 0,.Busy
}

// Removes objects from a repository for good, as actor at now: an admin's.
// Each one not removed yet becomes a tombstone of refs.obliterated, which no
// commit is rewritten for and no branch goes back over: the journal keeps
// the move why Obliterate of main where it stands, and the team's log a line.
// added: how many were not removed before; Too_Large past OBLITERATED_MAX.
obliterate :: proc(b:Backing,repo:kai.Repo_Id,actor:kai.Key,objects:[]store.Hash,now:i64,allocator:=context.temp_allocator) -> (added:int,error:Error) {
    _,owner:=require_role(b,repo,actor,.Admin,allocator) or_return
    for o in objects {
        if o=={} {return 0,.Invalid_Argument}
    }
    for _ in 0..<UPDATE_TRIES {
        refs,version:=refs_load(b,repo,allocator) or_return
        added=0
        for o in objects {
            at,found:=place(refs.obliterated[:],o)
            if found {continue}
            insert(&refs.obliterated,at,Obliterated{o,actor,now},OBLITERATED_MAX) or_return
            added+=1
        }
        if added==0 {return 0,.None}
        if main:=refs_branch(&refs,kai.BRANCH_DEFAULT);main!={} {
            if len(refs.moves)>=MOVES_MAX {ordered_remove(&refs.moves,0)}
            if _,e:=append(&refs.moves,Move{kai.BRANCH_DEFAULT,main,main,actor,now,.Obliterate});e!=nil {return 0,.Out_Of_Memory}
        }
        if e:=refs_save(b,repo,&refs,version,allocator);e!=.Conflict {return added,logged(e,b,owner,repo,actor,now,allocator,"%d objects removed for good",added)}
    }
    return 0,.Busy
}

// Who may change a protected path, as a line of the log says it.
@(private)
protected_text :: proc(h:^Lock,allocator:runtime.Allocator) -> string {
    sb:=strings.builder_make(allocator)
    words:=ROLE_WORDS
    if h.min_role!=.None {fmt.sbprintf(&sb,"%ss and up",words[h.min_role])}
    for &k in h.holders {fmt.sbprintf(&sb,"%s%s",strings.builder_len(sb)>0?", ":"",short(k[:]))}
    if strings.builder_len(sb)==0 {return "nobody"}
    return strings.to_string(sb)
}

// A head a branch reaches, and where that branch was as its caller looked.
Published :: struct {
    using head:Head,
    by:kai.Revision,
}

// Ends the heads a repository's server no longer keeps as roots: those of
// published (in the order of refs.heads), which its caller found a branch to
// reach, while a branch is where that one was in the very refs this writes
// over: one removed or moved since leaves its heads to the next sweep; and
// those of devices that are no member of the team, unless one left it since
// left_after (ns). The head of a member never ends by its age. What only an
// ended head reached leaves the server at a later sweep.
heads_retire :: proc(b:Backing,repo:kai.Repo_Id,published:[]Published,left_after:i64,allocator:=context.temp_allocator) -> (retired:int,error:Error) {
    doc:=repo_read(b,repo,allocator) or_return
    o:Team
    if doc.owner.kind==.Team {o=team_read(b,kai.Team_Id(doc.owner.id),allocator) or_return}
    for _ in 0..<UPDATE_TRIES {
        refs,version:=refs_load(b,repo,allocator) or_return
        retired=0
        stands:=make(map[kai.Revision]struct{},allocator)
        for x in refs.branches {stands[x.target]={}}
        #reverse for &h,i in refs.heads {
            at,reached:=place(published,head_id(&h))
            reached&&=published[at].by in stands
            user,_:=device_lookup(b,h.key)
            member:=repo_is_member(b,&doc,user)
            recent:=false
            for d in o.departed {if d.user==user && d.left_at>=left_after {recent=true}}
            if !reached && (member || recent) {continue}
            ordered_remove(&refs.heads,i)
            retired+=1
        }
        if retired==0 {return 0,.None}
        if e:=refs_save(b,repo,&refs,version,allocator);e!=.Conflict {return retired,e}
    }
    return 0,.Busy
}
