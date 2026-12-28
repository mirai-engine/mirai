package kai_assets

import "core:crypto"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:testing"
import "core:time"
import "mirai:asset"
import "mirai:cook/cache"
import "mirai:kai/hub"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:std/blake3"
import "mirai:store"
import vcs "mirai:kai"
import kcache "mirai:kai/cache"

// A format or a source rolls the keys of the builders it is part of, and of no other.
@(test)
each_builder_has_a_key_of_what_makes_its_results :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    base_versions:=versions()
    Case :: struct {name:string,change:proc(v:^Versions),rolls:bit_set[Builder]}
    cases:=[?]Case{
        {"nothing",proc(v:^Versions) {},{}},
        {"nodes",proc(v:^Versions) {v.node+=1},{.Meshes,.Textures,.Shaders}},
        {"header",proc(v:^Versions) {v.header+=1},{.Meshes,.Textures}},
        {"asset",proc(v:^Versions) {v.asset+=1},{.Meshes,.Textures}},
        {"stream",proc(v:^Versions) {v.stream+=1},{.Meshes,.Textures}},
        {"results",proc(v:^Versions) {v.results+=1},{.Meshes,.Textures}},
        {"mesh",proc(v:^Versions) {v.mesh+=1},{.Meshes}},
        {"texture",proc(v:^Versions) {v.texture+=1},{.Textures}},
        {"entry",proc(v:^Versions) {v.entry+=1},{.Shaders}},
        {"mesh sources",proc(v:^Versions) {v.sources[.Meshes]+=1},{.Meshes}},
        {"texture sources",proc(v:^Versions) {v.sources[.Textures]+=1},{.Textures}},
        {"shader sources",proc(v:^Versions) {v.sources[.Shaders]+=1},{.Shaders}},
    }
    for c in cases {
        v:=base_versions
        c.change(&v)
        for builder in Builder {
            rolled:=builder_scope(builder,v)!=builder_hash(builder)
            testing.expectf(t,rolled==(builder in c.rolls),"%s: %v rolls: %v",c.name,builder,rolled)
        }
    }
    seen:=make(map[store.Hash]struct{},allocator=context.temp_allocator)
    for builder in Builder {
        testing.expect(t,base_versions.sources[builder]!=0)
        seen[builder_hash(builder)]={}
    }
    seen[toolchain_hash()]={}
    testing.expect_value(t,len(seen),len(Builder)+1)
    meshes:=MESH_SOURCES
    changed:=meshes
    changed[0]+=1
    testing.expect(t,sources_hash(meshes)==base_versions.sources[.Meshes] && sources_hash(changed)!=sources_hash(meshes),"a source changes its digest")
}

@(test)
only_the_caches_of_a_builder_are_shared :: proc(t:^testing.T) {
    cases:=[?]struct{namespace:string,builder:Builder,shared:bool}{
        {"cache-meshes",.Meshes,true},{"cache-textures",.Textures,true},{"cache-shaders",.Shaders,true},
        {"meshes",{},false},{"cache-stages",{},false},{"cache-shaders-x",{},false},{"cache-targets",{},false},{"",{},false},
    }
    for c in cases {
        builder,shared:=builder_of(c.namespace)
        testing.expectf(t,builder==c.builder && shared==c.shared,"%q: %v %v",c.namespace,builder,shared)
        if shared {testing.expectf(t,kcache.space_of(c.namespace)!=.Device,"%q has a space that leaves the machine",c.namespace)}
    }
    // Those of the machine alone, and one nobody listed, are of no team.
    for namespace in ([]string{"cache-targets","cache-engine","cache-plugins","cache-thumbnails","cache-cuda-0","cache-x"}) {
        _,shared:=builder_of(namespace)
        testing.expectf(t,!shared && kcache.space_of(namespace)==.Device,"%q: %v",namespace,kcache.space_of(namespace))
    }
}

