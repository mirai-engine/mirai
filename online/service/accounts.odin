package service

import "core:crypto"
import "core:crypto/hash"
import "core:mem"
import "core:sync"
import "core:strings"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/hub"
import "mirai:online"
import "mirai:third_party/sqlite"

@(private)
request_account :: proc(sv:^Service,se:^hub.Caller,kind:online.Msg,id:u32,r:^kai.Reader) -> bool {
    if kind==.Account_Watch || kind==.Account_Pair_Watch {
        if !hub.whole(r) {return hub.settle(se,id,.Invalid_Argument)}
        return hub.settle(se,id,watch_begin(sv,se,id,kind==.Account_Pair_Watch))
    }
    present:map[kai.Principal_Id]bool
    if kind==.Friend_List {
        present=make(map[kai.Principal_Id]bool,context.temp_allocator)
        sync.mutex_lock(&sv.lock)
        for &x in sv.slots {if x.watching && x.watch_user!={} {present[x.watch_user]=true}}
        sync.mutex_unlock(&sv.lock)
    }
    w:=kai.writer_make(context.temp_allocator)
    change:Account_Change
    e:=account_transaction(sv,se.key,hub.rate_ip(kai.ip_of(se.c.remote.address)),kind,r,&w,
                           present,&change)
    revoke:=change.revoke
    if e!=.None {
        if e==.Last_Admin {
            return hub.refuse(se,id,.Unauthorized,online.LAST_DEVICE_REFUSAL)
        }
        if e==.Exists {return hub.refuse(se,id,.Exists,"handle, device or relationship already taken")}
        return hub.refuse(se,id,hub.refusal_of(e),"account request refused")
    }
    if kind==.Account_Recover || kind==.Account_Register {se.standing={}}
    if revoke!={} {
        ended:[hub.CONNECTIONS_PER_KEY]struct {team:kai.Team_Id,repo:kai.Repo_Id}
        n:=0
        sync.mutex_lock(&sv.lock)
        for &x in sv.slots {
            if x.c==nil || x.c.peer!=revoke {continue}
            if host:=x.live.host;host!=nil && host.live.repo!={} {
                ended[n]={host.watch_team,host.live.repo}
                n+=1
                hub.live_forget(sv,host)
                host.live={}
            }
            hub.live_forget(sv,&x)
            // slot_end keeps the repo id for the session-ended notification.
            x.watching=false
            if x.c!=se.c {kai.conn_close(x.c)}
        }
        sync.mutex_unlock(&sv.lock)
        for event in ended[:n] {hub.live_ended(sv,event.team,event.repo)}
    }
    return hub.answer(se,id,w.data[:]) && revoke!=se.key
}

@(private)
account_transaction :: proc(sv:^Service,key:kai.Key,ip:kai.Ip,kind:online.Msg,r:^kai.Reader,w:^kai.Writer,
                            present:map[kai.Principal_Id]bool,change:^Account_Change) -> authority.Error {
    committed:=false
    defer {if committed {account_changed(sv,change^)}}
    // Match admission takes these locks in the same order.
    match:=kind==.Account_Me || kind==.Friend_Match_Invite
    if match {sync.mutex_lock(&sv.matches.lock)}
    defer {if match {sync.mutex_unlock(&sv.matches.lock)}}
    binding:=kind==.Account_Register || kind==.Account_Recover ||
             kind==.Account_Pair_Approve || kind==.Account_Device_Revoke
    if binding {sync.mutex_lock(&sv.membership_lock)}
    defer {if binding {sync.mutex_unlock(&sv.membership_lock)}}
    a:=&sv.accounts
    sync.mutex_lock(&a.lock)
    defer sync.mutex_unlock(&a.lock)
    now:=time.to_unix_seconds(time.now())
    if kind==.Account_Register && !hub.rate_take(&a.registrations,ip,now,3600,5) {return .Busy}
    if kind==.Account_Pair_Request && !hub.rate_take(&a.pair_ips,ip,now,60,8) {return .Busy}
    db:=a.db
    user,revoked:=device_binding(db,key) or_return
    unlinked:=kind==.Account_Register || kind==.Account_Pair_Request || kind==.Account_Recover
    if revoked || unlinked!=(user=={}) {return .Unauthorized}
    // membership_lock keeps device bindings and roles stable while other account
    // requests use SQLite. Pair requests and recovery codes are checked again on write.
    members:[][]authority.Member
    if binding && (account_needs_teams(db,key,user,kind,r^) or_return) {
        sync.mutex_unlock(&a.lock)
        snapshot,e:=account_team_members(sv.backing)
        sync.mutex_lock(&a.lock)
        if e!=.None {return e}
        members=snapshot
        now=time.to_unix_seconds(time.now())
    }
    sql_run(db,"BEGIN IMMEDIATE") or_return
    defer {if !committed {sql_run(db,"ROLLBACK")}}
    failed_attempt:=false
    if kind!=.Account_Me && kind!=.Friend_List && kind!=.Friend_Invites_Poll {
        change.user=user
    }
    e:=account_apply(sv,user,key,kind,r,w,now,present,change,&failed_attempt,members)
    if e!=.None {return e}
    if !hub.whole(r) {return .Invalid_Argument}
    if w.failed {return .Out_Of_Memory}
    if len(w.data)>=kai.FRAME_MAX-5 {return .Too_Large}
    sql_run(db,"COMMIT") or_return
    committed=true
    return failed_attempt?.Unauthorized:.None
}

