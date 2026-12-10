package kai_assets

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import "core:unicode/utf8"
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
// person@device and switches to it, which brings its files, while main stays
// where it was. Then its edit published to main reaches the first with a
// pull. A publish from where main no longer is moves nothing, and with the
// server down a commit and a pull of what an earlier one brought still work.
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
    p:Project
    if !testing.expect_value(t,project_create(&p,root,&mac.s),vcs.Error.None) {return}
    defer project_close(&p)
    org,oe:=remote.team_org_create(&mac.team,test_server(&sv),"studio",sv.operator)
    if !testing.expectf(t,oe==.None,"the org is made: %s",mac.team.why) {return}
    link,je:=project_join(&p,&mac.team,org,.Public)
    testing.expectf(t,je==.None,"the project joins the org: %s",mac.team.why)
    first,moved,pe:=publish(&p,&mac.team,{closing="first version"},nil)
    if !testing.expectf(t,pe==.None,"publish: %v %s",pe,mac.team.why) {return}
    testing.expectf(t,moved.chunks>0 && moved.bytes>0 && strings.contains(publish_text("abc",vcs.BOOKMARK_DEFAULT,moved),"uploaded"),"the publish says what it uploaded: %v",moved)
    v:Org_View
    testing.expect_value(t,org_view(&mac.team,org,&v),vcs.Error.None)
    testing.expectf(t,len(v.repos)==1 && v.repos[0].name=="Lighthouse" && v.repos[0].access==.Public && v.repos[0].main!="" && v.repos[0].linked,"the repository is named as the project, public, on main: %v",v.repos)
    testing.expect_value(t,v.repos[0].main_state,Repo_Main_State.Here)
    testing.expectf(t,v.role=="admin" && len(v.members)==1 && v.members[0].you,"its maker is its admin: %v",v)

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
    pulled,ce:=project_clone_folder(&pc.s,&pc.team,clone_root,org,link.repo,nil,&progress)
    if !testing.expectf(t,ce==.None,"pull: %v %s",ce,pc.team.why) {return}
    testing.expectf(t,pulled.bytes>0 && !pulled.up_to_date && !pulled.offline && pulled.conflicts==0,"the pull brought main: %v",pulled)
    if made,me:=vcs.change_get(&pc.s,pulled.revision,context.temp_allocator);testing.expect_value(t,me,vcs.Error.None) {
        testing.expectf(t,len(made.parents)==1 && made.parents[0]==first,"the new workspace stands on main alone: %v",made.parents)
    }
    testing.expect_value(t,read_text(clone_root,"assets/readme.txt"),"the first version\n")
    // A folder that is a workspace of its own takes no repository: nothing is linked to it or merged into it.
    stray_root:=strings.concatenate({pc.folder,"/stray"},context.temp_allocator)
    write(t,stray_root,"project.mirai","{\"name\": \"Stray\"}\n")
    stray:Project
    testing.expect_value(t,project_create(&stray,stray_root,&pc.s),vcs.Error.None)
    stray_repo:=stray.workspace.repo.id
    project_close(&stray)
    _,xe:=project_clone_folder(&pc.s,&pc.team,stray_root,org,link.repo)
    _,stray_linked:=remote.team_link_of(&pc.team,stray_repo)
    testing.expectf(t,xe==.Invalid_Argument && strings.contains(pc.team.why,"a workspace already") && !stray_linked && read_text(stray_root,"assets/readme.txt")=="<missing>","a pull into a workspace of another history is refused: %v %s",xe,pc.team.why)
    q:Project
    if !testing.expect_value(t,project_open(&q,clone_root,&pc.s),vcs.Error.None) {return}
    defer project_close(&q)

    // The second machine commits: the commit asks the server nothing, and is
    // what its backup then sends. Backed up, the first sees it by who and
    // where, and a switch to it brings its files; main stays.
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
    main_target,_:=remote.team_bookmark(&mac.team,org,link.repo,vcs.BOOKMARK_DEFAULT)
    testing.expect(t,main_target==first,"a backup moves main on no machine")
    on,we:=revision_resolve(&p,&mac.team,"Ben@laptop")
    testing.expect(t,we==.None && on==committed,"the commit resolves by who and where")
    lacking,_:=remote.files_lacking(&mac.s,on,nil)
    testing.expectf(t,len(lacking)==1,"only its history came, the file it changed is on the server: %d",len(lacking))
    _,sw:=switch_to(&p,&mac.team,{on},"",nil)
    testing.expectf(t,sw==.None,"a switch brings the files it lacks by itself: %s",mac.team.why)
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

    // The second machine publishes an edit; the first takes it with a pull.
    write(t,clone_root,"assets/readme.txt","edited on the PC\n")
    second,_,pe2:=publish(&q,&pc.team,{closing="edit"},nil)
    if !testing.expectf(t,pe2==.None,"the writer publishes: %s",pc.team.why) {return}
    clear(&held)
    testing.expect_value(t,locks(&p,&mac.team,&held),vcs.Error.None)
    testing.expect_value(t,len(held),0)
    state:=project_sync_state(&mac.s,&mac.team,root)
    testing.expectf(t,state.sync==.Synced || state.sync==.Ahead,"the first machine knows of no new main until it asks: %v",state)
    // A publish from where main no longer is moves nothing.
    write(t,root,"assets/mine.txt","the first machine's own\n")
    _,_,stale:=publish(&p,&mac.team,{closing="mine"},nil)
    testing.expectf(t,stale==.Stale && strings.contains(mac.team.why,"mirai kai pull"),"a publish behind main is refused, with what to do: %v %s",stale,mac.team.why)
    main_target,_=remote.team_bookmark(&mac.team,org,link.repo,vcs.BOOKMARK_DEFAULT)
    testing.expect(t,main_target==second,"main is where the second machine put it")
    state=project_sync_state(&mac.s,&mac.team,root)
    testing.expectf(t,sync_behind(state.sync) && !state.main_here,"main moved and its files are not here yet: %v",state)
    result,ue:=pull(&p,&mac.team,"",nil)
    testing.expectf(t,ue==.None && !result.offline && !result.up_to_date && result.conflicts==0,"pull: %v %v %s",ue,result,mac.team.why)
    testing.expect_value(t,read_text(root,"assets/readme.txt"),"edited on the PC\n")
    testing.expect_value(t,read_text(root,"assets/mine.txt"),"the first machine's own\n")
    third,_,pe3:=publish(&p,&mac.team,{closing="mine"},nil)
    testing.expectf(t,pe3==.None,"once main is taken, the publish goes: %s",mac.team.why)

    // With the server down the work goes on: a commit, and a pull of
    // what an earlier pull brought; its backup says why it waits.
    _,pl:=pull(&q,&pc.team,"",nil)
    testing.expectf(t,pl==.None,"pull: %s",pc.team.why)
    hub.server_stop(&sv)
    stopped=true
    write(t,clone_root,"assets/offline.txt","made with no server\n")
    _,me=commit(&q,&pc.team,"offline",nil,nil)
    testing.expectf(t,me==.None,"a commit needs no server: %s",pc.team.why)
    result,ue=pull(&q,&pc.team,"",nil)
    testing.expectf(t,ue==.None && result.offline && result.up_to_date,"a pull of what an earlier one brought needs no server: %v %v %s",ue,result,pc.team.why)
    testing.expect_value(t,read_text(clone_root,"assets/mine.txt"),"the first machine's own\n")
    c,_:=vcs.change_get(&pc.s,result.revision,context.temp_allocator)
    testing.expect(t,slice.contains(c.parents,third) || reaches(&pc.s,c.parents,third),"the working copy holds main as pulled")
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
        {proc(t:^testing.T,team:^remote.Team,sv:^hub.Server,id:vcs.Repo_Id) {remote.team_org_create(team,test_server(sv),"studio",sv.operator)},{repo,"mirai kai publish --org studio "}},
        {proc(t:^testing.T,team:^remote.Team,sv:^hub.Server,id:vcs.Repo_Id) {
            org:=remote.team_org_ids(team)[0]
            testing.expect_value(t,remote.team_repo_set(team,org,{id=vcs.Repo_Id{1=1},name="Lighthouse"}),vcs.Error.None)
        },{repo,"another one","mirai kai pull studio"}},
        {proc(t:^testing.T,team:^remote.Team,sv:^hub.Server,id:vcs.Repo_Id) {
            org:=remote.team_org_ids(team)[0]
            testing.expect_value(t,remote.team_repo_remove(team,org,vcs.Repo_Id{1=1}),vcs.Error.None)
            testing.expect_value(t,remote.team_repo_set(team,org,{id=id,name="Lighthouse",access=.Public}),vcs.Error.None)
        },{repo,"org studio lists it","mirai kai publish --org studio --access public"}},
    }
    for c in cases {
        if c.setup!=nil {c.setup(t,team,&sv,id)}
        view:=p.workspace.repo.view_address
        _,_,e:=publish(&p,team,{},nil)
        testing.expect_value(t,e,vcs.Error.Missing)
        testing.expect(t,p.workspace.repo.view_address==view,"a publish that is refused leaves the working change as it was")
        for text in c.says {testing.expectf(t,strings.contains(team.why,text),"%q says %q",team.why,text)}
    }
}

// A publish from a working copy that does not hold where main is now, which
// another workspace moved, is refused before anything closes, and goes once
// a pull takes main.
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
    link,je:=project_join(&a,team,org,.Org)
    testing.expect_value(t,je,vcs.Error.None)
    if _,_,pe:=publish(&a,team,{closing="first"},nil);!testing.expectf(t,pe==.None,"publish: %s",team.why) {return}
    if !testing.expectf(t,project_clone(&b,team,b_root,s,org,link.repo)==.None,"clone: %s",team.why) {return}
    defer project_close(&b)
    _,ce:=pull(&b,team,"",nil)
    testing.expect_value(t,ce,vcs.Error.None)
    write(t,a_root,"assets/a.txt","two, from a\n")
    if _,_,pe:=publish(&a,team,{closing="second"},nil);!testing.expectf(t,pe==.None,"publish: %s",team.why) {return}

    write(t,b_root,"assets/b.txt","b's own\n")
    _,_,pe:=publish(&b,team,{closing="from b"},nil)
    testing.expect_value(t,pe,vcs.Error.Stale)
    testing.expectf(t,strings.contains(team.why,"mirai kai pull"),"the refusal says how to fix it: %s",team.why)
    c,_:=vcs.change_get(s,vcs.repo_working(&b.workspace.repo),context.temp_allocator)
    testing.expect_value(t,c.description,"")
    _,ue:=pull(&b,team,"",nil)
    testing.expectf(t,ue==.None,"pull: %s",team.why)
    _,_,pe=publish(&b,team,{closing="from b"},nil)
    testing.expectf(t,pe==.None,"once main is taken, the publish goes: %s",team.why)
    testing.expect_value(t,read_text(b_root,"assets/a.txt"),"two, from a\n")

    // Another bookmark the same way, and its retry pulls that bookmark: main stays where it was.
    main,_:=remote.team_bookmark(team,org,link.repo,vcs.BOOKMARK_DEFAULT)
    write(t,a_root,"assets/side.txt","a's side\n")
    _,_,pe=publish(&a,team,{name="side",closing="side from a"},nil)
    testing.expectf(t,pe==.None,"a publishes side: %s",team.why)
    write(t,b_root,"assets/b2.txt","b again\n")
    _,_,pe=publish(&b,team,{name="side",closing="side from b"},nil)
    testing.expectf(t,pe==.Stale && strings.contains(team.why,"side is at"),"a publish behind side is refused: %v %s",pe,team.why)
    published,_,re:=publish(&b,team,{name="side",closing="side from b",retry=true},nil)
    side,_:=remote.team_bookmark(team,org,link.repo,"side")
    still,_:=remote.team_bookmark(team,org,link.repo,vcs.BOOKMARK_DEFAULT)
    testing.expectf(t,re==.None && side==published && still==main,"the retry takes side and publishes it: %v %s",re,team.why)
    testing.expect_value(t,read_text(b_root,"assets/side.txt"),"a's side\n")
}

