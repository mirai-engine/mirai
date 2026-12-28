package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import ka "mirai:cook/kai"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:online"
import "mirai:store"

ACCOUNT_USAGE :: "account me | profile [--display-name NAME] [--presence on|off] | " +
    "revoke PUBLIC_KEY [--server host:port#key]"
FRIENDS_USAGE :: "friends list | add @HANDLE | accept ID | decline ID | remove ID | " +
    "block @HANDLE|ID [--unblock] | invite ID --match ID " +
    "[--expires SECONDS] | invites [--server host:port#key]"
ACCOUNT_NONE :: "This device has no account there. Run mirai kai login to join yours, " +
    "or mirai kai signup --handle NAME to create one"

// The account is the user of Kai that mirai kai signup, login and approve work
// on: these commands add what Mirai keeps of it and its friends.
cmd_account :: proc(root:string,args:[]string) -> int {return account_command(args,false)}
cmd_friends :: proc(root:string,args:[]string) -> int {return account_command(args,true)}

Account_Options :: struct {
    verb,server,name,presence,match:string,
    args:[]string,
    unblock:bool,
    seconds:int,
}

account_parse :: proc(args:[]string,friends:bool) -> (p:Account_Options,ok:bool) {
    if len(args)==0 {return}
    p.verb=args[0]
    p.seconds=600
    n:=0
    if friends {
        switch p.verb {
        case "list","invites":
        case "add","accept","decline","remove","block","invite": n=1
        case: return
        }
    } else {
        switch p.verb {
        case "me","profile":
        case "revoke": n=1
        case: return
        }
    }
    if len(args)<=n {return}
    p.args=args[1:1+n]
    for v in p.args {if v=="" || strings.has_prefix(v,"--") {return}}
    for i:=1+n;i<len(args);i+=1 {
        flag:=args[i]
        if flag=="--unblock" && p.verb=="block" {p.unblock=true;continue}
        i+=1
        if i>=len(args) || args[i]=="" || strings.has_prefix(args[i],"--") {return}
        v:=args[i]
        switch {
        case flag=="--server": p.server=v
        case flag=="--display-name" && p.verb=="profile": p.name=v
        case flag=="--presence" && p.verb=="profile" && (v=="on" || v=="off"): p.presence=v
        case flag=="--match" && p.verb=="invite": p.match=v
        case flag=="--expires" && p.verb=="invite":
            seconds,valid:=strconv.parse_int(v)
            if !valid || seconds<1 || seconds>86400 {return}
            p.seconds=seconds
        case: return
        }
    }
    if p.verb=="invite" && p.match=="" {return}
    if p.verb=="profile" && p.name=="" && p.presence=="" {return}
    return p,true
}

account_command :: proc(args:[]string,friends:bool) -> int {
    p,ok:=account_parse(args,friends)
    if !ok {fmt.eprintfln("Usage: mirai %s",friends?FRIENDS_USAGE:ACCOUNT_USAGE);return 2}
    out,why:=account_run(store.default_root(context.temp_allocator),p)
    if why!="" {fmt.eprintln(ka.said(why));return 1}
    fmt.println(out)
    return 0
}

// Asks the server of the login of the machine, unless p names another.
account_run :: proc(machine:string,p:Account_Options) -> (out,why:string) {
    if machine=="" {return "","No machine store directory"}
    s,se:=store.open(machine)
    if se!=.None {return "",fmt.tprintf("Cannot open machine store: %v",se)}
    defer store.close(&s)
    m:remote.Machine
    if e:=remote.machine_open(&m,&s);e!=.None {return "",m.why!=""?m.why:kai.error_text(e)}
    defer remote.machine_close(&m)
    server:=p.server!=""?p.server:m.server!=""?m.server:kai.default_server()
    if _,_,ok:=kai.server_parse(server);!ok {return "","Pass --server host:port#key or set KAI_SERVER"}
    l:remote.Session
    if e:=remote.machine_dial(&m,server,&l);e!=.None {return "",m.why}
    defer remote.session_close(&l)
    account,e:=remote.user_read(&l)
    if e==.Unauthorized {return "",ACCOUNT_NONE}
    b:=strings.builder_make(context.temp_allocator)
    if e==.None {e=account_action(&m,&l,p,&account.user,&b)}
    if e!=.None {
        said:=l.why!=""?l.why:m.why
        return "",said!=""?fmt.tprintf("%s: %s",kai.error_text(e),said):kai.error_text(e)
    }
    out=strings.trim_space(strings.to_string(b))
    if out=="" {out="OK"}
    return
}