// The key of what every machine reads is the hash of the label, its scope, the
// namespace, a zero and the name, whatever the host is: machines already share
// results under it. What runs on one system adds which.
@(test)
a_shared_key_names_the_host_only_where_it_matters :: proc(t:^testing.T) {
    scope:=store.Hash{0=3}
    for c in ([]struct {namespace:string,portable:bool}{{"cache-meshes",true},{"cache-textures",true},{"cache-shaders",true},{"cache-stages",true},{"cache-nxc-ir",true},{"cache-nxc-spirv",true},{"cache-native-tools",false},{"cache-nxc-arm64",false}}) {
        bytes:=make([dynamic]u8,context.temp_allocator)
        append(&bytes,"kai-1/ddc-cache")
        append(&bytes,..scope[:])
        append(&bytes,c.namespace)
        append(&bytes,0)
        append(&bytes,"name")
        plain:=store.Hash(blake3.hash(bytes[:]))
        testing.expectf(t,(cache_key(scope,c.namespace,"name")==plain)==c.portable,"%s",c.namespace)
        // A build for another system names it, and gives what a build there gives.
        other:=kcache.Target{arch="other",os=ODIN_OS_STRING}
        testing.expectf(t,(cache_key(scope,c.namespace,"name",other)==cache_key(scope,c.namespace,"name"))==c.portable,"%s for another system",c.namespace)
        testing.expect_value(t,cache_key(scope,c.namespace,"name",kcache.TARGET_HOST),cache_key(scope,c.namespace,"name"))
    }
}