// Main goes back by going forward: a revert publishes over where main is a
// new change with the files of a place the journal lists, the working copy
// stays as it was until a pull takes it, and another revert takes main to
// what it left. A change main was never at is no place to revert to; the
// journal names each move, newest first, and the org's log has them.
@(test)
a_revert_takes_main_back_in_a_new_change :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-revert")
    if folder=="" {return}
    sv:hub.Server
    if !server_open(t,&sv,folder) {return}
    defer hub.server_stop(&sv)
    mac:Team_Machine
    if !team_open(t,&mac,folder,"Ana") {return}
    defer team_close(&mac)
    s,team:=&mac.s,&mac.team
    root:=strings.concatenate({mac.folder,"/a"},context.temp_allocator)
    write(t,root,"project.mirai","{\"name\": \"Lighthouse\"}\n")
    a:Project
    if !testing.expect_value(t,project_create(&a,root,s),vcs.Error.None) {return}
    defer project_close(&a)
    org,oe:=remote.team_org_create(team,test_server(&sv),"studio",sv.operator)
    if !testing.expectf(t,oe==.None,"the org is made: %s",team.why) {return}
    link,je:=project_join(&a,team,org,.Org)
    testing.expect_value(t,je,vcs.Error.None)
    published:[3]vcs.Revision
    for text,i in ([]string{"one","two","three"}) {
        write(t,root,"assets/a.txt",text)
        e:vcs.Error
        if published[i],_,e=publish(&a,team,{closing=text},nil);!testing.expectf(t,e==.None,"publish: %s",team.why) {return}
    }
    list:=make([dynamic]Move_View,context.temp_allocator)
    testing.expect_value(t,moves(&a,team,"",&list),vcs.Error.None)
    if !testing.expect_value(t,len(list),3) {return}
    testing.expect(t,list[0].description=="three" && list[0].why==.Publish && list[0].by=="Ana@laptop" && list[0].from==list[1].change && list[2].why==.Create && list[2].from=="" && list[2].description=="one")

    place,fe:=revision_resolve(&a,team,list[1].change)
    testing.expect(t,fe==.None && place==published[1])
    back,_,re:=revert(&a,team,"",place)
    if !testing.expectf(t,re==.None,"revert: %s",team.why) {return}
    main,_:=remote.team_bookmark(team,org,link.repo,vcs.BOOKMARK_DEFAULT)
    c,_:=vcs.change_get(s,back,context.temp_allocator)
    two,_:=vcs.change_get(s,published[1],context.temp_allocator)
    testing.expect(t,main==back && c.tree==two.tree && len(c.parents)==1 && c.parents[0]==published[2] && strings.has_prefix(c.description,"Revert main to "))
    testing.expect_value(t,read_text(root,"assets/a.txt"),"three")
    _,pe:=pull(&a,team,"",nil)
    testing.expectf(t,pe==.None,"pull: %s",team.why)
    testing.expect_value(t,read_text(root,"assets/a.txt"),"two")

    // A change main was never at is no place to go back to.
    write(t,root,"assets/a.txt","never published")
    _,ce:=commit(&a,team,"mine",nil,nil)
    testing.expect_value(t,ce,vcs.Error.None)
    mine,_:=revision_resolve(&a,team,"@-")
    _,_,re=revert(&a,team,"",mine)
    testing.expectf(t,re==.Invalid_Argument && strings.contains(team.why,"mirai kai log --moves"),"%v %s",re,team.why)
    _,_,re=revert(&a,team,"nowhere",place)
    testing.expect_value(t,re,vcs.Error.Missing)
    // Another revert takes main to what the first left.
    forth,_,fre:=revert(&a,team,"",published[2])
    testing.expectf(t,fre==.None,"revert: %s",team.why)
    main,_=remote.team_bookmark(team,org,link.repo,vcs.BOOKMARK_DEFAULT)
    testing.expect_value(t,main,forth)
    clear(&list)
    testing.expect_value(t,moves(&a,team,vcs.BOOKMARK_DEFAULT,&list),vcs.Error.None)
    testing.expect(t,len(list)==5 && list[0].why==.Revert && list[1].why==.Revert && list[2].why==.Publish)
    log:=make([dynamic]Audit_View,context.temp_allocator)
    testing.expectf(t,audit(team,org,2,&log)==.None,"audit: %s",team.why)
    testing.expect(t,len(log)==2 && log[1].by=="Ana@laptop" && log[1].repository=="Lighthouse" && log[1].what==fmt.tprintf("bookmark main moved from %s to %s: revert",list[1].change,list[0].change) && log[1].at>=log[0].at)
    clear(&list)
    testing.expect(t,moves(&a,team,"side",&list)==.None && len(list)==0)
}

// A publish that is refused leaves the repository as it was, whatever refuses
// it: main moved past the working copy, a file in conflict, or the server.
// No operation is written, so a redo has nothing to do again, the working
// change stays open and main stays where it was. One cut after the server
// moved main and before this machine's operation is closed by the next pull,
// with no conflict and no file lost. The publish that goes is one operation,
// which an undo takes back and a redo does again.
@(test)
a_publish_that_is_refused_leaves_the_working_change_as_it_was :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-publish-refused")
    if folder=="" {return}
    sv:hub.Server
    if !server_open(t,&sv,folder) {return}
    defer hub.server_stop(&sv)
    mac,pc:Team_Machine
    if !team_open(t,&mac,folder,"Ana") || !team_open(t,&pc,folder,"Ben") {return}
    defer team_close(&mac)
    defer team_close(&pc)
    Env :: struct {mac,pc:^Team_Machine,p,q:^Project,root,clone_root:string,org:vcs.Org_Id}
    x:=Env{mac=&mac,pc=&pc}
    x.root=strings.concatenate({mac.folder,"/game"},context.temp_allocator)
    x.clone_root=strings.concatenate({pc.folder,"/game"},context.temp_allocator)
    write(t,x.root,"project.mirai","{\"name\": \"Lighthouse\"}\n")
    write(t,x.root,"a.txt","base\n")
    p,q:Project
    x.p,x.q=&p,&q
    if !testing.expect_value(t,project_create(&p,x.root,&mac.s),vcs.Error.None) {return}
    defer project_close(&p)
    oe:vcs.Error
    x.org,oe=remote.team_org_create(&mac.team,test_server(&sv),"studio",sv.operator)
    if !testing.expectf(t,oe==.None,"the org is made: %s",mac.team.why) {return}
    if _,_,pe:=publish(&p,&mac.team,{closing="first",join=true,org=x.org},nil);!testing.expectf(t,pe==.None,"publish: %s",mac.team.why) {return}
    invite,_:=remote.team_invite(&mac.team,x.org,.Writer,"")
    if _,je:=remote.team_join(&pc.team,invite);!testing.expectf(t,je==.None,"join: %s",pc.team.why) {return}
    if _,ce:=project_clone_folder(&pc.s,&pc.team,x.clone_root,x.org,p.workspace.repo.id);!testing.expectf(t,ce==.None,"pull into a folder: %s",pc.team.why) {return}
    if !testing.expect_value(t,project_open(&q,x.clone_root,&pc.s),vcs.Error.None) {return}
    defer project_close(&q)

    Case :: struct {name:string,prepare:proc(t:^testing.T,x:^Env),refused:vcs.Error,says:string}
    cases:=[]Case{
        {"main moved past it",proc(t:^testing.T,x:^Env) {
            write(t,x.root,"a.txt","ana\n")
            _,_,pe:=publish(x.p,&x.mac.team,{closing="second"},nil)
            testing.expectf(t,pe==.None,"publish: %s",x.mac.team.why)
            write(t,x.clone_root,"a.txt","ben\n")
        },.Stale,"mirai kai pull"},
        {"a file in conflict",proc(t:^testing.T,x:^Env) {
            pulled,ue:=pull(x.q,&x.pc.team,"",nil)
            testing.expectf(t,ue==.None && pulled.conflicts==1,"the pull merges main, and the line both changed is a conflict: %v %v %s",ue,pulled,x.pc.team.why)
        },.Invalid_Argument,"mirai kai resolve"},
        {"the server refuses it",proc(t:^testing.T,x:^Env) {
            // Resolved, and a reader on the server while this machine still reads itself a writer.
            resolved,re:=conflicts_take(&x.q.workspace,nil,.Ours)
            testing.expect(t,re==.None && resolved==1)
            ben:=authority.Member{key=x.pc.team.identity.key,role=.Reader,name="Ben",device="laptop"}
            testing.expectf(t,remote.team_member_set(&x.mac.team,x.org,ben)==.None,"the admin makes the writer a reader: %s",x.mac.team.why)
        },.Unauthorized,"a writer of the repository"},
    }
    w:=&q.workspace
    for c in cases {
        c.prepare(t,&x)
        _,se:=snapshot(w)
        testing.expect_value(t,se,vcs.Error.None)
        view,op,working:=w.repo.view_address,w.repo.op,vcs.repo_working(&w.repo)
        main,_:=remote.team_bookmark(&mac.team,x.org,p.workspace.repo.id,vcs.BOOKMARK_DEFAULT)
        _,_,pe:=publish(&q,&pc.team,{closing="from ben"},nil)
        testing.expectf(t,pe==c.refused && strings.contains(pc.team.why,c.says),"%s: refused as %v, saying %q: %v %s",c.name,c.refused,c.says,pe,pc.team.why)
        held,_:=vcs.change_get(&pc.s,vcs.repo_working(&w.repo),context.temp_allocator)
        testing.expectf(t,w.repo.op==op && w.repo.view_address==view && vcs.repo_working(&w.repo)==working && held.description=="","%s: no operation is written and the working change is as it was",c.name)
        _,re:=redo(w,1,nil)
        testing.expectf(t,re==.Missing && w.repo.op==op,"%s: a redo has nothing to do again: %v",c.name,re)
        testing.expect_value(t,orgs_sync(&mac.team),1)
        after,_:=remote.team_bookmark(&mac.team,x.org,p.workspace.repo.id,vcs.BOOKMARK_DEFAULT)
        testing.expectf(t,main!={} && after==main,"%s: main stays where it was",c.name)
    }
    ben:=authority.Member{key=pc.team.identity.key,role=.Writer,name="Ben",device="laptop"}
    testing.expect_value(t,remote.team_member_set(&mac.team,x.org,ben),vcs.Error.None)
    testing.expect_value(t,orgs_sync(&pc.team),1)

    // The server moves main and this machine's operation is cut: the log is as it was and the
    // working change open. Files written since stay its own when the next pull closes it.
    op,working:=w.repo.op,vcs.repo_working(&w.repo)
    w.repo.cut_commit=true
    _,_,pe:=publish(&q,&pc.team,{closing="from ben"},nil)
    testing.expectf(t,pe==.Io && strings.contains(pc.team.why,"mirai kai pull") && w.repo.op==op && vcs.repo_working(&w.repo)==working,"a publish cut after the server took it says a pull closes it: %v %s",pe,pc.team.why)
    testing.expect_value(t,orgs_sync(&mac.team),1)
    main,_:=remote.team_bookmark(&mac.team,x.org,p.workspace.repo.id,vcs.BOOKMARK_DEFAULT)
    closed,_:=vcs.change_get(&pc.s,main,context.temp_allocator)
    open,_:=vcs.change_get(&pc.s,working,context.temp_allocator)
    testing.expect(t,main!={} && closed.id==open.id && closed.description=="from ben","main is the working change as the publish closed it")
    write(t,x.clone_root,"since.txt","written since\n")
    pulled,ue:=pull(&q,&pc.team,"",nil)
    testing.expectf(t,ue==.None && pulled.conflicts==0 && len(w.state.conflicts)==0,"the pull closes it with no conflict: %v %v %s",ue,pulled,pc.team.why)
    now,_:=vcs.change_get(&pc.s,vcs.repo_working(&w.repo),context.temp_allocator)
    rows:=make([dynamic]Changed,context.temp_allocator)
    testing.expect_value(t,changes(w,vcs.repo_working(&w.repo),&rows),vcs.Error.None)
    testing.expectf(t,len(now.parents)==1 && now.parents[0]==main && len(rows)==1 && rows[0].path=="since.txt","the working copy stands on main with what was written since: %v",rows[:])
    testing.expect_value(t,read_text(x.clone_root,"a.txt"),"ben\n")
    testing.expect_value(t,read_text(x.clone_root,"since.txt"),"written since\n")

    // The publish that goes is one operation: an undo takes it back, saying it is published, and a redo does it again.
    op=w.repo.op
    _,_,pe=publish(&q,&pc.team,{closing="since"},nil)
    testing.expectf(t,pe==.None,"once nothing refuses it, the publish goes: %s",pc.team.why)
    newest,_:=vcs.op_get(&pc.s,w.repo.op,context.temp_allocator)
    testing.expect(t,len(newest.parents)==1 && newest.parents[0]==op,"a publish is one operation")
    view:=w.repo.view_address
    done,de:=undo(w,&pc.team,1,"",nil)
    testing.expectf(t,de==.None && done.steps==1 && done.published,"an undo takes the publish back and says it is published: %v %v",de,done)
    _,re:=redo(w,1,nil)
    testing.expectf(t,re==.None && w.repo.view_address==view,"a redo closes it again: %v",re)
    testing.expect_value(t,read_text(x.clone_root,"since.txt"),"written since\n")
}

