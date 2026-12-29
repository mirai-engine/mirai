package editor

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:log"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "mirai:cook/textures"
import "mirai:asset"
import "mirai:cook/build"
import img "mirai:cook/image"
import "mirai:cook/install"
import "mirai:core"
import "mirai:host"
import ka "mirai:cook/kai"
import vcs "mirai:kai"
import "mirai:kai/hub"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:online"
import "mirai:platform"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:store"
import "mirai:ui"

@(test)
projects_say_when_each_was_opened :: proc(t:^testing.T) {
    now,_:=time.datetime_to_time(2026,10,24,15,30,0)
    at :: proc(year,month,day,hour,minute:int) -> i64 {
        moment,_:=time.datetime_to_time(year,month,day,hour,minute,0)
        return time.to_unix_nanoseconds(moment)
    }
    testing.expect_value(t,projects_when(at(2026,10,24,15,30),now,nil),"Just now")
    testing.expect_value(t,projects_when(at(2026,10,24,15,18),now,nil),"12 min ago")
    testing.expect_value(t,projects_when(at(2026,10,24,14,5),now,nil),"1 hour ago")
    testing.expect_value(t,projects_when(at(2026,10,24,9,5),now,nil),"6 hours ago")
    testing.expect_value(t,projects_when(at(2026,10,23,22,0),now,nil),"Yesterday")
    testing.expect_value(t,projects_when(at(2026,3,2,8,0),now,nil),"Mar 2")
    testing.expect_value(t,projects_when(at(2025,12,31,8,0),now,nil),"Dec 31, 2025")
    testing.expect_value(t,projects_when(0,now,nil),"")
}

@(test)
launcher_transfer_messages_preserve_offline_and_conflict_warnings :: proc(t:^testing.T) {
    p:=new(Projects)
    defer free(p)
    s:=Session{projects=p}
    job:=Kai_Job{kind=.Pull_Folder,state=.Done}
    testing.expect_value(t,projects_transfer_notice(&s,&job),"")
    p.shown=true
    job.offline=true
    testing.expect(t,strings.contains(projects_transfer_notice(&s,&job),"Offline"))
    job.conflicts=1
    testing.expect(t,strings.contains(projects_transfer_notice(&s,&job),"resolve conflicts"))
    testing.expect(t,strings.contains(projects_transfer_notice(&s,&job),"Offline"))
    job.kind,job.state,job.reason=.Push_Folder,.Failed,.Stale
    testing.expect(t,strings.contains(projects_transfer_notice(&s,&job),"Pull"))
    // With no account the way on is to sign in, not to ask an owner for access.
    job.reason=.Signed_Out
    testing.expect(t,strings.contains(projects_transfer_notice(&s,&job),"Sign in") && strings.contains(kai_job_notice(&job),"Sign in"))
    job.reason=.Unauthorized
    testing.expect(t,strings.contains(projects_transfer_notice(&s,&job),"owner"))
    job.kind=.Push
    testing.expect_value(t,projects_transfer_notice(&s,&job),"")
}

@(test)
a_push_with_no_account_offers_to_sign_in :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"projects-signed-out")
    if folder=="" {return}
    root:=project.path_absolute(folder,context.temp_allocator)
    proj:=project.path(root,"game",allocator=context.temp_allocator)
    testing.expect(t,os.make_directory_all(proj)==nil)
    m:=project.manifest_default("Game")
    testing.expect_value(t,project.manifest_write(project.path(proj,project.PROJECT_FILE,allocator=context.temp_allocator),&m).code,project.Error_Code.None)
    opened,se:=store.open(project.path(root,"store",allocator=context.temp_allocator))
    if !testing.expect_value(t,se,store.Error.None) {return}
    defer store.close(&opened)
    kp:ka.Project
    if !testing.expect_value(t,ka.project_create(&kp,proj,&opened),vcs.Error.None) {return}
    ka.project_close(&kp)
    sv:hub.Server
    if !kai_server_open(t,&sv,"projects-signed-out-hub") {return}
    defer hub.server_stop(&sv)
    p:=new(Projects);defer free(p)
    p.shown=true
    k:Kai
    s:=Session{projects=p,store=opened,kai=&k}
    defer projects_cancel(&s)
    defer kai_team_close(&s)
    kai_team_open(&s)
    if !testing.expect(t,s.kai.team!=nil) {return}
    s.kai.team.machine.server=strings.clone(kai_server_text(&sv),s.kai.team.machine.allocator)
    kai_launcher_push(&s,proj)
    j:=&s.kai.team.job
    for from:=time.tick_now();sync.atomic_load(&j.state)==.Running && time.tick_since(from)<20*time.Second; {time.sleep(time.Millisecond)}
    kai_job_poll(&s)
    testing.expectf(t,j.state==.Failed && j.reason==.Signed_Out,"%v %v %s",j.state,j.reason,string(j.why[:j.why_length]))
    testing.expect(t,strings.contains(string(s.toast[:s.toast_length]),"Sign in"),string(s.toast[:s.toast_length]))
    kai_sign_in(&s)
    testing.expect(t,p.view==.Account && s.kai.team.machine.user_id=={})
}

@(test)
a_new_project_offers_choices_and_tracks_dependencies_as_the_selection_changes :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"projects")
    if folder=="" {return}
    root:=project.path_absolute(folder,context.temp_allocator)
    engine:=project.path(root,"engine",allocator=context.temp_allocator)
    template:=project.path(root,"template",allocator=context.temp_allocator)
    plugin :: proc(t:^testing.T,folder,name:string,dependencies:[]string,automatic:=false) {
        m:project.Plugin_Manifest
        base.text_set(m.name[:],name)
        base.text_set(m.version[:],"1.0.0")
        m.automatic=automatic
        for dependency,i in dependencies {base.text_set(m.dependencies[i][:],dependency)}
        at:=project.path(folder,"plugins",name,allocator=context.temp_allocator)
        testing.expect(t,os.make_directory_all(at)==nil)
        testing.expect_value(t,project.plugin_write(project.path(at,project.PLUGIN_FILE,allocator=context.temp_allocator),&m).code,project.Error_Code.None)
    }
    plugin(t,engine,"physics",{})
    plugin(t,engine,"destruct",{"physics"})
    plugin(t,engine,"vfx",{})
    plugin(t,engine,"destruct_vfx",{"destruct","vfx"},true)
    plugin(t,template,"sample",{})
    m:=project.manifest_default("Game")
    base.text_set(m.plugins[0][:],"sample")
    base.text_set(m.plugins[1][:],"destruct")
    testing.expect_value(t,project.manifest_write(project.path(template,project.PROJECT_FILE,allocator=context.temp_allocator),&m).code,project.Error_Code.None)
    p:=new(Projects)
    defer free(p)
    defer core.value_free(&p.plugins,type_info_of([dynamic]Projects_Plugin))
    testing.expect_value(t,projects_plugins_read(p,template,engine),"")
    Row :: struct {name:string,on:bool,needed_by:string}
    rows:=make([dynamic]Row,context.temp_allocator)
    for i in 0..<len(p.plugins) {
        visible,by:=projects_plugin_row(p,i)
        if !visible {continue}
        append(&rows,Row{base.text_get(p.plugins[i].name[:]),p.plugins[i].on,by<0?"":base.text_get(p.plugins[by].name[:])})
    }
    testing.expect(t,slice.equal(rows[:],[]Row{{"sample",true,""},{"destruct",true,""},{"vfx",false,""}}),fmt.tprint(rows))
    destruct,physics:=1,2
    p.plugins[destruct].on=false
    visible,needed:=projects_plugin_row(p,physics)
    testing.expect(t,visible && needed<0)
    p.plugins[physics].on=true
    p.plugins[destruct].on=true
    visible,needed=projects_plugin_row(p,physics)
    testing.expect(t,visible && needed==destruct)
    p.plugins[physics].on=false
    // What the template names and is still on keeps its order; the rest turned on follows.
    sample,vfx:=0,3
    p.plugins[sample].on,p.plugins[vfx].on=false,true
    named,problem:=projects_plugins_named(p,m.plugins[:])
    testing.expect_value(t,problem,"")
    testing.expect_value(t,base.text_get(named[0][:]),"destruct")
    testing.expect_value(t,base.text_get(named[1][:]),"vfx")
    testing.expect_value(t,base.text_len(named[2][:]),0)
    m.plugins=named
    testing.expect_value(t,project.manifest_write(project.path(template,project.PROJECT_FILE,allocator=context.temp_allocator),&m).code,project.Error_Code.None)
    s:=Session{project_root=template,engine_root=engine,has_project=true}
    settings_plugins_load(&s)
    defer delete(s.settings_plugins)
    for &row in s.settings_plugins {
        name:=base.text_get(row.name[:])
        shown:=name!="physics" && name!="destruct_vfx"
        testing.expect_value(t,settings_plugin_visible(&row),shown)
        testing.expect(t,row.choice.needed_by=={} || name=="physics")
        if name=="physics" {
            row.from_git=true
            testing.expect(t,settings_plugin_visible(&row) && row.choice.hidden)
            row.companion=true
            testing.expect(t,!settings_plugin_visible(&row))
        }
    }

    // Discovery has no limit on choices. Only explicit selections fill the manifest.
    for i in 0..<project.MAX_PLUGINS {plugin(t,template,fmt.tprintf("extra%d",i),{})}
    testing.expect_value(t,projects_plugins_read(p,template,engine),"")
    settings_plugins_load(&s)
    testing.expect_value(t,len(p.plugins),project.MAX_PLUGINS+4)
    testing.expect_value(t,len(s.settings_plugins),project.MAX_PLUGINS+5)
    last:=projects_plugin_find(p,named[1])
    if !testing.expect(t,last>=project.MAX_PLUGINS) {return}
    testing.expect(t,p.plugins[last].on)
    found:=false
    for &row in s.settings_plugins {
        if row.name==named[1] {found=row.choice.named && settings_plugin_visible(&row)}
    }
    testing.expect(t,found)
    for &row in p.plugins {row.on=true}
    _,excess:=projects_plugins_named(p,m.plugins[:])
    testing.expect(t,excess!="")
}

@(test)
an_active_runtime_plugin_gives_the_browser_its_asset_kind :: proc(t:^testing.T) {
    engine,found:=os.lookup_env("MIRAI_ROOT",context.temp_allocator)
    if !testing.expect(t,found) {return}
    root:=base.test_folder(t,"runtime-kind")
    if root=="" {return}
    path:=project.path(root,project.PROJECT_FILE,allocator=context.temp_allocator)
    m:=project.manifest_default("Game")
    base.text_set(m.plugins[0][:],"destruct")
    if !testing.expect(t,project.manifest_write(path,&m).code==.None) {return}
    s:=Session{engine_root=engine,project_root=root,has_project=true}
    kind:=asset_plugin_kind_of_extension(&s,".fracture")
    if !testing.expect(t,kind!=nil) {return}
    testing.expect(t,kind.label=="Fracture" && kind.icon==.Collider)
    m.plugins={}
    if !testing.expect(t,project.manifest_write(path,&m).code==.None) {return}
    s.library_generation+=1
    testing.expect(t,asset_plugin_kind_of_extension(&s,".fracture")==nil)
}

