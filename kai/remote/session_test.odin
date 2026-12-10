package remote

import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:std/base"
import "mirai:store"

@(private="file")
Frame :: struct {kind:kai.Msg,bytes:[]u8} // bytes: all after the kind, the id first

@(private="file")
Script :: struct {frames:[]Frame}

// Answers the first request with the script's frames, then holds the
// connection open: whatever ends it is the machine's doing.
@(private="file")
script_run :: proc(f:^Fake,c:^kai.Conn) {
    s:=(^Script)(f.data)
    buffer:=make([]u8,kai.FRAME_MAX+kai.NOISE_TAG,context.temp_allocator)
    if _,_,_,ok:=fake_receive(f,c,buffer);!ok {return}
    for x in s.frames {kai.conn_send(c,x.kind,x.bytes)}
    for !sync.atomic_load(&f.stop) {fake_receive(f,c,buffer,10*time.Millisecond)}
}

// The bytes of parts, one after another.
@(private="file")
cat :: proc(parts:..[]u8) -> []u8 {
    w:=kai.writer_make(context.temp_allocator)
    for p in parts {kai.write_bytes(&w,p)}
    return w.data[:]
}

@(private="file")
sized :: proc(text:string) -> []u8 {
    w:=kai.writer_make(context.temp_allocator)
    kai.write_sized(&w,text)
    return w.data[:]
}

@(private="file") ONE :: []u8{1,0,0,0} // the id of a session's first request
@(private="file") TWO :: []u8{2,0,0,0}
@(private="file") ORG :: kai.Org_Id{0=7}
@(private="file") REPO :: kai.Repo_Id{0=9}

@(private="file")
Hostile_Store :: struct {s:store.Store}

