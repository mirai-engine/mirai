package remote

import "core:mem"
import "core:sync"
import "core:testing"
import "core:time"
import "mirai:kai"
import "mirai:store"

@(private="file")
LINK_DELAY :: 100*time.Millisecond // what the link of the test adds to each answer

@(private="file")
Link :: struct {
    most:int, // Gets the server held unanswered at once
    asked:int,
}

// A download of many batches over a link that answers each request a round
// trip after it came keeps GET_WINDOW requests in flight: it waits about one
// round trip for each GET_WINDOW of them, not one for each. The other end
// answers the last of them first, and what it lacks is still said in the order
// it was asked.
@(test)
pipelined_get_fills_high_latency_link :: proc(t:^testing.T) {
    link:Link
    f:Fake
    if !testing.expect(t,fake_start(&f,proc(f:^Fake,c:^kai.Conn) {
        link:=(^Link)(f.data)
        Asked :: struct {id:u32,at:time.Tick,addresses:[]u8}
        // The script's thread frees its temp allocator as it ends.
        queue:=make([dynamic]Asked,context.temp_allocator)
        buffer:=make([]u8,kai.FRAME_MAX,context.temp_allocator)
        for !sync.atomic_load(&f.stop) {
            kind,id,body,ok:=fake_receive(f,c,buffer,5*time.Millisecond)
            if ok {
                // team, repo, count u16, addresses
                if kind!=.Get || len(body)<34 {return}
                addresses:=make([]u8,len(body)-32,context.temp_allocator)
                copy(addresses,body[32:])
                append(&queue,Asked{id,time.tick_now(),addresses})
                link.asked+=1
                link.most=max(link.most,len(queue))
            }
            if len(queue)==0 || time.tick_since(queue[0].at)<LINK_DELAY {continue}
            for len(queue)>0 {
                a:=pop(&queue)
                // The test's server holds none of them.
                fake_send(c,.Lack,a.id,a.addresses)
                fake_send(c,.Ok,a.id)
            }
        }
    },&link),"the test's server starts") {return}
    defer fake_stop(&f)
    l:Session
    if !testing.expect_value(t,session_open(&l,fake_name(&f),kai.identity_make()),kai.Error.None) {return}
    defer session_close(&l)
    BATCHES :: 3*GET_WINDOW
    addresses:=make([]store.Hash,BATCHES*GET_BATCH)
    defer delete(addresses)
    for &a,i in addresses {
        n:=u32le(i)
        mem.copy(&a,&n,size_of(n))
    }
    lacking:=make([dynamic]store.Hash)
    defer delete(lacking)
    began:=time.tick_now()
    testing.expect_value(t,get(&l,nil,kai.random_id(kai.Team_Id),kai.random_id(kai.Repo_Id),addresses,&lacking),kai.Error.None)
    took:=time.tick_since(began)
    testing.expectf(t,link.most==GET_WINDOW,"%d Gets were in flight at once",link.most)
    testing.expectf(t,took<BATCHES*LINK_DELAY/8,"%d batches over a link of %v took %v",BATCHES,LINK_DELAY,took)
    testing.expect(t,len(lacking)==len(addresses) && mem.compare(mem.slice_to_bytes(lacking[:]),mem.slice_to_bytes(addresses))==0,"what is lacked is in the order it was asked")
}

// Where a server says its bucket has chunks comes to few reads, each of one
// URL, that cover them all; an answer that names what was not asked, a URL that
// is no web address or would write another line for curl, or ranges that overlap
// is no answer.
@(test)
packed_chunks_come_in_few_reads :: proc(t:^testing.T) {
    asked:=make([]store.Hash,6,context.temp_allocator)
    for &a,i in asked {a[0]=u8(i+1)}
    MIB :: 1<<20
    URL :: "https://bucket.test/p?X-Amz-Signature=1"
    P :: kai.Packed_Chunk
    for c in ([]struct {name:string,urls:[]string,chunks:[]P,reads:int,error:kai.Error}{
        {"nothing",{},{},0,.None},
        {"one",{URL},{{0,0,44,100}},1,.None},
        {"near, in any order",{URL},{{0,0,44+2*MIB,100},{1,0,44,100},{2,0,144+4*MIB,5}},1,.None},
        {"two too far apart",{URL},{{0,0,44,100},{1,0,145+2*MIB,100}},2,.None},
        {"of two packs",{URL,URL+"2"},{{0,0,44,100},{1,1,44,100},{2,0,144,100}},2,.None},
        {"the last alone",{URL},{{0,0,44,1},{1,0,45+2*MIB,3},{2,0,48+4*MIB,3},{3,0,60+17*MIB,1}},2,.None},
        {"no pack for a chunk",{},{{0,0,44,100}},0,.Corrupt},
        {"a pack with no chunk",{URL},{},0,.Corrupt},
        {"a pack it does not name",{URL},{{0,1,44,100}},0,.Corrupt},
        {"what was not asked",{URL},{{6,0,44,100}},0,.Corrupt},
        {"one twice",{URL},{{0,0,44,100},{0,0,144,100}},0,.Corrupt},
        {"ranges that overlap",{URL},{{0,0,44,100},{1,0,143,100}},0,.Corrupt},
        {"no bytes",{URL},{{0,0,44,0}},0,.Corrupt},
        {"more than a chunk",{URL},{{0,0,44,store.CHUNK_MAX+1}},0,.Corrupt},
        {"a file of this machine",{"file:///etc/hosts"},{{0,0,44,1}},0,.Corrupt},
        {"a host of the network in the clear",{"http://10.0.0.1:80/x"},{{0,0,44,1}},0,.Corrupt},
        {"a second line",{"https://a.test/\"\noutput = \"/tmp/x"},{{0,0,44,1}},0,.Corrupt},
    }) {
        w:=kai.writer_make(context.temp_allocator)
        kai.write_value(&w,u16le(len(c.urls)))
        kai.write_value(&w,u16le(len(c.chunks)))
        for u in c.urls {kai.write_sized(&w,u)}
        for x in c.chunks {kai.write_value(&w,x)}
        jobs,e:=packed_jobs(w.data[:],asked)
        testing.expectf(t,e==c.error && len(jobs)==c.reads,"%s: %d reads, %v",c.name,len(jobs),e)
        covered:=0
        for j in jobs {
            for x in j.chunks {
                covered+=1
                testing.expectf(t,x.offset>=j.read.offset && x.offset+x.size<=j.read.offset+j.read.size,"%s: a chunk out of its read",c.name)
            }
        }
        if e==.None {testing.expect_value(t,covered,len(c.chunks))}
        if len(w.data)>4 {
            _,e=packed_jobs(w.data[:len(w.data)-1],asked)
            testing.expectf(t,e==.Corrupt,"%s, cut short: %v",c.name,e)
        }
    }
}
