package hub

import "base:runtime"
import "core:crypto/hash"
import "core:fmt"
import "core:log"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import "kai:kai"
import "kai:kai/authority"
import "kai:std/base"
import "kai:store"

// What the server keeps on its disk: a store for each repository of a team
// and one for the team's cache, what they hold against its quotas, the chunks
// a machine asks or sends, and the folder of the authority's documents. A
// repository's chunks are in its own store, so who reads one repository is
// served nothing of another.

// One store the server keeps, opened the first time a request takes it. A
// repository's is kept while its store is open or a request holds it. All but
// s is under the server's lock.
@(private)
Kept :: struct {
    // Only the public store is in Team_Stores. The child shares its parent's
    // lifetime and quota but has its own packs on disk, graph and sweep gate.
    overlay,parent:^Kept,
    s:store.Store,   // its opener's while opening, its users' once open
    open:bool,
    opening:bool,    // one request opens it, outside the server's lock: the others wait for it
    users:int,       // requests that lock it now
    gate:Refs_Gate,
    proposals:[dynamic]Proposal, // under sv.lock, discarded with this repository
    closing:bool,    // the repository is being removed: nothing takes it
    of:^Team_Stores,  // the team whose repository repo it is; nil: a cache
    repo:kai.Repo_Id,
    graph:kai.Graph_Index, // of the commits a branch of the repository was asked to move across; under graph_lock
    graph_lock:sync.Mutex,
    shown,shown_live:Shown,  // to who does not write here: what the branches reach, and what its live sessions add (shown.odin)
    shown_lock:sync.Mutex,   // of the two
}

// What a quota of a team bounds: all its repositories together, its cache, or
// what an account publishes.
@(private)
Space :: enum u8 {Repos,Cache,Releases}

@(private)
space_of :: proc(repo:kai.Repo_Id) -> Space {
    return repo==kai.CACHE?.Cache:repo==kai.RELEASES?.Releases:.Repos
}

@(private)
Team_Stores :: struct {
    repos:map[kai.Repo_Id]^Kept, // under the server's lock, as what each holds but its store
    cache,releases:Kept,
    write_lock:sync.Mutex, // of a quota check and what it reserves, across repositories; never held while chunks are written
    used:[Space]i64,       // bytes of each space, as last measured and written since; under the server's lock
    reserved:[Space]i64,   // of the Puts being written now, which used does not count yet; under the server's lock
    measured:[Space]time.Tick,
    swept:kai.Sweep_Stats, // of the last sweep of all its stores; under the server's lock
    cache_used:map[store.Hash]i64, // key: when this process last set its ref for a hit, ns; under the server's lock
    cache_lock:sync.Mutex, // a key of the cache is read and set under it
}

// --- Roles and stores ---

// Repository permissions come from the current user. Cache policy and tokens are team-scoped.
@(private)
session_may :: proc(se:^Caller,team:kai.Team_Id,repo:kai.Repo_Id,write:bool) -> bool {
    if repo==kai.RELEASES {return team!={} && kai.Team_Id(authority.user_of(se.sv.backing,se.key))==team}
    x,found:=session_standing(se,team,repo)
    if !found {return false}
    if repo==kai.CACHE {
        if write {
            if session_scope(se,team,.Cache_Write) {return true}
            if x.role<.Writer {return false}
            doc,e:=authority.team_read(se.sv.backing,team)
            return e==.None && doc.cache_policy!=.Tokens_Only
        }
        return x.role>=.Reader || session_scope(se,team,.Cache_Read) || session_scope(se,team,.Cache_Write)
    }
    if write {return x.repo_role>=.Writer}
    return x.repo_role>=.Reader || session_scope(se,team,.Read)
}

@(private)
cache_write_why :: proc(se:^Caller,team:kai.Team_Id) -> string {
    if x,found:=session_standing(se,team,kai.CACHE);found && x.role>=.Writer && !session_scope(se,team,.Cache_Write) {
        if doc,e:=authority.team_read(se.sv.backing,team);e==.None && doc.cache_policy==.Tokens_Only {
            return "tokens alone write this team's cache: build where a token of it writes"
        }
    }
    return "this device writes nothing in that team's cache: ask an admin of the team for the writer role or a token"
}

// Where the store of a repository of team is, or of its cache (kai.CACHE).
@(private)
team_store_root :: proc(sv:^Server,team:kai.Team_Id,repo:kai.Repo_Id,private_store:=false) -> string {
    o,r:=team,repo
    team_name,repo_name:[32]u8
    if repo==kai.CACHE || repo==kai.RELEASES {
        return strings.concatenate({sv.root,repo==kai.CACHE?"/cache/":"/releases/",kai.hex_text(o[:],team_name[:])},context.temp_allocator)
    }
    return strings.concatenate({sv.root,"/repos/",kai.hex_text(r[:],repo_name[:]),private_store?"/private":""},context.temp_allocator)
}

