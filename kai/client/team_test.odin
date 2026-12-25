package client

import "core:fmt"
import "core:os"
import "base:runtime"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "core:unicode/utf8"
import "mirai:std/base"
import "mirai:store"
import vcs "mirai:kai"
import kcache "mirai:kai/cache"
import "mirai:kai/authority"
import "mirai:kai/hub"
import "mirai:kai/remote"

// A machine of these tests: its store and what it holds of its teams.
@(private="file")
Team_Machine :: struct {
    s:store.Store,
    machine:remote.Machine,
    folder:string,
}

@(private="file")
team_open :: proc(t:^testing.T,x:^Team_Machine,folder,name:string) -> bool {
    x.folder=strings.concatenate({folder,"/",name},context.temp_allocator)
    e:store.Error
    x.s,e=store.open(strings.concatenate({x.folder,"/store"},context.temp_allocator))
    if !testing.expect_value(t,e,store.Error.None) {return false}
    if !testing.expect_value(t,remote.machine_open(&x.machine,&x.s),vcs.Error.None) {return false}
    return testing.expect_value(t,remote.machine_profile_set(&x.machine,name,"laptop"),vcs.Error.None)
}

@(private="file")
team_close :: proc(x:^Team_Machine) {
    remote.machine_close(&x.machine)
    store.close(&x.s)
}

// The team server of a test, on a port of the system's choice.
@(private="file")
server_open :: proc(t:^testing.T,sv:^hub.Server,folder:string,idle:time.Duration=0,port:=-1,pauses:^hub.Pauses=nil) -> bool {
    why,ok:=hub.server_start(sv,{root=strings.concatenate({folder,"/server"},context.temp_allocator),host="127.0.0.1",port=port,open=true,idle=idle,pauses=pauses,
                                 cache_quota=hub.CACHE_QUOTA})
    return testing.expectf(t,ok,"the server starts: %s",why)
}

@(private="file")
test_server :: proc(sv:^hub.Server) -> string {
    return hub.server_name(sv,fmt.tprintf("127.0.0.1:%d",sv.port))
}

// A host that names a project by the file it keeps its name in, which a
// workspace of some paths holds too.
@(private="file")
titled :: proc() -> Host {
    return {manifest="project.mirai",title=proc(data:rawptr,root:string) -> string {
        text:=read_text(root,"project.mirai")
        name:=strings.trim_prefix(text,"{\"name\": \"")
        return len(name)<len(text)?strings.trim_suffix(name,"\"}\n"):""
    }}
}

@(private)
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

@(private)
read_text :: proc(root,path:string) -> string {
    text,ok:=read(root,path)
    return ok?text:"<missing>"
}

// What the editor and the launcher do with a project of a team, without a terminal: a
// project is published to main of a team on a server (the team names the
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
    if !testing.expect_value(t,project_create(&p,root,&mac.s,titled()),vcs.Error.None) {return}
    defer project_close(&p)
    team,oe:=remote.machine_team_create(&mac.machine,test_server(&sv),"studio",sv.operator)
    if !testing.expectf(t,oe==.None,"the team is made: %s",mac.machine.why) {return}
    link,je:=project_join(&p,&mac.machine,team,.Public)
    testing.expectf(t,je==.None,"the project joins the team: %s",mac.machine.why)
    first,moved,pe:=publish(&p,&mac.machine,{closing="first version"},nil)
    if !testing.expectf(t,pe==.None,"publish: %v %s",pe,mac.machine.why) {return}
    testing.expectf(t,moved.chunks>0 && moved.bytes>0 && strings.contains(publish_text("abc",moved),"uploaded"),"the publish says what it uploaded: %v",moved)
    v:Team_View
    testing.expect_value(t,team_view(&mac.machine,team,&v),vcs.Error.None)
    testing.expectf(t,len(v.repos)==1 && v.repos[0].name=="Lighthouse" && v.repos[0].access==.Public && v.repos[0].main!="" && v.repos[0].linked,"the repository is named as the project, public, on main: %v",v.repos)
    testing.expect_value(t,v.repos[0].main_state,Repo_Main_State.Here)
    testing.expectf(t,v.role=="admin" && len(v.members)==1 && v.members[0].you,"its maker is its admin: %v",v)

    text,ie:=remote.machine_invite(&mac.machine,team,.Writer,"")
    testing.expectf(t,ie==.None,"the admin invites: %s",mac.machine.why)
    testing.expect_value(t,team_view(&mac.machine,team,&v),vcs.Error.None)
    testing.expect_value(t,len(v.invites),1)
    joined,ne:=remote.machine_join(&pc.machine,text)
    if !testing.expectf(t,ne==.None && joined==team,"join: %v %s",ne,pc.machine.why) {return}
    _,again:=remote.machine_join(&pc.machine,text)
    testing.expect(t,again!=.None,"an invite admits one device once")
    testing.expect_value(t,team_view(&pc.machine,team,&v),vcs.Error.None)
    testing.expectf(t,v.repos[0].main_state==.Unpublished && !v.repos[0].linked,"what the team lists shows before anything is pulled: %v",v.repos)
    testing.expect_value(t,teams_sync(&pc.machine),1)
    testing.expect_value(t,team_view(&pc.machine,team,&v),vcs.Error.None)
    testing.expectf(t,v.repos[0].main_state==.Here && v.repos[0].size!=nil,"once read from the server, main's history is here: %v",v.repos)

    // Pull into an empty folder: the workspace, main and its files.
    clone_root:=strings.concatenate({pc.folder,"/Lighthouse"},context.temp_allocator)
    progress:remote.Progress
    pulled,ce:=project_clone_folder(&pc.s,&pc.machine,clone_root,team,link.repo,{},&progress)
    if !testing.expectf(t,ce==.None,"pull: %v %s",ce,pc.machine.why) {return}
    testing.expectf(t,pulled.bytes>0 && !pulled.up_to_date && !pulled.offline && pulled.conflicts==0,"the pull brought main: %v",pulled)
    if made,me:=vcs.commit_get(&pc.s,pulled.revision,context.temp_allocator);testing.expect_value(t,me,vcs.Error.None) {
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
    _,xe:=project_clone_folder(&pc.s,&pc.machine,stray_root,team,link.repo)
    _,stray_linked:=remote.machine_link_of(&pc.machine,stray_repo)
    testing.expectf(t,xe==.Invalid_Argument && strings.contains(pc.machine.why,"a workspace already") && !stray_linked && read_text(stray_root,"assets/readme.txt")=="<missing>","a pull into a workspace of another history is refused: %v %s",xe,pc.machine.why)
    q:Project
    if !testing.expect_value(t,project_open(&q,clone_root,&pc.s),vcs.Error.None) {return}
    defer project_close(&q)

    // The second machine commits: the commit asks the server nothing, and is
    // what its backup then sends. Backed up, the first sees it by who and
    // where, and a switch to it brings its files; main stays.
    write(t,clone_root,"assets/readme.txt","committed on the PC\n")
    committed,me:=commit(&q,&pc.machine,"a commit",nil,nil)
    if !testing.expectf(t,me==.None,"commit: %s",pc.machine.why) {return}
    testing.expect_value(t,teams_sync(&mac.machine),1)
    list:=make([dynamic]Shared_Branch,context.temp_allocator)
    repo_branches(&mac.machine,team,link.repo,&list)
    testing.expectf(t,len(list)==1,"a commit not backed up shows on no other machine: %v",list)
    to,pending,any:=backup_pending(&pc.s,&pc.machine,clone_root)
    if !testing.expect(t,any && pending==committed && to.team==link.team && to.repo==link.repo,"the commit is what a backup sends") {return}
    sent,se:=backup(&pc.s,&pc.machine,to,pending)
    if !testing.expectf(t,se==.None && sent.chunks>0,"backup: %v %s",se,pc.machine.why) {return}
    _,_,any=backup_pending(&pc.s,&pc.machine,clone_root)
    testing.expect(t,!any,"what the server holds is backed up once")
    testing.expect_value(t,teams_sync(&mac.machine),1)
    clear(&list)
    repo_branches(&mac.machine,team,link.repo,&list)
    seen:=false
    for b in list {seen||=b.name=="Ben@laptop" && b.by==pc.machine.identity.key && b.target==committed && b.here}
    if !testing.expectf(t,seen,"the first machine sees the commit as Ben@laptop: %v",list) {return}
    main_target,_:=remote.machine_branch(&mac.machine,team,link.repo,vcs.BRANCH_DEFAULT)
    testing.expect(t,main_target==first,"a backup moves main on no machine")
    on,we:=revision_resolve(&p,&mac.machine,"Ben@laptop")
    testing.expect(t,we==.None && on==committed,"the commit resolves by who and where")
    lacking,_:=remote.files_lacking(&mac.s,on,nil)
    testing.expectf(t,len(lacking)==1,"only its history came, the file it changed is on the server: %d",len(lacking))
    _,sw:=switch_to(&p,&mac.machine,{parents={on},onto="main"},nil)
    testing.expectf(t,sw==.None,"a switch brings the files it lacks by itself: %s",mac.machine.why)
    testing.expect_value(t,read_text(root,"assets/readme.txt"),"committed on the PC\n")

    // A lock says who holds a file before two edit it apart; its holder's
    // publish releases it.
    _,ke:=lock(&q,&pc.machine,"assets/readme.txt")
    testing.expectf(t,ke==.None,"the writer locks a file: %s",pc.machine.why)
    holder,he:=lock(&p,&mac.machine,"assets/readme.txt")
    testing.expectf(t,he==.Locked && holder=="Ben@laptop" && strings.contains(mac.machine.why,"Ben@laptop"),"the lock says who holds it: %v %q",he,mac.machine.why)
    held:=make([dynamic]Lock_View,context.temp_allocator)
    testing.expect_value(t,locks(&p,&mac.machine,&held),vcs.Error.None)
    testing.expectf(t,len(held)==1 && held[0].path=="assets/readme.txt" && !held[0].mine && held[0].holder=="Ben@laptop","the locks of the repository: %v",held)

    // The second machine publishes an edit; the first takes it with a pull.
    write(t,clone_root,"assets/readme.txt","edited on the PC\n")
    second,_,pe2:=publish(&q,&pc.machine,{closing="edit"},nil)
    if !testing.expectf(t,pe2==.None,"the writer publishes: %s",pc.machine.why) {return}
    clear(&held)
    testing.expect_value(t,locks(&p,&mac.machine,&held),vcs.Error.None)
    testing.expect_value(t,len(held),0)
    state:=project_sync_state(&mac.s,&mac.machine,root)
    testing.expectf(t,state.sync==.Synced || state.sync==.Ahead,"the first machine knows of no new main until it asks: %v",state)
    // A publish from where main no longer is moves nothing.
    write(t,root,"assets/mine.txt","the first machine's own\n")
    _,_,stale:=publish(&p,&mac.machine,{closing="mine"},nil)
    testing.expectf(t,stale==.Stale && strings.contains(mac.machine.why,vcs.PROGRAM+" pull"),"a publish behind main is refused, with what to do: %v %s",stale,mac.machine.why)
    main_target,_=remote.machine_branch(&mac.machine,team,link.repo,vcs.BRANCH_DEFAULT)
    testing.expect(t,main_target==second,"main is where the second machine put it")
    state=project_sync_state(&mac.s,&mac.machine,root)
    testing.expectf(t,sync_behind(state.sync) && !state.main_here,"main moved and its files are not here yet: %v",state)
    result,ue:=pull(&p,&mac.machine,"",nil)
    testing.expectf(t,ue==.None && !result.offline && !result.up_to_date && result.conflicts==0,"pull: %v %v %s",ue,result,mac.machine.why)
    testing.expect_value(t,read_text(root,"assets/readme.txt"),"edited on the PC\n")
    testing.expect_value(t,read_text(root,"assets/mine.txt"),"the first machine's own\n")
    third,_,pe3:=publish(&p,&mac.machine,{closing="mine"},nil)
    testing.expectf(t,pe3==.None,"once main is taken, the publish goes: %s",mac.machine.why)

    // With the server down the work goes on: a commit, and a pull of
    // what an earlier pull brought; its backup says why it waits.
    _,pl:=pull(&q,&pc.machine,"",nil)
    testing.expectf(t,pl==.None,"pull: %s",pc.machine.why)
    hub.server_stop(&sv)
    stopped=true
    write(t,clone_root,"assets/offline.txt","made with no server\n")
    _,me=commit(&q,&pc.machine,"offline",nil,nil)
    testing.expectf(t,me==.None,"a commit needs no server: %s",pc.machine.why)
    result,ue=pull(&q,&pc.machine,"",nil)
    testing.expectf(t,ue==.None && result.offline && result.up_to_date,"a pull of what an earlier one brought needs no server: %v %v %s",ue,result,pc.machine.why)
    testing.expect_value(t,read_text(clone_root,"assets/mine.txt"),"the first machine's own\n")
    c,_:=vcs.commit_get(&pc.s,result.revision,context.temp_allocator)
    testing.expect(t,slice.contains(c.parents,third) || reaches(&pc.s,c.parents,third),"the working copy holds main as pulled")
    to,pending,any=backup_pending(&pc.s,&pc.machine,clone_root)
    testing.expect(t,any,"a commit made with no server waits for its backup")
    _,se=backup(&pc.s,&pc.machine,to,pending)
    testing.expectf(t,se==.Unreachable && pc.machine.why!="","a backup says the server does not answer: %v %s",se,pc.machine.why)
}

// A project in no team says which repository it is and the command that links
// it: no team on the machine, a team that lists the repository without a link
// here, one that has another repository of its name, or teams to add it to.
@(test)
a_project_in_no_team_says_how_to_link_it :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-link-why")
    if folder=="" {return}
    sv:hub.Server
    if !server_open(t,&sv,folder) {return}
    defer hub.server_stop(&sv)
    mac:Team_Machine
    if !team_open(t,&mac,folder,"Ana") {return}
    defer team_close(&mac)
    s,machine:=&mac.s,&mac.machine
    root:=strings.concatenate({mac.folder,"/game"},context.temp_allocator)
    write(t,root,"project.mirai","{\"name\": \"Lighthouse\"}\n")
    p:Project
    if !testing.expect_value(t,project_create(&p,root,s,titled()),vcs.Error.None) {return}
    defer project_close(&p)
    id:=p.workspace.repo.id
    repo:=hex(id[:])
    Case :: struct {setup:proc(t:^testing.T,machine:^remote.Machine,sv:^hub.Server,id:vcs.Repo_Id),says:[]string}
    cases:=[]Case{
        {nil,{repo,"this machine is in none",vcs.PROGRAM+" team new"}},
        {proc(t:^testing.T,machine:^remote.Machine,sv:^hub.Server,id:vcs.Repo_Id) {remote.machine_team_create(machine,test_server(sv),"studio",sv.operator)},{repo,vcs.PROGRAM+" publish --team studio "}},
        {proc(t:^testing.T,machine:^remote.Machine,sv:^hub.Server,id:vcs.Repo_Id) {
            team:=remote.machine_team_ids(machine)[0]
            testing.expect_value(t,remote.machine_repo_set(machine,team,{id=vcs.Repo_Id{1=1},name="Lighthouse"}),vcs.Error.None)
        },{repo,"another one",vcs.PROGRAM+" clone studio"}},
        {proc(t:^testing.T,machine:^remote.Machine,sv:^hub.Server,id:vcs.Repo_Id) {
            team:=remote.machine_team_ids(machine)[0]
            testing.expect_value(t,remote.machine_repo_remove(machine,team,vcs.Repo_Id{1=1}),vcs.Error.None)
            testing.expect_value(t,remote.machine_repo_set(machine,team,{id=id,name="Lighthouse",access=.Public}),vcs.Error.None)
        },{repo,"team studio lists it",vcs.PROGRAM+" publish --team studio --access public"}},
    }
    for c in cases {
        if c.setup!=nil {c.setup(t,machine,&sv,id)}
        view:=p.workspace.repo.view_address
        _,_,e:=publish(&p,machine,{},nil)
        testing.expect_value(t,e,vcs.Error.Missing)
        testing.expect(t,p.workspace.repo.view_address==view,"a publish that is refused leaves the working commit as it was")
        for text in c.says {testing.expectf(t,strings.contains(machine.why,text),"%q says %q",machine.why,text)}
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
    s,machine:=&mac.s,&mac.machine
    a_root:=strings.concatenate({mac.folder,"/a"},context.temp_allocator)
    b_root:=strings.concatenate({mac.folder,"/b"},context.temp_allocator)
    write(t,a_root,"project.mirai","{\"name\": \"Lighthouse\"}\n")
    write(t,a_root,"assets/a.txt","one\n")
    a,b:Project
    if !testing.expect_value(t,project_create(&a,a_root,s),vcs.Error.None) {return}
    defer project_close(&a)
    team,oe:=remote.machine_team_create(machine,test_server(&sv),"studio",sv.operator)
    if !testing.expectf(t,oe==.None,"the team is made: %s",machine.why) {return}
    link,je:=project_join(&a,machine,team,.Team)
    testing.expect_value(t,je,vcs.Error.None)
    if _,_,pe:=publish(&a,machine,{closing="first"},nil);!testing.expectf(t,pe==.None,"publish: %s",machine.why) {return}
    if !testing.expectf(t,project_clone(&b,machine,b_root,s,team,link.repo)==.None,"clone: %s",machine.why) {return}
    defer project_close(&b)
    _,ce:=pull(&b,machine,"",nil)
    testing.expect_value(t,ce,vcs.Error.None)
    write(t,a_root,"assets/a.txt","two, from a\n")
    if _,_,pe:=publish(&a,machine,{closing="second"},nil);!testing.expectf(t,pe==.None,"publish: %s",machine.why) {return}

    write(t,b_root,"assets/b.txt","b's own\n")
    _,_,pe:=publish(&b,machine,{closing="from b"},nil)
    testing.expect_value(t,pe,vcs.Error.Stale)
    testing.expectf(t,strings.contains(machine.why,vcs.PROGRAM+" pull"),"the refusal says how to fix it: %s",machine.why)
    c,_:=vcs.commit_get(s,vcs.repo_working(&b.workspace.repo),context.temp_allocator)
    testing.expect_value(t,c.description,"")
    _,ue:=pull(&b,machine,"",nil)
    testing.expectf(t,ue==.None,"pull: %s",machine.why)
    _,_,pe=publish(&b,machine,{closing="from b"},nil)
    testing.expectf(t,pe==.None,"once main is taken, the publish goes: %s",machine.why)
    testing.expect_value(t,read_text(b_root,"assets/a.txt"),"two, from a\n")

    // Another branch the same way, and its retry pulls that branch: main stays where it was.
    main,_:=remote.machine_branch(machine,team,link.repo,vcs.BRANCH_DEFAULT)
    write(t,a_root,"assets/side.txt","a's side\n")
    testing.expect(t,branch_new(&a,machine,"side")==.None && branch_new(&b,machine,"side")==.None,"each goes onto a branch side")
    _,_,pe=publish(&a,machine,{closing="side from a"},nil)
    testing.expectf(t,pe==.None,"a publishes side: %s",machine.why)
    write(t,b_root,"assets/b2.txt","b again\n")
    _,_,pe=publish(&b,machine,{closing="side from b"},nil)
    testing.expectf(t,pe==.Stale && strings.contains(machine.why,"side is at"),"a publish behind side is refused: %v %s",pe,machine.why)
    published,_,re:=publish(&b,machine,{closing="side from b",retry=true},nil)
    side,_:=remote.machine_branch(machine,team,link.repo,"side")
    still,_:=remote.machine_branch(machine,team,link.repo,vcs.BRANCH_DEFAULT)
    testing.expectf(t,re==.None && side==published && still==main,"the retry takes side and publishes it: %v %s",re,machine.why)
    testing.expect_value(t,read_text(b_root,"assets/side.txt"),"a's side\n")
}

