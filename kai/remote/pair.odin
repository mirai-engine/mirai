package remote

import "core:strings"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"

// Joining this device to an account that exists: it asks, shows a code, and
// waits until a device or a browser of the account approves it.

PAIR_POLL :: 2*time.Second // between two questions; an approval is told at once while the connection lasts

// What a device shows of the request it made. Its texts are in the temp
// allocator. approve_url is "" when the server has no web.
Pair_Request :: struct {code,approve_url:string,expires_ms:i64}

// What the server says of this device. user, handle and name: once Approved.
Pair_Answer :: struct {state:kai.Pair_State,user:kai.Principal_Id,handle,name:string}

// Asks to join an account as label. l hears of the approval too, as an Event of
// kind Account (event_wait), and the server ends it when the code expires.
pair_start :: proc(l:^Session,label:string) -> (x:Pair_Request,error:kai.Error) {
    w:=kai.writer_make(context.temp_allocator)
    kai.write_sized(&w,label)
    if w.failed {return {},.Out_Of_Memory}
    id:=watch_ask(l,.Pair_Start,w.data[:]) or_return
    l.held.pairing=true
    data:=answer_wait(l,id) or_return
    r:=kai.Reader{data=data}
    code,url:=kai.read_sized(&r),kai.read_sized(&r)
    x.expires_ms=i64(kai.read_value(&r,i64le))
    ok:=url=="" || strings.has_prefix(url,"https://") || strings.has_prefix(url,"http://")
    for c in transmute([]u8)url {ok&&=c>' ' && c<0x7f}
    if _,valid:=authority.code_hash(code,2);r.short || r.at!=len(data) || !valid || !ok {return {},session_fail(l,.Corrupt)}
    x.code=strings.clone(code,context.temp_allocator)
    x.approve_url=strings.clone(url,context.temp_allocator)
    return
}

// How the request of code goes, on any connection of the device that made it,
// as often as it asks.
pair_poll :: proc(l:^Session,code:string) -> (x:Pair_Answer,error:kai.Error) {
    w:=kai.writer_make(context.temp_allocator)
    kai.write_sized(&w,code)
    data:=send(l,.Pair_Poll,&w) or_return
    r:=kai.Reader{data=data}
    x.state=kai.read_value(&r,kai.Pair_State)
    x.user=kai.read_value(&r,kai.Principal_Id)
    x.handle=kai.read_sized(&r)
    x.name=kai.read_sized(&r)
    approved:=x.state==.Approved
    if r.short || r.at!=len(data) || x.state>max(kai.Pair_State) || approved!=(x.user!={}) ||
       approved && (!authority.handle_formed(x.handle) || !kai.name_valid(x.name)) {return {},session_fail(l,.Corrupt)}
    x.handle=strings.clone(x.handle,context.temp_allocator)
    x.name=strings.clone(x.name,context.temp_allocator)
    return
}

// Lets the device that shows code into the account of this one: its label.
pair_approve :: proc(l:^Session,code:string) -> (label:string,error:kai.Error) {
    w:=kai.writer_make(context.temp_allocator)
    kai.write_sized(&w,code)
    data:=send(l,.Pair_Approve,&w) or_return
    r:=kai.Reader{data=data}
    label=kai.read_sized(&r)
    if r.short || r.at!=len(data) || !kai.name_valid(label) {return "",session_fail(l,.Corrupt)}
    return strings.clone(label,context.temp_allocator),.None
}

// Joins this machine to an account of server, as device: show is given the
// request once, and this waits until it is approved (None), it expires
// (Expired) or cancel is set (Unreachable). The request is the device's and not
// the connection's, so a network that drops meanwhile loses nothing. A machine
// that is of an account already asks for nothing and refreshes it.
machine_pair :: proc(t:^Machine,server,device:string,show:proc(user:rawptr,x:Pair_Request),user:rawptr=nil,cancel:^bool=nil) -> kai.Error {
    stop:=cancel!=nil?cancel:t.cancel
    l:Session
    machine_dial(t,server,&l,stop) or_return
    defer session_close(&l)
    if _,e:=user_read(&l);e==.None {return machine_refresh(t,&l)}
    else if e!=.Unauthorized {return machine_said(t,&l,e)}
    x,xe:=pair_start(&l,device)
    if xe!=.None {return machine_said(t,&l,xe)}
    show(user,x)
    stopped :: proc(stop:^bool) -> bool {return stop!=nil && sync.atomic_load(stop)}
    for started:=time.tick_now();time.tick_since(started)<(kai.PAIR_SECONDS+30)*time.Second; {
        if l.c!=nil {event_wait(&l,PAIR_POLL)}
        else {
            for i:=0;i<10 && !stopped(stop);i+=1 {time.sleep(100*time.Millisecond)}
            if e:=machine_dial(t,server,&l,stop);e!=.None && e!=.Unreachable {return e}
        }
        if stopped(stop) {return machine_fail(t,.Unreachable,"the pairing was cancelled")}
        if l.c==nil {continue}
        a,e:=pair_poll(&l,x.code)
        if e==.Unreachable {
            if l.refusal!=.Busy {session_close(&l)}
            continue
        }
        if e!=.None {return machine_said(t,&l,e)}
        switch a.state {
        case .Pending:
        case .Approved: return machine_refresh(t,&l)
        case .Expired: return machine_fail(t,.Expired,"nobody approved the code in time: ask for another with "+kai.PROGRAM+" login")
        }
    }
    return machine_fail(t,.Unreachable,"the server did not answer while the code lasted: check the network and ask for another with "+kai.PROGRAM+" login")
}

machine_pair_approve :: proc(t:^Machine,code:string) -> (label:string,error:kai.Error) {
    l:Session
    machine_connect(t,&l) or_return
    defer session_close(&l)
    label,error=pair_approve(&l,code)
    if error!=.None {return "",machine_said(t,&l,error)}
    return label,machine_refresh(t,&l)
}
