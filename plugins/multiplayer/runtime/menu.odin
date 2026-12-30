package multiplayer

import "core:os"
import "core:strings"
import "mirai:core"
import "mirai:host"
import wire "mirai:net"
import "mirai:platform"
import "mirai:project"
import "mirai:std/base"

Match_State :: enum u8 {Unavailable,Offline,Hosting,Connecting,Connected,Disconnected}
Match_Invite_State :: enum u8 {None,Creating,Revoking,Ready,Closed,Error}
Match_Action :: enum u8 {
    None,Create,Join_Clipboard,Leave,Copy_Code,Toggle_Joining,Revoke_Code,New_Code,Refresh_Friends,
}

MATCH_PEERS_MAX :: wire.MAX_CONNECTIONS
Match_Peer :: struct {
    connection:Connection `mirai:"readonly"`, // Keep the generation across a slot reuse.
    name:[64]u8 `mirai:"text,readonly"`,
    tag:[16]u8 `mirai:"text,readonly"`,
    kick:bool,
}

// An online friend of the account that hosts (friends_online).
Match_Friend :: struct {
    user_id:[16]u8 `mirai:"readonly"`,
    handle:[wire.PLAY_HANDLE_BYTES]u8 `mirai:"text,readonly"`,
    invite:bool,
    sent:Friends_State `mirai:"readonly"`, // how the last invitation went; Offline: not invited
}

// Buttons write action, a row's kick or a friend's invite. Local presentation stays outside rollback.
@(storage,life="transient")
Match_Menu :: struct {
    state:Match_State `mirai:"readonly"`,
    invite:Match_Invite_State `mirai:"readonly"`,
    action:Match_Action,
    available,joining_closed:bool `mirai:"readonly"`,
    players:i32 `mirai:"readonly"`,
    auto_open:bool,
    copied:f32 `mirai:"readonly,unit=s"`, // left of the time the copy button says the code was copied
    notice,status:[192]u8 `mirai:"text,readonly"`,
    peers:[MATCH_PEERS_MAX]Match_Peer,
    peer_count:i32 `mirai:"readonly"`,
    friends_state:Friends_State `mirai:"readonly"`,
    friends_status:[96]u8 `mirai:"text,readonly"`,
    friends:[wire.PLAY_FRIENDS]Match_Friend,
    friend_count:i32 `mirai:"readonly"`,
}

// Match_Menu.copied once the join code is in the clipboard, s.
MATCH_COPIED_SECONDS :: f32(2)

// Only installation data and what the menu asked to open cross player worlds.
@(storage,life="host")
Match_Launch :: struct {
    checked,available,invalid:bool,
    pending:bool, // next opens in place of build
    build,next:Open_Request,
}

@(private)
match_build :: proc(text:string) -> (w:Open_Request,ok:bool) {
    lines:=strings.trim_space(text)
    game:=strings.split_iterator(&lines,"\n") or_return
    version:=strings.split_iterator(&lines,"\n") or_return
    if !read_hex(strings.trim_space(game),w.game_id[:]) ||
       !read_hex(strings.trim_space(version),w.release_id[:]) ||
       w.game_id=={} || w.release_id=={} ||
       !base.text_set(w.play_service[:],strings.trim_space(lines)) {return {},false}
    w.host_online=true
    _,ok=join_read(&w)
    w.host_online=false
    return
}

@(private)
match_configure :: proc(launch:^Match_Launch,app:^host.App,s:^Net_Session) {
    if !launch.checked {
        launch.checked=true
        if app.engine_root!="" || app.root=="" || app.launch.scene=="" {return}
        path:=project.path(app.root,"mirai.play",allocator=context.temp_allocator)
        file,e:=os.open(path)
        if e!=nil {return}
        defer os.close(file)
        bytes:[512]u8
        n,err:=os.read(file,bytes[:])
        if err==nil && n<len(bytes) {launch.build,launch.available=match_build(string(bytes[:n]))}
        launch.invalid=!launch.available
    }
    if !launch.available {return}
    if launch.pending {
        launch.pending=false
        s.wanted,s.interactive=launch.next,true
        launch.next={}
    } else {
        s.wanted=launch.build
    }
}