@(test)
add_plugin_takes_a_git_address_and_searches_the_catalog_with_anything_else :: proc(t:^testing.T) {
    for text in ([]string{"https://github.com/user/plugin.git","git@github.com:user/plugin.git","ssh://host/plugin","../plugins/terrain.git"}) {testing.expect(t,projects_git_link(text),text)}
    for text in ([]string{"","terrain","unreal import","https://github.com/user/my plugin"}) {testing.expect(t,!projects_git_link(text),text)}
}

@(test)
projects_read_the_branch_of_the_repository_they_are_in :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"projects")
    if folder=="" {return}
    root:=project.path_absolute(folder,context.temp_allocator)
    inner:=project.path(root,"games/racer",allocator=context.temp_allocator)
    testing.expect(t,os.make_directory_all(inner)==nil)
    repository,_:=projects_branch(inner)
    testing.expect(t,!repository)
    testing.expect(t,os.make_directory_all(project.path(root,".git",allocator=context.temp_allocator))==nil)
    testing.expect(t,os.write_entire_file(project.path(root,".git/HEAD",allocator=context.temp_allocator),"ref: refs/heads/main\n")==nil)
    branch:[64]u8
    repository,branch=projects_branch(inner)
    testing.expect(t,repository)
    testing.expect_value(t,base.text_get(branch[:]),"main")
}

@(test)
projects_show_their_thumbnail_or_the_view_of_their_start_scene :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"projects")
    if folder=="" {return}
    root:=project.path_absolute(folder,context.temp_allocator)
    file:textures.Thumbnail_File
    image:[dynamic]u8
    defer {textures.thumbnail_file_destroy(&file);delete(image)}
    m:=project.manifest_default("racer")
    testing.expect(t,!textures.project_thumbnail(root,&m,textures.THUMBNAIL_SIZE,&file,&image))
    // Desktop/window icon is shown when no thumbnail or captured start scene exists.
    icon_pic:=img.Image{pixels=make([]u8,2*2*4,context.temp_allocator),width=2,height=2}
    for i in 0..<4 {copy(icon_pic.pixels[i*4:][:4],([]u8{20,40,200,255}))}
    testing.expect_value(t,img.image_write(project.path(root,"icon.png",allocator=context.temp_allocator),icon_pic),img.Error.None)
    base.text_set(m.icon[:],"icon.png")
    if testing.expect(t,textures.project_thumbnail(root,&m,textures.THUMBNAIL_SIZE,&file,&image)) {
        testing.expect_value(t,[4]u8{image[0],image[1],image[2],image[3]},[4]u8{20,40,200,255})
    }
    // The view an editor of the project kept of its start scene takes precedence over the icon,
    // even when only the large captured size is on disk.
    id:=base.Asset_Id{0x7261636572,1}
    base.text_set(m.start_scene[:],"levels/main.scene")
    testing.expect(t,os.make_directory_all(project.path(root,ASSETS_FOLDER,"levels",allocator=context.temp_allocator))==nil)
    w:serial.Writer
    serial.writer_init(&w,allocator=context.temp_allocator)
    scratch:=make([dynamic]u8,context.temp_allocator)
    testing.expect_value(t,asset.blob_build(&w,asset.KIND_SCENE,0,id,{},{},nil,&scratch),asset.Error.None)
    testing.expect(t,os.write_entire_file(project.path(root,ASSETS_FOLDER,"levels/main.scene",allocator=context.temp_allocator),serial.writer_bytes(&w))==nil)
    // Scene has no captured view yet -> still falls back to desktop icon.
    if testing.expect(t,textures.project_thumbnail(root,&m,textures.THUMBNAIL_SIZE,&file,&image)) {
        testing.expect_value(t,[4]u8{image[0],image[1],image[2],image[3]},[4]u8{20,40,200,255})
    }
    large_view:=make([]u8,textures.THUMBNAIL_LARGE*textures.THUMBNAIL_LARGE*4,context.temp_allocator)
    for i in 0..<textures.THUMBNAIL_LARGE*textures.THUMBNAIL_LARGE {large_view[i*4+1],large_view[i*4+3]=180,255}
    testing.expect(t,textures.thumbnail_save(textures.thumbnail_folder_of(root),id,textures.THUMBNAIL_LARGE,textures.THUMBNAIL_CAPTURED,large_view,&file))
    // A thumbnail the manifest names and the project does not have leaves the view.
    base.text_set(m.thumbnail[:],"art/cover.png")
    if testing.expect(t,textures.project_thumbnail(root,&m,textures.THUMBNAIL_SIZE,&file,&image)) {
        testing.expect_value(t,[4]u8{image[0],image[1],image[2],image[3]},[4]u8{0,180,0,255})
    }
    // The PNG goes first: its middle square, with its alpha premultiplied.
    picture:=img.Image{pixels=make([]u8,4*2*4,context.temp_allocator),width=4,height=2}
    for x in 0..<4 {
        for y in 0..<2 {
            pixel:=[4]u8{200,100,0,128} if x==1 || x==2 else {0,255,0,255}
            copy(picture.pixels[(y*4+x)*4:][:4],pixel[:])
        }
    }
    testing.expect(t,os.make_directory_all(project.path(root,"art",allocator=context.temp_allocator))==nil)
    testing.expect_value(t,img.image_write(project.path(root,"art/cover.png",allocator=context.temp_allocator),picture),img.Error.None)
    if testing.expect(t,textures.project_thumbnail(root,&m,textures.THUMBNAIL_SIZE,&file,&image)) {
        testing.expect_value(t,len(image),textures.THUMBNAIL_SIZE*textures.THUMBNAIL_SIZE*4)
        for at in ([2]int{0,textures.THUMBNAIL_SIZE*textures.THUMBNAIL_SIZE-1}) {
            testing.expect_value(t,[4]u8{image[at*4],image[at*4+1],image[at*4+2],image[at*4+3]},[4]u8{100,50,0,128})
        }
    }
}

@(test)
projects_open_runs_off_the_frame_and_reports_stages_and_cancel :: proc(t:^testing.T) {
    // Stage labels match each phase of the background opening.
    run:Build_Run
    p:=Projects{run=&run}
    Case :: struct {stage:Build_Stage,label:string}
    for c in ([]Case{{.Preparing,"Preparing project"},{.Building,"Preparing editor"},
                     {.Shaders,"Preparing graphics"}}) {
        intrinsics.atomic_store(&run.stage,c.stage)
        testing.expect_value(t,projects_doing(&p),c.label)
    }
    p.cancelling=true
    testing.expect_value(t,projects_doing(&p),"Cancelling")
    p.cancelling=false
    stub:install.Job
    p.install=&stub
    testing.expect_value(t,projects_doing(&p),"Installing plugins")
    p.row_count=1
    base.text_set(p.rows[0].name[:],"Ocean")
    base.text_set(p.rows[0].path[:],"/workspace/diver")
    p.opening=p.rows[0].path
    testing.expect_value(t,projects_title(&p,"/workspace/diver"),"Ocean")
    p.search_length=copy(p.search[:],"ocean")
    testing.expect_value(t,projects_opening_row(&p),0)
    p.search_length=copy(p.search[:],"mountain")
    testing.expect_value(t,projects_opening_row(&p),-1)
    p={}

    // Opening a project with a broken manifest runs on the build thread and reports its error on poll.
    folder:=base.test_folder(t,"projects-open")
    if folder=="" {return}
    root:=project.path_absolute(folder,context.temp_allocator)
    engine:=project.path(root,"engine",allocator=context.temp_allocator)
    bad:=project.path(root,"bad",allocator=context.temp_allocator)
    if !testing.expect(t,os.make_directory_all(engine)==nil && os.make_directory_all(bad)==nil) {return}
    if !testing.expect(t,os.write_entire_file(project.path(bad,project.PROJECT_FILE,allocator=context.temp_allocator),"{invalid")==nil) {return}
    s:=Session{projects=&p,engine_root=engine}
    defer projects_cancel(&s)
    testing.expect_value(t,projects_open(&s,bad),"")
    testing.expect(t,projects_opening(&p) && p.run!=nil,"opening starts immediately on a background thread")
    started:=time.tick_now()
    for projects_opening(&p) && time.tick_since(started)<10*time.Second {
        projects_poll(&s)
        time.sleep(time.Millisecond)
    }
    testing.expect(t,!projects_opening(&p))
    testing.expect(t,!p.next)
    testing.expectf(t,strings.contains(string(p.error[:p.error_length]),"is not a project"),"manifest error reported: %q",string(p.error[:p.error_length]))

    // Cancelling an opening request does not start the project.
    p.error_length=0
    testing.expect_value(t,projects_open(&s,bad),"")
    projects_cancel_request(&s)
    started=time.tick_now()
    for projects_opening(&p) && time.tick_since(started)<10*time.Second {
        projects_poll(&s)
        time.sleep(time.Millisecond)
    }
    testing.expect(t,!projects_opening(&p) && !p.cancelling && !p.next)
}

// A project whose shaders could not be built does not open: the Launcher says why and starts
// nothing, as for a build that failed.
@(test)
projects_open_says_why_its_shaders_failed :: proc(t:^testing.T) {
    a:=runtime.heap_allocator()
    r:=new(Build_Run,a)
    r.opened,r.done=true,true
    r.job=new(build.Job,a)
    r.job.allocator,r.job.result.status=a,.Built
    r.shaders=new(build.Shaders_Job,a)
    r.shaders.allocator=a
    r.shaders.result={status=.Failed,message="slangc is missing: mirai setup slang installs it"}
    p:=Projects{run=r,launcher=true}
    s:=Session{projects=&p}
    context.logger=log.nil_logger() // the log says it as an error, which is the case here
    projects_poll(&s)
    error:=string(p.error[:p.error_length])
    testing.expect(t,p.run==nil && !p.next && !s.quit,"the editor does not start")
    testing.expectf(t,strings.contains(error,"shaders") && strings.contains(error,"slangc is missing"),"the error says why: %q",error)
}