// A shader goes from an admin or a build token to the hosted cache and from
// there to every member; a writer's is not taken, not even by the server from a
// client that gives it as an admin's would, and no peer gives or is given one.
@(test)
shaders_are_shared_by_who_is_trusted_through_the_hosted_cache :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    folder:=base.test_folder(t,"ddc-shaders")
    if folder=="" {return}
    sv:hub.Server
    why,ok:=hub.server_start(&sv,{root=fmt.tprintf("%s/server",folder),host="127.0.0.1",port=-1,open=true,cache_quota=hub.CACHE_QUOTA,reserve=1<<10})
    if !testing.expectf(t,ok,"%s",why) {return}
    defer hub.server_stop(&sv)
    server:=hub.server_name(&sv,fmt.tprintf("127.0.0.1:%d",sv.port))
    stores:[4]store.Store
    machines:[4]remote.Machine
    defer for &x,i in machines {
        remote.machine_close(&x)
        store.close(&stores[i])
    }
    for &x,i in machines {
        name:=fmt.tprintf("machine%d",i)
        error:store.Error
        stores[i],error=store.open(fmt.tprintf("%s/%s",folder,name))
        if !testing.expect(t,error==.None && remote.machine_open(&x,&stores[i])==.None) {return}
        testing.expect_value(t,remote.machine_profile_set(&x,name,"desk"),vcs.Error.None)
    }
    testing.expect_value(t,test_account(&machines[0],server,"ana","Admin","desk",sv.operator),vcs.Error.None)
    team,te:=remote.machine_team_create(&machines[0],"studio","Studio")
    if !testing.expect_value(t,te,vcs.Error.None) {return}
    for &x in machines[1:3] {
        invite,_:=remote.machine_invite_make(&machines[0],{.Team,([16]u8)(team)},.Writer)
        if _,e:=remote.machine_invite_redeem(&x,server,invite,x.name,x.name,x.device);!testing.expect_value(t,e,vcs.Error.None) {return}
    }
    // Each a workspace of the team's repository.
    link:remote.Link
    roots:[3]string
    for i in 0..<3 {
        roots[i]=fmt.tprintf("%s/project%d",folder,i)
        os.make_directory_all(roots[i])
        testing.expect(t,os.write_entire_file(fmt.tprintf("%s/project.mirai",roots[i]),"{\"name\": \"Game\"}\n")==nil)
        p:Project
        if !testing.expect_value(t,project_create(&p,roots[i],&stores[i]),vcs.Error.None) {return}
        e:vcs.Error
        if i==0 {link,e=project_join(&p,&machines[i],authority.team_owner(team),.Private)} else {
            se:remote.Session
            if !testing.expect_value(t,remote.machine_connect(&machines[i],&se),vcs.Error.None) {return}
            defer remote.session_close(&se)
            if !testing.expect_value(t,remote.machine_refresh(&machines[i],&se),vcs.Error.None) {return}
            e=project_link(&p,&machines[i],link.repo)
        }
        project_close(&p)
        if !testing.expect_value(t,e,vcs.Error.None) {return}
    }
    code:=[]cache.Entry_File{{"spirv",transmute([]u8)string("\x03\x02\x23\x07 code")}}
    give :: proc(t:^testing.T,c:^Shared_Cache,s:^store.Store,source:cache.Source,name:string,code:[]cache.Entry_File) {
        testing.expect(t,cache.entry_put(s,"shaders",name,code,source=source),"it is kept here whoever may share it")
        kcache.drain(&c.client)
    }
    // claims: whether the client gives shaders, whoever the server takes them of.
    Case :: struct {name:string,machine:int,claims,trusted:bool}
    for c in ([]Case{{"by-admin",0,true,true},{"by-writer",1,false,false},{"by-forger",1,true,false}}) {
        shared:Shared_Cache
        source:=shared_source(&shared,&machines[c.machine],roots[c.machine],{allow_shader_write=c.claims && !c.trusted})
        if !testing.expect(t,source.fetch!=nil) {return}
        testing.expect_value(t,shared.client.options.allow_shader_write,c.claims)
        give(t,&shared,&stores[c.machine],source,c.name,code)
        // No ref lets a peer be given it.
        served,_:=store.ref_list(&stores[c.machine],remote.ddc_namespace(team,shared.client.options.toolchain),context.temp_allocator)
        testing.expect_value(t,len(served),0)
        _,given:=shared_close(&shared)
        testing.expectf(t,given==int(c.trusted),"%s: %d given",c.name,given)
        testing.expectf(t,shared.client.dropped==int(c.claims && !c.trusted),"%s: %d refused",c.name,shared.client.dropped)
    }
    // A build token, on a machine that is no member.
    se:remote.Session
    if !testing.expect_value(t,remote.machine_connect(&machines[0],&se),vcs.Error.None) {return}
    secret,ke:=remote.token_make(&se,team,{.Cache_Read,.Cache_Write},"ci",3600)
    remote.session_close(&se)
    testing.expect_value(t,ke,vcs.Error.None)
    {
        builder:Shared_Cache
        builder.s=&stores[3]
        for &key,b in builder.keys {key=builder_hash(b)}
        text:=remote.token_text(server,team,secret,remote.TOKEN_MARK)
        if !testing.expect(t,kcache.client_open_token(&builder.client,&machines[3],text,{toolchain=toolchain_hash(),metered=true,allow_shader_write=true})) {return}
        give(t,&builder,&stores[3],{kept=shared_kept,user=&builder},"by-token",code)
        _,given:=shared_close(&builder)
        testing.expect_value(t,given,1)
    }
    reader:Shared_Cache
    source:=shared_source(&reader,&machines[2],roots[2])
    if !testing.expect(t,source.fetch!=nil) {return}
    defer shared_close(&reader)
    for c in ([]struct{name:string,hit:bool}{{"by-admin",true},{"by-token",true},{"by-writer",false},{"by-forger",false},{"by-nobody",false}}) {
        e,found:=cache.entry_open(&stores[2],"shaders",c.name,source=source)
        testing.expectf(t,found==c.hit,"%s is a hit: %v",c.name,found)
        if !found {continue}
        read,read_ok:=cache.entry_read(&e,"spirv",context.temp_allocator)
        testing.expect(t,read_ok && string(read)==string(code[0].bytes))
        cache.entry_close(&e)
    }
    // Asked for as any output, its key has none: only who asks for a shader is given one.
    key:=[1]store.Hash{cache_key(reader.keys[.Shaders],"cache-shaders","by-admin")}
    for trusted in ([2]bool{false,true}) {
        output:[1]store.Hash
        testing.expect(t,kcache.fetch(&reader.client,&stores[2],key[:],output[:],space=trusted?.Shader:.Data))
        testing.expectf(t,(output[0]!={})==trusted,"asked as a shader %v: %v",trusted,output[0])
    }
    // A sweep of the server leaves its larger stores the room a sweep of a full volume takes.
    testing.expect_value(t,hub.server_sweep(&sv).incomplete,0)
    id:=team
    name:[2*len(vcs.Team_Id)]u8
    room,missing:=os.stat(fmt.tprintf("%s/server/cache/%s/reserve",folder,vcs.hex_text(id[:],name[:])),context.temp_allocator)
    testing.expect(t,missing==nil && room.size==1<<10)
}

// The file of an asset with its last chunk under another tag, whole.
@(private="file")
chunk_retagged :: proc(bytes:[]u8,tag:string) -> []u8 {
    header:=(^asset.Header)(raw_data(bytes))
    entries:=([^]asset.Chunk_Entry)(raw_data(bytes[asset.HEADER_SIZE:]))[:header.chunk_count]
    copy(mem.ptr_to_bytes(&entries[len(entries)-1].tag),tag)
    header.content_hash=asset.blob_hash(bytes)
    return bytes
}

