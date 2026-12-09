#+build windows
package base

import "core:net"
import win "core:sys/windows"

// Sets an option of a socket that takes a number, or a boolean as 0 or 1,
// with the system's own call: net.set_option reads those values from the
// wrong bytes (docs/ODIN_WORKAROUNDS.md, `base.socket_option`). Options that
// take a duration go through net.set_option.
socket_option :: proc(socket:net.Any_Socket,option:net.Socket_Option,value:int) -> bool {
    level:=option==.TCP_Nodelay?win.IPPROTO_TCP:win.SOL_SOCKET
    number:=i32(value)
    return win.setsockopt(win.SOCKET(net.any_socket_to_socket(socket)),level,i32(option),&number,size_of(number))==0
}

// The number an option of a socket holds, as the system gives it.
socket_option_read :: proc(socket:net.Any_Socket,option:net.Socket_Option) -> (value:int,ok:bool) {
    level:=option==.TCP_Nodelay?win.IPPROTO_TCP:win.SOL_SOCKET
    number:i32
    size:=i32(size_of(number))
    ok=win.getsockopt(win.SOCKET(net.any_socket_to_socket(socket)),level,i32(option),([^]win.c_char)(&number),&size)==0
    return int(number),ok
}
