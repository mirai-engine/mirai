package editor

import "core:crypto"
import "core:encoding/endian"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import ka "mirai:cook/kai"
import vcs "mirai:kai"
import "mirai:editor/kit"
import "mirai:kai/remote"
import "mirai:kai/client"
import "mirai:project"
import "mirai:std/base"
import "mirai:transport"
import "mirai:ui"

// Invitations to a session between the members of the project's Kai team. A
// host offers its session to a member with a role in its repository with one
// click: a note through the team's server (remote.note), which reaches the
// member's editors that watch the team (kai_watch.odin) and which this editor
// takes each frame into its own list, shown in the Session popup with a dot
// on the button while one waits. Accept joins the session of the note's
// sender; Decline tells the host and drops it; Ignore drops it and tells
// nobody. The server passes notes between members of the team alone, and says
// how many editors of the member took one. The members listed are those the
// server says have a role of their own in the repository, online first: an
// editor of theirs watches the team now (kai_watch_presence), so an invitation
// reaches it. An invitation is accepted only in the project of its team and
// repository, never into another one open by then.

COLLAB_INVITES :: 8  // invitations kept; a newer one past it replaces the oldest
COLLAB_MEMBERS :: 32 // members the Session popup lists

Collab_Answer :: enum u8 {Accept,Decline,Ignore}

// What one editor tells another of a session: an offer to join it, or the
// decline of an offer.
Collab_Kind :: enum u8 {Offer=1,Decline=2}

// A note between members, as it came: from and team as the server said them,
// the names as the team names them.
Collab_Note :: struct {
    kind:Collab_Kind,
    from:vcs.Key,
    team:vcs.Team_Id,
    repo:vcs.Repo_Id,
    id:u64,    // the sender's id of the offer; a decline names the offer's
    name:[vcs.NAME_MAX]u8, // of the sender
    name_len:int,
    repo_name:[vcs.NAME_MAX]u8,
    repo_name_len:int,
}

// A member of the project's team who may be offered a session.
Collab_Member :: struct {
    key:vcs.Key,
    online:bool, // an editor of theirs watches the team now
    name:[vcs.NAME_MAX]u8,
    name_len:int,
    device:[vcs.NAME_MAX]u8,
    device_len:int,
}

// An offer the host made in its session, and whether it was declined.
Collab_Invited :: struct {
    key:vcs.Key,
    id:u64,
    declined:bool,
}

Collab_Invites :: struct {
    incoming:[COLLAB_INVITES]Collab_Note, // offers to this editor, oldest first, one per sender
    incoming_count:int,
    members:[COLLAB_MEMBERS]Collab_Member, // of the project's team, but this machine
    member_count:int,
    invited:[COLLAB_MEMBERS]Collab_Invited, // made in the host's session open now
    invited_count:int,
    moved:u64,       // of the team's view when members were read
    link:remote.Link, // of the project when they were
    read:bool,        // they were
}

// The bytes of a note: kind, repository and the offer's id (little endian).
COLLAB_NOTE_BYTES :: 1+size_of(vcs.Repo_Id)+8

// Writes a note into buffer: its bytes.
collab_note_bytes :: proc(buffer:[]u8,kind:Collab_Kind,repo:vcs.Repo_Id,id:u64) -> []u8 {
    assert(len(buffer)>=COLLAB_NOTE_BYTES)
    repo:=repo
    buffer[0]=u8(kind)
    copy(buffer[1:],repo[:])
    endian.put_u64(buffer[1+size_of(vcs.Repo_Id):],.Little,id)
    return buffer[:COLLAB_NOTE_BYTES]
}

