package service

import "core:crypto/hash"
import "core:slice"
import "core:strings"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:online"

RELEASE_KEYS_MAX :: 32

// The documents these services keep beside the authority's own (authority.Doc_Kind), and the format of all of them.
DOC_RELEASE :: authority.Doc_Kind(4)
DOC_MATCH :: authority.Doc_Kind(5)
DOC_RELEASE_REMOVED :: authority.Doc_Kind(6)
DOC_VERSION :: 1

RELEASE_PREFIX :: "releases/"

Release_Entry :: struct #packed {
    using manifest:online.Release_Manifest,
    manifest_hash:online.Release_Digest,
    pinned_until:i64le, // Unix ns, only extended
}

Release_Channel :: struct {
    game_id:online.Game_Id,
    publisher:kai.Principal_Id, // the user of Kai who published it first
    authorized_keys:[]kai.Key, // devices of the publisher that signed a release, founding one first
    testers:[]kai.Key,
    visibility:online.Release_Visibility,
    head,previous_head:online.Release_Id,
    releases:[]Release_Entry, // oldest first
}

@(private)
release_name :: proc(game:online.Game_Id) -> string {
    id:=game
    buf:[32]u8
    return strings.concatenate({RELEASE_PREFIX,kai.hex_text(id[:],buf[:])},context.temp_allocator)
}

@(private)
release_checksum :: proc(bytes:[]u8) -> (sum:[32]u8) {
    hash.hash_bytes_to_buffer(.SHA256,bytes,sum[:])
    return
}

// What stays of a game that was removed: its id is its publisher's for good, so
// no one else updates who installed it, and one the operator barred is nobody's.
@(private)
Removed :: struct #packed {publisher:kai.Principal_Id,barred:u8}

@(private)
removed_name :: proc(game:online.Game_Id) -> string {
    id:=game
    buf:[32]u8
    return strings.concatenate({"release_removed/",kai.hex_text(id[:],buf[:])},context.temp_allocator)
}

@(private)
removed_read :: proc(b:authority.Backing,game:online.Game_Id) -> (x:Removed,v:authority.Version,error:authority.Error) {
    bytes:[]u8
    bytes,v,error=b.get(b.data,removed_name(game),context.temp_allocator)
    if error==.Missing {return {},{},.None}
    if error!=.None {return}
    body:=authority.doc_open(bytes,DOC_RELEASE_REMOVED,DOC_VERSION) or_return
    r:=kai.Reader{data=body}
    x=kai.read_value(&r,Removed)
    if r.short || r.at!=len(body) || x.publisher=={} || x.barred>1 {return {},{},.Corrupt}
    return
}

// Takes a game out. by: the account that asks, or zero for the operator, whose
// removal also bars it; allow lifts that, and brings nothing back.
release_remove :: proc(b:authority.Backing,game:online.Game_Id,by:kai.Principal_Id,allow:=false) -> authority.Error {
    for _ in 0..<authority.UPDATE_TRIES {
        d,v,e:=release_load(b,game)
        if e!=.None && e!=.Missing {return e}
        x,xv:=removed_read(b,game) or_return
        if e==.Missing && (x=={} || by!={}) {return .Missing}
        if e==.None {x.publisher=d.publisher}
        if by!={} && by!=x.publisher {return .Unauthorized}
        if by=={} {x.barred=u8(!allow)}
        if e==.None && allow {return .Invalid_Argument}
        w:=authority.doc_begin(DOC_RELEASE_REMOVED,DOC_VERSION,context.temp_allocator)
        kai.write_value(&w,x)
        // First what bars it: a server that stops between the two still holds the game, not its lack.
        e=authority.save(b,removed_name(game),&w,xv)
        if e==.None && v!={} {_,e=b.put(b.data,release_name(game),nil,v)}
        if e!=.Conflict {return e}
    }
    return .Busy
}

