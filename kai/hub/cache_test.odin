package hub

import "core:crypto"
import "core:fmt"
import "core:mem"
import "core:os"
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
// what key builds: the output that stands and whether the key is disputed.
@(private="file")
box_give :: proc(t:^testing.T,b:^Box,org:kai.Org_Id,key:store.Hash,size:int,seed:u8,loc:=#caller_location) -> (output,stands:store.Hash,disputed:bool,error:kai.Error) {
    bytes:=make([]u8,size,context.temp_allocator)
    crypto.rand_bytes(bytes)
    bytes[0]=seed
    output,_=store.put(&b.s,bytes)
    store.commit(&b.s)
    chunks:=make([dynamic]store.Hash,context.temp_allocator)
    testing.expect_value(t,kai.object_chunks(&b.s,output,kai.scratch_make(),nil,&chunks),kai.Error.None,loc)
    if error=remote.put(&b.l,&b.s,org,kai.CACHE,chunks[:]);error!=.None {return}
    stands,disputed,error=remote.cache_put(&b.l,org,key,output)
    return
}

// A second output offered for a key disputes it: the first stands, unless a
// member set it and a token that writes the cache offers another, which
// replaces it; a member never replaces a token's. Every dispute is a line of
// the org's log and counts in the cache's stats. The policy keeps members out
// when it says tokens alone, and a purge forgets what one member set.
@(test)
a_second_output_is_a_dispute :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-cache-dispute")
    sv:Server
    if !box_start(t,&sv,folder,{open=true}) {return}
    defer server_stop(&sv)
    a,ci,ci2:Box
    if !box_open(t,&a,&sv,folder,"a") || !box_open(t,&ci,&sv,folder,"ci") || !box_open(t,&ci2,&sv,folder,"ci2") {return}
    defer box_close(&a)
    defer box_close(&ci)
    defer box_close(&ci2)
    org:=kai.random_id(kai.Org_Id)
    testing.expect_value(t,remote.org_create(&a.l,org,"studio","ana","desk",{}),kai.Error.None)
    for b in ([]^Box{&ci,&ci2}) {
        secret,te:=remote.token_make(&a.l,org,{.Cache_Read,.Cache_Write},"build",3600)
        testing.expect_value(t,te,kai.Error.None)
        _,ue:=remote.token_use(&b.l,org,secret)
        testing.expect_value(t,ue,kai.Error.None)
    }
    key:=store.address_of_bytes(transmute([]u8)string("shader"))
    first,stands,disputed,e:=box_give(t,&a,org,key,64<<10,1)
    testing.expect(t,e==.None && stands==first && !disputed,"the first output of a key stands")
    _,stands,disputed,e=box_give(t,&a,org,key,64<<10,1)
    testing.expect(t,e==.None && stands==first && disputed,"a second output of a member is a dispute and the first stands")
    stats,se:=remote.cache_stats(&a.l,org)
    testing.expectf(t,se==.None && stats.entries==1 && stats.disputes==1,"the stats count the dispute: %v",stats)
    built,stands2,disputed2,e2:=box_give(t,&ci,org,key,64<<10,2)
    testing.expect(t,e2==.None && stands2==built && disputed2,"a token's output replaces a member's")
    _,stands,disputed,e=box_give(t,&a,org,key,64<<10,3)
    testing.expect(t,e==.None && stands==built && disputed,"a member's output never replaces a token's")
    outputs:[1]store.Hash
    testing.expect_value(t,remote.cache_get(&a.l,org,{key},outputs[:]),kai.Error.None)
    testing.expect_value(t,outputs[0],built)
    // Of two tokens, the first stands.
    other:=store.address_of_bytes(transmute([]u8)string("mesh"))
    by_token,_,_,_:=box_give(t,&ci,org,other,32<<10,4)
    _,stands,disputed,e=box_give(t,&ci2,org,other,32<<10,5)
    testing.expect(t,e==.None && stands==by_token && disputed,"of two tokens the first stands, and the key is disputed")
    log,le:=remote.audit_read(&a.l,org,100)
    disputes:=0
    for x in log {
        if strings.contains(x.what,"another output was offered") {disputes+=1}
    }
    testing.expectf(t,le==.None && disputes==4,"each dispute is a line of the org's log: %d",disputes)

    // Tokens alone write the cache once its policy says so; only an admin sets it.
    testing.expect_value(t,remote.cache_policy(&ci.l,org,.Tokens_Only),kai.Error.Unauthorized)
    testing.expect_value(t,remote.cache_policy(&a.l,org,.Tokens_Only),kai.Error.None)
    o,_,oe:=remote.org_read(&a.l,org)
    testing.expect(t,oe==.None && o.cache_policy==.Tokens_Only,"the org says who writes its cache")
    time.sleep((ROLE_SECONDS+1)*time.Second)
    fresh:=store.address_of_bytes(transmute([]u8)string("fresh"))
    _,_,_,e=box_give(t,&a,org,fresh,32<<10,6)
    testing.expect_value(t,e,kai.Error.Unauthorized)
    _,_,_,e=box_give(t,&ci,org,fresh,32<<10,7)
    testing.expect_value(t,e,kai.Error.None)

    // A purge of what a member set is an admin's, and leaves what tokens set.
    mine:=store.address_of_bytes(transmute([]u8)string("mine"))
    testing.expect_value(t,remote.cache_policy(&a.l,org,.Writers),kai.Error.None)
    _,_,_,e=box_give(t,&a,org,mine,32<<10,8)
    testing.expect_value(t,e,kai.Error.None)
    _,pe:=remote.cache_purge(&ci.l,org,a.identity.key,0)
    testing.expect_value(t,pe,kai.Error.Unauthorized)
    removed,re:=remote.cache_purge(&a.l,org,a.identity.key,0)
    testing.expect(t,re==.None && removed==1,"the purge forgets what the member set alone")
    stats,se=remote.cache_stats(&a.l,org)
    testing.expectf(t,se==.None && stats.entries==3 && stats.disputes==2,"what tokens set stays: %v",stats)
    removed,re=remote.cache_purge(&a.l,org,{},time.now()._nsec+i64(time.Hour))
    testing.expect(t,re==.None && removed==0,"nothing was set after since")
    removed,re=remote.cache_purge(&a.l,org,{},0)
    testing.expect(t,re==.None && removed==3,"a purge of anyone forgets every key")
}

