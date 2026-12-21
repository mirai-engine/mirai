package x86

// A decoder of x86-64 instructions in 64-bit mode: from the bytes of code, the
// length of the instruction at their start, its mnemonic and its operands, as
// Intel's manual and LLVM's disassembler name them. It reads the legacy
// prefixes, REX, VEX, EVEX and XOP, the one-byte map and the maps 0F, 0F38 and
// 0F3A, with their groups and mandatory prefixes, and x87. It allocates
// nothing; format writes the text of an instruction.
//
// What it is for: naming the instructions of a procedure, so that the samples
// of a profiler that fall inside it count by instruction. An instruction it
// does not know still decodes to its length, as "(bad)" when nothing else is
// sure, so a sweep over a procedure stays on the boundaries of its code.

MAX_LENGTH :: 15 // bytes of one instruction: more is a fault of the processor
MAX_OPERANDS :: 5

Register_Kind :: enum u8 {None,Gpr8,Gpr8_High,Gpr16,Gpr32,Gpr64,Rip,Eip,Segment,Control,Debug,X87,Mmx,Xmm,Ymm,Zmm,Mask}
Register :: struct {
    kind:Register_Kind,
    index:u8,
}

Operand_Kind :: enum u8 {None,Register,Memory,Immediate,Relative,Rounding}

Memory :: struct {
    segment:Register, // when a prefix names one
    base:Register,
    index:Register,
    scale:u8,
    displacement:i64,
    riz:bool, // a SIB that names no index, written by LLVM as riz (eiz with 67), scaled by scale
    address32:bool,
}

Operand :: struct {
    kind:Operand_Kind,
    size:u16,        // bytes: of the register, of what the memory holds, of the immediate as encoded; 0 when it says none
    register:Register,
    memory:Memory,
    immediate:i64,   // sign-extended as the instruction uses it; Relative: the address it goes to
    unsigned:bool,   // Immediate: written as the unsigned value of its size, as LLVM does
    broadcast:u8,    // Memory of EVEX: one element (size) to this many, {1toN}
    // Rounding: EVEX.b of a register form, immediate the mode: 0-3 rn rd ru rz, 4 sae alone
}

Prefix :: enum u8 {None,Lock,Rep,Repne}

Instruction :: struct {
    address:u64,
    length:int,
    mnemonic:string,
    prefix:Prefix, // printed before the mnemonic: lock, or rep/repne of a string instruction
    operands:[MAX_OPERANDS]Operand,
    operand_count:int,
    mask:u8,       // EVEX: the k register that masks it, 0 when none
    zeroing:bool,  // EVEX: {z}
    branch:bool,   // it may jump: jumps, calls, returns and loops
}

// Decodes the instruction at the start of code, which is at address, with
// the opcodes of t (tables_make). ok
// false: code ends before it does, or it is longer than MAX_LENGTH; an opcode
// it does not know decodes to "(bad)" with the length its encoding implies.
decode :: proc(t:^Tables,code:[]u8,address:u64) -> (instruction:Instruction,ok:bool) {
    d:=Decoder{tables=t,code=code,ok=true}
    decode_into(&d,&instruction)
    instruction.address=address
    if !d.ok || d.pos>MAX_LENGTH {return {},false}
    instruction.length=d.pos
    for &operand in instruction.operands[:instruction.operand_count] {
        if operand.kind==.Relative {operand.immediate=i64(address)+i64(d.pos)+operand.immediate}
    }
    return instruction,true
}

// The bytes it read and what they said, while one instruction decodes.
@(private)
Decoder :: struct {
    tables:^Tables,
    code:[]u8,
    pos:int,
    ok:bool,
    // prefixes
    operand16:bool, // 66, unless it was the mandatory prefix
    address32:bool, // 67
    rep:u8,         // the last of F2 and F3
    lock:bool,
    segment:u8,     // 0, or 1+ the index of the segment named
    has_rex:bool,
    w,r,x,b:bool,   // of REX, VEX or EVEX
    r2,v2:bool,     // EVEX: R' and V', the fifth bits of reg and vvvv
    // VEX, EVEX and XOP
    vex:u8,         // 0 none, 2 or 3 VEX, 4 EVEX, 8 XOP
    vvvv:u8,
    l:u8,           // vector length: 0 128, 1 256, 2 512
    mandatory:u8,   // 0 none, 1 66, 2 F3, 3 F2
    evex_mask:u8,
    evex_zero:bool,
    evex_broadcast:bool,
    evex_ll:u8,     // L'L as encoded: the rounding mode when EVEX.b names one
    // ModRM
    has_modrm:bool,
    mod,reg,rm:u8,  // reg and rm without the REX bits
    has_sib:bool,
    sib_scale,sib_index:u8, // the index with REX.X, which VSIB reads as a vector
    memory:Memory,
    invalid:bool,   // an operand names what does not exist: the instruction is "(bad)"
    vvvv_used:bool, // an operand is VEX.vvvv: without one, vvvv must be 1111
}

