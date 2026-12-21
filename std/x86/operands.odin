package x86

import "core:strings"

// The operands of an entry, as its text names them, read from the ModRM, the
// prefixes and the bytes after the opcode.
@(private)
decode_entry :: proc(d:^Decoder,e:^Entry,opcode:u8,out:^Instruction) {
    mmx:=.Mmx in e.flags && d.mandatory==0 && d.vex==0
    if (e.prefix==1 || .Mmx in e.flags) && d.mandatory==1 {d.operand16=false}
    if e.prefix==2 || e.prefix==3 {d.rep=0}
    size:=4
    switch {
    case .F64 in e.flags:                  size=8
    case d.w:                              size=8
    case d.operand16:                      size=2
    case .D64 in e.flags:                  size=8
    }
    mnemonic:=e.vex_mnemonic if d.vex!=0 else e.mnemonic
    pick:=0
    switch {
    case .W in e.flags:     pick=int(d.w)
    case .Osize in e.flags: pick=size==2?0:size==4?1:2
    case .Asize in e.flags: pick=int(d.address32)
    }
    out.mnemonic=alternative(mnemonic,pick)
    if d.vex!=0 && opcode==0x77 && e.prefix==0 && e.operands=="" {out.mnemonic="vzeroall" if d.l!=0 else "vzeroupper"}
    if operands_need_modrm(e.operands) {modrm_read(d)}
    // EVEX.b of a register form: L'L is the rounding mode and the vector is 512 bits.
    rounding:=-1
    if d.vex==4 && d.evex_broadcast && d.mod==3 {
        switch {
        case .Er in e.flags:  rounding=int(d.evex_ll)
        case .Sae in e.flags: rounding=4
        case:                 d.invalid=true
        }
        d.l=2
    }
    rest:=e.operands
    for token in strings.split_iterator(&rest,",") {
        operand,kept:=operand_read(d,e,token,size,mmx,opcode)
        if !d.ok {return}
        if kept && out.operand_count<MAX_OPERANDS {
            out.operands[out.operand_count]=operand
            out.operand_count+=1
        }
    }
    // vvvv that names no operand must be unused (1111), as must V' of EVEX.
    if d.vex!=0 && !d.vvvv_used && (d.vvvv!=0 || d.v2) {d.invalid=true}
    if d.vex==4 && d.mod!=3 {evex_memory(d,e,out)}
    if .Compare in e.flags {compare_name(d,out)}
    if .Integer_Compare in e.flags {integer_compare_name(d,out)}
    if rounding>=0 && out.operand_count<MAX_OPERANDS {
        // Before a last immediate or general register, as LLVM writes it.
        at:=out.operand_count
        last:=out.operands[at-1] if at>0 else {}
        if last.kind==.Immediate || (last.kind==.Register && last.register.kind>=.Gpr8 && last.register.kind<=.Gpr64) {
            out.operands[at]=out.operands[at-1]
            at-=1
        }
        out.operands[at]={kind=.Rounding,immediate=i64(rounding)}
        out.operand_count+=1
    }
    if d.lock {out.prefix=.Lock}
    if .String in e.flags {
        switch d.rep {
        case 0xF3: out.prefix=.Rep
        case 0xF2: out.prefix=.Repne
        }
    }
    out.branch=.Branch in e.flags
    if d.vex==4 {
        out.mask,out.zeroing=d.evex_mask,d.evex_zero
        // {z} zeroes the elements a mask leaves out of a vector register: of a
        // mask register (the compares) or of memory (the stores) it is undefined.
        if d.evex_zero && out.operand_count>0 {
            first:=out.operands[0]
            if first.kind==.Memory || (first.kind==.Register && first.register.kind==.Mask) {d.invalid=true}
        }
    }
}

// The memory operand of EVEX: a broadcast of one element (of 32 bits, 64
// with W) when EVEX.b says so, and disp8 in units of what is read (disp8*N).
@(private)
evex_memory :: proc(d:^Decoder,e:^Entry,out:^Instruction) {
    for &o in out.operands[:out.operand_count] {
        if o.kind!=.Memory {continue}
        if d.evex_broadcast {
            element:=u16(8 if d.w else 4)
            if o.size<=element {d.invalid=true;return}
            o.broadcast=u8(o.size/element)
            o.size=element
        }
        // disp8 counts in units of N: the operand, or one element of it (Tuple1).
        n:=i64(max(o.size,1))
        if .Tuple1 in e.flags {n=8 if d.w else 4}
        if .Tuple1_Bw in e.flags {n=2 if d.w else 1}
        if d.mod==1 {o.memory.displacement*=n}
        return
    }
}