// The stores of a team, made the first time one is asked for. Under the
// server's lock.
@(private)
team_stores :: proc(sv:^Server,team:kai.Team_Id) -> ^Team_Stores {
    if o,held:=sv.teams[team];held {return o}
    o,e:=new(Team_Stores,sv.allocator)
    if e!=nil {return nil}
    o.repos=make(map[kai.Repo_Id]^Kept,sv.allocator)
    sv.teams[team]=o
    return o
}

// Whether the server keeps a store of a repository of team, or of its cache
// (kai.CACHE): one nothing was ever written to is not made. The one place
// that asks it, wherever the stores are kept.
@(private)
store_exists :: proc(sv:^Server,team:kai.Team_Id,repo:kai.Repo_Id) -> bool {
    return os.is_dir(team_store_root(sv,team,repo))
}

// A store the server keeps: of a repository of a team, or of its cache (kai.CACHE).
@(private)
Store_Place :: struct {team:kai.Team_Id,repo:kai.Repo_Id}

// Every store on the server's disk, whether a document lists it or not, in
// allocator: with team_store_root and store_exists, all that knows where the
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
    for repo,i in ([2]kai.Repo_Id{kai.CACHE,kai.RELEASES}) {
        for x in entries(strings.concatenate({sv.root,i==0?"/cache":"/releases"},context.temp_allocator),&whole) {
            id:kai.Team_Id
            if kai.hex_parse(x.name,id[:]) && store_exists(sv,id,repo) {append(&places,Store_Place{id,repo})}
        }
    }
    for x in entries(strings.concatenate({sv.root,"/repos"},context.temp_allocator),&whole) {
        id:kai.Repo_Id
        if !kai.hex_parse(x.name,id[:]) || id=={} {continue}
        doc,_:=authority.repo_read(sv.backing,id)
        append(&places,Store_Place{kai.Team_Id(doc.owner.id),id})
    }
    return places[:],whole
}

// What the server keeps of a repository of team, or of its cache (kai.CACHE),
// made when it keeps none. Under the server's lock; nil when memory ran out.
@(private)
kept_of :: proc(sv:^Server,team:kai.Team_Id,repo:kai.Repo_Id) -> ^Kept {
    o:=team_stores(sv,team)
    if o==nil {return nil}
    if repo==kai.CACHE {return &o.cache}
    if repo==kai.RELEASES {return &o.releases}
    if k:=o.repos[repo];k!=nil {return k}
    k,e:=new(Kept,sv.allocator)
    if e!=nil {return nil}
    k.of,k.repo=o,repo
    o.repos[repo]=k
    return k
}

// Lets go of a repository's store that is not open and that nothing holds or
// removes, so what was held of one its team does not list leaves nothing.
// Under the server's lock.
@(private)
kept_idle :: proc(sv:^Server,k:^Kept) {
    if k.of==nil || k.open || k.closing || k.users>0 || k.overlay!=nil && k.overlay.open {return}
    delete_key(&k.of.repos,k.repo)
    overlay_free(sv,k)
    delete(k.proposals)
    kai.graph_destroy(&k.graph)
    shown_destroy(&k.shown,sv.allocator)
    shown_destroy(&k.shown_live,sv.allocator)
    free(k,sv.allocator)
}

// No requests hold the parent when it is freed or removed.
@(private)
overlay_free :: proc(sv:^Server,k:^Kept) {
    if child:=k.overlay;child!=nil {
        if child.open {store.close(&child.s)}
        kai.graph_destroy(&child.graph)
        free(child,sv.allocator)
        k.overlay=nil
    }
}

// Gives back what store_take took. Under the server's lock.
@(private)
kept_leave :: proc(sv:^Server,k:^Kept) {
    k.users-=1
    if k.closing {sync.cond_broadcast(&sv.settled)}
    kept_idle(sv,k)
}

