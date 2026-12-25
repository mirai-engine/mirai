package remote

import "core:fmt"
import "core:net"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "mirai:kai"
import "mirai:std/base"
import "mirai:store"
import "mirai:transport"

// Two machines and the server that introduces them.
@(private="file")
Pair :: struct {
    server:kai.Link,
    ends:[2]^kai.Conn,
    nodes:[2]transport.Key,
}

@(private="file")
pair_open :: proc(t:^testing.T,p:^Pair,ids:[2]kai.Identity) -> bool {
    identity:=kai.identity_make()
    if !testing.expect(t,kai.link_bind(&p.server,net.IP4_Loopback,0) && kai.link_serve(&p.server,identity,8)) {return false}
    for &c,i in p.ends {
        e:kai.Error
        c,e=kai.conn_dial(fmt.tprintf("127.0.0.1:%d",kai.link_port(&p.server)),ids[i],identity.key)
        if !testing.expect_value(t,e,kai.Error.None) {return false}
        p.nodes[i]=c.link.endpoint.desc.identity.public
    }
    kai.link_introduce(&p.server,p.nodes[0],p.nodes[1],.Direct)
    return true
}

@(private="file")
pair_close :: proc(p:^Pair) {
    for c in p.ends {if c!=nil {kai.conn_free(c)}}
    kai.link_stop(&p.server)
}

