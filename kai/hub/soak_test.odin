package hub

import "core:fmt"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "mirai:kai"
import "mirai:kai/remote"
import "mirai:std/base"

// One machine of the soak: it makes commits one on another and pushes each
// as its head, and moves main to it when it publishes.
@(private="file")
Soaker :: struct {
    m:Machine,
    team:kai.Team_Id,
    repo:kai.Repo_Id,
    publishes:bool,
    stop:^bool,      // atomic
    pushed:int,      // heads the server took
    failed:string,   // what ended it but the stop, in said
    said:[200]u8,
    thread:^thread.Thread,
}

// The sweeps of the soak, one after another on a thread of their own.
@(private="file")
Sweeper :: struct {
    sv:^Server,
    stop:^bool, // atomic
    sweeps:int, // of a store, to their end; atomic
    incomplete:int, // of those, the ones that could not walk what the refs reach
    thread:^thread.Thread,
}

@(private="file")
sweeper_run :: proc(x:^Sweeper) {
    defer kai.thread_end()
    for !sync.atomic_load(x.stop) {
        swept:=server_sweep(x.sv)
        x.incomplete+=swept.incomplete
        sync.atomic_add(&x.sweeps,swept.stores)
        free_all(context.temp_allocator)
        time.sleep(time.Millisecond)
    }
}

@(private="file")
soaker_run :: proc(x:^Soaker) {
    defer kai.thread_end()
    last:kai.Revision
    for k:=0;!sync.atomic_load(x.stop);k+=1 {
        free_all(context.temp_allocator)
        // What the server took last is its parent, and what the push leaves out.
        known:[]kai.Revision
        if last!={} {known={last}}
        revision:=commit_make(&x.m.s,&x.m.identity,{{"big.bin",rig_noise(96<<10)},{"notes.txt",fmt.tprint(k)}},known)
        if revision=={} {
            x.failed="a commit was not made"
            return
        }
        // Missing too: a sweep took what the push had sent before its head named it.
        if e:=remote.push_head(&x.m.l,&x.m.s,x.repo,revision,known,known);e!=.None {
            x.failed=fmt.bprintf(x.said[:],"a push failed: %v %s",e,x.m.l.why)
            return
        }
        x.pushed+=1
        if x.publishes {
            m,me:=remote.branch_move(&x.m.l,x.repo,"main",last,revision)
            if me!=.None || m.held!=revision {
                x.failed=fmt.bprintf(x.said[:],"main did not move to the head the server took: %v, %d objects lacking",me,m.lacking)
                return
            }
        }
        last=revision
    }
}

// The soak: two machines upload and one of them publishes while the server
// sweeps with reclaim, as fast as it can. It runs until its time passed and
// the sweep ran to its end its count of times, and passes only when every
// push was taken, every sweep walked whole what the refs reach and the oracle
// finds the folder clean. A focal run takes two seconds and three sweeps; a
// long one is asked with KAI_SOAK_SECONDS and KAI_SOAK_SWEEPS
// (`mirai test kai/hub a_server_swept_while_it_is_written_keeps_what_its_refs_reach`).
@(test)
a_server_swept_while_it_is_written_keeps_what_its_refs_reach :: proc(t:^testing.T) {
    seconds,sweeps_min:=env_count("KAI_SOAK_SECONDS",2),env_count("KAI_SOAK_SWEEPS",3)
    folder:=base.test_folder(t,"kai-soak")
    sv:Server
    if !rig_start(t,&sv,folder,{sweep_reclaim=true}) {return}
    stop:=false
    soakers:[2]Soaker
    opened:=machine_open(t,&soakers[0].m,rig_name(&sv),folder,"a") && machine_open(t,&soakers[1].m,rig_name(&sv),folder,"b")
    team:kai.Team_Id
    repo:kai.Repo_Id
    if opened {
        team,repo,opened=rig_team(t,&soakers[0].m)
        secret,_:=remote.invite_make(&soakers[0].m.l,test_scope(team),.Writer,3600,1,"bo")
        _,re:=remote.invite_redeem(&soakers[1].m.l,secret,test_handle(&soakers[1].m.l),"bo","laptop")
        opened&&=testing.expect_value(t,re,kai.Error.None)
    }
    if opened {
        for &x,i in soakers {
            x.team,x.repo,x.publishes,x.stop=team,repo,i==0,&stop
            x.thread=thread.create_and_start_with_poly_data(&x,soaker_run)
        }
        sweeper:=Sweeper{sv=&sv,stop=&stop}
        sweeper.thread=thread.create_and_start_with_poly_data(&sweeper,sweeper_run)
        // A server that sweeps no more ends the soak too, past twice its time and a minute.
        began:=time.tick_now()
        length,limit:=time.Duration(seconds)*time.Second,time.Duration(2*seconds+60)*time.Second
        for elapsed:=time.Duration(0);elapsed<limit && (elapsed<length || sync.atomic_load(&sweeper.sweeps)<sweeps_min);elapsed=time.tick_since(began) {
            time.sleep(50*time.Millisecond)
        }
        seconds=int(time.tick_since(began)/time.Second)
        sync.atomic_store(&stop,true)
        thread.join(sweeper.thread)
        thread.destroy(sweeper.thread)
        sweeps:=sweeper.sweeps
        testing.expect_value(t,sweeper.incomplete,0)
        for &x in soakers {
            thread.join(x.thread)
            thread.destroy(x.thread)
            testing.expectf(t,x.failed=="","a machine of the soak ended: %s",x.failed)
            testing.expect(t,x.pushed>0,"a machine of the soak pushed nothing")
        }
        testing.expectf(t,sweeps>=sweeps_min,"the sweep ran to its end %d times in %d s, of the %d asked",sweeps,seconds,sweeps_min)
        fmt.printfln("soak: %d s, %d sweeps to their end, %d and %d heads",seconds,sweeps,soakers[0].pushed,soakers[1].pushed)
    }
    for &x in soakers {machine_close(&x.m)}
    server_stop(&sv)
    if opened {verify_clean(t,folder)}
}
