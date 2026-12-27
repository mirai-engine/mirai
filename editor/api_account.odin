package editor

import "base:runtime"
import "core:fmt"
import vmem "core:mem/virtual"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "mirai:cook/build"
import ka "mirai:cook/kai"
import "mirai:editor/api"
import vcs "mirai:kai"
import "mirai:kai/remote"
import "mirai:online"

Api_Account_Params :: struct {
    server:string `mirai:"optional,label=Pinned host:port#key (MIRAI_KAI_SERVER or the official server by default)"`,
    handle:string `mirai:"optional,label=Username with or without @"`,
    display_name:string `mirai:"optional,label=Public display name"`,
    presence:string `mirai:"optional,label=Show online status to friends (on or off)"`,
    device:string `mirai:"optional,label=Name for this device"`,
    recovery_code:string `mirai:"optional,label=One unused recovery code"`,
    request_id:string `mirai:"optional,label=Pending request ID from account.me"`,
    public_key:string `mirai:"optional,label=Full device key in hex"`,
    short_code:string `mirai:"optional,label=Code shown on the new device"`,
    deny:bool `mirai:"optional,label=Reject this request"`,
    force:bool `mirai:"optional,label=Revoke the last device with saved recovery codes"`,
    user_id:string `mirai:"optional,label=Friend ID in hex"`,
    accept:bool `mirai:"optional,label=Accept a request or decline when false"`,
    unblock:bool `mirai:"optional,label=Remove a block"`,
    match_id:string `mirai:"optional,label=Hosted match ID from account.me"`,
    game_id,release_id,invite_token:string `mirai:"transient"`,
    expires:int `mirai:"optional,label=Lifetime in seconds from 1 to 86400 (default 600)"`,
}

Api_Account_Device :: struct {
    device_name,public_key:string,
    created_at,revoked_at:i64,
    current:bool,
}
Api_Account_Pending :: struct {device_name,request_id,public_key:string,expires_at:i64}
Api_Account_Match :: struct {match_id,game_id,release_id:string,joinable:bool}
Api_Account :: struct {
    user_id,handle,display_name:string,
    presence_opt_in:bool,
    devices:[]Api_Account_Device,
    pending:[]Api_Account_Pending,
    active_match:Api_Account_Match,
}
Api_Pair :: struct {request_id,public_key,short_code:string,expires_at:i64}
Api_Friend :: struct {user_id,handle,display_name:string,status:online.Friend_Status,online:bool}
Api_Friends :: struct {friends:[]Api_Friend}
Api_Match_Invite :: struct {
    invite_id,from_user,game_id,release_id,match_id,invite_token:string,
    expires_at:i64,
}
Api_Match_Invites :: struct {invites:[]Api_Match_Invite}
Api_Account_Success :: struct {ok:bool}

account_api_register :: proc(s:^Session,st:^Api_State) {
    done:=type_info_of(Api_Account_Success)
    for m in ([]struct{name,summary:string,result:^runtime.Type_Info,flags:api.Method_Flags}{
        {"account.me","Lists this account, devices, pending approvals and hosted match.",
         type_info_of(Api_Account),{.Read_Only}},
        {"account.register","Account UI only. Register a username and save the recovery codes.",
         done,{.Destructive}},
        {"account.profile","Changes display_name or presence (on or off).",done,{}},
        {"account.pair","Requests approval for this device by username.",type_info_of(Api_Pair),{}},
        {"account.approve","Account UI only. Approve or deny a pairing request.",
         done,{.Destructive}},
        {"account.revoke","Account UI only. Revoke a device. Save codes before revoking the last one.",
         done,{.Destructive}},
        {"account.recover","Account UI only. Link this device using a recovery code.",
         done,{.Destructive}},
        {"friends.list","Lists friendships, requests, blocks and opt-in presence.",
         type_info_of(Api_Friends),{.Read_Only}},
        {"friends.request","Requests friendship by username without project rights.",done,{}},
        {"friends.respond","Accepts or declines a request by user_id and accept.",done,{}},
        {"friends.remove","Removes a friendship or request by user_id.",done,{.Destructive}},
        {"friends.block","Blocks or unblocks a username or user_id.",done,{.Destructive}},
        {"friends.invite","Invites user_id to your hosted match_id.",done,{}},
        {"friends.invites","Lists unexpired incoming match invitations.",
         type_info_of(Api_Match_Invites),{.Read_Only}},
    }) {
        api_register(s,st,{name=m.name,summary=m.summary,flags=m.flags,
            params=type_info_of(Api_Account_Params),result=m.result,run=api_account})
    }
}

