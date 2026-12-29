package kai_assets

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:sync"
import "mirai:asset"
import "mirai:cook/cache"
import "mirai:std/base"
import "mirai:std/blake3"
import "mirai:store"
import vcs "mirai:kai"
import kcache "mirai:kai/cache"
import "mirai:kai/authority"
import "mirai:kai/remote"

// What a project's imports and cooks share with its team: a miss of cook/cache
// asks compatible producers, then the team's hosted cache for what another machine
// built under the same key, and what an import or a cook keeps is given to
// it, through a queue a thread of the client sends, so no import or cook
// waits on the server. The key of a result is the hash of its cache ref and of
// what builds its cache (builder_hash), so a change of one builder loses no
// result of another; a cache of no builder is not shared. Shaders are code that
// readers run: they come from the hosted cache alone, where only an admin of
// the team or a build token puts them. With the server away or the project in
// no team, the imports and cooks work alone, as without Kai.

LABEL_CACHE_KEY :: "kai-1/ddc-cache"

// 1 builds here too every mesh and shader taken from the team and compares the
// two (cache.Verify), n one of n: what differs is told and not used. Textures are
// left out: the block encoder of another GPU may give other bits.
VERIFY_ENV :: "MIRAI_DDC_VERIFY"

Shared_Cache :: struct {
    client:kcache.Client,
    keys:[Builder]store.Hash, // builder_hash of each
    verify:cache.Verify,
    verified:[2]string, // the caches it checks
    s:^store.Store, // where what is kept is read from to be given
}

// The key a cache ref is shared under: with what it runs on, of a cache whose
// results do (kcache.space_key), which a build for another system names.
cache_key :: proc(toolchain:store.Hash,namespace,name:string,target:=kcache.TARGET_HOST) -> store.Hash {
    h:blake3.Hasher
    blake3.init(&h)
    blake3.update(&h,transmute([]u8)string(LABEL_CACHE_KEY))
    scope:=toolchain
    blake3.update(&h,scope[:])
    blake3.update(&h,transmute([]u8)namespace)
    zero:=[1]u8{0}
    blake3.update(&h,zero[:])
    blake3.update(&h,transmute([]u8)name)
    return kcache.space_key(namespace,store.Hash(blake3.final(&h)),target)
}

// The source of the imports and cooks of the project at root for a caller
// that keeps machine open while they run (the editor), kept in c, which
// shared_close ends: none when root is no workspace of a team of machine and
// the environment gives no token (TOKEN_ENV). verify is the stride of what is
// built here too (cache.Verify); 0: what VERIFY_ENV says.
shared_source :: proc(c:^Shared_Cache,machine:^remote.Machine,root:string,options:kcache.Options={},verify:=u64(0)) -> cache.Source {
    c.s=machine.store
    for &key,builder in c.keys {key=builder_hash(builder)}
    c.verified={"meshes","shaders"}
    stride:=verify
    if stride==0 {
        text,_:=os.lookup_env(VERIFY_ENV,context.temp_allocator)
        stride,_=strconv.parse_u64(text)
    }
    source:=cache.Source{fetch=shared_fetch,kept=shared_kept,user=c}
    if stride!=0 {
        cache.verify_init(&c.verify,stride,c.verified[:],machine.allocator)
        c.verify.mismatch=shared_mismatch
        source.verify=&c.verify
    }
    opts:=options
    opts.toolchain=toolchain_hash()
    if repo,workspace:=vcs.workspace_repo_of(root);workspace {
        if l,linked:=remote.machine_link_of(machine,repo);linked {
            x,e:=remote.machine_repo(machine,l.repo)
            if e==.None && x.owner.kind==.Team {
                team:=vcs.Team_Id(x.owner.id)
                o,_,te:=remote.machine_team(machine,team)
                if te==.None && authority.team_role(&o,machine.user_id)!=.None {
                    opts.allow_shader_write|=authority.team_role(&o,machine.user_id)==.Admin
                    kcache.client_open(&c.client,machine,team,opts)
                    return source
                }
            }
        }
    }
    opts.allow_shader_write=true
    if text,set:=os.lookup_env(TOKEN_ENV,context.temp_allocator);set && kcache.client_open_token(&c.client,machine,text,opts) {
        return source
    }
    cache.verify_destroy(&c.verify)
    return {}
}

