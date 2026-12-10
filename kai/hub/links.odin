package hub

import "core:crypto"
import "core:strings"
import "core:sync"
import "core:time"
import "mirai:kai"

// How a browser signs in on the web view, with no password: a device that is
// a member of an org of the server asks for a link over its own connection
// (kai.Msg.Web_Link), and the server answers an address of the web view with
// a random secret bound to that device's key. The secret opens a session
// once, within LINK_SECONDS: the first GET of it ends it, whatever comes of
// it. The session is another random secret in a cookie, for SESSION_HOURS,
// and sees what that device's role in each org lets it see, read again on
// every page. Links and sessions live in the server's memory alone, bounded
// in all and per device: a restart signs everyone out.

LINK_SECONDS :: 300
LINKS_MAX :: 1024       // links not yet opened, on the server
LINKS_PER_KEY :: 4      // of one device: its next ends the oldest
SESSION_HOURS :: 24
SESSIONS_MAX :: 4096    // on the server: past it the oldest ends
SESSIONS_PER_KEY :: 8   // of one device: past it its oldest ends
WHO_MAX :: 2*kai.NAME_MAX+1

// Who a link or a session signs in as: a device, and the person@device an
// org of the server named it by when the link was made.
Web_Session :: struct {
    key:kai.Key,
    who:[WHO_MAX]u8,
    who_len:int,
    expires:i64, // ns
}

// A link for the device key, which its caller found a member of an org of the
// server as who (person@device). Busy while LINKS_MAX links wait.
link_make :: proc(sv:^Server,key:kai.Key,who:string) -> (secret:[32]u8,refusal:kai.Refusal) {
    w:=&sv.web
    now:=time.now()._nsec
    link:=Web_Session{key=key,expires=now+LINK_SECONDS*i64(time.Second)}
    link.who_len=copy(link.who[:],who)
    sync.mutex_lock(&w.lock)
    defer sync.mutex_unlock(&w.lock)
    passes_prune(&w.links,key,now,LINKS_PER_KEY)
    if len(w.links)>=LINKS_MAX {return {},.Busy}
    crypto.rand_bytes(secret[:])
    if _,e:=map_insert(&w.links,secret,link);e!=nil {return {},.Failed}
    return secret,.None
}

// Opens the link of secret, which it ends: the token of a new session, false
// when no link of that secret waits.
link_open :: proc(sv:^Server,secret:[32]u8) -> (token:[32]u8,ok:bool) {
    w:=&sv.web
    now:=time.now()._nsec
    sync.mutex_lock(&w.lock)
    defer sync.mutex_unlock(&w.lock)
    link,found:=w.links[secret]
    delete_key(&w.links,secret)
    if !found || link.expires<now {return}
    passes_prune(&w.sessions,link.key,now,SESSIONS_PER_KEY)
    if len(w.sessions)>=SESSIONS_MAX {delete_key(&w.sessions,passes_oldest(&w.sessions,{}))}
    crypto.rand_bytes(token[:])
    link.expires=now+SESSION_HOURS*i64(time.Hour)
    if _,e:=map_insert(&w.sessions,token,link);e!=nil {return}
    return token,true
}

// Ends the passes past their time, then the oldest of key's until it holds
// fewer than per_key. Under the web view's lock.
@(private)
passes_prune :: proc(passes:^map[[32]u8]Web_Session,key:kai.Key,now:i64,per_key:int) {
    held:=0
    for t,p in passes {
        if p.expires<now {
            delete_key(passes,t)
        } else if p.key==key {
            held+=1
        }
    }
    for ;held>=per_key;held-=1 {delete_key(passes,passes_oldest(passes,key))}
}

// The pass that ends first, of key's (of anyone's when key is zero).
@(private)
passes_oldest :: proc(passes:^map[[32]u8]Web_Session,key:kai.Key) -> (oldest:[32]u8) {
    expires:=max(i64)
    for t,p in passes {
        if (key=={} || p.key==key) && p.expires<expires {oldest,expires=t,p.expires}
    }
    return
}

sign_out :: proc(sv:^Server,token:[32]u8) {
    sync.mutex_lock(&sv.web.lock)
    defer sync.mutex_unlock(&sv.web.lock)
    delete_key(&sv.web.sessions,token)
}

// The session of the request's cookie; ok false when it signed in as nobody.
signed_in :: proc(sv:^Server,r:^Request) -> (s:Web_Session,token:[32]u8,ok:bool) {
    cookies,found:=request_header(r,"cookie")
    if !found {return}
    for part in strings.split_iterator(&cookies,";") {
        c:=strings.trim_space(part)
        if !strings.has_prefix(c,"kai=") || !kai.hex_parse(c[4:],token[:]) {continue}
        sync.mutex_lock(&sv.web.lock)
        defer sync.mutex_unlock(&sv.web.lock)
        held,known:=sv.web.sessions[token]
        if !known || held.expires<time.now()._nsec {return}
        return held,token,true
    }
    return
}
