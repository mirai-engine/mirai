package mirai_net

import "base:runtime"
import "core:math/rand"
import "core:testing"
import "mirai:std/base"
import "mirai:std/jobs"
import "mirai:transport"

// The payloads a host writes, in order: the connection each goes to and a digest of its bytes.
@(private="file")
Send_Log :: struct {
    to:[8192]u32,
    digest:[8192]u64,
    count:int,
    overflow:bool,
}
@(private="file")
send_log_take :: proc(log:^Send_Log,h:^Host) {
    for &p in h.back.peers {
        if p.state!=.Connected || p.written!=h.back.now {continue}
        for payload in p.staged[:p.staged_count] {
            if log.count==len(log.to) {log.overflow=true;return}
            digest:=u64(payload.size)
            for i in 0..<payload.size {digest=(digest~u64(payload.bytes[i]))*0x100000001b3}
            log.to[log.count],log.digest[log.count]=p.index,digest
            log.count+=1
        }
    }
}

// Requests an allocator serves, of any size.
@(private="file")
Alloc_Count :: struct {owner:runtime.Allocator,count:int}
@(private="file")
alloc_count_proc :: proc(data:rawptr,mode:runtime.Allocator_Mode,size,alignment:int,old_memory:rawptr,old_size:int,loc:=#caller_location) -> ([]byte,runtime.Allocator_Error) {
    c:=(^Alloc_Count)(data)
    if mode==.Alloc || mode==.Alloc_Non_Zeroed || mode==.Resize || mode==.Resize_Non_Zeroed {c.count+=1}
    return c.owner.procedure(c.owner.data,mode,size,alignment,old_memory,old_size,loc)
}

// What one run of a crowd towards many clients leaves to compare: the payloads of the server, a digest of
// what each client was told, and the counters of the server.
@(private="file")
Send_Run :: struct {
    log:Send_Log,
    told:[16]u64,
    stats:[16]Connection_Stats,
    types:[2]Type_Stats,
    parallel_updates:u64,
    allocations:int,  // by the server and the thread of the run, once the crowd moves
    converged,counted:bool,
}

@(private="file")
SEND_CLIENTS :: 12

// A crowd of 180 actors that changes every tick, sent by a server to SEND_CLIENTS clients over a lossy network,
// with its connections written at once on a job system of 3 threads (threaded) or on the thread alone.
@(private="file")
send_run :: proc(t:^testing.T,run:^Send_Run,threaded:bool) {
    js:jobs.Job_System
    on:jobs.Worker_Ref
    if threaded {
        if !testing.expect(t,jobs.system_init(&js,{threads=3})) {return}
        on={&js,jobs.OWNER,nil}
    }
    defer if threaded {jobs.system_destroy(&js)}
    rand.reset(17) // the phases of the congestion control
    counter:=Alloc_Count{owner=context.allocator}
    counting:=runtime.Allocator{alloc_count_proc,&counter}
    s:=new(Scene);defer free(s)
    {
        context.allocator=counting
        scene_init(s,SEND_CLIENTS,{max_objects=256,max_updates=64,budget_bytes=2400},seed=31,on=on)
    }
    defer scene_destroy(s)
    if !testing.expect(t,s.server!=nil && s.count==SEND_CLIENTS) {return}
    for i in 0..<SEND_CLIENTS {
        if !testing.expectf(t,s.on_server[i]!=0,"client %v connects",i) {return}
    }
    // The transport leaves out numbers at random, which would tell the runs apart.
    for h in s.w.hosts {
        if h==nil {continue}
        for slot in h.back.endpoint.slots {if slot.peer!=nil {slot.peer.skip=max(u64)}}
    }
    lossy:=transport.Link_Conditions{latency=0.03,jitter=0.01,loss=0.1,reorder=0.1,reorder_delay=0.02}
    for endpoint in 0..=SEND_CLIENTS {test_line(&s.w.sim,endpoint,lossy)}
    c:=new(Crowd);defer free(c)
    state:=u64(17)
    for i in 0..<180 {testing.expect_value(t,crowd_spawn(s,c,i,&state,i%3!=0),Error.None)}
    Told :: struct {run:^Send_Run}
    told:=Told{run}
    visit :: proc(client:int,command:^Command,user:rawptr) {
        digest:=&(^Told)(user).run.told[client]
        digest^=base.hash_combine(digest^,u64(command.kind)|u64(command.tick)<<8|u64(command.mask)<<40)
        digest^=base.hash_combine(digest^,u64(command.object))
        for word in command.words {digest^=base.hash_combine(digest^,u64(word))}
    }
    tick:=u32(0)
    for step in 0..<240 {
        if step<200 {
            for _ in 0..<40 {crowd_mutate(s,c,int(base.splitmix_next(&state)%180),&state)}
        }
        if step==60 {counter.count=0}
        context.allocator=counting
        scene_tick(s,&tick,visit,&told)
        context.allocator=counter.owner
        if step==59 {s.server.desc.allocator=counting;s.server.allocator=counting}
        send_log_take(&run.log,s.server)
        run.parallel_updates=s.server.back.send_updates
    }
    run.allocations=counter.count
    run.converged=crowd_matches(t,s,c)
    run.counted=test_baselines_counted(s.server)
    for i in 0..<SEND_CLIENTS {run.stats[i],_=connection_stats(s.server,s.on_server[i])}
    run.types={s.server.back.repl.type_stats[s.tp.actor],s.server.back.repl.type_stats[s.tp.prop]}
}

