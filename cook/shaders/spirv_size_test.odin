package shaders

import "core:testing"

// The size of a stage is that of its entry point with each call replaced by
// the size of what it calls, every time it calls it, and the same of its ray
// queries; a function nothing calls counts for nothing, and a module it cannot
// follow is no size.
@(test)
the_size_of_a_stage_inlines_every_call_of_its_entry_point :: proc(t:^testing.T) {
    Words :: [dynamic]u32
    op :: proc(words:^Words,code:u32,operands:..u32) {
        append(words,u32(len(operands)+1)<<16|code)
        append(words,..operands)
    }
    module :: proc(calls_twice,unused:bool) -> []u8 {
        words:=make(Words,context.temp_allocator)
        append(&words,0x07230203,0x00010500,0,16,0)
        op(&words,15,5,1) // OpEntryPoint GLCompute %1
        op(&words,54,9,3,0,10) // OpFunction %3: a label, a ray query, a return
        op(&words,248,11)
        op(&words,4477,12,13,14)
        op(&words,253)
        op(&words,56)
        op(&words,54,9,2,0,10) // %2 calls %3
        op(&words,248,11)
        op(&words,57,9,15,3)
        op(&words,253)
        op(&words,56)
        op(&words,54,9,1,0,10) // the entry calls %2 once or twice
        op(&words,248,11)
        op(&words,57,9,15,2)
        if calls_twice {op(&words,57,9,15,2)}
        op(&words,253)
        op(&words,56)
        if unused {
            op(&words,54,9,4,0,10)
            for _ in 0..<100 {op(&words,253)}
            op(&words,56)
        }
        bytes:=make([]u8,len(words)*4,context.temp_allocator)
        for word,i in words {for b in 0..<4 {bytes[i*4+b]=u8(word>>uint(8*b))}}
        return bytes
    }
    Case :: struct {name:string,spirv:[]u8,instructions,ray_queries:int,ok:bool}
    twice:=module(true,true)
    cases:=[]Case{
        {"called twice, an unused function",twice,4+2*(3+3),2,true},
        {"called once",module(false,false),3+3+3,1,true},
        {"cut inside an instruction",twice[:20+12+20+8+8],0,0,false},
        {"no header",twice[:12],0,0,false},
    }
    for c in cases {
        instructions,ray_queries,ok:=spirv_size(c.spirv)
        testing.expectf(t,ok==c.ok && instructions==c.instructions && ray_queries==c.ray_queries,"%s: %d instructions, %d ray queries, %v; not %d, %d, %v",c.name,instructions,ray_queries,ok,c.instructions,c.ray_queries,c.ok)
    }
    testing.expect(t,stage_size_over({instructions=STAGE_INSTRUCTIONS_BUDGET+1}) && stage_size_over({ray_queries=STAGE_RAY_QUERIES_BUDGET+1}) && !stage_size_over({instructions=STAGE_INSTRUCTIONS_BUDGET,ray_queries=STAGE_RAY_QUERIES_BUDGET}))
}
