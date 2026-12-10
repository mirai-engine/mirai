package kai_cache

import "core:crypto"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "mirai:kai"
import "mirai:kai/hub"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:store"

// A client of a cache whose server goes away and comes back: while it is
// away a request fails at once and the server is dialed again only after a
// wait that doubles, what is given waits in the queue and never holds up
// whoever gave it, and once it is back the client takes and gives again,
// with the outputs that came whole taken although others did not.
@(test)
cache_client_recovers_after_outage :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-cache-outage")
    root:=strings.concatenate({folder,"/server"},context.temp_allocator)
    sv:hub.Server
    if why,ok:=hub.server_start(&sv,{root=root,host="127.0.0.1",port=-1,open=true});!testing.expectf(t,ok,"the server starts: %s",why) {return}
    running:=true
    defer if running {hub.server_stop(&sv)}
    port:=sv.port
    server:=hub.server_name(&sv,fmt.tprintf("127.0.0.1:%d",port))
    s,se:=store.open(strings.concatenate({folder,"/machine"},context.temp_allocator))
    if !testing.expect_value(t,se,store.Error.None) {return}
    defer store.close(&s)
    team:remote.Team
    if !testing.expect_value(t,remote.team_open(&team,&s),kai.Error.None) {return}
    defer remote.team_close(&team)
    admin:remote.Session
    if !testing.expect_value(t,remote.session_open(&admin,server,kai.identity_make()),kai.Error.None) {return}
    org:=kai.random_id(kai.Org_Id)
    testing.expect_value(t,remote.org_create(&admin,org,"studio","ana","desk",{}),kai.Error.None)
    secret,te:=remote.token_make(&admin,org,{.Cache_Read,.Cache_Write},"ci",3600)
    remote.session_close(&admin)
    if !testing.expect_value(t,te,kai.Error.None) {return}
    giver:mem.Arena
    mem.arena_init(&giver,make([]u8,1<<20))
    defer delete(giver.data)
    c:Client
    if !testing.expect(t,client_open_token(&c,&team,remote.invite_text(server,org,secret,remote.TOKEN_MARK)),"the token reads") {return}
    defer client_close(&c)

    output :: proc(s:^store.Store,seed:u8) -> store.Hash {
        bytes:=make([]u8,96<<10,context.temp_allocator)
        crypto.rand_bytes(bytes)
        bytes[0]=seed
        o,_:=store.put(s,bytes)
        store.commit(s)
        return o
    }
    keys:=[2]store.Hash{store.address_of_bytes({1}),store.address_of_bytes({2})}
    first:=output(&s,1)
    // The queue's thread keeps its temporary memory apart from the giver's.
    {
        context.temp_allocator=mem.arena_allocator(&giver)
        _=make([]u8,100,context.temp_allocator)
        testing.expect(t,give(&c,&s,keys[0],first),"the output is queued")
    }
    drain(&c)
    testing.expect_value(t,sync.atomic_load(&c.given),1)
    testing.expect_value(t,giver.offset,100)
    outputs:[2]store.Hash
    testing.expect(t,fetch(&c,&s,keys[:],outputs[:]) && outputs[0]==first && outputs[1]=={},"a hit and a miss in one ask")

    // The server goes away.
    hub.server_stop(&sv)
    running=false
    began:=time.tick_now()
    testing.expect(t,!fetch(&c,&s,keys[:],outputs[:]),"with the server away nothing is known of the keys")
    dials:=c.ask.dials
    for _ in 0..<20 {fetch(&c,&s,keys[:],outputs[:])}
    testing.expectf(t,c.ask.dials==dials,"within its wait the server is not dialed again: %d dials, then %d",dials,c.ask.dials)
    queued:=time.tick_now()
    second:=output(&s,2)
    testing.expect(t,give(&c,&s,keys[1],second),"what is given while the server is away is queued")
    testing.expectf(t,time.tick_since(queued)<100*time.Millisecond,"a give never waits on the server: %v",time.tick_since(queued))
    drain(&c)
    testing.expectf(t,time.tick_since(began)<5*time.Second,"nothing hangs on a server that is away: %v",time.tick_since(began))
    testing.expect_value(t,sync.atomic_load(&c.dropped),1)

    // It comes back on the same port: once the wait passes, the client takes and gives again.
    if why,ok:=hub.server_start(&sv,{root=root,host="127.0.0.1",port=port,open=true});!testing.expectf(t,ok,"the server starts again: %s",why) {return}
    running=true
    back:=time.tick_now()
    for !fetch(&c,&s,keys[:],outputs[:]) {
        if !testing.expect(t,time.tick_since(back)<10*time.Second,"the client asks again once its wait passed") {return}
        time.sleep(100*time.Millisecond)
    }
    testing.expect(t,outputs[0]==first && outputs[1]=={},"what the server kept is taken again")
    testing.expect(t,give(&c,&s,keys[1],second),"the output is queued")
    drain(&c)
    testing.expect_value(t,sync.atomic_load(&c.given),2)
    testing.expect(t,fetch(&c,&s,keys[:],outputs[:]) && outputs[0]==first && outputs[1]==second,"both keys are hits")
}