@(private)
next :: proc(d:^Decoder) -> u8 {
    if d.pos>=len(d.code) || d.pos>=MAX_LENGTH {d.ok=false;return 0}
    v:=d.code[d.pos]
    d.pos+=1
    return v
}

@(private)
peek :: proc(d:^Decoder) -> (u8,bool) {
    if d.pos>=len(d.code) || d.pos>=MAX_LENGTH {return 0,false}
    return d.code[d.pos],true
}

@(private)
read_signed :: proc(d:^Decoder,size:int) -> i64 {
    switch size {
    case 1: return i64(i8(next(d)))
    case 2: lo:=u16(next(d));return i64(i16(lo|u16(next(d))<<8))
    case 4:
        v:u32
        for i in 0..<4 {v|=u32(next(d))<<(8*u32(i))}
        return i64(i32(v))
    case 8:
        v:u64
        for i in 0..<8 {v|=u64(next(d))<<(8*u64(i))}
        return i64(v)
    }
    return 0
}

@(private)
decode_into :: proc(d:^Decoder,out:^Instruction) {
    // Legacy prefixes, then REX, which counts only right before the opcode.
    operand16:=false
    opcode:u8
    for {
        v:=next(d)
        if !d.ok {return}
        switch v {
        case 0x66: operand16=true;d.has_rex=false;continue
        case 0x67: d.address32=true;d.has_rex=false;continue
        case 0xF0: d.lock=true;d.has_rex=false;continue
        case 0xF2,0xF3: d.rep=v;d.has_rex=false;continue
        case 0x26: d.segment=1;d.has_rex=false;continue
        case 0x2E: d.segment=2;d.has_rex=false;continue
        case 0x36: d.segment=3;d.has_rex=false;continue
        case 0x3E: d.segment=4;d.has_rex=false;continue
        case 0x64: d.segment=5;d.has_rex=false;continue
        case 0x65: d.segment=6;d.has_rex=false;continue
        case 0x40..=0x4F:
            d.has_rex=true
            d.w,d.r,d.x,d.b=v&8!=0,v&4!=0,v&2!=0,v&1!=0
            continue
        }
        opcode=v
        break
    }
    if !d.has_rex {d.w,d.r,d.x,d.b=false,false,false,false}
    d.operand16=operand16
    // Before any mandatory prefix takes one of them: the last of F2 and F3 wins over 66.
    switch {
    case d.rep==0xF2: d.mandatory=3
    case d.rep==0xF3: d.mandatory=2
    case operand16:   d.mandatory=1
    }
    space:=Space.One
    switch opcode {
    case 0x0F:
        space=.Two
        opcode=next(d)
        if opcode==0x38 {space=.Three_38;opcode=next(d)} else if opcode==0x3A {space=.Three_3A;opcode=next(d)}
    case 0xC5:
        // VEX of two bytes: R vvvv L pp, the map 0F.
        p:=next(d)
        d.vex=2
        d.r,d.x,d.b,d.w=p&0x80==0,false,false,false
        d.vvvv=(~p>>3)&0xF
        d.l=(p>>2)&1
        d.mandatory=p&3
        space=.Two
        opcode=next(d)
    case 0xC4,0x8F:
        p0,more:=peek(d)
        if opcode==0x8F && (!more || p0&0x1F<8) {break} // pop Ev: a ModRM, not XOP
        p0=next(d)
        p1:=next(d)
        d.vex=3 if opcode==0xC4 else 8
        d.r,d.x,d.b=p0&0x80==0,p0&0x40==0,p0&0x20==0
        d.w=p1&0x80!=0
        d.vvvv=(~p1>>3)&0xF
        d.l=(p1>>2)&1
        d.mandatory=p1&3
        selected:=p0&0x1F
        if d.vex==8 {
            switch selected {
            case 8: space=.Xop_8
            case 9: space=.Xop_9
            case:   space=.Xop_A
            }
        } else {
            switch selected {
            case 1: space=.Two
            case 2: space=.Three_38
            case 3: space=.Three_3A
            case:   space=.Unknown_Map
            }
        }
        opcode=next(d)
    case 0x62:
        // EVEX: R X B R' 0 mmm, W vvvv 1 pp, z L'L b V' aaa.
        p0:=next(d)
        p1:=next(d)
        p2:=next(d)
        d.vex=4
        d.r,d.x,d.b,d.r2=p0&0x80==0,p0&0x40==0,p0&0x20==0,p0&0x10==0
        d.w=p1&0x80!=0
        d.vvvv=(~p1>>3)&0xF
        d.mandatory=p1&3
        d.evex_zero=p2&0x80!=0
        d.evex_ll=(p2>>5)&3
        d.l=min(d.evex_ll,2) // 3 is reserved: LLVM reads it as 512 bits
        d.evex_broadcast=p2&0x10!=0
        d.v2=p2&0x08==0
        d.evex_mask=p2&7
        switch p0&7 {
        case 1: space=.Two
        case 2: space=.Three_38
        case 3: space=.Three_3A
        case:   space=.Unknown_Map
        }
        opcode=next(d)
    }
    if !d.ok {return}
    if d.vex!=0 {d.operand16=false;d.rep=0}
    if opcode>=0xD8 && opcode<=0xDF && space==.One {
        decode_x87(d,opcode,out)
        return
    }
    if opcode==0x0F && space==.Two && d.vex==0 {
        decode_3dnow(d,out)
        return
    }
    // 90 with REX.B is xchg with r8, not nop.
    if opcode==0x90 && space==.One && d.b && d.vex==0 && d.rep!=0xF3 {xchg_r8(d,out);return}
    entry,found:=lookup(d,space,opcode)
    if !found {
        // Unknown: its length as the map implies, so a sweep stays aligned.
        if space_has_modrm(space,opcode) {modrm_read(d)}
        if !d.ok {return}
        immediate:=space_immediate(space,opcode)
        if d.pos+immediate>len(d.code) {d.ok=false;return}
        d.pos+=immediate
        out.mnemonic="(bad)"
        return
    }
    decode_entry(d,entry,opcode,out)
    if d.invalid {out^={mnemonic="(bad)"}}
}