// A publish that is refused leaves the repository as it was, whatever refuses
// it: main moved past the working copy, a file in conflict, or the server.
// No operation is written, so a redo has nothing to do again, the working
// commit stays open and main stays where it was. One cut after the server
// moved main and before this machine's operation is closed by the next pull,
// with no conflict and no file lost. The publish that goes is one operation,
// which an undo takes back and a redo does again.
@(test)
a_publish_that_is_refused_leaves_the_working_commit_as_it_was :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-publish-refused")
    if folder=="" {return}
    sv:hub.Server
    if !server_open(t,&sv,folder) {return}
    defer hub.server_stop(&sv)
    mac,pc:Team_Machine
    if !team_open(t,&mac,folder,"Ana") || !team_open(t,&pc,folder,"Ben") {return}
    defer team_close(&mac)
    defer team_close(&pc)
    Env :: struct {mac,pc:^Team_Machine,p,q:^Project,root,clone_root:string,team:vcs.Team_Id}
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
    x.team,oe=remote.machine_team_create(&mac.machine,test_server(&sv),"studio",sv.operator)
    if !testing.expectf(t,oe==.None,"the team is made: %s",mac.machine.why) {return}
    if _,_,pe:=publish(&p,&mac.machine,{closing="first",join=true,team=x.team},nil);!testing.expectf(t,pe==.None,"publish: %s",mac.machine.why) {return}
    invite,_:=remote.machine_invite(&mac.machine,x.team,.Writer,"")
    if _,je:=remote.machine_join(&pc.machine,invite);!testing.expectf(t,je==.None,"join: %s",pc.machine.why) {return}
    if _,ce:=project_clone_folder(&pc.s,&pc.machine,x.clone_root,x.team,p.workspace.repo.id);!testing.expectf(t,ce==.None,"pull into a folder: %s",pc.machine.why) {return}
    if !testing.expect_value(t,project_open(&q,x.clone_root,&pc.s),vcs.Error.None) {return}
    defer project_close(&q)

    Case :: struct {name:string,prepare:proc(t:^testing.T,x:^Env),refused:vcs.Error,says:string}
    cases:=[]Case{
        {"main moved past it",proc(t:^testing.T,x:^Env) {
            write(t,x.root,"a.txt","ana\n")
            _,_,pe:=publish(x.p,&x.mac.machine,{closing="second"},nil)
            testing.expectf(t,pe==.None,"publish: %s",x.mac.machine.why)
            write(t,x.clone_root,"a.txt","ben\n")
        },.Stale,vcs.PROGRAM+" pull"},
        {"a file in conflict",proc(t:^testing.T,x:^Env) {
            pulled,ue:=pull(x.q,&x.pc.machine,"",nil)
            testing.expectf(t,ue==.None && pulled.conflicts==1,"the pull merges main, and the line both changed is a conflict: %v %v %s",ue,pulled,x.pc.machine.why)
        },.Invalid_Argument,vcs.PROGRAM+" resolve"},
        {"the server refuses it",proc(t:^testing.T,x:^Env) {
            // Resolved, and a reader on the server while this machine still reads itself a writer.
            resolved,re:=conflicts_take(&x.q.workspace,{},.Ours)
            testing.expect(t,re==.None && resolved==1)
            ben:=authority.Member{key=x.pc.machine.identity.key,role=.Reader,name="Ben",device="laptop"}
            testing.expectf(t,remote.machine_member_set(&x.mac.machine,x.team,ben)==.None,"the admin makes the writer a reader: %s",x.mac.machine.why)
        },.Unauthorized,"a writer of the repository"},
    }
    w:=&q.workspace
    for c in cases {
        c.prepare(t,&x)
        _,se:=snapshot(w)
        testing.expect_value(t,se,vcs.Error.None)
        view,op,working:=w.repo.view_address,w.repo.op,vcs.repo_working(&w.repo)
        main,_:=remote.machine_branch(&mac.machine,x.team,p.workspace.repo.id,vcs.BRANCH_DEFAULT)
        _,_,pe:=publish(&q,&pc.machine,{closing="from ben"},nil)
        testing.expectf(t,pe==c.refused && strings.contains(pc.machine.why,c.says),"%s: refused as %v, saying %q: %v %s",c.name,c.refused,c.says,pe,pc.machine.why)
        held,_:=vcs.commit_get(&pc.s,vcs.repo_working(&w.repo),context.temp_allocator)
        testing.expectf(t,w.repo.op==op && w.repo.view_address==view && vcs.repo_working(&w.repo)==working && held.description=="","%s: no operation is written and the working commit is as it was",c.name)
        _,re:=redo(w,1,nil)
        testing.expectf(t,re==.Missing && w.repo.op==op,"%s: a redo has nothing to do again: %v",c.name,re)
        testing.expect_value(t,teams_sync(&mac.machine),1)
        after,_:=remote.machine_branch(&mac.machine,x.team,p.workspace.repo.id,vcs.BRANCH_DEFAULT)
        testing.expectf(t,main!={} && after==main,"%s: main stays where it was",c.name)
    }
    ben:=authority.Member{key=pc.machine.identity.key,role=.Writer,name="Ben",device="laptop"}
    testing.expect_value(t,remote.machine_member_set(&mac.machine,x.team,ben),vcs.Error.None)
    testing.expect_value(t,teams_sync(&pc.machine),1)

    // The server moves main and this machine's operation is cut: the log is as it was and the
    // working commit open. Files written since stay its own when the next pull closes it.
    op,working:=w.repo.op,vcs.repo_working(&w.repo)
    w.repo.cut_commit=true
    _,_,pe:=publish(&q,&pc.machine,{closing="from ben"},nil)
    testing.expectf(t,pe==.Io && strings.contains(pc.machine.why,vcs.PROGRAM+" pull") && w.repo.op==op && vcs.repo_working(&w.repo)==working,"a publish cut after the server took it says a pull closes it: %v %s",pe,pc.machine.why)
    testing.expect_value(t,teams_sync(&mac.machine),1)
    main,_:=remote.machine_branch(&mac.machine,x.team,p.workspace.repo.id,vcs.BRANCH_DEFAULT)
    closed,_:=vcs.commit_get(&pc.s,main,context.temp_allocator)
    open,_:=vcs.commit_get(&pc.s,working,context.temp_allocator)
    testing.expect(t,main!={} && closed.id==open.id && closed.description=="from ben","main is the working commit as the publish closed it")
    write(t,x.clone_root,"since.txt","written since\n")
    pulled,ue:=pull(&q,&pc.machine,"",nil)
    testing.expectf(t,ue==.None && pulled.conflicts==0 && len(w.state.conflicts)==0,"the pull closes it with no conflict: %v %v %s",ue,pulled,pc.machine.why)
    now,_:=vcs.commit_get(&pc.s,vcs.repo_working(&w.repo),context.temp_allocator)
    rows:=make([dynamic]Changed,context.temp_allocator)
    testing.expect_value(t,changes(w,vcs.repo_working(&w.repo),&rows),vcs.Error.None)
    testing.expectf(t,len(now.parents)==1 && now.parents[0]==main && len(rows)==1 && rows[0].path=="since.txt","the working copy stands on main with what was written since: %v",rows[:])
    testing.expect_value(t,read_text(x.clone_root,"a.txt"),"ben\n")
    testing.expect_value(t,read_text(x.clone_root,"since.txt"),"written since\n")

    // The publish that goes is one operation: an undo takes it back, saying it is published, and a redo does it again.
    op=w.repo.op
    _,_,pe=publish(&q,&pc.machine,{closing="since"},nil)
    testing.expectf(t,pe==.None,"once nothing refuses it, the publish goes: %s",pc.machine.why)
    newest,_:=vcs.op_get(&pc.s,w.repo.op,context.temp_allocator)
    testing.expect(t,len(newest.parents)==1 && newest.parents[0]==op,"a publish is one operation")
    view:=w.repo.view_address
    done,de:=undo(w,&pc.machine,1,"",nil)
    testing.expectf(t,de==.None && done.steps==1 && done.published,"an undo takes the publish back and says it is published: %v %v",de,done)
    _,re:=redo(w,1,nil)
    testing.expectf(t,re==.None && w.repo.view_address==view,"a redo closes it again: %v",re)
    testing.expect_value(t,read_text(x.clone_root,"since.txt"),"written since\n")
}

// A merge brings from the team's server the files of what it takes
// and of the commit both come from, which their merge reads: a line each
// changed apart from it merges, with nothing missing.
@(test)
a_merge_brings_the_files_of_what_both_come_from :: proc(t:^testing.T) {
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
    team,oe:=remote.machine_team_create(&mac.machine,test_server(&sv),"studio",sv.operator)
    if !testing.expectf(t,oe==.None,"the team is made: %s",mac.machine.why) {return}
    origin,_,pe:=publish(&p,&mac.machine,{closing="origin",join=true,team=team},nil)
    if !testing.expectf(t,pe==.None,"publish: %s",mac.machine.why) {return}
    // Two commits on the origin, each with a line of its own: main and side.
    write(t,root,"notes.txt","ONE, on main\ntwo\nthree\n")
    main,_,me:=publish(&p,&mac.machine,{closing="main's line"},nil)
    _,se:=switch_to(&p,&mac.machine,{parents={origin},onto="side"},nil)
    write(t,root,"notes.txt","one\ntwo\nTHREE, on side\n")
    side,_,de:=publish(&p,&mac.machine,{closing="side's line"},nil)
    if !testing.expectf(t,me==.None && se==.None && de==.None,"main and side are published: %v %v %v %s",me,se,de,mac.machine.why) {return}

    // Another machine has their history and none of their files.
    invite,_:=remote.machine_invite(&mac.machine,team,.Writer,"")
    if _,je:=remote.machine_join(&pc.machine,invite);!testing.expectf(t,je==.None,"join: %s",pc.machine.why) {return}
    clone_root:=strings.concatenate({pc.folder,"/game"},context.temp_allocator)
    if !testing.expectf(t,project_clone(&q,&pc.machine,clone_root,&pc.s,team,p.workspace.repo.id)==.None,"a workspace of the repository: %s",pc.machine.why) {return}
    defer project_close(&q)
    testing.expect_value(t,teams_sync(&pc.machine),1)
    taken,we:=merge(&q,&pc.machine,"main@team",nil)
    testing.expectf(t,we==.None && taken.forward,"main goes to the team's: %v %s",we,pc.machine.why)
    taken,we=merge(&q,&pc.machine,"side",nil)
    testing.expectf(t,we==.None && taken.commit!={} && strings.contains(taken_text(&q,taken),"Merged side into main"),"the two merge: %v %s %s",we,pc.machine.why,taken_text(&q,taken))
    testing.expect_value(t,read_text(clone_root,"notes.txt"),"ONE, on main\ntwo\nTHREE, on side\n")
}

