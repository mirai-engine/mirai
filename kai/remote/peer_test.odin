package remote

import "core:net"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "mirai:kai"
import "mirai:std/base"
import "mirai:store"

// A port of loopback that nothing holds now.
@(private="file")
free_port :: proc() -> int {
    s,e:=net.listen_tcp({net.IP4_Loopback,0})
    if e!=nil {return 0}
    defer net.close(s)
    bound,_:=net.bound_endpoint(s)
    return bound.port
}

// A member that serves the files of a revision ends a meeting at the first
// message that is not a Get of that org and repository read whole: of another
// kind, with no id, cut short, with a count past its addresses or past what
// one asks, with bytes after it. Of a Get read whole it serves what it holds
// for that revision and lacks the rest, its own store's other chunks too.
@(test)
a_member_ends_a_meeting_at_a_hostile_frame :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-peer-hostile")
    s,se:=store.open(strings.concatenate({folder,"/member"},context.temp_allocator))
    if !testing.expect_value(t,se,store.Error.None) {return}
    defer store.close(&s)
    served,_:=store.put(&s,transmute([]u8)string("a room of the level"))
    private,_:=store.put(&s,transmute([]u8)string("what no meeting serves"))
    store.commit(&s)
    org,other:=kai.Org_Id{0=1},kai.Org_Id{0=2}
    repo,elsewhere:=kai.Repo_Id{0=3},kai.Repo_Id{0=4}
    revision:=kai.Revision{0=5}
    member,downloader:=kai.identity_make(),kai.identity_make()
    counts:Peers_Counts
    p:Peers
    peers_init(&p,&s,member,&counts)
    held,_:=new(Peers_Held)
    held^={revision=revision,users=1,chunks=make(map[store.Hash]struct{})}
    held.chunks[served]={}
    p.held=held
    defer peers_stop(&p)
    body :: proc(parts:..[]u8) -> []u8 {
        w:=kai.writer_make(context.temp_allocator)
        for x in parts {kai.write_bytes(&w,x)}
        return w.data[:]
    }
    id:=[]u8{1,0,0,0}
    many:=make([]u8,2+(kai.WANT_MAX+1)*size_of(store.Hash),context.temp_allocator)
    many[0],many[1]=u8((kai.WANT_MAX+1)&0xff),u8((kai.WANT_MAX+1)>>8)
    cases:=[]struct {name:string,kind:kai.Msg,body:[]u8,serves:bool} {
        {"a message that is no Get",.Graph,body(id,org[:],repo[:],revision[:],{0,0}),false},
        {"a Get with no id",.Get,{1,0},false},
        {"a Get cut short of its org",.Get,body(id,org[:9]),false},
        {"a Get of another org",.Get,body(id,other[:],repo[:],{0,0}),false},
        {"a Get of another repository",.Get,body(id,org[:],elsewhere[:],{0,0}),false},
        {"a Get with a count past its addresses",.Get,body(id,org[:],repo[:],{2,0},served[:]),false},
        {"a Get of more than one asks",.Get,body(id,org[:],repo[:],many),false},
        {"a Get with bytes after it",.Get,body(id,org[:],repo[:],{1,0},served[:],{0}),false},
        {"a Get read whole",.Get,body(id,org[:],repo[:],{2,0},served[:],private[:]),true},
    }
    buffer:=make([]u8,kai.FRAME_MAX+kai.NOISE_TAG)
    defer delete(buffer)
    for c in cases {
        mine,theirs:=free_port(),free_port()
        job,_:=new(Peer_Job)
        job^={&p,org,{key=downloader.key,ip=kai.ip_of(net.IP4_Loopback),port=u16le(mine),repo=repo,revision=revision},held,theirs}
        sync.atomic_add(&held.users,1)
        sync.atomic_add(&p.serving,1)
        sync.wait_group_add(&p.done,1)
        thread.create_and_start_with_poly_data(job,peer_run,context,self_cleanup=true)
        conn,ce:=kai.conn_meet(mine,{net.IP4_Loopback,theirs},downloader,member.key,true)
        if !testing.expectf(t,ce==.None,"%s: the two meet: %v",c.name,ce) {continue}
        kai.conn_patience(conn,RECEIVE_SLICE)
        testing.expectf(t,kai.conn_send(conn,c.kind,c.body),"%s: it is sent",c.name)
        chunks,lacking,answered:=0,0,false
        for {
            kind,got,ok:=kai.conn_receive(conn,buffer,nil,5*time.Second)
            if !ok {break}
            #partial switch kind {
            case .Chunks: chunks+=int(got[4])
            case .Lack: lacking+=int(got[4])
            case .Ok: answered=true
            }
            if answered {break}
        }
        if c.serves {
            testing.expectf(t,answered && chunks==1 && lacking==1,"%s: %d chunks served and %d lacked",c.name,chunks,lacking)
        } else {
            testing.expectf(t,!answered && chunks==0 && lacking==0,"%s: the meeting ends with nothing served",c.name)
        }
        kai.conn_free(conn)
    }
    sync.atomic_store(&p.stop,true)
    sync.wait_group_wait(&p.done)
    testing.expect_value(t,sync.atomic_load(&counts.sent),i64(1))
}
