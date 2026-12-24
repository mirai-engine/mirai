package hub

import "base:runtime"
import "core:fmt"
import "core:math/rand"
import "core:os"
import "core:reflect"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "mirai:kai"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:std/subprocess"
import "mirai:store"

// The kill harness: a server in a process of its own is killed while a
// machine pushes and publishes and the server sweeps, at a moment nobody
// chose or at a point of the server it waits at, then the oracle reads what
// it left and the next server says where main is.

// The test program is also the server of the harness: started with
// SERVER_CHILD, a root, whether its sweeps reclaim and the point it waits at
// if any, it serves on a port the system chooses, says its name in one line,
// then CHILD_WAITS once a thread of it waits at its point, and sweeps without
// rest until it is killed, before the tests run.
@(private) SERVER_CHILD :: "mirai-kai-server-child"
@(private="file") CHILD_WAITS :: "waits"

@(init,private)
server_child :: proc "contextless" () {
    if len(os.args)<4 || os.args[1]!=SERVER_CHILD {return}
    context=runtime.default_context()
    pauses:=new(Pauses)
    point:Pause_Point
    directed:=len(os.args)>4
    if directed {
        found:bool
        if point,found=reflect.enum_from_name(Pause_Point,os.args[4]);!found {os.exit(2)}
        pauses.armed={point}
    }
    sv:=new(Server)
    if _,ok:=server_start(sv,{root=os.args[2],host="127.0.0.1",port=-1,open=true,sweep_reclaim=os.args[3]=="reclaim",pauses=pauses});!ok {os.exit(2)}
    fmt.println(rig_name(sv))
    if directed {
        thread.create_and_start_with_poly_data2(pauses,point,proc(p:^Pauses,point:Pause_Point) {
            for !pause_reached(p,point) {}
            fmt.println(CHILD_WAITS)
        })
    }
    for {
        server_sweep(sv)
        free_all(context.temp_allocator)
        time.sleep(time.Millisecond)
    }
}

// The server of the harness and what it said that no line was made of yet.
@(private="file")
Child :: struct {
    process:subprocess.Process,
    said:[512]u8,
    held:int,    // bytes of said
    name:string, // the name clients reach it by, in the temp allocator
}

// The next line the child says, in the temp allocator; false when none came
// within wait or its output ended.
@(private="file")
child_line :: proc(c:^Child,wait:time.Duration) -> (line:string,ok:bool) {
    started:=time.tick_now()
    for {
        if end:=strings.index_byte(string(c.said[:c.held]),'\n');end>=0 {
            line=strings.clone(strings.trim_space(string(c.said[:end])),context.temp_allocator)
            c.held=copy(c.said[:],c.said[end+1:c.held])
            return line,true
        }
        n,open:=subprocess.read(&c.process,.Stdout,c.said[c.held:])
        c.held+=n
        if n>0 {continue}
        if !open || c.held==len(c.said) || time.tick_since(started)>wait {return "",false}
        time.sleep(2*time.Millisecond)
    }
}

// Starts the server of the harness on root and waits for its name.
@(private="file")
child_start :: proc(t:^testing.T,c:^Child,root:string,reclaim:bool,point:="",loc:=#caller_location) -> bool {
    program,_:=os.get_executable_path(context.temp_allocator)
    command:=make([dynamic]string,context.temp_allocator)
    append(&command,program,SERVER_CHILD,root,reclaim?"reclaim":"keep")
    if point!="" {append(&command,point)}
    c^={}
    e:os.Error
    c.process,e=subprocess.start({command=command[:]},{},.Merged)
    if !testing.expectf(t,e==nil,"the server's process starts: %v",e,loc=loc) {return false}
    said:bool
    if c.name,said=child_line(c,30*time.Second);!testing.expectf(t,said,"the server's process says its name: %q",string(c.said[:c.held]),loc=loc) {
        subprocess.release(&c.process)
        return false
    }
    return true
}

// A killed server says nothing: its machine waits a second for it, not kai.LINK_SILENCE.
@(private="file")
silence_short :: proc(l:^remote.Session) {
    if l.c==nil {return}
    sync.mutex_guard(&l.c.link.lock)
    l.c.link.endpoint.desc.timeout=1
}

// Kills the server at once through what started it, and gives back what this
// process holds of it: once it returns nothing of the server runs, and its
// folder is nobody's.
@(private="file")
child_kill :: proc(t:^testing.T,c:^Child,loc:=#caller_location) -> bool {
    e:=subprocess.terminate(&c.process,force=true)
    state,we:=subprocess.wait(&c.process,30*time.Second)
    subprocess.release(&c.process)
    return testing.expectf(t,e==nil && we==nil && state.exited,"the server's process is killed: %v, %v",e,we,loc=loc)
}

