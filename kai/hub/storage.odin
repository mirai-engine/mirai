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
import "mirai:std/base"
import "mirai:store"

// What the server keeps on its disk: a store for each repository of an org
// and one for the org's cache, what they hold against its quotas, the chunks
// a machine asks or sends, and the folder of the authority's documents. A
// repository's chunks are in its own store, so who reads one repository is
// served nothing of another.

// One store the server keeps, opened the first time a request takes it. A
// repository's is kept while its store is open or a request holds it. All but
// s is under the server's lock.
@(private)
Kept :: struct {
    s:store.Store,   // its opener's while opening, its users' once open
    open:bool,
    opening:bool,    // one request opens it, outside the server's lock: the others wait for it
    users:int,       // requests that hold it now
    gate:Refs_Gate,
    closing:bool,    // the repository is being removed: nothing takes it
    of:^Org_Stores,  // the org whose repository repo it is; nil: a cache
    repo:kai.Repo_Id,
    graph:kai.Graph_Index, // of the changes a bookmark of the repository was asked to move across; under graph_lock
    graph_lock:sync.Mutex,
}

// What a quota of an org bounds: all its repositories together, or its cache.
@(private)
Space :: enum u8 {Repos,Cache}

@(private)
Org_Stores :: struct {
    repos:map[kai.Repo_Id]^Kept, // under the server's lock, as what each holds but its store
    cache:Kept,
    used:[Space]i64,       // bytes of each space, as last measured and written since; under the server's lock
    measured:[Space]time.Tick,
    cache_used:map[store.Hash]i64, // key: when this process last set its ref for a hit, ns; under the server's lock
    cache_lock:sync.Mutex, // a key of the cache is read and set under it
}

// --- Roles and stores ---

// Whether the session may read, or write, the chunks of a repository of org,
// or of its cache (kai.CACHE): what its role there allows (a member of role
// None, as a device that is no member, has what a public repository gives
// anyone and no more), or a token it bears.
@(private)
session_may :: proc(se:^Caller,org:kai.Org_Id,repo:kai.Repo_Id,write:bool) -> bool {
    x,found:=session_standing(se,org,repo)
    if !found {return false}
    if repo==kai.CACHE {
        if write {
            if session_scope(se,org,.Cache_Write) {return true}
            if x.role<.Writer {return false}
            doc,e:=authority.org_read(se.sv.backing,org)
            return e==.None && doc.cache_policy!=.Tokens_Only
        }
        return x.role>=.Reader || session_scope(se,org,.Cache_Read) || session_scope(se,org,.Cache_Write)
    }
    if !x.listed {return false}
    if write {return x.repo_role>=.Writer}
    return x.repo_role>=.Reader || session_scope(se,org,.Read)
}

@(private)
cache_write_why :: proc(se:^Caller,org:kai.Org_Id) -> string {
    if x,found:=session_standing(se,org,kai.CACHE);found && x.role>=.Writer && !session_scope(se,org,.Cache_Write) {
        if doc,e:=authority.org_read(se.sv.backing,org);e==.None && doc.cache_policy==.Tokens_Only {
            return "tokens alone write this org's cache: build where a token of it writes"
        }
    }
    return "this device writes nothing in that org's cache: ask an admin of the org for the writer role or a token"
}

// Where the store of a repository of org is, or of its cache (kai.CACHE).
@(private)
org_store_root :: proc(sv:^Server,org:kai.Org_Id,repo:kai.Repo_Id) -> string {
    o,r:=org,repo
    org_name,repo_name:[32]u8
    if repo==kai.CACHE {return strings.concatenate({sv.root,"/orgs/",kai.hex_text(o[:],org_name[:]),"/cache"},context.temp_allocator)}
    return strings.concatenate({sv.root,"/orgs/",kai.hex_text(o[:],org_name[:]),"/repos/",kai.hex_text(r[:],repo_name[:])},context.temp_allocator)
}

// The stores of an org, made the first time one is asked for. Under the
// server's lock.
@(private)
org_stores :: proc(sv:^Server,org:kai.Org_Id) -> ^Org_Stores {
    if o,held:=sv.orgs[org];held {return o}
    o,e:=new(Org_Stores,sv.allocator)
    if e!=nil {return nil}
    o.repos=make(map[kai.Repo_Id]^Kept,sv.allocator)
    sv.orgs[org]=o
    return o
}