// A switch onto two changes brings from the org's server the files of each
// and of the change both come from, which their merge reads: a line each
// changed apart from it merges, with nothing missing.
@(test)
a_switch_onto_two_changes_brings_the_files_of_what_both_come_from :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-switch-base")
    if folder=="" {return}
    sv:hub.Server
    if !server_open(t,&sv,folder) {return}
    defer hub.server_stop(&sv)
    mac,pc:Team_Machine
    if !team_open(t,&mac,folder,"Ana") || !team_open(t,&pc,folder,"Ben") {return}
    defer team_close(&mac)
    defer team_close(&pc)
    root:=strings.concatenate({mac.folder,"/game"},context.temp_allocator)
    write(t,root,"project.mirai","{\"name\": \"Lighthouse\"}\n")
    write(t,root,"notes.txt","one\ntwo\nthree\n")
    p,q:Project
    if !testing.expect_value(t,project_create(&p,root,&mac.s),vcs.Error.None) {return}
    defer project_close(&p)
    org,oe:=remote.team_org_create(&mac.team,test_server(&sv),"studio",sv.operator)
    if !testing.expectf(t,oe==.None,"the org is made: %s",mac.team.why) {return}
    origin,_,pe:=publish(&p,&mac.team,{closing="origin",join=true,org=org},nil)
    if !testing.expectf(t,pe==.None,"publish: %s",mac.team.why) {return}
    // Two changes on the origin, each with a line of its own: main and side.
    write(t,root,"notes.txt","ONE, on main\ntwo\nthree\n")
    main,_,me:=publish(&p,&mac.team,{closing="main's line"},nil)
    _,se:=switch_to(&p,&mac.team,{origin},"",nil)
    write(t,root,"notes.txt","one\ntwo\nTHREE, on side\n")
    side,_,de:=publish(&p,&mac.team,{name="side",closing="side's line"},nil)
    if !testing.expectf(t,me==.None && se==.None && de==.None,"main and side are published: %v %v %v %s",me,se,de,mac.team.why) {return}

    // Another machine has their history and none of their files.
    invite,_:=remote.team_invite(&mac.team,org,.Writer,"")
    if _,je:=remote.team_join(&pc.team,invite);!testing.expectf(t,je==.None,"join: %s",pc.team.why) {return}
    clone_root:=strings.concatenate({pc.folder,"/game"},context.temp_allocator)
    if !testing.expectf(t,project_clone(&q,&pc.team,clone_root,&pc.s,org,p.workspace.repo.id)==.None,"a workspace of the repository: %s",pc.team.why) {return}
    defer project_close(&q)
    testing.expect_value(t,orgs_sync(&pc.team),1)
    both:=[2]vcs.Revision{main,side}
    _,we:=switch_to(&q,&pc.team,both[:],"both",nil)
    testing.expectf(t,we==.None && len(q.workspace.state.conflicts)==0,"the switch merges the two: %v %s",we,pc.team.why)
    testing.expect_value(t,read_text(clone_root,"notes.txt"),"ONE, on main\ntwo\nTHREE, on side\n")
}

// What each verb does in each state of a project: it acts, or refuses and
// says what to do. A folder with no workspace, or with one of another store,
// is refused when it opens; then, by row, a project in no org, one that is
// main, one main moved past, one with a file in conflict, a reader's, and one
// whose server does not answer. A verb that refuses leaves the project as it
// was; publish runs last, and what the others did is undone before the next.
@(test)
each_verb_acts_or_says_why_in_each_state :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-verb-state")
    if folder=="" {return}
    sv:hub.Server
    if !server_open(t,&sv,folder) {return}
    stopped:=false
    defer if !stopped {hub.server_stop(&sv)}
    mac,pc,other:Team_Machine
    if !team_open(t,&mac,folder,"Ana") || !team_open(t,&pc,folder,"Ben") || !team_open(t,&other,folder,"Cy") {return}
    defer team_close(&mac)
    defer team_close(&pc)
    defer team_close(&other)
    org,oe:=remote.team_org_create(&mac.team,test_server(&sv),"studio",sv.operator)
    if !testing.expectf(t,oe==.None,"the org is made: %s",mac.team.why) {return}
    invite,_:=remote.team_invite(&mac.team,org,.Reader,"")
    if _,je:=remote.team_join(&pc.team,invite);!testing.expectf(t,je==.None,"join: %s",pc.team.why) {return}

    // A folder that opens no workspace says why, and what makes it one.
    bare:=strings.concatenate({mac.folder,"/bare"},context.temp_allocator)
    write(t,bare,"project.mirai","{\"name\": \"Bare\"}\n")
    closed:Project
    ne:=project_open(&closed,bare,&mac.s)
    testing.expectf(t,ne==.Missing && strings.contains(open_why(bare,ne),"mirai kai init"),"a folder with no workspace: %v %s",ne,open_why(bare,ne))
    testing.expect_value(t,project_create(&closed,bare,&mac.s),vcs.Error.None)
    project_close(&closed)
    ne=project_open(&closed,bare,&other.s)
    testing.expectf(t,ne!=.None && strings.contains(open_why(bare,ne),"--store"),"a workspace of another store: %v %s",ne,open_why(bare,ne))

    State :: enum {In_No_Org,On_Main,Behind,Conflicted,Reader,Offline}
    Verb :: enum {Status,Commit,Pull,Switch,Resolve,Undo,Redo,Restore,Lock,Publish}
    Env :: struct {mac,pc:^Team_Machine,sv:^hub.Server,org:vcs.Org_Id,a,b:Project,p:^Project,team:^remote.Team,root:string}
    // The project of a state, open in x.p with the team that works on it.
    enter :: proc(t:^testing.T,x:^Env,state:State) -> bool {
        name:=fmt.tprintf("%v",state)
        a_root:=strings.concatenate({x.mac.folder,"/",name},context.temp_allocator)
        write(t,a_root,"project.mirai",fmt.tprintf("{{\"name\": \"%s\"}}\n",name))
        write(t,a_root,"a.txt","base\n")
        if !testing.expect_value(t,project_create(&x.a,a_root,&x.mac.s),vcs.Error.None) {return false}
        x.p,x.team,x.root=&x.a,&x.mac.team,a_root
        if state==.In_No_Org {
            commit(&x.a,&x.mac.team,"first",nil,nil)
            write(t,a_root,"b.txt","mine\n")
            return true
        }
        if _,_,e:=publish(&x.a,&x.mac.team,{closing="first",join=true,org=x.org},nil);!testing.expectf(t,e==.None,"%s: publish: %s",name,x.mac.team.why) {return false}
        if state==.On_Main {return true}
        if state==.Offline {
            write(t,a_root,"b.txt","mine\n")
            hub.server_stop(x.sv)
            return true
        }
        // Another workspace of the repository: this machine's, or the reader's.
        on:=state==.Reader?x.pc:x.mac
        b_root:=strings.concatenate({on.folder,"/",name,"-b"},context.temp_allocator)
        if state==.Reader {testing.expect_value(t,orgs_sync(&on.team),1)}
        if _,e:=project_clone_folder(&on.s,&on.team,b_root,x.org,x.a.workspace.repo.id);!testing.expectf(t,e==.None,"%s: pull into a folder: %s",name,on.team.why) {return false}
        if !testing.expect_value(t,project_open(&x.b,b_root,&on.s),vcs.Error.None) {return false}
        x.p,x.team,x.root=&x.b,&on.team,b_root
        if state!=.Reader {
            write(t,a_root,"a.txt","ana\n")
            if _,_,e:=publish(&x.a,&x.mac.team,{closing="second"},nil);!testing.expectf(t,e==.None,"%s: publish: %s",name,x.mac.team.why) {return false}
        }
        write(t,b_root,state==.Conflicted?"a.txt":"b.txt","mine\n")
        if state==.Conflicted {
            pulled,e:=pull(&x.b,&on.team,"",nil)
            if !testing.expectf(t,e==.None && pulled.conflicts==1,"%s: the pull leaves a conflict: %v %s",name,e,on.team.why) {return false}
        }
        return true
    }
    run :: proc(x:^Env,verb:Verb) -> vcs.Error {
        w:=&x.p.workspace
        parent,_:=revision_find(w,"@-")
        e:vcs.Error
        switch verb {
        case .Status:
            rows:=make([dynamic]Changed,context.temp_allocator)
            e=changes(w,vcs.repo_working(&w.repo),&rows)
        case .Commit: _,e=commit(x.p,x.team,"",nil,nil)
        case .Pull: _,e=pull(x.p,x.team,"",nil)
        case .Switch: _,e=switch_to(x.p,x.team,{parent},"",nil)
        case .Resolve: _,e=conflicts_take(w,nil,.Ours)
        case .Undo: _,e=undo(w,x.team,1,"",nil)
        case .Redo: _,e=redo(w,1,nil)
        case .Restore: e=restore(w,parent,nil,nil)
        case .Lock:
            if _,e=lock(x.p,x.team,"a.txt");e==.None {unlock(x.p,x.team,{"a.txt"})}
        case .Publish: _,_,e=publish(x.p,x.team,{closing="work"},nil)
        }
        return e
    }
    Cell :: struct {refused:vcs.Error,says:string}
    acts:=Cell{}
    in_no_org:=Cell{.Missing,"mirai kai publish --org studio"}
    table:=[State][Verb]Cell{
        .In_No_Org={.Pull=in_no_org,.Lock=in_no_org,.Publish=in_no_org,.Status=acts,.Commit=acts,.Switch=acts,.Resolve=acts,.Undo=acts,.Redo=acts,.Restore=acts},
        .On_Main={.Commit={.Invalid_Argument,"change a file or describe it"},.Status=acts,.Pull=acts,.Switch=acts,.Resolve=acts,.Undo=acts,.Redo=acts,.Restore=acts,.Lock=acts,.Publish=acts},
        .Behind={.Publish={.Stale,"mirai kai pull"},.Lock={.Stale,"mirai kai pull"},.Status=acts,.Commit=acts,.Pull=acts,.Switch=acts,.Resolve=acts,.Undo=acts,.Redo=acts,.Restore=acts},
        .Conflicted={.Publish={.Invalid_Argument,"mirai kai resolve"},.Status=acts,.Commit=acts,.Pull=acts,.Switch=acts,.Resolve=acts,.Undo=acts,.Redo=acts,.Restore=acts,.Lock=acts},
        .Reader={.Lock={.Unauthorized,""},.Publish={.Unauthorized,"a writer"},.Status=acts,.Commit=acts,.Pull=acts,.Switch=acts,.Resolve=acts,.Undo=acts,.Redo=acts,.Restore=acts},
        .Offline={.Lock={.Unreachable,""},.Publish={.Unreachable,""},.Status=acts,.Commit=acts,.Pull=acts,.Switch=acts,.Resolve=acts,.Undo=acts,.Redo=acts,.Restore=acts},
    }
    x:=new(Env,context.temp_allocator)
    x.mac,x.pc,x.sv,x.org=&mac,&pc,&sv,org
    for state in State {
        entered:=enter(t,x,state)
        stopped||=state==.Offline
        for verb in Verb {
            if !entered {break}
            w:=&x.p.workspace
            snapshot(w)
            view,op:=w.repo.view_address,w.repo.op
            x.team.why=""
            e:=run(x,verb)
            want:=table[state][verb]
            testing.expectf(t,e==want.refused && (want.says=="" || strings.contains(x.team.why,want.says)),"%v, %v: %v saying %q, not %v %q",state,verb,want.refused,want.says,e,x.team.why)
            if e!=.None {
                testing.expectf(t,w.repo.view_address==view && w.repo.op==op,"%v, %v: a verb that refuses leaves the project as it was, with no operation",state,verb)
            } else if w.repo.op!=op && verb!=.Undo && verb!=.Redo {
                did:=w.repo.view_address
                _,ue:=undo(w,x.team,0,hex(op[:]),nil)
                testing.expectf(t,ue==.None && w.repo.view_address==view,"%v, %v: an undo to where it began takes it back: %v",state,verb,ue)
                _,re:=redo(w,1,nil)
                testing.expectf(t,re==.None && w.repo.view_address==did,"%v, %v: one redo does it all again: %v",state,verb,re)
                _,ue=undo(w,x.team,0,hex(op[:]),nil)
                testing.expectf(t,ue==.None && w.repo.view_address==view,"%v, %v: and the undo to where it began takes it back again: %v",state,verb,ue)
            }
        }
        if x.b.workspace.root!="" {project_close(&x.b)}
        if x.a.workspace.root!="" {project_close(&x.a)}
        x.a,x.b={},{}
    }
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
    testing.expectf(t,slice.equal(paths[:],[]string{".kaiignore","assets/readme.txt","plugins/mine/plugin.mirai","plugins/unreal_tools/plugin.mirai","project.mirai"}),"the checkout of unreal is left out: %v",paths)
}

