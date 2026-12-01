package kai_assets

import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:std/base"
import "mirai:store"
import vcs "mirai:kai"

@(private="file")
put :: proc(t:^testing.T,root,path,text:string,loc:=#caller_location) {
    full:=strings.concatenate({root,"/",path},context.temp_allocator)
    if dir,_:=os.split_path(full);dir!="" {os.make_directory_all(dir)}
    testing.expect(t,os.write_entire_file(full,transmute([]u8)text)==nil,loc=loc)
    old:=time.time_add(time.now(),-time.Hour)
    os.change_times(full,old,old)
}

@(private="file")
get :: proc(root,path:string) -> string {
    bytes,e:=os.read_entire_file(strings.concatenate({root,"/",path},context.temp_allocator),context.temp_allocator)
    return e==nil?string(bytes):"<missing>"
}

@(private="file")
machine :: proc(t:^testing.T,name:string) -> (folder:string,s:store.Store,team:vcs.Team,ok:bool) {
    folder=base.test_folder(t,name)
    if folder=="" {return}
    e:store.Error
    s,e=store.open(strings.concatenate({folder,"/store"},context.temp_allocator))
    if !testing.expect_value(t,e,store.Error.None) {return}
    return folder,s,team,true
}

// A sandbox takes the project back where it began, in place: the files an
// agent edited, added and removed, its commits and bookmarks, whether it
// resets and goes on or stops. Entering twice, leaving outside one and either
// while an editor holds the workspace are refused with why.
@(test)
a_sandbox_takes_the_project_back_where_it_began :: proc(t:^testing.T) {
    folder,s,_,ok:=machine(t,"kai-sandbox")
    if !ok {return}
    defer store.close(&s)
    root:=strings.concatenate({folder,"/game"},context.temp_allocator)
    put(t,root,"project.mirai","{\"name\": \"Sandbox\"}\n")
    put(t,root,"assets/kept.txt","as it was\n")
    put(t,root,"assets/gone.txt","removed in the sandbox\n")
    p:Project
    if !testing.expect_value(t,project_create(&p,root,&s),vcs.Error.None) {return}
    // Unsnapshotted when the sandbox starts: the sandbox keeps it too.
    put(t,root,"assets/draft.txt","not committed yet\n")
    why:string
    testing.expect_value(t,sandbox_enter(root,&s,&why),vcs.Error.Locked)
    testing.expect(t,strings.contains(why,"holds this project"),why)
    project_close(&p)
    _,le:=sandbox_leave(root,&s,true,&why)
    testing.expect_value(t,le,vcs.Error.Missing)
    if !testing.expectf(t,sandbox_enter(root,&s,&why)==.None,"enter: %s",why) {return}
    testing.expect(t,sandbox_active(root),"the project is in a sandbox")
    testing.expect_value(t,sandbox_enter(root,&s,&why),vcs.Error.Invalid_Argument)

    Leave :: struct {stay:bool,commit:bool}
    for x in ([]Leave{{stay=true,commit=true},{stay=false,commit=false}}) {
        put(t,root,"assets/kept.txt","changed in the sandbox\n")
        put(t,root,"assets/new.txt","added in the sandbox\n")
        os.remove(strings.concatenate({root,"/assets/gone.txt"},context.temp_allocator))
        if x.commit {
            if !testing.expect_value(t,project_open(&p,root,&s),vcs.Error.None) {return}
            _,ne:=new_change(&p.workspace,nil,"",nil,closing="sandbox commit")
            testing.expect_value(t,ne,vcs.Error.None)
            testing.expect_value(t,vcs.bookmark_set(&p.workspace.repo,"sandbox",vcs.repo_working(&p.workspace.repo)),vcs.Error.None)
            project_close(&p)
        }
        changed,e:=sandbox_leave(root,&s,x.stay,&why)
        if !testing.expectf(t,e==.None,"leave: %v %s",e,why) {return}
        testing.expectf(t,len(changed)==3,"the three files the sandbox touched are written again: %v",changed)
        testing.expect_value(t,get(root,"assets/kept.txt"),"as it was\n")
        testing.expect_value(t,get(root,"assets/gone.txt"),"removed in the sandbox\n")
        testing.expect_value(t,get(root,"assets/new.txt"),"<missing>")
        testing.expect_value(t,get(root,"assets/draft.txt"),"not committed yet\n")
        testing.expect_value(t,sandbox_active(root),x.stay)
        if !testing.expect_value(t,project_open(&p,root,&s),vcs.Error.None) {return}
        testing.expect(t,vcs.view_bookmark(&p.workspace.repo.view,"sandbox")==nil,"the sandbox's bookmark is taken back")
        rows:=make([dynamic]Log_Row,context.temp_allocator)
        log(&p.workspace,0,&rows)
        for row in rows {testing.expect(t,row.change.description!="sandbox commit","the sandbox's commit is no visible change")}
        project_close(&p)
    }
}

