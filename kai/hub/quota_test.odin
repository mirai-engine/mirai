package hub

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "mirai:kai"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:store"

// With no hosted cache, or a team past its quota, peers still meet and what
// is published stays readable; members see what the team holds and may hold.
@(test)
quotas_stop_writes_and_keep_what_is_published :: proc(t:^testing.T) {
    sv:Server
    folder:=base.test_folder(t,"kai-quotas")
    if !rig_start(t,&sv,folder,{}) {return}
    defer server_stop(&sv)
    a,b:Machine
    if !machine_open(t,&a,rig_name(&sv),folder,"admin") {return}
    defer machine_close(&a)
    team,repo,_:=rig_team(t,&a)
    if !machine_open(t,&b,rig_name(&sv),folder,"reader") {return}
    defer machine_close(&b)
    _,outside:=remote.team_usage(&b.l,team)
    testing.expect_value(t,outside,kai.Error.Unauthorized)
    testing.expect_value(t,test_grant(&a.l,team,&b.l,.Reader),kai.Error.None)
    key:=store.Hash{0=1}
    testing.expect_value(t,remote.watch(&a.l,team),kai.Error.None)
    testing.expect_value(t,remote.cache_holds(&a.l,team,key),kai.Error.None)
    peers:[kai.SOURCES_MAX]kai.Cache_Source
    count,ce:=remote.cache_sources(&b.l,team,key,false,&peers)
    testing.expect(t,ce==.None && count==1 && peers[0].key==a.identity.key)
    output,_:=store.put(&a.s,{1,2,3})
    store.commit(&a.s)
    chunks:=make([dynamic]store.Hash,context.temp_allocator)
    kai.object_chunks(&a.s,output,kai.scratch_make(),nil,&chunks)
    for quota in ([3]i64{0,1<<20,0}) {
        sv.options.cache_quota=quota
        put:=remote.put(&a.l,&a.s,kai.CACHE,chunks[:],cache=team)
        _,set:=remote.cache_put(&a.l,team,key,output)
        usage,e:=remote.team_usage(&b.l,team)
        testing.expect(t,e==.None && usage.repo_limit==QUOTA && i64(usage.cache_limit)==quota)
        if quota==0 {
            testing.expect(t,put==.No_Space && set==.No_Space &&
                             strings.contains(a.l.why,"hosts no build cache"))
            continue
        }
        testing.expect(t,put==.None && set==.None && usage.cache_bytes>0)
        sv.options.cache_quota=1
        testing.expect_value(t,remote.put(&a.l,&a.s,kai.CACHE,chunks[:],cache=team),kai.Error.No_Space)
        for part in ([]string{"build cache","team cache","--cache-quota"}) {
            testing.expectf(t,strings.contains(a.l.why,part),"%s names %s",a.l.why,part)
        }
        testing.expect(t,!strings.contains(a.l.why,"repositories"))
        sv.options.cache_quota=quota
        testing.expect_value(t,server_sweep(&sv).outputs,0)
    }
    testing.expect_value(t,server_sweep(&sv).outputs,1)
    stats,se:=remote.cache_stats(&b.l,team)
    testing.expect(t,se==.None && stats.entries==0)

    rev:=rig_commit(t,&a.s,&a.identity,{{"readme","preserved"}})
    testing.expect_value(t,remote.push_head(&a.l,&a.s,repo,rev,nil),kai.Error.None)
    _,move:=remote.branch_move(&a.l,repo,"main",{},rev)
    testing.expect_value(t,move,kai.Error.None)
    sv.options.quota=128
    _,he:=remote.head_set(&a.l,repo,rev)
    testing.expect_value(t,he,kai.Error.No_Space)
    _,me:=remote.branch_move(&a.l,repo,"other",{},rev)
    testing.expect_value(t,me,kai.Error.No_Space)
    testing.expect_value(t,remote.put(&a.l,&a.s,repo,chunks[:]),kai.Error.No_Space)
    dest:=fmt.tprintf("%s/export",folder)
    os.make_directory(dest)
    exported:kai.Tree_Export
    defer kai.export_free(&exported)
    testing.expect_value(t,remote.export_revision(&b.l,&b.s,repo,rev,dest,nil,&exported),
                         kai.Error.None)
    file,read:=os.read_entire_file(fmt.tprintf("%s/readme",dest),context.temp_allocator)
    testing.expect(t,read==nil && string(file)=="preserved")
}

