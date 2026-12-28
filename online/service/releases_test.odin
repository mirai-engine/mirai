package service

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/hub"
import "mirai:kai/remote"
import "mirai:online"
import "mirai:std/base"
import "mirai:store"

// People who publish and play, each with the store of its machine.
@(private)
Person :: struct {
    using l:remote.Session,
    s:store.Store,
    user:kai.Principal_Id,
}

@(private)
person_open :: proc(t:^testing.T,sv:^Rig,x:^Person,folder,handle:string,loc:=#caller_location) -> bool {
    e:store.Error
    x.s,e=store.open(fmt.tprintf("%s/%s",folder,handle))
    if !testing.expect_value(t,e,store.Error.None,loc) {return false}
    if !testing.expect_value(t,remote.session_open_guest(&x.l,rig_name(sv)),kai.Error.None,loc) {return false}
    x.user=rig_join(t,sv,&x.l,handle,loc=loc)
    return true
}

@(private)
person_close :: proc(x:^Person) {
    remote.session_close(&x.l)
    store.close(&x.s)
}

@(private)
manifest_of :: proc(x:^Person,game,release:u8,visibility:=online.Release_Visibility.Private) -> online.Release_Manifest {
    return {game_id={0=game},release_id={0=release},publisher=x.user,created_at=i64le(release),visibility=visibility,
            engine_version={0='1'},net_version=1}
}

// Publishes a game whose program is content, and the files beside it, for one system.
@(private)
publish_game :: proc(t:^testing.T,x:^Person,game,release:u8,content:string,files:[][2]string={},visibility:=online.Release_Visibility.Private,loc:=#caller_location) -> (m:online.Release_Manifest,error:kai.Error) {
    m=manifest_of(x,game,release,visibility)
    all:=make([dynamic][2]string,context.temp_allocator)
    append(&all,[2]string{"a",content})
    append(&all,..files)
    online.release_sample(t,&x.s,&m,all[:],loc)
    testing.expect_value(t,online.release_manifest_sign(&m,&x.identity),kai.Error.None,loc)
    return m,online.release_publish(&x.l,&x.s,&m)
}

// Whether l brings every file of m for target into an empty store.
@(private)
game_read :: proc(t:^testing.T,l:^remote.Session,folder:string,m:^online.Release_Manifest,want:[][2]string,target:=0,loc:=#caller_location) -> kai.Error {
    path:=fmt.tprintf("%s/read",folder)
    os.remove_all(path)
    s,se:=store.open(path)
    if !testing.expect_value(t,se,store.Error.None,loc) {return .Io}
    defer store.close(&s)
    a:=&m.artifacts[target]
    online.release_get_chunks(l,&s,m,a.target,nil) or_return
    files:=make([dynamic]kai.File,context.temp_allocator)
    kai.tree_files(&s,a.tree,&files,context.temp_allocator) or_return
    span:=kai.span_make()
    seen:=make(map[store.Hash]struct{},context.temp_allocator)
    chunks,names:=make([dynamic]store.Hash,context.temp_allocator),make([dynamic]store.Hash,context.temp_allocator)
    kai.tree_chunks(&s,&span,a.tree,&seen,&chunks,&names) or_return
    online.release_get_chunks(l,&s,m,a.target,chunks[:]) or_return
    testing.expect_value(t,len(files),len(want),loc)
    for f,i in files {
        if f.size==0 { // there is nothing of it to bring
            testing.expect(t,f.address==kai.empty_address() && want[i][1]=="",loc=loc)
            continue
        }
        o,e:=store.object_open(&s,f.address)
        if !testing.expect_value(t,e,store.Error.None,loc) {continue}
        defer store.object_close(&o)
        bytes:=make([]u8,int(f.size),context.temp_allocator)
        testing.expect_value(t,store.object_read(&o,0,bytes),store.Error.None,loc)
        testing.expect(t,f.path==want[i][0] && string(bytes)==want[i][1],loc=loc)
    }
    return .None
}