// What a repository anyone reads would take is asked of the names of the
// paths its changes add, on every route up: the first publish refuses before
// it makes the repository, a publish asks the org's server whether the
// repository is public now, and the backup of each commit refuses as a
// publish does. The refusal names the paths and the commits in what the
// editor keeps of a job's text.
@(test)
public_publish_refuses_secret_paths :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-team-secrets")
    if folder=="" {return}
    sv:hub.Server
    if !server_open(t,&sv,folder) {return}
    defer hub.server_stop(&sv)
    mac:Team_Machine
    if !team_open(t,&mac,folder,"Ana") {return}
    defer team_close(&mac)
    org,oe:=remote.team_org_create(&mac.team,test_server(&sv),"studio",sv.operator)
    if !testing.expectf(t,oe==.None,"the org is made: %s",mac.team.why) {return}
    root:=strings.concatenate({mac.folder,"/game"},context.temp_allocator)
    write(t,root,"project.mirai","{\"name\": \"Lighthouse\"}\n")
    write(t,root,vcs.IGNORE_FILE,"# this project leaves nothing out\n")
    write(t,root,"deploy/credentials.json","{}\n")
    p:Project
    if !testing.expect_value(t,project_create(&p,root,&mac.s),vcs.Error.None) {return}
    defer project_close(&p)
    w:=&p.workspace
    paths :: proc(t:^testing.T,w:^vcs.Workspace) -> string {
        c,_:=vcs.change_get(w.repo.s,vcs.repo_working(&w.repo),context.temp_allocator)
        files:=make([dynamic]vcs.File,context.temp_allocator)
        testing.expect_value(t,vcs.tree_files(w.repo.s,c.tree,&files,context.temp_allocator),vcs.Error.None)
        names:=make([dynamic]string,context.temp_allocator)
        for f in files {append(&names,f.path)}
        return strings.join(names[:]," ",context.temp_allocator)
    }
    testing.expect_value(t,paths(t,w),".kaiignore deploy/credentials.json project.mirai")
    // The list a new project starts with leaves out every name a public repository refuses.
    defaults:=vcs.Ignore{rules=make([dynamic]vcs.Ignore_Rule,context.temp_allocator)}
    _,dw:=vcs.ignore_parse(&defaults,vcs.IGNORE_DEFAULT)
    testing.expect_value(t,dw,"")
    for pattern in strings.split_lines(SECRET_PATTERNS,context.temp_allocator) {
        if pattern=="" {continue}
        named,_:=strings.replace_all(pattern,"*","x",context.temp_allocator)
        _,_,hit:=vcs.ignore_path(&defaults,fmt.tprintf("deploy/%s",named))
        testing.expectf(t,hit,"%s is left out of a new project",pattern)
    }

    // The first publish to a public repository refuses before the repository is made or linked.
    working:=vcs.repo_working(&w.repo)
    _,_,pe:=publish(&p,&mac.team,{closing="first",join=true,org=org,access=.Public},nil)
    testing.expect_value(t,pe,vcs.Error.Invalid_Argument)
    testing.expectf(t,strings.contains(mac.team.why,"deploy/credentials.json") && !strings.contains(mac.team.why,"(commit") && strings.contains(mac.team.why,vcs.IGNORE_FILE),"the refusal names the path and what to do: %s",mac.team.why)
    testing.expect(t,vcs.repo_working(&w.repo)==working,"the working change stays open as it was")
    v:Org_View
    testing.expect_value(t,org_view(&mac.team,org,&v),vcs.Error.None)
    testing.expectf(t,len(v.repos)==0,"no repository was made: %v",v.repos)
    _,linked:=remote.team_link_of(&mac.team,w.repo.id)
    testing.expect(t,!linked,"the project is in no org")

    // A line of the list takes it out of the working change, and the file stays.
    write(t,root,vcs.IGNORE_FILE,"credentials.json\n")
    _,_,pe=publish(&p,&mac.team,{closing="first",join=true,org=org,access=.Public},nil)
    if !testing.expectf(t,pe==.None,"publish: %v %s",pe,mac.team.why) {return}
    testing.expect_value(t,read_text(root,"deploy/credentials.json"),"{}\n")
    testing.expect_value(t,paths(t,w),".kaiignore project.mirai")

    // The backup of a commit that adds one refuses as a publish does: nothing goes up.
    long:=strings.repeat("\xc3\xb1",40,context.temp_allocator)
    write(t,root,"keys/id_rsa","key\n")
    for k in 0..<3 {write(t,root,fmt.tprintf("keys/%s/%d/server.pem",long,k),"pem\n")}
    _,ce:=commit(&p,&mac.team,"keys",nil,nil)
    if !testing.expectf(t,ce==.None,"commit: %s",mac.team.why) {return}
    l,pending,any:=backup_pending(w.repo.s,&mac.team,root)
    if !testing.expect(t,any,"the commit waits to go up") {return}
    _,be:=backup(w.repo.s,&mac.team,l,pending)
    testing.expect_value(t,be,vcs.Error.Invalid_Argument)
    why:=mac.team.why
    testing.expectf(t,strings.contains(why,"backup") && strings.contains(why,"(commit ") && strings.contains(why,", ...") && len(why)<=REFUSAL_BYTES_MAX && utf8.valid_string(why),"the refusal names three paths and their commit within a job's text: %d %s",len(why),why)
    _,_,still:=backup_pending(w.repo.s,&mac.team,root)
    testing.expect(t,still,"the commit is not on the server")

    // A publish refuses a commit that added one though a later change removed it: the history would carry its bytes.
    os.remove_all(strings.concatenate({root,"/keys"},context.temp_allocator))
    write(t,root,"assets/a.txt","one\n")
    _,_,pe=publish(&p,&mac.team,{closing="second"},nil)
    testing.expect_value(t,pe,vcs.Error.Invalid_Argument)
    testing.expectf(t,strings.contains(mac.team.why,"keys/id_rsa (commit "),"the refusal names the commit that added it: %s",mac.team.why)

    // A repository of the org alone takes what it is given, until it is made public: what this machine kept of the org does not decide.
    inner:=strings.concatenate({mac.folder,"/inner"},context.temp_allocator)
    write(t,inner,"project.mirai","{\"name\": \"Inner\"}\n")
    write(t,inner,vcs.IGNORE_FILE,"# this project leaves nothing out\n")
    write(t,inner,"deploy/credentials.json","{}\n")
    q:Project
    if !testing.expect_value(t,project_create(&q,inner,&mac.s),vcs.Error.None) {return}
    defer project_close(&q)
    _,_,pe=publish(&q,&mac.team,{closing="first",join=true,org=org},nil)
    if !testing.expectf(t,pe==.None,"a repository of the org alone publishes it: %v %s",pe,mac.team.why) {return}
    hex:[32]u8
    name:=strings.concatenate({remote.ORG_PREFIX,vcs.org_ref_name(org,&hex)},context.temp_allocator)
    revisions,doc,te:=vcs.told_get(&mac.s,name)
    if !testing.expect_value(t,te,vcs.Error.None) {return}
    ql,_:=remote.team_link_of(&mac.team,q.workspace.repo.id)
    o,_,_:=remote.team_org(&mac.team,org)
    x,listed:=authority.org_repo(&o,ql.repo)
    if !testing.expect(t,listed) {return}
    x.access=.Public
    if !testing.expect_value(t,remote.team_repo_set(&mac.team,org,x),vcs.Error.None) {return}
    testing.expect_value(t,vcs.told_set(&mac.s,name,revisions,doc),vcs.Error.None)
    write(t,inner,"keys/server.pem","pem\n")
    _,_,pe=publish(&q,&mac.team,{closing="second"},nil)
    testing.expect_value(t,pe,vcs.Error.Invalid_Argument)
    testing.expectf(t,strings.contains(mac.team.why,"keys/server.pem"),"the server says the repository is public now: %s",mac.team.why)
}

// A workspace the org's main moved past is told so without its lock, and a
// pull takes main into it: its local change and its edit not committed stay,
// a file both sides changed apart becomes a conflict value, main's edits
// arrive, and a workspace with nothing of its own goes onto main as it is.
@(test)
a_workspace_behind_main_pulls_and_keeps_its_work :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-team-pull")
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
    link,je:=project_join(&a,&mac.team,org,.Org)
    testing.expect_value(t,je,vcs.Error.None)
    _,_,pe:=publish(&a,&mac.team,{closing="first"},nil)
    if !testing.expectf(t,pe==.None,"publish: %s",mac.team.why) {return}

    // Two more workspaces of the repository on main: b works on it, c does not.
    pulled :: proc(t:^testing.T,mac:^Team_Machine,root:string,org:vcs.Org_Id,repo:vcs.Repo_Id) -> bool {
        q:Project
        if !testing.expectf(t,project_clone(&q,&mac.team,root,&mac.s,org,repo)==.None,"clone: %s",mac.team.why) {return false}
        defer project_close(&q)
        _,e:=pull(&q,&mac.team,"",nil)
        return testing.expectf(t,e==.None,"pull: %s",mac.team.why)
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
    _,_,pe=publish(&a,&mac.team,{closing="second"},nil)
    if !testing.expectf(t,pe==.None,"publish: %s",mac.team.why) {return}

    state=project_sync_state(&mac.s,&mac.team,b_root)
    testing.expectf(t,state.sync==.Diverged && state.main_here,"b is behind main and still has its own: %v",state)
    state=project_sync_state(&mac.s,&mac.team,c_root)
    testing.expectf(t,state.sync==.Behind && state.main_here,"c is only behind main: %v",state)

    result,ue:=project_pull_folder(&mac.s,&mac.team,b_root)
    if !testing.expectf(t,ue==.None,"pull: %v %s",ue,mac.team.why) {return}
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
        testing.expect_value(t,log(&b.workspace,&mac.team,0,&rows),vcs.Error.None)
        described:=make([dynamic]string,context.temp_allocator)
        for row in rows {append(&described,row.change.description)}
        testing.expectf(t,slice.contains(described[:],"local commit") && slice.contains(described[:],"second"),"the local commit and main are both in the history: %v",described)
        project_close(&b)
    }
    state=project_sync_state(&mac.s,&mac.team,b_root)
    testing.expectf(t,state.sync==.Ahead && state.conflicts==1,"b holds main now, has its own still and a conflict: %v",state)
    result,ue=project_pull_folder(&mac.s,&mac.team,b_root)
    testing.expectf(t,ue==.None && result.up_to_date,"a second pull has nothing to take: %v %v",ue,result)

    result,ue=project_pull_folder(&mac.s,&mac.team,c_root)
    testing.expectf(t,ue==.None && !result.up_to_date && result.conflicts==0,"c pulls cleanly: %v %v %s",ue,result,mac.team.why)
    expect_text(t,c_root,"assets/clash.txt","theirs, on a\n")
    state=project_sync_state(&mac.s,&mac.team,c_root)
    testing.expectf(t,state.sync==.Synced,"c is on main again, synced: %v",state)
}

