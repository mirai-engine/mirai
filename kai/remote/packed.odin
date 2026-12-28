package remote

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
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
RANGE_SLACK :: 2<<20   // bytes between two chunks of a pack read through rather than asked apart
RANGE_MOST :: 16<<20   // of one read, unless one chunk is larger
RANGE_SECONDS :: 120   // one read has this long

@(private)
Range_Job :: struct {
    url:string,
    read:kai.Span_Read,
    chunks:[]Range_Chunk, // those it covers, by offset
}

@(private)
Range_Chunk :: struct {pack:int,offset,size:i64,address:store.Hash,to:i64} // to: its place, for keep

@(private)
Range_Pass :: struct {
    l:^Session,
    jobs:[]Range_Job,
    data:rawptr,
    keep:proc(data:rawptr,x:Range_Chunk,bytes:[]u8) -> bool, // bytes that are the chunk's; from several threads
    next:int,    // atomic: the first no thread took
    failed:bool, // atomic: a read failed, and the rest is the server's to send
    done:sync.Wait_Group,
}

// Brings those of addresses the server's bucket has into s. What it did not
// bring is the caller's to ask of the server, as when it fails.
@(private)
packed_get :: proc(l:^Session,s:^store.Store,repo:kai.Repo_Id,addresses:[]store.Hash) -> kai.Error {
    for at:=0;at<len(addresses) && !l.unpacked;at+=kai.WANT_MAX {
        // Asked a part at a time, a URL is read soon after it is signed.
        asked:=addresses[at:min(len(addresses),at+kai.WANT_MAX)]
        w:=body_make(repo)
        kai.addresses_write(&w,asked)
        answer:=send(l,.Packed,&w) or_return
        jobs,e:=packed_jobs(answer,asked)
        if e==.Corrupt {return session_fail(l,e)}
        if e!=.None {return e}
        // A server with none of the first has none of the rest, or not yet.
        if len(jobs)==0 {
            l.unpacked=true
            break
        }
        failed:=ranges_run(l,jobs,s,proc(data:rawptr,x:Range_Chunk,bytes:[]u8) -> bool {
            return store.chunk_put((^store.Store)(data),x.address,bytes)==.None
        })
        if l.cancel!=nil && sync.atomic_load(l.cancel) {return .Unreachable}
        l.unpacked=failed
    }
    return .None
}

