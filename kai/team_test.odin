package kai

import "base:runtime"
import "core:crypto"
import "core:fmt"
import "core:math/rand"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:net"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "mirai:std/base"
import "mirai:store"

@(private="file")
Machine :: struct {
    s:store.Store,
    team:Team,
    agent:Agent,
    running:bool,
}

@(private="file")
machine_open :: proc(t:^testing.T,m:^Machine,folder,name:string) -> bool {
    e:store.Error
    m.s,e=store.open(strings.concatenate({folder,"/",name},context.temp_allocator))
    if !testing.expect_value(t,e,store.Error.None) {return false}
    if !testing.expect_value(t,team_open(&m.team,&m.s),Error.None) {return false}
    return testing.expect_value(t,team_profile_set(&m.team,name,strings.concatenate({name,"-laptop"},context.temp_allocator)),Error.None)
}

@(private="file")
machine_start :: proc(t:^testing.T,m:^Machine,port:int,node:=false) -> bool {
    m.running=testing.expect_value(t,agent_start(&m.agent,&m.team,{port=port,host="127.0.0.1",node=node}),Error.None)
    return m.running
}

@(private="file")
machine_close :: proc(m:^Machine) {
    if m.running {agent_stop(&m.agent)}
    team_close(&m.team)
    store.close(&m.s)
}

// Waits up to seconds for done.
@(private="file")
until :: proc(seconds:f64,data:rawptr,done:proc(data:rawptr) -> bool) -> bool {
    started:=time.tick_now()
    for time.duration_seconds(time.tick_since(started))<seconds {
        if done(data) {return true}
        time.sleep(5*time.Millisecond)
    }
    return done(data)
}

// A change of files (path, text) in s, signed by identity.
@(private="file")
change_of :: proc(t:^testing.T,s:^store.Store,identity:^Identity,files:[][2]string) -> Revision {
    list:=make([dynamic]File,context.temp_allocator)
    for f in files {
        address,e:=store.put(s,transmute([]u8)f[1])
        testing.expect_value(t,e,store.Error.None)
        append(&list,File{path=f[0],kind=.File,address=address,size=u64(len(f[1]))})
    }
    slice.sort_by(list[:],proc(a,b:File) -> bool {return a.path<b.path})
    tree,te:=tree_build(s,list[:])
    testing.expect_value(t,te,Error.None)
    c:=Change{id=random_id(Change_Id),tree=tree,author=identity.key,created=1,written=1,description="work"}
    revision,ce:=change_put(s,&c,identity)
    testing.expect_value(t,ce,Error.None)
    testing.expect_value(t,store.commit(s),store.Error.None)
    return revision
}

// The handshake proves each end's device key over the transcript both see,
// with X25519 and ML-KEM-768 both in its keys: a byte changed in any message,
// a responder that is not the key expected, or a man in the middle that runs
// a handshake with each end, ends it; an invite's proof holds only under its
// secret. Sealed frames open only in order and only unchanged.
@(test)
noise_pq_handshake_proves_both_keys_and_refuses_tampering :: proc(t:^testing.T) {
    alice,bob,mallory:=identity_make(),identity_make(),identity_make()
    secret:[32]u8
    crypto.rand_bytes(secret[:])
    Case :: struct {name:string,message:int,at:int,expect:Key,ok:bool}
    cases:=[]Case{
        {"clean",0,0,{},true},
        {"the responder expected",0,0,bob.key,true},
        {"another responder expected",0,0,mallory.key,false},
        {"message 1, its X25519 key",1,3,{},false},
        {"message 1, its ML-KEM key",1,40,{},false},
        {"message 2, its X25519 key",2,5,{},false},
        {"message 2, its sealed ML-KEM ciphertext",2,100,{},false},
        {"message 2, the responder's proof",2,NOISE_MSG2-30,{},false},
        {"message 3, the initiator's proof",3,10,{},false},
    }
    for c in cases {
        i,r:Handshake
        handshake_init(&i,true,alice)
        handshake_init(&r,false,bob)
        i.secret=secret
        m1:[NOISE_MSG1]u8
        m2:[NOISE_MSG2]u8
        m3:[NOISE_MSG3]u8
        ok:=handshake_write_1(&i,m1[:])
        if c.message==1 {m1[c.at]~=1}
        ok&&=handshake_read_1(&r,m1[:],m2[:])
        if c.message==2 {m2[c.at]~=1}
        ok&&=handshake_read_2(&i,m2[:],m3[:],c.expect)
        if c.message==3 {m3[c.at]~=1}
        ok&&=handshake_read_3(&r,m3[:])
        testing.expectf(t,ok==c.ok,"%s: the handshake %v",c.name,ok?"held":"failed")
        if ok && c.ok {
            testing.expect(t,i.peer==bob.key && r.peer==alice.key,"each end knows the other's key")
            testing.expect(t,handshake_invited(r.proof,r.proved,secret),"the invite's proof holds under its secret")
            other:=secret
            other[0]~=1
            testing.expect(t,!handshake_invited(r.proof,r.proved,other),"and under no other")
            is,ir,_:=handshake_split(&i)
            rs,rr,_:=handshake_split(&r)
            plain:=[]u8{1,2,3,4,5}
            sealed:[5+NOISE_TAG]u8
            opened:[5]u8
            cipher_seal(&is,plain,sealed[:])
            testing.expect(t,cipher_open(&rr,sealed[:],opened[:]) && slice.equal(opened[:],plain),"a frame opens on the other end")
            cipher_seal(&rs,plain,sealed[:])
            sealed[2]~=1
            testing.expect(t,!cipher_open(&ir,sealed[:],opened[:]),"a changed frame does not open")
            cipher_seal(&is,plain,sealed[:])
            cipher_seal(&is,plain,sealed[:])
            testing.expect(t,!cipher_open(&rr,sealed[:],opened[:]),"a frame out of order does not open")
        }
        handshake_destroy(&i)
        handshake_destroy(&r)
    }
    // Mallory runs a handshake with each end and relays their messages.
    i,ma,mb,r:Handshake
    handshake_init(&i,true,alice)
    handshake_init(&ma,false,mallory)
    handshake_init(&mb,true,mallory)
    handshake_init(&r,false,bob)
    m1,n1:[NOISE_MSG1]u8
    m2,n2:[NOISE_MSG2]u8
    m3,n3:[NOISE_MSG3]u8
    handshake_write_1(&i,m1[:])
    handshake_read_1(&ma,m1[:],m2[:])
    handshake_write_1(&mb,n1[:])
    handshake_read_1(&r,n1[:],n2[:])
    // Mallory cannot make bob's proof over alice's transcript: alice sees mallory's key, or bob's forged.
    testing.expect(t,!handshake_read_2(&i,m2[:],m3[:],bob.key),"a man in the middle does not pass for the expected key")
    copy(m2[len(m2)-size_of(Key)-size_of(Signature)-NOISE_TAG:],n2[len(n2)-size_of(Key)-size_of(Signature)-NOISE_TAG:])
    testing.expect(t,!handshake_read_2(&i,m2[:],m3[:],{}),"the other end's proof does not open on this transcript")
    _=n3
    for h in ([]^Handshake{&i,&ma,&mb,&r}) {handshake_destroy(h)}
}

// A handshake takes each message once, in its order and on its own side: a
// repeated, early or wrong-side step fails it for good, and a failed or
// unfinished one gives no session.
@(test)
noise_handshake_refuses_steps_out_of_order :: proc(t:^testing.T) {
    alice,bob:=identity_make(),identity_make()
    Step :: enum u8 {Write_1,Read_1,Read_2,Read_3,Responder_Writes_1,Initiator_Reads_1}
    Case :: struct {name:string,steps:[]Step}
    cases:=[]Case{
        {"message 1 written twice",{.Write_1,.Write_1}},
        {"message 1 read twice",{.Write_1,.Read_1,.Read_1}},
        {"message 2 read twice",{.Write_1,.Read_1,.Read_2,.Read_2}},
        {"message 3 read twice",{.Write_1,.Read_1,.Read_2,.Read_3,.Read_3}},
        {"message 2 read before message 1 is written",{.Read_2}},
        {"message 3 read before message 1",{.Read_3}},
        {"message 3 read before message 2 is",{.Write_1,.Read_3}},
        {"the responder writes message 1",{.Responder_Writes_1}},
        {"the initiator reads message 1",{.Write_1,.Initiator_Reads_1}},
    }
    for c in cases {
        i,r:Handshake
        handshake_init(&i,true,alice)
        handshake_init(&r,false,bob)
        m1:[NOISE_MSG1]u8
        m2:[NOISE_MSG2]u8
        m3:[NOISE_MSG3]u8
        last:^Handshake
        for step,k in c.steps {
            ok:bool
            switch step {
            case .Write_1: ok,last=handshake_write_1(&i,m1[:]),&i
            case .Read_1: ok,last=handshake_read_1(&r,m1[:],m2[:]),&r
            case .Read_2: ok,last=handshake_read_2(&i,m2[:],m3[:],{}),&i
            case .Read_3: ok,last=handshake_read_3(&r,m3[:]),&r
            case .Responder_Writes_1: ok,last=handshake_write_1(&r,m1[:]),&r
            case .Initiator_Reads_1: ok,last=handshake_read_1(&i,m1[:],m2[:]),&i
            }
            testing.expectf(t,ok==(k<len(c.steps)-1),"%s: step %d (%v) %v",c.name,k,step,ok?"held":"failed")
        }
        testing.expectf(t,last.phase==.Failed,"%s: the handshake failed for good, not %v",c.name,last.phase)
        _,_,split:=handshake_split(last)
        testing.expectf(t,!split,"%s: a failed handshake gives no session",c.name)
        handshake_destroy(&i)
        handshake_destroy(&r)
    }
    // Once failed, the step that would have come next fails too.
    i,r:Handshake
    handshake_init(&i,true,alice)
    handshake_init(&r,false,bob)
    defer handshake_destroy(&i)
    defer handshake_destroy(&r)
    m1:[NOISE_MSG1]u8
    m2:[NOISE_MSG2]u8
    m3:[NOISE_MSG3]u8
    _,_,early:=handshake_split(&i)
    testing.expect(t,!early,"an unfinished handshake gives no session")
    testing.expect(t,handshake_write_1(&i,m1[:]) && !handshake_read_3(&i,m3[:]),"the initiator refuses message 3")
    testing.expect(t,handshake_read_1(&r,m1[:],m2[:]),"the responder still takes message 1")
    testing.expect(t,!handshake_read_2(&i,m2[:],m3[:],{}),"the failed initiator refuses message 2 after it")
}

