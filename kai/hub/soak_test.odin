package hub

import "core:fmt"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "mirai:kai"
import "mirai:kai/remote"
import "mirai:std/base"

// One machine of the soak: it makes changes one on another and pushes each
// as its head, and moves main to it when it publishes.
@(private="file")
Soaker :: struct {
    m:Machine,
    org:kai.Org_Id,
    repo:kai.Repo_Id,
    publishes:bool,
    stop:^bool,      // atomic
    pushed:int,      // heads the server took
    again:int,       // pushes the server refused for what a sweep took, made again
    failed:string,   // what ended it but the stop, in said
    said:[200]u8,
    thread:^thread.Thread,
}

// The sweeps of the soak, one after another on a thread of their own.
@(private="file")
Sweeper :: struct {
    sv:^Server,
    stop:^bool, // atomic
    sweeps:int, // of a store, to their end
    thread:^thread.Thread,
}

@(private="file")
sweeper_run :: proc(x:^Sweeper) {
    defer kai.thread_end()
    for !sync.atomic_load(x.stop) {
        x.sweeps+=server_sweep(x.sv).stores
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
        revision:=change_make(&x.m.s,&x.m.identity,{{"big.bin",rig_noise(96<<10)},{"notes.txt",fmt.tprint(k)}},known)
        if revision=={} {
            x.failed="a change was not made"
            return
        }
        e:=remote.push_head(&x.m.l,&x.m.s,x.org,x.repo,revision,known)
        // A sweep with reclaim took what the push had sent before its head named it.
        if e==.Missing {
            x.again+=1
            continue
        }
        if e!=.None {
            x.failed=fmt.bprintf(x.said[:],"a push failed: %v %s",e,x.m.l.why)
            return
        }
        x.pushed+=1
        if x.publishes {
            m,me:=remote.bookmark_move(&x.m.l,x.org,x.repo,"main",last,revision)
            if me!=.None || m.held!=revision {
                x.failed=fmt.bprintf(x.said[:],"main did not move to the head the server took: %v, %d objects lacking",me,m.lacking)
                return
            }
        }
        last=revision
    }
}

// The soak: two machines upload and one of them publishes while the server
// sweeps with reclaim, as fast as it can. It passes only when it ran its time
// with every push taken, the sweep ran to its end at least its count of times
// and the oracle finds the folder clean. A focal run takes two seconds and
// three sweeps; a long one is asked with KAI_SOAK_SECONDS and KAI_SOAK_SWEEPS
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
    org:kai.Org_Id
    repo:kai.Repo_Id
    if opened {
        org,repo,opened=rig_org(t,&soakers[0].m)
        secret,_:=remote.invite_make(&soakers[0].m.l,org,.Writer,"bo",3600)
        _,re:=remote.invite_redeem(&soakers[1].m.l,org,secret,"bo","laptop")
        opened&&=testing.expect_value(t,re,kai.Error.None)
    }
    if opened {
        for &x,i in soakers {
            x.org,x.repo,x.publishes,x.stop=org,repo,i==0,&stop
            x.thread=thread.create_and_start_with_poly_data(&x,soaker_run)
        }
        sweeper:=Sweeper{sv=&sv,stop=&stop}
        sweeper.thread=thread.create_and_start_with_poly_data(&sweeper,sweeper_run)
        time.sleep(time.Duration(seconds)*time.Second)
        sync.atomic_store(&stop,true)
        thread.join(sweeper.thread)
        thread.destroy(sweeper.thread)
        sweeps:=sweeper.sweeps
        for &x in soakers {
            thread.join(x.thread)
            thread.destroy(x.thread)
            testing.expectf(t,x.failed=="","a machine of the soak ended: %s",x.failed)
            testing.expectf(t,x.pushed>0,"a machine of the soak pushed nothing (%d pushes made again)",x.again)
        }
        testing.expectf(t,sweeps>=sweeps_min,"the sweep ran to its end %d times in %d s, of the %d asked",sweeps,seconds,sweeps_min)
        fmt.printfln("soak: %d s, %d sweeps to their end, %d and %d heads, %d and %d pushes made again",seconds,sweeps,soakers[0].pushed,soakers[1].pushed,soakers[0].again,soakers[1].again)
    }
    for &x in soakers {machine_close(&x.m)}
    server_stop(&sv)
    if opened {verify_clean(t,folder)}
}