// The bytes the store of an account takes, and those of all of them, once.
@(private)
releases_bytes :: proc(sv:^Rig,x:^Person) -> i64 {
    r,e:=hub.releases_take(sv.server,x.user)
    if e!=.None {return 0}
    defer hub.releases_done(sv.server,r)
    usage,_:=store.usage(r.s)
    return usage.bytes+usage.lent
}

// A game is published by an account, read by who may see it, and goes back to an
// earlier release. What a private release holds is given to nobody else.
@(test)
a_game_is_published_and_read :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-release")
    sv:Rig
    if !rig_start(t,&sv,folder) {return}
    running:=true
    defer if running {rig_stop(&sv)}
    alice,bob:Person
    defer {person_close(&alice);person_close(&bob)}
    if !person_open(t,&sv,&alice,folder,"alice") || !person_open(t,&sv,&bob,folder,"bob") {return}
    guest:remote.Session
    defer remote.session_close(&guest)
    if !testing.expect_value(t,remote.session_open_guest(&guest,rig_name(&sv)),kai.Error.None) {return}
    program,data:=hub.rig_noise(700_000),hub.rig_noise(30_000)
    files:=[][2]string{{"a",program},{"data/b.bin",data},{"data/empty",""}}
    first,e:=publish_game(t,&alice,1,1,program,files[1:],.Public)
    if !testing.expectf(t,e==.None,"%v %s",e,alice.why) {return}
    m,ge:=online.release_get(&guest,first.game_id)
    testing.expect(t,ge==.None && m==first)
    testing.expect_value(t,game_read(t,&guest,folder,&m,files),kai.Error.None)

    // Without an account nothing is sent nor published.
    _,me:=remote.missing(&guest,kai.RELEASES,{{0=1}})
    testing.expect_value(t,me,kai.Error.Unauthorized)
    testing.expect_value(t,remote.push_release(&guest,&alice.s,{first.artifacts[0].tree}),kai.Error.Unauthorized)
    mine:=first
    mine.release_id={0=7}
    testing.expect_value(t,online.release_manifest_sign(&mine,&guest.identity),kai.Error.None)
    testing.expect(t,online.release_publish(&guest,&alice.s,&mine)==.Unauthorized && strings.contains(guest.why,"account"),guest.why)

    // Another account is not told of what alice sent, and to name it does not make it bob's.
    span:=kai.span_make()
    seen:=make(map[store.Hash]struct{},context.temp_allocator)
    chunks:=make([dynamic]store.Hash,context.temp_allocator)
    testing.expect_value(t,kai.tree_chunks(&alice.s,&span,first.artifacts[0].tree,&seen,&chunks),kai.Error.None)
    lacking,le:=remote.missing(&bob.l,kai.RELEASES,chunks[:])
    testing.expect(t,le==.None && len(lacking)==len(chunks))
    theirs:=manifest_of(&bob,5,1)
    theirs.artifact_count,theirs.artifacts=1,first.artifacts
    testing.expect_value(t,online.release_manifest_sign(&theirs,&bob.identity),kai.Error.None)
    testing.expect_value(t,online.release_publish(&bob.l,&bob.s,&theirs),kai.Error.Missing)
    _,absent:=online.release_get(&bob.l,theirs.game_id)
    testing.expect_value(t,absent,kai.Error.Missing)

    // A private one: neither its release nor its files, by way of the public one either.
    second,se:=publish_game(t,&alice,1,2,data)
    testing.expect_value(t,se,kai.Error.None)
    for l in ([2]^remote.Session{&guest,&bob.l}) {
        _,pe:=online.release_get(l,first.game_id)
        testing.expect_value(t,pe,kai.Error.Unauthorized)
        _,_,pl:=online.release_list(l,first.game_id)
        testing.expect_value(t,pl,kai.Error.Unauthorized)
        testing.expect_value(t,game_read(t,l,folder,&second,{{"a",data}}),kai.Error.Unauthorized)
        testing.expect_value(t,online.release_rollback(l,first.game_id,first.release_id),kai.Error.Unauthorized)
    }
    testing.expect_value(t,release_set_visibility(sv.backing,first.game_id,alice.identity.key,.Private),authority.Error.None)
    testing.expect_value(t,online.release_rollback(&alice.l,first.game_id,first.release_id),kai.Error.None)
    testing.expect_value(t,release_set_visibility(sv.backing,first.game_id,alice.identity.key,.Public),authority.Error.None)
    _,hidden:=online.release_get(&guest,first.game_id,second.release_id)
    testing.expect_value(t,hidden,kai.Error.Unauthorized)
    testing.expect_value(t,online.release_get_chunks(&guest,&bob.s,&first,.Linux_X86_64,{second.artifacts[0].tree}),kai.Error.Unauthorized)
    testing.expect_value(t,online.release_get_chunks(&guest,&bob.s,&first,.Windows_X86_64,nil),kai.Error.Missing)
    // Published again, an old release does not take the place of the current one.
    testing.expect_value(t,online.release_publish(&alice.l,&alice.s,&second),kai.Error.None)
    head,ids,he:=online.release_list(&alice.l,first.game_id)
    testing.expect(t,he==.None && head==first.release_id && len(ids)==2)

    // What a folder may not be is refused, whatever the publisher signs.
    for how in ([]string{"no program","not a program","another's","of another key"}) {
        bad:=manifest_of(&alice,1,9)
        switch how {
        case "no program": online.release_sample(t,&alice.s,&bad,{{"b","x"}})
        case "not a program":
            online.release_sample(t,&alice.s,&bad,{{"a","x"},{"b","y"}})
            bad.artifacts[0].entry={0='b'}
        case: online.release_sample(t,&alice.s,&bad,{{"a","x"}})
        }
        if how=="another's" {bad.publisher=bob.user}
        testing.expect_value(t,online.release_manifest_sign(&bad,how=="of another key"?&bob.identity:&alice.identity),kai.Error.None)
        testing.expectf(t,online.release_publish(&alice.l,&alice.s,&bad)!=.None,"%s accepted",how)
    }

    remote.session_close(&guest)
    remote.session_close(&alice.l)
    remote.session_close(&bob.l)
    rig_stop(&sv)
    running=false
    rig_verify_clean(t,folder)
    if !rig_start(t,&sv,folder) {return}
    running=true
    if !testing.expect_value(t,remote.session_open_guest(&guest,rig_name(&sv)),kai.Error.None) {return}
    testing.expect_value(t,game_read(t,&guest,folder,&first,files),kai.Error.None)
    remote.session_close(&guest)
    rig_stop(&sv)
    running=false
    // Both releases of a store that went are said.
    os.remove_all(fmt.tprintf("%s/server/releases",folder))
    n,text:=rig_verify_text(folder)
    testing.expectf(t,n==2,"%d problems: %s",n,text)
}

