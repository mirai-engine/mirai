package service

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/hub"
import "mirai:online"
import "mirai:std/base"
import "mirai:store"

// What an account may publish. The current releases of its games fit in
// --release-account-quota together, and what several packages share counts
// once. Earlier releases stay to go back to while they fit beside those, and
// the oldest give way first.

@(private)
UNPUBLISHED_SECONDS :: 24*3600 // that a sealed package waits for a release to name it

// What an account may have sent and not published: a package for each system, whole.
@(private)
release_pending_max :: proc(sv:^Service) -> i64 {return len(online.Release_Target)*sv.config.release_account_quota}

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
            body,de:=authority.doc_open(bytes,DOC_RELEASE,DOC_VERSION)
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

// The packages the releases of channels name.
@(private)
Named :: map[Object_Key]struct{}

@(private)
release_named :: proc(channels:[]Release_Channel) -> Named {
    named:=make(Named,context.temp_allocator)
    for &d in channels {
        for &x in d.releases {
            for &a in x.artifacts[:x.artifact_count] {named[{d.publisher,a.digest}]={}}
        }
    }
    return named
}

// Weighs packages together: one, and a chunk, that several releases hold weighs once.
@(private)
Weight :: struct {
    packages:Named,
    chunks:map[store.Hash]struct{},
    bytes:i64,
}

@(private)
weight_make :: proc() -> Weight {
    return {packages=make(Named,context.temp_allocator),chunks=make(map[store.Hash]struct{},context.temp_allocator)}
}

@(private)
weigh :: proc(sv:^Service,w:^Weight,m:^online.Release_Manifest) -> authority.Error {
    for &a in m.artifacts[:m.artifact_count] {
        key:=Object_Key{m.publisher,a.digest}
        if key in w.packages {continue}
        w.packages[key]={}
        // By what the server holds, and not by what the archive says of itself.
        added,e:=hub.blob_weigh(&sv.blobs,object_name(key),&w.chunks)
        if e==.Out_Of_Memory {return .Out_Of_Memory}
        w.bytes+=e==.None?added:i64(a.size)
    }
    return .None
}

// The current releases of the games of account but one.
@(private)
weigh_others :: proc(sv:^Service,w:^Weight,account:kai.Principal_Id,but:online.Game_Id) -> authority.Error {
    channels:=release_channels(sv.backing,account) or_return
    for &d in channels {
        if d.game_id!=but {weigh(sv,w,&d.releases[release_index(&d,d.head)].manifest) or_return}
    }
    return .None
}

// Whether m fits with the other games of account. why: "" when it does.
@(private)
release_account_room :: proc(sv:^Service,account:kai.Principal_Id,m:^online.Release_Manifest) -> (
    why:string,error:authority.Error,
) {
    w:=weight_make()
    weigh_others(sv,&w,account,m.game_id) or_return
    others:=w.bytes
    weigh(sv,&w,m) or_return
    if w.bytes>sv.config.release_account_quota {why=release_over_why(sv,w.bytes-others,others)}
    return
}

// The same before the server has the packages, size bytes in all with what they
// share counted once. What they may share with the other games is not known
// yet, so only what cannot fit either way is refused.
@(private)
release_account_fits :: proc(sv:^Service,account:kai.Principal_Id,game:online.Game_Id,size:i64) -> (
    why:string,error:authority.Error,
) {
    if d,_,e:=release_load(sv.backing,game);e==.None && d.publisher!=account {
        return "another account publishes this game_id: a new game needs its own in project.mirai",.Unauthorized
    }
    w:=weight_make()
    weigh_others(sv,&w,account,game) or_return
    quota:=sv.config.release_account_quota
    if size>quota || w.bytes>=quota {return release_over_why(sv,size,w.bytes),.Too_Large}
    return
}

@(private)
release_over_why :: proc(sv:^Service,size,others:i64) -> string {
    return fmt.tprintf("an account publishes up to %s in all its games: this one takes %s and the others %s",
                       base.bytes_text(sv.config.release_account_quota),base.bytes_text(size),base.bytes_text(others))
}