// What each verb does in each state of a project: it acts, or refuses and
// says what to do. A folder with no workspace, or with one of another store,
// is refused when it opens; then, by row, a project in no team, one that is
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
    team,oe:=remote.machine_team_create(&mac.machine,test_server(&sv),"studio",sv.operator)
    if !testing.expectf(t,oe==.None,"the team is made: %s",mac.machine.why) {return}
    invite,_:=remote.machine_invite(&mac.machine,team,.Reader,"")
    if _,je:=remote.machine_join(&pc.machine,invite);!testing.expectf(t,je==.None,"join: %s",pc.machine.why) {return}

    // A folder that opens no workspace says why, and what makes it one.
    bare:=strings.concatenate({mac.folder,"/bare"},context.temp_allocator)
    write(t,bare,"project.mirai","{\"name\": \"Bare\"}\n")
    closed:Project
    ne:=project_open(&closed,bare,&mac.s)
    testing.expectf(t,ne==.Missing && strings.contains(open_why(bare,ne),vcs.PROGRAM+" init"),"a folder with no workspace: %v %s",ne,open_why(bare,ne))
    testing.expect_value(t,project_create(&closed,bare,&mac.s),vcs.Error.None)
    project_close(&closed)
    ne=project_open(&closed,bare,&other.s)
    testing.expectf(t,ne!=.None && strings.contains(open_why(bare,ne),"--store"),"a workspace of another store: %v %s",ne,open_why(bare,ne))

    State :: enum {In_No_Team,On_Main,Behind,Conflicted,Reader,Offline}
    Verb :: enum {Status,Commit,Pull,Switch,Resolve,Undo,Redo,Restore,Lock,Publish}
    Env :: struct {mac,pc:^Team_Machine,sv:^hub.Server,team:vcs.Team_Id,a,b:Project,p:^Project,machine:^remote.Machine,root:string}
    // The project of a state, open in x.p with the team that works on it.
    enter :: proc(t:^testing.T,x:^Env,state:State) -> bool {
        name:=fmt.tprintf("%v",state)
        a_root:=strings.concatenate({x.mac.folder,"/",name},context.temp_allocator)
        write(t,a_root,"project.mirai",fmt.tprintf("{{\"name\": \"%s\"}}\n",name))
        write(t,a_root,"a.txt","base\n")
        if !testing.expect_value(t,project_create(&x.a,a_root,&x.mac.s),vcs.Error.None) {return false}
        x.p,x.machine,x.root=&x.a,&x.mac.machine,a_root
        if state==.In_No_Team {
            commit(&x.a,&x.mac.machine,"first",nil,nil)
            write(t,a_root,"b.txt","mine\n")
            return true
        }
        if _,_,e:=publish(&x.a,&x.mac.machine,{closing="first",join=true,team=x.team},nil);!testing.expectf(t,e==.None,"%s: publish: %s",name,x.mac.machine.why) {return false}
        if state==.On_Main {return true}
        if state==.Offline {
            write(t,a_root,"b.txt","mine\n")
            hub.server_stop(x.sv)
            return true
        }
        // Another workspace of the repository: this machine's, or the reader's.
        on:=state==.Reader?x.pc:x.mac
        b_root:=strings.concatenate({on.folder,"/",name,"-b"},context.temp_allocator)
        if state==.Reader {testing.expect_value(t,teams_sync(&on.machine),1)}
        if _,e:=project_clone_folder(&on.s,&on.machine,b_root,x.team,x.a.workspace.repo.id);!testing.expectf(t,e==.None,"%s: pull into a folder: %s",name,on.machine.why) {return false}
        if !testing.expect_value(t,project_open(&x.b,b_root,&on.s),vcs.Error.None) {return false}
        x.p,x.machine,x.root=&x.b,&on.machine,b_root
        if state!=.Reader {
            write(t,a_root,"a.txt","ana\n")
            if _,_,e:=publish(&x.a,&x.mac.machine,{closing="second"},nil);!testing.expectf(t,e==.None,"%s: publish: %s",name,x.mac.machine.why) {return false}
        }
        write(t,b_root,state==.Conflicted?"a.txt":"b.txt","mine\n")
        if state==.Conflicted {
            pulled,e:=pull(&x.b,&on.machine,"",nil)
            if !testing.expectf(t,e==.None && pulled.conflicts==1,"%s: the pull leaves a conflict: %v %s",name,e,on.machine.why) {return false}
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
        case .Commit: _,e=commit(x.p,x.machine,"",nil,nil)
        case .Pull: _,e=pull(x.p,x.machine,"",nil)
        case .Switch: _,e=switch_to(x.p,x.machine,{parents={parent},onto="main"},nil)
        case .Resolve: _,e=conflicts_take(w,{},.Ours)
        case .Undo: _,e=undo(w,x.machine,1,"",nil)
        case .Redo: _,e=redo(w,1,nil)
        case .Restore: e=restore(w,parent,nil,nil)
        case .Lock:
            if _,e=lock(x.p,x.machine,"a.txt");e==.None {unlock(x.p,x.machine,{"a.txt"})}
        case .Publish: _,_,e=publish(x.p,x.machine,{closing="work"},nil)
        }
        return e
    }
    Cell :: struct {refused:vcs.Error,says:string}
    acts:=Cell{}
    in_no_team:=Cell{.Missing,vcs.PROGRAM+" publish --team studio"}
    table:=[State][Verb]Cell{
        .In_No_Team={.Pull=in_no_team,.Lock=in_no_team,.Publish=in_no_team,.Status=acts,.Commit=acts,.Switch=acts,.Resolve=acts,.Undo=acts,.Redo=acts,.Restore=acts},
        .On_Main={.Commit={.Invalid_Argument,"change a file or give a description"},.Status=acts,.Pull=acts,.Switch=acts,.Resolve=acts,.Undo=acts,.Redo=acts,.Restore=acts,.Lock=acts,.Publish=acts},
        .Behind={.Publish={.Stale,vcs.PROGRAM+" pull"},.Lock={.Stale,vcs.PROGRAM+" pull"},.Status=acts,.Commit=acts,.Pull=acts,.Switch=acts,.Resolve=acts,.Undo=acts,.Redo=acts,.Restore=acts},
        .Conflicted={.Publish={.Invalid_Argument,vcs.PROGRAM+" resolve"},.Status=acts,.Commit=acts,.Pull=acts,.Switch=acts,.Resolve=acts,.Undo=acts,.Redo=acts,.Restore=acts,.Lock=acts},
        .Reader={.Lock={.Unauthorized,""},.Publish={.Unauthorized,"a writer"},.Status=acts,.Commit=acts,.Pull=acts,.Switch=acts,.Resolve=acts,.Undo=acts,.Redo=acts,.Restore=acts},
        .Offline={.Lock={.Unreachable,""},.Publish={.Unreachable,""},.Status=acts,.Commit=acts,.Pull=acts,.Switch=acts,.Resolve=acts,.Undo=acts,.Redo=acts,.Restore=acts},
    }
    x:=new(Env,context.temp_allocator)
    x.mac,x.pc,x.sv,x.team=&mac,&pc,&sv,team
    for state in State {
        entered:=enter(t,x,state)
        stopped||=state==.Offline
        for verb in Verb {
            if !entered {break}
            w:=&x.p.workspace
            snapshot(w)
            view,op:=w.repo.view_address,w.repo.op
            x.machine.why=""
            e:=run(x,verb)
            want:=table[state][verb]
            testing.expectf(t,e==want.refused && (want.says=="" || strings.contains(x.machine.why,want.says)),"%v, %v: %v saying %q, not %v %q",state,verb,want.refused,want.says,e,x.machine.why)
            if e!=.None {
                testing.expectf(t,w.repo.view_address==view && w.repo.op==op,"%v, %v: a verb that refuses leaves the project as it was, with no operation",state,verb)
            } else if w.repo.op!=op && verb!=.Undo && verb!=.Redo {
                did:=w.repo.view_address
                _,ue:=undo(w,x.machine,0,hex(op[:]),nil)
                testing.expectf(t,ue==.None && w.repo.view_address==view,"%v, %v: an undo to where it began takes it back: %v",state,verb,ue)
                _,re:=redo(w,1,nil)
                testing.expectf(t,re==.None && w.repo.view_address==did,"%v, %v: one redo does it all again: %v",state,verb,re)
                _,ue=undo(w,x.machine,0,hex(op[:]),nil)
                testing.expectf(t,ue==.None && w.repo.view_address==view,"%v, %v: and the undo to where it began takes it back again: %v",state,verb,ue)
            }
        }
        if x.b.workspace.root!="" {project_close(&x.b)}
        if x.a.workspace.root!="" {project_close(&x.a)}
        x.a,x.b={},{}
    }
}

// What a repository anyone reads would take is asked of the names of the
// paths its commits add, on every route up: the first publish refuses before
// it makes the repository, a publish asks the team's server whether the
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
    team,oe:=remote.machine_team_create(&mac.machine,test_server(&sv),"studio",sv.operator)
    if !testing.expectf(t,oe==.None,"the team is made: %s",mac.machine.why) {return}
    root:=strings.concatenate({mac.folder,"/game"},context.temp_allocator)
    write(t,root,"project.mirai","{\"name\": \"Lighthouse\"}\n")
    write(t,root,vcs.IGNORE_FILE,"# this project leaves nothing out\n")
    write(t,root,"deploy/credentials.json","{}\n")
    p:Project
    if !testing.expect_value(t,project_create(&p,root,&mac.s),vcs.Error.None) {return}
    defer project_close(&p)
    w:=&p.workspace
    paths :: proc(t:^testing.T,w:^vcs.Workspace) -> string {
        c,_:=vcs.commit_get(w.repo.s,vcs.repo_working(&w.repo),context.temp_allocator)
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
    for pattern in strings.split_lines(vcs.SECRET_PATTERNS,context.temp_allocator) {
        if pattern=="" {continue}
        named,_:=strings.replace_all(pattern,"*","x",context.temp_allocator)
        _,_,hit:=vcs.ignore_path(&defaults,fmt.tprintf("deploy/%s",named))
        testing.expectf(t,hit,"%s is left out of a new project",pattern)
    }

    // The first publish to a public repository refuses before the repository is made or linked.
    working:=vcs.repo_working(&w.repo)
    _,_,pe:=publish(&p,&mac.machine,{closing="first",join=true,team=team,access=.Public},nil)
    testing.expect_value(t,pe,vcs.Error.Invalid_Argument)
    testing.expectf(t,strings.contains(mac.machine.why,"deploy/credentials.json") && !strings.contains(mac.machine.why,"(commit") && strings.contains(mac.machine.why,vcs.IGNORE_FILE),"the refusal names the path and what to do: %s",mac.machine.why)
    testing.expect(t,vcs.repo_working(&w.repo)==working,"the working commit stays open as it was")
    v:Team_View
    testing.expect_value(t,team_view(&mac.machine,team,&v),vcs.Error.None)
    testing.expectf(t,len(v.repos)==0,"no repository was made: %v",v.repos)
    _,linked:=remote.machine_link_of(&mac.machine,w.repo.id)
    testing.expect(t,!linked,"the project is in no team")

    // A line of the list takes it out of the working commit, and the file stays.
    write(t,root,vcs.IGNORE_FILE,"credentials.json\n")
    _,_,pe=publish(&p,&mac.machine,{closing="first",join=true,team=team,access=.Public},nil)
    if !testing.expectf(t,pe==.None,"publish: %v %s",pe,mac.machine.why) {return}
    testing.expect_value(t,read_text(root,"deploy/credentials.json"),"{}\n")
    testing.expect_value(t,paths(t,w),".kaiignore project.mirai")

    // The backup of a commit that adds one refuses as a publish does: nothing goes up.
    long:=strings.repeat("\xc3\xb1",40,context.temp_allocator)
    write(t,root,"keys/id_rsa","key\n")
    for k in 0..<3 {write(t,root,fmt.tprintf("keys/%s/%d/server.pem",long,k),"pem\n")}
    _,ce:=commit(&p,&mac.machine,"keys",nil,nil)
    if !testing.expectf(t,ce==.None,"commit: %s",mac.machine.why) {return}
    l,pending,any:=backup_pending(w.repo.s,&mac.machine,root)
    if !testing.expect(t,any,"the commit waits to go up") {return}
    _,be:=backup(w.repo.s,&mac.machine,l,pending)
    testing.expect_value(t,be,vcs.Error.Invalid_Argument)
    why:=mac.machine.why
    testing.expectf(t,strings.contains(why,"backup") && strings.contains(why,"(commit ") && strings.contains(why,", ...") && len(why)<=REFUSAL_BYTES_MAX && utf8.valid_string(why),"the refusal names three paths and their commit within a job's text: %d %s",len(why),why)
    _,_,still:=backup_pending(w.repo.s,&mac.machine,root)
    testing.expect(t,still,"the commit is not on the server")

    // A publish refuses a commit that added one though a later commit removed it: the history would carry its bytes.
    os.remove_all(strings.concatenate({root,"/keys"},context.temp_allocator))
    write(t,root,"assets/a.txt","one\n")
    _,_,pe=publish(&p,&mac.machine,{closing="second"},nil)
    testing.expect_value(t,pe,vcs.Error.Invalid_Argument)
    testing.expectf(t,strings.contains(mac.machine.why,"keys/id_rsa (commit "),"the refusal names the commit that added it: %s",mac.machine.why)

    // A repository of the team alone takes what it is given, until it is made public: what this machine kept of the team does not decide.
    inner:=strings.concatenate({mac.folder,"/inner"},context.temp_allocator)
    write(t,inner,"project.mirai","{\"name\": \"Inner\"}\n")
    write(t,inner,vcs.IGNORE_FILE,"# this project leaves nothing out\n")
    write(t,inner,"deploy/credentials.json","{}\n")
    q:Project
    if !testing.expect_value(t,project_create(&q,inner,&mac.s),vcs.Error.None) {return}
    defer project_close(&q)
    _,_,pe=publish(&q,&mac.machine,{closing="first",join=true,team=team},nil)
    if !testing.expectf(t,pe==.None,"a repository of the team alone publishes it: %v %s",pe,mac.machine.why) {return}
    hex:[32]u8
    name:=strings.concatenate({remote.TEAM_PREFIX,vcs.team_ref_name(team,&hex)},context.temp_allocator)
    revisions,doc,te:=vcs.told_get(&mac.s,name)
    if !testing.expect_value(t,te,vcs.Error.None) {return}
    ql,_:=remote.machine_link_of(&mac.machine,q.workspace.repo.id)
    // Nor is it made public by any command while its history holds the path.
    public :: proc(mac:^Team_Machine,team:vcs.Team_Id,repo:vcs.Repo_Id) -> bool {
        o,_,_:=remote.machine_team(&mac.machine,team)
        x,_:=authority.team_repo(&o,repo)
        return x.access==.Public
    }
    for how in 0..<2 {
        ae:vcs.Error
        if how==0 {ae=repo_access_set(&mac.machine,team,ql.repo,{access=authority.Repo_Access.Public})} else {_,ae=project_join(&q,&mac.machine,team,.Public)}
        testing.expectf(t,ae==.Invalid_Argument && !public(&mac,team,ql.repo) && strings.contains(mac.machine.why,"deploy/credentials.json (commit "),"%d: %v %s",how,ae,mac.machine.why)
    }
    // An admin's word passes this machine's look, and the server's own only once the file was removed for good.
    ae:=repo_access_set(&mac.machine,team,ql.repo,{access=authority.Repo_Access.Public,force=true})
    testing.expectf(t,ae==.Invalid_Argument && !public(&mac,team,ql.repo) && strings.contains(mac.machine.why,"deploy/credentials.json"),"the server refuses: %v %s",ae,mac.machine.why)
    os.remove(strings.concatenate({inner,"/deploy/credentials.json"},context.temp_allocator))
    _,_,pe=publish(&q,&mac.machine,{closing="without it"},nil)
    testing.expectf(t,pe==.None,"publish: %s",mac.machine.why)
    _,oe=obliterate(&mac.machine,team,ql.repo,"deploy/credentials.json",{})
    testing.expectf(t,oe==.None,"obliterate: %s",mac.machine.why)
    ae=repo_access_set(&mac.machine,team,ql.repo,{access=authority.Repo_Access.Public,force=true})
    if !testing.expectf(t,ae==.None && public(&mac,team,ql.repo),"%v %s",ae,mac.machine.why) {return}
    testing.expect_value(t,vcs.told_set(&mac.s,name,revisions,doc),vcs.Error.None)
    write(t,inner,"keys/server.pem","pem\n")
    _,_,pe=publish(&q,&mac.machine,{closing="second"},nil)
    testing.expect_value(t,pe,vcs.Error.Invalid_Argument)
    testing.expectf(t,strings.contains(mac.machine.why,"keys/server.pem"),"the server says the repository is public now: %s",mac.machine.why)
}

// A workspace the team's main moved past is told so without its lock, and a
// pull takes main into it: its local commit and its edit not committed stay,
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
    team,oe:=remote.machine_team_create(&mac.machine,test_server(&sv),"studio",sv.operator)
    if !testing.expectf(t,oe==.None,"the team is made: %s",mac.machine.why) {return}
    link,je:=project_join(&a,&mac.machine,team,.Team)
    testing.expect_value(t,je,vcs.Error.None)
    _,_,pe:=publish(&a,&mac.machine,{closing="first"},nil)
    if !testing.expectf(t,pe==.None,"publish: %s",mac.machine.why) {return}

    // Two more workspaces of the repository on main: b works on it, c does not.
    pulled :: proc(t:^testing.T,mac:^Team_Machine,root:string,team:vcs.Team_Id,repo:vcs.Repo_Id) -> bool {
        q:Project
        if !testing.expectf(t,project_clone(&q,&mac.machine,root,&mac.s,team,repo)==.None,"clone: %s",mac.machine.why) {return false}
        defer project_close(&q)
        _,e:=pull(&q,&mac.machine,"",nil)
        return testing.expectf(t,e==.None,"pull: %s",mac.machine.why)
    }
    b_root:=strings.concatenate({mac.folder,"/b"},context.temp_allocator)
    c_root:=strings.concatenate({mac.folder,"/c"},context.temp_allocator)
    if !pulled(t,&mac,b_root,team,link.repo) || !pulled(t,&mac,c_root,team,link.repo) {return}
    b:Project
    if !testing.expect_value(t,project_open(&b,b_root,&mac.s),vcs.Error.None) {return}
    write(t,b_root,"assets/local.txt","committed here\n")
    _,ne:=working_new(&b.workspace,nil,"",nil,closing="local commit")
    testing.expect_value(t,ne,vcs.Error.None)
    write(t,b_root,"assets/edit.txt","not committed\n")
    write(t,b_root,"assets/clash.txt","ours, on b\n")
    _,se:=snapshot(&b.workspace)
    testing.expect_value(t,se,vcs.Error.None)
    project_close(&b)

    state:=project_sync_state(&mac.s,&mac.machine,b_root)
    testing.expectf(t,state.sync==.Ahead,"b is ahead of main and not behind it: %v",state)
    state=project_sync_state(&mac.s,&mac.machine,c_root)
    testing.expectf(t,state.sync==.Synced,"c is on main: %v",state)

    write(t,a_root,"assets/shared.txt","one\ntwo\nthree\nfour\n")
    write(t,a_root,"assets/clash.txt","theirs, on a\n")
    _,_,pe=publish(&a,&mac.machine,{closing="second"},nil)
    if !testing.expectf(t,pe==.None,"publish: %s",mac.machine.why) {return}

    state=project_sync_state(&mac.s,&mac.machine,b_root)
    testing.expectf(t,state.sync==.Diverged && state.main_here,"b is behind main and still has its own: %v",state)
    state=project_sync_state(&mac.s,&mac.machine,c_root)
    testing.expectf(t,state.sync==.Behind && state.main_here,"c is only behind main: %v",state)

    result,ue:=project_pull_folder(&mac.s,&mac.machine,b_root)
    if !testing.expectf(t,ue==.None,"pull: %v %s",ue,mac.machine.why) {return}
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
        testing.expect_value(t,log(&b.workspace,&mac.machine,0,&rows),vcs.Error.None)
        described:=make([dynamic]string,context.temp_allocator)
        for row in rows {append(&described,row.commit.description)}
        testing.expectf(t,slice.contains(described[:],"local commit") && slice.contains(described[:],"second"),"the local commit and main are both in the history: %v",described)
        project_close(&b)
    }
    state=project_sync_state(&mac.s,&mac.machine,b_root)
    testing.expectf(t,state.sync==.Ahead && state.conflicts==1,"b holds main now, has its own still and a conflict: %v",state)
    result,ue=project_pull_folder(&mac.s,&mac.machine,b_root)
    testing.expectf(t,ue==.None && result.up_to_date,"a second pull has nothing to take: %v %v",ue,result)

    result,ue=project_pull_folder(&mac.s,&mac.machine,c_root)
    testing.expectf(t,ue==.None && !result.up_to_date && result.conflicts==0,"c pulls cleanly: %v %v %s",ue,result,mac.machine.why)
    expect_text(t,c_root,"assets/clash.txt","theirs, on a\n")
    state=project_sync_state(&mac.s,&mac.machine,c_root)
    testing.expectf(t,state.sync==.Synced,"c is on main again, synced: %v",state)
}

