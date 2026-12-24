package kai

import "base:runtime"
import "core:crypto"
import "core:fmt"
import "core:math/rand"
import "core:mem"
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

// A commit of files (path, text) in s, signed by identity.
@(private="file")
commit_of :: proc(t:^testing.T,s:^store.Store,identity:^Identity,files:[][2]string) -> Revision {
    list:=make([dynamic]File,context.temp_allocator)
    for f in files {
        address,e:=store.put(s,transmute([]u8)f[1])
        testing.expect_value(t,e,store.Error.None)
        append(&list,File{path=f[0],kind=.File,address=address,size=u64(len(f[1]))})
    }
    slice.sort_by(list[:],proc(a,b:File) -> bool {return a.path<b.path})
    tree,te:=tree_build(s,list[:])
    testing.expect_value(t,te,Error.None)
    c:=Commit{id=random_id(Commit_Id),tree=tree,author=identity.key,created=1,written=1,description="work"}
    revision,ce:=commit_put(s,&c,identity)
    testing.expect_value(t,ce,Error.None)
    testing.expect_value(t,store.commit(s),store.Error.None)
    return revision
}

// The handshake proves each end's device key over the transcript both see,
// with X25519 and ML-KEM-768 both in its keys: a byte changed in any message,
// a responder that is not the key expected, or a man in the middle that runs
// a handshake with each end, ends it. Sealed frames open only in order and only
// unchanged.
@(test)
noise_pq_handshake_proves_both_keys_and_refuses_tampering :: proc(t:^testing.T) {
    alice,bob,mallory:=identity_make(),identity_make(),identity_make()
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
    revision:=commit_of(t,&a,&identity,{{"big.bin",string(big)},{"small.txt","hello"}})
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
    net.send_tcp(client,transmute([]u8)string(WIRE_BANNER))
    net.send_tcp(client,garbage[:])
    net.shutdown(client,.Send)
    c,e:=conn_accept(socket,remote,identity_make())
    testing.expect(t,c==nil && e==.Unauthorized,"the handshake fails")
    testing.expect(t,net.set_option(socket,.TCP_Nodelay,true)==nil,"the socket is still open")
    net.close(socket)
}

// An end that speaks another wire is told so at once, whichever end began:
// what it sends first is not this wire's banner, and nothing waits on a
// handshake that cannot end.
@(test)
an_end_of_another_wire_is_a_version_mismatch_at_once :: proc(t:^testing.T) {
    Case :: struct {name:string,initiator:bool,first:string,want:Error}
    // The older wire sent its first handshake message with nothing before it.
    old:[NOISE_MSG1]u8
    for &b,k in old {b=u8(k*7+1)}
    cases:=[]Case{
        {"an older end that dials",false,string(old[:]),.Version},
        {"an older end that answers",true,string(old[:]),.Version},
        {"an end of the wire before",true,"KAI0022\n",.Version},
        {"an end of a wire to come",false,"KAI0024\n",.Version},
        {"an end that says half a banner and leaves",true,"KAI0",.Unreachable},
        {"an end that says nothing and leaves",false,"",.Unreachable},
    }
    for cs in cases {
        listener,le:=net.listen_tcp({net.IP4_Loopback,0})
        if !testing.expect(t,le==nil,"listens") {return}
        bound,_:=net.bound_endpoint(listener)
        client,ce:=net.dial_tcp_from_address_and_port(net.IP4_Loopback,bound.port)
        if !testing.expect(t,ce==nil,"dials") {return}
        socket,remote,ae:=net.accept_tcp(listener)
        if !testing.expect(t,ae==nil,"accepts") {return}
        net.send_tcp(client,transmute([]u8)cs.first)
        net.shutdown(client,.Send)
        began:=time.tick_now()
        c,e:=conn_open(socket,remote,identity_make(),{},cs.initiator)
        testing.expectf(t,c==nil && e==cs.want,"%s: %v",cs.name,e)
        testing.expectf(t,time.tick_since(began)<HANDSHAKE_SECONDS*time.Second/2,"%s: it is told at once",cs.name)
        net.close(socket)
        net.close(client)
        net.close(listener)
    }
}

