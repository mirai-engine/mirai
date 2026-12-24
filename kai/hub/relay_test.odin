package hub

import "core:testing"
import "core:time"
import "mirai:kai"
import "mirai:kai/remote"
import "mirai:transport"

// One end of a live session as a program makes it: an endpoint of its own,
// that the server introduces to the other's.
@(private="file")
Live_End :: struct {
    udp:transport.Udp,
    inner:transport.Transport,
    server_port:u16,
    direct:bool, // else what it sends to anybody but the server is lost
    endpoint:transport.Endpoint,
    pair:transport.Key_Pair,
    claim:[transport.IDENTITY_BYTES]u8,
    allowed:transport.Key, // the node it lets in
    server,other:transport.Connection,
    ended:bool, // other did
    reached,got:int, // the server, and datagrams of the other end
    relayed:bool,
}

@(private="file")
live_end_open :: proc(t:^testing.T,x:^Live_End,sv:^Server,identity:kai.Identity,direct:bool) -> bool {
    if !testing.expect(t,transport.udp_open(&x.udp,transport.address_ip4(127,0,0,1,0))) {return false}
    x.inner,x.server_port,x.direct,x.pair=transport.udp_transport(&x.udp),u16(sv.port),direct,transport.key_pair()
    x.claim,_=transport.identity_sign(transport.Key(identity.seed),x.pair.public,kai.PROTOCOL)
    ok:=transport.endpoint_init(&x.endpoint,{
        transport={x,proc(data:rawptr,batch:[]transport.Datagram) {
            x:=(^Live_End)(data)
            for d,i in batch {
                if x.direct || d.address.port==x.server_port {x.inner.send(x.inner.data,batch[i:][:1])}
            }
        },proc(data:rawptr,batch:[]transport.Datagram) -> int {
            x:=(^Live_End)(data)
            return x.inner.receive(x.inner.data,batch)
        }},
        identity=x.pair,protocol=kai.PROTOCOL,connect_timeout=3,
        authorize={x,proc(data:rawptr,node:transport.Key,claim:[]u8) -> (bool,u32) {
            x:=(^Live_End)(data)
            return node==x.allowed && x.allowed!={},0
        }},
    })
    if !testing.expect(t,ok) {return false}
    peer,_:=transport.identity_key(transport.Key(sv.identity.key))
    e:transport.Error
    x.server,e=transport.endpoint_connect(&x.endpoint,{peer=peer,claim=x.claim[:],addresses={transport.address_ip4(127,0,0,1,sv.port)}})
    return testing.expect(t,e==.None)
}

@(private="file")
live_end_close :: proc(x:^Live_End) {
    transport.endpoint_destroy(&x.endpoint)
    transport.udp_close(&x.udp)
}

// Runs both ends until done, or for as long as given.
@(private="file")
live_ends_run :: proc(ends:[]^Live_End,wait:time.Duration,done:proc(ends:[]^Live_End) -> bool=nil) -> bool {
    for began:=time.tick_now();time.tick_since(began)<wait; {
        for x in ends {
            for e in transport.endpoint_update(&x.endpoint,f64(time.tick_now()._nsec)/1e9) {
                #partial switch e.kind {
                case .Connected:
                    if e.connection==x.server {
                        transport.connection_advertise(&x.endpoint,x.server,{x.udp.address})
                        x.reached+=1
                    } else {x.other=e.connection}
                case .Disconnected: if e.connection!=x.server {x.ended=true}
                case .Message: x.got+=1
                }
            }
            if stats,ok:=transport.connection_stats(&x.endpoint,x.other);ok {x.relayed=stats.relayed}
        }
        if done!=nil && done(ends) {return true}
        time.sleep(time.Millisecond)
    }
    return false
}

// The endpoints of a host and its guest find each other by the server, with no
// address said by anybody else. Where nothing gets through between them the
// server carries what they say when it has a relay to give, for as long as
// both may, and else they do not meet.
@(test)
a_host_and_its_guest_meet_and_go_by_the_relay_only_when_there_is_one :: proc(t:^testing.T) {
    cases:=[]struct {name:string,relay,direct:bool} {
        {"live-direct",false,true},{"live-relay",true,false},{"live-neither",false,false},
    }
    for c in cases {
        x:=new(Live_Team)
        defer free(x)
        ok:=live_team(t,x,c.name,c.relay)
        defer live_team_close(x)
        if !ok {return}
        host,guest:=new(Live_End),new(Live_End)
        defer {free(host);free(guest)}
        opened:=live_end_open(t,host,&x.sv,x.ana.identity,c.direct) && live_end_open(t,guest,&x.sv,x.cai.identity,c.direct)
        defer {live_end_close(host);live_end_close(guest)}
        if !opened {return}
        ends:=[]^Live_End{host,guest}
        testing.expect(t,live_ends_run(ends,2*time.Second,proc(ends:[]^Live_End) -> bool {return ends[0].reached>0 && ends[1].reached>0}),"both reach the server")
        testing.expect_value(t,remote.watch(&x.ana.l,x.team),kai.Error.None)
        testing.expect_value(t,remote.watch(&x.cai.l,x.team),kai.Error.None)
        testing.expect_value(t,remote.live_open(&x.ana.l,x.team,x.repo,{0=1},host.pair.public),kai.Error.None)
        met,je:=remote.live_join(&x.cai.l,x.team,x.repo,x.ana.identity.key,guest.pair.public)
        testing.expect(t,je==.None && met.node==host.pair.public)
        event,seen:=live_event(&x.ana.l,.Session_Meet)
        if !testing.expect(t,seen && event.guest.node==guest.pair.public,"the host is told of the guest") {return}
        host.allowed=event.guest.node
        transport.endpoint_connect(&guest.endpoint,{peer=met.node,coordinator=guest.server})
        connected:=live_ends_run(ends,5*time.Second,proc(ends:[]^Live_End) -> bool {return ends[0].other!=0 && ends[1].other!=0 || ends[1].ended})
        testing.expectf(t,(connected && !guest.ended)==(c.relay || c.direct),"%s: they meet",c.name)
        if !c.relay && !c.direct {continue}
        for end in ends {transport.message_send(&end.endpoint,end.other,1,{7})}
        testing.expectf(t,live_ends_run(ends,2*time.Second,proc(ends:[]^Live_End) -> bool {return ends[0].got>0 && ends[1].got>0}),"%s: both are heard",c.name)
        testing.expectf(t,host.relayed==c.relay && guest.relayed==c.relay,"%s: relayed %v %v",c.name,host.relayed,guest.relayed)
        if !c.relay {continue}
        // Who leaves the team is carried no more.
        testing.expect_value(t,remote.member_remove(&x.ana.l,x.team,x.cai.identity.key),kai.Error.None)
        live_ends_run(ends,200*time.Millisecond)
        before:=host.got
        transport.message_send(&guest.endpoint,guest.other,1,{8})
        live_ends_run(ends,500*time.Millisecond)
        testing.expectf(t,host.got==before,"%s: nothing more of a guest that left the team",c.name)
    }
}
