#+build linux, darwin
package transport

import "core:strings"
import "core:sys/posix"

// The first address of each family the system's resolver has for name, with no port. An IPv6 one
// of the link keeps its zone, which a machine Bonjour finds may have no other address than.
@(private)
resolve_system :: proc(name: string) -> (ip4, ip6: Address) {
    text, err := strings.clone_to_cstring(name, context.temp_allocator)
    if err != nil { return }
    hints := posix.addrinfo{ai_family = .UNSPEC, ai_socktype = .DGRAM}
    list: ^posix.addrinfo
    if posix.getaddrinfo(text, nil, &hints, &list) != .NONE { return }
    defer posix.freeaddrinfo(list)
    for at := list; at != nil; at = at.ai_next {
        if at.ai_addr == nil { continue }
        from: posix.sockaddr_storage
        copy(([^]u8)(&from)[:size_of(from)], ([^]u8)(at.ai_addr)[:at.ai_addrlen])
        address := udp_from_sockaddr(&from)
        #partial switch address.kind {
        case .IP4: if ip4.kind == .None { ip4 = address }
        case .IP6: if ip6.kind == .None { ip6 = address }
        }
    }
    return
}
