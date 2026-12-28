package service

import "base:runtime"
import "core:crypto"
import "core:fmt"
import "core:strings"
import "core:testing"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/hub"
import "mirai:kai/remote"
import "mirai:store"

// A server with the services, and both of one lifetime.
@(private)
Rig :: struct {
    using v:Service,
    own:hub.Server,
}

// Starts it on loopback with its folder at <folder>/server.
@(private)
rig_start :: proc(t:^testing.T,x:^Rig,folder:string,options:=Options{},
                  core:=hub.Server_Options{cache_quota=hub.CACHE_QUOTA},loc:=#caller_location) -> bool {
    x.config=options
    o:=core
    o.extension=extension(&x.v)
    o.root,o.host,o.port,o.open=rig_root(folder),"127.0.0.1",-1,true
    why,ok:=hub.server_start(&x.own,o)
    return testing.expectf(t,ok,"the server starts: %s",why,loc=loc)
}

@(private)
rig_stop :: proc(x:^Rig) {hub.server_stop(&x.own)}

@(private)
rig_name :: proc(x:^Rig) -> string {return hub.server_name(&x.own,fmt.tprintf("127.0.0.1:%d",x.own.port))}

@(private)
rig_root :: proc(folder:string) -> string {return fmt.tprintf("%s/server",folder)}

// A text of size bytes no chunk of which repeats.
@(private)
rig_noise :: proc(size:int) -> string {
    noise:=make([]u8,size,context.temp_allocator)
    crypto.rand_bytes(noise)
    return string(noise)
}

// The first commit of files (path, text, by path) in s, signed by identity.
@(private)
rig_commit :: proc(t:^testing.T,s:^store.Store,identity:^kai.Identity,files:[][2]string,loc:=#caller_location) -> kai.Revision {
    list:=make([dynamic]kai.File,context.temp_allocator)
    for f in files {
        address,e:=store.put(s,transmute([]u8)f[1])
        testing.expect_value(t,e,store.Error.None,loc)
        append(&list,kai.File{path=f[0],kind=.File,address=address,size=u64(len(f[1]))})
    }
    tree,te:=kai.tree_build(s,list[:])
    testing.expect_value(t,te,kai.Error.None,loc)
    c:=kai.Commit{id=kai.random_id(kai.Commit_Id),tree=tree,author=identity.key,created=1,written=1,description="work"}
    revision,ce:=kai.commit_put(s,&c,identity)
    testing.expect_value(t,ce,kai.Error.None,loc)
    testing.expect_value(t,store.commit(s),store.Error.None,loc)
    return revision
}

@(private)
rig_verify_text :: proc(folder:string) -> (problems:int,text:string) {
    v:Service
    b:=strings.builder_make(context.temp_allocator)
    problems=hub.server_verify(rig_root(folder),strings.to_writer(&b),{},extension(&v))
    return problems,strings.to_string(b)
}

@(private)
rig_verify :: proc(folder:string) -> int {
    n,_:=rig_verify_text(folder)
    return n
}

@(private)
rig_verify_clean :: proc(t:^testing.T,folder:string,loc:=#caller_location) -> bool {
    problems,text:=rig_verify_text(folder)
    return testing.expectf(t,problems==0,"the server's folder verifies clean: %d problems\n%s",problems,text,loc=loc)
}

// Makes the device of l the first of a new account.
@(private)
rig_join :: proc(t:^testing.T,x:^Rig,l:^remote.Session,handle:string,name:="Someone",device:="Desktop",
                 loc:=#caller_location) -> kai.Principal_Id {
    made,e:=remote.user_register(l,handle,name,device,x.own.operator)
    testing.expectf(t,e==.None,"%s: %v %s",handle,e,l.why,loc=loc)
    return made.user
}

// Links the device of l to the account of owner, as their people do.
@(private)
rig_pair :: proc(t:^testing.T,owner,l:^remote.Session,device:string,loc:=#caller_location) -> bool {
    x,e:=remote.pair_start(l,device)
    if !testing.expectf(t,e==.None,"%s: %v %s",device,e,l.why,loc=loc) {return false}
    label,ae:=remote.pair_approve(owner,x.code)
    return testing.expectf(t,ae==.None && label==device,"%s: %v %s",device,ae,owner.why,loc=loc)
}

// An account of the documents b holds, for what has no connection.
@(private)
docs_user :: proc(t:^testing.T,b:authority.Backing,key:kai.Key,handle:string,loc:=#caller_location) -> kai.Principal_Id {
    id:=kai.random_id(kai.Principal_Id)
    testing.expect_value(t,authority.user_create(b,id,handle,"Someone",{key=key,name="Desktop",added_at=1}),
                         authority.Error.None,loc=loc)
    return id
}

// Documents in the temp allocator.
@(private)
Docs :: struct {
    held:map[string]^Doc,
    conflict:string, // the next write of it loses to another
    raced:proc(b:authority.Backing,key:kai.Key), // that other, or nil
    key:kai.Key,
}
@(private)
Doc :: struct {data:[]u8,v:authority.Version}

@(private)
docs_at :: proc(d:^Docs,name:string) -> ^Doc {
    if d.held==nil {d.held=make(map[string]^Doc,context.temp_allocator)}
    if name not_in d.held {d.held[name]=new(Doc,context.temp_allocator)}
    return d.held[name]
}

@(private)
docs_backing :: proc(d:^Docs) -> authority.Backing {
    return {data=d,get=proc(data:rawptr,name:string,allocator:runtime.Allocator) -> ([]u8,authority.Version,authority.Error) {
        x:=docs_at((^Docs)(data),name)
        if len(x.data)==0 {return nil,{},.Missing}
        return x.data,x.v,.None
    },put=proc(data:rawptr,name:string,bytes:[]u8,expect:authority.Version) -> (authority.Version,authority.Error) {
        d:=(^Docs)(data)
        if name==d.conflict {
            d.conflict=""
            if d.raced!=nil {d.raced(docs_backing(d),d.key)}
            return {},.Conflict
        }
        x:=docs_at(d,name)
        if x.v!=expect {return {},.Conflict}
        x.data=bytes
        x.v[0]+=1
        return x.v,.None
    }}
}
