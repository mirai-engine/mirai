package hub

import "core:sync"
import "mirai:kai"
import "mirai:kai/authority"

PAIR_SECONDS :: 600
PAIR_MAX :: 4096
@(private)
Pair :: struct {hash:[32]u8,user:kai.Principal_Id,by:kai.Key,expires:i64}
@(private)
Pairs :: struct {entries:[dynamic]Pair,make_rate,redeem_rate:Rate_Table}

// Both redemption endpoints share a budget. Membership operations run
// under membership_lock, including checking and consuming a code.
@(private)
code_allowed :: proc(se:^Caller,now:i64,make_code:=false) -> bool {
    rates:=&se.sv.pairs.redeem_rate
    if make_code {rates=&se.sv.pairs.make_rate}
    ip:=rate_ip(kai.ip_of(se.c.remote.address))
    return rate_take(rates,([16]u8)(ip),now/1_000_000_000,60,30)
}

@(private)
request_pair :: proc(se:^Caller,kind:kai.Msg,id:u32,r:^kai.Reader,now:i64) -> bool {
    sv:=se.sv
    b:=sv.backing
    p:=&sv.pairs
    if !code_allowed(se,now,kind==.Pair_Make) {return settle(se,id,.Busy)}
    if p.entries==nil {p.entries=make([dynamic]Pair,sv.allocator)}
    #reverse for x,i in p.entries {if x.expires<=now {unordered_remove(&p.entries,i)}}
    user:=authority.user_of(b,se.key)
    if kind==.Pair_Make {
        if !whole(r) {return false}
        if user=={} {return settle(se,id,.Unauthorized)}
        if len(p.entries)>=PAIR_MAX {return settle(se,id,.Busy)}
        code:=authority.code_make(2)
        hash,_:=authority.code_hash(code,2)
        for x in p.entries {if x.hash==hash {return settle(se,id,.Busy)}}
        if _,e:=append(&p.entries,Pair{hash,user,se.key,now+PAIR_SECONDS*1e9});e!=nil {return settle(se,id,.Out_Of_Memory)}
        return answer(se,id,transmute([]u8)code)
    }
    code:=kai.read_sized(r)
    device:=kai.read_sized(r)
    if !whole(r) {return false}
    if user!={} {return settle(se,id,.Exists)}
    hash,ok:=authority.code_hash(code,2)
    if !ok {return settle(se,id,.Invalid_Argument)}
    for x,i in p.entries {
        if x.hash!=hash {continue}
        if authority.user_of(b,x.by)!=x.user {return settle(se,id,.Unauthorized)}
        e:=authority.user_device_add(b,x.user,{key=se.key,name=device,added_at=now})
        if e!=.None {return settle(se,id,e)}
        user=x.user
        unordered_remove(&p.entries,i)
        caller_admit(se)
        sync.mutex_lock(&sv.lock)
        account_event(sv,user)
        sync.mutex_unlock(&sv.lock)
        return answer(se,id,user[:])
    }
    return settle(se,id,.Missing)
}