// Takes the store of a repository of team, or of its cache (kai.CACHE), for
// one request, which gives it back with store_done; opened the first time,
// unless open is not set: then only the repository is held, so it is not
// removed meanwhile. Busy while the repository is being removed, Missing when
// its team does not list it (asked of the authority as its store opens, so
// what a session knew of a repository removed since makes no store), Failed
// when its store does not open. Its store opens outside the server's lock:
// a disk that is slow for one repository holds up no other.
@(private)
store_take :: proc(sv:^Server,team:kai.Team_Id,repo:kai.Repo_Id,open:=true,private_store:=false) -> (k:^Kept,refusal:kai.Refusal) {
    sync.mutex_lock(&sv.lock)
    defer sync.mutex_unlock(&sv.lock)
    if k=kept_of(sv,team,repo);k==nil {return nil,.Failed}
    if k.closing {return nil,.Busy}
    parent:=k
    if private_store {
        if repo==kai.CACHE || repo==kai.RELEASES {return nil,.Invalid}
        if parent.overlay==nil {
            child,e:=new(Kept,sv.allocator)
            if e!=nil {kept_idle(sv,parent);return nil,.Failed}
            child.parent,child.repo=parent,repo
            parent.overlay=child
        }
        k=parent.overlay
    }
    parent.users+=1
    for open && !k.open && !parent.closing && refusal==.None {
        if k.opening {
            sync.cond_wait(&sv.settled,&sv.lock)
            continue
        }
        k.opening=true
        sync.mutex_unlock(&sv.lock)
        refusal=.Missing
        listed:=repo==kai.CACHE || repo==kai.RELEASES
        if !listed {
            if doc,e:=authority.repo_read(sv.backing,repo);e==.None {listed=kai.Team_Id(doc.owner.id)==team}
        }
        if listed {
            e:store.Error
            k.s,e=store.open(team_store_root(sv,team,repo,private_store),sv.allocator)
            if e==.None && !private_store && repo!=kai.CACHE {
                if e=pool_lend(sv,&k.s);e!=.None {store.close(&k.s)}
            }
            refusal=e==.None?.None:.Failed
        }
        sync.mutex_lock(&sv.lock)
        k.opening,k.open=false,refusal==.None
        sync.cond_broadcast(&sv.settled)
    }
    if refusal==.None && open && parent.closing {refusal=.Busy}
    if refusal!=.None {
        kept_leave(sv,parent)
        return nil,refusal
    }
    return k,.None
}

@(private)
store_done :: proc(sv:^Server,k:^Kept) {
    sync.mutex_lock(&sv.lock)
    kept_leave(sv,k.parent!=nil?k.parent:k)
    sync.mutex_unlock(&sv.lock)
}

// Why a store was not taken, said to who asked.
@(private)
refuse_store :: proc(se:^Caller,id:u32,refusal:kai.Refusal) -> bool {
    if refusal==.Busy {return refuse(se,id,.Busy,"that repository is being removed from the server: try again")}
    if refusal==.Missing {return refuse(se,id,.Missing,"the repository does not exist")}
    return refuse(se,id,.Failed,"the store does not open on the server: check its disk")
}

// Removes what the server keeps of a repository its team no longer lists: its
// store, then its documents, once no request holds it. A repository the team
// lists, or lists again by then, keeps all it has. False when it kept it, or
// when another removes it now: while anything of it stays, a sweep tries
// again.
@(private)
repo_drop :: proc(sv:^Server,team:kai.Team_Id,repo:kai.Repo_Id) -> bool {
    // One removal of a repository at a time: who finds it closing leaves at
    // once, so the one that closes it is the only one that waits and frees.
    if repo==kai.CACHE || repo==kai.RELEASES {return false}
    sync.mutex_lock(&sv.lock)
    k:^Kept
    if team=={} {
        for _,o in sv.teams {if k=o.repos[repo];k!=nil {break}}
    }
    if k==nil {k=kept_of(sv,team,repo)}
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
    if _,e:=authority.repo_read(sv.backing,repo);e==.Missing {
        if k.open {store.close(&k.s)}
        k.open=false
        overlay_free(sv,k)
        os.remove_all(team_store_root(sv,team,repo))
        removed=!store_exists(sv,team,repo) && authority.repo_forget(sv.backing,repo)==.None
    }
    sync.mutex_lock(&sv.lock)
    defer sync.mutex_unlock(&sv.lock)
    if removed {k.of.measured[.Repos]={}}
    k.closing=false
    kept_idle(sv,k)
    return removed
}

// The stores of a team once store_take took one of them.
@(private)
server_team :: proc(sv:^Server,team:kai.Team_Id) -> ^Team_Stores {
    sync.mutex_lock(&sv.lock)
    defer sync.mutex_unlock(&sv.lock)
    return sv.teams[team]
}