// A working copy whose edits are what main took since is main once it pulls:
// the pull is on main alone, not a merge, and nothing is left to publish.
// A merge of the working copy and main whose files are main's, with nothing
// described, is synced too. A commit somebody described stays on its branch,
// under an edit that took back what it changed too.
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
    team,oe:=remote.machine_team_create(&mac.machine,test_server(&sv),"studio",sv.operator)
    if !testing.expectf(t,oe==.None,"the team is made: %s",mac.machine.why) {return}
    link,_:=project_join(&a,&mac.machine,team,.Team)
    _,_,pe:=publish(&a,&mac.machine,{closing="first"},nil)
    if !testing.expectf(t,pe==.None,"publish: %s",mac.machine.why) {return}
    roots:[3]string
    mine:vcs.Revision
    for name,k in ([3]string{"b","c","d"}) {
        roots[k]=strings.concatenate({mac.folder,"/",name},context.temp_allocator)
        q:Project
        if !testing.expectf(t,project_clone(&q,&mac.machine,roots[k],&mac.s,team,link.repo)==.None,"clone: %s",mac.machine.why) {return}
        _,ce:=pull(&q,&mac.machine,"",nil)
        testing.expectf(t,ce==.None,"pull: %s",mac.machine.why)
        if name=="d" {
            write(t,roots[k],"assets/tried.txt","tried\n")
            me:vcs.Error
            mine,me=commit(&q,&mac.machine,"mine",nil,nil)
            testing.expect_value(t,me,vcs.Error.None)
            os.remove(strings.concatenate({roots[k],"/assets/tried.txt"},context.temp_allocator))
        }
        // The same edit main takes next, not committed.
        write(t,roots[k],"assets/shared.txt","one\ntwo\n")
        _,se:=snapshot(&q.workspace)
        testing.expect_value(t,se,vcs.Error.None)
        project_close(&q)
    }
    write(t,a_root,"assets/shared.txt","one\ntwo\n")
    second,_,se:=publish(&a,&mac.machine,{closing="second"},nil)
    if !testing.expectf(t,se==.None,"publish: %s",mac.machine.why) {return}
    state:=project_sync_state(&mac.s,&mac.machine,roots[0])
    testing.expectf(t,state.sync==.Diverged,"b has its edit and lacks main: %v",state)
    result,ue:=project_pull_folder(&mac.s,&mac.machine,roots[0])
    if !testing.expectf(t,ue==.None,"pull: %v %s",ue,mac.machine.why) {return}
    testing.expectf(t,!result.up_to_date && result.conflicts==0,"b pulls cleanly: %v",result)
    c,_:=vcs.commit_get(&mac.s,result.revision,context.temp_allocator)
    testing.expectf(t,len(c.parents)==1 && c.parents[0]==second,"the pull is on main alone: %v",c.parents)
    state=project_sync_state(&mac.s,&mac.machine,roots[0])
    testing.expectf(t,state.sync==.Synced && state.conflicts==0,"b is main, nothing to publish: %v",state)

    // A merge made before pulls collapsed: its files are main's.
    q:Project
    if !testing.expect_value(t,project_open(&q,roots[1],&mac.s),vcs.Error.None) {return}
    working:=vcs.repo_working(&q.workspace.repo)
    _,me:=working_new(&q.workspace,{working,second},"",nil)
    testing.expect_value(t,me,vcs.Error.None)
    project_close(&q)
    state=project_sync_state(&mac.s,&mac.machine,roots[1])
    testing.expectf(t,state.sync==.Synced,"a merge holding main's files alone is synced: %v",state)

    result,ue=project_pull_folder(&mac.s,&mac.machine,roots[2])
    if !testing.expectf(t,ue==.None,"pull: %v %s",ue,mac.machine.why) {return}
    testing.expect(t,reaches(&mac.s,{result.revision},mine),"the commit described stays in the history of the working copy")
    state=project_sync_state(&mac.s,&mac.machine,roots[2])
    testing.expectf(t,state.sync==.Ahead,"a publish shares it: %v",state)

    // A pull into a merge of main and another line leaves main on the team's, not on that line.
    aside,third:vcs.Revision
    testing.expect_value(t,branch_new(&a,&mac.machine,"side"),vcs.Error.None)
    write(t,a_root,"assets/side.txt","side\n")
    aside,ue=commit(&a,&mac.machine,"aside",nil,nil)
    testing.expect_value(t,ue,vcs.Error.None)
    main,_:=vcs.branch_stands(&a.workspace.repo,vcs.view_branch(&a.workspace.repo.view,"main"))
    _,we:=working_new(&a.workspace,{main,aside},"",nil,onto="main")
    if !testing.expectf(t,we==.None,"the merge that waits: %v %s",we,mac.machine.why) {return}
    if !testing.expect_value(t,project_open(&q,roots[0],&mac.s),vcs.Error.None) {return}
    write(t,roots[0],"assets/third.txt","third\n")
    third,_,pe=publish(&q,&mac.machine,{closing="third"},nil)
    testing.expectf(t,pe==.None,"publish: %s",mac.machine.why)
    project_close(&q)
    _,ue=pull(&a,&mac.machine,"",nil)
    testing.expectf(t,ue==.None,"pull: %v %s",ue,mac.machine.why)
    stands,be:=vcs.branch_stands(&a.workspace.repo,vcs.view_branch(&a.workspace.repo.view,"main"))
    testing.expect_value(t,be,vcs.Error.None)
    testing.expectf(t,stands==third && branch_current(&a.workspace)=="main","main stands at the team's (%v), a is on %q",stands==third,branch_current(&a.workspace))
    testing.expect(t,reaches(&mac.s,{vcs.repo_working(&a.workspace.repo)},aside),"the other line is merged still")
}

// A build machine that is in no team takes from a team's cache with a token
// of it, and gives to it only when the token says so.
@(test)
a_build_machine_bears_a_token_of_the_teams_cache :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-team-token")
    if folder=="" {return}
    sv:hub.Server
    if !server_open(t,&sv,folder,400*time.Millisecond) {return}
    defer hub.server_stop(&sv)
    mac,ci:Team_Machine
    if !team_open(t,&mac,folder,"Ana") || !team_open(t,&ci,folder,"CI") {return}
    defer team_close(&mac)
    defer team_close(&ci)
    team,oe:=remote.machine_team_create(&mac.machine,test_server(&sv),"studio",sv.operator)
    if !testing.expectf(t,oe==.None,"the team is made: %s",mac.machine.why) {return}
    // A copy of the team another version kept names its server alone: the team is asked again.
    hex:[32]u8
    held:=vcs.writer_make(context.temp_allocator)
    vcs.write_sized(&held,test_server(&sv))
    vcs.write_sized(&held,"another version")
    name:=strings.concatenate({remote.TEAM_PREFIX,vcs.team_ref_name(team,&hex)},context.temp_allocator)
    testing.expect_value(t,vcs.told_set(&mac.s,name,nil,held.data[:]),vcs.Error.None)
    _,_,unread:=remote.machine_team(&mac.machine,team)
    testing.expect_value(t,unread,vcs.Error.Corrupt)
    remote.machine_renew(&mac.machine)
    renewed,_,_:=remote.machine_team(&mac.machine,team)
    testing.expect_value(t,renewed.name,"studio")
    key:=store.address_of_bytes(transmute([]u8)string("a key"))
    output,_:=store.put(&mac.s,transmute([]u8)string("what the key builds"))
    store.commit(&mac.s)
    member:kcache.Client
    kcache.client_open(&member,&mac.machine,team)
    defer kcache.client_close(&member)
    testing.expect(t,kcache.give(&member,&mac.s,key,output),"a member gives the output")
    kcache.drain(&member)
    testing.expect_value(t,member.given,1)
    Case :: struct {scopes:authority.Scopes,takes,gives:bool}
    for c in ([]Case{{{.Cache_Read},true,false},{{.Cache_Write},true,true}}) {
        se:remote.Session
        if !testing.expect_value(t,remote.machine_connect(&mac.machine,team,&se),vcs.Error.None) {return}
        secret,te:=remote.token_make(&se,team,c.scopes,"ci",3600)
        remote.session_close(&se)
        testing.expect_value(t,te,vcs.Error.None)
        server,_:=remote.machine_server(&mac.machine,team)
        bearer:kcache.Client
        if !testing.expect(t,kcache.client_open_token(&bearer,&ci.machine,remote.invite_text(server,team,secret,remote.TOKEN_MARK)),"the token reads") {return}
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
    testing.expect(t,!kcache.client_open_token(&member,&ci.machine,"kai8notatoken"),"an invite is no token")
}

// A repository is for whom its team says, by commands of an admin: one for
// the members it lists shows to a member only once it lists it, with the
// role it gives it there whatever its role in the team; who has no role in
// the team publishes in the repository that makes it a writer, and no longer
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
    team,oe:=remote.machine_team_create(&ana.machine,test_server(&sv),"studio",sv.operator)
    if !testing.expectf(t,oe==.None,"the team is made: %s",ana.machine.why) {return}
    _,_,pe:=publish(&a,&ana.machine,{closing="first",join=true,team=team,access=.Listed},nil)
    if !testing.expectf(t,pe==.None,"publish: %s",ana.machine.why) {return}
    repo:=a.workspace.repo.id
    invite,ie:=remote.machine_invite(&ana.machine,team,.None,"Bo")
    testing.expect_value(t,ie,vcs.Error.None)
    _,je:=remote.machine_join(&bo.machine,invite)
    if !testing.expectf(t,je==.None,"join: %s",bo.machine.why) {return}
    key:=bo.machine.identity.key
    seen :: proc(t:^testing.T,x:^Team_Machine,team:vcs.Team_Id) -> Team_View {
        teams_sync(&x.machine)
        v:Team_View
        testing.expect_value(t,team_view(&x.machine,team,&v),vcs.Error.None)
        return v
    }
    v:=seen(t,&bo,team)
    testing.expectf(t,v.role=="none" && len(v.repos)==0 && len(v.members)==1,"a member of no role sees no repository that does not list it, and nobody: %v",v)
    testing.expect_value(t,repo_access_set(&bo.machine,team,repo,{member=key,role=vcs.Role.Writer}),vcs.Error.Missing)

    // Listed as a reader, it pulls and does not publish.
    testing.expectf(t,repo_access_set(&ana.machine,team,repo,{member=key,role=vcs.Role.Reader})==.None,"an admin gives a role in the repository: %s",ana.machine.why)
    v=seen(t,&bo,team)
    testing.expectf(t,len(v.repos)==1 && v.repos[0].access==.Listed && v.repos[0].role==.Reader && len(v.members)==2,"listed, it sees the repository, its role in it and who it works with: %v",v)
    if !testing.expectf(t,project_clone(&b,&bo.machine,b_root,&bo.s,team,repo)==.None,"clone: %s",bo.machine.why) {return}
    defer project_close(&b)
    _,ce:=pull(&b,&bo.machine,"",nil)
    testing.expect_value(t,ce,vcs.Error.None)
    testing.expect_value(t,read_text(b_root,"assets/a.txt"),"one\n")
    write(t,b_root,"assets/b.txt","bo's\n")
    _,_,pe=publish(&b,&bo.machine,{closing="from bo"},nil)
    testing.expectf(t,pe==.Unauthorized && strings.contains(bo.machine.why,"writer of the repository"),"a reader of the repository publishes nothing: %v %s",pe,bo.machine.why)

    // A writer there, whatever it is in the team, it publishes; an admin sees who the repository lists.
    testing.expect_value(t,repo_access_set(&ana.machine,team,repo,{member=key,role=vcs.Role.Writer}),vcs.Error.None)
    _,_,pe=publish(&b,&bo.machine,{closing="from bo"},nil)
    testing.expectf(t,pe==.None,"a writer of the repository publishes: %s",bo.machine.why)
    v=seen(t,&ana,team)
    testing.expectf(t,len(v.repos)==1 && len(v.repos[0].roles)==1 && v.repos[0].roles[0].name=="Bo" && v.repos[0].roles[0].role==.Writer && v.repos[0].role==.Admin,"an admin sees the roles a repository lists: %v",v.repos)
    testing.expect_value(t,repo_access_set(&bo.machine,team,repo,{access=authority.Repo_Access.Public}),vcs.Error.Unauthorized)

    // Its role taken back, it is there what the team makes it: nothing.
    testing.expect_value(t,repo_access_set(&ana.machine,team,repo,{member=key}),vcs.Error.None)
    v=seen(t,&bo,team)
    testing.expectf(t,len(v.repos)==0,"with no role there, the repository shows no more: %v",v.repos)
    write(t,b_root,"assets/b.txt","bo's again\n")
    _,_,pe=publish(&b,&bo.machine,{closing="again"},nil)
    testing.expect(t,pe!=.None,"and it publishes nothing there")

    // For the team from its writers up, a member of none still has no role in it.
    testing.expect_value(t,repo_access_set(&ana.machine,team,repo,{access=authority.Repo_Access.Team,least=vcs.Role.Writer}),vcs.Error.None)
    v=seen(t,&ana,team)
    testing.expectf(t,v.repos[0].access==.Team && v.repos[0].least==.Writer && len(v.repos[0].roles)==0,"who a repository is for changes whole: %v",v.repos)
    testing.expect_value(t,len(seen(t,&bo,team).repos),0)

    // A writer of the team lists a repository for those it lists, and is the first of them.
    m,_:=member_find(&ana.machine,team,"Bo")
    m.role=.Writer
    testing.expect_value(t,remote.machine_member_set(&ana.machine,team,m),vcs.Error.None)
    teams_sync(&bo.machine)
    write(t,c_root,"project.mirai","{\"name\": \"Notes\"}\n")
    write(t,c_root,"assets/n.txt","notes\n")
    if !testing.expect_value(t,project_create(&c,c_root,&bo.s),vcs.Error.None) {return}
    defer project_close(&c)
    _,_,pe=publish(&c,&bo.machine,{closing="notes",join=true,team=team,access=.Listed},nil)
    testing.expectf(t,pe==.None,"a writer publishes its own listed repository: %s",bo.machine.why)
    v=seen(t,&bo,team)
    for r in v.repos {
        if r.name=="Notes" {testing.expectf(t,r.access==.Listed && r.role==.Writer && len(r.roles)==1 && r.roles[0].you,"who lists a repository is the first it lists: %v",r)}
    }
    testing.expect_value(t,len(v.repos),2)
}

// A file no driver merges is told apart from one a driver merges, and its
// lock is taken on the version main has: a machine behind main is told to
// pull first. Another's publish that changes it is refused, naming who holds
// it, and changes nothing; the holder's publish goes and lets go of what it
// published alone. A path an admin protects stays so through every publish.
@(test)
a_locked_file_moves_only_with_its_holder :: proc(t:^testing.T) {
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
    team,oe:=remote.machine_team_create(&ana.machine,test_server(&sv),"studio",sv.operator)
    if !testing.expectf(t,oe==.None,"the team is made: %s",ana.machine.why) {return}
    if _,_,pe:=publish(&a,&ana.machine,{closing="first",join=true,team=team},nil);!testing.expectf(t,pe==.None,"publish: %s",ana.machine.why) {return}
    repo:=a.workspace.repo.id
    invite,_:=remote.machine_invite(&ana.machine,team,.Writer,"Bo")
    if _,je:=remote.machine_join(&bo.machine,invite);!testing.expectf(t,je==.None,"join: %s",bo.machine.why) {return}
    if !testing.expectf(t,project_clone(&b,&bo.machine,b_root,&bo.s,team,repo)==.None,"clone: %s",bo.machine.why) {return}
    defer project_close(&b)
    if _,pe:=pull(&b,&bo.machine,"",nil);!testing.expectf(t,pe==.None,"pull: %s",bo.machine.why) {return}

    // Ana publishes the tree again; Bo, behind, may not lock it until he pulls.
    write(t,a_root,"art/tree.bin","\x00tree two")
    if _,_,pe:=publish(&a,&ana.machine,{closing="tree"},nil);!testing.expectf(t,pe==.None,"publish: %s",ana.machine.why) {return}
    _,le:=lock(&b,&bo.machine,"art/tree.bin")
    testing.expectf(t,le==.Stale && strings.contains(bo.machine.why,vcs.PROGRAM+" pull"),"a lock of a version main left is refused: %v %s",le,bo.machine.why)
    _,le=lock(&b,&bo.machine,"art/hero.bin")
    testing.expectf(t,le==.None,"a file main did not change since is locked: %s",bo.machine.why)
    _,le=lock(&b,&bo.machine,"art/new.bin")
    testing.expectf(t,le==.None,"a file main does not have is locked: %s",bo.machine.why)
    if _,pe:=pull(&b,&bo.machine,"",nil);!testing.expectf(t,pe==.None,"pull: %s",bo.machine.why) {return}
    _,le=lock(&b,&bo.machine,"art/tree.bin")
    testing.expectf(t,le==.None,"once pulled, it is locked: %s",bo.machine.why)
    holder,ae:=lock(&a,&ana.machine,"art/hero.bin")
    testing.expectf(t,ae==.Locked && holder=="Bo@laptop" && strings.contains(ana.machine.why,"Bo@laptop holds art/hero.bin"),"%v %s",ae,ana.machine.why)

    // Ana's publish of it is refused and leaves her working commit open.
    write(t,a_root,"art/hero.bin","\x00ana's")
    _,_,pe:=publish(&a,&ana.machine,{closing="hero"},nil)
    testing.expectf(t,pe==.Locked && strings.contains(ana.machine.why,"Bo@laptop holds art/hero.bin"),"%v %s",pe,ana.machine.why)
    c,_:=vcs.commit_get(&ana.s,vcs.repo_working(&a.workspace.repo),context.temp_allocator)
    testing.expect_value(t,c.description,"")
    write(t,a_root,"art/hero.bin","\x00one")
    write(t,a_root,"notes.txt","two\n")
    if _,_,pe=publish(&a,&ana.machine,{closing="notes"},nil);!testing.expectf(t,pe==.None,"what nobody holds is published: %s",ana.machine.why) {return}

    // Bo publishes it and lets go of it alone.
    if _,pe:=pull(&b,&bo.machine,"",nil);!testing.expectf(t,pe==.None,"pull: %s",bo.machine.why) {return}
    write(t,b_root,"art/hero.bin","\x00bo's")
    if _,_,pe=publish(&b,&bo.machine,{closing="hero"},nil);!testing.expectf(t,pe==.None,"the holder publishes: %s",bo.machine.why) {return}
    list:=make([dynamic]Lock_View,context.temp_allocator)
    testing.expect_value(t,locks(&a,&ana.machine,&list),vcs.Error.None)
    if !testing.expect_value(t,len(list),2) {return}
    testing.expect(t,list[0].path=="art/new.bin" && list[1].path=="art/tree.bin" && list[1].holder=="Bo@laptop" && !list[1].mine,"what it did not publish it holds still")
    released,ue:=unlock(&b,&bo.machine,nil)
    testing.expect(t,ue==.None && released==2)

    // A protected path is an admin's and stays so through every publish.
    testing.expect_value(t,path_protect(&bo.machine,team,repo,"art",.Admin,nil),vcs.Error.Unauthorized)
    testing.expectf(t,path_protect(&ana.machine,team,repo,"art",.Admin,nil)==.None,"an admin protects a path: %s",ana.machine.why)
    for text in ([]string{"\x00a1","\x00a2"}) {
        if _,pe:=pull(&a,&ana.machine,"",nil);!testing.expectf(t,pe==.None,"pull: %s",ana.machine.why) {return}
        write(t,a_root,"art/hero.bin",text)
        _,_,pe=publish(&a,&ana.machine,{closing=text},nil)
        testing.expectf(t,pe==.None,"who may change it publishes: %s",ana.machine.why)
    }
    if _,pe:=pull(&b,&bo.machine,"",nil);!testing.expectf(t,pe==.None,"pull: %s",bo.machine.why) {return}
    write(t,b_root,"art/tree.bin","\x00bo's tree")
    _,_,pe=publish(&b,&bo.machine,{closing="tree"},nil)
    testing.expectf(t,pe==.Locked && strings.contains(bo.machine.why,"art is a protected path, for admins and up"),"%v %s",pe,bo.machine.why)
    clear(&list)
    testing.expect_value(t,locks(&b,&bo.machine,&list),vcs.Error.None)
    testing.expect(t,len(list)==1 && list[0].protected && list[0].holder=="admins and up","no publish ends it")
    testing.expect_value(t,path_protect(&ana.machine,team,repo,"art",.None,nil,true),vcs.Error.None)
    testing.expect_value(t,path_protect(&ana.machine,team,repo,"art",.None,nil,true),vcs.Error.Missing)
}

