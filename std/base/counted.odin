package base

import "base:intrinsics"
import "base:runtime"
import "core:mem"

// An allocator that counts the bytes it holds of another: each allocation
// carries its size before it, so a free without a size is counted too, with
// no table of what is held and no lock. The count is atomic: what frees from
// another thread is counted. As safe between threads as the allocator behind.
Counted :: struct {
    backing:runtime.Allocator,
    bytes:i64, // held now, with what each allocation carries before it
}

// Before the bytes of an allocation, which start pad bytes into what the
// allocator behind gave: pad is its alignment, at least that of this.
@(private)
Counted_Header :: struct {size,pad:int}

counted_init :: proc "contextless" (c:^Counted,backing:runtime.Allocator) {c^={backing=backing}}
counted_allocator :: proc "contextless" (c:^Counted) -> runtime.Allocator {return {counted_allocator_proc,c}}
counted_bytes :: proc "contextless" (c:^Counted) -> i64 {return intrinsics.atomic_load_explicit(&c.bytes,.Relaxed)}

@(private)
counted_header :: #force_inline proc "contextless" (memory:rawptr) -> ^Counted_Header {
    return (^Counted_Header)(uintptr(memory)-size_of(Counted_Header))
}

counted_allocator_proc :: proc(data:rawptr,mode:runtime.Allocator_Mode,size,alignment:int,old_memory:rawptr,old_size:int,loc:=#caller_location) -> ([]byte,runtime.Allocator_Error) {
    c:=(^Counted)(data)
    backing:=c.backing
    switch mode {
    case .Alloc,.Alloc_Non_Zeroed:
        if size==0 {return nil,nil}
        if size<0 || size>ALLOC_MAX || !alignment_valid(alignment) {return nil,.Invalid_Argument}
        pad:=max(alignment,size_of(Counted_Header))
        block,error:=backing.procedure(backing.data,mode,size+pad,pad,nil,0,loc)
        if error!=nil || block==nil {return nil,error!=nil?error:.Out_Of_Memory}
        memory:=rawptr(uintptr(raw_data(block))+uintptr(pad))
        counted_header(memory)^={size,pad}
        intrinsics.atomic_add_explicit(&c.bytes,i64(size+pad),.Relaxed)
        return ([^]byte)(memory)[:size],nil
    case .Free:
        if old_memory==nil {return nil,nil}
        header:=counted_header(old_memory)^
        intrinsics.atomic_sub_explicit(&c.bytes,i64(header.size+header.pad),.Relaxed)
        return backing.procedure(backing.data,.Free,0,0,rawptr(uintptr(old_memory)-uintptr(header.pad)),header.size+header.pad,loc)
    case .Resize,.Resize_Non_Zeroed:
        if old_memory==nil {return counted_allocator_proc(data,mode==.Resize?.Alloc:.Alloc_Non_Zeroed,size,alignment,nil,0,loc)}
        if size==0 {return counted_allocator_proc(data,.Free,0,0,old_memory,old_size,loc)}
        if size<0 || size>ALLOC_MAX || !alignment_valid(alignment) {return nil,.Invalid_Argument}
        header:=counted_header(old_memory)^
        if alignment>header.pad {
            // Its bytes do not start where the wider alignment asks: others take them.
            next,error:=counted_allocator_proc(data,mode==.Resize?.Alloc:.Alloc_Non_Zeroed,size,alignment,nil,0,loc)
            if error!=nil {return nil,error}
            mem.copy_non_overlapping(raw_data(next),old_memory,min(size,header.size))
            counted_allocator_proc(data,.Free,0,0,old_memory,header.size,loc)
            return next,nil
        }
        block,error:=backing.procedure(backing.data,mode,size+header.pad,header.pad,rawptr(uintptr(old_memory)-uintptr(header.pad)),header.size+header.pad,loc)
        if error!=nil || block==nil {return nil,error!=nil?error:.Out_Of_Memory}
        memory:=rawptr(uintptr(raw_data(block))+uintptr(header.pad))
        counted_header(memory)^={size,header.pad}
        intrinsics.atomic_add_explicit(&c.bytes,i64(size-header.size),.Relaxed)
        return ([^]byte)(memory)[:size],nil
    case .Free_All:
        return nil,.Mode_Not_Implemented
    case .Query_Features:
        if set:=(^runtime.Allocator_Mode_Set)(old_memory);set!=nil {set^={.Alloc,.Alloc_Non_Zeroed,.Free,.Resize,.Resize_Non_Zeroed,.Query_Features}}
        return nil,nil
    case .Query_Info:
        return nil,.Mode_Not_Implemented
    }
    return nil,.Mode_Not_Implemented
}
