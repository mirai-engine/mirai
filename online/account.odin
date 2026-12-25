package online

import "core:strings"
import "mirai:kai"

HANDLE_MAX :: 24
RECOVERY_COUNT :: 8
PAIR_SECONDS :: 600
PAIR_ATTEMPTS :: 5
LAST_DEVICE_REFUSAL :: "Pair another device or transfer admin rights before removing " +
                       "the last active device"

// Mentions accept a single @. Stored handles and registration never include it.
account_handle :: proc(text:string,mention:=false) -> (handle:string,ok:bool) {
    s:=text
    if mention && strings.has_prefix(s,"@") {s=s[1:]}
    if len(s)<3 || len(s)>HANDLE_MAX {return}
    buf:[HANDLE_MAX]u8
    for b,i in transmute([]u8)s {
        c:=b
        if c>='A' && c<='Z' {c+='a'-'A'}
        if !(c>='a' && c<='z') && (i==0 || !(c>='0' && c<='9' || c=='_' || c=='-')) {
            return
        }
        buf[i]=c
    }
    canonical:=string(buf[:len(s)])
    switch canonical {
    case "admin","root","system","mirai","kai","guest","support","staff","official","help",
         "api","www","play","games","mod","moderator","security": return
    }
    handle=strings.clone(canonical,context.temp_allocator)
    return handle,handle!=""
}

Registration :: struct {
    user:kai.Principal_Id,
    recovery_codes:[RECOVERY_COUNT]string,
    confirmation_required:bool, // show once and confirm before dismissal
}

Pair_Request_Id :: distinct [16]u8
Pair_Request :: struct {request_id:Pair_Request_Id,short_code:string,expires_at:i64}
Account_Device :: struct {
    public_key:kai.Key,
    device_name:string,
    created_at,revoked_at:i64, // Unix seconds, zero while active
}
Pending_Device :: struct {
    request_id:Pair_Request_Id,
    public_key:kai.Key,
    device_name:string,
    expires_at:i64,
}
Account_Match :: struct {
    match_id:Match_Id,
    game_id:Game_Id,
    release_id:Release_Id,
    joinable:bool,
}
Account :: struct {
    user:kai.Principal_Id,
    handle,display_name:string,
    presence_opt_in:bool,
    devices:[]Account_Device,
    pending:[]Pending_Device,
    active_match:Account_Match,
}

Friend_Status :: enum u8 {Incoming,Outgoing,Accepted,Blocked}
Friend :: struct {
    user:kai.Principal_Id,
    handle,display_name:string,
    status:Friend_Status,
    online:bool,
}
Friend_Invite :: struct {
    invite_id:[16]u8,
    from_user:kai.Principal_Id,
    game_id:Game_Id,
    release_id:Release_Id,
    match_id:Match_Id,
    invite_token:string,
    expires_at:i64, // Unix seconds
}