// A request owns the temporary storage of its replies until the editor replaces the view
// or has serialized the RPC response. Network waits never block the frame.
Account_Task :: struct {
    arena:vmem.Arena,
    allocator:runtime.Allocator,
    watch:^Account_Watch,
    worker:^thread.Thread,
    cancel,done:bool,
    ticket:u64,
    identity:vcs.Identity,
    method:string,
    params:Api_Account_Params,
    error:vcs.Error,
    why,web_url:string,
    me:Api_Account,
    registration:online.Registration,
    pair:Api_Pair,
    friends:Api_Friends,
    invites:Api_Match_Invites,
    labels:Account_Labels,
    match_game:Explore_Game,
    match_details:string,
    match_installed:bool,
    games:[dynamic]Explore_Game,
    after,next,more_problem:string,
    pages:^Account_Task, // arenas owning appended pages
    cover:[]u8,
    transfer:build.Release_Transfer,
    removing:^Explore_Game,
}

@(private)
account_watch_free :: proc(w:^Account_Watch) {
    if w==nil {return}
    sync.atomic_store(&w.cancel,true)
    thread.join(w.worker)
    thread.destroy(w.worker)
    account_task_free(w.pending)
    free(w,runtime.heap_allocator())
}

account_task_free :: proc(q:^Account_Task) {
    if q==nil {return}
    if q.worker!=nil {
        sync.atomic_store(&q.cancel,true)
        thread.join(q.worker)
        thread.destroy(q.worker)
    }
    account_watch_free(q.watch)
    for page:=q.pages;page!=nil; {
        next:=page.pages
        page.pages=nil
        account_task_free(page)
        page=next
    }
    vmem.arena_destroy(&q.arena)
    free(q,q.allocator)
}

account_start :: proc(t:^Kai_Team,method:string,params:Api_Account_Params,ticket:u64) -> string {
    a:=&t.account
    directory:=method=="explore.list" || method=="explore.more" || method=="explore.uninstall"
    if a.codes!=nil && !directory {return "Save and confirm your recovery codes first"}
    if a.task!=nil {return "Finish the current account request first"}
    p:=params
    if p.server=="" {p.server=vcs.default_server()}
    if _,_,ok:=vcs.server_parse(p.server);!ok && !directory {return "Set a server with host:port#key"}
    if p.device=="" {p.device=t.machine.device}
    if p.device=="" {p.device=kai_typed(t.fields.device[:],t.fields.device_length)}
    if p.device=="" {p.device="My computer"}
    q,e:=new(Account_Task)
    oom :: "Not enough memory for the account request"
    if e!=nil {return oom}
    q.allocator=context.allocator
    defer {if a.task!=q {account_task_free(q)}}
    if vmem.arena_init_growing(&q.arena)!=nil {return oom}
    for x in ([]^string{&p.server,&p.handle,&p.display_name,&p.device,&p.presence,&p.request_id,
                        &p.public_key,&p.short_code,&p.recovery_code,&p.user_id,&p.game_id,
                        &p.release_id,&p.match_id,&p.invite_token}) {
        x^,e=strings.clone(x^,vmem.arena_allocator(&q.arena))
        if e!=nil {return oom}
    }
    if method=="explore.more" {
        if a.catalog==nil || a.catalog.next=="" {return "Refresh the catalog."}
        q.after,e=strings.clone(a.catalog.next,vmem.arena_allocator(&q.arena))
        if e!=nil {return oom}
    }
    if (method=="explore.play" || method=="explore.install") && a.catalog!=nil {
        for &row in a.catalog.games {
            if row.params.game_id!=p.game_id || len(row.cover)==0 {continue}
            q.cover,e=make([]u8,len(row.cover),vmem.arena_allocator(&q.arena))
            if e!=nil {return oom}
            copy(q.cover,row.cover)
            break
        }
    }
    q.method,q.params,q.ticket,q.identity=method,p,ticket,t.machine.identity
    c:=runtime.default_context()
    c.allocator,c.logger=runtime.heap_allocator(),context.logger
    q.worker=thread.create_and_start_with_poly_data(q,account_worker,c)
    if q.worker==nil {return oom}
    a.task=q
    return ""
}

