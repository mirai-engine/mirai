package client
import "mirai:kai/authority"

import "base:runtime"
import "core:fmt"
import "core:math/rand"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:std/base"
import "mirai:store"
import vcs "mirai:kai"
import "mirai:kai/hub"
import "mirai:kai/remote"

// Ana's workspaces of one repository and Ben's, with a store of its own, take
// random steps while the server of their team goes away and comes back. After
// each (model_check):
//   - every text a command found in a file, and so every one committed, is
//     reachable from the operation log;
//   - a branch is open in one workspace, and a step moves only its own;
//   - a branch loses no described commit but by a removal, a drop or an undo,
//     and goes by itself only when main holds it.
//
// MIRAI_KAI_MODEL="<first seed> <seeds> <steps>" runs others than the few of
// the suite; a failure prints its seed and the last steps. Ids are not of the
// seed, so one that failed may need some runs to fail again.

@(private="file") MODEL_NAMES :: [?]string{"main","art","fix","try"}
@(private="file") MODEL_PATHS :: [?]string{"a.txt","b.txt","notes.txt","levels/one.txt","levels/two.txt"}

@(private="file")
Model_Commit :: struct {
    id:vcs.Commit_Id,
    parents:[]vcs.Revision,
    texts:[]int, // the numbers of the lines its files hold, in the sides of a conflict too
    described:bool,
}

// One of the two stores with its machine.
@(private="file")
Model_Machine :: struct {
    s:store.Store,
    machine:remote.Machine,
    folder:string,
    ops:map[store.Hash]struct{},           // of its log, read
    seen:map[vcs.Revision]struct{},        // commits a view of its log reaches
    texts:map[int]struct{},                // the lines those hold
    tips:map[string]vcs.Revision,          // where each branch stood after the last step
}

// A workspace: the first three are Ana's, the last Ben's.
@(private="file")
Model_Place :: struct {
    p:Project,
    open:bool,
    machine:int,
    root:string,
    on:string,              // the branch it is on
    dirty:map[string][]int, // the lines written that no command saw yet, by path
}

@(private="file")
Model_Step :: enum u8 {Edit,Commit,Describe,Amend,Split,Branch,Remove,Switch,Merge,Revert,Drop,Restore,Pull,Push,Undo,Redo,Add_Workspace,Remove_Workspace,Server}

@(private="file")
MODEL_WEIGHTS :: [Model_Step]int{
    .Edit=30,.Commit=16,.Describe=4,.Amend=5,.Split=5,.Branch=7,.Remove=6,.Switch=16,.Merge=8,.Revert=5,.Drop=5,.Restore=4,.Pull=7,.Push=7,.Undo=10,.Redo=6,
    .Add_Workspace=4,.Remove_Workspace=3,.Server=3,
}

@(private="file")
Model :: struct {
    folder:string,
    random:rand.Default_Random_State,
    sv:hub.Server,
    up:bool,
    port:int,
    machines:[2]Model_Machine,
    places:[4]Model_Place,
    link:remote.Link,
    commits:map[vcs.Revision]Model_Commit,
    kept:map[int]string, // the lines a command saw, and where
    texts,folders,steps:int,
    dropped:vcs.Commit_Id, // by the last step
    trace:[dynamic]string,
    why:string,          // what does not hold, "" while all does
}

@(private="file")
model_fail :: proc(m:^Model,format:string,args:..any) {
    if m.why=="" {m.why=fmt.aprintf(format,..args)}
}

@(private="file")
model_said :: proc(m:^Model,format:string,args:..any) {append(&m.trace,fmt.aprintf(format,..args))}

@(private="file")
model_below :: proc(m:^Model,n:int) -> int {return rand.int_max(n,rand.default_random_generator(&m.random))}

@(private="file")
model_chance :: proc(m:^Model,percent:int) -> bool {return model_below(m,100)<percent}

@(private="file")
model_pick_name :: proc(m:^Model) -> string {
    names:=MODEL_NAMES
    return names[model_below(m,len(names))]
}

