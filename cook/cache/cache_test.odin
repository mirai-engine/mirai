package cache

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:asset"
import "mirai:project"
import "mirai:std/base"
import "mirai:store"

@(private="file")
NAME :: "textures"

// The file of a result: a small texture whose id is that of key built by version.
@(private="file")
result_bytes :: proc(types:^asset.Types,key,version:u64,fill:u8) -> []u8 {
    pixels:=make([]u8,4*4*4,context.temp_allocator)
    for &value in pixels {value=fill}
    mips:=[1][]u8{pixels}
    doc:asset.Document
    if asset.texture_document(&doc,types,{id=id(key,version),width=4,height=4,format=.RGBA8,mips=mips[:]},context.temp_allocator)!=.None {return nil}
    defer asset.document_destroy(&doc)
    bytes,_:=asset.document_bytes(&doc,context.temp_allocator)
    return bytes
}

@(private="file")
store_at :: proc(t:^testing.T,root:string,loc:=#caller_location) -> (s:store.Store,ok:bool) {
    error:store.Error
    s,error=store.open(root,context.temp_allocator)
    return s,testing.expect_value(t,error,store.Error.None,loc=loc)
}

// Copies what the store at user keeps, as a peer would give it.
@(private="file")
copy_fetch :: proc(user:rawptr,into:^store.Store,namespace:string,names:[]string,status:[]Fetch_Status) {
    store_source((^store.Store)(user)).fetch(user,into,namespace,names,status)
}

@(private="file")
object_of :: proc(s:^store.Store,key,version:u64) -> store.Hash {
    namespace:[store.NAME_MAX]u8
    name:[REF_BYTES]u8
    hash,_:=store.ref_get(s,folder_namespace(NAME,&namespace),ref_name(key,version,&name))
    return hash
}

@(test)
a_result_is_found_by_its_ref_through_any_store_of_its_root_and_a_source_fills_a_miss :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    folder:=base.test_folder(t,"cache-refs")
    if folder=="" {return}
    root:=fmt.tprintf("%s/a",folder)
    writer,writer_ok:=store_at(t,root)
    reader,reader_ok:=store_at(t,root)
    peer,peer_ok:=store_at(t,fmt.tprintf("%s/b",folder))
    if !writer_ok || !reader_ok || !peer_ok {return}
    KEY,VERSION :: 0x1234,7
    file:asset.Asset

    // Kept through one Store value, found through another on the same root.
    testing.expect(t,!load({store=&reader},NAME,KEY,VERSION,&file),"an empty cache has nothing")
    testing.expect(t,put({store=&writer},NAME,KEY,VERSION,result_bytes(&types,KEY,VERSION,1)))
    if testing.expect(t,load({store=&reader},NAME,KEY,VERSION,&file,context.temp_allocator)) {
        testing.expect(t,file.blob.header.id==id(KEY,VERSION))
        asset.asset_close(&file)
    }
    testing.expect(t,has({store=&reader},NAME,KEY,VERSION) && !has({store=&reader},NAME,KEY,VERSION+1),"another version is another result")

    // A miss asks the source, which makes the blob present and sets the ref; one that has none is a miss.
    from_writer:=Cache{store=&peer,source={fetch=copy_fetch,user=&writer}}
    testing.expect(t,!load({store=&peer},NAME,KEY,VERSION,&file),"without a source the peer's result is not here")
    if testing.expect(t,load(from_writer,NAME,KEY,VERSION,&file,context.temp_allocator)) {asset.asset_close(&file)}
    testing.expect(t,has({store=&peer},NAME,KEY,VERSION),"what the source gave stays")
    testing.expect(t,!load(from_writer,NAME,KEY+1,VERSION,&file) && !has(from_writer,NAME,KEY+1,VERSION))

    // A ref whose object is not here is a miss, and keeping the result again mends it.
    namespace:[store.NAME_MAX]u8
    name:[REF_BYTES]u8
    testing.expect_value(t,store.ref_set(&writer,folder_namespace(NAME,&namespace),ref_name(KEY,VERSION,&name),store.address_of_bytes(transmute([]u8)string("absent"))),store.Error.None)
    testing.expect(t,!load({store=&reader},NAME,KEY,VERSION,&file) && !has({store=&reader},NAME,KEY,VERSION))
    testing.expect(t,put({store=&writer},NAME,KEY,VERSION,result_bytes(&types,KEY,VERSION,1)))
    if testing.expect(t,load({store=&reader},NAME,KEY,VERSION,&file,context.temp_allocator)) {asset.asset_close(&file)}

    // A whole object of another result under the ref is a miss, and stays: it is whole.
    other:=result_bytes(&types,KEY+1,VERSION,2)
    testing.expect(t,put({store=&writer},NAME,KEY,VERSION,other))
    testing.expect(t,!load({store=&reader},NAME,KEY,VERSION,&file))
    testing.expect(t,asset.object_whole(&reader,object_of(&reader,KEY,VERSION)))
}

