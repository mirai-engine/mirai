package service

import "core:log"
import "core:sync"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/hub"
import "mirai:online"

@(private)
service_sweep :: proc(data:rawptr,server:^hub.Server,now:i64) {
    sv:=(^Service)(data)
    {
        sync.mutex_lock(&sv.release_lock)
        defer sync.mutex_unlock(&sv.release_lock)
        clear(&sv.staged)
        sv.release_used=-1
        staging_scan(sv,now-3600)
    }
    if e:=release_sweep(sv,now);e!=.None {
        log.warnf("sweep: the packages of releases were not reclaimed: %s",authority.error_text(e))
    }
    {
        a:=&sv.accounts
        sync.mutex_lock(&a.lock)
        defer sync.mutex_unlock(&a.lock)
        if a.db!=nil {sql_run(a.db,"DELETE FROM friend_invites WHERE expires_at<=?",now)}
    }
    match_expire(sv,now)
    b:=sv.backing
    names,e:=b.list(b.data,MATCH_PREFIX,context.temp_allocator)
    if e!=.None {return}
    for name in names {
        id:online.Match_Id
        if len(name)!=len(MATCH_PREFIX)+32 ||
           !kai.hex_parse(name[len(MATCH_PREFIX):],id[:]) {continue}
        m,v,err:=match_read(b,id)
        if err!=.None {continue}
        // One announced since now was read is no ended match.
        if ended:=match_active(&m,now);ended!=.Expired && ended!=.Gone {continue}
        match_end(sv,id) // the server may have been stopped as it ended
        if i64(m.expires_at)<=now-3600 {
            b.put(b.data,name,nil,v)
        }
    }
}
