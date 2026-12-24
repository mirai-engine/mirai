package editor

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import ka "mirai:cook/kai"
import "mirai:editor/api"
import vcs "mirai:kai"
import "mirai:kai/remote"
import wire "mirai:net"
import "mirai:project"
import "mirai:std/base"
import "mirai:ui"

// The collab.* methods of the API and the Session popup of the bar.

Api_Collab_Host_Params :: struct {
    port:int `mirai:"optional,min=0,max=65535,label=UDP port of the session; 0: the default"`,
    name:[COLLAB_NAME_BYTES]u8 `mirai:"text,optional"`,
}

Api_Collab_Join_Params :: struct {
    host:[64]u8 `mirai:"text,optional,label=Who hosts the session of the open project's repository: a name, name@device or at least 4 hex digits of its key (sessions of collab.status); empty: the only one"`,
    name:[COLLAB_NAME_BYTES]u8 `mirai:"text,optional"`,
    team:[64]u8 `mirai:"text,optional,label=Team name or id when joining a repository other than the open project"`,
    repository:[vcs.NAME_MAX]u8 `mirai:"text,optional,label=Repository name or id when joining a project not open yet; pulls it locally if absent"`,
    folder:[project.RECENT_PATH]u8 `mirai:"text,optional,label=Where to pull the repository if absent locally; empty uses the default projects folder"`,
}

Api_Collab_Transport :: struct {
    connections:int,
    packets_sent,packets_received:u64,
    packets_invalid:u64 `mirai:"label=Datagrams with a wrong size, checksum or contents"`,
    handshakes_refused:u64 `mirai:"label=Handshakes answered with a denial"`,
}

Api_Collab_Peer :: struct {
    id:u8,
    name:[COLLAB_NAME_BYTES]u8 `mirai:"text"`,
    joined,self:bool,
    relayed:bool `mirai:"label=The team's server relays this connection now"`,
    reader:bool `mirai:"label=Only reads the repository: what it edits is dropped"`,
    behind:bool `mirai:"label=The host: stays in the session on the previous build while it builds the current one"`,
    playing:bool `mirai:"label=Inside a Play or Simulate"`,
    serving:bool `mirai:"label=Serving a game on the network"`,
    in_game:bool `mirai:"label=A guest playing the game the host serves"`,
}

Api_Collab_Session :: struct {
    host:[64]u8 `mirai:"text,label=The host's device key in hex: what collab.join takes"`,
    name,device:[vcs.NAME_MAX]u8 `mirai:"text,label=The host, as the team record names it"`,
    revision:[64]u8 `mirai:"text,label=The commit it hosts at"`,
}

Api_Collab_Member :: struct {
    key:[64]u8 `mirai:"text,label=Its device key in hex"`,
    name,device:[vcs.NAME_MAX]u8 `mirai:"text,label=As the team record names them"`,
    online:bool `mirai:"label=Connected to the team or already in this session"`,
    joined:bool `mirai:"label=Already in this session"`,
    invited:bool `mirai:"label=Offered this host's session, and not declined"`,
    declined:bool `mirai:"label=Declined this host's session"`,
}

Api_Collab_Invite :: struct {
    from:[64]u8 `mirai:"text,label=The sender's device key in hex"`,
    name:[vcs.NAME_MAX]u8 `mirai:"text,label=The sender, as the team record names the member"`,
    repository:[vcs.NAME_MAX]u8 `mirai:"text,label=The repository of the session"`,
}

Api_Collab_Invite_Params :: struct {
    member:[64]u8 `mirai:"text,label=A member of members: its name, or at least 4 hex digits of its key"`,
}

Api_Collab_Answer_Params :: struct {
    from:[64]u8 `mirai:"text,label=The sender of an invitation of invites: its name, or at least 4 hex digits of its key"`,
    answer:Collab_Answer `mirai:"label=Accept: join the session of its sender; Decline: tell the sender and drop it; Ignore: drop it, telling nobody"`,
}

COLLAB_SESSIONS :: KAI_SESSIONS

