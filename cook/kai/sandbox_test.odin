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
machine :: proc(t:^testing.T,name:string) -> (folder:string,s:store.Store,ok:bool) {
    folder=base.test_folder(t,name)
    if folder=="" {return}
    e:store.Error
    s,e=store.open(strings.concatenate({folder,"/store"},context.temp_allocator))
    if !testing.expect_value(t,e,store.Error.None) {return}
    return folder,s,true
}

// A sandbox takes the project back where it began, in place: the files an
// agent edited, added and removed, its commits and bookmarks, whether it
// resets and goes on or stops. Entering twice, leaving outside one and either
// while an editor holds the workspace are refused with why.
@(test)
a_sandbox_takes_the_project_back_where_it_began :: proc(t:^testing.T) {
    folder,s,ok:=machine(t,"kai-sandbox")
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
        log(&p.workspace,nil,0,&rows)
        for row in rows {testing.expect(t,row.change.description!="sandbox commit","the sandbox's commit is no visible change")}
        project_close(&p)
    }
}

// A sibling workspace is made beside a project an editor holds, from its
// working copy's parent, and taken out again; the last workspace of a
// repository is not.
@(test)
a_sibling_workspace_is_added_and_removed :: proc(t:^testing.T) {
    folder,s,ok:=machine(t,"kai-sibling")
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
