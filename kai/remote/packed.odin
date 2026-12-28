package remote

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "mirai:kai"
import "mirai:std/subprocess"
import "mirai:store"

// A server with a bucket keeps what is published there too, in packs, and says
// where: a large download reads its chunks from the bucket by ranges, many of
// one pack in a single read, and the server's own line carries none of it. The
// server vouches for nothing there: each chunk is checked against its address,
// and what the bucket does not give, or gives wrong, the server sends.

RANGE_STREAMS :: 8     // ranges read at once
RANGE_SECONDS :: 120   // one read has this long

// What an extension of the server gives (hub.Extension) rather than a repository:
// the messages that ask it for chunks, and what each request says before their addresses.
Door :: struct {
    get,packed:kai.Msg,
    head:[]u8,
}

@(private)
Range_Job :: struct {
    url:string,
    offset:i64,
    size:int,
    parts:[]kai.Packed_Part, // index is of asked
    asked:[]store.Hash,
}

@(private)
Range_Pass :: struct {
    l:^Session,
    s:^store.Store,
    jobs:[]Range_Job,
    next:int,    // atomic: the first no thread took
    failed:bool, // atomic: a read failed, and the rest is the server's to send
    done:sync.Wait_Group,
}

// Brings those of addresses the server's bucket has into s. What it did not
// bring is the caller's to ask of the server, as when it fails.
packed_get :: proc(l:^Session,s:^store.Store,repo:kai.Repo_Id,addresses:[]store.Hash,door:^Door=nil) -> kai.Error {
    for at:=0;at<len(addresses) && !l.unpacked;at+=kai.WANT_MAX {
        // Asked a part at a time, a URL is read soon after it is signed.
        asked:=addresses[at:min(len(addresses),at+kai.WANT_MAX)]
        w:=door!=nil?door_body(door):body_make(repo)
        kai.addresses_write(&w,asked)
        answer:=send(l,door!=nil?door.packed:.Packed,&w) or_return
        jobs,ok:=packed_jobs(answer,asked)
        if !ok {return session_fail(l,.Corrupt)}
        // A server with none of the first has none of the rest, or not yet.
        if len(jobs)==0 {
            l.unpacked=true
            break
        }
        failed:=ranges_run(l,s,jobs)
        if l.cancel!=nil && sync.atomic_load(l.cancel) {return .Unreachable}
        l.unpacked=failed
    }
    return .None
}

@(private)
door_body :: proc(door:^Door) -> kai.Writer {
    w:=kai.writer_make(context.temp_allocator)
    kai.write_bytes(&w,door.head)
    return w
}

// Brings the chunks at addresses that a door gives into s; lacking: those it does not
// have. With none it is asked for what it gives of itself.
door_get :: proc(l:^Session,s:^store.Store,door:^Door,addresses:[]store.Hash,lacking:^[dynamic]store.Hash) -> kai.Error {
    if len(addresses)==0 {
        w:=door_body(door)
        kai.addresses_write(&w,nil)
        id:=ask(l,door.get,w.data[:]) or_return
        _=answer_wait(l,id,{s=s}) or_return
        return .None
    }
    progress_start(l,len(addresses))
    packed_get(l,s,{},addresses,door) or_return
    left:=make([dynamic]store.Hash,context.temp_allocator)
    for a in addresses {if !store.chunk_here(s,a) {append(&left,a)}}
    return get(l,s,{},left[:],lacking,door=door)
}

// Reads all of jobs into s, several at once. failed: one did not read, or was not kept.
@(private)
ranges_run :: proc(l:^Session,s:^store.Store,jobs:[]Range_Job) -> (failed:bool) {
    p:=Range_Pass{l=l,s=s,jobs=jobs}
    c:=runtime.default_context()
    c.allocator,c.logger=l.allocator,context.logger
    for _ in 0..<min(RANGE_STREAMS,len(jobs))-1 {
        sync.wait_group_add(&p.done,1)
        started:=thread.create_and_start_with_poly_data(&p,proc(p:^Range_Pass) {
            defer kai.thread_end()
            defer sync.wait_group_done(&p.done)
            packed_run(p)
        },c,self_cleanup=true)
        if started==nil {sync.wait_group_done(&p.done)}
    }
    packed_run(&p)
    sync.wait_group_wait(&p.done)
    return sync.atomic_load(&p.failed)
}