@(test)
all_projects_discovers_siblings_and_skips_temporary_copies :: proc(t:^testing.T) {
    testing.expect(t,projects_is_temporary("C:/Users/a/proj/.mirai/tmp/copy"))
    testing.expect(t,!projects_is_temporary("C:/Users/a/proj"))

    folder:=base.test_folder(t,"projects-all")
    if folder=="" {return}
    root:=project.path_absolute(folder,context.temp_allocator)
    engine:=project.path(root,"mirai",allocator=context.temp_allocator)
    siblings:=project.path(root,"mirai-projects",allocator=context.temp_allocator)
    make_proj :: proc(t:^testing.T,dir,name:string) {
        testing.expect(t,os.make_directory_all(dir)==nil)
        m:=project.manifest_default(name)
        testing.expect_value(t,project.manifest_write(project.path(dir,project.PROJECT_FILE,allocator=context.temp_allocator),&m).code,project.Error_Code.None)
    }
    make_proj(t,project.path(engine,"demo",allocator=context.temp_allocator),"Demo")
    p_alpha:=project.path(siblings,"alpha",allocator=context.temp_allocator)
    p_zeta:=project.path(siblings,"zeta",allocator=context.temp_allocator)
    p_beta:=project.path(siblings,"beta",allocator=context.temp_allocator)
    make_proj(t,p_alpha,"Alpha")
    make_proj(t,p_zeta,"Zeta")
    make_proj(t,p_beta,"Beta")
    testing.expect(t,os.make_directory_all(project.path(siblings,"not-a-project",allocator=context.temp_allocator))==nil)

    p:=new(Projects)
    defer free(p)
    project.recent_add(&p.recent,project.path(siblings,"gone",allocator=context.temp_allocator),50)
    project.recent_add(&p.recent,p_zeta,100)
    s:=Session{projects=p,engine_root=engine}
    defer projects_cancel(&s)

    // Recent view shows only what is in recent; its count beside the tabs is that of All projects,
    // without the recent projects that are gone.
    p.view=.Recent
    projects_rows_read(&s)
    testing.expect_value(t,p.row_count,2)
    testing.expect_value(t,base.text_get(p.rows[0].name[:]),"Zeta")
    testing.expect_value(t,p.all_count,4)

    // All projects keeps recent first, then adds siblings & engine demo alphabetically without duplicates.
    p.view=.All
    projects_rows_read(&s)
    testing.expect_value(t,p.row_count,4)
    testing.expect_value(t,p.all_count,4)
    testing.expect_value(t,base.text_get(p.rows[0].name[:]),"Zeta")
    testing.expect_value(t,base.text_get(p.rows[1].name[:]),"Alpha")

    // Team and New project keep the list they go back to; the rows are read
    // again only when the list changes.
    for _ in 0..<2 {
        projects_view_set(&s,.Explore)
        testing.expect(t,!explore_take_request(p,true))
        testing.expect(t,explore_take_request(p,false))
        projects_view_set(&s,.Explore)
        for _ in 0..<60 {testing.expect(t,!explore_take_request(p,false))}
        p.explore_pending=true
        testing.expect(t,explore_take_request(p,false))
        testing.expect(t,!explore_take_request(p,false))
        projects_view_set(&s,.Team)
    }
    testing.expect(t,p.view==.Team && projects_list(p)==.All && p.row_count==4,"Team keeps the All list")
    projects_view_set(&s,p.back)
    testing.expect_value(t,p.view,Projects_View.All)
    projects_view_set(&s,.New_Project)
    testing.expect(t,p.view==.New_Project && projects_list(p)==.All && p.row_count==4,"New project keeps the All list")
    projects_view_set(&s,.Recent)
    testing.expect(t,p.view==.Recent && p.row_count==2,"Recent reads its rows again")
    projects_view_set(&s,.All)
    // A failed opening's error, project and plugin go as one.
    p.error_length=copy(p.error[:],"the build failed")
    base.text_set(p.failed_opening[:],p_zeta)
    base.text_set(p.error_plugin[:],"unreal")
    projects_error_clear(p)
    testing.expect(t,p.error_length==0 && base.text_get(p.failed_opening[:])=="" && base.text_get(p.error_plugin[:])=="","the error clears whole")
    testing.expect_value(t,base.text_get(p.rows[2].name[:]),"Beta")
    testing.expect_value(t,base.text_get(p.rows[3].name[:]),"Demo")
    testing.expect_value(t,base.text_get(p.rows[1].detail[:]),"")
    make_proj(t,p_beta,"Alpha")
    projects_rows_read(&s)
    for &row in p.rows[1:3] {
        path:=base.text_get(row.path[:])
        detail:=base.text_get(row.detail[:])
        testing.expectf(t,detail!="" && !strings.contains_any(detail,"/\\") &&
            strings.has_suffix(path,detail),"namesake %s has a short location %q",path,detail)
    }
    testing.expect(t,p.rows[1].detail!=p.rows[2].detail)
}

// The New Project dialog has Version control (Kai) checked: the project is a
// Kai workspace of its own whose first commit holds its files. Unchecked, the
// project has no version control and the store is not touched.
@(test)
a_new_project_is_a_kai_workspace_unless_unchecked :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"projects-kai")
    if folder=="" {return}
    root:=project.path_absolute(folder,context.temp_allocator)
    engine:=project.path(root,"engine",allocator=context.temp_allocator)
    template:=project.path(engine,"templates","empty",allocator=context.temp_allocator)
    testing.expect(t,os.make_directory_all(template)==nil)
    m:=project.manifest_default("Template")
    testing.expect_value(t,project.manifest_write(project.path(template,project.PROJECT_FILE,allocator=context.temp_allocator),&m).code,project.Error_Code.None)
    plugin_folder_write(engine,"compatible","")
    plugin_folder_write(engine,"needs_new_engine","",min_engine="999.0")
    opened,error:=store.open(project.path(root,"store",allocator=context.temp_allocator))
    if !testing.expect_value(t,error,store.Error.None) {return}
    defer store.close(&opened)
    p:=new(Projects);defer free(p)
    s:=Session{projects=p,engine_root=engine,store=opened}
    defer core.value_free(&p.plugins,type_info_of([dynamic]Projects_Plugin))
    projects_show(&s)
    Case :: struct {name:string,kai:bool}
    previous:project.Game_Id
    for c in ([]Case{{"checked",true},{"unchecked",false}}) {
        projects_new_start(&s)
        testing.expect(t,p.kai,"Version control (Kai) starts checked")
        p.kai=c.kai
        p.name_length=copy(p.name[:],c.name)
        p.location_length=copy(p.location[:],root)
        if !testing.expect_value(t,len(p.plugins),2) {return}
        p.plugins[1].on=true
        _,refusal:=projects_make(&s)
        testing.expect(t,strings.contains(refusal,"needs_new_engine") && !os.exists(project.path(root,c.name,allocator=context.temp_allocator)))
        p.plugins[1].on=false
        p.plugins[0].on=true
        made,message:=projects_make(&s)
        if !testing.expectf(t,message=="","%s: %s",c.name,message) {continue}
        file:=project.path(made,project.PROJECT_FILE,allocator=context.temp_allocator)
        manifest,e:=project.manifest_read(file)
        testing.expect(t,e.code==.None && manifest.game_id!={} && manifest.game_id!=previous)
        previous=manifest.game_id
        testing.expect_value(t,manifest.plugins[0],p.plugins[0].name)
        testing.expectf(t,ka.project_exists(made)==c.kai,"%s: a Kai workspace is %v",c.name,c.kai)
    }
    // A project inside a Kai workspace is no workspace of its own; without version control it is made.
    within:=project.path(root,"checked",allocator=context.temp_allocator)
    for kai in ([?]bool{true,false}) {
        projects_new_start(&s)
        p.kai=kai
        p.name_length=copy(p.name[:],"inside")
        p.location_length=copy(p.location[:],within)
        made,message:=projects_make(&s)
        testing.expectf(t,(message=="")==!kai && (!kai || strings.contains(message,"inside the Kai workspace at")),"with Kai %v: %s",kai,message)
        testing.expectf(t,os.exists(project.path(within,"inside",allocator=context.temp_allocator))==!kai,"with Kai %v: %s",kai,made)
    }
}

