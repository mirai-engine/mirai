package hub

import "core:fmt"
import "core:log"
import "core:os"
import "core:strconv"
import "core:testing"
import "mirai:kai"
import "mirai:kai/remote"
import "mirai:std/base"

// What many watchers cost the server, said when KAI_SEATS=<count> asks: each
// is a device of an org that watches it, so it holds a member's seat, a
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
    // An org holds so many devices: the first of each ORG makes it and invites the rest.
    ORG :: 1024
    org:kai.Org_Id
    for &l,i in watchers {
        oe:=remote.session_open(&l,server,kai.identity_make())
        je:=oe
        if oe==.None && i%ORG==0 {
            org=kai.random_id(kai.Org_Id)
            je=remote.org_create(&l,org,fmt.tprintf("studio-%d",i/ORG),"ana","desk",{})
        } else if oe==.None {
            secret:[32]u8
            if secret,je=remote.invite_make(&watchers[i-i%ORG],org,.Reader,"guest",3600);je==.None {
                _,je=remote.invite_redeem(&l,org,secret,"guest","laptop")
            }
        }
        we:=je==.None?remote.watch(&l,org):je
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