// Ends what shared_source opened, once what it gave was sent: how many
// results went each way.
shared_close :: proc(c:^Shared_Cache) -> (taken,given:int) {
    kcache.client_close(&c.client)
    if checked:=sync.atomic_load(&c.verify.checked);checked>0 {
        fmt.eprintfln("%s: %d results of the team were built here too, %d differ",VERIFY_ENV,checked,sync.atomic_load(&c.verify.mismatched))
    }
    cache.verify_destroy(&c.verify)
    return c.client.taken,c.client.given
}

// What the imports and cooks of the project at root take from and give to
// its team (cache.Team_Cache_Open), for a program that runs one job: when root
// is a workspace of a team's repository on the machine of the store s, which
// it borrows until close. Otherwise no source, and close is nil.
team_cache_open :: proc(s:^store.Store,root:string) -> (source:cache.Source,close:cache.Team_Cache_Close) {
    allocator:=context.allocator
    if s==nil || root=="" {return}
    if _,workspace:=vcs.workspace_repo_of(root);!workspace {
        if _,token:=os.lookup_env(TOKEN_ENV,context.temp_allocator);!token {return}
    }
    p,pe:=new(Team_Cache,allocator)
    if pe!=nil {return}
    p.allocator=allocator
    if remote.machine_open(&p.machine,s,allocator)!=.None {
        free(p,allocator)
        return
    }
    if source=shared_source(&p.cache,&p.machine,root);source.user==nil {
        remote.machine_close(&p.machine)
        free(p,allocator)
        return {},nil
    }
    source.user=p
    return source,team_cache_close
}

// cache is first: a source's user is one or the other.
@(private="file")
Team_Cache :: struct {
    cache:Shared_Cache,
    machine:remote.Machine,
    allocator:runtime.Allocator,
}

@(private="file")
team_cache_close :: proc(source:cache.Source) -> (taken,given:int) {
    p:=(^Team_Cache)(source.user)
    taken,given=shared_close(&p.cache)
    remote.machine_close(&p.machine)
    free(p,p.allocator)
    return
}

// Gives each ref of names the output the team's cache keeps for its key,
// brought whole into into, their refs set in one commit: Missing for a key the
// cache has none of and for a cache that is not shared, Failed for all when the
// server could not be asked.
@(private)
shared_fetch :: proc(user:rawptr,into:^store.Store,namespace:string,names:[]string,status:[]cache.Fetch_Status) {
    c:=(^Shared_Cache)(user)
    builder,shared:=builder_of(namespace)
    if !shared {return}
    keys,ke:=make([]store.Hash,len(names),context.temp_allocator)
    outputs,oe:=make([]store.Hash,len(names),context.temp_allocator)
    sets,se:=make([dynamic]store.Ref_Set,0,len(names),context.temp_allocator)
    if ke!=nil || oe!=nil || se!=nil {
        for &x in status {x=.Failed}
        return
    }
    for name,k in names {keys[k]=cache_key(c.keys[builder],namespace,name)}
    check:=Peer_Refs{namespace,names}
    if !kcache.fetch(&c.client,into,keys,outputs,builder==.Shaders?nil:peer_accept,&check,kcache.space_of(namespace)) {
        for &x in status {x=.Failed}
        return
    }
    for name,k in names {
        if outputs[k]=={} {continue}
        append(&sets,store.Ref_Set{namespace,name,outputs[k]})
        status[k]=.Taken
    }
    if len(sets)==0 || store.refs_set(into,sets[:])==.None {return}
    for &x in status {
        if x==.Taken {x=.Failed}
    }
}

// Gives the team what the cache kept: queued, and sent while the build goes on.
// A shader is given only by who may (kcache.Options.allow_shader_write).
@(private)
shared_kept :: proc(user:rawptr,namespace,name:string,object:store.Hash) {
    c:=(^Shared_Cache)(user)
    builder,shared:=builder_of(namespace)
    if !shared {return}
    kcache.give(&c.client,c.s,cache_key(c.keys[builder],namespace,name),object,kcache.space_of(namespace))
}