Api_Collab_Status :: struct {
    role:Collab_Role,
    phase:Collab_Phase `mirai:"label=A guest: Connecting (asking the team's server), Updating (preparing the temporary project), Syncing (receiving the scene), Joined"`,
    port:int,
    reason:[256]u8 `mirai:"text,label=Why the session ended, and what to do"`,
    host_revision:[64]u8 `mirai:"text,label=Kai revision of the session build"`,
    role_in_repo:vcs.Role `mirai:"label=A guest: its role in the repository; a Reader sees and moves, and edits nothing"`,
    code_hash:[64]u8 `mirai:"text,label=Digest of the project sources used for the session"`,
    build_pending:bool `mirai:"label=The host is activating verified code"`,
    temporary:bool `mirai:"label=Running in an isolated guest project"`,
    join_timing:Live_Timing `mirai:"label=Guest milliseconds from Join or the host revision notice through the first snapshot or, when continued, the switch of code on the same connection; interrupted_ms is the part without editing"`,
    updating:bool `mirai:"label=A guest: it builds the host's new revision behind the session and Play waits for it"`,
    publish_ms:f64 `mirai:"label=The host: milliseconds its last build held the session's traffic while its revision went up"`,
    coordinated:bool `mirai:"label=This end is connected to the team's server, which introduces the two ends and relays between them"`,
    port_retried:bool `mirai:"label=The guest tried a new UDP port during this connection attempt"`,
    relayed:bool `mirai:"label=The team's server relays at least one connection of this end"`,
    peers:[COLLAB_PEERS]Api_Collab_Peer `mirai:"label=The first count are in the session"`,
    count:int,
    fetching:int `mirai:"label=Files other editors changed whose chunks are on their way"`,
    transport:Api_Collab_Transport `mirai:"label=Datagrams and handshakes of the local session socket"`,
    sent_edits,received_edits,sent_ops,received_ops:u64,
    sessions:[COLLAB_SESSIONS]Api_Collab_Session `mirai:"label=Live sessions of the open project's repository that others host, which this device may join; the first session_count"`,
    session_count:int,
    members:[COLLAB_MEMBERS]Api_Collab_Member `mirai:"label=Members with a role of their own in the project's repository, as the team's server lists them, but this machine, online first; the first member_count. An invitation reaches the online ones"`,
    member_count:int,
    invites:[COLLAB_INVITES]Api_Collab_Invite `mirai:"label=Invitations to sessions waiting for an answer, oldest first; the first invite_count. The Session button shows a dot while there is one"`,
    invite_count:int,
}

@(private)
collab_api_register :: proc(s:^Session,st:^Api_State) {
    live_api_register(s,st)
    api_register(s,st,{
        name="collab.propose",flags={.Destructive},
        summary="Submit edited Odin files from a separate folder based on the live revision.",
        params=type_info_of(Api_Collab_Propose),result=type_info_of(Api_Collab_Proposals),
        run=api_collab_propose,
    })
    api_register(s,st,{
        name="agent.workspace",flags={.Core,.Turn},
        summary="In a live turn, open private sources for code tools. Use the returned folder.",
        result=type_info_of(Api_Agent_Workspace),run=api_agent_workspace,
    })
    api_register(s,st,{
        name="collab.host",
        summary="Hosts a live session of the open project's repository at its working copy, which is backed up first. Only share with trusted writers. Their code can run on this machine after automated checks. Poll collab.status until phase is Joined or Ended.",
        params=type_info_of(Api_Collab_Host_Params),result=type_info_of(Api_Collab_Status),
        run=api_collab_host,
    })
    api_register(s,st,{name="collab.join",summary="Joins a live session of the open project's repository (sessions of collab.status): builds the host's revision in a temporary project and replaces this editor's project until leaving. Join only if you trust the host and writers to run code on this machine. Returns at once: poll collab.status until phase is Joined.",params=type_info_of(Api_Collab_Join_Params),result=type_info_of(Api_Collab_Status),flags={.Destructive},run=api_collab_join})
    api_register(s,st,{name="collab.leave",summary="Ends the session and returns guests to their own projects.",result=type_info_of(Api_Collab_Status),flags={.Idempotent},run=api_collab_leave})
    api_register(s,st,{name="collab.invite",summary="Offers the session this editor hosts to a member with a role in its repository (members of collab.status), as a note through the team's server to the member's connected editors: an online member's.",params=type_info_of(Api_Collab_Invite_Params),result=type_info_of(Api_Collab_Status),run=api_collab_invite})
    api_register(s,st,{name="collab.answer",summary="Answers an invitation of invites of collab.status: Accept joins its session as collab.join does, only while the project of its team and repository is open; Decline tells its sender, Ignore drops it.",params=type_info_of(Api_Collab_Answer_Params),result=type_info_of(Api_Collab_Status),flags={.Destructive},run=api_collab_answer})
    api_register(s,st,{name="collab.status",summary="The session this editor hosts or joined, who is in it, and the live sessions of the open project's repository it may join.",result=type_info_of(Api_Collab_Status),flags={.Read_Only},run=api_collab_status})
}

