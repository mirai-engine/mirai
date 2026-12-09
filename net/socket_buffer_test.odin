package mirai_net

import "core:testing"
import cnet "core:net"
import "mirai:std/base"

@(test)
a_udp_socket_asks_for_larger_buffers_than_the_default :: proc(t:^testing.T) {
    plain,plain_error:=cnet.make_unbound_udp_socket(.IP4)
    if !testing.expect(t,plain_error==nil) {return}
    defer cnet.close(plain)
    u:Udp
    if !testing.expect(t,udp_open(&u,address_loopback(0)),"cannot bind a UDP socket on 127.0.0.1") {return}
    defer udp_close(&u)
    for option in ([2]cnet.Socket_Option{.Receive_Buffer_Size,.Send_Buffer_Size}) {
        asked,_:=base.socket_option_read(u.socket,option)
        usual,_:=base.socket_option_read(plain,option)
        testing.expectf(t,asked>usual && asked<=2*UDP_BUFFER_BYTES,
            "%v is larger than a plain socket's, up to what was asked or the system's most: %d, plain %d",option,asked,usual)
    }
}