// xchg rAX, r8 by operand size: 90 with REX.B.
@(private)
xchg_r8 :: proc(d:^Decoder,out:^Instruction) {
    size:=8 if d.w else 2 if d.operand16 else 4
    out.mnemonic="xchg"
    out.operands[0]=gpr(d,size,0)
    out.operands[1]=gpr(d,size,8)
    out.operand_count=2
}

// 3DNow!: 0F 0F, a ModRM, then the operation in a byte after it.
@(private)
decode_3dnow :: proc(d:^Decoder,out:^Instruction) {
    modrm_read(d)
    suffix:=next(d)
    if !d.ok {return}
    name:=""
    switch suffix {
    case 0x0C: name="pi2fw"
    case 0x0D: name="pi2fd"
    case 0x1C: name="pf2iw"
    case 0x1D: name="pf2id"
    case 0x8A: name="pfnacc"
    case 0x8E: name="pfpnacc"
    case 0x90: name="pfcmpge"
    case 0x94: name="pfmin"
    case 0x96: name="pfrcp"
    case 0x97: name="pfrsqrt"
    case 0x9A: name="pfsub"
    case 0x9E: name="pfadd"
    case 0xA0: name="pfcmpgt"
    case 0xA4: name="pfmax"
    case 0xA6: name="pfrcpit1"
    case 0xA7: name="pfrsqit1"
    case 0xAA: name="pfsubr"
    case 0xAE: name="pfacc"
    case 0xB0: name="pfcmpeq"
    case 0xB4: name="pfmul"
    case 0xB6: name="pfrcpit2"
    case 0xB7: name="pmulhrw"
    case 0xBB: name="pswapd"
    case 0xBF: name="pavgusb"
    case: out.mnemonic="(bad)";return
    }
    out.mnemonic=name
    out.operands[0]={kind=.Register,size=8,register={.Mmx,d.reg}}
    out.operands[1]={kind=.Register,size=8,register={.Mmx,d.rm}} if d.mod==3 else memory_operand(d,8)
    out.operand_count=2
}

