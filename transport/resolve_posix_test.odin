#+build linux, darwin
package transport

import "core:testing"

// What macOS resolves every name with, run on Linux too.
@(test)
the_resolver_of_the_system_gives_each_family :: proc(t: ^testing.T) {
    ip4, ip6 := resolve_system("localhost")
    testing.expect(t, ip4.kind != .None || ip6.kind != .None)
    testing.expect(t, ip4 == {} || ip4 == address_ip4(127, 0, 0, 1, 0))
    testing.expect(t, ip6 == {} || ip6 == Address{kind = .IP6, ip = {15 = 1}})
    ip4, ip6 = resolve_system("127.0.0.7")
    testing.expect(t, ip4 == address_ip4(127, 0, 0, 7, 0) && ip6 == {})
    // The interface of an address of the link comes with it.
    ip4, ip6 = resolve_system("fe80::1%1")
    testing.expect(t, ip4 == {} && ip6 == Address{kind = .IP6, zone = 1, ip = {0 = 0xfe, 1 = 0x80, 15 = 1}})
    // Reserved for names that are none (RFC 6761).
    ip4, ip6 = resolve_system("mirai.invalid")
    testing.expect(t, ip4 == {} && ip6 == {})
}