@(private)
release_encode :: proc(d:^Release_Channel) -> (writer:kai.Writer,error:authority.Error) {
    if len(d.authorized_keys)>RELEASE_KEYS_MAX {return {},.Too_Large}
    w:=authority.doc_begin(DOC_RELEASE,DOC_VERSION,context.temp_allocator)
    kai.write_value(&w,d.game_id)
    kai.write_value(&w,d.publisher)
    for keys in ([2][]kai.Key{d.authorized_keys,d.testers}) {
        kai.write_value(&w,u8(len(keys)))
        for k in keys {kai.write_value(&w,k)}
    }
    kai.write_value(&w,d.visibility)
    kai.write_value(&w,d.head)
    kai.write_value(&w,d.previous_head)
    kai.write_value(&w,u16le(len(d.releases)))
    for &entry in d.releases {kai.write_value(&w,entry)}
    kai.write_value(&w,release_checksum(w.data[:]))
    return w,.None
}

@(private)
release_index :: proc(d:^Release_Channel,id:online.Release_Id) -> int {
    for &x,i in d.releases {if x.release_id==id {return i}}
    return -1
}

release_of_bytes :: proc(bytes:[]u8) -> (d:Release_Channel,error:authority.Error) {
    body:=authority.doc_open(bytes,DOC_RELEASE,DOC_VERSION) or_return
    if len(body)<32 {return {},.Corrupt}
    r:=kai.Reader{data=body}
    d.game_id=kai.read_value(&r,online.Game_Id)
    d.publisher=kai.read_value(&r,kai.Principal_Id)
    for dest in ([2]^[]kai.Key{&d.authorized_keys,&d.testers}) {
        count:=int(kai.read_value(&r,u8))
        if dest==&d.authorized_keys && count>RELEASE_KEYS_MAX {return {},.Corrupt}
        keys,e:=make([]kai.Key,count,context.temp_allocator)
        if e!=nil {return {},.Out_Of_Memory}
        for &k,i in keys {
            k=kai.read_value(&r,kai.Key)
            if k=={} || slice.contains(keys[:i],k) {return {},.Corrupt}
        }
        dest^=keys
    }
    d.visibility=kai.read_value(&r,online.Release_Visibility)
    d.head=kai.read_value(&r,online.Release_Id)
    d.previous_head=kai.read_value(&r,online.Release_Id)
    n:=int(kai.read_value(&r,u16le))
    if r.short || n<1 || n>online.RELEASES_MAX || d.visibility>.Public ||
       len(d.authorized_keys)==0 || d.publisher=={} ||
       len(body)-r.at!=n*size_of(Release_Entry)+32 {return {},.Corrupt}
    entries,me:=make([]Release_Entry,n,context.temp_allocator)
    if me!=nil {return {},.Out_Of_Memory}
    for &x,i in entries {
        x=kai.read_value(&r,Release_Entry)
        if x.game_id!=d.game_id || x.publisher!=d.publisher || x.pinned_until<0 ||
           !slice.contains(d.authorized_keys,x.signing_key) || release_index(&d,x.release_id)>=0 ||
           x.manifest_hash!=online.release_manifest_hash(&x.manifest) ||
           online.release_history_verify(&x.manifest)!=.None {return {},.Corrupt}
        d.releases=entries[:i+1]
    }
    if kai.read_value(&r,[32]u8)!=release_checksum(bytes[:len(bytes)-32]) ||
       release_index(&d,d.head)<0 || d.previous_head==d.head ||
       (n>1 && release_index(&d,d.previous_head)<0) ||
       (n==1 && d.previous_head!={}) {return {},.Corrupt}
    return
}

@(private)
release_load :: proc(b:authority.Backing,game:online.Game_Id,known:authority.Version={}) -> (
    d:Release_Channel,v:authority.Version,error:authority.Error,
) {
    if game=={} {return {},{},.Invalid_Argument}
    bytes,version:=b.get(b.data,release_name(game),context.temp_allocator) or_return
    if known!={} && version==known {return {},version,.None}
    d=release_of_bytes(bytes) or_return
    if d.game_id!=game {return {},{},.Corrupt}
    return d,version,.None
}

release_read :: proc(b:authority.Backing,game:online.Game_Id) -> (d:Release_Channel,error:authority.Error) {
    d,_=release_load(b,game) or_return
    return
}

@(private)
publisher_access :: proc(b:authority.Backing,d:^Release_Channel,key:kai.Key) -> bool {
    return d.publisher!={} && authority.user_of(b,key)==d.publisher
}

