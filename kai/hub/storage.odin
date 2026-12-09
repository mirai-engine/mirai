package hub

import "base:runtime"
import "core:crypto/hash"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:store"

// What the server keeps on its disk: the stores of each org, what they hold
// against its quota, the chunks a machine asks or sends, and the folder of
// the authority's documents.

@(private)
Org_Stores :: struct {
    stores:[kai.Space]store.Store,
    open:[kai.Space]bool,
    used:[kai.Space]i64,   // bytes of each space, as last measured and written since; under the server's lock
    measured:[kai.Space]time.Tick,
    cache_used:map[store.Hash]i64, // key: when it was last asked for or put, ns; under the server's lock
    cache_lock:sync.Mutex, // a key of the cache is read and set under it
}

// What a reader who is no member of an org may be served of its
// repositories: every chunk the refs of those it may read reach.
@(private)
Reach :: struct {
    org:kai.Org_Id,
    read:time.Tick,
    roots:[dynamic]kai.Revision,    // the refs it was walked from, sorted
    chunks:map[store.Hash]struct{},
}

// --- Roles and stores ---

// What session_reach bounds of a space of org: only the repositories are.
@(private)
reads :: proc(se:^Caller,org:kai.Org_Id,space:kai.Space) -> (only:^map[store.Hash]struct{},ok:bool) {
    if space!=.Repos {return nil,true}
    return session_reach(se,org)
}

// Whether the session may read, or write, the chunks of a space of org. Who
// reads a public repository and is no member is served of the org's
// repositories only what session_reach bounds.
@(private)
session_may :: proc(se:^Caller,org:kai.Org_Id,space:kai.Space,write:bool) -> bool {
    role,member,public,found:=session_role(se,org)
    if !found {return false}
    switch space {
    case .Repos:
        if write {return member && role>=.Writer}
        return member || public || session_scope(se,org,.Read)
    case .Cache:
        if write {return member && role>=.Writer || session_scope(se,org,.Cache_Write)}
        return member || session_scope(se,org,.Cache_Read) || session_scope(se,org,.Cache_Write)
    }
    return false
}

// All a session may be served of the repositories of org: nil for a member
// or a bearer of a token that reads the org, who read every repository, else
// the chunks the refs of the repositories it may read reach. The repositories
// of an org share one store, so a reader of a public one is served nothing of
// a private one. Walked again when those refs moved, at most every
// ROLE_SECONDS. ok false when the org does not read.
@(private)
session_reach :: proc(se:^Caller,org:kai.Org_Id) -> (only:^map[store.Hash]struct{},ok:bool) {
    _,member,_,found:=session_role(se,org)
    if !found {return nil,false}
    if member || session_scope(se,org,.Read) {return nil,true}
    x:=&se.reach
    if x.org==org && x.read!={} && time.tick_since(x.read)<ROLE_SECONDS*time.Second {return &x.chunks,true}
    o,e:=authority.org_read(se.sv.backing,org)
    if e!=.None {return nil,false}
    roots:=make([dynamic]kai.Revision,context.temp_allocator)
    for repo in o.repos {
        refs,re:=authority.refs_read(se.sv.backing,org,repo.id,se.key)
        if re!=.None {continue}
        for b in refs.bookmarks {append(&roots,b.target)}
        for h in refs.heads {append(&roots,h.target)}
    }
    slice.sort_by(roots[:],proc(a,b:kai.Revision) -> bool {
        a,b:=a,b
        return mem.compare(a[:],b[:])<0
    })
    walked:=slice.unique(roots[:])
    if x.org==org && x.chunks!=nil && slice.equal(x.roots[:],walked) {
        x.read=time.tick_now()
        return &x.chunks,true
    }
    s:=server_store(se.sv,org,.Repos)
    if s==nil {return nil,false}
    if x.chunks==nil {x.chunks=make(map[store.Hash]struct{})}
    clear(&x.chunks)
    clear(&x.roots)
    if _,ae:=append(&x.roots,..walked);ae!=nil {return nil,false}
    x.org,x.read=org,time.tick_now()
    span:=kai.span_make()
    kai.span_history(s,&span,walked)
    listed:=make([dynamic]store.Hash,context.temp_allocator)
    for list in ([3][]store.Hash{span.changes[:],span.folders[:],span.files[:]}) {
        for a in list {kai.object_chunks(s,a,se.raw,&x.chunks,&listed)}
    }
    return &x.chunks,true
}

