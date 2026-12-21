package hub

import "core:fmt"
import "core:sync"
import "core:testing"
import "mirai:kai"
import "mirai:std/blake3"
import "mirai:store"

@(private)
pack_sample :: proc(text:string) -> Pack_Chunk {
    bytes:=transmute([]u8)text
    return {store.Hash(blake3.hash(bytes)),bytes}
}

@(private)
pack_damage :: proc(m:^Mock_S3,key:string,offset:i64) {
    sync.mutex_lock(&m.lock)
    defer sync.mutex_unlock(&m.lock)
    m.objects[key][offset]~=1
}

@(private)
pack_traffic :: proc(m:^Mock_S3) -> int {
    sync.mutex_lock(&m.lock)
    defer sync.mutex_unlock(&m.lock)
    return m.read_bytes
}

@(test)
pack_blank_node :: proc(t:^testing.T) {
    m:Mock_S3
    if !testing.expect(t,mock_start(&m)) {return}
    defer mock_stop(&m)
    c:=&m.client
    chunks:=[]Pack_Chunk{pack_sample("alpha"),pack_sample("beta"),pack_sample("third")}
    for kind in Pack_Kind {
        prefix:=pack_prefix(c,{0=1},{0=2},kind)
        digest,entries,e:=pack_seal(c,prefix,kind,chunks,context.allocator)
        if !testing.expect_value(t,e,kai.Error.None) {return}
        key:=pack_key(prefix,digest)
        offset:=entries[0].offset
        delete(entries)
        other_key:=fmt.tprintf("%sforeign object.txt",prefix)
        sync.mutex_lock(&m.lock)
        m.objects[other_key]=nil
        sync.mutex_unlock(&m.lock)
        before:=pack_traffic(&m)
        index,re:=pack_rebuild_index(c,prefix)
        if !testing.expect_value(t,re,kai.Error.None) {return}
        defer delete(index)
        testing.expect_value(t,pack_traffic(&m)-before,PACK_FOOTER+len(chunks)*PACK_ENTRY)
        testing.expect_value(t,len(index),len(chunks))
        for chunk in chunks {
            loc:=index[chunk.hash]
            testing.expect_value(t,loc.pack,digest)
            out:=make([]u8,len(chunk.bytes),context.temp_allocator)
            name:=pack_key(prefix,loc.pack)
            testing.expect_value(t,pack_read_chunk(c,name,loc.entry,out),kai.Error.None)
            testing.expect_value(t,string(out),string(chunk.bytes))
            pack_damage(&m,key,loc.entry.offset)
            testing.expect_value(t,pack_read_chunk(c,name,loc.entry,out),kai.Error.Corrupt)
            pack_damage(&m,key,loc.entry.offset)
        }
        trailer:=offset+i64(len("alphabetathird"))+2*36
        pack_damage(&m,key,trailer)
        broken,err:=pack_rebuild_index(c,prefix)
        testing.expect(t,broken==nil && err==.Corrupt)
        pack_damage(&m,key,trailer)
        pack_damage(&m,key,trailer+3*PACK_ENTRY+4)
        broken,err=pack_rebuild_index(c,prefix)
        testing.expect(t,broken==nil && err==.Version)
        pack_damage(&m,key,trailer+3*PACK_ENTRY+4)
        sync.mutex_lock(&m.lock)
        delete_key(&m.objects,other_key)
        sync.mutex_unlock(&m.lock)
        swapped:=[]Pack_Chunk{chunks[1],chunks[2],chunks[0]}
        same,_,se:=pack_seal(c,prefix,kind,swapped)
        testing.expect(t,se==.None && same==digest)
    }
    usage,ue:=s3_usage(c)
    testing.expect(t,ue==.None && usage.ddc>0 && usage.repos==2*usage.ddc && usage.releases==0)
    sync.mutex_lock(&m.lock)
    defer sync.mutex_unlock(&m.lock)
    testing.expect_value(t,m.puts,3)
}