// What a sweep of a cache forgets goes by when each key was last asked for,
// which the cache's index keeps across a restart: past the quota, those asked
// for longest ago go until the cache is down to CACHE_LOW percent of it, and
// what nobody asked for within --cache-ttl goes whatever the quota.
@(test)
cache_eviction_survives_restart :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-cache-restart")
    options:=Server_Options{open=true,cache_quota=7<<17,cache_ttl=14*24*time.Hour}
    sv:Server
    if !box_start(t,&sv,folder,options) {return}
    a:Box
    if !box_open(t,&a,&sv,folder,"a") {
        server_stop(&sv)
        return
    }
    org:=kai.random_id(kai.Org_Id)
    testing.expect_value(t,remote.org_create(&a.l,org,"studio","ana","desk",{}),kai.Error.None)
    keys:[4]store.Hash
    for &key,i in keys {
        key=store.address_of_bytes({u8(i)})
        _,_,_,e:=box_give(t,&a,org,key,256<<10,u8(10+i))
        testing.expect_value(t,e,kai.Error.None)
        time.sleep(2*time.Millisecond)
    }
    outputs:[4]store.Hash
    testing.expect_value(t,remote.cache_get(&a.l,org,keys[:1],outputs[:1]),kai.Error.None)
    port:=sv.port
    remote.session_close(&a.l)
    server_stop(&sv)
    testing.expect(t,os.exists(fmt.tprintf("%s/server/orgs/%s/%s",folder,id_text(org),CACHE_META)),"the index is on disk")

    // Another process on the same folder: what was asked for last is known still.
    options.port=port
    if !box_start(t,&sv,folder,options) {return}
    defer server_stop(&sv)
    defer box_close(&a)
    testing.expect_value(t,remote.session_open(&a.l,box_server(&sv),a.identity),kai.Error.None)
    swept:=server_sweep(&sv)
    testing.expectf(t,swept.outputs==2,"past the quota the two asked for longest ago go: %v",swept)
    testing.expect_value(t,remote.cache_get(&a.l,org,keys[:],outputs[:]),kai.Error.None)
    testing.expectf(t,outputs[0]!={} && outputs[1]=={} && outputs[2]=={} && outputs[3]!={},"the key asked for last stays: %v",outputs)
    stats,_:=remote.cache_stats(&a.l,org)
    testing.expectf(t,stats.entries==2 && stats.bytes==2*256<<10,"the index says what stays: %v",stats)
    swept=server_sweep(&sv,time.time_add(time.now(),13*24*time.Hour))
    testing.expect_value(t,swept.outputs,0)
    swept=server_sweep(&sv,time.time_add(time.now(),15*24*time.Hour))
    testing.expectf(t,swept.outputs==2,"what nobody asked for within its time goes: %v",swept)
}