// Room for an upload of size among what the account sent and has not published:
// the oldest of its packages no release names give way. The release lock is
// held, and the commit lock since named was read.
@(private)
release_pending_room :: proc(se:^Release_Caller,account:kai.Principal_Id,named:Named,size:i64) -> kai.Refusal {
    sv:=se.service
    se.over=size>sv.config.release_account_quota
    if se.over {return .Full}
    release_room(se,0) or_return // counts what is staged
    folder:=strings.concatenate({OBJECTS,hub.id_text(account),"/"},context.temp_allocator)
    blobs,e:=hub.blob_list(&sv.blobs,folder)
    if e!=.None {return .Failed}
    slice.sort_by(blobs,proc(x,y:hub.Blob) -> bool {return x.modified<y.modified})
    waiting:=sv.staged[account].bytes+size
    for x in blobs {if key,ok:=object_key(x.name);ok && key not_in named {waiting+=x.size}}
    for x in blobs {
        if waiting<=release_pending_max(sv) {break}
        if key,ok:=object_key(x.name);!ok || key in named {continue}
        if hub.blob_delete(&sv.blobs,x.name)!=.None {return .Failed}
        waiting-=x.size
        sv.release_used=-1
    }
    se.over=waiting>release_pending_max(sv)
    return se.over?.Full:.None
}

// Deletes the packages that before names and channels no longer do.
@(private)
release_forget :: proc(sv:^Service,before:Named,channels:[]Release_Channel) {
    after:=release_named(channels)
    // One that stays here is no release's, and the sweep deletes it.
    for key in before {if key not_in after {_=hub.blob_delete(&sv.blobs,object_name(key))}}
    sync.mutex_lock(&sv.release_lock)
    sv.release_used=-1
    sync.mutex_unlock(&sv.release_lock)
}

// Lets go of the oldest releases of the games of one account until all fit in
// its quota, and of the packages only they name. The current one of a game and
// what a match is on stay. The commit lock is held. now: Unix ns.
@(private)
release_trim :: proc(sv:^Service,channels:[]Release_Channel,now:i64) -> authority.Error {
    b:=sv.backing
    Earlier :: struct {channel:int,id:online.Release_Id,created_at:i64}
    earlier:=make([dynamic]Earlier,context.temp_allocator)
    w:=weight_make()
    for &d,i in channels {
        for &x in d.releases {
            if release_droppable(&d,&x,now) {append(&earlier,Earlier{i,x.release_id,i64(x.created_at)})}
            else {weigh(sv,&w,&x.manifest) or_return}
        }
    }
    slice.stable_sort_by(earlier[:],proc(x,y:Earlier) -> bool {return x.created_at>y.created_at})
    fit:=0
    for x in earlier {
        d:=&channels[x.channel]
        weigh(sv,&w,&d.releases[release_index(d,x.id)].manifest) or_return
        if w.bytes>sv.config.release_account_quota {break}
        fit+=1
    }
    if fit==len(earlier) {return .None}
    before:=release_named(channels)
    for x in earlier[fit:] {
        d:=&channels[x.channel]
        release_edit(b,d.game_id,{},{action=.Drop,id=x.id,now=now}) or_return
        release_drop(d,release_index(d,x.id))
        for ext in ([]string{"png","txt"}) {os.remove(release_cover_path(sv,d.game_id,x.id,ext))}
    }
    release_forget(sv,before,channels)
    return .None
}

// Trims what a match held at the last commit, and deletes the packages no
// release names. Nothing is deleted while a document does not read. now: Unix seconds.
@(private)
release_sweep :: proc(sv:^Service,now:i64) -> authority.Error {
    sync.mutex_lock(&sv.commit_lock)
    defer sync.mutex_unlock(&sv.commit_lock)
    channels:=release_channels(sv.backing) or_return
    slice.sort_by(channels,proc(x,y:Release_Channel) -> bool {
        a,b:=x.publisher,y.publisher
        return string(a[:])<string(b[:])
    })
    for at:=0;at<len(channels); {
        end:=at+1
        for end<len(channels) && channels[end].publisher==channels[at].publisher {end+=1}
        release_trim(sv,channels[at:end],now*1_000_000_000) or_return
        at=end
    }
    named:=release_named(channels)
    blobs,e:=hub.blob_list(&sv.blobs,OBJECTS)
    if e!=.None {return .Io}
    for x in blobs {
        key,ok:=object_key(x.name)
        if !ok || key in named || x.modified>now-UNPUBLISHED_SECONDS {continue}
        _=hub.blob_delete(&sv.blobs,x.name)
    }
    return .None
}
