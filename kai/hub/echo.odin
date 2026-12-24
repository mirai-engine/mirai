package hub

import "core:net"
import "core:sync"
import "core:time"
import "mirai:kai"

// The UDP port of the server, beside what it carries of connections (kai.Udp),
// serves observation: live sessions store the endpoint on their connection
// slot. An extension that answers datagrams of its own here
// shares the response budget (echo_allowed), and nothing answered is longer than
// what asked.

ECHO_RATE :: 16    // datagrams of one address answered in a second
ECHO_SOURCES :: 64 // addresses whose rate is kept; the oldest goes for a new one

@(private)
Echo_Source :: struct {address:net.Address,second:time.Tick,count:int}

@(private)
Echo :: struct {
    sources:[ECHO_SOURCES]Echo_Source, // of the thread that reads the port
}

// What came to the UDP of the server and is not of a connection (kai.udp_serve).
@(private)
echo_datagram :: proc(data:rawptr,bytes:[]u8,from:net.Endpoint) {
    sv:=(^Server)(data)
    if x:=&sv.options.extension;x.datagram!=nil && x.datagram(x.data,sv,bytes,from) {return}
    if len(bytes)!=kai.ECHO_BYTES || string(bytes[:5])!=kai.ECHO_PROBE {return}
    token:[kai.ECHO_TOKEN]u8
    copy(token[:],bytes[5:])
    if token=={} || !echo_allowed(&sv.echo,from.address) {return}
    seen:=echo_candidate(from)
    found:=false
    sync.mutex_lock(&sv.lock)
    for &x in sv.slots {
        if !x.open || !x.proved || x.live.token!=token {continue}
        if time.tick_diff(time.tick_now(),x.live.token_until)>0 {
            x.live.echoed=seen
            found=true
        }
        break
    }
    sync.mutex_unlock(&sv.lock)
    if !found {return}
    copy(bytes[:5],kai.ECHO_REPLY)
    kai.udp_answer(&sv.udp,bytes,from)
}

// Whether one more datagram of address is answered this second.
echo_allowed :: proc(ec:^Echo,address:net.Address) -> bool {
    now:=time.tick_now()
    oldest:=0
    for &x,k in ec.sources {
        if x.count>0 && x.address==address {
            if time.tick_diff(x.second,now)>=time.Second {x.second,x.count=now,0}
            x.count+=1
            return x.count<=ECHO_RATE
        }
        if x.count==0 || time.tick_diff(x.second,ec.sources[oldest].second)>0 {oldest=k}
    }
    ec.sources[oldest]={address,now,1}
    return true
}

// An endpoint as a candidate of a live session: IPv4 as ::ffff:a.b.c.d.
@(private)
echo_candidate :: proc(from:net.Endpoint) -> (c:kai.Session_Candidate) {
    return {kai.ip_of(from.address),u16le(from.port)}
}
