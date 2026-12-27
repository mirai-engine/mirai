package editor

import "core:testing"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:ui"

@(private="file")
invite_note :: proc(kind:Collab_Kind,from:u8,id:u64,name:string="Ana") -> (n:Collab_Note) {
    n.kind,n.id=kind,id
    n.from[0]=from
    n.name_len=copy(n.name[:],name)
    n.repo_name_len=copy(n.repo_name[:],"game")
    return
}

// A note's bytes read back as they were written; bytes that are no note are
// refused.
@(test)
collab_notes_read_back_and_refuse_what_is_none :: proc(t:^testing.T) {
    buffer:[COLLAB_NOTE_BYTES]u8
    repo:=vcs.Repo_Id{0=7,15=9}
    team:=vcs.Team_Id{0=3}
    from:=vcs.Key{0=5}
    n:Collab_Note
    testing.expect(t,collab_note_read(collab_note_bytes(buffer[:],.Offer,repo,0x0102030405060708),team,from,&n),"an offer reads")
    testing.expect(t,n.kind==.Offer && n.repo==repo && n.team==team && n.from==from && n.id==0x0102030405060708,"it is what was written")
    testing.expect(t,collab_note_read(collab_note_bytes(buffer[:],.Decline,repo,9),team,from,&n) && n.kind==.Decline && n.id==9,"a decline reads")
    long:=make([]u8,COLLAB_NOTE_BYTES+1,context.temp_allocator)
    long[0]=u8(Collab_Kind.Offer)
    hostile:=[][]u8{{},{1},{9,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0},buffer[:COLLAB_NOTE_BYTES-1],long}
    for bytes,i in hostile {testing.expectf(t,!collab_note_read(bytes,team,from,&n),"bytes %d are no note",i)}
}

// One invitation per sender, the newest; past COLLAB_INVITES the oldest goes.
// The dot of the Session button follows the invitations waiting, and a
// decline marks only the offer it names.
@(test)
collab_invites_keep_one_offer_per_sender_and_mark_declines :: proc(t:^testing.T) {
    inv:=new(Collab_Invites);defer free(inv)
    testing.expect_value(t,collab_invites_pending(inv),0)
    collab_invites_receive(inv,{invite_note(.Offer,1,1),invite_note(.Offer,2,2),invite_note(.Offer,1,3)})
    testing.expect_value(t,collab_invites_pending(inv),2)
    a:=inv.incoming[collab_invite_find(inv,{0=1})]
    testing.expect(t,a.id==3 && collab_invite_find(inv,{0=1})==1,"the sender's newer offer replaces its older one, and goes last")
    for k in 0..<COLLAB_INVITES {collab_invites_receive(inv,{invite_note(.Offer,u8(10+k),u64(10+k))})}
    testing.expect_value(t,collab_invites_pending(inv),COLLAB_INVITES)
    testing.expect(t,collab_invite_find(inv,{0=1})<0 && collab_invite_find(inv,{0=2})<0 && collab_invite_find(inv,{0=10})==0,"the oldest went")
    bo:vcs.Key
    bo[0]=2
    inv.invited[0]={key=bo,id=5}
    inv.invited_count=1
    collab_invites_receive(inv,{invite_note(.Decline,2,4)})
    testing.expect(t,!collab_invited_of(inv,bo).declined,"a decline of another offer changes nothing")
    collab_invites_receive(inv,{invite_note(.Decline,2,5)})
    testing.expect(t,collab_invited_of(inv,bo).declined,"the decline marks the offer it names")
    testing.expect_value(t,collab_invites_pending(inv),COLLAB_INVITES)
}

