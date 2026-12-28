package service

import "base:runtime"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/hub"
import "mirai:kai/remote"

// A server with the services, and both of one lifetime.
@(private)
Rig :: struct {
    using v:Service,
    own:hub.Server,
}

// Starts it on loopback with its folder at <folder>/server (hub.rig_start).
@(private)
rig_start :: proc(t:^testing.T,x:^Rig,folder:string,options:=Options{},
                  core:=hub.Server_Options{cache_quota=hub.CACHE_QUOTA},loc:=#caller_location) -> bool {
    x.config=options
    o:=core
    o.extension=extension(&x.v)
    return hub.rig_start(t,&x.own,folder,o,loc)
}

@(private)
rig_stop :: proc(x:^Rig) {hub.server_stop(&x.own)}

@(private)
rig_name :: proc(x:^Rig) -> string {return hub.rig_name(&x.own)}

@(private)
rig_verify_text :: proc(folder:string) -> (problems:int,text:string) {
    v:Service
    return hub.verify_text(folder,extension(&v))
}

@(private)
rig_verify :: proc(folder:string) -> int {
    n,_:=rig_verify_text(folder)
    return n
}

@(private)
rig_verify_clean :: proc(t:^testing.T,folder:string,loc:=#caller_location) -> bool {
    v:Service
    return hub.verify_clean(t,folder,extension(&v),loc)
}

// Has a sealed package hold other bytes than its digest says.
@(private)
object_swap :: proc(t:^testing.T,sv:^Rig,key:Object_Key,bytes:[]u8,loc:=#caller_location) {
    path:=strings.concatenate({sv.root,"/swap"},context.temp_allocator)
    testing.expect(t,os.write_entire_file(path,bytes)==nil,loc=loc)
    testing.expect_value(t,hub.blob_delete(&sv.blobs,object_name(key)),kai.Error.None,loc=loc)
    testing.expect_value(t,hub.blob_put(&sv.blobs,object_name(key),path),kai.Error.None,loc=loc)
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
