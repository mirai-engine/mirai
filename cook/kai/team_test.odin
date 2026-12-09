package kai_assets

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:project"
import "mirai:std/base"
import "mirai:store"
import vcs "mirai:kai"
import kcache "mirai:kai/cache"
import "mirai:kai/authority"
import "mirai:kai/hub"
import "mirai:kai/remote"

// A machine of these tests: its store and what it holds of its orgs.
@(private="file")
Team_Machine :: struct {
    s:store.Store,
    team:remote.Team,
    folder:string,
}

@(private="file")
team_open :: proc(t:^testing.T,x:^Team_Machine,folder,name:string) -> bool {
    x.folder=strings.concatenate({folder,"/",name},context.temp_allocator)
    e:store.Error
    x.s,e=store.open(strings.concatenate({x.folder,"/store"},context.temp_allocator))
    if !testing.expect_value(t,e,store.Error.None) {return false}
    if !testing.expect_value(t,remote.team_open(&x.team,&x.s),vcs.Error.None) {return false}
    return testing.expect_value(t,remote.team_profile_set(&x.team,name,"laptop"),vcs.Error.None)
}

@(private="file")
team_close :: proc(x:^Team_Machine) {
    remote.team_close(&x.team)
    store.close(&x.s)
}

// The org server of a test, on a port of the system's choice.
@(private="file")
server_open :: proc(t:^testing.T,sv:^hub.Server,folder:string,idle:time.Duration=0) -> bool {
    why,ok:=hub.server_start(sv,{root=strings.concatenate({folder,"/server"},context.temp_allocator),host="127.0.0.1",port=-1,open=true,idle=idle})
    return testing.expectf(t,ok,"the server starts: %s",why)
}

@(private="file")
test_server :: proc(sv:^hub.Server) -> string {
    return hub.server_name(sv,fmt.tprintf("127.0.0.1:%d",sv.port))
}

@(private="file")
write :: proc(t:^testing.T,root,path,text:string,loc:=#caller_location) {
    full:=strings.concatenate({root,"/",path},context.temp_allocator)
    if dir,_:=os.split_path(full);dir!="" {os.make_directory_all(dir)}
    testing.expect(t,os.write_entire_file(full,transmute([]u8)text)==nil,loc=loc)
    old:=time.time_add(time.now(),-time.Hour)
    os.change_times(full,old,old)
}

@(private="file")
read :: proc(root,path:string) -> (text:string,ok:bool) {
    bytes,e:=os.read_entire_file(strings.concatenate({root,"/",path},context.temp_allocator),context.temp_allocator)
    return string(bytes),e==nil
}

@(private="file")
read_text :: proc(root,path:string) -> string {
    text,ok:=read(root,path)
    return ok?text:"<missing>"
}

