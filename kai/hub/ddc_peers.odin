package hub

import "core:mem"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:store"

@(private)
DDC_Peer :: struct {
    toolchain:store.Hash,
    token:[32]u8, // hash only, for rechecking expiry and revocation
}

// Registry operations run under sv.lock. A watch owns at most one entry.
@(private)
ddc_peers_drop :: proc(sv:^Server,slot:int) {
    if slot not_in sv.ddc_peers {return}
    delete_key(&sv.ddc_peers,slot)
    if len(sv.ddc_peers)==0 {
        delete(sv.ddc_peers)
        sv.ddc_peers=nil
    }
}

@(private)
ddc_writer :: proc(o:^authority.Team,key:kai.Principal_Id,p:DDC_Peer) -> bool {
    role:=authority.team_role(o,key)
    if role==.None {return false}
    if role>=.Writer && o.cache_policy!=.Tokens_Only {return true}
    if p.token!={} {
        for t in o.tokens {
            if t.hash==p.token && .Cache_Write in t.scopes && t.expires>time.now()._nsec {
                return true
            }
        }
    }
    return false
}

@(private)
ddc_prune :: proc(sv:^Server,team:kai.Team_Id,o:^authority.Team) {
    if len(sv.ddc_peers)==0 {return}
    for &x,i in sv.slots {
        if x.watch_team!=team {continue}
        if p,ok:=sv.ddc_peers[i];ok {
            if !x.watching || x.c==nil || !ddc_writer(o,authority.user_of(sv.backing,x.c.peer),p) {ddc_peers_drop(sv,i)}
        }
    }
}

@(private)
ddc_sources :: proc(se:^Caller,o:^authority.Team,ask:DDC_Peer,wan:bool,
                    out:^[kai.SOURCES_MAX]kai.Cache_Source) -> (n:int) {
    sv:=se.sv
    ddc_prune(sv,o.id,o)
    for lan in ([2]bool{true,false}) {
        if !lan && !wan {break}
        peers: for i,p in sv.ddc_peers {
            x:=&sv.slots[i]
            if x.watch_team!=o.id || p.toolchain!=ask.toolchain || x.c.peer==se.key {continue}
            if (kai.ip_of(se.c.remote.address)==kai.ip_of(x.c.remote.address))!=lan {continue}
            for prior in out[:n] {if prior.key==x.c.peer {continue peers}}
            m:=kai.Meeting{source={se.key,se.c.node},revision=p.toolchain}
            if !event_put(x,o.id,.Meet,mem.ptr_to_bytes(&m)) {continue}
            kai.link_introduce(&sv.link,se.c.node,x.c.node,.Direct)
            out[n]={source={x.c.peer,x.c.node},lan=u8(lan)}
            n+=1
            if n==len(out) {return}
        }
    }
    return
}

@(private)
request_ddc :: proc(se:^Caller,kind:kai.Msg,id:u32,team:kai.Team_Id,r:^kai.Reader) -> bool {
    p:=DDC_Peer{toolchain=kai.read_value(r,store.Hash)}
    write:=kind==.Cache_Holds
    wan:=false
    if !write {wan=kai.read_value(r,u8)!=0}
    if !whole(r) || !write && p.toolchain=={} {return false}
    // Introductions never inherit a cached standing from before a revocation.
    se.standing={}
    if !session_may(se,team,kai.CACHE,write) {return settle(se,id,.Unauthorized)}
    sv:=se.sv
    o,e:=authority.team_read(sv.backing,team)
    if e!=.None {return settle(se,id,e)}
    if write {
        for t in se.tokens {
            if t.team==team && .Cache_Write in t.scopes {p.token=authority.secret_hash(t.secret)}
        }
        sync.mutex_lock(&sv.lock)
        x:=&sv.slots[se.slot]
        allowed:=x.watching && x.watch_repo=={} && x.watch_team==team && ddc_writer(&o,authority.user_of(sv.backing,se.key),p)
        if allowed {
            if p.toolchain=={} {
                ddc_peers_drop(sv,se.slot)
            } else {
                if sv.ddc_peers==nil {sv.ddc_peers=make(map[int]DDC_Peer,sv.allocator)}
                sv.ddc_peers[se.slot]=p
            }
        }
        sync.mutex_unlock(&sv.lock)
        if !allowed {return settle(se,id,.Unauthorized)}
        return answer(se,id)
    }
    out:[kai.SOURCES_MAX]kai.Cache_Source
    sync.mutex_lock(&sv.lock)
    n:=ddc_sources(se,&o,p,wan,&out)
    sync.mutex_unlock(&sv.lock)
    return answer(se,id,{u8(n)},mem.slice_to_bytes(out[:n]))
}
