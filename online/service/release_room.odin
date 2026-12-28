package service

import "core:fmt"
import "core:os"
import "core:slice"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/hub"
import "mirai:online"
import "mirai:std/base"
import "mirai:store"

// What an account may publish. The current releases of its games fit in
// --release-account-quota together, and what several of them share counts
// once. Earlier releases stay to go back to while they fit beside those, and
// the oldest give way first.

@(private)
UNPUBLISHED :: 24*time.Hour // that what was sent waits for a release to name it

// The games account publishes. Those of every account when it is zero, and
// then a document that does not read is an error.
@(private)
release_channels :: proc(b:authority.Backing,account:kai.Principal_Id={}) -> (
    channels:[]Release_Channel,error:authority.Error,
) {
    names:=b.list(b.data,RELEASE_PREFIX,context.temp_allocator) or_return
    out:=make([dynamic]Release_Channel,context.temp_allocator)
    for name in names {
        bytes,_,e:=b.get(b.data,name,context.temp_allocator)
        if e==.Missing {continue}
        if e!=.None {return nil,e}
        if account!={} {
            // Another's is told by its head, without the signatures of its history.
            body,de:=authority.doc_open(bytes,DOC_RELEASE,DOC_RELEASE_VERSION)
            r:=kai.Reader{data=body}
            _=kai.read_value(&r,online.Game_Id)
            publisher:=kai.read_value(&r,kai.Principal_Id)
            if de!=.None || r.short || publisher!=account {continue}
        }
        d:=release_of_bytes(bytes) or_return
        if _,ae:=append(&out,d);ae!=nil {return nil,.Out_Of_Memory}
    }
    return out[:],.None
}

// What releases hold together, each chunk once: what a sweep keeps, and what they weigh.
@(private)
Holding :: struct {
    span:kai.Span,
    chunks:map[store.Hash]struct{},
    listed:[dynamic]store.Hash,
    bytes:i64,
}

@(private)
holding_make :: proc() -> Holding {
    return {span=kai.span_make(),chunks=make(map[store.Hash]struct{},context.temp_allocator),listed=make([dynamic]store.Hash,context.temp_allocator)}
}

// Adds the folders of m, as s has them. lacking: chunks of them it has not.
@(private)
holding_add :: proc(h:^Holding,s:^store.Store,m:^online.Release_Manifest) -> (lacking:int,error:authority.Error) {
    for &a in m.artifacts[:m.artifact_count] {
        from:=len(h.listed)
        // What would be a folder and does not read as one is not there either.
        #partial switch e:=kai.tree_chunks(s,&h.span,a.tree,&h.chunks,&h.listed);e {
        case .None:
        case .Missing,.Corrupt: lacking+=1
        case .Out_Of_Memory: return lacking,.Out_Of_Memory
        case: return lacking,.Io
        }
        for c in h.listed[from:] {
            n,here:=store.chunk_stored(s,c)
            h.bytes+=i64(n)
            lacking+=int(!here)
        }
    }
    return
}

// The current releases of the games of an account but one.
@(private)
holding_others :: proc(h:^Holding,s:^store.Store,channels:[]Release_Channel,but:online.Game_Id) -> authority.Error {
    for &d in channels {
        if d.game_id!=but {_=holding_add(h,s,&d.releases[release_index(&d,d.head)].manifest) or_return}
    }
    return .None
}

// Whether m is whole in s and fits with the other games of its account. why: "" when it fits.
@(private)
release_account_room :: proc(sv:^Service,s:^store.Store,m:^online.Release_Manifest) -> (
    lacking:int,why:string,error:authority.Error,
) {
    h:=holding_make()
    channels:=release_channels(sv.backing,m.publisher) or_return
    holding_others(&h,s,channels,m.game_id) or_return
    others:=h.bytes
    // Said of m alone, whatever another release of the account lacks.
    own:=holding_make()
    lacking=holding_add(&own,s,m) or_return
    if lacking>0 {return}
    _=holding_add(&h,s,m) or_return
    if h.bytes>sv.config.release_account_quota {why=release_over_why(sv,h.bytes-others,others)}
    return
}