// What the editor and the launcher do with a team, without a terminal: a
// project is published to main of an org on a server (the org names the
// repository and whether it is public), a second machine joins by an invite,
// pulls the repository into an empty folder and has the files of main. Its
// commit is not on the server until its backup sends it; the first then sees it as
// person@device and takes it once it fetched its files, while main stays
// where it was. Then its edit published to main reaches the first with an
// update. A publish from where main no longer is moves nothing, and with the
// server down a commit and an update onto what was pulled still work. A file
// named like a secret is what a public publish warns of.
@(test)
a_project_publishes_to_main_and_another_machine_pulls_it :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-team-flow")
    if folder=="" {return}
    sv:hub.Server
    if !server_open(t,&sv,folder) {return}
    stopped:=false
    defer if !stopped {hub.server_stop(&sv)}
    mac,pc:Team_Machine
    if !team_open(t,&mac,folder,"Ana") || !team_open(t,&pc,folder,"Ben") {return}
    defer team_close(&mac)
    defer team_close(&pc)
    root:=strings.concatenate({mac.folder,"/game"},context.temp_allocator)
    write(t,root,"project.mirai","{\"name\": \"Lighthouse\"}\n")
    write(t,root,"assets/readme.txt","the first version\n")
    write(t,root,"assets/other.txt","never touched\n")
    write(t,root,".env","TOKEN=1\n")
    p:Project
    if !testing.expect_value(t,project_create(&p,root,&mac.s),vcs.Error.None) {return}
    defer project_close(&p)
    org,oe:=remote.team_org_create(&mac.team,test_server(&sv),"studio",sv.operator)
    if !testing.expectf(t,oe==.None,"the org is made: %s",mac.team.why) {return}
    link,je:=project_join(&p,&mac.team,org,true)
    testing.expectf(t,je==.None,"the project joins the org: %s",mac.team.why)
    first,moved,pe:=publish(&p,&mac.team,BOOKMARK_DEFAULT,"first version",nil)
    if !testing.expectf(t,pe==.None,"publish: %v %s",pe,mac.team.why) {return}
    testing.expectf(t,moved.chunks>0 && moved.bytes>0 && strings.contains(publish_text("abc",BOOKMARK_DEFAULT,moved),"uploaded"),"the publish says what it uploaded: %v",moved)
    v:Org_View
    testing.expect_value(t,org_view(&mac.team,org,&v),vcs.Error.None)
    testing.expectf(t,len(v.repos)==1 && v.repos[0].name=="Lighthouse" && v.repos[0].public && v.repos[0].main!="" && v.repos[0].linked,"the repository is named as the project, public, on main: %v",v.repos)
    testing.expect_value(t,v.repos[0].main_state,Repo_Main_State.Here)
    testing.expectf(t,v.role=="admin" && len(v.members)==1 && v.members[0].you,"its maker is its admin: %v",v)
    secrets:=secret_paths(&p,first)
    testing.expect(t,len(secrets)==1 && secrets[0]==".env","a file named like a secret is told before a public publish")

    text,ie:=remote.team_invite(&mac.team,org,.Writer,"")
    testing.expectf(t,ie==.None,"the admin invites: %s",mac.team.why)
    testing.expect_value(t,org_view(&mac.team,org,&v),vcs.Error.None)
    testing.expect_value(t,len(v.invites),1)
    joined,ne:=remote.team_join(&pc.team,text)
    if !testing.expectf(t,ne==.None && joined==org,"join: %v %s",ne,pc.team.why) {return}
    _,again:=remote.team_join(&pc.team,text)
    testing.expect(t,again!=.None,"an invite admits one device once")
    testing.expect_value(t,org_view(&pc.team,org,&v),vcs.Error.None)
    testing.expectf(t,v.repos[0].main_state==.Unpublished && !v.repos[0].linked,"what the org lists shows before anything is pulled: %v",v.repos)
    testing.expect_value(t,orgs_sync(&pc.team),1)
    testing.expect_value(t,org_view(&pc.team,org,&v),vcs.Error.None)
    testing.expectf(t,v.repos[0].main_state==.Here && v.repos[0].size!=nil,"once read from the server, main's history is here: %v",v.repos)

    // Pull into an empty folder: the workspace, main and its files.
    clone_root:=strings.concatenate({pc.folder,"/Lighthouse"},context.temp_allocator)
    progress:remote.Progress
    pulled,ce:=project_pull_folder(&pc.s,&pc.team,clone_root,org,link.repo,nil,&progress)
    if !testing.expectf(t,ce==.None,"pull: %v %s",ce,pc.team.why) {return}
    testing.expectf(t,pulled.main==first && pulled.bytes>0,"the pull brought main: %v",pulled)
    testing.expect_value(t,read_text(clone_root,"assets/readme.txt"),"the first version\n")
    q:Project
    if !testing.expect_value(t,project_open(&q,clone_root,&pc.s),vcs.Error.None) {return}
    defer project_close(&q)

    // The second machine commits: the commit asks the server nothing, and is
    // what its backup then sends. Backed up, the first sees it by who and
    // where, fetches its files and takes it; main stays.
    write(t,clone_root,"assets/readme.txt","committed on the PC\n")
    committed,me:=commit(&q,&pc.team,"a commit",nil,nil)
    if !testing.expectf(t,me==.None,"commit: %s",pc.team.why) {return}
    testing.expect_value(t,orgs_sync(&mac.team),1)
    list:=make([dynamic]Shared_Bookmark,context.temp_allocator)
    repo_bookmarks(&mac.team,org,link.repo,&list)
    testing.expectf(t,len(list)==1,"a commit not backed up shows on no other machine: %v",list)
    to,pending,any:=backup_pending(&pc.s,&pc.team,clone_root)
    if !testing.expect(t,any && pending==committed && to.org==link.org && to.repo==link.repo,"the commit is what a backup sends") {return}
    sent,se:=backup(&pc.s,&pc.team,to,pending)
    if !testing.expectf(t,se==.None && sent.chunks>0,"backup: %v %s",se,pc.team.why) {return}
    _,_,any=backup_pending(&pc.s,&pc.team,clone_root)
    testing.expect(t,!any,"what the server holds is backed up once")
    testing.expect_value(t,orgs_sync(&mac.team),1)
    clear(&list)
    repo_bookmarks(&mac.team,org,link.repo,&list)
    seen:=false
    for b in list {seen||=b.name=="Ben@laptop" && b.by==pc.team.identity.key && b.target==committed && b.here}
    if !testing.expectf(t,seen,"the first machine sees the commit as Ben@laptop: %v",list) {return}
    main_target,_:=remote.team_bookmark(&mac.team,org,link.repo,BOOKMARK_DEFAULT)
    testing.expect(t,main_target==first,"a backup moves main on no machine")
    on,we:=revision_resolve(&p,&mac.team,"Ben@laptop")
    testing.expect(t,we==.None && on==committed,"the commit resolves by who and where")
    lacking,_:=remote.files_lacking(&mac.s,on,nil)
    testing.expectf(t,len(lacking)==1,"only its history came, the file it changed is on the server: %d",len(lacking))
    testing.expectf(t,fetch(&p,&mac.team,on)==.None,"fetch: %s",mac.team.why)
    new_change(&p.workspace,{on},"",nil)
    testing.expect_value(t,read_text(root,"assets/readme.txt"),"committed on the PC\n")

    // A lock says who holds a file before two edit it apart; its holder's
    // publish releases it.
    _,ke:=lock(&q,&pc.team,"assets/readme.txt")
    testing.expectf(t,ke==.None,"the writer locks a file: %s",pc.team.why)
    holder,he:=lock(&p,&mac.team,"assets/readme.txt")
    testing.expectf(t,he==.Locked && holder=="Ben@laptop" && strings.contains(mac.team.why,"Ben@laptop"),"the lock says who holds it: %v %q",he,mac.team.why)
    held:=make([dynamic]Lock_View,context.temp_allocator)
    testing.expect_value(t,locks(&p,&mac.team,&held),vcs.Error.None)
    testing.expectf(t,len(held)==1 && held[0].path=="assets/readme.txt" && !held[0].mine && held[0].holder=="Ben@laptop","the locks of the repository: %v",held)

    // The second machine publishes an edit; the first takes it with an update.
    write(t,clone_root,"assets/readme.txt","edited on the PC\n")
    second,_,pe2:=publish(&q,&pc.team,BOOKMARK_DEFAULT,"edit",nil)
    if !testing.expectf(t,pe2==.None,"the writer publishes: %s",pc.team.why) {return}
    clear(&held)
    testing.expect_value(t,locks(&p,&mac.team,&held),vcs.Error.None)
    testing.expect_value(t,len(held),0)
    state:=project_sync_state(&mac.s,&mac.team,root)
    testing.expectf(t,state.sync==.Synced || state.sync==.Ahead,"the first machine knows of no new main until it asks: %v",state)
    // A publish from where main no longer is moves nothing.
    write(t,root,"assets/mine.txt","the first machine's own\n")
    _,_,stale:=publish(&p,&mac.team,BOOKMARK_DEFAULT,"mine",nil)
    testing.expectf(t,stale==.Stale && strings.contains(mac.team.why,"mirai kai update"),"a publish behind main is refused, with what to do: %v %s",stale,mac.team.why)
    main_target,_=remote.team_bookmark(&mac.team,org,link.repo,BOOKMARK_DEFAULT)
    testing.expect(t,main_target==second,"main is where the second machine put it")
    state=project_sync_state(&mac.s,&mac.team,root)
    testing.expectf(t,sync_behind(state.sync) && !state.main_here,"main moved and its files are not here yet: %v",state)
    result,offline,ue:=update(&p,&mac.team,nil)
    testing.expectf(t,ue==.None && !offline && !result.up_to_date && result.conflicts==0,"update: %v %v %s",ue,result,mac.team.why)
    testing.expect_value(t,read_text(root,"assets/readme.txt"),"edited on the PC\n")
    testing.expect_value(t,read_text(root,"assets/mine.txt"),"the first machine's own\n")
    third,_,pe3:=publish(&p,&mac.team,BOOKMARK_DEFAULT,"mine",nil)
    testing.expectf(t,pe3==.None,"once main is taken, the publish goes: %s",mac.team.why)

    // With the server down the work goes on: a commit, and an update onto
    // what an earlier pull brought; its backup says why it waits.
    _,pl:=pull(&q,&pc.team)
    testing.expectf(t,pl==.None,"pull: %s",pc.team.why)
    hub.server_stop(&sv)
    stopped=true
    write(t,clone_root,"assets/offline.txt","made with no server\n")
    _,me=commit(&q,&pc.team,"offline",nil,nil)
    testing.expectf(t,me==.None,"a commit needs no server: %s",pc.team.why)
    result,offline,ue=update(&q,&pc.team,nil)
    testing.expectf(t,ue==.None && offline && !result.up_to_date,"an update onto what was pulled needs no server: %v %v %s",ue,result,pc.team.why)
    testing.expect_value(t,read_text(clone_root,"assets/mine.txt"),"the first machine's own\n")
    c,_:=vcs.change_get(&pc.s,result.revision,context.temp_allocator)
    testing.expect(t,slice.contains(c.parents,third),"the update is on main as pulled")
    to,pending,any=backup_pending(&pc.s,&pc.team,clone_root)
    testing.expect(t,any,"a commit made with no server waits for its backup")
    _,se=backup(&pc.s,&pc.team,to,pending)
    testing.expectf(t,se==.Unreachable && pc.team.why!="","a backup says the server does not answer: %v %s",se,pc.team.why)
}

