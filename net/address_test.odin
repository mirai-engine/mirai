package mirai_net

import "core:testing"
import "core:time"
import "mirai:transport"

@(test)
a_host_name_resolves_on_its_own_thread :: proc(t:^testing.T) {
    r:Resolve
    testing.expect(t,resolve_start(&r,"localhost:7777"))
    defer resolve_end(&r)
    addresses:[]transport.Address
    ip6 :: proc(port:u16) -> transport.Address {return {kind=.IP6,port=port,ip={15=1}}}
    done:=false
    for _ in 0..<5000 {
        if addresses,done=resolve_poll(&r);done {break}
        time.sleep(time.Millisecond)
    }
    testing.expect(t,done && len(addresses)>0)
    for a in addresses {testing.expect(t,a.port==7777 && (a==transport.address_ip4(127,0,0,1,7777) || a==ip6(7777)))}
    literal:Resolve
    testing.expect(t,resolve_start(&literal,"[::1]:9"))
    for _ in 0..<1000 {
        if addresses,done=resolve_poll(&literal);done {break}
        time.sleep(time.Millisecond)
    }
    testing.expect(t,done && len(addresses)==1 && addresses[0]==ip6(9))
    resolve_end(&literal)
}
