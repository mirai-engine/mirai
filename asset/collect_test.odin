package asset

import "core:fmt"
import "core:testing"
import "core:time"
import "mirai:std/base"
import "mirai:store"

// The sweep of the machine's store forgets the refs of its caches as its
// policy says and keeps every ref of any other namespace, however old.
@(test)
the_machine_sweep_forgets_old_cache_refs_alone :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"asset-machine-sweep")
    if folder=="" {return}
    s,error:=store.open(fmt.tprintf("%s/store",folder),context.temp_allocator)
    if !testing.expect_value(t,error,store.Error.None) {return}
    defer store.close(&s)
    now:=time.now()
    old:=time.time_add(now,-2*store.CACHE_TTL)
    cases:=[?]struct{namespace,name:string,at:time.Time,stays:bool}{
        {"cache-meshes","old",old,false},
        {"cache-ddc-0a","old",old,false},
        {"cache-textures","fresh",now,true},
        {"kai","old",old,true},
        {"cachex","old",old,true},
    }
    for c,i in cases {
        object,put_error:=store.put(&s,transmute([]u8)fmt.tprintf("result %d",i),c.at)
        testing.expect_value(t,put_error,store.Error.None)
        testing.expect_value(t,store.ref_set(&s,c.namespace,c.name,object,c.at),store.Error.None)
    }
    _,swept:=store_sweep(&s,nil,now)
    testing.expect_value(t,swept,store.Error.None)
    for c in cases {
        _,got:=store.ref_get(&s,c.namespace,c.name)
        testing.expectf(t,(got==.None)==c.stays,"%s/%s stays: %v",c.namespace,c.name,c.stays)
    }
}
