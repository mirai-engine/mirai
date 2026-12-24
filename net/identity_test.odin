package mirai_net

import "core:testing"
import "mirai:transport"

@(private="file")
IDENTITY_CHANNELS :: []Channel_Desc{{kind=.Reliable,queue_bytes=64<<10},{kind=.Unreliable}}
@(private="file")
CLAIM :: "org"

// The identities an authorize of a test admits, with what it says of each, for the claim CLAIM.
@(private="file")
Members :: struct {keys:[4]transport.Key,verdicts:[4]Authorization,count:int,calls:int}
@(private="file")
members_authorize :: proc(m:^Members) -> Authorize {
    return {data=m,check=proc(data:rawptr,peer:transport.Key,claim:[]u8) -> Authorization {
        m:=(^Members)(data)
        m.calls+=1
        for key,i in m.keys[:m.count] {
            if key==peer && string(claim)==CLAIM {return m.verdicts[i]}
        }
        return {}
    }}
}
// What a host sees of its connections in a run of steps.
@(private="file")
Seen :: struct {
    connected:[4]Connection,
    authorization:[4]Authorization,
    identity:[4]transport.Key,
    connected_count:int,
    ended:[4]Connection,
    reasons:[4]Disconnect_Reason,
    ended_count:int,
    authorized:[dynamic;4]Authorization,
    heard:int, // messages "hi" that arrived
    heard_before_connected:bool,
}
@(private="file")
seen_poll :: proc(h:^Host,s:^Seen) {
    for command in host_poll(h) {
        #partial switch command.kind {
        case .Connected:
            if s.connected_count<len(s.connected) {
                s.connected[s.connected_count],s.authorization[s.connected_count]=command.connection,command.authorization
                copy(s.identity[s.connected_count][:],command.data)
            }
            s.connected_count+=1
        case .Disconnected:
            if s.ended_count<len(s.ended) {s.ended[s.ended_count],s.reasons[s.ended_count]=command.connection,command.reason}
            s.ended_count+=1
        case .Authorized:
            append(&s.authorized,command.authorization)
        case .Message:
            if string(command.data)=="hi" {
                s.heard+=1
                if s.connected_count==0 {s.heard_before_connected=true}
            }
        }
    }
}
@(private="file")
steps :: proc(w:^Test_World,count:int,hosts:[]^Host,seen:[]Seen) {
    for _ in 0..<count {
        test_step(w)
        for h,i in hosts {seen_poll(h,&seen[i])}
    }
}