// The numbers of the lines of text.
@(private="file")
model_lines :: proc(text:string,out:^[dynamic]int) {
    rest:=text
    for line in strings.split_lines_iterator(&rest) {
        if strings.has_prefix(line,"text ") {append(out,strconv.parse_int(line[5:]) or_else 0)}
    }
}

// ---- What the log holds

@(private="file")
model_commit :: proc(m:^Model,r:vcs.Revision) -> (c:Model_Commit,ok:bool) {
    if held,known:=m.commits[r];known {return held,true}
    texts:=make([dynamic]int)
    for &x in m.machines {
        v:=vcs.commit_get(&x.s,r,context.temp_allocator) or_continue
        list:=make([dynamic]vcs.File,context.temp_allocator)
        if vcs.tree_files(&x.s,v.tree,&list,context.temp_allocator)!=.None {continue}
        c,ok={id=v.id,parents=make([]vcs.Revision,len(v.parents)),described=v.description!=""},true
        copy(c.parents,v.parents)
        // A store may hold a commit without its files: what either has counts.
        for f in list {
            terms:=vcs.terms_make(vcs.Term,context.temp_allocator)
            if f.kind==.Conflict {
                if vcs.conflict_get(&x.s,f.address,&terms)!=.None {continue}
            } else {append(&terms.adds,vcs.Term{address=f.address})}
            for side in terms.adds {
                text,_:=vcs.file_bytes(&x.s,side.address,context.temp_allocator)
                model_lines(string(text),&texts)
            }
        }
    }
    c.texts=texts[:]
    if ok {m.commits[r]=c}
    return
}

// Adds to out the commits roots reach that are not in it.
@(private="file")
model_reach :: proc(m:^Model,roots:[]vcs.Revision,out:^map[vcs.Revision]struct{},texts:^map[int]struct{}=nil) {
    stack:=make([dynamic]vcs.Revision,context.temp_allocator)
    append(&stack,..roots)
    for len(stack)>0 {
        r:=pop(&stack)
        if r=={} || r in out {continue}
        c,ok:=model_commit(m,r)
        if !ok {
            model_fail(m,"a commit of the log does not read")
            return
        }
        out[r]={}
        if texts!=nil {for n in c.texts {texts[n]={}}}
        append(&stack,..c.parents)
    }
}

@(private="file")
model_view :: proc(m:^Model,k:int) -> ^vcs.Repo {
    for &x in m.places {if x.open && x.machine==k {return &x.p.workspace.repo}}
    return nil
}

// Reads what the log of machine k gained.
@(private="file")
model_log :: proc(m:^Model,k:int) {
    x:=&m.machines[k]
    r:=model_view(m,k)
    if e:=vcs.repo_refresh(r);e!=.None {model_fail(m,"the newest view does not read: %v",e)}
    stack:=make([dynamic]store.Hash,context.temp_allocator)
    append(&stack,r.op)
    for len(stack)>0 {
        a:=pop(&stack)
        if a in x.ops {continue}
        x.ops[a]={}
        o,e:=vcs.op_get(r.s,a,context.temp_allocator)
        w:vcs.View
        vcs.view_init(&w,context.temp_allocator)
        if e==.None {e=vcs.view_get(r.s,o.view,&w)}
        if e!=.None {
            model_fail(m,"an operation does not read: %v",e)
            return
        }
        roots:=make([dynamic]vcs.Revision,context.temp_allocator)
        append(&roots,..w.heads[:])
        for ws in w.workspaces {append(&roots,ws.revision)}
        for &b in w.branches {append(&roots,..b.terms.adds[:])}
        model_reach(m,roots[:],&x.seen,&x.texts)
        append(&stack,..o.parents)
    }
}

// ---- The steps

