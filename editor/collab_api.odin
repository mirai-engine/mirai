package editor

import "core:fmt"
import "core:strings"
import "core:sync"
import "mirai:cook/share"
import "mirai:editor/api"
import vcs "mirai:kai"
import wire "mirai:net"
import "mirai:platform"
import "mirai:std/base"
import "mirai:ui"

// The collab.* methods of the API and the Share popup of the bar.

Api_Collab_Host_Params :: struct {
    port:int `mirai:"optional,min=0,max=65535,label=0: the default port"`,
    name:[COLLAB_NAME_BYTES]u8 `mirai:"text,optional"`,
}

Api_Collab_Join_Params :: struct {
    invite:[wire.INVITE_TEXT_BYTES+1]u8 `mirai:"text,label=The host's invitation code"`,
    name:[COLLAB_NAME_BYTES]u8 `mirai:"text,optional"`,
    folder:[512]u8 `mirai:"text,optional,label=Where the host's project goes: empty or the open project, updated by three ways; another folder, new or joined before, is opened once it has the files and joins the session from there"`,
}

Api_Collab_Project :: struct {
    peers:int `mirai:"label=Connections the project moves over"`,
    sent,received:u64 `mirai:"label=Chunk bytes sent to and received from the others"`,
    send_rate,receive_rate:f64 `mirai:"label=Bytes per second now"`,
    bad:int `mirai:"label=Peers that sent what no peer sends: neither asked nor served since"`,
    refused:u64 `mirai:"label=Their messages refused"`,
}

Api_Collab_Transport :: struct {
    connections:int,
    packets_sent,packets_received:u64,
    packets_invalid:u64 `mirai:"label=Datagrams with a wrong size, checksum or contents"`,
    handshakes_refused:u64 `mirai:"label=Handshakes answered with a denial"`,
    handshakes_dropped:u64 `mirai:"label=Handshakes ignored, including invalid invitations"`,
}

Api_Collab_Line :: struct {text:[COLLAB_LINE_BYTES]u8 `mirai:"text"`}

Api_Collab_Join :: struct {
    phase:share.Join_Phase `mirai:"label=Connecting, Snapshot (asking for the project), Files, Packages (their builds from the peers), Done"`,
    folder:[512]u8 `mirai:"text,label=Where the files of the host go"`,
    opening:bool `mirai:"label=The folder is being built to open it: the editor started on it joins the session"`,
    files,files_done:int `mirai:"label=Files to fetch, and fetched"`,
    bytes,bytes_done:i64 `mirai:"label=Bytes of the files to fetch, and here"`,
    received:u64 `mirai:"label=Chunk bytes received in the phase"`,
    rate:f64 `mirai:"label=Bytes received per second lately"`,
    left:f64 `mirai:"label=Seconds the files still need at that rate; -1: unknown"`,
    written,removed:int `mirai:"label=Files written and removed, once the files are done"`,
    kept:[COLLAB_LINES]Api_Collab_Line `mirai:"label=Files left as this editor changed them, each with why; the first of kept_count"`,
    kept_count:int,
    failed:[COLLAB_LINES]Api_Collab_Line `mirai:"label=Files not written or removed, each with why and how to fix it; the first of failed_count"`,
    failed_count:int,
    error:[256]u8 `mirai:"text,label=Why the join stopped"`,
}

Api_Collab_Peer :: struct {
    id:u8,
    name:[COLLAB_NAME_BYTES]u8 `mirai:"text"`,
    joined,self:bool,
    playing:bool `mirai:"label=Inside a Play or Simulate"`,
    serving:bool `mirai:"label=Serving a game on the network"`,
    in_game:bool `mirai:"label=A guest playing the game the host serves"`,
}

Api_Collab_Member :: struct {
    key:[64]u8 `mirai:"text,label=Its device key in hex"`,
    name,device:[vcs.NAME_MAX]u8 `mirai:"text,label=As the org record names them"`,
    invited:bool `mirai:"label=Offered this host's session, and not declined"`,
    declined:bool `mirai:"label=Declined this host's session"`,
}

