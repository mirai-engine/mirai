package editor

import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"
import "mirai:cook/build"
import "mirai:editor/api"
import "mirai:editor/history"
import vcs "mirai:kai"
import "mirai:kai/hub"
import "mirai:kai/remote"
import "mirai:online"
import "mirai:online/service"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/subprocess"
import "mirai:store"
import "mirai:ui"

Release_Test_Editor :: struct {api:Api,view:Release_View}

@(test_world,editor="Release_Test_Editor")
Release_Test_World :: struct {using world:Test_World}

@(test)
release_actions_keep_published_build_separate :: proc(t:^testing.T) {
    a:=context.temp_allocator
    root:=base.test_folder(t,"release-actions")
    owner:=project.path(root,"local",allocator=a)
    ship:=project.path(root,"shipped",allocator=a)
    world:Release_Test_Editor
    edits:history.Edits
    info,ok:=test_info(t,Release_Test_World)
    if !ok {return}
    defer test_info_destroy(&info)
    s:=Session{info=&info,editor_world=&world,edits=&edits,
               engine_root=project.engine_root_find(""),project_root=owner}
    defer delete(s.engine_root)
    s.store.root=project.path(root,"machine",allocator=a)
    opened,problem:=api_open(&s,0,true,listen=false)
    if !testing.expectf(t,opened==.None,"%v %s",opened,problem) {return}
    defer api_close(&s)
    s.has_project=true
    v:=release_view(&s)
    if !testing.expect(t,v!=nil) {return}
    defer subprocess.release(&v.process)
    testing.expect(t,api.method_find(&api_state(&s).server,"release.build")!=nil)
    testing.expect(t,api.method_find(&api_state(&s).server,"release.open_folder")!=nil)
    testing.expect_value(t,game_folder_url("/game #1/ship"),"file:///game%20%231/ship")
    v.verb,v.can_play="build",true
    release_view_update(v,{build_dir="/local"})
    testing.expect(t,v.can_play && !v.loaded)
    v.verb,v.can_play="",false
    ctx:ui.Context
    if !testing.expect(t,test_ui_init(&ctx,{})) {return}
    defer ui.context_destroy(&ctx)
    gui:=Editor_Ui{ctx=&ctx,begun=true}
    s.gui=&gui
    commands:=&api_state(&s).commands
    for i in 0..<5 {
        ui.frame_begin(&ctx,{size={640,480},pointer_absent=true})
        edits.turns+=1
        if i!=3 {release_panel(&s)}
        ui.frame_end(&ctx)
        testing.expect_value(t,commands.asked_count,i==0 || i==4?1:0)
        commands.asked_count=0
    }
    m:=project.manifest_default("Pilot")
    m.game_id=project.game_id_new()
    for dir in ([]string{owner,ship}) {
        testing.expect(t,os.make_directory_all(dir)==nil)
        path:=project.path(dir,project.PROJECT_FILE,allocator=a)
        testing.expect(t,project.manifest_write(path,&m).code==.None)
    }
    bin:=project.path(ship,"Pilot"+project.EXECUTABLE_SUFFIX,allocator=a)
    testing.expect(t,os.write_entire_file(bin,"v1",os.perm(0o755))==nil)
    sv:hub.Server
    services:=service.Service{config={release_open=true}}
    why,started:=hub.server_start(&sv,{host="127.0.0.1",port=-1,open=true,
        root=project.path(root,"server",allocator=a),extension=service.extension(&services)})
    if !testing.expectf(t,started,"%s",why) {return}
    defer hub.server_stop(&sv)
    server:=hub.server_name(&sv,fmt.tprintf("127.0.0.1:%d",sv.port))
    {
        held,e:=store.open(s.store.root)
        if !testing.expect_value(t,e,store.Error.None) {return}
        defer store.close(&held)
        m:remote.Machine
        testing.expect_value(t,remote.machine_open(&m,&held),vcs.Error.None)
        defer remote.machine_close(&m)
        testing.expect_value(t,remote.machine_login(&m,server,"pilot","Pilot","Desktop"),vcs.Error.None)
    }
    request :: proc(t:^testing.T,s:^Session,v:^Release_View,name:string,
                    params:=Api_Release_Params{}) -> Api_Release_Result {
        method:=api.method_find(&api_state(s).server,name)
        if !testing.expect(t,method!=nil) {return {}}
        p:=params
        r:Api_Release_Result
        call:=api.Call{method=method,params=&p,result=&r,allocator=context.temp_allocator,
                       can_wait=true}
        api_release(s,&call)
        if call.waits {
            _,e:=subprocess.wait(&v.process,30*time.Second)
            if !testing.expect(t,e==nil) {return {}}
            call.retry=true
            api_release(s,&call)
        }
        testing.expectf(t,!call.failed && !call.waits,"%s: %s",name,call.error.message)
        return r
    }
    status:=request(t,&s,v,"release.status")
    if !testing.expect(t,status.action=="Publish Game" && !v.can_play) {return}
    params:=Api_Release_Params{server=server,shipped=ship}
    foreign_target:=online.Release_Target.Linux_X86_64 if ODIN_OS==.Darwin else .Darwin_Arm64
    other:=project.path(root,"other",allocator=a)
    if !testing.expect(t,base.copy_directory_all(other,ship)==nil) {return}
    when ODIN_OS==.Windows {
        unix:=project.path(other,"Pilot",allocator=a)
        if !testing.expect(t,os.write_entire_file(unix,"v1")==nil) {return}
    }
    params.additional[foreign_target]=other
    inputs:=build.release_sources(owner,s.engine_root)
    testing.expect(t,build.game_receipt_write(ship,inputs,build.release_target(),true))
    testing.expect(t,build.game_receipt_write(other,inputs,foreign_target,true))
    first:=request(t,&s,v,"release.publish",params)
    if !testing.expect(t,v.can_play && !v.changed && !v.public) {return}
    game:=project.path(owner,"game",allocator=a)
    testing.expect(t,os.make_directory_all(game)==nil)
    testing.expect(t,os.write_entire_file(project.path(game,"main.odin",allocator=a),"edit")==nil)
    changed:=request(t,&s,v,"release.status")
    testing.expect(t,changed.action=="Update Game" && v.changed && v.can_play)
    testing.expect(t,os.write_entire_file(bin,"v2")==nil)
    testing.expect(t,build.game_receipt_write(ship,build.release_sources(owner,s.engine_root),
                                               build.release_target(),false))
    second:=request(t,&s,v,"release.publish",{shipped=ship,visibility="public",drop_targets=true})
    testing.expect(t,v.public && !v.optimized && second.mode=="dev" && !v.changed && second.game_id==first.game_id)
    listed:=request(t,&s,v,"release.list")
    testing.expect(t,len(listed.releases)==2 && v.count==1)
    played:=request(t,&s,v,"release.play",{release=first.release_id,no_launch=true,
        install_root=project.path(root,"installs",allocator=a)})
    testing.expect(t,played.release_id==first.release_id && base.text_get(v.current[:])==second.release_id)
    back:=request(t,&s,v,"release.rollback",{release=first.release_id})
    testing.expect(t,back.release_id==first.release_id && v.changed && v.can_play && !v.public && v.optimized)
}

@(test)
release_download_follows_checked_platforms :: proc(t:^testing.T) {
    v:=Release_View{download_bytes={50,4,3,2},published={true,false,true}}
    for c in ([]struct{excluded:[3]bool,name:string,bytes:i64,missing:bool}{
        {{false,false,false},"all",59,true},
        {{false,true,false},"linux_x86_64,darwin_arm64",56,false},
        {{true,false,true},"windows_x86_64",53,true},
        {{true,true,false},"darwin_arm64",52,false},
    }) {
        v.excluded=c.excluded
        testing.expect_value(t,release_selection(&v),c.name)
        size,missing:=release_download(&v)
        testing.expect(t,size==c.bytes && missing==c.missing)
    }
    v.download_bytes={0,-1,3,0}
    cached,_:=release_download(&v)
    testing.expect_value(t,cached,i64(0))
    v.excluded={}
    unknown,_:=release_download(&v)
    testing.expect_value(t,unknown,i64(-1))
}