@(private)
org_store_root :: proc(sv:^Server,org:kai.Org_Id,space:kai.Space) -> string {
    id:=org
    name:[32]u8
    return strings.concatenate({sv.root,"/orgs/",kai.hex_text(id[:],name[:]),space==.Repos?"/repos":"/cache"},context.temp_allocator)
}

// The store of a space of an org the server keeps, opened the first time.
@(private)
server_store :: proc(sv:^Server,org:kai.Org_Id,space:kai.Space) -> ^store.Store {
    sync.mutex_lock(&sv.lock)
    defer sync.mutex_unlock(&sv.lock)
    o,held:=sv.orgs[org]
    if !held {
        made,e:=new(Org_Stores,sv.allocator)
        if e!=nil {return nil}
        o=made
        sv.orgs[org]=o
    }
    if !o.open[space] {
        opened,e:=store.open(org_store_root(sv,org,space),sv.allocator)
        if e!=.None {return nil}
        o.stores[space],o.open[space]=opened,true
    }
    return &o.stores[space]
}

// The stores of an org once server_store opened one of them.
@(private)
server_org :: proc(sv:^Server,org:kai.Org_Id) -> ^Org_Stores {
    sync.mutex_lock(&sv.lock)
    defer sync.mutex_unlock(&sv.lock)
    return sv.orgs[org]
}

// Whether a space of org holds less than its quota (--quota for the
// repositories, --cache-quota for the cache): its packs measured at most once
// a minute, with what was written since counted as it came.
@(private)
server_room :: proc(sv:^Server,org:kai.Org_Id,space:kai.Space,s:^store.Store) -> bool {
    quota:=space==.Repos?sv.options.quota:sv.options.cache_quota
    if quota<=0 {return true}
    sync.mutex_lock(&sv.lock)
    o:=sv.orgs[org]
    stale:=o.measured[space]=={} || time.tick_since(o.measured[space])>time.Minute
    used:=o.used[space]
    sync.mutex_unlock(&sv.lock)
    if stale {
        usage,e:=store.usage(s)
        if e!=.None {return true}
        used=i64(usage.bytes)
        sync.mutex_lock(&sv.lock)
        o.used[space],o.measured[space]=used,time.tick_now()
        sync.mutex_unlock(&sv.lock)
    }
    return used<quota
}

// Counts bytes written to a space of org until its next measure.
@(private)
server_wrote :: proc(sv:^Server,org:kai.Org_Id,space:kai.Space,bytes:i64) {
    sync.mutex_lock(&sv.lock)
    defer sync.mutex_unlock(&sv.lock)
    if o:=sv.orgs[org];o!=nil {o.used[space]+=bytes}
}