// The members to invite are those the server lists, but this device, the
// online first and in its order within each, named as the team names them.
@(test)
collab_members_put_the_online_first_and_leave_this_device_out :: proc(t:^testing.T) {
    inv:=new(Collab_Invites);defer free(inv)
    self:=vcs.Key{0=9}
    presence:=[]remote.Presence{{key={0=1}},{key={0=2},connections=2},{key=self,connections=1},{key={0=3}},{key={0=4},connections=1}}
    members:=remote.Directory{members=make([dynamic]remote.Directory_Member,context.temp_allocator)}
    for name,i in ([2]string{"ana","bo"}) {
        m:=remote.Directory_Member{role=.Writer,user={name=name,devices=make([dynamic]authority.Device,context.temp_allocator)}}
        append(&m.user.devices,authority.Device{key={0=u8(i+1)},name=i==0?"desk":"laptop"})
        append(&members.members,m)
    }
    collab_members_set(inv,presence,&members,self)
    testing.expect_value(t,inv.member_count,4)
    order:=[4]u8{2,4,1,3}
    online:=[4]bool{true,true,false,false}
    for m,i in inv.members[:inv.member_count] {
        testing.expectf(t,m.key[0]==order[i] && m.online==online[i],"member %d is %d, online %v: %v",i,order[i],online[i],m)
    }
    testing.expect(t,string(inv.members[0].name[:inv.members[0].name_len])=="bo" && string(inv.members[0].device[:inv.members[0].device_len])=="laptop","a member is named as the team names it")
    testing.expect_value(t,inv.members[1].name_len,0)
    collab_members_set(inv,nil,&members,self)
    testing.expect_value(t,inv.member_count,0)
}

// An invitation is accepted only where the open project is of its team and repository.
@(test)
collab_invites_fit_only_the_project_of_their_team_and_repository :: proc(t:^testing.T) {
    n:=invite_note(.Offer,1,1)
    n.team,n.repo={0=1},{0=2}
    cases:=[]struct{link:remote.Link,linked:bool,fits:bool}{
        {{repo={0=2}},true,true},
        {{repo={0=3}},true,false},
        {{repo={}},true,false},
        {{repo={0=2}},false,false},
    }
    for c,i in cases {
        why:=collab_invite_fits(&n,c.link,c.linked)
        testing.expectf(t,(why=="")==c.fits,"case %d: %q",i,why)
    }
}

// Ignore and Decline drop the invitation, so the dot goes once none waits;
// Accept joins its sender's session and keeps it when the join refuses. With
// no Kai team no member is listed and no offer outlives the host's session.
@(test)
collab_invite_answers_move_the_invitation :: proc(t:^testing.T) {
    f:=prefab_open(t,"collab-invite-answers");if f==nil {return}
    s:=&f.s
    c:=collab_of(s)
    if !testing.expect(t,c!=nil) {return}
    inv:=&c.invites
    collab_invites_receive(inv,{invite_note(.Offer,1,1),invite_note(.Offer,2,2),invite_note(.Offer,3,3)})
    from:=[3]vcs.Key{{0=1},{0=2},{0=3}}
    testing.expect_value(t,collab_invite_answer(s,from[0],.Accept),"This invitation is to game: open that project, then accept")
    testing.expect(t,collab_invite_find(inv,from[0])==0 && collab_state(s)==nil,"a refused join keeps the invitation and opens no session")
    testing.expect_value(t,collab_invite_answer(s,from[1],.Ignore),"")
    testing.expect_value(t,collab_invite_answer(s,from[2],.Decline),"")
    testing.expect_value(t,collab_invite_answer(s,from[2],.Ignore),"No invitation from that member waits")
    testing.expect(t,collab_invites_pending(inv)==1 && collab_invite_find(inv,from[1])<0,"ignored and declined invitations went")
    testing.expect_value(t,collab_invite_answer(s,from[0],.Ignore),"")
    testing.expect_value(t,collab_invites_pending(inv),0)
    inv.members[0]={key=from[1]}
    inv.member_count=1
    inv.invited[0]={key=from[1],id=9}
    inv.invited_count=1
    collab_invites_poll(s)
    testing.expect(t,inv.member_count==0 && inv.invited_count==0,"no team lists nobody, and no session keeps no offer")
    testing.expect(t,collab_invite_send(s,from[1])!="","no host session sends nothing")
}