// A project in no org says which repository it is and the command that links
// it: no org on the machine, an org that lists the repository without a link
// here, one that has another repository of its name, or orgs to add it to.
@(test)
a_project_in_no_org_says_how_to_link_it :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-link-why")
    if folder=="" {return}
    sv:hub.Server
    if !server_open(t,&sv,folder) {return}
    defer hub.server_stop(&sv)
    mac:Team_Machine
    if !team_open(t,&mac,folder,"Ana") {return}
    defer team_close(&mac)
    s,team:=&mac.s,&mac.team
    root:=strings.concatenate({mac.folder,"/game"},context.temp_allocator)
    write(t,root,"project.mirai","{\"name\": \"Lighthouse\"}\n")
    p:Project
    if !testing.expect_value(t,project_create(&p,root,s),vcs.Error.None) {return}
    defer project_close(&p)
    id:=p.workspace.repo.id
    repo:=hex(id[:])
    Case :: struct {setup:proc(t:^testing.T,team:^remote.Team,sv:^hub.Server,id:vcs.Repo_Id),says:[]string}
    cases:=[]Case{
        {nil,{repo,"this machine is in none","mirai kai org new"}},
        {proc(t:^testing.T,team:^remote.Team,sv:^hub.Server,id:vcs.Repo_Id) {remote.team_org_create(team,test_server(sv),"studio",sv.operator)},{repo,"mirai kai org add org --org studio "}},
        {proc(t:^testing.T,team:^remote.Team,sv:^hub.Server,id:vcs.Repo_Id) {
            org:=remote.team_org_ids(team)[0]
            testing.expect_value(t,remote.team_repo_set(team,org,{id=vcs.Repo_Id{1=1},name="Lighthouse"}),vcs.Error.None)
        },{repo,"another one","mirai kai pull studio"}},
        {proc(t:^testing.T,team:^remote.Team,sv:^hub.Server,id:vcs.Repo_Id) {
            org:=remote.team_org_ids(team)[0]
            testing.expect_value(t,remote.team_repo_remove(team,org,vcs.Repo_Id{1=1}),vcs.Error.None)
            testing.expect_value(t,remote.team_repo_set(team,org,{id=id,name="Lighthouse",public=true}),vcs.Error.None)
        },{repo,"org studio lists it","mirai kai org add public --org studio"}},
    }
    for c in cases {
        if c.setup!=nil {c.setup(t,team,&sv,id)}
        _,_,e:=publish(&p,team,BOOKMARK_DEFAULT,"",nil)
        testing.expect_value(t,e,vcs.Error.Missing)
        for text in c.says {testing.expectf(t,strings.contains(team.why,text),"%q says %q",team.why,text)}
    }
}

