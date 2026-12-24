package kai

import "core:net"

// An address in 16 bytes, an IPv4 one as ::ffff:a.b.c.d, so one field holds either family.
Ip :: [16]u8

// Zero for no address.
ip_of :: proc(address:net.Address) -> (ip:Ip) {
    switch a in address {
    case net.IP4_Address:
        ip[10],ip[11]=0xff,0xff
        for b,i in a {ip[12+i]=b}
    case net.IP6_Address: ip=transmute(Ip)a
    }
    return
}

// The address ip names: an IPv4 one for ::ffff:a.b.c.d.
address_of :: proc(ip:Ip) -> net.Address {
    if ip_mapped(ip) {return net.IP4_Address{ip[12],ip[13],ip[14],ip[15]}}
    return transmute(net.IP6_Address)ip
}

@(private)
ip_mapped :: proc(ip:Ip) -> bool {
    mapped:=ip[10]==0xff && ip[11]==0xff
    for k in 0..<10 {mapped&&=ip[k]==0}
    return mapped
}

// Whether ip is this machine's: 127.0.0.0/8 or ::1.
ip_loopback :: proc(ip:Ip) -> bool {
    if ip_mapped(ip) {return ip[12]==127}
    return ip==Ip{15=1}
}