@(private)
shared_mismatch :: proc(user:rawptr,namespace,name:string,given,built:store.Hash) {
    a,b:[64]u8
    fmt.eprintfln("%s: %s/%s of the team is %s, built here %s",VERIFY_ENV,namespace,name,store.hex(given,&a),store.hex(built,&b))
}

// Keeps the machine's store s small when it is due (store.cache_maintain): the
// results its caches keep past what the engine at engine_root sets are
// forgotten, sooner when the disk is low, and never what Kai holds. For a
// program that opens or closes the store; no thread runs it.
// MIRAI_CACHE_SWEEP=0 leaves it to `kai clean`.
cache_upkeep :: proc(s:^store.Store,engine_root:string) -> (store.Cache_Maintained,store.Error) {
    if s==nil || s.state==nil {return {},.None}
    if off,_:=os.lookup_env("MIRAI_CACHE_SWEEP",context.temp_allocator);off=="0" {return {},.None}
    roots :: proc(user:rawptr,s:^store.Store,live:^[dynamic]store.Hash) -> store.Error {
        return vcs.store_live(s,live)==.None?.None:.Corrupt
    }
    return store.cache_maintain(s,{policy=cache.machine_policy(engine_root),roots=roots,reserve=store.RESERVE})
}

// What builds the caches a team shares.
Builder :: enum u8 {Meshes,Textures,Shaders}

@(private)
builder_of :: proc(namespace:string) -> (builder:Builder,shared:bool) {
    switch namespace {
    case store.CACHE_PREFIX+"meshes": return .Meshes,true
    case store.CACHE_PREFIX+"textures": return .Textures,true
    case store.CACHE_PREFIX+"shaders": return .Shaders,true
    }
    return
}

// The formats and the sources that say what a builder gives. Never the
// host, since each cooks to the same format on every platform (a block encoder
// of another GPU may give other bits, both valid; the first result of a key
// stands), and the sources are the same bytes on each (.gitattributes).
@(private)
Versions :: struct {
    node,header,asset,stream,mesh,texture,results,entry:int,
    sources:[Builder]u64,
}

@(private)
versions :: proc() -> Versions {
    return {
        node=store.NODE_VERSION,header=asset.HEADER_SIZE,asset=asset.VERSION,stream=asset.STREAM_VERSION,
        mesh=asset.MESH_VERSION,texture=asset.TEXTURE_VERSION,
        results=cache.RESULTS_VERSION,entry=cache.ENTRY_VERSION,
        sources={.Meshes=sources_hash(MESH_SOURCES),.Textures=sources_hash(TEXTURE_SOURCES),.Shaders=sources_hash(SHADER_SOURCES)},
    }
}

// What the results of builder are made by, of v.
@(private)
builder_scope :: proc(builder:Builder,v:Versions) -> store.Hash {
    scope:string
    switch builder {
    case .Meshes: scope=fmt.tprintf("meshes/%d/%d/%d/%d/%d/%d/%x",v.node,v.header,v.asset,v.stream,v.mesh,v.results,v.sources[builder])
    case .Textures: scope=fmt.tprintf("textures/%d/%d/%d/%d/%d/%d/%x",v.node,v.header,v.asset,v.stream,v.texture,v.results,v.sources[builder])
    case .Shaders: scope=fmt.tprintf("shaders/%d/%d/%x",v.node,v.entry,v.sources[builder])
    }
    return store.address_of_bytes(transmute([]u8)scope)
}

builder_hash :: proc(builder:Builder) -> store.Hash {return builder_scope(builder,versions())}

// What the machines that give each other results agree on: the formats that
// carry any of them. What built one is in its key (builder_hash).
toolchain_hash :: proc() -> store.Hash {
    v:=versions()
    return store.address_of_bytes(transmute([]u8)fmt.tprintf("%s/%d/%d/%d",LABEL_CACHE_KEY,v.node,v.header,v.asset))
}

@(private)
Peer_Refs :: struct {namespace:string,names:[]string}