// An org's record holds only when signed by who may: the first by an admin it
// lists, then an admin of the version before for any change, a writer only
// when the members stay; a reader, a stranger or a changed byte is refused.
// Two admins that sign the same version apart are settled alike by every
// peer, and a version older than the one held is not taken.
@(test)
org_records_hold_only_when_signed_by_who_may :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-org-records")
    if folder=="" {return}
    s,e:=store.open(strings.concatenate({folder,"/store"},context.temp_allocator))
    if !testing.expect_value(t,e,store.Error.None) {return}
    defer store.close(&s)
    peer,pe:=store.open(strings.concatenate({folder,"/peer"},context.temp_allocator))
    if !testing.expect_value(t,pe,store.Error.None) {return}
    defer store.close(&peer)
    ana,ben,cal,eve,stranger:=identity_make(),identity_make(),identity_make(),identity_make(),identity_make()
    members:=[]Member{{ana.key,.Admin,"Ana","Mac",""},{ben.key,.Admin,"Ben","PC",""},{cal.key,.Writer,"Cal","PC",""},{eve.key,.Reader,"Eve","Mac",""}}
    slice.sort_by(members,proc(a,b:Member) -> bool {return key_less(a.key,b.key)})
    o:=Org{id=random_id(Org_Id),version=1,name="studio",members=members}
    first,we:=org_write(&s,&o,&ana,1)
    testing.expect_value(t,we,Error.None)
    expect_refused(t,object_get(&s,first,.Org,context.temp_allocator) or_else nil,proc(b:[]u8) -> Error {_,e:=org_decode(b,true,context.temp_allocator);return e},"an org record")
    // A signature is checked when a record comes from a peer, never on a local read.
    tampered:=slice.clone(object_get(&s,first,.Org,context.temp_allocator) or_else nil,context.temp_allocator)
    tampered[len(tampered)-1]~=1
    _,from_peer:=org_decode(tampered,true,context.temp_allocator)
    _,local:=org_decode(tampered,false,context.temp_allocator)
    testing.expect(t,from_peer==.Corrupt && local==.None,"a tampered signature is refused from a peer and not checked again here")
    held,_,_:=org_head(&s,o.id,context.temp_allocator)
    Case :: struct {name:string,by:^Identity,members:[]Member,repos:[]Org_Repo,ok:bool}
    repos:=[]Org_Repo{{id={0=1},name="game"}}
    fewer:=slice.clone(members[:3],context.temp_allocator)
    cases:=[]Case{
        {"a writer adds a repository",&cal,members,repos,true},
        {"a writer removes a member",&cal,fewer,repos,false},
        {"a reader adds a repository",&eve,members,repos,false},
        {"a stranger adds a repository",&stranger,members,repos,false},
        {"an admin removes a member",&ben,fewer,repos,true},
    }
    // A writer adds repositories and changes nothing held: not the org's name, nor a repository's name or visibility.
    with_repo:=held
    with_repo.repos=repos
    flipped:=[]Org_Repo{{id={0=1},name="game",public=true}}
    renamed_repo:=[]Org_Repo{{id={0=1},name="other"}}
    two_repos:=[]Org_Repo{{id={0=1},name="game"},{id={0=2},name="tools"}}
    Writer_Case :: struct {name:string,org_name:string,repos:[]Org_Repo,ok:bool}
    writer_cases:=[]Writer_Case{
        {"a writer adds a second repository","studio",two_repos,true},
        {"a writer renames the org","renamed",repos,false},
        {"a writer makes a repository public","studio",flipped,false},
        {"a writer renames a repository","studio",renamed_repo,false},
        {"a writer removes a repository","studio",nil,false},
    }
    for c in writer_cases {
        next:=with_repo
        next.version,next.prev,next.signer,next.name,next.repos=with_repo.version+1,first,cal.key,c.org_name,c.repos
        bytes,ee:=org_encode(&next,&cal,context.temp_allocator)
        testing.expect_value(t,ee,Error.None)
        decoded,_:=org_decode(bytes,true,context.temp_allocator)
        testing.expectf(t,org_signs(&with_repo,&decoded)==c.ok,"%s: %v",c.name,!c.ok)
    }
    for c in cases {
        next:=held
        next.version,next.prev,next.signer,next.members,next.repos=held.version+1,first,c.by.key,c.members,c.repos
        bytes,ee:=org_encode(&next,c.by,context.temp_allocator)
        testing.expect_value(t,ee,Error.None)
        decoded,de:=org_decode(bytes,true,context.temp_allocator)
        testing.expect_value(t,de,Error.None)
        testing.expectf(t,org_signs(&held,&decoded)==c.ok,"%s: %v",c.name,!c.ok)
    }
    // Two admins sign version 2 apart; each peer takes the one of the lower address.
    v2a:=held
    v2a.version,v2a.prev,v2a.repos=2,first,repos
    a2,ae:=org_write(&s,&v2a,&ana,2)
    testing.expect_value(t,ae,Error.None)
    v2b:=held
    v2b.version,v2b.prev,v2b.name=2,first,"studio b"
    b_bytes:=org_encode_signed(t,&v2b,&ben)
    b2,_:=object_put(&s,.Org,b_bytes)
    changed,_,ce:=org_accept(&s,o.id,b2)
    testing.expect_value(t,ce,Error.None)
    _,head,_:=org_head(&s,o.id,context.temp_allocator)
    lower:=hash_less(b2,a2)?b2:a2
    testing.expect(t,head==lower && changed==(lower==b2),"of two versions 2 the lower address holds")
    // A peer that holds nothing takes the chain from the first record, and the same head.
    for x in ([]store.Hash{first,a2,b2}) {copy_object(t,&s,&peer,x)}
    _,need,me:=org_accept(&peer,o.id,a2)
    testing.expect(t,me==.None && need=={},"a peer walks back to the first record")
    org_accept(&peer,o.id,b2)
    _,peer_head,_:=org_head(&peer,o.id,context.temp_allocator)
    testing.expect(t,peer_head==lower,"every peer settles alike")
    // An older version is not taken, and a chain with a version that does not hold is refused.
    taken,_,_:=org_accept(&s,o.id,first)
    testing.expect(t,!taken,"a stale record is not taken")
    forged:=v2a
    forged.version,forged.prev,forged.signer=3,lower,eve.key
    forged_bytes:=org_encode_signed(t,&forged,&eve)
    forged_address,_:=object_put(&s,.Org,forged_bytes)
    _,_,fe:=org_accept(&s,o.id,forged_address)
    testing.expect_value(t,fe,Error.Unauthorized)
    _,missing_need,mne:=org_accept(&peer,o.id,forged_address)
    testing.expect(t,mne==.Missing && missing_need==forged_address,"a version not here is asked for")
    // Another first record under the same id, signed by a stranger and versions ahead, is refused.
    hijack:=Org{id=o.id,version=1,name="mine",members={{stranger.key,.Admin,"Mallory","box",""}}}
    hijack_bytes:=org_encode_signed(t,&hijack,&stranger)
    hijack_first,_:=object_put(&s,.Org,hijack_bytes)
    hijack_next:=hijack
    for v in 2..=9 {
        hijack_next.version,hijack_next.prev=u64(v),hijack_first
        b:=org_encode_signed(t,&hijack_next,&stranger)
        hijack_first,_=object_put(&s,.Org,b)
    }
    _,_,he2:=org_accept(&s,o.id,hijack_first)
    testing.expect_value(t,he2,Error.Unauthorized)
    _,still,_:=org_head(&s,o.id,context.temp_allocator)
    testing.expect(t,still==lower,"the head held stays")
    // An admin removed in a version cannot branch from before it and win by versions.
    _,removed_head,_:=org_head(&s,o.id,context.temp_allocator)
    current,_:=org_get(&s,removed_head,false,context.temp_allocator)
    without_ben:=current
    kept:=make([dynamic]Member,context.temp_allocator)
    for m in current.members {if m.key!=ben.key {append(&kept,m)}}
    without_ben.version,without_ben.prev,without_ben.members=current.version+1,removed_head,kept[:]
    removal,re2:=org_write(&s,&without_ben,&ana,10)
    testing.expect_value(t,re2,Error.None)
    fork:=current
    fork_prev:=removed_head
    for k in 0..<3 {
        fork.version,fork.prev,fork.name=current.version+1+u64(k),fork_prev,"ben's"
        b:=org_encode_signed(t,&fork,&ben)
        fork_prev,_=object_put(&s,.Org,b)
    }
    _,_,fe2:=org_accept(&s,o.id,fork_prev)
    testing.expect_value(t,fe2,Error.Unauthorized)
    _,after_fork,_:=org_head(&s,o.id,context.temp_allocator)
    testing.expect(t,after_fork==removal,"the removal holds against a longer branch of the removed admin")

    // Shared bookmarks: a writer's next seq is taken, a reader's or an older one is not.
    _,head_now,_:=org_head(&s,o.id,context.temp_allocator)
    now,_:=org_get(&s,head_now,false,context.temp_allocator)
    if org_repo(&now,{0=1})<0 {
        next:=now
        next.version,next.prev,next.repos=now.version+1,head_now,repos
        org_write(&s,&next,&ana,4)
        now=next
    }
    one,re:=repo_refs_publish(&s,&now,{0=1},&cal,{{"main",{0=9}}},5)
    testing.expect_value(t,re,Error.None)
    _,re=repo_refs_publish(&s,&now,{0=1},&eve,{{"main",{0=8}}},6)
    testing.expect_value(t,re,Error.Unauthorized)
    two,_:=repo_refs_publish(&s,&now,{0=1},&ana,{{"main",{0=7}}},7)
    old_taken,_:=repo_refs_accept(&s,&now,one)
    testing.expect(t,!old_taken,"an older record of the bookmarks is not taken")
    refs,refs_address,_:=repo_refs_head(&s,now.id,{0=1},context.temp_allocator)
    testing.expect(t,refs_address==two && refs.bookmarks[0].target==Revision{0=7},"the newest record holds")
    rb,_:=object_get(&s,two,.Repo_Refs,context.temp_allocator)
    expect_refused(t,rb,proc(b:[]u8) -> Error {_,e:=repo_refs_decode(b,true,context.temp_allocator);return e},"shared bookmarks")

    // Commits: each writer's own record, taken only as told by that device and
    // never moving the shared bookmarks.
    commit_record :: proc(t:^testing.T,s:^store.Store,org:Org_Id,repo:Repo_Id,by:^Identity,bookmarks:[]Bookmark_Ref,seq:u64) -> store.Hash {
        r:=Repo_Refs{org=org,repo=repo,seq=seq,signer=by.key,time=i64(seq),bookmarks=bookmarks}
        bytes,e:=repo_refs_encode(&r,by,context.temp_allocator)
        testing.expect_value(t,e,Error.None)
        address,_:=object_put(s,.Repo_Refs,bytes)
        return address
    }
    Commit_Case :: struct {name:string,by:^Identity,told:Key,repo:Repo_Id,bookmarks:[]Bookmark_Ref,seq:u64,changed:bool,error:Error}
    commit_cases:=[]Commit_Case{
        {"a writer's commit",&cal,cal.key,{0=1},{{COMMIT_BOOKMARK,{0=3}}},2,true,.None},
        {"an older one of the same device",&cal,cal.key,{0=1},{{COMMIT_BOOKMARK,{0=4}}},1,false,.None},
        {"a reader's commit",&eve,eve.key,{0=1},{{COMMIT_BOOKMARK,{0=4}}},1,false,.Unauthorized},
        {"a stranger's commit",&stranger,stranger.key,{0=1},{{COMMIT_BOOKMARK,{0=4}}},1,false,.Unauthorized},
        {"told as another device",&cal,ana.key,{0=1},{{COMMIT_BOOKMARK,{0=4}}},3,false,.Invalid_Argument},
        {"two bookmarks",&cal,cal.key,{0=1},{{COMMIT_BOOKMARK,{0=4}},{"main",{0=4}}},3,false,.Invalid_Argument},
        {"a bookmark not named commit",&cal,cal.key,{0=1},{{"main",{0=4}}},3,false,.Invalid_Argument},
        {"a repository the org lacks",&cal,cal.key,{0=9},{{COMMIT_BOOKMARK,{0=4}}},3,false,.Invalid_Argument},
    }
    for c in commit_cases {
        address:=commit_record(t,&peer,now.id,c.repo,c.by,c.bookmarks,c.seq)
        copy_object(t,&peer,&s,address)
        changed,ce:=commit_accept(&s,&now,commit_tell_id(c.repo,c.told),address)
        testing.expectf(t,changed==c.changed && ce==c.error,"%s: %v %v",c.name,changed,ce)
    }
    heads:=make([dynamic]Commit_Head,context.temp_allocator)
    testing.expect_value(t,commits_list(&s,now.id,{0=1},&heads),Error.None)
    testing.expectf(t,len(heads)==1 && heads[0].key==cal.key && heads[0].target==Revision{0=3},"one commit holds, the writer's newest: %v",heads)
    _,main_after,_:=repo_refs_head(&s,now.id,{0=1},context.temp_allocator)
    testing.expect(t,main_after==two,"a commit moves no shared bookmark")
    _,se:=commit_share(&s,&now,{0=1},&eve,{0=5},8)
    testing.expect_value(t,se,Error.Unauthorized)
}

@(private="file")
org_encode_signed :: proc(t:^testing.T,o:^Org,by:^Identity) -> []u8 {
    o.signer=by.key
    bytes,e:=org_encode(o,by,context.temp_allocator)
    testing.expect_value(t,e,Error.None)
    return bytes
}

@(private="file")
copy_object :: proc(t:^testing.T,from,into:^store.Store,address:store.Hash) {
    o,e:=store.object_open(from,address)
    if !testing.expect_value(t,e,store.Error.None) {return}
    defer store.object_close(&o)
    bytes:=make([]u8,int(store.object_size(&o)),context.temp_allocator)
    store.object_read(&o,0,bytes)
    p,_:=store.put_begin(into)
    store.put_write(&p,bytes)
    store.put_finish(&p,store.object_meta(&o))
    store.commit(into)
}

// The shared bookmarks a member told settle only once this store took them:
// a newer record here that its puller has not taken yet still waits, so an
// update right after it never reads the main it held before.
@(test)
shared_bookmarks_settle_once_what_a_member_told_is_taken :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-refs-settle")
    if folder=="" {return}
    mac:Machine
    if !machine_open(t,&mac,folder,"Ana") {return}
    defer machine_close(&mac)
    org,_:=vcs_org(t,&mac)
    repo:=random_id(Repo_Id)
    testing.expect_value(t,team_repo_set(&mac.team,org,{id=repo,name="game"}),Error.None)
    s,_:=team_store(&mac.team,org)
    o,_,_:=org_effective_head(s,org,context.temp_allocator)
    older,_:=repo_refs_publish(s,&o,repo,&mac.team.identity,{{"main",{0=1}}},1)
    held,_:=repo_refs_publish(s,&o,repo,&mac.team.identity,{{"main",{0=2}}},2)
    fetched,se:=repo_refs_sign(s,&o,repo,&mac.team.identity,{{"main",{0=3}}},3)
    testing.expect_value(t,se,Error.None)
    absent:store.Hash
    crypto.rand_bytes(absent[:])
    // The agent's member is this machine's own key: no other member to wait for.
    a:Agent
    a.team=mac.team
    a.peers=make([dynamic]^Peer,context.temp_allocator)
    conn:=Conn{peer=mac.team.identity.key}
    peer:=Peer{agent=&a,conn=&conn,phase=.Live,told=make(map[Tell_Key]store.Hash,allocator=context.temp_allocator)}
    append(&a.peers,&peer)
    repo_key:=Tell_Key{kind=.Repo,org=org}
    copy(repo_key.id[:16],repo[:])
    Case :: struct {name:string,org_told,repo_told:bool,address:store.Hash,settled:bool}
    cases:=[]Case{
        {"a member that told nothing yet",false,false,{},false},
        {"a member that holds no bookmarks of the repository",true,false,{},true},
        {"the record held here",true,true,held,true},
        {"an older record",true,true,older,true},
        {"a newer record here and not taken yet",true,true,fetched,false},
        {"a record not here yet",true,true,absent,false},
    }
    for c in cases {
        clear(&peer.told)
        if c.org_told {peer.told[{kind=.Org,org=org}]={0=1}}
        if c.repo_told {peer.told[repo_key]=c.address}
        settled:=agent_refs_settle(&a,org,repo,60*time.Millisecond)
        testing.expectf(t,settled==c.settled,"%s: settled %v",c.name,settled)
    }
}