// An admin removes a file from a repository for good: its versions become
// tombstones of the repository's refs, and no commit is rewritten. A file
// main still has is refused unless main first goes forward without it. What
// only that file held leaves the server's disk at once and a member's store
// at its next pull, while what it shares with a file that stays is kept; the
// server's folder checks clean. Neither a ref that would name it again nor
// its bytes sent again are taken (Gone), and a switch to a commit that had it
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
    team,oe:=remote.machine_team_create(&ana.machine,test_server(&sv),"studio",sv.operator)
    if !testing.expectf(t,oe==.None,"the team is made: %s",ana.machine.why) {return}
    first,_,pe:=publish(&a,&ana.machine,{closing="first",join=true,team=team},nil)
    if !testing.expectf(t,pe==.None,"publish: %s",ana.machine.why) {return}
    repo:=a.workspace.repo.id
    invite,_:=remote.machine_invite(&ana.machine,team,.Writer,"Bo")
    if _,je:=remote.machine_join(&bo.machine,invite);!testing.expectf(t,je==.None,"join: %s",bo.machine.why) {return}
    if !testing.expectf(t,project_clone(&b,&bo.machine,b_root,&bo.s,team,repo)==.None,"clone: %s",bo.machine.why) {return}
    defer project_close(&b)
    if _,pe:=pull(&b,&bo.machine,"",nil);!testing.expectf(t,pe==.None,"pull: %s",bo.machine.why) {return}
    testing.expect_value(t,read_text(b_root,"art/secret.bin")==secret,true)

    // The chunks of each file: those only the secret holds, and those it shares.
    object:=[2]store.Hash{store.address_of_bytes(nil),{}}
    c,_:=vcs.commit_get(&ana.s,first,context.temp_allocator)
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
    _,e:=obliterate(&ana.machine,team,repo,"art/secret.bin",{})
    testing.expectf(t,e==.Invalid_Argument && strings.contains(ana.machine.why,"--including-tip"),"%v %s",e,ana.machine.why)
    _,e=obliterate(&bo.machine,team,repo,"art/secret.bin",{tip=true})
    testing.expect_value(t,e,vcs.Error.Unauthorized)
    done,de:=obliterate(&ana.machine,team,repo,"art/secret.bin",{tip=true})
    if !testing.expectf(t,de==.None && done.objects==1 && done.tip!={},"obliterate: %v %s",de,ana.machine.why) {return}
    refs,_:=remote.machine_refs(&ana.machine,team,repo)
    tip,_:=vcs.commit_get(&ana.s,done.tip,context.temp_allocator)
    main:=authority.refs_branch(&refs,vcs.BRANCH_DEFAULT)
    testing.expectf(t,main==done.tip && len(tip.parents)==1 && tip.parents[0]==first,"main went forward, its history as it was")
    testing.expect(t,len(refs.obliterated)==1 && refs.obliterated[0].object==object[0] && refs.moves[len(refs.moves)-1].why==.Obliterate)
    testing.expectf(t,held(&ana.s,own[:])==0 && held(&ana.s,shared[:])==len(shared),"the admin's store keeps only what is shared: %d %d",held(&ana.s,own[:]),held(&ana.s,shared[:]))
    again,ae:=obliterate(&ana.machine,team,repo,"art/secret.bin",{})
    testing.expect(t,ae==.None && again.objects==0 && again.tip=={},"what is removed is removed once")

    // Nothing names it again: no ref, and not its bytes.
    se:remote.Session
    if !testing.expect_value(t,remote.machine_connect(&bo.machine,team,&se),vcs.Error.None) {return}
    _,he:=remote.head_set(&se,team,repo,first)
    testing.expectf(t,he!=.None && se.refusal==.Gone,"a head on a commit that has it: %v %v",he,se.refusal)
    xs,xe:=store.open(strings.concatenate({folder,"/scratch"},context.temp_allocator))
    testing.expect_value(t,xe,store.Error.None)
    defer store.close(&xs)
    if sent,_:=store.put(&xs,transmute([]u8)secret);testing.expect_value(t,sent,object[0]) {
        store.commit(&xs)
        _,me:=remote.missing(&se,team,repo,object[:1])
        testing.expect(t,me!=.None && se.refusal==.Gone,"a push that would send it again is refused")
        testing.expect(t,remote.put(&se,&xs,team,repo,object[:1])!=.None && se.refusal==.Gone,"its bytes sent again are refused")
    }
    remote.session_close(&se)

    // The member's pull drops it from its store, and from its disk with main.
    testing.expect_value(t,held(&bo.s,own[:]),len(own))
    if _,pe:=pull(&b,&bo.machine,"",nil);!testing.expectf(t,pe==.None,"pull: %s",bo.machine.why) {return}
    testing.expectf(t,held(&bo.s,own[:])==0 && held(&bo.s,shared[:])==len(shared),"the member's store keeps only what is shared: %d %d",held(&bo.s,own[:]),held(&bo.s,shared[:]))
    testing.expect_value(t,read_text(b_root,"art/secret.bin"),"<missing>")
    testing.expect_value(t,read_text(b_root,"art/kept.bin")==kept,true)
    // A switch to the commit that had it writes the rest and leaves it out.
    if _,se:=switch_to(&b,&bo.machine,{parents={first},onto="main"},nil);!testing.expectf(t,se==.None,"switch: %v %s",se,bo.machine.why) {return}
    testing.expectf(t,len(b.workspace.left)==1 && b.workspace.left[0]=="art/secret.bin","the switch says what it left out: %v",b.workspace.left)
    testing.expect_value(t,read_text(b_root,"art/secret.bin"),"<missing>")
    testing.expect_value(t,read_text(b_root,"art/kept.bin")==kept,true)

    // The server keeps what is shared alone, and its folder checks clean.
    hub.server_stop(&sv)
    stopped=true
    o,r:=team,repo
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

// A pull into a new folder with --only writes, and brings from the server,
// the files of its paths alone and the manifest; the others stay absent,
// their entries as they were, through commits, publishes and pulls of other
// machines' commits. Taking a path in brings and writes it; dropping what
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
    if !testing.expect_value(t,project_create(&a,a_root,&ana.s,titled()),vcs.Error.None) {return}
    defer project_close(&a)
    team,oe:=remote.machine_team_create(&ana.machine,test_server(&sv),"studio",sv.operator)
    if !testing.expectf(t,oe==.None,"the team is made: %s",ana.machine.why) {return}
    first,_,pe:=publish(&a,&ana.machine,{closing="game",join=true,team=team},nil)
    if !testing.expectf(t,pe==.None,"publish: %s",ana.machine.why) {return}
    invite,ie:=remote.machine_invite(&ana.machine,team,.Writer,"Bo")
    testing.expect_value(t,ie,vcs.Error.None)
    _,je:=remote.machine_join(&bo.machine,invite)
    if !testing.expectf(t,je==.None,"join: %s",bo.machine.why) {return}

    _,ce:=project_clone_folder(&bo.s,&bo.machine,b_root,team,a.workspace.repo.id,titled(),only={"assets/a.txt"})
    if !testing.expectf(t,ce==.None,"a partial pull: %s",bo.machine.why) {return}
    testing.expect_value(t,read_text(b_root,"assets/a.txt"),"one\n")
    testing.expect_value(t,read_text(b_root,"project.mirai"),"{\"name\": \"Game\"}\n")
    _,there:=read(b_root,"levels/one.txt")
    testing.expect(t,!there,"a path the list leaves out is not written")
    lacking,le:=remote.files_lacking(&bo.s,first)
    testing.expectf(t,le==.None && len(lacking)==2,"the files the list leaves out did not come: %v %d",le,len(lacking))
    if !testing.expect_value(t,project_open(&b,b_root,&bo.s,titled()),vcs.Error.None) {return}
    defer project_close(&b)
    testing.expectf(t,len(b.workspace.state.only)==2 && b.workspace.state.only[0]=="assets/a.txt" && b.workspace.state.only[1]=="project.mirai","the list stays with the workspace: %v",b.workspace.state.only[:])

    // Its commits and publishes keep what is absent as it was.
    write(t,b_root,"assets/a.txt","bo's\n")
    _,_,pe=publish(&b,&bo.machine,{closing="from bo"},nil)
    testing.expectf(t,pe==.None,"publish: %s",bo.machine.why)
    _,pe=pull(&a,&ana.machine,"",nil)
    testing.expectf(t,pe==.None,"pull: %s",ana.machine.why)
    testing.expect_value(t,read_text(a_root,"assets/a.txt"),"bo's\n")
    testing.expect_value(t,read_text(a_root,"levels/one.txt"),"level one\n")
    testing.expect(t,read_text(a_root,"levels/big.txt")==big,"an absent file goes through a publish untouched")

    // Another machine's edit of an absent file moves its entry and nothing on disk.
    write(t,a_root,"levels/one.txt","level one, again\n")
    _,_,pe=publish(&a,&ana.machine,{closing="level"},nil)
    testing.expectf(t,pe==.None,"publish: %s",ana.machine.why)
    _,pe=pull(&b,&bo.machine,"",nil)
    testing.expectf(t,pe==.None,"pull: %s",bo.machine.why)
    _,there=read(b_root,"levels/one.txt")
    testing.expect(t,!there,"still absent")
    status,se:=vcs.workspace_status(&b.workspace,context.temp_allocator)
    testing.expectf(t,se==.None && len(status.changes)==0,"an absent file is no change: %v",status.changes)

    // Another machine copies an absent file's bytes into a path inside --only:
    // the sparse workspace still fetches it rather than treating the absent
    // entry in its working tree as already held.
    write(t,a_root,"assets/a.txt",big)
    _,_,pe=publish(&a,&ana.machine,{closing="copy absent into only"},nil)
    testing.expectf(t,pe==.None,"publish: %s",ana.machine.why)
    _,pe=pull(&b,&bo.machine,"",nil)
    testing.expectf(t,pe==.None,"sparse pull fetches a file whose bytes match an absent entry: %v %s",pe,bo.machine.why)
    testing.expect(t,read_text(b_root,"assets/a.txt")==big,"the file inside --only is written whole")
    _,there=read(b_root,"levels/big.txt")
    testing.expect(t,!there,"the absent source outside --only stays absent")

    // Taken in, it comes as main has it; left out again, it leaves the disk and stays in the tree.
    written,oe2:=only_set(&b,&bo.machine,{"assets/a.txt","levels/one.txt"})
    testing.expectf(t,oe2==.None && written==1,"the path taken in is written: %v %d %s",oe2,written,bo.machine.why)
    testing.expect_value(t,read_text(b_root,"levels/one.txt"),"level one, again\n")
    _,there=read(b_root,"levels/big.txt")
    testing.expect(t,!there,"what the list still leaves out stays absent")
    _,oe2=only_set(&b,&bo.machine,{"assets/a.txt"})
    testing.expect_value(t,oe2,vcs.Error.None)
    testing.expect_value(t,read_text(b_root,"levels/one.txt"),"level one, again\n")
    dropped,de:=only_drop(&b,&bo.machine)
    testing.expectf(t,de==.None && dropped==1,"what the list leaves out and nobody changed leaves the disk: %v %d",de,dropped)
    _,there=read(b_root,"levels/one.txt")
    testing.expect(t,!there,"it left the disk")
    revision,ce2:=commit(&b,&bo.machine,"after the drop",nil,nil)
    testing.expectf(t,ce2==.None,"commit: %s",bo.machine.why)
    c,_:=vcs.commit_get(&bo.s,revision,context.temp_allocator)
    entry,_:=vcs.tree_entry(&bo.s,c.tree,"levels/one.txt")
    big_entry,_:=vcs.tree_entry(&bo.s,c.tree,"levels/big.txt")
    testing.expect(t,entry.address!={} && big_entry.address!={},"the commit keeps what is absent")
}