// Whether key is of the publisher or of a tester: a device that is one makes
// every device of its account one.
@(private)
release_trusted :: proc(b:authority.Backing,d:^Release_Channel,key:kai.Key) -> bool {
    user,revoked:=authority.device_lookup(b,key)
    if revoked {return false}
    if user!={} && user==d.publisher || slice.contains(d.testers,key) {return true}
    if user=={} || len(d.testers)==0 {return false}
    c,e:=authority.catalog_read(b)
    if e!=.None {return false}
    for x in c.devices {if x.user_id==user && slice.contains(d.testers,x.key) {return true}}
    return false
}

// A private channel closes every version. Publishing a public version does
// not grant access to private builds in its history.
@(private)
release_shown :: proc(d:^Release_Channel,x:^Release_Entry) -> bool {
    return d.visibility==.Public && (x.visibility==.Public || x.release_id==d.head)
}

// Scoped to one backing and one connection, which ends as its device is
// revoked. Recheck its document version on every range, without re-verifying
// the entire signed history on every read.
Release_Access :: struct {
    version:authority.Version,
    key:kai.Key,
    entry:Release_Entry,
}

release_get :: proc(b:authority.Backing,game:online.Game_Id,key:kai.Key,id:online.Release_Id={},
                    access:^Release_Access=nil,write:=false) -> (
    entry:Release_Entry,error:authority.Error,
) {
    known:authority.Version
    if !write && access!=nil && access.key==key && access.entry.game_id==game &&
       access.entry.release_id==id {known=access.version}
    d,v:=release_load(b,game,known) or_return
    if known!={} && v==known {return access.entry,.None}
    if _,revoked:=authority.device_lookup(b,key);revoked {return {},.Unauthorized}
    if write && !publisher_access(b,&d,key) {return {},.Unauthorized}
    i:=release_index(&d,id=={}?d.head:id)
    if i<0 {return {},.Missing}
    if !release_shown(&d,&d.releases[i]) && !release_trusted(b,&d,key) {return {},.Unauthorized}
    if access!=nil {access^={version=v,key=key,entry=d.releases[i]}}
    return d.releases[i],.None
}

@(private)
Release_Edit :: struct {
    action:enum {Publish,Rollback,Visibility,Pin,Tester,Drop},
    manifest:^online.Release_Manifest,
    id:online.Release_Id,
    visibility:online.Release_Visibility,
    until,now:i64,
    tester:kai.Key,
    allow:bool,
}

@(private)
release_edit :: proc(b:authority.Backing,game:online.Game_Id,key:kai.Key,edit:Release_Edit) -> authority.Error {
    for _ in 0..<authority.UPDATE_TRIES {
        d,v,e:=release_load(b,game)
        if e==.Missing && edit.action==.Publish {
            user:=authority.user_of(b,key)
            if user=={} {return .Unauthorized}
            x,_:=removed_read(b,game) or_return
            if x.barred==1 || x!={} && x.publisher!=user {return .Unauthorized}
            d={game_id=game,publisher=user,authorized_keys=[]kai.Key{key}}
        } else if e!=.None {return e}
        // The server itself drops: no request does.
        if edit.action!=.Drop && !publisher_access(b,&d,key) &&
           !(edit.action==.Pin && slice.contains(d.authorized_keys,key)) {return .Unauthorized}
        switch edit.action {
        case .Publish:
            m:=edit.manifest
            if m.publisher!=d.publisher || m.signing_key!=key {return .Unauthorized}
            digest:=online.release_manifest_hash(m)
            if i:=release_index(&d,m.release_id);i>=0 {
                if d.releases[i].manifest_hash!=digest {return .Exists}
                return .None
            }
            if !slice.contains(d.authorized_keys,key) {
                if len(d.authorized_keys)>=RELEASE_KEYS_MAX {return .Too_Large}
                keys,me:=make([]kai.Key,len(d.authorized_keys)+1,context.temp_allocator)
                if me!=nil {return .Out_Of_Memory}
                copy(keys,d.authorized_keys)
                keys[len(d.authorized_keys)]=key
                d.authorized_keys=keys
            }
            if len(d.releases)>=online.RELEASES_MAX {
                release_make_room(&d,edit.now) or_return
            }
            n:=len(d.releases)
            entries,me:=make([]Release_Entry,n+1,context.temp_allocator)
            if me!=nil {return .Out_Of_Memory}
            copy(entries,d.releases)
            entries[n]={manifest=m^,manifest_hash=digest}
            d.releases=entries
            d.previous_head,d.head,d.visibility=d.head,m.release_id,m.visibility
        case .Rollback,.Pin:
            i:=release_index(&d,edit.id)
            if i<0 {return .Missing}
            x:=&d.releases[i]
            if x.version!=online.RELEASE_VERSION {return .Invalid_Argument}
            if edit.action==.Pin {
                if edit.until<=0 {return .Invalid_Argument}
                if edit.until<=i64(x.pinned_until) {return .None}
                x.pinned_until=i64le(edit.until)
            } else {
                if d.head==edit.id {return .None}
                d.previous_head,d.head=d.head,edit.id
                if x.visibility==.Private {d.visibility=.Private}
            }
        case .Drop:
            i:=release_index(&d,edit.id)
            if i<0 {return .None}
            if !release_droppable(&d,&d.releases[i],edit.now) {return .Busy}
            release_drop(&d,i)
        case .Visibility:
            if edit.visibility>.Public {return .Invalid_Argument}
            d.visibility=edit.visibility
        case .Tester:
            if edit.tester=={} {return .Invalid_Argument}
            if slice.contains(d.testers,edit.tester)==edit.allow {return .None}
            if edit.allow && len(d.testers)>=255 {return .Too_Large}
            keys,me:=make([]kai.Key,len(d.testers)+1,context.temp_allocator)
            if me!=nil {return .Out_Of_Memory}
            n:=0
            for k in d.testers {
                if k!=edit.tester {keys[n]=k;n+=1}
            }
            if edit.allow {keys[n]=edit.tester;n+=1}
            d.testers=keys[:n]
        }
        w:=release_encode(&d) or_return
        e=authority.save(b,release_name(game),&w,v)
        if e!=.Conflict {return e}
    }
    return .Busy
}

