#+build darwin, linux
package kai

import "core:net"
import "core:sys/posix"
import "mirai:std/base"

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