// A working copy whose edits are what main took since is main once it pulls:
// the pull is on main alone, not a merge, and nothing is left to publish.
// A merge of the working copy and main whose files are main's, with nothing
// described, is synced too.
@(test)
a_pull_of_what_main_holds_is_main :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-team-pull-same")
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
    link,_:=project_join(&a,&mac.team,org,.Org)
    _,_,pe:=publish(&a,&mac.team,{closing="first"},nil)
    if !testing.expectf(t,pe==.None,"publish: %s",mac.team.why) {return}
    roots:[2]string
    for name,k in ([2]string{"b","c"}) {
        roots[k]=strings.concatenate({mac.folder,"/",name},context.temp_allocator)
        q:Project
        if !testing.expectf(t,project_clone(&q,&mac.team,roots[k],&mac.s,org,link.repo)==.None,"clone: %s",mac.team.why) {return}
        _,ce:=pull(&q,&mac.team,"",nil)
        testing.expectf(t,ce==.None,"pull: %s",mac.team.why)
        // The same edit main takes next, not committed.
        write(t,roots[k],"assets/shared.txt","one\ntwo\n")
        _,se:=snapshot(&q.workspace)
        testing.expect_value(t,se,vcs.Error.None)
        project_close(&q)
    }
    write(t,a_root,"assets/shared.txt","one\ntwo\n")
    second,_,se:=publish(&a,&mac.team,{closing="second"},nil)
    if !testing.expectf(t,se==.None,"publish: %s",mac.team.why) {return}
    state:=project_sync_state(&mac.s,&mac.team,roots[0])
    testing.expectf(t,state.sync==.Diverged,"b has its edit and lacks main: %v",state)
    result,ue:=project_pull_folder(&mac.s,&mac.team,roots[0])
    if !testing.expectf(t,ue==.None,"pull: %v %s",ue,mac.team.why) {return}
    testing.expectf(t,!result.up_to_date && result.conflicts==0,"b pulls cleanly: %v",result)
    c,_:=vcs.change_get(&mac.s,result.revision,context.temp_allocator)
    testing.expectf(t,len(c.parents)==1 && c.parents[0]==second,"the pull is on main alone: %v",c.parents)
    state=project_sync_state(&mac.s,&mac.team,roots[0])
    testing.expectf(t,state.sync==.Synced && state.conflicts==0,"b is main, nothing to publish: %v",state)

    // A merge made before pulls collapsed: its files are main's.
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
    kcache.drain(&member)
    testing.expect_value(t,member.given,1)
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
        testing.expect(t,kcache.give(&bearer,&ci.s,other,output),"what a client gives is queued at once")
        kcache.drain(&bearer)
        testing.expectf(t,(bearer.given==1)==c.gives,"%v gives",c.scopes)
        kcache.client_close(&bearer)
    }
    // The server let the member's idle session go: its next request dials again.
    time.sleep(1200*time.Millisecond)
    again:[1]store.Hash
    testing.expect(t,kcache.fetch(&member,&mac.s,{key},again[:]) && again[0]==output,"a client asks again after its session idled out")
    testing.expect(t,!kcache.client_open_token(&member,&ci.team,"kai8notatoken"),"an invite is no token")
}

// A repository is for whom its org says, by commands of an admin: one for
// the members it lists shows to a member only once it lists it, with the
// role it gives it there whatever its role in the org; who has no role in
// the org publishes in the repository that makes it a writer, and no longer
// once the role is taken back. A writer that lists a repository for those it
// lists is the first of them.
@(test)
a_repository_is_for_whom_an_admin_says :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-team-access")
    sv:hub.Server
    if !server_open(t,&sv,folder) {return}
    defer hub.server_stop(&sv)
    ana,bo:Team_Machine
    if !team_open(t,&ana,folder,"Ana") || !team_open(t,&bo,folder,"Bo") {return}
    defer team_close(&ana)
    defer team_close(&bo)
    a_root:=strings.concatenate({ana.folder,"/a"},context.temp_allocator)
    b_root:=strings.concatenate({bo.folder,"/b"},context.temp_allocator)
    c_root:=strings.concatenate({bo.folder,"/c"},context.temp_allocator)
    write(t,a_root,"project.mirai","{\"name\": \"Lighthouse\"}\n")
    write(t,a_root,"assets/a.txt","one\n")
    a,b,c:Project
    if !testing.expect_value(t,project_create(&a,a_root,&ana.s),vcs.Error.None) {return}
    defer project_close(&a)
    org,oe:=remote.team_org_create(&ana.team,test_server(&sv),"studio",sv.operator)
    if !testing.expectf(t,oe==.None,"the org is made: %s",ana.team.why) {return}
    _,_,pe:=publish(&a,&ana.team,{closing="first",join=true,org=org,access=.Listed},nil)
    if !testing.expectf(t,pe==.None,"publish: %s",ana.team.why) {return}
    repo:=a.workspace.repo.id
    invite,ie:=remote.team_invite(&ana.team,org,.None,"Bo")
    testing.expect_value(t,ie,vcs.Error.None)
    _,je:=remote.team_join(&bo.team,invite)
    if !testing.expectf(t,je==.None,"join: %s",bo.team.why) {return}
    key:=bo.team.identity.key
    seen :: proc(t:^testing.T,x:^Team_Machine,org:vcs.Org_Id) -> Org_View {
        orgs_sync(&x.team)
        v:Org_View
        testing.expect_value(t,org_view(&x.team,org,&v),vcs.Error.None)
        return v
    }
    v:=seen(t,&bo,org)
    testing.expectf(t,v.role=="none" && len(v.repos)==0 && len(v.members)==1,"a member of no role sees no repository that does not list it, and nobody: %v",v)
    testing.expect_value(t,repo_access_set(&bo.team,org,repo,{member=key,role=vcs.Role.Writer}),vcs.Error.Missing)

    // Listed as a reader, it pulls and does not publish.
    testing.expectf(t,repo_access_set(&ana.team,org,repo,{member=key,role=vcs.Role.Reader})==.None,"an admin gives a role in the repository: %s",ana.team.why)
    v=seen(t,&bo,org)
    testing.expectf(t,len(v.repos)==1 && v.repos[0].access==.Listed && v.repos[0].role==.Reader && len(v.members)==2,"listed, it sees the repository, its role in it and who it works with: %v",v)
    if !testing.expectf(t,project_clone(&b,&bo.team,b_root,&bo.s,org,repo)==.None,"clone: %s",bo.team.why) {return}
    defer project_close(&b)
    _,ce:=pull(&b,&bo.team,"",nil)
    testing.expect_value(t,ce,vcs.Error.None)
    testing.expect_value(t,read_text(b_root,"assets/a.txt"),"one\n")
    write(t,b_root,"assets/b.txt","bo's\n")
    _,_,pe=publish(&b,&bo.team,{closing="from bo"},nil)
    testing.expectf(t,pe==.Unauthorized && strings.contains(bo.team.why,"writer of the repository"),"a reader of the repository publishes nothing: %v %s",pe,bo.team.why)

    // A writer there, whatever it is in the org, it publishes; an admin sees who the repository lists.
    testing.expect_value(t,repo_access_set(&ana.team,org,repo,{member=key,role=vcs.Role.Writer}),vcs.Error.None)
    _,_,pe=publish(&b,&bo.team,{closing="from bo"},nil)
    testing.expectf(t,pe==.None,"a writer of the repository publishes: %s",bo.team.why)
    v=seen(t,&ana,org)
    testing.expectf(t,len(v.repos)==1 && len(v.repos[0].roles)==1 && v.repos[0].roles[0].name=="Bo" && v.repos[0].roles[0].role==.Writer && v.repos[0].role==.Admin,"an admin sees the roles a repository lists: %v",v.repos)
    testing.expect_value(t,repo_access_set(&bo.team,org,repo,{access=authority.Repo_Access.Public}),vcs.Error.Unauthorized)

    // Its role taken back, it is there what the org makes it: nothing.
    testing.expect_value(t,repo_access_set(&ana.team,org,repo,{member=key}),vcs.Error.None)
    v=seen(t,&bo,org)
    testing.expectf(t,len(v.repos)==0,"with no role there, the repository shows no more: %v",v.repos)
    write(t,b_root,"assets/b.txt","bo's again\n")
    _,_,pe=publish(&b,&bo.team,{closing="again"},nil)
    testing.expect(t,pe!=.None,"and it publishes nothing there")

    // For the org from its writers up, a member of none still has no role in it.
    testing.expect_value(t,repo_access_set(&ana.team,org,repo,{access=authority.Repo_Access.Org,least=vcs.Role.Writer}),vcs.Error.None)
    v=seen(t,&ana,org)
    testing.expectf(t,v.repos[0].access==.Org && v.repos[0].least==.Writer && len(v.repos[0].roles)==0,"who a repository is for changes whole: %v",v.repos)
    testing.expect_value(t,len(seen(t,&bo,org).repos),0)

    // A writer of the org lists a repository for those it lists, and is the first of them.
    m,_:=member_find(&ana.team,org,"Bo")
    m.role=.Writer
    testing.expect_value(t,remote.team_member_set(&ana.team,org,m),vcs.Error.None)
    orgs_sync(&bo.team)
    write(t,c_root,"project.mirai","{\"name\": \"Notes\"}\n")
    write(t,c_root,"assets/n.txt","notes\n")
    if !testing.expect_value(t,project_create(&c,c_root,&bo.s),vcs.Error.None) {return}
    defer project_close(&c)
    _,_,pe=publish(&c,&bo.team,{closing="notes",join=true,org=org,access=.Listed},nil)
    testing.expectf(t,pe==.None,"a writer publishes its own listed repository: %s",bo.team.why)
    v=seen(t,&bo,org)
    for r in v.repos {
        if r.name=="Notes" {testing.expectf(t,r.access==.Listed && r.role==.Writer && len(r.roles)==1 && r.roles[0].you,"who lists a repository is the first it lists: %v",r)}
    }
    testing.expect_value(t,len(v.repos),2)
}