// Only the public account handle belongs in release listings. Pilot keys have no account.
@(private)
publisher_handle :: proc(sv:^Service,user:kai.Principal_Id) -> string {
    a:=&sv.accounts
    sync.mutex_lock(&a.lock)
    defer sync.mutex_unlock(&a.lock)
    if a.db==nil {return ""}
    s,e:=sql_prepare(a.db,"SELECT handle FROM users WHERE id=?",user)
    if e!=.None {return ""}
    defer sqlite.finalize(s)
    found,err:=sql_row(s)
    if !found || err!=.None {return ""}
    return strings.clone(sql_text(s,0),context.temp_allocator)
}

@(private)
by_handle :: proc(db:^sqlite.Db,text:string) -> (user:kai.Principal_Id,e:authority.Error) {
    handle,valid:=online.account_handle(text,true)
    if !valid {return {},.Invalid_Argument}
    s:=sql_prepare(db,"SELECT id FROM users WHERE handle=?",handle) or_return
    defer sqlite.finalize(s)
    if !(sql_row(s) or_return) {return {},.Missing}
    return sql_blob(s,0,kai.Principal_Id)
}

@(private)
bind_device :: proc(db:^sqlite.Db,user:kai.Principal_Id,key:kai.Key,name:string,now:i64,
                    members:[][]authority.Member) -> authority.Error {
    if key=={} || !kai.name_valid(name) {return .Invalid_Argument}
    sql_run(db,"INSERT INTO devices(public_key,user_id,device_name,created_at) VALUES(?,?,?,?)",
            key,user,name,now) or_return
    account_team_check(db,members,user,key,false) or_return
    return sql_run(db,"DELETE FROM device_requests WHERE public_key=?",key)
}

@(private)
code_digest :: proc(code:string,id:=online.Pair_Request_Id{},key:=kai.Key{}) -> (sum:[32]u8) {
    input:[16+32+32]u8
    request,device:=id,key
    copy(input[:16],request[:])
    copy(input[16:48],device[:])
    n:=copy(input[48:],code)
    hash.hash_bytes_to_buffer(.SHA256,input[:48+n],sum[:])
    return
}

