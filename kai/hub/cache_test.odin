package hub

import "core:crypto"
import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:kai"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:store"

// A machine of the cache's tests: a store, a device key and a session.
@(private="file")
Box :: struct {
    s:store.Store,
    identity:kai.Identity,
    l:remote.Session,
}

@(private="file")
box_open :: proc(t:^testing.T,b:^Box,sv:^Server,folder,name:string,loc:=#caller_location) -> bool {
    e:store.Error
    b.s,e=store.open(strings.concatenate({folder,"/",name},context.temp_allocator))
    if !testing.expect_value(t,e,store.Error.None,loc) {return false}
    b.identity=kai.identity_make()
    return testing.expect_value(t,remote.session_open(&b.l,box_server(sv),b.identity),kai.Error.None,loc)
}

@(private="file")
box_close :: proc(b:^Box) {
    remote.session_close(&b.l)
    store.close(&b.s)
}

@(private="file")
box_server :: proc(sv:^Server) -> string {
    return server_name(sv,fmt.tprintf("127.0.0.1:%d",sv.port))
}

@(private="file")
box_start :: proc(t:^testing.T,sv:^Server,folder:string,options:=Server_Options{},loc:=#caller_location) -> bool {
    o:=options
    o.root,o.host=strings.concatenate({folder,"/server"},context.temp_allocator),"127.0.0.1"
    if o.port==0 {o.port=-1}
    o.guests,o.guests_per_address=SERVER_CONNECTIONS,SERVER_CONNECTIONS
    why,ok:=server_start(sv,o)
    return testing.expectf(t,ok,"the server starts: %s",why,loc=loc)
}

// Puts an output of size bytes (seed makes it its own) in the org's cache as
// what key builds: the output that stands.
@(private="file")
box_give :: proc(t:^testing.T,b:^Box,org:kai.Org_Id,key:store.Hash,size:int,seed:u8,loc:=#caller_location) -> (output,stands:store.Hash,error:kai.Error) {
    bytes:=make([]u8,size,context.temp_allocator)
    crypto.rand_bytes(bytes)
    bytes[0]=seed
    output,_=store.put(&b.s,bytes)
    store.commit(&b.s)
    chunks:=make([dynamic]store.Hash,context.temp_allocator)
    testing.expect_value(t,kai.object_chunks(&b.s,output,kai.scratch_make(),nil,&chunks),kai.Error.None,loc)
    if error=remote.put(&b.l,&b.s,org,kai.CACHE,chunks[:]);error!=.None {return}
    stands,error=remote.cache_put(&b.l,org,key,output)
    return
}

// The first output of a key stands. Its stats say what the cache holds to who
// reads it; an admin sets who writes it, and tokens alone keep members out;
// an admin purges what was set or asked for since a time. A body of a cache
// request that does not parse ends its connection.
@(test)
an_admin_steers_the_cache :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-cache-admin")
    sv:Server
    if !box_start(t,&sv,folder) {return}
    defer server_stop(&sv)
    a,ci:Box
    if !box_open(t,&a,&sv,folder,"a") || !box_open(t,&ci,&sv,folder,"ci") {return}
    defer box_close(&a)
    defer box_close(&ci)
    org:=kai.random_id(kai.Org_Id)
    testing.expect_value(t,remote.org_create(&a.l,org,"studio","ana","desk",sv.operator),kai.Error.None)
    testing.expect_value(t,remote.org_plan_set(&a.l,org,.Pro,sv.operator),kai.Error.None)
    secret,te:=remote.token_make(&a.l,org,{.Cache_Read,.Cache_Write},"build",3600)
    testing.expect_value(t,te,kai.Error.None)
    _,ue:=remote.token_use(&ci.l,org,secret)
    testing.expect_value(t,ue,kai.Error.None)

    key:=store.address_of_bytes(transmute([]u8)string("shader"))
    first,stands,e:=box_give(t,&a,org,key,64<<10,1)
    testing.expect(t,e==.None && stands==first,"the first output of a key stands")
    _,stands,e=box_give(t,&ci,org,key,64<<10,2)
    testing.expect(t,e==.None && stands==first,"a second output of a key learns of the first")
    stats,se:=remote.cache_stats(&ci.l,org)
    testing.expectf(t,se==.None && stats.entries==1 && stats.bytes>=64<<10,"the stats count what the cache holds: %v",stats)

    // Tokens alone write the cache once its policy says so; only an admin sets it.
    testing.expect_value(t,remote.cache_policy(&ci.l,org,.Tokens_Only),kai.Error.Unauthorized)
    testing.expect_value(t,remote.cache_policy(&a.l,org,.Tokens_Only),kai.Error.None)
    o,_,oe:=remote.org_read(&a.l,org)
    testing.expect(t,oe==.None && o.cache_policy==.Tokens_Only,"the org says who writes its cache")
    fresh:=store.address_of_bytes(transmute([]u8)string("fresh"))
    raw,_,re_put:=box_give(t,&a,org,fresh,32<<10,3)
    testing.expect_value(t,re_put,kai.Error.Unauthorized)
    if k,_:=store_take(&sv,org,kai.CACHE);testing.expect(t,k!=nil,"the cache opens") {
        chunks:=make([dynamic]store.Hash,context.temp_allocator)
        kai.object_chunks(&a.s,raw,kai.scratch_make(),nil,&chunks)
        for c in chunks {testing.expect(t,!store.chunk_here(&k.s,c),"tokens-only refuses raw cache Puts from members before storing any chunk")}
        store_done(&sv,k)
    }
    _,_,e=box_give(t,&ci,org,fresh,32<<10,4)
    testing.expect_value(t,e,kai.Error.None)

    // A purge is an admin's, and forgets what was set or asked for since.
    _,pe:=remote.cache_purge(&ci.l,org,0)
    testing.expect_value(t,pe,kai.Error.Unauthorized)
    removed,re:=remote.cache_purge(&a.l,org,time.now()._nsec+i64(time.Hour))
    testing.expect(t,re==.None && removed==0,"nothing was set after since")
    removed,re=remote.cache_purge(&a.l,org,0)
    testing.expect(t,re==.None && removed==2,"a purge since ever forgets every key")
    outputs:[2]store.Hash
    testing.expect(t,remote.cache_get(&a.l,org,{key,fresh},outputs[:])==.None && outputs=={},"what was purged is a miss")

    zero:[size_of(store.Hash)]u8
    bodies:=[]struct {name:string,kind:kai.Msg,body:[]u8} {
        {"a purge with no time",.Cache_Purge,org[:]},
        {"a policy past the last",.Org_Policy,body(org[:],{9})},
        {"stats with bytes behind",.Cache_Stats,body(org[:],{0})},
        {"a put of no output",.Cache_Put,body(org[:],key[:],zero[:])},
        {"a put cut short",.Cache_Put,body(org[:],key[:])},
    }
    for c in bodies {
        l:remote.Session
        if !testing.expect_value(t,remote.session_open(&l,box_server(&sv),a.identity),kai.Error.None) {continue}
        id:=transmute([4]u8)u32le(9)
        testing.expect(t,kai.conn_send(l.c,c.kind,id[:],c.body),"the request goes")
        _,_,received:=kai.conn_receive(l.c,l.buffer,nil,5*time.Second)
        testing.expectf(t,!received,"%s ends its connection",c.name)
        remote.session_close(&l)
    }
}

