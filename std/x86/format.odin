package x86

import "core:fmt"
import "core:strings"

// Writes instruction in Intel syntax, as LLVM writes it: `mov qword ptr [rsp + 0x20], rax`.
format :: proc(b:^strings.Builder,instruction:Instruction) {
    switch instruction.prefix {
    case .None:
    case .Lock:  strings.write_string(b,"lock ")
    case .Rep:   strings.write_string(b,"rep ")
    case .Repne: strings.write_string(b,"repne ")
    }
    strings.write_string(b,instruction.mnemonic)
    instruction:=instruction
    for operand,i in instruction.operands[:instruction.operand_count] {
        strings.write_string(b," " if i==0 else ", ")
        operand_format(b,operand)
        if i==0 && (instruction.mask!=0 || instruction.zeroing) {fmt.sbprintf(b," {{k%d}}",instruction.mask)}
        if i==0 && instruction.zeroing {strings.write_string(b," {z}")}
    }
}

// The text of instruction, in allocator.
format_string :: proc(instruction:Instruction,allocator:=context.temp_allocator) -> string {
    b:=strings.builder_make(allocator)
    format(&b,instruction)
    return strings.to_string(b)
}

@(private)
GPR64 :: [16]string{"rax","rcx","rdx","rbx","rsp","rbp","rsi","rdi","r8","r9","r10","r11","r12","r13","r14","r15"}
@(private)
GPR32 :: [16]string{"eax","ecx","edx","ebx","esp","ebp","esi","edi","r8d","r9d","r10d","r11d","r12d","r13d","r14d","r15d"}
@(private)
GPR16 :: [16]string{"ax","cx","dx","bx","sp","bp","si","di","r8w","r9w","r10w","r11w","r12w","r13w","r14w","r15w"}
@(private)
GPR8 :: [16]string{"al","cl","dl","bl","spl","bpl","sil","dil","r8b","r9b","r10b","r11b","r12b","r13b","r14b","r15b"}
@(private)
GPR8_HIGH :: [4]string{"ah","ch","dh","bh"}
@(private)
SEGMENTS :: [8]string{"es","cs","ss","ds","fs","gs","?","?"}

// Writes the name of r.
register_format :: proc(b:^strings.Builder,r:Register) {
    i:=int(r.index)
    switch r.kind {
    case .None:      strings.write_string(b,"?")
    case .Gpr8:      {names:=GPR8;strings.write_string(b,names[i&15])}
    case .Gpr8_High: {names:=GPR8_HIGH;strings.write_string(b,names[i&3])}
    case .Gpr16:     {names:=GPR16;strings.write_string(b,names[i&15])}
    case .Gpr32:     {names:=GPR32;strings.write_string(b,names[i&15])}
    case .Gpr64:     {names:=GPR64;strings.write_string(b,names[i&15])}
    case .Rip:       strings.write_string(b,"rip")
    case .Eip:       strings.write_string(b,"eip")
    case .Segment:   {names:=SEGMENTS;strings.write_string(b,names[i&7])}
    case .Control:   fmt.sbprintf(b,"cr%d",i)
    case .Debug:     fmt.sbprintf(b,"dr%d",i)
    case .X87:       if i==X87_TOP {strings.write_string(b,"st")} else {fmt.sbprintf(b,"st(%d)",i)}
    case .Mmx:       fmt.sbprintf(b,"mm%d",i)
    case .Xmm:       fmt.sbprintf(b,"xmm%d",i)
    case .Ymm:       fmt.sbprintf(b,"ymm%d",i)
    case .Zmm:       fmt.sbprintf(b,"zmm%d",i)
    case .Mask:      fmt.sbprintf(b,"k%d",i)
    }
}

@(private)
hex_signed :: proc(b:^strings.Builder,v:i64,leading:bool) {
    if v<0 {
        strings.write_string(b," - " if leading else "-")
        fmt.sbprintf(b,"0x%x",u64(-v))
    } else {
        if leading {strings.write_string(b," + ")}
        fmt.sbprintf(b,"0x%x",u64(v))
    }
}

@(private)
operand_format :: proc(b:^strings.Builder,o:Operand) {
    switch o.kind {
    case .None:
    case .Register: register_format(b,o.register)
    case .Immediate:
        if o.unsigned && o.size<8 {
            fmt.sbprintf(b,"0x%x",u64(o.immediate)&(u64(1)<<(8*u64(o.size))-1))
        } else {
            hex_signed(b,o.immediate,false)
        }
    case .Relative: fmt.sbprintf(b,"0x%x",u64(o.immediate))
    case .Rounding:
        modes:=[5]string{"{rn-sae}","{rd-sae}","{ru-sae}","{rz-sae}","{sae}"}
        strings.write_string(b,modes[min(o.immediate,4)])
    case .Memory:
        switch o.size {
        case 1:  strings.write_string(b,"byte ptr ")
        case 2:  strings.write_string(b,"word ptr ")
        case 4:  strings.write_string(b,"dword ptr ")
        case 6:  strings.write_string(b,"fword ptr ")
        case 8:  strings.write_string(b,"qword ptr ")
        case 10: strings.write_string(b,"tbyte ptr ")
        case 16: strings.write_string(b,"xmmword ptr ")
        case 32: strings.write_string(b,"ymmword ptr ")
        case 64: strings.write_string(b,"zmmword ptr ")
        }
        m:=o.memory
        if m.segment.kind!=.None {
            register_format(b,m.segment)
            strings.write_byte(b,':')
        }
        strings.write_byte(b,'[')
        wrote:=false
        if m.base.kind!=.None {
            register_format(b,m.base)
            wrote=true
        }
        if m.index.kind!=.None {
            if wrote {strings.write_string(b," + ")}
            // Without a base LLVM writes the scale even when it is 1.
            if m.scale>1 || m.base.kind==.None {fmt.sbprintf(b,"%d*",m.scale)}
            register_format(b,m.index)
            wrote=true
        } else if m.riz {
            if wrote {strings.write_string(b," + ")}
            if m.scale>1 {fmt.sbprintf(b,"%d*",m.scale)}
            strings.write_string(b,"eiz" if m.address32 else "riz")
            wrote=true
        }
        if m.displacement!=0 || !wrote {hex_signed(b,m.displacement,wrote)}
        strings.write_byte(b,']')
        if o.broadcast>0 {fmt.sbprintf(b,"{{1to%d}}",o.broadcast)}
    }
}