// The bytes a space of team holds, the one place that says it: of its cache,
// or of every repository it lists together, their packs measured at most once
// a minute, with what was written since counted as it came. The packs are
// read from their folders, so a measure opens no store. A repository with no
// store, or whose store is being removed, holds nothing; while a folder does
// not read, the last measure stands, and known is false when there is none.
@(private)
team_holds :: proc(sv:^Server,team:kai.Team_Id,space:Space) -> (bytes:i64,known:bool) {
    sync.mutex_lock(&sv.lock)
    o:=team_stores(sv,team)
    if o==nil {
        sync.mutex_unlock(&sv.lock)
        return 0,false
    }
    bytes,known=o.used[space],o.measured[space]!={}
    fresh:=known && time.tick_since(o.measured[space])<=time.Minute
    sync.mutex_unlock(&sv.lock)
    if fresh {return}
    repos:[]kai.Repo_Id={space==.Cache?kai.CACHE:kai.RELEASES}
    if space==.Repos {
        doc,e:=authority.catalog_read(sv.backing)
        if e!=.None {return}
        listed:=make([dynamic]kai.Repo_Id,0,len(doc.repos),context.temp_allocator)
        for r in doc.repos {if kai.Team_Id(r.owner.id)==team {append(&listed,r.repo_id)}}
        repos=listed[:]
    }
    measured:i64
    for repo in repos {
        for overlay in ([2]bool{false,true}) {
            if overlay && space!=.Repos {continue}
            usage,e:=store.usage_at(team_store_root(sv,team,repo,overlay))
            if e==.Missing {continue}
            if e!=.None {return}
            measured+=usage.bytes+usage.lent // whole, whoever else holds the same
        }
    }
    sync.mutex_lock(&sv.lock)
    o.used[space],o.measured[space]=measured,time.tick_now()
    sync.mutex_unlock(&sv.lock)
    return measured,true
}

@(private)
owner_limits :: proc(sv:^Server,owner:kai.Team_Id) -> (repos,cache:i64) {
    repos,cache=sv.options.quota,sv.options.cache_quota
    if x:=&sv.options.extension;x.quota!=nil {
        r,c:=x.quota(x.data,([16]u8)(owner))
        if r>=0 {repos=r}
        if c>=0 {cache=c}
    }
    return
}

// Why a space takes no more; disk: the disk does not, whatever its quota.
@(private)
full_why :: proc(sv:^Server,team:kai.Team_Id,space:Space,disk:=false) -> string {
    if disk {return disk_why(sv)}
    if space==.Releases {return "the server has no room for more of what this account sends: publish again in a day, or ask who runs it"}
    _,cache:=owner_limits(sv,team)
    if space==.Cache && cache==0 {
        return "this server hosts no build cache; local and direct peer DDC go on"
    }
    if space==.Cache {
        return "the team's build cache on the server is full: the hourly sweep drops the outputs asked "+
               "for longest ago. For more room, an admin purges it (kai team cache <team> purge) "+
               "and the next sweep frees it, or who runs the server raises --cache-quota"
    }
    return "the owner's space on the server is full: ask who runs it for more, or remove repositories"
}

@(private)
team_room :: proc(sv:^Server,team:kai.Team_Id,space:Space) -> (room:u64,refusal:kai.Refusal) {
    repos,cache:=owner_limits(sv,team)
    quota:=space==.Cache?cache:space==.Releases?sv.options.release_room:repos
    if quota==0 {return 0,.Full}
    used,known:=team_holds(sv,team,space)
    if !known {return 0,.Failed}
    if space==.Releases {
        all,measured:=releases_held(sv)
        if !measured {return 0,.Failed}
        quota=min(quota,used+max(0,sv.options.release_quota-all))
    }
    used+=server_reserve(sv,team,space,0)
    if used>quota || space==.Cache && used==quota {return 0,.Full}
    return u64(quota-used),.None
}

// The bytes the disk takes before what is free on it falls under
// options.disk_reserve: Full when it did. What frees the disk or is small
// (documents of the authority, refs, a sweep) never asks.
disk_room :: proc(sv:^Server) -> (room:u64,refusal:kai.Refusal) {
    if sv.options.disk_reserve==0 {return max(u64),.None}
    free,known:=base.disk_free(sv.root)
    if !known {return 0,.Failed}
    if free<=sv.options.disk_reserve {return 0,.Full}
    return u64(free-sv.options.disk_reserve),.None
}

// What an upload to a space of team finds: the room its quota or the disk
// leaves, whichever is less; disk: it is the disk's.
@(private)
upload_room :: proc(sv:^Server,team:kai.Team_Id,space:Space) -> (room:u64,refusal:kai.Refusal,disk:bool) {
    room,refusal=team_room(sv,team,space)
    if refusal!=.None {return}
    if left,limit:=disk_room(sv);limit!=.None || left<room {return left,limit,true}
    return
}

