package authority

import "core:crypto/hash"
import "core:slice"
import "core:strings"
import "mirai:kai"

RELEASES_MAX :: 128
RELEASE_KEYS_MAX :: 32
RELEASE_PREFIX :: "releases/"

Release_Entry :: struct #packed {
    using manifest:kai.Release_Manifest,
    manifest_hash:kai.Release_Digest,
    pinned_until:i64le, // Unix ns, only extended
}

Release_Channel :: struct {
    accounts:Accounts,
    game_id:kai.Game_Id,
    publisher:kai.Principal_Id,
    authorized_keys:[]kai.Key, // founding device first
    testers:[]kai.Key,
    visibility:kai.Release_Visibility,
    head,previous_head:kai.Release_Id,
    releases:[]Release_Entry, // oldest first
}

@(private)
release_name :: proc(game:kai.Game_Id) -> string {
    id:=game
    buf:[32]u8
    return strings.concatenate({RELEASE_PREFIX,kai.hex_text(id[:],buf[:])},context.temp_allocator)
}

@(private)
release_checksum :: proc(bytes:[]u8) -> (sum:[32]u8) {
    hash.hash_bytes_to_buffer(.SHA256,bytes,sum[:])
    return
}

// Shared objects stay in the original device namespace even after history eviction.
// The immutable mapping is addressed by the entire signed manifest, including game ID.
Release_Objects :: [3]kai.Key

@(private)
release_objects_name :: proc(digest:kai.Release_Digest) -> string {
    buf:[64]u8
    h:=digest
    name:=kai.hex_text(h[:],buf[:])
    return strings.concatenate({"release_objects/",name},context.temp_allocator)
}

release_objects :: proc(b:Backing,x:^Release_Entry) -> (keys:Release_Objects,error:Error) {
    if x==nil || x.artifact_count==0 || int(x.artifact_count)>len(keys) ||
       x.manifest_hash=={} || x.signing_key=={} {return {},.Invalid_Argument}
    body,_,e:=load(b,release_objects_name(x.manifest_hash),.Release_Objects,context.temp_allocator)
    if e==.Missing {
        for &key in keys[:x.artifact_count] {key=x.signing_key}
        return
    }
    if e!=.None {return {},e}
    r:=kai.Reader{data=body}
    if kai.read_value(&r,kai.Release_Digest)!=x.manifest_hash {return {},.Corrupt}
    keys=kai.read_value(&r,Release_Objects)
    if r.short || len(body)-r.at!=32 ||
       release_checksum(body[:r.at])!=kai.read_value(&r,[32]u8) {return {},.Corrupt}
    for key,i in keys {if (key!={})!=(i<int(x.artifact_count)) {return {},.Corrupt}}
    return
}

@(private)
release_objects_save :: proc(b:Backing,x:^Release_Entry,keys:Release_Objects) -> Error {
    w:=doc_writer(.Release_Objects,context.temp_allocator)
    kai.write_value(&w,x.manifest_hash)
    kai.write_value(&w,keys)
    if w.failed {return .Out_Of_Memory}
    kai.write_value(&w,release_checksum(w.data[size_of(Doc_Head):]))
    e:=save(b,release_objects_name(x.manifest_hash),&w,{})
    if e!=.Conflict {return e}
    existing:=release_objects(b,x) or_return
    return existing==keys?.None:.Conflict
}

