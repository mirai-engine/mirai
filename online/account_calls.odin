package online

import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"

// Account replies, including their strings, live in the caller's temp allocator.
@(private)
account_read :: proc(l:^remote.Session,kind:Msg,w:=kai.Writer{}) -> (r:kai.Reader,e:kai.Error) {
    request:=w
    body:=send(l,kind,&request) or_return
    data,me:=make([]u8,len(body),context.temp_allocator)
    if me!=nil {return {},.Out_Of_Memory}
    copy(data,body)
    return {data=data},.None
}

@(private)
account_write :: proc(l:^remote.Session,kind:Msg,w:^kai.Writer) -> kai.Error {
    body:=send(l,kind,w) or_return
    if len(body)!=0 {return remote.session_fail(l,.Corrupt)}
    return .None
}

@(private)
account_text :: proc(texts:..string) -> kai.Writer {
    w:=kai.writer_make(context.temp_allocator)
    for text in texts {kai.write_sized(&w,text)}
    return w
}

@(private)
account_done :: proc(r:^kai.Reader) -> bool {return !r.short && r.at==len(r.data)}

// Subscribe before taking the snapshot. Account events and lost both invalidate it.
account_watch :: proc(l:^remote.Session) -> kai.Error {
    return remote.watch_extension(l,kai.Msg(Msg.Account_Watch))
}

// Friends read the user again after it, also when the choice is the one it was.
account_presence_set :: proc(l:^remote.Session,opt_in:bool) -> kai.Error {
    w:=kai.writer_make(context.temp_allocator)
    kai.write_value(&w,u8(opt_in))
    return account_write(l,.Account_Presence_Set,&w)
}

@(private)
read_account :: proc(r:^kai.Reader) -> (a:Account,e:kai.Error) {
    flag:=kai.read_value(r,u8)
    if flag>1 {return {},.Corrupt}
    a.presence_opt_in=flag!=0
    m:=&a.active_match
    m.match_id=kai.read_value(r,Match_Id)
    if m.match_id!={} {
        m.game_id=kai.read_value(r,Game_Id)
        m.release_id=kai.read_value(r,Release_Id)
        joinable:=kai.read_value(r,u8)
        if m.game_id=={} || m.release_id=={} || joinable>1 {return {},.Corrupt}
        m.joinable=joinable!=0
    }
    if !account_done(r) {return {},.Corrupt}
    return
}

account_me :: proc(l:^remote.Session) -> (a:Account,e:kai.Error) {
    r:=account_read(l,.Account_Me) or_return
    a,e=read_account(&r)
    if e==.Corrupt {return {},remote.session_fail(l,e)}
    return
}

friend_request :: proc(l:^remote.Session,target_handle:string) -> kai.Error {
    w:=account_text(target_handle)
    return account_write(l,.Friend_Request,&w)
}

friend_respond :: proc(l:^remote.Session,user:kai.Principal_Id,accept:bool) -> kai.Error {
    w:=kai.writer_make(context.temp_allocator)
    kai.write_value(&w,user)
    kai.write_value(&w,u8(accept))
    return account_write(l,.Friend_Respond,&w)
}

friend_remove :: proc(l:^remote.Session,user:kai.Principal_Id) -> kai.Error {
    w:=kai.writer_make(context.temp_allocator)
    kai.write_value(&w,user)
    return account_write(l,.Friend_Remove,&w)
}

friend_block :: proc(l:^remote.Session,target:union{string,kai.Principal_Id},block:bool) -> kai.Error {
    w:=kai.writer_make(context.temp_allocator)
    switch v in target {
    case string:
        kai.write_value(&w,kai.Principal_Id{})
        kai.write_sized(&w,v)
    case kai.Principal_Id: kai.write_value(&w,v)
    }
    kai.write_value(&w,u8(block))
    return account_write(l,.Friend_Block,&w)
}

friend_list :: proc(l:^remote.Session) -> (friends:[]Friend,e:kai.Error) {
    r:=account_read(l,.Friend_List) or_return
    rows:=make([dynamic]Friend,context.temp_allocator)
    for r.at<len(r.data) {
        f:Friend
        f.user=kai.read_value(&r,kai.Principal_Id)
        f.handle=kai.read_sized(&r)
        f.display_name=kai.read_sized(&r)
        f.status=kai.read_value(&r,Friend_Status)
        online:=kai.read_value(&r,u8)
        if r.short || f.user=={} || !authority.handle_formed(f.handle) ||
           !kai.name_valid(f.display_name) || f.status>max(Friend_Status) ||
           online>1 || online!=0 && f.status!=.Accepted {return nil,remote.session_fail(l,.Corrupt)}
        f.online=online!=0
        if _,me:=append(&rows,f);me!=nil {return nil,.Out_Of_Memory}
    }
    return rows[:],.None
}

friend_match_invite :: proc(l:^remote.Session,to_user:kai.Principal_Id,match:Match_Id,
                            seconds:int=FRIEND_INVITE_SECONDS) -> kai.Error {
    if to_user=={} || match=={} || seconds<1 || seconds>86400 {return .Invalid_Argument}
    w:=kai.writer_make(context.temp_allocator)
    kai.write_value(&w,to_user)
    kai.write_value(&w,match)
    kai.write_value(&w,u32le(seconds))
    return account_write(l,.Friend_Match_Invite,&w)
}

friend_invites_poll :: proc(l:^remote.Session) -> (invites:[]Friend_Invite,e:kai.Error) {
    r:=account_read(l,.Friend_Invites_Poll) or_return
    rows:=make([dynamic]Friend_Invite,context.temp_allocator)
    for r.at<len(r.data) {
        x:Friend_Invite
        x.invite_id=kai.read_value(&r,[16]u8)
        x.from_user=kai.read_value(&r,kai.Principal_Id)
        x.game_id=kai.read_value(&r,Game_Id)
        x.release_id=kai.read_value(&r,Release_Id)
        x.match_id=kai.read_value(&r,Match_Id)
        x.invite_token=kai.read_sized(&r)
        x.expires_at=i64(kai.read_value(&r,i64le))
        token:[32]u8
        if r.short || x.invite_id=={} || x.from_user=={} || x.game_id=={} || x.release_id=={} ||
           x.match_id=={} || !kai.hex_parse(x.invite_token,token[:]) || token=={} || x.expires_at<=0 {
            return nil,remote.session_fail(l,.Corrupt)
        }
        if _,me:=append(&rows,x);me!=nil {return nil,.Out_Of_Memory}
    }
    return rows[:],.None
}