// A sibling workspace is made beside a project an editor holds, from its
// working copy's parent, and taken out again; the last workspace of a
// repository is not.
@(test)
a_sibling_workspace_is_added_and_removed :: proc(t:^testing.T) {
    folder,s,_,ok:=machine(t,"kai-sibling")
    if !ok {return}
    defer store.close(&s)
    root:=strings.concatenate({folder,"/game"},context.temp_allocator)
    sibling:=strings.concatenate({folder,"/game-agent"},context.temp_allocator)
    put(t,root,"project.mirai","{\"name\": \"Sibling\"}\n")
    put(t,root,"assets/a.txt","a\n")
    p,q:Project
    if !testing.expect_value(t,project_create(&p,root,&s),vcs.Error.None) {return}
    defer project_close(&p)
    _,ne:=new_change(&p.workspace,nil,"",nil,closing="first")
    testing.expect_value(t,ne,vcs.Error.None)
    why:string
    if !testing.expectf(t,project_workspace_add(&q,sibling,&s,root,&why)==.None,"add: %s",why) {return}
    testing.expect_value(t,get(sibling,"assets/a.txt"),"a\n")
    project_close(&q)
    testing.expect_value(t,project_workspace_add(&q,sibling,&s,root,&why),vcs.Error.Invalid_Argument)
    testing.expect(t,strings.contains(why,"not empty"),why)
    put(t,sibling,"assets/b.txt","made by the agent\n")
    kept,re:=project_workspace_remove(sibling,&s,&why)
    testing.expectf(t,re==.None && kept!={},"removed, its edit kept: %v %s",re,why)
    testing.expect(t,!project_exists(sibling) && get(sibling,"assets/b.txt")=="made by the agent\n","its files stay, its state goes")
    project_close(&p)
    _,re=project_workspace_remove(root,&s,&why)
    testing.expect_value(t,re,vcs.Error.Invalid_Argument)
    testing.expect(t,strings.contains(why,"only workspace"),why)
    testing.expect_value(t,project_open(&p,root,&s),vcs.Error.None)
}

// A project in no org says which repository it is and the command that links
// it: no org on the machine, an org that lists the repository without a link
// here, one that has another repository of its name, or orgs to add it to.
@(test)
a_project_in_no_org_says_how_to_link_it :: proc(t:^testing.T) {
    folder,s,team,ok:=machine(t,"kai-link-why")
    if !ok {return}
    defer store.close(&s)
    if !testing.expect_value(t,vcs.team_open(&team,&s),vcs.Error.None) {return}
    defer vcs.team_close(&team)
    testing.expect_value(t,vcs.team_profile_set(&team,"Ana","laptop"),vcs.Error.None)
    root:=strings.concatenate({folder,"/game"},context.temp_allocator)
    put(t,root,"project.mirai","{\"name\": \"Lighthouse\"}\n")
    p:Project
    if !testing.expect_value(t,project_create(&p,root,&s),vcs.Error.None) {return}
    defer project_close(&p)
    id:=p.workspace.repo.id
    repo:=hex(id[:])
    Case :: struct {setup:proc(t:^testing.T,team:^vcs.Team,id:vcs.Repo_Id),says:[]string}
    cases:=[]Case{
        {nil,{repo,"this machine is in none","mirai kai org new"}},
        {proc(t:^testing.T,team:^vcs.Team,id:vcs.Repo_Id) {vcs.team_org_create(team,"studio")},{repo,"mirai kai org add org --org studio "}},
        {proc(t:^testing.T,team:^vcs.Team,id:vcs.Repo_Id) {
            org:=vcs.team_org_ids(team)[0]
            testing.expect_value(t,vcs.team_repo_set(team,org,{id=vcs.Repo_Id{1=1},name="Lighthouse"}),vcs.Error.None)
        },{repo,"another one","mirai kai pull studio"}},
        {proc(t:^testing.T,team:^vcs.Team,id:vcs.Repo_Id) {
            org:=vcs.team_org_ids(team)[0]
            testing.expect_value(t,vcs.team_repo_set(team,org,{id=id,name="Lighthouse",public=true}),vcs.Error.None)
        },{repo,"org studio lists it","mirai kai org add public --org studio"}},
    }
    for c in cases {
        if c.setup!=nil {c.setup(t,&team,id)}
        _,_,_,e:=publish(&p,&team,BOOKMARK_DEFAULT,"",nil)
        testing.expect_value(t,e,vcs.Error.Missing)
        for text in c.says {testing.expectf(t,strings.contains(team.why,text),"%q says %q",team.why,text)}
    }
}