@(private)
api_collab_result :: proc(s:^Session,call:^api.Call) {
    r:=api.call_result(call,Api_Collab_Status)
    api_collab_sessions_result(s,r)
    r.temporary=live_guest(s)
    if s.live!=nil {r.join_timing=s.live.timing}
    if c:=collab_of(s);c!=nil {
        // A session its host keeps reports itself while the next build is prepared.
        if (c.pending!=nil || s.live_next!=nil) && !collab_active(s) {r.role,r.phase=.Guest,.Updating;return}
        if live_reopening(c) {r.role,r.phase=.Host,.Updating;return}
        if c.state==nil && c.failure[0]!=0 {r.phase,r.reason=.Ended,c.failure;return}
    }
    st:=collab_state(s)
    if st==nil {
        api_collab_invites_result(s,r)
        return
    }
    r.role,r.phase=st.role,st.phase
    r.build_pending,r.publish_ms=st.build_pending,st.publish_ms
    r.updating=st.role==.Guest && st.phase==.Joined && live_waiting(s)
    base.text_set(r.reason[:],st.reason)
    r.port=st.port
    if st.revision!={} {
        revision:=st.revision
        vcs.hex_text(revision[:],r.host_revision[:])
    }
    if st.code!={} {vcs.hex_text(st.code[:],r.code_hash[:])}
    r.role_in_repo,r.port_retried=st.role_in_repo,st.rebound
    if st.role==.Host {r.role_in_repo=.Writer}
    for &peer,i in st.peers {
        if !peer.used || st.role==.Host && !collab_editor_peer(&peer) {continue}
        r.peers[r.count]={id=u8(i),joined=peer.joined || i==0,self=i==int(st.self),reader=st.role==.Host && i!=0 && peer.role<.Writer,behind=peer.behind,playing=peer.playing,serving=peer.serving,in_game=peer.in_game}
        if collab_peer_relayed(st,&peer) {
            r.peers[r.count].relayed,r.relayed=true,true
        }
        if i==int(st.self) {
            r.peers[r.count].playing=run_find(s,0)!=nil
            r.peers[r.count].in_game=collab_in_game(s)
            offer:[COLLAB_OFFER_BYTES]u8
            r.peers[r.count].serving=collab_offer(s,offer[:])>0
            r.peers[r.count].reader=st.role==.Guest && st.role_in_repo<.Writer
        }
        base.text_set(r.peers[r.count].name[:],string(peer.name[:peer.name_length]))
        r.count+=1
    }
    r.fetching=len(st.fetches)
    r.sent_edits,r.received_edits,r.sent_ops,r.received_ops=st.sent_edits,st.received_edits,st.sent_ops,st.received_ops
    api_collab_invites_result(s,r)
    stats:=wire.host_stats(&st.host)
    r.coordinated=stats.coordinated
    r.transport={
        connections=stats.connections,
        packets_sent=stats.packets_sent,packets_received=stats.packets_received,
        packets_invalid=stats.packets_invalid,
        handshakes_refused=stats.handshakes_refused,
    }
}

// The live sessions others host of the open project's repository, as the
// watch of the team last read them, with the names the team gives their hosts.
@(private)
collab_sessions :: proc(s:^Session,out:[]remote.Live_Session) -> int {
    if s.kai==nil || s.kai.team==nil {return 0}
    if _,linked:=collab_link(s);!linked {return 0}
    return kai_watch_sessions(&s.kai.team.watch,out)
}