@(private)
Space :: enum u8 {One,Two,Three_38,Three_3A,Xop_8,Xop_9,Xop_A,Unknown_Map}

// Where an entry is not known: whether the map has a ModRM there, and the
// bytes of immediate after it.
@(private)
space_has_modrm :: proc(space:Space,opcode:u8) -> bool {
    #partial switch space {
    case .One:
        table:=ONE_BYTE_MODRM
        return table[opcode>>3]&(1<<(opcode&7))!=0
    case .Two:
        switch opcode {
        case 0x04..=0x09,0x0B,0x0E,0x30..=0x37,0x77,0x80..=0x8F,0xA0..=0xA2,0xA8..=0xAA,0xC8..=0xCF: return false
        }
    }
    return true
}

@(private)
space_immediate :: proc(space:Space,opcode:u8) -> int {
    #partial switch space {
    case .One:
        switch opcode {
        case 0x04,0x0C,0x14,0x1C,0x24,0x2C,0x34,0x3C,0x6A,0x6B,0x70..=0x7F,0x80,0x83,0xA8,0xB0..=0xB7,0xC0,0xC1,0xC6,0xCD,0xD4,0xD5,0xE0..=0xE7,0xEB: return 1
        case 0xC2,0xCA: return 2
        case 0xC8: return 3
        case 0x05,0x0D,0x15,0x1D,0x25,0x2D,0x35,0x3D,0x68,0x69,0x81,0xA9,0xC7,0xE8,0xE9,0xB8..=0xBF: return 4
        }
    case .Two:
        switch opcode {
        case 0x0F,0x70..=0x73,0xA4,0xAC,0xBA,0xC2,0xC4..=0xC6: return 1
        case 0x80..=0x8F: return 4
        }
    case .Three_3A,.Xop_8: return 1
    case .Xop_A: return 4
    }
    return 0
}

// Bit opcode&7 of byte opcode>>3: the one-byte opcodes with a ModRM.
@(private)
ONE_BYTE_MODRM :: [32]u8{
    0x0F,0x0F,0x0F,0x0F,0x0F,0x0F,0x0F,0x0F, // 00-3F: the first four of each eight
    0x00,0x00,0x00,0x00,0x0C,0x0A,0x00,0x00, // 62 63, 69 6B
    0xFF,0xFF,0x00,0x00,0x00,0x00,0x00,0x00, // 80-8F
    0xF3,0x00,0x00,0xFF,0x00,0x00,0xC0,0xC0, // C0 C1 C4-C7, D0-D3, D8-DF, F6 F7, FE FF
}

@(private)
modrm_read :: proc(d:^Decoder) {
    if d.has_modrm {return}
    v:=next(d)
    d.has_modrm=true
    d.mod,d.reg,d.rm=v>>6,(v>>3)&7,v&7
    if d.mod==3 {return}
    m:=&d.memory
    if d.segment!=0 {m.segment={.Segment,d.segment-1}}
    m.address32=d.address32
    address:=Register_Kind.Gpr32 if d.address32 else Register_Kind.Gpr64
    displacement:=0
    switch d.mod {
    case 1: displacement=1
    case 2: displacement=4
    }
    if d.rm==4 {
        sib:=next(d)
        scale,index,base:=sib>>6,(sib>>3)&7|(u8(d.x)<<3),sib&7
        d.has_sib,d.sib_scale,d.sib_index=true,1<<scale,index
        if index!=4 {m.index={address,index};m.scale=1<<scale}
        if base==5 && d.mod==0 {
            displacement=4
        } else {
            m.base={address,base|(u8(d.b)<<3)}
        }
        // LLVM shows the SIB that has no index when it says more than a base would.
        m.riz=index==4 && (scale!=0 || (m.base.kind!=.None && base!=4))
        if m.riz {m.scale=1<<scale}
    } else if d.rm==5 && d.mod==0 {
        m.base={.Eip if d.address32 else .Rip,0}
        displacement=4
    } else {
        m.base={address,d.rm|(u8(d.b)<<3)}
    }
    if displacement>0 {m.displacement=read_signed(d,displacement)}
}
