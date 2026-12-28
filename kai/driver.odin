package kai

import "base:runtime"
import "core:bytes"
import "core:strings"
import "kai:std/diff"
import "kai:store"

// A driver merges the sides of one file and moves an anchor from one version
// of a file to another. It is a pure, deterministic procedure of its inputs:
// the same inputs give the same bytes. Drivers are asked in the order given,
// then the built-in text and binary ones; one that does not know the file
// says Unsupported.

Driver_Result :: enum u8 {
    Resolved,    // out holds the merged file
    Conflicted,  // out holds the partial result a checkout writes: text with markers, a document with ours where they disagree
    Unsupported, // not a file this driver knows
    Error,
}

Driver_Input :: struct {
    path:string,
    base,ours,theirs:[]u8,
    has_base:bool, // false: both sides added the file
}

Driver :: struct {
    data:rawptr,
    // With out nil, recognize only input.ours for automatic file locks.
    merge:proc(data:rawptr,input:^Driver_Input,out:^[dynamic]u8) -> Driver_Result,
}

// Asks the drivers, then text and binary, until one knows the file.
drivers_merge :: proc(drivers:[]Driver,input:^Driver_Input,out:^[dynamic]u8) -> (result:Driver_Result) {
    for d in drivers {
        if d.merge==nil {continue}
        clear(out)
        result=d.merge(d.data,input,out)
        if result!=.Unsupported {return}
    }
    builtin:=[2]Driver{{merge=text_merge},{merge=binary_merge}}
    for d in builtin {
        clear(out)
        result=d.merge(d.data,input,out)
        if result!=.Unsupported {return}
    }
    return .Unsupported
}

// Whether one of drivers, or the text driver, merges the file of bytes at
// path: what none does conflicts whole whenever two sides change it, so it is
// locked as soon as it is edited.
drivers_merge_file :: proc(drivers:[]Driver,path:string,bytes:[]u8) -> bool {
    input:=Driver_Input{path=path,ours=bytes}
    for d in drivers {
        if d.merge!=nil && d.merge(d.data,&input,nil)!=.Unsupported {return true}
    }
    return len(bytes)<=diff.MAX_BYTES/3 && !binary(bytes)
}

// A file is binary when a NUL appears in its first 8000 bytes.
binary :: proc "contextless" (bytes:[]u8) -> bool {
    for b in bytes[:min(len(bytes),8000)] {
        if b==0 {return true}
    }
    return false
}

// The lines text_merge writes around the sides of a conflict, and between them:
// that one as long as no line of the file is (text_separator).
@(private) MARK_OURS :: "<<<<<<< ours"
@(private) MARK_BASE :: "||||||| base"
@(private) MARK_BETWEEN :: "======="
@(private) MARK_THEIRS :: ">>>>>>> theirs"

@(private)
text_merge :: proc(_:rawptr,input:^Driver_Input,out:^[dynamic]u8) -> Driver_Result {
    if binary(input.base) || binary(input.ours) || binary(input.theirs) {return .Unsupported}
    base,ours,theirs:=string(input.base),string(input.ours),string(input.theirs)
    hunks:=make([dynamic]diff.Hunk,context.temp_allocator)
    conflicts,e:=diff.merge3(base,ours,theirs,&hunks,context.temp_allocator)
    if e!=.None {return e==.Too_Large?.Unsupported:.Error}
    if conflicts==0 {
        return diff.merged(base,ours,theirs,hunks[:],out)==.None ? .Resolved : .Error
    }
    texts:=[diff.Text]string{.Base=base,.Ours=ours,.Theirs=theirs}
    between,made:=text_separator(texts)
    if made!=.None {return .Error}
    section :: proc(out:^[dynamic]u8,text:string) {
        append(out,text)
        if len(text)>0 && text[len(text)-1]!='\n' {append(out,'\n')}
    }
    for h in hunks {
        if !h.conflict {
            r:=h.bytes[h.take]
            append(out,texts[h.take][r.start:r.end])
            continue
        }
        append(out,MARK_OURS+"\n")
        section(out,ours[h.bytes[.Ours].start:h.bytes[.Ours].end])
        append(out,MARK_BASE+"\n")
        section(out,base[h.bytes[.Base].start:h.bytes[.Base].end])
        append(out,between)
        append(out,'\n')
        section(out,theirs[h.bytes[.Theirs].start:h.bytes[.Theirs].end])
        append(out,MARK_THEIRS+"\n")
    }
    return .Conflicted
}

