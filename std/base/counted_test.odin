package base

import "core:mem"
import "core:testing"

@(test)
a_counted_allocator_counts_what_it_holds_whatever_frees_or_resizes_it :: proc(t:^testing.T) {
    c:Counted
    counted_init(&c,context.allocator)
    a:=counted_allocator(&c)
    testing.expect_value(t,counted_bytes(&c),i64(0))

    wide,wide_error:=mem.alloc_bytes(100,64,a)
    testing.expect(t,wide_error==nil && len(wide)==100)
    testing.expect(t,uintptr(raw_data(wide))%64==0,"the bytes keep the alignment asked")
    for b in wide {testing.expect_value(t,b,u8(0))}
    testing.expect_value(t,counted_bytes(&c),i64(100+64))

    items:=make([dynamic]u64,a)
    for i in 0..<1000 {append(&items,u64(i))}
    for item,i in items {testing.expect_value(t,item,u64(i))}
    testing.expect(t,counted_bytes(&c)>=i64(100+64+8000))

    // A free without a size, as free() gives it, is counted by what the allocation carries.
    free(raw_data(wide),a)
    held:=counted_bytes(&c)
    testing.expect(t,held>=8000)

    grown,grow_error:=mem.resize_bytes(nil,32,8,a)
    testing.expect(t,grow_error==nil)
    for &b,i in grown {b=u8(i)}
    // A wider alignment than its bytes were made with moves them.
    grown,grow_error=mem.resize_bytes(grown,4096,256,a)
    testing.expect(t,grow_error==nil && uintptr(raw_data(grown))%256==0)
    for i in 0..<32 {testing.expect_value(t,grown[i],u8(i))}
    for i in 32..<4096 {testing.expect_value(t,grown[i],u8(0))}
    testing.expect_value(t,counted_bytes(&c),held+4096+256)
    grown,grow_error=mem.resize_bytes(grown,0,256,a)
    testing.expect(t,grow_error==nil && grown==nil)

    delete(items)
    testing.expect_value(t,counted_bytes(&c),i64(0))
}
