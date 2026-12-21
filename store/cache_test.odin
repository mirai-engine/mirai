package store

import "core:fmt"
import "core:testing"
import "core:time"
import "mirai:std/base"

// Refs of caches aged 20 days, 10 days, 2 hours and 1 minute, each naming
// 100 KiB: what goes is what is older than the ttl and, at the budget, the
// oldest until the rest are CACHE_LOW percent of it, whichever takes more.
@(test)
cache_refs_go_by_age_and_by_budget_oldest_first :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"store-cache-expire");if folder=="" {return}
    s,ok:=test_store(t,folder);if !ok {return}
    defer close(&s)
    now:=time.now()
    SIZE :: 100<<10
    DAY :: 24*time.Hour
    ages:=[4]time.Duration{20*DAY,10*DAY,2*time.Hour,time.Minute}
    names:=[4]string{"d","c","b","a"} // not in the order of their age
    for age,i in ages {
        at:=time.time_add(now,-age)
        object,error:=test_put(&s,test_bytes(SIZE,u64(i)+1),at)
        testing.expect_value(t,error,Error.None)
        testing.expect_value(t,ref_set(&s,i%2==0?"cache-a":"cache-b",names[i],object,at),Error.None)
    }
    testing.expect_value(t,ref_set(&s,"library","kept",{1=1},time.time_add(now,-30*DAY)),Error.None)
    refs,error:=cache_refs(&s,{"cache-a","cache-b"})
    if !testing.expect_value(t,error,Error.None) || !testing.expect_value(t,len(refs),4) {return}
    for x,i in refs {testing.expectf(t,x.name==names[i],"oldest first: %d is %s",i,x.name)}
    cases:=[?]struct{policy:Cache_Policy,going:int}{
        {{},0},
        {{ttl=CACHE_TTL},1},
        {{ttl=30*time.Minute},3},
        {{ttl=CACHE_TTL,budget=1<<40},1},
        // 400 KiB against 300: down to 255 KiB, the two oldest.
        {{budget=300<<10},2},
        {{ttl=DAY,budget=300<<10},2},
        {{ttl=30*time.Minute,budget=300<<10},3},
        {{budget=50<<10},4},
    }
    for c,i in cases {
        testing.expectf(t,cache_expiring(&s,refs,now,c.policy)==c.going,"case %d: %v goes %d, not %d",i,c.policy,c.going,cache_expiring(&s,refs,now,c.policy))
    }
    // A ref set again since it was listed stays.
    testing.expect_value(t,ref_set(&s,"cache-b","c",refs[0].hash,now),Error.None)
    removed,forget_error:=cache_forget(&s,refs[:2])
    testing.expect(t,forget_error==.None && removed==1,fmt.tprintf("%v %d",forget_error,removed))
    _,gone:=ref_get(&s,"cache-a","d")
    _,stays:=ref_get(&s,"cache-b","c")
    _,other:=ref_get(&s,"library","kept")
    testing.expect(t,gone==.Missing && stays==.None && other==.None)
}

// A read sets a ref of a cache again only once it is CACHE_TOUCH old.
@(test)
a_cache_read_sets_a_stale_ref_again :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"store-cache-touch");if folder=="" {return}
    s,ok:=test_store(t,folder);if !ok {return}
    defer close(&s)
    now:=time.now()
    object,_:=test_put(&s,transmute([]u8)string("result"))
    cases:=[?]struct{name:string,age:time.Duration,touched:bool}{
        {"fresh",time.Minute,false},
        {"edge",CACHE_TOUCH,true},
        {"stale",3*CACHE_TOUCH,true},
    }
    for c in cases {
        set:=time.time_add(now,-c.age)
        testing.expect_value(t,ref_set(&s,"cache-x",c.name,object,set),Error.None)
        got,error:=cache_get(&s,"cache-x",c.name,now)
        testing.expect(t,error==.None && got==object,c.name)
        _,at,_:=ref_get_time(&s,"cache-x",c.name)
        testing.expectf(t,(at==now._nsec)==c.touched && (at==set._nsec)==!c.touched,"%s: set at %d",c.name,at)
    }
    _,missing:=cache_get(&s,"cache-x","none",now)
    testing.expect_value(t,missing,Error.Missing)
}