// A lookup of many keys asks the source once for all it lacks, and says which
// are here after it.
@(test)
a_lookup_of_many_keys_asks_the_source_once :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    folder:=base.test_folder(t,"cache-lookup")
    if folder=="" {return}
    here,here_ok:=store_at(t,fmt.tprintf("%s/here",folder))
    peer,peer_ok:=store_at(t,fmt.tprintf("%s/peer",folder))
    if !here_ok || !peer_ok {return}
    VERSION :: 3
    keys:=[]u64{10,11,12,13,14}
    testing.expect(t,put({store=&peer},NAME,10,VERSION,result_bytes(&types,10,VERSION,1)))
    testing.expect(t,put({store=&here},NAME,11,VERSION,result_bytes(&types,11,VERSION,2)))
    testing.expect(t,put({store=&peer},NAME,12,VERSION,result_bytes(&types,12,VERSION,3)))
    Counted :: struct {from:^store.Store,calls,names:int}
    counted:=Counted{from=&peer}
    fetch :: proc(user:rawptr,into:^store.Store,namespace:string,names:[]string,status:[]Fetch_Status) {
        c:=(^Counted)(user)
        c.calls+=1
        c.names+=len(names)
        copy_fetch(c.from,into,namespace,names,status)
    }
    found:=make([]bool,len(keys),context.temp_allocator)
    lookup({store=&here,source={fetch=fetch,user=&counted}},NAME,keys,VERSION,found)
    testing.expectf(t,counted.calls==1 && counted.names==4,"one fetch of what is not here: %v",counted)
    testing.expectf(t,slice.equal(found,[]bool{true,true,true,false,false}),"%v",found)
    file:asset.Asset
    if testing.expect(t,load({store=&here},NAME,12,VERSION,&file,context.temp_allocator)) {asset.asset_close(&file)}
    lookup({store=&here,source={fetch=fetch,user=&counted}},NAME,keys[:3],VERSION,found[:3])
    testing.expectf(t,counted.calls==1,"what is here asks nothing: %v",counted)
}

@(test)
hostile_names_are_refused_and_any_key_is_kept_without_a_crash :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    folder:=base.test_folder(t,"cache-hostile")
    if folder=="" {return}
    s,ok:=store_at(t,folder)
    if !ok {return}
    c:=Cache{store=&s,source={fetch=copy_fetch,user=&s}}
    bytes:=result_bytes(&types,1,1,3)
    file:asset.Asset
    for name in ([]string{"","Textures","../up","a/b","a\\b","nul\x00","..",strings.repeat("x",store.NAME_MAX,context.temp_allocator)}) {
        testing.expectf(t,!put(c,name,1,1,bytes) && !load(c,name,1,1,&file) && !has(c,name,1,1),"%q is refused",name)
    }
    for key in ([]u64{0,1,max(u64)}) {
        for version in ([]u64{0,max(u64)}) {
            kept:=result_bytes(&types,key,version,4)
            testing.expect(t,put(c,NAME,key,version,kept))
            if testing.expectf(t,load(c,NAME,key,version,&file,context.temp_allocator),"%x-%x",key,version) {asset.asset_close(&file)}
        }
    }
    testing.expect(t,!put({},NAME,1,1,bytes) && !load({},NAME,1,1,&file) && !has({},NAME,1,1),"without a store nothing is kept")
    _=put(c,NAME,9,9,nil)
    testing.expect(t,!load(c,NAME,9,9,&file),"bytes that are no asset are no result")
}

