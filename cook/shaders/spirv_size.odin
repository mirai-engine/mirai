package shaders

import "core:encoding/endian"

// What a stage asks of a driver, read from its SPIR-V: the instructions of
// its entry point with every function it calls copied in where it is called,
// as a driver inlines them, and the ray queries it walks (OpRayQueryProceedKHR,
// each a traversal loop) counted the same way. Branches a constant or a
// parameter turns off are counted too: it is an upper bound of what a driver
// compiles, and the largest stages are the slowest to compile. A stage past
// either budget is named by the generation that compiles it: its lighting
// belongs in a shared stage.
STAGE_INSTRUCTIONS_BUDGET :: 64_000
STAGE_RAY_QUERIES_BUDGET :: 2

// What a stage compiled in a generation asks of a driver (spirv_size).
Stage_Size :: struct {name:string,instructions,ray_queries:int}

// Whether a stage is past a budget.
stage_size_over :: proc(size:Stage_Size) -> bool {
    return size.instructions>STAGE_INSTRUCTIONS_BUDGET || size.ray_queries>STAGE_RAY_QUERIES_BUDGET
}

// The size of the entry point of a module (Stage_Size); ok is false for one
// it cannot follow.
spirv_size :: proc(spirv:[]u8) -> (instructions,ray_queries:int,ok:bool) {
    OP_ENTRY_POINT :: 15
    OP_FUNCTION :: 54
    OP_FUNCTION_END :: 56
    OP_FUNCTION_CALL :: 57
    OP_RAY_QUERY_PROCEED :: 4477
    if len(spirv)<20 || len(spirv)%4!=0 {return}
    word :: proc(spirv:[]u8,at:int) -> u32 {value,_:=endian.get_u32(spirv[at*4:],.Little);return value}
    count:=len(spirv)/4
    bound:=int(word(spirv,3))
    if bound<=0 || bound>count {return}
    Function :: struct {own,rays:int,first_call,calls:int,size,queries:int,done,seen:bool}
    functions:=make([]Function,bound,context.temp_allocator)
    calls:=make([dynamic]u32,context.temp_allocator)
    // The calls of a function are contiguous in calls: the body is parsed in one go.
    entry:=-1
    current:=-1
    for at:=5;at<count; {
        instruction:=word(spirv,at)
        op,length:=int(instruction&0xffff),int(instruction>>16)
        if length==0 || at+length>count {return}
        switch {
        case op==OP_ENTRY_POINT && length>=3 && entry<0:
            entry=int(word(spirv,at+2))
        case op==OP_FUNCTION && length>=3:
            id:=int(word(spirv,at+2))
            if id>=bound || functions[id].seen {return}
            current=id
            functions[id].seen=true
            functions[id].first_call=len(calls)
        case op==OP_FUNCTION_END:
            current=-1
        case current>=0:
            f:=&functions[current]
            f.own+=1
            if op==OP_RAY_QUERY_PROCEED {f.rays+=1}
            if op==OP_FUNCTION_CALL && length>=4 {
                callee:=word(spirv,at+3)
                if int(callee)>=bound {return}
                append(&calls,callee)
                f.calls+=1
            }
        }
        at+=length
    }
    if entry<0 || entry>=bound || !functions[entry].seen {return}
    // SPIR-V has no recursion: callees first, from the entry, without a stack of the language.
    stack:=make([dynamic][2]int,context.temp_allocator) // function, next call
    append(&stack,[2]int{entry,0})
    for len(stack)>0 {
        top:=&stack[len(stack)-1]
        f:=&functions[top[0]]
        if top[1]<f.calls {
            callee:=int(calls[f.first_call+top[1]])
            top[1]+=1
            if !functions[callee].seen {return}
            if !functions[callee].done {
                if len(stack)>bound {return}
                append(&stack,[2]int{callee,0})
            }
            continue
        }
        f.size,f.queries=f.own,f.rays
        for call in calls[f.first_call:][:f.calls] {
            f.size+=functions[call].size
            f.queries+=functions[call].queries
        }
        f.done=true
        pop(&stack)
    }
    return functions[entry].size,functions[entry].queries,true
}