// Two devices of an account publish one game for two systems: what the first sent,
// the second only names.
@(private)
release_add_windows :: proc(t:^testing.T,sv:^Rig,owner:^remote.Session,s:^store.Store,m:^online.Release_Manifest) -> bool {
    other:remote.Session
    if !testing.expect_value(t,remote.session_open_guest(&other,rig_name(sv)),kai.Error.None) {return false}
    defer remote.session_close(&other)
    if !rig_pair(t,owner,&other,"Windows") {return false}
    folder:=base.test_folder(t,"release-windows")
    own,e:=store.open(fmt.tprintf("%s/other",folder))
    if !testing.expect_value(t,e,store.Error.None) {return false}
    defer store.close(&own)
    first:=m^
    m.release_id={0=9}
    online.release_sample(t,&own,m,{{"a","windows"}})
    testing.expect_value(t,online.release_manifest_sign(m,&other.identity),kai.Error.None)
    if !testing.expect_value(t,online.release_publish(&other,&own,m),kai.Error.None) {return false}
    service_sweep(sv,sv.server,time.to_unix_seconds(time.now())+3601)
    testing.expect_value(t,game_read(t,owner,folder,&first,{{"a","game"}}),kai.Error.None)
    testing.expect_value(t,game_read(t,owner,folder,m,{{"a","game"}}),kai.Error.None)
    testing.expect_value(t,game_read(t,owner,folder,m,{{"a","windows"}},1),kai.Error.None)
    for x in ([2]^online.Release_Manifest{&first,m}) {
        testing.expect_value(t,online.release_rollback(owner,x.game_id,x.release_id),kai.Error.None)
    }
    return true
}