account_worker :: proc(q:^Account_Task) {
    defer vcs.thread_end()
    defer sync.atomic_store(&q.done,true)
    context.temp_allocator=vmem.arena_allocator(&q.arena)
    if q.method=="account.web" {
        machine:=remote.Machine{identity=q.identity,server=q.params.server,
                                cancel=&q.cancel,allocator=context.allocator}
        q.identity={}
        token,origin,e:=remote.machine_web_token(&machine)
        q.error=e
        if e==.Unreachable {q.why="Could not reach Kai. Check your connection and try again."}
        else if e!=.None {q.why=machine.why!=""?machine.why:vcs.error_text(e)}
        else {
            q.web_url=account_web_url(machine.server,origin,token)
            if q.web_url=="" {q.why="This Kai server needs a valid --http-public URL."}
        }
        return
    }
    l:remote.Session
    defer remote.session_close(&l)
    if q.method=="explore.uninstall" {
        q.identity={}
        q.why=explore_uninstall(build.release_default_root(),q.params.game_id)
        return
    }
    if q.method=="explore.list" || q.method=="explore.more" || q.method=="explore.play" ||
       q.method=="explore.install" {
        q.identity={}
        q.why=explore_worker(q,&l)
        return
    }
    q.error=remote.session_open(&l,q.params.server,q.identity,&q.cancel)
    q.identity={}
    if q.error==.None && (q.method=="match.inspect" || q.method=="match.play") {
        q.why=match_worker(q,&l)
        return
    }
    local_view:=q.ticket==0 && q.method=="account.me"
    watch,pairing:bool
    if q.error==.None && local_view {watch,pairing,q.error=account_view_watch(&l)}
    if q.error==.None {q.error=account_execute(q,&l)}
    if q.ticket==0 && q.me.user_id!="" {account_labels(q)}
    if q.error==.None && q.ticket==0 && q.method=="account.pair" {
        pairing=online.account_pair_watch(&l)==.None
        watch=pairing
    }
    if watch && (q.error==.None || pairing) {
        if e:=account_listen(q,&l,pairing);e!=.None {q.error=e}
    }
    if q.error!=.None {q.me={};q.why=fmt.tprintf("%s %s",vcs.error_text(q.error),l.why)}
}

// Subscribes to the account of this device or, while it has none, to its pending
// pairing request, which leaves the error Unauthorized.
@(private)
account_view_watch :: proc(l:^remote.Session) -> (watch,pairing:bool,error:vcs.Error) {
    error=online.account_watch(l)
    if error==.Unauthorized {
        #partial switch e:=online.account_pair_watch(l);e {
        case .None: return true,true,.Unauthorized
        case .Missing:
        case .Unauthorized: error=online.account_watch(l) // approved between both requests
        case: error=e
        }
    }
    // A server without a seat for the watch still answers the snapshot.
    if error==.Unreachable && l.refusal==.Busy {return false,false,.None}
    return error==.None,false,error
}

// The displayed snapshot owns the subscription. Its worker publishes just the
// newest complete snapshot, independently of downloads and interactive requests.
Account_Watch :: struct {
    session:remote.Session,
    worker:^thread.Thread,
    pending:^Account_Task,
    pairing,cancel,refresh,ended:bool,
}

@(private)
account_listen :: proc(q:^Account_Task,l:^remote.Session,pairing:bool) -> vcs.Error {
    w,e:=new(Account_Watch)
    if e!=nil {return .Out_Of_Memory}
    w.session,w.pairing=l^,pairing
    w.session.cancel=&w.cancel
    c:=runtime.default_context()
    c.allocator,c.logger=context.allocator,context.logger
    w.worker=thread.create_and_start_with_poly_data(w,account_watch_run,c)
    if w.worker==nil {free(w);return .Out_Of_Memory}
    q.watch,l^=w,{}
    return .None
}

// The silence that ends a burst of events: short, for an invitation shows after it.
ACCOUNT_BURST_QUIET :: 30*time.Millisecond