@(private)
account_apply :: proc(sv:^Service,user:kai.Principal_Id,key:kai.Key,kind:online.Msg,
                      r:^kai.Reader,w:^kai.Writer,now:i64,present:map[kai.Principal_Id]bool,
                      change:^Account_Change,
                      failed_attempt:^bool,members:[][]authority.Member) -> authority.Error {
    db:=sv.accounts.db
    #partial switch kind {
    case .Account_Register:
        handle,valid:=online.account_handle(kai.read_sized(r))
        display,device:=kai.read_sized(r),kai.read_sized(r)
        if !valid || !kai.name_valid(display) {return .Invalid_Argument}
        // The founding key already names this principal in signed pilot releases.
        uid:=online.release_principal(key)
        sql_run(db,"INSERT INTO users(id,handle,display_name,created_at) VALUES(?,?,?,?)",
                uid,handle,display,now) or_return
        bind_device(db,uid,key,device,now,members) or_return
        kai.write_value(w,uid)
        for _ in 0..<online.RECOVERY_COUNT {
            secret:[16]u8
            crypto.rand_bytes(secret[:])
            buf:[32]u8
            code:=kai.hex_text(secret[:],buf[:])
            sql_run(db,"INSERT INTO recovery_codes(code_hash,user_id) VALUES(?,?)",
                    code_digest(code),uid) or_return
            kai.write_sized(w,code)
        }
    case .Account_Recover:
        uid:=by_handle(db,kai.read_sized(r)) or_return
        change.user=uid
        code,device:=kai.read_sized(r),kai.read_sized(r)
        if len(code)!=32 {return .Invalid_Argument}
        sql_run(db,`UPDATE recovery_codes SET used_at=?
                    WHERE user_id=? AND code_hash=? AND used_at IS NULL`,
                now,uid,code_digest(code)) or_return
        if sqlite.changes(db)!=1 {return .Unauthorized}
        bind_device(db,uid,key,device,now,members) or_return
    case .Account_Pair_Request:
        uid:=by_handle(db,kai.read_sized(r)) or_return
        change.user=uid
        if !hub.rate_take(&sv.accounts.pair_users,([16]u8)(uid),now,60,12) {return .Busy}
        device:=kai.read_sized(r)
        if !kai.name_valid(device) {return .Invalid_Argument}
        id:online.Pair_Request_Id
        random:[4]u8
        crypto.rand_bytes(id[:])
        crypto.rand_bytes(random[:])
        buf:[8]u8
        code:=kai.hex_text(random[:],buf[:])
        expires:=now+online.PAIR_SECONDS
        sql_run(db,"DELETE FROM device_requests WHERE public_key=? OR expires_at<=?",key,now) or_return
        sql_run(db,`DELETE FROM device_requests WHERE rowid IN (
            SELECT rowid FROM device_requests WHERE user_id=?
            ORDER BY created_at DESC,rowid DESC LIMIT -1 OFFSET 63)`,uid) or_return
        sql_run(db,`INSERT INTO device_requests
            (request_id,user_id,public_key,device_name,code_hash,created_at,expires_at)
            VALUES(?,?,?,?,?,?,?)`,id,uid,key,device,code_digest(code,id,key),now,expires) or_return
        kai.write_value(w,id)
        kai.write_sized(w,code)
        kai.write_value(w,i64le(expires))
    case .Account_Pair_Approve:
        id:=kai.read_value(r,online.Pair_Request_Id)
        target:=kai.read_value(r,kai.Key)
        code:=kai.read_sized(r)
        approve:=kai.read_value(r,u8)
        if !hub.whole(r) || approve>1 {return .Invalid_Argument}
        s:=sql_prepare(db,`SELECT device_name,expires_at,code_hash,attempts+1=max_attempts
            FROM device_requests
            WHERE request_id=? AND public_key=? AND user_id=? AND status=0
            AND attempts<max_attempts`,id,target,user) or_return
        defer sqlite.finalize(s)
        if !(sql_row(s) or_return) {return .Unauthorized}
        if sqlite.column_int64(s,1)<=now {return .Expired}
        change.pair=target
        if approve==0 {return sql_run(db,"DELETE FROM device_requests WHERE request_id=?",id)}
        digest:=sql_blob(s,2,[32]u8) or_return
        if len(code)!=8 || digest!=code_digest(code,id,target) {
            if sqlite.column_int64(s,3)==0 {change.pair={}}
            failed_attempt^=true
            return sql_run(db,"UPDATE device_requests SET attempts=attempts+1 WHERE request_id=?",id)
        }
        return bind_device(db,user,target,sql_text(s,0),now,members)
    case .Account_Device_Revoke:
        target:=kai.read_value(r,kai.Key)
        force:=kai.read_value(r,u8)
        if force>1 {return .Invalid_Argument}
        sql_run(db,`UPDATE devices SET revoked_at=? WHERE public_key=? AND user_id=?
                    AND revoked_at IS NULL`,now,target,user) or_return
        if sqlite.changes(db)!=1 {return .Unauthorized}
        n:=sql_scalar(db,"SELECT count(*) FROM devices WHERE user_id=? AND revoked_at IS NULL",
                      user) or_return
        if n==0 {
            if force==0 {return .Last_Admin}
            account_team_check(db,members,user,target,true) or_return
        }
        change.revoke=target
        return sql_run(db,"DELETE FROM device_requests WHERE public_key=?",target)
    case .Account_Profile_Set:
        name:=kai.read_sized(r)
        change.profile=true
        presence:=kai.read_value(r,u8)
        if !kai.name_valid(name) || presence>1 {return .Invalid_Argument}
        return sql_run(db,"UPDATE users SET display_name=?,presence_opt_in=? WHERE id=?",
                       name,i64(presence),user)
    case .Account_Me:
        s:=sql_prepare(db,"SELECT handle,display_name,presence_opt_in FROM users WHERE id=?",user) or_return
        defer sqlite.finalize(s)
        if !(sql_row(s) or_return) {return .Corrupt}
        kai.write_value(w,user)
        kai.write_sized(w,sql_text(s,0))
        kai.write_sized(w,sql_text(s,1))
        kai.write_value(w,u8(sqlite.column_int64(s,2)))
        for pending in 0..<2 {
            sql:=`SELECT public_key,device_name,created_at,revoked_at FROM devices
                  WHERE user_id=? ORDER BY created_at,public_key`
            if pending!=0 {
                sql=`SELECT public_key,device_name,expires_at,request_id FROM device_requests
                     WHERE user_id=? AND status=0 AND expires_at>unixepoch()
                     AND attempts<max_attempts ORDER BY created_at`
            }
            rows:=sql_prepare(db,sql,user) or_return
            defer sqlite.finalize(rows)
            start:=len(w.data)
            kai.write_value(w,u16le(0))
            count:=0
            for sql_row(rows) or_return {
                if count>=65535 || len(w.data)>kai.FRAME_MAX {return .Too_Large}
                kai.write_value(w,sql_blob(rows,0,kai.Key) or_return)
                kai.write_sized(w,sql_text(rows,1))
                kai.write_value(w,i64le(sqlite.column_int64(rows,2)))
                if pending!=0 {kai.write_value(w,sql_blob(rows,3,online.Pair_Request_Id) or_return)}
                else {kai.write_value(w,i64le(sqlite.column_int64(rows,3)))}
                count+=1
            }
            if w.failed {return .Out_Of_Memory}
            w.data[start],w.data[start+1]=u8(count),u8(count>>8)
        }
        m:=account_match(sv,user,now)
        kai.write_value(w,m.match_id)
        if m.match_id!={} {
            kai.write_value(w,m.game_id)
            kai.write_value(w,m.release_id)
            kai.write_value(w,u8(m.joinable))
        }
    case: return social_apply(sv,user,kind,r,w,now,present,change)
    }
    return .None
}