@(private)
release_encode :: proc(d:^Release_Channel) -> (writer:kai.Writer,error:Error) {
    if len(d.authorized_keys)>RELEASE_KEYS_MAX {return {},.Too_Large}
    w:=doc_writer(.Release,context.temp_allocator)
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
release_index :: proc(d:^Release_Channel,id:kai.Release_Id) -> int {
    for &x,i in d.releases {if x.release_id==id {return i}}
    return -1
}

release_of_bytes :: proc(bytes:[]u8) -> (d:Release_Channel,error:Error) {
    body:=body_of(bytes,.Release) or_return
    if len(body)<32 {return {},.Corrupt}
    r:=kai.Reader{data=body}
    d.game_id=kai.read_value(&r,kai.Game_Id)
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
    d.visibility=kai.read_value(&r,kai.Release_Visibility)
    d.head=kai.read_value(&r,kai.Release_Id)
    d.previous_head=kai.read_value(&r,kai.Release_Id)
    n:=int(kai.read_value(&r,u16le))
    if r.short || n<1 || n>RELEASES_MAX || d.visibility>.Public ||
       len(d.authorized_keys)==0 || d.publisher=={} ||
       len(body)-r.at!=n*size_of(Release_Entry)+32 {return {},.Corrupt}
    entries,me:=make([]Release_Entry,n,context.temp_allocator)
    if me!=nil {return {},.Out_Of_Memory}
    for &x,i in entries {
        x=kai.read_value(&r,Release_Entry)
        if x.game_id!=d.game_id || x.publisher!=d.publisher || x.pinned_until<0 ||
           !slice.contains(d.authorized_keys,x.signing_key) || release_index(&d,x.release_id)>=0 ||
           x.manifest_hash!=kai.release_manifest_hash(&x.manifest) ||
           kai.release_history_verify(&x.manifest)!=.None {return {},.Corrupt}
        d.releases=entries[:i+1]
    }
    if kai.read_value(&r,[32]u8)!=release_checksum(bytes[:len(bytes)-32]) ||
       release_index(&d,d.head)<0 || d.previous_head==d.head ||
       (n>1 && release_index(&d,d.previous_head)<0) ||
       (n==1 && d.previous_head!={}) {return {},.Corrupt}
    return
}

@(private)
release_load :: proc(b:Backing,game:kai.Game_Id,known:Version={}) -> (
    d:Release_Channel,v:Version,error:Error,
) {
    if game=={} {return {},{},.Invalid_Argument}
    bytes,version:=b.get(b.data,release_name(game),context.temp_allocator) or_return
    if known!={} && version==known {return {},version,.None}
    d=release_of_bytes(bytes) or_return
    d.accounts=b.accounts
    if d.game_id!=game {return {},{},.Corrupt}
    return d,version,.None
}

release_read :: proc(b:Backing,game:kai.Game_Id) -> (d:Release_Channel,error:Error) {
    d,_=release_load(b,game) or_return
    return
}

@(private)
publisher_access :: proc(d:^Release_Channel,key:kai.Key) -> bool {
    user,revoked:=resolve(d.accounts,key)
    if revoked {return false}
    if user!={} {return user==d.publisher}
    return slice.contains(d.authorized_keys,key)
}

// A private channel closes every version. Publishing a public version does
// not grant access to private builds in its history.
release_visible :: proc(d:^Release_Channel,x:^Release_Entry,key:kai.Key) -> bool {
    if d.visibility==.Public && (x.visibility==.Public || x.release_id==d.head) {return true}
    if publisher_access(d,key) {return true}
    user,revoked:=resolve(d.accounts,key)
    if revoked {return false}
    for tester in d.testers {
        if tester==key {return true}
        other,_:=resolve(d.accounts,tester)
        if user!={} && user==other {return true}
    }
    return false
}

// Scoped to one backing and one caller. Recheck its document version on
// every range, without re-verifying the entire signed history on every read.
Release_Access :: struct {
    version:Version,
    key:kai.Key,
    entry:Release_Entry,
    objects:Release_Objects,
}

release_get :: proc(b:Backing,game:kai.Game_Id,key:kai.Key,id:kai.Release_Id={},
                    access:^Release_Access=nil,write:=false) -> (
    entry:Release_Entry,error:Error,
) {
    if _,revoked:=resolve(b.accounts,key);revoked {return {},.Unauthorized}
    known:Version
    if !write && access!=nil && access.key==key && access.entry.game_id==game &&
       access.entry.release_id==id {known=access.version}
    d,v:=release_load(b,game,known) or_return
    if known!={} && v==known {return access.entry,.None}
    if write && !publisher_access(&d,key) {return {},.Unauthorized}
    i:=release_index(&d,id=={}?d.head:id)
    if i<0 {return {},.Missing}
    if !release_visible(&d,&d.releases[i],key) {return {},.Unauthorized}
    if access!=nil {access^={version=v,key=key,entry=d.releases[i]}}
    return d.releases[i],.None
}

@(private)
Release_Edit :: struct {
    action:enum {Publish,Rollback,Visibility,Pin,Tester},
    manifest:^kai.Release_Manifest,
    objects:Release_Objects,
    source:kai.Release_Id,
    id:kai.Release_Id,
    visibility:kai.Release_Visibility,
    until,now:i64,
    tester:kai.Key,
    allow:bool,
}

@(private)
release_edit :: proc(b:Backing,game:kai.Game_Id,key:kai.Key,edit:Release_Edit) -> Error {
    for _ in 0..<UPDATE_TRIES {
        d,v,e:=release_load(b,game)
        if e==.Missing && edit.action==.Publish {
            user,revoked:=resolve(b.accounts,key)
            if revoked {return .Unauthorized}
            if user=={} {user=kai.release_principal(key)}
            d={game_id=game,publisher=user,authorized_keys=[]kai.Key{key},accounts=b.accounts}
        } else if e!=.None {return e}
        if !publisher_access(&d,key) &&
           !(edit.action==.Pin && slice.contains(d.authorized_keys,key)) {return .Unauthorized}
        switch edit.action {
        case .Publish:
            m:=edit.manifest
            if m.publisher!=d.publisher || m.signing_key!=key {return .Unauthorized}
            digest:=kai.release_manifest_hash(m)
            if i:=release_index(&d,m.release_id);i>=0 {
                if d.releases[i].manifest_hash!=digest {return .Exists}
                return .None
            }
            if edit.source!={} && edit.source!=d.head {return .Stale}
            if edit.objects!={} {
                for owner,i in edit.objects {
                    if (owner!={})!=(i<int(m.artifact_count)) {return .Invalid_Argument}
                    if owner!={} && owner!=key && (edit.source=={} ||
                       !slice.contains(d.authorized_keys,owner)) {return .Unauthorized}
                }
            }
            if !slice.contains(d.authorized_keys,key) {
                if len(d.authorized_keys)>=RELEASE_KEYS_MAX {return .Too_Large}
                keys,me:=make([]kai.Key,len(d.authorized_keys)+1,context.temp_allocator)
                if me!=nil {return .Out_Of_Memory}
                copy(keys,d.authorized_keys)
                keys[len(d.authorized_keys)]=key
                d.authorized_keys=keys
            }
            if len(d.releases)>=RELEASES_MAX {
                release_make_room(&d,edit.now) or_return
            }
            n:=len(d.releases)
            entries,me:=make([]Release_Entry,n+1,context.temp_allocator)
            if me!=nil {return .Out_Of_Memory}
            copy(entries,d.releases)
            entries[n]={manifest=m^,manifest_hash=digest}
            for owner in edit.objects {
                if owner!={} && owner!=key {
                    release_objects_save(b,&entries[n],edit.objects) or_return
                    break
                }
            }
            d.releases=entries
            d.previous_head,d.head,d.visibility=d.head,m.release_id,m.visibility
        case .Rollback,.Pin:
            i:=release_index(&d,edit.id)
            if i<0 {return .Missing}
            x:=&d.releases[i]
            if x.version!=kai.RELEASE_VERSION {return .Invalid_Argument}
            if edit.action==.Pin {
                if edit.until<=0 {return .Invalid_Argument}
                if edit.until<=i64(x.pinned_until) {return .None}
                x.pinned_until=i64le(edit.until)
            } else {
                if d.head==edit.id {return .None}
                d.previous_head,d.head=d.head,edit.id
                if x.visibility==.Private {d.visibility=.Private}
            }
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
        e=save(b,release_name(game),&w,v)
        if e!=.Conflict {return e}
    }
    return .Busy
}

// The caller supplies server time in ns. Keep both rollback positions and every live pin.
@(private)
release_make_room :: proc(d:^Release_Channel,now:i64) -> Error {
    if now<=0 {return .Too_Large}
    for &x,i in d.releases {
        if x.release_id==d.head || x.release_id==d.previous_head ||
           i64(x.pinned_until)>now {continue}
        copy(d.releases[i:],d.releases[i+1:])
        d.releases=d.releases[:len(d.releases)-1]
        return .None
    }
    return .Too_Large
}

// With shared artifacts, the hub supplies the verified owners and the exact source head.
release_publish :: proc(b:Backing,key:kai.Key,m:^kai.Release_Manifest,
                        verified:[]kai.Release_Digest,now:i64=0,objects:=Release_Objects{},
                        source:=kai.Release_Id{}) -> Error {
    if kai.release_manifest_verify(m)!=.None {return .Invalid_Argument}
    if len(verified)!=int(m.artifact_count) {return .Missing}
    for digest,i in verified {if digest!=m.artifacts[i].digest {return .Missing}}
    return release_edit(b,m.game_id,key,{action=.Publish,manifest=m,now=now,
                                         objects=objects,source=source})
}

release_rollback :: proc(b:Backing,game:kai.Game_Id,key:kai.Key,id:kai.Release_Id) -> Error {
    return release_edit(b,game,key,{action=.Rollback,id=id})
}

release_set_visibility :: proc(b:Backing,game:kai.Game_Id,key:kai.Key,
                               v:kai.Release_Visibility) -> Error {
    return release_edit(b,game,key,{action=.Visibility,visibility=v})
}

release_pin :: proc(b:Backing,game:kai.Game_Id,key:kai.Key,id:kai.Release_Id,until:i64) -> Error {
    return release_edit(b,game,key,{action=.Pin,id=id,until=until})
}

release_set_tester :: proc(b:Backing,game:kai.Game_Id,key,tester:kai.Key,allow:bool) -> Error {
    return release_edit(b,game,key,{action=.Tester,tester=tester,allow=allow})
}