// Whatever a peer names as a shader is refused, and so is a data asset that holds code.
@(test)
a_peer_gives_no_shader :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    s,e:=store.open(base.test_folder(t,"ddc-peer-shader"))
    if !testing.expect_value(t,e,store.Error.None) {return}
    defer store.close(&s)
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    KEY,VERSION :: 123,4
    name:=fmt.tprintf("%016x-%016x",KEY,base.hash_combine(VERSION,cache.RESULTS_VERSION))
    pixels:[64]u8
    mips:=[1][]u8{pixels[:]}
    for tag in ([]string{"","CODE","EXEC","SHDR","SPRV","DXIL","DXBC","MTLB"}) {
        doc:asset.Document
        if !testing.expect_value(t,asset.texture_document(&doc,&types,{id=cache.id(KEY,VERSION),width=4,height=4,format=.RGBA8,mips=mips[:]}),asset.Error.None) {return}
        defer asset.document_destroy(&doc)
        bytes,_:=asset.document_bytes(&doc,context.temp_allocator)
        if tag!="" {bytes=chunk_retagged(bytes,tag)}
        // As a peer sends it: asset.object_put would write it again without the tag.
        object,_:=store.put(&s,bytes)
        store.commit(&s)
        for namespace in ([]string{"cache-textures","cache-shaders","cache-meshes"}) {
            refs:=Peer_Refs{namespace,{name}}
            testing.expectf(t,peer_accept(&refs,0,&s,object)==(tag=="" && namespace=="cache-textures"),"%q in %s",tag,namespace)
        }
    }
}

// What a cache keeps past its time goes from the machine's store, and nothing Kai holds.
@(test)
an_upkeep_forgets_old_results_and_no_history :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    folder:=base.test_folder(t,"ddc-upkeep")
    if folder=="" {return}
    s,e:=store.open(fmt.tprintf("%s/store",folder))
    if !testing.expect_value(t,e,store.Error.None) {return}
    defer store.close(&s)
    root:=fmt.tprintf("%s/game",folder)
    os.make_directory_all(root)
    testing.expect(t,os.write_entire_file(fmt.tprintf("%s/project.mirai",root),"{\"name\": \"Game\"}\n")==nil)
    p:Project
    if !testing.expect_value(t,project_create(&p,root,&s),vcs.Error.None) {return}
    working:=vcs.repo_working(&p.workspace.repo)
    project_close(&p)
    held:=make([dynamic]store.Hash,context.temp_allocator)
    testing.expect_value(t,vcs.store_live(&s,&held),vcs.Error.None)
    old:=time.time_add(time.now(),-2*store.CACHE_TTL)
    for name,i in ([]string{"old","new"}) {
        bytes:=make([]u8,100<<10,context.temp_allocator)
        crypto.rand_bytes(bytes)
        object,_:=store.put(&s,bytes)
        testing.expect_value(t,store.ref_set(&s,"cache-meshes",name,object,i==0?old:time.now()),store.Error.None)
    }
    kept,ke:=cache_upkeep(&s,folder)
    testing.expect_value(t,ke,store.Error.None)
    testing.expectf(t,kept.forgotten==1 && kept.swept && kept.sweep.incomplete_reason==.None,"%v",kept)
    _,gone:=store.ref_get(&s,"cache-meshes","old")
    _,stays:=store.ref_get(&s,"cache-meshes","new")
    testing.expect(t,gone==.Missing && stays==.None)
    testing.expect(t,len(held)>0)
    for h in held {testing.expect(t,store.chunk_here(&s,h),"what Kai holds stays")}
    if testing.expect_value(t,project_open(&p,root,&s),vcs.Error.None) {
        testing.expect(t,vcs.repo_working(&p.workspace.repo)==working)
        project_close(&p)
    }
    again,ae:=cache_upkeep(&s,folder)
    testing.expect(t,ae==.None && !again.swept,"nothing is due right after")
}

// Makes an account and takes it; nobody needs its recovery code.
@(private)
test_account :: proc(m:^remote.Machine,server,handle,name,device:string,operator:=[32]u8{}) -> vcs.Error {
    _=remote.machine_register(m,server,handle,name,device,operator) or_return
    return remote.machine_resume(m,server)
}