// Reads all of jobs, several at once. failed: one did not read, or was not kept.
@(private)
ranges_run :: proc(l:^Session,jobs:[]Range_Job,data:rawptr,
                   keep:proc(data:rawptr,x:Range_Chunk,bytes:[]u8) -> bool) -> (failed:bool) {
    p:=Range_Pass{l=l,jobs=jobs,data=data,keep=keep}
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

// Reads what an answer of hub.blob_locate says and gives each part, checked, to
// keep with its place in the file. end: past the last part it names, 0 for none.
// ok: all of it was read.
located_read :: proc(l:^Session,answer:[]u8,data:rawptr,
                     keep:proc(data:rawptr,offset:i64,bytes:[]u8) -> bool) -> (end:i64,ok:bool,error:kai.Error) {
    r:=kai.Reader{data=answer}
    jobs:=make([]Range_Job,int(kai.read_value(&r,u16le)),context.temp_allocator)
    for &job in jobs {
        job.url=strings.clone(kai.read_sized(&r),context.temp_allocator)
        job.read.offset=i64(kai.read_value(&r,u64le))
        job.read.size=i64(kai.read_value(&r,u32le))
        parts:=make([]Range_Chunk,int(kai.read_value(&r,u16le)),context.temp_allocator)
        if r.short || !url_reads(job.url) || job.read.offset<0 || job.read.size<=0 ||
           job.read.size>kai.LOCATED_READ || len(parts)==0 {return 0,false,session_fail(l,.Corrupt)}
        for &x in parts {
            y:=kai.read_value(&r,kai.Located_Part)
            x={0,job.read.offset+i64(y.at),i64(y.size),y.address,i64(y.offset)}
            if r.short || y.size==0 || i64(y.at)+i64(y.size)>job.read.size || i64(y.offset)<end ||
               i64(y.offset)>max(i64)-i64(y.size) {return 0,false,session_fail(l,.Corrupt)}
            end=i64(y.offset)+i64(y.size)
        }
        job.chunks=parts
    }
    if r.short || r.at!=len(answer) {return 0,false,session_fail(l,.Corrupt)}
    if len(jobs)==0 {return 0,true,.None}
    To :: struct {data:rawptr,keep:proc(data:rawptr,offset:i64,bytes:[]u8) -> bool}
    to:=To{data,keep}
    failed:=ranges_run(l,jobs,&to,proc(data:rawptr,x:Range_Chunk,bytes:[]u8) -> bool {
        to:=(^To)(data)
        return to.keep(to.data,x.to,bytes)
    })
    if l.cancel!=nil && sync.atomic_load(l.cancel) {return 0,false,.Unreachable}
    return end,!failed,.None
}

// The reads an answer to Packed comes to, each URL and range checked, in the
// temp allocator.
@(private)
packed_jobs :: proc(answer:[]u8,asked:[]store.Hash) -> (jobs:[]Range_Job,error:kai.Error) {
    r:=kai.Reader{data=answer}
    packs,count:=int(kai.read_value(&r,u16le)),int(kai.read_value(&r,u16le))
    if r.short || packs>len(asked) || count>len(asked) || (packs==0)!=(count==0) {return nil,.Corrupt}
    urls:=make([]string,packs,context.temp_allocator)
    chunks:=make([]Range_Chunk,count,context.temp_allocator)
    seen:=make([]bool,len(asked),context.temp_allocator)
    for &url in urls {
        url=strings.clone(kai.read_sized(&r),context.temp_allocator)
        if !url_reads(url) {return nil,.Corrupt}
    }
    for &c in chunks {
        x:=kai.read_value(&r,kai.Packed_Chunk)
        if r.short || int(x.index)>=len(asked) || seen[x.index] || int(x.pack)>=packs || x.size==0 || x.size>store.CHUNK_MAX {
            return nil,.Corrupt
        }
        seen[x.index]=true
        c={int(x.pack),i64(x.offset),i64(x.size),asked[x.index],0}
    }
    if r.short || r.at!=len(answer) {return nil,.Corrupt}
    slice.sort_by(chunks,proc(a,b:Range_Chunk) -> bool {return a.pack!=b.pack?a.pack<b.pack:a.offset<b.offset})
    out:=make([dynamic]Range_Job,context.temp_allocator)
    reads:=make([dynamic]kai.Span_Read,context.temp_allocator)
    for first:=0;first<len(chunks); {
        end:=first
        spans:=make([dynamic][2]i64,context.temp_allocator)
        for ;end<len(chunks) && chunks[end].pack==chunks[first].pack;end+=1 {append(&spans,[2]i64{chunks[end].offset,chunks[end].size})}
        if e:=kai.reads_merge(spans[:],RANGE_SLACK,RANGE_MOST,&reads);e!=.None {return nil,e==.Invalid_Argument?.Corrupt:e}
        for read in reads {append(&out,Range_Job{urls[chunks[first].pack],read,chunks[first+read.first:][:read.count]})}
        first=end
    }
    return out[:],.None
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
    defer delete(buffer)
    for !sync.atomic_load(&p.failed) {
        if l.cancel!=nil && sync.atomic_load(l.cancel) {return}
        k:=sync.atomic_add(&p.next,1)
        if k>=len(p.jobs) {return}
        job:=&p.jobs[k]
        whole:=resize(&buffer,int(job.read.size))==nil && range_read(job.url,job.read.offset,buffer[:],l.cancel)
        for x in job.chunks {
            if !whole {break}
            bytes:=buffer[x.offset-job.read.offset:][:x.size]
            whole=store.address_of_bytes(bytes)==x.address && p.keep(p.data,x,bytes)
            if whole && l.progress!=nil {
                sync.atomic_add(&l.progress.chunks,1)
                sync.atomic_add(&l.progress.bytes,x.size)
            }
        }
        if !whole {sync.atomic_store(&p.failed,true)}
    }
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
