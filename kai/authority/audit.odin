package authority

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import "mirai:kai"

// The log of an org: one line for each change of its documents that another
// member sees (the org made, a member, a repository, an invite, a token, a
// move of a bookmark, a rule of a path, a hold taken from or dropped for
// another), written once the change is and never changed after. A device's
// own head and its own locks are not in it: they are that device's alone.
//
// A line is the time in ns, the key of who did it, the repository it was done
// in ("-": the org itself) and what was done, a space between each. The lines
// are documents of the backing as any other, in numbered segments
// log/<org>/<n>: the last is written again whole with the next line while
// nobody else wrote it, and past AUDIT_SEGMENT the line begins the next, so
// nothing is appended in place and a segment that is not the last never
// changes.

AUDIT_SEGMENT :: 256<<10  // bytes past which a segment takes no more lines
AUDIT_READ_MAX :: 512<<10 // bytes one read answers with

// One line of the log as its reader shows it.
Audit_Entry :: struct {
    at:i64,           // ns
    by:kai.Key,
    repo:kai.Repo_Id, // zero: the org itself
    what:string,      // in the line it was read from
}

// The name of segment n of the log of org, in buffer (DOC_NAME bytes).
@(private)
audit_doc :: proc(org:kai.Org_Id,n:u32,buffer:[]u8) -> string {
    id:=org
    number:=transmute([4]u8)u32be(n)
    at:=copy(buffer,"log/")
    at+=len(kai.hex_text(id[:],buffer[at:]))
    at+=copy(buffer[at:],"/")
    return string(buffer[:at+len(kai.hex_text(number[:],buffer[at:]))])
}

// The numbers of the segments of the log of org, ascending, in allocator.
@(private)
audit_segments :: proc(b:Backing,org:kai.Org_Id,allocator:runtime.Allocator) -> (numbers:[]u32,error:Error) {
    buffer:[DOC_NAME]u8
    prefix:=audit_doc(org,0,buffer[:])
    prefix=prefix[:len(prefix)-2*size_of(u32)]
    names:=b.list(b.data,prefix,allocator) or_return
    found,e:=make([dynamic]u32,0,len(names),allocator)
    if e!=nil {return nil,.Out_Of_Memory}
    for name in names {
        number:[4]u8
        if kai.hex_parse(name[len(prefix):],number[:]) {append(&found,u32(transmute(u32be)number))}
    }
    slice.sort(found[:])
    return found[:],.None
}

// Adds to the log of org the line of what who did at now, in repo when it
// names one: what a write of a document ends with, so its error is the
// write's.
@(private)
audit :: proc(b:Backing,org:kai.Org_Id,repo:kai.Repo_Id,who:kai.Key,now:i64,allocator:runtime.Allocator,format:string,args:..any) -> Error {
    k,r:=who,repo
    key_text:[2*size_of(kai.Key)]u8
    repo_text:[2*size_of(kai.Repo_Id)]u8
    sb:=strings.builder_make(allocator)
    fmt.sbprintf(&sb,"%d %s %s ",now,kai.hex_text(k[:],key_text[:]),repo=={}?"-":kai.hex_text(r[:],repo_text[:]))
    fmt.sbprintf(&sb,format,..args)
    for &c in sb.buf {
        if c<0x20 || c==0x7f {c=' '}
    }
    if _,e:=append(&sb.buf,'\n');e!=nil {return .Out_Of_Memory}
    for _ in 0..<UPDATE_TRIES {
        numbers:=audit_segments(b,org,allocator) or_return
        n:=len(numbers)>0?numbers[len(numbers)-1]:0
        buffer:[DOC_NAME]u8
        name:=audit_doc(org,n,buffer[:])
        held,version,e:=b.get(b.data,name,allocator)
        if e!=.None && e!=.Missing {return e}
        if len(held)>0 && len(held)+len(sb.buf)>AUDIT_SEGMENT {
            name=audit_doc(org,n+1,buffer[:])
            held,version=nil,{}
        }
        joined,me:=slice.concatenate([][]u8{held,sb.buf[:]},allocator)
        if me!=nil {return .Out_Of_Memory}
        if _,pe:=b.put(b.data,name,joined,version);pe!=.Conflict {return pe}
    }
    return .Busy
}

// What a write of a document ends with: its error, or its line of the log.
@(private)
logged :: proc(e:Error,b:Backing,org:kai.Org_Id,repo:kai.Repo_Id,who:kai.Key,now:i64,allocator:runtime.Allocator,format:string,args:..any) -> Error {
    if e!=.None {return e}
    return audit(b,org,repo,who,now,allocator,format,..args)
}