// Whether the server keeps a store of a repository of org, or of its cache
// (kai.CACHE): one nothing was ever written to is not made. The one place
// that asks it, wherever the stores are kept.
@(private)
store_exists :: proc(sv:^Server,org:kai.Org_Id,repo:kai.Repo_Id) -> bool {
    return os.is_dir(org_store_root(sv,org,repo))
}

// A store the server keeps: of a repository of an org, or of its cache (kai.CACHE).
@(private)
Store_Place :: struct {org:kai.Org_Id,repo:kai.Repo_Id}

// Every store on the server's disk, whether a document lists it or not, in
// allocator: with org_store_root and store_exists, all that knows where the
// stores are kept. whole is false when a folder of them does not list.
@(private)
stores_kept :: proc(sv:^Server,allocator:=context.temp_allocator) -> (kept:[]Store_Place,whole:bool) {
    // The entries of a folder; one that is not there has none.
    entries :: proc(path:string,whole:^bool) -> []os.File_Info {
        found,e:=os.read_all_directory_by_path(path,context.temp_allocator)
        if e!=nil && os.exists(path) {whole^=false}
        return found
    }
    places:=make([dynamic]Store_Place,allocator)
    whole=true
    root:=strings.concatenate({sv.root,"/orgs"},context.temp_allocator)
    for o in entries(root,&whole) {
        org:kai.Org_Id
        if !kai.hex_parse(o.name,org[:]) {continue}
        if store_exists(sv,org,kai.CACHE) {append(&places,Store_Place{org,kai.CACHE})}
        for r in entries(strings.concatenate({root,"/",o.name,"/repos"},context.temp_allocator),&whole) {
            repo:kai.Repo_Id
            if kai.hex_parse(r.name,repo[:]) && repo!=kai.CACHE {append(&places,Store_Place{org,repo})}
        }
    }
    return places[:],whole
}

// The repositories of org the server keeps anything of, a store or a document
// of the authority, whether the org lists them or not: where a sweep looks
// for what is left of one it lists no more.
@(private)
repos_held :: proc(sv:^Server,org:kai.Org_Id) -> []kai.Repo_Id {
    found:=make([dynamic]kai.Repo_Id,context.temp_allocator)
    kept,_:=authority.repos_kept(sv.backing,org)
    append(&found,..kept)
    o:=org
    name:[32]u8
    entries,_:=os.read_all_directory_by_path(strings.concatenate({sv.root,"/orgs/",kai.hex_text(o[:],name[:]),"/repos"},context.temp_allocator),context.temp_allocator)
    for x in entries {
        id:kai.Repo_Id
        if x.type==.Directory && kai.hex_parse(x.name,id[:]) && id!=kai.CACHE && !slice.contains(found[:],id) {append(&found,id)}
    }
    return found[:]
}

// What the server keeps of a repository of org, or of its cache (kai.CACHE),
// made when it keeps none. Under the server's lock; nil when memory ran out.
@(private)
kept_of :: proc(sv:^Server,org:kai.Org_Id,repo:kai.Repo_Id) -> ^Kept {
    o:=org_stores(sv,org)
    if o==nil {return nil}
    if repo==kai.CACHE {return &o.cache}
    if k:=o.repos[repo];k!=nil {return k}
    k,e:=new(Kept,sv.allocator)
    if e!=nil {return nil}
    k.of,k.repo=o,repo
    o.repos[repo]=k
    return k
}

// Lets go of a repository's store that is not open and that nothing holds or
// removes, so what was held of one its org does not list leaves nothing.
// Under the server's lock.
@(private)
kept_idle :: proc(sv:^Server,k:^Kept) {
    if k.of==nil || k.open || k.closing || k.users>0 {return}
    delete_key(&k.of.repos,k.repo)
    kai.graph_destroy(&k.graph)
    free(k,sv.allocator)
}

// Gives back what store_take took. Under the server's lock.
@(private)
kept_leave :: proc(sv:^Server,k:^Kept) {
    k.users-=1
    if k.closing {sync.cond_broadcast(&sv.settled)}
    kept_idle(sv,k)
}