// A closure is whole only when every chunk of every object is here: a file
// whose root arrived and part of whose chunks did not is missing, so a pull
// cut midway never reads as complete.
@(test)
a_closure_is_whole_only_when_every_chunk_is_here :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-closure-whole")
    if folder=="" {return}
    a,e:=store.open(strings.concatenate({folder,"/a"},context.temp_allocator))
    if !testing.expect_value(t,e,store.Error.None) {return}
    defer store.close(&a)
    b,be:=store.open(strings.concatenate({folder,"/b"},context.temp_allocator))
    if !testing.expect_value(t,be,store.Error.None) {return}
    defer store.close(&b)
    big:=make([]u8,4*store.CHUNK_MAX,context.temp_allocator)
    for &x in big {x=u8(rand.uint32())}
    identity:=identity_make()
    revision:=change_of(t,&a,&identity,{{"big.bin",string(big)},{"small.txt","hello"}})
    // Every chunk a holds, and which of them are leaves of big.bin.
    chunks:=make([dynamic]store.Hash,context.temp_allocator)
    present,missing:=make([dynamic]store.Hash,context.temp_allocator),make([dynamic]store.Hash,context.temp_allocator)
    closure_walk(&a,{revision},&present,&missing)
    testing.expect(t,len(missing)==0 && len(present)>=4,"a holds its own closure whole")
    buffer:=scratch_make()
    leaves:=0
    for o in present {
        stack:=make([dynamic]store.Hash,context.temp_allocator)
        append(&stack,o)
        for len(stack)>0 {
            x:=pop(&stack)
            append(&chunks,x)
            bytes,_:=store.chunk_read(&a,x,buffer)
            n,ne:=store.node_parse(bytes)
            if ne!=.None {continue}
            for entry in n.entries {
                if n.level>0 {append(&stack,entry.address)} else {
                    append(&chunks,entry.address)
                    if entry.size>1000 {leaves+=1}
                }
            }
        }
    }
    testing.expect(t,leaves>=2,"big.bin is several chunks")
    // b takes every chunk but one leaf of big.bin.
    skipped:=false
    for x in chunks {
        bytes,_:=store.chunk_read(&a,x,buffer)
        if !skipped && len(bytes)>1000 {
            if _,ne:=store.node_parse(bytes);ne!=.None {
                skipped=true
                continue
            }
        }
        store.chunk_put(&b,x,bytes)
    }
    store.commit(&b)
    clear(&present)
    clear(&missing)
    closure_walk(&b,{revision},&present,&missing)
    testing.expect(t,len(missing)==1,"the file with a chunk short is missing, though its root is here")
    for x in chunks {
        bytes,_:=store.chunk_read(&a,x,buffer)
        store.chunk_put(&b,x,bytes)
    }
    store.commit(&b)
    clear(&missing)
    closure_walk(&b,{revision},nil,&missing)
    testing.expect(t,len(missing)==0,"whole once every chunk came")
}

// Two machines pair by a one-time invite over TCP and sync a repository: the
// invited one is a member with the invite's role, pulls the shared bookmarks
// and every object they reach, and a second use of the invite and a device of
// no org get nothing.
@(test)
two_machines_pair_by_invite_and_sync_over_tcp :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-pair-sync")
    if folder=="" {return}
    mac,pc,stranger:Machine
    if !machine_open(t,&mac,folder,"Ana") || !machine_open(t,&pc,folder,"Ben") || !machine_open(t,&stranger,folder,"Eve") {return}
    defer machine_close(&mac)
    defer machine_close(&pc)
    defer machine_close(&stranger)
    org,oe:=team_org_create(&mac.team,"studio")
    testing.expect_value(t,oe,Error.None)
    repo:=random_id(Repo_Id)
    testing.expect_value(t,team_repo_set(&mac.team,org,{id=repo,name="game"}),Error.None)
    files:=make([dynamic][2]string,context.temp_allocator)
    for k in 0..<40 {append(&files,[2]string{fmt.tprintf("assets/file%02d.txt",k),strings.repeat(fmt.tprintf("line %d\n",k),2000+k,context.temp_allocator)})}
    revision:=change_of(t,&mac.s,&mac.team.identity,files[:])
    testing.expect_value(t,team_publish(&mac.team,org,repo,{{"main",revision}}),Error.None)
    if !machine_start(t,&mac,0) || !machine_start(t,&pc,-1) || !machine_start(t,&stranger,-1) {return}
    address:=fmt.tprintf("127.0.0.1:%d",agent_port(&mac.agent))
    text,ie:=team_invite(&mac.team,org,.Writer,"",{address},context.temp_allocator)
    if !testing.expect_value(t,ie,Error.None) {return}
    why:string
    joined,je:=agent_join(&pc.agent,text,&why)
    if !testing.expectf(t,je==.None && joined==org,"the invite joins: %v %s",je,why) {return}
    o,_,_:=team_org(&pc.team,org)
    role,member:=org_role(&o,pc.team.identity.key)
    testing.expect(t,member && role==.Writer && o.members[org_member(&o,pc.team.identity.key)].name=="Ben","the joined device is a writer under its own name")
    // A link makes the repository one this machine keeps: its objects come whole.
    testing.expect_value(t,team_link(&pc.team,{local=random_id(Repo_Id),org=org,repo=repo}),Error.None)
    agent_changed(&pc.agent)
    Wait :: struct {s:^store.Store,revision:Revision}
    w:=Wait{&pc.s,revision}
    whole:=until(20,&w,proc(data:rawptr) -> bool {
        w:=(^Wait)(data)
        missing:=make([dynamic]store.Hash,context.temp_allocator)
        if !object_present(w.s,w.revision) {return false}
        closure_walk(w.s,{w.revision},nil,&missing)
        return len(missing)==0
    })
    testing.expect(t,whole,"the pulled repository is whole")
    refs,_,re:=repo_refs_head(&pc.s,org,repo,context.temp_allocator)
    testing.expect(t,re==.None && len(refs.bookmarks)==1 && refs.bookmarks[0].target==revision,"the shared bookmarks came")
    // The pass that brought the objects says the pull is whole as it ends.
    Pulled :: struct {a:^Agent}
    pulled:=Pulled{&pc.agent}
    until(5,&pulled,proc(data:rawptr) -> bool {
        pulls:=make([dynamic]Pull,context.temp_allocator)
        agent_pulls((^Pulled)(data).a,&pulls)
        return len(pulls)==1 && pulls[0].whole
    })
    pulls:=make([dynamic]Pull,context.temp_allocator)
    agent_pulls(&pc.agent,&pulls)
    testing.expect(t,len(pulls)==1 && pulls[0].whole && pulls[0].chunks>0 && pulls[0].bytes>0,"the pull says how far it is")
    // Each end counts the repository's transfer, by peer, as it moved.
    Seen :: struct {a:^Agent,direction:Transfer_Direction,peer:string,bytes:i64}
    for x in ([]Seen{{&pc.agent,.Download,"Ana (Ana-laptop)",pulls[0].bytes},{&mac.agent,.Upload,"Ben (Ben-laptop)",pulls[0].bytes}}) {
        list:=make([dynamic]Transfer,context.temp_allocator)
        agent_transfers(x.a,&list,context.temp_allocator)
        found:=false
        for y in list {
            if y.direction!=x.direction || y.kind!=.Project {continue}
            found=y.repo==repo && y.label=="game" && y.peer_name==x.peer && y.bytes>=x.bytes && y.chunks>0 && y.bytes_per_second>0
        }
        testing.expectf(t,found,"%v of game with %s, %d bytes: %v",x.direction,x.peer,x.bytes,list[:])
    }
    // The invite is used: a second device gets nothing with it.
    _,se:=agent_join(&stranger.agent,text)
    testing.expect(t,se==.Expired || se==.Unreachable || se==.Unauthorized,"a used invite admits nobody")
    _,_,sh:=team_org(&stranger.team,org)
    testing.expect_value(t,sh,Error.Missing)
}

// A transfer's speed is what moved over its last window, and falls to zero as it goes quiet;
// one quiet for TRANSFER_KEEP leaves the list. A drain waits while a peer keeps asking, and
// not at all without a connected peer.
@(test)
a_transfer_measures_its_window_and_leaves_once_quiet :: proc(t:^testing.T) {
    a:Agent
    now:=transfer_now()
    x:=&a.transfers[0]
    x^={used=true,direction=.Upload,root={kind=.Ddc},started=now-2*i64(time.Second),last=now,bucket=now/i64(TRANSFER_BUCKET)}
    x.label_length=copy(x.label[:],"DDC")
    x.peer_name_length=copy(x.peer_name[:],"cloud (node)")
    // 1 MB in each bucket of the window: 4 MB a second.
    for &b in x.window {b=1_000_000}
    x.bytes=8_000_000
    list:=make([dynamic]Transfer,context.temp_allocator)
    agent_transfers(&a,&list,context.temp_allocator)
    if !testing.expect_value(t,len(list),1) {return}
    y:=list[0]
    testing.expectf(t,y.active && y.label=="DDC" && y.peer_name=="cloud (node)" && y.bytes==8_000_000,"%v",y)
    testing.expectf(t,y.bytes_per_second>3_900_000 && y.bytes_per_second<4_600_000,"4 MB/s over the window: %f",y.bytes_per_second)
    // Quiet for longer than the window: listed, at no speed.
    x.last=now-3*i64(time.Second)
    x.bucket-=3*i64(time.Second/TRANSFER_BUCKET)
    clear(&list)
    agent_transfers(&a,&list,context.temp_allocator)
    testing.expectf(t,len(list)==1 && !list[0].active && list[0].bytes_per_second==0,"%v",list[:])
    // Quiet for TRANSFER_KEEP: gone, and its place is free.
    x.last=now-i64(TRANSFER_KEEP)-1
    clear(&list)
    agent_transfers(&a,&list,context.temp_allocator)
    testing.expect(t,len(list)==0 && !a.transfers[0].used,"a quiet transfer leaves the list")

    started:=time.tick_now()
    sync.atomic_store(&a.asked,transfer_now())
    agent_drain(&a,time.Second,10*time.Second)
    testing.expect(t,time.tick_since(started)<500*time.Millisecond,"no peer: no wait")

    folder:=base.test_folder(t,"kai-drain")
    if folder=="" {return}
    mac,pc:Machine
    if !machine_open(t,&mac,folder,"Ana") || !machine_open(t,&pc,folder,"Ben") {return}
    defer machine_close(&mac)
    defer machine_close(&pc)
    org,_:=team_org_create(&mac.team,"studio")
    if !machine_start(t,&mac,0) || !machine_start(t,&pc,-1) {return}
    text,_:=team_invite(&mac.team,org,.Node,"",{fmt.tprintf("127.0.0.1:%d",agent_port(&mac.agent))},context.temp_allocator)
    why:string
    if _,e:=agent_join(&pc.agent,text,&why);!testing.expectf(t,e==.None,"join: %s",why) {return}
    started=time.tick_now()
    sync.atomic_store(&pc.agent.asked,transfer_now())
    agent_drain(&pc.agent,300*time.Millisecond,10*time.Second)
    waited:=time.tick_since(started)
    testing.expectf(t,waited>=300*time.Millisecond && waited<5*time.Second,"a connected agent drains until it is asked nothing: %v",waited)
}

// The throughput of a pull over loopback: KAI_BENCH_MB megabytes (16 unless
// set) of incompressible bytes in 1000 files, pulled by a second machine.
// Prints the seconds and MB/s.
@(test)
a_pull_over_loopback_runs_at_tcp_speed :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-bench")
    if folder=="" {return}
    megabytes:=16
    if text,ok:=os.lookup_env("KAI_BENCH_MB",context.temp_allocator);ok {megabytes,_=strconv.parse_int(text)}
    a,b:Machine
    if !machine_open(t,&a,folder,"Ana") || !machine_open(t,&b,folder,"Ben") {return}
    defer machine_close(&a)
    defer machine_close(&b)
    org,_:=team_org_create(&a.team,"studio")
    repo:=random_id(Repo_Id)
    team_repo_set(&a.team,org,{id=repo,name="game"})
    total:=megabytes<<20
    files:=make([dynamic][2]string,context.temp_allocator)
    for k in 0..<1000 {
        size:=total/1000
        bytes:=make([]u8,size)
        for &x in bytes {x=u8(rand.uint32())}
        append(&files,[2]string{fmt.tprintf("data/%04d.bin",k),string(bytes)})
    }
    revision:=change_of(t,&a.s,&a.team.identity,files[:])
    for f in files {delete(f[1])}
    team_publish(&a.team,org,repo,{{"main",revision}})
    if !machine_start(t,&a,0) || !machine_start(t,&b,-1) {return}
    text,_:=team_invite(&a.team,org,.Reader,"",{fmt.tprintf("127.0.0.1:%d",agent_port(&a.agent))},context.temp_allocator)
    if _,je:=agent_join(&b.agent,text);!testing.expect_value(t,je,Error.None) {return}
    started:=time.tick_now()
    team_link(&b.team,{local=random_id(Repo_Id),org=org,repo=repo})
    agent_changed(&b.agent)
    whole:=until(600,&b.agent,proc(data:rawptr) -> bool {
        pulls:=make([dynamic]Pull,context.temp_allocator)
        agent_pulls((^Agent)(data),&pulls)
        return len(pulls)==1 && pulls[0].whole
    })
    seconds:=time.duration_seconds(time.tick_since(started))
    testing.expect(t,whole,"the pull ends whole")
    missing:=make([dynamic]store.Hash,context.temp_allocator)
    closure_walk(&b.s,{revision},nil,&missing)
    testing.expect(t,len(missing)==0,"every object is here")
    fmt.printfln("a_pull_over_loopback_runs_at_tcp_speed: %d MB in 1000 files in %.3f s, %.1f MB/s",megabytes,seconds,f64(megabytes)/seconds)
}