// A member that serves the files of a revision ends a meeting at the first
// message that is not a Get of that team and repository read whole: of another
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
    team,other:=kai.Team_Id{0=1},kai.Team_Id{0=2}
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
        {"a message that is no Get",.Graph,body(id,team[:],repo[:],revision[:],{0,0}),false},
        {"a Get with no id",.Get,{1,0},false},
        {"a Get cut short of its team",.Get,body(id,team[:9]),false},
        {"a Get of another team",.Get,body(id,other[:],repo[:],{0,0}),false},
        {"a Get of another repository",.Get,body(id,team[:],elsewhere[:],{0,0}),false},
        {"a Get with a count past its addresses",.Get,body(id,team[:],repo[:],{2,0},served[:]),false},
        {"a Get of more than one asks",.Get,body(id,team[:],repo[:],many),false},
        {"a Get with bytes after it",.Get,body(id,team[:],repo[:],{1,0},served[:],{0}),false},
        {"a Get read whole",.Get,body(id,team[:],repo[:],{2,0},served[:],private[:]),true},
    }
    buffer:=make([]u8,kai.FRAME_MAX)
    defer delete(buffer)
    pair:Pair
    defer pair_close(&pair)
    if !pair_open(t,&pair,{downloader,member}) {return}
    for c in cases {
        job,_:=new(Peer_Job)
        job^={&p,team,{source={downloader.key,pair.nodes[0]},repo=repo,revision=revision},held,kai.link_hold(pair.ends[1])}
        sync.atomic_add(&held.users,1)
        sync.atomic_add(&p.serving,1)
        sync.wait_group_add(&p.done,1)
        thread.create_and_start_with_poly_data(job,peer_run,context,self_cleanup=true)
        conn,ce:=kai.conn_meet(pair.ends[0],pair.nodes[1],member.key)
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

@(test)
ddc_rejects_corrupt_unsolicited_and_over_budget_chunks :: proc(t:^testing.T) {
    s,se:=store.open(base.test_folder(t,"ddc-chunks"))
    if !testing.expect_value(t,se,store.Error.None) {return}
    defer store.close(&s)
    wanted:=store.address_of_bytes({1,2,3})
    for tc in ([]struct{address:store.Hash,bytes:int,corrupt:bool}{
        {wanted,3,true},{{0=7},3,false},{wanted,2,false},{wanted,3,false},
    }) {
        w:=kai.writer_make(context.temp_allocator)
        kai.write_value(&w,u16le(1))
        kai.write_value(&w,tc.address)
        kai.write_value(&w,u8(store.CODEC_NONE))
        kai.write_value(&w,u32le(3))
        kai.write_value(&w,u32le(3))
        kai.write_bytes(&w,{1,2,tc.corrupt?4:3})
        f:Fake
        script :: proc(f:^Fake,c:^kai.Conn) {
            buffer:=make([]u8,kai.FRAME_MAX,context.temp_allocator)
            if _,id,_,ok:=fake_receive(f,c,buffer);ok {
                fake_send(c,.Chunks,id,(^kai.Writer)(f.data).data[:])
                fake_send(c,.Ok,id,{1,0,0,0,0,0,0,0})
            }
        }
        if !testing.expect(t,fake_start(&f,script,&w)) {return}
        defer fake_stop(&f)
        l:Session
        if !testing.expect_value(t,session_open_guest(&l,fake_name(&f)),kai.Error.None) {return}
        defer session_close(&l)
        l.ddc=&DDC_Receive{remaining=tc.bytes,requested=make(map[store.Hash]u32,context.temp_allocator)}
        lacking:=make([dynamic]store.Hash,context.temp_allocator)
        e:=get(&l,&s,{0=1},kai.CACHE,{wanted},&lacking)
        valid:=tc.address==wanted && tc.bytes==3 && !tc.corrupt
        testing.expect_value(t,e,valid?kai.Error.None:kai.Error.Corrupt)
        testing.expect_value(t,store.chunk_here(&s,wanted),valid)
    }
}

@(test)
ddc_meeting_ends_at_the_shared_deadline :: proc(t:^testing.T) {
    ids:=[2]kai.Identity{kai.identity_make(),kai.identity_make()}
    pair:Pair
    defer pair_close(&pair)
    if !pair_open(t,&pair,ids) {return}
    // The other is there and lets nobody in.
    began:=time.tick_now()
    _,e:=kai.conn_meet(pair.ends[0],pair.nodes[1],ids[1].key,nil,DDC_PEER_TIMEOUT)
    testing.expect(t,e==.Missing || e==.Unreachable)
    testing.expect(t,time.tick_since(began)<DDC_PEER_TIMEOUT+300*time.Millisecond)
}

// A member serves the outputs of its store another asks, and never a shader:
// who asks one refuses to, and one that is asked all the same ends the meeting.
@(test)
a_member_never_serves_a_shader :: proc(t:^testing.T) {
    TEAM :: kai.Team_Id{0=1}
    TOOLCHAIN :: store.Hash{0=5}
    folder:=base.test_folder(t,"kai-peer-shader")
    p:Peers
    s,se:=store.open(folder)
    if !testing.expect_value(t,se,store.Error.None) {return}
    defer store.close(&s)
    p.s=&s
    counts:Peers_Counts
    p.counts=&counts
    key:=store.Hash{0=9}
    output,_:=store.put(&s,{1,2,3})
    name:[64]u8
    testing.expect_value(t,store.ref_set(&s,ddc_namespace(TEAM,TOOLCHAIN),store.hex(key,&name),output),store.Error.None)
    f:Fake
    if !testing.expect(t,fake_start(&f,proc(f:^Fake,c:^kai.Conn) {
        buffer:=make([]u8,kai.FRAME_MAX,context.temp_allocator)
        out,e:=kai.chunk_out_make(c,.Chunks,nil,context.temp_allocator)
        if e!=.None {return}
        ddc_serve((^Peers)(f.data),c,TEAM,TOOLCHAIN,buffer,&out,time.tick_add(time.tick_now(),2*time.Second))
    },&p,2)) {return}
    defer fake_stop(&f)
    for shader in ([2]bool{false,true}) {
        l:Session
        if !testing.expect_value(t,session_open(&l,fake_name(&f),kai.identity_make()),kai.Error.None) {return}
        defer session_close(&l)
        got:[1]store.Hash
        e:=cache_get(&l,TEAM,{key},got[:],shader)
        testing.expectf(t,shader?e==.Unreachable && got[0]=={}:e==.None && got[0]==output,"shader %v: %v %v",shader,e,got[0])
    }
    l:=Session{ddc=&DDC_Receive{}}
    got:[1]store.Hash
    testing.expect_value(t,cache_get(&l,TEAM,{key},got[:],true),kai.Error.Unauthorized)
}

@(test)
only_the_primary_download_reuses_returned_batches :: proc(t:^testing.T) {
    l:Session
    sh:=Share{l=&l,back=make([dynamic]store.Hash,context.temp_allocator)}
    append(&sh.back,store.Hash{0=1})
    for role in ([]Share_Role{.Upload,.Source,.Download}) {
        batch,ok:=share_take(&sh,role)
        if role==.Download {
            testing.expect(t,ok && len(batch)==1 && batch[0][0]==1 && len(sh.back)==0)
        } else {testing.expect(t,!ok && len(sh.back)==1)}
    }
}