// Two ends of different wires that meet are each told Version, whichever
// began and however soon the other closes: neither takes it for a line that
// carries nothing.
@(test)
two_ends_of_different_wires_are_each_told_so :: proc(t:^testing.T) {
    End :: struct {socket:net.TCP_Socket,remote:net.Endpoint,initiator:bool,error:Error}
    for round in 0..<40 {
        listener,le:=net.listen_tcp({net.IP4_Loopback,0})
        if !testing.expect(t,le==nil,"listens") {return}
        bound,_:=net.bound_endpoint(listener)
        client,ce:=net.dial_tcp_from_address_and_port(net.IP4_Loopback,bound.port)
        if !testing.expect(t,ce==nil,"dials") {return}
        socket,remote,ae:=net.accept_tcp(listener)
        if !testing.expect(t,ae==nil,"accepts") {return}
        // The end of the other wire, which closes as soon as it knows.
        other:=End{socket=socket,remote=remote,initiator=round%2==0}
        run:=thread.create_and_start_with_poly_data(&other,proc(x:^End) {
            c:^Conn
            c,x.error=conn_open(x.socket,x.remote,identity_make(),{},x.initiator,"KAI0024\n")
            if c!=nil {conn_release(c)}
            net.close(x.socket)
        },context)
        c,e:=conn_open(client,bound,identity_make(),{},!other.initiator)
        thread.join(run)
        thread.destroy(run)
        testing.expectf(t,c==nil && e==.Version && other.error==.Version,"round %d: this end %v, the other %v",round,e,other.error)
        if c!=nil {conn_release(c)}
        net.close(client)
        net.close(listener)
    }
}

// An end that says nothing, or that lets its bytes fall one by one, is waited
// for as long as the caller said from its dial, and no longer.
@(test)
a_handshake_ends_by_its_deadline_however_the_other_end_sends :: proc(t:^testing.T) {
    Other :: struct {listener:net.TCP_Socket,drips:bool}
    for drips in ([]bool {false,true}) {
        listener,le:=net.listen_tcp({net.IP4_Loopback,0})
        if !testing.expect(t,le==nil,"listens") {return}
        bound,_:=net.bound_endpoint(listener)
        other:=Other{listener,drips}
        run:=thread.create_and_start_with_poly_data(&other,proc(x:^Other) {
            socket,_,e:=net.accept_tcp(x.listener)
            if e!=nil {return}
            defer net.close(socket)
            if !x.drips {
                // Says nothing until the other end is gone.
                rest:[256]u8
                for {
                    if n,re:=net.recv_tcp(socket,rest[:]);re!=nil || n<=0 {return}
                }
            }
            banner:=WIRE_BANNER
            net.send_tcp(socket,transmute([]u8)banner)
            for began:=time.tick_now();time.tick_since(began)<3*time.Second; {
                if _,se:=net.send_tcp(socket,{0x5a});se!=nil {return}
                time.sleep(40*time.Millisecond)
            }
        },context)
        began:=time.tick_now()
        c,e:=conn_dial(fmt.tprintf("127.0.0.1:%d",bound.port),identity_make(),{},nil,400*time.Millisecond)
        took:=time.tick_since(began)
        testing.expectf(t,c==nil && e==.Unreachable && took>=300*time.Millisecond && took<1500*time.Millisecond,"drips %v: %v after %v",drips,e,took)
        if c!=nil {conn_free(c)}
        thread.join(run)
        thread.destroy(run)
        net.close(listener)
    }
}