@(private)
match_restart :: proc(launch:^Match_Launch,app:^host.App,w:Open_Request) {
    launch.next,launch.pending=w,true
    app.restart_player=true
}

@(private)
match_state :: proc(s:^Net_Session,available:bool) -> Match_State {
    switch s.status {
    case .Offline: return available?.Offline:.Unavailable
    case .Connecting: return .Connecting
    case .Connected: return s.mode==.Server?.Hosting:.Connected
    case .Disconnected: return .Disconnected
    }
    return .Unavailable
}

@(private)
match_invite :: proc(s:^Net_Session) -> Match_Invite_State {
    m:=s.online
    if m==nil {return .None}
    if m.closed {return m.revoked?.Closed:.Error}
    if m.revoked {return .Revoking}
    return m.code[0]==0?.Creating:.Ready
}

@(private)
match_act :: proc(menu:^Match_Menu,launch:^Match_Launch,app:^host.App,s:^Net_Session) {
    action:=menu.action
    menu.action=.None
    if launch.pending {return}
    switch action {
    case .None:
    case .Create:
        if menu.state!=.Offline {return}
        if app.launch.players==0 {app.launch.players=1}
        // The server opens on the world that plays, at its next frame (net_begin).
        launch.next,launch.pending=launch.build,true
        launch.next.host_online=true
        s.opened=false
    case .Join_Clipboard:
        if menu.state!=.Offline {return}
        if app.platform!=nil {
            w:=launch.build
            text,read:=platform.clipboard_get(app.platform)
            if read && base.text_set(w.match_join[:],strings.trim_space(text)) {
                if _,ok:=join_read(&w);ok {match_restart(launch,app,w);return}
            }
        }
        base.text_set(menu.notice[:],"Copy a valid join code for this Play service.")
    case .Leave:
        if menu.available && menu.state!=.Offline {match_restart(launch,app,launch.build)}
    case .Copy_Code:
        if menu.invite!=.Ready || s.joining_closed {return}
        if app.platform!=nil && platform.clipboard_set(app.platform,join_code(core.ref(s))) {
            menu.copied,menu.notice=MATCH_COPIED_SECONDS,{}
        } else {
            menu.copied=0
            base.text_set(menu.notice[:],"Cannot access clipboard.")
        }
    case .Toggle_Joining:
        if menu.invite!=.Ready {return}
        host_joining_set(s,s.joining_closed)
        menu.notice={}
    case .Revoke_Code:
        if menu.invite==.Ready && host_revoke_invite(s) {menu.notice={}}
    case .New_Code:
        if menu.state==.Hosting && host_invite_create(s) {menu.notice={}}
    case .Refresh_Friends: friends_refresh(s)
    }
}

