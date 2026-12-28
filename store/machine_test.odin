package store

import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"
import "mirai:std/base"

// The sweep of the machine's store forgets the refs of its caches as its
// policy says and keeps every ref of any other namespace, however old.
@(test)
the_machine_sweep_forgets_old_cache_refs_alone :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"asset-machine-sweep")
    if folder=="" {return}
    s,error:=open(fmt.tprintf("%s/store",folder),context.temp_allocator)
    if !testing.expect_value(t,error,Error.None) {return}
    defer close(&s)
    now:=time.now()
    old:=time.time_add(now,-2*CACHE_TTL)
    cases:=[?]struct{namespace,name:string,at:time.Time,stays:bool}{
        {"cache-meshes","old",old,false},
        {"cache-ddc-0a","old",old,false},
        {"cache-textures","fresh",now,true},
        {"kai","old",old,true},
        {"cachex","old",old,true},
    }
    for c,i in cases {
        object,put_error:=put(&s,transmute([]u8)fmt.tprintf("result %d",i),c.at)
        testing.expect_value(t,put_error,Error.None)
        testing.expect_value(t,ref_set(&s,c.namespace,c.name,object,c.at),Error.None)
    }
    _,swept:=machine_sweep(&s,nil,now)
    testing.expect_value(t,swept,Error.None)
    kept,missing:=os.stat(fmt.tprintf("%s/store/reserve",folder),context.temp_allocator)
    testing.expect(t,missing==nil && kept.size==RESERVE,"the root keeps room for a sweep of a full volume")
    for c in cases {
        _,got:=ref_get(&s,c.namespace,c.name)
        testing.expectf(t,(got==.None)==c.stays,"%s/%s stays: %v",c.namespace,c.name,c.stays)
    }
}

// One rule says the store of the machine to Mirai and to the kai of its own.
@(test)
the_machine_folder_is_one_for_mirai_and_kai :: proc(t:^testing.T) {
    set,_:=os.lookup_env(HOME_ENV,context.temp_allocator)
    home,_:=os.user_home_dir(context.temp_allocator)
    testing.expect_value(t,machine_folder(),set!=""?folder_join(set,"/store"):folder_join(home,"/.kai/store"))
    for folder in ([]string{"/other/kai","/other/kai/","\\other\\kai\\"}) {
        testing.expect_value(t,folder_join(folder,"/store"),"/other/kai/store")
    }
    testing.expect_value(t,folder_join("","/store"),"")
}

// Only where the tests have a machine store of their own (KAI_HOME).
@(test)
the_home_of_the_machine_store_is_made_for_its_user_alone :: proc(t:^testing.T) {
    home,_:=os.lookup_env(HOME_ENV,context.temp_allocator)
    if home=="" || os.exists(home) {return}
    for _ in 0..<2 {
        s,e:=open(machine_folder(),context.temp_allocator)
        if !testing.expect_value(t,e,Error.None) {return}
        close(&s)
        when ODIN_OS!=.Windows {
            info,stat:=os.stat(home,context.temp_allocator)
            testing.expect(t,stat==nil && info.mode&os.Permissions_All=={.Read_User,.Write_User,.Execute_User})
        }
    }
}

// A pack layout of another version moves the packs apart, never the folder
// that holds the device key.
@(test)
the_machine_root_stays_across_layouts :: proc(t:^testing.T) {
    folder:=machine_folder()
    if folder=="" {return}
    versioned:=fmt.tprintf("%s%s",folder,LAYOUT_FOLDER)
    testing.expect_value(t,machine_root(&Store{root=versioned}),folder)
    testing.expect_value(t,machine_root(&Store{root=folder}),folder)
    elsewhere:=fmt.tprintf("/elsewhere/store%s",LAYOUT_FOLDER)
    testing.expect_value(t,machine_root(&Store{root=elsewhere}),elsewhere)
}