@(private)
api_collab_sessions_result :: proc(s:^Session,r:^Api_Collab_Status) {
    list:[COLLAB_SESSIONS]remote.Live_Session
    n:=collab_sessions(s,list[:])
    for &x,i in list[:n] {
        o:=&r.sessions[i]
        vcs.hex_text(x.host[:],o.host[:])
        vcs.hex_text(x.revision[:],o.revision[:])
        name,device:=collab_member_names(s,x.host)
        base.text_set(o.name[:],name)
        base.text_set(o.device[:],device)
    }
    r.session_count=n
}

// The name and device the project's team gives a member key.
@(private)
collab_member_names :: proc(s:^Session,key:vcs.Key) -> (name,device:string) {
    link,linked:=collab_link(s)
    if !linked {return}
    o,_,e:=remote.machine_team(&s.kai.team.machine,link.team)
    if e!=.None {return}
    for m in o.members {
        if m.key==key {return m.name,m.device}
    }
    return
}

@(private)
api_collab_host :: proc(s:^Session,call:^api.Call) {
    params:=api.call_params(call,Api_Collab_Host_Params)
    if error:=collab_host(s,params.port,base.text_get(params.name[:]));error!=.None {
        api.call_fail(call,api.SERVER_ERROR,collab_error_text(error))
        return
    }
    api_collab_result(s,call)
}

@(private)
api_collab_join :: proc(s:^Session,call:^api.Call) {
    params:=api.call_params(call,Api_Collab_Join_Params)
    host:=base.text_get(params.host[:])
    name:=base.text_get(params.name[:])
    team_name:=strings.trim_space(base.text_get(params.team[:]))
    repo_name:=strings.trim_space(base.text_get(params.repository[:]))
    folder:=strings.trim_space(base.text_get(params.folder[:]))
    if team_name!="" || repo_name!="" {
        if team_name=="" || repo_name=="" {
            api.call_fail(call,api.INVALID_PARAMS,"give both team and repository when joining another project")
            return
        }
        t,why:=kai_team_of(s)
        if t==nil {
            api.call_fail(call,api.SERVER_ERROR,why)
            return
        }
        team,oe:=ka.team_find(t,team_name)
        if oe!=.None {
            api.call_fail(call,api.INVALID_PARAMS,t.why!=""?t.why:vcs.error_text(oe))
            return
        }
        repo,re:=ka.repo_find(t,team,repo_name)
        if re!=.None {
            api.call_fail(call,api.INVALID_PARAMS,t.why!=""?t.why:vcs.error_text(re))
            return
        }
        link,linked:=collab_link(s)
        same:=linked && link.team==team && link.repo==repo.id
        local_root,clone_folder:string
        if !same {
            local_root,clone_folder=collab_project_join_target(s,t,team,repo.id,repo.name,folder)
            if local_root=="" && clone_folder=="" {
                api.call_fail(call,api.SERVER_ERROR,"choose a folder to pull this repository into")
                return
            }
        }
        if error:=collab_join_link(s,{team=team,repo=repo.id},host,name,local_root=local_root,clone_folder=clone_folder,same_project=same);error!=.None {
            api.call_fail(call,api.SERVER_ERROR,collab_error_text(error))
            return
        }
        api_collab_result(s,call)
        return
    }
    if error:=collab_join(s,host,name);error!=.None {
        api.call_fail(call,api.SERVER_ERROR,collab_error_text(error))
        return
    }
    api_collab_result(s,call)
}

@(private)
api_collab_leave :: proc(s:^Session,call:^api.Call) {
    collab_leave(s)
    api_collab_result(s,call)
}

@(private)
api_collab_status :: proc(s:^Session,call:^api.Call) {api_collab_result(s,call)}

@(private)
api_collab_invites_result :: proc(s:^Session,r:^Api_Collab_Status) {
    c:=collab_of(s)
    if c==nil {return}
    inv:=&c.invites
    for &m,i in inv.members[:inv.member_count] {
        x:=&r.members[i]
        vcs.hex_text(m.key[:],x.key[:])
        base.text_set(x.name[:],string(m.name[:m.name_len]))
        base.text_set(x.device[:],string(m.device[:m.device_len]))
        x.joined=collab_member_here(c.state,m.key)
        x.online=m.online || x.joined
        if o:=collab_invited_of(inv,m.key);o!=nil {x.invited,x.declined=!o.declined,o.declined}
    }
    r.member_count=inv.member_count
    for &n,i in inv.incoming[:inv.incoming_count] {
        x:=&r.invites[i]
        vcs.hex_text(n.from[:],x.from[:])
        base.text_set(x.name[:],string(n.name[:n.name_len]))
        base.text_set(x.repository[:],string(n.repo_name[:n.repo_name_len]))
    }
    r.invite_count=inv.incoming_count
}

