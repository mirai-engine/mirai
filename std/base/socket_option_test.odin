package base

import "core:net"
import "core:testing"

// A socket holds the number it was asked to: a system may double a buffer it
// accounts its own overhead in, and no more.
@(test)
a_socket_holds_the_option_it_is_asked :: proc(t:^testing.T) {
    any,error:=net.create_socket(.IP4,.TCP)
    if !testing.expect(t,error==nil) {return}
    socket:=any.(net.TCP_Socket)
    defer net.close(socket)
    for asked in ([]int{16<<10,48<<10}) {
        for option in ([]net.Socket_Option{.Receive_Buffer_Size,.Send_Buffer_Size}) {
            testing.expect(t,socket_option(socket,option,asked))
            held,read:=socket_option_read(socket,option)
            testing.expectf(t,read && (held==asked || held==2*asked),"%v asked %d holds %d",option,asked,held)
        }
    }
    for on in ([]int{1,0,1}) {
        for option in ([]net.Socket_Option{.TCP_Nodelay,.Keep_Alive,.Reuse_Address}) {
            testing.expect(t,socket_option(socket,option,on))
            held,read:=socket_option_read(socket,option)
            testing.expectf(t,read && (held!=0)==(on!=0),"%v asked %d holds %d",option,on,held)
        }
    }
}
