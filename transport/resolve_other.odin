#+build !darwin
package transport

import "core:net"

@(private)
resolve_name :: proc(name: string) -> (ip4, ip6: Address) {
    if e, err := net.resolve_ip4(name); err == nil { ip4 = address_from_endpoint(e) }
    if e, err := net.resolve_ip6(name); err == nil { ip6 = address_from_endpoint(e) }
    return
}