// A game goes with its releases and frees their room. Its id stays its
// publisher's, and nobody's once the operator took it out.
@(test)
a_game_is_taken_out :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"release-remove")
    sv:Rig
    if !rig_start(t,&sv,folder,{release_account_quota=600_000}) {return}
    running:=true
    defer if running {rig_stop(&sv)}
    alice,bob:Person
    defer {person_close(&alice);person_close(&bob)}
    if !person_open(t,&sv,&alice,folder,"alice") || !person_open(t,&sv,&bob,folder,"bob") {return}
    publish :: proc(t:^testing.T,x:^Person,game,release:u8,content:string,want:kai.Error,loc:=#caller_location) {
        _,e:=publish_game(t,x,game,release,content,loc=loc)
        testing.expect_value(t,e,want,loc)
    }
    content,other:=hub.rig_noise(400_000),hub.rig_noise(400_000)
    publish(t,&alice,1,1,content,.None)
    publish(t,&alice,2,1,other,.No_Space)
    testing.expect_value(t,online.release_remove(&bob.l,{0=1}),kai.Error.Unauthorized)
    testing.expect_value(t,online.release_remove(&bob.l,{0=1},{0=1}),kai.Error.Unauthorized)
    testing.expect_value(t,online.release_remove(&alice.l,{0=1}),kai.Error.None)
    _,gone:=online.release_get(&alice.l,{0=1})
    testing.expect_value(t,gone,kai.Error.Missing)
    testing.expect_value(t,online.release_remove(&alice.l,{0=1}),kai.Error.Missing)
    publish(t,&alice,2,1,other,.None)
    publish(t,&bob,1,1,content,.Unauthorized)
    testing.expect_value(t,online.release_remove(&alice.l,{0=2}),kai.Error.None)
    publish(t,&alice,1,2,content,.None)
    secret:=sv.own.operator
    testing.expect_value(t,online.release_remove(&bob.l,{0=1},secret),kai.Error.None)
    publish(t,&alice,1,3,content,.Unauthorized)
    testing.expect_value(t,online.release_remove(&alice.l,{0=1}),kai.Error.Missing)
    testing.expect_value(t,online.release_remove(&bob.l,{0=1},secret,allow=true),kai.Error.None)
    publish(t,&alice,1,3,content,.None)
    remote.session_close(&alice.l)
    remote.session_close(&bob.l)
    rig_stop(&sv)
    running=false
    rig_verify_clean(t,folder)
}