Api_Collab_Invite :: struct {
    from:[64]u8 `mirai:"text,label=The sender's device key in hex"`,
    name:[vcs.NAME_MAX]u8 `mirai:"text,label=The sender, as the org record names the member"`,
    repository:[vcs.NAME_MAX]u8 `mirai:"text,label=The repository of the session"`,
}

Api_Collab_Invite_Params :: struct {
    member:[64]u8 `mirai:"text,label=A member of members: its name, or at least 4 hex digits of its key"`,
}

Api_Collab_Answer_Params :: struct {
    from:[64]u8 `mirai:"text,label=The sender of an invitation of invites: its name, or at least 4 hex digits of its key"`,
    answer:Collab_Answer `mirai:"label=Accept: join the session into the open project; Decline: tell the sender and drop it; Ignore: drop it, telling nobody"`,
}

Api_Collab_Status :: struct {
    role:Collab_Role,
    phase:Collab_Phase,
    invite:[wire.INVITE_TEXT_BYTES+1]u8 `mirai:"text,label=The host: the code to give others to join with"`,
    port:int,
    reason:[96]u8 `mirai:"text,label=Why the session ended"`,
    peers:[COLLAB_PEERS]Api_Collab_Peer `mirai:"label=The first count are in the session"`,
    count:int,
    fetching:int `mirai:"label=Files other editors changed whose chunks are on their way"`,
    join:Api_Collab_Join `mirai:"label=A guest: how its folder is brought to the host's snapshot before it enters the scene"`,
    project:Api_Collab_Project `mirai:"label=What the session moved of the project and its builds"`,
    transport:Api_Collab_Transport `mirai:"label=Datagrams and handshakes of the local session socket"`,
    offers:int `mirai:"label=The host: new snapshots of its project offered during the session, each once its files changed and were quiet"`,
    updates:int `mirai:"label=A guest: updates of its folder to a new snapshot of the host done in the session; join says the last"`,
    sent_edits,received_edits,sent_ops,received_ops:u64,
    members:[COLLAB_MEMBERS]Api_Collab_Member `mirai:"label=Members of the project's Kai org but this machine; the first member_count. An invitation reaches those whose editor is connected to the org's server"`,
    member_count:int,
    invites:[COLLAB_INVITES]Api_Collab_Invite `mirai:"label=Invitations to sessions waiting for an answer, oldest first; the first invite_count. The Session button shows a dot while there is one"`,
    invite_count:int,
}

@(private)
collab_api_register :: proc(s:^Session,st:^Api_State) {
    api_register(s,st,{
        name="collab.host",
        summary="Prepares a share. Poll collab.status for the invitation or the Ended phase.",
        params=type_info_of(Api_Collab_Host_Params),result=type_info_of(Api_Collab_Status),
        run=api_collab_host,
    })
    api_register(s,st,{name="collab.join",summary="Enters the session of another editor: first a folder is brought to the host's project (its files), then the scene is replaced by its scene. Returns at once: poll collab.status until phase is Joined; its join says how far the folder is.",params=type_info_of(Api_Collab_Join_Params),result=type_info_of(Api_Collab_Status),flags={.Destructive},run=api_collab_join})
    api_register(s,st,{name="collab.leave",summary="Ends the session; the scene stays as it is.",result=type_info_of(Api_Collab_Status),flags={.Idempotent},run=api_collab_leave})
    api_register(s,st,{name="collab.invite",summary="Offers the code of the session this editor hosts to a member of the project's Kai org (members of collab.status), as a note through the org's server to the member's connected editors.",params=type_info_of(Api_Collab_Invite_Params),result=type_info_of(Api_Collab_Status),run=api_collab_invite})
    api_register(s,st,{name="collab.answer",summary="Answers an invitation of invites of collab.status: Accept joins its session as collab.join does, Decline tells its sender, Ignore drops it.",params=type_info_of(Api_Collab_Answer_Params),result=type_info_of(Api_Collab_Status),flags={.Destructive},run=api_collab_answer})
    api_register(s,st,{name="collab.status",summary="The session this editor shares or joined: who is in it and how others join it.",result=type_info_of(Api_Collab_Status),flags={.Read_Only},run=api_collab_status})
}

