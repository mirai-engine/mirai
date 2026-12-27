package hub

import "core:testing"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:std/base"

// A machine that builds records what it built of a commit with the token it
// has for the cache, one that deploys finds it with a token that reads, and
// nobody finds it once its time is over or its repository gone.
@(test)
a_build_is_found_by_its_commit :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-artifacts")
    sv:Server
    if !rig_start(t,&sv,folder) {return}
    defer server_stop(&sv)
    a,builder,deployer:Machine
    if !machine_open(t,&a,rig_name(&sv),folder,"a") {return}
    defer machine_close(&a)
    if !machine_open(t,&builder,rig_name(&sv),folder,"b") {return}
    defer machine_close(&builder)
    if !machine_open(t,&deployer,rig_name(&sv),folder,"c") {return}
    defer machine_close(&deployer)
    team,repo,_:=rig_team(t,&a)
    first:=rig_commit(t,&a.s,&a.identity,{{"a.txt","one"}})
    second:=rig_commit(t,&a.s,&a.identity,{{"a.txt","two"}},{first})
    _,pe:=remote.publish(&a.l,&a.s,repo,"main",{},second,nil)
    testing.expect_value(t,pe,kai.Error.None)
    for x in ([]struct {m:^Machine,scope:authority.Scope}{{&builder,.Cache_Write},{&deployer,.Read}}) {
        secret,te:=remote.token_make(&a.l,team,{x.scope},"machine",3600)
        testing.expect_value(t,te,kai.Error.None)
        _,ue:=remote.token_use(&x.m.l,team,secret)
        testing.expect_value(t,ue,kai.Error.None)
    }
    for revision,i in ([]kai.Revision{first,second}) {
        for platform in ([]string{"mac","linux"}) {
            r:=authority.Artifact_Record{commit=revision,platform=platform,label="release",digest={0=u8(i+1)},size=i64(i),keep_days=30}
            testing.expect_value(t,remote.artifact_set(&builder.l,repo,r),kai.Error.None)
        }
    }
    missing:=authority.Artifact_Record{commit={0=9},platform="mac",digest={0=1}}
    testing.expect_value(t,remote.artifact_set(&builder.l,repo,missing),kai.Error.Missing)
    for c in ([]struct {name:string,commit:kai.Revision,platform,label:string,found:int}{
        {"every one",{},"","",4},{"of a commit",first,"","",2},{"of a platform",{},"mac","",2},
        {"the one",second,"mac","release",1},{"of no label",first,"mac","debug",0},
    }) {
        found,e:=remote.artifact_list(&deployer.l,repo,c.commit,c.platform,c.label)
        testing.expectf(t,e==.None && len(found)==c.found,"%s: %v %v",c.name,e,found)
        if c.found==1 && len(found)==1 {
            x:=found[0]
            testing.expect(t,x.digest=={0=2} && x.size==1 && x.keep_days==30 && x.created_at>0)
            testing.expect(t,x.by==builder.identity.key && x.label=="release")
        }
    }
    dropped,de:=remote.artifact_drop(&a.l,repo,first,"linux")
    testing.expect(t,de==.None && dropped==1)
    // A sweep after their time ends the rest, and the server says so.
    stats,se:=remote.sweep_stats(&a.l,team)
    testing.expect(t,se==.None && stats=={},"no sweep yet")
    at:=time.time_add(time.now(),31*24*time.Hour)
    swept:=server_sweep(&sv,at)
    testing.expectf(t,swept.artifacts==3 && swept.live>0 && swept.reason==.None && swept.duration>0,"%v",swept)
    stats,se=remote.sweep_stats(&a.l,team)
    testing.expect(t,se==.None && i64(stats.at)==at._nsec && stats.artifacts==3 && i64(stats.live)==swept.live && stats.stores==u32le(swept.stores) && stats.duration>0)
    found,le:=remote.artifact_list(&a.l,repo)
    testing.expect(t,le==.None && len(found)==0)
    testing.expect_value(t,remote.artifact_set(&a.l,repo,{commit=second,platform="mac",digest={0=1}}),kai.Error.None)
    testing.expect_value(t,remote.repo_delete(&a.l,repo),kai.Error.None)
    server_sweep(&sv)
    kept,ke:=authority.artifacts_kept(sv.backing,repo)
    testing.expect(t,ke==.None && len(kept.records)==0,"the records went with the repository")
}

// A sweep says what it freed, and why it left what it did.
@(test)
a_sweep_says_what_it_did :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-sweep-says")
    sv:Server
    if !rig_start(t,&sv,folder,{sweep_reclaim=true}) {return}
    defer server_stop(&sv)
    a:Machine
    if !machine_open(t,&a,rig_name(&sv),folder,"a") {return}
    defer machine_close(&a)
    team,repo,_:=rig_team(t,&a)
    kept:=rig_commit(t,&a.s,&a.identity,{{"kept.bin",rig_noise(70_000)}})
    lost:=rig_commit(t,&a.s,&a.identity,{{"lost.bin",rig_noise(300_000)}})
    _,pe:=remote.publish(&a.l,&a.s,repo,"main",{},kept,nil)
    testing.expect_value(t,pe,kai.Error.None)
    testing.expect_value(t,remote.push_head(&a.l,&a.s,repo,lost,nil),kai.Error.None)
    _,he:=remote.head_retire(&a.l,repo,{lost})
    testing.expect_value(t,he,kai.Error.None)
    server_sweep(&sv)
    stats,e:=remote.sweep_stats(&a.l,team)
    testing.expectf(t,e==.None && stats.freed>=300_000 && stats.freed<400_000 && stats.live>=70_000 && stats.live<100_000 &&
                    stats.compacted>0 && stats.stores==1 && stats.incomplete==0 && stats.reason==.None,"%v",stats)
}