// A file no driver merges is told apart from one a driver merges, and its
// lock is taken on the version main has: a machine behind main is told to
// pull first. Another's publish that changes it is refused, naming who holds
// it, and changes nothing; the holder's publish goes and lets go of what it
// published alone. A rule an admin sets stays through every publish.
@(test)
a_held_file_moves_only_with_its_holder :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-team-locks")
    sv:hub.Server
    if !server_open(t,&sv,folder) {return}
    defer hub.server_stop(&sv)
    ana,bo:Team_Machine
    if !team_open(t,&ana,folder,"Ana") || !team_open(t,&bo,folder,"Bo") {return}
    defer team_close(&ana)
    defer team_close(&bo)
    a_root:=strings.concatenate({ana.folder,"/a"},context.temp_allocator)
    b_root:=strings.concatenate({bo.folder,"/b"},context.temp_allocator)
    write(t,a_root,"project.mirai","{\"name\": \"Lighthouse\"}\n")
    write(t,a_root,"art/hero.bin","\x00one")
    write(t,a_root,"art/tree.bin","\x00tree")
    write(t,a_root,"notes.txt","one\n")
    a,b:Project
    if !testing.expect_value(t,project_create(&a,a_root,&ana.s),vcs.Error.None) {return}
    defer project_close(&a)
    testing.expect(t,unmergeable(&a,"art/hero.bin") && !unmergeable(&a,"notes.txt") && !unmergeable(&a,"project.mirai") && !unmergeable(&a,"none.bin"),"what no driver merges is told apart")
    org,oe:=remote.team_org_create(&ana.team,test_server(&sv),"studio",sv.operator)
    if !testing.expectf(t,oe==.None,"the org is made: %s",ana.team.why) {return}
    if _,_,pe:=publish(&a,&ana.team,{closing="first",join=true,org=org},nil);!testing.expectf(t,pe==.None,"publish: %s",ana.team.why) {return}
    repo:=a.workspace.repo.id
    invite,_:=remote.team_invite(&ana.team,org,.Writer,"Bo")
    if _,je:=remote.team_join(&bo.team,invite);!testing.expectf(t,je==.None,"join: %s",bo.team.why) {return}
    if !testing.expectf(t,project_clone(&b,&bo.team,b_root,&bo.s,org,repo)==.None,"clone: %s",bo.team.why) {return}
    defer project_close(&b)
    if _,pe:=pull(&b,&bo.team,"",nil);!testing.expectf(t,pe==.None,"pull: %s",bo.team.why) {return}

    // Ana publishes the tree again; Bo, behind, may not lock it until he pulls.
    write(t,a_root,"art/tree.bin","\x00tree two")
    if _,_,pe:=publish(&a,&ana.team,{closing="tree"},nil);!testing.expectf(t,pe==.None,"publish: %s",ana.team.why) {return}
    _,le:=lock(&b,&bo.team,"art/tree.bin")
    testing.expectf(t,le==.Stale && strings.contains(bo.team.why,"mirai kai pull"),"a lock of a version main left is refused: %v %s",le,bo.team.why)
    _,le=lock(&b,&bo.team,"art/hero.bin")
    testing.expectf(t,le==.None,"a file main did not change since is locked: %s",bo.team.why)
    _,le=lock(&b,&bo.team,"art/new.bin")
    testing.expectf(t,le==.None,"a file main does not have is locked: %s",bo.team.why)
    if _,pe:=pull(&b,&bo.team,"",nil);!testing.expectf(t,pe==.None,"pull: %s",bo.team.why) {return}
    _,le=lock(&b,&bo.team,"art/tree.bin")
    testing.expectf(t,le==.None,"once pulled, it is locked: %s",bo.team.why)
    holder,ae:=lock(&a,&ana.team,"art/hero.bin")
    testing.expectf(t,ae==.Locked && holder=="Bo@laptop" && strings.contains(ana.team.why,"Bo@laptop holds art/hero.bin"),"%v %s",ae,ana.team.why)

    // Ana's publish of it is refused and leaves her working change open.
    write(t,a_root,"art/hero.bin","\x00ana's")
    _,_,pe:=publish(&a,&ana.team,{closing="hero"},nil)
    testing.expectf(t,pe==.Locked && strings.contains(ana.team.why,"Bo@laptop holds art/hero.bin"),"%v %s",pe,ana.team.why)
    c,_:=vcs.change_get(&ana.s,vcs.repo_working(&a.workspace.repo),context.temp_allocator)
    testing.expect_value(t,c.description,"")
    write(t,a_root,"art/hero.bin","\x00one")
    write(t,a_root,"notes.txt","two\n")
    if _,_,pe=publish(&a,&ana.team,{closing="notes"},nil);!testing.expectf(t,pe==.None,"what nobody holds is published: %s",ana.team.why) {return}

    // Bo publishes it and lets go of it alone.
    if _,pe:=pull(&b,&bo.team,"",nil);!testing.expectf(t,pe==.None,"pull: %s",bo.team.why) {return}
    write(t,b_root,"art/hero.bin","\x00bo's")
    if _,_,pe=publish(&b,&bo.team,{closing="hero"},nil);!testing.expectf(t,pe==.None,"the holder publishes: %s",bo.team.why) {return}
    list:=make([dynamic]Lock_View,context.temp_allocator)
    testing.expect_value(t,locks(&a,&ana.team,&list),vcs.Error.None)
    if !testing.expect_value(t,len(list),2) {return}
    testing.expect(t,list[0].path=="art/new.bin" && list[1].path=="art/tree.bin" && list[1].holder=="Bo@laptop" && !list[1].mine,"what it did not publish it holds still")
    released,ue:=unlock(&b,&bo.team,nil)
    testing.expect(t,ue==.None && released==2)

    // A rule is an admin's and stays through every publish.
    testing.expect_value(t,rule_set(&bo.team,org,repo,"art",.Admin,nil),vcs.Error.Unauthorized)
    testing.expectf(t,rule_set(&ana.team,org,repo,"art",.Admin,nil)==.None,"an admin sets a rule: %s",ana.team.why)
    for text in ([]string{"\x00a1","\x00a2"}) {
        if _,pe:=pull(&a,&ana.team,"",nil);!testing.expectf(t,pe==.None,"pull: %s",ana.team.why) {return}
        write(t,a_root,"art/hero.bin",text)
        _,_,pe=publish(&a,&ana.team,{closing=text},nil)
        testing.expectf(t,pe==.None,"who the rule lets publishes: %s",ana.team.why)
    }
    if _,pe:=pull(&b,&bo.team,"",nil);!testing.expectf(t,pe==.None,"pull: %s",bo.team.why) {return}
    write(t,b_root,"art/tree.bin","\x00bo's tree")
    _,_,pe=publish(&b,&bo.team,{closing="tree"},nil)
    testing.expectf(t,pe==.Locked && strings.contains(bo.team.why,"a rule of an admin keeps art for admins and up"),"%v %s",pe,bo.team.why)
    clear(&list)
    testing.expect_value(t,locks(&b,&bo.team,&list),vcs.Error.None)
    testing.expect(t,len(list)==1 && list[0].rule && list[0].holder=="admins and up","no publish drops a rule")
    testing.expect_value(t,rule_set(&ana.team,org,repo,"art",.None,nil,true),vcs.Error.None)
    testing.expect_value(t,rule_set(&ana.team,org,repo,"art",.None,nil,true),vcs.Error.Missing)
}

// An admin removes a file from a repository for good: its versions become
// tombstones of the repository's refs, and no change is rewritten. A file
// main still has is refused unless main first goes forward without it. What
// only that file held leaves the server's disk at once and a member's store
// at its next pull, while what it shares with a file that stays is kept; the
// server's folder checks clean. Neither a ref that would name it again nor
// its bytes sent again are taken (Gone), and a switch to a change that had it
// leaves it off the disk and says so.
@(test)
an_obliterated_file_leaves_server_and_member_stores_without_rewriting_history :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-obliterate")
    if folder=="" {return}
    sv:hub.Server
    if !server_open(t,&sv,folder) {return}
    stopped:=false
    defer if !stopped {hub.server_stop(&sv)}
    ana,bo:Team_Machine
    if !team_open(t,&ana,folder,"Ana") || !team_open(t,&bo,folder,"Bo") {return}
    defer team_close(&ana)
    defer team_close(&bo)
    // Two files that begin with the same bytes share chunks of the store.
    bytes_of :: proc(seed:u64,n:int) -> []u8 {
        out:=make([]u8,n,context.temp_allocator)
        x:=seed
        for &b in out {
            x~=x<<13;x~=x>>7;x~=x<<17
            b=u8(x)
        }
        return out
    }
    common:=bytes_of(1,600<<10)
    secret:=strings.concatenate({string(common),string(bytes_of(2,600<<10))},context.temp_allocator)
    kept:=strings.concatenate({string(common),string(bytes_of(3,600<<10))},context.temp_allocator)
    a_root:=strings.concatenate({ana.folder,"/a"},context.temp_allocator)
    b_root:=strings.concatenate({bo.folder,"/b"},context.temp_allocator)
    write(t,a_root,"project.mirai","{\"name\": \"Lighthouse\"}\n")
    write(t,a_root,"art/secret.bin",secret)
    write(t,a_root,"art/kept.bin",kept)
    a,b:Project
    if !testing.expect_value(t,project_create(&a,a_root,&ana.s),vcs.Error.None) {return}
    defer project_close(&a)
    org,oe:=remote.team_org_create(&ana.team,test_server(&sv),"studio",sv.operator)
    if !testing.expectf(t,oe==.None,"the org is made: %s",ana.team.why) {return}
    first,_,pe:=publish(&a,&ana.team,{closing="first",join=true,org=org},nil)
    if !testing.expectf(t,pe==.None,"publish: %s",ana.team.why) {return}
    repo:=a.workspace.repo.id
    invite,_:=remote.team_invite(&ana.team,org,.Writer,"Bo")
    if _,je:=remote.team_join(&bo.team,invite);!testing.expectf(t,je==.None,"join: %s",bo.team.why) {return}
    if !testing.expectf(t,project_clone(&b,&bo.team,b_root,&bo.s,org,repo)==.None,"clone: %s",bo.team.why) {return}
    defer project_close(&b)
    if _,pe:=pull(&b,&bo.team,"",nil);!testing.expectf(t,pe==.None,"pull: %s",bo.team.why) {return}
    testing.expect_value(t,read_text(b_root,"art/secret.bin")==secret,true)

    // The chunks of each file: those only the secret holds, and those it shares.
    object:=[2]store.Hash{store.address_of_bytes(nil),{}}
    c,_:=vcs.change_get(&ana.s,first,context.temp_allocator)
    chunks:[2][dynamic]store.Hash
    for path,i in ([2]string{"art/secret.bin","art/kept.bin"}) {
        entry,ee:=vcs.tree_entry(&ana.s,c.tree,path)
        testing.expect_value(t,ee,vcs.Error.None)
        object[i]=entry.address
        chunks[i]=make([dynamic]store.Hash,context.temp_allocator)
        testing.expect_value(t,vcs.object_chunks(&ana.s,entry.address,vcs.scratch_make(),nil,&chunks[i]),vcs.Error.None)
    }
    own,shared:=make([dynamic]store.Hash,context.temp_allocator),make([dynamic]store.Hash,context.temp_allocator)
    for x in chunks[0] {append(slice.contains(chunks[1][:],x)?&shared:&own,x)}
    if !testing.expectf(t,len(own)>0 && len(shared)>0,"the files share chunks and the secret has its own: %d %d",len(own),len(shared)) {return}
    held :: proc(s:^store.Store,list:[]store.Hash) -> (n:int) {
        for x in list {n+=int(store.chunk_here(s,x))}
        return
    }

    // A file main still has stays unless main goes forward without it first.
    _,e:=obliterate(&ana.team,org,repo,"art/secret.bin",{})
    testing.expectf(t,e==.Invalid_Argument && strings.contains(ana.team.why,"--including-tip"),"%v %s",e,ana.team.why)
    _,e=obliterate(&bo.team,org,repo,"art/secret.bin",{tip=true})
    testing.expect_value(t,e,vcs.Error.Unauthorized)
    done,de:=obliterate(&ana.team,org,repo,"art/secret.bin",{tip=true})
    if !testing.expectf(t,de==.None && done.objects==1 && done.tip!={},"obliterate: %v %s",de,ana.team.why) {return}
    refs,_:=remote.team_refs(&ana.team,org,repo)
    tip,_:=vcs.change_get(&ana.s,done.tip,context.temp_allocator)
    main:=authority.refs_bookmark(&refs,vcs.BOOKMARK_DEFAULT)
    testing.expectf(t,main==done.tip && len(tip.parents)==1 && tip.parents[0]==first,"main went forward, its history as it was")
    testing.expect(t,len(refs.obliterated)==1 && refs.obliterated[0].object==object[0] && refs.moves[len(refs.moves)-1].why==.Obliterate)
    testing.expectf(t,held(&ana.s,own[:])==0 && held(&ana.s,shared[:])==len(shared),"the admin's store keeps only what is shared: %d %d",held(&ana.s,own[:]),held(&ana.s,shared[:]))
    again,ae:=obliterate(&ana.team,org,repo,"art/secret.bin",{})
    testing.expect(t,ae==.None && again.objects==0 && again.tip=={},"what is removed is removed once")

    // Nothing names it again: no ref, and not its bytes.
    se:remote.Session
    if !testing.expect_value(t,remote.team_connect(&bo.team,org,&se),vcs.Error.None) {return}
    _,he:=remote.head_set(&se,org,repo,first)
    testing.expectf(t,he!=.None && se.refusal==.Gone,"a head on a change that has it: %v %v",he,se.refusal)
    xs,xe:=store.open(strings.concatenate({folder,"/scratch"},context.temp_allocator))
    testing.expect_value(t,xe,store.Error.None)
    defer store.close(&xs)
    if sent,_:=store.put(&xs,transmute([]u8)secret);testing.expect_value(t,sent,object[0]) {
        store.commit(&xs)
        _,me:=remote.missing(&se,org,repo,object[:1])
        testing.expect(t,me!=.None && se.refusal==.Gone,"a push that would send it again is refused")
        testing.expect(t,remote.put(&se,&xs,org,repo,object[:1])!=.None && se.refusal==.Gone,"its bytes sent again are refused")
    }
    remote.session_close(&se)

    // The member's pull drops it from its store, and from its disk with main.
    testing.expect_value(t,held(&bo.s,own[:]),len(own))
    if _,pe:=pull(&b,&bo.team,"",nil);!testing.expectf(t,pe==.None,"pull: %s",bo.team.why) {return}
    testing.expectf(t,held(&bo.s,own[:])==0 && held(&bo.s,shared[:])==len(shared),"the member's store keeps only what is shared: %d %d",held(&bo.s,own[:]),held(&bo.s,shared[:]))
    testing.expect_value(t,read_text(b_root,"art/secret.bin"),"<missing>")
    testing.expect_value(t,read_text(b_root,"art/kept.bin")==kept,true)
    // A switch to the change that had it writes the rest and leaves it out.
    if _,se:=switch_to(&b,&bo.team,{first},"",nil);!testing.expectf(t,se==.None,"switch: %v %s",se,bo.team.why) {return}
    testing.expectf(t,len(b.workspace.left)==1 && b.workspace.left[0]=="art/secret.bin","the switch says what it left out: %v",b.workspace.left)
    testing.expect_value(t,read_text(b_root,"art/secret.bin"),"<missing>")
    testing.expect_value(t,read_text(b_root,"art/kept.bin")==kept,true)

    // The server keeps what is shared alone, and its folder checks clean.
    hub.server_stop(&sv)
    stopped=true
    o,r:=org,repo
    oh,rh:[32]u8
    server_store:=strings.concatenate({folder,"/server/orgs/",vcs.hex_text(o[:],oh[:]),"/repos/",vcs.hex_text(r[:],rh[:])},context.temp_allocator)
    ss,sse:=store.open(server_store)
    if testing.expect_value(t,sse,store.Error.None) {
        testing.expectf(t,held(&ss,own[:])==0 && held(&ss,shared[:])==len(shared),"the server keeps only what is shared: %d %d",held(&ss,own[:]),held(&ss,shared[:]))
        store.close(&ss)
    }
    out:strings.Builder
    strings.builder_init(&out,context.temp_allocator)
    problems:=hub.server_verify(strings.concatenate({folder,"/server"},context.temp_allocator),strings.to_writer(&out))
    testing.expectf(t,problems==0,"the server's folder checks clean:\n%s",strings.to_string(out))
}

