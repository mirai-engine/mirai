package hub

import "core:slice"
import "core:sync"
import "core:thread"
import "mirai:kai"
import "mirai:store"

// The chunks a connection asks are read and sent by threads of their own, so a
// slow read holds up neither the answers of the others nor the next request.
// Each answer carries the id of its Get and comes when it is ready: whoever
// asks matches them by id (remote.Gets). The connection's thread says whether
// the asker may read and whom it is there, so what it knows of a role stays its own.

READERS :: 4    // threads one connection reads with, started as its Gets wait
READS_MAX :: 32 // Gets one connection has unanswered: past them it is read no further

@(private)
Read_Job :: struct {
    id:u32,
    team:kai.Team_Id,
    repo:kai.Repo_Id,
    private_store:bool,
    to:Shown_To,            // whom they are given to
    addresses:[]store.Hash, // the queue's
}

@(private)
Readers :: struct {
    sv:^Server,
    c:^kai.Conn,
    lock:sync.Mutex,  // of what follows
    ready:sync.Cond,  // a Get waits, or the connection ended
    room:sync.Cond,   // one was answered
    queue:[READS_MAX]Read_Job,
    first,count:int,  // those that wait
    working:int,      // those a thread serves
    ended:bool,
    threads:[READERS]^thread.Thread,
    started:int,
}

// Queues a Get the caller may make: false when memory ran out. It never waits,
// for the caller holds the server's fence: readers_wait made room before.
@(private)
readers_take :: proc(se:^Caller,id:u32,team:kai.Team_Id,repo:kai.Repo_Id,to:Shown_To,addresses:[]store.Hash,private_store:=false) -> bool {
    if se.readers==nil {
        rd,e:=new(Readers)
        if e!=nil {return false}
        rd.sv,rd.c=se.sv,se.c
        se.readers=rd
    }
    rd:=se.readers
    own,e:=slice.clone(addresses)
    if e!=nil {return false}
    sync.mutex_lock(&rd.lock)
    defer sync.mutex_unlock(&rd.lock)
    if rd.count+rd.working>=READS_MAX {
        delete(own)
        return false
    }
    // A guest's connection reads with one thread: a crowd of them holds few.
    if rd.count+rd.working>=rd.started && rd.started<(se.guest?1:READERS) {
        if t:=thread.create_and_start_with_poly_data(rd,readers_run,server_context(se.sv));t!=nil {
            rd.threads[rd.started]=t
            rd.started+=1
        }
    }
    if rd.started==0 {
        delete(own)
        return false
    }
    rd.queue[(rd.first+rd.count)%READS_MAX]={id,team,repo,private_store,to,own}
    rd.count+=1
    sync.cond_signal(&rd.ready)
    return true
}

// Waits until one more Get fits. Called with no lock of the server held.
@(private)
readers_wait :: proc(rd:^Readers) {
    if rd==nil {return}
    sync.mutex_lock(&rd.lock)
    for rd.count+rd.working>=READS_MAX {sync.cond_wait(&rd.room,&rd.lock)}
    sync.mutex_unlock(&rd.lock)
}

// Whether an answer is still to be sent: its connection is not idle.
@(private)
readers_busy :: proc(rd:^Readers) -> bool {
    if rd==nil {return false}
    sync.mutex_lock(&rd.lock)
    defer sync.mutex_unlock(&rd.lock)
    return rd.count+rd.working>0
}

// Answers what waits, as a request under way is when the server stops, and
// ends the threads. A connection that closed is answered nothing more.
@(private)
readers_end :: proc(se:^Caller) {
    rd:=se.readers
    if rd==nil {return}
    sync.mutex_lock(&rd.lock)
    rd.ended=true
    sync.cond_broadcast(&rd.ready)
    sync.mutex_unlock(&rd.lock)
    for t in rd.threads[:rd.started] {thread.destroy(t)}
    free(rd)
    se.readers=nil
}

@(private)
readers_run :: proc(rd:^Readers) {
    defer kai.thread_end()
    out:kai.Chunk_Out
    defer kai.chunk_out_destroy(&out)
    for {
        free_all(context.temp_allocator)
        sync.mutex_lock(&rd.lock)
        for rd.count==0 && !rd.ended {sync.cond_wait(&rd.ready,&rd.lock)}
        if rd.count==0 {
            sync.mutex_unlock(&rd.lock)
            return
        }
        job:=rd.queue[rd.first]
        rd.first=(rd.first+1)%READS_MAX
        rd.count-=1
        rd.working+=1
        sync.mutex_unlock(&rd.lock)
        // What cannot be sent whole ends its connection.
        if !read_serve(rd,&out,job) {kai.conn_close(rd.c)}
        delete(job.addresses)
        sync.mutex_lock(&rd.lock)
        rd.working-=1
        sync.cond_signal(&rd.room)
        sync.mutex_unlock(&rd.lock)
    }
}

@(private)
read_serve :: proc(rd:^Readers,out:^kai.Chunk_Out,job:Read_Job) -> bool {
    sv:=rd.sv
    sync.rw_mutex_shared_lock(&sv.fence)
    defer sync.rw_mutex_shared_unlock(&sv.fence)
    if sync.atomic_load(&rd.c.closed) {return false}
    if out.buffer==nil {
        e:kai.Error
        if out^,e=kai.chunk_out_make(rd.c,.Chunks,nil);e!=.None {return false}
    }
    k,refusal:=store_take(sv,job.team,job.repo,private_store=job.private_store)
    if k==nil {
        se:=Caller{sv=sv,c=rd.c}
        return refuse_store(&se,job.id,refusal)
    }
    defer store_done(sv,k)
    pause(sv,.Read_Serve)
    gone,refs,refused:=repo_gone(sv,job.team,job.repo,job.private_store)
    may:map[store.Hash]struct{}
    read:=refused==.None
    if read && (job.to!=.Whole || len(gone)>0) {may,read=shown_of(sv,k,job.to,&refs,gone,job.addresses)}
    if !read {
        se:=Caller{sv=sv,c=rd.c}
        return refuse(&se,job.id,.Failed,SHOWN_WHY)
    }
    return kai.chunks_serve(out,job.id,&k.s,job.addresses,job.to!=.Whole || len(gone)>0?&may:nil)
}
