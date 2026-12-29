package online

import "mirai:kai"

// What Mirai adds to a user of Kai: whether friends see them, and the match
// they host. Who they are, by which name and from which devices, is Kai's
// alone (remote.user_read), under the same principal.
Account_Match :: struct {
    match_id:Match_Id,
    game_id:Game_Id,
    release_id:Release_Id,
    joinable:bool,
}
Account :: struct {
    presence_opt_in:bool,
    active_match:Account_Match,
}

Friend_Status :: enum u8 {Incoming,Outgoing,Accepted,Blocked}
Friend :: struct {
    user:kai.Principal_Id,
    handle,display_name:string,
    status:Friend_Status,
    online:bool,
}
FRIEND_INVITE_SECONDS :: 600 // an invitation holds, unless it says how long
Friend_Invite :: struct {
    invite_id:[16]u8,
    from_user:kai.Principal_Id,
    game_id:Game_Id,
    release_id:Release_Id,
    match_id:Match_Id,
    invite_token:string,
    expires_at:i64, // Unix seconds
}