@(private="file")
model_edit :: proc(m:^Model,place:int) {
    x:=&m.places[place]
    for _ in 0..=model_below(m,2) {
        paths:=MODEL_PATHS
        path:=paths[model_below(m,len(paths))]
        full:=strings.concatenate({x.root,"/",path},context.temp_allocator)
        old,oe:=os.read_entire_file(full,context.temp_allocator)
        m.texts+=1
        text:=fmt.tprintf("text %d\n",m.texts)
        if oe==nil && model_chance(m,40) {text=strings.concatenate({string(old),text},context.temp_allocator)}
        os.make_directory_all(strings.concatenate({x.root,"/levels"},context.temp_allocator))
        if os.write_entire_file(full,transmute([]u8)text)!=nil {model_fail(m,"%s is not written",full)}
        before:=time.time_add(time.now(),-time.Hour) // a file just written is read again by every snapshot
        os.change_times(full,before,before)
        lines:=make([dynamic]int)
        model_lines(text,&lines)
        x.dirty[path]=lines[:]
        model_said(m,"    write %s %d",path,m.texts)
    }
}

// A command of place looked at its files: what they hold must stay.
@(private="file")
model_seen :: proc(m:^Model,place:int) {
    x:=&m.places[place]
    for path,lines in x.dirty {
        for n in lines {if n not_in m.kept {m.kept[n]=fmt.aprintf("%s at %d before step %d",path,place,m.steps)}}
    }
    clear(&x.dirty)
}

// A name of one of the last visible commits.
@(private="file")
model_some_commit :: proc(m:^Model,x:^Model_Place) -> (text:string,revision:vcs.Revision) {
    list,_:=visible(&x.p.workspace,8)
    if len(list)==0 {return "@",vcs.repo_working(&x.p.workspace.repo)}
    revision=list[model_below(m,len(list))]
    c,_:=model_commit(m,revision)
    return commit_text(c.id),revision
}

// A branch, that of the team, or a commit.
@(private="file")
model_target :: proc(m:^Model,x:^Model_Place) -> string {
    how:=model_below(m,100)
    if how>=15 && how<50 {
        text,_:=model_some_commit(m,x)
        return text
    }
    name:=model_pick_name(m)
    return how<15?strings.concatenate({name,REMOTE_SUFFIX},context.temp_allocator):name
}