// The Share popup lists each invitation waiting with who sent it and Accept,
// Decline and Ignore; a click on Ignore drops it, and the next frame lists none.
@(test)
the_share_popup_lists_invitations_with_their_answers :: proc(t:^testing.T) {
    f:=prefab_open(t,"collab-invite-popup");if f==nil {return}
    s:=&f.s
    ctx:ui.Context
    if !testing.expect(t,test_ui_init(&ctx,{})) {return}
    defer ui.context_destroy(&ctx)
    f.gui.ctx,f.gui.begun=&ctx,true
    c:=collab_of(s)
    collab_invites_receive(&c.invites,{invite_note(.Offer,1,1)})
    run :: proc(ctx:^ui.Context,s:^Session,c:^Collab,input:ui.Input) -> ui.Frame {
        ui.frame_begin(ctx,input)
        if ui.box(ctx,{width=ui.fixed(SESSION_WIDTH),height=ui.fixed(400),direction=.Column,gap=6}) {share_invites_build(s,c)}
        return ui.frame_end(ctx)
    }
    run(&ctx,s,c,{size={800,600},pointer_absent=true})
    frame:=run(&ctx,s,c,{size={800,600},pointer_absent=true})
    testing.expect(t,!frame.overflow && ctx.stats.layout_errors==0,"the invitations lay out")
    for &paint in ctx.paints[:ctx.paint_count] {
        if paint.text=="INVITATIONS" {testing.expect(t,paint.style.letter_spacing>0)}
        if paint.text=="Accept" {testing.expect_value(t,paint.style.size,ui.metric(&ctx,"font_label"))}
    }
    offer:=&c.invites.incoming[0]
    ui.id_push(&ctx,ui.id(&ctx,"share_invite",int(base.hash64(offer.from[:],offer.id))))
    ids:=[3]ui.Id{ui.id(&ctx,"accept"),ui.id(&ctx,"decline"),ui.id(&ctx,"ignore")}
    ui.id_pop(&ctx)
    rects:[3]ui.Rect
    for id,i in ids {
        found:bool
        rects[i],found=ui.widget_rect(&ctx,id)
        testing.expectf(t,found && rects[i].w>0,"answer %d is drawn",i)
    }
    at:=[2]f32{rects[2].x+rects[2].w/2,rects[2].y+rects[2].h/2}
    // An offer replaced while the pointer is going down must not take the
    // click intended for the offer shown when the button was pressed.
    ui.focus_set(&ctx,ids[2])
    collab_invites_receive(&c.invites,{invite_note(.Offer,1,2)})
    run(&ctx,s,c,{size={800,600},pointer=at,pressed={.Left},down={.Left}})
    testing.expect(t,ctx.active==0 && ctx.focus==0,"the previous invitation released the pointer and focus")
    run(&ctx,s,c,{size={800,600},pointer=at,released={.Left}})
    testing.expect_value(t,collab_invites_pending(&c.invites),1)
    run(&ctx,s,c,{size={800,600},pointer=at,pressed={.Left},down={.Left}})
    run(&ctx,s,c,{size={800,600},pointer=at,released={.Left}})
    testing.expect_value(t,collab_invites_pending(&c.invites),0)
    run(&ctx,s,c,{size={800,600},pointer_absent=true})
    _,still:=ui.widget_rect(&ctx,ids[2])
    testing.expect(t,!still,"an answered invitation is no longer listed")
}

@(test)
a_connected_guest_remains_online_after_closing_the_personal_watch :: proc(t:^testing.T) {
    f:=prefab_open(t,"collab-connected-member");if f==nil {return}
    s:=&f.s
    c:=collab_of(s)
    key:=vcs.Key{0=77}
    c.invites.member_count=1
    c.invites.members[0].key=key
    c.state=new(Collab_State)
    defer {free(c.state);c.state=nil}
    c.state.role,c.state.phase=.Host,.Joined
    r:=new(Api_Collab_Status);defer free(r)
    for here in ([]bool{true,false}) {
        c.state.peers[1]={key=key,used=here,joined=here}
        api_collab_invites_result(s,r)
        testing.expect(t,r.members[0].online==here && r.members[0].joined==here)
    }
}
