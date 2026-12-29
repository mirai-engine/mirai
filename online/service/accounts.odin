package service

import "core:crypto"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/hub"
import "mirai:online"
import "mirai:third_party/sqlite"

@(private)
request_account :: proc(sv:^Service,se:^hub.Caller,kind:online.Msg,id:u32,r:^kai.Reader) -> bool {
    if kind==.Account_Watch {
        if !hub.whole(r) {return hub.settle(se,id,.Invalid_Argument)}
        return hub.settle(se,id,watch_begin(sv,se,id))
    }
    w:=kai.writer_make(context.temp_allocator)
    e:=account_request(sv,se.key,kind,r,&w)
    if e==.Exists {return hub.refuse(se,id,.Exists,"you are friends already, or one of you asked")}
    if e!=.None {return hub.refuse(se,id,hub.refusal_of(e),"account request refused")}
    return hub.answer(se,id,w.data[:])
}

// Answers the user of a device. The documents of the server say who anyone is
// and are read before the database is locked.
@(private)
account_request :: proc(sv:^Service,key:kai.Key,kind:online.Msg,r:^kai.Reader,w:^kai.Writer) -> authority.Error {
    user:=authority.user_of(sv.backing,key)
    if user=={} {return .Unauthorized}
    if kind==.Friend_List {
        if !hub.whole(r) {return .Invalid_Argument}
        for &x in friend_list(sv,user) or_return {
            kai.write_value(w,x.user)
            kai.write_sized(w,x.handle)
            kai.write_sized(w,x.display_name)
            kai.write_value(w,x.status)
            kai.write_value(w,u8(x.online))
            if len(w.data)>=kai.FRAME_MAX-5 {return .Too_Large}
        }
        return w.failed?.Out_Of_Memory:.None
    }
    other:kai.Principal_Id
    #partial switch kind {
    case .Friend_Request,.Friend_Respond,.Friend_Remove,.Friend_Block,.Friend_Match_Invite:
        other=friend_named(sv,kind,r) or_return
        if user==other {return .Invalid_Argument}
    }
    change:=Account_Change{user=user}
    account_transaction(sv,kind,r,w,other,&change) or_return
    #partial switch kind {
    case .Account_Me,.Friend_Invites_Poll:
    case: account_changed(sv,change)
    }
    return .None
}

// Whom a request names: by id or, where that is zero, by handle.
@(private)
friend_named :: proc(sv:^Service,kind:online.Msg,r:^kai.Reader) -> (user:kai.Principal_Id,e:authority.Error) {
    if kind!=.Friend_Request {
        user=kai.read_value(r,kai.Principal_Id)
        if user!={} {
            // The rest take a friendship, which only users have.
            if kind==.Friend_Block {_=authority.user_read(sv.backing,user) or_return}
            return
        }
        if kind!=.Friend_Block {return {},.Invalid_Argument}
    }
    handle:=strings.trim_prefix(kai.read_sized(r),"@")
    if r.short || !authority.handle_formed(handle) {return {},.Invalid_Argument}
    c:=authority.catalog_read(sv.backing) or_return
    owner,found:=authority.catalog_owner(&c,handle)
    if !found || owner.kind!=.User {return {},.Missing}
    return kai.Principal_Id(owner.id),.None
}

@(private)
account_transaction :: proc(sv:^Service,kind:online.Msg,r:^kai.Reader,w:^kai.Writer,
                            other:kai.Principal_Id,change:^Account_Change) -> authority.Error {
    // Match admission takes these locks in the same order.
    match:=kind==.Account_Me || kind==.Friend_Match_Invite
    if match {sync.mutex_lock(&sv.matches.lock)}
    defer {if match {sync.mutex_unlock(&sv.matches.lock)}}
    a:=&sv.accounts
    sync.mutex_guard(&a.lock)
    now:=time.to_unix_seconds(time.now())
    committed:=false
    sql_run(a.db,"BEGIN IMMEDIATE") or_return
    defer {if !committed {sql_run(a.db,"ROLLBACK")}}
    account_apply(sv,kind,r,w,now,other,change) or_return
    if !hub.whole(r) {return .Invalid_Argument}
    if w.failed {return .Out_Of_Memory}
    if len(w.data)>=kai.FRAME_MAX-5 {return .Too_Large}
    sql_run(a.db,"COMMIT") or_return
    committed=true
    return .None
}

