package hub

import "core:fmt"
import "core:net"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:std/base"

// A device that commits, backs up and abandons more lines than the server
// keeps of it goes on backing up, publishes at any time, with a head or with
// none, and can list and end what it left.
@(test)
abandoned_backups_never_stop_a_backup_or_a_publish :: proc(t:^testing.T) {
    CYCLES :: authority.HEADS_DEVICE_MAX+6
    folder:=base.test_folder(t,"kai-heads-cycles")
    sv:Server
    if !rig_start(t,&sv,folder) {return}
    running:=true
    defer if running {server_stop(&sv)}
    a,b:Machine
    if !machine_open(t,&a,rig_name(&sv),folder,"a") {return}
    defer machine_close(&a)
    if !machine_open(t,&b,rig_name(&sv),folder,"b") {return}
    defer machine_close(&b)
    team,repo,_:=rig_team(t,&a)
    testing.expect_value(t,test_grant(&a.l,team,&b.l,.Writer),kai.Error.None)
    other:=rig_commit(t,&b.s,&b.identity,{{"b.txt","another device's"}})
    testing.expect_value(t,remote.push_head(&b.l,&b.s,repo,other,nil),kai.Error.None)
    lines:[CYCLES]kai.Revision
    for &line,i in lines {
        line=rig_commit(t,&a.s,&a.identity,{{"a.txt",fmt.tprintf("line %d",i)}})
        e:=remote.push_head(&a.l,&a.s,repo,line,nil)
        testing.expectf(t,e==.None,"backup %d: %v %s",i,e,a.l.why)
    }
    heads,le:=remote.heads_list(&a.l,repo)
    testing.expect(t,le==.None && len(heads)==authority.HEADS_DEVICE_MAX)
    for h,i in heads {testing.expect_value(t,h.target,lines[i+CYCLES-authority.HEADS_DEVICE_MAX])}

    // At the bound: a publish that backs up first, then one that does not.
    main:kai.Revision
    for i in 0..<2 {
        next:=rig_commit(t,&a.s,&a.identity,{{"main.txt",fmt.tprintf("%d",i)}},main=={}?{}:{main})
        m:remote.Moved
        e:kai.Error
        if i==0 {
            testing.expect_value(t,remote.push_head(&a.l,&a.s,repo,next,nil),kai.Error.None)
            m,e=remote.branch_move(&a.l,repo,"main",main,next)
        } else {
            m,e=remote.publish(&a.l,&a.s,repo,"main",main,next,{main})
        }
        testing.expectf(t,e==.None && m.held==next,"publish %d: %v %s",i,e,a.l.why)
        main=next
    }
    heads,_=remote.heads_list(&a.l,repo)
    testing.expect_value(t,len(heads),authority.HEADS_DEVICE_MAX)
    going:=make([]kai.Revision,len(heads),context.temp_allocator)
    for h,i in heads {going[i]=h.target}
    _,denied:=remote.head_retire(&b.l,repo,going,a.identity.key)
    testing.expect_value(t,denied,kai.Error.Unauthorized)
    retired,re:=remote.head_retire(&a.l,repo,going)
    testing.expect(t,re==.None && retired==len(going))
    heads,_=remote.heads_list(&a.l,repo)
    testing.expect_value(t,len(heads),0)
    heads,_=remote.heads_list(&a.l,repo,b.identity.key)
    testing.expect(t,len(heads)==1 && heads[0].target==other,"another device's stays")
    retired,re=remote.head_retire(&a.l,repo,{other},b.identity.key)
    testing.expect(t,re==.None && retired==1,"an admin ends another device's")
    server_stop(&sv)
    running=false
    verify_clean(t,folder)
}