// Where the server the machine has a session with says main is.
@(private="file")
main_read :: proc(m:^Machine,team:kai.Team_Id,repo:kai.Repo_Id) -> (main:kai.Revision,error:kai.Error) {
    refs,_:=remote.refs_read(&m.l,team,repo) or_return
    if len(refs.branches)==1 {main=refs.branches[0].target}
    return main,.None
}

// What the machine of the harness does while a server lives: a commit on the
// last one, pushed as its head and published to main, again and again until
// the connection ends. A server that lives takes each: an answer that is not
// one is a failure, which ends the work.
@(private="file")
Work :: struct {
    m:^Machine,
    team:kai.Team_Id,
    repo:kai.Repo_Id,
    last:kai.Revision,   // the newest commit the machine made
    main:kai.Revision,   // where the server said main is
    flying:kai.Revision, // where a move it did not answer would put main
    sent:int,            // atomic: pushes begun
    published:int,       // atomic: moves of main the server answered
    ended:bool,          // atomic: the work of this server's life is over
    n:int,
    failure:string,      // into text
    text:[128]u8,
}

@(private="file")
work_run :: proc(w:^Work) {
    defer kai.thread_end()
    defer sync.atomic_store(&w.ended,true)
    for {
        free_all(context.temp_allocator)
        w.n+=1
        parents:[]kai.Revision
        if w.last!={} {parents={w.last}}
        revision:=commit_make(&w.m.s,&w.m.identity,{{"big.bin",rig_noise(200<<10)},{"notes.txt",fmt.tprint(w.n)}},parents)
        if revision=={} {
            w.failure="the machine's own store refuses a commit"
            return
        }
        w.last=revision
        known:[]kai.Revision
        if w.main!={} {known={w.main}}
        sync.atomic_add(&w.sent,1)
        e:=remote.push_head(&w.m.l,&w.m.s,w.team,w.repo,revision,known)
        if e==.Unreachable {return}
        if e!=.None {
            w.failure=fmt.bprintf(w.text[:],"commit %d: its push is refused: %v",w.n,e)
            return
        }
        w.flying=revision
        m,me:=remote.branch_move(&w.m.l,w.team,w.repo,"main",w.main,revision)
        if me==.Unreachable {return}
        if me!=.None || m.held!=revision {
            w.failure=fmt.bprintf(w.text[:],"commit %d: main does not move to a head the server took: %v, %d objects lacking",w.n,me,m.lacking)
            return
        }
        w.main=revision
        sync.atomic_add(&w.published,1)
    }
}

// A server killed at any moment leaves a folder the oracle finds clean, and
// the next server stands by what the last one answered: main is where it
// said, or where the one move it was killed in put it, after the last death
// too. Every other death comes once the server took a publish of that life,
// the rest from the first push on, and each at a moment drawn after it; while
// it lived the server took every push and every move. A focal run kills 5
// servers; the whole harness is 200 deaths:
// `KAI_KILL_DEATHS=200 mirai test kai/hub a_server_killed_at_any_moment_keeps_what_its_refs_reach --no-gpu`.
// KAI_KILL_RECLAIM=1 makes its sweeps reclaim, KAI_KILL_SEED repeats a run.
@(test)
a_server_killed_at_any_moment_keeps_what_its_refs_reach :: proc(t:^testing.T) {
    deaths:=env_count("KAI_KILL_DEATHS",5)
    reclaim:=env_count("KAI_KILL_RECLAIM",0)>0
    seed:=u64(env_count("KAI_KILL_SEED",int(time.now()._nsec&0x7fffffff)))
    state:=rand.create(seed)
    generator:=rand.default_random_generator(&state)
    folder:=base.test_folder(t,"kai-kill")
    root:=rig_root(folder)
    m:Machine
    work:=Work{m=&m}
    child:Child
    // One life more than the deaths: the last server only says where main is.
    for death in 0..=deaths {
        if !child_start(t,&child,root,reclaim) {break}
        ok:bool
        if death==0 {
            ok=machine_open(t,&m,child.name,folder,"a")
            silence_short(&m.l)
            if ok {work.team,work.repo,ok=rig_team(t,&m)}
        } else if ok=testing.expect_value(t,remote.session_open(&m.l,child.name,m.identity),kai.Error.None);ok {
            silence_short(&m.l)
            main,e:=main_read(&m,work.team,work.repo)
            ok=testing.expectf(t,e==.None && (main==work.main || main==work.flying),"death %d (seed %d): main is where the server said, or where its last move put it: %v",death,seed,e)
            // A move that did not land is over: main is this one's to say.
            work.main,work.flying=main,main
        }
        if !ok || death==deaths {
            remote.session_close(&m.l)
            child_kill(t,&child)
            break
        }
        published:=death%2==0
        counter:=published?&work.published:&work.sent
        from:=sync.atomic_load(counter)
        sync.atomic_store(&work.ended,false)
        worker:=thread.create_and_start_with_poly_data(&work,work_run)
        started:=time.tick_now()
        for sync.atomic_load(counter)==from && !sync.atomic_load(&work.ended) && time.tick_since(started)<30*time.Second {time.sleep(time.Millisecond)}
        reached:=sync.atomic_load(counter)>from
        time.sleep(time.Duration(rand.int_max(150,generator))*time.Millisecond)
        killed:=child_kill(t,&child)
        thread.join(worker)
        thread.destroy(worker)
        remote.session_close(&m.l)
        if !killed {break}
        if !testing.expectf(t,work.failure=="","death %d (seed %d): a server that lives takes what the machine sends: %s",death,seed,work.failure) {break}
        if !testing.expectf(t,reached,"death %d (seed %d): the server %s before it is killed",death,seed,published?"takes a publish":"is sent a push") {break}
        problems,text:=verify_text(folder)
        if !testing.expectf(t,problems==0,"death %d (seed %d): the folder the server left verifies clean: %d problems\n%s",death,seed,problems,text) {break}
    }
    fmt.printfln("kill harness: %d deaths asked, seed %d, %d commits made, %d published",deaths,seed,work.n,sync.atomic_load(&work.published))
    if m.s.state!=nil {store.close(&m.s)}
}

