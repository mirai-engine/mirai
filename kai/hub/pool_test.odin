package hub

import "core:slice"
import "core:testing"
import "core:time"
import "mirai:kai"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:store"

// Two teams that push the same file have it on the server once. Each reads its
// own alone, counts it whole, and keeps it when the other's goes. Knowing the
// address of what another holds gives nothing.
@(test)
what_two_teams_push_alike_is_there_once_and_is_no_grant :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-pool")
    sv:Server
    if !rig_start(t,&sv,folder,{sweep_reclaim=true}) {return}
    defer server_stop(&sv)
    m:[2]Machine
    team:[2]kai.Team_Id
    repo:[2]kai.Repo_Id
    head:[2]kai.Revision
    shared:=rig_noise(600_000)
    for &x,i in m {
        if !machine_open(t,&x,rig_name(&sv),folder,i==0?"a":"b") {return}
        team[i],repo[i]=kai.random_id(kai.Team_Id),kai.random_id(kai.Repo_Id)
        testing.expect_value(t,test_team(&x.l,team[i],i==0?"studio":"guild","ana","desk",{}),kai.Error.None)
        testing.expect_value(t,remote.repo_create(&x.l,{owner=test_owner(team[i]),id=repo[i],name="game"}),kai.Error.None)
        head[i]=rig_commit(t,&x.s,&x.identity,{{"asset.bin",shared},{"own.bin",rig_noise(300_000)}})
        _,e:=remote.publish(&x.l,&x.s,repo[i],"main",{},head[i],nil)
        testing.expect_value(t,e,kai.Error.None)
    }
    defer for &x in m {machine_close(&x)}
    held,_:=store.usage(&sv.pool.s)
    testing.expectf(t,held.bytes>=1_200_000 && held.bytes<1_300_000,"%d bytes for 1200000 distinct",held.bytes)
    for i in 0..<2 {
        usage,e:=remote.team_usage(&m[i].l,team[i])
        testing.expectf(t,e==.None && i64(usage.repo_bytes)>=900_000 && i64(usage.repo_bytes)<1_000_000,"each counts what it holds: %v %v",usage,e)
    }
    // What the second alone pushed is asked by the first, of its own repository and of the other's.
    span:=kai.span_make()
    kai.span_history(&m[1].s,&span,{head[1]})
    wanted:=make([dynamic]store.Hash,context.temp_allocator)
    for file in span.files {kai.object_chunks(&m[1].s,file,kai.scratch_make(),nil,&wanted)}
    theirs:=make([dynamic]store.Hash,context.temp_allocator)
    for a in wanted {if !store.chunk_here(&m[0].s,a) {append(&theirs,a)}}
    testing.expect(t,len(theirs)>3)
    lacking,le:=remote.missing(&m[0].l,repo[0],theirs[:])
    testing.expectf(t,le==.None && len(lacking)==len(theirs),"the server says that it has what another team holds: %d of %d lacking",len(lacking),len(theirs))
    refused:[dynamic]store.Hash
    defer delete(refused)
    _=remote.get(&m[0].l,&m[0].s,repo[0],theirs[:],&refused)
    for a in theirs {testing.expect(t,!store.chunk_here(&m[0].s,a),"a chunk was given to who knew its address")}
    _,oe:=remote.missing(&m[0].l,repo[1],theirs[:])
    testing.expect_value(t,oe,kai.Error.Unauthorized)
    // Nor does sending other bytes under that address make it the sender's.
    w:=kai.writer_make(context.temp_allocator)
    kai.write_value(&w,repo[0])
    kai.write_value(&w,u16le(1))
    false_bytes:=slice.clone(transmute([]u8)rig_noise(2_000),context.temp_allocator)
    kai.write_value(&w,theirs[0])
    kai.write_value(&w,u8(store.CODEC_NONE))
    kai.write_value(&w,u32le(len(false_bytes)))
    kai.write_value(&w,u32le(len(false_bytes)))
    kai.write_bytes(&w,false_bytes)
    _,_=remote.call(&m[0].l,.Put,w.data[:])
    testing.expect(t,!store.chunk_here(&server_kept(&sv,team[0],repo[0]).s,theirs[0]))
    // The first goes: its own part leaves the disk, and the second still reads all of its files.
    remote.session_close(&m[0].l)
    testing.expect_value(t,remote.session_open(&m[0].l,rig_name(&sv),m[0].identity),kai.Error.None)
    testing.expect_value(t,remote.repo_delete(&m[0].l,repo[0]),kai.Error.None)
    server_sweep(&sv,time.time_add(time.now(),2*store.GRACE))
    held,_=store.usage(&sv.pool.s)
    testing.expectf(t,held.bytes>=900_000 && held.bytes<1_000_000,"%d bytes stay for 900000",held.bytes)
    s:=&server_kept(&sv,team[1],repo[1]).s
    for file in span.files {
        o,e:=store.object_open(s,file)
        if !testing.expect_value(t,e,store.Error.None) {continue}
        defer store.object_close(&o)
        bytes:=make([]u8,int(store.object_size(&o)),context.temp_allocator)
        testing.expect_value(t,store.object_read(&o,0,bytes),store.Error.None)
    }
}