// Reads the bytes of a note from a member of team: false for bytes that are
// none. The names are the caller's.
collab_note_read :: proc(bytes:[]u8,team:vcs.Team_Id,from:vcs.Key,out:^Collab_Note) -> bool {
    if len(bytes)!=COLLAB_NOTE_BYTES {return false}
    if bytes[0]!=u8(Collab_Kind.Offer) && bytes[0]!=u8(Collab_Kind.Decline) {return false}
    out^={kind=Collab_Kind(bytes[0]),from=from,team=team}
    copy(out.repo[:],bytes[1:])
    out.id,_=endian.get_u64(bytes[1+size_of(vcs.Repo_Id):],.Little)
    return true
}

// What members sent: an offer replaces the one its sender made before, the
// oldest going when the list is full; a decline marks the offer it names.
collab_invites_receive :: proc(inv:^Collab_Invites,notes:[]Collab_Note) {
    for &n in notes {
        switch n.kind {
        case .Offer:
            if i:=collab_invite_find(inv,n.from);i>=0 {collab_invite_remove(inv,i)}
            if inv.incoming_count==COLLAB_INVITES {collab_invite_remove(inv,0)}
            inv.incoming[inv.incoming_count]=n
            inv.incoming_count+=1
        case .Decline:
            for &o in inv.invited[:inv.invited_count] {
                if o.key==n.from && o.id==n.id {o.declined=true}
            }
        }
    }
}

// Invitations waiting for an answer: the button of the bar shows a dot while
// there is one.
collab_invites_pending :: proc(inv:^Collab_Invites) -> int {return inv.incoming_count}

// The invitation from key, -1 when none.
collab_invite_find :: proc(inv:^Collab_Invites,from:vcs.Key) -> int {
    for &n,i in inv.incoming[:inv.incoming_count] {
        if n.from==from {return i}
    }
    return -1
}

@(private)
collab_invite_remove :: proc(inv:^Collab_Invites,i:int) {
    copy(inv.incoming[i:],inv.incoming[i+1:inv.incoming_count])
    inv.incoming_count-=1
}

// The offer made to key in the session open now, nil when none.
collab_invited_of :: proc(inv:^Collab_Invites,key:vcs.Key) -> ^Collab_Invited {
    for &o in inv.invited[:inv.invited_count] {
        if o.key==key {return &o}
    }
    return nil
}

// The team and repository of the open project, when its workspace is one of a team.
@(private)
collab_link :: proc(s:^Session) -> (link:remote.Link,ok:bool) {
    if s.kai==nil || s.kai.team==nil || s.kai.team.view.link.repo=={} || s.kai.state==nil {return}
    return s.kai.team.view.link,true
}

// Each frame: the notes the watch of the team took, and the members of the
// project's team once the team's view moved.
collab_invites_poll :: proc(s:^Session) {
    c:=collab_of(s)
    if c==nil {return}
    inv:=&c.invites
    if st:=c.state;st==nil || st.role!=.Host || st.phase!=.Joined {inv.invited_count=0}
    t:=s.kai!=nil?s.kai.team:nil
    if t==nil || t.status==.Closed {
        inv.member_count,inv.read=0,false
        return
    }
    taken:[KAI_NOTES]Kai_Note
    if n:=kai_watch_notes_take(&t.watch,taken[:]);n>0 {
        notes:=make([dynamic]Collab_Note,0,n,context.temp_allocator)
        for &x in taken[:n] {
            note:Collab_Note
            if !collab_note_read(x.bytes[:x.length],x.team,x.from,&note) {continue}
            // A note names its sender and repository as the team lists them, or it is dropped.
            repo,e:=remote.machine_repo(&t.machine,note.repo)
            if e!=.None || kai_repo_team(&t.machine,note.repo)!=x.team {continue}
            d:=client.repo_directory(&t.machine,note.repo)
            name,_,role:=collab_device(&d,x.from)
            if role==.None {continue}
            note.name_len=copy(note.name[:],name)
            note.repo_name_len=copy(note.repo_name[:],repo.name)
            append(&notes,note)
        }
        collab_invites_receive(inv,notes[:])
    }
    link,linked:=collab_link(s)
    if !linked {
        inv.member_count,inv.read=0,false
        return
    }
    // What the watch reads of presence moves the team's view.
    if link==inv.link && t.moved==inv.moved && inv.read {return}
    inv.moved,inv.link,inv.read=t.moved,link,true
    presence:[KAI_PRESENCE]remote.Presence
    n:=kai_watch_presence(&t.watch,link,presence[:])
    o:=client.repo_directory(&t.machine,link.repo)
    collab_members_set(inv,presence[:n],&o,t.machine.identity.key)
}

