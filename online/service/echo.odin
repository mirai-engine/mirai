package service

import "core:crypto"
import "core:net"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/hub"
import wire "mirai:net"

// The Play probes the server's UDP port answers: a token is given over Play
// Noise, and what is sent back names the address the probe came from.
@(private)
Play_Echo :: struct {
    lock:sync.Mutex,
    tokens:[256]struct {token:[16]u8,ip:kai.Ip,issued:time.Tick},
}

@(private)
PLAY_ECHO_LIFE :: 5*time.Second
@(private)
PLAY_ECHO_PER_IP :: 4

@(private)
echo_issue :: proc(sv:^Service,ip:kai.Ip,out:^wire.Play_Echo_Token) -> bool {
    ec:=&sv.play_echo
    sync.mutex_lock(&ec.lock)
    defer sync.mutex_unlock(&ec.lock)
    now:=time.tick_now()
    bucket:=hub.rate_ip(ip)
    slot,count:=0,0
    for &x,i in ec.tokens {
        if x.token=={} || time.tick_diff(x.issued,now)>=PLAY_ECHO_LIFE {
            slot=i
            continue
        }
        if hub.rate_ip(x.ip)==bucket {
            count+=1
            if count>=PLAY_ECHO_PER_IP {return false}
        }
        victim:=&ec.tokens[slot]
        if victim.token!={} && time.tick_diff(x.issued,victim.issued)>0 {slot=i}
    }
    crypto.rand_bytes(out.token[:])
    if out.token=={} {return false}
    ec.tokens[slot]={out.token,ip,now}
    out.port=u16le(sv.port)
    return true
}

@(private)
echo_valid :: proc(ec:^Play_Echo,ip:kai.Ip,token:[16]u8) -> bool {
    sync.mutex_lock(&ec.lock)
    defer sync.mutex_unlock(&ec.lock)
    // A lost reply can be retried from the same host during observation.
    for x in ec.tokens {
        if x.token==token && x.ip==ip {return time.tick_since(x.issued)<PLAY_ECHO_LIFE}
    }
    return false
}

@(private)
service_datagram :: proc(data:rawptr,sv:^hub.Server,bytes:[]u8,from:net.Endpoint) -> bool {
    token,ok:=wire.play_echo_probe_read(bytes)
    if !ok {return false}
    if hub.echo_allowed(&sv.echo,from.address) && echo_valid(&(^Service)(data).play_echo,kai.ip_of(from.address),token) {
        if reply,valid:=wire.play_echo_reply(token,wire.address_from_endpoint(from));valid {kai.udp_answer(&sv.udp,reply[:],from)}
    }
    return true
}