// The launcher's tabs and actions sit below the bar that drags the window on
// every platform: the window takes a press there before any control sees it.
@(test)
the_launcher_excludes_its_controls_from_the_window_drag_region :: proc(t:^testing.T) {
    f:=prefab_open(t,"projects-bar");if f==nil {return}
    s:=&f.s
    ctx:ui.Context
    if !testing.expect(t,test_ui_init(&ctx,{})) {return}
    defer ui.context_destroy(&ctx)
    f.gui.ctx,f.gui.begun=&ctx,true
    p:=new(Projects);defer free(p)
    defer core.value_free(&p.plugins,type_info_of([dynamic]Projects_Plugin))
    s.projects=p
    defer s.projects=nil
    s.headless=false
    size:=[2]f32{f32(PROJECTS_WINDOW.x),f32(PROJECTS_WINDOW.y)}
    draw :: proc(t:^testing.T,s:^Session,input:ui.Input) {
        ctx:=s.gui.ctx
        ui.frame_begin(ctx,input)
        if ui.box(ctx,{width=ui.fixed(input.size.x),height=ui.fixed(input.size.y)}) {
            projects_body(s,false)
        }
        frame:=ui.frame_end(ctx)
        testing.expect(t,!frame.overflow && ctx.stats.layout_errors==0)
    }
    bar:=ui.metric(&ctx,"bar_height")
    p.row_count=6
    base.text_set(p.rows[0].name[:],"Hadal")
    base.text_set(p.rows[0].path[:],"Hadal")
    base.text_set(p.rows[0].kai[:],"Test")
    base.text_set(p.rows[0].team_name[:],"Studio")
    p.rows[0].sync=.Behind
    p.rows[1]=p.rows[0]
    base.text_set(p.rows[1].path[:],"Other")
    p.rows[1].sync,p.rows[1].can_push=.Ahead,true
    for viewport in ([2][2]f32{{560,460},size}) {
        for _ in 0..<2 {draw(t,s,{size=viewport,pointer_absent=true})}
        regions:[NAMED_CAPACITY+1]platform.Window_Region
        count:=shell_regions(s,regions[:])
        for name in ([]string{"projects_tab_recent","projects_tab_all","projects_team",
            "projects_explore","projects_refresh","projects_search","projects_home",
            "projects_new","projects_folder","projects_account","projects_friends",
            "projects_settings"}) {
            rect,found:=ui.widget_rect(&ctx,ui.id(&ctx,name))
            safe:=rect.y>=bar
            for region in regions[:count] {
                if region.kind==.Client && region.rect.y<=rect.y && region.rect.x<=rect.x &&
                   region.rect.x+region.rect.w>=rect.x+rect.w {safe=true}
            }
            testing.expectf(t,found && safe && rect.w>0 && rect.x+rect.w<=viewport.x &&
                rect.y+rect.h<=viewport.y,"%s at %v outside usable area of %v",name,rect,viewport)
        }
        first,one:=ui.widget_rect(&ctx,ui.id(&ctx,"project_row",0))
        second,two:=ui.widget_rect(&ctx,ui.id(&ctx,"project_row",1))
        testing.expectf(t,one && two && second.x>=first.x+first.w && second.y==first.y,
            "project cards must share a row: %v, %v",first,second)
        if viewport==size {
            third,_:=ui.widget_rect(&ctx,ui.id(&ctx,"project_row",2))
            sixth,_:=ui.widget_rect(&ctx,ui.id(&ctx,"project_row",5))
            testing.expectf(t,first.x==180 && first.w>=214 && first.w<=215 &&
                second.x==first.x+first.w+16 && third.y==first.y && third.x+third.w==856 &&
                sixth.y>=third.y+third.h+15 && sixth.y+sixth.h<=size.y-16,
                "six covers fit the launcher in two rows: %v %v %v %v",first,second,third,sixth)
        }
        search:=ui.id(&ctx,"projects_search")
        before,_:=ui.widget_rect(&ctx,search)
        testing.expect(t,before.w==(viewport.x==560?32:207))
        pull,found:=ui.widget_rect(&ctx,ui.id(&ctx,"project_pull",0))
        push,can_push:=ui.widget_rect(&ctx,ui.id(&ctx,"project_push",1))
        testing.expectf(t,found && can_push && pull.h==22 && push.h==22 && pull.w>=48 && push.w>=48,
                        "team actions at %v take %v and %v",viewport,pull,push)
        for letters in ([]string{"ha","dal"}) {
            input:=ui.Input{size=viewport,pointer_absent=true}
            input.text_count=copy(input.text[:],letters)
            draw(t,s,input)
        }
        testing.expect_value(t,string(p.search[:p.search_length]),"hadal")
        after,_:=ui.widget_rect(&ctx,search)
        tabs,_:=ui.widget_rect(&ctx,ui.id(&ctx,"projects_tab_all"))
        refresh,_:=ui.widget_rect(&ctx,ui.id(&ctx,"projects_refresh"))
        testing.expectf(t,after.w<=207 && after.x>tabs.x+tabs.w &&
            refresh.x+refresh.w<=viewport.x,"search %v between %v and %v",after,tabs,refresh)
        draw(t,s,{size=viewport,pointer_absent=true,keys_pressed={.Escape}})
        testing.expect(t,p.search_length==0 && ctx.edit.id==0)
    }
    s.plugins_git.catalog_asked=true
    defer plugins_git_free(s)
    p.template_count=2
    base.text_set(p.templates[0][:],"empty")
    base.text_set(p.templates[1][:],"game")
    projects_new_start(s)
    draw(t,s,{size=size,pointer_absent=true})
    for field in ([]string{"new_project_name","new_project_location"}) {
        rect,found:=ui.widget_rect(&ctx,ui.id(&ctx,field))
        testing.expectf(t,found && rect.w<=288 && rect.w>100,"%s at %v",field,rect)
    }
    for i in 0..<2 {
        rect,found:=ui.widget_rect(&ctx,ui.id(&ctx,"project_template",i))
        testing.expect(t,found && rect.h<=36 && rect.w<140 && rect.y>bar)
    }
    _,add:=ui.widget_rect(&ctx,ui.id(&ctx,"new_project_add_plugin"))
    choose,ok:=ui.widget_rect(&ctx,ui.id(&ctx,"new_project_plugins_open"))
    if !testing.expect(t,ok && !add,"plugin options start out of the way") {return}
    draw(t,s,{size=size,pointer=ui.rect_center(choose),down={.Left},pressed={.Left}})
    draw(t,s,{size=size,pointer=ui.rect_center(choose),released={.Left}})
    draw(t,s,{size=size,pointer_absent=true})
    _,add=ui.widget_rect(&ctx,ui.id(&ctx,"new_project_add_plugin"))
    _,done:=ui.widget_rect(&ctx,ui.id(&ctx,"new_project_plugins_done"))
    testing.expect(t,add && done,"custom plugins can be added before creating a project")
}

// Linked Kai workspaces show Push when ahead of shared main, transition to
// Synced when pushed directly from the Launcher, and pick up later changes
// on explicit Refresh.
@(test)
projects_list_refreshes_and_pushes_linked_workspaces :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"projects-push")
    if folder=="" {return}
    sv:hub.Server
    if !kai_server_open(t,&sv,"projects-push-server") {return}
    defer hub.server_stop(&sv)
    root:=project.path_absolute(folder,context.temp_allocator)
    proj:=project.path(root,"game",allocator=context.temp_allocator)
    testing.expect(t,os.make_directory_all(proj)==nil)
    m:=project.manifest_default("Game")
    testing.expect_value(t,project.manifest_write(project.path(proj,project.PROJECT_FILE,allocator=context.temp_allocator),&m).code,project.Error_Code.None)

    opened,se:=store.open(project.path(root,"store",allocator=context.temp_allocator))
    if !testing.expect_value(t,se,store.Error.None) {return}
    defer store.close(&opened)

    p:=new(Projects);defer free(p)
    p.shown=true
    project.recent_add(&p.recent,proj,100)
    k:Kai
    s:=Session{projects=p,store=opened,kai=&k}
    defer projects_cancel(&s)
    defer kai_team_close(&s)
    kai_team_open(&s)
    if !testing.expect(t,s.kai.team!=nil && s.kai.team.status!=.Closed) {return}
    machine:=&s.kai.team.machine
    testing.expect_value(t,remote.machine_profile_set(machine,"ana","mac"),vcs.Error.None)
    if !testing.expect_value(t,test_account(machine,kai_server_text(&sv),"ana","Ana","desk",sv.operator),vcs.Error.None) {return}
    team,oe:=remote.machine_team_create(machine,"studio","studio")
    if !testing.expectf(t,oe==.None,"the team is made: %s",machine.why) {return}

    kp:ka.Project
    if !testing.expect_value(t,ka.project_create(&kp,proj,&s.store),vcs.Error.None) {return}
    projects_rows_read(&s)
    testing.expect(t,p.rows[0].sync==.Unlinked && base.text_get(p.rows[0].team_name[:])=="Local Kai")
    _,je:=ka.project_join(&kp,machine,authority.team_owner(team),.Private)
    ka.project_close(&kp)
    if !testing.expect_value(t,je,vcs.Error.None) {return}

    projects_rows_read(&s)
    if !testing.expect_value(t,p.row_count,1) {return}
    testing.expect(t,p.rows[0].sync==.Unpushed && p.rows[0].can_push,"linked unpushed workspace offers Push")
    testing.expectf(t,p.rows[0].bytes>0 && base.text_get(p.rows[0].size[:])!="","local Kai project reports its size: %d (%q)",p.rows[0].bytes,base.text_get(p.rows[0].size[:]))

    kai_launcher_push(&s,proj)
    job:=kai_job_wait(&s)
    testing.expectf(t,job.state=="done" && p.rows[0].sync==.Synced,"after direct push the workspace shows Synced: %v",job^)

    // Edit and snapshot the workspace externally; explicit Refresh picks up Push again.
    testing.expect(t,os.write_entire_file(project.path(proj,"notes.txt",allocator=context.temp_allocator),transmute([]u8)string("updated\n"))==nil)
    if !testing.expect_value(t,ka.project_open(&kp,proj,&s.store),vcs.Error.None) {return}
    _,snap_err:=ka.snapshot(&kp.workspace)
    ka.project_close(&kp)
    testing.expect_value(t,snap_err,vcs.Error.None)

    kai_team_refresh(&s)
    testing.expect(t,p.rows[0].sync==.Ahead && p.rows[0].can_push,"Refresh reflects new unpushed changes")

    // A non-Kai local project is scanned off-thread so projects_rows_read never blocks the UI thread.
    plain:=project.path(root,"plain",allocator=context.temp_allocator)
    testing.expect(t,os.make_directory_all(project.path(plain,".mirai",allocator=context.temp_allocator))==nil)
    pm:=project.manifest_default("Plain")
    testing.expect_value(t,project.manifest_write(project.path(plain,project.PROJECT_FILE,allocator=context.temp_allocator),&pm).code,project.Error_Code.None)
    testing.expect(t,os.write_entire_file(project.path(plain,"data.bin",allocator=context.temp_allocator),make([]u8,2048,context.temp_allocator))==nil)
    testing.expect(t,os.write_entire_file(project.path(plain,".mirai","cache.bin",allocator=context.temp_allocator),make([]u8,65536,context.temp_allocator))==nil)
    project.recent_add(&p.recent,plain,90)
    projects_rows_read(&s)
    deadline:=time.tick_now()
    for p.size_task!=nil && time.tick_since(deadline)<5*time.Second {
        projects_poll(&s)
        time.sleep(5*time.Millisecond)
    }
    plain_idx:=-1
    for i in 0..<p.row_count {
        if project.path_same(base.text_get(p.rows[i].path[:]),plain) {plain_idx=i;break}
    }
    testing.expectf(t,plain_idx>=0 && p.rows[plain_idx].has_size && p.rows[plain_idx].bytes>=2048 && p.rows[plain_idx].bytes<65536,"off-thread scan computes non-Kai project size skipping .mirai: idx=%d bytes=%d",plain_idx,plain_idx>=0?p.rows[plain_idx].bytes:0)

    testing.expect(t,!projects_refresh_cooling(p),"Refresh starts ready")
    p.refreshed_at=time.tick_now()
    testing.expect(t,projects_refresh_cooling(p),"Refresh cools down right after click")
    p.refreshed_at=time.Tick{_nsec=time.tick_now()._nsec-i64(PROJECTS_REFRESH_COOLDOWN+time.Millisecond)}
    testing.expect(t,!projects_refresh_cooling(p),"Refresh is ready again after 1 second")
}