// One random step of a random workspace.
@(private="file")
model_step :: proc(m:^Model) {
    m.steps+=1
    place:=model_below(m,len(m.places))
    for !m.places[place].open {place=model_below(m,len(m.places))}
    x:=&m.places[place]
    k:=&m.machines[x.machine]
    t:=&k.machine
    w:=&x.p.workspace
    r:=&w.repo
    weights:=MODEL_WEIGHTS
    total:=0
    for n in weights {total+=n}
    at:=model_below(m,total)
    kind:Model_Step
    for n,s in weights {
        at-=n
        if at<0 {
            kind=s
            break
        }
    }
    if kind!=.Server {model_said(m,"%d. %v at %d on %q",m.steps,kind,place,x.on)}
    e:vcs.Error
    removed:="" // the branch it removes
    name:=model_pick_name(m)
    t.why=""
    m.dropped={}
    switch kind {
    case .Edit:
        model_edit(m,place)
        return
    case .Server:
        model_said(m,"%d. the server %s",m.steps,m.up?"goes away":"comes back")
        model_server(m,!m.up)
        return
    case .Commit:
        _,e=commit(&x.p,t,model_chance(m,60)?fmt.tprintf("commit %d",m.steps):"",nil,nil)
        model_said(m,"    %v",e)
        if l,pending,any:=backup_pending(&k.s,t,x.root);any {backup(&k.s,t,l,pending)}
    case .Amend:
        _,e=amend(&x.p,t,model_chance(m,30)?fmt.tprintf("amended %d",m.steps):"")
        model_said(m,"    %v %s",e,t.why)
    case .Revert:
        text,_:=model_some_commit(m,x)
        taken:Taken
        taken,e=revert(&x.p,t,text,nil)
        model_said(m,"    %s: %v %s",text,e,e==.None?taken_text(&x.p,taken):t.why)
    case .Drop:
        text,revision:=model_some_commit(m,x)
        c,_:=model_commit(m,revision)
        said:string
        said,e=drop(&x.p,t,text,nil)
        model_said(m,"    %s: %v %s",text,e,e==.None?said:t.why)
        if e==.None {m.dropped=c.id}
    case .Restore:
        text,revision:=model_some_commit(m,x)
        paths:=MODEL_PATHS
        path:=model_below(m,2*len(paths))
        e=files_ensure(&x.p,t,revision)
        if e==.None {e=restore(w,revision,path<len(paths)?paths[path:path+1]:nil,nil)}
        model_said(m,"    %s of %s: %v",path<len(paths)?paths[path]:"all",text,e)
    case .Describe:
        text,_:=model_some_commit(m,x)
        _,e=describe(&x.p,t,text,fmt.tprintf("said better %d",m.steps))
        model_said(m,"    %s: %v",text,e)
    case .Split:
        text,revision:=model_some_commit(m,x)
        if model_chance(m,40) {text,revision="@",vcs.repo_working(r)}
        diffs:=make([dynamic]vcs.Diff,context.temp_allocator)
        diff(w,revision,&diffs)
        if len(diffs)==0 {return}
        path:=strings.clone(diffs[model_below(m,len(diffs))].path,context.temp_allocator)
        refused:string
        _,_,e=split(&x.p,t,text,{path},fmt.tprintf("split %d",m.steps),&refused)
        model_said(m,"    %s by %s: %v %s",text,path,e,refused)
    case .Branch:
        e=branch_new(&x.p,t,name)
        model_said(m,"    %s: %v %s",name,e,t.why)
    case .Remove:
        if model_chance(m,30) {
            l,_:=project_of(&x.p,t)
            _,e=team_branch_remove(&k.s,t,l,name,model_chance(m,50))
            model_said(m,"    the team's %s: %v %s",name,e,t.why)
            break
        }
        _,e=branch_remove(&x.p,t,name)
        model_said(m,"    %s: %v %s",name,e,t.why)
        if e==.None {removed=name}
    case .Switch:
        to:=model_target(m,x)
        plan:Switch_Plan
        done:Switched
        plan,e=switch_plan(&x.p,t,to)
        if e==.None {done,e=switch_to(&x.p,t,plan,nil)}
        model_said(m,"    %s: %v %s",to,e,e==.None?switched_text(&x.p,plan,done):t.why)
    case .Merge:
        from:=model_target(m,x)
        taken:Taken
        taken,e=merge(&x.p,t,from,nil)
        model_said(m,"    %s: %v %s",from,e,e==.None?taken_text(&x.p,taken):t.why)
    case .Pull:
        pulled:Pulled
        pulled,e=pull(&x.p,t,model_chance(m,50)?"":name,nil)
        model_said(m,"    %q: %v, conflicts %d %s",name,e,pulled.conflicts,t.why)
    case .Push:
        _,_,e=push(&x.p,t,{closing=model_chance(m,50)?fmt.tprintf("push %d",m.steps):"",retry=model_chance(m,40)},nil)
        model_said(m,"    %v %s",e,t.why)
    case .Undo,.Redo:
        to:=""
        if kind==.Undo && model_chance(m,25) {
            // Down to an operation some way back.
            snapshot(w)
            back:=r.op
            for _ in 0..<1+model_below(m,8) {
                o,oe:=vcs.op_get(r.s,back,context.temp_allocator)
                if oe!=.None || len(o.parents)==0 {break}
                back=o.parents[0]
            }
            to=hex(back[:])
        }
        done:Undone
        if kind==.Redo {done,e=redo(w,1,nil)} else {done,e=undo(w,t,1,to,nil)}
        model_said(m,"    to %.12s: %v, %q",to,e,done.last)
    case .Add_Workspace:
        slot:=!m.places[1].open?1:2
        if x.machine!=0 || m.places[slot].open {return}
        m.folders+=1
        y:=&m.places[slot]
        root:=fmt.aprintf("%s/w%d",k.folder,m.folders)
        why:string
        e=project_workspace_add(&y.p,root,&k.s,x.root,&why,branch=name,t=t)
        model_said(m,"    %d in %s on %q: %v %s",slot,root,name,e,why)
        if e!=.None {return}
        y.open,y.root,place=true,root,slot
    case .Remove_Workspace:
        if x.machine!=0 {return}
        why:string
        // From the folder of another branch, or from its own.
        from:^Model_Place
        for &y,i in m.places[:3] {if y.open && i!=place && x.on!="" {from=&y}}
        project_close(&x.p)
        if from!=nil {why,e=branch_close(&from.p,t,x.on)} else {_,_,e=project_workspace_remove(x.root,&k.s,&why)}
        model_said(m,"    %v %s %s",e,why,t.why)
        if e==.None {
            model_seen(m,place)
            x^={}
            model_check(m,-1,0,false,"")
            return
        }
        if oe:=project_open(&x.p,x.root,&k.s);oe!=.None {model_fail(m,"the workspace %d does not open: %v",place,oe)}
    }
    y:=&m.places[place]
    // One refused before it looked at the files leaves that to the next.
    if se:=snapshot_said(&y.p.workspace,t);se!=.None {model_fail(m,"a snapshot of %d: %v %s",place,se,t.why)}
    model_seen(m,place)
    model_check(m,place,x.machine,kind==.Undo || kind==.Redo,removed)
}

