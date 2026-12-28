package hub

import "core:os"
import "core:testing"
import "core:strings"
import "core:sync"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:store"

@(test)
private_store_isolated :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-private-store")
    m:Mock_S3
    if !testing.expect(t,mock_start(&m)) {return}
    defer mock_stop(&m)
    m.client.cfg.public_endpoint=m.client.cfg.endpoint
    sv:Server
    if !rig_start(t,&sv,folder,{s3=m.client.cfg,sweep_reclaim=true}) {return}
    stopped:=false
    defer if !stopped {server_stop(&sv)}
    a,b:Machine
    if !machine_open(t,&a,rig_name(&sv),folder,"a") {return}
    defer machine_close(&a)
    if !machine_open(t,&b,rig_name(&sv),folder,"b") {return}
    defer machine_close(&b)
    team,repo,ok:=rig_team(t,&a)
    if !ok {return}
    testing.expect_value(t,remote.repo_update(&a.l,{owner=test_owner(team),id=repo,name="game",visibility=.Public}),kai.Error.None)
    main:=rig_commit(t,&a.s,&a.identity,{{".kaiprivate",".env\n"},{"readme",rig_noise(200_000)}})
    _,pe:=remote.publish(&a.l,&a.s,repo,"main",{},main,nil)
    if !testing.expect_value(t,pe,kai.Error.None) {return}
    path:=team_store_root(&sv,team,repo,true)
    testing.expect(t,!os.exists(path))
    text:="PRIVATE_VALUE=only members of this repo can see this\n"
    secret:=store.address_of_bytes(transmute([]u8)text)
    tip:=rig_commit(t,&a.s,&a.identity,{{".env",text},{"large",rig_noise(2<<20)}})
    // Anonymous reads and writes fail before even opening the store.
    denied :: proc(t:^testing.T,a,b:^Machine,repo:kai.Repo_Id,tip,secret:store.Hash) {
        refs,_,re:=remote.refs_read(&b.l,repo)
        testing.expect(t,re==.None && refs.private_overlay=={})
        testing.expect_value(t,remote.pull_graph(&b.l,&b.s,repo,tip,nil,private_store=true),kai.Error.Unauthorized)
        _,me:=remote.missing(&b.l,repo,{secret},private_store=true)
        testing.expect_value(t,me,kai.Error.Unauthorized)
        absent:=make([dynamic]store.Hash,context.temp_allocator)
        testing.expect_value(t,remote.get(&b.l,&b.s,repo,{secret},&absent,private_store=true),kai.Error.Unauthorized)
        testing.expect_value(t,remote.put(&b.l,&a.s,repo,{secret},private_store=true),kai.Error.Unauthorized)
        testing.expect_value(t,remote.put(&b.l,&a.s,repo,nil,private_store=true),kai.Error.Unauthorized)
        _,e:=remote.private_move(&b.l,repo,{},tip)
        testing.expect_value(t,e,kai.Error.Unauthorized)
        testing.expect(t,!store.chunk_here(&b.s,secret) && !store.chunk_here(&b.s,tip))
    }
    denied(t,&a,&b,repo,tip,secret)
    testing.expect(t,!os.exists(path))
    moved,e:=remote.private_publish(&a.l,&a.s,repo,{},tip)
    if !testing.expectf(t,e==.None && moved.held==tip,"private publish %v %v",e,moved) {return}
    testing.expect(t,os.is_dir(path))
    denied(t,&a,&b,repo,tip,secret)
    // A team read token gives no private access.
    token,te:=remote.token_make(&a.l,team,{.Read},"ci",3600)
    testing.expect_value(t,te,kai.Error.None)
    _,te=remote.token_use(&b.l,team,token)
    testing.expect_value(t,te,kai.Error.None)
    denied(t,&a,&b,repo,tip,secret)
    // Even the author's public RPCs cannot see the private chunks by address.
    absent:=make([dynamic]store.Hash,context.temp_allocator)
    testing.expect_value(t,remote.get(&a.l,&b.s,repo,{tip,secret},&absent),kai.Error.None)
    testing.expect_value(t,len(absent),2)
    testing.expect_value(t,remote.pull_graph(&a.l,&b.s,repo,tip,nil),kai.Error.Missing)
    testing.expect_value(t,test_grant(&a.l,team,&b.l,.Reader),kai.Error.None)
    refs,_,re:=remote.refs_read(&b.l,repo)
    testing.expect(t,re==.None && refs.private_overlay==tip)
    testing.expect_value(t,remote.private_fetch(&b.l,&b.s,repo,tip),kai.Error.None)
    testing.expect(t,store.chunk_here(&b.s,secret))
    _,e=remote.private_move(&b.l,repo,tip,main)
    testing.expect_value(t,e,kai.Error.Unauthorized)
    testing.expect_value(t,remote.put(&b.l,&a.s,repo,{secret},private_store=true),kai.Error.Unauthorized)
    missing,me:=remote.private_move(&a.l,repo,tip,main)
    testing.expect(t,me==.None && missing.lacking>0)
    unrelated:=rig_commit(t,&a.s,&a.identity,{{".env","unrelated"}})
    _,e=remote.private_publish(&a.l,&a.s,repo,tip,unrelated)
    testing.expect(t,e!=.None && a.l.refusal==.Diverged)
    stale,se:=remote.private_move(&a.l,repo,{},unrelated)
    testing.expect(t,se==.None && stale.held==tip)
    sealed,_,err:=server_packs(&sv,least=1)
    testing.expect(t,err==.None && sealed==1)
    k,_:=store_take(&sv,team,repo)
    if !testing.expect(t,k!=nil && k.overlay!=nil) {return}
    store_done(&sv,k)
    for chunk in rig_chunks(t,&a.s,tip) {
        testing.expect(t,!store.chunk_here(&k.s,chunk) && store.chunk_here(&k.overlay.s,chunk) && !store.chunk_here(&sv.pool.s,chunk))
    }
    sync.mutex_lock(&m.lock)
    for _,data in m.objects {testing.expect(t,!strings.contains(string(data),text))}
    sync.mutex_unlock(&m.lock)
    // End the upload lease with a successful fast-forward, then collect only the orphan.
    next:=rig_commit(t,&a.s,&a.identity,{{".env","rotated"}},{tip})
    _,e=remote.private_publish(&a.l,&a.s,repo,tip,next)
    testing.expect_value(t,e,kai.Error.None)
    swept:=server_sweep(&sv)
    testing.expect(t,swept.incomplete==0 && swept.stores>=2)
    testing.expect(t,store.chunk_here(&k.overlay.s,secret) && !store.chunk_here(&k.overlay.s,unrelated))
    held,_:=authority.refs_kept(sv.backing,repo)
    testing.expect_value(t,held.private_overlay,next)
    server_stop(&sv)
    stopped=true
    problems,why:=verify_text(folder,cfg=m.client.cfg)
    testing.expectf(t,problems==0,"%d problems: %s",problems,why)
    os.remove_all(path)
    problems,why=verify_text(folder,cfg=m.client.cfg)
    testing.expectf(t,problems>0 && strings.contains(why,"private"),"%d problems: %s",problems,why)
}
