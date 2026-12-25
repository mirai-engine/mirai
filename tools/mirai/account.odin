package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "mirai:kai"
import "mirai:kai/remote"
import "mirai:online"
import "mirai:store"

ACCOUNT_USAGE :: "account register HANDLE DISPLAY [--device NAME] [--confirm-saved-codes] | me | " +
    "profile [--display-name NAME] [--presence on|off] | pair HANDLE [--device NAME] | " +
    "approve REQUEST_ID PUBLIC_KEY CODE [--deny] | revoke PUBLIC_KEY [--force] | " +
    "recover HANDLE CODE [--device NAME] [--server host:port#key]"
FRIENDS_USAGE :: "friends list | add @HANDLE | accept ID | decline ID | remove ID | " +
    "block @HANDLE|ID [--unblock] | invite ID --match ID " +
    "[--expires SECONDS] | invites [--server host:port#key]"
ACCOUNT_WARNING :: "Losing all approved devices and recovery codes loses your account and handle."

cmd_account :: proc(root:string,args:[]string) -> int {return account_command(args,false)}
cmd_friends :: proc(root:string,args:[]string) -> int {return account_command(args,true)}

Account_Options :: struct {
    verb,server,device,name,presence,match:string,
    args:[]string,
    deny,force,unblock,confirm:bool,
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
        case "pair","revoke": n=1
        case "register","recover": n=2
        case "approve": n=3
        case: return
        }
    }
    if len(args)<=n {return}
    p.args=args[1:1+n]
    for v in p.args {if v=="" || strings.has_prefix(v,"--") {return}}
    for i:=1+n;i<len(args);i+=1 {
        flag:=args[i]
        switch {
        case flag=="--confirm-saved-codes" && p.verb=="register": p.confirm=true;continue
        case flag=="--deny" && p.verb=="approve": p.deny=true;continue
        case flag=="--force" && p.verb=="revoke": p.force=true;continue
        case flag=="--unblock" && p.verb=="block": p.unblock=true;continue
        }
        i+=1
        if i>=len(args) || args[i]=="" || strings.has_prefix(args[i],"--") {return}
        v:=args[i]
        switch {
        case flag=="--server": p.server=v
        case flag=="--device" && (p.verb=="register" || p.verb=="pair" || p.verb=="recover"):
            p.device=v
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
    if p.server=="" {p.server=kai.default_server()}
    return p,true
}

account_command :: proc(args:[]string,friends:bool) -> int {
    p,ok:=account_parse(args,friends)
    if !ok {fmt.eprintfln("Usage: mirai %s",friends?FRIENDS_USAGE:ACCOUNT_USAGE);return 2}
    if p.verb=="register" {
        fmt.eprintln(ACCOUNT_WARNING,"Save all eight single-use codes. They appear only once.")
        if !p.confirm && !os.is_tty(os.stdin) {
            fmt.eprintln("Register interactively or use --confirm-saved-codes with secure output.")
            return 2
        }
    }
    if p.verb=="revoke" {fmt.eprintln(ACCOUNT_WARNING)}
    out,reg,why:=account_run(store.default_root(context.temp_allocator),p)
    if why!="" {fmt.eprintln(why);return 1}
    fmt.println(out)
    if !account_show_codes(&reg,os.stdout,p.confirm) {
        fmt.eprintln("Recovery codes were not saved and confirmed.")
        return 1
    }
    return 0
}

account_show_codes :: proc(reg:^online.Registration,out:^os.File,confirmed:bool) -> bool {
    if !reg.confirmation_required {return true}
    for code in reg.recovery_codes {
        if fmt.fprintln(out,code)<len(code)+1 {return false}
    }
    if !confirmed {
        for {
            fmt.eprint("Type saved after saving your recovery codes: ")
            buf:[64]u8
            n,e:=os.read(os.stdin,buf[:])
            if e!=nil || n==0 {return false}
            if strings.trim_space(string(buf[:n]))=="saved" {break}
        }
    }
    online.account_codes_saved(reg)
    return true
}

account_run :: proc(machine:string,p:Account_Options) -> (
    out:string,reg:online.Registration,why:string,
) {
    if _,_,ok:=kai.server_parse(p.server);!ok {
        return "",{},"Pass --server host:port#key or set MIRAI_KAI_SERVER"
    }
    if machine=="" {return "",{},"No machine store directory"}
    s,se:=store.open(machine)
    if se!=.None {return "",{},fmt.tprintf("Cannot open machine store: %v",se)}
    defer store.close(&s)
    id,ie:=kai.machine_identity(&s)
    if ie!=.None {return "",{},kai.error_text(ie)}
    l:remote.Session
    if e:=remote.session_open(&l,p.server,id);e!=.None {return "",{},kai.error_text(e)}
    defer remote.session_close(&l)
    b:=strings.builder_make(context.temp_allocator)
    if e:=account_action(&l,p,&b,&reg);e!=.None {
        why=fmt.tprintf("%s %s",kai.error_text(e),l.why)
        if p.verb=="revoke" && !p.force && l.why==online.LAST_DEVICE_REFUSAL {
            why=fmt.tprintf("%s. Use --force only with a saved recovery code.",why)
        }
        return
    }
    out=strings.trim_space(strings.to_string(b))
    if out=="" {out="OK"}
    return
}

account_action :: proc(l:^remote.Session,p:Account_Options,b:^strings.Builder,
                       reg:^online.Registration) -> kai.Error {
    device:=p.device
    host:[128]u8
    if device=="" {
        device=kai.host_name(host[:])
        if !kai.name_valid(device) {device="My computer"}
    }
    a:=p.args
    key:kai.Key
    user:kai.Principal_Id
    switch p.verb {
    case "register":
        handle,ok:=online.account_handle(a[0],true)
        if !ok {return .Invalid_Argument}
        reg^=online.account_register(l,handle,a[1],device) or_return
        fmt.sbprintf(b,"@%s user_id=%s\nSingle-use recovery codes",handle,release_hex(reg.user[:]))
    case "me","profile":
        me:=online.account_me(l) or_return
        if p.verb=="profile" {
            if p.name!="" {me.display_name=p.name}
            if p.presence!="" {me.presence_opt_in=p.presence=="on"}
            return online.account_profile_set(l,me.display_name,me.presence_opt_in)
        }
        fmt.sbprintf(b,"@%s %s user_id=%s presence=%s\n",me.handle,me.display_name,
                     release_hex(me.user[:]),me.presence_opt_in?"on":"off")
        if m:=&me.active_match;m.match_id!={} {
            fmt.sbprintf(b,"match=%s game=%s release=%s joinable=%t\n",release_hex(m.match_id[:]),
                         release_hex(m.game_id[:]),release_hex(m.release_id[:]),m.joinable)
        }
        for &d in me.devices {
            fmt.sbprintf(b,"%s %s public_key=%s%s\n",d.revoked_at==0?"Approved":"Revoked",
                         d.device_name,release_hex(d.public_key[:]),
                         d.public_key==l.identity.key?" (this device)":"")
        }
        for &d in me.pending {
            fmt.sbprintf(b,"Pending %s request_id=%s public_key=%s expires_at=%d\n",
                         d.device_name,release_hex(d.request_id[:]),
                         release_hex(d.public_key[:]),d.expires_at)
        }
    case "pair":
        q:=online.account_pair_request(l,a[0],device) or_return
        fmt.sbprintf(b,"Compare on an approved device. request_id=%s public_key=%s "+
                     "short_code=%s expires_at=%d",
                     release_hex(q.request_id[:]),release_hex(l.identity.key[:]),
                     q.short_code,q.expires_at)
    case "approve":
        request:online.Pair_Request_Id
        if !kai.hex_parse(a[0],request[:]) || !kai.hex_parse(a[1],key[:]) {return .Invalid_Argument}
        return online.account_pair_approve(l,request,key,a[2],!p.deny)
    case "revoke":
        if !kai.hex_parse(a[0],key[:]) {return .Invalid_Argument}
        return online.account_device_revoke(l,key,p.force)
    case "recover": return online.account_recover(l,a[0],a[1],device)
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