// Serves a request for the chunks of an org: which it lacks, those sent to
// it and those asked of it.
@(private)
request_storage :: proc(se:^Caller,kind:kai.Msg,id:u32,org:kai.Org_Id,r:^kai.Reader) -> bool {
    sv:=se.sv
    b:=sv.backing
    #partial switch kind {
    case .Missing:
        space:=kai.read_value(r,u8)
        addresses:=kai.addresses_read(r)
        if !whole(r) || space>u8(max(kai.Space)) {return false}
        if !session_may(se,org,kai.Space(space),false) {return refuse(se,id,.Unauthorized,"this device reads nothing of that org: ask an admin of the org for an invite")}
        only,read:=reads(se,org,kai.Space(space))
        s:=server_store(sv,org,kai.Space(space))
        if s==nil || !read {return refuse(se,id,.Failed,"the org's store does not open on the server")}
        lacking:=make([dynamic]store.Hash,0,len(addresses),context.temp_allocator)
        for a in addresses {
            if !store.chunk_here(s,a) || only!=nil && a not_in only^ {append(&lacking,a)}
        }
        w:=kai.writer_make(context.temp_allocator)
        kai.addresses_write(&w,lacking[:])
        return answer(se,id,w.data[:])
    case .Put:
        // Answered by the Put_End that follows: a push sends without waiting.
        space:=kai.read_value(r,u8)
        if r.short || space>u8(max(kai.Space)) {return false}
        // The Puts that one Put_End answers are of the org it names.
        if se.put_spaces!={} && org!=se.put_org {return false}
        se.put_org=org
        se.put_spaces+={kai.Space(space)}
        if se.put_refusal!=.None {return true}
        if !session_may(se,org,kai.Space(space),true) {
            se.put_refusal=.Unauthorized
            return true
        }
        s:=server_store(sv,org,kai.Space(space))
        if s==nil {
            se.put_refusal=.Failed
            return true
        }
        if !server_room(sv,org,kai.Space(space),s) {
            se.put_refusal=.Full
            return true
        }
        chunks,bytes,e:=kai.chunks_take(s,r,se.raw)
        se.put_chunks+=u32(chunks)
        se.put_bytes+=u64(bytes)
        server_wrote(sv,org,kai.Space(space),bytes)
        if e==.Corrupt {return false}
        if e!=.None {se.put_refusal=e==.No_Space?.Full:.Failed}
        return true
    case .Put_End:
        // org: the one the Puts before it wrote, whose stores they wrote are
        // made durable; with no Put before it, nothing is.
        if !whole(r) || se.put_spaces!={} && org!=se.put_org {return false}
        refusal,spaces:=se.put_refusal,se.put_spaces
        body:struct #packed {chunks:u32le,bytes:u64le}
        body.chunks,body.bytes=u32le(se.put_chunks),u64le(se.put_bytes)
        se.put_chunks,se.put_bytes,se.put_refusal,se.put_spaces=0,0,.None,{}
        if refusal==.None {
            for space in spaces {
                if s:=server_store(sv,org,space);s==nil || store.commit(s)!=.None {refusal=.Failed}
            }
        }
        switch refusal {
        case .None: return answer(se,id,mem.ptr_to_bytes(&body))
        case .Unauthorized: return refuse(se,id,refusal,"this device writes nothing in that org: ask an admin of the org for the writer role")
        case .Full: return refuse(se,id,refusal,"the org's space on the server is full: ask who runs it for more, or remove repositories")
        case .Invalid,.Missing,.Exists,.Expired,.Moved,.Locked,.Busy,.Failed,.Diverged,.Stale,.Gone,.Read_Only:
        }
        return refuse(se,id,.Failed,"the server could not keep the chunks: check its disk")
    case .Get:
        space:=kai.read_value(r,u8)
        addresses:=kai.addresses_read(r)
        if !whole(r) || space>u8(max(kai.Space)) {return false}
        if !session_may(se,org,kai.Space(space),false) {return refuse(se,id,.Unauthorized,"this device reads nothing of that org: ask an admin of the org for an invite")}
        only,read:=reads(se,org,kai.Space(space))
        s:=server_store(sv,org,kai.Space(space))
        if s==nil || !read {return refuse(se,id,.Failed,"the org's store does not open on the server")}
        return kai.chunks_serve(&se.out,id,s,addresses,only)
    case .Graph:
        repo:=kai.read_value(r,kai.Repo_Id)
        want:=kai.read_value(r,kai.Revision)
        have:=kai.addresses_read(r)
        if !whole(r) {return false}
        if _,e:=authority.refs_read(b,org,repo,se.key,session_scope(se,org,.Read));e!=.None {return settle(se,id,e)}
        only,read:=reads(se,org,.Repos)
        s:=server_store(sv,org,.Repos)
        if s==nil || !read {return refuse(se,id,.Failed,"the org's store does not open on the server")}
        if only!=nil && want not_in only^ {return refuse(se,id,.Missing,"no ref of a repository this device reads reaches that change: read the refs again")}
        span:=kai.span_make()
        kai.span_skip(s,&span,have)
        kai.span_history(s,&span,{want})
        if len(span.missing)>0 {return refuse(se,id,.Missing,"the server does not hold that change whole: push it again from the machine that made it")}
        chunks:=make([dynamic]store.Hash,context.temp_allocator)
        sent:=make(map[store.Hash]struct{},allocator=context.temp_allocator)
        for list in ([2][]store.Hash{span.changes[:],span.folders[:]}) {
            for a in list {
                if kai.object_chunks(s,a,se.raw,&sent,&chunks)!=.None {return refuse(se,id,.Failed,"an object of the repository does not read on the server")}
            }
        }
        return kai.chunks_serve(&se.out,id,s,chunks[:])
    }
    return false
}

