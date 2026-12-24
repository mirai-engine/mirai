#+build linux, darwin
package transport

import "core:net"
import "core:sys/posix"
import "core:testing"

// The system's default is less than a bulk transfer brings between two updates. Linux may allow no
// more than that without its administrator.
@(test)
a_socket_asks_for_room :: proc(t: ^testing.T) {
    room_of :: proc(socket: net.UDP_Socket) -> (size: i32) {
        length := posix.socklen_t(size_of(size))
        posix.getsockopt(posix.FD(socket), posix.SOL_SOCKET, .RCVBUF, &size, &length)
        return
    }
    u: Udp
    testing.expect(t, udp_open(&u, address_ip4(127, 0, 0, 1, 0)))
    defer udp_close(&u)
    asked, usual := room_of(u.socket), room_of(u.waker)
    testing.expectf(t, asked > usual || ODIN_OS == .Linux && asked == usual, "%d bytes, %d by default", asked, usual)
}

// Its port is free again when the process that bound it ends, whatever that one started.
@(test)
a_child_inherits_no_socket :: proc(t: ^testing.T) {
    u: Udp
    testing.expect(t, udp_open(&u, address_ip4(127, 0, 0, 1, 0)))
    defer udp_close(&u)
    for socket in ([2]net.UDP_Socket{u.socket, u.waker}) {
        testing.expect(t, posix.fcntl(posix.FD(socket), .GETFD)&posix.FD_CLOEXEC != 0)
    }
}