// The key of a name, or of at least 4 hex digits that begin one key alone, among keys and names.
@(private)
api_collab_key :: proc(text:string,keys:[]vcs.Key,names:[][vcs.NAME_MAX]u8,lengths:[]int) -> (key:vcs.Key,ok:bool) {
    found:=0
    for &k,i in keys {
        digits:[64]u8
        hex:=vcs.hex_text(k[:],digits[:])
        if text==string(names[i][:lengths[i]]) || len(text)>=4 && strings.has_prefix(hex,strings.to_lower(text,context.temp_allocator)) {
            key=k
            found+=1
        }
    }
    return key,found==1
}

@(private)
api_collab_invite :: proc(s:^Session,call:^api.Call) {
    params:=api.call_params(call,Api_Collab_Invite_Params)
    if q,first:=api_kai_asked(s,call);!first {
        if q!=nil {api_collab_result(s,call)}
        return
    }
    c:=collab_of(s)
    if c==nil {
        api.call_fail(call,api.SERVER_ERROR,"the editor has no session state")
        return
    }
    inv:=&c.invites
    keys:[COLLAB_MEMBERS]vcs.Key
    names:[COLLAB_MEMBERS][vcs.NAME_MAX]u8
    lengths:[COLLAB_MEMBERS]int
    for &m,i in inv.members[:inv.member_count] {keys[i],names[i],lengths[i]=m.key,m.name,m.name_len}
    key,found:=api_collab_key(base.text_get(params.member[:]),keys[:inv.member_count],names[:inv.member_count],lengths[:inv.member_count])
    if !found {
        api.call_fail(call,api.INVALID_PARAMS,"no member is named that alone: give a name or more hex digits of a key of members")
        return
    }
    invite,why:=collab_invite_params(s,key)
    if why!="" {
        api.call_fail(call,api.SERVER_ERROR,why)
        return
    }
    api_kai_ask(s,call,invite)
}

@(private)
api_collab_answer :: proc(s:^Session,call:^api.Call) {
    params:=api.call_params(call,Api_Collab_Answer_Params)
    c:=collab_of(s)
    if c==nil {
        api.call_fail(call,api.SERVER_ERROR,"the editor has no session state")
        return
    }
    inv:=&c.invites
    keys:[COLLAB_INVITES]vcs.Key
    names:[COLLAB_INVITES][vcs.NAME_MAX]u8
    lengths:[COLLAB_INVITES]int
    for &n,i in inv.incoming[:inv.incoming_count] {keys[i],names[i],lengths[i]=n.from,n.name,n.name_len}
    key,found:=api_collab_key(base.text_get(params.from[:]),keys[:inv.incoming_count],names[:inv.incoming_count],lengths[:inv.incoming_count])
    if !found {
        api.call_fail(call,api.INVALID_PARAMS,"no invitation waits from that sender alone: give a name or more hex digits of a key of invites")
        return
    }
    if why:=collab_invite_answer(s,key,params.answer);why!="" {
        api.call_fail(call,api.SERVER_ERROR,why)
        return
    }
    api_collab_result(s,call)
}

// ---------------------------------------------------------------- the Session popup

@(private)
share_popup :: proc(g:^Editor_Ui) -> ui.Id {return shell_id(g,"share_popup")}

SESSION_WIDTH :: f32(284)
SESSION_LABEL :: f32(74) // the column of the names of the rows

