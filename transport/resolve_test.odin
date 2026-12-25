package transport

import "core:testing"

@(test)
a_name_or_an_address_gives_its_addresses :: proc(t: ^testing.T) {
    Case :: struct { text: string, ip4, ip6: Address, ok: bool }
    loop6 := Address{kind = .IP6, port = 9, ip = {15 = 1}}
    for c in ([]Case{{"127.0.0.1:9", address_ip4(127, 0, 0, 1, 9), {}, true}, {"[::1]:9", {}, loop6, true},
                     {"no name:9", {}, {}, false}, {"localhost:x", {}, {}, false}, {"", {}, {}, false}}) {
        ip4, ip6, ok := address_resolve(c.text)
        testing.expectf(t, ip4 == c.ip4 && ip6 == c.ip6 && ok == c.ok, "%q: %v %v %v", c.text, ip4, ip6, ok)
    }
    ip4, ip6, ok := address_resolve("localhost:9")
    testing.expect(t, ok && (ip4 == address_ip4(127, 0, 0, 1, 9) || ip6 == loop6))
    testing.expect(t, (ip4.kind != .None || ip4 == {}) && (ip6.kind != .None || ip6 == {}), "a family it has none in is no address")
}