account_action :: proc(m:^remote.Machine,l:^remote.Session,p:Account_Options,me:^authority.User_Public,
                       b:^strings.Builder) -> kai.Error {
    a:=p.args
    key:kai.Key
    user:kai.Principal_Id
    switch p.verb {
    case "me":
        own:=online.account_me(l) or_return
        fmt.sbprintf(b,"@%s %s user_id=%s presence=%s\n",me.handle,me.name,
                     release_hex(me.id[:]),own.presence_opt_in?"on":"off")
        if x:=&own.active_match;x.match_id!={} {
            fmt.sbprintf(b,"match=%s game=%s release=%s joinable=%t\n",release_hex(x.match_id[:]),
                         release_hex(x.game_id[:]),release_hex(x.release_id[:]),x.joinable)
        }
        for &d in me.devices {
            fmt.sbprintf(b,"%s %s public_key=%s%s\n",d.revoked?"Revoked":"Approved",
                         d.name,release_hex(d.key[:]),d.key==l.identity.key?" (this device)":"")
        }
    case "profile":
        own:=online.account_me(l) or_return
        if p.name!="" {
            if m.server!=l.server || m.user_id!=me.id {remote.machine_refresh(m,l) or_return}
            remote.machine_profile_update(m,p.name,m.device) or_return
        }
        // It also has the friends read the name again.
        return online.account_presence_set(l,p.presence==""?own.presence_opt_in:p.presence=="on")
    case "revoke":
        if !kai.hex_parse(a[0],key[:]) {return .Invalid_Argument}
        return remote.user_device_revoke(l,key)
    case "list":
        rows:=online.friend_list(l) or_return
        for &f in rows {
            fmt.sbprintf(b,"%v @%s %s user_id=%s%s\n",f.status,f.handle,f.display_name,
                         release_hex(f.user[:]),f.online?" Online":"")
        }
        if len(rows)==0 {fmt.sbprintf(b,"No friends or requests")}
    case "add": return online.friend_request(l,a[0])
    case "block":
        if kai.hex_parse(a[0],user[:]) {
            if user=={} {return .Invalid_Argument}
            return online.friend_block(l,user,!p.unblock)
        }
        return online.friend_block(l,a[0],!p.unblock)
    case "accept","decline","remove","invite":
        if !kai.hex_parse(a[0],user[:]) || user=={} {return .Invalid_Argument}
        if p.verb=="remove" {return online.friend_remove(l,user)}
        if p.verb!="invite" {return online.friend_respond(l,user,p.verb=="accept")}
        match:online.Match_Id
        if !kai.hex_parse(p.match,match[:]) {return .Invalid_Argument}
        online.friend_match_invite(l,user,match,p.seconds) or_return
        fmt.sbprintf(b,"Match invitation sent. Grants no project or repository access.")
    case "invites":
        rows:=online.friend_invites_poll(l) or_return
        for &x in rows {
            fmt.sbprintf(b,"from=%s game=%s release=%s match=%s token=%s expires_at=%d\n",
                release_hex(x.from_user[:]),release_hex(x.game_id[:]),release_hex(x.release_id[:]),
                release_hex(x.match_id[:]),x.invite_token,x.expires_at)
        }
        if len(rows)==0 {fmt.sbprintf(b,"No match invitations")}
    case: return .Invalid_Argument
    }
    return .None
}
