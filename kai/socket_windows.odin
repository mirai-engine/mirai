#+build windows
package kai

import "core:net"
import "mirai:std/base"

// Lets socket bind a port another socket of this machine holds, as a meeting
// binds the port of its connection to the server: SO_REUSEADDR on the socket
// that binds second.
@(private)
socket_share :: proc(socket:net.TCP_Socket) -> bool {
    return base.socket_option(socket,.Reuse_Address,1)
}
