package authority

import "base:runtime"
import "mirai:kai"
import "mirai:store"

// What a repository's server holds beside its objects, in one document. Where
// each shared bookmark is, moved only from where its mover saw it (compare and
// swap, so of two publishes at once one holds and the other is told where the
// bookmark went), with who moved it there and when; its caller lets it move
// only to what comes from where it is, so what is published is never taken
// back. The head each device
// pushed, which only that device moves and so never races. The paths that are
// held: a lock is one member's, until it drops it, publishes it or an admin
// takes it over, and is advice a client shows before two people edit what
// cannot merge: nothing here refuses a publish because of one. The last
// MOVES_MAX moves of its bookmarks, its journal, and the objects removed from
// it for good.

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
    Rule, // the path is its holders' and of who has min_role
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
    if !bookmark_valid(name) || by=={} || why>max(Move_Why) {return {},.Invalid_Argument}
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

// Who holds the path of a hold another may not take: a lock's holder, or who
// set the rule.
@(private)
hold_holder :: proc(h:^Hold) -> kai.Key {
    return h.kind==.Lock?h.holders[0]:h.by
}

// Gives holder the lock of path, set at now, or leaves it the one it has;
// changed says whether r did. Locked, with who holds the path, when another
// does and force is not set. The lock's one key is made in allocator.
refs_lock_set :: proc(r:^Refs,holder:kai.Key,path:string,now:i64,force:bool,allocator:runtime.Allocator) -> (held:kai.Key,changed:bool,error:Error) {
    if !path_valid(path) || holder=={} {return {},false,.Invalid_Argument}
    at,found:=place_text(r.holds[:],path)
    if found {
        held=hold_holder(&r.holds[at])
        if r.holds[at].kind==.Lock && held==holder {return holder,false,.None}
        if !force {return held,false,.Locked}
    }
    holders,e:=make([]kai.Key,1,allocator)
    if e!=nil {return {},false,.Out_Of_Memory}
    holders[0]=holder
    lock:=Hold{path=path,kind=.Lock,by=holder,at=now,holders=holders}
    if found {
        r.holds[at]=lock
    } else {
        insert(&r.holds,at,lock,HOLDS_MAX) or_return
    }
    return holder,true,.None
}

// Drops the locks holder holds among paths; with force, whoever holds them.
// How many it dropped.
refs_lock_drop :: proc(r:^Refs,holder:kai.Key,paths:[]string,force:bool) -> (dropped:int) {
    for path in paths {
        at,found:=place_text(r.holds[:],path)
        if !found || r.holds[at].kind!=.Lock || r.holds[at].holders[0]!=holder && !force {continue}
        ordered_remove(&r.holds,at)
        dropped+=1
    }
    return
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
        if r.short || m.from==m.to || m.by=={} || m.why>max(Move_Why) || !bookmark_valid(m.name) {return {},.Corrupt}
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
bookmark_move :: proc(b:Backing,org:kai.Org_Id,repo:kai.Repo_Id,actor:kai.Key,name:string,expect,next:kai.Revision,now:i64,why:=Move_Why.Publish,ids:=[2]kai.Change_Id{},allocator:=context.temp_allocator) -> (held:kai.Revision,error:Error) {
    _=repo_role(b,org,repo,actor,.Writer,allocator) or_return
    for _ in 0..<UPDATE_TRIES {
        refs,version:=refs_load(b,org,repo,allocator) or_return
        moved:Error
        if held,moved=refs_bookmark_move(&refs,name,expect,next,actor,now,why);moved!=.None || next==expect {return held,moved}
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

// Gives actor the lock of path, or leaves it the one it has: a writer's; an
// admin takes it over from another with force. Locked gives who holds it.
lock_set :: proc(b:Backing,org:kai.Org_Id,repo:kai.Repo_Id,actor:kai.Key,path:string,now:i64,force:=false,allocator:=context.temp_allocator) -> (held:kai.Key,error:Error) {
    role:=repo_role(b,org,repo,actor,.Writer,allocator) or_return
    if force && role!=.Admin {return {},.Unauthorized}
    for _ in 0..<UPDATE_TRIES {
        refs,version:=refs_load(b,org,repo,allocator) or_return
        changed:bool
        set:Error
        if held,changed,set=refs_lock_set(&refs,actor,path,now,force,allocator);set!=.None || !changed {return held,set}
        if e:=refs_save(b,org,repo,&refs,version,allocator);e!=.Conflict {return held,e}
    }
    return {},.Busy
}

// Drops the locks actor holds among paths, what a publish of them does too;
// an admin drops whoever holds them with force. How many it dropped.
lock_drop :: proc(b:Backing,org:kai.Org_Id,repo:kai.Repo_Id,actor:kai.Key,paths:[]string,force:=false,allocator:=context.temp_allocator) -> (dropped:int,error:Error) {
    role:=repo_role(b,org,repo,actor,.Writer,allocator) or_return
    if force && role!=.Admin {return 0,.Unauthorized}
    for _ in 0..<UPDATE_TRIES {
        refs,version:=refs_load(b,org,repo,allocator) or_return
        dropped=refs_lock_drop(&refs,actor,paths,force)
        if dropped==0 {return 0,.None}
        if e:=refs_save(b,org,repo,&refs,version,allocator);e!=.Conflict {return dropped,e}
    }
    return 0,.Busy
}

// Ends the heads of the devices the org no longer lists and of those that
// pushed nothing since before (ns): what only they reached leaves the server
// at a later sweep. What a bookmark reaches stays whoever pushed it.
heads_retire :: proc(b:Backing,org:kai.Org_Id,repo:kai.Repo_Id,before:i64,allocator:=context.temp_allocator) -> (retired:int,error:Error) {
    o,_:=org_load(b,org,allocator) or_return
    for _ in 0..<UPDATE_TRIES {
        refs,version:=refs_load(b,org,repo,allocator) or_return
        retired=0
        #reverse for h,i in refs.heads {
            if _,member:=org_role(&o,h.key);member && h.moved>=before {continue}
            ordered_remove(&refs.heads,i)
            retired+=1
        }
        if retired==0 {return 0,.None}
        if e:=refs_save(b,org,repo,&refs,version,allocator);e!=.Conflict {return retired,e}
    }
    return 0,.Busy
}
