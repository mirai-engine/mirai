package service

import "core:sync"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/hub"
import "mirai:third_party/sqlite"

@(private)
watch_begin :: proc(sv:^Service,se:^hub.Caller,id:u32) -> authority.Error {
    user,first:=watch_install(sv,se,id) or_return
    if first {friends_changed(sv,user,true)}
    return .None
}

// The user is read under the lock of the hub, which a revocation takes to end
// the connections of its device: one of them never begins to watch after it.
@(private)
watch_install :: proc(sv:^Service,se:^hub.Caller,id:u32) -> (user:kai.Principal_Id,first:bool,error:authority.Error) {
    sync.mutex_guard(&sv.lock)
    user=authority.user_of(sv.backing,se.key)
    if user=={} {return {},false,.Unauthorized}
    first=!watching_account(sv,user)
    hub.account_watch(se,id,user) or_return
    return
}

@(private)
watching_account :: proc(sv:^Service,user:kai.Principal_Id) -> bool {
    for &x in sv.slots {if x.watching && x.watch_user==user {return true}}
    return false
}

@(private)
watch_leave :: proc(sv:^Service,se:^hub.Caller) {
    if se.outbox==nil {return}
    user:kai.Principal_Id
    {
        sync.mutex_guard(&sv.lock)
        x:=&sv.slots[se.slot]
        user=x.watch_user
        if user=={} {return}
        x.watching,x.watch_user=false,{}
        if watching_account(sv,user) {return}
    }
    friends_changed(sv,user,true)
}

// Neither lock held: the hub does not wait for the database. Hidden presence never causes a
// friend to receive an event.
@(private)
friends_changed :: proc(sv:^Service,user:kai.Principal_Id,presence:bool) {
    friends:=make([dynamic]kai.Principal_Id,context.temp_allocator)
    {
        a:=&sv.accounts
        sync.mutex_guard(&a.lock)
        rows,e:=sql_prepare(a.db,`SELECT CASE WHEN user_low=?1 THEN user_high ELSE user_low END
            FROM friendships WHERE (user_low=?1 OR user_high=?1) AND status=1
            AND (?2=0 OR (SELECT presence_opt_in FROM social_settings WHERE user_id=?1)=1)`,user,i64(presence))
        if e!=.None {return}
        defer sqlite.finalize(rows)
        for {
            found,err:=sql_row(rows)
            if !found || err!=.None {break}
            // Out of memory, that friend misses only the event.
            if other,read:=sql_blob(rows,0,kai.Principal_Id);read==.None {append(&friends,other)}
        }
    }
    if len(friends)==0 {return}
    sync.mutex_guard(&sv.lock)
    for other in friends {hub.account_event(sv,other)}
}

@(private)
Account_Change :: struct {
    user,other:kai.Principal_Id,
    profile:bool, // the friends of user read it again
}

@(private)
account_changed :: proc(sv:^Service,change:Account_Change) {
    if change.user=={} {return}
    {
        sync.mutex_guard(&sv.lock)
        hub.account_event(sv,change.user)
        if change.other!={} {hub.account_event(sv,change.other)}
    }
    if change.profile {friends_changed(sv,change.user,false)}
}
