package kai

import "core:os"
import "core:strings"
import "core:unicode/utf8"
import "mirai:std/base"

PRIVATE_FILE :: ".kaiprivate"

// As for Ignore, the rules point into the text. Only the lines of the
// list decide, from last to first. A leading ! takes a path back out.
Private_Rules :: struct {
    rules:[dynamic]Ignore_Rule,
    source:string, // owned by private_load; private_parse borrows its input and leaves this empty
    error:Error,
}

@(private)
private_rule :: proc(row:string) -> (r:Ignore_Rule,ok:bool) {
    if row=="" || row[0]=='#' || len(row)>PATH_MAX {return}
    p:=strings.trim_prefix(row,"!")
    if p=="" {return}
    // Let rule_parse decide names, slashes and bounds. Here even a list
    // of stars alone is meaningful. Mask stars without moving the slashes.
    buf:[PATH_MAX]u8
    copy(buf[:],transmute([]u8)p)
    for &c in buf[:len(p)] {if c=='*' {c='?'}}
    why:string
    r,why=rule_parse(string(buf[:len(p)]))
    if why!="" {return {},false}
    r.text=row
    r.pattern=strings.trim(p,"/")
    return r,true
}

private_parse :: proc(text:string,allocator:=context.temp_allocator) -> (rules:Private_Rules) {
    if len(text)>IGNORE_BYTES_MAX {return {error=.Too_Large}}
    rules.rules=make([dynamic]Ignore_Rule,allocator)
    rest:=strings.trim_prefix(text,"\xef\xbb\xbf")
    n:=0
    for row in strings.split_iterator(&rest,"\n") {
        n+=1
        line:=strings.trim(row," \t\r")
        if line=="" || line[0]=='#' {continue}
        r,ok:=private_rule(line)
        if !ok {rules.error=.Invalid_Argument;continue}
        if len(rules.rules)>=IGNORE_RULES_MAX {rules.error=.Too_Large;break}
        r.line=n
        if _,e:=append(&rules.rules,r);e!=nil {rules.error=.Out_Of_Memory;break}
    }
    return
}

// As for .kaiignore, a link or a different spelling is no list.
@(private)
private_read :: proc(root:string,allocator:=context.temp_allocator) -> (string,Error) {
    entries,e:=base.folder_list(root,context.temp_allocator)
    if e!=nil {return "",.Io}
    found:=false
    for entry in entries {
        if !strings.equal_fold(entry.name,PRIVATE_FILE) {continue}
        if entry.name!=PRIVATE_FILE || entry.kind!=.File {return "",.Invalid_Argument}
        if entry.size>IGNORE_BYTES_MAX {return "",.Too_Large}
        found=true
    }
    if !found {return "",.None}
    bytes,read:=os.read_entire_file(path_join(root,PRIVATE_FILE),allocator)
    if read!=nil {return "",.Io}
    return string(bytes),.None
}

private_load :: proc(root:string,allocator:=context.temp_allocator) -> (rules:Private_Rules,ok:bool) {
    text,e:=private_read(root,allocator)
    if e!=.None {return {error=e},false}
    rules=private_parse(text,allocator)
    rules.source=text
    return rules,rules.error==.None
}

// Within a name ? takes one character. As in glob, only the last star
// needs another try.
@(private)
private_name :: proc(pattern,name:string) -> bool {
    if strings.index_byte(pattern,'?')<0 {return glob(pattern,name)}
    p,t,star,mark:=0,0,-1,0
    for t<len(name) {
        switch {
        case p<len(pattern) && pattern[p]=='*':
            star,mark=p,t
            p+=1
        case p<len(pattern) && pattern[p]=='?':
            _,width:=utf8.decode_rune_in_string(name[t:])
            t+=width
            p+=1
        case p<len(pattern) && glob(pattern[p:p+1],name[t:t+1]):
            p+=1
            t+=1
        case star>=0 && mark<len(name):
            _,width:=utf8.decode_rune_in_string(name[mark:])
            mark+=width
            p,t=star+1,mark
        case: return false
        }
    }
    return strings.trim(pattern[p:],"*")==""
}

