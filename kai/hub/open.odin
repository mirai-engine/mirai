package hub

import "core:crypto"
import "core:net"
import "core:sync"
import "mirai:kai"
import "mirai:kai/authority"

// What a server open to anyone (--open) gives freely: one org to a device
// key, OPEN_PER_ADDRESS_DAY orgs a day to one address, and to each such org
// --open-quota bytes for its repositories. An org made with the operator's
// secret is the operator's: none of this bounds it, and --quota does. Who made
// an org freely is in its document (authority.Org.maker); what an address
// made in the last day is counted from the server's start.

OPEN_PER_ADDRESS_DAY :: 3
OPEN_QUOTA :: 5<<30 // bytes, what --open-quota is when not given
@(private) DAY_NS :: 24*3600*i64(1e9)

// A free org an address made.
@(private)
Open_Made :: struct {
    address:[16]u8, // IPv6, or IPv4 mapped into it
    at:i64,         // ns
}

@(private)
Open_Ledger :: struct {
    lock:sync.Mutex,         // held from open_begin to open_end: free orgs are made one at a time
    made:[dynamic]Open_Made, // of the server's allocator, those of the last day
}

// The address a connection comes from.
@(private)
address_of :: proc(c:^kai.Conn) -> (a:[16]u8) {
    switch x in c.remote.address {
    case net.IP4_Address:
        v:=x
        a[10],a[11]=0xff,0xff
        copy(a[12:],v[:])
    case net.IP6_Address:
        a=transmute([16]u8)x
    }
    return
}

// Checks whether an Org_Create on an open server without the operator's secret
// is allowed among orgs: empty why when allowed, else the refusal reason.
// Caller holds sv.open.lock.
@(private)
open_check :: proc(se:^Caller,orgs:[]kai.Org_Id,now:i64) -> string {
    sv:=se.sv
    l:=&sv.open
    from:=address_of(se.c)
    today:=0
    #reverse for x,i in l.made {
        if now-x.at>=DAY_NS {
            unordered_remove(&l.made,i)
        } else if x.address==from {
            today+=1
        }
    }
    if today>=OPEN_PER_ADDRESS_DAY {
        return "this address made as many free orgs today as the server gives one: try again tomorrow, or ask who runs it for its operator's secret"
    }
    for org in orgs {
        if o,e:=authority.org_read(sv.backing,org);e==.None && o.maker==se.key {
            return "this server gives one free org to a device, and this one has it: ask who runs the server for its operator's secret to make another"
        }
    }
    return ""
}

// The bytes the repositories of org may hold together: --open-quota for an
// org made freely, --quota for any other; 0: no bound. known is false while
// its document does not read.
@(private)
org_quota :: proc(sv:^Server,org:kai.Org_Id) -> (quota:i64,known:bool) {
    if !sv.options.open {return sv.options.quota,true}
    o,e:=authority.org_read(sv.backing,org)
    if e!=.None {return 0,false}
    if o.maker=={} {return sv.options.quota,true}
    return sv.options.open_quota>0?sv.options.open_quota:OPEN_QUOTA,true
}

// Whether secret is the operator's.
@(private)
is_operator :: proc(sv:^Server,secret:[32]u8) -> bool {
    s:=secret
    return crypto.compare_constant_time(s[:],sv.operator[:])==1
}
