package kai_assets

import "base:runtime"
import "core:fmt"
import "core:os"
import "mirai:asset"
import "mirai:cook/cache"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/blake3"
import "mirai:store"
import vcs "mirai:kai"
import kcache "mirai:kai/cache"
import "mirai:kai/remote"

// What a project's imports and cooks share with its org: a miss of cook/cache
// asks compatible producers, then the org's hosted cache for what another machine
// built under the same key, and what an import or a cook keeps is given to
// it, through a queue a thread of the client sends, so no import or cook
// waits on the server. The key of a result is the hash of its cache ref. With
// the server away or the project in no org, the imports and cooks work alone,
// as without Kai.

LABEL_CACHE_KEY :: "kai-1/ddc-cache"

// A token of an org (mirai kai org token), for a machine that is in no org of the
// project it builds: a build machine takes from and gives to that org's cache
// with it.
TOKEN_ENV :: "MIRAI_KAI_TOKEN"

Shared_Cache :: struct {
    client:kcache.Client,
    s:^store.Store, // where what is kept is read from to be given
}

// The key a cache ref is shared under.
cache_key :: proc(toolchain:store.Hash,namespace,name:string) -> store.Hash {
    h:blake3.Hasher
    blake3.init(&h)
    blake3.update(&h,transmute([]u8)string(LABEL_CACHE_KEY))
    scope:=toolchain
    blake3.update(&h,scope[:])
    blake3.update(&h,transmute([]u8)namespace)
    zero:=[1]u8{0}
    blake3.update(&h,zero[:])
    blake3.update(&h,transmute([]u8)name)
    return store.Hash(blake3.final(&h))
}

// The source of the imports and cooks of the project at root for a caller
// that keeps team open while they run (the editor), kept in c, which
// shared_close ends: none when root is no workspace of an org of team and
// the environment gives no token (TOKEN_ENV).
shared_source :: proc(c:^Shared_Cache,team:^remote.Team,root:string,options:kcache.Options={}) -> cache.Source {
    c.s=team.store
    opts:=options
    opts.toolchain=toolchain_hash()
    if repo,workspace:=vcs.workspace_repo_of(root);workspace {
        if l,linked:=remote.team_link_of(team,repo);linked {
            kcache.client_open(&c.client,team,l.org,opts)
            return {fetch=shared_fetch,kept=shared_kept,user=c}
        }
    }
    if text,set:=os.lookup_env(TOKEN_ENV,context.temp_allocator);set && kcache.client_open_token(&c.client,team,text,opts) {
        return {fetch=shared_fetch,kept=shared_kept,user=c}
    }
    return {}
}

// Ends what shared_source opened, once what it gave was sent: how many
// results went each way.
shared_close :: proc(c:^Shared_Cache) -> (taken,given:int) {
    kcache.client_close(&c.client)
    return c.client.taken,c.client.given
}

// What the imports and cooks of the project at root take from and give to
// its org (cache.Org_Cache_Open), for a program that runs one job: when root
// is a workspace of an org's repository on the machine of the store s, which
// it borrows until close. Otherwise no source, and close is nil.
org_cache_open :: proc(s:^store.Store,root:string) -> (source:cache.Source,close:cache.Org_Cache_Close) {
    allocator:=context.allocator
    if s==nil || root=="" {return}
    p,pe:=new(Org_Cache,allocator)
    if pe!=nil {return}
    p.allocator=allocator
    if remote.team_open(&p.team,s,allocator)!=.None {
        free(p,allocator)
        return
    }
    if source=shared_source(&p.cache,&p.team,root);source.user==nil {
        remote.team_close(&p.team)
        free(p,allocator)
        return {},nil
    }
    source.user=p
    return source,org_cache_close
}

// cache is first: a source's user is one or the other.
@(private="file")
Org_Cache :: struct {
    cache:Shared_Cache,
    team:remote.Team,
    allocator:runtime.Allocator,
}