@(private)
account_watch_run :: proc(w:^Account_Watch) {
    defer vcs.thread_end()
    defer sync.atomic_store(&w.ended,true)
    l:=&w.session
    defer remote.session_close(l)
    for !sync.atomic_load(&w.cancel) {
        free_all(context.temp_allocator)
        event,e:=remote.event_wait(l,remote.RECEIVE_SLICE,5*time.Second)
        if e!=.None {return}
        if !sync.atomic_exchange(&w.refresh,false) && !event.lost && event.kind==.None {continue}
        if w.pairing {
            if event.lost {continue}
            return
        }
        // One refresh answers a whole burst and what came during the last refresh.
        for began:=time.tick_now();(event.lost || event.kind!=.None) &&
            time.tick_since(began)<time.Second; {
            event,e=remote.event_wait(l,ACCOUNT_BURST_QUIET,5*time.Second)
            if e!=.None {return}
        }
        q,me:=new(Account_Task)
        if me!=nil {return}
        q.allocator,q.method=context.allocator,"account.me"
        if vmem.arena_init_growing(&q.arena)!=nil {free(q);return}
        {
            context.temp_allocator=vmem.arena_allocator(&q.arena)
            q.params.server,me=strings.clone(l.server,context.temp_allocator)
            if me!=nil {account_task_free(q);return}
            q.error=account_execute(q,l)
            if q.error==.None {account_labels(q)}
        }
        if q.error!=.None {account_task_free(q);return}
        account_task_free(sync.atomic_exchange(&w.pending,q))
    }
}

account_execute :: proc(q:^Account_Task,l:^remote.Session) -> vcs.Error {
    p:=q.params
    user:vcs.Principal_Id
    key:vcs.Key
    if p.user_id!="" && (!vcs.hex_parse(p.user_id,user[:]) || user=={}) {return .Invalid_Argument}
    a:=context.temp_allocator
    switch q.method {
    case "account.register":
        handle,valid:=online.account_handle(p.handle,true)
        if !valid || !vcs.name_valid(p.display_name) {return .Invalid_Argument}
        q.registration=online.account_register(l,handle,p.display_name,p.device) or_return
    case "account.pair":
        req:=online.account_pair_request(l,p.handle,p.device) or_return
        q.pair={ka.hex(req.request_id[:]),ka.hex(l.identity.key[:]),req.short_code,req.expires_at}
    case "account.recover": return online.account_recover(l,p.handle,p.recovery_code,p.device)
    case "account.approve":
        id:online.Pair_Request_Id
        if !vcs.hex_parse(p.request_id,id[:]) || !vcs.hex_parse(p.public_key,key[:]) ||
           !p.deny && len(p.short_code)!=8 {return .Invalid_Argument}
        return online.account_pair_approve(l,id,key,p.short_code,!p.deny)
    case "account.revoke":
        if !vcs.hex_parse(p.public_key,key[:]) {return .Invalid_Argument}
        return online.account_device_revoke(l,key,p.force)
    case "account.profile":
        if p.presence!="" && p.presence!="on" && p.presence!="off" ||
           p.display_name=="" && p.presence=="" {return .Invalid_Argument}
        m:=online.account_me(l) or_return
        if p.display_name!="" {m.display_name=p.display_name}
        if p.presence!="" {m.presence_opt_in=p.presence=="on"}
        return online.account_profile_set(l,m.display_name,m.presence_opt_in)
    case "friends.request": return online.friend_request(l,p.handle)
    case "friends.respond","friends.remove","friends.invite","friends.block":
        if q.method=="friends.block" && p.handle!="" {
            if user!={} {return .Invalid_Argument}
            return online.friend_block(l,p.handle,!p.unblock)
        }
        if user=={} {return .Invalid_Argument}
        if q.method=="friends.block" {return online.friend_block(l,user,!p.unblock)}
        if q.method=="friends.respond" {return online.friend_respond(l,user,p.accept)}
        if q.method=="friends.remove" {return online.friend_remove(l,user)}
        match:online.Match_Id
        if !vcs.hex_parse(p.match_id,match[:]) || p.expires<0 || p.expires>86400 {
            return .Invalid_Argument
        }
        return online.friend_match_invite(l,user,match,p.expires==0?600:p.expires)
    case "account.me","friends.list","friends.invites":
        if q.method=="account.me" {
            m:=online.account_me(l) or_return
            r:=&q.me
            r.user_id,r.handle=ka.hex(m.user[:]),m.handle
            r.display_name,r.presence_opt_in=m.display_name,m.presence_opt_in
            if x:=&m.active_match;x.match_id!={} {
                r.active_match={ka.hex(x.match_id[:]),ka.hex(x.game_id[:]),
                                ka.hex(x.release_id[:]),x.joinable}
            }
            devices,de:=make([]Api_Account_Device,len(m.devices),a)
            pending,pe:=make([]Api_Account_Pending,len(m.pending),a)
            if de!=nil || pe!=nil {return .Out_Of_Memory}
            for &d,i in m.devices {
                devices[i]={d.device_name,ka.hex(d.public_key[:]),d.created_at,d.revoked_at,
                            d.public_key==l.identity.key}
            }
            for &d,i in m.pending {
                pending[i]={d.device_name,ka.hex(d.request_id[:]),
                            ka.hex(d.public_key[:]),d.expires_at}
            }
            r.devices,r.pending=devices,pending
        }
        if q.method=="friends.list" || q.ticket==0 {
            rows:=online.friend_list(l) or_return
            friends,e:=make([]Api_Friend,len(rows),a)
            if e!=nil {return .Out_Of_Memory}
            for &f,i in rows {
                friends[i]={ka.hex(f.user[:]),f.handle,f.display_name,f.status,f.online}
            }
            q.friends.friends=friends
        }
        if q.method=="friends.invites" || q.ticket==0 {
            rows:=online.friend_invites_poll(l) or_return
            invites,e:=make([]Api_Match_Invite,len(rows),a)
            if e!=nil {return .Out_Of_Memory}
            for &x,i in rows {
                invites[i]={ka.hex(x.invite_id[:]),ka.hex(x.from_user[:]),ka.hex(x.game_id[:]),
                    ka.hex(x.release_id[:]),ka.hex(x.match_id[:]),x.invite_token,x.expires_at}
            }
            q.invites.invites=invites
        }
    case: return .Invalid_Argument
    }
    return .None
}