// Mouse-wheel scrolling works over non-interactive space in the Launcher's Team
// view (projects_build must register its root blocking box with a valid id so
// wheel_target routes into projects_team_view).
@(test)
the_launcher_team_view_scrolls_with_the_wheel :: proc(t:^testing.T) {
    f:=prefab_open(t,"projects-team-scroll");if f==nil {return}
    s:=&f.s
    opened,se:=store.open(project.path(f.root,"store",allocator=context.temp_allocator))
    if !testing.expect_value(t,se,store.Error.None) {return}
    defer store.close(&opened)
    s.store=opened
    sv:hub.Server
    if !kai_server_open(t,&sv,"projects-team-scroll-server") {return}
    defer hub.server_stop(&sv)
    k:Kai
    s.kai=&k
    defer kai_team_close(s)
    kai_team_open(s)
    if !testing.expect(t,s.kai.team!=nil && s.kai.team.status!=.Closed) {return}
    machine:=&s.kai.team.machine
    testing.expect_value(t,remote.machine_profile_set(machine,"ana","mac"),vcs.Error.None)
    if !testing.expect_value(t,test_account(machine,kai_server_text(&sv),"ana","Ana","desk",sv.operator),vcs.Error.None) {return}
    for i in 0..<10 {
        _,oe:=remote.machine_team_create(machine,fmt.tprintf("team-%d",i),fmt.tprintf("team-%d",i))
        if !testing.expectf(t,oe==.None,"the team is made: %s",machine.why) {return}
    }
    kai_team_wrote(s)

    ctx:ui.Context
    if !testing.expect(t,test_ui_init(&ctx,{})) {return}
    defer ui.context_destroy(&ctx)
    f.gui.ctx,f.gui.begun=&ctx,true
    p:=new(Projects);defer free(p)
    p.shown,p.view=true,.Team
    s.projects=p
    s.headless=true
    defer s.projects=nil
    size:=[2]f32{f32(PROJECTS_WINDOW.x),420}
    for _ in 0..<2 {
        ui.frame_begin(&ctx,{size=size,pointer_absent=true})
        projects_build(s)
        ui.frame_end(&ctx)
    }
    area,found:=ui.widget_rect(&ctx,ui.id(&ctx,"projects_team_view"))
    if !testing.expect(t,found,"projects_team_view exists") {return}
    // Place pointer inside the scroll area over non-interactive padding/gap and scroll down.
    pt:=[2]f32{area.x+4,area.y+area.h-4}
    ui.frame_begin(&ctx,{size=size,pointer=pt,wheel={0,-3}})
    projects_build(s)
    ui.frame_end(&ctx)
    testing.expectf(t,p.scroll.y>0,"wheel scrolls Team view in Launcher: scroll=%v",p.scroll)

    // Returning to the launcher from an open project queues the empty template with --launcher and clears on cancel.
    template:=project.path(f.root,"templates","empty",allocator=context.temp_allocator)
    testing.expect(t,os.make_directory_all(template)==nil)
    old_engine:=s.engine_root
    defer s.engine_root=old_engine
    s.engine_root=f.root
    p.launcher=false
    p.shown=true
    projects_return_to_launcher(s)
    testing.expect(t,p.next && p.next_launcher && !p.shown,"return to launcher queues next_launcher and closes modal")
    testing.expect(t,project.path_same(base.text_get(p.opening[:]),template),"return to launcher targets empty template")
    projects_next_cancel(s)
    testing.expect(t,!p.next && !p.next_launcher,"cancel clears pending launcher return")

    // Long launcher errors wrap onto multiple lines of a read-only field instead of truncating,
    // and can be copied and dismissed.
    p.view=.All
    long_err:="C:/Users/espar/source/repos/mirai/Dreamscape/plugins/unreal/editor/scene/lights.odin(218:16): Undeclared name in render package when building editor library for project"
    p.error_length=copy(p.error[:],long_err)
    for _ in 0..<2 {
        ui.frame_begin(&ctx,{size=size,pointer_absent=true})
        projects_build(s)
        err_frame:=ui.frame_end(&ctx)
        testing.expect(t,!err_frame.overflow && ctx.stats.layout_errors==0,"wrapped error banner lays out cleanly")
    }
    banner:=ui.id(&ctx,"projects_error")
    field_rect,has_field:=ui.widget_rect(&ctx,banner)
    line:=ui.metric(&ctx,"font_small")*ui.TEXT_LINE
    testing.expectf(t,has_field && field_rect.h>2*line,"the field of the error fits its wrapped lines: %v",field_rect)
    copy_rect,has_copy:=ui.widget_rect(&ctx,ui.id_derive(&ctx,banner,"copy"))
    testing.expect(t,has_copy && copy_rect.w>0,"wrapped error banner has copy button")
    dismiss_rect,has_dismiss:=ui.widget_rect(&ctx,ui.id_derive(&ctx,banner,"dismiss"))
    testing.expect(t,has_dismiss && dismiss_rect.w>0,"wrapped error banner has dismiss button")
    p.error_length=0
}

// Remove local copy snapshots a Kai workspace before its folder goes to the Trash: what its
// working copy held stays in the store, the folder leaves the recent projects and its team's
// repository is offered to pull again. The open project, one being opened, the engine, a project
// of the engine, the folder of the store and a folder that is no project are refused.
@(test)
removing_a_local_copy_snapshots_it_and_refuses_unsafe_folders :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"projects-remove")
    if folder=="" {return}
    root:=project.path_absolute(folder,context.temp_allocator)
    join :: proc(parts:..string) -> string {return project.path(..parts,allocator=context.temp_allocator)}
    manifest :: proc(t:^testing.T,at,name:string) {
        testing.expect(t,os.make_directory_all(at)==nil)
        m:=project.manifest_default(name)
        testing.expect_value(t,project.manifest_write(join(at,project.PROJECT_FILE),&m).code,project.Error_Code.None)
    }
    proj:=join(root,"game")
    manifest(t,proj,"Game")
    engine:=join(root,"engine")
    manifest(t,join(engine,"demo"),"Demo")
    plain:=join(root,"plain")
    testing.expect(t,os.make_directory_all(plain)==nil)

    sv:hub.Server
    if !kai_server_open(t,&sv,"projects-remove-server") {return}
    defer hub.server_stop(&sv)
    opened,se:=store.open(join(root,"store"))
    if !testing.expect_value(t,se,store.Error.None) {return}
    defer store.close(&opened)
    p:=new(Projects);defer free(p)
    p.shown,p.launcher=true,true
    project.recent_add(&p.recent,proj,100)
    k:Kai
    s:=Session{projects=p,store=opened,kai=&k,engine_root=engine}
    defer projects_cancel(&s)
    defer kai_team_close(&s)
    kai_team_open(&s)
    if !testing.expect(t,s.kai.team!=nil && s.kai.team.status!=.Closed) {return}
    machine:=&s.kai.team.machine
    testing.expect_value(t,remote.machine_profile_set(machine,"ana","mac"),vcs.Error.None)
    if !testing.expect_value(t,test_account(machine,kai_server_text(&sv),"ana","Ana","desk",sv.operator),vcs.Error.None) {return}
    team,oe:=remote.machine_team_create(machine,"studio","studio")
    if !testing.expectf(t,oe==.None,"the team is made: %s",machine.why) {return}
    kp:ka.Project
    if !testing.expect_value(t,ka.project_create(&kp,proj,&s.store),vcs.Error.None) {return}
    _,je:=ka.project_join(&kp,machine,authority.team_owner(team),.Private)
    testing.expect_value(t,je,vcs.Error.None)
    _,_,pe:=ka.push(&kp,machine,{closing="first"},nil)
    testing.expectf(t,pe==.None,"push: %s",machine.why)
    ka.project_close(&kp)
    testing.expect(t,os.write_entire_file(join(proj,"notes.txt"),transmute([]u8)string("not pushed\n"))==nil)
    kai_team_wrote(&s)
    projects_rows_read(&s)
    testing.expect_value(t,projects_unpulled_count(&s),0)
    machine_team:=&s.kai.team.view.teams[0]
    local:=projects_repository_local(&s,&machine_team.repos[0])
    testing.expect(t,local!=nil && base.text_get(local.path[:])==proj,
                   "Team discovers a workspace outside the configured download folder")

    for x in ([]struct{folder,why:string}{{engine,"holds the engine"},{root,"holds the engine"},{join(engine,"demo"),"part of the engine"},{join(root,"store"),"Kai store"},{plain,"not a Mirai project"},{join(root,"nowhere"),"not a folder"}}) {
        refusal:=projects_remove_refusal(&s,x.folder)
        testing.expectf(t,strings.contains(refusal,x.why),"%s is refused as %q: %q",x.folder,x.why,refusal)
    }
    p.next=true
    testing.expect(t,strings.contains(projects_remove_refusal(&s,proj),"being opened"),"a project being opened stays")
    p.next=false
    s.has_project,s.project_root,p.launcher=true,proj,false
    testing.expect(t,strings.contains(projects_remove_refusal(&s,proj),"open in this editor"),"the open project stays")
    s.has_project,s.project_root,p.launcher=false,"",true
    testing.expect_value(t,projects_remove_refusal(&s,proj),"")

    projects_remove_ask(&s,proj)
    removal,asked:=p.removing.?
    testing.expect(t,asked && project.path_same(base.text_get(removal.folder[:]),proj) && removal.kai && removal.unpushed,"the question names the folder and warns of what no team has")
    _,working,_,_,ok:=vcs.workspace_working_info(&s.store,proj)
    if !testing.expect(t,ok,"the workspace is read") {return}
    held :: proc(s:^store.Store,working:vcs.Revision) -> string {
        c,e:=vcs.commit_get(s,working,context.temp_allocator)
        if e!=.None {return ""}
        files:=make([dynamic]vcs.File,context.temp_allocator)
        if vcs.tree_files(s,c.tree,&files,context.temp_allocator)!=.None {return ""}
        for f in files {
            if f.path!="notes.txt" {continue}
            bytes,be:=vcs.file_bytes(s,f.address,context.temp_allocator)
            if be==.None {return string(bytes)}
        }
        return ""
    }
    testing.expect_value(t,held(&s.store,working),"not pushed\n")

    testing.expect_value(t,projects_remove_local(&s,proj),"")
    testing.expect(t,!os.exists(proj),"the folder is gone")
    testing.expect_value(t,project.recent_count(&p.recent),0)
    testing.expect(t,p.removing==nil,"the question went")
    testing.expect_value(t,held(&s.store,working),"not pushed\n")
    testing.expect_value(t,projects_unpulled_count(&s),1)
    // A stale team link with no discoverable folder still needs a Download card.
    s.kai.team.view.teams[0].repos[0].linked=true
    for view in ([]Projects_View{.Recent,.All}) {
        projects_view_set(&s,view)
        testing.expect_value(t,projects_unpulled_count(&s),1)
    }
    testing.expect(t,strings.contains(projects_remove_refusal(&s,proj),"not a folder"),"a folder removed is not removed twice")
}