// One publish of the machine while a server waits at a point: next is pushed
// and main moved from old to it.
@(private="file")
Shot :: struct {
    m:^Machine,
    team:kai.Team_Id,
    repo:kai.Repo_Id,
    old,next:kai.Revision,
    answered:bool, // the server said main is at next
    ended:bool,    // atomic
}

@(private="file")
shot_run :: proc(x:^Shot) {
    defer kai.thread_end()
    defer sync.atomic_store(&x.ended,true)
    if remote.push(&x.m.l,&x.m.s,x.team,x.repo,x.next,{x.old})!=.None {return}
    m,e:=remote.branch_move(&x.m.l,x.team,x.repo,"main",x.old,x.next)
    x.answered=e==.None && m.held==x.next
}

// A server killed while it waits at each of its points, in the middle of a
// publish, leaves a folder the oracle finds clean, and the next server says
// main is where it was or where the publish put it, never a third place, and
// where the move put it when the dead server had answered it: with what a
// Put_End wrote not committed, with a branch checked and not written, and
// with a sweep that read the refs and has not swept while the publish lands.
@(test)
a_server_killed_at_a_point_leaves_main_old_or_new :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-kill-point")
    root:=rig_root(folder)
    child:Child
    if !child_start(t,&child,root,false) {return}
    m:Machine
    if !machine_open(t,&m,child.name,folder,"a") {
        child_kill(t,&child)
        return
    }
    defer store.close(&m.s)
    team,repo,_:=rig_team(t,&m)
    main:=rig_commit(t,&m.s,&m.identity,{{"big.bin",rig_noise(200<<10)}})
    testing.expect_value(t,remote.push_head(&m.l,&m.s,team,repo,main,nil),kai.Error.None)
    moved,me:=remote.branch_move(&m.l,team,repo,"main",{},main)
    published:=testing.expect(t,me==.None && moved.held==main,"main is published")
    remote.session_close(&m.l)
    if !child_kill(t,&child) || !published {return}
    crossed:bit_set[Pause_Point]={.Sweep_Roots,.Put_End,.Ref_Write} // by a publish
    for point in crossed {
        next:=rig_commit(t,&m.s,&m.identity,{{"big.bin",rig_noise(200<<10)},{"notes.txt",fmt.tprint(point)}},{main})
        if !child_start(t,&child,root,false,fmt.tprint(point)) {return}
        if !testing.expect_value(t,remote.session_open(&m.l,child.name,m.identity),kai.Error.None) {
            child_kill(t,&child)
            return
        }
        silence_short(&m.l)
        shot:=Shot{m=&m,team=team,repo=repo,old=main,next=next}
        worker:=thread.create_and_start_with_poly_data(&shot,shot_run)
        line,said:=child_line(&child,30*time.Second)
        // A sweep that waits holds no request: the publish lands beside it.
        if point==.Sweep_Roots {
            started:=time.tick_now()
            for !sync.atomic_load(&shot.ended) && time.tick_since(started)<5*time.Second {time.sleep(time.Millisecond)}
        }
        killed:=child_kill(t,&child)
        thread.join(worker)
        thread.destroy(worker)
        remote.session_close(&m.l)
        if !testing.expectf(t,said && line==CHILD_WAITS,"%v: the server waits at its point: %q",point,line) || !killed {return}
        if !verify_clean(t,folder) {return}
        if !child_start(t,&child,root,false) {return}
        held:kai.Revision
        e:=remote.session_open(&m.l,child.name,m.identity)
        if e==.None {held,e=main_read(&m,team,repo)}
        remote.session_close(&m.l)
        child_kill(t,&child)
        if !testing.expectf(t,e==.None && (held==next || (held==main && !shot.answered)),"%v: main is where it was or where the publish put it, and there once the server said so: %v, answered %v",point,e,shot.answered) {return}
        main=held
    }
}