@(private)
api_collab_result :: proc(s:^Session,call:^api.Call) {
    r:=api.call_result(call,Api_Collab_Status)
    st:=collab_state(s)
    if st==nil {
        api_collab_invites_result(s,r)
        return
    }
    r.role,r.phase=st.role,st.phase
    base.text_set(r.invite[:],string(st.code[:st.code_length]))
    base.text_set(r.reason[:],st.reason)
    r.port=st.port
    for &peer,i in st.peers {
        if !peer.used || st.role==.Host && !collab_editor_peer(&peer) {continue}
        r.peers[r.count]={id=u8(i),joined=peer.joined || i==0,self=i==int(st.self),playing=peer.playing,serving=peer.serving,in_game=peer.in_game}
        if i==int(st.self) {
            r.peers[r.count].playing=run_find(s,0)!=nil
            r.peers[r.count].in_game=collab_in_game(s)
            offer:[COLLAB_OFFER_BYTES]u8
            r.peers[r.count].serving=collab_offer(s,offer[:])>0
        }
        base.text_set(r.peers[r.count].name[:],string(peer.name[:peer.name_length]))
        r.count+=1
    }
    r.fetching=len(st.fetches)
    r.sent_edits,r.received_edits,r.sent_ops,r.received_ops=st.sent_edits,st.received_edits,st.sent_ops,st.received_ops
    if j:=st.join;j!=nil {api_collab_join_result(j,&r.join)}
    r.offers,r.updates=st.offers,st.updates
    api_collab_invites_result(s,r)
    stats:=wire.host_stats(collab_host_lock(st))
    collab_host_unlock(st)
    r.transport={
        connections=stats.connections,
        packets_sent=stats.packets_sent,packets_received=stats.packets_received,
        packets_invalid=stats.packets_invalid,
        handshakes_refused=stats.handshakes_refused,handshakes_dropped=stats.handshakes_dropped,
    }
    if st.node!=nil {
        t:=share.node_totals(st.node)
        r.project={peers=t.connected,sent=t.sent,received=t.received,send_rate=t.send_rate,receive_rate=t.receive_rate,bad=t.bad,refused=t.refused}
    }
}