// An update sends what no release of the account holds, wherever in the game it is
// now, and goes on from what an upload that ended midway left.
@(test)
an_update_sends_only_what_changed :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-update")
    sv:Rig
    if !rig_start(t,&sv,folder) {return}
    defer rig_stop(&sv)
    alice:Person
    defer person_close(&alice)
    if !person_open(t,&sv,&alice,folder,"alice") {return}
    part:[6]string
    for &x,i in part {x=hub.rig_noise(200_000+i*1000)}
    for c,i in ([]struct {name:string,files:[][2]string,before:string,fresh:int}{ // before: what was sent and not published
        {"first",{{"b",part[0]},{"c",part[1]}},"",401_000},
        {"one more",{{"b",part[0]},{"c",part[1]},{"d",part[2]}},"",202_000},
        {"moved and one out",{{"e/x",part[2]},{"e/y",part[0]}},"",0},
        {"another game",{{"b",part[2]},{"c",part[3]}},"",203_000},
        {"sent before",{{"b",part[4]},{"c",part[5]}},part[4],205_000},
    }) {
        if c.before!="" {
            address,_:=store.put(&alice.s,transmute([]u8)c.before)
            chunks:=make([dynamic]store.Hash,context.temp_allocator)
            testing.expect_value(t,kai.object_chunks(&alice.s,address,kai.scratch_make(),nil,&chunks),kai.Error.None)
            testing.expect_value(t,remote.push_release(&alice.l,&alice.s,chunks[:]),kai.Error.None)
        }
        progress:remote.Progress
        alice.progress=&progress
        _,e:=publish_game(t,&alice,c.name=="another game"?2:1,u8(i+1),"program",c.files)
        alice.progress=nil
        if !testing.expectf(t,e==.None,"%s: %v %s",c.name,e,alice.why) {return}
        testing.expectf(t,progress.bytes>=i64(c.fresh) && progress.bytes<i64(c.fresh)+3000,"%s: sent %d, new %d",c.name,progress.bytes,c.fresh)
    }
}

// Under its reserve the disk takes no release, and does once there is room; nor
// does a server whose releases fill their quota.
@(test)
a_full_server_takes_no_release :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"release-disk")
    sv:Rig
    if !rig_start(t,&sv,folder) {return}
    defer rig_stop(&sv)
    alice:Person
    defer person_close(&alice)
    if !person_open(t,&sv,&alice,folder,"alice") {return}
    for said,i in ([]string{"disk","left on the server","no room","left on the server"}) {
        sv.own.options.disk_reserve=i==0?max(i64):0
        sv.own.options.release_quota=i==0?RELEASE_QUOTA:i==1?1000:0
        content:=hub.rig_noise(50_000)
        e:=i%2==0?online.release_room(&alice.l,{0=1},50_000):.None
        if i%2==1 {
            _,e=publish_game(t,&alice,1,1,content)
        }
        testing.expectf(t,e==.No_Space && strings.contains(alice.why,said),"%s: %v %s",said,e,alice.why)
    }
    sv.own.options.release_quota=RELEASE_QUOTA
    _,e:=publish_game(t,&alice,1,1,hub.rig_noise(50_000))
    testing.expectf(t,e==.None,"%v %s",e,alice.why)
}

