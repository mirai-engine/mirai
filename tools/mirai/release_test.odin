package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:cook/build"
import ka "mirai:cook/kai"
import "mirai:kai"
import "mirai:kai/hub"
import "mirai:kai/remote"
import "mirai:online"
import "mirai:online/service"
import "mirai:project"
import "mirai:std/base"
import "mirai:store"

@(test)
release_local_game :: proc(t:^testing.T) {
    a:=context.temp_allocator
    folder:=base.test_folder(t,"local-release")
    owner:=project.path(folder,"project",allocator=a)
    ship:=project.path(folder,"ship",allocator=a)
    machine:=project.path(folder,"store",allocator=a)
    install:=project.path(folder,"installed",allocator=a)
    m:=project.manifest_default("Pilot")
    m.game_id=project.game_id_new()
    for dir in ([]string{owner,ship}) {
        testing.expect(t,os.make_directory_all(dir)==nil)
        path:=project.path(dir,project.PROJECT_FILE,allocator=a)
        testing.expect(t,project.manifest_write(path,&m).code==.None)
    }
    sv:hub.Server
    v:=service.Service{config={http_addr="127.0.0.1:0"}}
    why,started:=hub.server_start(&sv,{host="127.0.0.1",port=-1,open=true,
        root=project.path(folder,"server",allocator=a),extension=service.extension(&v)})
    if !testing.expectf(t,started,"%s",why) {return}
    defer hub.server_stop(&sv)
    server:=hub.server_name(&sv,fmt.tprintf("127.0.0.1:%d",sv.port))
    catalog,configured_service:=os.lookup_env("MIRAI_CATALOG_SERVICE",a)
    address:=fmt.tprintf("127.0.0.1:%d",v.play_http.port)
    if !testing.expect(t,os.set_env("MIRAI_CATALOG_SERVICE",address)==nil) {return}
    defer {
        if configured_service {os.set_env("MIRAI_CATALOG_SERVICE",catalog)}
        else {os.unset_env("MIRAI_CATALOG_SERVICE")}
    }
    exe:="Pilot"+project.EXECUTABLE_SUFFIX
    bin:=project.path(ship,exe,allocator=a)
    testing.expect(t,os.write_entire_file(bin,"one",os.perm(0o755))==nil)
    other_machine:=project.path(folder,"other-machine",allocator=a)
    for folder,i in ([2]string{machine,other_machine}) {
        s,se:=store.open(folder)
        if !testing.expect_value(t,se,store.Error.None) {return}
        defer store.close(&s)
        m:remote.Machine
        testing.expect_value(t,remote.machine_open(&m,&s),kai.Error.None)
        defer remote.machine_close(&m)
        testing.expect_value(t,test_account(&m,server,i==0?"pilot":"rival","Pilot","Desktop"),kai.Error.None)
    }
    run :: proc(t:^testing.T,owner,machine:string,args:..string) -> Release_Result {
        options:=make([dynamic]string,context.temp_allocator)
        append(&options,..args)
        append(&options,"--project",owner)
        verb,dir,_,p,ok:=release_parse(options[:])
        if !testing.expect(t,ok && dir==owner) {return {}}
        r,why:=release_run("",owner,machine,verb,p)
        testing.expectf(t,why=="","%s: %s",verb,why)
        return r
    }
    file:=project.path(owner,project.PROJECT_FILE,allocator=a)
    for text in ([]string{`{"name":"Pilot"}`,`{"name":"Pilot","game_id":""}`}) {
        if !testing.expect(t,os.write_entire_file(file,text)==nil) {return}
        _,problem:=release_run("",owner,machine,"publish",{server=server,shipped=ship})
        unchanged,err:=os.read_entire_file(file,a)
        testing.expectf(t,strings.contains(problem,"project.mirai has no game_id") &&
                        err==nil && string(unchanged)==text,"%s: %s",text,problem)
    }
    if !testing.expect(t,project.manifest_write(file,&m).code==.None) {return}
    receipt :: proc(t:^testing.T,owner,dir:string,target:online.Release_Target) {
        testing.expect(t,build.game_receipt_write(dir,build.release_sources(owner,""),target,true))
    }
    receipt(t,owner,ship,build.release_target())
    first:=run(t,owner,machine,"publish","--shipped",ship,"--server",server,"--visibility","public")
    if !testing.expect(t,len(first.game_id)==32 && first.can_play) {return}
    testing.expect_value(t,first.game_id,base.text_get(m.game_id[:]))
    copy_root:=project.path(folder,"copy",allocator=a)
    if !testing.expect(t,os.make_directory_all(copy_root)==nil) {return}
    copy_file:=project.path(copy_root,project.PROJECT_FILE,allocator=a)
    copy_ship:=project.path(folder,"other-ship",allocator=a)
    if !testing.expect(t,os.make_directory_all(copy_ship)==nil) {return}
    alternate:=project.manifest_default("PILOT")
    alternate_file:=project.path(copy_ship,project.PROJECT_FILE,allocator=a)
    alternate_bin:=project.path(copy_ship,"PILOT"+project.EXECUTABLE_SUFFIX,allocator=a)
    if !testing.expect(t,project.manifest_write(alternate_file,&alternate).code==.None &&
        os.write_entire_file(alternate_bin,"copy",os.perm(0o755))==nil) {return}
    Case :: struct {machine,visibility,flag:string,refused:bool}
    for c in ([]Case{
        {machine,"public","",true},
        {machine,"public","--drop-targets",true},
        {other_machine,"public","",false},
        {machine,"private","",false},
        {machine,"public","--allow-duplicate-name",false},
    }) {
        other:=m
        other.game_id=project.game_id_new()
        if !testing.expect(t,project.manifest_write(copy_file,&other).code==.None) {return}
        alternate.game_id=other.game_id
        if !testing.expect(t,project.manifest_write(alternate_file,&alternate).code==.None) {return}
        receipt(t,copy_root,copy_ship,build.release_target())
        args:=[]string{"publish","--server",server,"--visibility",c.visibility,"--shipped",copy_ship,c.flag}
        _,_,_,options,ok:=release_parse(args[:c.flag==""?len(args)-1:len(args)])
        if !testing.expect(t,ok) {return}
        result,problem:=release_run("",copy_root,c.machine,"publish",options)
        if c.refused {
            testing.expectf(t,strings.contains(problem,first.game_id) &&
                strings.contains(problem,"--allow-duplicate-name"),"%v: %s",c,problem)
        } else {
            testing.expectf(t,problem=="" && result.game_id==base.text_get(other.game_id[:]),
                            "%v: %s",c,problem)
        }
    }
    initial:=run(t,owner,machine,"play","--install-root",install,"--no-launch")
    first_meta,read_err:=os.read_entire_file(project.path(initial.installed_dir,"mirai.play",allocator=a),a)
    endpoint,key,configured:=build.release_play_endpoint(server)
    testing.expect(t,configured && read_err==nil && string(first_meta)==fmt.tprintf(
        "%s\n%s\n%s#%s\n",first.game_id,first.release_id,endpoint,release_hex(key[:])))
    status:=run(t,owner,machine,"status")
    testing.expect(t,status.action=="Play Build" && !status.update_needed)
    bindings:=project.path(owner,"game","shaders",allocator=a)
    testing.expect(t,os.make_directory_all(bindings)==nil)
    generated:=project.path(bindings,"shaders_gen.odin",allocator=a)
    testing.expect(t,os.write_entire_file(generated,"generated")==nil)
    testing.expect(t,!run(t,owner,machine,"status").update_needed)
    leak:=project.path(ship,"private.odin",allocator=a)
    testing.expect(t,os.write_entire_file(leak,"source")==nil)
    _,rejected:=release_run("",owner,machine,"publish",{shipped=ship})
    testing.expect(t,rejected!="" && run(t,owner,machine,"list").release_id==first.release_id)
    testing.expect(t,os.remove(leak)==nil)
    testing.expect(t,os.write_entire_file(bin,"two")==nil)
    changed:=run(t,owner,machine,"status")
    testing.expect(t,changed.action=="Update Game" && changed.can_play)
    other:=project.path(folder,"other",allocator=a)
    if !testing.expect(t,os.make_directory_all(other)==nil) {return}
    path:=project.path(other,project.PROJECT_FILE,allocator=a)
    testing.expect(t,project.manifest_write(path,&m).code==.None)
    target:="windows_x86_64" if ODIN_OS!=.Windows else "linux_x86_64"
    entry:=project.path(other,ODIN_OS==.Windows?"Pilot":"Pilot.exe",allocator=a)
    testing.expect(t,os.write_entire_file(entry,"another build",os.perm(0o755))==nil)
    extra:=fmt.tprintf("%s=%s",target,other)
    for bad in ([]string{extra,"bad=dir","windows_x86_64="}) {
        _,_,_,_,ok:=release_parse({"publish","--shipped",extra,"--shipped",bad})
        testing.expect(t,!ok)
    }
    third:="darwin_arm64" if ODIN_OS!=.Darwin else "linux_x86_64"
    receipt(t,owner,ship,build.release_target())
    unix:=project.path(folder,"third",allocator=a)
    if !testing.expect(t,base.copy_directory_all(unix,ODIN_OS==.Windows?other:ship)==nil) {return}
    for label,platform in online.RELEASE_TARGETS {
        if label==target {receipt(t,owner,other,platform)}
        if label==third {receipt(t,owner,unix,platform)}
    }
    bad_manifest:=m
    bad_manifest.game_id=project.game_id_new()
    if !testing.expect(t,project.manifest_write(path,&bad_manifest).code==.None) {return}
    _,_,_,bad_options,_:=release_parse({"publish","--shipped",extra,"--shipped",ship})
    _,mismatch:=release_run("",owner,machine,"publish",bad_options)
    testing.expectf(t,strings.contains(mismatch,"game_id"),"%s",mismatch)
    testing.expect_value(t,run(t,owner,machine,"list").release_id,first.release_id)
    if !testing.expect(t,project.manifest_write(path,&m).code==.None) {return}
    third_build:=fmt.tprintf("%s=%s",third,unix)
    second:=run(t,owner,machine,"publish","--shipped",extra,"--shipped",ship,
                "--shipped",third_build,
                "--play-service","localhost:9123")
    testing.expect(t,second.game_id==first.game_id && second.release_id!=first.release_id)
    testing.expect(t,!second.update_needed && !os.exists(project.path(ship,"mirai.play",allocator=a)))
    testing.expect(t,os.write_entire_file(entry,"new",os.perm(0o755))==nil)
    testing.expect(t,run(t,owner,machine,"status").update_needed)
    testing.expect(t,os.write_entire_file(bin,"unpublished")==nil)
    play:=run(t,owner,machine,"play","--install-root",install,"--no-launch")
    if !testing.expect(t,play.release_id==second.release_id && os.is_dir(play.saves_dir)) {return}
    testing.expect(t,!os.exists(initial.installed_dir),"Updating removes the verified previous version")
    run(t,owner,machine,"play","--release",first.release_id,"--install-root",install,"--no-launch")
    testing.expect(t,os.is_dir(play.installed_dir) && os.is_dir(initial.installed_dir),
                   "An explicit older version never evicts the current release")
    local:=project.path(initial.installed_dir,"local.txt",allocator=a)
    testing.expect(t,os.write_entire_file(local,"keep")==nil)
    meta,err:=os.read_entire_file(project.path(play.installed_dir,"mirai.play",allocator=a),a)
    _,pin,_:=kai.server_parse(server)
    expected:=fmt.tprintf("%s\n%s\nlocalhost:9123#%s\n",second.game_id,second.release_id,
                          release_hex(pin[:]))
    testing.expect(t,err==nil && string(meta)==expected)
    installed:=project.path(play.installed_dir,exe,allocator=a)
    bytes,e:=os.read_entire_file(installed,a)
    testing.expect(t,e==nil && string(bytes)=="two")
    again:=run(t,owner,machine,"play","--install-root",install,"--no-launch")
    testing.expect_value(t,again.installed_dir,play.installed_dir)
    testing.expect(t,os.exists(local),"Never prune an installation with local changes")
    testing.expect(t,os.write_entire_file(installed,"tampered")==nil)
    save:=project.path(play.saves_dir,"progress",allocator=a)
    testing.expect(t,os.write_entire_file(save,"keep")==nil)
    repaired:=run(t,owner,machine,"play","--install-root",install,"--no-launch")
    restored,re:=os.read_entire_file(installed,a)
    testing.expect(t,restored!=nil && re==nil && string(restored)=="two" &&
                     repaired.installed_dir==play.installed_dir)
    extra_file:=project.path(play.installed_dir,".DS_Store",allocator=a)
    testing.expect(t,os.write_entire_file(extra_file,"local")==nil)
    run(t,owner,machine,"play","--install-root",install,"--no-launch")
    progress,pe:=os.read_entire_file(save,a)
    testing.expect(t,pe==nil && string(progress)=="keep" && !os.exists(extra_file))
    preserved:=false
    walker:=os.walker_create(install)
    defer os.walker_destroy(&walker)
    for f in os.walker_walk(&walker) {
        if f.name!=".DS_Store" {continue}
        old,err:=os.read_entire_file(f.fullpath,a)
        preserved=err==nil && string(old)=="local"
    }
    testing.expect(t,preserved,"A repair preserves local files outside the signed installation")
    receipt(t,owner,ship,build.release_target())
    s,se:=store.open(machine)
    if !testing.expect_value(t,se,store.Error.None) {return}
    identity,ie:=kai.machine_identity(&s)
    store.close(&s)
    if !testing.expect_value(t,ie,kai.Error.None) {return}
    l:remote.Session
    if !testing.expect_value(t,remote.session_open(&l,server,identity),kai.Error.None) {return}
    defer remote.session_close(&l)
    game:online.Game_Id
    if !testing.expect(t,kai.hex_parse(first.game_id,game[:])) {return}
    before,be:=online.release_get(&l,game)
    if !testing.expect(t,be==.None && before.artifact_count==3) {return}
    testing.expect(t,os.remove_all(other)==nil)
    edit:=project.path(owner,"game","edited.odin",allocator=a)
    if !testing.expect(t,os.write_entire_file(edit,"package game")==nil) {return}
    old:=time.time_add(time.now(),-time.Hour)
    testing.expect(t,os.change_times(edit,old,old)==nil)
    receipt(t,owner,ship,build.release_target())
    testing.expect(t,os.write_entire_file(edit,"package demo")==nil)
    testing.expect(t,os.change_times(edit,old,old)==nil)
    _,restamped:=release_run("",owner,machine,"publish",{shipped=ship,drop_targets=true})
    testing.expectf(t,strings.contains(restamped,"Rebuild the game"),"%s",restamped)
    testing.expect_value(t,run(t,owner,machine,"list").release_id,second.release_id)
    receipt(t,owner,ship,build.release_target())
    _,stale:=release_run("",owner,machine,"publish",{shipped=ship})
    testing.expectf(t,strings.contains(stale,"--target all"),"%s",stale)
    testing.expect_value(t,run(t,owner,machine,"list").release_id,second.release_id)
    testing.expect(t,os.remove(edit)==nil)
    receipt(t,owner,ship,build.release_target())
    Update :: struct{visibility:string,drop:bool}
    for c in ([]Update{{"public",false},{"private",false},{"public",true}}) {
        r,problem:=release_run("",owner,machine,"publish",{shipped=ship,visibility=c.visibility,
                               drop_targets=c.drop,allow_duplicate_name=true})
        if !testing.expectf(t,problem=="" && !r.update_needed,"%v: %s",c,problem) {return}
        head,he:=online.release_get(&l,game)
        testing.expect(t,he==.None && release_hex(head.release_id[:])==r.release_id &&
                       head.artifact_count==(c.drop?1:3))
        for &item in head.artifacts[:head.artifact_count] {
            if item.target==build.release_target() {
                testing.expect(t,item.digest!=before.artifacts[item.target].digest)
            } else {testing.expect(t,!c.drop && item==before.artifacts[item.target])}
        }
    }
    back:=run(t,owner,machine,"rollback",first.release_id)
    testing.expect(t,back.release_id==first.release_id && back.update_needed)
    list:=run(t,owner,machine,"list")
    testing.expect(t,list.release_id==first.release_id && len(list.releases)==5)
    testing.expect(t,!ka.project_exists(owner))

    // An editor can keep the workspace open while the release process checks it.
    editor_store,opened:=store.open(machine)
    if !testing.expect_value(t,opened,store.Error.None) {return}
    defer store.close(&editor_store)
    w:kai.Workspace
    if !testing.expect_value(t,kai.workspace_create(&w,owner,&editor_store,identity),kai.Error.None) {return}
    defer kai.workspace_close(&w)
    options:=Release_Options{shipped=ship,drop_targets=true,allow_duplicate_name=true}
    _,pending:=release_run("",owner,machine,"publish",options)
    testing.expectf(t,strings.contains(pending,"Commit or discard"),"%s",pending)
    _,commit:=kai.workspace_new(&w,{kai.repo_working(&w.repo)})
    if !testing.expect_value(t,commit,kai.Error.None) {return}
    op:=w.repo.op
    published,problem:=release_run("",owner,machine,"publish",options)
    if !testing.expectf(t,problem=="" && published.release_id!=first.release_id,"%s",problem) {return}
    note:=project.path(owner,"notes.txt",allocator=a)
    testing.expect(t,os.write_entire_file(note,"edit outside the game inputs")==nil)
    _,blocked:=release_run("",owner,machine,"publish",options)
    testing.expectf(t,strings.contains(blocked,"notes.txt"),"%s",blocked)
    testing.expect_value(t,run(t,owner,machine,"list").release_id,published.release_id)
    testing.expect_value(t,w.repo.op,op)
}