// The commits of a device that nothing published holds stay on the team's
// server until one of the same line takes their place: of two workspaces, of
// one that goes to another line, of another clone in the same store, of one
// taken out, and what a store restored from an older copy knows nothing of.
// What was amended ends; what an undo took back stays.
@(test)
every_line_of_a_device_stays_backed_up :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-team-lines")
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
    write(t,root,"project.mirai","{\"name\": \"Lines\"}\n")
    p,q,r:Project
    if !testing.expect_value(t,project_create(&p,root,&mac.s),vcs.Error.None) {return}
    defer project_close(&p)
    team,_:=remote.machine_team_create(&mac.machine,test_server(&sv),"studio",sv.operator)
    link,_:=project_join(&p,&mac.machine,team,.Team)
    first,_,pe:=publish(&p,&mac.machine,{closing="first"},nil)
    if !testing.expectf(t,pe==.None,"publish: %s",mac.machine.why) {return}

    // Commits in the workspace at root and sends what waits.
    line :: proc(t:^testing.T,x:^Team_Machine,p:^Project,name:string,loc:=#caller_location) -> vcs.Revision {
        write(t,p.workspace.root,fmt.tprintf("assets/%s.txt",name),name)
        revision,e:=commit(p,&x.machine,name,nil,nil)
        testing.expectf(t,e==.None,"commit %s: %s",name,x.machine.why,loc=loc)
        send(t,x,p,loc)
        return revision
    }
    send :: proc(t:^testing.T,x:^Team_Machine,p:^Project,loc:=#caller_location) {
        l,revision,any:=backup_pending(&x.s,&x.machine,p.workspace.root)
        testing.expect(t,any,"a commit waits to go up",loc=loc)
        _,e:=backup(&x.s,&x.machine,l,revision)
        testing.expectf(t,e==.None,"backup: %v %s",e,x.machine.why,loc=loc)
        _,_,any=backup_pending(&x.s,&x.machine,p.workspace.root)
        testing.expect(t,!any,"it went up",loc=loc)
    }
    holds :: proc(t:^testing.T,sv:^hub.Server,link:remote.Link,what:string,expect:..vcs.Revision,loc:=#caller_location) {
        refs,e:=authority.refs_kept(sv.backing,link.team,link.repo)
        testing.expectf(t,e==.None && len(refs.heads)==len(expect),"%s: %d heads, not %d",what,len(refs.heads),len(expect),loc=loc)
        for x,i in expect {
            found:=false
            for h in refs.heads {found||=h.target==x}
            testing.expectf(t,found,"%s: line %d is gone",what,i,loc=loc)
        }
    }
    sibling:=strings.concatenate({mac.folder,"/sibling"},context.temp_allocator)
    why:string
    if !testing.expectf(t,project_workspace_add(&q,sibling,&mac.s,root,&why)==.None,"add: %s",why) {return}
    clone:=strings.concatenate({mac.folder,"/clone"},context.temp_allocator)
    _,ce:=project_clone_folder(&mac.s,&mac.machine,clone,team,link.repo)
    if !testing.expectf(t,ce==.None,"clone: %s",mac.machine.why) {return}
    if !testing.expect_value(t,project_open(&r,clone,&mac.s),vcs.Error.None) {return}
    a:=line(t,&mac,&p,"a")
    b:=line(t,&mac,&q,"b")
    c:=line(t,&mac,&r,"c")
    holds(t,&sv,link,"three workspaces",a,b,c)
    a=line(t,&mac,&p,"a2")
    holds(t,&sv,link,"a line goes on",a,b,c)
    _,se:=switch_to(&p,&mac.machine,{parents={first},onto="main"},nil)
    testing.expect_value(t,se,vcs.Error.None)
    d:=line(t,&mac,&p,"d")
    holds(t,&sv,link,"one workspace on another line",a,b,c,d)

    // The amended one stands for it. Undone, it stays: the server holds no later one.
    amended,de:=describe(&p,&mac.machine,hex(d[:]),"d, said better")
    testing.expectf(t,de==.None && amended!=d,"describe: %v %s",de,mac.machine.why)
    send(t,&mac,&p)
    holds(t,&sv,link,"amended",a,b,c,amended)
    _,ue:=undo(&p.workspace,&mac.machine,1,"",nil)
    testing.expect_value(t,ue,vcs.Error.None)
    d=line(t,&mac,&p,"d2")
    holds(t,&sv,link,"undone",a,b,c,d,amended)

    // The other machine sees each line and takes one by its name.
    text,_:=remote.machine_invite(&mac.machine,team,.Writer,"")
    _,ne:=remote.machine_join(&pc.machine,text)
    testing.expect_value(t,ne,vcs.Error.None)
    teams_sync(&pc.machine)
    list:=make([dynamic]Shared_Branch,context.temp_allocator)
    testing.expect_value(t,repo_branches(&pc.machine,team,link.repo,&list),vcs.Error.None)
    if !testing.expect_value(t,len(list),6) {return}
    testing.expect(t,list[1].name=="Ana@laptop" && list[1].target==d,"the newest goes by who and where alone")
    b_commit,_:=vcs.commit_get(&mac.s,b,context.temp_allocator)
    b_name:=fmt.tprintf("Ana@laptop/%s",commit_text(b_commit.id))
    target,found:=shared_find(&pc.machine,link,b_name)
    testing.expectf(t,found && target==b,"%s names the sibling's line",b_name)

    // A copy another version of Mirai kept counts as none until it is read again.
    name:=fmt.tprintf("%s%s-%s",remote.REFS_PREFIX,hex(link.team[:]),hex(link.repo[:]))
    held,doc,te:=vcs.told_get(&mac.s,name)
    testing.expect_value(t,te,vcs.Error.None)
    doc[6]=2
    testing.expect_value(t,vcs.told_set(&mac.s,name,held,doc),vcs.Error.None)
    _,re:=remote.machine_refs(&mac.machine,team,link.repo)
    testing.expect_value(t,re,vcs.Error.Missing)
    remote.machine_renew(&mac.machine)
    _,re=remote.machine_refs(&mac.machine,team,link.repo)
    testing.expect_value(t,re,vcs.Error.None)

    // A folder that was lost, not taken out: its line stays through a new clone.
    project_close(&r)
    testing.expect(t,os.remove_all(clone)==nil)
    _,ce=project_clone_folder(&mac.s,&mac.machine,clone,team,link.repo)
    testing.expectf(t,ce==.None,"clone: %s",mac.machine.why)
    if !testing.expect_value(t,project_open(&r,clone,&mac.s),vcs.Error.None) {return}
    defer project_close(&r)
    e:=line(t,&mac,&r,"e")
    holds(t,&sv,link,"a lost folder",a,b,c,d,e,amended)

    // A head no log of this store knows.
    lost:=vcs.Commit{id=vcs.random_id(vcs.Commit_Id),author=mac.machine.identity.key,created=1,written=1,parents={first},tree=b_commit.tree}
    unknown,_:=vcs.commit_put(&mac.s,&lost,&mac.machine.identity)
    store.commit(&mac.s)
    session:remote.Session
    if !testing.expect_value(t,remote.machine_connect(&mac.machine,team,&session),vcs.Error.None) {return}
    testing.expect_value(t,remote.push_head(&session,&mac.s,team,link.repo,unknown,{first}),vcs.Error.None)
    remote.session_close(&session)
    e=line(t,&mac,&r,"e2")
    holds(t,&sv,link,"unknown to the log",a,b,c,d,e,amended,unknown)

    // The sibling is taken out: its line stays.
    project_close(&q)
    _,_,we:=project_workspace_remove(sibling,&mac.s,&why)
    testing.expectf(t,we==.None,"remove: %s",why)
    holds(t,&sv,link,"a workspace taken out",a,b,c,d,e,amended,unknown)

    // What main holds needs no head of its own.
    _,_,pe=publish(&p,&mac.machine,{closing="out"},nil)
    testing.expectf(t,pe==.None,"publish: %s",mac.machine.why)
    e=line(t,&mac,&r,"e3")
    holds(t,&sv,link,"published",a,b,c,e,amended,unknown)

    // A file only an older line has is removed for good too, and a sweep keeps
    // what every line reaches.
    done,oe:=obliterate(&mac.machine,team,link.repo,"assets/c.txt",{})
    testing.expectf(t,oe==.None && done.objects==1,"obliterate: %v %s",oe,mac.machine.why)
    swept:=hub.server_sweep(&sv,time.time_add(time.now(),365*24*time.Hour))
    testing.expectf(t,swept.heads==0 && swept.incomplete==0,"%v",swept)
    hub.server_stop(&sv)
    stopped=true
    said:=strings.builder_make(context.temp_allocator)
    problems:=hub.server_verify(strings.concatenate({folder,"/server"},context.temp_allocator),strings.to_writer(&said))
    testing.expectf(t,problems==0,"%s",strings.to_string(said))
}

// The branches of two machines of a team: each publishes the one it is on, a
// switch to one that only the team has makes it here, one of the same name
// moves only by a merge, and a branch is open in one workspace at a time.
// What was committed on a branch left behind goes up too, until it is removed.
@(test)
each_machine_works_on_branches_and_shares_them :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-team-branches")
    if folder=="" {return}
    sv:hub.Server
    if !server_open(t,&sv,folder) {return}
    defer hub.server_stop(&sv)
    mac,pc:Team_Machine
    if !team_open(t,&mac,folder,"Ana") || !team_open(t,&pc,folder,"Ben") {return}
    defer team_close(&mac)
    defer team_close(&pc)
    root:=strings.concatenate({mac.folder,"/game"},context.temp_allocator)
    write(t,root,"project.mirai","{\"name\": \"Branches\"}\n")
    p,q,w:Project
    if !testing.expect_value(t,project_create(&p,root,&mac.s),vcs.Error.None) {return}
    defer project_close(&p)
    testing.expect_value(t,branch_new(&p,&mac.machine,"early"),vcs.Error.Invalid_Argument)
    team,_:=remote.machine_team_create(&mac.machine,test_server(&sv),"studio",sv.operator)
    link,_:=project_join(&p,&mac.machine,team,.Team)
    origin,published,pe:=publish(&p,&mac.machine,{closing="origin"},nil)
    if !testing.expectf(t,pe==.None && published.branch=="main","publish: %s",mac.machine.why) {return}
    text,_:=remote.machine_invite(&mac.machine,team,.Writer,"")
    remote.machine_join(&pc.machine,text)
    clone:=strings.concatenate({pc.folder,"/game"},context.temp_allocator)
    _,ce:=project_clone_folder(&pc.s,&pc.machine,clone,team,link.repo)
    if !testing.expectf(t,ce==.None,"clone: %s",pc.machine.why) {return}
    if !testing.expect_value(t,project_open(&q,clone,&pc.s),vcs.Error.None) {return}
    defer project_close(&q)
    testing.expect_value(t,branch_current(&q.workspace),"main")

    removed :: proc(_:Backup_End,e:vcs.Error) -> vcs.Error {return e}
    refused :: proc(t:^testing.T,x:^Team_Machine,e:vcs.Error,says:..string,loc:=#caller_location) {
        testing.expectf(t,e==.Invalid_Argument,"refused: %v %s",e,x.machine.why,loc=loc)
        for word in says {testing.expectf(t,strings.contains(x.machine.why,word),"%q says %q",x.machine.why,word,loc=loc)}
    }
    go :: proc(t:^testing.T,x:^Team_Machine,p:^Project,name:string,loc:=#caller_location) -> Switched {
        plan,e:=switch_plan(p,&x.machine,name)
        done:Switched
        if e==.None {done,e=switch_to(p,&x.machine,plan,nil)}
        testing.expectf(t,e==.None,"switch %s: %v %s",name,e,x.machine.why,loc=loc)
        return done
    }
    shared :: proc(x:^Team_Machine,link:remote.Link,name:string) -> vcs.Revision {
        target,_:=remote.machine_branch(&x.machine,link.team,link.repo,name)
        return target
    }

    // Ana works on hero: main stays, there and on the server.
    testing.expect_value(t,branch_new(&p,&mac.machine,"hero"),vcs.Error.None)
    refused(t,&mac,branch_new(&p,&mac.machine,"hero"),"on hero already")
    refused(t,&mac,branch_new(&p,&mac.machine,"main"),vcs.PROGRAM+" switch main")
    refused(t,&mac,branch_new(&p,&mac.machine,"a@b"),"no branch name")
    write(t,root,"hero.txt","hero, by Ana\n")
    hero,sent,he:=publish(&p,&mac.machine,{closing="hero"},nil)
    testing.expectf(t,he==.None && sent.branch=="hero" && shared(&mac,link,"hero")==hero && shared(&mac,link,"main")==origin,"hero is published: %s",mac.machine.why)
    state:=project_sync_state(&mac.s,&mac.machine,root)
    testing.expectf(t,state.kai=="hero" && state.branch=="hero" && state.sync==.Synced && state.can_publish,"%v",state)

    // Ben goes onto it, which makes it there; a branch of that name anew is refused.
    teams_sync(&pc.machine)
    refused(t,&pc,branch_new(&q,&pc.machine,"hero"),vcs.PROGRAM+" switch hero")
    write(t,clone,"left.txt","not committed\n")
    done:=go(t,&pc,&q,"hero")
    testing.expect(t,branch_current(&q.workspace)=="hero" && read_text(clone,"hero.txt")=="hero, by Ana\n" && read_text(clone,"left.txt")=="<missing>")
    testing.expectf(t,done.left!="" && done.from=="main","what Ben had not committed stays on main: %v",done)
    go(t,&pc,&q,"main")
    testing.expect_value(t,read_text(clone,"left.txt"),"not committed\n")
    go(t,&pc,&q,"hero")

    // Both commit on hero: neither side moves over the other, a pull merges and the publish goes on.
    write(t,clone,"ben.txt","by Ben\n")
    bens,_,be:=publish(&q,&pc.machine,{closing="Ben's"},nil)
    testing.expectf(t,be==.None,"publish: %s",pc.machine.why)
    write(t,root,"ana.txt","by Ana\n")
    anas,ae:=commit(&p,&mac.machine,"Ana's",nil,nil)
    testing.expect_value(t,ae,vcs.Error.None)
    _,_,pe=publish(&p,&mac.machine,{},nil)
    testing.expectf(t,pe==.Stale && strings.contains(mac.machine.why,vcs.PROGRAM+" pull"),"%v %s",pe,mac.machine.why)
    for x in ([]struct {name:string,at:vcs.Revision}{{"hero",anas},{"hero@team",bens},{"main",origin},{"main@team",origin}}) {
        at,re:=revision_resolve(&p,&mac.machine,x.name)
        testing.expectf(t,re==.None && at==x.at,"%s: %v %s",x.name,re,mac.machine.why)
    }
    pulled,ue:=pull(&p,&mac.machine,"",nil)
    testing.expect(t,ue==.None && pulled.name=="hero" && branch_current(&p.workspace)=="hero" && read_text(root,"ben.txt")=="by Ben\n" && read_text(root,"ana.txt")=="by Ana\n","both are there")
    both,_,le:=publish(&p,&mac.machine,{closing="both"},nil)
    testing.expectf(t,le==.None && reaches(&mac.s,{both},anas) && reaches(&mac.s,{both},bens),"publish: %s",mac.machine.why)

    // On no branch a commit is made and kept; a publish says what to do, and main takes it by name.
    go(t,&mac,&p,"@-")
    testing.expect_value(t,branch_current(&p.workspace),"hero")
    origin_commit,_:=vcs.commit_get(&mac.s,origin,context.temp_allocator)
    go(t,&mac,&p,commit_text(origin_commit.id))
    testing.expect_value(t,branch_current(&p.workspace),"main")
    write(t,root,"m.txt","on main\n")
    commit(&p,&mac.machine,"on main",nil,nil)
    go(t,&mac,&p,commit_text(origin_commit.id))
    testing.expect_value(t,branch_current(&p.workspace),"")
    testing.expect(t,strings.contains(branch_none_text(&p.workspace),vcs.PROGRAM+" branch <name>"))
    write(t,root,"loose.txt","loose\n")
    loose,_:=commit(&p,&mac.machine,"loose",nil,nil)
    _,_,ne:=publish(&p,&mac.machine,{},nil)
    refused(t,&mac,ne,"on none",vcs.PROGRAM+" branch <name>")
    state=project_sync_state(&mac.s,&mac.machine,root)
    testing.expect(t,!state.can_publish && state.branch=="main")

    // The commits of main, left behind with the server not asked, go up after the loose one's.
    for _ in 0..<2 {
        l,line,any:=backup_pending(&mac.s,&mac.machine,root)
        testing.expect(t,any)
        _,e:=backup(&mac.s,&mac.machine,l,line)
        testing.expectf(t,e==.None,"backup: %s",mac.machine.why)
    }
    _,_,any:=backup_pending(&mac.s,&mac.machine,root)
    testing.expect(t,!any)

    // Main and the loose commit merge into main; hero, which main lacks, stays as it was.
    loose_commit,_:=vcs.commit_get(&mac.s,loose,context.temp_allocator)
    go(t,&mac,&p,"main")
    _,e:=merge(&p,&mac.machine,commit_text(loose_commit.id),nil)
    testing.expectf(t,e==.None,"merge: %s",mac.machine.why)
    testing.expect(t,branch_current(&p.workspace)=="main" && read_text(root,"m.txt")=="on main\n" && read_text(root,"loose.txt")=="loose\n")
    _,_,pe=publish(&p,&mac.machine,{closing="main and loose"},nil)
    testing.expectf(t,pe==.None && shared(&mac,link,"hero")==both,"publish: %s",mac.machine.why)

    // A second workspace opens hero in a folder of its own: nobody else goes onto it or removes it.
    beside:=strings.concatenate({mac.folder,"/beside"},context.temp_allocator)
    why:string
    refused(t,&mac,project_workspace_add(&w,beside,&mac.s,root,&why,branch="main",t=&mac.machine))
    testing.expectf(t,strings.contains(why,root) && !os.exists(beside),"the refusal names the folder, and makes none: %s",why)
    if !testing.expectf(t,project_workspace_add(&w,beside,&mac.s,root,&why,branch="hero",t=&mac.machine)==.None,"add: %s",why) {return}
    testing.expect(t,branch_current(&w.workspace)=="hero" && read_text(beside,"ana.txt")=="by Ana\n")
    _,se:=switch_plan(&p,&mac.machine,"heroe")
    refused(t,&mac,se,vcs.PROGRAM+" branch heroe starts")
    _,se=switch_plan(&p,&mac.machine,"hero")
    refused(t,&mac,se,beside)
    refused(t,&mac,removed(branch_remove(&p,&mac.machine,"hero")),beside)
    refused(t,&mac,removed(branch_remove(&p,&mac.machine,"main")),"main stays")
    refused(t,&mac,removed(branch_remove(&p,&mac.machine,"nope")),vcs.PROGRAM+" branch lists")
    refused(t,&mac,removed(branch_remove(&w,&mac.machine,"hero")),vcs.PROGRAM+" switch main")
    list:=make([dynamic]Branch_View,context.temp_allocator)
    testing.expect_value(t,branches(&p.workspace,&list),vcs.Error.None)
    testing.expectf(t,len(list)==2 && list[0].name=="hero" && list[0].folder==beside && !list[0].current && list[1].current && list[1].folder=="","%v",list)

    // A new one there, committed and left: it is backed up until it is removed, and an undo brings it back.
    testing.expect_value(t,branch_new(&w,&mac.machine,"try"),vcs.Error.None)
    write(t,beside,"try.txt","try\n")
    tried,_:=commit(&w,&mac.machine,"try",nil,nil)
    go(t,&mac,&w,"hero")
    l,line,pending:=backup_pending(&mac.s,&mac.machine,beside)
    testing.expect(t,pending && line==tried,"try goes up though nobody is on it")
    backup(&mac.s,&mac.machine,l,line)
    on_server :: proc(sv:^hub.Server,link:remote.Link,revision:vcs.Revision) -> bool {
        refs,_:=authority.refs_kept(sv.backing,link.team,link.repo)
        for h in refs.heads {if h.target==revision {return true}}
        return false
    }
    testing.expect(t,on_server(&sv,link,tried))
    testing.expect_value(t,removed(branch_remove(&w,&mac.machine,"try")),vcs.Error.None)
    testing.expect(t,!on_server(&sv,link,tried) && vcs.view_branch(&w.workspace.repo.view,"try")==nil)
    vcs.graph_extend(&w.workspace.repo.graph,&mac.s,w.workspace.repo.view.heads[:])
    testing.expect(t,vcs.graph_reaches(&w.workspace.repo.graph,w.workspace.repo.view.heads[:],tried),"its commit is still in the log")
    undo(&w.workspace,&mac.machine,1,"",nil)
    testing.expect(t,vcs.view_branch(&w.workspace.repo.view,"try")!=nil && branch_current(&w.workspace)=="hero")

    // The folder of hero is gone: it may be opened again here.
    project_close(&w)
    testing.expect(t,os.remove_all(beside)==nil)
    go(t,&mac,&p,"hero")
    testing.expect_value(t,branch_current(&p.workspace),"hero")
}

