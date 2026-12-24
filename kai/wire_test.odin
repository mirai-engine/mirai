package kai

import "base:runtime"
import "core:fmt"
import "core:math/rand"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:thread"
import "mirai:std/base"
import "mirai:store"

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