// Takes the store of a repository of org, or of its cache (kai.CACHE), for
// one request, which gives it back with store_done; opened the first time,
// unless open is not set: then only the repository is held, so it is not
// removed meanwhile. Busy while the repository is being removed, Missing when
// its org does not list it (asked of the authority as its store opens, so
// what a session knew of a repository removed since makes no store), Failed
// when its store does not open. Its store opens outside the server's lock:
// a disk that is slow for one repository holds up no other.
@(private)
store_take :: proc(sv:^Server,org:kai.Org_Id,repo:kai.Repo_Id,open:=true) -> (k:^Kept,refusal:kai.Refusal) {
    sync.mutex_lock(&sv.lock)
    defer sync.mutex_unlock(&sv.lock)
    if k=kept_of(sv,org,repo);k==nil {return nil,.Failed}
    if k.closing {return nil,.Busy}
    k.users+=1
    for open && !k.open && !k.closing && refusal==.None {
        if k.opening {
            sync.cond_wait(&sv.settled,&sv.lock)
            continue
        }
        k.opening=true
        sync.mutex_unlock(&sv.lock)
        refusal=.Missing
        listed:=repo==kai.CACHE
        if !listed {
            if doc,e:=authority.org_read(sv.backing,org);e==.None {_,listed=authority.org_repo(&doc,repo)}
        }
        if listed {
            e:store.Error
            k.s,e=store.open(org_store_root(sv,org,repo),sv.allocator)
            refusal=e==.None?.None:.Failed
        }
        sync.mutex_lock(&sv.lock)
        k.opening,k.open=false,refusal==.None
        sync.cond_broadcast(&sv.settled)
    }
    if refusal==.None && open && k.closing {refusal=.Busy}
    if refusal!=.None {
        kept_leave(sv,k)
        return nil,refusal
    }
    return k,.None
}

@(private)
store_done :: proc(sv:^Server,k:^Kept) {
    sync.mutex_lock(&sv.lock)
    kept_leave(sv,k)
    sync.mutex_unlock(&sv.lock)
}

// Why a store was not taken, said to who asked.
@(private)
refuse_store :: proc(se:^Caller,id:u32,refusal:kai.Refusal) -> bool {
    if refusal==.Busy {return refuse(se,id,.Busy,"that repository is being removed from the server: try again")}
    if refusal==.Missing {return refuse(se,id,.Missing,"the org does not list that repository: see mirai kai org show")}
    return refuse(se,id,.Failed,"the store does not open on the server: check its disk")
}

// Removes what the server keeps of a repository its org no longer lists: its
// store, then its documents, once no request holds it. A repository the org
// lists, or lists again by then, keeps all it has. False when it kept it, or
// when another removes it now: while anything of it stays, a sweep tries
// again.
@(private)
repo_drop :: proc(sv:^Server,org:kai.Org_Id,repo:kai.Repo_Id) -> bool {
    // One removal of a repository at a time: who finds it closing leaves at
    // once, so the one that closes it is the only one that waits and frees.
    if repo==kai.CACHE {return false}
    sync.mutex_lock(&sv.lock)
    k:=kept_of(sv,org,repo)
    if k==nil || k.closing {
        sync.mutex_unlock(&sv.lock)
        return false
    }
    k.closing=true
    for k.users>0 {sync.cond_wait(&sv.settled,&sv.lock)}
    sync.mutex_unlock(&sv.lock)
    // Nothing holds it and nothing takes it, a request that would list it
    // again neither: its store and its documents go together.
    removed:=false
    if o,e:=authority.org_read(sv.backing,org);e==.None {
        if _,listed:=authority.org_repo(&o,repo);!listed {
            if k.open {store.close(&k.s)}
            k.open=false
            os.remove_all(org_store_root(sv,org,repo))
            removed=!store_exists(sv,org,repo) && authority.repo_forget(sv.backing,org,repo)==.None
        }
    }
    sync.mutex_lock(&sv.lock)
    defer sync.mutex_unlock(&sv.lock)
    if removed {k.of.measured[.Repos]={}}
    k.closing=false
    kept_idle(sv,k)
    return removed
}