@(private="file")
body :: proc(parts:..[]u8) -> []u8 {
    w:=kai.writer_make(context.temp_allocator)
    for p in parts {kai.write_bytes(&w,p)}
    return w.data[:]
}

// What a sweep of a cache forgets goes by the time of each key's ref, which a
// hit sets again, so a restart keeps it: at the quota, the oldest go until the
// cache is down to store.CACHE_LOW percent of it, and what nobody asked for within
// --cache-ttl goes whatever the quota.
@(test)
cache_eviction_survives_restart :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-cache-restart")
    options:=Server_Options{cache_ttl=14*24*time.Hour}
    sv:Server
    if !box_start(t,&sv,folder,options) {return}
    a:Box
    if !box_open(t,&a,&sv,folder,"a") {
        server_stop(&sv)
        return
    }
    org:=kai.random_id(kai.Org_Id)
    testing.expect_value(t,remote.org_create(&a.l,org,"studio","ana","desk",sv.operator),kai.Error.None)
    testing.expect_value(t,remote.org_plan_set(&a.l,org,.Pro,sv.operator),kai.Error.None)
    keys:[4]store.Hash
    outputs:[4]store.Hash
    for &key,i in keys {
        key=store.address_of_bytes({u8(i)})
        e:kai.Error
        _,outputs[i],e=box_give(t,&a,org,key,256<<10,u8(10+i))
        testing.expect_value(t,e,kai.Error.None)
    }
    // Set an hour apart, the first longest ago.
    if k,_:=store_take(&sv,org,kai.CACHE);testing.expect(t,k!=nil,"the cache opens") {
        for key,i in keys {
            name:[64]u8
            at:=time.time_add(time.now(),-time.Duration(4-i)*time.Hour)
            testing.expect_value(t,store.ref_set(&k.s,CACHE_NAMESPACE,store.hex(key,&name),outputs[i],at),store.Error.None)
        }
        store_done(&sv,k)
    }
    port:=sv.port
    remote.session_close(&a.l)
    server_stop(&sv)

    // Another process on the same folder: a hit makes the first the newest.
    options.pro_cache_quota=7<<17
    options.port=port
    if !box_start(t,&sv,folder,options) {return}
    defer server_stop(&sv)
    defer box_close(&a)
    testing.expect_value(t,remote.session_open(&a.l,box_server(&sv),a.identity),kai.Error.None)
    testing.expect_value(t,remote.cache_get(&a.l,org,keys[:1],outputs[:1]),kai.Error.None)
    swept:=server_sweep(&sv)
    testing.expectf(t,swept.outputs==2,"at the quota the two asked for longest ago go: %v",swept)
    testing.expect_value(t,remote.cache_get(&a.l,org,keys[:],outputs[:]),kai.Error.None)
    testing.expectf(t,outputs[0]!={} && outputs[1]=={} && outputs[2]=={} && outputs[3]!={},"the key asked for last stays: %v",outputs)
    stats,_:=remote.cache_stats(&a.l,org)
    testing.expect_value(t,stats.entries,2)
    swept=server_sweep(&sv,time.time_add(time.now(),13*24*time.Hour))
    testing.expect_value(t,swept.outputs,0)
    swept=server_sweep(&sv,time.time_add(time.now(),15*24*time.Hour))
    testing.expectf(t,swept.outputs==2,"what nobody asked for within its time goes: %v",swept)
}
