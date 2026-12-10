package authority

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:slice"
import "core:strings"
import "mirai:kai"
import "mirai:store"

// What a repository's server holds beside its objects, in one document. Where
// each shared bookmark is, moved only from where its mover saw it (compare and
// swap, so of two publishes at once one holds and the other is told where the
// bookmark went), with who moved it there and when; its caller lets it move
// only to what comes from where it is, so what is published is never taken
// back. The head each device
// pushed, which only that device moves and so never races. The paths that are
// held, each with what lies under it: a lock is one member's until it
// publishes that path or drops it, or an admin drops it, with no clock; a
// rule says who changes a path for as long as an admin keeps it. A move of a
// bookmark that changes a path under a hold that does not let its mover is
// refused in the same write that would move it, so what one holds nobody
// else publishes. The last MOVES_MAX moves of its bookmarks, its journal, and
// the objects removed from it for good.

Bookmark :: struct {
    name:string,
    target:kai.Revision,
    by:kai.Key, // who moved it there
    at:i64,     // ns
}

// The newest change a device backed up: what keeps its objects on the server
// without moving a bookmark.
Head :: struct {
    key:kai.Key,
    target:kai.Revision,
    moved:i64, // ns
}

Move_Why :: enum u8 {
    Publish,
    Create,     // the move that made the bookmark, whatever its mover said
    Revert,     // to a new change with the files of an earlier place of the bookmark
    Obliterate,
}

// One move of a bookmark: zero from made it, zero to removed it.
Move :: struct {
    name:string,
    from,to:kai.Revision,
    by:kai.Key,
    at:i64, // ns
    why:Move_Why,
}

Hold_Kind :: enum u8 {
    Lock, // one member edits the path
    Rule, // the path changes by its holders and by who has min_role (None: nobody by role)
}

Hold :: struct {
    path:string,
    kind:Hold_Kind,
    min_role:kai.Role, // of a Rule; None in a Lock
    by:kai.Key,        // who set it
    at:i64,            // ns
    holders:[]kai.Key, // sorted, each once; a Lock has the one that holds it
}

// An object removed from the repository for good.
Obliterated :: struct {
    object:store.Hash,
    by:kai.Key,
    at:i64, // ns
}

Refs :: struct {
    bookmarks:[dynamic]Bookmark,      // sorted by name, each once
    heads:[dynamic]Head,              // sorted by key, each once
    holds:[dynamic]Hold,              // sorted by path, each once
    moves:[dynamic]Move,              // the last MOVES_MAX, oldest first
    obliterated:[dynamic]Obliterated, // sorted by object, each once
}

@(private)
head_id :: proc(h:^Head) -> kai.Key {return h.key}
@(private)
obliterated_id :: proc(o:^Obliterated) -> store.Hash {return o.object}
@(private)
text_of :: proc{bookmark_text,hold_text}
@(private)
bookmark_text :: proc(b:^Bookmark) -> string {return b.name}
@(private)
hold_text :: proc(h:^Hold) -> string {return h.path}

@(private)
refs_make :: proc(allocator:runtime.Allocator) -> Refs {
    return {
        bookmarks=make([dynamic]Bookmark,allocator),
        heads=make([dynamic]Head,allocator),
        holds=make([dynamic]Hold,allocator),
        moves=make([dynamic]Move,allocator),
        obliterated=make([dynamic]Obliterated,allocator),
    }
}

// Where the bookmark name is; zero when there is none.
refs_bookmark :: proc(r:^Refs,name:string) -> kai.Revision {
    at,found:=place_text(r.bookmarks[:],name)
    return found?r.bookmarks[at].target:{}
}