// The stores of an org once store_take took one of them.
@(private)
server_org :: proc(sv:^Server,org:kai.Org_Id) -> ^Org_Stores {
    sync.mutex_lock(&sv.lock)
    defer sync.mutex_unlock(&sv.lock)
    return sv.orgs[org]
}

// The bytes a space of org holds, the one place that says it: of its cache,
// or of every repository it lists together, their packs measured at most once
// a minute, with what was written since counted as it came. The packs are
// read from their folders, so a measure opens no store. A repository with no
// store, or whose store is being removed, holds nothing; while a folder does
// not read, the last measure stands, and known is false when there is none.
@(private)
org_holds :: proc(sv:^Server,org:kai.Org_Id,space:Space) -> (bytes:i64,known:bool) {
    sync.mutex_lock(&sv.lock)
    o:=org_stores(sv,org)
    if o==nil {
        sync.mutex_unlock(&sv.lock)
        return 0,false
    }
    bytes,known=o.used[space],o.measured[space]!={}
    fresh:=known && time.tick_since(o.measured[space])<=time.Minute
    sync.mutex_unlock(&sv.lock)
    if fresh {return}
    repos:[]kai.Repo_Id={kai.CACHE}
    if space==.Repos {
        doc,e:=authority.org_read(sv.backing,org)
        if e!=.None {return}
        listed:=make([dynamic]kai.Repo_Id,0,len(doc.repos),context.temp_allocator)
        for r in doc.repos {append(&listed,r.id)}
        repos=listed[:]
    }
    measured:i64
    for repo in repos {
        usage,e:=store.usage_at(org_store_root(sv,org,repo))
        if e==.Missing {continue}
        if e!=.None {return}
        measured+=usage.bytes
    }
    sync.mutex_lock(&sv.lock)
    o.used[space],o.measured[space]=measured,time.tick_now()
    sync.mutex_unlock(&sv.lock)
    return measured,true
}

// The bytes a space of org has left under its quota (org_quota for all its
// repositories together, --cache-quota for its cache), as many as there are
// with no quota: Full with none left, Failed while what it holds, or its
// quota, is not known.
@(private)
org_room :: proc(sv:^Server,org:kai.Org_Id,space:Space) -> (room:u64,refusal:kai.Refusal) {
    quota:=sv.options.cache_quota
    if space==.Repos {
        known:bool
        if quota,known=org_quota(sv,org);!known {return 0,.Failed}
    }
    if quota<=0 {return max(u64),.None}
    used,known:=org_holds(sv,org,space)
    if !known {return 0,.Failed}
    if used>=quota {return 0,.Full}
    return u64(quota-used),.None
}

// Counts bytes written to a space of org until its next measure.
@(private)
server_wrote :: proc(sv:^Server,org:kai.Org_Id,space:Space,bytes:i64) {
    sync.mutex_lock(&sv.lock)
    defer sync.mutex_unlock(&sv.lock)
    if o:=sv.orgs[org];o!=nil {o.used[space]+=bytes}
}

GONE_WHY :: "an admin removed a file of it from the repository for good: take that file out, commit, and try again"

// The objects removed for good from a repository of org, sorted, in the temp
// allocator: none of the cache. Failed when its refs do not read.
@(private)
repo_gone :: proc(sv:^Server,org:kai.Org_Id,repo:kai.Repo_Id) -> (gone:[]store.Hash,refusal:kai.Refusal) {
    if repo==kai.CACHE {return}
    refs,e:=authority.refs_read(sv.backing,org,repo,{},true)
    if e==.None {gone,e=authority.refs_obliterated(&refs)}
    if e!=.None && e!=.Missing {return nil,.Failed}
    return gone,.None
}