// A publish from a working copy that does not hold where main is now, which
// another workspace moved, is refused before anything closes, and goes once
// an update takes main.
@(test)
a_publish_that_would_drop_main_is_refused :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-publish-behind")
    if folder=="" {return}
    sv:hub.Server
    if !server_open(t,&sv,folder) {return}
    defer hub.server_stop(&sv)
    mac:Team_Machine
    if !team_open(t,&mac,folder,"Ana") {return}
    defer team_close(&mac)
    s,team:=&mac.s,&mac.team
    a_root:=strings.concatenate({mac.folder,"/a"},context.temp_allocator)
    b_root:=strings.concatenate({mac.folder,"/b"},context.temp_allocator)
    write(t,a_root,"project.mirai","{\"name\": \"Lighthouse\"}\n")
    write(t,a_root,"assets/a.txt","one\n")
    a,b:Project
    if !testing.expect_value(t,project_create(&a,a_root,s),vcs.Error.None) {return}
    defer project_close(&a)
    org,oe:=remote.team_org_create(team,test_server(&sv),"studio",sv.operator)
    if !testing.expectf(t,oe==.None,"the org is made: %s",team.why) {return}
    link,je:=project_join(&a,team,org,false)
    testing.expect_value(t,je,vcs.Error.None)
    if _,_,pe:=publish(&a,team,BOOKMARK_DEFAULT,"first",nil);!testing.expectf(t,pe==.None,"publish: %s",team.why) {return}
    if !testing.expectf(t,project_clone(&b,team,b_root,s,org,link.repo)==.None,"clone: %s",team.why) {return}
    defer project_close(&b)
    _,ce:=clone_checkout(&b,team)
    testing.expect_value(t,ce,vcs.Error.None)
    write(t,a_root,"assets/a.txt","two, from a\n")
    if _,_,pe:=publish(&a,team,BOOKMARK_DEFAULT,"second",nil);!testing.expectf(t,pe==.None,"publish: %s",team.why) {return}

    write(t,b_root,"assets/b.txt","b's own\n")
    _,_,pe:=publish(&b,team,BOOKMARK_DEFAULT,"from b",nil)
    testing.expect_value(t,pe,vcs.Error.Stale)
    testing.expectf(t,strings.contains(team.why,"mirai kai update"),"the refusal says how to fix it: %s",team.why)
    c,_:=vcs.change_get(s,vcs.repo_working(&b.workspace.repo),context.temp_allocator)
    testing.expect_value(t,c.description,"")
    _,ue:=update_from_main(&b,team,nil)
    testing.expectf(t,ue==.None,"update: %s",team.why)
    _,_,pe=publish(&b,team,BOOKMARK_DEFAULT,"from b",nil)
    testing.expectf(t,pe==.None,"once main is taken, the publish goes: %s",team.why)
    testing.expect_value(t,read_text(b_root,"assets/a.txt"),"two, from a\n")
}

