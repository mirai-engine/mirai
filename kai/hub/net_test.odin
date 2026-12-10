package hub

import "core:fmt"
import "core:log"
import "core:net"
import "core:strings"
import "core:sync"
import "core:testing"
import "mirai:kai"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:store"

// A server that listens on :: takes machines over IPv6 and over IPv4 alike:
// one names it [::1]:port#key, pushes and publishes; another reaches it at
// 127.0.0.1, and the server sees each at the address of its own family.
@(test)
client_connects_over_ipv6_loopback :: proc(t:^testing.T) {
    // What this proves needs a machine with IPv6; one with it off says so and proves nothing.
    probe,pe:=net.listen_tcp({net.IP6_Loopback,0})
    if pe!=nil {
        log.warnf("this machine has no IPv6 loopback (%v): the test proves nothing here",pe)
        return
    }
    net.close(probe)
    folder:=base.test_folder(t,"kai-ipv6")
    sv:Server
    why,started:=server_start(&sv,{root=strings.concatenate({folder,"/server"},context.temp_allocator),host="::",port=-1,open=true})
    if !testing.expectf(t,started,"the server listens on ::: %s",why) {return}
    defer server_stop(&sv)
    s,se:=store.open(strings.concatenate({folder,"/machine"},context.temp_allocator))
    if !testing.expect_value(t,se,store.Error.None) {return}
    defer store.close(&s)
    six,four:remote.Session
    identity:=kai.identity_make()
    if !testing.expect_value(t,remote.session_open(&six,server_name(&sv,fmt.tprintf("[::1]:%d",sv.port)),identity),kai.Error.None) {return}
    defer remote.session_close(&six)
    testing.expect(t,kai.ip_loopback(kai.conn_local(six.c)) && kai.address_of(kai.conn_local(six.c))==net.Address(net.IP6_Loopback),"the machine reaches the server from ::1")
    org:=kai.random_id(kai.Org_Id)
    repo:=kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.org_create(&six,org,"studio","ana","desk",{}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&six,org,{id=repo,name="game"}),kai.Error.None)
    address,_:=store.put(&s,transmute([]u8)string("over the new network"))
    tree,_:=kai.tree_build(&s,{{path="a.txt",kind=.File,address=address,size=20}})
    c:=kai.Change{id=kai.random_id(kai.Change_Id),tree=tree,author=identity.key,created=1,written=1,description="work"}
    revision,ce:=kai.change_put(&s,&c,&identity)
    testing.expect_value(t,ce,kai.Error.None)
    store.commit(&s)
    testing.expect_value(t,remote.push_head(&six,&s,org,repo,revision,nil),kai.Error.None)
    m,me:=remote.bookmark_move(&six,org,repo,"main",{},revision)
    testing.expect(t,me==.None && m.held==revision,"main is published over IPv6")
    // Watching, the machine says where a member meets it: an address of 16 bytes.
    testing.expect_value(t,remote.watch(&six,org),kai.Error.None)
    testing.expect_value(t,remote.holds(&six,org,repo,revision),kai.Error.None)

    if !testing.expect_value(t,remote.session_open(&four,server_name(&sv,fmt.tprintf("127.0.0.1:%d",sv.port)),kai.identity_make()),kai.Error.None) {return}
    defer remote.session_close(&four)
    testing.expect_value(t,remote.org_create(&four,kai.random_id(kai.Org_Id),"other","bo","mac",{}),kai.Error.None)
    sync.mutex_lock(&sv.lock)
    seen:=make([dynamic]net.Address,context.temp_allocator)
    held:kai.Ip
    for x in sv.slots {
        if !x.open || x.c==nil {continue}
        append(&seen,x.address)
        if x.watching {held=x.meet_ip}
    }
    sync.mutex_unlock(&sv.lock)
    testing.expectf(t,len(seen)==2 && (seen[0]==net.Address(net.IP6_Loopback) && seen[1]==net.Address(net.IP4_Loopback) || seen[1]==net.Address(net.IP6_Loopback) && seen[0]==net.Address(net.IP4_Loopback)),"each machine is seen at its own family's address: %v",seen)
    testing.expect(t,held==kai.Ip{15=1},"the server keeps where the machine of IPv6 meets members")
}