// A mount is a repository of the org at a path of the project, at the change
// the project pins: an edit in it publishes the mounted repository first,
// and its own project pulls it. A switch to an old change of the project
// writes the mounted files as they were then. A member that does not read the
// mounted repository pulls and publishes the project with the mount absent
// and kept; listed in it, its next pull writes the files.
@(test)
mount_pins_reproduce_history_and_hide_unreadable_repo :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-team-mounts")
    sv:hub.Server
    if !server_open(t,&sv,folder) {return}
    defer hub.server_stop(&sv)
    ana,bo:Team_Machine
    if !team_open(t,&ana,folder,"Ana") || !team_open(t,&bo,folder,"Bo") {return}
    defer team_close(&ana)
    defer team_close(&bo)
    l_root:=strings.concatenate({ana.folder,"/library"},context.temp_allocator)
    g_root:=strings.concatenate({ana.folder,"/game"},context.temp_allocator)
    b_root:=strings.concatenate({bo.folder,"/game"},context.temp_allocator)
    write(t,l_root,"project.mirai","{\"name\": \"Library\"}\n")
    write(t,l_root,"engine.txt","v1\n")
    write(t,g_root,"project.mirai","{\"name\": \"Game\"}\n")
    write(t,g_root,"assets/a.txt","one\n")
    lib,game,b:Project
    if !testing.expect_value(t,project_create(&lib,l_root,&ana.s),vcs.Error.None) {return}
    defer project_close(&lib)
    if !testing.expect_value(t,project_create(&game,g_root,&ana.s),vcs.Error.None) {return}
    defer project_close(&game)
    org,oe:=remote.team_org_create(&ana.team,test_server(&sv),"studio",sv.operator)
    if !testing.expectf(t,oe==.None,"the org is made: %s",ana.team.why) {return}
    _,_,pe:=publish(&lib,&ana.team,{closing="library",join=true,org=org,access=.Listed},nil)
    if !testing.expectf(t,pe==.None,"publish the library: %s",ana.team.why) {return}
    _,_,pe=publish(&game,&ana.team,{closing="game",join=true,org=org,access=.Listed},nil)
    if !testing.expectf(t,pe==.None,"publish the game: %s",ana.team.why) {return}

    _,me:=mount_add(&game,&ana.team,"lib","Library","")
    if !testing.expectf(t,me==.None,"mount: %s",ana.team.why) {return}
    testing.expect_value(t,read_text(g_root,"lib/engine.txt"),"v1\n")
    first,_,fe:=publish(&game,&ana.team,{closing="with the library"},nil)
    if !testing.expectf(t,fe==.None,"publish the mount: %s",ana.team.why) {return}
    write(t,g_root,"lib/engine.txt","v2\n")
    second,_,se:=publish(&game,&ana.team,{closing="engine v2"},nil)
    if !testing.expectf(t,se==.None,"publish an edit in the mount: %s",ana.team.why) {return}
    _,le:=pull(&lib,&ana.team,"",nil)
    testing.expectf(t,le==.None,"the library pulls: %s",ana.team.why)
    testing.expect_value(t,read_text(l_root,"engine.txt"),"v2\n")
    list:=make([dynamic]Mount_View,context.temp_allocator)
    testing.expect_value(t,mounts(&game,&ana.team,&list),vcs.Error.None)
    testing.expectf(t,len(list)==1 && list[0].path=="lib" && list[0].repo=="Library" && !list[0].absent && !list[0].file,"the mount lists: %v",list[:])

    // An old change of the project has the mounted files of then.
    _,we:=switch_to(&game,&ana.team,{first},"",nil)
    testing.expectf(t,we==.None,"switch back: %s",ana.team.why)
    testing.expect_value(t,read_text(g_root,"lib/engine.txt"),"v1\n")
    _,we=switch_to(&game,&ana.team,{second},"",nil)
    testing.expect_value(t,we,vcs.Error.None)
    testing.expect_value(t,read_text(g_root,"lib/engine.txt"),"v2\n")

    // A writer of the game alone does not read the library: its mount is absent, and kept.
    invite,ie:=remote.team_invite(&ana.team,org,.None,"Bo")
    testing.expect_value(t,ie,vcs.Error.None)
    _,je:=remote.team_join(&bo.team,invite)
    if !testing.expectf(t,je==.None,"join: %s",bo.team.why) {return}
    key:=bo.team.identity.key
    testing.expect_value(t,repo_access_set(&ana.team,org,game.workspace.repo.id,{member=key,role=vcs.Role.Writer}),vcs.Error.None)
    if !testing.expectf(t,project_clone(&b,&bo.team,b_root,&bo.s,org,game.workspace.repo.id)==.None,"clone: %s",bo.team.why) {return}
    defer project_close(&b)
    _,pe=pull(&b,&bo.team,"",nil)
    testing.expectf(t,pe==.None,"a pull with a mount it does not read: %s",bo.team.why)
    testing.expect_value(t,read_text(b_root,"assets/a.txt"),"one\n")
    _,there:=read(b_root,"lib/engine.txt")
    testing.expect(t,!there,"what it does not read is not on its disk")
    clear(&list)
    testing.expect_value(t,mounts(&b,&bo.team,&list),vcs.Error.None)
    testing.expectf(t,len(list)==1 && list[0].absent,"the mount shows absent: %v",list[:])
    write(t,b_root,"assets/a.txt","bo's\n")
    _,_,pe=publish(&b,&bo.team,{closing="from bo"},nil)
    testing.expectf(t,pe==.None,"it publishes the project around it: %s",bo.team.why)
    _,pe=pull(&game,&ana.team,"",nil)
    testing.expectf(t,pe==.None,"pull: %s",ana.team.why)
    testing.expect_value(t,read_text(g_root,"assets/a.txt"),"bo's\n")
    testing.expect_value(t,read_text(g_root,"lib/engine.txt"),"v2\n")

    // Listed as a reader of the library, its next pull writes the mount.
    testing.expect_value(t,repo_access_set(&ana.team,org,lib.workspace.repo.id,{member=key,role=vcs.Role.Reader}),vcs.Error.None)
    orgs_sync(&bo.team)
    _,pe=pull(&b,&bo.team,"",nil)
    testing.expectf(t,pe==.None,"pull once it reads the library: %s",bo.team.why)
    testing.expect_value(t,read_text(b_root,"lib/engine.txt"),"v2\n")
}