// Anyone with an account publishes, up to its quota: the current releases have
// to fit, and the earlier ones give way, oldest first.
@(test)
an_account_publishes_within_its_quota :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"release-quota")
    sv:Rig
    if !rig_start(t,&sv,folder,{release_account_quota=1_000_000}) {return}
    running:=true
    defer if running {rig_stop(&sv)}
    p:[3]Person
    defer for &x in p {person_close(&x)}
    for name,i in ([]string{"alice","bob","carol"}) {if !person_open(t,&sv,&p[i],folder,name) {return}}
    alice,bob,carol:=&p[0],&p[1],&p[2]
    releases :: proc(t:^testing.T,l:^remote.Session,game:u8,loc:=#caller_location) -> string {
        _,ids,e:=online.release_list(l,{0=game})
        testing.expect_value(t,e,kai.Error.None,loc)
        out:=make([]u8,len(ids),context.temp_allocator)
        for id,i in ids {out[i]='0'+id[0]}
        return string(out)
    }
    publish :: proc(t:^testing.T,x:^Person,game,release:u8,content:string,want:kai.Error,loc:=#caller_location) {
        _,e:=publish_game(t,x,game,release,content,loc=loc)
        testing.expect_value(t,e,want,loc)
    }
    publish(t,alice,1,1,hub.rig_noise(400_000),.None)
    publish(t,alice,1,2,hub.rig_noise(400_000),.None)
    testing.expect_value(t,releases(t,&alice.l,1),"12")
    // A match is on the first, so the second goes though it is newer.
    now:=time.now()._nsec
    testing.expect_value(t,release_pin(sv.backing,{0=1},alice.identity.key,{0=1},now+i64(time.Hour)),authority.Error.None)
    publish(t,alice,1,3,hub.rig_noise(400_000),.None)
    testing.expect_value(t,releases(t,&alice.l,1),"13")
    testing.expect_value(t,online.release_rollback(&alice.l,{0=1},{0=1}),kai.Error.None)
    testing.expect_value(t,online.release_rollback(&alice.l,{0=1},{0=3}),kai.Error.None)
    // Before it is sent, what cannot fit is refused. Then what does not fit beside the other game.
    testing.expect_value(t,online.release_room(&alice.l,{0=2},1_000_000),kai.Error.None)
    testing.expect_value(t,online.release_room(&alice.l,{0=2},1_000_001),kai.Error.No_Space)
    publish(t,alice,2,4,hub.rig_noise(700_000),.No_Space)
    testing.expect(t,strings.contains(alice.why,"the others"),alice.why)
    publish(t,bob,3,5,hub.rig_noise(900_000),.None)
    publish(t,alice,2,6,hub.rig_noise(500_000),.None)
    testing.expect_value(t,releases(t,&alice.l,1),"13")
    // What several games of an account share counts once.
    shared:=hub.rig_noise(600_000)
    for game in u8(7)..=8 {
        _,e:=publish_game(t,carol,game,1,hub.rig_noise(50_000),{{"assets/x.tex",shared},{"assets/y.tex",hub.rig_noise(50_000)}})
        testing.expectf(t,e==.None,"%v %s",e,carol.why)
    }
    for game in u8(7)..=8 {testing.expect_value(t,online.release_remove(&carol.l,{0=game}),kai.Error.None)}
    // Going back to a larger release has to fit too, though a match kept it.
    publish(t,carol,5,1,hub.rig_noise(700_000),.None)
    testing.expect_value(t,release_pin(sv.backing,{0=5},carol.identity.key,{0=1},now+i64(time.Hour)),authority.Error.None)
    publish(t,carol,5,2,hub.rig_noise(10_000),.None)
    publish(t,carol,6,1,hub.rig_noise(700_000),.None)
    testing.expect_value(t,online.release_rollback(&carol.l,{0=5},{0=1}),kai.Error.No_Space)
    testing.expect_value(t,online.release_room(&carol.l,{0=3},1),kai.Error.Unauthorized)
    // The sweep ends what the match held, and what was sent and not published after a day.
    testing.expect(t,releases_bytes(&sv,alice)>=2_000_000)
    hub.server_sweep(sv.server,time.time_add(time.now(),2*time.Hour))
    testing.expect_value(t,releases(t,&alice.l,1),"3")
    testing.expect(t,releases_bytes(&sv,alice)>=2_000_000,"what was sent today waits")
    hub.server_sweep(sv.server,time.time_add(time.now(),25*time.Hour))
    left:=releases_bytes(&sv,alice)
    testing.expectf(t,left>=900_000 && left<1_000_000,"%d bytes for 900000",left)
    testing.expect(t,releases(t,&alice.l,2)=="6" && releases(t,&bob.l,3)=="5")
    for &x in p {remote.session_close(&x.l)}
    rig_stop(&sv)
    running=false
    rig_verify_clean(t,folder)
}