// The name pick of a|b|c, or the last when there are fewer.
@(private)
alternative :: proc(names:string,pick:int) -> string {
    rest:=names
    last:=names
    i:=0
    for name in strings.split_iterator(&rest,"|") {
        if i==pick {return name}
        last=name
        i+=1
    }
    return last
}

@(private)
gpr :: proc(d:^Decoder,size:int,index:u8) -> Operand {
    kind:Register_Kind
    switch size {
    case 1:
        if index>=4 && index<8 && !d.has_rex && d.vex==0 {return {kind=.Register,size=1,register={.Gpr8_High,index-4}}}
        kind=.Gpr8
    case 2: kind=.Gpr16
    case 8: kind=.Gpr64
    case:   kind=.Gpr32
    }
    return {kind=.Register,size=u16(size),register={kind,index}}
}

@(private)
memory_operand :: proc(d:^Decoder,size:int) -> Operand {
    return {kind=.Memory,size=u16(size),memory=d.memory}
}

@(private)
vector :: proc(width:int,index:u8) -> Operand {
    kind:=Register_Kind.Xmm
    switch width {
    case 32: kind=.Ymm
    case 64: kind=.Zmm
    }
    return {kind=.Register,size=u16(width),register={kind,index}}
}

// The bytes of a general operand of size code s for operand size, as Intel's maps write it.
@(private)
gpr_size :: proc(d:^Decoder,s:string,size:int) -> int {
    switch s {
    case "b": return 1
    case "w": return 2
    case "d": return 4
    case "q": return 8
    case "v": return size
    case "z": return 4 if size==8 else size
    case "y": return 8 if d.w else 4
    case "p": return size+2
    case "t": return 10
    }
    return 0
}

// The register width and the memory size of a vector operand of size code s.
@(private)
vector_size :: proc(d:^Decoder,s:string) -> (width,memory:int) {
    length:=16<<d.l
    switch s {
    case "x","ps","pd": return length,length
    case "dq": return 16,16
    case "qq": return 32,32
    case "ss","d": return 16,4
    case "sd","q": return 16,8
    case "s": return 16,8 if d.w else 4
    case "w": return 16,2
    case "b": return 16,1
    case "h": return max(16,length/2),length/2
    case "f": return 16,length/4
    case "e": return 16,length/8
    case "xw": return length if d.w else max(16,length/2),length if d.w else length/2
    case "wx": return max(16,length/2) if d.w else length,length/2 if d.w else length // half with W: vcvtpd2udq
    case "m":  return length,8 if length==16 else length // movddup: 64 bits of 128, else all
    }
    return length,length
}

