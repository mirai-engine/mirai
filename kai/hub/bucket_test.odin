package hub

import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "mirai:kai"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:store"

@(private)
server_kept :: proc(sv:^Server,team:kai.Team_Id,repo:kai.Repo_Id) -> ^Kept {
    sync.mutex_lock(&sv.lock)
    defer sync.mutex_unlock(&sv.lock)
    return kept_of(sv,team,repo)
}

@(private)
Bucket_Rig :: struct {
    m:Mock_S3,
    sv:Server,
    folder:string,
}

@(private)
bucket_counts :: proc(m:^Mock_S3) -> (gets,bytes,packs:int) {
    sync.mutex_lock(&m.lock)
    defer sync.mutex_unlock(&m.lock)
    for name in m.objects {packs+=int(strings.has_suffix(name,".pack"))}
    return m.gets,m.read_bytes,packs
}

// Whether an object of the bucket has bytes in it.
@(private)
bucket_has :: proc(m:^Mock_S3,bytes:string) -> bool {
    sync.mutex_lock(&m.lock)
    defer sync.mutex_unlock(&m.lock)
    for _,data in m.objects {if strings.contains(string(data),bytes) {return true}}
    return false
}

// Takes all of revision to a new machine of team: the reads of the bucket it made.
@(private)
bucket_take :: proc(t:^testing.T,x:^Bucket_Rig,admin:^Machine,name:string,team:kai.Team_Id,repo:kai.Repo_Id,revision:kai.Revision,loc:=#caller_location) -> (reads,bytes:int) {
    b:Machine
    if !machine_open(t,&b,rig_name(&x.sv),x.folder,name) {return}
    defer machine_close(&b)
    testing.expect_value(t,test_grant(&admin.l,team,&b.l,.Reader),kai.Error.None,loc)
    testing.expect_value(t,remote.pull_graph(&b.l,&b.s,repo,revision,nil),kai.Error.None,loc)
    gets,read,_:=bucket_counts(&x.m)
    // As a large download does, whatever its size.
    chunks:=rig_chunks(t,&admin.s,revision)
    _=remote.packed_get(&b.l,&b.s,repo,chunks)
    testing.expect_value(t,remote.fetch_files(&b.l,&b.s,repo,revision),kai.Error.None,loc)
    lacking,e:=remote.files_lacking(&b.s,revision)
    testing.expect(t,e==.None && len(lacking)==0,"the download is whole",loc=loc)
    reads,bytes,_=bucket_counts(&x.m)
    return reads-gets,bytes-read
}

// The URLs an answer to Packed gives open the bytes of what was asked and no other:
// the bytes of the frames of each read add up to the read. asked: those it has.
@(private)
bucket_offers :: proc(t:^testing.T,l:^remote.Session,repo:kai.Repo_Id,addresses:[]store.Hash,loc:=#caller_location) -> (chunks:int) {
    w:=kai.writer_make(context.temp_allocator)
    kai.write_value(&w,repo)
    kai.addresses_write(&w,addresses)
    answer,e:=remote.call(l,.Packed,w.data[:])
    testing.expect_value(t,e,kai.Error.None,loc)
    r:=kai.Reader{data=answer}
    reads:=int(kai.read_value(&r,u16le))
    for _ in 0..<reads {
        _=kai.read_sized(&r)
        _=kai.read_value(&r,u32le)
        size,sum:=int(kai.read_value(&r,u32le)),0
        parts:=int(kai.read_value(&r,u16le))
        for _ in 0..<parts {
            part:=kai.read_value(&r,kai.Packed_Part)
            testing.expect_value(t,int(part.at),sum,loc)
            sum+=int(part.stored)
            chunks+=1
        }
        testing.expect_value(t,sum,size,loc)
    }
    testing.expect(t,!r.short && r.at==len(answer),loc=loc)
    return
}