// The same before the server has any of it, size bytes in all with what its systems
// share counted once. What they may share with the other games is not known
// yet, so only what cannot fit either way is refused.
@(private)
release_account_fits :: proc(sv:^Service,account:kai.Principal_Id,game:online.Game_Id,size:i64) -> (
    why:string,error:authority.Error,
) {
    if d,_,e:=release_load(sv.backing,game);e==.None && d.publisher!=account {
        return "another account publishes this game_id: a new game needs its own in project.mirai",.Unauthorized
    }
    h:=holding_make()
    r,e:=hub.releases_take(sv,account)
    if e!=.None && e!=.Missing {return "",e}
    if e==.None {
        defer hub.releases_done(sv,r)
        channels:=release_channels(sv.backing,account) or_return
        holding_others(&h,r.s,channels,game) or_return
    }
    quota:=sv.config.release_account_quota
    if size>quota || h.bytes>=quota {return release_over_why(sv,size,h.bytes),.Too_Large}
    // What it sent before and did not publish gives way.
    room,full:=hub.releases_room(sv,account)
    if u64(size)>room {
        _=release_sweep_account(sv,account,time.now(),store.GRACE)
        room,full=hub.releases_room(sv,account)
    }
    if room==0 {return full,.Too_Large}
    return
}

@(private)
release_over_why :: proc(sv:^Service,size,others:i64) -> string {
    return fmt.tprintf("an account publishes up to %s in all its games: this one takes %s and the others %s",
                       base.bytes_text(sv.config.release_account_quota),base.bytes_text(size),base.bytes_text(others))
}

// Lets go of the oldest releases of the games of one account until all fit in
// its quota. The current one of a game and what a match is on stay. The release
// lock is held. now: Unix ns.
@(private)
release_trim :: proc(sv:^Service,s:^store.Store,channels:[]Release_Channel,now:i64) -> authority.Error {
    Earlier :: struct {channel:int,id:online.Release_Id,created_at:i64}
    earlier:=make([dynamic]Earlier,context.temp_allocator)
    h:=holding_make()
    for &d,i in channels {
        for &x in d.releases {
            if release_droppable(&d,&x,now) {append(&earlier,Earlier{i,x.release_id,i64(x.created_at)})}
            else {_=holding_add(&h,s,&x.manifest) or_return}
        }
    }
    slice.stable_sort_by(earlier[:],proc(x,y:Earlier) -> bool {return x.created_at>y.created_at})
    fit:=0
    for x in earlier {
        d:=&channels[x.channel]
        _=holding_add(&h,s,&d.releases[release_index(d,x.id)].manifest) or_return
        if h.bytes>sv.config.release_account_quota {break}
        fit+=1
    }
    for x in earlier[fit:] {
        d:=&channels[x.channel]
        release_edit(sv.backing,d.game_id,{},{action=.Drop,id=x.id,now=now}) or_return
        release_drop(d,release_index(d,x.id))
        for ext in ([]string{"png","txt"}) {os.remove(release_cover_path(sv,d.game_id,x.id,ext))}
    }
    return .None
}

// Frees what the store of an account has that none of its releases names and was
// sent more than wait before now, once those that no longer fit went.
@(private)
release_sweep_account :: proc(sv:^Service,account:kai.Principal_Id,now:time.Time,wait:time.Duration) -> authority.Error {
    sync.mutex_lock(&sv.release_lock)
    defer sync.mutex_unlock(&sv.release_lock)
    r:=hub.releases_take(sv,account) or_return
    defer hub.releases_done(sv,r)
    channels:=release_channels(sv.backing,account) or_return
    release_trim(sv,r.s,channels,now._nsec) or_return
    h:=holding_make()
    for &d in channels {for &x in d.releases {_=holding_add(&h,r.s,&x.manifest) or_return}}
    return hub.releases_sweep(sv,account,h.chunks,time.time_add(now,-wait))?.None:.Io
}

// now: Unix seconds. Nothing goes while a document does not read.
@(private)
release_sweep :: proc(sv:^Service,now:i64) -> authority.Error {
    _=release_channels(sv.backing) or_return
    accounts,whole:=hub.releases_accounts(sv)
    if !whole {return .Io}
    for account in accounts {
        if e:=release_sweep_account(sv,account,time.unix(now,0),UNPUBLISHED);e!=.None && e!=.Missing {return e}
    }
    return .None
}