// A change with a file in conflict is not published: the org's machines take
// what main names as it is.
@(test)
a_change_in_conflict_is_not_published :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-team-conflict")
    if folder=="" {return}
    sv:hub.Server
    if !server_open(t,&sv,folder) {return}
    defer hub.server_stop(&sv)
    mac:Team_Machine
    if !team_open(t,&mac,folder,"Ana") {return}
    defer team_close(&mac)
    root:=strings.concatenate({mac.folder,"/game"},context.temp_allocator)
    write(t,root,"project.mirai","{\"name\": \"Lighthouse\"}\n")
    write(t,root,"a.txt","base\n")
    p:Project
    if !testing.expect_value(t,project_create(&p,root,&mac.s),vcs.Error.None) {return}
    defer project_close(&p)
    org,oe:=remote.team_org_create(&mac.team,test_server(&sv),"studio",sv.operator)
    if !testing.expectf(t,oe==.None,"the org is made: %s",mac.team.why) {return}
    project_join(&p,&mac.team,org,false)
    w:=&p.workspace
    base_change,_:=new_change(w,nil,"base",nil)
    sides:[2]vcs.Revision
    for text,k in ([2]string{"ours\n","theirs\n"}) {
        new_change(w,{base_change},"",nil)
        write(t,root,"a.txt",text)
        sides[k],_=new_change(w,nil,"",nil,closing=text)
        sides[k],_=revision_find(w,"@-")
    }
    _,me:=new_change(w,sides[:],"",nil)
    testing.expect_value(t,me,vcs.Error.None)
    _,_,pe:=publish(&p,&mac.team,BOOKMARK_DEFAULT,"merge",nil)
    testing.expectf(t,pe==.Invalid_Argument && strings.contains(mac.team.why,"conflict"),"refused: %v %s",pe,mac.team.why)
    _,published:=remote.team_bookmark(&mac.team,org,p.workspace.repo.id,BOOKMARK_DEFAULT)
    testing.expect(t,!published,"main names nothing")
}

// The checkout of a plugin from git the manifest names is git's, as the
// project's .gitignore says: a workspace over the project tracks the
// project's own plugins and never that checkout, which each machine makes.
@(test)
a_workspace_leaves_out_the_checkouts_of_plugins_from_git :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-git-plugins")
    if folder=="" {return}
    mac:Team_Machine
    if !team_open(t,&mac,folder,"Ana") {return}
    defer team_close(&mac)
    root:=strings.concatenate({mac.folder,"/game"},context.temp_allocator)
    m:=project.manifest_default("Game")
    base.text_set(m.sources[0].name[:],"unreal")
    base.text_set(m.sources[0].url[:],"https://example.com/unreal.git")
    base.text_set(m.sources[0].commit[:],"e0509415e4a0e0509415e4a0e0509415e4a0e050")
    write(t,root,project.PROJECT_FILE,project.manifest_text(&m,context.temp_allocator))
    write(t,root,"assets/readme.txt","the game\n")
    write(t,root,"plugins/unreal/plugin.mirai","{\"name\": \"unreal\"}\n")
    write(t,root,"plugins/unreal/runtime/unreal.odin","package unreal\n")
    write(t,root,"plugins/unreal_tools/plugin.mirai","{\"name\": \"unreal_tools\"}\n")
    write(t,root,"plugins/mine/plugin.mirai","{\"name\": \"mine\"}\n")
    p:Project
    if !testing.expect_value(t,project_create(&p,root,&mac.s),vcs.Error.None) {return}
    defer project_close(&p)
    w:=&p.workspace
    c,ce:=vcs.change_get(w.repo.s,vcs.repo_working(&w.repo),context.temp_allocator)
    if !testing.expect_value(t,ce,vcs.Error.None) {return}
    files:=make([dynamic]vcs.File,context.temp_allocator)
    testing.expect_value(t,vcs.tree_files(w.repo.s,c.tree,&files,context.temp_allocator),vcs.Error.None)
    paths:=make([dynamic]string,context.temp_allocator)
    for f in files {append(&paths,f.path)}
    testing.expectf(t,slice.equal(paths[:],[]string{"assets/readme.txt","plugins/mine/plugin.mirai","plugins/unreal_tools/plugin.mirai","project.mirai"}),"the checkout of unreal is left out: %v",paths)
    testing.expect(t,!tracked_path(&p.tracked,"plugins/unreal") && !tracked_path(&p.tracked,"plugins/unreal/runtime/unreal.odin"))
    testing.expect(t,tracked_path(&p.tracked,"plugins") && tracked_path(&p.tracked,"plugins/mine/plugin.mirai"))
}