// The button of the bar: the editors of a session, with a green dot while one is open, and an
// accent dot in its place while an invitation waits.
@(private)
share_button :: proc(s:^Session,height:f32) {
    g:=s.gui
    ctx:=g.ctx
    id:=shell_id(g,"share")
    named_add(g,id)
    st:=collab_state(s)
    active:=st!=nil && st.role!=.None && st.phase!=.Ended
    tip:="Session"
    // An editor without its world, as the shell drawn alone, has none.
    invitations:=0
    if c:=collab_of(s);c!=nil {invitations=collab_invites_pending(&c.invites)}
    requests:=false
    if active && st.role==.Host {
        for &p in st.live.pending {if p.kind==.Import {requests=true;break}}
    }
    if requests {tip="Session, review imports"} else if invitations>0 {tip=fmt.tprintf("Session, %d invitations",invitations)} else if active {
        count:=0
        for &peer in st.peers {
            if peer.used && (st.role!=.Host || collab_editor_peer(&peer)) {count+=1}
        }
        tip=fmt.tprintf("Session, %d editors",count)
    }
    if ui.box(ctx,{width=ui.fixed(28),height=ui.fixed(height)}) {
        if ui.button(ctx,id,{icon=ui.icon_user(u8(User_Icon.Users)),icon_size=15,icon_color=active?ui.tone(ctx,"success"):{},tip=tip,variant="ghost",width=28,height=height,active=ui.popup_is_open(ctx,share_popup(g))}).clicked {
            anchor,_:=ui.widget_rect(ctx,id)
            ui.popup_open(ctx,share_popup(g),anchor)
        }
        pending:=invitations>0 || requests
        if active || pending {
            if ui.box(ctx,{width=ui.fixed(6),height=ui.fixed(6),fill=ui.tone(ctx,pending?"accent":"success"),radius=3,float={to=.Parent,anchor=.Top_Right,pivot=.Top_Right,offset={-4,4}}}) {}
        }
    }
}

// A row of the popup: its name in the column of names, then what follows.
@(private,deferred_in=share_row_end)
share_row :: proc(ctx:^ui.Context,name:string) -> bool {
    ui.box_begin(ctx,{width=ui.GROW,height=ui.fit(min=ui.metric(ctx,"row")),gap=8,align_y=.Center})
    ui.label(ctx,name,ui.metric(ctx,"font_label"),ui.tone(ctx,"text_muted"),SESSION_LABEL)
    return true
}
@(private)
share_row_end :: proc(ctx:^ui.Context,name:string) {ui.box_end(ctx,{})}