@(test)
pack_sweep_liveness :: proc(t:^testing.T) {
    m:Mock_S3
    if !testing.expect(t,mock_start(&m)) {return}
    defer mock_stop(&m)
    c:=&m.client
    prefix:=pack_prefix(c,{0=1},{0=2},.Data)
    cache:=pack_prefix(c,{0=1},{},.Ddc)
    live:=make(map[store.Hash]bool,context.temp_allocator)
    chunks:=[]Pack_Chunk{pack_sample("aa"),pack_sample("bb"),pack_sample("cc"),
                         pack_sample("dd"),pack_sample("ee"),pack_sample("ff")}
    live[chunks[0].hash]=true
    live[chunks[3].hash]=true
    thin,_,e:=pack_seal(c,prefix,.Data,chunks[:3])
    if !testing.expect_value(t,e,kai.Error.None) {return}
    half,_,he:=pack_seal(c,prefix,.Data,chunks[3:5])
    if !testing.expect_value(t,he,kai.Error.None) {return}
    _,_,de:=pack_seal(c,prefix,.Data,chunks[5:])
    if !testing.expect_value(t,de,kai.Error.None) {return}
    testing.expect_value(t,pack_write(c,cache,.Ddc,chunks,270),kai.Error.None)
    testing.expect_value(t,pack_sweep(c,prefix,live,1),kai.Error.None)
    sync.mutex_lock(&m.lock)
    testing.expect(t,m.deletes==0 && m.puts==6)
    m.fail_put=true
    sync.mutex_unlock(&m.lock)
    testing.expect_value(t,pack_sweep(c,prefix,live,max(i64)),kai.Error.Unauthorized)
    sync.mutex_lock(&m.lock)
    testing.expect(t,len(m.objects[pack_key(prefix,thin)])!=0)
    m.fail_put=false
    sync.mutex_unlock(&m.lock)
    replacement,entries,se:=pack_seal(c,prefix,.Data,chunks[:1])
    if !testing.expect_value(t,se,kai.Error.None) {return}
    key:=pack_key(prefix,replacement)
    pack_damage(&m,key,entries[0].offset)
    testing.expect_value(t,pack_sweep(c,prefix,live,max(i64)),kai.Error.Corrupt)
    _,source_error:=s3_request(c,"HEAD",pack_key(prefix,thin))
    testing.expect_value(t,source_error,kai.Error.None)
    pack_damage(&m,key,entries[0].offset)
    testing.expect_value(t,pack_sweep(c,prefix,live,max(i64)),kai.Error.None)
    index,re:=pack_rebuild_index(c,prefix)
    if !testing.expect_value(t,re,kai.Error.None) {return}
    defer delete(index)
    testing.expect_value(t,len(index),3)
    testing.expect(t,index[chunks[0].hash].pack!=thin)
    testing.expect(t,index[chunks[3].hash].pack==half && index[chunks[4].hash].pack==half)
    for h,location in index {
        out:[2]u8
        key:=pack_key(prefix,location.pack)
        testing.expect_value(t,pack_read_chunk(c,key,location.entry,out[:]),kai.Error.None)
        testing.expect_value(t,store.Hash(blake3.hash(out[:])),h)
    }
    untouched,ce:=pack_rebuild_index(c,cache)
    if !testing.expect_value(t,ce,kai.Error.None) {return}
    defer delete(untouched)
    testing.expect_value(t,len(untouched),6)
    _,_,wrong:=pack_seal(c,cache,.Meta,chunks)
    testing.expect_value(t,wrong,kai.Error.Invalid_Argument)
    testing.expect_value(t,pack_sweep(c,"mirai/repos/",live,0),kai.Error.Invalid_Argument)
    chunks[0].hash={}
    _,_,bad:=pack_seal(c,prefix,.Data,chunks)
    testing.expect_value(t,bad,kai.Error.Corrupt)
}

// Compaction reads neighbouring live chunks of a pack in one ranged GET.
@(test)
pack_sweep_merges_reads :: proc(t:^testing.T) {
    m:Mock_S3
    if !testing.expect(t,mock_start(&m)) {return}
    defer mock_stop(&m)
    c:=&m.client
    prefix:=pack_prefix(c,{0=1},{0=2},.Data)
    texts:=[]string{"c0","c1","c2","c3","c4","c5","c6","c7","c8","c9"}
    chunks:=make([]Pack_Chunk,len(texts),context.temp_allocator)
    for text,i in texts {chunks[i]=pack_sample(text)}
    _,entries,e:=pack_seal(c,prefix,.Data,chunks,context.temp_allocator)
    if !testing.expect_value(t,e,kai.Error.None) {return}
    live:=make(map[store.Hash]bool,context.temp_allocator)
    for i in ([]int{0,1,2,7}) {live[entries[i].hash]=true}
    sync.mutex_lock(&m.lock)
    before:=m.gets
    sync.mutex_unlock(&m.lock)
    testing.expect_value(t,pack_sweep(c,prefix,live,max(i64)),kai.Error.None)
    sync.mutex_lock(&m.lock)
    testing.expect_value(t,m.gets-before,2+1) // footer, trailer, one range for four chunks
    testing.expect(t,m.deletes==1 && m.puts==2)
    sync.mutex_unlock(&m.lock)
    index,re:=pack_rebuild_index(c,prefix)
    if !testing.expect_value(t,re,kai.Error.None) {return}
    defer delete(index)
    testing.expect_value(t,len(index),4)
    for h in live {
        location,found:=index[h]
        out:[2]u8
        testing.expect(t,found && pack_read_chunk(c,pack_key(prefix,location.pack),
                                                  location.entry,out[:])==.None)
    }
}
