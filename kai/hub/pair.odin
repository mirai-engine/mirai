package hub

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"

// A device asks to join an account: it starts a request over UDP and shows its
// code, and who holds the account approves the code from a device of it (UDP)
// or from a browser signed in to it (HTTP). Both find the request here, in the
// one table there is, under membership_lock.

PAIR_MAX :: 500       // requests that wait, in all
PAIR_PER_ADDRESS :: 5 // and from one address
CODE_CONFIRMATION :: "code_confirmation_required"

// The key is the one the asker's connection proved. Who it was approved for is
// in the catalog alone, so an answer to a poll outlives this entry and the server.
@(private)
Pending_Device :: struct {
    hash:[32]u8, // of the code
    key:kai.Key,
    ip:kai.Ip,   // rate_ip
    label:Web_Name,
    expires:i64, // ns
    done:bool,   // approved: kept so that asking again is answered the same, and counted no more
}
@(private)
Pairs :: struct {entries:[dynamic]Pending_Device,start_rate,poll_rate,code_rate:Rate_Table}

@(private)
pair_allowed :: proc(se:^Caller,rates:^Rate_Table,now:i64,limit:int) -> bool {
    return rate_take(rates,([16]u8)(rate_ip(kai.ip_of(se.c.remote.address))),now/1_000_000_000,60,limit)
}

// What takes a code over UDP, of a device or an invitation, shares one budget.
@(private)
code_allowed :: proc(se:^Caller,now:i64) -> bool {return pair_allowed(se,&se.sv.pairs.code_rate,now,30)}

// The request of code that is still open at now.
@(private)
pair_find :: proc(sv:^Server,code:string,now:i64) -> (x:^Pending_Device,error:authority.Error) {
    list:=&sv.pairs.entries
    #reverse for p,i in list {if p.expires<=now {unordered_remove(list,i)}}
    hash,ok:=authority.code_hash(code,2)
    if !ok {return nil,.Invalid_Argument}
    for &p in list {if p.hash==hash {return &p,.None}}
    return nil,.Missing
}

// Opens the request of key, in place of the one it had.
@(private)
pair_open :: proc(sv:^Server,key:kai.Key,ip:kai.Ip,label:string,now:i64) -> (code:string,error:authority.Error) {
    if !kai.name_valid(label) {return "",.Invalid_Argument}
    list:=&sv.pairs.entries
    if list^==nil {list^=make([dynamic]Pending_Device,sv.allocator)}
    near:=0
    #reverse for p,i in list {
        if p.expires<=now || p.key==key {unordered_remove(list,i)}
        else if p.ip==ip && !p.done {near+=1}
    }
    if len(list)>=PAIR_MAX || near>=PAIR_PER_ADDRESS {return "",.Busy}
    x:=Pending_Device{key=key,ip=ip,expires=now+kai.PAIR_SECONDS*1e9}
    copy(x.label[:],label)
    code=authority.code_make(2)
    x.hash,_=authority.code_hash(code,2)
    for p in list {if p.hash==x.hash {return "",.Busy}}
    if _,e:=append(list,x);e!=nil {return "",.Out_Of_Memory}
    return
}

// Binds the device of code to user and tells both. Approving again what this
// user approved is no error: the first answer may have been lost.
@(private)
pair_approve :: proc(sv:^Server,user:kai.Principal_Id,code:string,now:i64) -> (label:string,error:authority.Error) {
    x:=pair_find(sv,code,now) or_return
    label=web_name_text(x.label)
    held,revoked:=authority.device_lookup(sv.backing,x.key)
    if revoked || held!={} {return label,!revoked && held==user?.None:.Exists}
    authority.user_device_attach_as(sv.backing,user,x.key,label,now) or_return
    x.done=true
    sync.mutex_lock(&sv.lock)
    account_event(sv,user)
    account_event(sv,{},x.key)
    sync.mutex_unlock(&sv.lock)
    return
}

// The page where a browser approves code; "" when this server has none.
@(private)
pair_url :: proc(sv:^Server,code:string) -> string {
    origin:=strings.trim_suffix(sv.options.http_public,"/")
    return sv.options.http=="" || origin==""?"":fmt.tprintf("%s/pair/%s",origin,code)
}

