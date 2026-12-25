package base

import "base:runtime"
import "core:testing"
import "core:thread"

// What the system says this process holds includes memory it writes to and
// keeps, whatever other threads allocate or free meanwhile.
@(test)
process_memory_counts_what_the_process_touches :: proc(t:^testing.T) {
    block:=make([]u8,64<<20)
    defer delete(block)
    for i:=0;i<len(block);i+=4096 {block[i]=1}
    held:=process_memory()
    testing.expect(t,held.resident>0,"the system says how much of the process is resident")
    testing.expectf(t,held.private>=u64(len(block)),"the private memory holds the %d bytes written: %d",len(block),held.private)
}

// What threads free of large blocks goes back to the system, though a small
// block each took last stays: not to the heap of each thread, which would
// hold the most it ever had.
@(test)
large_blocks_freed_in_threads_leave_the_process :: proc(t:^testing.T) {
    process_heap_give_back()
    COUNT :: 16
    BLOCK :: 4<<20
    pins:[4]rawptr
    before:=process_memory().private
    for &pin in pins {
        worker:=thread.create_and_start_with_data(&pin,proc(data:rawptr) {
            context.allocator=runtime.heap_allocator()
            blocks:[COUNT][]u8
            // The second round takes what the first one freed.
            for round in 0..<2 {
                for &block in blocks {
                    block=make([]u8,BLOCK)
                    for i:=0;i<len(block);i+=4096 {block[i]=1}
                }
                if round==1 {(^rawptr)(data)^=raw_data(make([]u8,256))}
                for block in blocks {delete(block)}
            }
        })
        if !testing.expect(t,worker!=nil) {return}
        thread.join(worker);thread.destroy(worker)
    }
    defer for pin in pins {free(pin,runtime.heap_allocator())}
    after:=process_memory().private
    testing.expectf(t,after<before+u64(COUNT*BLOCK/2),"%d MiB stay of %d freed",(after-min(before,after))>>20,len(pins)*COUNT*BLOCK>>20)
}