@(private)
api_collab_join_result :: proc(j:^Collab_Join,r:^Api_Collab_Join) {
    state:=share.join_progress_read(&j.progress)
    r.phase,r.opening=state.phase,j.opening
    base.text_set(r.folder[:],j.folder)
    r.files,r.files_done,r.bytes,r.bytes_done=state.files,state.files_done,state.bytes,state.bytes_done
    r.received,r.rate,r.left=state.received,state.rate,state.left
    r.kept_count=state.kept
    // The report is the thread's until it is done.
    if !sync.atomic_load(&j.done) {return}
    lines :: proc(into:[]Api_Collab_Line,count:^int,from:[]string) {
        count^=len(from)
        for line,k in from[:min(len(from),len(into))] {base.text_set(into[k].text[:],line)}
    }
    r.written,r.removed=j.report.written,j.report.removed
    lines(r.kept[:],&r.kept_count,j.report.kept[:])
    lines(r.failed[:],&r.failed_count,j.report.failed[:])
    base.text_set(r.error[:],j.error)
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
    if error:=collab_join(s,base.text_get(params.invite[:]),base.text_get(params.name[:]),base.text_get(params.folder[:]));error!=.None {
        code:=api.INVALID_PARAMS if error==.Invite else api.SERVER_ERROR
        api.call_fail(call,code,collab_error_text(error))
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

// ---------------------------------------------------------------- the Share popup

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
    if invitations>0 {tip=fmt.tprintf("Session, %d invitations",invitations)} else if active {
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
        pending:=invitations>0
        if active || pending {
            if ui.box(ctx,{width=ui.fixed(6),height=ui.fixed(6),fill=ui.tone(ctx,pending?"accent":"success"),radius=3,float={to=.Parent,anchor=.Top_Right,pivot=.Top_Right,offset={-4,4}}}) {}
        }
    }
}

// A row of the popup: its name in the column of names, then what follows.
@(private,deferred_in=share_row_end)
share_row :: proc(ctx:^ui.Context,name:string,height:f32=26) -> bool {
    ui.box_begin(ctx,{width=ui.GROW,height=ui.fixed(height),gap=8,align_y=.Center})
    ui.label(ctx,name,10.5,ui.tone(ctx,"text_muted"),SESSION_LABEL)
    return true
}
@(private)
share_row_end :: proc(ctx:^ui.Context,name:string,height:f32) {ui.box_end(ctx,{})}

// A code of the invitation with its own Copy, then in its box across the popup, which a code of
// two addresses needs; without a code, why there is none.
@(private)
share_code :: proc(s:^Session,id,name,code,missing:string) {
    g:=s.gui
    ctx:=g.ctx
    if share_row(ctx,name) {
        ui.spacer(ctx,-1,0)
        if ui.button(ctx,shell_id(g,id),{label="Copy",variant="field",width=0,height=24,size=10.5,padding=8,center=true,disabled=code==""}).clicked {
            platform.clipboard_set(s.app.platform,code)
            notify(s,"Copied the code")
        }
    }
    // A code is wider than the popup: six of its groups a line.
    LINE :: 6*5
    lines:=code!=""?(len(code)+LINE-1)/LINE:1
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(f32(18*lines+6)),direction=.Column,padding={6,3,6,3},fill=ui.tone(ctx,"well"),stroke=ui.tone(ctx,"well_stroke"),radius=ui.metric(ctx,"radius_control"),clip_x=true}) {
        if code=="" {ui.label(ctx,missing,ui.metric(ctx,"font_label"),ui.tone(ctx,"text_muted"),0)}
        for at:=0;at<len(code);at+=LINE {ui.label(ctx,code[at:min(at+LINE-1,len(code))],10.5,ui.tone(ctx,"text"),0)}
    }
}