// An index that is not one, whole and of this version, is refused, and the
// server makes it again from the cache's keys.
@(test)
hostile_cache_indexes_are_refused :: proc(t:^testing.T) {
    entries:=[]Cache_Entry{
        {key=store.address_of_bytes({1}),output=store.address_of_bytes({2}),at=10,read_at=20,bytes=5},
        {key=store.address_of_bytes({3}),output=store.address_of_bytes({4}),at=10,read_at=10,bytes=6,flags={.Disputed,.Token}},
    }
    if key_before(entries[1].key,entries[0].key) {entries[0],entries[1]=entries[1],entries[0]}
    good:=cache_meta_encode(entries)
    decoded,ok:=cache_meta_decode(good)
    testing.expect(t,ok && len(decoded)==2 && decoded[1]==entries[1],"a good index reads")
    // Each case breaks one thing and fixes the sum where it would hide it.
    resum :: proc(bytes:[]u8) -> []u8 {
        sum:=store.address_of_bytes(bytes[:len(bytes)-size_of(store.Hash)])
        copy(bytes[len(bytes)-size_of(store.Hash):],sum[:])
        return bytes
    }
    HEAD :: len(CACHE_META_MAGIC)+2+4
    entry :: proc(bytes:[]u8,i:int) -> ^Cache_Entry {return (^Cache_Entry)(raw_data(bytes[HEAD+i*size_of(Cache_Entry):]))}
    Case :: struct {name:string,bytes:[]u8}
    cases:=make([dynamic]Case,context.temp_allocator)
    clone :: proc(b:[]u8) -> []u8 {
        c:=make([]u8,len(b),context.temp_allocator)
        copy(c,b)
        return c
    }
    append(&cases,Case{"no bytes",nil})
    append(&cases,Case{"a cut file",good[:len(good)-1]})
    {
        b:=clone(good)
        b[0]='X'
        append(&cases,Case{"another magic",resum(b)})
    }
    {
        b:=clone(good)
        b[len(CACHE_META_MAGIC)]=2
        append(&cases,Case{"another version",resum(b)})
    }
    {
        b:=clone(good)
        b[len(CACHE_META_MAGIC)+2]=3
        append(&cases,Case{"a count past its entries",resum(b)})
    }
    {
        b:=clone(good)
        b[len(CACHE_META_MAGIC)+2],b[len(CACHE_META_MAGIC)+5]=0,0xff
        append(&cases,Case{"a count past the bound",resum(b)})
    }
    {
        b:=clone(good)
        b[HEAD]~=1
        append(&cases,Case{"a sum that does not match",b})
    }
    {
        b:=clone(good)
        e0,e1:=entry(b,0)^,entry(b,1)^
        entry(b,0)^,entry(b,1)^=e1,e0
        append(&cases,Case{"keys out of order",resum(b)})
    }
    {
        b:=clone(good)
        entry(b,1).key=entry(b,0).key
        append(&cases,Case{"a key twice",resum(b)})
    }
    {
        b:=clone(good)
        entry(b,0).key={}
        append(&cases,Case{"a zero key",resum(b)})
    }
    {
        b:=clone(good)
        entry(b,0).output={}
        append(&cases,Case{"a zero output",resum(b)})
    }
    {
        b:=clone(good)
        (^u8)(&entry(b,0).flags)^=0x80
        append(&cases,Case{"an unknown flag",resum(b)})
    }
    {
        b:=clone(good)
        entry(b,0).read_at=entry(b,0).at-1
        append(&cases,Case{"read before it was set",resum(b)})
    }
    for c in cases {
        _,read:=cache_meta_decode(c.bytes)
        testing.expectf(t,!read,"%s is refused",c.name)
    }
    noise:[512]u8
    for _ in 0..<64 {
        crypto.rand_bytes(noise[:])
        _,read:=cache_meta_decode(noise[:])
        testing.expect(t,!read,"noise is refused")
    }

    // A server whose index does not read makes it again from the keys.
    folder:=base.test_folder(t,"kai-cache-hostile")
    sv:Server
    if !box_start(t,&sv,folder,{open=true}) {return}
    a:Box
    if !box_open(t,&a,&sv,folder,"a") {
        server_stop(&sv)
        return
    }
    org:=kai.random_id(kai.Org_Id)
    testing.expect_value(t,remote.org_create(&a.l,org,"studio","ana","desk",{}),kai.Error.None)
    key:=store.address_of_bytes(transmute([]u8)string("k"))
    output,_,_,e:=box_give(t,&a,org,key,32<<10,1)
    testing.expect_value(t,e,kai.Error.None)
    port:=sv.port
    remote.session_close(&a.l)
    server_stop(&sv)
    path:=fmt.tprintf("%s/server/orgs/%s/%s",folder,id_text(org),CACHE_META)
    testing.expect(t,os.write_entire_file(path,transmute([]u8)string("not an index"))==nil,"the index is broken")
    if !box_start(t,&sv,folder,{open=true,port=port}) {return}
    defer server_stop(&sv)
    defer box_close(&a)
    testing.expect_value(t,remote.session_open(&a.l,box_server(&sv),a.identity),kai.Error.None)
    stats,se:=remote.cache_stats(&a.l,org)
    testing.expectf(t,se==.None && stats.entries==1 && stats.bytes==32<<10,"the index is made again from the keys: %v",stats)
    outputs:[1]store.Hash
    testing.expect(t,remote.cache_get(&a.l,org,{key},outputs[:])==.None && outputs[0]==output,"the key still names its output")

    // A body of a cache request that does not parse ends its connection.
    body :: proc(parts:..[]u8) -> []u8 {
        w:=kai.writer_make(context.temp_allocator)
        for p in parts {kai.write_bytes(&w,p)}
        return w.data[:]
    }
    zero:[size_of(store.Hash)]u8
    bodies:=[]struct {name:string,kind:kai.Msg,body:[]u8} {
        {"a purge with no time",.Cache_Purge,body(org[:],zero[:])},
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
