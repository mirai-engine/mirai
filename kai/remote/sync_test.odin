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
// round trip for each GET_WINDOW of them, not one for each, and its answers
// come in the order they were asked.
@(test)
pipelined_get_fills_high_latency_link :: proc(t:^testing.T) {
    link:Link
    f:Fake
    if !testing.expect(t,fake_start(&f,proc(f:^Fake,c:^kai.Conn) {
        link:=(^Link)(f.data)
        Asked :: struct {id:u32,at:time.Tick,addresses:[]u8}
        // The script's thread frees its temp allocator as it ends.
        queue:=make([dynamic]Asked,context.temp_allocator)
        buffer:=make([]u8,kai.FRAME_MAX+kai.NOISE_TAG,context.temp_allocator)
        for !sync.atomic_load(&f.stop) {
            kind,id,body,ok:=fake_receive(f,c,buffer,5*time.Millisecond)
            if ok {
                // org, repo, count u16, addresses
                if kind!=.Get || len(body)<34 {return}
                addresses:=make([]u8,len(body)-32,context.temp_allocator)
                copy(addresses,body[32:])
                append(&queue,Asked{id,time.tick_now(),addresses})
                link.asked+=1
                link.most=max(link.most,len(queue))
            }
            for len(queue)>0 && time.tick_since(queue[0].at)>=LINK_DELAY {
                a:=queue[0]
                ordered_remove(&queue,0)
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
    BATCHES :: 8
    addresses:=make([]store.Hash,BATCHES*kai.WANT_MAX)
    defer delete(addresses)
    for &a,i in addresses {
        n:=u32le(i)
        mem.copy(&a,&n,size_of(n))
    }
    lacking:=make([dynamic]store.Hash)
    defer delete(lacking)
    began:=time.tick_now()
    testing.expect_value(t,get(&l,nil,kai.random_id(kai.Org_Id),kai.random_id(kai.Repo_Id),addresses,&lacking),kai.Error.None)
    took:=time.tick_since(began)
    testing.expectf(t,link.most==GET_WINDOW,"%d Gets were in flight at once",link.most)
    testing.expectf(t,took<BATCHES*LINK_DELAY/2,"%d batches over a link of %v took %v",BATCHES,LINK_DELAY,took)
    testing.expect(t,len(lacking)==len(addresses) && mem.compare(mem.slice_to_bytes(lacking[:]),mem.slice_to_bytes(addresses))==0,"the answers come in the order they were asked")
}