api_account :: proc(s:^Session,call:^api.Call) {
    name:=call.method.name
    st:=api_state(s)
    person:=st!=nil && st.person
    switch name {
    case "account.register","account.recover","account.approve","account.revoke":
        // As_User controls edit attribution. Only a local command sets person.
        if !person || st.stepping || st.in_call>1 {
            api.call_fail(call,api.INVALID_REQUEST,"Use Projects > Account for this account action")
            return
        }
    }
    if _,why:=kai_team_of(s);why!="" {api.call_fail(call,api.NOT_NOW,why);return}
    t:=s.kai.team
    a:=&t.account
    p:=api.call_params(call,Api_Account_Params)^
    if call.kept==0 {
        if !person && !call.can_wait {
            api.call_fail(call,api.INVALID_REQUEST,"Send account requests individually")
            return
        }
        if name=="friends.respond" && !api.call_given(call,"accept") {
            api.call_fail(call,api.INVALID_PARAMS,"Pass accept as true or false")
            return
        }
        if person {p.server=account_server(t)}
        ticket:u64
        if !person {call.server.ticket+=1;ticket=call.server.ticket}
        if why:=account_start(t,name,p,ticket);why!="" {
            api.call_fail(call,api.NOT_NOW,why)
            return
        }
        call.kept,call.waits=ticket,!person
        return
    }
    q:=a.task
    if q==nil || q.ticket!=call.kept {
        api.call_fail(call,api.SERVER_ERROR,"Account request interrupted")
        return
    }
    if !sync.atomic_load(&q.done) {call.waits=true;return}
    a.task=nil
    if q.error!=.None {
        api.call_fail(call,q.error==.Invalid_Argument?api.INVALID_PARAMS:api.SERVER_ERROR,q.why)
        account_task_free(q)
        return
    }
    // The API serializes borrowed strings immediately after this handler returns.
    account_task_free(a.reply)
    a.reply=q
    switch name {
    case "account.me": api.call_result(call,Api_Account)^=q.me
    case "account.pair": api.call_result(call,Api_Pair)^=q.pair
    case "friends.list": api.call_result(call,Api_Friends)^=q.friends
    case "friends.invites": api.call_result(call,Api_Match_Invites)^=q.invites
    case:
        api.call_result(call,Api_Account_Success).ok=true
        if q.params.server==account_server(t) {account_changed_here(t)}
    }
}