// What must hold on machine k after a step of place (-1: it is no more).
// undid: branches may lose commits; removed: the branch it took away.
@(private="file")
model_check :: proc(m:^Model,place,k:int,undid:bool,removed:string) {
    x:=&m.machines[k]
    model_log(m,k)
    for n,said in m.kept {
        if n not_in m.machines[0].texts && n not_in m.machines[1].texts {model_fail(m,"the text %d, %s, is in no commit of the log",n,said)}
    }
    held:=make(map[string]int,context.temp_allocator)
    for &y,i in m.places {
        if !y.open || y.machine!=k {continue}
        vcs.repo_refresh(&y.p.workspace.repo)
        on:=branch_current(&y.p.workspace)
        if i!=place && on!=y.on {model_fail(m,"%d is on %q and was on %q",i,on,y.on)}
        if other,twice:=held[on];twice && on!="" {model_fail(m,"%d and %d are both on %s",other,i,on)}
        y.on=strings.clone(on)
        held[y.on]=i
    }
    r:=model_view(m,k)
    tips:=make(map[string]vcs.Revision)
    for &b in r.view.branches {tips[strings.clone(b.name)],_=vcs.branch_stands(r,&b)}
    if !undid {
        merged:=make(map[vcs.Revision]struct{},context.temp_allocator)
        model_reach(m,{tips["main"]},&merged)
        for name,was in x.tips {
            now,stays:=tips[name]
            if !stays && name!=removed && was not_in merged {model_fail(m,"the branch %s is gone",name)}
            if !stays {continue}
            before,after:=make(map[vcs.Revision]struct{},context.temp_allocator),make(map[vcs.Revision]struct{},context.temp_allocator)
            model_reach(m,{was},&before)
            model_reach(m,{now},&after)
            ids:=make(map[vcs.Commit_Id]struct{},context.temp_allocator)
            for a in after {ids[m.commits[a].id]={}}
            for b in before {
                if c:=m.commits[b];c.described && c.id!=m.dropped && c.id not_in ids {model_fail(m,"%s lost the commit %s",name,commit_text(c.id))}
            }
        }
    }
    x.tips=tips
}

// ---- A run

@(private="file")
model_server :: proc(m:^Model,up:bool) {
    if !up {
        hub.server_stop(&m.sv)
        m.sv,m.up={},false
        return
    }
    why:string
    for _ in 0..<200 {
        ok:bool
        why,ok=hub.server_start(&m.sv,{root=strings.concatenate({m.folder,"/server"},context.temp_allocator),host="127.0.0.1",port=m.port==0?-1:m.port,open=true})
        if ok {
            m.up,m.port=true,m.sv.port
            return
        }
        m.sv={}
        time.sleep(10*time.Millisecond)
    }
    model_fail(m,"the server does not start: %s",why)
}

