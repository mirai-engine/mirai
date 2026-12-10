package kai

import "core:net"

// An address as the wire carries it (Holds, Sources, Meet): 16 bytes, an IPv4
// one as ::ffff:a.b.c.d, so one field holds either family.
Ip :: [16]u8

// The wire's form of address; zero for none.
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

// endpoint as one family names it: an IPv4 peer that a dual-stack socket
// shows as ::ffff:a.b.c.d is that IPv4 address.
endpoint_plain :: proc(endpoint:net.Endpoint) -> net.Endpoint {
    if endpoint.address==nil {return endpoint}
    return {address_of(ip_of(endpoint.address)),endpoint.port}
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

// Whether ip is of a network of its own, which no router outside it carries:
// loopback, the private and link-local IPv4 ranges, IPv6 unique-local
// (fc00::/7) and link-local (fe80::/10).
ip_own :: proc(ip:Ip) -> bool {
    if ip_loopback(ip) {return true}
    if ip_mapped(ip) {
        a,b:=ip[12],ip[13]
        return a==10 || a==192 && b==168 || a==172 && b&0xf0==16 || a==169 && b==254
    }
    return ip[0]&0xfe==0xfc || ip[0]==0xfe && ip[1]&0xc0==0x80
}