// A file of a public project made private is a repository of its own the
// project owns, listed for whom it names: an outsider pulls the project and
// never has it, nor its bytes; a member listed edits it and publishes both in
// one command; an old change of the project has it as it was. A second
// private path of another audience goes by its own role, and made public
// again it is the project's for every reader.
@(test)
a_private_file_in_a_public_repo_is_invisible_to_outsiders_and_reproducible_at_old_revisions :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-team-private")
    sv:hub.Server
    if !server_open(t,&sv,folder) {return}
    defer hub.server_stop(&sv)
    ana,bo,cy:Team_Machine
    if !team_open(t,&ana,folder,"Ana") || !team_open(t,&bo,folder,"Bo") || !team_open(t,&cy,folder,"Cy") {return}
    defer team_close(&ana)
    defer team_close(&bo)
    defer team_close(&cy)
    a_root:=strings.concatenate({ana.folder,"/game"},context.temp_allocator)
    b_root:=strings.concatenate({bo.folder,"/game"},context.temp_allocator)
    c_root:=strings.concatenate({cy.folder,"/game"},context.temp_allocator)
    write(t,a_root,"project.mirai","{\"name\": \"Game\"}\n")
    write(t,a_root,".kaiignore",".env\n/keys/admin.txt\n")
    write(t,a_root,"assets/a.txt","one\n")
    write(t,a_root,".env","SECRET=1\n")
    write(t,a_root,"keys/admin.txt","root\n")
    a,b,c:Project
    if !testing.expect_value(t,project_create(&a,a_root,&ana.s),vcs.Error.None) {return}
    defer project_close(&a)
    org,oe:=remote.team_org_create(&ana.team,test_server(&sv),"studio",sv.operator)
    if !testing.expectf(t,oe==.None,"the org is made: %s",ana.team.why) {return}
    _,_,pe:=publish(&a,&ana.team,{closing="game",join=true,org=org,access=.Public},nil)
    if !testing.expectf(t,pe==.None,"publish: %s",ana.team.why) {return}
    join :: proc(t:^testing.T,admin,x:^Team_Machine,org:vcs.Org_Id,role:vcs.Role,name:string) -> bool {
        invite,ie:=remote.team_invite(&admin.team,org,role,name)
        testing.expect_value(t,ie,vcs.Error.None)
        _,je:=remote.team_join(&x.team,invite)
        return testing.expectf(t,je==.None,"join: %s",x.team.why)
    }
    if !join(t,&ana,&bo,org,.None,"Bo") || !join(t,&ana,&cy,org,.Writer,"Cy") {return}
    orgs_sync(&ana.team)
    m,_:=member_find(&ana.team,org,"Cy")

    env,ve:=private(&a,&ana.team,".env",.None,{m.key})
    if !testing.expectf(t,ve==.None,"private .env: %s",ana.team.why) {return}
    testing.expectf(t,env.owner_repo==a.workspace.repo.id && env.access==.Listed,"a repository the project owns: %v",env)
    _,ke:=private(&a,&ana.team,"keys/admin.txt",.Admin,{})
    if !testing.expectf(t,ke==.None,"private keys: %s",ana.team.why) {return}
    text,_:=read(a_root,".kaiignore")
    testing.expect_value(t,text,".env\n")
    testing.expect_value(t,read_text(a_root,".env"),"SECRET=1\n")
    first,_,fe:=publish(&a,&ana.team,{closing="private parts"},nil)
    if !testing.expectf(t,fe==.None,"publish the private parts: %s",ana.team.why) {return}
    write(t,a_root,".env","SECRET=2\n")
    _,_,fe=publish(&a,&ana.team,{closing="secret 2"},nil)
    testing.expectf(t,fe==.None,"publish an edit of .env: %s",ana.team.why)

    // Listed in .env and not an admin: it has .env and not the keys.
    if !testing.expectf(t,project_clone(&c,&cy.team,c_root,&cy.s,org,a.workspace.repo.id)==.None,"clone: %s",cy.team.why) {return}
    defer project_close(&c)
    _,pe=pull(&c,&cy.team,"",nil)
    testing.expectf(t,pe==.None,"pull: %s",cy.team.why)
    testing.expect_value(t,read_text(c_root,".env"),"SECRET=2\n")
    testing.expect_value(t,read_text(c_root,"assets/a.txt"),"one\n")
    _,there:=read(c_root,"keys/admin.txt")
    testing.expect(t,!there,"a private path of admins is not a writer's")
    write(t,c_root,".env","SECRET=3\n")
    _,_,pe=publish(&c,&cy.team,{closing="secret 3"},nil)
    testing.expectf(t,pe==.None,"a listed member publishes the project and .env in one command: %s",cy.team.why)

    // Outside the private parts, the project reads whole and they not at all.
    if !testing.expectf(t,project_clone(&b,&bo.team,b_root,&bo.s,org,a.workspace.repo.id)==.None,"clone: %s",bo.team.why) {return}
    defer project_close(&b)
    _,pe=pull(&b,&bo.team,"",nil)
    testing.expectf(t,pe==.None,"pull: %s",bo.team.why)
    testing.expect_value(t,read_text(b_root,"assets/a.txt"),"one\n")
    _,there=read(b_root,".env")
    testing.expect(t,!there,"an outsider has no .env")
    _,there=read(b_root,"keys/admin.txt")
    testing.expect(t,!there,"nor the keys")
    list:=make([dynamic]Mount_View,context.temp_allocator)
    testing.expect_value(t,mounts(&b,&bo.team,&list),vcs.Error.None)
    for x in list {testing.expectf(t,x.absent && x.file,"absent: %v",x)}
    testing.expect_value(t,len(list),2)
    pins:=make([dynamic]vcs.Mount_At,context.temp_allocator)
    testing.expect_value(t,vcs.workspace_mounts(&b.workspace,&pins),vcs.Error.None)
    for x in pins {
        _,ge:=vcs.change_get(&bo.s,x.pin.revision,context.temp_allocator)
        testing.expectf(t,ge==.Missing,"nothing of %s is in an outsider's store: %v",x.path,ge)
    }
    se:remote.Session
    if testing.expect_value(t,remote.team_connect(&bo.team,org,&se),vcs.Error.None) {
        _,_,re:=remote.refs_read(&se,org,env.id)
        testing.expectf(t,re!=.None,"an outsider reads nothing of the private repository: %v",re)
        remote.session_close(&se)
    }

    // The admin has every version as it was.
    latest,le:=pull(&a,&ana.team,"",nil)
    pe=le
    testing.expectf(t,pe==.None,"pull: %s",ana.team.why)
    testing.expect_value(t,read_text(a_root,".env"),"SECRET=3\n")
    _,we:=switch_to(&a,&ana.team,{first},"",nil)
    testing.expectf(t,we==.None,"switch back: %s",ana.team.why)
    testing.expect_value(t,read_text(a_root,".env"),"SECRET=1\n")
    testing.expect_value(t,read_text(a_root,"keys/admin.txt"),"root\n")
    _,we=switch_to(&a,&ana.team,{latest.revision},"",nil)
    testing.expect_value(t,we,vcs.Error.None)
    testing.expect_value(t,read_text(a_root,".env"),"SECRET=3\n")

    // A rule of the list that leaves it out keeps .env private; the keys go public.
    testing.expect_value(t,public(&a,&ana.team,".env"),vcs.Error.Invalid_Argument)
    testing.expectf(t,public(&a,&ana.team,"keys/admin.txt")==.None,"public: %s",ana.team.why)
    _,_,pe=publish(&a,&ana.team,{closing="keys for all"},nil)
    testing.expectf(t,pe==.None,"publish: %s",ana.team.why)
    _,pe=pull(&b,&bo.team,"",nil)
    testing.expectf(t,pe==.None,"pull: %s",bo.team.why)
    testing.expect_value(t,read_text(b_root,"keys/admin.txt"),"root\n")
    _,there=read(b_root,".env")
    testing.expect(t,!there,"and still no .env")
}

// A pull into a new folder with --only writes, and brings from the server,
// the files of its paths alone and the manifest; the others stay absent,
// their entries as they were, through commits, publishes and pulls of other
// machines' changes. Taking a path in brings and writes it; dropping what
// the list leaves out takes it off the disk and out of nothing else.
@(test)
sparse_pull_fetches_only_selected_paths_and_commits_preserve_absent_files :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-team-sparse")
    sv:hub.Server
    if !server_open(t,&sv,folder) {return}
    defer hub.server_stop(&sv)
    ana,bo:Team_Machine
    if !team_open(t,&ana,folder,"Ana") || !team_open(t,&bo,folder,"Bo") {return}
    defer team_close(&ana)
    defer team_close(&bo)
    a_root:=strings.concatenate({ana.folder,"/game"},context.temp_allocator)
    b_root:=strings.concatenate({bo.folder,"/game"},context.temp_allocator)
    big:=strings.repeat("the big level ",1<<16,context.temp_allocator)
    write(t,a_root,"project.mirai","{\"name\": \"Game\"}\n")
    write(t,a_root,"assets/a.txt","one\n")
    write(t,a_root,"levels/one.txt","level one\n")
    write(t,a_root,"levels/big.txt",big)
    a,b:Project
    if !testing.expect_value(t,project_create(&a,a_root,&ana.s),vcs.Error.None) {return}
    defer project_close(&a)
    org,oe:=remote.team_org_create(&ana.team,test_server(&sv),"studio",sv.operator)
    if !testing.expectf(t,oe==.None,"the org is made: %s",ana.team.why) {return}
    first,_,pe:=publish(&a,&ana.team,{closing="game",join=true,org=org},nil)
    if !testing.expectf(t,pe==.None,"publish: %s",ana.team.why) {return}
    invite,ie:=remote.team_invite(&ana.team,org,.Writer,"Bo")
    testing.expect_value(t,ie,vcs.Error.None)
    _,je:=remote.team_join(&bo.team,invite)
    if !testing.expectf(t,je==.None,"join: %s",bo.team.why) {return}

    _,ce:=project_clone_folder(&bo.s,&bo.team,b_root,org,a.workspace.repo.id,only={"assets/a.txt"})
    if !testing.expectf(t,ce==.None,"a partial pull: %s",bo.team.why) {return}
    testing.expect_value(t,read_text(b_root,"assets/a.txt"),"one\n")
    testing.expect_value(t,read_text(b_root,"project.mirai"),"{\"name\": \"Game\"}\n")
    _,there:=read(b_root,"levels/one.txt")
    testing.expect(t,!there,"a path the list leaves out is not written")
    lacking,le:=remote.files_lacking(&bo.s,first)
    testing.expectf(t,le==.None && len(lacking)==2,"the files the list leaves out did not come: %v %d",le,len(lacking))
    if !testing.expect_value(t,project_open(&b,b_root,&bo.s),vcs.Error.None) {return}
    defer project_close(&b)
    testing.expectf(t,len(b.workspace.state.only)==2 && b.workspace.state.only[0]=="assets/a.txt" && b.workspace.state.only[1]=="project.mirai","the list stays with the workspace: %v",b.workspace.state.only[:])

    // Its commits and publishes keep what is absent as it was.
    write(t,b_root,"assets/a.txt","bo's\n")
    _,_,pe=publish(&b,&bo.team,{closing="from bo"},nil)
    testing.expectf(t,pe==.None,"publish: %s",bo.team.why)
    _,pe=pull(&a,&ana.team,"",nil)
    testing.expectf(t,pe==.None,"pull: %s",ana.team.why)
    testing.expect_value(t,read_text(a_root,"assets/a.txt"),"bo's\n")
    testing.expect_value(t,read_text(a_root,"levels/one.txt"),"level one\n")
    testing.expect(t,read_text(a_root,"levels/big.txt")==big,"an absent file goes through a publish untouched")

    // Another machine's edit of an absent file moves its entry and nothing on disk.
    write(t,a_root,"levels/one.txt","level one, again\n")
    _,_,pe=publish(&a,&ana.team,{closing="level"},nil)
    testing.expectf(t,pe==.None,"publish: %s",ana.team.why)
    _,pe=pull(&b,&bo.team,"",nil)
    testing.expectf(t,pe==.None,"pull: %s",bo.team.why)
    _,there=read(b_root,"levels/one.txt")
    testing.expect(t,!there,"still absent")
    status,se:=vcs.workspace_status(&b.workspace,context.temp_allocator)
    testing.expectf(t,se==.None && len(status.changes)==0,"an absent file is no change: %v",status.changes)

    // Taken in, it comes as main has it; left out again, it leaves the disk and stays in the tree.
    written,oe2:=only_set(&b,&bo.team,{"assets/a.txt","levels/one.txt"})
    testing.expectf(t,oe2==.None && written==1,"the path taken in is written: %v %d %s",oe2,written,bo.team.why)
    testing.expect_value(t,read_text(b_root,"levels/one.txt"),"level one, again\n")
    _,there=read(b_root,"levels/big.txt")
    testing.expect(t,!there,"what the list still leaves out stays absent")
    _,oe2=only_set(&b,&bo.team,{"assets/a.txt"})
    testing.expect_value(t,oe2,vcs.Error.None)
    testing.expect_value(t,read_text(b_root,"levels/one.txt"),"level one, again\n")
    dropped,de:=only_drop(&b,&bo.team)
    testing.expectf(t,de==.None && dropped==1,"what the list leaves out and nobody changed leaves the disk: %v %d",de,dropped)
    _,there=read(b_root,"levels/one.txt")
    testing.expect(t,!there,"it left the disk")
    revision,ce2:=commit(&b,&bo.team,"after the drop",nil,nil)
    testing.expectf(t,ce2==.None,"commit: %s",bo.team.why)
    c,_:=vcs.change_get(&bo.s,revision,context.temp_allocator)
    entry,_:=vcs.tree_entry(&bo.s,c.tree,"levels/one.txt")
    big_entry,_:=vcs.tree_entry(&bo.s,c.tree,"levels/big.txt")
    testing.expect(t,entry.address!={} && big_entry.address!={},"the commit keeps what is absent")
}
