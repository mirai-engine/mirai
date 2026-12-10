#+build darwin, linux
package kai

import "core:net"
import "core:sys/posix"
import "mirai:std/base"

LISTEN_BACKLOG :: 1000 // connections the system holds for a listener before it accepts them

when ODIN_OS==.Linux {
    @(private) SO_REUSEPORT :: 15
} else {
    @(private) SO_REUSEPORT :: 0x0200
}

// Lets socket bind a port another socket of this machine holds, as a meeting
// binds the port of its connection to the server: SO_REUSEADDR and
// SO_REUSEPORT, which both sockets set before they bind.
@(private)
socket_share :: proc(socket:net.TCP_Socket) -> bool {
    one:i32=1
    return base.socket_option(socket,.Reuse_Address,1) &&
           posix.setsockopt(posix.FD(socket),posix.SOL_SOCKET,posix.Sock_Option(SO_REUSEPORT),&one,size_of(one))==.OK
}

// Listens on endpoint: an IPv6 one of every interface (::) takes IPv4
// connections too, which accept shows as ::ffff:a.b.c.d (endpoint_plain).
// A restarted server binds its port at once (SO_REUSEADDR).
socket_listen :: proc(endpoint:net.Endpoint) -> (socket:net.TCP_Socket,ok:bool) {
    family:=net.family_from_endpoint(endpoint)
    any,ce:=net.create_socket(family,.TCP)
    if ce!=nil {return}
    socket=any.(net.TCP_Socket)
    off:i32=0
    dual:=family!=.IP6 || endpoint.address!=net.Address(net.IP6_Any) ||
          posix.setsockopt(posix.FD(socket),i32(posix.Protocol.IPV6),posix.Sock_Option(posix.IPV6_V6ONLY),&off,size_of(off))==.OK
    if !dual || !base.socket_option(socket,.Reuse_Address,1) || net.bind(socket,endpoint)!=nil || posix.listen(posix.FD(socket),LISTEN_BACKLOG)!=.OK {
        net.close(socket)
        return {},false
    }
    return socket,true
}