// A linked project the team's main moved past shows Behind and a Pull button that
// takes main into it; an opening that failed offers to update the git plugin its error names and
// to clean its build cache; a right click on a row opens its menu, whose Remove local copy asks to
// confirm.
@(test)
the_launcher_offers_pull_recovery_and_a_row_menu :: proc(t:^testing.T) {
    f:=prefab_open(t,"projects-update");if f==nil {return}
    s:=&f.s
    opened,se:=store.open(project.path(f.root,"store",allocator=context.temp_allocator))
    if !testing.expect_value(t,se,store.Error.None) {return}
    defer store.close(&opened)
    s.store=opened
    sv:hub.Server
    if !kai_server_open(t,&sv,"projects-update-server") {return}
    defer hub.server_stop(&sv)
    k:Kai
    s.kai=&k
    defer kai_team_close(s)
    kai_team_open(s)
    if !testing.expect(t,s.kai.team!=nil && s.kai.team.status!=.Closed) {return}
    machine:=&s.kai.team.machine
    testing.expect_value(t,remote.machine_profile_set(machine,"ana","mac"),vcs.Error.None)
    if !testing.expect_value(t,test_account(machine,kai_server_text(&sv),"ana","Ana","desk",sv.operator),vcs.Error.None) {return}
    team,oe:=remote.machine_team_create(machine,"studio","studio")
    if !testing.expectf(t,oe==.None,"the team is made: %s",machine.why) {return}

    first:=project.path(f.root,"first",allocator=context.temp_allocator)
    second:=project.path(f.root,"second",allocator=context.temp_allocator)
    testing.expect(t,os.make_directory_all(first)==nil)
    m:=project.manifest_default("Game")
    testing.expect_value(t,project.manifest_write(project.path(first,project.PROJECT_FILE,allocator=context.temp_allocator),&m).code,project.Error_Code.None)
    a:ka.Project
    if !testing.expect_value(t,ka.project_create(&a,first,&s.store),vcs.Error.None) {return}
    defer ka.project_close(&a)
    link,_:=ka.project_join(&a,machine,authority.team_owner(team),.Private)
    _,_,pe:=ka.push(&a,machine,{closing="first"},nil)
    testing.expectf(t,pe==.None,"push: %s",machine.why)
    _,ce:=ka.project_clone_folder(&s.store,machine,second,link.repo)
    if !testing.expectf(t,ce==.None,"pull into a folder: %s",machine.why) {return}
    testing.expect(t,os.write_entire_file(project.path(first,"notes.txt",allocator=context.temp_allocator),transmute([]u8)string("from main\n"))==nil)
    _,_,pe=ka.push(&a,machine,{closing="second"},nil)
    testing.expectf(t,pe==.None,"push: %s",machine.why)

    ctx:ui.Context
    if !testing.expect(t,test_ui_init(&ctx,{})) {return}
    defer ui.context_destroy(&ctx)
    f.gui.ctx,f.gui.begun=&ctx,true
    p:=new(Projects);defer free(p)
    p.shown,p.launcher=true,true
    s.projects=p
    s.headless=true
    defer s.projects=nil
    defer projects_cancel(s)
    project.recent_add(&p.recent,second,100)
    kai_team_read(s)
    projects_rows_read(s)
    if !testing.expect_value(t,p.row_count,1) {return}
    testing.expect_value(t,base.text_get(p.rows[0].team_name[:]),"studio")
    testing.expect(t,projects_matches(&p.rows[0],"STUDIO"))
    testing.expect(t,p.rows[0].sync==.Behind && p.rows[0].main_here,"the row is behind main, which is here")
    size:=[2]f32{f32(PROJECTS_WINDOW.x),f32(PROJECTS_WINDOW.y)}
    frame :: proc(t:^testing.T,ctx:^ui.Context,s:^Session,input:ui.Input) {
        ui.frame_begin(ctx,input)
        projects_build(s)
        out:=ui.frame_end(ctx)
        testing.expect(t,!out.overflow && ctx.stats.layout_errors==0,"the launcher lays out cleanly")
    }
    for _ in 0..<2 {frame(t,&ctx,s,{size=size,pointer_absent=true})}
    update,has_update:=ui.widget_rect(&ctx,ui.id(&ctx,"project_pull",0))
    if !testing.expect(t,has_update && update.w>0,"the row shows Pull") {return}
    frame(t,&ctx,s,{size=size,pointer=ui.rect_center(update),down={.Left},pressed={.Left}})
    frame(t,&ctx,s,{size=size,pointer=ui.rect_center(update),released={.Left}})
    if job:=kai_job_wait(s);!testing.expectf(t,job.kind=="pull" && job.state=="done","the pull is done: %v",job^) {return}
    text,read_error:=os.read_entire_file(project.path(second,"notes.txt",allocator=context.temp_allocator),context.temp_allocator)
    testing.expect(t,read_error==nil && string(text)=="from main\n","Pull wrote main's files")
    testing.expect(t,p.rows[0].sync==.Synced,"the row is synced after Pull")

    // An opening that failed with a git plugin error offers the matching retries.
    p.error_length=copy(p.error[:],strings.repeat("The build failed: unreal\n",38,
                                                context.temp_allocator))
    base.text_set(p.failed_opening[:],second)
    base.text_set(p.error_plugin[:],"unreal")
    for _ in 0..<2 {frame(t,&ctx,s,{size=size,pointer_absent=true})}
    _,has_plugin:=ui.widget_rect(&ctx,ui.id(&ctx,"projects_error_plugin"))
    _,has_clean:=ui.widget_rect(&ctx,ui.id(&ctx,"projects_error_clean"))
    details,show:=ui.widget_rect(&ctx,ui.id(&ctx,"projects_error_details"))
    _,retry:=ui.widget_rect(&ctx,ui.id(&ctx,"projects_error_retry"))
    if !testing.expect(t,show && retry && !has_plugin && !has_clean,
        "a failed open offers Retry before showing compiler details") {return}
    frame(t,&ctx,s,{size=size,pointer=ui.rect_center(details),down={.Left},pressed={.Left}})
    frame(t,&ctx,s,{size=size,pointer=ui.rect_center(details),released={.Left}})
    frame(t,&ctx,s,{size=size,pointer_absent=true})
    _,has_plugin=ui.widget_rect(&ctx,ui.id(&ctx,"projects_error_plugin"))
    clean,clean_available:=ui.widget_rect(&ctx,ui.id(&ctx,"projects_error_clean"))
    testing.expect(t,has_plugin && clean_available && clean.y+clean.h<=size.y,
                   "both repairs remain visible after expanding a long build error")
    p.error_plugin={}
    frame(t,&ctx,s,{size=size,pointer_absent=true})
    _,has_plugin=ui.widget_rect(&ctx,ui.id(&ctx,"projects_error_plugin"))
    testing.expect(t,!has_plugin,"no plugin error: its button does not show")
    dismiss,close:=ui.widget_rect(&ctx,ui.id(&ctx,"projects_error_close"))
    if !testing.expect(t,close) {return}
    frame(t,&ctx,s,{size=size,pointer=ui.rect_center(dismiss),down={.Left},pressed={.Left}})
    frame(t,&ctx,s,{size=size,pointer=ui.rect_center(dismiss),released={.Left}})
    testing.expect(t,p.error_length==0 && !p.error_details && p.failed_opening[0]==0)

    // Extracting a git plugin from a compiler error matches only declared git sources.
    with_source:=project.manifest_default("Game")
    base.text_set(with_source.sources[0].name[:],"unreal")
    base.text_set(with_source.sources[0].url[:],"https://github.com/tomaszbk/mirai-unreal.git")
    base.text_set(with_source.sources[0].commit[:],"0123456789abcdef0123456789abcdef01234567")
    testing.expect_value(t,project.manifest_write(project.path(second,project.PROJECT_FILE,allocator=context.temp_allocator),&with_source).code,project.Error_Code.None)
    Plugin_Case :: struct {text,want:string}
    for c in ([]Plugin_Case{
        {"C:/proj//plugins/unreal/plugins/unreal_vfx/editor/cooked_bridge.odin(165:9) Unknown field 'shadows'","unreal"},
        {"C:\\proj\\plugins\\unreal\\editor\\unreal.odin(12:1) Syntax error","unreal"},
        {"C:/proj/plugins/local_only/runtime/a.odin(1:1) Error",""},
        {"C:/proj/game/game.odin(1:1) Error",""},
    }) {
        testing.expect_value(t,projects_error_plugin(second,c.text),c.want)
    }
    testing.expect_value(t,project.manifest_write(project.path(second,project.PROJECT_FILE,allocator=context.temp_allocator),&m).code,project.Error_Code.None)

    // A right click opens the row's menu.
    frame(t,&ctx,s,{size=size,pointer_absent=true})
    row,has_row:=ui.widget_rect(&ctx,ui.id(&ctx,"project_row",0))
    if !testing.expect(t,has_row,"the row is laid out") {return}
    frame(t,&ctx,s,{size=size,pointer=ui.rect_center(row),down={.Right},pressed={.Right}})
    frame(t,&ctx,s,{size=size,pointer=ui.rect_center(row),released={.Right}})
    testing.expect(t,ui.popup_is_open(&ctx,projects_menu_id(s)),"the right click opens the row menu")
    projects_remove_ask(s,second)
    second_removal,second_asked:=p.removing.?
    testing.expect(t,second_asked && project.path_same(base.text_get(second_removal.folder[:]),second) && second_removal.kai && !second_removal.unpushed,"a synced workspace asks without the warning")
    for _ in 0..<2 {frame(t,&ctx,s,{size=size,pointer_absent=true})}
    _,has_confirm:=ui.widget_rect(&ctx,shell_id(s.gui,"projects_remove_confirm"))
    testing.expect(t,has_confirm,"the confirmation shows")
    p.removing=nil
}