// The two runs wrote the same payloads in the same order and their clients were told the same.
@(private="file")
send_runs_match :: proc(t:^testing.T,a,b:^Send_Run) {
    testing.expect(t,!a.log.overflow && !b.log.overflow)
    if testing.expect_value(t,b.log.count,a.log.count) {
        for i in 0..<a.log.count {
            if a.log.to[i]!=b.log.to[i] || a.log.digest[i]!=b.log.digest[i] {
                testing.expectf(t,false,"payload %v differs: to %v, then to %v",i,a.log.to[i],b.log.to[i])
                break
            }
        }
    }
    for i in 0..<SEND_CLIENTS {
        testing.expectf(t,a.told[i]==b.told[i],"client %v is told the same",i)
        testing.expectf(t,a.stats[i].packets_sent==b.stats[i].packets_sent && a.stats[i].bytes_sent==b.stats[i].bytes_sent &&
            a.stats[i].objects_sent==b.stats[i].objects_sent,"connection %v counts the same",i)
    }
    testing.expect(t,a.types==b.types)
}

// Connections written at once on the workers of a job system send the payloads one thread writes, and their clients converge as with one thread, the shared baselines counted.
@(test)
connections_written_at_once_send_what_one_thread_sends :: proc(t:^testing.T) {
    alone:=new(Send_Run);defer free(alone)
    apart:=new(Send_Run);defer free(apart)
    send_run(t,alone,false)
    send_run(t,apart,true)
    testing.expect_value(t,alone.parallel_updates,0)
    testing.expect(t,apart.parallel_updates>100)
    testing.expect(t,alone.converged && apart.converged && alone.counted && apart.counted)
    testing.expect(t,alone.log.count>1000)
    send_runs_match(t,alone,apart)
    testing.expect_value(t,apart.allocations,0)
}

// A server takes only a worker of its job system, and a client none.
@(test)
a_host_takes_the_worker_that_calls_it :: proc(t:^testing.T) {
    js:jobs.Job_System
    if !testing.expect(t,jobs.system_init(&js,{threads=1})) {return}
    defer jobs.system_destroy(&js)
    tp:Test_Protocol;test_protocol_init(&tp);defer test_protocol_destroy(&tp)
    w:Test_World;test_world_init(&w,2);defer test_world_destroy(&w)
    network:=transport.sim_transport(&w.sim,0)
    for worker in ([?]int{-1,2}) {
        h:Host
        testing.expect_value(t,host_init(&h,{mode=.Server,protocol=&tp.protocol,network=network,jobs={&js,worker,nil}}),Error.Invalid)
    }
    server:Host
    if testing.expect_value(t,host_init(&server,{mode=.Server,protocol=&tp.protocol,network=network,jobs={&js,jobs.OWNER,nil}}),Error.None) {
        testing.expect_value(t,len(server.back.sends),2)
        testing.expect_value(t,len(server.back.sends[1].keys),server.desc.replication.max_updates)
        testing.expect(t,!worker_start(&server,nil))
        host_destroy(&server)
    }
    client:Host
    if testing.expect_value(t,host_init(&client,{mode=.Client,protocol=&tp.protocol,network=network,jobs={&js,jobs.OWNER,nil}}),Error.None) {
        testing.expect_value(t,len(client.back.sends),1)
        host_destroy(&client)
    }
}