// A server whose record of the org is a version behind (a machine joined
// while it was off and the admin is off now) takes the newer record from the
// machine that dials it, and then serves it: the newcomer pulls the
// repository from the server alone.
@(test)
a_server_a_version_behind_learns_the_newcomer_from_it :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-behind")
    if folder=="" {return}
    mac,server,laptop:Machine
    if !machine_open(t,&mac,folder,"Ana") || !machine_open(t,&server,folder,"cloud") || !machine_open(t,&laptop,folder,"Cal") {return}
    defer machine_close(&mac)
    defer machine_close(&server)
    defer machine_close(&laptop)
    org,_:=vcs_org(t,&mac)
    repo:=random_id(Repo_Id)
    team_repo_set(&mac.team,org,{id=repo,name="game"})
    revision:=change_of(t,&mac.s,&mac.team.identity,{{"a.txt","the first version\n"}})
    team_publish(&mac.team,org,repo,{{"main",revision}})
    if !machine_start(t,&mac,0) || !machine_start(t,&server,0,node=true) || !machine_start(t,&laptop,-1) {return}
    mac_address:=fmt.tprintf("127.0.0.1:%d",agent_port(&mac.agent))
    node,_:=team_invite(&mac.team,org,.Node,"",{mac_address},context.temp_allocator)
    if _,e:=agent_join(&server.agent,node);!testing.expect_value(t,e,Error.None) {return}
    Whole :: struct {s:^store.Store,revision:Revision}
    w:=Whole{&server.s,revision}
    whole :: proc(data:rawptr) -> bool {
        w:=(^Whole)(data)
        missing:=make([dynamic]store.Hash,context.temp_allocator)
        if !object_present(w.s,w.revision) {return false}
        closure_walk(w.s,{w.revision},nil,&missing)
        return len(missing)==0
    }
    if !testing.expect(t,until(20,&w,whole),"the server keeps the repository") {return}
    // The server goes off; the laptop joins through the mac, which then goes off too.
    server_port:=agent_port(&server.agent)
    agent_stop(&server.agent)
    server.running=false
    invite,_:=team_invite(&mac.team,org,.Writer,"",{mac_address},context.temp_allocator)
    if _,e:=agent_join(&laptop.agent,invite);!testing.expect_value(t,e,Error.None) {return}
    agent_stop(&mac.agent)
    mac.running=false
    held,_,_:=team_org(&server.team,org)
    testing.expect(t,org_member(&held,laptop.team.identity.key)<0,"the server does not know the laptop yet")
    if !testing.expect_value(t,agent_start(&server.agent,&server.team,{port=server_port,host="127.0.0.1",node=true}),Error.None) {return}
    server.running=true
    team_link(&laptop.team,{local=random_id(Repo_Id),org=org,repo=repo})
    agent_changed(&laptop.agent)
    at:=Whole{&laptop.s,revision}
    testing.expect(t,until(30,&at,whole),"the laptop pulls from the server alone")
}

@(private="file")
vcs_org :: proc(t:^testing.T,m:^Machine) -> (Org_Id,Error) {
    id,e:=team_org_create(&m.team,"studio")
    testing.expect_value(t,e,Error.None)
    return id,e
}

// A web sign-in goes to the org's server alone: a member's machine at the
// address given proves another key, so the password never reaches it.
@(test)
a_web_sign_in_reaches_only_the_orgs_server :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-web-login")
    if folder=="" {return}
    mac,server,writer:Machine
    if !machine_open(t,&mac,folder,"Ana") || !machine_open(t,&server,folder,"cloud") || !machine_open(t,&writer,folder,"Eve") {return}
    defer machine_close(&mac)
    defer machine_close(&server)
    defer machine_close(&writer)
    org,_:=vcs_org(t,&mac)
    Heard :: struct {passwords:int}
    heard:Heard
    listen :: proc(data:rawptr,key:Key,name,password:string) -> bool {
        (^Heard)(data).passwords+=1
        return true
    }
    if !machine_start(t,&mac,0) {return}
    server.running=testing.expect_value(t,agent_start(&server.agent,&server.team,{port=0,host="127.0.0.1",node=true,public="127.0.0.1:1",web_login=listen,web_data=&heard}),Error.None)
    writer.running=testing.expect_value(t,agent_start(&writer.agent,&writer.team,{port=0,host="127.0.0.1",web_login=listen,web_data=&heard}),Error.None)
    if !server.running || !writer.running {return}
    mac_address:=fmt.tprintf("127.0.0.1:%d",agent_port(&mac.agent))
    node,_:=team_invite(&mac.team,org,.Node,"",{mac_address},context.temp_allocator)
    if _,e:=agent_join(&server.agent,node);!testing.expect_value(t,e,Error.None) {return}
    invite,_:=team_invite(&mac.team,org,.Writer,"",{mac_address},context.temp_allocator)
    if _,e:=agent_join(&writer.agent,invite);!testing.expect_value(t,e,Error.None) {return}
    writer_address:=fmt.tprintf("127.0.0.1:%d",agent_port(&writer.agent))
    e:=agent_web_login(&mac.agent,writer_address,"ana","a long password")
    testing.expect_value(t,e,Error.Unauthorized)
    testing.expect_value(t,heard.passwords,0)
    server_address:=fmt.tprintf("127.0.0.1:%d",agent_port(&server.agent))
    testing.expect_value(t,agent_web_login(&mac.agent,server_address,"ana","a long password"),Error.None)
    testing.expect_value(t,heard.passwords,1)
}

// A handshake that fails leaves the accepted socket open and its caller's:
// it is closed once, by whoever accepted it.
@(test)
a_failed_handshake_leaves_the_accepted_socket_to_its_caller :: proc(t:^testing.T) {
    listener,le:=net.listen_tcp({net.IP4_Loopback,0})
    if !testing.expect(t,le==nil,"listens") {return}
    defer net.close(listener)
    bound,_:=net.bound_endpoint(listener)
    client,ce:=net.dial_tcp_from_address_and_port(net.IP4_Loopback,bound.port)
    if !testing.expect(t,ce==nil,"dials") {return}
    defer net.close(client)
    socket,remote,ae:=net.accept_tcp(listener)
    if !testing.expect(t,ae==nil,"accepts") {return}
    garbage:[NOISE_MSG1]u8
    net.send_tcp(client,garbage[:])
    net.shutdown(client,.Send)
    c,e:=conn_accept(socket,remote,identity_make())
    testing.expect(t,c==nil && e==.Unauthorized,"the handshake fails")
    testing.expect(t,net.set_option(socket,.TCP_Nodelay,true)==nil,"the socket is still open")
    net.close(socket)
}

// An agent that stops while a dial to an address that never answers runs
// returns at once, and that dial ends before it does.
@(test)
an_agent_stops_while_a_dial_hangs :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-stop-dial")
    if folder=="" {return}
    m:Machine
    if !machine_open(t,&m,folder,"Ana") {return}
    defer machine_close(&m)
    // A documentation address (TEST-NET-1): nothing answers it.
    m.running=testing.expect_value(t,agent_start(&m.agent,&m.team,{port=-1,peers={"192.0.2.1:7350"}}),Error.None)
    if !m.running {return}
    Dialing :: struct {a:^Agent}
    d:=Dialing{&m.agent}
    testing.expect(t,until(5,&d,proc(data:rawptr) -> bool {
        a:=(^Dialing)(data).a
        sync.mutex_lock(&a.lock)
        defer sync.mutex_unlock(&a.lock)
        return agent_dials_running(a)
    }),"the dial runs")
    // A sync asked while it runs begins no second dial of that address.
    throttle:=options_key("192.0.2.1:7350")
    sync.mutex_lock(&m.agent.lock)
    first:=m.agent.dialing[throttle]
    sync.mutex_unlock(&m.agent.lock)
    agent_sync_now(&m.agent)
    time.sleep(300*time.Millisecond)
    sync.mutex_lock(&m.agent.lock)
    now:=m.agent.dialing[throttle]
    sync.mutex_unlock(&m.agent.lock)
    testing.expectf(t,now.phase==.Running && now.began==first.began,"the running dial stays the one: %v, then %v",first,now)
    started:=time.tick_now()
    agent_stop(&m.agent)
    m.running=false
    testing.expectf(t,time.tick_since(started)<time.Second,"the agent stops in %v",time.tick_since(started))
}

// A peer that asks and never reads is cut off once what it asked passes
// REQUESTS_BYTES_MAX, instead of growing what the agent holds for it.
@(test)
a_peer_that_asks_and_never_reads_is_cut_off :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-requests")
    if folder=="" {return}
    mac,pc:Machine
    if !machine_open(t,&mac,folder,"Ana") || !machine_open(t,&pc,folder,"Ben") {return}
    defer machine_close(&mac)
    defer machine_close(&pc)
    org,_:=vcs_org(t,&mac)
    if !machine_start(t,&mac,0) || !machine_start(t,&pc,-1) {return}
    address:=fmt.tprintf("127.0.0.1:%d",agent_port(&mac.agent))
    invite,_:=team_invite(&mac.team,org,.Reader,"",{address},context.temp_allocator)
    if _,e:=agent_join(&pc.agent,invite);!testing.expect_value(t,e,Error.None) {return}
    c,e:=conn_dial(address,pc.team.identity,mac.team.identity.key)
    if !testing.expect_value(t,e,Error.None) {return}
    defer conn_free(c)
    hello_send(c,"Ben")
    head:=transmute([2]u8)u16le(WANT_MAX)
    wants:=make([]store.Hash,WANT_MAX,context.temp_allocator)
    for &w in wants {crypto.rand_bytes(w[:])}
    o,repo:=org,Repo_Id{}
    sent:=0
    for sent<400 && conn_send(c,.Want,o[:],{u8(Transfer_Kind.Sync)},repo[:],head[:],slice.to_bytes(wants)) {sent+=1}
    // What it was sent, then the end: never an answer to each want.
    buffer:=make([]u8,FRAME_MAX+NOISE_TAG,context.temp_allocator)
    net.set_option(c.socket,.Receive_Timeout,10*time.Second)
    lacks:=0
    for {
        kind,_,ok:=conn_receive(c,buffer)
        if !ok {break}
        if kind==.Lack {lacks+=1}
    }
    testing.expectf(t,lacks<sent,"the agent cut the connection: %d wants, %d answered",sent,lacks)
}

// What a peer's wants are for is what each says: a want of one repository's files between wants
// of derived data counts only itself as the repository's, and a want whose kind or repository does
// not parse ends the connection before anything is served.
@(test)
each_want_counts_in_what_it_says_it_is_for :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-want-root")
    if folder=="" {return}
    mac,pc:Machine
    if !machine_open(t,&mac,folder,"Ana") || !machine_open(t,&pc,folder,"Ben") {return}
    defer machine_close(&mac)
    defer machine_close(&pc)
    org,_:=vcs_org(t,&mac)
    if !machine_start(t,&mac,0) || !machine_start(t,&pc,-1) {return}
    address:=fmt.tprintf("127.0.0.1:%d",agent_port(&mac.agent))
    invite,_:=team_invite(&mac.team,org,.Reader,"",{address},context.temp_allocator)
    if _,e:=agent_join(&pc.agent,invite);!testing.expect_value(t,e,Error.None) {return}
    agent_stop(&pc.agent)
    pc.running=false
    s,se:=team_store(&mac.team,org)
    if !testing.expect_value(t,se,Error.None) {return}
    Want :: struct {kind:u8,repo:Repo_Id,size:int}
    repo:=random_id(Repo_Id)
    wants:=[]Want{{u8(Transfer_Kind.Ddc),{},3000},{u8(Transfer_Kind.Project),repo,1000},{u8(Transfer_Kind.Ddc),{},5000},{u8(Transfer_Kind.Ddc),{},7000}}
    addresses:=make([]store.Hash,len(wants),context.temp_allocator)
    for w,k in wants {
        bytes:=make([]u8,w.size,context.temp_allocator)
        for &b,i in bytes {b=u8(k*31+i)}
        addresses[k]=store.address_of_bytes(bytes)
        testing.expect_value(t,store.chunk_put(s,addresses[k],bytes),store.Error.None)
    }
    store.commit(s)
    buffer:=make([]u8,FRAME_MAX+NOISE_TAG,context.temp_allocator)
    want_send :: proc(c:^Conn,org:Org_Id,kind:u8,repo:Repo_Id,address:store.Hash) -> bool {
        o,r,a:=org,repo,address
        return conn_send(c,.Want,o[:],{kind},r[:],{1,0},a[:])
    }
    c,ce:=conn_dial(address,pc.team.identity,mac.team.identity.key)
    if !testing.expect_value(t,ce,Error.None) {return}
    hello_send(c,"Ben")
    net.set_option(c.socket,.Receive_Timeout,10*time.Second)
    // Each want is answered before the next goes, so the agent serves them in this order.
    for w,k in wants {
        if !testing.expect(t,want_send(c,org,w.kind,w.repo,addresses[k]),"the want goes") {break}
        answered:=false
        for !answered {
            kind,_,ok:=conn_receive(c,buffer)
            if !ok {break}
            answered=kind==.Chunks
        }
        testing.expectf(t,answered,"want %d is answered",k)
    }
    // The agent counts a want after its chunks go: one it lacks, answered only once the last
    // is counted, orders the read below after it.
    lacked:=false
    if want_send(c,org,u8(Transfer_Kind.Sync),{},random_id(store.Hash)) {
        for !lacked {
            kind,_,ok:=conn_receive(c,buffer)
            if !ok {break}
            lacked=kind==.Lack
        }
    }
    testing.expect(t,lacked,"a want of what the agent lacks is answered")
    conn_free(c)
    list:=make([dynamic]Transfer,context.temp_allocator)
    agent_transfers(&mac.agent,&list,context.temp_allocator)
    ddc,project:i64
    for x in list {
        if x.direction!=.Upload {continue}
        #partial switch x.kind {
        case .Ddc: ddc+=x.bytes
        case .Project:
            testing.expect(t,x.repo==repo,"the repository the want named")
            project+=x.bytes
        }
    }
    testing.expect_value(t,ddc,i64(3000+5000+7000))
    testing.expect_value(t,project,i64(1000))

    // Hostile wants: each ends its connection unanswered, well before the read gives up.
    ends_unanswered :: proc(c:^Conn,buffer:[]u8) -> bool {
        net.set_option(c.socket,.Receive_Timeout,10*time.Second)
        started:=time.tick_now()
        for {
            kind,_,ok:=conn_receive(c,buffer)
            if !ok {return time.tick_since(started)<5*time.Second}
            if kind==.Chunks {return false}
        }
    }
    Bad :: struct {kind:u8,repo:Repo_Id,why:string}
    for bad in ([]Bad{
        {u8(max(Transfer_Kind))+1,{},"an unknown kind"},
        {255,{},"an unknown kind"},
        {u8(Transfer_Kind.Project),{},"a project want without its repository"},
        {u8(Transfer_Kind.Ddc),repo,"a derived data want with a repository"},
        {u8(Transfer_Kind.Sync),repo,"a sync want with a repository"},
    }) {
        c,ce:=conn_dial(address,pc.team.identity,mac.team.identity.key)
        if !testing.expect_value(t,ce,Error.None) {return}
        hello_send(c,"Ben")
        want_send(c,org,bad.kind,bad.repo,addresses[0])
        testing.expectf(t,ends_unanswered(c,buffer),"%s ends the connection unanswered",bad.why)
        conn_free(c)
    }
    // A want cut short, before or after its kind, or with bytes past its addresses ends it too.
    o,none:=org,Repo_Id{}
    kind,one:=[1]u8{u8(Transfer_Kind.Ddc)},[2]u8{1,0}
    past:[size_of(store.Hash)+1]u8
    copy(past[:],addresses[0][:])
    Raw :: struct {parts:[][]u8,why:string}
    for raw in ([]Raw{
        {[][]u8{o[:8]},"a want shorter than its org"},
        {[][]u8{o[:],kind[:],none[:3]},"a want cut after its kind"},
        {[][]u8{o[:],kind[:],none[:],one[:]},"a want cut before its address"},
        {[][]u8{o[:],kind[:],none[:],one[:],past[:]},"a want with a byte past its address"},
    }) {
        c,ce:=conn_dial(address,pc.team.identity,mac.team.identity.key)
        if !testing.expect_value(t,ce,Error.None) {return}
        hello_send(c,"Ben")
        conn_send(c,.Want,..raw.parts)
        testing.expectf(t,ends_unanswered(c,buffer),"%s ends the connection",raw.why)
        conn_free(c)
    }
}