// The reads an answer to Packed comes to, each checked, in the temp allocator.
@(private)
packed_jobs :: proc(answer:[]u8,asked:[]store.Hash) -> (jobs:[]Range_Job,ok:bool) {
    r:=kai.Reader{data=answer}
    count:=int(kai.read_value(&r,u16le))
    if r.short || count>len(asked) {return}
    jobs=make([]Range_Job,count,context.temp_allocator)
    seen:=make([]bool,len(asked),context.temp_allocator)
    for &job in jobs {
        job={url=strings.clone(kai.read_sized(&r),context.temp_allocator),offset=i64(kai.read_value(&r,u32le)),
             size=int(kai.read_value(&r,u32le)),asked=asked}
        parts:=int(kai.read_value(&r,u16le))
        if r.short || !url_reads(job.url) || job.size<=0 || job.size>max(kai.PACKED_READ,store.CHUNK_MAX) || parts==0 || parts>len(asked) {return}
        job.parts=make([]kai.Packed_Part,parts,context.temp_allocator)
        for &x in job.parts {
            x=kai.read_value(&r,kai.Packed_Part)
            if r.short || int(x.index)>=len(asked) || seen[x.index] || x.stored==0 || x.stored>store.CHUNK_MAX ||
               x.raw==0 || x.raw>store.CHUNK_MAX || int(x.at)+int(x.stored)>job.size {return}
            seen[x.index]=true
        }
    }
    return jobs,r.at==len(answer)
}

// Whether url is one a download reads: HTTPS, or this machine's own loopback,
// and nothing that would end the line it is handed to curl on.
@(private)
url_reads :: proc(url:string) -> bool {
    if len(url)>4096 {return false}
    for c in transmute([]u8)url {
        if c<=' ' || c>='\x7f' || c=='"' || c=='\\' {return false}
    }
    return strings.has_prefix(url,"https://") || strings.has_prefix(url,"http://127.0.0.1:") || strings.has_prefix(url,"http://[::1]:")
}

@(private)
packed_run :: proc(p:^Range_Pass) {
    l:=p.l
    buffer:=make([dynamic]u8,l.allocator)
    raw,me:=make([]u8,store.CHUNK_MAX,l.allocator)
    defer {delete(buffer);delete(raw,l.allocator)}
    if me!=nil {sync.atomic_store(&p.failed,true)}
    for !sync.atomic_load(&p.failed) {
        if l.cancel!=nil && sync.atomic_load(l.cancel) {return}
        k:=sync.atomic_add(&p.next,1)
        if k>=len(p.jobs) {return}
        if !range_take(p,&p.jobs[k],&buffer,raw) {sync.atomic_store(&p.failed,true)}
    }
}

// Reads one range and keeps its chunks, each checked against its address.
@(private)
range_take :: proc(p:^Range_Pass,job:^Range_Job,buffer:^[dynamic]u8,raw:[]u8) -> bool {
    if resize(buffer,job.size)!=nil || !range_read(job.url,job.offset,buffer[:],p.l.cancel) {return false}
    into,e:=store.receive_begin(p.s)
    if e!=.None {return false}
    for x in job.parts {
        if e=store.receive_chunk(&into,job.asked[x.index],x.codec,buffer[x.at:][:x.stored],raw[:x.raw]);e!=.None {break}
        if p.l.progress!=nil {
            sync.atomic_add(&p.l.progress.chunks,1)
            sync.atomic_add(&p.l.progress.bytes,i64(x.raw))
        }
    }
    return store.receive_end(&into)==.None && e==.None
}

// Fills out with the bytes of url from offset on, with the system's curl, which
// knows its proxies and certificates. The URL carries a signature, so it goes on
// curl's input and not among the arguments every process may list.
@(private)
range_read :: proc(url:string,offset:i64,out:[]u8,cancel:^bool) -> bool {
    seconds:[16]u8
    command:=[]string{"curl","-q","--silent","--fail","--globoff","--proto","=https,http","--connect-timeout","5",
                      "--max-time",fmt.bprintf(seconds[:],"%d",RANGE_SECONDS),"-K","-"}
    p,e:=subprocess.start({command=command},pipes=.Separate)
    if e!=nil {return false}
    defer subprocess.release(&p)
    config:=make([]u8,len(url)+128,context.temp_allocator)
    text:=fmt.bprintf(config,"url = \"%s\"\nrange = \"%d-%d\"\n",url,offset,offset+i64(len(out))-1)
    if subprocess.write(&p,transmute([]u8)text)!=len(text) {return false}
    subprocess.stdin_close(&p)
    at:=0
    for at<len(out) {
        if cancel!=nil && sync.atomic_load(cancel) {
            subprocess.terminate(&p,true)
            return false
        }
        n,_:=os.read(p.stdout,out[at:])
        if n<=0 {return false}
        at+=n
    }
    // One that ignores the range still writes, and is cut here.
    state,we:=subprocess.wait(&p,5*time.Second)
    return we==nil && state.exit_code==0
}