// Neither the current release of a game nor one a match is on. now: Unix ns.
@(private)
release_droppable :: proc(d:^Release_Channel,x:^Release_Entry,now:i64) -> bool {
    return x.release_id!=d.head && i64(x.pinned_until)<=now
}

// Takes out a release that is not the head. The newest left is the previous one if that went.
@(private)
release_drop :: proc(d:^Release_Channel,i:int) {
    gone:=d.releases[i].release_id
    copy(d.releases[i:],d.releases[i+1:])
    d.releases=d.releases[:len(d.releases)-1]
    if d.previous_head!=gone {return}
    d.previous_head={}
    for &x in d.releases {if x.release_id!=d.head {d.previous_head=x.release_id}}
}

// The caller supplies server time in ns. Keep both rollback positions and every live pin.
@(private)
release_make_room :: proc(d:^Release_Channel,now:i64) -> authority.Error {
    if now<=0 {return .Too_Large}
    for &x,i in d.releases {
        if x.release_id==d.previous_head || !release_droppable(d,&x,now) {continue}
        release_drop(d,i)
        return .None
    }
    return .Too_Large
}

// verified: the packages of m that the server holds.
release_publish :: proc(b:authority.Backing,key:kai.Key,m:^online.Release_Manifest,
                        verified:[]online.Release_Digest,now:i64=0) -> authority.Error {
    if online.release_manifest_verify(m)!=.None {return .Invalid_Argument}
    if len(verified)!=int(m.artifact_count) {return .Missing}
    for digest,i in verified {if digest!=m.artifacts[i].digest {return .Missing}}
    return release_edit(b,m.game_id,key,{action=.Publish,manifest=m,now=now})
}

release_rollback :: proc(b:authority.Backing,game:online.Game_Id,key:kai.Key,id:online.Release_Id) -> authority.Error {
    return release_edit(b,game,key,{action=.Rollback,id=id})
}

release_set_visibility :: proc(b:authority.Backing,game:online.Game_Id,key:kai.Key,
                               v:online.Release_Visibility) -> authority.Error {
    return release_edit(b,game,key,{action=.Visibility,visibility=v})
}

release_pin :: proc(b:authority.Backing,game:online.Game_Id,key:kai.Key,id:online.Release_Id,until:i64) -> authority.Error {
    return release_edit(b,game,key,{action=.Pin,id=id,until=until})
}

release_set_tester :: proc(b:authority.Backing,game:online.Game_Id,key,tester:kai.Key,allow:bool) -> authority.Error {
    return release_edit(b,game,key,{action=.Tester,tester=tester,allow=allow})
}
