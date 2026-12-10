package kai

import "core:net"
import "core:testing"

// An address of either family goes on the wire as 16 bytes and comes back the
// same; IPv4 as ::ffff:a.b.c.d, which is that IPv4 address again; and what
// is a network of its own is told apart from what a router carries.
@(test)
an_address_of_either_family_crosses_the_wire_as_sixteen_bytes :: proc(t:^testing.T) {
    cases:=[]struct {address:net.Address,ip:Ip,own,loopback:bool} {
        {net.IP4_Address{127,0,0,1},{10=0xff,11=0xff,12=127,15=1},true,true},
        {net.IP4_Address{192,168,1,20},{10=0xff,11=0xff,12=192,13=168,14=1,15=20},true,false},
        {net.IP4_Address{172,20,0,1},{10=0xff,11=0xff,12=172,13=20,15=1},true,false},
        {net.IP4_Address{172,32,0,1},{10=0xff,11=0xff,12=172,13=32,15=1},false,false},
        {net.IP4_Address{8,8,8,8},{10=0xff,11=0xff,12=8,13=8,14=8,15=8},false,false},
        {net.IP6_Loopback,{15=1},true,true},
        {net.IP6_Address{0xfd00,0,0,0,0,0,0,1},{0=0xfd,15=1},true,false},
        {net.IP6_Address{0xfe80,0,0,0,0,0,0,1},{0=0xfe,1=0x80,15=1},true,false},
        {net.IP6_Address{0x2001,0xdb8,0,0,0,0,0,1},{0=0x20,1=0x01,2=0x0d,3=0xb8,15=1},false,false},
    }
    for c in cases {
        ip:=ip_of(c.address)
        testing.expectf(t,ip==c.ip,"%v is %v on the wire, not %v",c.address,c.ip,ip)
        testing.expectf(t,address_of(ip)==c.address,"%v comes back as %v",c.address,address_of(ip))
        testing.expectf(t,ip_own(ip)==c.own && ip_loopback(ip)==c.loopback,"%v: own %v, loopback %v",c.address,ip_own(ip),ip_loopback(ip))
    }
    mapped:=net.Endpoint{net.IP6_Address{0,0,0,0,0,0xffff,0x0a00,0x0001},7350}
    testing.expect_value(t,endpoint_plain(mapped),net.Endpoint{net.IP4_Address{10,0,0,1},7350})
    address,key,ok:=server_parse("[::1]:7350#0000000000000000000000000000000000000000000000000000000000000001")
    testing.expect(t,ok && address=="[::1]:7350" && key==Key{31=1},"a server of IPv6 is named in brackets")
}