// A publish from a working copy that does not hold where main is now, which
// another workspace moved, is refused before anything closes, and goes once
// an update takes main.
@(test)
a_publish_that_would_drop_main_is_refused :: proc(t:^testing.T) {
    folder,s,team,ok:=machine(t,"kai-publish-behind")
    if !ok {return}
    defer store.close(&s)
    if !testing.expect_value(t,vcs.team_open(&team,&s),vcs.Error.None) {return}
    defer vcs.team_close(&team)
    testing.expect_value(t,vcs.team_profile_set(&team,"Ana","laptop"),vcs.Error.None)
    a_root:=strings.concatenate({folder,"/a"},context.temp_allocator)
    b_root:=strings.concatenate({folder,"/b"},context.temp_allocator)
    put(t,a_root,"project.mirai","{\"name\": \"Lighthouse\"}\n")
    put(t,a_root,"assets/a.txt","one\n")
    a,b:Project
    if !testing.expect_value(t,project_create(&a,a_root,&s),vcs.Error.None) {return}
    defer project_close(&a)
    org,_:=vcs.team_org_create(&team,"studio")
    link,je:=project_join(&a,&team,org,false)
    testing.expect_value(t,je,vcs.Error.None)
    if _,_,_,pe:=publish(&a,&team,BOOKMARK_DEFAULT,"first",nil);!testing.expectf(t,pe==.None,"publish: %s",team.why) {return}
    if !testing.expectf(t,project_clone(&b,&team,b_root,&s,org,link.repo)==.None,"clone: %s",team.why) {return}
    defer project_close(&b)
    _,ce:=clone_checkout(&b,&team)
    testing.expect_value(t,ce,vcs.Error.None)
    put(t,a_root,"assets/a.txt","two, from a\n")
    if _,_,_,pe:=publish(&a,&team,BOOKMARK_DEFAULT,"second",nil);!testing.expectf(t,pe==.None,"publish: %s",team.why) {return}

    put(t,b_root,"assets/b.txt","b's own\n")
    _,_,_,pe:=publish(&b,&team,BOOKMARK_DEFAULT,"from b",nil)
    testing.expect_value(t,pe,vcs.Error.Invalid_Argument)
    testing.expectf(t,strings.contains(team.why,"mirai kai update"),"the refusal says how to fix it: %s",team.why)
    c,_:=vcs.change_get(&s,vcs.repo_working(&b.workspace.repo),context.temp_allocator)
    testing.expect_value(t,c.description,"")
    _,ue:=update_from_main(&b,&team,nil)
    testing.expectf(t,ue==.None,"update: %s",team.why)
    _,_,_,pe=publish(&b,&team,BOOKMARK_DEFAULT,"from b",nil)
    testing.expectf(t,pe==.None,"once main is taken, the publish goes: %s",team.why)
    testing.expect_value(t,get(b_root,"assets/a.txt"),"two, from a\n")
}