// A workspace the org's main moved past is told so without its lock, and an
// update takes main into it: its local change and its edit not committed stay,
// a file both sides changed apart becomes a conflict value, main's edits
// arrive, and a workspace with nothing of its own goes onto main as it is.
@(test)
a_workspace_behind_main_updates_and_keeps_its_work :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-team-update")
    if folder=="" {return}
    sv:hub.Server
    if !server_open(t,&sv,folder) {return}
    defer hub.server_stop(&sv)
    mac:Team_Machine
    if !team_open(t,&mac,folder,"Ana") {return}
    defer team_close(&mac)
    a_root:=strings.concatenate({mac.folder,"/a"},context.temp_allocator)
    write(t,a_root,"project.mirai","{\"name\": \"Lighthouse\"}\n")
    write(t,a_root,"assets/shared.txt","one\ntwo\nthree\n")
    write(t,a_root,"assets/clash.txt","base\n")
    a:Project
    if !testing.expect_value(t,project_create(&a,a_root,&mac.s),vcs.Error.None) {return}
    defer project_close(&a)
    org,oe:=remote.team_org_create(&mac.team,test_server(&sv),"studio",sv.operator)
    if !testing.expectf(t,oe==.None,"the org is made: %s",mac.team.why) {return}
    link,je:=project_join(&a,&mac.team,org,false)
    testing.expect_value(t,je,vcs.Error.None)
    _,_,pe:=publish(&a,&mac.team,BOOKMARK_DEFAULT,"first",nil)
    if !testing.expectf(t,pe==.None,"publish: %s",mac.team.why) {return}

    // Two more workspaces of the repository on main: b works on it, c does not.
    pulled :: proc(t:^testing.T,mac:^Team_Machine,root:string,org:vcs.Org_Id,repo:vcs.Repo_Id) -> bool {
        q:Project
        if !testing.expectf(t,project_clone(&q,&mac.team,root,&mac.s,org,repo)==.None,"clone: %s",mac.team.why) {return false}
        defer project_close(&q)
        _,e:=clone_checkout(&q,&mac.team)
        return testing.expectf(t,e==.None,"checkout: %s",mac.team.why)
    }
    b_root:=strings.concatenate({mac.folder,"/b"},context.temp_allocator)
    c_root:=strings.concatenate({mac.folder,"/c"},context.temp_allocator)
    if !pulled(t,&mac,b_root,org,link.repo) || !pulled(t,&mac,c_root,org,link.repo) {return}
    b:Project
    if !testing.expect_value(t,project_open(&b,b_root,&mac.s),vcs.Error.None) {return}
    write(t,b_root,"assets/local.txt","committed here\n")
    _,ne:=new_change(&b.workspace,nil,"",nil,closing="local commit")
    testing.expect_value(t,ne,vcs.Error.None)
    write(t,b_root,"assets/edit.txt","not committed\n")
    write(t,b_root,"assets/clash.txt","ours, on b\n")
    _,se:=snapshot(&b.workspace)
    testing.expect_value(t,se,vcs.Error.None)
    project_close(&b)

    state:=project_sync_state(&mac.s,&mac.team,b_root)
    testing.expectf(t,state.sync==.Ahead,"b is ahead of main and not behind it: %v",state)
    state=project_sync_state(&mac.s,&mac.team,c_root)
    testing.expectf(t,state.sync==.Synced,"c is on main: %v",state)

    write(t,a_root,"assets/shared.txt","one\ntwo\nthree\nfour\n")
    write(t,a_root,"assets/clash.txt","theirs, on a\n")
    _,_,pe=publish(&a,&mac.team,BOOKMARK_DEFAULT,"second",nil)
    if !testing.expectf(t,pe==.None,"publish: %s",mac.team.why) {return}

    state=project_sync_state(&mac.s,&mac.team,b_root)
    testing.expectf(t,state.sync==.Diverged && state.main_here,"b is behind main and still has its own: %v",state)
    state=project_sync_state(&mac.s,&mac.team,c_root)
    testing.expectf(t,state.sync==.Behind && state.main_here,"c is only behind main: %v",state)

    result,ue:=project_update_folder(&mac.s,&mac.team,b_root)
    if !testing.expectf(t,ue==.None,"update: %v %s",ue,mac.team.why) {return}
    testing.expectf(t,!result.up_to_date && result.conflicts==1,"the file both changed is the one conflict: %v",result)
    expect_text :: proc(t:^testing.T,root,path,want:string,loc:=#caller_location) {
        text,ok:=read(root,path)
        testing.expectf(t,ok && text==want,"%s holds %q, not %q",path,text,want,loc=loc)
    }
    expect_text(t,b_root,"assets/shared.txt","one\ntwo\nthree\nfour\n")
    expect_text(t,b_root,"assets/local.txt","committed here\n")
    expect_text(t,b_root,"assets/edit.txt","not committed\n")
    clash,_:=read(b_root,"assets/clash.txt")
    testing.expectf(t,strings.contains(clash,"ours, on b") && strings.contains(clash,"theirs, on a"),"the conflict keeps both sides: %q",clash)
    if testing.expect_value(t,project_open(&b,b_root,&mac.s),vcs.Error.None) {
        rows:=make([dynamic]Log_Row,context.temp_allocator)
        testing.expect_value(t,log(&b.workspace,0,&rows),vcs.Error.None)
        described:=make([dynamic]string,context.temp_allocator)
        for row in rows {append(&described,row.change.description)}
        testing.expectf(t,slice.contains(described[:],"local commit") && slice.contains(described[:],"second"),"the local commit and main are both in the history: %v",described)
        project_close(&b)
    }
    state=project_sync_state(&mac.s,&mac.team,b_root)
    testing.expectf(t,state.sync==.Ahead && state.conflicts==1,"b holds main now, has its own still and a conflict: %v",state)
    result,ue=project_update_folder(&mac.s,&mac.team,b_root)
    testing.expectf(t,ue==.None && result.up_to_date,"a second update has nothing to take: %v %v",ue,result)

    result,ue=project_update_folder(&mac.s,&mac.team,c_root)
    testing.expectf(t,ue==.None && !result.up_to_date && result.conflicts==0,"c updates cleanly: %v %v %s",ue,result,mac.team.why)
    expect_text(t,c_root,"assets/clash.txt","theirs, on a\n")
    state=project_sync_state(&mac.s,&mac.team,c_root)
    testing.expectf(t,state.sync==.Synced,"c is on main again, synced: %v",state)
}

