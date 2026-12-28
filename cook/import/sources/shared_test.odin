package sources

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:cook/cache"
import ka "mirai:cook/kai"
import "mirai:std/base"
import "mirai:store"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/hub"
import "mirai:kai/remote"

// A machine of the test: its store, what it holds of its teams and a project.
@(private="file")
Shared_Machine :: struct {
    s:store.Store,
    machine:remote.Machine,
    root:string,
}

@(private="file")
machine_open :: proc(t:^testing.T,m:^Shared_Machine,folder,name:string) -> bool {
    e:store.Error
    m.s,e=store.open(strings.concatenate({folder,"/",name,"/store"},context.temp_allocator))
    if !testing.expect_value(t,e,store.Error.None) {return false}
    if !testing.expect_value(t,remote.machine_open(&m.machine,&m.s),vcs.Error.None) {return false}
    if !testing.expect_value(t,remote.machine_profile_set(&m.machine,name,"laptop"),vcs.Error.None) {return false}
    m.root=strings.concatenate({folder,"/",name,"/game"},context.temp_allocator)
    os.make_directory_all(m.root)
    manifest:=strings.concatenate({m.root,"/project.mirai"},context.temp_allocator)
    return testing.expect(t,os.write_entire_file(manifest,transmute([]u8)string("{\"name\": \"Game\"}\n"))==nil)
}

@(private="file")
machine_close :: proc(m:^Shared_Machine) {
    remote.machine_close(&m.machine)
    store.close(&m.s)
}

// The bytes of a texture whose pixels key sets.
@(private="file")
texture :: proc(t:^testing.T,types:^asset.Types,key,version:u64) -> []u8 {
    pixels:=make([]u8,4*4*4,context.temp_allocator)
    for &p,i in pixels {p=u8(i)+u8(key)}
    mips:=[1][]u8{pixels}
    doc:asset.Document
    testing.expect_value(t,asset.texture_document(&doc,types,{id=cache.id(key,version),width=4,height=4,format=.RGBA8,mips=mips[:]},context.temp_allocator),asset.Error.None)
    bytes,_:=asset.document_bytes(&doc,context.temp_allocator)
    asset.document_destroy(&doc)
    return bytes
}