// Why the disk takes no more, for who asked; the log says it too, for who runs
// the server.
disk_why :: proc(sv:^Server) -> string {
    sync.mutex_lock(&sv.lock)
    say:=sv.disk_said=={} || time.tick_since(sv.disk_said)>DISK_SAID_MINUTES*time.Minute
    if say {sv.disk_said=time.tick_now()}
    sync.mutex_unlock(&sv.lock)
    if say {
        free,_:=base.disk_free(sv.root)
        log.warnf("the disk of %s has %s free and --disk-reserve keeps %s: uploads and cache "+
                  "outputs that would take from it are refused until space is freed",
                  sv.root,base.bytes_text(free),base.bytes_text(sv.options.disk_reserve))
    }
    return "the server's disk is nearly full and takes no uploads or cache outputs: ask "+
           "who runs it to free space; reads, locks and permissions go on"
}

@(private)
request_usage :: proc(se:^Caller,id:u32,team:kai.Team_Id,r:^kai.Reader) -> bool {
    if !whole(r) {return false}
    sv:=se.sv
    user:=authority.user_of(sv.backing,se.key)
    if user=={} {return settle(se,id,.Unauthorized)}
    team:=team=={}?kai.Team_Id(user):team
    personal:=team==kai.Team_Id(user)
    if !personal {
        o,e:=authority.team_read(sv.backing,team)
        if e!=.None {return settle(se,id,e)}
        if authority.team_role(&o,user)==.None {return settle(se,id,.Unauthorized)}
    }
    repos,ok:=team_holds(sv,team,.Repos)
    if !ok {return settle(se,id,.Io)}
    repo_limit,cache_limit:=owner_limits(sv,team)
    cache:i64
    if personal {cache_limit=0} else {
        cache,ok=team_holds(sv,team,.Cache)
        if !ok {return settle(se,id,.Io)}
    }
    usage:=kai.Team_Usage{i64le(repos),i64le(repo_limit),i64le(cache),i64le(cache_limit)}
    return answer(se,id,mem.ptr_to_bytes(&usage))
}

// Counts bytes written to a space of team until its next measure.
@(private)
server_wrote :: proc(sv:^Server,team:kai.Team_Id,space:Space,bytes:i64) {
    sync.mutex_lock(&sv.lock)
    defer sync.mutex_unlock(&sv.lock)
    if o:=sv.teams[team];o!=nil {o.used[space]+=bytes}
    if space==.Releases {sv.releases_used+=bytes}
}

RELEASE_WHY :: "a game is published by an account: sign this device in to one first"
HEADS_WHY :: "the repository is full of the backups of other devices: an admin ends those nobody goes on with; a push needs none"
SHOWN_WHY :: "what that repository shows does not read on the server: who runs it checks it with kai serve --verify"
GONE_WHY :: "an admin removed a file of it from the repository for good: take that file out, commit, and try again"

// The refs of a repository of team whole, and the objects removed for good from
// it, sorted, in the temp allocator: none of the cache. Failed when they do not read.
@(private)
repo_gone :: proc(sv:^Server,team:kai.Team_Id,repo:kai.Repo_Id,private_store:=false) -> (gone:[]store.Hash,refs:authority.Refs,refusal:kai.Refusal) {
    if repo==kai.CACHE || repo==kai.RELEASES || private_store {return}
    e:authority.Error
    refs,e=authority.refs_read(sv.backing,repo,{},true)
    if e==.None {gone,e=authority.refs_obliterated(&refs)}
    if e!=.None && e!=.Missing {return nil,{},.Failed}
    return gone,refs,.None
}