// A server with an identity admits only what its authorize accepts, once the client proved it holds
// its keys: the game hears of the connection with its class and identity, then of what it sends. Who authorize refuses ends with Unauthorized and the game never hears of it; a
// second connection of an identity replaces the first; asked again after the membership changed,
// authorize revokes the connections it refuses now, at both ends.
@(test)
net_ik_authorize_and_revoke :: proc(t:^testing.T) {
    w:Test_World;test_world_init(&w,5);defer test_world_destroy(&w)
    server_id,member,stranger:=test_pair(1),test_pair(2),test_pair(3)
    members:=Members{count=1}
    members.keys[0],members.verdicts[0]=member.public,{.Accept,.Member}
    server:=test_host(&w,{mode=.Server,channels=IDENTITY_CHANNELS,identity=server_id,authorize=members_authorize(&members)})
    first:=test_host(&w,{mode=.Client,channels=IDENTITY_CHANNELS,identity=member})
    other:=test_host(&w,{mode=.Client,channels=IDENTITY_CHANNELS,identity=stranger})
    again:=test_host(&w,{mode=.Client,channels=IDENTITY_CHANNELS,identity=member})
    if !testing.expect(t,server!=nil && first!=nil && other!=nil && again!=nil) {return}
    hosts:=[]^Host{server,first,other,again}
    seen:[4]Seen
    claim:=transmute([]u8)string(CLAIM)

    // Without a coordinator to ask, it takes an address.
    host_connect_identity(first,server_id.public,claim)
    steps(&w,2,hosts,seen[:])
    testing.expect(t,seen[1].ended_count==1 && seen[1].reasons[0]==.Connect_Timeout)
    seen={}

    // The only address where it is comes last.
    targets:[ADDRESSES]transport.Address
    for &target,i in targets {target=transport.address_memory(5+i)}
    targets[ADDRESSES-1]=transport.address_memory(0)
    error:=host_connect_identity(first,server_id.public,claim,..targets[:])
    testing.expect_value(t,error,Error.None)
    steps(&w,90,hosts,seen[:])
    message_send(first,0,0,transmute([]u8)string("hi"))
    steps(&w,10,hosts,seen[:])
    testing.expect(t,seen[0].connected_count==1 && seen[1].connected_count==1)
    testing.expect_value(t,seen[0].authorization[0],Authorization{.Accept,.Member})
    testing.expect(t,seen[0].identity[0]==member.public && seen[1].identity[0]==server_id.public)
    testing.expect(t,seen[0].heard==1 && !seen[0].heard_before_connected)
    testing.expect_value(t,members.calls,1)

    testing.expect_value(t,host_connect_identity(other,server_id.public,claim,transport.address_memory(0)),Error.None)
    steps(&w,30,hosts,seen[:])
    testing.expect(t,seen[2].ended_count==1 && seen[2].reasons[0]==.Unauthorized)
    testing.expect(t,seen[0].connected_count==1 && seen[0].ended_count==0)
    testing.expect_value(t,host_stats(server).connections,1)

    testing.expect_value(t,host_connect_identity(again,server_id.public,claim,transport.address_memory(0)),Error.None)
    steps(&w,30,hosts,seen[:])
    testing.expect(t,seen[0].connected_count==2 && seen[0].ended_count==1 && seen[0].reasons[0]==.Replaced && seen[0].ended[0]==seen[0].connected[0])
    testing.expect(t,seen[1].ended_count==1 && seen[1].reasons[0]==.Replaced && seen[3].connected_count==1)

    members.count=0
    testing.expect_value(t,host_authorize(server),Error.None)
    steps(&w,10,hosts,seen[:])
    testing.expect(t,seen[0].ended_count==2 && seen[0].reasons[1]==.Revoked && seen[0].ended[1]==seen[0].connected[1])
    testing.expect(t,seen[3].ended_count==1 && seen[3].reasons[0]==.Revoked)
    testing.expect_value(t,host_stats(server).connections,0)
    for peer in server.back.peers {testing.expect_value(t,peer.state,Peer_State.Free)}

    // What a host with an identity is given is checked when it starts.
    refusals:=[]Host_Desc{
        {mode=.Server,identity=server_id},
        {mode=.Server,authorize=members_authorize(&members)},
        {mode=.Server,identity={private=server_id.private,public=member.public},authorize=members_authorize(&members)},
        {mode=.Client,identity=member,authorize=members_authorize(&members)},
    }
    for desc in refusals {testing.expect(t,test_host(&w,desc)==nil)}
    testing.expect_value(t,host_connect_identity(first,server_id.public,make([]u8,CLAIM_BYTES+1,context.temp_allocator),transport.address_memory(0)),Error.Invalid)
    testing.expect_value(t,host_connect_identity(first,TEST_SMALL_ORDER[1],claim,transport.address_memory(0)),Error.Invalid)
    testing.expect_value(t,host_authorize(first),Error.Invalid)
}

// A connection authorize leaves Pending reaches the game as Pending; asked again, an answer that
// changed comes as Authorized, one that did not comes as nothing, and the connection goes on.
@(test)
a_pending_identity_is_upgraded_to_accept_when_asked_again :: proc(t:^testing.T) {
    w:Test_World;test_world_init(&w,2);defer test_world_destroy(&w)
    server_id,member:=test_pair(4),test_pair(5)
    members:=Members{count=1}
    members.keys[0],members.verdicts[0]=member.public,{.Pending,.Node}
    server:=test_host(&w,{mode=.Server,channels=IDENTITY_CHANNELS,identity=server_id,authorize=members_authorize(&members)})
    client:=test_host(&w,{mode=.Client,channels=IDENTITY_CHANNELS,identity=member})
    hosts:=[]^Host{server,client}
    seen:[2]Seen
    host_connect_identity(client,server_id.public,transmute([]u8)string(CLAIM),transport.address_memory(0))
    steps(&w,30,hosts,seen[:])
    if !testing.expect(t,seen[0].connected_count==1 && seen[1].connected_count==1) {return}
    testing.expect_value(t,seen[0].authorization[0],Authorization{.Pending,.Node})
    host_authorize(server,seen[0].connected[0])
    steps(&w,4,hosts,seen[:])
    testing.expect_value(t,len(seen[0].authorized),0)
    members.verdicts[0]={.Accept,.Node}
    host_authorize(server)
    steps(&w,4,hosts,seen[:])
    testing.expect(t,len(seen[0].authorized)==1 && seen[0].authorized[0]==Authorization{.Accept,.Node})
    message_send(client,seen[1].connected[0],0,transmute([]u8)string("hi"))
    steps(&w,10,hosts,seen[:])
    testing.expect(t,seen[0].heard==1 && seen[0].ended_count==0 && seen[1].ended_count==0)
}
