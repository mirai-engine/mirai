package store

import "core:strings"
import "core:testing"
import "core:time"
import "mirai:std/base"

// Two stores of one lender hold what each was given and nothing of the other,
// and what is alike in them is there once, as long as one of them holds it.
@(test)
stores_of_one_lender_keep_what_is_alike_once :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"store-lend")
    now:=time.now()
    pool,pe:=open(strings.concatenate({folder,"/","pool"},context.temp_allocator))
    if !testing.expect_value(t,pe,Error.None) {return}
    defer close(&pool)
    shared:=test_bytes(3*CHUNK_MAX,1)
    texts:=[2][]u8{test_bytes(CHUNK_MAX,2),test_bytes(CHUNK_MAX,3)}
    s:[2]Store
    roots:[2][2]Hash
    for &x,i in s {
        x,pe=open(strings.concatenate({folder,"/",i==0?"one":"two"},context.temp_allocator))
        if !testing.expect_value(t,pe,Error.None) {return}
        // The first kept its own copies before there was a lender.
        if i==1 {lender_set(&x,lender_of(&pool))}
        for data,k in ([2][]u8{shared,texts[i]}) {
            roots[i][k],pe=test_put(&x,data)
            testing.expect_value(t,pe,Error.None)
            testing.expect_value(t,ref_set(&x,"files",k==0?"shared":"own",roots[i][k]),Error.None)
        }
    }
    testing.expect(t,roots[0][0]==roots[1][0],"an object is the same with a lender")
    lender_set(&s[0],lender_of(&pool))
    before,_:=usage(&s[0])
    testing.expect(t,before.bytes>i64(len(shared)))
    later:=time.time_add(now,2*GRACE)
    swept,se:=sweep(&s[0],nil,{now=later,whole=true})
    testing.expectf(t,se==.None && !swept.incomplete && !swept.busy,"%v %v",se,swept)
    after,_:=usage(&s[0])
    testing.expectf(t,after.bytes<20_000,"a sweep gives the lender what the store kept: %d bytes stay",after.bytes)
    held,_:=usage(&pool)
    whole:=i64(len(shared)+len(texts[0])+len(texts[1]))
    testing.expectf(t,held.bytes>=whole && held.bytes<whole+100_000,"%d bytes at the lender of %d distinct",held.bytes,whole)
    for &x,i in s {
        test_object_bytes(t,&x,roots[i][0],shared)
        test_object_bytes(t,&x,roots[i][1],texts[i])
        bytes,le:=lent(&x,nil)
        testing.expectf(t,le==.None && bytes>=i64(len(shared)+len(texts[i])),"what one holds counts whole: %d",bytes)
        // It is there, and not this store's.
        testing.expect(t,!chunk_has(&x,address_of_bytes(texts[1-i][:chunk_cut(texts[1-i])])))
    }
    // Damage at the lender is found by who holds the chunk, and mended by putting it again.
    scrubbed,ce:=scrub(&s[1],max(i64),{read_only=true,unsealed=true})
    testing.expect(t,ce==.None && scrubbed.damaged==0 && scrubbed.chunks>8)
    // One lets go of all; what the other holds stays.
    for name in ([]string{"shared","own"}) {testing.expect_value(t,ref_remove(&s[0],"files",name),Error.None)}
    swept,se=sweep(&s[0],nil,{now=time.time_add(later,2*GRACE),reclaim=true,whole=true})
    testing.expect_value(t,se,Error.None)
    chunks:=make(map[Hash]struct{},context.temp_allocator)
    for &x in s {
        _,le:=lent(&x,&chunks)
        testing.expect_value(t,le,Error.None)
    }
    swept,se=sweep(&pool,nil,{now=time.time_add(later,4*GRACE),reclaim=true,whole=true,chunks=chunks})
    testing.expectf(t,se==.None && !swept.incomplete,"%v %v",se,swept)
    held,_=usage(&pool)
    testing.expectf(t,held.bytes<i64(len(shared)+len(texts[1]))+100_000,"%d bytes stay",held.bytes)
    test_object_bytes(t,&s[1],roots[1][0],shared)
    test_object_bytes(t,&s[1],roots[1][1],texts[1])
    // It opens again as it was, and without its lender it says what it lacks.
    close(&s[1])
    s[1],pe=open(strings.concatenate({folder,"/","two"},context.temp_allocator))
    testing.expect_value(t,pe,Error.None)
    buffer:[CHUNK_MAX]u8
    first:=address_of_bytes(texts[1][:chunk_cut(texts[1])])
    testing.expect(t,chunk_has(&s[1],first))
    _,missing:=chunk_read(&s[1],first,buffer[:])
    testing.expect_value(t,missing,Error.Missing)
    lender_set(&s[1],lender_of(&pool))
    test_object_bytes(t,&s[1],roots[1][1],texts[1])
    for &x in s {close(&x)}
}