// Serves a request for the chunks of a repository of a team, or of its cache:
// which it lacks, those sent to it and those asked of it.
@(private)
request_storage :: proc(se:^Caller,kind:kai.Msg,id:u32,team:kai.Team_Id,r:^kai.Reader,private_store:=false,contributor:=false) -> bool {
    sv:=se.sv
    b:=sv.backing
    repo:=kai.read_value(r,kai.Repo_Id)
    if repo==kai.CACHE {_=kai.read_value(r,kai.Team_Id)}
    space:=space_of(repo)
    #partial switch kind {
    case .Missing,.Private_Missing:
        addresses:=kai.addresses_read(r)
        if !whole(r) {return false}
        if !session_may(se,team,repo,false) {return refuse(se,id,.Unauthorized,repo==kai.RELEASES?RELEASE_WHY:"ask an admin of this repository for read access")}
        gone,refs,refused:=repo_gone(sv,team,repo,private_store)
        if refused!=.None {return refuse(se,id,refused,"the refs of that repository do not read on the server")}
        for a in addresses {
            if kai.hash_listed(gone,a) {return refuse(se,id,.Gone,GONE_WHY)}
        }
        k,refusal:=store_take(sv,team,repo,private_store=private_store)
        if k==nil {return refuse_store(se,id,refusal)}
        defer store_done(sv,k)
        may,read:=shown_of(sv,k,private_store?Shown_To.Whole:session_shown(se,team,repo),&refs,gone,addresses)
        if !read {return refuse(se,id,.Failed,SHOWN_WHY)}
        lacking:=make([dynamic]store.Hash,0,len(addresses),context.temp_allocator)
        for a in addresses {
            if a not_in may || !store.chunk_here(&k.s,a) {append(&lacking,a)}
        }
        // What the team's quota and the disk leave there, so a push that does
        // not fit sends nothing. Whether the asker may write is its Put's to
        // say, as is a measure that is not known.
        room,full,disk:=upload_room(sv,team,space)
        if full==.Failed {room=max(u64)}
        if contributor && !session_may(se,team,repo,true) {room=min(room,PUBLIC_UPLOAD_MAX-se.contribution_bytes)}
        if full==.Full && disk && len(lacking)>0 {return refuse(se,id,.Full,disk_why(sv))}
        w:=kai.writer_make(context.temp_allocator)
        kai.write_value(&w,u64le(room))
        kai.addresses_write(&w,lacking[:])
        return answer(se,id,w.data[:])
    case .Put,.Private_Put:
        // Answered by the Put_End that follows: a push sends without waiting.
        if r.short {return false}
        // The Puts that one Put_End answers are of the one store it names.
        if se.put_open && (team!=se.put_team || repo!=se.put_repo || private_store!=se.put_private) {return false}
        se.put_team,se.put_repo,se.put_open,se.put_private=team,repo,true,private_store
        limited:=!session_may(se,team,repo,true)
        if limited && (!contributor || private_store || repo==kai.CACHE) {se.put_refusal=.Unauthorized}
        if se.put_refusal==.None {return put_frame(se,team,repo,space,r,limited)}
        return kai.chunks_skip(r)
    case .Put_End,.Private_Put_End:
        // What the Puts before it wrote is made durable; with no Put before
        // it, nothing is.
        if !whole(r) || se.put_open && (team!=se.put_team || repo!=se.put_repo || private_store!=se.put_private) {return false}
        pause(sv,.Put_End)
        refusal,wrote:=se.put_refusal,se.put_open
        body:struct #packed {chunks:u32le,bytes:u64le}
        body.chunks,body.bytes=u32le(se.put_chunks),u64le(se.put_bytes)
        se.put_chunks,se.put_bytes,se.put_refusal,se.put_open=0,0,.None,false
        if refusal==.None && wrote {
            k:^Kept
            if k,refusal=store_take(sv,team,repo,private_store=private_store);k!=nil {
                if store.commit(&k.s)!=.None {refusal=.Failed}
                store_done(sv,k)
            }
        }
        #partial switch refusal {
        case .None: return answer(se,id,mem.ptr_to_bytes(&body))
        case .Unauthorized: return refuse(se,id,refusal,repo==kai.CACHE?cache_write_why(se,team):repo==kai.RELEASES?RELEASE_WHY:"ask an admin of this repository for the writer role")
        case .Full:
            if contributor && se.contribution_bytes==PUBLIC_UPLOAD_MAX {return refuse(se,id,.Full,"public contributions are limited to 256 MiB per connection")}
            return refuse(se,id,refusal,full_why(sv,team,space,se.disk_full))
        case .Gone: return refuse(se,id,refusal,GONE_WHY)
        case .Busy,.Missing: return refuse_store(se,id,refusal)
        }
        return refuse(se,id,.Failed,"the server could not keep the chunks: check its disk")
    case .Get,.Private_Get:
        addresses:=kai.addresses_read(r)
        if !whole(r) {return false}
        if !session_may(se,team,repo,false) {return refuse(se,id,.Unauthorized,"ask an admin of this repository for read access")}
        if !readers_take(se,id,team,repo,private_store?Shown_To.Whole:session_shown(se,team,repo),addresses,private_store) {return refuse(se,id,.Failed,"the server ran out of memory: try again later")}
        return true
    case .Packed:
        addresses:=kai.addresses_read(r)
        if !whole(r) {return false}
        if !session_may(se,team,repo,false) {return refuse(se,id,.Unauthorized,"ask an admin of this repository for read access")}
        if sv.pool.bucket==nil || repo==kai.CACHE {return answer(se,id,{0,0})}
        gone,refs,refused:=repo_gone(sv,team,repo)
        if refused!=.None {return refuse(se,id,refused,"the refs of that repository do not read on the server")}
        k,refusal:=store_take(sv,team,repo)
        if k==nil {return refuse_store(se,id,refusal)}
        defer store_done(sv,k)
        may,read:=shown_of(sv,k,session_shown(se,team,repo),&refs,gone,addresses)
        if !read {return refuse(se,id,.Failed,SHOWN_WHY)}
        return packed_answer(se,id,k,&may,addresses)
    case .Graph,.Private_Graph:
        want:=kai.read_value(r,kai.Revision)
        have:=kai.addresses_read(r)
        if !whole(r) {return false}
        refs,e:=authority.refs_read(b,repo,se.key,session_scope(se,team,.Read))
        if e!=.None {return settle(se,id,e)}
        k,refusal:=store_take(sv,team,repo,private_store=private_store)
        if k==nil {return refuse_store(se,id,refusal)}
        defer store_done(sv,k)
        s:=&k.s
        // Who writes nothing here takes the history of what is shown to it, and
        // any other commit, asked or had, is to it one the server does not hold.
        to,hidden:=private_store?Shown_To.Whole:session_shown(se,team,repo),false
        if to!=.Whole {
            branches,live,readable:=shown_tips(sv,k,&refs,to)
            if !readable {return refuse(se,id,.Failed,SHOWN_WHY)}
            tips:=slice.concatenate([][]kai.Revision{branches,live},context.temp_allocator)
            hidden=!tips_reach(sv,k,tips,want)
            known:=make([dynamic]store.Hash,0,len(have),context.temp_allocator)
            for h in have {
                if tips_reach(sv,k,tips,h) {append(&known,h)}
            }
            have=known[:]
        }
        span:=kai.span_make()
        kai.span_skip(s,&span,have)
        if !hidden {kai.span_history(s,&span,{want})}
        if hidden || len(span.missing)>0 {return refuse(se,id,.Missing,"the server does not hold that commit whole: push it again from the machine that made it")}
        chunks:=make([dynamic]store.Hash,context.temp_allocator)
        sent:=make(map[store.Hash]struct{},allocator=context.temp_allocator)
        for list in ([2][]store.Hash{span.commits[:],span.folders[:]}) {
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

DOCUMENTS :: [?]struct {prefix:string,kind:authority.Doc_Kind}{
    {"user/",.User},{"team/",.Team},{"repo/",.Repo},{"refs/",.Refs},{"uploads/",.Uploads},{"artifacts/",.Artifacts},{"proposal/",.Proposal},{"catalog",.Catalog},
}

// Whether name is a document's: a folder and the ids its name is made of.
@(private)
doc_named :: proc(name:string) -> bool {
    rest:=name[strings.index_byte(name,'/')+1:]
    for part in strings.split_iterator(&rest,"/") {
        id:[16]u8
        if !kai.hex_parse(part,id[:]) {return false}
    }
    return true
}

// Why a server does not start on the documents of f: one is of another
// version, so its members would find it unreadable. Only the head of each is
// read. One that is damaged stops nobody else's: its own requests say so.
@(private)
folder_documents_why :: proc(f:^Folder) -> string {
    if os.is_dir(strings.concatenate({f.root,"/org"},context.temp_allocator)) {return "unsupported legacy authority documents"}
    for x in DOCUMENTS {
        names,e:=folder_list(f,x.prefix,context.temp_allocator)
        if e!=.None {return "the documents of the server do not list: check its disk"}
        for name in names {
            if x.kind!=.Proposal && name!="catalog" && !doc_named(name) {continue}
            file,oe:=os.open(strings.concatenate({f.root,"/",name},context.temp_allocator))
            if oe!=nil {return fmt.tprintf("%s/%s does not open: give this user access to it",f.root,name)}
            head:[authority.DOC_HEAD_BYTES]u8
            n,_:=os.read_full(file,head[:])
            os.close(file)
            held,reads:=authority.doc_version(x.kind,head[:n])
            if held!=reads {return fmt.tprintf("%s/%s has unsupported version %d, expected %d",f.root,name,held,reads)}
        }
    }
    return ""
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
    if made>0 || !os.is_dir(folder) {os.make_directory_all(folder)}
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

// Counts bytes, more or fewer, among those the Puts under way take of a space
// of team: how many they are then.
@(private)
server_reserve :: proc(sv:^Server,team:kai.Team_Id,space:Space,bytes:i64) -> i64 {
    sync.mutex_lock(&sv.lock)
    defer sync.mutex_unlock(&sv.lock)
    o:=sv.teams[team]
    if o==nil {return 0}
    o.reserved[space]+=bytes
    return o.reserved[space]
}

// Charged before decompression, across every upload on the connection.
@(private)
PUBLIC_UPLOAD_MAX :: 256<<20

// Keeps the chunks of one Put. The team's connections write at once: what a
// Put needs is taken from the room of its quota before it is written, and
// given back as what it wrote is counted.
@(private)
put_frame :: proc(se:^Caller,team:kai.Team_Id,repo:kai.Repo_Id,space:Space,r:^kai.Reader,limited:bool) -> bool {
    sv:=se.sv
    // An object removed for good is not sent again.
    needed:u64
    {
        gone:[]store.Hash
        gone,_,se.put_refusal=repo_gone(sv,team,repo,se.put_private)
        peek:=r^
        count:=int(kai.read_value(&peek,u16le))
        for _ in 0..<count {
            address,_,size,_,parsed:=kai.chunk_sent(&peek)
            if !parsed {return false}
            needed+=u64(size)
            if kai.hash_listed(gone,address) {se.put_refusal=.Gone}
        }
    }
    if limited {
        if needed>PUBLIC_UPLOAD_MAX-se.contribution_bytes {
            se.put_refusal=.Full
            se.contribution_bytes=PUBLIC_UPLOAD_MAX
            return kai.chunks_skip(r)
        }
        se.contribution_bytes+=needed
    }
    k:^Kept
    if se.put_refusal==.None {k,se.put_refusal=store_take(sv,team,repo,private_store=se.put_private)}
    // What is refused is read whole all the same: a body that is no
    // chunks ends its connection whether or not it would be kept.
    if k==nil {return kai.chunks_skip(r)}
    defer store_done(sv,k)
    {
        o:=server_team(sv,team)
        sync.mutex_lock(&o.write_lock)
        defer sync.mutex_unlock(&o.write_lock)
        room:u64
        room,se.put_refusal,se.disk_full=upload_room(sv,team,space)
        if se.put_refusal!=.None {return kai.chunks_skip(r)}
        if needed>room {
            peek:=r^
            count:=int(kai.read_value(&peek,u16le))
            for _ in 0..<count {
                address,_,size,_,_:=kai.chunk_sent(&peek)
                if store.chunk_here(&k.s,address) {needed-=u64(size)}
            }
            if needed>room {se.put_refusal=.Full;return kai.chunks_skip(r)}
        }
        server_reserve(sv,team,space,i64(needed))
    }
    defer server_reserve(sv,team,space,-i64(needed))
    gate_enter(k)
    if !upload_goes_on(se,repo) {se.put_refusal=.Failed;return true}
    chunks,bytes,e:=kai.chunks_take(&k.s,r,se.raw)
    se.put_chunks+=u32(chunks)
    se.put_bytes+=u64(bytes)
    server_wrote(sv,team,space,bytes)
    if e==.Corrupt {return false}
    if e!=.None {se.put_refusal=e==.No_Space?.Full:.Failed}
    if e==.No_Space {se.disk_full=true}
    return true
}

// Copies the authority's documents, with the immutable roots to copy with
// them, to the folder dest.state, and what the extension keeps to dest. The
// node key stays separate.
server_checkpoint :: proc(sv:^Server,dest:string) -> (error:authority.Error) {
    if sv==nil || sv.backing.get==nil || dest=="" || strings.contains(dest,"\x00") {
        return .Invalid_Argument
    }
    sync.rw_mutex_lock(&sv.fence)
    defer sync.rw_mutex_unlock(&sv.fence)
    if sv.pool.open && store.commit(&sv.pool.s)!=.None {return .Io}
    for _,o in sv.teams {
        for _,k in o.repos {
            if k.open && store.commit(&k.s)!=.None {return .Io}
            if k.overlay!=nil && k.overlay.open && store.commit(&k.overlay.s)!=.None {return .Io}
        }
        for k in ([2]^Kept{&o.cache,&o.releases}) {if k.open && store.commit(&k.s)!=.None {return .Io}}
    }
    if os.exists(dest) {return .Exists}
    state:=strings.concatenate({dest,".state"},context.temp_allocator)
    if made:=base.folder_create_new(state);made!=nil {
        return .Exists if made==.Exist else .Io
    }
    defer {if error!=.None {os.remove_all(state)}}
    b:=sv.backing
    names:=b.list(b.data,"",context.temp_allocator) or_return
    copy_folder:=Folder{root=state}
    for name in names {
        bytes,version:=b.get(b.data,name,context.temp_allocator) or_return
        saved:=folder_put(&copy_folder,name,bytes,{}) or_return
        if saved!=version {return .Corrupt}
    }
    x:=&sv.options.extension
    return x.checkpoint!=nil?x.checkpoint(x.data,sv,dest):.None
}