// The handles of publishers, in their order, as release listings show them:
// "" for one that does not read.
@(private)
publisher_handles :: proc(sv:^Service,users:[]kai.Principal_Id) -> []string {
    handles,me:=make([]string,len(users),context.temp_allocator)
    if me!=nil {return nil}
    if found,e:=authority.users_read(sv.backing,users);e==.None {
        for &u,i in found {handles[i]=u.handle}
    }
    return handles
}

@(private)
publisher_handle :: proc(sv:^Service,user:kai.Principal_Id) -> string {
    handles:=publisher_handles(sv,{user})
    return len(handles)==1?handles[0]:""
}

@(private)
blocked :: proc(db:^sqlite.Db,a,b:kai.Principal_Id) -> (yes:bool,e:authority.Error) {
    n:=sql_scalar(db,`SELECT EXISTS(SELECT 1 FROM blocks
        WHERE (blocker=?1 AND blocked=?2) OR (blocker=?2 AND blocked=?1))`,a,b) or_return
    return n!=0,.None
}

// The friends of user, by handle, in the temp allocator. One whose user is gone is left out.
@(private)
friend_list :: proc(sv:^Service,user:kai.Principal_Id) -> (friends:[]online.Friend,e:authority.Error) {
    Row :: struct {using friend:online.Friend,sort:string}
    list:=make([dynamic]Row,context.temp_allocator)
    ids:=make([dynamic]kai.Principal_Id,context.temp_allocator)
    {
        a:=&sv.accounts
        sync.mutex_guard(&a.lock)
        rows:=sql_prepare(a.db,`SELECT f.other,f.state,coalesce(s.presence_opt_in,0) FROM (
            SELECT CASE WHEN user_low=?1 THEN user_high ELSE user_low END AS other,
                   CASE WHEN status=1 THEN 2 WHEN requester=?1 THEN 1 ELSE 0 END AS state
            FROM friendships WHERE user_low=?1 OR user_high=?1
            UNION ALL SELECT blocked,3 FROM blocks WHERE blocker=?1
          ) f LEFT JOIN social_settings s ON s.user_id=f.other`,user) or_return
        defer sqlite.finalize(rows)
        for sql_row(rows) or_return {
            id:=sql_blob(rows,0,kai.Principal_Id) or_return
            row:=Row{friend={user=id,status=online.Friend_Status(sqlite.column_int64(rows,1)),
                             online=sqlite.column_int64(rows,2)==1}}
            _,ie:=append(&ids,id)
            _,le:=append(&list,row)
            if ie!=nil || le!=nil {return nil,.Out_Of_Memory}
        }
    }
    users:=authority.users_read(sv.backing,ids[:]) or_return
    present:=make(map[kai.Principal_Id]bool,context.temp_allocator)
    {
        sync.mutex_guard(&sv.lock)
        for &x in sv.slots {if x.watching && x.watch_user!={} {present[x.watch_user]=true}}
    }
    for &x,i in list {
        x.online&&=x.status==.Accepted && present[x.user]
        x.user,x.handle,x.display_name=users[i].id,users[i].handle,users[i].name
        x.sort=strings.to_lower(x.handle,context.temp_allocator)
    }
    slice.sort_by(list[:],proc(a,b:Row) -> bool {return a.sort<b.sort})
    named,me:=make([dynamic]online.Friend,0,len(list),context.temp_allocator)
    if me!=nil {return nil,.Out_Of_Memory}
    for x in list {if x.user!={} {append(&named,x.friend)}}
    return named[:],.None
}