// Every branch main takes in goes as main moves: on the machine that merges,
// from the team at the publish, and on another machine at its pull. One with
// commits of its own stays, and one just made at main, and one another folder
// has open.
@(test)
a_branch_main_takes_in_goes :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-team-taken")
    if folder=="" {return}
    sv:hub.Server
    if !server_open(t,&sv,folder) {return}
    defer hub.server_stop(&sv)
    mac,pc:Team_Machine
    if !team_open(t,&mac,folder,"Ana") || !team_open(t,&pc,folder,"Ben") {return}
    defer team_close(&mac)
    defer team_close(&pc)
    root:=strings.concatenate({mac.folder,"/game"},context.temp_allocator)
    clone,beside:=strings.concatenate({pc.folder,"/game"},context.temp_allocator),strings.concatenate({mac.folder,"/beside"},context.temp_allocator)
    write(t,root,"a.txt","a\n")
    p,q,w:Project
    if !testing.expect_value(t,project_create(&p,root,&mac.s),vcs.Error.None) {return}
    defer project_close(&p)
    team,_:=remote.machine_team_create(&mac.machine,test_server(&sv),"studio",sv.operator)
    link,_:=project_join(&p,&mac.machine,team,.Team)
    publish(&p,&mac.machine,{closing="origin"},nil)
    text,_:=remote.machine_invite(&mac.machine,team,.Writer,"")
    remote.machine_join(&pc.machine,text)
    _,ce:=project_clone_folder(&pc.s,&pc.machine,clone,team,link.repo)
    if !testing.expectf(t,ce==.None,"clone: %s",pc.machine.why) {return}
    if !testing.expect_value(t,project_open(&q,clone,&pc.s),vcs.Error.None) {return}
    defer project_close(&q)
    go :: proc(t:^testing.T,x:^Team_Machine,p:^Project,name:string,loc:=#caller_location) {
        plan,e:=switch_plan(p,&x.machine,name)
        if e==.None {_,e=switch_to(p,&x.machine,plan,nil)}
        testing.expectf(t,e==.None,"switch %s: %v %s",name,e,x.machine.why,loc=loc)
    }
    names :: proc(p:^Project) -> string {
        list:=make([dynamic]string,context.temp_allocator)
        for b in p.workspace.repo.view.branches {append(&list,b.name)}
        return strings.join(list[:]," ",context.temp_allocator)
    }

    for name in ([]string{"hero","fix","open","new"}) {
        go(t,&mac,&p,"main")
        testing.expect_value(t,branch_new(&p,&mac.machine,name),vcs.Error.None)
        if name!="new" {write(t,root,fmt.tprintf("%s.txt",name),"by Ana\n")}
        _,_,e:=publish(&p,&mac.machine,{closing=name=="new"?"":name},nil)
        testing.expectf(t,e==.None,"publish %s: %s",name,mac.machine.why)
    }
    teams_sync(&pc.machine)
    go(t,&pc,&q,"hero")
    go(t,&pc,&q,"fix")
    write(t,clone,"more.txt","by Ben\n")
    commit(&q,&pc.machine,"more",nil,nil)
    go(t,&pc,&q,"main")
    go(t,&mac,&p,"main")
    if !testing.expectf(t,project_workspace_add(&w,beside,&mac.s,root,&mac.machine.why,branch="open",t=&mac.machine)==.None,"%s",mac.machine.why) {return}
    project_close(&w)

    for name in ([]string{"hero","fix","open"}) {
        _,e:=merge(&p,&mac.machine,name,nil)
        testing.expectf(t,e==.None,"merge %s: %s",name,mac.machine.why)
    }
    testing.expect_value(t,names(&p),"main new open")
    said:=branches_taken_text(&p.workspace)
    testing.expect(t,strings.contains(said,"Removed branch hero") && strings.contains(said,"Removed branch fix") && strings.contains(said,beside),said)
    _,published,e:=publish(&p,&mac.machine,{},nil)
    testing.expectf(t,e==.None && len(published.taken)==3 && strings.contains(publish_text("",published),"went with it"),"%v %s %v",e,mac.machine.why,published)
    refs,_:=remote.machine_refs(&mac.machine,team,link.repo)
    testing.expect(t,len(refs.branches)==2 && refs.branches[0].name=="main" && refs.branches[1].name=="new")
    journal:=make([dynamic]Move_View,context.temp_allocator)
    moves(&p,&mac.machine,"main",&journal)
    testing.expectf(t,len(journal)==5 && journal[0].why==.Merge && journal[0].commit!="" && journal[0].from=="" && journal[3].branch=="main","%v",journal)

    pulled,ue:=pull(&q,&pc.machine,"",nil)
    testing.expectf(t,ue==.None && pulled.conflicts==0 && names(&q)=="fix main","%v %s %s",ue,pc.machine.why,names(&q))

    // One nobody goes on with is taken from the team: at once when main holds
    // it, and with force when it does not.
    go(t,&pc,&q,"fix")
    publish(&q,&pc.machine,{},nil)
    for x in ([]struct {name:string,force:bool,error:vcs.Error,says:string}{
        {"new",false,.None,"main holds all of it"},{"main",true,.Invalid_Argument,"main stays"},{"nope",true,.Invalid_Argument,"no branch"},
        {"fix",false,.Invalid_Argument,"--force"},{"fix",true,.None,"commits main lacks"},
    }) {
        gone,re:=team_branch_remove(&mac.s,&mac.machine,link,x.name,x.force)
        testing.expectf(t,re==x.error && strings.contains(re==.None?gone:mac.machine.why,x.says),"%s: %v %s %s",x.name,re,gone,mac.machine.why)
    }
    refs,_=remote.machine_refs(&mac.machine,team,link.repo)
    testing.expect(t,len(refs.branches)==1 && names(&q)=="fix main","another machine keeps its own")

    // What the team has is nobody's to change, under a commit of another machine too.
    write(t,root,"late.txt","by Ana\n")
    late,_,le:=publish(&p,&mac.machine,{closing="late"},nil)
    go(t,&pc,&q,"main")
    pull(&q,&pc.machine,"",nil)
    write(t,clone,"later.txt","by Ben\n")
    _,_,be:=publish(&q,&pc.machine,{closing="later"},nil)
    testing.expectf(t,le==.None && be==.None,"%v %s, %v %s",le,mac.machine.why,be,pc.machine.why)
    teams_sync(&mac.machine)
    c,_:=vcs.commit_get(&mac.s,late,context.temp_allocator)
    ask,refused:=commit_text(c.id),""
    _,ae:=describe(&p,&mac.machine,hex(late[:]),"said better")
    testing.expectf(t,ae==.Invalid_Argument && strings.contains(mac.machine.why,"the team's main holds"),"%v %s",ae,mac.machine.why)
    _,_,ae=split(&p,&mac.machine,ask,{"late.txt"},nil,&refused)
    testing.expectf(t,ae==.Invalid_Argument && strings.contains(refused,"the team's main holds"),"%v %s",ae,refused)
    _,ae=drop(&p,&mac.machine,ask,nil)
    testing.expectf(t,ae==.Invalid_Argument && strings.contains(mac.machine.why,vcs.PROGRAM+" revert"),"%v %s",ae,mac.machine.why)

    // Files that were never here come for a restore, and what it takes back
    // goes to main though main moved, with what moved it.
    from,_:=revision_resolve(&p,&mac.machine,"main@team")
    lacking,_:=remote.files_lacking(&mac.s,from)
    fe:=files_ensure(&p,&mac.machine,from)
    re:=restore(&p.workspace,from,{"later.txt"},nil)
    testing.expectf(t,len(lacking)>0 && fe==.None && re==.None && read_text(root,"later.txt")=="by Ben\n","%d, %v, %v %s",len(lacking),fe,re,mac.machine.why)
    re=restore(&p.workspace,c.parents[0],nil,nil)
    testing.expectf(t,re==.None && read_text(root,"late.txt")=="<missing>","%v",re)
    _,_,le=publish(&p,&mac.machine,{closing="as before late"},nil)
    testing.expect_value(t,le,vcs.Error.Stale)
    _,_,le=publish(&p,&mac.machine,{closing="as before late",retry=true},nil)
    testing.expectf(t,le==.None,"%v %s",le,mac.machine.why)
    pull(&q,&pc.machine,"",nil)
    testing.expect(t,read_text(clone,"late.txt")=="<missing>" && read_text(clone,"later.txt")=="by Ben\n")
}

// The backup of a commit that was amended ends in the write that puts the
// amended one on the server, and in no other: a connection cut before it
// leaves the old one, and one cut after it the new one. What this machine
// asked the server to end it no longer believes there, whatever answer was
// lost: a branch brought back goes up again.
@(test)
a_backup_cut_short_leaves_the_line_it_would_end :: proc(t:^testing.T) {
    context.allocator=runtime.heap_allocator() // the backup runs on a thread
    folder:=base.test_folder(t,"kai-backup-cut")
    if folder=="" {return}
    pauses:hub.Pauses
    sv:hub.Server
    if !server_open(t,&sv,folder,pauses=&pauses) {return}
    defer hub.server_stop(&sv)
    mac:Team_Machine
    if !team_open(t,&mac,folder,"Ana") {return}
    defer team_close(&mac)
    root:=strings.concatenate({mac.folder,"/game"},context.temp_allocator)
    write(t,root,"project.mirai","{\"name\": \"Cut\"}\n")
    p:Project
    if !testing.expect_value(t,project_create(&p,root,&mac.s),vcs.Error.None) {return}
    defer project_close(&p)
    team,_:=remote.machine_team_create(&mac.machine,test_server(&sv),"studio",sv.operator)
    link,_:=project_join(&p,&mac.machine,team,.Team)
    _,_,pe:=publish(&p,&mac.machine,{closing="first"},nil)
    if !testing.expectf(t,pe==.None,"publish: %s",mac.machine.why) {return}
    write(t,root,"a.txt","a\n")
    made,_:=commit(&p,&mac.machine,"a",nil,nil)
    _,be:=backup(&mac.s,&mac.machine,link,made)
    testing.expectf(t,be==.None,"backup: %s",mac.machine.why)

    Sending :: struct {mac:^Team_Machine,link:remote.Link,revision:vcs.Revision,cancel:bool,error:vcs.Error}
    alone :: proc(t:^testing.T,sv:^hub.Server,link:remote.Link,revision:vcs.Revision,when_:string,loc:=#caller_location) {
        refs,_:=authority.refs_kept(sv.backing,link.team,link.repo)
        testing.expectf(t,len(refs.heads)==1 && refs.heads[0].target==revision,"%s: %d heads",when_,len(refs.heads),loc=loc)
    }
    for point,i in ([2]hub.Pause_Point{.Put_End,.Ref_Write}) {
        amended,de:=describe(&p,&mac.machine,hex(made[:]),fmt.tprintf("a, said better %d",i))
        testing.expect_value(t,de,vcs.Error.None)
        x:=Sending{mac=&mac,link=link,revision=amended}
        hub.pause_arm(&pauses,point)
        sender:=thread.create_and_start_with_poly_data(&x,proc(x:^Sending) {
            _,x.error=backup(&x.mac.s,&x.mac.machine,x.link,x.revision,cancel=&x.cancel)
            vcs.thread_end()
        })
        testing.expectf(t,hub.pause_reached(&pauses,point),"the server waits at %v",point)
        alone(t,&sv,link,made,"before the write")
        sync.atomic_store(&x.cancel,true)
        thread.join(sender)
        thread.destroy(sender)
        testing.expectf(t,x.error!=.None,"cut at %v",point)
        hub.pause_release(&pauses,point)
        if point==.Ref_Write {
            // The server goes on alone, and writes both or nothing.
            for _ in 0..<500 {
                refs,_:=authority.refs_kept(sv.backing,link.team,link.repo)
                if refs.heads[0].target!=made {break}
                time.sleep(10*time.Millisecond)
            }
            alone(t,&sv,link,amended,"the answer was lost")
        } else {
            alone(t,&sv,link,made,"cut before the write")
        }
        told,_:=remote.machine_refs(&mac.machine,link.team,link.repo)
        testing.expect(t,len(told.heads)==0,"the one it asked to end is not counted on")
        l,line,any:=backup_pending(&mac.s,&mac.machine,root)
        testing.expect(t,any && line==amended,"it still waits to go up")
        _,be=backup(&mac.s,&mac.machine,l,line)
        testing.expectf(t,be==.None,"backup: %s",mac.machine.why)
        alone(t,&sv,link,amended,"sent again")
        made=amended
    }

    testing.expect_value(t,branch_new(&p,&mac.machine,"try"),vcs.Error.None)
    write(t,root,"try.txt","try\n")
    tried,_:=commit(&p,&mac.machine,"try",nil,nil)
    _,be=backup(&mac.s,&mac.machine,link,tried)
    testing.expectf(t,be==.None,"backup: %s",mac.machine.why)
    plan,_:=switch_plan(&p,&mac.machine,"main")
    _,se:=switch_to(&p,&mac.machine,plan,nil)
    testing.expect_value(t,se,vcs.Error.None)
    Removing :: struct {p:^Project,mac:^Team_Machine,cancel:bool,end:Backup_End,error:vcs.Error}
    x:=Removing{p=&p,mac=&mac}
    mac.machine.cancel=&x.cancel
    hub.pause_arm(&pauses,.Ref_Write)
    remover:=thread.create_and_start_with_poly_data(&x,proc(x:^Removing) {
        x.end,x.error=branch_remove(x.p,&x.mac.machine,"try")
        vcs.thread_end()
    })
    testing.expect(t,hub.pause_reached(&pauses,.Ref_Write),"the server waits to end it")
    sync.atomic_store(&x.cancel,true)
    thread.join(remover)
    thread.destroy(remover)
    mac.machine.cancel=nil
    testing.expect(t,x.error==.None && x.end==.Unsaid,"the answer was lost")
    hub.pause_release(&pauses,.Ref_Write)
    for _ in 0..<500 {
        refs,_:=authority.refs_kept(sv.backing,link.team,link.repo)
        if refs.heads[0].target!=tried {break}
        time.sleep(10*time.Millisecond)
    }
    alone(t,&sv,link,made,"the server ended it all the same")
    _,ue:=undo(&p.workspace,&mac.machine,1,"",nil)
    testing.expect_value(t,ue,vcs.Error.None)
    for _ in 0..<3 {
        l,line,any:=backup_pending(&mac.s,&mac.machine,root)
        if !any {break}
        backup(&mac.s,&mac.machine,l,line)
    }
    alone(t,&sv,link,tried,"the branch that came back goes up again")
}