@(test)
release_account_publishes_across_devices :: proc(t:^testing.T) {
    a:=context.temp_allocator
    root:=base.test_folder(t,"release-devices")
    owner:=project.path(root,"project",allocator=a)
    ship:=project.path(root,"ship",allocator=a)
    manifest:=project.manifest_default("Pilot")
    manifest.game_id=project.game_id_new()
    for dir in ([]string{owner,ship}) {
        if !testing.expect(t,os.make_directory_all(dir)==nil) {return}
        path:=project.path(dir,project.PROJECT_FILE,allocator=a)
        if !testing.expect(t,project.manifest_write(path,&manifest).code==.None) {return}
    }
    sv:hub.Server
    v:=service.Service{config={}}
    why,started:=hub.server_start(&sv,{host="127.0.0.1",port=-1,open=true,
        root=project.path(root,"hub",allocator=a),extension=service.extension(&v)})
    if !testing.expectf(t,started,"%s",why) {return}
    defer hub.server_stop(&sv)
    server:=hub.server_name(&sv,fmt.tprintf("127.0.0.1:%d",sv.port))
    publisher:kai.Principal_Id
    desktop:remote.Session
    defer remote.session_close(&desktop)
    game:online.Game_Id
    if !testing.expect(t,kai.hex_parse(base.text_get(manifest.game_id[:]),game[:])) {return}
    targets:=[3]online.Release_Target{.Linux_X86_64,.Darwin_Arm64,.Windows_X86_64}
    expected:[online.Release_Target]online.Release_Artifact
    bytes:=make([]u8,2*online.RELEASE_CHUNK+1,a)
    for name,i in ([]string{"desktop","laptop","studio"}) {
        machine:=project.path(root,name,allocator=a)
        s,se:=store.open(machine)
        if !testing.expect_value(t,se,store.Error.None) {return}
        identity,ie:=kai.machine_identity(&s)
        store.close(&s)
        if !testing.expect_value(t,ie,kai.Error.None) {return}
        device:remote.Session
        l:=i==0?&desktop:&device
        if !testing.expect_value(t,remote.session_open(l,server,identity),kai.Error.None) {return}
        defer if i!=0 {remote.session_close(l)}
        if i>0 {
            q,e:=remote.pair_start(l,name)
            if !testing.expect_value(t,e,kai.Error.None) {return}
            _,err:=remote.pair_approve(&desktop,q.code)
            if !testing.expect_value(t,err,kai.Error.None) {return}
        }
        target:=targets[i]
        windows:=target==.Windows_X86_64
        bin:=project.path(ship,windows?"Pilot.exe":"Pilot",allocator=a)
        state:=Release_State{game_id=release_hex(game[:]),server=server,visibility="private"}
        bytes[len(bytes)-1]=u8(i+1)
        if !testing.expect(t,os.write_entire_file(bin,bytes,os.perm(0o755))==nil) {return}
        testing.expect(t,build.game_receipt_write(ship,build.release_sources(owner,""),
                                                   target,true))
        if i==1 {
            // Resume an interrupted upload at a non-chunk boundary on a new connection.
            path:=project.path(root,"partial.mrel",allocator=a)
            service,key,_:=build.release_play_endpoint(server)
            play:=fmt.tprintf("%s\n\n%s#%s\n",state.game_id,service,release_hex(key[:]))
            info,pe:=build.release_pack_dir(ship,path,allocator=a,play=play,windows=windows)
            if !testing.expect(t,pe==.None) {return}
            f,fe:=os.open(path)
            if !testing.expect(t,fe==nil) {return}
            defer os.close(f)
            buffer:[1031]u8
            prefix:=buffer[:min(len(buffer),int(info.archive_bytes)-1)]
            n,re:=os.read_full(f,prefix)
            if !testing.expect(t,re==nil && n==len(prefix)) {return}
            at,sealed,ue:=online.release_upload_begin(l,store.Hash(info.digest),
                                                      i64(info.archive_bytes))
            if !testing.expect(t,ue==.None && !sealed && at==0) {return}
            if !testing.expect(t,online.release_upload_chunk(l,at,prefix)==.None) {return}
        }
        scratch:=project.path(owner,".mirai",allocator=a)
        if i==0 {
            alone:=state
            why:=release_publish_game("",owner,scratch,game,identity,{shipped=ship},&alone,target)
            testing.expectf(t,strings.contains(why,"mirai kai login"),"a device with no account hears how to get one: %s",why)
            // It hears it before the build, which here has no tool to run.
            alone=state
            labels:=online.RELEASE_TARGETS
            building:=Release_Options{target=labels[target]}
            why=release_publish_game("",owner,scratch,game,identity,building,&alone,target)
            testing.expectf(t,strings.contains(why,"mirai kai login"),"no build comes first: %s",why)
            made,e:=remote.user_register(l,"pilot","Pilot",name)
            if !testing.expect_value(t,e,kai.Error.None) {return}
            publisher=made.user
            // The build of a publication that failed is there for the next, and goes with it.
            kept:=project.path(scratch,"release_build",allocator=a)
            service_name,key,_:=build.release_play_endpoint(server)
            again:=state
            again.play=fmt.tprintf("%s\n\n%s#%s\n",state.game_id,service_name,release_hex(key[:]))
            inputs:=build.release_sources(owner,"")
            folders,archives:[online.Release_Target]string
            packages:[online.Release_Target]Release_Package
            folders[target]=ship
            testing.expect(t,os.make_directory_all(kept)==nil)
            testing.expect_value(t,release_pack(folders,kept,&again,inputs,&archives,&packages),"")
            testing.expect(t,release_packages_write(kept,release_build_stamp(inputs,again.play,false,{target}),{target},&packages))
            for quota in ([]i64{1,service.RELEASE_ACCOUNT_QUOTA}) {
                v.config.release_account_quota=quota
                again=state
                why=release_publish_game("",owner,scratch,game,identity,building,&again,target)
                testing.expectf(t,quota==1?strings.contains(why,"No room") && strings.contains(why,building.target):why=="",
                                "quota %d: %s",quota,why)
                testing.expect_value(t,os.exists(kept),quota==1)
            }
        }
        error:=release_publish_game("",owner,scratch,game,identity,{shipped=ship},&state,target)
        if !testing.expectf(t,error=="","%s: %s",name,error) {return}
        if !testing.expect(t,os.remove(bin)==nil) {return}
        m,e:=online.release_get(&desktop,game)
        if !testing.expectf(t,e==.None && release_hex(m.release_id[:])==state.last_release_id &&
            m.publisher==publisher && m.signing_key==identity.key && int(m.artifact_count)==i+1 &&
            m.net_version==RELEASE_NET_VERSION,"%s: e=%v artifacts=%d/%d net=%d/%d",
            name,e,m.artifact_count,i+1,m.net_version,RELEASE_NET_VERSION) {return}
        for &item in m.artifacts[:m.artifact_count] {
            if item.target==target {expected[target]=item}
            testing.expect(t,item==expected[item.target])
            path:=project.path(root,"download.mrel",allocator=a)
            testing.expect_value(t,online.release_download_to_file(&desktop,&m,item.target,
                                  path,online.RELEASE_BYTES_MAX),kai.Error.None)
            testing.expect(t,os.remove(path)==nil)
        }
        if expected[build.release_target()]!={} {
            installed:=project.path(root,"installed",allocator=a)
            install,why:=build.release_install(&desktop,&m,installed)
            if !testing.expectf(t,why=="","%s",why) {return}
            file:=project.path(install.installed_dir,"mirai.play",allocator=a)
            meta,err:=os.read_entire_file(file,a)
            testing.expect(t,err==nil && strings.has_prefix(string(meta),
                fmt.tprintf("%s\n%s\n",state.game_id,state.last_release_id)))
        }
    }
    _,ids,e:=online.release_list(&desktop,game)
    testing.expect(t,e==.None && len(ids)==4)
}