// A server takes an org's registration only once its whole chain holds in memory, each record
// naming the one before: a chain signed right but linked wrong leaves no tenant, opened or on
// disk, and the same chain linked right registers.
@(test)
a_broken_org_chain_makes_no_tenant :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-org-register")
    if folder=="" {return}
    tn:Tenants
    if !testing.expect_value(t,tenants_init(&tn,strings.concatenate({folder,"/tenants"},context.temp_allocator)),Error.None) {return}
    defer tenants_destroy(&tn)
    mac,srv:Machine
    if !machine_open(t,&mac,folder,"Ana") || !machine_open(t,&srv,folder,"cloud") {return}
    defer machine_close(&mac)
    defer machine_close(&srv)
    srv.team.tenants=&tn
    srv.running=testing.expect_value(t,agent_start(&srv.agent,&srv.team,{port=0,host="127.0.0.1",node=true,max_orgs=2}),Error.None)
    if !srv.running {return}
    org,_:=vcs_org(t,&mac)
    first,first_address,he:=org_head(&mac.s,org,context.temp_allocator)
    if !testing.expect_value(t,he,Error.None) {return}
    first_bytes,ge:=object_get(&mac.s,first_address,.Org,context.temp_allocator)
    if !testing.expect_value(t,ge,Error.None) {return}
    address:=fmt.tprintf("127.0.0.1:%d",agent_port(&srv.agent))
    register :: proc(t:^testing.T,address:string,mac,srv:^Machine,org:Org_Id,first:Org,first_bytes:[]u8,prev:store.Hash) -> (Msg,string) {
        next:=first
        members:=make([dynamic]Member,context.temp_allocator)
        append(&members,..first.members)
        append(&members,Member{key=srv.team.identity.key,role=.Node,name="cloud",device="cloud-laptop",address="127.0.0.1:1"})
        slice.sort_by(members[:],proc(a,b:Member) -> bool {return key_less(a.key,b.key)})
        next.version,next.prev,next.members,next.time=2,prev,members[:],first.time+1
        bytes,e:=org_encode(&next,&mac.team.identity,context.temp_allocator)
        if !testing.expect_value(t,e,Error.None) {return .None,""}
        body:=make([dynamic]u8,context.temp_allocator)
        o:=org
        append(&body,..o[:])
        append(&body,2,0)
        for b in ([][]u8{first_bytes,bytes}) {
            n:=transmute([4]u8)u32le(len(b))
            append(&body,..n[:])
            append(&body,..b)
        }
        c,ce:=conn_dial(address,mac.team.identity,srv.team.identity.key)
        if !testing.expect_value(t,ce,Error.None) {return .None,""}
        defer conn_free(c)
        if !conn_send(c,.Org_Register,body[:]) {return .None,""}
        buffer:=make([]u8,FRAME_MAX+NOISE_TAG,context.temp_allocator)
        kind,reply,_:=conn_receive(c,buffer)
        return kind,strings.clone(string(reply),context.temp_allocator)
    }
    name:[32]u8
    tenant:=fmt.tprintf("%s/tenants/orgs/%s",folder,org_ref_name(org,&name))
    // Refused as it reads, before a store: not once a store took the chain.
    kind,why:=register(t,address,&mac,&srv,org,first,first_bytes,random_id(store.Hash))
    testing.expect_value(t,kind,Msg.Bye)
    testing.expect_value(t,why,"org record signatures do not hold")
    sync.mutex_lock(&tn.lock)
    opened:=len(tn.stores)
    sync.mutex_unlock(&tn.lock)
    testing.expect_value(t,opened,0)
    testing.expect(t,!os.exists(tenant),"a broken chain leaves no tenant folder")
    kind,why=register(t,address,&mac,&srv,org,first,first_bytes,first_address)
    testing.expectf(t,kind==.Welcome,"the chain linked right registers: %v %s",kind,why)
    held,_,oe:=team_org(&srv.team,org)
    testing.expect(t,oe==.None && held.version==2,"the chain linked right registers")
}

// What a joining machine names itself is checked before the invite is spent:
// a Join without a device name leaves the invite for a good one.
@(test)
a_bad_join_does_not_spend_the_invite :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-bad-join")
    if folder=="" {return}
    mac,pc:Machine
    if !machine_open(t,&mac,folder,"Ana") || !machine_open(t,&pc,folder,"Ben") {return}
    defer machine_close(&mac)
    defer machine_close(&pc)
    org,_:=vcs_org(t,&mac)
    if !machine_start(t,&mac,0) || !machine_start(t,&pc,-1) {return}
    address:=fmt.tprintf("127.0.0.1:%d",agent_port(&mac.agent))
    invite,_:=team_invite(&mac.team,org,.Writer,"",{address},context.temp_allocator)
    token,_:=invite_parse(invite,context.temp_allocator)
    c,e:=conn_dial(address,pc.team.identity,token.key,token.secret)
    if !testing.expect_value(t,e,Error.None) {return}
    hello_send(c,"Ben")
    body:=make([dynamic]u8,context.temp_allocator)
    append(&body,..o_bytes(&org))
    write_text(&body,"Ben")
    write_text(&body,"")
    write_text(&body,"")
    conn_send(c,.Join,body[:])
    buffer:=make([]u8,FRAME_MAX+NOISE_TAG,context.temp_allocator)
    net.set_option(c.socket,.Receive_Timeout,5*time.Second)
    for {
        kind,_,ok:=conn_receive(c,buffer)
        if !ok || kind==.Bye || kind==.Welcome {
            testing.expect(t,kind!=.Welcome,"a nameless device is not welcomed")
            break
        }
    }
    conn_free(c)
    why:string
    joined,je:=agent_join(&pc.agent,invite,&why)
    testing.expectf(t,je==.None && joined==org,"the invite still joins: %v %s",je,why)
}

@(private="file")
o_bytes :: proc(org:^Org_Id) -> []u8 {return org[:]}

// Says on c the Hello of an agent named name that listens nowhere and holds
// nothing: a connection's first message.
@(private="file")
hello_send :: proc(c:^Conn,name:string) -> bool {
    body:=make([dynamic]u8,context.temp_allocator)
    write_text(&body,name)
    write_text(&body,name)
    append(&body,0,0)
    instance:=transmute([8]u8)u64le(rand.uint64()|1)
    append(&body,..instance[:])
    append(&body,0,0)
    return conn_send(c,.Hello,body[:])
}

// What a machine takes from a peer is committed, and derived data is taken
// only whole: a set whose output is not all there sets no ref on a server,
// one whose output came does, and both those refs and the shared bookmarks a
// member that keeps nothing whole takes read from another handle of its store
// at once.
@(test)
what_a_server_takes_is_whole_and_committed :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-ddc-whole")
    if folder=="" {return}
    mac,server,pc:Machine
    if !machine_open(t,&mac,folder,"Ana") || !machine_open(t,&server,folder,"cloud") || !machine_open(t,&pc,folder,"Ben") {return}
    defer machine_close(&mac)
    defer machine_close(&server)
    defer machine_close(&pc)
    org,_:=vcs_org(t,&mac)
    if !machine_start(t,&mac,0) || !machine_start(t,&server,-1,node=true) || !machine_start(t,&pc,-1) {return}
    address:=fmt.tprintf("127.0.0.1:%d",agent_port(&mac.agent))
    node,_:=team_invite(&mac.team,org,.Node,"",{address},context.temp_allocator)
    if _,e:=agent_join(&server.agent,node);!testing.expect_value(t,e,Error.None) {return}
    reader,_:=team_invite(&mac.team,org,.Reader,"",{address},context.temp_allocator)
    if _,e:=agent_join(&pc.agent,reader);!testing.expect_value(t,e,Error.None) {return}
    // A set whose output names an object the mac does not have, and one whole.
    lacking,whole:store.Hash
    crypto.rand_bytes(lacking[:])
    crypto.rand_bytes(whole[:])
    missing:store.Hash
    crypto.rand_bytes(missing[:])
    present,_:=store.put(&mac.s,transmute([]u8)string("a derived result"))
    _,de:=ddc_publish(&mac.s,org,&mac.team.identity,lacking,missing,1)
    testing.expect_value(t,de,Error.None)
    _,we:=ddc_publish(&mac.s,org,&mac.team.identity,whole,present,1)
    testing.expect_value(t,we,Error.None)
    store.commit(&mac.s)
    // A repository the server is told of and does not keep whole.
    repo:=random_id(Repo_Id)
    team_repo_set(&mac.team,org,{id=repo,name="game"})
    revision:=change_of(t,&mac.s,&mac.team.identity,{{"a.txt","one\n"}})
    team_publish(&mac.team,org,repo,{{"main",revision}})
    agent_changed(&mac.agent)
    Taken :: struct {s:^store.Store,org:Org_Id,key:store.Hash}
    w:=Taken{&server.s,org,whole}
    if !testing.expect(t,until(20,&w,proc(data:rawptr) -> bool {
        w:=(^Taken)(data)
        records:=make([dynamic]DDC_Record,context.temp_allocator)
        return ddc_lookup(w.s,w.org,w.key,&records)==.None
    }),"the whole set is taken") {return}
    records:=make([dynamic]DDC_Record,context.temp_allocator)
    testing.expect_value(t,ddc_lookup(&server.s,org,lacking,&records),Error.Missing)
    other,oe:=store.open(server.s.root)
    if !testing.expect_value(t,oe,store.Error.None) {return}
    defer store.close(&other)
    testing.expect_value(t,ddc_lookup(&other,org,whole,&records),Error.None)
    pc_other,pe:=store.open(pc.s.root)
    if !testing.expect_value(t,pe,store.Error.None) {return}
    defer store.close(&pc_other)
    Refs :: struct {s:^store.Store,org:Org_Id,repo:Repo_Id}
    r:=Refs{&pc_other,org,repo}
    testing.expect(t,until(20,&r,proc(data:rawptr) -> bool {
        r:=(^Refs)(data)
        _,_,e:=repo_refs_head(r.s,r.org,r.repo,context.temp_allocator)
        return e==.None
    }),"the shared bookmarks read from another handle")
}

// Two processes that make a machine's key at once end with the same one.
@(test)
a_machine_key_made_twice_at_once_is_one :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-secret-race")
    if folder=="" {return}
    for round in 0..<20 {
        Maker :: struct {s:store.Store,key:Key,e:Error}
        makers:[4]Maker
        root:=fmt.tprintf("%s/round%d",folder,round)
        for &m in makers {
            e:store.Error
            m.s,e=store.open(root)
            if !testing.expect_value(t,e,store.Error.None) {return}
        }
        threads:[4]^thread.Thread
        for &m,k in makers {
            // Each thread its own temp allocator, as each process has.
            c:=runtime.default_context()
            c.allocator=context.allocator
            threads[k]=thread.create_and_start_with_poly_data(&m,proc(m:^Maker) {
                defer thread_end()
                identity,e:=machine_identity(&m.s)
                m.key,m.e=identity.key,e
            },c)
        }
        for th in threads {
            thread.join(th)
            thread.destroy(th)
        }
        for &m in makers {
            testing.expect_value(t,m.e,Error.None)
            testing.expect(t,m.key==makers[0].key,"every maker has the same key")
            store.close(&m.s)
        }
    }
}

