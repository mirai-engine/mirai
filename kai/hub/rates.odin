package hub

import "core:net"
import "kai:kai"

Rate_Table :: struct {
    serial:u64,
    entries:[512]struct {key:[16]u8,until:i64,count:int,used:u64},
}

// Who an address counts as: the /64 of an IPv6 one, all of which one machine
// may take.
rate_ip :: proc(ip:kai.Ip) -> kai.Ip {
    bucket:=ip
    if _,v6:=kai.address_of(ip).(net.IP6_Address);v6 {
        for i in 8..<16 {bucket[i]=0}
    }
    return bucket
}

// Callers serialize each table. Reuse expired slots before evicting the least recently used.
rate_take :: proc(table:^Rate_Table,key:[16]u8,now,seconds:i64,limit:int) -> bool {
    oldest:=0
    table.serial+=1
    for &x,i in table.entries {
        if x.until<=now {oldest=i;continue}
        victim:=&table.entries[oldest]
        if victim.until>now && x.used<victim.used {oldest=i}
        if x.key!=key {continue}
        x.used=table.serial
        if x.count>=limit {return false}
        x.count+=1
        return true
    }
    table.entries[oldest]={key,now+seconds,1,table.serial}
    return true
}