// Serves a request for the chunks of a repository of an org, or of its cache:
// which it lacks, those sent to it and those asked of it.
@(private)
request_storage :: proc(se:^Caller,kind:kai.Msg,id:u32,org:kai.Org_Id,r:^kai.Reader) -> bool {
    sv:=se.sv
    b:=sv.backing
    repo:=kai.read_value(r,kai.Repo_Id)
    space:=repo==kai.CACHE?Space.Cache:Space.Repos
    #partial switch kind {
    case .Missing:
        addresses:=kai.addresses_read(r)
        if !whole(r) {return false}
        if !session_may(se,org,repo,false) {return refuse(se,id,.Unauthorized,"this device reads nothing of that repository: ask an admin of the org for a role in it")}
        gone,refused:=repo_gone(sv,org,repo)
        if refused!=.None {return refuse(se,id,refused,"the refs of that repository do not read on the server")}
        for a in addresses {
            if kai.hash_listed(gone,a) {return refuse(se,id,.Gone,GONE_WHY)}
        }
        k,refusal:=store_take(sv,org,repo)
        if k==nil {return refuse_store(se,id,refusal)}
        defer store_done(sv,k)
        lacking:=make([dynamic]store.Hash,0,len(addresses),context.temp_allocator)
        for a in addresses {
            if !store.chunk_here(&k.s,a) {append(&lacking,a)}
        }
        // What the org's quota leaves there, so a push that does not fit
        // sends nothing. Whether the asker may write is its Put's to say, as
        // is a measure that is not known.
        room,full:=org_room(sv,org,space)
        if full==.Failed {room=max(u64)}
        w:=kai.writer_make(context.temp_allocator)
        kai.write_value(&w,u64le(room))
        kai.addresses_write(&w,lacking[:])
        return answer(se,id,w.data[:])
    case .Put:
        // Answered by the Put_End that follows: a push sends without waiting.
        if r.short {return false}
        // The Puts that one Put_End answers are of the one store it names.
        if se.put_open && (org!=se.put_org || repo!=se.put_repo) {return false}
        se.put_org,se.put_repo,se.put_open=org,repo,true
        if se.put_refusal==.None && !session_may(se,org,repo,true) {se.put_refusal=.Unauthorized}
        if se.put_refusal==.None {_,se.put_refusal=org_room(sv,org,space)}
        // An object removed for good is not sent again.
        if se.put_refusal==.None {
            gone:[]store.Hash
            gone,se.put_refusal=repo_gone(sv,org,repo)
            peek:=r^
            count:=int(kai.read_value(&peek,u16le))
            for _ in 0..<count {
                address,_,_,_,parsed:=kai.chunk_sent(&peek)
                if !parsed {break}
                if kai.hash_listed(gone,address) {se.put_refusal=.Gone}
            }
        }
        k:^Kept
        if se.put_refusal==.None {k,se.put_refusal=store_take(sv,org,repo)}
        // What is refused is read whole all the same: a body that is no
        // chunks ends its connection whether or not it would be kept.
        if k==nil {return kai.chunks_skip(r)}
        defer store_done(sv,k)
        gate_enter(k)
        if !upload_goes_on(se,org,repo) {se.put_refusal=.Failed;return true}
        chunks,bytes,e:=kai.chunks_take(&k.s,r,se.raw)
        se.put_chunks+=u32(chunks)
        se.put_bytes+=u64(bytes)
        server_wrote(sv,org,space,bytes)
        if e==.Corrupt {return false}
        if e!=.None {se.put_refusal=e==.No_Space?.Full:.Failed}
        return true
    case .Put_End:
        // What the Puts before it wrote is made durable; with no Put before
        // it, nothing is.
        if !whole(r) || se.put_open && (org!=se.put_org || repo!=se.put_repo) {return false}
        pause(sv,.Put_End)
        refusal,wrote:=se.put_refusal,se.put_open
        body:struct #packed {chunks:u32le,bytes:u64le}
        body.chunks,body.bytes=u32le(se.put_chunks),u64le(se.put_bytes)
        se.put_chunks,se.put_bytes,se.put_refusal,se.put_open=0,0,.None,false
        if refusal==.None && wrote {
            k:^Kept
            if k,refusal=store_take(sv,org,repo);k!=nil {
                if store.commit(&k.s)!=.None {refusal=.Failed}
                store_done(sv,k)
            }
        }
        #partial switch refusal {
        case .None: return answer(se,id,mem.ptr_to_bytes(&body))
        case .Unauthorized: return refuse(se,id,refusal,repo==kai.CACHE?cache_write_why(se,org):"this device writes nothing there: ask an admin of the org for the writer role")
        case .Full: return refuse(se,id,refusal,"the org's space on the server is full: ask who runs it for more, or remove repositories")
        case .Gone: return refuse(se,id,refusal,GONE_WHY)
        case .Busy,.Missing: return refuse_store(se,id,refusal)
        }
        return refuse(se,id,.Failed,"the server could not keep the chunks: check its disk")
    case .Get:
        addresses:=kai.addresses_read(r)
        if !whole(r) {return false}
        if !session_may(se,org,repo,false) {return refuse(se,id,.Unauthorized,"this device reads nothing of that repository: ask an admin of the org for a role in it")}
        k,refusal:=store_take(sv,org,repo)
        if k==nil {return refuse_store(se,id,refusal)}
        defer store_done(sv,k)
        // A chunk is asked for by its address, the hash of its bytes: its
        // asker was given an object that names it (a Graph, which gives who
        // reads a public repository as anyone does only what was published,
        // or a chunk it took before), or holds those very bytes already and
        // learns of them only that the repository holds them too.
        return kai.chunks_serve(&se.out,id,&k.s,addresses)
    case .Graph:
        want:=kai.read_value(r,kai.Revision)
        have:=kai.addresses_read(r)
        if !whole(r) {return false}
        published:bool
        refs,e:=authority.refs_read(b,org,repo,se.key,session_scope(se,org,.Read),published=&published)
        if e!=.None {return settle(se,id,e)}
        k,refusal:=store_take(sv,org,repo)
        if k==nil {return refuse_store(se,id,refusal)}
        defer store_done(sv,k)
        s:=&k.s
        span:=kai.span_make()
        kai.span_skip(s,&span,have)
        // Who is given only what was published takes the history a bookmark
        // reaches; any other change is to it one the server does not hold.
        hidden:=published && !published_reaches(sv,k,&refs,want)
        if !hidden {kai.span_history(s,&span,{want})}
        if hidden || len(span.missing)>0 {return refuse(se,id,.Missing,"the server does not hold that change whole: push it again from the machine that made it")}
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
// is the SHA-256 of its bytes, and a write lands by a rename, under one lock;
// a write of no bytes removes the file, and its documents are listed by
// reading its folders. A write that is answered outlives a power cut: the
// file is synced before its rename, then the folders the rename and any
// folder made for it changed (base.folder_sync).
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
    return {data=f,get=folder_get,put=folder_put,list=folder_list}
}

