package authority

import "base:runtime"
import "mirai:kai"

// What a repository's server holds beside its objects, in two documents.
// Refs: where each shared bookmark is, moved only from where its mover saw it
// (compare and swap, so of two publishes at once one holds and the other is
// told where the bookmark went), and the head each device pushed, which only
// that device moves and so never races. Locks: which member holds which file,
// until it releases it, publishes it or the time it asked for passes. A lock
// is advice a client shows before two people edit what cannot merge: nothing
// here refuses a publish because of one.

Bookmark :: struct {
    name:string,
    target:kai.Revision,
}

// The newest change a device backed up: what keeps its objects on the server
// without moving a bookmark.
Head :: struct {
    key:kai.Key,
    target:kai.Revision,
    moved:i64, // ns
}

Refs :: struct {
    bookmarks:[dynamic]Bookmark, // sorted by name, each once
    heads:[dynamic]Head,         // sorted by key, each once
}

Lock :: struct {
    path:string,
    holder:kai.Key,
    expires:i64, // ns
}

Locks :: struct {
    locks:[dynamic]Lock, // sorted by path, each once
}

@(private)
head_id :: proc(h:^Head) -> kai.Key {return h.key}
@(private)
text_of :: proc{bookmark_text,lock_text}
@(private)
bookmark_text :: proc(b:^Bookmark) -> string {return b.name}
@(private)
lock_text :: proc(l:^Lock) -> string {return l.path}

// Where the bookmark name is; zero when there is none.
refs_bookmark :: proc(r:^Refs,name:string) -> kai.Revision {
    at,found:=place_text(r.bookmarks[:],name)
    return found?r.bookmarks[at].target:{}
}

// Moves the bookmark name from expect to next: zero expect makes it, zero
// next removes it. Moved, with where it is, when it is not at expect.
refs_bookmark_move :: proc(r:^Refs,name:string,expect,next:kai.Revision) -> (held:kai.Revision,error:Error) {
    if !bookmark_valid(name) {return {},.Invalid_Argument}
    at,found:=place_text(r.bookmarks[:],name)
    if found {held=r.bookmarks[at].target}
    if held!=expect {return held,.Moved}
    switch {
    case next=={}: if found {ordered_remove(&r.bookmarks,at)}
    case found: r.bookmarks[at].target=next
    case: insert(&r.bookmarks,at,Bookmark{name,next},BOOKMARKS_MAX) or_return
    }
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

@(private)
locks_expire :: proc(l:^Locks,now:i64) {
    #reverse for lock,i in l.locks {
        if lock.expires<=now {ordered_remove(&l.locks,i)}
    }
}

// Gives holder the path until expires, or renews it. Locked, with who holds
// it, when another does and steal is not set.
locks_take :: proc(l:^Locks,holder:kai.Key,path:string,now,expires:i64,steal:bool) -> (held:kai.Key,error:Error) {
    if !path_valid(path) || !time_valid(expires,now,LOCK_SECONDS_MAX) {return {},.Invalid_Argument}
    locks_expire(l,now)
    at,found:=place_text(l.locks[:],path)
    if found && l.locks[at].holder!=holder && !steal {return l.locks[at].holder,.Locked}
    if found {
        l.locks[at]={path,holder,expires}
    } else {
        insert(&l.locks,at,Lock{path,holder,expires},LOCKS_MAX) or_return
    }
    return holder,.None
}

// Releases the paths holder holds among paths; with force, whoever holds
// them. How many it released.
locks_release :: proc(l:^Locks,holder:kai.Key,paths:[]string,now:i64,force:bool) -> (released:int) {
    locks_expire(l,now)
    for path in paths {
        at,found:=place_text(l.locks[:],path)
        if !found || l.locks[at].holder!=holder && !force {continue}
        ordered_remove(&l.locks,at)
        released+=1
    }
    return
}

@(private)
refs_encode :: proc(r:^Refs,allocator:runtime.Allocator) -> (w:kai.Writer) {
    w=doc_writer(.Refs,allocator)
    kai.write_value(&w,u16le(len(r.bookmarks)))
    kai.write_value(&w,u16le(len(r.heads)))
    for b in r.bookmarks {
        kai.write_sized(&w,b.name)
        kai.write_value(&w,b.target)
    }
    for h in r.heads {
        kai.write_value(&w,h.key)
        kai.write_value(&w,h.target)
        kai.write_value(&w,i64le(h.moved))
    }
    return
}

