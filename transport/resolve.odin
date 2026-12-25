package transport

import "core:net"

// The addresses of "host:port", where host is a name or an address, and an IPv6 one goes in
// brackets: .None for a family the host has none in, and false when it has none at all. A name
// waits for the resolver of the system.
address_resolve :: proc(text: string) -> (ip4, ip6: Address, ok: bool) {
    target, err := net.parse_hostname_or_endpoint(text)
    if err != nil { return }
    switch t in target {
    case net.Endpoint:
        address := address_from_endpoint(t)
        if address.kind == .IP4 { ip4 = address } else { ip6 = address }
    case net.Host:
        ip4, ip6 = resolve_name(t.hostname)
        ip4.port, ip6.port = u16(t.port), u16(t.port)
        if ip4.kind == .None { ip4 = {} }
        if ip6.kind == .None { ip6 = {} }
    }
    return ip4, ip6, ip4.kind != .None || ip6.kind != .None
}