@(private="file")
org_cache_close :: proc(source:cache.Source) -> (taken,given:int) {
    p:=(^Org_Cache)(source.user)
    taken,given=shared_close(&p.cache)
    remote.team_close(&p.team)
    free(p,p.allocator)
    return
}

// Gives each ref of names the output the org's cache keeps for its key,
// brought whole into into: Missing for a key the cache has none of, Failed
// for all when the server could not be asked.
@(private)
shared_fetch :: proc(user:rawptr,into:^store.Store,namespace:string,names:[]string,status:[]cache.Fetch_Status) {
    c:=(^Shared_Cache)(user)
    keys,ke:=make([]store.Hash,len(names),context.temp_allocator)
    outputs,oe:=make([]store.Hash,len(names),context.temp_allocator)
    if ke!=nil || oe!=nil {
        for &x in status {x=.Failed}
        return
    }
    for name,k in names {keys[k]=cache_key(c.client.options.toolchain,namespace,name)}
    check:=Peer_Refs{namespace,names}
    if !kcache.fetch(&c.client,into,keys,outputs,peer_accept,&check) {
        for &x in status {x=.Failed}
        return
    }
    for name,k in names {
        if outputs[k]=={} {continue}
        if store.ref_set(into,namespace,name,outputs[k])==.None {status[k]=.Taken}
    }
}

// Gives the org what the cache kept: queued, and sent while the build goes on.
@(private)
shared_kept :: proc(user:rawptr,namespace,name:string,object:store.Hash) {
    c:=(^Shared_Cache)(user)
    kcache.give(&c.client,c.s,cache_key(c.client.options.toolchain,namespace,name),object)
}

// The identity of this machine: the seed kept in the root of the store, made
// the first time (vcs.machine_identity).
identity_load :: proc(s:^store.Store) -> (identity:vcs.Identity,error:vcs.Error) {
    return vcs.machine_identity(s)
}

// What the shared results are made by: the versions of the engine and of the
// formats, never the host, since a mesh or a texture cooks to the same format
// on every platform (a block encoder of another GPU may give other bits, both
// valid; the first result of a key stands).
toolchain_hash :: proc() -> store.Hash {
    scope:=fmt.tprintf("%s/%d/%d/%d/%d/%d/%d/%d",project.ENGINE_VERSION,store.NODE_VERSION,
        asset.HEADER_SIZE,asset.VERSION,asset.STREAM_VERSION,asset.MESH_VERSION,
        asset.TEXTURE_VERSION,cache.RESULTS_VERSION)
    return store.address_of_bytes(transmute([]u8)scope)
}

@(private)
Peer_Refs :: struct {namespace:string,names:[]string}

// Only data formats used by cook/cache can come from peers. The asset parser
// requires a MIRA header and the id must reproduce the requested cache ref.
@(private)
peer_accept :: proc(user:rawptr,index:int,s:^store.Store,output:store.Hash) -> bool {
    refs:=(^Peer_Refs)(user)
    if refs.namespace!="cache-meshes" && refs.namespace!="cache-textures" {return false}
    a:asset.Asset
    if asset.asset_open_object(&a,s,output,limit=remote.DDC_PEER_MAX_BYTES)!=.None {return false}
    defer asset.asset_close(&a)
    h:=a.blob.header
    if refs.namespace=="cache-meshes" {
        if h.kind!=asset.KIND_MESH || h.kind_version!=asset.MESH_VERSION {return false}
    } else if h.kind!=asset.KIND_TEXTURE || h.kind_version!=asset.TEXTURE_VERSION {return false}
    for i in 0..<int(h.chunk_count) {
        tag:[4]u8
        switch asset.fourcc_text(asset.blob_chunk(&a.blob,i).tag,&tag) {
        case "CODE","EXEC","SHDR","SPRV","DXIL","DXBC","MTLB": return false
        }
    }
    name:=fmt.tprintf("%016x-%016x",h.id[0],base.hash_combine(h.id[1],cache.RESULTS_VERSION))
    return name==refs.names[index] && asset.asset_object_settle(&a)==.None
}
