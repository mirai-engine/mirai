package hub

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "mirai:kai"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:store"

// What a repository publishes is in the bucket as packs, and a large download
// reads it there in few ranges, each chunk checked: with a bucket that lost it,
// or gives other bytes, the server sends what is missing and the download is as
// whole. What was removed for good is offered no more, at once, and the next
// pass takes its bytes from the bucket, as it does those of a repository its
// team lists no more.
@(test)
a_large_download_reads_the_bucket :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-packed")
    m:Mock_S3
    if !testing.expect(t,mock_start(&m)) {return}
    defer mock_stop(&m)
    m.client.cfg.public_endpoint=m.client.cfg.endpoint
    sv:Server
    if !rig_start(t,&sv,folder,{s3=m.client.cfg,s3_repos=true}) {return}
    defer server_stop(&sv)
    a:Machine
    if !machine_open(t,&a,rig_name(&sv),folder,"a") {return}
    defer machine_close(&a)
    team,repo,_:=rig_team(t,&a)
    files:=make([][2]string,400,context.temp_allocator)
    for &f,i in files {f={fmt.tprintf("d/%03d.txt",i),fmt.tprintf("a file of its own, %d",i)}}
    revision:=rig_commit(t,&a.s,&a.identity,files)
    _,pe:=remote.publish(&a.l,&a.s,repo,"main",{},revision,nil)
    testing.expect_value(t,pe,kai.Error.None)
    counts :: proc(m:^Mock_S3) -> (gets,bytes,objects:int) {
        sync.mutex_lock(&m.lock)
        defer sync.mutex_unlock(&m.lock)
        return m.gets,m.read_bytes,len(m.objects)
    }
    // Takes all of revision to a new machine: how many reads of the bucket it made.
    take :: proc(t:^testing.T,m:^Mock_S3,sv:^Server,a:^Machine,folder,name:string,team:kai.Team_Id,repo:kai.Repo_Id,revision:kai.Revision,loc:=#caller_location) -> (reads,bytes:int) {
        b:Machine
        if !machine_open(t,&b,rig_name(sv),folder,name) {return}
        defer machine_close(&b)
        testing.expect_value(t,test_grant(&a.l,team,&b.l,.Reader),kai.Error.None,loc)
        progress:remote.Progress
        b.l.progress=&progress
        testing.expect_value(t,remote.pull_graph(&b.l,&b.s,repo,revision,nil),kai.Error.None,loc)
        gets,read,_:=counts(m)
        testing.expect_value(t,remote.fetch_files(&b.l,&b.s,repo,revision),kai.Error.None,loc)
        lacking,e:=remote.files_lacking(&b.s,revision)
        testing.expect(t,e==.None && len(lacking)==0,"the download is whole",loc=loc)
        reads,bytes,_=counts(m)
        return reads-gets,bytes-read
    }
    reads,_:=take(t,&m,&sv,&a,folder,"before",team,repo,revision)
    testing.expect_value(t,reads,0) // nothing is there yet
    sealed,_,se:=server_packs(&sv)
    testing.expectf(t,se==.None && sealed==1,"what main reaches goes to the bucket: %d %v",sealed,se)
    sealed,_,se=server_packs(&sv)
    testing.expect(t,se==.None && sealed==0,"and once")
    bytes:int
    reads,bytes=take(t,&m,&sv,&a,folder,"after",team,repo,revision)
    testing.expectf(t,reads==1 && bytes>400*16,"its chunks come in one read: %d of %d bytes",reads,bytes)

    // Another server of the folder learns what is there.
    sync.rw_mutex_lock(&server_kept(&sv,team,repo).packs_lock)
    server_kept(&sv,team,repo).packs_read=false
    clear(&server_kept(&sv,team,repo).packs)
    sync.rw_mutex_unlock(&server_kept(&sv,team,repo).packs_lock)
    sealed,_,se=server_packs(&sv)
    testing.expect(t,se==.None && sealed==0)

    prefix:=pack_prefix(&sv.s3,repo,.Data)
    pack:=""
    sync.mutex_lock(&m.lock)
    for name in m.objects {if strings.has_prefix(name,prefix) {pack=name}}
    payload:=m.objects[pack]
    broken:=make([]u8,len(payload),context.temp_allocator)
    sync.mutex_unlock(&m.lock)
    for how in ([]string{"other bytes","nothing"}) {
        sync.mutex_lock(&m.lock)
        if how=="nothing" {delete_key(&m.objects,pack)} else {m.objects[pack]=broken}
        sync.mutex_unlock(&m.lock)
        take(t,&m,&sv,&a,folder,how,team,repo,revision)
    }
    sync.mutex_lock(&m.lock)
    m.objects[pack]=payload
    sync.mutex_unlock(&m.lock)

    // Removed for good, its chunk is not offered, and leaves the bucket.
    c,_:=kai.commit_get(&a.s,revision,context.temp_allocator)
    entry,_:=kai.tree_entry(&a.s,c.tree,"d/399.txt")
    text:=transmute([]u8)files[399][1]
    chunk:=store.address_of_bytes(text)
    testing.expect(t,chunk in server_kept(&sv,team,repo).packs,"its bytes are there")
    _,oe:=remote.obliterate(&a.l,repo,{entry.address})
    testing.expect_value(t,oe,kai.Error.None)
    offered :: proc(t:^testing.T,sv:^Server,a:^Machine,team:kai.Team_Id,repo:kai.Repo_Id,chunk:store.Hash) -> int {
        w:=kai.writer_make(context.temp_allocator)
        id:=u32le(9000)
        kai.write_value(&w,id)
        kai.write_value(&w,repo)
        kai.addresses_write(&w,{chunk})
        testing.expect(t,kai.conn_send(a.l.c,.Packed,w.data[:]))
        kind,body,ok:=kai.conn_receive(a.l.c,a.l.buffer,nil,5*time.Second)
        if !testing.expect(t,ok && kind==.Ok && len(body)>=8) {return -1}
        return int(body[6])
    }
    testing.expect_value(t,offered(t,&sv,&a,team,repo,chunk),0)
    testing.expect_value(t,offered(t,&sv,&a,team,repo,store.address_of_bytes(transmute([]u8)files[8][1])),1)
    compacted:int
    _,compacted,se=server_packs(&sv)
    testing.expectf(t,se==.None && compacted==1,"its pack is written again: %d %v",compacted,se)
    sync.mutex_lock(&m.lock)
    for name,data in m.objects {testing.expectf(t,!strings.contains(string(data),string(text)),"%s holds what was removed",name)}
    sync.mutex_unlock(&m.lock)

    testing.expect_value(t,remote.repo_delete(&a.l,repo),kai.Error.None)
    _,_,se=server_packs(&sv)
    _,_,left:=counts(&m)
    testing.expect(t,se==.None && left==1,"a repository that went leaves only what the start wrote")
}

@(private="file")
server_kept :: proc(sv:^Server,team:kai.Team_Id,repo:kai.Repo_Id) -> ^Kept {
    sync.mutex_lock(&sv.lock)
    defer sync.mutex_unlock(&sv.lock)
    return kept_of(sv,team,repo)
}
