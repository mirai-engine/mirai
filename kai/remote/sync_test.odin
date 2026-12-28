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
                // repo, count u16, addresses
                if kind!=.Get || len(body)<18 {return}
                addresses:=make([]u8,len(body)-16,context.temp_allocator)
                copy(addresses,body[16:])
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
    testing.expect_value(t,get(&l,nil,kai.random_id(kai.Repo_Id),addresses,&lacking),kai.Error.None)
    took:=time.tick_since(began)
    testing.expectf(t,link.most==GET_WINDOW,"%d Gets were in flight at once",link.most)
    testing.expectf(t,took<BATCHES*LINK_DELAY/8,"%d batches over a link of %v took %v",BATCHES,LINK_DELAY,took)
    testing.expect(t,len(lacking)==len(addresses) && mem.compare(mem.slice_to_bytes(lacking[:]),mem.slice_to_bytes(addresses))==0,"what is lacked is in the order it was asked")
}

// Where a server says its bucket has chunks is reads of one URL each; an answer
// that names what was not asked, or bytes out of its read, or a URL that is no web
// address or would write another line for curl, is no answer.
@(test)
packed_reads_are_of_what_was_asked :: proc(t:^testing.T) {
    asked:=make([]store.Hash,6,context.temp_allocator)
    for &a,i in asked {a[0]=u8(i+1)}
    URL :: "https://bucket.test/p?X-Amz-Signature=1"
    P :: kai.Packed_Part
    Read :: struct {url:string,size:u32le,parts:[]P}
    for c in ([]struct {name:string,reads:[]Read,ok:bool}{
        {"nothing",{},true},
        {"one",{{URL,100,{{0,0,100,200,6}}}},true},
        {"two of one read",{{URL,100,{{3,0,40,40,0},{1,40,60,90,6}}}},true},
        {"two reads",{{URL,100,{{0,0,100,200,6}}},{URL+"2",7,{{1,0,7,7,0}}}},true},
        {"a read with no chunk",{{URL,100,{}}},false},
        {"a read of nothing",{{URL,0,{{0,0,1,1,0}}}},false},
        {"what was not asked",{{URL,100,{{6,0,100,200,6}}}},false},
        {"one twice",{{URL,100,{{0,0,50,200,6},{0,50,50,200,6}}}},false},
        {"past the read",{{URL,100,{{0,1,100,200,6}}}},false},
        {"no bytes",{{URL,100,{{0,0,0,200,6}}}},false},
        {"more than a chunk",{{URL,100,{{0,0,100,store.CHUNK_MAX+1,6}}}},false},
        {"a read past the most",{{URL,kai.PACKED_READ+1,{{0,0,100,200,6}}}},false},
        {"a file of this machine",{{"file:///etc/hosts",1,{{0,0,1,1,0}}}},false},
        {"a host of the network in the clear",{{"http://10.0.0.1:80/x",1,{{0,0,1,1,0}}}},false},
        {"a second line",{{"https://a.test/\"\noutput = \"/tmp/x",1,{{0,0,1,1,0}}}},false},
    }) {
        w:=kai.writer_make(context.temp_allocator)
        kai.write_value(&w,u16le(len(c.reads)))
        for x in c.reads {
            kai.write_sized(&w,x.url)
            kai.write_value(&w,u32le(44))
            kai.write_value(&w,x.size)
            kai.write_value(&w,u16le(len(x.parts)))
            for p in x.parts {kai.write_value(&w,p)}
        }
        jobs,ok:=packed_jobs(w.data[:],asked)
        testing.expectf(t,ok==c.ok && (!ok || len(jobs)==len(c.reads)),"%s: %d reads, %v",c.name,len(jobs),ok)
        _,ok=packed_jobs(w.data[:len(w.data)-1],asked)
        testing.expectf(t,!ok,"%s, cut short",c.name)
    }
}
