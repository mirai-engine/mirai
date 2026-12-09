#+build linux, darwin, freebsd, openbsd, netbsd
package base

import "core:net"
import "core:sys/posix"

// Sets an option of a socket that takes a number, or a boolean as 0 or 1,
// with the system's own call: net.set_option reads those values from the
// wrong bytes (docs/ODIN_WORKAROUNDS.md, `base.socket_option`). Options that
// take a duration go through net.set_option.
socket_option :: proc(socket:net.Any_Socket,option:net.Socket_Option,value:int) -> bool {
    level:=option==.TCP_Nodelay?i32(posix.IPPROTO_TCP):i32(posix.SOL_SOCKET)
    number:=i32(value)
    return posix.setsockopt(posix.FD(net.any_socket_to_socket(socket)),level,posix.Sock_Option(option),&number,size_of(number))==.OK
}

// The number an option of a socket holds, as the system gives it.
socket_option_read :: proc(socket:net.Any_Socket,option:net.Socket_Option) -> (value:int,ok:bool) {
    level:=option==.TCP_Nodelay?i32(posix.IPPROTO_TCP):i32(posix.SOL_SOCKET)
    number:i32
    size:=posix.socklen_t(size_of(number))
    ok=posix.getsockopt(posix.FD(net.any_socket_to_socket(socket)),level,posix.Sock_Option(option),&number,&size)==.OK
    return int(number),ok
}