// A repository's name is a folder's on every system.
@(test)
repository_names_are_folder_names_everywhere :: proc(t:^testing.T) {
    Case :: struct {name:string,valid:bool}
    cases:=[]Case{
        {"game",true},{"My Game 2",true},{"juego-ñ",true},{"v1.2",true},
        {"",false},{".",false},{"..",false},{"a/b",false},{"a\\b",false},{"../up",false},
        {"c:",false},{"a*",false},{"a?",false},{"a|b",false},{"a<b",false},{"a\"b",false},
        {"end.",false},{"end ",false},{"CON",false},{"nul",false},{"com1",false},{"LPT9.txt",false},
        {"aux .x",false},{"COM",true},{"console",true},
        {"tab\there",false},{"nul\x00byte",false},{"del\x7f",false},
    }
    for c in cases {testing.expectf(t,repo_name_valid(c.name)==c.valid,"%q: valid %v",c.name,c.valid)}
    testing.expect(t,!name_valid("bell\x07"),"a member's name has no control character")
}

// A router on loopback that grants PCP 0.3 s after the first request: the
// agent says it is connecting, an invite's wait takes the router's address
// once it answers, and the views hear that it moved.
@(test)
an_agent_reaches_online_when_the_router_maps_its_port :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-reach")
    if folder=="" {return}
    Router :: struct {socket:net.UDP_Socket,stop:bool}
    r:=new(Router);defer free(r)
    socket,se:=net.make_bound_udp_socket(net.IP4_Loopback,0)
    if !testing.expect(t,se==nil) {return}
    r.socket=socket
    defer net.close(socket)
    net.set_option(socket,.Receive_Timeout,10*time.Millisecond)
    bound,_:=net.bound_endpoint(socket)
    router:=thread.create_and_start_with_poly_data(r,proc(r:^Router) {
        packet:[1200]u8
        first:time.Tick
        for !sync.atomic_load(&r.stop) {
            size,from,e:=net.recv_udp(r.socket,packet[:])
            if e!=nil || size!=60 || packet[0]!=2 || packet[1]!=1 || packet[4]|packet[5]|packet[6]|packet[7]==0 {continue}
            if first=={} {first=time.tick_now()}
            if time.tick_since(first)<300*time.Millisecond {continue}
            packet[1]=0x81
            packet[4],packet[5],packet[6],packet[7]=0,0,0x0e,0x10
            packet[42],packet[43]=0x43,0xe6
            for &b in packet[44:60] {b=0}
            packet[54],packet[55]=255,255
            packet[56],packet[57],packet[58],packet[59]=8,8,8,8
            net.send_udp(r.socket,packet[:60],from)
        }
    })
    defer {sync.atomic_store(&r.stop,true);thread.join(router);thread.destroy(router)}
    m:Machine
    if !machine_open(t,&m,folder,"Ana") {return}
    defer machine_close(&m)
    gateway:=fmt.tprintf("127.0.0.1:%d",bound.port)
    m.running=testing.expect_value(t,agent_start(&m.agent,&m.team,{port=0,host="127.0.0.1",portmap=true,gateway=gateway}),Error.None)
    if !m.running {return}
    reach,_:=agent_reach(&m.agent,context.temp_allocator)
    testing.expect_value(t,reach,Reach.Connecting)
    generation:=agent_generation(&m.agent)
    started:=time.tick_now()
    testing.expect_value(t,agent_reach_wait(&m.agent,1500*time.Millisecond),Reach.Online)
    testing.expectf(t,time.tick_since(started)<1500*time.Millisecond,"the wait ends when the router answers: %v",time.tick_since(started))
    at:string
    reach,at=agent_reach(&m.agent,context.temp_allocator)
    testing.expect(t,reach==.Online && at=="8.8.8.8:17382",at)
    addresses:=agent_addresses(&m.agent,context.temp_allocator)
    testing.expect(t,len(addresses)>=2 && addresses[0]=="8.8.8.8:17382","an invite carries the router's address first")
    Moved :: struct {a:^Agent,from:u64}
    moved:=Moved{&m.agent,generation}
    testing.expect(t,until(3,&moved,proc(data:rawptr) -> bool {
        x:=(^Moved)(data)
        return agent_generation(x.a)!=x.from
    }),"the views hear that the router mapped the port")
    // A router address that is no host:port is refused.
    bad:=Agent_Options{port=0,host="127.0.0.1",portmap=true,gateway="no router"}
    other:Agent
    testing.expect_value(t,agent_start(&other,&m.team,bad),Error.Invalid_Argument)
}

// A peer joined over TCP with no beacons remembers the inviter's dialed
// address, and the inviter remembers a listening joiner's address: when the
// inviter restarts on the same port and publishes a new change, the joiner
// reconnects automatically and pulls it whole.
@(test)
a_joined_peer_reconnects_after_the_inviter_restarts :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-reconnect")
    if folder=="" {return}
    mac,pc,box:Machine
    if !machine_open(t,&mac,folder,"Ana") || !machine_open(t,&pc,folder,"Ben") || !machine_open(t,&box,folder,"Cal") {return}
    defer machine_close(&mac)
    defer machine_close(&pc)
    defer machine_close(&box)
    org,_:=vcs_org(t,&mac)
    if !machine_start(t,&mac,0) || !machine_start(t,&pc,-1) || !machine_start(t,&box,0) {return}
    mac_port:=agent_port(&mac.agent)
    mac_addr:=fmt.tprintf("127.0.0.1:%d",mac_port)
    box_addr:=fmt.tprintf("127.0.0.1:%d",agent_port(&box.agent))

    inv_pc,_:=team_invite(&mac.team,org,.Writer,"",{mac_addr},context.temp_allocator)
    why:string
    if _,je:=agent_join(&pc.agent,inv_pc,&why);!testing.expectf(t,je==.None,"pc joins: %v %s",je,why) {return}
    testing.expect(t,slice.contains(team_peer_addresses(&pc.team,mac.team.identity.key),mac_addr),"joiner saves the inviter's dialed address")

    inv_box,_:=team_invite(&mac.team,org,.Writer,"",{mac_addr},context.temp_allocator)
    if _,je:=agent_join(&box.agent,inv_box,&why);!testing.expectf(t,je==.None,"box joins: %v %s",je,why) {return}
    testing.expect(t,slice.contains(team_peer_addresses(&mac.team,box.team.identity.key),box_addr),"inviter saves a listening joiner's address")
    agent_stop(&box.agent)
    box.running=false

    repo:=random_id(Repo_Id)
    team_repo_set(&mac.team,org,{id=repo,name="game"})
    v1:=change_of(t,&mac.s,&mac.team.identity,{{"a.txt","v1\n"}})
    team_publish(&mac.team,org,repo,{{"main",v1}})
    agent_changed(&mac.agent)
    team_link(&pc.team,{local=random_id(Repo_Id),org=org,repo=repo})
    agent_changed(&pc.agent)

    State :: struct {s:^store.Store,a:^Agent,rev:Revision}
    st:=State{&pc.s,&pc.agent,v1}
    if !testing.expect(t,until(15,&st,proc(data:rawptr) -> bool {
        x:=(^State)(data)
        missing:=make([dynamic]store.Hash,context.temp_allocator)
        closure_walk(x.s,{x.rev},nil,&missing)
        return len(missing)==0 && object_kind(x.s,x.rev)==.Change
    }),"pc pulls v1 before restart") {return}

    // Inviter stops completely; wait until pc drops the connection.
    agent_stop(&mac.agent)
    mac.running=false
    if !testing.expect(t,until(5,&st,proc(data:rawptr) -> bool {
        x:=(^State)(data)
        peers:=make([dynamic]Peer_Info,context.temp_allocator)
        agent_peers(x.a,&peers,context.temp_allocator)
        return len(peers)==0
    }),"pc notices the inviter stopped") {return}

    // Inviter restarts on the same port and publishes v2; pc reconnects on its own.
    if !machine_start(t,&mac,mac_port) {return}
    v2:=change_of(t,&mac.s,&mac.team.identity,{{"a.txt","v2 after restart\n"}})
    team_publish(&mac.team,org,repo,{{"main",v2}})
    agent_changed(&mac.agent)
    st.rev=v2
    testing.expect(t,until(25,&st,proc(data:rawptr) -> bool {
        x:=(^State)(data)
        missing:=make([dynamic]store.Hash,context.temp_allocator)
        closure_walk(x.s,{x.rev},nil,&missing)
        return len(missing)==0 && object_kind(x.s,x.rev)==.Change
    }),"pc reconnects after inviter restart and pulls v2 whole")
}

// Offline invite records (Invite_Grant, Invite_Claim, Admission) refuse
// hostile bytes.
@(test)
offline_invite_records_enforce_signatures :: proc(t:^testing.T) {
    ana,ben:=identity_make(),identity_make()
    org:=random_id(Org_Id)
    secret:[32]u8
    crypto.rand_bytes(secret[:])
    grant:=Invite_Grant{org=org,secret_hash=secret_digest(secret),role=.Writer,expires=time.now()._nsec+i64(time.Hour),signer=ana.key,name="Ben"}
    gb,ge:=invite_grant_encode(&grant,&ana,context.temp_allocator)
    testing.expect_value(t,ge,Error.None)
    claim:=Invite_Claim{org=org,secret=secret,key=ben.key,name="Ben",device="laptop"}
    cb,ce:=invite_claim_encode(&claim,&ben,context.temp_allocator)
    testing.expect_value(t,ce,Error.None)
    ab,ae:=admission_encode(gb,cb,context.temp_allocator)
    testing.expect_value(t,ae,Error.None)

    expect_refused(t,gb,proc(b:[]u8) -> Error {_,e:=invite_grant_decode(b,true);return e},"invite grant")
    expect_refused(t,cb,proc(b:[]u8) -> Error {_,e:=invite_claim_decode(b,true);return e},"invite claim")
    expect_refused(t,ab,proc(b:[]u8) -> Error {_,e:=admission_decode(b,true);return e},"offline admission")
}

// The chunks of the object at address in s: its root and, when it is a node,
// every chunk under it.
@(private="file")
chunks_of :: proc(s:^store.Store,address:store.Hash) -> int {
    buffer:=make([]u8,store.CHUNK_MAX,context.temp_allocator)
    bytes,e:=store.chunk_read(s,address,buffer)
    if e!=.None {return 0}
    n,pe:=store.node_parse(bytes)
    if pe!=.None {return 1}
    entries:=slice.clone(n.entries,context.temp_allocator)
    level:=n.level
    total:=1
    for entry in entries {total+=level>0?chunks_of(s,entry.address):1}
    return total
}

