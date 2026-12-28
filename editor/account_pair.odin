package editor

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import ka "mirai:cook/kai"
import "mirai:editor/api"
import vcs "mirai:kai"
import "mirai:kai/client"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:store"

// Signing this device in to an account that exists: it asks the server, shows
// a code and waits on a thread of its own, for up to vcs.PAIR_SECONDS, until a
// browser or a device of the account approves it. The account requests of the
// launcher go on meanwhile.
Account_Pairing :: struct {
    worker:^thread.Thread,
    store:^store.Store,
    server:[256]u8,
    device:[vcs.NAME_MAX+1]u8,
    cancel,shown,done:bool, // atomic; the worker writes what each says before it
    // Of the request, once shown.
    code:[16]u8,
    code_length:int,
    url:[512]u8, // where a browser approves it; empty without a web to trust
    url_length:int,
    expires_at:i64, // Unix seconds
    // Once done.
    error:vcs.Error,
    why:[KAI_TEXT]u8,
    why_length:int,
    // Of the frames.
    browse:bool, // opens url as soon as there is one
    ticket:u64,  // of the call that waits for the code
    left:i64,    // seconds, as the last frame that drew them said
}

account_pair_code :: proc(p:^Account_Pairing) -> string {return string(p.code[:p.code_length])}

// "" or why it does not start. A request that waits already goes on.
account_pair_start :: proc(t:^Kai_Team,server,device:string,browse:bool) -> string {
    a:=&t.account
    if t.recovery.length>0 {return "Save and confirm your recovery code first"}
    if a.pairing!=nil {
        if sync.atomic_load(&a.pairing.cancel) {return "The last request is still ending. Try again in a moment."}
        return ""
    }
    at:=server!=""?server:account_server(t)
    if _,_,ok:=vcs.server_parse(at);!ok || len(at)>=len(Account_Pairing{}.server) {return "Set a server with host:port#key"}
    name:=device
    if name=="" {name=t.machine.device}
    if name=="" {name=kai_typed(t.fields.device[:],t.fields.device_length)}
    if name=="" {name="My computer"}
    if !vcs.name_valid(name) {return "Choose another device name"}
    p,e:=new(Account_Pairing,runtime.heap_allocator())
    if e!=nil {return "Not enough memory for the account request"}
    p.store,p.browse=t.machine.store,browse
    base.text_set(p.server[:],at)
    base.text_set(p.device[:],name)
    c:=runtime.default_context()
    c.allocator,c.logger=runtime.heap_allocator(),context.logger
    p.worker=thread.create_and_start_with_poly_data(p,account_pair_run,c)
    if p.worker==nil {
        free(p,runtime.heap_allocator())
        return "Not enough memory for the account request"
    }
    a.pairing=p
    return ""
}

// Waits for its thread, which a cancel ends at its next look at the server.
account_pair_free :: proc(p:^Account_Pairing) {
    if p==nil {return}
    sync.atomic_store(&p.cancel,true)
    thread.join(p.worker)
    thread.destroy(p.worker)
    free(p,runtime.heap_allocator())
}

@(private="file")
account_pair_run :: proc(p:^Account_Pairing) {
    defer vcs.thread_end()
    defer sync.atomic_store(&p.done,true)
    m:remote.Machine
    if p.error=remote.machine_open(&m,p.store);p.error==.None {
        p.error=client.pair(&m,base.text_get(p.server[:]),base.text_get(p.device[:]),account_pair_show,p,&p.cancel)
    }
    if p.error!=.None {p.why_length=kai_text_put(p.why[:],ka.machine_said(&m,p.error))}
    if m.store!=nil {remote.machine_close(&m)}
}

@(private="file")
account_pair_show :: proc(user:rawptr,x:remote.Pair_Request) {
    p:=(^Account_Pairing)(user)
    p.code_length=copy(p.code[:],x.code)
    if len(x.approve_url)<=len(p.url) && account_pair_url_valid(x.approve_url,x.code) {
        p.url_length=copy(p.url[:],x.approve_url)
    }
    p.expires_at=x.expires_ms/1000
    sync.atomic_store(&p.shown,true)
}

// The page of code on the web of the server, and nothing else a server may say.
@(private)
account_pair_url_valid :: proc(url,code:string) -> bool {
    page:=strings.concatenate({"/pair/",code},context.temp_allocator)
    return code!="" && strings.has_suffix(url,page) && account_web_origin(url[:len(url)-len(page)])
}

// Between frames: the browser opens once, and a request that ended signs the
// launcher in or says why not.
@(private)
account_pair_poll :: proc(s:^Session,t:^Kai_Team) {
    p:=t.account.pairing
    if p==nil {return}
    shown:=sync.atomic_load(&p.shown)
    if shown && p.browse {
        p.browse=false
        if p.url_length>0 {account_web_open(s,string(p.url[:p.url_length]))}
        editor_ui_wake(s)
    }
    if left:=p.expires_at-time.to_unix_seconds(time.now());shown && left!=p.left {
        p.left=left
        if s.projects!=nil && s.projects.shown && s.projects.view==.Account {editor_ui_wake(s)}
    }
    if !sync.atomic_load(&p.done) {return}
    if p.ticket!=0 {
        if st:=api_state(s);st!=nil && api.kept_waits(&st.server,p.ticket) {return}
    }
    t.account.pairing=nil
    editor_ui_wake(s)
    if p.error==.None {
        kai_team_wrote(s)
        t.account.refresh=true
        notify(s,strings.concatenate({"Signed in as @",t.machine.handle},context.temp_allocator))
    } else if !sync.atomic_load(&p.cancel) {notify(s,string(p.why[:p.why_length]))}
    account_pair_free(p)
}
