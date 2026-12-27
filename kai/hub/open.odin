package hub

import "core:crypto"
import "mirai:kai"

// Successful open registrations from one address in a rolling day.
OPEN_PER_ADDRESS_DAY :: 3
@(private) DAY_NS :: 24*3600*i64(1e9)

// A user an address made.
@(private)
Open_Made :: struct {
    address:kai.Ip, // rate_ip
    at:i64,         // ns
}

@(private)
Open_Ledger :: struct {
    made:[dynamic]Open_Made, // of the server's allocator, those of the last day
}

// Serialized by membership_lock.
@(private)
open_check :: proc(se:^Caller,now:i64) -> string {
    return open_check_ip(se.sv,rate_ip(kai.ip_of(se.c.remote.address)),now)
}

@(private)
open_check_ip :: proc(sv:^Server,from:kai.Ip,now:i64) -> string {
    l:=&sv.open
    today:=0
    #reverse for x,i in l.made {
        if now-x.at>=DAY_NS {
            unordered_remove(&l.made,i)
        } else if x.address==from {
            today+=1
        }
    }
    if today>=OPEN_PER_ADDRESS_DAY {
        return "this address made as many accounts today as the server gives one: try again tomorrow, or ask who runs it for its operator's secret"
    }
    return ""
}

// Whether secret is the operator's.
@(private)
is_operator :: proc(sv:^Server,secret:[32]u8) -> bool {
    s:=secret
    return crypto.compare_constant_time(s[:],sv.operator[:])==1
}
