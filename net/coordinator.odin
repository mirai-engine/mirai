package mirai_net

import "core:crypto"
import "core:mem"
import "mirai:transport"

// A coordinator is an endpoint both ends of a connection can reach, such as a Kai server or the Play
// service. A host that stays connected to one is found by its key wherever it is: the coordinator tells
// each end the addresses of the other, and carries their datagrams while nothing gets through between
// them if it allows it. The transport does all of that (transport/introduce.odin); this keeps the
// connection to it. The endpoint and its coordinator have the same Host_Desc.application.

@(private) COORDINATOR_RETRY :: 2.0 // seconds between two attempts to connect to it

@(private)
Coordinator :: struct {
    using request:Coordinator_Request,
    advertised:Advertise_Request,
    link:transport.Connection,
    connected:bool,
    retry:f64,
}
@(private)
Coordinator_Request :: struct {
    peer:transport.Key,
    addresses:[ADDRESSES]transport.Address,
    count:int,
    claim:[transport.CLAIM_BYTES]u8,
    claim_size:int,
}
@(private)
Advertise_Request :: struct {addresses:[transport.ADDRESSES]transport.Address,count:int}
@(private)
Advertised_Port :: struct {port:int,external:transport.Address}

// Stays connected to the coordinator with this key at any of the addresses, presenting claim to it;
// Host_Stats.coordinated tells when it is. A client's next host_connect_identity asks it for the server,
// and needs no address of its own. No peer: it stays with none, and keeps the connections it has.
host_coordinate :: proc(h:^Host,peer:transport.Key,claim:[]u8,addresses:..transport.Address) -> Error {
    request:=Coordinator_Request{peer=peer}
    if peer=={} {return op_push(h,{kind=.Coordinate},mem.ptr_to_bytes(&request))?.None:.Full}
    defer crypto.zero_explicit(&request.claim,size_of(request.claim))
    if !key_usable(peer) || len(claim)>len(request.claim) {return .Invalid}
    request.claim_size=copy(request.claim[:],claim)
    if request.count=addresses_take(&request.addresses,addresses);request.count==0 {return .Invalid}
    return op_push(h,{kind=.Coordinate},mem.ptr_to_bytes(&request))?.None:.Full
}

// Where else this host can be reached, which its coordinator tells who looks for it: on its network, by
// a port its router maps, by IPv6. At most transport.ADDRESSES; again when they change.
host_advertise :: proc(h:^Host,addresses:..transport.Address) -> Error {
    if len(addresses)>transport.ADDRESSES {return .Invalid}
    request:=Advertise_Request{count=len(addresses)}
    copy(request.addresses[:],addresses)
    return op_push(h,{kind=.Advertise},mem.ptr_to_bytes(&request))?.None:.Full
}

// Advertises the addresses of its own port: on its network, by IPv6, and the one its router maps. For
// every frame: it looks again when the port changes or the router answers.
host_advertise_port :: proc(h:^Host,port:int,mapping:^transport.Port_Mapping=nil,ipv6:=true) -> Error {
    now:=Advertised_Port{port,{}}
    if mapping!=nil {now.external=transport.mapping_poll(mapping).external}
    if h.advertised==now {return .None}
    addresses,count:=invite_addresses(invite_make({},port,mapping,ipv6))
    error:=host_advertise(h,..addresses[:count])
    if error==.None {h.advertised=now}
    return error
}

@(private)
coordinator_service :: proc(h:^Host) {
    b:=&h.back
    c:=&b.coordinator
    if c.count==0 || c.link!=0 || b.now<c.retry {return}
    c.retry=b.now+COORDINATOR_RETRY
    c.link,_=transport.endpoint_connect(&b.endpoint,{peer=c.peer,claim=c.claim[:c.claim_size],addresses=c.addresses[:c.count]})
    // A client that lost its server asks the new link where it is.
    if p:=&b.peers[0];h.desc.mode==.Client && p.state!=.Free {transport.connection_coordinator(&b.endpoint,p.link,c.link)}
}

@(private)
coordinator_event :: proc(h:^Host,event:transport.Event) {
    b:=&h.back
    c:=&b.coordinator
    #partial switch event.kind {
    case .Connected:
        c.connected=true
        coordinator_advertise(h)
    case .Disconnected:
        transport.endpoint_abort(&b.endpoint,c.link)
        c.link,c.connected=0,false
    }
}

@(private)
coordinator_advertise :: proc(h:^Host) {
    c:=&h.back.coordinator
    if c.connected {transport.connection_advertise(&h.back.endpoint,c.link,c.advertised.addresses[:c.advertised.count])}
}