// A working copy whose edits are what main took since is main once updated:
// the update is on main alone, not a merge, and nothing is left to publish.
// A merge of the working copy and main whose files are main's, with nothing
// described, is synced too.
@(test)
an_update_to_what_main_holds_is_main :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-team-update-same")
    if folder=="" {return}
    sv:hub.Server
    if !server_open(t,&sv,folder) {return}
    defer hub.server_stop(&sv)
    mac:Team_Machine
    if !team_open(t,&mac,folder,"Ana") {return}
    defer team_close(&mac)
    a_root:=strings.concatenate({mac.folder,"/a"},context.temp_allocator)
    write(t,a_root,"project.mirai","{\"name\": \"Lighthouse\"}\n")
    write(t,a_root,"assets/shared.txt","one\n")
    a:Project
    if !testing.expect_value(t,project_create(&a,a_root,&mac.s),vcs.Error.None) {return}
    defer project_close(&a)
    org,oe:=remote.team_org_create(&mac.team,test_server(&sv),"studio",sv.operator)
    if !testing.expectf(t,oe==.None,"the org is made: %s",mac.team.why) {return}
    link,_:=project_join(&a,&mac.team,org,false)
    _,_,pe:=publish(&a,&mac.team,BOOKMARK_DEFAULT,"first",nil)
    if !testing.expectf(t,pe==.None,"publish: %s",mac.team.why) {return}
    roots:[2]string
    for name,k in ([2]string{"b","c"}) {
        roots[k]=strings.concatenate({mac.folder,"/",name},context.temp_allocator)
        q:Project
        if !testing.expectf(t,project_clone(&q,&mac.team,roots[k],&mac.s,org,link.repo)==.None,"clone: %s",mac.team.why) {return}
        _,ce:=clone_checkout(&q,&mac.team)
        testing.expectf(t,ce==.None,"checkout: %s",mac.team.why)
        // The same edit main takes next, not committed.
        write(t,roots[k],"assets/shared.txt","one\ntwo\n")
        _,se:=snapshot(&q.workspace)
        testing.expect_value(t,se,vcs.Error.None)
        project_close(&q)
    }
    write(t,a_root,"assets/shared.txt","one\ntwo\n")
    second,_,se:=publish(&a,&mac.team,BOOKMARK_DEFAULT,"second",nil)
    if !testing.expectf(t,se==.None,"publish: %s",mac.team.why) {return}
    state:=project_sync_state(&mac.s,&mac.team,roots[0])
    testing.expectf(t,state.sync==.Diverged,"b has its edit and lacks main: %v",state)
    result,ue:=project_update_folder(&mac.s,&mac.team,roots[0])
    if !testing.expectf(t,ue==.None,"update: %v %s",ue,mac.team.why) {return}
    testing.expectf(t,!result.up_to_date && result.conflicts==0,"b updates cleanly: %v",result)
    c,_:=vcs.change_get(&mac.s,result.revision,context.temp_allocator)
    testing.expectf(t,len(c.parents)==1 && c.parents[0]==second,"the update is on main alone: %v",c.parents)
    state=project_sync_state(&mac.s,&mac.team,roots[0])
    testing.expectf(t,state.sync==.Synced && state.conflicts==0,"b is main, nothing to publish: %v",state)

    // A merge made before updates collapsed: its files are main's.
    q:Project
    if !testing.expect_value(t,project_open(&q,roots[1],&mac.s),vcs.Error.None) {return}
    working:=vcs.repo_working(&q.workspace.repo)
    _,me:=new_change(&q.workspace,{working,second},"",nil)
    testing.expect_value(t,me,vcs.Error.None)
    project_close(&q)
    state=project_sync_state(&mac.s,&mac.team,roots[1])
    testing.expectf(t,state.sync==.Synced,"a merge holding main's files alone is synced: %v",state)
}

