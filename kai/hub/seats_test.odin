package hub

import "core:fmt"
import "core:log"
import "core:os"
import "core:strconv"
import "core:sync"
import "core:testing"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:std/base"

// What many watchers cost the server, said when KAI_SEATS=<count> asks: each
// is a device of a team that watches it, so it holds a member's seat, a
// thread for its connection and one more for what it is told. The process
// holds both ends of every connection: what a seat costs the server is at
// most what this says.
@(test)
many_watchers_say_what_a_seat_costs :: proc(t:^testing.T) {
    asked,_:=os.lookup_env("KAI_SEATS",context.temp_allocator)
    count,_:=strconv.parse_int(asked)
    if count<=0 {return}
    folder:=base.test_folder(t,"kai-server-seats")
    sv:Server
    why,started:=server_start(&sv,{
        root=fmt.tprintf("%s/server",folder),host="127.0.0.1",port=-1,open=true,
        connections=count+8,guests=count,guests_per_address=count,
    })
    if !testing.expectf(t,started,"the server starts: %s",why) {return}
    defer server_stop(&sv)
    // Outlives the temp allocator, emptied after each watcher.
    server:=server_name(&sv,fmt.tprintf("127.0.0.1:%d",sv.port),context.allocator)
    defer delete(server)
    watchers:=make([]remote.Session,count)
    defer delete(watchers)
    defer for &l in watchers {remote.session_close(&l)}
    before:=base.process_memory()
    seated:=0
    // A team holds so many devices: the first of each TEAM makes it and invites the rest.
    TEAM :: 1024
    team:kai.Team_Id
    for &l,i in watchers {
        oe:=remote.session_open(&l,server,kai.identity_make())
        je:=oe
        if oe==.None && i%TEAM==0 {
            team=kai.random_id(kai.Team_Id)
            je=test_team(&l,team,fmt.tprintf("studio-%d",i/TEAM),"ana","desk",{})
        } else if oe==.None {
            secret:string
            if secret,je=remote.invite_make(&watchers[i-i%TEAM],test_scope(team),.Reader,3600,1,"guest");je==.None {
                _,je=remote.invite_redeem(&l,secret,test_handle(&l),"guest","laptop")
            }
        }
        we:=je==.None?remote.watch(&l,team):je
        if !testing.expectf(t,we==.None,"watcher %d: opens %v, joins %v, watches %v (%s)",i,oe,je,we,l.why) {break}
        seated+=1
        free_all(context.temp_allocator)
    }
    held:=base.process_memory()
    testing.expectf(t,seated==count,"%d of %d watchers hold a seat",seated,count)
    if seated==0 {return}
    resident,private:=held.resident-min(held.resident,before.resident),held.private-min(held.private,before.private)
    log.infof("%d watchers, %d threads of the server: resident +%d KiB (%d a watcher), private +%d KiB (%d a watcher), both ends counted",
        seated,2*seated,resident>>10,resident>>10/u64(seated),private>>10,private>>10/u64(seated))
}

// One account takes its share of the account seats and no more, and watches leave
// some, in all and of each account, for who only asks.
@(test)
account_seats_are_shared_and_never_all_watch :: proc(t:^testing.T) {
    WATCH :: kai.Msg(kai.MSG_EXTENSION)
    ASK :: kai.Msg(kai.MSG_EXTENSION+1)
    owners:[3]kai.Identity
    for &x in owners {x=kai.identity_make()}
    sv:Server
    // Of 16 seats 14 watch, and of the 8 of an account 7.
    if !rig_start(t,&sv,base.test_folder(t,"account-seats"),{connections=1,guests=1,account_seats=16,
        accounts_per_user=8,extension={
        open=proc(data:rawptr,sv:^Server) -> string {
            sv.options.accounts=true
            return ""
        },
        request=proc(data:rawptr,se:^Caller,kind:kai.Msg,id:u32,r:^kai.Reader) -> bool {
            if kind!=WATCH {return answer(se,id)}
            user:=authority.user_of(se.sv.backing,se.key)
            sync.mutex_lock(&se.sv.lock)
            e:=account_watch(se,id,user)
            sync.mutex_unlock(&se.sv.lock)
            return settle(se,id,e)
        },
    }}) {return}
    defer server_stop(&sv)
    for x,i in owners {
        testing.expect_value(t,authority.user_create(sv.backing,{0=u8(i+1)},fmt.tprintf("owner%d",i),"Name",{key=x.key,name="pc"}),authority.Error.None)
    }
    sessions:[18]remote.Session
    defer for &l in sessions {remote.session_close(&l)}
    open :: proc(t:^testing.T,sv:^Server,l:^remote.Session,owner:kai.Identity,seated:=true,loc:=#caller_location) {
        testing.expect_value(t,remote.session_open(l,rig_name(sv),owner),kai.Error.None,loc=loc)
        _,e:=remote.call(l,ASK,nil)
        testing.expect_value(t,e,seated?kai.Error.None:.Unreachable,loc=loc)
    }
    // A connection refused the watch still asks.
    watch :: proc(t:^testing.T,l:^remote.Session,seated:bool,loc:=#caller_location) {
        e:=remote.watch_extension(l,WATCH)
        testing.expect_value(t,e,seated?kai.Error.None:.Unreachable,loc=loc)
        testing.expect_value(t,l.refusal,seated?kai.Refusal.None:.Busy,loc=loc)
        _,e=remote.call(l,ASK,nil)
        testing.expect_value(t,e,kai.Error.None,loc=loc)
    }
    for i in 0..<8 {
        open(t,&sv,&sessions[i],owners[0])
        watch(t,&sessions[i],i<7)
    }
    // Past its share an account takes the one ordinary seat, as any member, and no more.
    open(t,&sv,&sessions[8],owners[0])
    open(t,&sv,&sessions[17],owners[0],false)
    remote.session_close(&sessions[8])
    for left:=true;left; {
        time.sleep(time.Millisecond)
        left=false
        sync.mutex_lock(&sv.lock)
        for x in sv.slots {left||=x.c!=nil && x.account=={}}
        sync.mutex_unlock(&sv.lock)
    }
    for i in 9..<16 {
        open(t,&sv,&sessions[i],owners[1])
        watch(t,&sessions[i],true)
    }
    last:=&sessions[16]
    open(t,&sv,last,owners[2])
    watch(t,last,false)
    // A member watches its team from an ordinary seat instead, while there is one.
    team:=kai.random_id(kai.Team_Id)
    testing.expect_value(t,test_team(last,team,"studio","ana","desk",{}),kai.Error.None)
    testing.expect_value(t,remote.watch(last,team),kai.Error.None)
    open(t,&sv,&sessions[8],owners[2])
    testing.expect_value(t,remote.watch(&sessions[8],team),kai.Error.Unreachable)
    testing.expect_value(t,sessions[8].refusal,kai.Refusal.Busy)
}

// A server of its own has no account seats: they are for who asks for them.
@(test)
account_seats_are_asked_for :: proc(t:^testing.T) {
    for accounts in ([2]bool{false,true}) {
        sv:Server
        if !rig_start(t,&sv,base.test_folder(t,accounts?"seats-on":"seats-off"),{accounts=accounts,account_seats=accounts?0:9}) {return}
        testing.expect_value(t,len(sv.slots),accounts?SERVER_CONNECTIONS+ACCOUNT_SEATS:SERVER_CONNECTIONS)
        server_stop(&sv)
    }
}