// A hit sets its ref again once it is store.CACHE_TOUCH old, so the sweep of
// the machine keeps what is read: a load for its own, a lookup for all its
// hits in one commit.
@(test)
a_hit_sets_a_stale_ref_again :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    folder:=base.test_folder(t,"cache-touch")
    if folder=="" {return}
    s,ok:=store_at(t,folder)
    if !ok {return}
    VERSION :: 2
    keys:=[]u64{20,21,22}
    namespace_buffer:[store.NAME_MAX]u8
    namespace:=folder_namespace(NAME,&namespace_buffer)
    old:=time.time_add(time.now(),-2*store.CACHE_TOUCH)
    // Set long ago: a ref set since would stand over it.
    for key in keys {
        object,error:=asset.object_put(&s,result_bytes(&types,key,VERSION,u8(key)))
        testing.expect_value(t,error,asset.Error.None)
        name:[REF_BYTES]u8
        testing.expect_value(t,store.ref_set(&s,namespace,ref_name(key,VERSION,&name),object,old),store.Error.None)
    }
    set_at :: proc(s:^store.Store,namespace:string,key:u64) -> i64 {
        name:[REF_BYTES]u8
        _,at,_:=store.ref_get_time(s,namespace,ref_name(key,VERSION,&name))
        return at
    }
    file:asset.Asset
    if testing.expect(t,load({store=&s},NAME,20,VERSION,&file,context.temp_allocator)) {asset.asset_close(&file)}
    testing.expect(t,set_at(&s,namespace,20)>old._nsec && set_at(&s,namespace,21)==old._nsec,"a load sets its own ref")
    found:=make([]bool,len(keys),context.temp_allocator)
    lookup({store=&s},NAME,keys,VERSION,found)
    testing.expect(t,slice.equal(found,[]bool{true,true,true}))
    a,b,c:=set_at(&s,namespace,20),set_at(&s,namespace,21),set_at(&s,namespace,22)
    testing.expect(t,b>old._nsec && b==c && a<b,"a lookup sets its stale hits at once and leaves a fresh one")
}

// The file of the engine sets what the sweep of the machine keeps of its
// caches; without one, or with one that does not read, it keeps the default.
@(test)
the_machine_sets_what_its_caches_keep :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    folder:=base.test_folder(t,"cache-machine")
    if folder=="" {return}
    engine:=fmt.tprintf("%s/engine",folder)
    file:=project.settings_file(.Engine,"",engine,context.temp_allocator)
    testing.expect(t,os.make_directory_all(filepath.dir(file))==nil)
    fallback:=policy_of(CACHE_SETTINGS_DEFAULT)
    testing.expect(t,fallback.ttl==store.CACHE_TTL && fallback.budget==asset.MACHINE_CACHE_BUDGET)
    cases:=[?]struct{text:string,policy:store.Cache_Policy}{
        {"",fallback},
        {fmt.tprintf(`{{"version": %d, "Cache_Settings": {{"unused_days": 30, "budget_gib": 5}}}}`,project.SETTINGS_VERSION),{30*24*time.Hour,5<<30}},
        {fmt.tprintf(`{{"version": %d, "Cache_Settings": {{"budget_gib": 0}}}}`,project.SETTINGS_VERSION),{store.CACHE_TTL,0}},
        {fmt.tprintf(`{{"version": %d, "Cache_Settings": {{"unused_days": 0}}}}`,project.SETTINGS_VERSION),{0,asset.MACHINE_CACHE_BUDGET}},
        {`not settings`,fallback},
    }
    for c in cases {
        os.remove(file)
        if c.text!="" {testing.expect(t,os.write_entire_file(file,c.text)==nil)}
        got:=machine_policy(engine)
        testing.expectf(t,got==c.policy,"%q: %v, not %v",c.text,got,c.policy)
    }
}