// A whole ** component spans any number of folders. A final ** names
// everything below its parent. A match on a folder covers its contents.
@(private)
private_hit :: proc(r:Ignore_Rule,path:string,dir:bool) -> bool {
    pattern,rest:=r.pattern,path
    retry,mark:string
    for rest!="" {
        part,_:=strings.split_iterator(&pattern,"/")
        if part=="**" {
            retry,mark=pattern,rest
            if pattern=="" {return !r.folder || dir || strings.contains(rest,"/")}
            continue
        }
        name,_:=strings.split_iterator(&rest,"/")
        if private_name(part,name) {
            if pattern=="" {return !r.folder || dir || rest!=""}
        } else if !r.rooted {
            pattern=r.pattern
        } else if mark!="" {
            _,_=strings.split_iterator(&mark,"/")
            pattern,rest=retry,mark
        } else {return false}
    }
    return false
}

private_match :: proc(rules:^Private_Rules,path:string,dir:=false) -> bool {
    if path==PRIVATE_FILE || path=="" {return false}
    for i:=len(rules.rules)-1;i>=0;i-=1 {
        r:=rules.rules[i]
        if private_hit(r,path,dir) {return r.text[0]!='!'}
    }
    return false
}

private_patterns :: proc(root:string,allocator:=context.temp_allocator) -> ([]string,Error) {
    rules,ok:=private_load(root)
    if !ok {return nil,rules.error}
    patterns,e:=make([]string,len(rules.rules),allocator)
    if e!=nil {return nil,.Out_Of_Memory}
    for r,i in rules.rules {
        patterns[i],e=strings.clone(r.text,allocator)
        if e!=nil {
            for pattern in patterns[:i] {delete(pattern,allocator)}
            delete(patterns,allocator)
            return nil,.Out_Of_Memory
        }
    }
    return patterns,.None
}

private_add :: proc(root,pattern:string) -> (added:bool,error:Error) {
    return private_edit(root,pattern,true)
}

private_remove :: proc(root,pattern:string) -> (removed:bool,error:Error) {
    return private_edit(root,pattern,false)
}

@(private)
private_edit :: proc(root,pattern:string,add:bool) -> (changed:bool,error:Error) {
    line:=strings.trim(pattern," \t\r")
    if _,ok:=private_rule(line);!ok || strings.has_prefix(line,"\xef\xbb\xbf") {return false,.Invalid_Argument}
    text:=private_read(root) or_return
    rules:=private_parse(text)
    if rules.error!=.None {return false,rules.error}
    found:=false
    for r in rules.rules {if r.text==line {found=true;break}}
    if found==add {return false,.None}

    next:string
    if add {
        newline:=strings.contains(text,"\r\n")?"\r\n":"\n"
        sep:=text=="" || strings.has_suffix(text,"\n")?"":newline
        next=strings.concatenate({text,sep,line,newline},context.temp_allocator)
        if len(next)>IGNORE_BYTES_MAX || len(rules.rules)>=IGNORE_RULES_MAX {return false,.Too_Large}
    } else {
        // Keep the original bytes, even the BOM and an unterminated last line.
        rest:=strings.trim_prefix(text,"\xef\xbb\xbf")
        bytes:=make([]u8,len(text),context.temp_allocator)
        at:=copy(bytes,transmute([]u8)text[:len(text)-len(rest)])
        for rest!="" {
            before:=rest
            row,_:=strings.split_iterator(&rest,"\n")
            if strings.trim(row," \t\r")!=line {
                at+=copy(bytes[at:],transmute([]u8)before[:len(before)-len(rest)])
            }
        }
        next=string(bytes[:at])
    }
    file_replace(path_join(root,PRIVATE_FILE),transmute([]u8)next,false,durable=true) or_return
    return true,.None
}

private_split_files :: proc(rules:^Private_Rules,files:[]File,allocator:=context.temp_allocator) -> (public_files:[]File,private_files:[]File,error:Error) {
    hidden,e:=make([]bool,len(files),context.temp_allocator)
    if e!=nil {return nil,nil,.Out_Of_Memory}
    count:=0
    for f,i in files {
        hidden[i]=private_match(rules,f.path)
        if hidden[i] {count+=1}
    }
    public_files,e=make([]File,len(files)-count,allocator)
    if e!=nil {return nil,nil,.Out_Of_Memory}
    private_files,e=make([]File,count,allocator)
    if e!=nil {
        delete(public_files,allocator)
        return nil,nil,.Out_Of_Memory
    }
    a,b:=0,0
    for f,i in files {
        if hidden[i] {private_files[b]=f;b+=1}
        else {public_files[a]=f;a+=1}
    }
    return
}
