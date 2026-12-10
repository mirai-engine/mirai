#+build windows
package kai

import "core:net"
import win "core:sys/windows"
import "mirai:std/base"

LISTEN_BACKLOG :: 1000 // connections the system holds for a listener before it accepts them

// Lets socket bind a port another socket of this machine holds, as a meeting
// binds the port of its connection to the server: SO_REUSEADDR on the socket
// that binds second.
@(private)
socket_share :: proc(socket:net.TCP_Socket) -> bool {
    return base.socket_option(socket,.Reuse_Address,1)
}

// Listens on endpoint: an IPv6 one of every interface (::) takes IPv4
// connections too, which accept shows as ::ffff:a.b.c.d (endpoint_plain).
// No other process binds its port meanwhile (SO_EXCLUSIVEADDRUSE).
socket_listen :: proc(endpoint:net.Endpoint) -> (socket:net.TCP_Socket,ok:bool) {
    family:=net.family_from_endpoint(endpoint)
    any,ce:=net.create_socket(family,.TCP)
    if ce!=nil {return}
    socket=any.(net.TCP_Socket)
    off:win.DWORD=0
    dual:=family!=.IP6 || endpoint.address!=net.Address(net.IP6_Any) ||
          win.setsockopt(win.SOCKET(socket),win.IPPROTO_IPV6,win.IPV6_V6ONLY,&off,size_of(off))==0
    if !dual || net.set_option(socket,.Exclusive_Addr_Use,true)!=nil || net.bind(socket,endpoint)!=nil || win.listen(win.SOCKET(socket),LISTEN_BACKLOG)!=0 {
        net.close(socket)
        return {},false
    }
    return socket,true
}