// A build machine that is in no org takes from an org's cache with a token
// of it, and gives to it only when the token says so.
@(test)
a_build_machine_bears_a_token_of_the_orgs_cache :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-team-token")
    if folder=="" {return}
    sv:hub.Server
    if !server_open(t,&sv,folder,400*time.Millisecond) {return}
    defer hub.server_stop(&sv)
    mac,ci:Team_Machine
    if !team_open(t,&mac,folder,"Ana") || !team_open(t,&ci,folder,"CI") {return}
    defer team_close(&mac)
    defer team_close(&ci)
    org,oe:=remote.team_org_create(&mac.team,test_server(&sv),"studio",sv.operator)
    if !testing.expectf(t,oe==.None,"the org is made: %s",mac.team.why) {return}
    key:=store.address_of_bytes(transmute([]u8)string("a key"))
    output,_:=store.put(&mac.s,transmute([]u8)string("what the key builds"))
    store.commit(&mac.s)
    member:kcache.Client
    kcache.client_open(&member,&mac.team,org)
    defer kcache.client_close(&member)
    testing.expect(t,kcache.give(&member,&mac.s,key,output),"a member gives the output")
    Case :: struct {scopes:authority.Scopes,takes,gives:bool}
    for c in ([]Case{{{.Cache_Read},true,false},{{.Cache_Write},true,true}}) {
        se:remote.Session
        if !testing.expect_value(t,remote.team_connect(&mac.team,org,&se),vcs.Error.None) {return}
        secret,te:=remote.token_make(&se,org,c.scopes,"ci",3600)
        remote.session_close(&se)
        testing.expect_value(t,te,vcs.Error.None)
        _,server,_:=remote.team_org(&mac.team,org)
        bearer:kcache.Client
        if !testing.expect(t,kcache.client_open_token(&bearer,&ci.team,remote.invite_text(server,org,secret,remote.TOKEN_MARK)),"the token reads") {return}
        outputs:[1]store.Hash
        took:=kcache.fetch(&bearer,&ci.s,{key},outputs[:])
        testing.expectf(t,took==c.takes && (outputs[0]==output)==c.takes,"%v takes: %v %v",c.scopes,took,outputs[0]==output)
        other:=store.address_of_bytes(transmute([]u8)string("another key"))
        testing.expectf(t,kcache.give(&bearer,&ci.s,other,output)==c.gives,"%v gives",c.scopes)
        kcache.client_close(&bearer)
    }
    // The server let the member's idle session go: its next request dials again.
    time.sleep(1200*time.Millisecond)
    again:[1]store.Hash
    testing.expect(t,kcache.fetch(&member,&mac.s,{key},again[:]) && again[0]==output,"a client asks again after its session idled out")
    testing.expect(t,!kcache.client_open_token(&member,&ci.team,"kai7notatoken"),"an invite is no token")
}