// The removal of a branch ends its backup and says so. With the server away
// it says the backup may stay, and it does until the branch is brought back
// and removed again; once brought back, the next backup sends it by itself.
@(test)
a_removed_branch_says_what_becomes_of_its_backup :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-branch-backup")
    if folder=="" {return}
    sv:hub.Server
    if !server_open(t,&sv,folder) {return}
    stopped:=false
    defer if !stopped {hub.server_stop(&sv)}
    mac:Team_Machine
    if !team_open(t,&mac,folder,"Ana") {return}
    defer team_close(&mac)
    root:=strings.concatenate({mac.folder,"/game"},context.temp_allocator)
    write(t,root,"project.mirai","{\"name\": \"Removed\"}\n")
    p:Project
    if !testing.expect_value(t,project_create(&p,root,&mac.s),vcs.Error.None) {return}
    defer project_close(&p)
    team,_:=remote.machine_team_create(&mac.machine,test_server(&sv),"studio",sv.operator)
    link,_:=project_join(&p,&mac.machine,team,.Team)
    first,_,pe:=publish(&p,&mac.machine,{closing="first"},nil)
    if !testing.expectf(t,pe==.None,"publish: %s",mac.machine.why) {return}
    testing.expect_value(t,branch_new(&p,&mac.machine,"try"),vcs.Error.None)
    write(t,root,"try.txt","try\n")
    tried,_:=commit(&p,&mac.machine,"try",nil,nil)
    _,se:=switch_to(&p,&mac.machine,{parents={first},onto="main"},nil)
    testing.expect_value(t,se,vcs.Error.None)

    kept :: proc(sv:^hub.Server,link:remote.Link) -> int {
        refs,_:=authority.refs_kept(sv.backing,link.team,link.repo)
        return len(refs.heads)
    }
    // On main now: the commit of try goes up by itself.
    send :: proc(t:^testing.T,x:^Team_Machine,root:string,tried:vcs.Revision,loc:=#caller_location) {
        l,line,any:=backup_pending(&x.s,&x.machine,root)
        if !testing.expect(t,any && line==tried,"try waits to go up",loc=loc) {return}
        _,e:=backup(&x.s,&x.machine,l,line)
        testing.expectf(t,e==.None,"backup: %s",x.machine.why,loc=loc)
    }
    remove :: proc(t:^testing.T,x:^Team_Machine,p:^Project,expect:Backup_End,says:string,loc:=#caller_location) {
        end,e:=branch_remove(p,&x.machine,"try")
        testing.expectf(t,e==.None && end==expect,"remove: %v %v",e,end,loc=loc)
        text:=branch_removed_text("try",end)
        testing.expectf(t,strings.contains(text,says) && strings.contains(text,vcs.PROGRAM+" undo"),"%s",text,loc=loc)
    }
    back :: proc(t:^testing.T,x:^Team_Machine,p:^Project,loc:=#caller_location) {
        _,e:=undo(&p.workspace,&x.machine,1,"",nil)
        testing.expect(t,e==.None && vcs.view_branch(&p.workspace.repo.view,"try")!=nil,"try is back",loc=loc)
    }
    remove(t,&mac,&p,.None,"its commits stay")
    back(t,&mac,&p)
    send(t,&mac,root,tried)
    testing.expect_value(t,kept(&sv,link),1)
    // Another workspace, which wrote its last operation while try was there, sends it no more.
    beside:=strings.concatenate({mac.folder,"/beside"},context.temp_allocator)
    q:Project
    if !testing.expectf(t,project_workspace_add(&q,beside,&mac.s,root,&mac.machine.why)==.None,"add: %s",mac.machine.why) {return}
    project_close(&q)
    remove(t,&mac,&p,.Ended,"Its backup on the server ends too")
    testing.expect_value(t,kept(&sv,link),0)
    _,_,again:=backup_pending(&mac.s,&mac.machine,beside)
    testing.expect(t,!again,"nothing of a removed branch waits, seen from another workspace")
    back(t,&mac,&p)
    send(t,&mac,root,tried)
    testing.expect_value(t,kept(&sv,link),1)

    port:=sv.port
    hub.server_stop(&sv)
    stopped=true
    remove(t,&mac,&p,.Unsaid,"its backup may stay there")
    sv={}
    if !server_open(t,&sv,folder,port=port) {return}
    stopped=false
    testing.expect_value(t,kept(&sv,link),1)
    // A later commit leaves it as it is.
    write(t,root,"m.txt","m\n")
    made,_:=commit(&p,&mac.machine,"m",nil,nil)
    _,be:=backup(&mac.s,&mac.machine,link,made)
    testing.expectf(t,be==.None && kept(&sv,link)==2,"backup: %s",mac.machine.why)
    for _ in 0..<4 {
        if vcs.view_branch(&p.workspace.repo.view,"try")!=nil {break}
        undo(&p.workspace,&mac.machine,1,"",nil)
    }
    remove(t,&mac,&p,.Ended,"Its backup on the server ends too")
    testing.expect_value(t,kept(&sv,link),1)

    // One that also holds what two other branches stand at, which went up with it alone: theirs stay.
    below:[2]vcs.Revision
    for name,i in ([2]string{"fix","art"}) {
        _,se=switch_to(&p,&mac.machine,{parents={first}},nil)
        testing.expect_value(t,se,vcs.Error.None)
        testing.expect_value(t,branch_new(&p,&mac.machine,name),vcs.Error.None)
        write(t,root,fmt.tprintf("%s.txt",name),name)
        below[i],_=commit(&p,&mac.machine,name,nil,nil)
    }
    _,se=switch_to(&p,&mac.machine,{parents=below[:]},nil)
    testing.expect_value(t,se,vcs.Error.None)
    testing.expect_value(t,branch_new(&p,&mac.machine,"try"),vcs.Error.None)
    both,_:=commit(&p,&mac.machine,"both",nil,nil)
    _,be=backup(&mac.s,&mac.machine,link,both)
    testing.expectf(t,be==.None && kept(&sv,link)==2,"backup: %s",mac.machine.why)
    plan,_:=switch_plan(&p,&mac.machine,"main")
    _,se=switch_to(&p,&mac.machine,plan,nil)
    testing.expect_value(t,se,vcs.Error.None)
    remove(t,&mac,&p,.Ended,"Its backup on the server ends too")
    refs,_:=authority.refs_kept(sv.backing,link.team,link.repo)
    testing.expect_value(t,len(refs.heads),3)
    for x in below {
        found:=false
        for h in refs.heads {found||=h.target==x}
        testing.expect(t,found,"what another branch stands at stays")
    }
}

// A drop and an amend in one folder leave on the server what another folder
// has there and stands on, until what takes its place is up.
@(test)
a_backup_another_folder_stands_on_stays_until_replaced :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-backup-beside")
    if folder=="" {return}
    sv:hub.Server
    if !server_open(t,&sv,folder) {return}
    defer hub.server_stop(&sv)
    mac:Team_Machine
    if !team_open(t,&mac,folder,"Ana") {return}
    defer team_close(&mac)
    root:=strings.concatenate({mac.folder,"/game"},context.temp_allocator)
    beside:=strings.concatenate({mac.folder,"/beside"},context.temp_allocator)
    write(t,root,"project.mirai","{\"name\": \"Beside\"}\n")
    p,q:Project
    if !testing.expect_value(t,project_create(&p,root,&mac.s),vcs.Error.None) {return}
    defer project_close(&p)
    team,_:=remote.machine_team_create(&mac.machine,test_server(&sv),"studio",sv.operator)
    link,_:=project_join(&p,&mac.machine,team,.Team)
    _,_,pe:=publish(&p,&mac.machine,{closing="first"},nil)
    if !testing.expectf(t,pe==.None,"publish: %s",mac.machine.why) {return}
    if !testing.expectf(t,project_workspace_add(&q,beside,&mac.s,root,&mac.machine.why)==.None,"add: %s",mac.machine.why) {return}
    defer project_close(&q)
    holds :: proc(sv:^hub.Server,link:remote.Link,x:vcs.Revision) -> bool {
        refs,_:=authority.refs_kept(sv.backing,link.team,link.repo)
        for h in refs.heads {if h.target==x {return true}}
        return false
    }
    for amends in ([2]bool{false,true}) {
        write(t,root,amends?"c.txt":"a.txt","under\n")
        under,_:=commit(&p,&mac.machine,"under",nil,nil)
        _,e:=switch_to(&q,&mac.machine,{parents={under}},nil)
        testing.expect_value(t,e,vcs.Error.None)
        write(t,beside,amends?"d.txt":"b.txt","on it\n")
        on,_:=commit(&q,&mac.machine,"on it",nil,nil)
        _,e=backup(&mac.s,&mac.machine,link,on)
        testing.expectf(t,e==.None && holds(&sv,link,on),"backup: %s",mac.machine.why)
        if amends {
            write(t,root,"c.txt","under, better\n")
            _,e=amend(&p,&mac.machine,"")
        } else {
            said:string
            said,e=drop(&p,&mac.machine,hex(under[:]),nil)
            testing.expect(t,strings.contains(said,"the team's server keeps it"),said)
        }
        testing.expectf(t,e==.None,"%v %s",e,mac.machine.why)
        for _ in 0..<3 {
            l,line,any:=backup_pending(&mac.s,&mac.machine,root)
            if !any {break}
            backup(&mac.s,&mac.machine,l,line)
        }
        testing.expect(t,holds(&sv,link,on),"what the other folder has there stays")
        l,line,any:=backup_pending(&mac.s,&mac.machine,beside)
        testing.expect(t,any && line!=on,"as it is now it waits in that folder")
        _,e=backup(&mac.s,&mac.machine,l,line)
        testing.expectf(t,e==.None && holds(&sv,link,line),"backup: %s",mac.machine.why)
        // A dropped commit has no later version, so nothing ends the head that holds it.
        testing.expect_value(t,holds(&sv,link,on),!amends)
    }
}

// A switch by the id of a commit names the branch it goes onto and the place
// of what was not committed, and both are so: read back from the repository.
@(test)
a_switch_says_where_it_goes_and_what_it_left :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-switch-says")
    if folder=="" {return}
    mac:Team_Machine
    if !team_open(t,&mac,folder,"Ana") {return}
    defer team_close(&mac)
    // stays: the branch the edit is a commit of after, "" when of none.
    for c,i in ([]struct {from,to,onto,stays:string,by_id:bool}{
        {"main","main","main","",true},
        {"main","side","side","main",true},
        {"side","main","main","side",true},
        {"main","side","side","main",false},
        {"","main","main","",true},
        {"","side","side","",false},
    }) {
        root:=fmt.tprintf("%s/game%d",mac.folder,i)
        write(t,root,"project.mirai","{\"name\": \"Switch\"}\n")
        p:Project
        if !testing.expect_value(t,project_create(&p,root,&mac.s),vcs.Error.None) {return}
        defer project_close(&p)
        w:=&p.workspace
        commit(&p,&mac.machine,"first",nil,nil)
        branch_new(&p,&mac.machine,"side")
        write(t,root,"side.txt","side\n")
        side,_:=commit(&p,&mac.machine,"side",nil,nil)
        go :: proc(t:^testing.T,x:^Team_Machine,p:^Project,name:string,loc:=#caller_location) -> (done:Switched,text:string) {
            plan,e:=switch_plan(p,&x.machine,name)
            for &b in p.workspace.repo.view.branches {testing.expect(t,plan.onto=="" || raw_data(plan.onto)!=raw_data(b.name),"the plan outlives the view",loc=loc)}
            if e==.None {done,e=switch_to(p,&x.machine,plan,nil)}
            testing.expectf(t,e==.None,"switch %s: %v %s",name,e,x.machine.why,loc=loc)
            return done,switched_text(p,plan,done)
        }
        // The middle commit of a line of three is where no branch stands.
        write(t,root,"side2.txt","side\n")
        commit(&p,&mac.machine,"side 2",nil,nil)
        go(t,&mac,&p,c.from!=""?c.from:hex(side[:]))
        testing.expect_value(t,branch_current(w),c.from)
        stood,_:=revision_find(w,c.to)
        write(t,root,"edit.txt","an edit\n")
        done,text:=go(t,&mac,&p,c.by_id?hex(stood[:]):c.to)
        testing.expect_value(t,branch_current(w),c.onto)
        testing.expectf(t,strings.has_prefix(text,fmt.tprintf("On branch %s, at ",c.onto)),"case %d: %q",i,text)
        testing.expect_value(t,done.from,c.stays)
        testing.expectf(t,strings.contains(text,c.stays!=""?fmt.tprintf("kept as commit %s of %s.",done.left,c.stays):fmt.tprintf("kept as commit %s, on no branch",done.left)),"case %d: %q",i,text)
        at,_:=revision_find(w,c.to)
        testing.expect_value(t,at,stood)
        kept,ke:=revision_find(w,done.left)
        testing.expect_value(t,ke,vcs.Error.None)
        list:=make([dynamic]Branch_View,context.temp_allocator)
        branches(w,&list)
        for b in list {testing.expectf(t,(b.at==kept)==(b.name==c.stays),"case %d: the edit is on %q: %v",i,c.stays,b)}
    }
}

// Two workspaces that make, go onto or remove one branch at the same moment:
// one does, and the other is told who has it and stays as it was.
@(test)
a_branch_two_workspaces_take_at_once_goes_to_one :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-branch-race")
    if folder=="" {return}
    // The allocator of a test is for its own thread alone.
    context.allocator=runtime.heap_allocator()
    mac:Team_Machine
    if !team_open(t,&mac,folder,"Ana") {return}
    defer team_close(&mac)
    Side :: struct {
        root:string,
        p:Project,
        machine:remote.Machine,
        onto,why:string,
        make:bool,
        round:int,
        go:^sync.Barrier,
        error:vcs.Error,
        thread:^thread.Thread,
    }
    sides:[2]Side
    go:sync.Barrier
    sync.barrier_init(&go,2)
    for &x,i in sides {
        x.root=fmt.tprintf("%s/%s",mac.folder,i==0?"game":"beside")
        x.go=&go
        why:string
        if i==0 {
            write(t,x.root,"project.mirai","{\"name\": \"Race\"}\n")
            if !testing.expect_value(t,project_create(&x.p,x.root,&mac.s),vcs.Error.None) {return}
            commit(&x.p,&mac.machine,"first",nil,nil)
        } else if !testing.expectf(t,project_workspace_add(&x.p,x.root,&mac.s,sides[0].root,&why)==.None,"add: %s",why) {return}
        if !testing.expect_value(t,remote.machine_open(&x.machine,&mac.s),vcs.Error.None) {return}
        branch_new(&x.p,&x.machine,i==0?"home0":"home1")
        write(t,x.root,"own.txt",x.root)
        commit(&x.p,&x.machine,"own",nil,nil)
    }
    defer for &x in sides {
        project_close(&x.p)
        remote.machine_close(&x.machine)
    }
    for round in 0..<24 {
        homes:=[2]string{"home0","home1"}
        for &x,i in sides {
            x.make,x.round,x.onto=round%2==0,round,fmt.aprintf("race%d",round/2,allocator=context.temp_allocator)
            testing.expect_value(t,branch_current(&x.p.workspace),homes[i])
            x.thread=thread.create_and_start_with_poly_data(&x,proc(x:^Side) {
                x.machine.why="" // in the memory of a thread that ended
                sync.barrier_wait(x.go)
                if x.make {
                    x.error=branch_new(&x.p,&x.machine,x.onto)
                } else {
                    plan:Switch_Plan
                    plan,x.error=switch_plan(&x.p,&x.machine,x.onto)
                    if x.error==.None {_,x.error=switch_to(&x.p,&x.machine,plan,nil)}
                }
                x.why=strings.clone(x.machine.why,runtime.heap_allocator())
                vcs.thread_end()
            })
        }
        for &x in sides {thread.join(x.thread);thread.destroy(x.thread)}
        won:=sides[0].error==.None?0:1
        lost:=&sides[1-won]
        testing.expectf(t,sides[won].error==.None && lost.error==.Invalid_Argument,"round %d: %v and %v",round,sides[0].error,sides[1].error)
        testing.expectf(t,strings.contains(lost.why,sides[won].root),"round %d: %q names %s",round,lost.why,sides[won].root)
        for &x,i in sides {
            vcs.repo_refresh(&x.p.workspace.repo)
            testing.expectf(t,branch_current(&x.p.workspace)==(i==won?x.onto:homes[i]) && x.p.workspace.repo.lost=="","round %d: side %d is on %q",round,i,branch_current(&x.p.workspace))
            delete(x.why,runtime.heap_allocator())
        }
        x:=&sides[won]
        plan,_:=switch_plan(&x.p,&x.machine,homes[won])
        _,e:=switch_to(&x.p,&x.machine,plan,nil)
        testing.expect_value(t,e,vcs.Error.None)
    }
}

// A branch of the team whose files do not come, the server being away, leaves
// the new workspace there on no branch, held by nobody: it opens again.
@(test)
a_workspace_whose_branch_does_not_open_is_let_go :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-team-let-go")
    if folder=="" {return}
    sv:hub.Server
    if !server_open(t,&sv,folder) {return}
    stopped:=false
    defer if !stopped {hub.server_stop(&sv)}
    mac,pc:Team_Machine
    if !team_open(t,&mac,folder,"Ana") || !team_open(t,&pc,folder,"Ben") {return}
    defer team_close(&mac)
    defer team_close(&pc)
    root,clone,beside:=strings.concatenate({mac.folder,"/game"},context.temp_allocator),strings.concatenate({pc.folder,"/game"},context.temp_allocator),strings.concatenate({pc.folder,"/hero"},context.temp_allocator)
    write(t,root,"a.txt","a\n")
    p,q:Project
    if !testing.expect_value(t,project_create(&p,root,&mac.s),vcs.Error.None) {return}
    defer project_close(&p)
    team,_:=remote.machine_team_create(&mac.machine,test_server(&sv),"studio",sv.operator)
    link,_:=project_join(&p,&mac.machine,team,.Team)
    publish(&p,&mac.machine,{closing="origin"},nil)
    branch_new(&p,&mac.machine,"hero")
    write(t,root,"hero.txt","hero\n")
    _,_,e:=publish(&p,&mac.machine,{closing="hero"},nil)
    testing.expectf(t,e==.None,"publish: %s",mac.machine.why)
    text,_:=remote.machine_invite(&mac.machine,team,.Writer,"")
    remote.machine_join(&pc.machine,text)
    _,e=project_clone_folder(&pc.s,&pc.machine,clone,team,link.repo)
    testing.expectf(t,e==.None,"clone: %s",pc.machine.why)
    hub.server_stop(&sv)
    stopped=true
    why:string
    e=project_workspace_add(&q,beside,&pc.s,clone,&why,branch="hero",t=&pc.machine)
    testing.expectf(t,e==.Unreachable && strings.contains(why,"on no branch") && q.workspace.root=="","%v %s",e,why)
    e=project_open(&q,beside,&pc.s)
    testing.expectf(t,e==.None && branch_current(&q.workspace)=="","it opens again: %v",e)
    project_close(&q)
}