// Only data formats used by cook/cache can come from peers, and what the hosted
// cache gives as one is held to the same. The asset parser requires a MIRA header
// and the id must reproduce the requested cache ref. How large a peer's may be
// kcache checks first.
@(private)
peer_accept :: proc(user:rawptr,index:int,s:^store.Store,output:store.Hash) -> bool {
    refs:=(^Peer_Refs)(user)
    if refs.namespace!="cache-meshes" && refs.namespace!="cache-textures" {return false}
    a:asset.Asset
    if asset.asset_open_object(&a,s,output)!=.None {return false}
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

// The sources that say what each builder gives, hashed as this program is
// built: a change of one makes other keys of its results, with no version to
// raise by hand. What they call and is not listed (std/math, the readers of
// sources) is in the key of a result or raises the version of its format.

@(private)
sources_hash :: proc(hashes:[$N]u64) -> u64 {
    hash:=u64(N)
    for h in hashes {hash=base.hash_combine(hash,h)}
    return hash
}

@(private)
MESH_SOURCES :: [?]u64{
    u64(#load_hash("../../cook/import/cook.odin","murmur64")),
    u64(#load_hash("../../cook/import/levels.odin","murmur64")),
    u64(#load_hash("../../cook/import/settings.odin","murmur64")),
    u64(#load_hash("../../asset/mesh.odin","murmur64")),
    u64(#load_hash("../../asset/mesh_build.odin","murmur64")),
    u64(#load_hash("../../asset/mesh_page_code.odin","murmur64")),
    u64(#load_hash("../../asset/morph.odin","murmur64")),
    u64(#load_hash("../../std/geom/cluster.odin","murmur64")),
    u64(#load_hash("../../std/geom/cluster_dag.odin","murmur64")),
    u64(#load_hash("../../std/geom/cluster_islands.odin","murmur64")),
    u64(#load_hash("../../std/geom/mesh.odin","murmur64")),
    u64(#load_hash("../../std/geom/partition.odin","murmur64")),
    u64(#load_hash("../../std/geom/simplify.odin","murmur64")),
    u64(#load_hash("../../asset/compress.odin","murmur64")),
    u64(#load_hash("../../asset/container.odin","murmur64")),
    u64(#load_hash("../../asset/document.odin","murmur64")),
    u64(#load_hash("../../asset/record.odin","murmur64")),
    u64(#load_hash("../../std/compressor/data/arrays.odin","murmur64")),
    u64(#load_hash("../../std/compressor/data/branch.odin","murmur64")),
    u64(#load_hash("../../std/compressor/data/columns.odin","murmur64")),
    u64(#load_hash("../../std/compressor/data/data.odin","murmur64")),
    u64(#load_hash("../../std/compressor/data/distance.odin","murmur64")),
    u64(#load_hash("../../std/compressor/data/encode.odin","murmur64")),
    u64(#load_hash("../../std/compressor/data/entropy.odin","murmur64")),
    u64(#load_hash("../../std/compressor/data/entropy_common.odin","murmur64")),
    u64(#load_hash("../../std/compressor/data/filter.odin","murmur64")),
    u64(#load_hash("../../std/compressor/data/frame.odin","murmur64")),
    u64(#load_hash("../../std/compressor/data/hist.odin","murmur64")),
    u64(#load_hash("../../std/compressor/data/huf_common.odin","murmur64")),
    u64(#load_hash("../../std/compressor/data/huf_compress.odin","murmur64")),
    u64(#load_hash("../../std/compressor/data/huf_decompress.odin","murmur64")),
    u64(#load_hash("../../std/compressor/data/records.odin","murmur64")),
    u64(#load_hash("../../std/compressor/data/repeat.odin","murmur64")),
}

@(private)
TEXTURE_SOURCES :: [?]u64{
    u64(#load_hash("../../cook/textures/cache.odin","murmur64")),
    u64(#load_hash("../../cook/textures/gpu.odin","murmur64")),
    u64(#load_hash("../../cook/textures/textures.odin","murmur64")),
    u64(#load_hash("../../asset/texture.odin","murmur64")),
    u64(#load_hash("../../asset/texture_bc6h.odin","murmur64")),
    u64(#load_hash("../../asset/texture_bc7.odin","murmur64")),
    u64(#load_hash("../../asset/texture_bc_planes.odin","murmur64")),
    u64(#load_hash("../../asset/texture_blocks.odin","murmur64")),
    u64(#load_hash("../../asset/texture_fields.odin","murmur64")),
    u64(#load_hash("../../std/geom/grid.odin","murmur64")),
    u64(#load_hash("../../shaders/cook/bcn.slang","murmur64")),
    u64(#load_hash("../../shaders/cook/bcn_activity.comp.slang","murmur64")),
    u64(#load_hash("../../shaders/cook/bcn_blocks.slang","murmur64")),
    u64(#load_hash("../../shaders/cook/bcn_bptc.slang","murmur64")),
    u64(#load_hash("../../shaders/cook/bcn_encode.comp.slang","murmur64")),
    u64(#load_hash("../../shaders/cook/bcn_rdo.slang","murmur64")),
    u64(#load_hash("../../shaders/cook/bcn_rdo.comp.slang","murmur64")),
    u64(#load_hash("../../asset/compress.odin","murmur64")),
    u64(#load_hash("../../asset/container.odin","murmur64")),
    u64(#load_hash("../../asset/document.odin","murmur64")),
    u64(#load_hash("../../asset/record.odin","murmur64")),
    u64(#load_hash("../../std/compressor/data/arrays.odin","murmur64")),
    u64(#load_hash("../../std/compressor/data/branch.odin","murmur64")),
    u64(#load_hash("../../std/compressor/data/columns.odin","murmur64")),
    u64(#load_hash("../../std/compressor/data/data.odin","murmur64")),
    u64(#load_hash("../../std/compressor/data/distance.odin","murmur64")),
    u64(#load_hash("../../std/compressor/data/encode.odin","murmur64")),
    u64(#load_hash("../../std/compressor/data/entropy.odin","murmur64")),
    u64(#load_hash("../../std/compressor/data/entropy_common.odin","murmur64")),
    u64(#load_hash("../../std/compressor/data/filter.odin","murmur64")),
    u64(#load_hash("../../std/compressor/data/frame.odin","murmur64")),
    u64(#load_hash("../../std/compressor/data/hist.odin","murmur64")),
    u64(#load_hash("../../std/compressor/data/huf_common.odin","murmur64")),
    u64(#load_hash("../../std/compressor/data/huf_compress.odin","murmur64")),
    u64(#load_hash("../../std/compressor/data/huf_decompress.odin","murmur64")),
    u64(#load_hash("../../std/compressor/data/records.odin","murmur64")),
    u64(#load_hash("../../std/compressor/data/repeat.odin","murmur64")),
}

// With the versions of the compilers: GENERATOR_CONTRACT, SLANG_VERSION, COMPILER_PROTOCOL.
@(private)
SHADER_SOURCES :: [?]u64{
    u64(#load_hash("../../asset/spirv.odin","murmur64")),
    u64(#load_hash("../../cook/shaders/cache.odin","murmur64")),
    u64(#load_hash("../../cook/shaders/compiler.odin","murmur64")),
    u64(#load_hash("../../cook/shaders/declarations.odin","murmur64")),
    u64(#load_hash("../../cook/shaders/extensions.odin","murmur64")),
    u64(#load_hash("../../cook/shaders/layouts.odin","murmur64")),
    u64(#load_hash("../../cook/shaders/programs.odin","murmur64")),
    u64(#load_hash("../../cook/shaders/schema.odin","murmur64")),
    u64(#load_hash("../../cook/shaders/shaders.odin","murmur64")),
    u64(#load_hash("../../cook/shaders/slang_setup.odin","murmur64")),
    u64(#load_hash("../../cook/shaders/spirv_size.odin","murmur64")),
    u64(#load_hash("../../cook/shaders/surface.odin","murmur64")),
    u64(#load_hash("../../cook/shaders/tools.odin","murmur64")),
    u64(#load_hash("../../cook/shaders/vfx.odin","murmur64")),
}