@(test)
explore_catalog_rows :: proc(t:^testing.T) {
    testing.expect_value(t,launcher_game_title("bin/Blue_Ocean.exe"),"Blue Ocean")
    testing.expect_value(t,launcher_game_title("Pilot.app/Contents/MacOS/client"),"Pilot")
    q:Account_Task
    key:="1234567890abcdef1234567890abcdef"
    input:=fmt.tprintf(`{{"key":"%s%s","games":[{{"game_id":"%s","release_id":"%s",
        "publisher":"%s","handle":"alice","thumbnail":"invalid","description":"Fly to the moon.","artifacts":[{{"target":"windows_x86_64","entry":"Pilot.exe",
        "size":2000000,"digest":""}}]}}]}}`,key,key,key,key,key)
    q.params.server=vcs.OFFICIAL_SERVER
    testing.expect_value(t,build.release_catalog_url(q.params.server,""),"https://mirai.net.ar/api/v1/games")
    testing.expect(t,explore_read(&q,transmute([]u8)input,"")!="")
    server:=fmt.tprintf("hub.example:7350#%s%s",key,key)
    q.params.server=server
    if !testing.expect_value(t,explore_read(&q,transmute([]u8)input,""),"") {return}
    if !testing.expect_value(t,len(q.games),1) {return}
    testing.expect_value(t,q.games[0].title,"Pilot")
    testing.expect_value(t,q.games[0].author,"@alice")
    testing.expect_value(t,q.games[0].description,"Fly to the moon.")
    testing.expect_value(t,q.games[0].thumbnail,u64(0))
    testing.expect_value(t,q.games[0].available,ODIN_OS==.Windows)
    if ODIN_OS!=.Windows {
        testing.expect_value(t,explore_tip(&q.games[0]),"Unavailable on this device")
    }
    testing.expect_value(t,q.games[0].params.release_id,key)
    testing.expect(t,explore_read(&q,transmute([]u8)input[:len(input)-2],"")!="")
    bad:=fmt.tprintf(`{{"game_id":"%s","release_id":"%s","publisher":"%s","artifacts":[
        {{"target":"future","entry":"Other","size":5}}]}},`,key,key,key)
    mixed,_:=strings.replace(input,`"games":[`,strings.concatenate({`"games":[`,bad},
        context.temp_allocator),1,context.temp_allocator)
    testing.expect_value(t,explore_read(&q,transmute([]u8)mixed,""),"")
    testing.expect(t,len(q.games)==1 && q.games[0].params.server==server && q.games[0].title=="Pilot")
    q.params.server=vcs.server_text("other.example:7350",{0=1},context.temp_allocator)
    testing.expect(t,explore_read(&q,transmute([]u8)input,"")!="")
    testing.expect_value(t,build.release_catalog_url(server,""),"https://hub.example/api/v1/games")
    testing.expect_value(t,build.release_catalog_url(server,"127.0.0.1:8090"),"http://127.0.0.1:8090/api/v1/games")
    testing.expect_value(t,build.release_catalog_url(server,"bad/path:80"),"")
}

@(test)
explore_actions_follow_public_releases_and_local_copies :: proc(t:^testing.T) {
    root:=base.test_folder(t,"explore-actions")
    if root=="" {return}
    game :: "1234567890abcdef1234567890abcdef"
    old :: "11111111111111111111111111111111"
    latest :: "22222222222222222222222222222222"
    install :: "Install   ·   2.5 MB"
    update :: "Update   ·   2.5 MB"
    targets:=online.RELEASE_TARGETS
    q:=Account_Task{params={server=fmt.tprintf("hub.example:7350#%s%s",game,game)}}
    Case :: struct {head,add,remove,tip:string}
    for c in ([]Case{
        {old,   "",    "",    install},
        {"",    old,   "",    "Play"},
        {latest,"",    "",    update},
        {"",    latest,"",    "Play"},
        {"",    "",    latest,update},
        {"",    "",    old,   install},
        {"",    latest,"",    "Play"},
    }) {
        if c.add!="" {
            dir:=build.release_install_dir(root,game,c.add,context.temp_allocator)
            if !testing.expect(t,os.make_directory_all(dir)==nil) {return}
        }
        if c.remove!="" {
            dir:=build.release_install_dir(root,game,c.remove,context.temp_allocator)
            if !testing.expect(t,os.remove(dir)==nil) {return}
        }
        if c.head!="" {
            input:=fmt.tprintf(`{{"key":"%s%s","games":[{{"game_id":"%s","release_id":"%s",
                "publisher":"%s","artifacts":[{{"target":"%s","entry":"Pilot",
                "size":2500000}}]}}]}}`,game,game,game,c.head,game,targets[build.release_target()])
            if !testing.expect_value(t,explore_read(&q,transmute([]u8)input,root),"") {return}
        } else {explore_refresh_game(&q,root,game)}
        if !testing.expect_value(t,len(q.games),1) {return}
        testing.expect_value(t,explore_tip(&q.games[0]),c.tip)
        testing.expect_value(t,explore_label(&q.games[0]),
                             c.tip==install?"Install":c.tip==update?"Update":"Play")
        testing.expect_value(t,q.games[0].installed,c.tip=="Play")
        testing.expect_value(t,explore_action(&q.games[0]),
                             c.tip=="Play"?"explore.play":"explore.install")
        testing.expect_value(t,q.games[0].has_copies,c.tip!=install)
    }
}

@(test)
launcher_thumbnail_has_visible_pixels :: proc(t:^testing.T) {
    ctx:ui.Context
    if !testing.expect(t,test_ui_init(&ctx,{})) {return}
    defer ui.context_destroy(&ctx)
    for _ in 0..<2 {
        ui.frame_begin(&ctx,{size={200,150},pointer_absent=true})
        launcher_tile(&ctx,"Pilot",100,false,{kind=host.UI_QUAD_THUMBNAIL,uv={0,0,1,1}})
        frame:=ui.frame_end(&ctx)
        for vertex in frame.vertices {
            if ui.quad_kind(vertex.quad)==host.UI_QUAD_THUMBNAIL && vertex.color.a>0 {return}
        }
    }
    testing.expect(t,false,"The project tile must draw a visible thumbnail")
}

@(test)
explore_rows_use_full_width_and_keep_actions_inside :: proc(t:^testing.T) {
    f:=prefab_open(t,"explore-cards");if f==nil {return}
    ctx:ui.Context
    if !testing.expect(t,test_ui_init(&ctx,{})) {return}
    defer ui.context_destroy(&ctx)
    f.gui.ctx,f.gui.begun=&ctx,true
    card:=Explore_Game{title="Pilot",author="@alice",available=true,params={release_id="release"},
        platforms={.Linux_X86_64,.Windows_X86_64,.Darwin_Arm64}}
    card.download_size="41.3 MB"
    for width in ([3]f32{400,583,900}) {
        for _ in 0..<2 {
            ui.frame_begin(&ctx,{size={width,360},pointer_absent=true})
            if ui.box(&ctx,{width=ui.GROW,height=ui.FIT,direction=.Column}) {
                for i in 0..<2 {
                    card.params.game_id=fmt.tprintf("id%d-0",i)
                    card.installed,card.has_copies=i==0,i==0
                    card.description=i==0?"Pilot a ship between floating islands and return before sunset. Collect the charts as you fly.":""
                    explore_card(&f.s,&card,false,width)
                }
            }
            frame:=ui.frame_end(&ctx)
            testing.expect(t,!frame.overflow && ctx.stats.layout_errors==0)
        }
        r,ok:=ui.widget_rect(&ctx,ui.id(&ctx,"id1-0"))
        first,_:=ui.widget_rect(&ctx,ui.id(&ctx,"id0-0"))
        testing.expectf(t,ok && abs(r.w-width)<2 && r.h<=84 && first.h==r.h,
                        "compact rows with and without a description at %v: %v %v",width,first,r)
        play,_:=ui.widget_rect(&ctx,ui.id(&ctx,"id0-0",4))
        about,visible:=ui.widget_rect(&ctx,ui.id(&ctx,"id0-0",8))
        _,empty:=ui.widget_rect(&ctx,ui.id(&ctx,"id1-0",8))
        testing.expectf(t,visible && !empty && about.h>0 && about.h<=36 &&
                        about.x+about.w<=play.x && about.y+about.h<=first.y+first.h,
                        "only pushed descriptions occupy up to two lines: %v",about)
        more,_:=ui.widget_rect(&ctx,ui.id(&ctx,"id0-0",5))
        button,present:=ui.widget_rect(&ctx,ui.id(&ctx,"id1-0",4))
        testing.expectf(t,play.x==button.x && play.w==button.w && play.y-first.y==button.y-r.y &&
                        more.x>=play.x+play.w && more.y==play.y,"Play %v Install %v More %v",play,button,more)
        testing.expectf(t,present && button.x>=r.x && button.x+button.w<=r.x+r.w &&
                        button.y>=r.y && button.y+button.h<=r.y+r.h,
                        "action %v must fit inside card %v",button,r)
    }
}

@(test)
explore_uninstall_selects_only_local_release_folders :: proc(t:^testing.T) {
    root:=base.test_folder(t,"explore-installed")
    game:="1234567890abcdef1234567890abcdef"
    latest:="abcdef1234567890abcdef1234567890"
    a:=context.temp_allocator
    row:=Explore_Game{params={game_id=game,release_id=latest}}
    explore_installed(&row,root)
    testing.expect(t,!row.installed && !row.has_copies)
    for version in ([]string{"recovered-1",".download-2","notes",game}) {
        path:=build.release_install_dir(root,game,version,a)
        testing.expect(t,os.make_directory_all(path)==nil)
    }
    testing.expect(t,os.make_directory_all(build.release_saves_dir(root,game,a))==nil)
    explore_installed(&row,root)
    testing.expect(t,!row.installed && row.has_copies)
    testing.expect(t,os.make_directory_all(build.release_install_dir(root,game,latest,a))==nil)
    explore_installed(&row,root)
    testing.expect(t,row.installed && row.has_copies)
    copies,ok:=build.release_copies(root,game)
    testing.expect(t,ok && len(copies)==2)
    for dir in copies {testing.expect(t,os.base(dir)==game || os.base(dir)==latest)}
    testing.expect(t,explore_uninstall(root,"..")!="")
    manifest:=project.manifest_default("Pilot")
    file:=project.path(copies[0],project.PROJECT_FILE,allocator=a)
    testing.expect(t,project.manifest_write(file,&manifest).code==.None)
    picture:=img.Image{pixels=make([]u8,128*128*4,a),width=128,height=128}
    for &pixel in picture.pixels {pixel=255}
    cover:=project.path(root,"cover.png",allocator=a)
    testing.expect_value(t,img.image_write(cover,picture),img.Error.None)
    data,err:=os.read_entire_file(cover,a)
    if !testing.expect(t,err==nil) {return}
    packed:=project.path(build.release_install_dir(root,game,latest,a),online.RELEASE_COVER,allocator=a)
    testing.expect(t,os.make_directory_all(os.dir(packed))==nil)
    testing.expect(t,os.write_entire_file(packed,data)==nil)
    explore_cached_cover(&row,root)
    testing.expect(t,row.thumbnail!=0 && slice.equal(row.cover,data))
    testing.expect(t,os.remove(packed)==nil)
    explore_cached_cover(&row,root)
    offline:Account_Task
    explore_local_games(&offline,root)
    explore_local_games(&offline,root)
    testing.expect(t,len(offline.games)==1 && offline.games[0].title=="Pilot" &&
                     offline.games[0].has_copies && !offline.games[0].available)
    testing.expect(t,row.thumbnail!=0 && offline.games[0].thumbnail==row.thumbnail &&
                     slice.equal(offline.games[0].pixels[:],row.pixels[:]))
    for dir,i in copies {
        if !testing.expect(t,os.remove_all(dir)==nil) {return}
        explore_refresh_game(&offline,root,game)
        testing.expect_value(t,len(offline.games),1-i)
    }
    when ODIN_OS!=.Windows {
        alias:="00000000000000000000000000000001"
        testing.expect(t,os.symlink(project.path(root,game,allocator=a),
                         project.path(root,alias,allocator=a))==nil)
        _,linked:=build.release_copies(root,alias)
        testing.expect(t,!linked)
    }
}