@(private)
operand_read :: proc(d:^Decoder,e:^Entry,whole:string,size:int,mmx:bool,opcode:u8) -> (o:Operand,kept:bool) {
    token:=whole
    if i:=strings.index_byte(token,'/');i>=0 {token=token[:i] if d.mod==3 else token[i+1:]}
    switch token {
    case "al":   return gpr(d,1,0),true
    case "cl":   return gpr(d,1,1),true
    case "dx":   return gpr(d,2,2),true
    case "ax":   return gpr(d,2,0),true
    case "eax":  return gpr(d,4,0),true
    case "rAX":  return gpr(d,size,0),true
    case "eAX":  return gpr(d,2 if size==2 else 4,0),true
    case "xmm0": return vector(16,0),true
    case "fs":   return {kind=.Register,size=2,register={.Segment,4}},true
    case "gs":   return {kind=.Register,size=2,register={.Segment,5}},true
    }
    method,s:=token[0],token[1:]
    if mmx {
        switch method {
        case 'V': method='P'
        case 'W': method='Q'
        case 'U': method='N'
        case 'H': return {},false
        }
    }
    reg:=d.reg|(u8(d.r)<<3)
    rm:=d.rm|(u8(d.b)<<3)
    switch method {
    case 'E':
        n:=gpr_size(d,s,size)
        if d.mod==3 {return gpr(d,n,rm),true}
        return memory_operand(d,n),true
    case 'G': return gpr(d,gpr_size(d,s,size),reg),true
    case 'R':
        if d.mod!=3 {d.invalid=true}
        return gpr(d,gpr_size(d,s,size),rm),true
    case 'M':
        if d.mod==3 {d.invalid=true}
        n:=0
        if s=="o" {return memory_operand(d,16 if d.w else 8),true}
        if s!="" {
            n=gpr_size(d,s,size)
            if s=="x" || s=="dq" || s=="qq" || s=="ps" || s=="pd" {_,n=vector_size(d,s)}
        }
        return memory_operand(d,n),true
    case 'B':
        d.vvvv_used=true
        return gpr(d,gpr_size(d,s,size),d.vvvv),true
    case 'V':
        width,_:=vector_size(d,s)
        return vector(width,reg|(u8(d.r2)<<4)),true
    case 'W','U':
        if method=='U' && d.mod!=3 && d.vex!=4 {d.invalid=true}
        width,bytes:=vector_size(d,s)
        if d.mod==3 {return vector(width,rm|(u8(d.x && d.vex==4)<<4)),true}
        return memory_operand(d,bytes),true
    case 'H':
        if d.vex==0 {return {},false}
        if .Mod3_H in e.flags && d.mod!=3 {return {},false}
        d.vvvv_used=true
        width,_:=vector_size(d,s)
        return vector(width,d.vvvv|(u8(d.v2)<<4)),true
    case 'L':
        width,_:=vector_size(d,s)
        v:=next(d)
        return vector(width,v>>4),true
    case 'P': return {kind=.Register,size=8,register={.Mmx,d.reg}},true
    case 'N':
        if d.mod!=3 {d.invalid=true}
        return {kind=.Register,size=8,register={.Mmx,d.rm}},true
    case 'Q':
        if d.mod==3 {return {kind=.Register,size=8,register={.Mmx,d.rm}},true}
        // MMX memory is the 64 bits of a register, 32 for the unpacks of the low halves.
        return memory_operand(d,4 if .Mmx_Dword in e.flags else 8),true
    case 'T':
        // VSIB: a SIB whose index is a vector, as wide as the vector length,
        // or half of it for dword indices of qword elements.
        if d.mod==3 || !d.has_sib {d.invalid=true;return {},true}
        length:=16<<d.l
        element:=8 if d.w else 4
        index_width:=length
        if s=="d" && d.w {index_width=max(16,length/2)}
        o=memory_operand(d,element)
        o.memory.riz=false
        o.memory.scale=d.sib_scale
        o.memory.index=vector(index_width,d.sib_index|(u8(d.v2 && d.vex==4)<<4)).register
        return o,true
    case 'K': return {kind=.Register,size=8,register={.Mask,d.reg}},true
    case 'F':
        d.vvvv_used=true
        return {kind=.Register,size=8,register={.Mask,d.vvvv&7}},true
    case 'A':
        if d.mod==3 {return {kind=.Register,size=8,register={.Mask,d.rm}},true}
        n:=0
        switch s {
        case "wq": n=8 if d.w else 2
        case "bd": n=4 if d.w else 1
        }
        return memory_operand(d,n),true
    case 'S':
        if d.reg>5 {d.invalid=true}
        return {kind=.Register,size=2,register={.Segment,d.reg}},true
    case 'C': return {kind=.Register,size=8,register={.Control,reg}},true
    case 'D': return {kind=.Register,size=8,register={.Debug,reg}},true
    case 'I':
        // LLVM writes an immediate as large as the data it is the value of
        // (16 or 32 bits) and the imm8 of counts and selectors unsigned; data
        // of 8 bits, and what extends to a larger size, signed.
        n:=1
        unsigned:=false
        switch s {
        case "s": n=1
        case "b": n,unsigned=1,true
        case "w": n,unsigned=2,d.operand16
        case "ws": n=2
        case "z": n=2 if size==2 else 4;unsigned=size!=8
        case "v": n=size;unsigned=size!=8
        case:     n=gpr_size(d,s,size)
        }
        return {kind=.Immediate,size=u16(n),immediate=read_signed(d,n),unsigned=unsigned},true
    case 'J':
        n:=1 if s=="b" else 4
        return {kind=.Relative,size=u16(n),immediate=read_signed(d,n)},true
    case 'O':
        o=memory_operand(d,gpr_size(d,s,size))
        o.memory={}
        if d.segment!=0 {o.memory.segment={.Segment,d.segment-1}}
        o.memory.displacement=read_signed(d,4 if d.address32 else 8)
        if d.address32 {o.memory.displacement=i64(u32(o.memory.displacement))}
        return o,true
    case 'Z': return gpr(d,gpr_size(d,s,size),(opcode&7)|(u8(d.b)<<3)),true
    case 'X','Y':
        n:=gpr_size(d,s,size)
        address:=Register_Kind.Gpr32 if d.address32 else Register_Kind.Gpr64
        o={kind=.Memory,size=u16(n)}
        if method=='X' {
            o.memory.base={address,6}
            if d.segment!=0 {o.memory.segment={.Segment,d.segment-1}}
        } else {
            o.memory.base={address,7}
            o.memory.segment={.Segment,0}
        }
        return o,true
    }
    return {},false
}