// Two machines of a team share derived data through the team's cache on its
// server: what Ana's cook keeps reaches the cache once the server hosts one,
// and Ben's misses of the same keys, looked
// up together, take them whole in one fetch, as the same bytes. What nobody
// built is a miss; a folder that is no workspace of a team shares nothing;
// and with the server down a miss is only a miss, built here.
@(test)
two_machines_of_a_team_share_derived_data_through_its_cache :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-shared-ddc")
    if folder=="" {return}
    sv:hub.Server
    why,started:=hub.server_start(&sv,{root=strings.concatenate({folder,"/server"},context.temp_allocator),host="127.0.0.1",port=-1,open=true})
    if !testing.expectf(t,started,"the server starts: %s",why) {return}
    stopped:=false
    defer if !stopped {hub.server_stop(&sv)}
    ana,ben:Shared_Machine
    if !machine_open(t,&ana,folder,"Ana") || !machine_open(t,&ben,folder,"Ben") {return}
    defer machine_close(&ana)
    defer machine_close(&ben)
    server:=hub.server_name(&sv,fmt.tprintf("127.0.0.1:%d",sv.port))
    if !testing.expect_value(t,test_account(&ana.machine,server,"ana","Ana","mac",sv.operator),vcs.Error.None) {return}
    team,oe:=remote.machine_team_create(&ana.machine,"studio","Studio")
    if !testing.expectf(t,oe==.None,"the team is made: %s",ana.machine.why) {return}
    link:remote.Link
    {
        p:ka.Project
        if !testing.expect_value(t,ka.project_create(&p,ana.root,&ana.s),vcs.Error.None) {return}
        je:vcs.Error
        link,je=ka.project_join(&p,&ana.machine,authority.team_owner(team),.Private)
        ka.project_close(&p)
        if !testing.expectf(t,je==.None,"the project joins the team: %s",ana.machine.why) {return}
    }
    text,ie:=remote.machine_invite_make(&ana.machine,{.Team,([16]u8)(team)},.Writer)
    if !testing.expectf(t,ie==.None,"the admin invites: %s",ana.machine.why) {return}
    if _,e:=remote.machine_invite_redeem(&ben.machine,server,text,"ben","Ben","pc");!testing.expectf(t,e==.None,"Ben joins: %s",ben.machine.why) {return}
    {
        p:ka.Project
        if !testing.expect_value(t,ka.project_create(&p,ben.root,&ben.s),vcs.Error.None) {return}
        le:=ka.project_link(&p,&ben.machine,link.repo)
        ka.project_close(&p)
        if !testing.expect_value(t,le,vcs.Error.None) {return}
    }
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    KEY,VERSION :: 0x5eed,3

    // Ana's cook, a program of one job, keeps results and gives them to the
    // team: the hosted cache keeps them only once the server has one.
    for c in ([2]struct{quota:i64,given:int}{{0,0},{hub.CACHE_QUOTA,2}}) {
        sv.options.cache_quota=c.quota
        source,close:=ka.team_cache_open(&ana.s,ana.root)
        if !testing.expect(t,close!=nil,"a workspace of a team's repository shares with it") {return}
        built:=cache.Cache{store=&ana.s,source=source}
        for key in ([]u64{KEY,KEY+3}) {
            testing.expect(t,cache.put(built,"textures",key,VERSION,texture(t,&types,key,VERSION)),"Ana's cook keeps its result")
        }
        taken,given:=close(source)
        testing.expectf(t,taken==0 && given==c.given,"%d: %d taken, %d given",c.quota,taken,given)
    }

    // Ben's editor keeps its team open and takes them whole, asking once for
    // what its pass lacks.
    shared:ka.Shared_Cache
    from:=ka.shared_source(&shared,&ben.machine,ben.root)
    if !testing.expect(t,from.fetch!=nil && from.kept!=nil,"Ben's workspace shares with the team") {return}
    Counted :: struct {source:cache.Source,calls:int}
    counted:=Counted{source=from}
    fetch :: proc(user:rawptr,into:^store.Store,namespace:string,names:[]string,status:[]cache.Fetch_Status) {
        c:=(^Counted)(user)
        c.calls+=1
        c.source.fetch(c.source.user,into,namespace,names,status)
    }
    found:[3]bool
    cache.lookup({store=&ben.s,source={fetch=fetch,user=&counted}},"textures",{KEY,KEY+3,KEY+1},VERSION,found[:])
    testing.expectf(t,counted.calls==1 && found==[3]bool{true,true,false},"one fetch takes what Ana built: %d, %v",counted.calls,found)
    use:=cache.Cache{store=&ben.s,source=from}
    file:asset.Asset
    if testing.expect(t,cache.load({store=&ben.s},"textures",KEY,VERSION,&file),"Ben's cook reads what it took") {
        testing.expect(t,file.blob.header.id==cache.id(KEY,VERSION),"the same result, by its id")
        asset.asset_close(&file)
    }
    testing.expect(t,!cache.has(use,"textures",KEY+1,VERSION),"what nobody built is a miss")
    taken,given:=ka.shared_close(&shared)
    testing.expect_value(t,taken,2)
    testing.expect_value(t,given,0)

    // A folder that is no workspace of a team shares nothing.
    _,none:=ka.team_cache_open(&ben.s,folder)
    testing.expect(t,none==nil,"a folder of no team's repository has no source")

    // With the server down a miss is a miss, and what came before stays here.
    hub.server_stop(&sv)
    stopped=true
    from=ka.shared_source(&shared,&ben.machine,ben.root)
    use.source=from
    testing.expect(t,!cache.has(use,"textures",KEY+2,VERSION),"with the server down a miss is built here")
    testing.expect(t,cache.has(use,"textures",KEY,VERSION),"what was taken before is here")
    ka.shared_close(&shared)
}

// Makes an account and takes it; nobody needs its recovery code.
@(private)
test_account :: proc(m:^remote.Machine,server,handle,name,device:string,operator:=[32]u8{}) -> vcs.Error {
    _=remote.machine_register(m,server,handle,name,device,operator) or_return
    return remote.machine_resume(m,server)
}