// An asset two projects have and four games of two accounts ship, for three systems,
// is on the server once: on its disk, and in a bucket, from where who may play a
// game reads it, and the server few times for who downloads a ZIP of it.
@(test)
an_asset_is_kept_once_for_projects_and_games :: proc(t:^testing.T) {
    for bucket in ([2]bool{false,true}) {
        folder:=base.test_folder(t,bucket?"release-once-bucket":"release-once")
        m:hub.Mock_S3
        if bucket && !testing.expect(t,hub.mock_start(&m)) {return}
        defer if bucket {hub.mock_stop(&m)}
        cfg:hub.S3_Config
        if bucket {
            m.client.cfg.public_endpoint=m.client.cfg.endpoint
            cfg=m.client.cfg
        }
        sv:Rig
        if !rig_start(t,&sv,folder,{http_addr="127.0.0.1:0"},{s3=cfg}) {return}
        defer rig_stop(&sv)
        ASSET,OWN :: 2_000_000,20_000
        asset:=hub.rig_noise(ASSET)
        last:online.Release_Manifest
        own:string
        p:[2]Person
        defer for &x in p {person_close(&x)}
        for &x,i in p {
            if !person_open(t,&sv,&x,folder,i==0?"alice":"bob") {return}
            // The project.
            repo:=kai.random_id(kai.Repo_Id)
            testing.expect_value(t,remote.repo_create(&x.l,{owner={kind=.User,id=([16]u8)(x.user)},id=repo,name="project"}),kai.Error.None)
            head:=hub.rig_commit(t,&x.s,&x.identity,{{"assets/x.tex",asset},{"code.odin",hub.rig_noise(OWN)}})
            _,e:=remote.publish(&x.l,&x.s,repo,"main",{},head,nil)
            testing.expect_value(t,e,kai.Error.None)
            // Its games.
            for game in 0..<2 {
                last=manifest_of(&x,u8(2*i+game+1),1,.Public)
                for _ in online.Release_Target {
                    own=hub.rig_noise(OWN)
                    online.release_sample(t,&x.s,&last,{{"a",own},{"assets/x.tex",asset}})
                }
                testing.expect_value(t,online.release_manifest_sign(&last,&x.identity),kai.Error.None)
                pe:=online.release_publish(&x.l,&x.s,&last)
                testing.expectf(t,pe==.None,"%v %s",pe,x.why)
            }
        }
        want:=i64(ASSET+(2+12)*OWN)
        disk,_:=store.usage(&sv.own.pool.s)
        testing.expectf(t,disk.bytes>=want-15_000 && disk.bytes<want+150_000,"%d bytes on the disk for %d",disk.bytes,want)
        files:=[][2]string{{"a",own},{"assets/x.tex",asset}}
        download:=release_download(&last,max(online.Release_Target))
        zip_check(t,play_request(t,&sv,download),files)
        if !bucket {continue}
        _,_,se:=hub.server_packs(sv.server,least=1)
        testing.expect_value(t,se,kai.Error.None)
        hub.server_sweep(sv.server,time.time_add(time.now(),2*store.GRACE))
        disk,_=store.usage(&sv.own.pool.s)
        testing.expectf(t,disk.bytes<200_000,"%d bytes stay on the disk",disk.bytes)
        guest:remote.Session
        if !testing.expect_value(t,remote.session_open_guest(&guest,rig_name(&sv)),kai.Error.None) {return}
        defer remote.session_close(&guest)
        before:=m.read_bytes
        testing.expect_value(t,game_read(t,&guest,folder,&last,files,2),kai.Error.None)
        testing.expectf(t,m.read_bytes-before>=ASSET-5_000,"%d bytes came from the bucket",m.read_bytes-before)
        gets:=m.gets
        before=m.read_bytes
        zip_check(t,play_request(t,&sv,download),files)
        testing.expectf(t,m.gets-gets<=2 && m.read_bytes-before<ASSET+1_000_000,"%d reads of %d bytes for a ZIP",m.gets-gets,m.read_bytes-before)
    }
}
