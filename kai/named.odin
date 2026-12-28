package kai

import "core:strings"

// Messages name the commands of Kai as the kai of its own runs them: `kai pull`.
// A program that embeds Kai runs them by another name, `mirai kai pull`, and
// says so where it shows a message, also one a server of another program sent.

// text with every `kai <verb>` in it, and the `kai:` a message begins with, as
// program names them; text itself when program is kai or "". What is named so
// already stays. In allocator when it is another text.
named :: proc(program,text:string,allocator:=context.temp_allocator) -> string {
    KAI :: "kai"
    if program=="" || program==KAI {return text}
    b:strings.Builder
    done:=0
    for at:=0;at<len(text); {
        found:=strings.index(text[at:],KAI)
        if found<0 {break}
        from:=at+found
        at=from+len(KAI)
        if at>=len(text) || text[at]!=' ' && text[at]!=':' {continue}
        if from>0 {
            switch text[from-1] {
            case ' ','(','`','\'','"','\n':
            case: continue // part of another word, a path or an address
            }
        }
        if strings.has_suffix(program,KAI) && strings.has_suffix(text[:at],program) {continue}
        if b.buf==nil {b=strings.builder_make(allocator)}
        strings.write_string(&b,text[done:from])
        strings.write_string(&b,program)
        done=at
    }
    if done==0 {return text}
    strings.write_string(&b,text[done:])
    return strings.to_string(b)
}