// The line between the sides of a conflict of texts: MARK_BETWEEN, or longer
// than every line of them that could be taken for it, such as the one under a
// title. In the temp allocator.
@(private)
text_separator :: proc(texts:[diff.Text]string) -> (line:string,error:Error) {
    longest:=len(MARK_BETWEEN)-1
    for text in texts {
        rest:=text
        for l in strings.split_lines_iterator(&rest) {
            if len(l)>longest && strings.count(l,"=")==len(l) {longest=len(l)}
        }
    }
    repeated,e:=strings.repeat("=",longest+1,context.temp_allocator)
    return repeated,e==nil?.None:.Out_Of_Memory
}

// Counts the lines of a text, given run after run of its bytes, that begin or
// end a side of a conflict. One between the sides is not counted: it is also
// how a text underlines a title.
@(private)
Text_Marks :: struct {
    count:int,
    line:[len(MARK_THEIRS)+1]u8, // the start of the line the last run ended in, room for a \r
    size:int,                    // bytes of that line, past what line holds too
}

@(private)
text_marks_add :: proc(m:^Text_Marks,run:[]u8) {
    rest:=run
    for len(rest)>0 {
        end:=bytes.index_byte(rest,'\n')
        part:=end<0 ? rest : rest[:end]
        if m.size<len(m.line) {copy(m.line[m.size:],part)}
        m.size+=len(part)
        if end<0 {return}
        text_marks_end(m)
        rest=rest[end+1:]
    }
}

// Ends the line the last run ended in: at the end of the text too.
@(private)
text_marks_end :: proc(m:^Text_Marks) {
    if m.size<=len(m.line) {
        switch strings.trim_suffix(string(m.line[:m.size]),"\r") {
        case MARK_OURS,MARK_BASE,MARK_THEIRS: m.count+=1
        }
    }
    m.size=0
}

// The marks of the file object at address, whatever its size, read into a
// buffer of READ_BYTES.
@(private)
file_marks :: proc(s:^store.Store,address:store.Hash) -> (count:int,error:Error) {
    o,open:=store.object_open(s,address)
    if open!=.None {return 0,store_error(open)}
    defer store.object_close(&o)
    size:=store.object_size(&o)
    buffer,made:=make([]u8,int(min(size,READ_BYTES)))
    if made!=nil {return 0,.Out_Of_Memory}
    defer delete(buffer)
    m:Text_Marks
    for at:=u64(0);at<size; {
        run:=buffer[:min(size-at,u64(len(buffer)))]
        if e:=store.object_read(&o,at,run);e!=.None {return 0,store_error(e)}
        text_marks_add(&m,run)
        at+=u64(len(run))
    }
    text_marks_end(&m)
    return m.count,.None
}

// The sides of a text with markers, in the temp allocator: what is in no
// conflict is in all of them, so every line but the markers is in one. whole:
// its markers still make conflicts, each in order: ours, base unless it is
// gone, the separator text_merge wrote and theirs. Only the first separator
// after the base is one: a line like it anywhere else is of a side.
@(private)
text_sides :: proc(text,separator:string) -> (sides:[diff.Text]string,whole:bool,error:Error) {
    out:[diff.Text]strings.Builder
    for &b in out {
        e:runtime.Allocator_Error
        if b,e=strings.builder_make(0,len(text),context.temp_allocator);e!=nil {return {},false,.Out_Of_Memory}
    }
    based :: proc(text:string) -> bool {
        rest:=text
        for line in strings.split_lines_iterator(&rest) {
            switch line {
            case MARK_BASE: return true
            case MARK_OURS,MARK_THEIRS: return false
            }
        }
        return false
    }
    ALL :: bit_set[diff.Text]{.Base,.Ours,.Theirs}
    inside:=ALL
    base:=false // the conflict at hand still has its base marker
    rest:=text
    for line in strings.split_after_iterator(&rest,"\n") {
        bare:=strings.trim_right(line,"\r\n")
        switch bare {
        case MARK_OURS:
            if inside!=ALL {return}
            inside,base={.Ours},based(rest)
            continue
        case MARK_BASE:
            if inside!={.Ours} {return}
            inside={.Base}
            continue
        case MARK_THEIRS:
            if inside!={.Theirs} {return}
            inside=ALL
            continue
        }
        if bare==separator && (inside=={.Base} || inside=={.Ours} && !base) {
            inside={.Theirs}
            continue
        }
        for side in inside {strings.write_string(&out[side],line)}
    }
    for &b,side in out {sides[side]=strings.to_string(b)}
    return sides,inside==ALL,.None
}

@(private)
binary_merge :: proc(_:rawptr,input:^Driver_Input,out:^[dynamic]u8) -> Driver_Result {
    append(out,..input.ours)
    return .Conflicted
}