// The friends the account that hosts can invite, and how each invitation went since they were last asked
// for, which only Refresh_Friends does. Invitations go one at a time: the others wait in their rows.
@(private)
match_friends :: proc(menu:^Match_Menu,s:^Net_Session) {
    friends,state,online:=friends_online(core.ref(s))
    // How the last went, before another takes its place.
    invited,sent:=friend_invited(core.ref(s))
    for &row in menu.friends[:menu.friend_count] {if row.sent==.Asking && row.user_id==invited {row.sent=sent}}
    for &row in menu.friends[:menu.friend_count] {
        if state==.Asking && row.sent==.Ready {row.sent=.Offline}
        if !row.invite {continue}
        if friend_invite(s,row.user_id) {row.sent=.Asking}
        if _,last:=friend_invited(core.ref(s));row.sent==.Asking || last!=.Asking {row.invite=false}
    }
    if menu.invite!=.Ready || s.joining_closed {state,friends=.Offline,nil}
    same:=len(friends)==int(menu.friend_count)
    for &friend,i in friends {
        if !same {break}
        same=menu.friends[i].user_id==friend.user_id
    }
    if !same {
        old,count:=menu.friends,int(menu.friend_count)
        menu.friends,menu.friend_count={},i32(len(friends))
        for &friend,i in friends {
            row:=&menu.friends[i]
            row.user_id,row.handle=friend.user_id,friend.handle
            for &before in old[:count] {if before.user_id==row.user_id {row.sent,row.invite=before.sent,before.invite;break}}
        }
    }
    menu.friends_state=state
    status:string
    #partial switch state {
    case .Guest: status="Sign in from the Mirai launcher to invite friends."
    case .Asking: status="Looking for friends..."
    case .Failed: status="Cannot read your friends. Try again."
    case .Ready: status=online==0?"No friends online.":"Invitations arrive in their Mirai launcher."
    }
    if base.text_get(menu.friends_status[:])!=status {base.text_set(menu.friends_status[:],status)}
}

@(step="frame")
match_menu_step :: proc(app:^host.App,menu:^Match_Menu,launch:^Match_Launch,s:^Net_Session,
                        inputs:core.Ref(Remote_Inputs),frame:core.Frame_Time) {
    menu.available=launch.available
    menu.copied=max(menu.copied-frame.dt,0)
    state:=match_state(s,menu.available)
    if state!=menu.state {
        menu.state,menu.notice=state,{}
        menu.auto_open=state==.Disconnected || state==.Hosting
    }
    if menu.action!=.None {
        menu.invite=match_invite(s) if state==.Hosting else .None
        match_act(menu,launch,app,s)
    }
    // Resolve requests against the handles shown, before compacting the new roster.
    old:=int(menu.peer_count)
    for &peer in menu.peers[:old] {
        if peer.kick && state==.Hosting && !launch.pending {host_kick(s,peer.connection)}
        peer.kick=false
    }
    menu.peer_count,menu.players,menu.joining_closed,menu.invite=0,0,false,.None
    status:string
    switch state {
    case .Unavailable:
        status=launch.invalid?"Invalid mirai.play. Reinstall the game.":
                              "Open an installed game to create or join a match."
    case .Offline: status="Host this game or join another. Direct connections share your address with peers."
    case .Connecting: status="Joining match over direct UDP..."
    case .Connected: status="Connected to host"
    case .Disconnected: status=s.reason_text!=""?s.reason_text:"Connection lost."
    case .Hosting:
        menu.invite=match_invite(s)
        if menu.invite!=.Ready {menu.copied,menu.notice=0,{}}
        menu.joining_closed=s.joining_closed
        menu.players=i32(s.connections)+1
        switch menu.invite {
        case .None: status="Hosting a direct match"
        case .Creating: status="Creating invitation..."
        case .Revoking: status="Revoking invitation..."
        case .Ready: status=s.joining_closed?"Joining closed":"Joining open"
        case .Closed: status="Invitation revoked"
        case .Error: status=wire.play_problem(s.online.invite_status)
        }
        if inputs.ptr!=nil {
            for &p in inputs.entries {
                if p.connection==0 {continue}
                peer:=&menu.peers[menu.peer_count]
                // A guest's name arrives after the connection opens.
                name:=base.text_get(p.profile.display_name[:])
                if base.text_get(peer.name[:])!=name {base.text_set(peer.name[:],name)}
                if peer.connection!=p.connection {
                    peer.connection=p.connection
                    base.text_set(peer.tag[:],string(p.profile.discriminator[:]))
                }
                menu.peer_count+=1
                if menu.peer_count==MATCH_PEERS_MAX {break}
            }
        }
    }
    for i in int(menu.peer_count)..<old {menu.peers[i]={}}
    match_friends(menu,s)
    if base.text_get(menu.status[:])!=status {base.text_set(menu.status[:],status)}
}
