package hub

import "core:crypto"
import "core:fmt"
import "core:strings"
import "core:testing"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:store"

// An open server limits new accounts per address. Personal repos share the owner quota.
@(test)
open_server_bounds_accounts_and_personal_storage :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-server-open")
    options:=Server_Options{root=strings.concatenate({folder,"/server"},context.temp_allocator),host="127.0.0.1",port=-1,open=true,
        quota=256<<10,guests=SERVER_CONNECTIONS,guests_per_address=SERVER_CONNECTIONS}
    sv:Server
    if why,ok:=server_start(&sv,options);!testing.expectf(t,ok,"the server starts: %s",why) {return}
    running:=true
    defer if running {server_stop(&sv)}
    server:=server_name(&sv,fmt.tprintf("127.0.0.1:%d",sv.port))
    Device :: struct {l:remote.Session,identity:kai.Identity,user:kai.Principal_Id}
    devices:[5]Device
    for &d in devices {
        d.identity=kai.identity_make()
        testing.expect_value(t,remote.session_open(&d.l,server,d.identity),kai.Error.None)
    }
    defer for &d in devices {remote.session_close(&d.l)}
    for &d,i in devices[:3] {
        user,e:=remote.user_register(&d.l,fmt.tprintf("person%d",i),"Name","pc")
        testing.expect_value(t,e,kai.Error.None)
        d.user=user.user
    }
    _,denied:=remote.user_register(&devices[3].l,"four","Four","pc")
    testing.expect_value(t,denied,kai.Error.No_Space)
    testing.expect(t,strings.contains(devices[3].l.why,"today"))
    user,registered:=remote.user_register(&devices[3].l,"four","Four","pc",sv.operator)
    testing.expect_value(t,registered,kai.Error.None)
    devices[3].user=user.user

    s,se:=store.open(strings.concatenate({folder,"/machine"},context.temp_allocator))
    if !testing.expect_value(t,se,store.Error.None) {return}
    defer store.close(&s)
    bytes:=make([]u8,512<<10,context.temp_allocator)
    crypto.rand_bytes(bytes)
    for at in ([2]int{0,3}) {
        d:=&devices[at]
        repo:=kai.random_id(kai.Repo_Id)
        testing.expect_value(t,remote.repo_create(&d.l,{owner=authority.user_owner(d.user),id=repo,name="game"}),kai.Error.None)
        file,_:=store.put(&s,bytes)
        tree,_:=kai.tree_build(&s,{{path="big.bin",kind=.File,address=file,size=u64(len(bytes))}})
        commit:=kai.Commit{id=kai.random_id(kai.Commit_Id),tree=tree,author=d.identity.key,created=1,written=1,description="work"}
        revision,_:=kai.commit_put(&s,&commit,&d.identity)
        store.commit(&s)
        e:=remote.push_head(&d.l,&s,repo,revision,nil)
        testing.expectf(t,e==.No_Space,"device %d pushes %d KiB: %v",at,len(bytes)>>10,e)
    }

    _,denied=remote.user_register(&devices[4].l,"five","Five","pc")
    testing.expect_value(t,denied,kai.Error.No_Space)
    for &x in sv.open.made {x.at-=DAY_NS}
    _,registered=remote.user_register(&devices[4].l,"five","Five","pc")
    testing.expect_value(t,registered,kai.Error.None)

    key:=sv.identity.key
    server_stop(&sv)
    running=false
    if why,ok:=server_start(&sv,options);!testing.expectf(t,ok,"the server starts again: %s",why) {return}
    running=true
    testing.expect_value(t,sv.identity.key,key)
    server=rig_name(&sv)
    remote.session_close(&devices[0].l)
    testing.expect_value(t,remote.session_open(&devices[0].l,server,devices[0].identity),kai.Error.None)
    account,read:=remote.user_read(&devices[0].l)
    testing.expect(t,read==.None && account.user.id==devices[0].user && len(account.repos)==1 && len(account.teams)==0)
}