// With a bucket what repositories hold goes there in packs, once however many of
// them hold it, and leaves the disk. A large download reads it there, in few reads
// that open nothing of another repository, and what the bucket does not give, or
// gives wrong, the server sends. A new server of the folder knows what is there.
// What was removed for good is offered no more at once, and leaves the bucket with
// the next pass, as what nothing holds any more does.
@(test)
the_bucket_keeps_what_repositories_hold_once :: proc(t:^testing.T) {
    x:Bucket_Rig
    x.folder=base.test_folder(t,"kai-bucket")
    m,sv:=&x.m,&x.sv
    if !testing.expect(t,mock_start(m)) {return}
    defer mock_stop(m)
    m.client.cfg.public_endpoint=m.client.cfg.endpoint
    if !rig_start(t,sv,x.folder,{s3=m.client.cfg}) {return}
    stopped:=false
    defer if !stopped {server_stop(sv)}
    a,b:Machine
    if !machine_open(t,&a,rig_name(sv),x.folder,"a") || !machine_open(t,&b,rig_name(sv),x.folder,"b") {return}
    defer {machine_close(&a);machine_close(&b)}
    shared,secret,own:=rig_noise(900_000),rig_noise(400_000),rig_noise(500_000)
    team:=[2]kai.Team_Id{kai.random_id(kai.Team_Id),kai.random_id(kai.Team_Id)}
    repo:=[2]kai.Repo_Id{kai.random_id(kai.Repo_Id),kai.random_id(kai.Repo_Id)}
    head:[2]kai.Revision
    for machine,i in ([2]^Machine{&a,&b}) {
        testing.expect_value(t,test_team(&machine.l,team[i],i==0?"studio":"guild","ana","desk",{}),kai.Error.None)
        testing.expect_value(t,remote.repo_create(&machine.l,{owner=test_owner(team[i]),id=repo[i],name="game"}),kai.Error.None)
        head[i]=rig_commit(t,&machine.s,&machine.identity,i==0?[][2]string{{"asset.bin",shared},{"secret.bin",secret}}:[][2]string{{"asset.bin",shared},{"own.bin",own}})
        _,e:=remote.publish(&machine.l,&machine.s,repo[i],"main",{},head[i],nil)
        testing.expect_value(t,e,kai.Error.None)
    }
    reads,bytes:=bucket_take(t,&x,&a,"before",team[0],repo[0],head[0])
    testing.expect_value(t,reads,0) // nothing is there yet
    sealed,_,e:=server_packs(sv)
    testing.expectf(t,e==.None && sealed==0,"what is little waits on the disk: %d %v",sealed,e)
    sealed,_,e=server_packs(sv,least=1)
    testing.expectf(t,e==.None && sealed==1,"%d packs %v",sealed,e)
    sealed,_,e=server_packs(sv,least=1)
    testing.expect(t,e==.None && sealed==0,"and once")

    // While the disk has them still, a bucket that is wrong costs nothing but the read.
    pack:string
    sync.mutex_lock(&m.lock)
    for name in m.objects {if strings.has_suffix(name,".pack") {pack=name}}
    payload:=m.objects[pack]
    sync.mutex_unlock(&m.lock)
    testing.expectf(t,len(payload)>=1_795_000 && len(payload)<1_810_000,"%d bytes for 1800000 distinct",len(payload))
    for how in ([]string{"other bytes","nothing"}) {
        sync.mutex_lock(&m.lock)
        if how=="nothing" {delete_key(&m.objects,pack)} else {m.objects[pack]=make([]u8,len(payload),context.temp_allocator)}
        sync.mutex_unlock(&m.lock)
        bucket_take(t,&x,&a,how,team[0],repo[0],head[0])
    }
    sync.mutex_lock(&m.lock)
    m.objects[pack]=payload
    sync.mutex_unlock(&m.lock)

    server_sweep(sv,time.time_add(time.now(),2*store.GRACE))
    held,_:=store.usage(&sv.pool.s)
    testing.expectf(t,held.bytes<100_000,"%d bytes stay on the disk",held.bytes)
    usage,ue:=remote.team_usage(&a.l,team[0])
    testing.expectf(t,ue==.None && i64(usage.repo_bytes)>=1_300_000,"a team counts what it holds wherever it is: %v",usage)
    reads,bytes=bucket_take(t,&x,&a,"after",team[0],repo[0],head[0])
    testing.expectf(t,reads<=2 && bytes>=1_295_000 && bytes<1_310_000,"%d reads, %d bytes",reads,bytes)
    // Who cannot read the bucket is sent it by the server, which can.
    lone:Machine
    if !machine_open(t,&lone,rig_name(sv),x.folder,"lone") {return}
    testing.expect_value(t,test_grant(&a.l,team[0],&lone.l,.Reader),kai.Error.None)
    lacking:=make([dynamic]store.Hash,context.temp_allocator)
    chunks:=rig_chunks(t,&a.s,head[0])
    testing.expect_value(t,remote.get(&lone.l,&lone.s,repo[0],chunks,&lacking),kai.Error.None)
    testing.expect(t,len(lacking)==0 && store.chunk_here(&lone.s,chunks[0]))
    machine_close(&lone)

    // Neither the other's nor what lies between its own is opened to a team.
    theirs:=make([dynamic]store.Hash,context.temp_allocator)
    for c in rig_chunks(t,&b.s,head[1]) {if !slice.contains(chunks,c) {append(&theirs,c)}}
    testing.expect_value(t,bucket_offers(t,&a.l,repo[0],theirs[:]),0)
    testing.expect(t,bucket_offers(t,&a.l,repo[0],chunks)>3)
    testing.expect(t,bucket_offers(t,&b.l,repo[1],rig_chunks(t,&b.s,head[1]))>3)

    // Another server of the folder, and one with no bucket or another, which says so.
    server_stop(sv)
    stopped=true
    elsewhere:=m.client.cfg
    elsewhere.prefix="elsewhere"
    for cfg in ([]S3_Config{{},elsewhere}) {
        why,ok:=server_start(sv,{root=rig_root(x.folder),host="127.0.0.1",port=-1,s3=cfg})
        testing.expect(t,!ok && strings.contains(why,"bucket"),"it starts without the bytes it keeps elsewhere")
        if ok {server_stop(sv)}
    }
    if !rig_start(t,sv,x.folder,{s3=m.client.cfg}) {return}
    stopped=false
    for machine in ([2]^Machine{&a,&b}) {
        remote.session_close(&machine.l)
        testing.expect_value(t,remote.session_open(&machine.l,rig_name(sv),machine.identity),kai.Error.None)
    }
    reads,_=bucket_take(t,&x,&a,"again",team[0],repo[0],head[0])
    testing.expect(t,reads>0,"what a server before put there is known")

    // What is there is not kept again when another pushes it.
    third:=rig_commit(t,&b.s,&b.identity,{{"asset.bin",shared},{"own.bin",own},{"copy.bin",secret}},{head[1]})
    _,e=remote.publish(&b.l,&b.s,repo[1],"main",head[1],third,{head[1]})
    testing.expect_value(t,e,kai.Error.None)
    sealed,_,e=server_packs(sv,least=1)
    testing.expectf(t,e==.None && sealed==0,"%d packs, %v",sealed,e)
    held,_=store.usage(&sv.pool.s)
    testing.expect(t,held.bytes<100_000)

    // Removed for good by one, it stays for the other that has it; by both, it goes.
    piece:=secret[200_000:][:64]
    for machine,i in ([2]^Machine{&a,&b}) {
        c,_:=kai.commit_get(&machine.s,i==0?head[0]:third,context.temp_allocator)
        entry,_:=kai.tree_entry(&machine.s,c.tree,i==0?"secret.bin":"copy.bin")
        file:=make([dynamic]store.Hash,context.temp_allocator)
        _=kai.object_chunks(&machine.s,entry.address,kai.scratch_make(),nil,&file)
        testing.expect(t,bucket_offers(t,&machine.l,repo[i],file[:])>0)
        _,oe:=remote.obliterate(&machine.l,repo[i],{entry.address})
        testing.expect_value(t,oe,kai.Error.None)
        testing.expect_value(t,bucket_offers(t,&machine.l,repo[i],file[:]),0)
        compacted:int
        _,compacted,e=server_packs(sv,least=1)
        testing.expectf(t,e==.None && compacted==i,"%d packs written again, %v",compacted,e)
        testing.expect_value(t,bucket_has(m,piece),i==0)
    }
    c,_:=kai.commit_get(&a.s,head[0],context.temp_allocator)
    entry,_:=kai.tree_entry(&a.s,c.tree,"asset.bin")
    file:=make([dynamic]store.Hash,context.temp_allocator)
    _=kai.object_chunks(&a.s,entry.address,kai.scratch_make(),nil,&file)
    testing.expect(t,bucket_offers(t,&a.l,repo[0],file[:])>3,"what stayed of a pack is in the one written for it")

    for machine,i in ([2]^Machine{&a,&b}) {testing.expect_value(t,remote.repo_delete(&machine.l,repo[i]),kai.Error.None)}
    server_sweep(sv,time.time_add(time.now(),2*store.GRACE))
    _,_,e=server_packs(sv,time.time_add(time.now(),2*store.GRACE))
    _,_,packs:=bucket_counts(m)
    testing.expectf(t,e==.None && packs==0,"%d packs of nobody, %v",packs,e)
}