// The members to offer a session to: those of presence, as the server lists
// who has a role of their own in the repository, but self, the online first,
// with the names members gives them.
collab_members_set :: proc(inv:^Collab_Invites,presence:[]remote.Presence,members:^remote.Directory,self:vcs.Key) {
    inv.member_count=0
    for online in ([]bool{true,false}) {
        for p in presence {
            if p.key==self || (p.connections>0)!=online || inv.member_count==COLLAB_MEMBERS {continue}
            x:=&inv.members[inv.member_count]
            inv.member_count+=1
            x^={key=p.key,online=online}
            name,device,_:=collab_device(members,p.key)
            x.name_len=copy(x.name[:],name)
            x.device_len=copy(x.device[:],device)
        }
    }
}

// Whether the invitation n may be accepted in the project open now, of link:
// "" or why not. A session joins the open project's repository, so one of
// another team or repository would stand that project on a commit of another.
collab_invite_fits :: proc(n:^Collab_Note,link:remote.Link,linked:bool) -> string {
    if linked && link.repo==n.repo {return ""}
    repo:=string(n.repo_name[:n.repo_name_len])
    if repo=="" {repo="its repository"}
    return fmt.tprintf("This invitation is to %s: open that project, then accept",repo)
}

// Whether this editor has an open Kai team in n.team and can pull or join n.repo directly.
collab_invite_can_pull :: proc(s:^Session,n:^Collab_Note) -> bool {
    if s==nil || s.store.root=="" || s.kai==nil || s.kai.team==nil || s.kai.team.status==.Closed {return false}
    _, _, err:=remote.machine_team(&s.kai.team.machine,n.team)
    return err==.None
}

// Searches known local projects (open project, recent projects, and the
// default projects folder) for a Kai workspace linked to (team, repo).
collab_local_project_find :: proc(s:^Session,t:^remote.Machine,team:vcs.Team_Id,repo:vcs.Repo_Id,repo_name:="",location:="") -> (folder:string,found:bool) {
    if s==nil || t==nil || s.store.root=="" {return}
    matches :: proc(s:^Session,t:^remote.Machine,dir:string,team:vcs.Team_Id,repo:vcs.Repo_Id) -> bool {
        if dir=="" || !ka.project_exists(dir) {return false}
        local,_,_,_,ok:=vcs.workspace_working_info(&s.store,dir)
        if !ok {return false}
        l,linked:=remote.machine_link_of(t,local)
        return linked && l.server==t.server && l.repo==repo
    }
    if matches(s,t,s.project_root,team,repo) {return s.project_root,true}
    if s.projects!=nil {
        for i in 0..<project.recent_count(&s.projects.recent) {
            path:=base.text_get(s.projects.recent.projects[i].path[:])
            if matches(s,t,path,team,repo) {return strings.clone(path,context.temp_allocator),true}
        }
    }
    base_dir:=location
    if base_dir=="" && s.projects!=nil {
        if s.projects.location_length==0 {projects_location_default(s.projects)}
        base_dir=strings.trim_space(string(s.projects.location[:s.projects.location_length]))
    }
    if base_dir=="" {
        if home,err:=os.user_home_dir(context.temp_allocator);err==nil {
            base_dir=project.path(home,"Mirai",allocator=context.temp_allocator)
        }
    }
    if base_dir!="" && repo_name!="" && vcs.repo_name_valid(repo_name) {
        candidate:=project.path(base_dir,repo_name,allocator=context.temp_allocator)
        if matches(s,t,candidate,team,repo) {return candidate,true}
        for n in 2..=64 {
            alt:=project.path(base_dir,fmt.tprintf("%s-%d",repo_name,n),allocator=context.temp_allocator)
            if matches(s,t,alt,team,repo) {return alt,true}
        }
    }
    return "",false
}