// The refs of a document's body, whose texts stay in body.
@(private)
refs_decode :: proc(body:[]u8,allocator:runtime.Allocator) -> (refs:Refs,error:Error) {
    r:=kai.Reader{data=body}
    bookmarks:=int(kai.read_value(&r,u16le))
    heads:=int(kai.read_value(&r,u16le))
    if r.short || bookmarks>BOOKMARKS_MAX || heads>HEADS_MAX {return {},.Corrupt}
    refs.bookmarks=make([dynamic]Bookmark,allocator)
    refs.heads=make([dynamic]Head,allocator)
    for _ in 0..<bookmarks {
        b:=Bookmark{name=kai.read_sized(&r),target=kai.read_value(&r,kai.Revision)}
        at,found:=place_text(refs.bookmarks[:],b.name)
        if r.short || found || at!=len(refs.bookmarks) || b.target=={} || !bookmark_valid(b.name) {return {},.Corrupt}
        if _,e:=append(&refs.bookmarks,b);e!=nil {return {},.Out_Of_Memory}
    }
    for _ in 0..<heads {
        h:=Head{key=kai.read_value(&r,kai.Key),target=kai.read_value(&r,kai.Revision),moved=i64(kai.read_value(&r,i64le))}
        at,found:=place(refs.heads[:],h.key)
        if r.short || found || at!=len(refs.heads) || h.key=={} || h.target=={} {return {},.Corrupt}
        if _,e:=append(&refs.heads,h);e!=nil {return {},.Out_Of_Memory}
    }
    if r.short || r.at!=len(r.data) {return {},.Corrupt}
    return refs,.None
}

@(private)
locks_encode :: proc(l:^Locks,allocator:runtime.Allocator) -> (w:kai.Writer) {
    w=doc_writer(.Locks,allocator)
    kai.write_value(&w,u16le(len(l.locks)))
    for lock in l.locks {
        kai.write_sized(&w,lock.path)
        kai.write_value(&w,lock.holder)
        kai.write_value(&w,i64le(lock.expires))
    }
    return
}

// The locks of a document's body, whose texts stay in body.
@(private)
locks_decode :: proc(body:[]u8,allocator:runtime.Allocator) -> (locks:Locks,error:Error) {
    r:=kai.Reader{data=body}
    count:=int(kai.read_value(&r,u16le))
    if r.short || count>LOCKS_MAX {return {},.Corrupt}
    locks.locks=make([dynamic]Lock,allocator)
    for _ in 0..<count {
        l:=Lock{path=kai.read_sized(&r),holder=kai.read_value(&r,kai.Key),expires=i64(kai.read_value(&r,i64le))}
        at,found:=place_text(locks.locks[:],l.path)
        if r.short || found || at!=len(locks.locks) || l.holder=={} || !path_valid(l.path) {return {},.Corrupt}
        if _,e:=append(&locks.locks,l);e!=nil {return {},.Out_Of_Memory}
    }
    if r.short || r.at!=len(r.data) {return {},.Corrupt}
    return locks,.None
}

// A repository with no document yet has no bookmark, head or lock.
@(private)
refs_load :: proc(b:Backing,org:kai.Org_Id,repo:kai.Repo_Id,allocator:runtime.Allocator) -> (refs:Refs,version:Version,error:Error) {
    name:[DOC_NAME]u8
    body,held,e:=load(b,repo_doc("refs",org,repo,name[:]),.Refs,allocator)
    if e==.Missing {
        return {bookmarks=make([dynamic]Bookmark,allocator),heads=make([dynamic]Head,allocator)},{},.None
    }
    if e!=.None {return {},{},e}
    refs=refs_decode(body,allocator) or_return
    return refs,held,.None
}

@(private)
locks_load :: proc(b:Backing,org:kai.Org_Id,repo:kai.Repo_Id,allocator:runtime.Allocator) -> (locks:Locks,version:Version,error:Error) {
    name:[DOC_NAME]u8
    body,held,e:=load(b,repo_doc("locks",org,repo,name[:]),.Locks,allocator)
    if e==.Missing {return {locks=make([dynamic]Lock,allocator)},{},.None}
    if e!=.None {return {},{},e}
    locks=locks_decode(body,allocator) or_return
    return locks,held,.None
}

// The role of actor in a repository the org lists: Unauthorized below need,
// Missing when the org does not list the repository.
@(private)
repo_role :: proc(b:Backing,org:kai.Org_Id,repo:kai.Repo_Id,actor:kai.Key,need:kai.Role,allocator:runtime.Allocator) -> (role:kai.Role,error:Error) {
    o,_:=org_load(b,org,allocator) or_return
    member:bool
    role,member=org_role(&o,actor)
    if !member || role<need {return {},.Unauthorized}
    if _,listed:=org_repo(&o,repo);!listed {return {},.Missing}
    return role,.None
}

// --- What a server calls, in allocator, which the caller frees at once.

