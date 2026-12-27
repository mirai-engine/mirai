package hub

import "core:fmt"
import "core:net"
import "core:sync"
import "core:testing"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:store"
import "mirai:transport"

@(test)
ddc_introductions_prefer_local_addresses :: proc(t:^testing.T) {
    public:=net.IP4_Address{192,0,2,1}
    other:=net.IP4_Address{192,0,2,2}
    team:=authority.Team{id={0=1},members=make([dynamic]authority.Team_Member,context.temp_allocator)}
    sv:=Server{slots=make([]Slot,3,context.temp_allocator),
               ddc_peers=make(map[int]DDC_Peer,context.temp_allocator)}
    if !testing.expect(t,folder_init(&sv.folder,rig_root(base.test_folder(t,"ddc-lan")),context.allocator)) {return}
    defer folder_destroy(&sv.folder)
    sv.backing=folder_backing(&sv.folder)
    se:=Caller{sv=&sv,c=&kai.Conn{remote={public,7000},node={0=9}},key={0=3}}
    ask:=DDC_Peer{toolchain={0=1}}
    sv.link.meets=make(map[[2]transport.Key]transport.Introduction_Right,context.temp_allocator)
    for &x,i in sv.slots {
        key:=kai.Key{0=u8(i+1)}
        user:=kai.Principal_Id{0=key[0]}
        testing.expect_value(t,authority.user_create(sv.backing,user,fmt.tprintf("user%d",i),"Name",{key=key,name="pc"}),authority.Error.None)
        append(&team.members,authority.Team_Member{user=user,role=.Writer})
        x={open=true,watching=true,watch_team=team.id,outbox=new(Outbox,context.temp_allocator),
           c=new(kai.Conn,context.temp_allocator)}
        x.c.peer,x.c.node=key,{0=u8(11+i)}
        x.c.remote={i==0?other:public,7001+i}
        sv.ddc_peers[i]={toolchain=ask.toolchain}
    }
    for tc in ([]struct{wan:bool,count:int}{{false,1},{true,2}}) {
        out:[kai.SOURCES_MAX]kai.Cache_Source
        n:=ddc_sources(&se,&team,ask,tc.wan,&out)
        testing.expect_value(t,n,tc.count)
        testing.expect_value(t,out[0],kai.Cache_Source{{{0=2},{0=12}},1})
        testing.expect_value(t,sv.link.meets[{{0=9},{0=12}}],transport.Introduction_Right.Direct)
        if tc.wan {
            testing.expect_value(t,out[1],kai.Cache_Source{{{0=1},{0=11}},0})
        } else {testing.expect_value(t,sv.slots[0].outbox.used,0)}
        testing.expect_value(t,sv.slots[2].outbox.used,0)
    }
}

@(test)
ddc_producers_need_a_live_authorized_watch :: proc(t:^testing.T) {
    sv:Server
    if !rig_start(t,&sv,base.test_folder(t,"ddc-auth")) {return}
    defer server_stop(&sv)
    a,b:remote.Session
    for l in ([2]^remote.Session{&a,&b}) {
        if !testing.expect_value(t,remote.session_open_guest(l,rig_name(&sv)),kai.Error.None) {return}
    }
    defer remote.session_close(&a)
    defer remote.session_close(&b)
    team:=kai.random_id(kai.Team_Id)
    tool:=store.Hash{0=1}
    testing.expect_value(t,test_team(&a,team,"Studio","Alice","A",sv.operator),kai.Error.None)
    testing.expect_value(t,remote.cache_holds(&a,team,tool),kai.Error.Unauthorized)
    testing.expect_value(t,remote.cache_holds(&b,team,tool),kai.Error.Unauthorized)
    repo:=kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.repo_create(&a,{id=repo,owner=test_owner(team),name="game"}),kai.Error.None)
    testing.expect_value(t,remote.watch_repo(&a,repo),kai.Error.None)
    testing.expect_value(t,remote.cache_holds(&a,team,tool),kai.Error.Unauthorized)
    out:[kai.SOURCES_MAX]kai.Cache_Source
    for role in ([3]kai.Role{.Reader,.Writer,.Reader}) {
        testing.expect_value(t,test_grant(&a,team,&b,role),kai.Error.None)
        if b.held==nil {testing.expect_value(t,remote.watch(&b,team),kai.Error.None)}
        if role==.Reader {
            sync.mutex_lock(&sv.lock)
            testing.expect_value(t,len(sv.ddc_peers),0)
            sync.mutex_unlock(&sv.lock)
        }
        testing.expect_value(t,remote.cache_holds(&b,team,tool),
                             role==.Reader?kai.Error.Unauthorized:kai.Error.None)
        n,err:=remote.cache_sources(&a,team,tool,false,&out)
        testing.expect_value(t,err,kai.Error.None)
        testing.expect_value(t,n,int(role==.Writer))
    }
    secret,te:=remote.token_make(&a,team,{.Cache_Write},"build",3600)
    testing.expect_value(t,te,kai.Error.None)
    _,ue:=remote.token_use(&b,team,secret)
    testing.expect_value(t,ue,kai.Error.None)
    for scope in ([3]store.Hash{tool,{},tool}) {
        testing.expect_value(t,remote.cache_holds(&b,team,scope),kai.Error.None)
        n,err:=remote.cache_sources(&a,team,tool,false,&out)
        testing.expect_value(t,err,kai.Error.None)
        testing.expect_value(t,n,int(scope!={}))
    }
    testing.expect_value(t,remote.token_drop(&a,team,authority.secret_hash(secret)),kai.Error.None)
    testing.expect_value(t,remote.cache_holds(&b,team,tool),kai.Error.Unauthorized)
    sync.mutex_lock(&sv.lock)
    testing.expect_value(t,len(sv.ddc_peers),0)
    sync.mutex_unlock(&sv.lock)
}