// Resolves where (team, repo) lives locally, or where it should be cloned if absent.
collab_project_join_target :: proc(s:^Session,t:^remote.Machine,team:vcs.Team_Id,repo:vcs.Repo_Id,repo_name:string,explicit_folder:="") -> (local_root,clone_folder:string) {
    if explicit_folder!="" {
        folder:=project.path_absolute(explicit_folder,context.temp_allocator)
        if ka.project_exists(folder) {
            if local,_,_,_,ok:=vcs.workspace_working_info(&s.store,folder);ok {
                if l,linked:=remote.machine_link_of(t,local);linked && l.server==t.server && l.repo==repo {
                    return folder,""
                }
            }
        }
        return "",folder
    }
    if existing,found:=collab_local_project_find(s,t,team,repo,repo_name);found {return existing,""}
    if s.projects!=nil && s.projects.location_length==0 {projects_location_default(s.projects)}
    if picked:=kai_clone_folder(s,repo,repo_name);picked!="" {return "",picked}
    if home,err:=os.user_home_dir(context.temp_allocator);err==nil && repo_name!="" && vcs.repo_name_valid(repo_name) {
        base_dir:=project.path(home,"Mirai",allocator=context.temp_allocator)
        candidate:=project.path(base_dir,repo_name,allocator=context.temp_allocator)
        if !os.exists(candidate) {return "",candidate}
        for n in 2..=64 {
            alt:=project.path(base_dir,fmt.tprintf("%s-%d",repo_name,n),allocator=context.temp_allocator)
            if !os.exists(alt) {return "",alt}
        }
        return "",candidate
    }
    return "",""
}

// The request that sends a note to the member key through the server of
// link's team, off the frames (kai_requests.odin); its bytes are temporary.
@(private)
collab_note_params :: proc(key:vcs.Key,team:vcs.Team_Id,repo:vcs.Repo_Id,kind:Collab_Kind,id:u64) -> Kai_Request_Params {
    buffer:=make([]u8,COLLAB_NOTE_BYTES,context.temp_allocator)
    return {kind=.Note,team=team,key=key,note=collab_note_bytes(buffer,kind,repo,id),offer=kind==.Offer?id:0}
}

// Offers the host's session to the member key: "" once the team's server is
// asked to carry it, or why not. The member shows as invited once an editor
// of theirs got it, and a notice says when none did.
collab_invite_send :: proc(s:^Session,key:vcs.Key) -> string {
    params,why:=collab_invite_params(s,key)
    if why!="" {return why}
    return kai_request_start(s,params,0)
}

// The request that offers the host's session to the member key, or why there is none.
collab_invite_params :: proc(s:^Session,key:vcs.Key) -> (params:Kai_Request_Params,why:string) {
    c:=collab_of(s)
    st:=collab_state(s)
    if c==nil || st==nil || st.role!=.Host || st.phase!=.Joined {return {},"Host a session first"}
    if collab_member_here(st,key) {return {},"This member has already joined"}
    link,linked:=collab_link(s)
    if !linked {return {},"The project is in no Kai team"}
    inv:=&c.invites
    if collab_invited_of(inv,key)==nil && inv.invited_count==COLLAB_MEMBERS {return {},"This session invited as many members as it keeps"}
    id:u64
    when crypto.HAS_RAND_BYTES {
        for id==0 {crypto.rand_bytes(mem.ptr_to_bytes(&id))}
    } else {
        return {},collab_error_text(.No_Random)
    }
    team:=kai_repo_team(&s.kai.team.machine,link.repo)
    if team=={} {return {},"Direct invitations require a shared team"}
    return collab_note_params(key,team,link.repo,.Offer,id),""
}