@(private)
share_build :: proc(s:^Session) {
    g:=s.gui
    ctx:=g.ctx
    popup:=share_popup(g)
    if !ui.popup_is_open(ctx,popup) {return}
    c:=collab_of(s)
    if c.name_length==0 && s.kai!=nil && s.kai.team!=nil {collab_name_set(s,"")}
    st:=collab_state(s)
    if ui.popup(ctx,popup,{width=SESSION_WIDTH,align_right=true,padding=12,gap=6}) {
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(22),align_y=.Center}) {
            ui.label(ctx,"Session",ui.metric(ctx,"font"),ui.tone(ctx,"text"),0,font=ui.FONT_SEMIBOLD)
            if ui.button(ctx,shell_id(g,"share_close"),{icon=.Cross,icon_size=12,icon_color=ui.tone(ctx,"text_muted"),variant="ghost",width=22,height=22}).clicked {ui.popup_close(ctx,popup)}
        }
        ui.spacer(ctx,-1,2)
        area:=shell_id(g,"share_list")
        ui.scroll_begin(ctx,area,&c.scroll,{height=ui.FIT,max_height=max(100,ctx.size.y-130),gap=6})
        defer ui.scroll_end(ctx,area,&c.scroll)
        reopening:=live_reopening(c)
        if !reopening && c.pending==nil && st==nil {
            if c.invites.incoming_count>0 || s.kai!=nil && s.kai.team!=nil {
                ui.text(ctx,"Share only with trusted writers. Their code runs locally after automatic checks.",ui.prose(ctx,ui.metric(ctx,"font_label"),ui.tone(ctx,"text_muted")))
            }
            share_invites_build(s,c)
        }
        switch {
        case reopening || c.pending!=nil:
            message:="Reopening the live session..." if reopening else "Preparing the host's project..."
            ui.label(ctx,message,ui.metric(ctx,"font_label"),ui.tone(ctx,"text_muted"),0)
            if ui.button(ctx,shell_id(g,"share_cancel"),{label="Cancel",width=-1,height=ui.metric(ctx,"control")}).clicked {collab_leave(s)}
        case st==nil || st.role==.None:
            if c.failure[0]!=0 {ui.text(ctx,base.text_get(c.failure[:]),ui.prose(ctx,ui.metric(ctx,"font_label"),ui.tone(ctx,"danger_soft")))}
            if share_row(ctx,"Name") {ui.text_field(ctx,shell_id(g,"share_name"),c.name[:],&c.name_length,{height=ui.metric(ctx,"row"),text={size=ui.metric(ctx,"font_label")},live=true,keep_caret=true})}
            share_sessions_build(s,c)
            if c.error!=.None {
                if share_row(ctx,"Error") {
                    ui.text(ctx,collab_error_text(c.error),
                        ui.prose(ctx,ui.metric(ctx,"font_label"),ui.tone(ctx,"danger_soft")))
                }
            }
            _,linked:=collab_link(s)
            if ui.button(ctx,shell_id(g,"share_host"),{label="Host",variant="accent",width=-1,height=ui.metric(ctx,"control"),size=ui.metric(ctx,"font_label"),center=true,disabled=s.mode!=.Edit || !linked}).clicked {
                c.error=collab_host(s,0,string(c.name[:c.name_length]))
            }
        case:
            c.error=.None
            #partial switch st.phase {
            case .Connecting: ui.label(ctx,"Asking the team's server...",ui.metric(ctx,"font_label"),ui.tone(ctx,"text_muted"),0)
            case .Updating:
                message:="Backing up the working copy..." if st.role==.Host else "Bringing the host's commit..."
                ui.label(ctx,message,ui.metric(ctx,"font_label"),ui.tone(ctx,"text_muted"),0)
            case .Syncing:    ui.label(ctx,"Receiving the scene...",ui.metric(ctx,"font_label"),ui.tone(ctx,"text_muted"),0)
            case .Ended:
                if share_row(ctx,"Reason") {ui.text(ctx,st.reason,ui.prose(ctx,ui.metric(ctx,"font_label"),ui.tone(ctx,"text")))}
            }
            if st.role==.Guest && st.phase>=.Syncing && st.role_in_repo<.Writer {ui.text(ctx,"You have read-only access to this repository.",ui.prose(ctx,ui.metric(ctx,"font_label"),ui.tone(ctx,"text_muted")))}
            share_proposals_build(s,st)
            if st.role==.Host && st.phase==.Joined {share_members_build(s,c,st)}
            if st.phase==.Joined {share_caption(ctx,"IN SESSION")}
            // A guest knows who is in the session from the roster, which comes after its Hello.
            for &peer,i in st.peers {
                if !peer.used || st.role==.Guest && st.phase<.Syncing {continue}
                if st.role==.Host && !collab_editor_peer(&peer) {continue}
                if ui.box(ctx,{width=ui.GROW,height=ui.fixed(28),gap=9,align_y=.Center}) {
                    name:=string(peer.name[:peer.name_length])
                    presence_initial_badge(ctx,{},collab_color(i),presence_initial(name),false)
                    ui.label(ctx,name,ui.metric(ctx,"font_label"),ui.tone(ctx,"text"),0,fade=true)
                    role:=i==0?"Host":"Guest"
                    if i==int(st.self) {role=fmt.tprintf("%s (you)",role)}
                    ui.label(ctx,role,ui.metric(ctx,"font_label"),ui.tone(ctx,"text_muted"))
                }
            }
            label:=st.role==.Host?"Stop":"Leave"
            if st.phase==.Ended {label="Close"}
            if ui.button(ctx,shell_id(g,"share_leave"),{label=label,variant="accent",width=-1,height=ui.metric(ctx,"control"),size=ui.metric(ctx,"font_label"),center=true}).clicked {collab_leave(s)}
        }
    }
}