// A new team with its server: Ana's project pushed, and Ben's clone of it.
@(private="file")
model_start :: proc(m:^Model) {
    model_server(m,true)
    for &x,k in m.machines {
        x.folder=fmt.aprintf("%s/%s",m.folder,k==0?"Ana":"Ben")
        x.s,_=store.open(strings.concatenate({x.folder,"/store"},context.temp_allocator))
        remote.machine_open(&x.machine,&x.s)
        remote.machine_profile_set(&x.machine,k==0?"Ana":"Ben",k==0?"laptop":"desk")
    }
    ana,ben:=&m.machines[0],&m.machines[1]
    a,b:=&m.places[0],&m.places[3]
    a.root,a.on=fmt.aprintf("%s/game",ana.folder),"main"
    b.root,b.on,b.machine=fmt.aprintf("%s/game",ben.folder),"main",1
    os.make_directory_all(a.root)
    _=os.write_entire_file(strings.concatenate({a.root,"/project.mirai"},context.temp_allocator),transmute([]u8)string("{\"name\": \"Model\"}\n"))
    e:=project_create(&a.p,a.root,&ana.s)
    team:vcs.Team_Id
    if e==.None {team,e=test_team(&ana.machine,hub.server_name(&m.sv,fmt.tprintf("127.0.0.1:%d",m.port)),"studio",m.sv.operator)}
    if e==.None {m.link,e=project_join(&a.p,&ana.machine,authority.team_owner(team),.Private)}
    if e==.None {_,_,e=push(&a.p,&ana.machine,{closing="first"},nil)}
    text:string
    if e==.None {text,e=remote.machine_invite_make(&ana.machine,team_scope(team),.Writer,label="")}
    if e==.None {_,e=test_join(&ben.machine,ana.machine.server,text)}
    if e==.None {_,e=project_clone_folder(&ben.s,&ben.machine,b.root,m.link.repo)}
    if e==.None {e=project_open(&b.p,b.root,&ben.s)}
    if e!=.None {
        model_fail(m,"the project does not start: %v %s %s",e,ana.machine.why,ben.machine.why)
        return
    }
    a.open,b.open=true,true
    model_check(m,0,0,false,"")
    model_check(m,3,1,false,"")
}

@(private="file")
model_stop :: proc(m:^Model) {
    for &x in m.places {if x.open {project_close(&x.p)}}
    for &x in m.machines {
        remote.machine_close(&x.machine)
        store.close(&x.s)
    }
    if m.up {model_server(m,false)}
}

@(test)
random_steps_hold_to_the_model :: proc(t:^testing.T) {
    context.allocator=runtime.heap_allocator() // the model lives as long as the process
    folder:=strings.clone(base.test_folder(t,"kai-model"))
    if folder=="" {return}
    asked:=[3]int{1,4,70}
    if text,found:=os.lookup_env("MIRAI_KAI_MODEL",context.temp_allocator);found {
        for word,i in strings.fields(text,context.temp_allocator) {if i<3 {asked[i]=strconv.parse_int(word) or_else asked[i]}}
    }
    for seed in asked[0]..<asked[0]+asked[1] {
        m:=new(Model)
        m.random=rand.create(u64(seed))
        m.folder=fmt.aprintf("%s/%d",folder,seed)
        model_start(m)
        for m.why=="" && m.steps<asked[2] {
            model_step(m)
            free_all(context.temp_allocator)
        }
        testing.expectf(t,m.why=="","seed %d, step %d: %s\n%s",seed,m.steps,m.why,strings.join(m.trace[max(0,len(m.trace)-60):],"\n",context.temp_allocator))
        model_stop(m)
        os.remove_all(m.folder)
    }
}