// Moves the bookmark name from expect to next, as by at now, and keeps the
// move in the journal, whose oldest goes when it is full: zero expect makes
// it, zero next removes it. Moved, with where it is, when it is not at expect.
refs_bookmark_move :: proc(r:^Refs,name:string,expect,next:kai.Revision,by:kai.Key,now:i64,why:=Move_Why.Publish) -> (held:kai.Revision,error:Error) {
    if !bookmark_valid(name) || by=={} || why>=.Obliterate {return {},.Invalid_Argument}
    at,found:=place_text(r.bookmarks[:],name)
    if found {held=r.bookmarks[at].target}
    if held!=expect {return held,.Moved}
    switch {
    case next==held: return next,.None
    case next=={}: ordered_remove(&r.bookmarks,at)
    case found: r.bookmarks[at]={r.bookmarks[at].name,next,by,now}
    case: insert(&r.bookmarks,at,Bookmark{name,next,by,now},BOOKMARKS_MAX) or_return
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

// Sets the head of the device key; zero target removes it.
refs_head_set :: proc(r:^Refs,key:kai.Key,target:kai.Revision,now:i64) -> Error {
    at,found:=place(r.heads[:],key)
    switch {
    case target=={}: if found {ordered_remove(&r.heads,at)}
    case found: r.heads[at]={key,target,now}
    case: return insert(&r.heads,at,Head{key,target,now},HEADS_MAX)
    }
    return .None
}

// Who stands behind a hold: a lock's holder, or the admin that set the rule.
hold_holder :: proc(h:^Hold) -> kai.Key {
    return h.kind==.Lock?h.holders[0]:h.by
}

// Whether h lets who, of role in the repository, change what it holds.
hold_lets :: proc(h:^Hold,who:kai.Key,role:kai.Role) -> bool {
    if h.kind==.Lock {return h.holders[0]==who}
    _,listed:=place(h.holders,who)
    return listed || h.min_role!=.None && role>=h.min_role
}

// The hold of r on path, or on a folder above it, that does not let who, of
// role, change path; -1 when none.
refs_hold_against :: proc(r:^Refs,path:string,who:kai.Key,role:kai.Role) -> int {
    for end in 1..=len(path) {
        if end<len(path) && path[end]!='/' {continue}
        if at,found:=place_text(r.holds[:],path[:end]);found && !hold_lets(&r.holds[at],who,role) {return at}
    }
    return -1
}

// Sets h on r as who, of role, at now, or leaves the hold it has; changed
// says whether r did. A lock names who alone and goes on a path no other
// hold keeps from who, over no other's lock under it; a rule goes over any
// hold of its path but another's lock. force (an admin's) sets either over
// any hold. Locked, with the hold in the way, otherwise. Its path and holders
// are made in allocator.
refs_hold_set :: proc(r:^Refs,h:Hold,who:kai.Key,role:kai.Role,force:bool,now:i64,allocator:runtime.Allocator) -> (stands:Hold,changed:bool,error:Error) {
    if !path_valid(h.path) || who=={} || h.kind>max(Hold_Kind) || !role_valid(h.min_role) || len(h.holders)>HOLDERS_MAX {return {},false,.Invalid_Argument}
    if h.kind==.Lock && (len(h.holders)!=1 || h.holders[0]!=who || h.min_role!=.None) {return {},false,.Invalid_Argument}
    for i in 0..<len(h.holders) {
        if h.holders[i]=={} || i>0 && bytes.compare(h.holders[i-1][:],h.holders[i][:])>=0 {return {},false,.Invalid_Argument}
    }
    at,found:=place_text(r.holds[:],h.path)
    if !force {
        if found {
            x:=&r.holds[at]
            if x.kind==.Lock && x.holders[0]==who && h.kind==.Lock {return x^,false,.None}
            if x.kind==.Lock && x.holders[0]!=who || x.kind==.Rule && h.kind==.Lock {return x^,false,.Locked}
        }
        if h.kind==.Lock {
            if against:=refs_hold_against(r,h.path,who,role);against>=0 {return r.holds[against],false,.Locked}
            under:=strings.concatenate({h.path,"/"},context.temp_allocator)
            for i,_:=place_text(r.holds[:],under);i<len(r.holds) && strings.has_prefix(r.holds[i].path,under);i+=1 {
                if x:=&r.holds[i];x.kind==.Lock && x.holders[0]!=who {return x^,false,.Locked}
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
        r.holds[at]=kept
    } else {
        insert(&r.holds,at,kept,HOLDS_MAX) or_return
    }
    return kept,true,.None
}

// Drops among paths the holds who, of role, may drop: its own locks; an
// admin's, rules too, and with force another's locks. The holds it dropped
// go to dropped.
refs_hold_drop :: proc(r:^Refs,paths:[]string,who:kai.Key,role:kai.Role,force:bool,dropped:^[dynamic]Hold) -> Error {
    for path in paths {
        at,found:=place_text(r.holds[:],path)
        if !found {continue}
        x:=r.holds[at]
        own:=x.kind==.Lock && x.holders[0]==who
        if !own && (role!=.Admin || x.kind==.Lock && !force) {continue}
        if _,e:=append(dropped,x);e!=nil {return .Out_Of_Memory}
        ordered_remove(&r.holds,at)
    }
    return .None
}

// Whether who, of role, moves a bookmark that changes the files of changed
// (sorted): -1 when no hold keeps any from it, and then the locks of who on
// those paths are dropped, as what they held is published; else the hold
// that keeps one from it, and nothing is dropped.
refs_holds_pass :: proc(r:^Refs,changed:[]string,who:kai.Key,role:kai.Role) -> (against:int) {
    if len(r.holds)==0 {return -1}
    for path in changed {
        if against=refs_hold_against(r,path,who,role);against>=0 {return}
    }
    for path in changed {
        if at,found:=place_text(r.holds[:],path);found && r.holds[at].kind==.Lock {ordered_remove(&r.holds,at)}
    }
    return -1
}

@(private)
refs_encode :: proc(r:^Refs,allocator:runtime.Allocator) -> (w:kai.Writer) {
    w=doc_writer(.Refs,allocator)
    kai.write_value(&w,u16le(len(r.bookmarks)))
    kai.write_value(&w,u16le(len(r.heads)))
    kai.write_value(&w,u16le(len(r.holds)))
    kai.write_value(&w,u16le(len(r.moves)))
    kai.write_value(&w,u16le(len(r.obliterated)))
    for b in r.bookmarks {
        kai.write_sized(&w,b.name)
        kai.write_value(&w,b.target)
        kai.write_value(&w,b.by)
        kai.write_value(&w,i64le(b.at))
    }
    for h in r.heads {
        kai.write_value(&w,h.key)
        kai.write_value(&w,h.target)
        kai.write_value(&w,i64le(h.moved))
    }
    for h in r.holds {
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
    return
}

// The refs of a document's body, whose texts stay in body.
@(private)
refs_decode :: proc(body:[]u8,allocator:runtime.Allocator) -> (refs:Refs,error:Error) {
    r:=kai.Reader{data=body}
    bookmarks:=int(kai.read_value(&r,u16le))
    heads:=int(kai.read_value(&r,u16le))
    holds:=int(kai.read_value(&r,u16le))
    moves:=int(kai.read_value(&r,u16le))
    obliterated:=int(kai.read_value(&r,u16le))
    if r.short || bookmarks>BOOKMARKS_MAX || heads>HEADS_MAX || holds>HOLDS_MAX || moves>MOVES_MAX || obliterated>OBLITERATED_MAX {return {},.Corrupt}
    refs=refs_make(allocator)
    for _ in 0..<bookmarks {
        b:=Bookmark{name=kai.read_sized(&r),target=kai.read_value(&r,kai.Revision),by=kai.read_value(&r,kai.Key),at=i64(kai.read_value(&r,i64le))}
        at,found:=place_text(refs.bookmarks[:],b.name)
        if r.short || found || at!=len(refs.bookmarks) || b.target=={} || b.by=={} || !bookmark_valid(b.name) {return {},.Corrupt}
        if _,e:=append(&refs.bookmarks,b);e!=nil {return {},.Out_Of_Memory}
    }
    for _ in 0..<heads {
        h:=Head{key=kai.read_value(&r,kai.Key),target=kai.read_value(&r,kai.Revision),moved=i64(kai.read_value(&r,i64le))}
        at,found:=place(refs.heads[:],h.key)
        if r.short || found || at!=len(refs.heads) || h.key=={} || h.target=={} {return {},.Corrupt}
        if _,e:=append(&refs.heads,h);e!=nil {return {},.Out_Of_Memory}
    }
    for _ in 0..<holds {
        h:=Hold{path=kai.read_sized(&r),kind=kai.read_value(&r,Hold_Kind),min_role=kai.read_value(&r,kai.Role),by=kai.read_value(&r,kai.Key),at=i64(kai.read_value(&r,i64le))}
        count:=int(kai.read_value(&r,u16le))
        if r.short || count>HOLDERS_MAX || h.kind>max(Hold_Kind) || !role_valid(h.min_role) || h.by=={} || !path_valid(h.path) {return {},.Corrupt}
        if h.kind==.Lock && (count!=1 || h.min_role!=.None) {return {},.Corrupt}
        holders,e:=make([dynamic]kai.Key,0,count,allocator)
        if e!=nil {return {},.Out_Of_Memory}
        for _ in 0..<count {
            k:=kai.read_value(&r,kai.Key)
            to,held:=place(holders[:],k)
            if r.short || held || to!=len(holders) || k=={} {return {},.Corrupt}
            append(&holders,k)
        }
        h.holders=holders[:]
        at,found:=place_text(refs.holds[:],h.path)
        if found || at!=len(refs.holds) {return {},.Corrupt}
        if _,ae:=append(&refs.holds,h);ae!=nil {return {},.Out_Of_Memory}
    }
    for _ in 0..<moves {
        m:=Move{name=kai.read_sized(&r),from=kai.read_value(&r,kai.Revision),to=kai.read_value(&r,kai.Revision),by=kai.read_value(&r,kai.Key),at=i64(kai.read_value(&r,i64le)),why=kai.read_value(&r,Move_Why)}
        // An obliterate moves no bookmark: it is kept where main stood.
        if r.short || (m.from==m.to)!=(m.why==.Obliterate) || m.by=={} || m.why>max(Move_Why) || !bookmark_valid(m.name) {return {},.Corrupt}
        if _,e:=append(&refs.moves,m);e!=nil {return {},.Out_Of_Memory}
    }
    for _ in 0..<obliterated {
        o:=Obliterated{object=kai.read_value(&r,store.Hash),by=kai.read_value(&r,kai.Key),at=i64(kai.read_value(&r,i64le))}
        at,found:=place(refs.obliterated[:],o.object)
        if r.short || found || at!=len(refs.obliterated) || o.object=={} || o.by=={} {return {},.Corrupt}
        if _,e:=append(&refs.obliterated,o);e!=nil {return {},.Out_Of_Memory}
    }
    if r.short || r.at!=len(r.data) {return {},.Corrupt}
    return refs,.None
}

// A repository with no document yet has no bookmark, head or hold.
@(private)
refs_load :: proc(b:Backing,org:kai.Org_Id,repo:kai.Repo_Id,allocator:runtime.Allocator) -> (refs:Refs,version:Version,error:Error) {
    name:[DOC_NAME]u8
    body,held,e:=load(b,repo_doc("refs",org,repo,name[:]),.Refs,allocator)
    if e==.Missing {return refs_make(allocator),{},.None}
    if e!=.None {return {},{},e}
    refs=refs_decode(body,allocator) or_return
    return refs,held,.None
}

@(private)
refs_save :: proc(b:Backing,org:kai.Org_Id,repo:kai.Repo_Id,refs:^Refs,expect:Version,allocator:runtime.Allocator) -> Error {
    w:=refs_encode(refs,allocator)
    name:[DOC_NAME]u8
    return save(b,repo_doc("refs",org,repo,name[:]),&w,expect)
}

// The role of actor in a repository the org lists (org_repo_role):
// Unauthorized below need, Missing to a member when the org does not list
// the repository.
@(private)
repo_role :: proc(b:Backing,org:kai.Org_Id,repo:kai.Repo_Id,actor:kai.Key,need:kai.Role,allocator:runtime.Allocator) -> (role:kai.Role,error:Error) {
    o,_:=org_load(b,org,allocator) or_return
    role=repo_seen(&o,repo,actor) or_return
    if role<need {return {},.Unauthorized}
    return role,.None
}

// The role of who in a repository of o it reads. One it does not read is the
// same to it whether the org lists it or not: Missing to who reads the org,
// Unauthorized to anyone else, who so learns nothing of which there are.
repo_seen :: proc(o:^Org,repo:kai.Repo_Id,who:kai.Key) -> (role:kai.Role,error:Error) {
    if _,listed:=org_repo(o,repo);listed {
        if role=org_repo_role(o,repo,who);role>=.Reader {return role,.None}
    }
    if own,_:=org_role(o,who);own>=.Reader {return {},.Missing}
    return {},.Unauthorized
}

// --- What a server calls, in allocator, which the caller frees at once.

// The refs of a repository: of who reads it (org_repo_role; who is zero for
// a reader with no key), or of a caller that vouches for a token that reads
// the org (scoped). Who reads a public repository as anyone does, with no
// role of its own in it, is given what was published and no more: its
// bookmarks, with no head of a device (its owner's work, published or not),
// no hold and no journal, which name its members; published says so.
refs_read :: proc(b:Backing,org:kai.Org_Id,repo:kai.Repo_Id,who:kai.Key,scoped:=false,allocator:=context.temp_allocator,published:^bool=nil) -> (refs:Refs,error:Error) {
    o,_:=org_load(b,org,allocator) or_return
    whole:=scoped
    if scoped {
        if _,listed:=org_repo(&o,repo);!listed {return {},.Missing}
    } else {
        _=repo_seen(&o,repo,who) or_return
        whole=org_repo_peer(&o,repo,who)
    }
    refs,_=refs_load(b,org,repo,allocator) or_return
    if !whole {refs.heads,refs.holds,refs.moves=nil,nil,nil}
    if published!=nil {published^=!whole}
    return
}

// Moves a bookmark of a repository from expect to next: a writer's. The
// caller checked that every object next reaches is on the server, so a
// bookmark never names what the server lacks, and that next comes from
// expect, so what is published only moves forward. Moved gives where it is.
// ids: the change ids of expect and next, which the log names them by.
// changed: the paths whose files differ from expect to next, sorted; Locked,
// with the hold in stands, when one keeps a path of them from actor
// (refs_holds_pass), and the move drops actor's locks of them.
bookmark_move :: proc(b:Backing,org:kai.Org_Id,repo:kai.Repo_Id,actor:kai.Key,name:string,expect,next:kai.Revision,now:i64,why:=Move_Why.Publish,ids:=[2]kai.Change_Id{},changed:[]string=nil,stands:^Hold=nil,allocator:=context.temp_allocator) -> (held:kai.Revision,error:Error) {
    role:=repo_role(b,org,repo,actor,.Writer,allocator) or_return
    for _ in 0..<UPDATE_TRIES {
        refs,version:=refs_load(b,org,repo,allocator) or_return
        moved:Error
        if held,moved=refs_bookmark_move(&refs,name,expect,next,actor,now,why);moved!=.None || next==expect {return held,moved}
        if against:=refs_holds_pass(&refs,changed,actor,role);against>=0 {
            if stands!=nil {stands^=refs.holds[against]}
            return expect,.Locked
        }
        if e:=refs_save(b,org,repo,&refs,version,allocator);e!=.Conflict {
            from,to,whys:=ids[0],ids[1],WHY_WORDS
            switch {
            case expect=={}: return held,logged(e,b,org,repo,actor,now,allocator,"bookmark %s made at %s",name,short(to[:]))
            case next=={}: return held,logged(e,b,org,repo,actor,now,allocator,"bookmark %s removed, from %s",name,short(from[:]))
            }
            return held,logged(e,b,org,repo,actor,now,allocator,"bookmark %s moved from %s to %s: %s",name,short(from[:]),short(to[:]),whys[why])
        }
    }
    return {},.Busy
}

// Sets the head actor's device pushed: a writer's, and only its own.
head_set :: proc(b:Backing,org:kai.Org_Id,repo:kai.Repo_Id,actor:kai.Key,target:kai.Revision,now:i64,allocator:=context.temp_allocator) -> Error {
    _=repo_role(b,org,repo,actor,.Writer,allocator) or_return
    for _ in 0..<UPDATE_TRIES {
        refs,version:=refs_load(b,org,repo,allocator) or_return
        refs_head_set(&refs,actor,target,now) or_return
        if e:=refs_save(b,org,repo,&refs,version,allocator);e!=.Conflict {return e}
    }
    return .Busy
}

// Sets the hold h of a repository as actor at now (refs_hold_set): a lock
// is a writer's and names actor alone, a rule an admin's, and force too.
// main: where the bookmark main stood when the caller checked a lock against
// its file there; Moved when it moved since, for the check to be made again.
// Locked gives the hold in the way in stands. A rule, and a hold set over
// another's, goes in the org's log.
hold_set :: proc(b:Backing,org:kai.Org_Id,repo:kai.Repo_Id,actor:kai.Key,h:Hold,now:i64,force:=false,main:=kai.Revision{},allocator:=context.temp_allocator) -> (stands:Hold,error:Error) {
    role:=repo_role(b,org,repo,actor,.Writer,allocator) or_return
    if (force || h.kind==.Rule) && role!=.Admin {return {},.Unauthorized}
    for _ in 0..<UPDATE_TRIES {
        refs,version:=refs_load(b,org,repo,allocator) or_return
        if h.kind==.Lock && refs_bookmark(&refs,kai.BOOKMARK_DEFAULT)!=main {return {},.Moved}
        was:Hold
        if at,found:=place_text(refs.holds[:],h.path);found {was=refs.holds[at]}
        changed:bool
        set:Error
        if stands,changed,set=refs_hold_set(&refs,h,actor,role,force,now,allocator);set!=.None || !changed {return stands,set}
        e:=refs_save(b,org,repo,&refs,version,allocator)
        if e==.Conflict {continue}
        other:=was.by!={} && hold_holder(&was)!=actor
        switch {
        case h.kind==.Rule: return stands,logged(e,b,org,repo,actor,now,allocator,"rule of %s: %s",h.path,rule_text(&stands,allocator))
        case other: return stands,logged(e,b,org,repo,actor,now,allocator,"lock of %s taken over",h.path)
        }
        return stands,e
    }
    return {},.Busy
}

// Drops the holds among paths actor may drop (refs_hold_drop): its own
// locks; an admin's, rules too, and with force another's locks. How many it
// dropped; those that were not actor's own locks go in the org's log.
hold_drop :: proc(b:Backing,org:kai.Org_Id,repo:kai.Repo_Id,actor:kai.Key,paths:[]string,now:i64,force:=false,allocator:=context.temp_allocator) -> (count:int,error:Error) {
    role:=repo_role(b,org,repo,actor,.Writer,allocator) or_return
    if force && role!=.Admin {return 0,.Unauthorized}
    for _ in 0..<UPDATE_TRIES {
        refs,version:=refs_load(b,org,repo,allocator) or_return
        dropped:=make([dynamic]Hold,allocator)
        refs_hold_drop(&refs,paths,actor,role,force,&dropped) or_return
        if len(dropped)==0 {return 0,.None}
        e:=refs_save(b,org,repo,&refs,version,allocator)
        if e==.Conflict {continue}
        for &x in dropped {
            if x.kind==.Lock && x.holders[0]==actor {continue}
            e=logged(e,b,org,repo,actor,now,allocator,"%s of %s dropped",x.kind==.Rule?"rule":"lock",x.path)
        }
        return len(dropped),e
    }
    return 0,.Busy
}

// Removes objects from a repository for good, as actor at now: an admin's.
// Each one not removed yet becomes a tombstone of refs.obliterated, which no
// change is rewritten for and no bookmark goes back over: the journal keeps
// the move why Obliterate of main where it stands, and the org's log a line.
// added: how many were not removed before; Too_Large past OBLITERATED_MAX.
obliterate :: proc(b:Backing,org:kai.Org_Id,repo:kai.Repo_Id,actor:kai.Key,objects:[]store.Hash,now:i64,allocator:=context.temp_allocator) -> (added:int,error:Error) {
    _=repo_role(b,org,repo,actor,.Admin,allocator) or_return
    for o in objects {
        if o=={} {return 0,.Invalid_Argument}
    }
    for _ in 0..<UPDATE_TRIES {
        refs,version:=refs_load(b,org,repo,allocator) or_return
        added=0
        for o in objects {
            at,found:=place(refs.obliterated[:],o)
            if found {continue}
            insert(&refs.obliterated,at,Obliterated{o,actor,now},OBLITERATED_MAX) or_return
            added+=1
        }
        if added==0 {return 0,.None}
        if main:=refs_bookmark(&refs,kai.BOOKMARK_DEFAULT);main!={} {
            if len(refs.moves)>=MOVES_MAX {ordered_remove(&refs.moves,0)}
            if _,e:=append(&refs.moves,Move{kai.BOOKMARK_DEFAULT,main,main,actor,now,.Obliterate});e!=nil {return 0,.Out_Of_Memory}
        }
        if e:=refs_save(b,org,repo,&refs,version,allocator);e!=.Conflict {return added,logged(e,b,org,repo,actor,now,allocator,"%d objects removed for good",added)}
    }
    return 0,.Busy
}

// Who a rule lets change its path, as a line of the log says it.
@(private)
rule_text :: proc(h:^Hold,allocator:runtime.Allocator) -> string {
    sb:=strings.builder_make(allocator)
    words:=ROLE_WORDS
    if h.min_role!=.None {fmt.sbprintf(&sb,"%ss and up",words[h.min_role])}
    for &k in h.holders {fmt.sbprintf(&sb,"%s%s",strings.builder_len(sb)>0?", ":"",short(k[:]))}
    if strings.builder_len(sb)==0 {return "nobody"}
    return strings.to_string(sb)
}

// Ends the heads a repository's server no longer keeps as roots: those of
// published (sorted by key, each once), the heads its caller found a bookmark
// to reach already, each only while it still names that change; and those of
// devices that are no member of the org, unless one left it since left_after
// (ns). The head of a member never ends by its age. What only an ended head
// reached leaves the server at a later sweep.
heads_retire :: proc(b:Backing,org:kai.Org_Id,repo:kai.Repo_Id,published:[]Head,left_after:i64,allocator:=context.temp_allocator) -> (retired:int,error:Error) {
    o,_:=org_load(b,org,allocator) or_return
    for _ in 0..<UPDATE_TRIES {
        refs,version:=refs_load(b,org,repo,allocator) or_return
        retired=0
        #reverse for h,i in refs.heads {
            at,pushed:=place(published,h.key)
            reached:=pushed && published[at].target==h.target
            _,member:=org_role(&o,h.key)
            left,departed:=place(o.departed[:],h.key)
            if !reached && (member || departed && o.departed[left].left_at>=left_after) {continue}
            ordered_remove(&refs.heads,i)
            retired+=1
        }
        if retired==0 {return 0,.None}
        if e:=refs_save(b,org,repo,&refs,version,allocator);e!=.Conflict {return retired,e}
    }
    return 0,.Busy
}