@(private)
folder_list :: proc(data:rawptr,prefix:string,allocator:runtime.Allocator) -> (names:[]string,error:authority.Error) {
    f:=(^Folder)(data)
    sync.mutex_lock(&f.lock)
    defer sync.mutex_unlock(&f.lock)
    // The documents under folder ("", or a name that ends in '/') that begin with prefix.
    walk :: proc(f:^Folder,folder,prefix:string,found:^[dynamic]string) -> authority.Error {
        path:=strings.concatenate({f.root,"/",folder},context.temp_allocator)
        entries,e:=os.read_all_directory_by_path(path,context.temp_allocator)
        if e!=nil {return os.exists(path)?.Io:.None}
        for x in entries {
            if x.type==.Directory {
                walk(f,strings.concatenate({folder,x.name,"/"},context.temp_allocator),prefix,found) or_return
                continue
            }
            // A write that did not land is no document.
            if strings.has_suffix(x.name,".new") {continue}
            name:=strings.concatenate({folder,x.name},context.temp_allocator)
            if strings.has_prefix(name,prefix) {append(found,strings.clone(name,found.allocator))}
        }
        return .None
    }
    found:=make([dynamic]string,allocator)
    error=walk(f,prefix[:strings.last_index_byte(prefix,'/')+1],prefix,&found)
    return found[:],error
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
    folder:=path[:strings.last_index_byte(path,'/')]
    if len(bytes)==0 {
        if e==.None && (os.remove(path)!=nil || !base.folder_sync(folder)) {return {},.Io}
        return {},.None
    }
    // The folders this write makes, each an entry of the one above it.
    made:=0
    for at:=folder;len(at)>len(f.root) && !os.is_dir(at);at=at[:strings.last_index_byte(at,'/')] {made+=1}
    if made>0 {os.make_directory_all(folder)}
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
    for at:=folder;made>=0;at=at[:strings.last_index_byte(at,'/')] {
        if !base.folder_sync(at) {return {},.Io}
        made-=1
    }
    hash.hash_bytes_to_buffer(.SHA256,bytes,version[:])
    return version,.None
}