@(test)
explore_more_keeps_existing_rows_and_retries_the_same_cursor :: proc(t:^testing.T) {
    cursor :: "000000000000000200000000000000000000000000000004"
    catalog:=Account_Task{next=cursor,params={server="server"}}
    catalog.games=make([dynamic]Explore_Game,context.temp_allocator)
    for i in 0..<online.CATALOG_PAGE_SIZE {
        append(&catalog.games,Explore_Game{params={game_id=fmt.tprintf("%032x",i+1)}})
    }
    page:=Account_Task{after=cursor,params={server="server"},why="unreachable"}
    testing.expect(t,!explore_append_page(&catalog,&page) && catalog.next==cursor &&
                     len(catalog.games)==100 && catalog.pages==nil)
    page.why=""
    page.games=make([dynamic]Explore_Game,context.temp_allocator)
    append(&page.games,catalog.games[1],Explore_Game{params={game_id="new"}})
    testing.expect(t,explore_append_page(&catalog,&page) && catalog.next=="" &&
                     len(catalog.games)==101 && catalog.games[100].params.game_id=="new")
    testing.expect(t,catalog.pages==&page && catalog.more_problem=="")
    testing.expect(t,!explore_append_page(&catalog,&page))
}

@(test)
launcher_widths_icon_actions_and_narrow_layouts_stay_unclipped :: proc(t:^testing.T) {
    f:=prefab_open(t,"projects-responsive");if f==nil {return}
    s:=&f.s
    ctx:ui.Context
    if !testing.expect(t,test_ui_init(&ctx,{})) {return}
    defer ui.context_destroy(&ctx)
    testing.expect_value(t,ui.tone(&ctx,"accent"),ui.tone(&ctx,"toggle_on_stroke"))
    f.gui.ctx,f.gui.begun=&ctx,true
    k:Kai
    s.kai=&k
    defer kai_team_close(s)
    kai_team_open(s)
    p:=new(Projects);defer free(p)
    defer core.value_free(&p.plugins,type_info_of([dynamic]Projects_Plugin))
    p.shown,p.launcher=true,true
    p.row_count=2
    base.text_set(p.rows[0].name[:],"Hadal")
    base.text_set(p.rows[0].path[:],"Hadal")
    base.text_set(p.rows[0].kai[:],"main")
    base.text_set(p.rows[0].team_name[:],"An unusually long team name that needs truncation")
    p.rows[0].sync=.Behind
    p.rows[1]=p.rows[0]
    base.text_set(p.rows[1].path[:],"Other")
    p.rows[1].sync,p.rows[1].can_push=.Ahead,true
    p.template_count=2
    base.text_set(p.templates[0][:],"empty")
    base.text_set(p.templates[1][:],"game")
    s.projects=p
    defer s.projects=nil
    s.plugins_git.catalog_asked=true
    defer plugins_git_free(s)
    draw :: proc(t:^testing.T,s:^Session,input:ui.Input) {
        ctx:=s.gui.ctx
        ui.frame_begin(ctx,input)
        if ui.box(ctx,{width=ui.fixed(input.size.x),height=ui.fixed(input.size.y)}) {projects_body(s,false)}
        frame:=ui.frame_end(ctx)
        testing.expect(t,!frame.overflow && ctx.stats.layout_errors==0)
    }
    inside :: proc(r:ui.Rect,vp:[2]f32) -> bool {
        return r.w>0 && r.h>0 && r.x>=0 && r.y>=0 && r.x+r.w<=vp.x && r.y+r.h<=vp.y
    }
    for side in ([2]f32{28,30}) {
        ui.frame_begin(&ctx,{size={220,200},pointer_absent=true})
        id:=ui.id(&ctx,"download")
        kai_repo_pull_button(s,&ka.Repo_View{name="Remote"},id,side)
        ui.frame_end(&ctx)
        rect,ok:=ui.widget_rect(&ctx,id)
        testing.expectf(t,ok && rect.w==side && rect.h==side,"Icon-only download %v",rect)
    }
    catalog:=Account_Task{params={server="hub.example:7350#00"}}
    catalog.games=make([dynamic]Explore_Game,context.temp_allocator)
    append(&catalog.games,Explore_Game{
        title="Pilot",author="@alice",available=true,installed=true,has_copies=true,
        params={game_id="game1",release_id="rel1"},platforms={build.release_target()},
    })
    s.kai.team.account.catalog=&catalog
    defer s.kai.team.account.catalog=nil

    for vp in ([4][2]f32{{640,480},{760,540},{900,600},{1440,900}}) {
        projects_view_set(s,.Recent)
        p.search_length=0
        for _ in 0..<2 {draw(t,s,{size=vp,pointer_absent=true})}
        for id in ([]ui.Id{
            ui.id(&ctx,"project_pull",0),ui.id(&ctx,"project_push",1),
            ui.id(&ctx,"project_options",0),
        }) {
            r,ok:=ui.widget_rect(&ctx,id)
            size_ok:=r.h==22 && r.w>=48
            if id==ui.id(&ctx,"project_options",0) {size_ok=r.w==28 && r.h==28}
            testing.expectf(t,ok && inside(r,vp) && size_ok,"project action %v at %v",r,vp)
        }
        // Type-to-search opens constrained search input; Escape clears it.
        typed:=ui.Input{size=vp,pointer_absent=true}
        typed.text_count=copy(typed.text[:],"had")
        draw(t,s,typed)
        draw(t,s,{size=vp,pointer_absent=true})
        sr,sok:=ui.widget_rect(&ctx,ui.id(&ctx,"projects_search"))
        want_max:=LAUNCHER_SEARCH_COMPACT if vp.x<=760 else LAUNCHER_SEARCH_WIDTH
        testing.expectf(t,sok && inside(sr,vp) && sr.w<=want_max,"search %v at %v (max %v)",sr,vp,want_max)
        draw(t,s,{size=vp,pointer_absent=true,keys_pressed={.Escape}})
        testing.expect(t,p.search_length==0 && ctx.edit.id==0)

        // New Project fields stay constrained even at 1440px.
        projects_new_start(s)
        for _ in 0..<2 {draw(t,s,{size=vp,pointer_absent=true})}
        for name in ([]string{"new_project_name","new_project_location"}) {
            r,ok:=ui.widget_rect(&ctx,ui.id(&ctx,name))
            testing.expectf(t,ok && inside(r,vp) && r.w<=LAUNCHER_FIELD_SHORT,"%s %v at %v",name,r,vp)
        }

        // Settings > Advanced server field stays constrained to LAUNCHER_FIELD_PATH.
        projects_view_set(s,.Settings)
        p.advanced=true
        for _ in 0..<2 {draw(t,s,{size=vp,pointer_absent=true})}
        srv,srv_ok:=ui.widget_rect(&ctx,ui.id(&ctx,"account_server"))
        testing.expectf(t,srv_ok && inside(srv,vp) && srv.w<=LAUNCHER_FIELD_PATH,"server %v at %v",srv,vp)

        // Explore card fits cleanly and uses standard 32x32 overflow icon for uninstall.
        projects_view_set(s,.Explore)
        p.explore_pending=false
        for _ in 0..<2 {draw(t,s,{size=vp,pointer_absent=true})}
        more,more_ok:=ui.widget_rect(&ctx,ui.id(&ctx,"game1",5))
        testing.expectf(t,more_ok && inside(more,vp) && more.w==LAUNCHER_ICON_BUTTON && more.h==LAUNCHER_ICON_BUTTON,
                        "explore overflow %v at %v",more,vp)
    }
}

@(test)
launcher_projects_select_on_click_and_open_on_double_click :: proc(t:^testing.T) {
    f:=prefab_open(t,"projects-open-gesture");if f==nil {return}
    s:=&f.s
    ctx:ui.Context
    if !testing.expect(t,test_ui_init(&ctx,{})) {return}
    defer ui.context_destroy(&ctx)
    f.gui.ctx,f.gui.begun=&ctx,true

    proj:=project.path(f.root,"game",allocator=context.temp_allocator)
    if !testing.expect(t,os.make_directory_all(proj)==nil) {return}
    m:=project.manifest_default("Game")
    if !testing.expect_value(t,project.manifest_write(project.path(proj,project.PROJECT_FILE,allocator=context.temp_allocator),&m).code,project.Error_Code.None) {return}

    p:=new(Projects);defer free(p)
    p.shown,p.launcher=true,true
    p.row_count=1
    base.text_set(p.rows[0].name[:],"Game")
    base.text_set(p.rows[0].path[:],proj)
    old_engine:=s.engine_root
    defer s.engine_root=old_engine
    s.projects=p
    s.headless=true
    s.engine_root="" // causes projects_open to fail fast with a toast without spawning a build
    defer s.projects=nil

    size:=[2]f32{f32(PROJECTS_WINDOW.x),f32(PROJECTS_WINDOW.y)}
    draw :: proc(t:^testing.T,s:^Session,input:ui.Input) {
        ctx:=s.gui.ctx
        ui.frame_begin(ctx,input)
        projects_build(s)
        frame:=ui.frame_end(ctx)
        testing.expect(t,!frame.overflow && ctx.stats.layout_errors==0)
    }
    for _ in 0..<2 {draw(t,s,{size=size,pointer_absent=true})}
    row,ok:=ui.widget_rect(&ctx,ui.id(&ctx,"project_row",0))
    if !testing.expect(t,ok,"project row is laid out") {return}
    center:=ui.rect_center(row)

    // Single click selects the project without opening it.
    s.toast_length=0
    draw(t,s,{size=size,pointer=center,down={.Left},pressed={.Left},clicks=1})
    draw(t,s,{size=size,pointer=center,released={.Left}})
    testing.expect_value(t,p.selected,1)
    testing.expect_value(t,s.toast_length,0)

    // Double click opens the project.
    draw(t,s,{size=size,pointer=center,down={.Left},pressed={.Left},clicks=2})
    testing.expect_value(t,p.selected,1)
    testing.expect(t,s.toast_length>0,"double click attempts to open the project")

    // Pressing Enter opens the currently selected project.
    s.toast_length=0
    draw(t,s,{size=size,pointer=center,released={.Left}})
    draw(t,s,{size=size,pointer_absent=true,keys_pressed={.Enter}})
    testing.expect(t,s.toast_length>0,"Enter opens the selected project")
}
