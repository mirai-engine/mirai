package multiplayer

import "mirai:core"
import wire "mirai:net"

// The online friends of the account that hosts a match, and inviting one to it, for a game to show in its
// pause menu. The worker of the match (online.odin) asks the Play service between the renewals of its
// lease: nothing here waits, and nothing is asked until the game does.

Friend :: wire.Play_Friend

Friends_State :: enum u8 {
    Offline,  // in no match of the Play service, or in one whose invitation ended
    Not_Host, // only who hosts a match invites to it
    Guest,    // hosting without an account
    Idle,     // nothing was asked
    Asking,
    Ready,    // answered; of an invitation, sent
    Failed,   // refused, or no answer came: ask again
}

@(private)
Online_Friends :: struct {
    state,invite:Friends_State, // of the list and of the last invitation; Offline: nothing was asked
    list:wire.Play_Friends,
    invited:[16]u8,
}

// Idle when this session may ask, else why not.
@(private)
friends_reach :: proc(s:^Net_Session) -> Friends_State {
    if s==nil || s.online==nil || s.online.closed || s.online.revoked {return .Offline}
    if s.mode!=.Server {return .Not_Host}
    return s.online.account_identity[0]==0?.Guest:.Idle
}

// Asks for the online friends again. False when this session may not (friends_online says why).
friends_refresh :: proc(s:^Net_Session) -> bool {
    if friends_reach(s)!=.Idle {return false}
    s.online.friends.state=.Asking
    return true
}

// The online friends of the last answer, by handle, which stay while they are asked again: at most
// wire.PLAY_FRIENDS of the online ones. They point into the session: read them each frame.
friends_online :: proc(s:core.Ref(Net_Session)) -> (friends:[]Friend,state:Friends_State,online:int) {
    state=friends_reach(s.ptr)
    if state!=.Idle {return}
    f:=&s.online.friends
    if f.state!=.Offline {state=f.state}
    return wire.play_friends(&f.list),state,int(f.list.online)
}

// Invites a friend to the match this session hosts, as its launcher shows it. False when this session may
// not, no code is ready, joining is closed, or the one before was not answered yet.
friend_invite :: proc(s:^Net_Session,user_id:[16]u8) -> bool {
    if user_id=={} || friends_reach(s)!=.Idle || match_invite(s)!=.Ready || s.joining_closed {return false}
    f:=&s.online.friends
    if f.invite==.Asking {return false}
    f.invited,f.invite=user_id,.Asking
    return true
}

// The last friend invited and how that went.
friend_invited :: proc(s:core.Ref(Net_Session)) -> (user_id:[16]u8,state:Friends_State) {
    state=friends_reach(s.ptr)
    if state!=.Idle {return}
    f:=&s.online.friends
    return f.invited,f.invite==.Offline?.Idle:f.invite
}

// The answer to what the worker asked for them.
@(private)
friends_apply :: proc(f:^Online_Friends,msg:wire.Play_Msg,status:wire.Play_Status,list:^wire.Play_Friends) {
    state:=status==.Ok?Friends_State.Ready:.Failed
    if msg==.Invite {f.invite=state;return}
    f.state,f.list=state,status==.Ok?list^:{}
}