// An editor of the member key got the invitation id: its row says so.
collab_invite_sent :: proc(s:^Session,key:vcs.Key,id:u64) {
    c:=collab_of(s)
    if c==nil {return}
    inv:=&c.invites
    offer:=collab_invited_of(inv,key)
    if offer==nil {
        if inv.invited_count==COLLAB_MEMBERS {return}
        offer=&inv.invited[inv.invited_count]
        inv.invited_count+=1
    }
    offer^={key=key,id=id}
}

// Answers the invitation from key: "" or why not. Accept joins the session
// its sender hosts and keeps the invitation when the join is refused; at and
// network go to collab_join. Decline tells the sender
// when one of its editors is connected, and drops it; Ignore drops it alone.
collab_invite_answer :: proc(s:^Session,from:vcs.Key,answer:Collab_Answer,at:=transport.Address{},network:=transport.Transport{}) -> string {
    c:=collab_of(s)
    if c==nil {return "The editor has no session state"}
    inv:=&c.invites
    i:=collab_invite_find(inv,from)
    if i<0 {return "No invitation from that member waits"}
    n:=inv.incoming[i]
    switch answer {
    case .Accept:
        link,linked:=collab_link(s)
        digits:[64]u8
        host:=vcs.hex_text(n.from[:],digits[:])
        if why:=collab_invite_fits(&n,link,linked);why!="" {
            if !collab_invite_can_pull(s,&n) {return why}
            repo_name:=string(n.repo_name[:n.repo_name_len])
            local_root,clone_folder:=collab_project_join_target(s,&s.kai.team.machine,n.team,n.repo,repo_name)
            if local_root=="" && clone_folder=="" {return why}
            if error:=collab_join_link(s,{server=s.kai.team.machine.server,repo=n.repo},host,"",local_root=local_root,clone_folder=clone_folder,at=at,network=network);error!=.None {
                return collab_error_text(error)
            }
        } else if error:=collab_join(s,host,"",at=at,network=network);error!=.None {
            return collab_error_text(error)
        }
    case .Decline:
        if s.kai!=nil && s.kai.team!=nil && s.kai.team.status!=.Closed {
            kai_request_start(s,collab_note_params(n.from,n.team,n.repo,.Decline,n.id),0)
        }
    case .Ignore:
    }
    collab_invite_remove(inv,i)
    return ""
}

// ---------------------------------------------------------------- the Session popup

@(private)
share_caption :: proc(ctx:^ui.Context,title:string) {
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(20),align_y=.End}) {
        ui.text(ctx,title,kit.caption_style(ctx),ui.GROW,ui.GROW)
    }
}

@(private)
share_identity :: proc(ctx:^ui.Context,name,device:string,online:bool) {
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,direction=.Column}) {
        ui.label(ctx,name,ui.metric(ctx,"font_label"),ui.tone(ctx,"text" if online else "text_muted"),0,font=ui.FONT_MEDIUM,fade=true)
        if device!="" {ui.label(ctx,device,ui.metric(ctx,"font_caption"),ui.tone(ctx,"text_muted"),0,fade=true)}
    }
}