// In a transaction, with both locks it needs held. other: whom it names, in
// what names a user.
@(private)
account_apply :: proc(sv:^Service,kind:online.Msg,r:^kai.Reader,w:^kai.Writer,now:i64,
                      other:kai.Principal_Id,change:^Account_Change) -> authority.Error {
    db,user:=sv.accounts.db,change.user
    #partial switch kind {
    case .Account_Me:
        presence:=sql_scalar(db,`SELECT coalesce(
            (SELECT presence_opt_in FROM social_settings WHERE user_id=?),0)`,user) or_return
        kai.write_value(w,u8(presence))
        m:=account_match(sv,user,now)
        kai.write_value(w,m.match_id)
        if m.match_id!={} {
            kai.write_value(w,m.game_id)
            kai.write_value(w,m.release_id)
            kai.write_value(w,u8(m.joinable))
        }
        return .None
    case .Account_Presence_Set:
        presence:=kai.read_value(r,u8)
        if presence>1 {return .Invalid_Argument}
        change.profile=true
        return sql_run(db,"INSERT OR REPLACE INTO social_settings VALUES(?,?)",user,i64(presence))
    case .Friend_Invites_Poll:
        rows:=sql_prepare(db,`SELECT invite_id,from_user,game_id,release_id,match_id,
            invite_token,expires_at FROM friend_invites WHERE to_user=? AND expires_at>?
            ORDER BY created_at`,user,now) or_return
        defer sqlite.finalize(rows)
        for sql_row(rows) or_return {
            if len(w.data)>kai.FRAME_MAX {return .Too_Large}
            for col in 0..<5 {kai.write_value(w,sql_blob(rows,i32(col),[16]u8) or_return)}
            kai.write_sized(w,sql_text(rows,5))
            kai.write_value(w,i64le(sqlite.column_int64(rows,6)))
        }
        return .None
    }
    if other=={} {return .Invalid_Argument}
    change.other=other
    low,high:=user,other
    if mem.compare(low[:],high[:])>0 {low,high=high,low}
    #partial switch kind {
    case .Friend_Request:
        if blocked(db,user,other) or_return {return .Unauthorized}
        return sql_run(db,"INSERT INTO friendships VALUES(?,?,?,0,?,?)",low,high,user,now,now)
    case .Friend_Respond:
        accept:=kai.read_value(r,u8)
        if accept>1 {return .Invalid_Argument}
        if accept!=0 {
            sql_run(db,`UPDATE friendships SET status=1,updated_at=?
                WHERE user_low=? AND user_high=? AND requester=? AND status=0`,
                now,low,high,other) or_return
        } else {
            sql_run(db,`DELETE FROM friendships WHERE user_low=? AND user_high=?
                AND requester=? AND status=0`,low,high,other) or_return
        }
        if sqlite.changes(db)!=1 {return .Unauthorized}
    case .Friend_Remove,.Friend_Block:
        if kind==.Friend_Block {
            block:=kai.read_value(r,u8)
            if block>1 {return .Invalid_Argument}
            if block==0 {
                change.other={}
                return sql_run(db,"DELETE FROM blocks WHERE blocker=? AND blocked=?",user,other)
            }
            sql_run(db,"INSERT OR IGNORE INTO blocks VALUES(?,?,?)",user,other,now) or_return
        }
        sql_run(db,"DELETE FROM friendships WHERE user_low=? AND user_high=?",low,high) or_return
        if sqlite.changes(db)==0 {change.other={}}
        return sql_run(db,`DELETE FROM friend_invites WHERE (from_user=?1 AND to_user=?2)
                          OR (from_user=?2 AND to_user=?1)`,low,high)
    case .Friend_Match_Invite:
        match:=kai.read_value(r,online.Match_Id)
        seconds:=i64(kai.read_value(r,u32le))
        if !hub.whole(r) || match=={} || seconds<1 || seconds>86400 {return .Invalid_Argument}
        m,token:=match_invitation(sv,user,match,now) or_return
        ok:=sql_scalar(db,`SELECT count(*) FROM friendships
            WHERE user_low=? AND user_high=? AND status=1`,low,high) or_return
        if ok==0 || (blocked(db,user,other) or_return) {return .Unauthorized}
        id:[16]u8
        crypto.rand_bytes(id[:])
        sql_run(db,`DELETE FROM friend_invites WHERE expires_at<=?
            OR (from_user=? AND to_user=? AND match_id=?)`,now,user,other,match) or_return
        return sql_run(db,"INSERT INTO friend_invites VALUES(?,?,?,?,?,?,?,?,?)",
                       id,user,other,m.game,m.release,match,token,now,now+seconds)
    case: return .Invalid_Argument
    }
    return .None
}