// A puller connected to two peers that hold the same repository takes part
// of its chunks from each, never one chunk from both: what the two served is
// what arrived, every chunk the repository has that the puller lacked. One
// peer holds only every other file: what it lacks goes to the other, and the
// pull still ends whole.
@(test)
a_pull_splits_among_peers_and_takes_what_one_lacks_from_another :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-stripes")
    if folder=="" {return}
    mac,half,whole,puller:Machine
    if !machine_open(t,&mac,folder,"Ana") || !machine_open(t,&half,folder,"Ben") || !machine_open(t,&whole,folder,"Cal") || !machine_open(t,&puller,folder,"Dee") {return}
    defer machine_close(&mac)
    defer machine_close(&half)
    defer machine_close(&whole)
    defer machine_close(&puller)
    org,_:=vcs_org(t,&mac)
    repo:=random_id(Repo_Id)
    team_repo_set(&mac.team,org,{id=repo,name="game"})
    files:=make([dynamic][2]string,context.temp_allocator)
    for k in 0..<40 {
        bytes:=make([]u8,256<<10,context.temp_allocator)
        for &x in bytes {x=u8(rand.uint32())}
        append(&files,[2]string{fmt.tprintf("file%02d.bin",k),string(bytes)})
    }
    revision:=change_of(t,&mac.s,&mac.team.identity,files[:])
    team_publish(&mac.team,org,repo,{{"main",revision}})
    if !machine_start(t,&mac,0) || !machine_start(t,&half,0) || !machine_start(t,&whole,0) || !machine_start(t,&puller,-1) {return}
    mac_address:=fmt.tprintf("127.0.0.1:%d",agent_port(&mac.agent))
    for m in ([]^Machine{&half,&whole,&puller}) {
        invite,_:=team_invite(&mac.team,org,.Writer,"",{mac_address},context.temp_allocator)
        why:string
        if _,e:=agent_join(&m.agent,invite,&why);!testing.expectf(t,e==.None,"%s joins: %v %s",m.team.name,e,why) {return}
    }
    team_link(&whole.team,{local=random_id(Repo_Id),org=org,repo=repo})
    agent_changed(&whole.agent)
    Held :: struct {s:^store.Store,revision:Revision}
    is_whole :: proc(data:rawptr) -> bool {
        x:=(^Held)(data)
        missing:=make([dynamic]store.Hash,context.temp_allocator)
        if !object_present(x.s,x.revision) {return false}
        closure_walk(x.s,{x.revision},nil,&missing)
        return len(missing)==0
    }
    // Who keeps no link takes main's change and its root folder alone.
    has_main :: proc(data:rawptr) -> bool {
        x:=(^Held)(data)
        c,ce:=change_get(x.s,x.revision,context.temp_allocator)
        if ce!=.None {return false}
        _,te:=tree_totals(x.s,c.tree)
        return te==.None
    }
    held_whole,held_half,held_puller:=Held{&whole.s,revision},Held{&half.s,revision},Held{&puller.s,revision}
    if !testing.expect(t,until(20,&held_whole,is_whole),"one peer holds the repository whole") {return}
    if !testing.expect(t,until(20,&held_half,has_main) && until(20,&held_puller,has_main),"the others hold main's change and folder") {return}
    expected:=0
    for f,k in files {
        address,_:=store.put(&mac.s,transmute([]u8)f[1])
        expected+=chunks_of(&mac.s,address)
        if k%2==0 {store.put(&half.s,transmute([]u8)f[1])}
    }
    store.commit(&half.s)
    agent_stop(&mac.agent)
    mac.running=false
    // The puller comes back knowing where both listen, and links once both are connected.
    agent_stop(&puller.agent)
    puller.running=false
    addresses:=[]string{fmt.tprintf("127.0.0.1:%d",agent_port(&half.agent)),fmt.tprintf("127.0.0.1:%d",agent_port(&whole.agent))}
    puller.running=testing.expect_value(t,agent_start(&puller.agent,&puller.team,{port=-1,host="127.0.0.1",peers=addresses}),Error.None)
    if !puller.running {return}
    if !testing.expect(t,until(10,&puller.agent,proc(data:rawptr) -> bool {
        peers:=make([dynamic]Peer_Info,context.temp_allocator)
        agent_peers((^Agent)(data),&peers,context.temp_allocator)
        return len(peers)==2
    }),"the puller is connected to both peers") {return}
    time.sleep(200*time.Millisecond) // their first passes, which take nothing
    served_half,served_whole:=sync.atomic_load(&half.agent.served),sync.atomic_load(&whole.agent.served)
    team_link(&puller.team,{local=random_id(Repo_Id),org=org,repo=repo})
    agent_changed(&puller.agent)
    if !testing.expect(t,until(30,&held_puller,is_whole),"the pull ends whole") {return}
    Ends :: struct {a:^Agent,org:Org_Id,repo:Repo_Id}
    ends:=Ends{&puller.agent,org,repo}
    testing.expect(t,until(5,&ends,proc(data:rawptr) -> bool {
        x:=(^Ends)(data)
        pull,ok:=agent_pull_of(x.a,x.org,x.repo)
        return ok && pull.whole && pull.left==0
    }),"the pull says it is whole")
    pull,_:=agent_pull_of(&puller.agent,org,repo)
    from_half:=sync.atomic_load(&half.agent.served)-served_half
    from_whole:=sync.atomic_load(&whole.agent.served)-served_whole
    testing.expectf(t,from_half>0 && from_whole>0,"both peers serve: %d and %d chunks",from_half,from_whole)
    testing.expectf(t,from_half+from_whole==pull.chunks && pull.chunks==expected,"no chunk comes twice: %d+%d served, %d arrived, %d in the files",from_half,from_whole,pull.chunks,expected)
    testing.expectf(t,from_half<expected/2+expected/4,"the half peer serves only what it holds: %d of %d",from_half,expected)
}

// Two members that know only their org's server learn from it where each
// other listens (Peers), connect to each other over TCP and pull from each
// other with the server off.
@(test)
members_that_know_only_the_server_meet_through_it :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-gossip")
    if folder=="" {return}
    mac,server,pc:Machine
    if !machine_open(t,&mac,folder,"Ana") || !machine_open(t,&server,folder,"cloud") || !machine_open(t,&pc,folder,"Ben") {return}
    defer machine_close(&mac)
    defer machine_close(&server)
    defer machine_close(&pc)
    server.running=testing.expect_value(t,agent_start(&server.agent,&server.team,{port=0,host="127.0.0.1",node=true,max_orgs=4}),Error.None)
    if !server.running || !machine_start(t,&mac,0) || !machine_start(t,&pc,0) {return}
    org,_:=vcs_org(t,&mac)
    why:string
    if !testing.expectf(t,agent_server_attach(&mac.agent,org,fmt.tprintf("127.0.0.1:%d",agent_port(&server.agent)),&why)==.None,"the admin attaches the server: %s",why) {return}
    invite,via_server,ie:=agent_invite(&mac.agent,org,.Writer,"",{},context.temp_allocator,&why)
    if !testing.expectf(t,ie==.None && via_server,"an invite through the server: %v %s",ie,why) {return}
    if _,e:=agent_join(&pc.agent,invite,&why);!testing.expectf(t,e==.None,"the member joins through the server: %v %s",e,why) {return}
    o,_,_:=team_org(&mac.team,org)
    for m in o.members {testing.expectf(t,m.role==.Node || m.address=="","the org lists where the server listens alone, not %s",m.name)}
    Pair :: struct {a,b:^Machine,org:Org_Id}
    pair:=Pair{&mac,&pc,org}
    met:=until(20,&pair,proc(data:rawptr) -> bool {
        x:=(^Pair)(data)
        connected :: proc(a:^Agent,key:Key) -> bool {
            peers:=make([dynamic]Peer_Info,context.temp_allocator)
            agent_peers(a,&peers,context.temp_allocator)
            for p in peers {if p.key==key {return true}}
            return false
        }
        _,listed:=agent_role(&x.a.agent,x.org,x.b.team.identity.key)
        return listed && connected(&x.a.agent,x.b.team.identity.key) && connected(&x.b.agent,x.a.team.identity.key)
    })
    if !testing.expect(t,met,"the two members connect to each other") {return}
    sync.mutex_lock(&pc.agent.lock)
    _,heard_mac:=pc.agent.heard[mac.team.identity.key]
    sync.mutex_unlock(&pc.agent.lock)
    sync.mutex_lock(&mac.agent.lock)
    _,heard_pc:=mac.agent.heard[pc.team.identity.key]
    sync.mutex_unlock(&mac.agent.lock)
    testing.expect(t,heard_mac || heard_pc,"the server told them where the other listens")
    agent_stop(&server.agent)
    server.running=false
    repo:=random_id(Repo_Id)
    team_repo_set(&mac.team,org,{id=repo,name="game"})
    revision:=change_of(t,&mac.s,&mac.team.identity,{{"a.txt","straight from the admin\n"}})
    team_publish(&mac.team,org,repo,{{"main",revision}})
    agent_changed(&mac.agent)
    team_link(&pc.team,{local=random_id(Repo_Id),org=org,repo=repo})
    agent_changed(&pc.agent)
    Held :: struct {s:^store.Store,revision:Revision}
    held:=Held{&pc.s,revision}
    testing.expect(t,until(20,&held,proc(data:rawptr) -> bool {
        x:=(^Held)(data)
        missing:=make([dynamic]store.Hash,context.temp_allocator)
        if !object_present(x.s,x.revision) {return false}
        closure_walk(x.s,{x.revision},nil,&missing)
        return len(missing)==0
    }),"the member pulls from the admin with the server off")
}

// Two agents of one device key (an editor's and an import's of one
// machine) each keep their connection to the org's server: neither ends the
// other's. A second connection between the same two agents, both dialing at
// once, is one.
@(test)
two_agents_of_one_key_keep_a_connection_each :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-one-key")
    if folder=="" {return}
    mac,importer,server:Machine
    if !machine_open(t,&mac,folder,"Ana") || !machine_open(t,&server,folder,"cloud") {return}
    defer machine_close(&mac)
    defer machine_close(&server)
    server.running=testing.expect_value(t,agent_start(&server.agent,&server.team,{port=0,host="127.0.0.1",node=true,max_orgs=4}),Error.None)
    if !server.running || !machine_start(t,&mac,0) {return}
    org,_:=vcs_org(t,&mac)
    why:string
    if !testing.expectf(t,agent_server_attach(&mac.agent,org,fmt.tprintf("127.0.0.1:%d",agent_port(&server.agent)),&why)==.None,"the admin attaches the server: %s",why) {return}
    // The import's agent: another handle of the same store, so the same key.
    if !machine_open(t,&importer,folder,"Ana") {return}
    defer machine_close(&importer)
    if !testing.expect(t,importer.team.identity.key==mac.team.identity.key,"one machine, one key") {return}
    if !machine_start(t,&importer,-1) {return}
    Both :: struct {server:^Agent,key:Key}
    both:=Both{&server.agent,mac.team.identity.key}
    count :: proc(a:^Agent,key:Key) -> int {
        peers:=make([dynamic]Peer_Info,context.temp_allocator)
        agent_peers(a,&peers,context.temp_allocator)
        n:=0
        for p in peers {if p.key==key {n+=1}}
        return n
    }
    met:=until(10,&both,proc(data:rawptr) -> bool {
        x:=(^Both)(data)
        return count(x.server,x.key)==2
    })
    if !testing.expect(t,met,"the server keeps a connection to each agent of the key") {return}
    // Both redial at once, as one that woke does: neither ends the other.
    agent_sync_now(&mac.agent)
    agent_sync_now(&importer.agent)
    time.sleep(500*time.Millisecond)
    testing.expect_value(t,count(&server.agent,mac.team.identity.key),2)
    testing.expect_value(t,count(&mac.agent,server.team.identity.key),1)
    testing.expect_value(t,count(&importer.agent,server.team.identity.key),1)
    // The same two agents dialing each other again keep one connection.
    server_address:=fmt.tprintf("127.0.0.1:%d",agent_port(&server.agent))
    mac_address:=fmt.tprintf("127.0.0.1:%d",agent_port(&mac.agent))
    if p,e:=agent_dial(&mac.agent,server_address,server.team.identity.key);e==.None {peer_unpin(&mac.agent,p)}
    if p,e:=agent_dial(&server.agent,mac_address,mac.team.identity.key);e==.None {peer_unpin(&server.agent,p)}
    One :: struct {mac,server:^Machine}
    one:=One{&mac,&server}
    settled:=until(10,&one,proc(data:rawptr) -> bool {
        x:=(^One)(data)
        return count(&x.mac.agent,x.server.team.identity.key)==1 && count(&x.server.agent,x.mac.team.identity.key)==2
    })
    testing.expect(t,settled,"a second connection between the same two agents is one")
}

// A Peers message whose count passes GOSSIP_MAX, whose length is not that of
// its entries or that names port zero ends the connection, as does a Tell of
// a kind past Commit or with fewer entries than it counts; a good one does
// not.
@(test)
a_malformed_peers_or_tell_message_ends_the_connection :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-gossip-hostile")
    if folder=="" {return}
    mac,pc:Machine
    if !machine_open(t,&mac,folder,"Ana") || !machine_open(t,&pc,folder,"Ben") {return}
    defer machine_close(&mac)
    defer machine_close(&pc)
    org,_:=vcs_org(t,&mac)
    if !machine_start(t,&mac,0) || !machine_start(t,&pc,-1) {return}
    address:=fmt.tprintf("127.0.0.1:%d",agent_port(&mac.agent))
    invite,_:=team_invite(&mac.team,org,.Reader,"",{address},context.temp_allocator)
    if _,e:=agent_join(&pc.agent,invite);!testing.expect_value(t,e,Error.None) {return}
    agent_stop(&pc.agent)
    pc.running=false
    entry:=Gossip_Entry{key=mac.team.identity.key,at={{127,0,0,1},7350}}
    message :: proc(count:int,entries:[]Gossip_Entry,extra:[]u8={}) -> []u8 {
        out:=make([dynamic]u8,context.temp_allocator)
        append(&out,u8(count),u8(count>>8))
        append(&out,..slice.to_bytes(entries))
        append(&out,..extra)
        return out[:]
    }
    many:=make([]Gossip_Entry,GOSSIP_MAX+1,context.temp_allocator)
    for &e in many {e=entry}
    zero:=entry
    zero.at.port=0
    tell :: proc(count:int,entries:[]Tell_Entry) -> []u8 {
        out:=make([dynamic]u8,context.temp_allocator)
        append(&out,u8(count),u8(count>>8))
        append(&out,..slice.to_bytes(entries))
        return out[:]
    }
    commit_entry:=Tell_Entry{kind=.Commit,org=org,id=commit_tell_id({0=1},pc.team.identity.key)}
    past:=commit_entry
    (^u8)(&past.kind)^=u8(max(Tell_Kind))+1
    Bad :: struct {kind:Msg,body:[]u8}
    bad:=[]Bad{
        {.Peers,{}},
        {.Peers,{1}},
        {.Peers,message(1,{})},
        {.Peers,message(1,{entry},{0})},
        {.Peers,message(2,{entry})},
        {.Peers,message(GOSSIP_MAX+1,many)},
        {.Peers,message(1,{zero})},
        {.Tell,tell(1,{past})},
        {.Tell,tell(2,{commit_entry})},
        {.Tell,tell(1,{commit_entry})[:20]},
    }
    buffer:=make([]u8,FRAME_MAX+NOISE_TAG,context.temp_allocator)
    for x,k in bad {
        c,e:=conn_dial(address,pc.team.identity,mac.team.identity.key)
        if !testing.expect_value(t,e,Error.None) {return}
        hello_send(c,"Ben")
        conn_send(c,x.kind,x.body)
        net.set_option(c.socket,.Receive_Timeout,5*time.Second)
        started:=time.tick_now()
        for {
            if _,_,ok:=conn_receive(c,buffer);!ok {break}
        }
        testing.expectf(t,time.tick_since(started)<4*time.Second,"malformed %v %d ends the connection",x.kind,k)
        conn_free(c)
    }
    // A good one keeps it: an ask after it is answered.
    c,e:=conn_dial(address,pc.team.identity,mac.team.identity.key)
    if !testing.expect_value(t,e,Error.None) {return}
    defer conn_free(c)
    key:store.Hash
    crypto.rand_bytes(key[:])
    o:=org
    hello_send(c,"Ben")
    conn_send(c,.Peers,message(1,{entry}))
    conn_send(c,.Ddc_Ask,o[:],key[:])
    net.set_option(c.socket,.Receive_Timeout,5*time.Second)
    answered:=false
    for !answered {
        kind,body,ok:=conn_receive(c,buffer)
        if !ok {break}
        if kind!=.Tell || len(body)<2 {continue}
        for x in slice.reinterpret([]Tell_Entry,body[2:]) {answered||=x.kind==.Ddc && x.id==key}
    }
    testing.expect(t,answered,"a good Peers keeps the connection")
}