// The server itself keeps a branch that alone holds work from being removed,
// whatever client asks, and a protected one from everything but an admin.
@(test)
a_server_removes_no_branch_that_alone_holds_work :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-branch-remove")
    sv:Server
    if !rig_start(t,&sv,folder) {return}
    defer server_stop(&sv)
    a,b:Machine
    if !machine_open(t,&a,rig_name(&sv),folder,"a") {return}
    defer machine_close(&a)
    if !machine_open(t,&b,rig_name(&sv),folder,"b") {return}
    defer machine_close(&b)
    team,repo,_:=rig_team(t,&a)
    testing.expect_value(t,test_grant(&a.l,team,&b.l,.Writer),kai.Error.None)
    first:=rig_commit(t,&a.s,&a.identity,{{"a.txt","1"}})
    second:=rig_commit(t,&a.s,&a.identity,{{"a.txt","2"}},{first})
    third:=rig_commit(t,&a.s,&a.identity,{{"a.txt","3"}},{second})
    apart:=rig_commit(t,&a.s,&a.identity,{{"a.txt","1"},{"b.txt","work"}},{first})
    move :: proc(t:^testing.T,a:^Machine,team:kai.Team_Id,repo:kai.Repo_Id,name:string,expect,next:kai.Revision,loc:=#caller_location) {
        m,e:=remote.publish(&a.l,&a.s,repo,name,expect,next,nil)
        testing.expect(t,e==.None && m.held==next,"the branch moves",loc=loc)
    }
    move(t,&a,team,repo,"early",{},first)
    _,e:=remote.branch_move(&a.l,repo,"early",first,{})
    testing.expect_value(t,e,kai.Error.Stale) // with no main nothing else holds it
    move(t,&a,team,repo,"main",{},second)
    for x in ([][2]string{{"merged",""},{"release","protected"},{"apart",""}}) {
        move(t,&a,team,repo,x[0],{},x[0]=="apart"?apart:first)
        if x[1]!="" {
            testing.expect_value(t,remote.branch_protect(&b.l,repo,x[0]),kai.Error.Unauthorized)
            testing.expect_value(t,remote.branch_protect(&a.l,repo,x[0]),kai.Error.None)
        }
    }
    for x in ([]struct{name:string,at:kai.Revision,force:bool,error:kai.Error,said:string}{
        {"apart",apart,false,.Stale,"main does not hold"},
        {"apart",apart,true,.None,""},
        {"merged",first,false,.None,""},
        {"early",first,false,.None,""},
        {"release",first,false,.Unauthorized,"protected"},
        {"release",first,true,.Unauthorized,"protected"},
    }) {
        m,me:=remote.branch_move(&b.l,repo,x.name,x.at,{},x.force)
        testing.expectf(t,me==x.error && m.held=={} && strings.contains(b.l.why,x.said),"%v: %v %s",x,me,b.l.why)
    }
    // main takes both in as it moves over a merge of them: the protected stays.
    move(t,&a,team,repo,"release",first,second)
    move(t,&a,team,repo,"topic",{},third)
    fourth:=rig_commit(t,&a.s,&a.identity,{{"a.txt","4"}},{third})
    move(t,&a,team,repo,"release",second,third)
    move(t,&a,team,repo,"main",second,fourth)
    refs,_,re:=remote.refs_read(&b.l,repo)
    testing.expect_value(t,re,kai.Error.None)
    testing.expect_value(t,len(refs.branches),2)
    testing.expect_value(t,authority.refs_branch(&refs,"release"),third)
    for x in refs.branches {testing.expect_value(t,x.protected,x.name=="release")}
}

// One IPv6 line has a whole /64 of addresses: to the bounds of a server they
// are one, and two lines, or two IPv4 addresses, are not.
@(test)
an_ipv6_line_counts_as_one_address :: proc(t:^testing.T) {
    v6 :: proc(text:string) -> kai.Ip {return kai.ip_of(net.parse_address(text))}
    sv:Server
    sv.options.open=true
    sv.open.made=make([dynamic]Open_Made,context.temp_allocator)
    se:=Caller{sv=&sv,c=&kai.Conn{},key={0=1}}
    now:=time.now()._nsec
    for x in ([]struct{made:string,ask:string,allowed:bool}{
        {"2001:db8:1:2::1","2001:db8:1:2:ffff::9",false},
        {"2001:db8:1:2::1","2001:db8:1:3::1",true},
        {"192.0.2.1","192.0.2.1",false},
        {"192.0.2.1","192.0.2.2",true},
    }) {
        clear(&sv.open.made)
        for _ in 0..<OPEN_PER_ADDRESS_DAY {append(&sv.open.made,Open_Made{rate_ip(v6(x.made)),now})}
        se.c.remote.address=net.parse_address(x.ask)
        testing.expectf(t,(open_check(&se,now)=="")==x.allowed,"%v",x)
    }
}