// The live sessions others host of the project's repository, each with Join.
@(private)
share_sessions_build :: proc(s:^Session,c:^Collab) {
    list:[COLLAB_SESSIONS]remote.Live_Session
    n:=collab_sessions(s,list[:])
    if n==0 {return}
    g:=s.gui
    ctx:=g.ctx
    share_caption(ctx,"LIVE")
    for &x in list[:n] {
        ui.id_push(ctx,ui.id(ctx,"share_session",int(base.hash64(x.host[:]))))
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=8,align_y=.Center}) {
            name,device:=collab_member_names(s,x.host)
            share_identity(ctx,name!=""?name:"A member",device,true)
            if ui.button(ctx,ui.id(ctx,"join"),{label="Join",variant="field",width=0,height=ui.metric(ctx,"row"),size=ui.metric(ctx,"font_label"),padding=8,center=true,disabled=s.mode!=.Edit}).clicked {
                digits:[64]u8
                c.error=collab_join(s,vcs.hex_text(x.host[:],digits[:]),string(c.name[:c.name_length]))
            }
        }
        ui.id_pop(ctx)
    }
    ui.spacer(ctx,-1,2)
}

Api_Collab_Propose :: struct {
    folder:[project.RECENT_PATH]u8 `mirai:"text,label=Absolute workspace directory"`,
    revision:[64]u8 `mirai:"text,label=Host revision the files were edited from"`,
    paths:[LIVE_CHANGES][LIVE_PATH_BYTES]u8 `mirai:"text,trim,label=Relative Odin file names"`,
}

@(private)
api_collab_propose :: proc(s:^Session,call:^api.Call) {
    st:=collab_state(s)
    if st==nil || st.phase!=.Joined || !call.can_wait {
        api.call_fail(call,api.NOT_NOW,"Submit separately while joined")
        return
    }
    slot:=&st.live.proposing
    if call.kept==0 {
        if slot^!=nil {
            if api.kept_waits(call.server,slot^.ticket) || !live_work_poll(slot^) {
                api.call_fail(call,api.NOT_NOW,"Another proposal is being sent")
                return
            }
            live_work_destroy(slot^)
            slot^=nil
        }
        params:=api.call_params(call,Api_Collab_Propose)
        folder:=base.text_get(params.folder[:])
        rev:vcs.Revision
        // A recent base the host published still rebases three-way onto its revision (live_hold).
        if !os.is_absolute_path(folder) || !vcs.hex_parse(base.text_get(params.revision[:]),rev[:]) || rev=={} ||
           rev!=st.revision && !slice.contains(st.live.bases[:],rev) || params.paths[0][0]==0 {
            api.call_fail(call,api.INVALID_PARAMS,"Expected a folder, a current or recent host revision and paths")
            return
        }
        w,why:=live_work_create(s,st)
        if why!="" {api.call_fail(call,api.NOT_NOW,why);return}
        defer if slot^==nil {live_work_destroy(w)}
        w.revision=rev
        context.allocator=runtime.heap_allocator()
        root,err:=strings.clone(folder)
        if err!=nil {api.call_fail(call,api.SERVER_ERROR,"Out of memory");return}
        w.folder=root
        if reserve(&w.changes,LIVE_CHANGES)!=nil {api.call_fail(call,api.SERVER_ERROR,"Out of memory");return}
        for &name in params.paths {
            path:=base.text_get(name[:])
            if path=="" {continue}
            if !live_code_path(path,w.assets) {api.call_fail(call,api.INVALID_PARAMS,"Invalid source");return}
            copy,alloc:=strings.clone(path)
            if alloc!=nil {api.call_fail(call,api.SERVER_ERROR,"Out of memory");return}
            append(&w.changes,Live_Change{path=copy})
        }
        if !live_work_start(w,.Propose) {api.call_fail(call,api.SERVER_ERROR,"Cannot submit");return}
        call.server.ticket+=1
        w.ticket,call.kept=call.server.ticket,call.server.ticket
        slot^=w
        call.waits=true
        return
    }
    w:=slot^
    if w==nil || w.ticket!=call.kept {api.call_fail(call,api.NOT_NOW,"The session ended");return}
    if !live_work_poll(w) {call.waits=true;return}
    defer {live_work_destroy(w);slot^=nil}
    call.server.running.kept=0
    if w.problem!="" {api.call_fail(call,api.SERVER_ERROR,w.problem);return}
    if why:=live_submit(s,.Code,w.changes[:],w.draft);why!="" {
        api.call_fail(call,api.SERVER_ERROR,why)
        return
    }
    api_collab_proposals_result(s,call,0)
}