// An ask of derived data hears each peer it asked once: a peer that tells of
// the key twice does not stand for one that has not answered, a peer it did
// not ask is not heard, and the first that names a set is the one it takes
// the set from.
@(test)
a_ddc_ask_waits_for_every_peer_it_asked :: proc(t:^testing.T) {
    a,b,stranger:Peer
    asked:=[]^Peer{&a,&b}
    set:=store.Hash{0=1}
    answered:[2]bool
    w:=Ddc_Wait{asked=asked,answered=answered[:]}
    ddc_wait_answer(&w,&a,{})
    ddc_wait_answer(&w,&a,{})
    testing.expect(t,!ddc_wait_done(&w),"a peer that answers twice is one answer")
    ddc_wait_answer(&w,&stranger,set)
    testing.expect(t,!ddc_wait_done(&w) && w.hit==nil,"a peer not asked is not heard")
    ddc_wait_answer(&w,&b,{})
    testing.expect(t,ddc_wait_done(&w) && w.hit==nil,"every peer asked answered, none with the set")

    answered={}
    w=Ddc_Wait{asked=asked,answered=answered[:]}
    ddc_wait_answer(&w,&b,set)
    hit,ok:=w.hit.?
    testing.expect(t,ddc_wait_done(&w) && ok && hit.from==&b && hit.address==set,"the first that names the set ends the wait")
    ddc_wait_answer(&w,&a,store.Hash{0=2})
    hit,_=w.hit.?
    testing.expect(t,hit.from==&b,"a later one does not take its place")
}

// Who takes part in a repository's sessions: a member of its org who reads it
// (a server, Node, does not), and only for a repository the org lists.
@(test)
share_allowed_takes_members_who_read_the_repository :: proc(t:^testing.T) {
    repo,other:=random_id(Repo_Id),random_id(Repo_Id)
    keys:[5]Key
    for &k,i in keys {k[0]=u8(i+1)}
    o:=Org{
        members={{key=keys[0],role=.Admin},{key=keys[1],role=.Writer},{key=keys[2],role=.Reader},{key=keys[3],role=.Node}},
        repos={{id=repo,name="game"}},
    }
    Case :: struct {key:Key,repo:Repo_Id,allowed:bool}
    for c in ([]Case{{keys[0],repo,true},{keys[1],repo,true},{keys[2],repo,true},{keys[3],repo,false},{keys[4],repo,false},{keys[1],other,false}}) {
        testing.expectf(t,share_allowed(&o,c.repo,c.key)==c.allowed,"key %d, repo listed %v: allowed %v",c.key[0],c.repo==repo,c.allowed)
    }
}

// A Share body parses only whole: a known kind, the code its length says and
// nothing after it, an offer with a code and a decline without one.
@(test)
share_bodies_parse_only_whole :: proc(t:^testing.T) {
    org,repo:=random_id(Org_Id),random_id(Repo_Id)
    from:Key
    from[0]=9
    buffer:[1+size_of(Org_Id)+size_of(Repo_Id)+8+1+SHARE_CODE_MAX]u8
    body,ok:=share_encode(.Offer,org,repo,42,"CODE",&buffer)
    if !testing.expect(t,ok) {return}
    note,parsed:=share_decode(body,from)
    testing.expect(t,parsed && note.kind==.Offer && note.from==from && note.org==org && note.repo==repo && note.id==42 && string(note.code[:note.code_len])=="CODE","an offer reads back")
    long:=strings.repeat("x",SHARE_CODE_MAX+1,context.temp_allocator)
    for refused in ([]struct{kind:Share_Kind,code:string}{{.Offer,""},{.Decline,"CODE"},{.Offer,long}}) {
        _,encoded:=share_encode(refused.kind,org,repo,1,refused.code,&buffer)
        testing.expectf(t,!encoded,"%v with %d bytes of code is not encoded",refused.kind,len(refused.code))
    }
    hostile:=make([dynamic][]u8,context.temp_allocator)
    append(&hostile,body[:len(body)-1])                                    // the code cut
    append(&hostile,slice.concatenate([][]u8{body,{0}},context.temp_allocator)) // a byte after the code
    bad_kind:=slice.clone(body,context.temp_allocator)
    bad_kind[0]=u8(max(Share_Kind))+1
    append(&hostile,bad_kind)
    decline_code:=slice.clone(body,context.temp_allocator)
    decline_code[0]=u8(Share_Kind.Decline)
    append(&hostile,decline_code)
    append(&hostile,[]u8{})
    for h,i in hostile {
        _,read:=share_decode(h,from)
        testing.expectf(t,!read,"hostile body %d is refused",i)
    }
}

// Two members of an org see each other online for a repository, offer a live
// session over their connection and decline it. A device of no org both hold,
// a repository the org does not list and a message for one are refused; the
// connection that carried the refused message keeps working.
@(test)
members_offer_and_decline_live_sessions_of_a_repository :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-share")
    if folder=="" {return}
    mac,pc,stranger:Machine
    if !machine_open(t,&mac,folder,"Ana") || !machine_open(t,&pc,folder,"Ben") || !machine_open(t,&stranger,folder,"Eve") {return}
    defer machine_close(&mac)
    defer machine_close(&pc)
    defer machine_close(&stranger)
    org,oe:=team_org_create(&mac.team,"studio")
    testing.expect_value(t,oe,Error.None)
    repo,other:=random_id(Repo_Id),random_id(Repo_Id)
    testing.expect_value(t,team_repo_set(&mac.team,org,{id=repo,name="game"}),Error.None)
    if !machine_start(t,&mac,0) || !machine_start(t,&pc,-1) {return}
    text,ie:=team_invite(&mac.team,org,.Writer,"",{fmt.tprintf("127.0.0.1:%d",agent_port(&mac.agent))},context.temp_allocator)
    if !testing.expect_value(t,ie,Error.None) {return}
    why:string
    if _,je:=agent_join(&pc.agent,text,&why);!testing.expectf(t,je==.None,"the invite joins: %v %s",je,why) {return}
    Online :: struct {a:^Agent,org:Org_Id,repo:Repo_Id,peers:[4]Share_Peer,count:int}
    online:=Online{a=&mac.agent,org=org,repo=repo}
    until(10,&online,proc(data:rawptr) -> bool {
        x:=(^Online)(data)
        x.count=agent_share_peers(x.a,x.org,x.repo,x.peers[:])
        return x.count==1
    })
    if !testing.expect_value(t,online.count,1) {return}
    ben:=online.peers[0]
    testing.expect(t,ben.key==pc.team.identity.key && string(ben.name[:ben.name_len])=="Ben" && string(ben.device[:ben.device_len])=="Ben-laptop","the member online is named by the org record")
    none:[4]Share_Peer
    testing.expect_value(t,agent_share_peers(&mac.agent,org,other,none[:]),0)
    // Refused before anything travels.
    testing.expect_value(t,agent_share_send(&mac.agent,stranger.team.identity.key,.Offer,org,repo,1,"CODE"),Error.Unauthorized)
    testing.expect_value(t,agent_share_send(&mac.agent,ben.key,.Offer,org,other,1,"CODE"),Error.Unauthorized)
    testing.expect_value(t,agent_share_send(&mac.agent,ben.key,.Offer,org,repo,1,""),Error.Invalid_Argument)
    // A message for a repository the org does not list is dropped where it arrives.
    buffer:[1+size_of(Org_Id)+size_of(Repo_Id)+8+1+SHARE_CODE_MAX]u8
    forged,_:=share_encode(.Offer,org,other,2,"FORGED",&buffer)
    live:=peers_live(&mac.agent)
    for p in live {conn_send(p.conn,.Share,forged)}
    peers_unpin(&mac.agent,live)
    testing.expect_value(t,agent_share_send(&mac.agent,ben.key,.Offer,org,repo,7,"CODE"),Error.None)
    Inbox :: struct {a:^Agent,notes:[SHARE_NOTES_MAX]Share_Note,count:int}
    inbox:=Inbox{a=&pc.agent}
    taking :: proc(data:rawptr) -> bool {
        x:=(^Inbox)(data)
        x.count+=agent_share_take(x.a,x.notes[x.count:])
        return x.count>0
    }
    until(10,&inbox,taking)
    if !testing.expect_value(t,inbox.count,1) {return}
    n:=inbox.notes[0]
    testing.expect(t,n.kind==.Offer && n.from==mac.team.identity.key && n.id==7 && string(n.code[:n.code_len])=="CODE","the offer came, and the forged one before it did not")
    testing.expect(t,string(n.name[:n.name_len])=="Ana" && string(n.repo_name[:n.repo_name_len])=="game","the receiver names sender and repository by its own record")
    testing.expect_value(t,agent_share_take(&pc.agent,inbox.notes[:]),0)
    testing.expect_value(t,agent_share_send(&pc.agent,mac.team.identity.key,.Decline,org,repo,7,""),Error.None)
    back:=Inbox{a=&mac.agent}
    until(10,&back,taking)
    testing.expect(t,back.count==1 && back.notes[0].kind==.Decline && back.notes[0].id==7 && back.notes[0].from==pc.team.identity.key,"the decline names the offer")
}

// The machine's agent, started with control, writes its file in the store and
// answers the other processes of the machine on loopback: its peers with
// their orgs, and a commit another process wrote, which it tells at once with
// how many machines of the org it reaches. A line without the file's token is
// answered with nothing, a file whose agent ended is stale, and the agent
// removes its file as it stops.
@(test)
the_machines_agent_answers_its_other_processes :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-control")
    if folder=="" {return}
    mac,pc:Machine
    if !machine_open(t,&mac,folder,"Ana") || !machine_open(t,&pc,folder,"Ben") {return}
    defer machine_close(&mac)
    defer machine_close(&pc)
    org,oe:=team_org_create(&mac.team,"studio")
    testing.expect_value(t,oe,Error.None)
    _,running:=agent_local(mac.s.root)
    testing.expect(t,!running,"no agent runs before one starts")
    mac.running=testing.expect_value(t,agent_start(&mac.agent,&mac.team,{port=0,host="127.0.0.1",control=true}),Error.None)
    if !mac.running || !machine_start(t,&pc,-1) {return}
    local,found:=agent_local(mac.s.root)
    if !testing.expect(t,found && local.port==agent_port(&mac.agent) && local.pid==os.get_pid(),"the agent's file names it and it answers") {return}
    text,ie:=team_invite(&mac.team,org,.Writer,"",{fmt.tprintf("127.0.0.1:%d",agent_port(&mac.agent))},context.temp_allocator)
    testing.expect_value(t,ie,Error.None)
    why:string
    if _,e:=agent_join(&pc.agent,text,&why);!testing.expectf(t,e==.None,"join: %v %s",e,why) {return}
    Live :: struct {root:string,key:Key}
    live:=Live{mac.s.root,pc.team.identity.key}
    listed:=until(10,&live,proc(data:rawptr) -> bool {
        x:=(^Live)(data)
        list:=make([dynamic]Peer_Status,context.temp_allocator)
        if !agent_local_peers(x.root,&list,context.temp_allocator) {return false}
        for p in list {
            if p.key==x.key && p.state==.Live && p.name=="Ben" && p.device=="Ben-laptop" && p.orgs=="studio" && !p.dialed {return true}
        }
        return false
    })
    testing.expect(t,listed,"the peers are listed with their names and orgs, as the agent holds them")
    machines,told:=agent_local_changed(mac.s.root,org)
    testing.expect(t,told && machines==1,"a commit of another process is told: one machine of the org is connected")
    machines,told=agent_local_org_peers(mac.s.root,org)
    testing.expect(t,told && machines==1,"and counted without telling")

    // Hostile or stale: no token, another token, a dead port.
    Case :: struct {line:string,local:Agent_Local}
    wrong:=local
    wrong.token[0]~=1
    dead:=local
    if l,e:=net.listen_tcp({net.IP4_Loopback,0});e==nil {
        if bound,be:=net.bound_endpoint(l);be==nil {dead.control=bound.port}
        net.close(l)
    }
    for c in ([]Case{{"peers",wrong},{"ping",dead},{"changed 00",wrong}}) {
        reply,ok:=control_ask(c.local,c.line,context.temp_allocator)
        testing.expectf(t,!ok || reply=="","%q with another token or port is not answered: %q",c.line,reply)
    }
    bad:=strings.repeat("x",2*CONTROL_LINE_MAX,context.temp_allocator)
    reply,_:=control_ask(local,bad,context.temp_allocator)
    testing.expect_value(t,reply,"")

    agent_stop(&mac.agent)
    mac.running=false
    testing.expect(t,!os.exists(agent_file_path(mac.s.root)),"the agent removes its file as it stops")
    stale:=fmt.tprintf("{{\"pid\": 1, \"port\": 1, \"control\": %d, \"token\": \"%s\"}}\n",dead.control,strings.repeat("ab",16,context.temp_allocator))
    testing.expect(t,os.write_entire_file(agent_file_path(mac.s.root),transmute([]u8)stale)==nil)
    _,parsed:=agent_file_read(mac.s.root)
    testing.expect(t,parsed,"the stale file reads")
    _,running=agent_local(mac.s.root)
    testing.expect(t,!running,"a stale file names no running agent")
}
