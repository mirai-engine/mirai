package editor

import "core:testing"
import vcs "mirai:kai"
import "mirai:ui"

@(private="file")
invite_note :: proc(kind:Collab_Kind,from:u8,id:u64,code:string="CODE",name:string="Ana") -> (n:Collab_Note) {
    n.kind,n.id=kind,id
    n.from[0]=from
    n.code_len=copy(n.code[:],code)
    n.name_len=copy(n.name[:],name)
    n.repo_name_len=copy(n.repo_name[:],"game")
    return
}

// A note's bytes read back as they were written; bytes that are no note are
// refused.
@(test)
collab_notes_read_back_and_refuse_what_is_none :: proc(t:^testing.T) {
    buffer:[COLLAB_NOTE_HEAD+COLLAB_CODE_MAX]u8
    repo:=vcs.Repo_Id{0=7,15=9}
    org:=vcs.Org_Id{0=3}
    from:=vcs.Key{0=5}
    n:Collab_Note
    testing.expect(t,collab_note_read(collab_note_bytes(buffer[:],.Offer,repo,0x0102030405060708,"CODE"),org,from,&n),"an offer reads")
    testing.expect(t,n.kind==.Offer && n.repo==repo && n.org==org && n.from==from && n.id==0x0102030405060708 && string(n.code[:n.code_len])=="CODE","it is what was written")
    testing.expect(t,collab_note_read(collab_note_bytes(buffer[:],.Decline,repo,9,""),org,from,&n) && n.kind==.Decline && n.id==9,"a decline carries no code")
    hostile:=[][]u8{{},{1},{9,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0},collab_note_bytes(buffer[:],.Offer,repo,1,"")}
    for bytes,i in hostile {testing.expectf(t,!collab_note_read(bytes,org,from,&n),"bytes %d are no note",i)}
    long:=make([]u8,COLLAB_NOTE_HEAD+COLLAB_CODE_MAX+1,context.temp_allocator)
    long[0]=u8(Collab_Kind.Offer)
    testing.expect(t,!collab_note_read(long,org,from,&n),"a code longer than an invitation carries is refused")
}

// One invitation per sender, the newest; past COLLAB_INVITES the oldest goes.
// The dot of the Session button follows the invitations waiting, and a
// decline marks only the offer it names.
@(test)
collab_invites_keep_one_offer_per_sender_and_mark_declines :: proc(t:^testing.T) {
    inv:=new(Collab_Invites);defer free(inv)
    testing.expect_value(t,collab_invites_pending(inv),0)
    collab_invites_receive(inv,{invite_note(.Offer,1,1,"OLD"),invite_note(.Offer,2,2),invite_note(.Offer,1,3,"NEW")})
    testing.expect_value(t,collab_invites_pending(inv),2)
    a:=inv.incoming[collab_invite_find(inv,{0=1})]
    testing.expect(t,a.id==3 && string(a.code[:a.code_len])=="NEW" && collab_invite_find(inv,{0=1})==1,"the sender's newer offer replaces its older one, and goes last")
    for k in 0..<COLLAB_INVITES {collab_invites_receive(inv,{invite_note(.Offer,u8(10+k),u64(10+k))})}
    testing.expect_value(t,collab_invites_pending(inv),COLLAB_INVITES)
    testing.expect(t,collab_invite_find(inv,{0=1})<0 && collab_invite_find(inv,{0=2})<0 && collab_invite_find(inv,{0=10})==0,"the oldest went")
    bo:vcs.Key
    bo[0]=2
    inv.invited[0]={key=bo,id=5}
    inv.invited_count=1
    collab_invites_receive(inv,{invite_note(.Decline,2,4,"")})
    testing.expect(t,!collab_invited_of(inv,bo).declined,"a decline of another offer changes nothing")
    collab_invites_receive(inv,{invite_note(.Decline,2,5,"")})
    testing.expect(t,collab_invited_of(inv,bo).declined,"the decline marks the offer it names")
    testing.expect_value(t,collab_invites_pending(inv),COLLAB_INVITES)
}

// Ignore and Decline drop the invitation, so the dot goes once none waits;
// Accept hands its code to the join and keeps it when the join refuses. With
// no Kai team no member is listed and no offer outlives the host's session.
@(test)
collab_invite_answers_move_the_invitation :: proc(t:^testing.T) {
    f:=new(Prefab_Fixture);defer free(f)
    if !prefab_fixture_init(t,f,"collab-invite-answers") {return}
    defer prefab_fixture_destroy(f)
    s:=&f.s
    c:=collab_of(s)
    if !testing.expect(t,c!=nil) {return}
    inv:=&c.invites
    collab_invites_receive(inv,{invite_note(.Offer,1,1,"not a code"),invite_note(.Offer,2,2),invite_note(.Offer,3,3)})
    from:=[3]vcs.Key{{0=1},{0=2},{0=3}}
    testing.expect_value(t,collab_invite_answer(s,from[0],.Accept),collab_error_text(.Invite))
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
    f:=new(Prefab_Fixture);defer free(f)
    if !prefab_fixture_init(t,f,"collab-invite-popup") {return}
    defer prefab_fixture_destroy(f)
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
    ui.id_push(&ctx,ui.id(&ctx,"share_invite",0))
    ids:=[3]ui.Id{ui.id(&ctx,"accept"),ui.id(&ctx,"decline"),ui.id(&ctx,"ignore")}
    ui.id_pop(&ctx)
    rects:[3]ui.Rect
    for id,i in ids {
        found:bool
        rects[i],found=ui.widget_rect(&ctx,id)
        testing.expectf(t,found && rects[i].w>0,"answer %d is drawn",i)
    }
    at:=[2]f32{rects[2].x+rects[2].w/2,rects[2].y+rects[2].h/2}
    run(&ctx,s,c,{size={800,600},pointer=at,pressed={.Left},down={.Left}})
    run(&ctx,s,c,{size={800,600},pointer=at,released={.Left}})
    testing.expect_value(t,collab_invites_pending(&c.invites),0)
    run(&ctx,s,c,{size={800,600},pointer_absent=true})
    _,still:=ui.widget_rect(&ctx,ids[2])
    testing.expect(t,!still,"an answered invitation is no longer listed")
}