@(test)
a_watch_waits_for_a_split_frame_even_after_the_poll_interval :: proc(t:^testing.T) {
    listener,le:=net.listen_tcp({net.IP4_Loopback,0})
    if !testing.expect(t,le==nil) {return}
    defer net.close(listener)
    bound,_:=net.bound_endpoint(listener)
    client,ce:=net.dial_tcp_from_address_and_port(net.IP4_Loopback,bound.port)
    if !testing.expect(t,ce==nil) {return}
    defer net.close(client)
    socket,_,ae:=net.accept_tcp(listener)
    if !testing.expect(t,ae==nil) {return}
    defer net.close(socket)
    net.set_option(socket,.Receive_Timeout,5*time.Millisecond)
    if !testing.expect(t,raw_send(client,{1})) {return}
    run:=thread.create_and_start_with_poly_data(&client,proc(c:^net.TCP_Socket) {
        time.sleep(75*time.Millisecond)
        raw_send(c^,{2,3,4})
    })
    defer {thread.join(run);thread.destroy(run)}
    header:[4]u8
    begun:time.Tick
    c:=Conn{socket=socket}
    testing.expect(t,raw_receive(&c,header[:],&begun,nil,10*time.Millisecond)==.Some)
    testing.expect(t,header==([4]u8{1,2,3,4}))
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

@(private="file")
Meeting_End :: struct {
    port,other:int,
    identity:Identity,
    expect:Key,
    sent:[]u8,
    asked:int,
}

@(private="file")
test_free_port :: proc() -> int {
    any,_:=net.create_socket(.IP4,.TCP)
    socket:=any.(net.TCP_Socket)
    defer net.close(socket)
    net.bind(socket,{net.IP4_Loopback,0})
    bound,_:=net.bound_endpoint(socket)
    return bound.port
}

// Two machines that connect to each other at once hold one connection with
// the buffers they asked for, so a message larger than a system's default
// window crosses it at once.
@(test)
a_meeting_carries_a_message_larger_than_a_default_window :: proc(t:^testing.T) {
    a,b:=identity_make(),identity_make()
    sent:=make([]u8,900<<10)
    defer delete(sent)
    for &v,i in sent {v=u8(i*31)}
    end:=Meeting_End{port=test_free_port(),other=test_free_port(),identity=b,expect=a.key,sent=sent}
    serving:=thread.create_and_start_with_poly_data(&end,proc(end:^Meeting_End) {
        c,e:=conn_meet(end.port,{net.IP4_Loopback,end.other},end.identity,end.expect,false)
        if e!=.None {return}
        defer conn_free(c)
        buffer:=make([]u8,FRAME_MAX+NOISE_TAG)
        defer delete(buffer)
        conn_patience(c,200*time.Millisecond)
        if _,body,ok:=conn_receive(c,buffer,nil,5*time.Second);ok {
            end.asked=len(body)
            conn_send(c,.Chunks,end.sent)
            conn_receive(c,buffer,nil,5*time.Second)
        }
    })
    defer {
        thread.join(serving)
        thread.destroy(serving)
    }
    c,e:=conn_meet(end.other,{net.IP4_Loopback,end.port},a,b.key,true)
    if !testing.expect_value(t,e,Error.None) {return}
    defer conn_free(c)
    any,_:=net.create_socket(.IP4,.TCP)
    plain:=any.(net.TCP_Socket)
    defer net.close(plain)
    for option in ([]net.Socket_Option{.Receive_Buffer_Size,.Send_Buffer_Size}) {
        held,_:=base.socket_option_read(c.socket,option)
        usual,_:=base.socket_option_read(plain,option)
        testing.expectf(t,held>usual && held<=2*(4<<20),"%v of a connection is what it asked, or the system's most: %d, plain %d",option,held,usual)
    }
    buffer:=make([]u8,FRAME_MAX+NOISE_TAG)
    defer delete(buffer)
    conn_patience(c,200*time.Millisecond)
    testing.expect(t,conn_send(c,.Get,sent[:3000]))
    started:=time.tick_now()
    kind,body,ok:=conn_receive(c,buffer,nil,5*time.Second)
    testing.expect(t,ok && kind==.Chunks && slice.equal(body,sent),"the message arrives whole")
    testing.expectf(t,time.tick_since(started)<2*time.Second,"and at once: %v",time.tick_since(started))
    testing.expect_value(t,end.asked,3000)
}