// The connection that asked hears of its approval as an Event of the request id,
// and ends with the request, so nobody keeps a guest's seat by asking.
@(private)
pair_watch :: proc(se:^Caller,id:u32) {
    sv:=se.sv
    sync.mutex_lock(&sv.lock)
    defer sync.mutex_unlock(&sv.lock)
    x:=&sv.slots[se.slot]
    if se.outbox==nil {
        // Without memory for it the device still learns by asking.
        if account_watch(se,id,{})!=.None {return}
    } else if x.watch_user!={} || x.watch_team!={} {return}
    x.watch_id=id
    se.watch_until=time.tick_add(time.tick_now(),kai.PAIR_SECONDS*time.Second)
}

@(private)
request_pair :: proc(se:^Caller,kind:kai.Msg,id:u32,r:^kai.Reader,user:kai.Principal_Id,now:i64) -> bool {
    sv:=se.sv
    text:=kai.read_sized(r) // the label of a start, else the code
    if !whole(r) {return false}
    w:=kai.writer_make(context.temp_allocator)
    #partial switch kind {
    case .Pair_Start:
        if !pair_allowed(se,&sv.pairs.start_rate,now,30) {return refuse(se,id,.Busy,"too many requests from this address: wait a minute")}
        if user!={} {return refuse(se,id,.Exists,"this device is linked to an account already")}
        code,e:=pair_open(sv,se.key,rate_ip(kai.ip_of(se.c.remote.address)),text,now)
        if e==.Busy {return refuse(se,id,.Busy,"too many devices wait to be approved: approve one, or try again in some minutes")}
        if e!=.None {return settle(se,id,e)}
        pair_watch(se,id)
        kai.write_sized(&w,code)
        kai.write_sized(&w,pair_url(sv,code))
        kai.write_value(&w,i64le(now/WEB_MS+kai.PAIR_SECONDS*1000))
    case .Pair_Poll:
        if !pair_allowed(se,&sv.pairs.poll_rate,now,180) {return settle(se,id,.Busy)}
        state:=kai.Pair_State.Approved
        u:authority.User
        if user=={} {
            x,e:=pair_find(sv,text,now)
            if e!=.None && e!=.Missing {return settle(se,id,e)}
            // Another device's code is answered as one that never was.
            state=x!=nil && x.key==se.key?.Pending:.Expired
        } else {
            e:authority.Error
            if u,e=authority.user_read(sv.backing,user);e!=.None {return settle(se,id,e)}
            caller_admit(se)
        }
        kai.write_value(&w,state)
        kai.write_value(&w,u.id)
        kai.write_sized(&w,u.handle)
        kai.write_sized(&w,u.name)
    case .Pair_Approve:
        if user=={} {return settle(se,id,.Unauthorized)}
        if !code_allowed(se,now) {return settle(se,id,.Busy)}
        label,e:=pair_approve(sv,user,text,now)
        if e==.Missing {return refuse(se,id,.Missing,"no device waits with that code: it expired, or it is another")}
        if e!=.None {return settle(se,id,e)}
        kai.write_sized(&w,label)
    }
    if w.failed {return settle(se,id,.Out_Of_Memory)}
    return answer(se,id,w.data[:])
}

// What a browser signed in to an account sees of a request and approves it with.
// One that comes from another address than the browser may be somebody else's,
// who sent its link: then the code has to be typed from the device's screen,
// and nothing here says it.
@(private)
web_pair_route :: proc(q:^HTTP_Request,tail:string,now:i64) -> HTTP_Response {
    sv:=q.sv
    switch tail {
    case "pending":
        if q.method!="GET" {return http_error(405)}
        if q.user.id=={} {return http_error(401)}
        x,e:=pair_find(sv,q.query["code"],now)
        if e!=.None {return web_result(e)}
        if user,revoked:=authority.device_lookup(sv.backing,x.key);revoked || user!={} {return http_error(409)}
        same:=x.ip==q.ip
        return http_json(struct {label:string,expires_ms:i64,same_ip,require_code_confirm:bool}{
            web_name_text(x.label),x.expires/WEB_MS,same,!same})
    case "approve":
        if q.method!="POST" {return http_error(405)}
        if err:=web_recent(q,now);err.status!=0 {return err}
        input:struct {code,confirm_code:string}
        if !web_body(q,&input) {return http_error(400)}
        x,e:=pair_find(sv,input.code,now)
        if e!=.None {return web_result(e)}
        if x.ip!=q.ip {
            typed,_:=authority.code_hash(input.confirm_code,2)
            if typed!=x.hash {return http_error(403,CODE_CONFIRMATION)}
        }
        _,e=pair_approve(sv,q.user.id,input.code,now)
        return web_result(e)
    }
    return http_error(404)
}