// The bookmarks and heads of a repository: a member's, or anyone's when the
// repository is public (who is zero for a reader with no key) or when the
// caller vouches for a token that reads the org (scoped).
refs_read :: proc(b:Backing,org:kai.Org_Id,repo:kai.Repo_Id,who:kai.Key,scoped:=false,allocator:=context.temp_allocator) -> (refs:Refs,error:Error) {
    o,_:=org_load(b,org,allocator) or_return
    listed,ok:=org_repo(&o,repo)
    if !ok {return {},.Missing}
    if _,member:=org_role(&o,who);!member && !listed.public && !scoped {return {},.Unauthorized}
    refs,_=refs_load(b,org,repo,allocator) or_return
    return
}

// Moves a bookmark of a repository from expect to next: a writer's. The
// caller checked that every object next reaches is on the server, so a
// bookmark never names what the server lacks. Moved gives where it is.
bookmark_move :: proc(b:Backing,org:kai.Org_Id,repo:kai.Repo_Id,actor:kai.Key,name:string,expect,next:kai.Revision,allocator:=context.temp_allocator) -> (held:kai.Revision,error:Error) {
    _=repo_role(b,org,repo,actor,.Writer,allocator) or_return
    for _ in 0..<UPDATE_TRIES {
        refs,version:=refs_load(b,org,repo,allocator) or_return
        moved:Error
        if held,moved=refs_bookmark_move(&refs,name,expect,next);moved!=.None {return held,moved}
        w:=refs_encode(&refs,allocator)
        name:[DOC_NAME]u8
        if e:=save(b,repo_doc("refs",org,repo,name[:]),&w,version);e!=.Conflict {return held,e}
    }
    return {},.Busy
}

// Sets the head actor's device pushed: a writer's, and only its own.
head_set :: proc(b:Backing,org:kai.Org_Id,repo:kai.Repo_Id,actor:kai.Key,target:kai.Revision,now:i64,allocator:=context.temp_allocator) -> Error {
    _=repo_role(b,org,repo,actor,.Writer,allocator) or_return
    for _ in 0..<UPDATE_TRIES {
        refs,version:=refs_load(b,org,repo,allocator) or_return
        refs_head_set(&refs,actor,target,now) or_return
        w:=refs_encode(&refs,allocator)
        name:[DOC_NAME]u8
        if e:=save(b,repo_doc("refs",org,repo,name[:]),&w,version);e!=.Conflict {return e}
    }
    return .Busy
}

// The locks of a repository that hold now: a member's.
locks_read :: proc(b:Backing,org:kai.Org_Id,repo:kai.Repo_Id,who:kai.Key,now:i64,allocator:=context.temp_allocator) -> (locks:Locks,error:Error) {
    _=repo_role(b,org,repo,who,.Reader,allocator) or_return
    locks,_=locks_load(b,org,repo,allocator) or_return
    locks_expire(&locks,now)
    return
}

// Gives actor the path for seconds from now, or renews it: a writer's; an
// admin takes it over from another with steal. Locked gives who holds it.
lock_take :: proc(b:Backing,org:kai.Org_Id,repo:kai.Repo_Id,actor:kai.Key,path:string,now,seconds:i64,steal:=false,allocator:=context.temp_allocator) -> (held:kai.Key,error:Error) {
    if seconds<=0 || seconds>LOCK_SECONDS_MAX {return {},.Invalid_Argument}
    role:=repo_role(b,org,repo,actor,.Writer,allocator) or_return
    if steal && role!=.Admin {return {},.Unauthorized}
    for _ in 0..<UPDATE_TRIES {
        locks,version:=locks_load(b,org,repo,allocator) or_return
        taken:Error
        if held,taken=locks_take(&locks,actor,path,now,now+seconds*1e9,steal);taken!=.None {return held,taken}
        w:=locks_encode(&locks,allocator)
        name:[DOC_NAME]u8
        if e:=save(b,repo_doc("locks",org,repo,name[:]),&w,version);e!=.Conflict {return held,e}
    }
    return {},.Busy
}

// Releases the paths actor holds among paths, what a publish of them does
// too; an admin releases whoever holds them with force. How many it released.
lock_release :: proc(b:Backing,org:kai.Org_Id,repo:kai.Repo_Id,actor:kai.Key,paths:[]string,now:i64,force:=false,allocator:=context.temp_allocator) -> (released:int,error:Error) {
    role:=repo_role(b,org,repo,actor,.Writer,allocator) or_return
    if force && role!=.Admin {return 0,.Unauthorized}
    for _ in 0..<UPDATE_TRIES {
        locks,version:=locks_load(b,org,repo,allocator) or_return
        released=locks_release(&locks,actor,paths,now,force)
        if released==0 {return 0,.None}
        w:=locks_encode(&locks,allocator)
        name:[DOC_NAME]u8
        if e:=save(b,repo_doc("locks",org,repo,name[:]),&w,version);e!=.Conflict {return released,e}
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
        w:=refs_encode(&refs,allocator)
        name:[DOC_NAME]u8
        if e:=save(b,repo_doc("refs",org,repo,name[:]),&w,version);e!=.Conflict {return retired,e}
    }
    return 0,.Busy
}