@(private)
share_build :: proc(s:^Session) {
    g:=s.gui
    ctx:=g.ctx
    popup:=share_popup(g)
    if !ui.popup_is_open(ctx,popup) {return}
    c:=collab_of(s)
    if c.name_length==0 {collab_name_set(c,"Editor")}
    st:=collab_state(s)
    if ui.popup(ctx,popup,{width=SESSION_WIDTH,align_right=true,padding=12,gap=6}) {
        if ui.box(ctx,{width=ui.GROW,height=ui.fixed(22),align_y=.Center}) {
            ui.label(ctx,"Session",13,ui.tone(ctx,"text"),0,font=ui.FONT_SEMIBOLD)
            if ui.button(ctx,shell_id(g,"share_close"),{icon=.Cross,icon_size=12,icon_color=ui.tone(ctx,"text_muted"),variant="ghost",width=22,height=22}).clicked {ui.popup_close(ctx,popup)}
        }
        ui.spacer(ctx,-1,2)
        share_invites_build(s,c)
        switch {
        case st==nil || st.role==.None:
            if share_row(ctx,"Name") {ui.text_field(ctx,shell_id(g,"share_name"),c.name[:],&c.name_length,{height=24,size=11,live=true,keep_caret=true})}
            if c.joining {
                if share_row(ctx,"Invitation") {
                    ui.text_field(ctx,shell_id(g,"share_address"),c.join[:],&c.join_length,{
                        height=24,size=11,placeholder="Paste invitation",live=true,keep_caret=true,
                    })
                }
            }
            if c.error!=.None {
                if share_row(ctx,"Error") {
                    ui.text(ctx,collab_error_text(c.error),
                        ui.prose(ctx,ui.metric(ctx,"font_label"),ui.tone(ctx,"danger_soft")))
                }
            }
            if ui.box(ctx,{width=ui.GROW,height=ui.fixed(26),gap=8,align_y=.Center}) {
                busy:=s.mode!=.Edit
                if ui.button(ctx,shell_id(g,"share_join"),{label="Join",variant="field",width=-1,height=ui.metric(ctx,"control"),size=11,center=true,disabled=busy || c.joining && c.join_length==0}).clicked {
                    if c.joining {c.error=collab_join(s,string(c.join[:c.join_length]),string(c.name[:c.name_length]))} else {c.joining=true;ui.edit_request(ctx,shell_id(g,"share_address"))}
                }
                if ui.button(ctx,shell_id(g,"share_host"),{label="Host",variant="accent",width=-1,height=ui.metric(ctx,"control"),size=11,center=true,disabled=busy}).clicked {
                    c.error=collab_host(s,0,string(c.name[:c.name_length]))
                }
            }
        case:
            c.error=.None
            #partial switch st.phase {
            case .Connecting: ui.label(ctx,"Connecting...",10.5,ui.tone(ctx,"text_muted"),0)
            case .Updating:
                message:="Preparing the project..." if st.role==.Host else collab_join_text(st.join)
                ui.label(ctx,message,10.5,ui.tone(ctx,"text_muted"),0)
            case .Syncing:    ui.label(ctx,"Receiving the scene...",10.5,ui.tone(ctx,"text_muted"),0)
            case .Ended:
                if share_row(ctx,"Reason") {ui.text(ctx,st.reason,ui.prose(ctx,10.5,ui.tone(ctx,"text")))}
            }
            // A guest updating its folder to a new snapshot of the host.
            if st.phase==.Joined && st.join!=nil && st.join.update && !st.join.finished {ui.label(ctx,collab_join_text(st.join),10.5,ui.tone(ctx,"text_muted"),0)}
            share_join_lines(s,st)
            if st.role==.Host && st.phase==.Joined {
                // One code joins from anywhere: a guest asks at both of its addresses.
                share_code(s,"share_copy","Code",string(st.code[:st.code_length]),"Opening the port on the router...")
                share_members_build(s,c,st)
            }
            // A guest knows who is in the session from the roster, which comes after its Hello.
            for &peer,i in st.peers {
                if !peer.used || st.role==.Guest && st.phase<.Syncing {continue}
                if st.role==.Host && !collab_editor_peer(&peer) {continue}
                if ui.box(ctx,{width=ui.GROW,height=ui.fixed(28),gap=9,align_y=.Center}) {
                    if ui.box(ctx,{width=ui.fixed(9),height=ui.fixed(9),fill=collab_color(i),radius=4.5}) {}
                    name:=string(peer.name[:peer.name_length])
                    if i==int(st.self) {name=fmt.tprintf("%s (you)",name)}
                    ui.label(ctx,name,12,ui.tone(ctx,"text"),0)
                    ui.label(ctx,i==0?"Host":"Guest",ui.metric(ctx,"font_label"),ui.tone(ctx,"text_muted"))
                }
            }
            label:=st.role==.Host?"Stop":"Leave"
            if st.phase==.Ended {label="Close"}
            if ui.button(ctx,shell_id(g,"share_leave"),{label=label,variant="accent",width=-1,height=ui.metric(ctx,"control"),size=11,center=true}).clicked {collab_leave(s)}
        }
    }
}

// What a guest's join left as it was and could not do: the files it kept and those it could
// not write.
@(private)
share_join_lines :: proc(s:^Session,st:^Collab_State) {
    j:=st.join
    if j==nil || !j.finished {return}
    ctx:=s.gui.ctx
    muted:=ui.prose(ctx,ui.metric(ctx,"font_label"),ui.tone(ctx,"text_muted"))
    danger:=ui.prose(ctx,ui.metric(ctx,"font_label"),ui.tone(ctx,"danger_soft"))
    for line in j.report.kept[:min(len(j.report.kept),COLLAB_LINES)] {ui.text(ctx,line,muted)}
    if len(j.report.kept)>COLLAB_LINES {ui.text(ctx,fmt.tprintf("%d more kept",len(j.report.kept)-COLLAB_LINES),muted)}
    for line in j.report.failed[:min(len(j.report.failed),COLLAB_LINES)] {ui.text(ctx,line,danger)}
}