@(test)
release_build_mode :: proc(t:^testing.T) {
    for optimized in ([]bool{true,false}) {
        args,n:=release_build_args("tool","game","out",optimized)
        testing.expect_value(t,args[n-1],optimized?"--release":"out")
    }
    for c in ([]struct{args:[]string,want_mode:string,ok:bool}{
        {{"publish","--visibility","public","--dev"},"dev",true},
        {{"publish","--visibility","private","--release"},"release",true},
        {{"publish","--dev","--release"},"",false},
        {{"publish","--dev","--shipped","dir"},"",false},
        {{"publish","--release","--shipped","dir"},"",false},
        {{"play","--dev"},"",false},
    }) {
        _,_,_,p,ok:=release_parse(c.args)
        testing.expectf(t,ok==c.ok && (!ok || p.mode==c.want_mode),"%v: ok=%v mode=%q",c.args,ok,p.mode)
    }
}

@(test)
release_game_target_selection :: proc(t:^testing.T) {
    for name,platform in online.RELEASE_TARGETS {
        testing.expect(t,game_targets(name)=={platform})
        testing.expect(t,game_folder("out",game_targets(name),platform)=="out")
        testing.expect(t,game_folder("out",game_targets("all"),platform)==fmt.tprintf("out/%s",name))
    }
    two:=game_targets("windows_x86_64,darwin_arm64")
    testing.expect(t,two=={.Windows_X86_64,.Darwin_Arm64})
    testing.expect_value(t,game_folder("out",two,.Windows_X86_64),"out/windows_x86_64")
    for bad in ([]string{"all,linux_x86_64","windows_x86_64,windows_x86_64","linux_x86_64,",
                          ",darwin_arm64","linux_x86_64,,windows_x86_64","windows_x86_64,invalid"}) {
        testing.expectf(t,game_targets(bad)=={},"invalid selection %s",bad)
    }
    testing.expect(t,game_targets("")=={build.release_target()})
    testing.expect(t,game_targets("all")=={.Linux_X86_64,.Windows_X86_64,.Darwin_Arm64})
    for args in ([][]string{
        {"publish","--target","all","--shipped","dir"},
        {"publish","--shipped","dir","--target","all"},
        {"publish","--target","all","--target","linux_x86_64"},
        {"publish","--target","win32"},{"publish","--target"},{"play","--target","all"},
    }) {
        _,_,_,_,ok:=release_parse(args)
        testing.expect(t,!ok)
    }
    for optimized in ([]bool{true,false}) {
        args,n:=release_build_args("tool","game","out",optimized,"all")
        testing.expect(t,args[6]=="--target" && args[7]=="all" && n==(optimized?9:8))
        args,n=release_build_args("tool","game","out",optimized,"all","custom")
        testing.expect(t,args[8]=="--store" && args[9]=="custom" && n==(optimized?11:10))
        if optimized {testing.expect_value(t,args[10],"--release")}
    }
}