// cmpps and its kin: the predicate in imm8 named in the mnemonic, as LLVM does
// for those it has names of.
@(private)
compare_name :: proc(d:^Decoder,out:^Instruction) {
    if out.operand_count==0 {return}
    last:=&out.operands[out.operand_count-1]
    predicate:=u8(last.immediate)
    limit:u8=32 if d.vex!=0 else 8
    if predicate>=limit {return}
    k:=0
    switch out.mnemonic[len(out.mnemonic)-2:] {
    case "pd": k=1
    case "ss": k=2
    case "sd": k=3
    }
    out.mnemonic=d.tables.compare[1 if d.vex!=0 else 0][predicate][k]
    out.operand_count-=1
}

// vpcmp with its predicate named, as LLVM writes it (vpcmpltb k1, zmm2, zmm3);
// predicates 3 and 7 (false and true) and those past 7 keep the immediate.
@(private)
integer_compare_name :: proc(d:^Decoder,out:^Instruction) {
    if out.operand_count==0 || !strings.has_prefix(out.mnemonic,"vpcmp") {return}
    last:=&out.operands[out.operand_count-1]
    if last.kind!=.Immediate || last.immediate<0 || last.immediate>=8 {return}
    suffixes:=INTEGER_COMPARE_SUFFIXES
    for suffix,k in suffixes {
        if out.mnemonic[len("vpcmp"):]!=suffix {continue}
        name:=d.tables.integer_compare[last.immediate][k]
        if name=="" {return}
        out.mnemonic=name
        out.operand_count-=1
        return
    }
}

@(private)
INTEGER_COMPARE_PREDICATES :: [8]string{"eq","lt","le","","neq","nlt","nle",""}
@(private)
INTEGER_COMPARE_SUFFIXES :: [8]string{"b","w","d","q","ub","uw","ud","uq"}

@(private)
COMPARE_PREDICATES :: [32]string{
    "eq","lt","le","unord","neq","nlt","nle","ord",
    "eq_uq","nge","ngt","false","neq_oq","ge","gt","true",
    "eq_os","lt_oq","le_oq","unord_s","neq_us","nlt_uq","nle_uq","ord_s",
    "eq_us","nge_uq","ngt_uq","false_os","neq_os","ge_oq","gt_oq","true_us",
}

