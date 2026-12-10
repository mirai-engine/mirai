package hub

import "base:runtime"
import "core:fmt"
import "core:math/rand"
import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"
import "mirai:kai"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:std/subprocess"
import "mirai:store"

// The kill harness: a server in a process of its own is killed at a moment
// nobody chose while a machine pushes and publishes and the server sweeps,
// then the oracle reads what it left and the next server starts on it.

// The test program is also the server of the harness: started with
// SERVER_CHILD, a root and whether its sweeps reclaim, it serves on a port the
// system chooses, says its name in one line and sweeps without rest until it
// is killed, before the tests run.
@(private) SERVER_CHILD :: "mirai-kai-server-child"

@(init,private)
server_child :: proc "contextless" () {
    if len(os.args)<4 || os.args[1]!=SERVER_CHILD {return}
    context=runtime.default_context()
    sv:=new(Server)
    if _,ok:=server_start(sv,{root=os.args[2],host="127.0.0.1",port=-1,open=true,sweep_reclaim=os.args[3]=="reclaim"});!ok {os.exit(2)}
    fmt.println(rig_name(sv))
    for {
        server_sweep(sv)
        free_all(context.temp_allocator)
        time.sleep(time.Millisecond)
    }
}

// Starts the server of the harness on root and waits for its name.
@(private="file")
child_start :: proc(t:^testing.T,root:string,reclaim:bool) -> (child:subprocess.Process,name:string,ok:bool) {
    program,_:=os.get_executable_path(context.temp_allocator)
    e:os.Error
    child,e=subprocess.start({command={program,SERVER_CHILD,root,reclaim?"reclaim":"keep"}},{},.Merged)
    if !testing.expectf(t,e==nil,"the server's process starts: %v",e) {return}
    said:=strings.builder_make(context.temp_allocator)
    started:=time.tick_now()
    for time.tick_since(started)<30*time.Second {
        buffer:[256]u8
        n,open:=subprocess.read(&child,.Stdout,buffer[:])
        strings.write_bytes(&said,buffer[:n])
        if end:=strings.index_byte(strings.to_string(said),'\n');end>=0 {
            return child,strings.trim_space(strings.to_string(said)[:end]),true
        }
        if !open {break}
        time.sleep(2*time.Millisecond)
    }
    testing.expectf(t,false,"the server's process says its name: %q",strings.to_string(said))
    subprocess.release(&child)
    return {},"",false
}

// What the machine of the harness does while a server lives: a change on the
// last one, pushed as its head and published to main, again and again until
// the connection ends.
@(private="file")
Work :: struct {
    m:^Machine,
    org:kai.Org_Id,
    repo:kai.Repo_Id,
    last:kai.Revision,   // the newest change the machine made
    main:kai.Revision,   // where the server said main is
    flying:kai.Revision, // where a move it did not answer would put main
    published:int,
    n:int,
}

@(private="file")
work_run :: proc(w:^Work) {
    defer kai.thread_end()
    for {
        free_all(context.temp_allocator)
        w.n+=1
        parents:[]kai.Revision
        if w.last!={} {parents={w.last}}
        revision:=change_make(&w.m.s,&w.m.identity,{{"big.bin",rig_noise(200<<10)},{"notes.txt",fmt.tprint(w.n)}},parents)
        if revision=={} {return}
        w.last=revision
        known:[]kai.Revision
        if w.main!={} {known={w.main}}
        e:=remote.push_head(&w.m.l,&w.m.s,w.org,w.repo,revision,known)
        if e==.Unreachable {return}
        // A sweep that reclaims took what the push sent: the next change sends it again.
        if e!=.None {continue}
        w.flying=revision
        m,me:=remote.bookmark_move(&w.m.l,w.org,w.repo,"main",w.main,revision)
        if me==.Unreachable {return}
        if me==.None && m.held==revision {
            w.main=revision
            w.published+=1
        }
    }
}

// A server killed at any moment leaves a folder the oracle finds clean, and
// the next server stands by what the last one answered: main is where it
// said, or where the move it was killed in put it. A focal run kills 5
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
    for death in 0..<deaths {
        child,name,ok:=child_start(t,root,reclaim)
        if !ok {break}
        defer subprocess.release(&child)
        if death==0 {
            if !machine_open(t,&m,name,folder,"a") {break}
            work.org,work.repo,ok=rig_org(t,&m)
            if !ok {break}
        } else {
            if !testing.expect_value(t,remote.session_open(&m.l,name,m.identity),kai.Error.None) {break}
            refs,_,e:=remote.refs_read(&m.l,work.org,work.repo)
            main:kai.Revision
            if len(refs.bookmarks)==1 {main=refs.bookmarks[0].target}
            if !testing.expectf(t,e==.None && (main==work.main || main==work.flying),"death %d (seed %d): main is where the server said, or where its last move put it: %v",death,seed,e) {break}
            work.main=main
        }
        worker:=thread.create_and_start_with_poly_data(&work,work_run)
        time.sleep(time.Duration(rand.int_max(150,generator))*time.Millisecond)
        killed:=subprocess.process_kill(child.pid)
        thread.join(worker)
        thread.destroy(worker)
        remote.session_close(&m.l)
        if !testing.expectf(t,killed,"death %d: the server's process is killed",death) {break}
        problems,text:=verify_text(folder)
        if !testing.expectf(t,problems==0,"death %d (seed %d): the folder the server left verifies clean: %d problems\n%s",death,seed,problems,text) {break}
    }
    fmt.printfln("kill harness: %d deaths asked, seed %d, %d changes made, %d published",deaths,seed,work.n,work.published)
    testing.expect(t,work.published>0,"main was published between the deaths")
    remote.session_close(&m.l)
    if m.s.state!=nil {store.close(&m.s)}
}