// The start of an id as a line of the log names it: 12 hex digits, which %s prints.
@(private)
short :: proc(id:[]u8) -> (text:[12]u8) {
    kai.hex_text(id,text[:])
    return
}

// What a line of the log calls a role, who a repository is for and why a bookmark moved.
@(private)
ROLE_WORDS :: [kai.Role]string{.None="none",.Reader="reader",.Writer="writer",.Admin="admin"}
@(private)
ACCESS_WORDS :: [Repo_Access]string{.Org="the org",.Public="anyone to read",.Listed="those it lists"}
@(private)
POLICY_WORDS :: [Cache_Policy]string{.Writers="its writers and tokens",.Tokens_Only="tokens alone"}
@(private)
WHY_WORDS :: [Move_Why]string{.Publish="publish",.Create="publish",.Revert="revert",.Obliterate="obliterate"}

// The roles a repository lists that differ from those it listed, as a line of
// the log says them after who it is for: each member whose role there
// changed, and each it lists no more.
@(private)
roles_changed :: proc(o:^Org,was,now:[]Repo_Role,allocator:runtime.Allocator) -> string {
    b:=strings.builder_make(allocator)
    say :: proc(b:^strings.Builder,o:^Org,key:kai.Key,what:string) {
        key:=key
        if at,found:=place(o.members[:],key);found {fmt.sbprintf(b,"; %s@%s (%s) %s",o.members[at].name,o.members[at].device,short(key[:]),what)}
    }
    words:=ROLE_WORDS
    for x in now {
        if at,found:=place(was,x.key);!found || was[at].role!=x.role {say(&b,o,x.key,words[x.role])}
    }
    for x in was {
        if _,found:=place(now,x.key);!found {say(&b,o,x.key,"by its role in the org")}
    }
    return strings.to_string(b)
}

// The last lines of the log of org, oldest first, in allocator: at most limit
// of them and AUDIT_READ_MAX bytes. An admin's.
audit_read :: proc(b:Backing,org:kai.Org_Id,actor:kai.Key,limit:int,allocator:=context.temp_allocator) -> (text:[]u8,error:Error) {
    o,_:=org_load(b,org,allocator) or_return
    if !is_admin(&o,actor) {return nil,.Unauthorized}
    if limit<=0 {return nil,.Invalid_Argument}
    numbers:=audit_segments(b,org,allocator) or_return
    parts:=make([dynamic][]u8,allocator)
    lines,size:=0,0
    #reverse for n in numbers {
        if lines>=limit || size>=AUDIT_READ_MAX {break}
        buffer:[DOC_NAME]u8
        held,_,e:=b.get(b.data,audit_doc(org,n,buffer[:]),allocator)
        if e==.Missing {continue}
        if e!=.None {return nil,e}
        if _,ie:=inject_at(&parts,0,held);ie!=nil {return nil,.Out_Of_Memory}
        lines+=bytes.count(held,{'\n'})
        size+=len(held)
    }
    joined,me:=slice.concatenate(parts[:],allocator)
    if me!=nil {return nil,.Out_Of_Memory}
    // What is past limit or past the bound goes from its start, by whole lines.
    start,kept:=len(joined),0
    for at:=len(joined)-1;at>=0;at-=1 {
        if at>0 && joined[at-1]!='\n' {continue}
        if kept==limit || len(joined)-at>AUDIT_READ_MAX {break}
        start=at
        kept+=1
    }
    return joined[start:],.None
}

// The entry of one line of a log, without its end of line; ok false when it is none.
audit_parse :: proc(line:string) -> (entry:Audit_Entry,ok:bool) {
    field :: proc(rest:^string) -> string {
        cut:=strings.index_byte(rest^,' ')
        if cut<0 {cut=len(rest)}
        text:=rest[:cut]
        rest^=rest[min(cut+1,len(rest)):]
        return text
    }
    rest:=line
    at,timed:=strconv.parse_i64_of_base(field(&rest),10)
    if !timed || at<0 || !kai.hex_parse(field(&rest),entry.by[:]) {return {},false}
    if repo:=field(&rest);repo!="-" && !kai.hex_parse(repo,entry.repo[:]) {return {},false}
    if rest=="" || !utf8.valid_string(rest) {return {},false}
    for c in transmute([]u8)rest {
        if c<0x20 || c==0x7f {return {},false}
    }
    entry.at,entry.what=at,rest
    return entry,true
}