// --- The folder of documents ---

// A folder that keeps the authority's documents, one file each: its version
// is the SHA-256 of its bytes, and a write lands by a rename, under one lock.
// One process writes a folder; servers that share their state share a bucket.
Folder :: struct {
    root:string,
    lock:sync.Mutex,
    allocator:runtime.Allocator,
}

@(private)
folder_init :: proc(f:^Folder,root:string,allocator:runtime.Allocator) -> bool {
    f^={allocator=allocator}
    e:runtime.Allocator_Error
    f.root,e=strings.clone(root,allocator)
    return e==nil
}

@(private)
folder_destroy :: proc(f:^Folder) {
    delete(f.root,f.allocator)
    f^={}
}

folder_backing :: proc(f:^Folder) -> authority.Backing {
    return {data=f,get=folder_get,put=folder_put}
}

// The orgs whose documents the folder keeps, in the temp allocator.
@(private)
folder_orgs :: proc(f:^Folder) -> []kai.Org_Id {
    entries,_:=os.read_all_directory_by_path(strings.concatenate({f.root,"/org"},context.temp_allocator),context.temp_allocator)
    ids:=make([dynamic]kai.Org_Id,0,len(entries),context.temp_allocator)
    for x in entries {
        id:kai.Org_Id
        if kai.hex_parse(x.name,id[:]) {append(&ids,id)}
    }
    return ids[:]
}

@(private)
folder_read :: proc(f:^Folder,name:string,allocator:runtime.Allocator) -> (bytes:[]u8,version:authority.Version,error:authority.Error) {
    read,e:=os.read_entire_file(strings.concatenate({f.root,"/",name},context.temp_allocator),allocator)
    if e!=nil {
        if general,is_general:=e.(os.General_Error);is_general && general==.Not_Exist {return nil,{},.Missing}
        return nil,{},.Io
    }
    hash.hash_bytes_to_buffer(.SHA256,read,version[:])
    return read,version,.None
}

@(private)
folder_get :: proc(data:rawptr,name:string,allocator:runtime.Allocator) -> (bytes:[]u8,version:authority.Version,error:authority.Error) {
    f:=(^Folder)(data)
    sync.mutex_lock(&f.lock)
    defer sync.mutex_unlock(&f.lock)
    return folder_read(f,name,allocator)
}

@(private)
folder_put :: proc(data:rawptr,name:string,bytes:[]u8,expect:authority.Version) -> (version:authority.Version,error:authority.Error) {
    f:=(^Folder)(data)
    sync.mutex_lock(&f.lock)
    defer sync.mutex_unlock(&f.lock)
    _,held,e:=folder_read(f,name,context.temp_allocator)
    if e!=.None && e!=.Missing {return {},e}
    if held!=expect {return {},.Conflict}
    path:=strings.concatenate({f.root,"/",name},context.temp_allocator)
    if cut:=strings.last_index_byte(path,'/');cut>0 {os.make_directory_all(path[:cut])}
    temp:=strings.concatenate({path,".new"},context.temp_allocator)
    file,oe:=os.open(temp,{.Write,.Create,.Trunc},{.Read_User,.Write_User})
    if oe!=nil {return {},.Io}
    n,we:=os.write(file,bytes)
    se:=os.sync(file)
    os.close(file)
    if we!=nil || se!=nil || n!=len(bytes) || os.rename(temp,path)!=nil {
        os.remove(temp)
        return {},.Io
    }
    hash.hash_bytes_to_buffer(.SHA256,bytes,version[:])
    return version,.None
}
