package transport

// core:net asks the servers of /etc/resolv.conf, which macOS keeps for programs that ask no
// better: only the system's resolver knows the names of Bonjour (.local) and of a VPN.
@(private)
resolve_name :: proc(name: string) -> (ip4, ip6: Address) { return resolve_system(name) }