// x87: D8 to DF, the operation in reg of the ModRM, on memory or on st(i).
@(private)
decode_x87 :: proc(d:^Decoder,opcode:u8,out:^Instruction) {
    modrm_read(d)
    if !d.ok {return}
    row:=int(opcode-0xD8)
    if d.mod!=3 {
        memory_names:=X87_MEMORY
        sizes:=X87_MEMORY_SIZE
        out.mnemonic=memory_names[row][d.reg]
        out.operands[0]=memory_operand(d,int(sizes[row][d.reg]))
        out.operand_count=1
        if out.mnemonic=="" {out.mnemonic="(bad)"}
        return
    }
    st0:=Operand{kind=.Register,size=10,register={.X87,X87_TOP}}
    sti:=Operand{kind=.Register,size=10,register={.X87,d.rm}}
    both :: proc(out:^Instruction,name:string,a,b:Operand) {
        out.mnemonic=name
        out.operands[0],out.operands[1]=a,b
        out.operand_count=2
    }
    one :: proc(out:^Instruction,name:string,a:Operand) {
        out.mnemonic=name
        out.operands[0]=a
        out.operand_count=1
    }
    arithmetic:=[8]string{"fadd","fmul","fcom","fcomp","fsub","fsubr","fdiv","fdivr"}
    switch opcode {
    case 0xD8:
        if d.reg==2 || d.reg==3 {one(out,arithmetic[d.reg],sti)} else {both(out,arithmetic[d.reg],st0,sti)}
    case 0xD9:
        switch d.reg {
        case 0: one(out,"fld",sti)
        case 1: one(out,"fxch",sti)
        case 2: out.mnemonic="fnop" if d.rm==0 else "(bad)"
        case 3: one(out,"fstpnce",sti)
        case 4:
            names:=[8]string{"fchs","fabs","(bad)","(bad)","ftst","fxam","(bad)","(bad)"}
            out.mnemonic=names[d.rm]
        case 5:
            names:=[8]string{"fld1","fldl2t","fldl2e","fldpi","fldlg2","fldln2","fldz","(bad)"}
            out.mnemonic=names[d.rm]
        case 6:
            names:=[8]string{"f2xm1","fyl2x","fptan","fpatan","fxtract","fprem1","fdecstp","fincstp"}
            out.mnemonic=names[d.rm]
        case 7:
            names:=[8]string{"fprem","fyl2xp1","fsqrt","fsincos","frndint","fscale","fsin","fcos"}
            out.mnemonic=names[d.rm]
        }
    case 0xDA:
        names:=[8]string{"fcmovb","fcmove","fcmovbe","fcmovu","","","",""}
        if d.reg<4 {both(out,names[d.reg],st0,sti)} else {out.mnemonic="fucompp" if d.reg==5 && d.rm==1 else "(bad)"}
    case 0xDB:
        switch d.reg {
        case 0: both(out,"fcmovnb",st0,sti)
        case 1: both(out,"fcmovne",st0,sti)
        case 2: both(out,"fcmovnbe",st0,sti)
        case 3: both(out,"fcmovnu",st0,sti)
        case 4:
            switch d.rm {
            case 2: out.mnemonic="fnclex"
            case 3: out.mnemonic="fninit"
            case:   out.mnemonic="(bad)"
            }
        case 5: both(out,"fucomi",st0,sti)
        case 6: both(out,"fcomi",st0,sti)
        case 7: out.mnemonic="(bad)"
        }
    case 0xDC:
        // LLVM names the register forms of DC and DE with sub and subr, div
        // and divr swapped, as the AT&T assemblers always have.
        names:=[8]string{"fadd","fmul","fcom","fcomp","fsubr","fsub","fdivr","fdiv"}
        if d.reg==2 || d.reg==3 {one(out,names[d.reg],sti)} else {both(out,names[d.reg],sti,st0)}
    case 0xDD:
        names:=[8]string{"ffree","fxch","fst","fstp","fucom","fucomp","(bad)","(bad)"}
        if d.reg>=6 {out.mnemonic="(bad)"} else {one(out,names[d.reg],sti)}
    case 0xDE:
        names:=[8]string{"faddp","fmulp","fcomp","","fsubrp","fsubp","fdivrp","fdivp"}
        switch {
        case d.reg==3: out.mnemonic="fcompp" if d.rm==1 else "(bad)"
        case d.reg==2: one(out,"fcomp",sti)
        case:          both(out,names[d.reg],sti,st0)
        }
    case 0xDF:
        switch d.reg {
        case 4: if d.rm==0 {one(out,"fnstsw",gpr(d,2,0))} else {out.mnemonic="(bad)"}
        case 5: both(out,"fucompi",st0,sti)
        case 6: both(out,"fcompi",st0,sti)
        case 0: one(out,"ffreep",sti)
        case:   out.mnemonic="(bad)"
        }
    }
}

// st itself, as LLVM writes the top of the stack an instruction names
// without a ModRM; st(i) of a ModRM is written st(0) when i is 0.
X87_TOP :: 8

@(private)
X87_MEMORY :: [8][8]string{
    {"fadd","fmul","fcom","fcomp","fsub","fsubr","fdiv","fdivr"},
    {"fld","","fst","fstp","fldenv","fldcw","fnstenv","fnstcw"},
    {"fiadd","fimul","ficom","ficomp","fisub","fisubr","fidiv","fidivr"},
    {"fild","fisttp","fist","fistp","","fld","","fstp"},
    {"fadd","fmul","fcom","fcomp","fsub","fsubr","fdiv","fdivr"},
    {"fld","fisttp","fst","fstp","frstor","","fnsave","fnstsw"},
    {"fiadd","fimul","ficom","ficomp","fisub","fisubr","fidiv","fidivr"},
    {"fild","fisttp","fist","fistp","fbld","fild","fbstp","fistp"},
}
@(private)
X87_MEMORY_SIZE :: [8][8]u8{
    {4,4,4,4,4,4,4,4},
    {4,0,4,4,0,2,0,2},
    {4,4,4,4,4,4,4,4},
    {4,4,4,4,0,10,0,10},
    {8,8,8,8,8,8,8,8},
    {8,8,8,8,0,0,0,2},
    {2,2,2,2,2,2,2,2},
    {2,2,2,2,10,8,10,8},
}