// Each answer a server gives a session, cut short, with bytes after it, of
// another request, with a code or a count out of its range or past what was
// asked, ends the session with Corrupt; nothing of it is kept, and the
// session's next call is Unreachable. What a refusal says is kept as text
// with nothing that steers a terminal; a Locked refusal names its holder.
@(test)
hostile_answers_end_the_session :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-remote-hostile")
    hs:Hostile_Store
    se:store.Error
    hs.s,se=store.open(strings.concatenate({folder,"/machine"},context.temp_allocator))
    if !testing.expect_value(t,se,store.Error.None) {return}
    defer store.close(&hs.s)
    context.user_ptr=&hs
    key:kai.Key
    key[0]=3
    address:=store.address_of_bytes(transmute([]u8)string("abc"))
    lying:=store.address_of_bytes({1})
    one_address:=cat({1,0},address[:])
    org,repo:=ORG,REPO
    refs:authority.Refs
    refs_doc,_:=authority.refs_bytes(&refs)
    chunk:=cat({1,0},lying[:],{store.CODEC_NONE},{3,0,0,0},{3,0,0,0},transmute([]u8)string("abc"))
    long_note:=make([]u8,1+size_of(kai.Org_Id)+size_of(kai.Key)+kai.NOTE_MAX+1,context.temp_allocator)
    long_note[0]=u8(kai.Event_Kind.Note)
    meet:=make([]u8,size_of(Meeting),context.temp_allocator)
    Call :: proc(l:^Session) -> kai.Error
    org_read_call :: proc(l:^Session) -> kai.Error {_,_,e:=org_read(l,ORG);return e}
    get_call :: proc(l:^Session) -> kai.Error {
        hs:=(^Hostile_Store)(context.user_ptr)
        lacking:=make([dynamic]store.Hash,context.temp_allocator)
        return get(l,&hs.s,ORG,REPO,{store.address_of_bytes(transmute([]u8)string("abc"))},&lacking)
    }
    watch_call :: proc(l:^Session) -> kai.Error {
        watch(l,ORG) or_return
        _,e:=event_wait(l,2*time.Second)
        return e
    }
    // An event that comes while a later request waits for its answer.
    watch_then_ask :: proc(l:^Session) -> kai.Error {
        watch(l,ORG) or_return
        _,e:=note(l,ORG,{},{1})
        return e
    }
    cases:=[]struct {name:string,call:Call,frames:[]Frame,want:kai.Error} {
        // What every answer is.
        {"an answer with no id",org_read_call,{{.Ok,{1,0}}},.Corrupt},
        {"an answer to another request",org_read_call,{{.Ok,TWO}},.Corrupt},
        {"a refusal of no code",org_read_call,{{.Fail,ONE}},.Corrupt},
        {"a refusal of code zero",org_read_call,{{.Fail,cat(ONE,{0})}},.Corrupt},
        {"a refusal of a code it does not know",org_read_call,{{.Fail,cat(ONE,{u8(max(kai.Refusal))+1})}},.Corrupt},
        {"a refusal of another request",org_read_call,{{.Fail,cat(TWO,{u8(kai.Refusal.Invalid)})}},.Corrupt},
        {"a hold in the way cut short",org_read_call,{{.Fail,cat(ONE,{u8(kai.Refusal.Locked)},key[:10])}},.Corrupt},
        {"a hold in the way at no path",org_read_call,{{.Fail,cat(ONE,{u8(kai.Refusal.Locked)},key[:],sized("../a"))}},.Corrupt},
        {"a hold in the way with bytes after it",org_read_call,{{.Fail,cat(ONE,{u8(kai.Refusal.Locked)},key[:],sized("a"),{0})}},.Corrupt},
        {"chunks to a request that asked none",org_read_call,{{.Chunks,cat(ONE,{0,0})}},.Corrupt},
        {"a lack to a request that asked none",org_read_call,{{.Lack,cat(ONE,{0,0})}},.Corrupt},
        {"a message only a machine sends",org_read_call,{{.Get,cat(ONE,org[:],repo[:],{0,0})}},.Corrupt},
        {"an event to a session that watches nothing",org_read_call,{{.Event,cat(ONE,{u8(kai.Event_Kind.Org)},org[:])}},.Corrupt},
        {"more chunks than were asked",get_call,{{.Chunks,cat(ONE,{2,0})}},.Corrupt},
        {"more lacks than were asked",get_call,{{.Lack,cat(ONE,{2,0},address[:],lying[:])}},.Corrupt},
        {"a lack cut short",get_call,{{.Lack,cat(ONE,{2,0},address[:])}},.Corrupt},
        {"a chunk that is not its address",get_call,{{.Chunks,cat(ONE,chunk)}},.Corrupt},
        {"chunks of another request",get_call,{{.Chunks,cat(TWO,{0,0})}},.Corrupt},
        // What each answer holds.
        {"an org that is no document",org_read_call,{{.Ok,cat(ONE,{1,2,3})}},.Corrupt},
        {"an org that is refs",org_read_call,{{.Ok,cat(ONE,refs_doc)}},.Corrupt},
        {"refs that are no document",proc(l:^Session) -> kai.Error {_,_,e:=refs_read(l,ORG,REPO);return e},{{.Ok,cat(ONE,{9})}},.Corrupt},
        {"a role past the last",proc(l:^Session) -> kai.Error {_,e:=invite_redeem(l,ORG,{},"a","b");return e},{{.Ok,cat(ONE,{u8(max(kai.Role))+1})}},.Corrupt},
        {"a role with bytes after it",proc(l:^Session) -> kai.Error {_,e:=invite_redeem(l,ORG,{},"a","b");return e},{{.Ok,cat(ONE,{1,0})}},.Corrupt},
        {"a scope it does not know",proc(l:^Session) -> kai.Error {_,e:=token_use(l,ORG,{});return e},{{.Ok,cat(ONE,{0x80})}},.Corrupt},
        {"no scope byte",proc(l:^Session) -> kai.Error {_,e:=token_use(l,ORG,{});return e},{{.Ok,ONE}},.Corrupt},
        {"a secret cut short",proc(l:^Session) -> kai.Error {_,e:=invite_make(l,ORG,.Reader,"a",60);return e},{{.Ok,cat(ONE,key[:31])}},.Corrupt},
        {"a move cut short",proc(l:^Session) -> kai.Error {_,e:=head_set(l,ORG,REPO,kai.Revision{0=1});return e},{{.Ok,cat(ONE,{0,0,0,0},key[:31])}},.Corrupt},
        {"a count of holds cut short",proc(l:^Session) -> kai.Error {_,e:=hold_drop(l,ORG,REPO,{"a"});return e},{{.Ok,cat(ONE,{1})}},.Corrupt},
        {"an output of the cache cut short",proc(l:^Session) -> kai.Error {out:[1]store.Hash;return cache_get(l,ORG,{{}},out[:])},{{.Ok,cat(ONE,key[:31])}},.Corrupt},
        {"an output that stands with bytes after it",proc(l:^Session) -> kai.Error {_,e:=cache_put(l,ORG,{},{});return e},{{.Ok,cat(ONE,key[:],{0})}},.Corrupt},
        {"a note delivered to no count",proc(l:^Session) -> kai.Error {_,e:=note(l,ORG,{},{1});return e},{{.Ok,ONE}},.Corrupt},
        {"a link that is no web address",proc(l:^Session) -> kai.Error {_,e:=web_link(l);return e},{{.Ok,cat(ONE,sized("ftp://x"))}},.Corrupt},
        {"a link that steers a terminal",proc(l:^Session) -> kai.Error {_,e:=web_link(l);return e},{{.Ok,cat(ONE,sized("https://a\x1b[2J"))}},.Corrupt},
        {"a link with bytes after it",proc(l:^Session) -> kai.Error {_,e:=web_link(l);return e},{{.Ok,cat(ONE,sized("https://a"),{0})}},.Corrupt},
        {"a room with no lack",proc(l:^Session) -> kai.Error {_,e:=missing(l,ORG,REPO,{{}});return e},{{.Ok,cat(ONE,{1,0,0,0,0,0,0,0})}},.Corrupt},
        {"more missing than were asked",proc(l:^Session) -> kai.Error {_,e:=missing(l,ORG,REPO,{{}});return e},{{.Ok,cat(ONE,{1,0,0,0,0,0,0,0},{2,0},address[:],lying[:])}},.Corrupt},
        {"what is missing with bytes after it",proc(l:^Session) -> kai.Error {_,e:=missing(l,ORG,REPO,{{}});return e},{{.Ok,cat(ONE,{1,0,0,0,0,0,0,0},one_address,{0})}},.Corrupt},
        {"no count of sources",proc(l:^Session) -> kai.Error {out:[kai.SOURCES_MAX]Source;_,e:=sources(l,ORG,REPO,{},&out);return e},{{.Ok,ONE}},.Corrupt},
        {"more sources than one download meets",proc(l:^Session) -> kai.Error {out:[kai.SOURCES_MAX]Source;_,e:=sources(l,ORG,REPO,{},&out);return e},{{.Ok,cat(ONE,{kai.SOURCES_MAX+1})}},.Corrupt},
        {"a source cut short",proc(l:^Session) -> kai.Error {out:[kai.SOURCES_MAX]Source;_,e:=sources(l,ORG,REPO,{},&out);return e},{{.Ok,cat(ONE,{1},key[:])}},.Corrupt},
        {"no count of orgs",proc(l:^Session) -> kai.Error {_,e:=orgs_list(l,{});return e},{{.Ok,ONE}},.Corrupt},
        {"a count of orgs past them",proc(l:^Session) -> kai.Error {_,e:=orgs_list(l,{});return e},{{.Ok,cat(ONE,{2,0},org[:])}},.Corrupt},
        {"orgs with bytes after them",proc(l:^Session) -> kai.Error {_,e:=orgs_list(l,{});return e},{{.Ok,cat(ONE,{1,0},org[:],{0})}},.Corrupt},
        // What a watching session is told.
        {"an event with no id",watch_call,{{.Ok,ONE},{.Event,{1,0}}},.Corrupt},
        {"an event of another watch",watch_call,{{.Ok,ONE},{.Event,cat(TWO,{u8(kai.Event_Kind.Org)},org[:])}},.Corrupt},
        {"an event of no kind",watch_call,{{.Ok,ONE},{.Event,cat(ONE,{0},org[:])}},.Corrupt},
        {"an event of a kind it does not know",watch_call,{{.Ok,ONE},{.Event,cat(ONE,{u8(max(kai.Event_Kind))+1},org[:])}},.Corrupt},
        {"an event cut short of its org",watch_call,{{.Ok,ONE},{.Event,cat(ONE,{u8(kai.Event_Kind.Org)},org[:9])}},.Corrupt},
        {"an org event with bytes after it",watch_call,{{.Ok,ONE},{.Event,cat(ONE,{u8(kai.Event_Kind.Org)},org[:],{0})}},.Corrupt},
        {"a refs event cut short",watch_call,{{.Ok,ONE},{.Event,cat(ONE,{u8(kai.Event_Kind.Refs)},org[:],repo[:5])}},.Corrupt},
        {"a note with no sender",watch_call,{{.Ok,ONE},{.Event,cat(ONE,{u8(kai.Event_Kind.Note)},org[:],key[:5])}},.Corrupt},
        {"a note past its bound",watch_call,{{.Ok,ONE},{.Event,cat(ONE,long_note)}},.Corrupt},
        {"a meeting cut short",watch_call,{{.Ok,ONE},{.Event,cat(ONE,{u8(kai.Event_Kind.Meet)},org[:],meet[1:])}},.Corrupt},
        {"an answer where an event was waited for",watch_call,{{.Ok,ONE},{.Ok,ONE}},.Corrupt},
        {"an event of another watch while a request waits",watch_then_ask,{{.Ok,ONE},{.Event,cat({7,0,0,0},{u8(kai.Event_Kind.Org)},org[:])}},.Corrupt},
        {"an event longer than any while a request waits",watch_then_ask,{{.Ok,ONE},{.Event,cat(ONE,long_note)}},.Corrupt},
        // What reads, and stays a session's.
        {"a meeting",watch_call,{{.Ok,ONE},{.Event,cat(ONE,{u8(kai.Event_Kind.Meet)},org[:],meet)}},.None},
        {"a refusal",org_read_call,{{.Fail,cat(ONE,{u8(kai.Refusal.Missing)},transmute([]u8)string("no \x1b[31morg\x00 here"))}},.Missing},
        {"a hold in the way",proc(l:^Session) -> kai.Error {_,e:=bookmark_move(l,ORG,REPO,"main",{},kai.Revision{0=1});return e},{{.Fail,cat(ONE,{u8(kai.Refusal.Locked)},key[:],sized("levels/a.scene"))}},.Locked},
        {"lines of a log that are none",proc(l:^Session) -> kai.Error {x,e:=audit_read(l,ORG,9);return e==.None && len(x)==0?.None:.Corrupt},{{.Ok,cat(ONE,transmute([]u8)string("\x00\xff\nnot a line\n"))}},.None},
    }
    identity:=kai.identity_make()
    for c in cases {
        script:=Script{frames=c.frames}
        f:Fake
        if !testing.expectf(t,fake_start(&f,script_run,&script),"%s: the test's server starts",c.name) {continue}
        l:Session
        if testing.expectf(t,session_open(&l,fake_name(&f),identity)==.None,"%s: a session opens",c.name) {
            e:=c.call(&l)
            testing.expectf(t,e==c.want,"%s: %v, not %v",c.name,e,c.want)
            if c.want==.Corrupt {
                _,_,next:=org_read(&l,ORG)
                testing.expectf(t,next==.Unreachable,"%s: the session ended, its next call is %v",c.name,next)
            }
            if c.want==.Missing {
                testing.expectf(t,l.why=="no ?[31morg? here","%s: the refusal says %q",c.name,l.why)
            }
            if c.want==.Locked {
                testing.expectf(t,l.holder==key && l.holder_path=="levels/a.scene","%s: %v %q",c.name,l.holder,l.holder_path)
            }
            session_close(&l)
        }
        fake_stop(&f)
    }
}