@(private)
blocked :: proc(db:^sqlite.Db,a,b:kai.Principal_Id) -> (yes:bool,e:authority.Error) {
    n:=sql_scalar(db,`SELECT EXISTS(SELECT 1 FROM blocks
        WHERE (blocker=?1 AND blocked=?2) OR (blocker=?2 AND blocked=?1))`,a,b) or_return
    return n!=0,.None
}

@(private)
social_apply :: proc(sv:^Service,user:kai.Principal_Id,kind:online.Msg,r:^kai.Reader,
                     w:^kai.Writer,now:i64,present:map[kai.Principal_Id]bool,
                     change:^Account_Change) -> authority.Error {
    db:=sv.accounts.db
    if kind==.Friend_List {
        rows:=sql_prepare(db,`SELECT u.id,u.handle,u.display_name,f.state,u.presence_opt_in
          FROM users u JOIN (
            SELECT CASE WHEN user_low=?1 THEN user_high ELSE user_low END AS other,
                   CASE WHEN status=1 THEN 2 WHEN requester=?1 THEN 1 ELSE 0 END AS state
            FROM friendships WHERE user_low=?1 OR user_high=?1
            UNION ALL SELECT blocked,3 FROM blocks WHERE blocker=?1
          ) f ON u.id=f.other ORDER BY u.handle`,user) or_return
        defer sqlite.finalize(rows)
        for sql_row(rows) or_return {
            if len(w.data)>kai.FRAME_MAX {return .Too_Large}
            uid:=sql_blob(rows,0,kai.Principal_Id) or_return
            status:=online.Friend_Status(sqlite.column_int64(rows,3))
            kai.write_value(w,uid)
            kai.write_sized(w,sql_text(rows,1))
            kai.write_sized(w,sql_text(rows,2))
            kai.write_value(w,status)
            kai.write_value(w,u8(status==.Accepted && sqlite.column_int64(rows,4)==1 && present[uid]))
        }
        return .None
    }
    if kind==.Friend_Invites_Poll {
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
    other:kai.Principal_Id
    if kind==.Friend_Request {other=by_handle(db,kai.read_sized(r)) or_return}
    else {
        other=kai.read_value(r,kai.Principal_Id)
        if kind==.Friend_Block && other=={} {other=by_handle(db,kai.read_sized(r)) or_return}
    }
    if r.short || user==other || other=={} {return .Invalid_Argument}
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

// Avoid scanning every team for an unknown request, invalid code or ordinary revocation.
@(private)
account_needs_teams :: proc(db:^sqlite.Db,key:kai.Key,user:kai.Principal_Id,kind:online.Msg,
                          request:kai.Reader) -> (needed:bool,error:authority.Error) {
    r:=request
    #partial switch kind {
    case .Account_Recover:
        uid:=by_handle(db,kai.read_sized(&r)) or_return
        code:=kai.read_sized(&r)
        if len(code)!=32 {return false,.Invalid_Argument}
        n:=sql_scalar(db,`SELECT count(*) FROM recovery_codes
            WHERE user_id=? AND code_hash=? AND used_at IS NULL`,uid,code_digest(code)) or_return
        if n!=1 {return false,.Unauthorized}
    case .Account_Pair_Approve:
        id:=kai.read_value(&r,online.Pair_Request_Id)
        target:=kai.read_value(&r,kai.Key)
        n:=sql_scalar(db,`SELECT count(*) FROM device_requests WHERE request_id=?
            AND public_key=? AND user_id=? AND attempts<max_attempts`,id,target,user) or_return
        if n!=1 {return false,.Unauthorized}
    case .Account_Device_Revoke:
        // Only the caller's own device can be the last active one.
        target:=kai.read_value(&r,kai.Key)
        force:=kai.read_value(&r,u8)
        return target==key && force==1,.None
    }
    return true,.None
}

@(private)
account_team_members :: proc(b:authority.Backing) -> (out:[][]authority.Member,e:authority.Error) {
    raw:=b
    raw.accounts={}
    teams:=authority.teams_list(raw) or_return
    members,me:=make([][]authority.Member,len(teams),context.temp_allocator)
    if me!=nil {return nil,.Out_Of_Memory}
    for id,i in teams {
        o:=authority.team_read(raw,id) or_return
        members[i]=o.members[:]
    }
    return members,.None
}

// Resolve the snapshot against the proposed binding inside the transaction.
@(private)
account_team_check :: proc(db:^sqlite.Db,members:[][]authority.Member,user:kai.Principal_Id,
                          key:kai.Key,revoke:bool) -> authority.Error {
    for team in members {
        if !revoke {
            found:=false
            for m in team {if m.key==key {found=true;break}}
            if !found {continue}
        }
        affected,other:=false,false
        for m in team {
            if revoke && m.role!=.Admin || !revoke && m.key==key {continue}
            uid:=m.user
            if uid=={} {
                owner,inactive:=device_binding(db,m.key) or_return
                if owner=={} {other||=!inactive;continue}
                uid=owner
            }
            if uid==user {
                if !revoke {return .Exists}
                affected=true
            } else if revoke && !other {
                n:=sql_scalar(db,`SELECT EXISTS(SELECT 1 FROM devices
                    WHERE user_id=? AND revoked_at IS NULL)`,uid) or_return
                other=n!=0
            }
        }
        if affected && !other {return .Last_Admin}
    }
    return .None
}