// Under its reserve the disk takes no upload or cache output, which
// who asked and the server's log are told; all else goes on, and so do uploads
// once there is room again.
@(test)
a_disk_at_its_reserve_stops_what_fills_it_alone :: proc(t:^testing.T) {
    Said :: struct {lock:sync.Mutex,times:int}
    said:Said
    sv:Server
    folder:=base.test_folder(t,"kai-disk")
    {
        context.logger={procedure=proc(data:rawptr,level:runtime.Logger_Level,text:string,
                                       options:runtime.Logger_Options,location:=#caller_location) {
            s:=(^Said)(data)
            sync.mutex_guard(&s.lock)
            if level==.Warning && strings.contains(text,"--disk-reserve") {s.times+=1}
        },data=&said,lowest_level=.Debug}
        why,ok:=server_start(&sv,{root=rig_root(folder),host="127.0.0.1",port=-1,open=true,
            cache_quota=CACHE_QUOTA})
        if !ok {log.panicf("the server starts: %s",why)}
    }
    defer server_stop(&sv)
    a:Machine
    if !machine_open(t,&a,rig_name(&sv),folder,"admin") {return}
    defer machine_close(&a)
    team,repo,_:=rig_team(t,&a)
    one:=rig_commit(t,&a.s,&a.identity,{{"readme","one"}})
    testing.expect_value(t,remote.push_head(&a.l,&a.s,repo,one,nil),kai.Error.None)
    output,_:=store.put(&a.s,{1,2,3})
    store.commit(&a.s)
    chunks:=make([dynamic]store.Hash,context.temp_allocator)
    kai.object_chunks(&a.s,output,kai.scratch_make(),nil,&chunks)
    held,later:=store.Hash{0=1},store.Hash{0=2}
    testing.expect_value(t,remote.put(&a.l,&a.s,kai.CACHE,chunks[:],cache=team),kai.Error.None)
    _,ce:=remote.cache_put(&a.l,team,held,output)
    testing.expect_value(t,ce,kai.Error.None)
    two:=rig_commit(t,&a.s,&a.identity,{{"readme","two"}},{one})

    free,known:=base.disk_free(folder)
    testing.expect(t,known && free>0)
    sv.options.disk_reserve=max(i64)
    refused :: proc(t:^testing.T,l:^remote.Session,e:kai.Error,loc:=#caller_location) {
        testing.expectf(t,e==.No_Space && l.refusal==.Full && strings.contains(l.why,"disk"),
                        "%v %v %s",e,l.refusal,l.why,loc=loc)
    }
    refused(t,&a.l,remote.push(&a.l,&a.s,repo,two,{one}))
    refused(t,&a.l,remote.put(&a.l,&a.s,repo,rig_chunks(t,&a.s,two)))
    refused(t,&a.l,remote.put(&a.l,&a.s,kai.CACHE,chunks[:],cache=team))
    _,ce=remote.cache_put(&a.l,team,later,output)
    refused(t,&a.l,ce)
    sync.mutex_lock(&said.lock)
    testing.expect_value(t,said.times,1)
    sync.mutex_unlock(&said.lock)

    outputs:[1]store.Hash
    testing.expect(t,remote.cache_get(&a.l,team,{held},outputs[:])==.None && outputs[0]==output)
    _,me:=remote.branch_move(&a.l,repo,"main",{},one)
    testing.expect_value(t,me,kai.Error.None)
    dest:=fmt.tprintf("%s/export",folder)
    os.make_directory(dest)
    exported:kai.Tree_Export
    defer kai.export_free(&exported)
    testing.expect_value(t,remote.export_revision(&a.l,&a.s,repo,one,dest,nil,&exported),kai.Error.None)
    testing.expect_value(t,remote.lock_set(&a.l,repo,"new.png",{}),kai.Error.None)
    testing.expect_value(t,remote.team_member_set(&a.l,team,{kai.random_id(kai.Principal_Id),.Reader}),kai.Error.None)
    spare:=kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.repo_create(&a.l,{owner=test_owner(team),id=spare,name="spare"}),kai.Error.None)
    testing.expect_value(t,remote.repo_delete(&a.l,spare),kai.Error.None)
    removed,pe:=remote.cache_purge(&a.l,team,0)
    testing.expect(t,pe==.None && removed==1)
    testing.expect_value(t,server_sweep(&sv).incomplete,0)

    sv.options.disk_reserve=1
    testing.expect_value(t,remote.push_head(&a.l,&a.s,repo,two,{one}),kai.Error.None)
}

@(test)
host_plan_limits_follow_the_owner :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-plan")
    sv:Server
    team:=kai.random_id(kai.Team_Id)
    plan:=Extension{data=&team,quota=proc(data:rawptr,id:[16]u8) -> (i64,i64) {
        if id==([16]u8)((^kai.Team_Id)(data)^) {return 512,2048}
        return 0,-1
    }}
    if !rig_start(t,&sv,folder,{extension=plan}) {return}
    defer server_stop(&sv)
    a:Machine
    if !machine_open(t,&a,rig_name(&sv),folder,"admin") {return}
    defer machine_close(&a)
    testing.expect_value(t,test_team(&a.l,team,"studio","Ana","PC",{}),kai.Error.None)
    usage,ue:=remote.team_usage(&a.l,team)
    testing.expect(t,ue==.None && usage.repo_limit==512 && usage.cache_limit==2048)
    user:=test_user(&a.l)
    _,denied:=team_room(&sv,kai.Team_Id(user),.Repos)
    testing.expect_value(t,denied,kai.Refusal.Full)
    room,accepted:=team_room(&sv,team,.Repos)
    testing.expect(t,accepted==.None && room==512)
}