// The invitations waiting, each with who sent it, the repository and its answers.
@(private)
share_invites_build :: proc(s:^Session,c:^Collab) {
    inv:=&c.invites
    if inv.incoming_count==0 {return}
    g:=s.gui
    ctx:=g.ctx
    share_caption(ctx,"INVITATIONS")
    for &n in inv.incoming[:inv.incoming_count] {
        // The list may change between hit testing and drawing the answers.
        ui.id_push(ctx,ui.id(ctx,"share_invite",int(base.hash64(n.from[:],n.id))))
        text:=fmt.tprintf("%s invites you to %s",string(n.name[:n.name_len]),string(n.repo_name[:n.repo_name_len]))
        ui.text(ctx,text,ui.prose(ctx,ui.metric(ctx,"font_label"),ui.tone(ctx,"text")))
        link,linked:=collab_link(s)
        elsewhere:=collab_invite_fits(&n,link,linked)
        can_pull:=elsewhere!="" && collab_invite_can_pull(s,&n)
        if elsewhere!="" {
            note:=elsewhere
            if can_pull {
                repo:=string(n.repo_name[:n.repo_name_len])
                if repo=="" {repo="this project"}
                note=fmt.tprintf("Accept pulls %s locally if absent and joins",repo)
            }
            ui.text(ctx,note,ui.prose(ctx,ui.metric(ctx,"font_label"),ui.tone(ctx,"text_muted")))
        }
        answer:Maybe(Collab_Answer)
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=6,align_y=.Center}) {
            height:=ui.metric(ctx,"control")
            if ui.button(ctx,ui.id(ctx,"accept"),{label="Accept",variant="accent",width=-1,height=height,size=ui.metric(ctx,"font_label"),center=true,disabled=s.mode!=.Edit || (elsewhere!="" && !can_pull)}).clicked {answer=.Accept}
            if ui.button(ctx,ui.id(ctx,"decline"),{label="Decline",variant="field",width=-1,height=height,size=ui.metric(ctx,"font_label"),center=true}).clicked {answer=.Decline}
            if ui.button(ctx,ui.id(ctx,"ignore"),{label="Ignore",variant="ghost",width=-1,height=height,size=ui.metric(ctx,"font_label"),center=true}).clicked {answer=.Ignore}
        }
        ui.id_pop(ctx)
        if a,ok:=answer.?;ok {
            if why:=collab_invite_answer(s,n.from,a);why!="" {notify(s,why)}
            break
        }
    }
    ui.spacer(ctx,-1,2)
}

// A joined guest may have lost its watch of the team. The session itself says
// that it is here until it disconnects.
@(private)
collab_member_here :: proc(st:^Collab_State,key:vcs.Key) -> bool {
    if st==nil || st.role!=.Host {return false}
    for &peer in st.peers[1:] {
        if collab_editor_peer(&peer) && peer.key==key {return true}
    }
    return false
}

@(private)
share_members_build :: proc(s:^Session,c:^Collab,st:^Collab_State) {
    if _,linked:=collab_link(s);!linked {return}
    g:=s.gui
    ctx:=g.ctx
    inv:=&c.invites
    shown:=false
    for &m in inv.members[:inv.member_count] {
        if collab_member_here(st,m.key) {continue}
        if !shown {share_caption(ctx,"MEMBERS");shown=true}
        offer:=collab_invited_of(inv,m.key)
        ui.id_push(ctx,ui.id(ctx,"share_member",int(base.hash64(m.key[:]))))
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,gap=8,align_y=.Center}) {
            if ui.box(ctx,{width=ui.fixed(7),height=ui.fixed(7),fill=ui.tone(ctx,m.online?"success":"text_muted"),radius=3.5}) {}
            name:=string(m.name[:m.name_len])
            if name=="" {name=vcs.hex_text(m.key[:4],m.name[:])}
            device:=string(m.device[:m.device_len])
            if !m.online {device=device==""?"offline":fmt.tprintf("%s, offline",device)}
            share_identity(ctx,name,device,m.online)
            invited:=offer!=nil && !offer.declined
            if offer!=nil && offer.declined {ui.label(ctx,"Declined",ui.metric(ctx,"font_label"),ui.tone(ctx,"text_muted"))}
            label:=invited?"Invited":"Invite"
            if ui.button(ctx,ui.id(ctx,"invite"),{label=label,variant="field",width=0,height=ui.metric(ctx,"row"),size=ui.metric(ctx,"font_label"),padding=8,center=true,disabled=invited || !m.online}).clicked {
                if why:=collab_invite_send(s,m.key);why!="" {notify(s,why)}
            }
        }
        ui.id_pop(ctx)
    }
}
