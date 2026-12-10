package kai

import "core:fmt"
import "core:os"
import "core:strings"
import "core:unicode/utf8"
import "mirai:store"

// What a workspace does not version. Structural rules, in code, hold for
// every workspace: the engine's folder, the folders of another version
// control, the checkouts its owner names and operating-system litter. The
// rest is the project's: one list, .kaiignore at its root, versioned as any
// file. A line is a pattern that excludes; nothing takes a path back in.
//   name      a file or a folder of that name, at any depth
//   folder/   a folder alone, with what it holds
//   a/b, /a   a path from the root (a slash before its end)
//   *         any run of characters within one name
// A blank line and one that begins with # say nothing. ASCII letters match
// in either case on every system, so every machine versions the same files.

IGNORE_FILE :: ".kaiignore"
IGNORE_BYTES_MAX :: 64<<10 // bytes of a list
IGNORE_RULES_MAX :: 1024   // patterns of a list
@(private) TOO_LARGE :: "a list of more than 64 KiB"

// The list a new project starts with.
IGNORE_DEFAULT :: `# What Kai does not version in this project: one pattern a line.
#   name      a file or a folder of that name, anywhere
#   folder/   a folder alone, with what it holds
#   a/b, /a   a path from the root of the project
#   *         any run of characters within one name
.env
.env.*
*.pem
*.key
.idea/
.vscode/
node_modules/
.venv/
__pycache__/
`

@(private) ENGINE_FOLDER :: ".mirai"
@(private) VERSION_CONTROL :: [?]string{".git",".hg",".svn",".jj"}
@(private) LITTER :: [?]string{".DS_Store","Thumbs.db","desktop.ini"}

Ignore_Rule :: struct {
    pattern:string, // as its line wrote it, less the slashes at its ends
    line:int,       // of the list, from 1
    rooted:bool,    // a path from the root: it began with a slash or holds one
    folder:bool,    // it ended with a slash: a folder alone
}

// The rules of one walk. The zero value holds the structural ones alone.
Ignore :: struct {
    rules:[dynamic]Ignore_Rule, // their patterns point into the text they were read from
    checkouts:[]string,         // folders from the root that another version control makes; "" is none
}

// What a walk left out: a folder once, with a slash at its end, not what it holds.
Ignored :: struct {
    path:string,
    rule:string, // the pattern of a line of the list, or what a structural rule says
    line:int,    // of the list; 0 for a structural rule
}

// Whether text matches pattern: * is any run of bytes but a slash, and ASCII
// letters match in either case. One pass that goes back to the last *, so
// a line of many * costs len(pattern)*len(text) at most.
@(private)
glob :: proc(pattern,text:string) -> bool {
    fold :: proc(c:u8) -> u8 {return c>='A' && c<='Z'?c|0x20:c}
    p,t,star,mark:=0,0,-1,0
    for t<len(text) {
        switch {
        case p<len(pattern) && pattern[p]=='*':
            star,mark=p,t
            p+=1
        case p<len(pattern) && fold(pattern[p])==fold(text[t]):
            p+=1
            t+=1
        case star>=0 && text[mark]!='/':
            mark+=1
            p,t=star+1,mark
        case: return false
        }
    }
    for p<len(pattern) && pattern[p]=='*' {p+=1}
    return p==len(pattern)
}

// Whether a rule leaves out the entry at path, relative with forward
// slashes, whose folders on the way no rule leaves out: the rule and its
// line. The list itself is never left out.
ignore_entry :: proc(ig:^Ignore,path:string,folder:bool) -> (rule:string,line:int,hit:bool) {
    name:=path[strings.last_index_byte(path,'/')+1:]
    if path=="" {return "",0,true}
    if glob(ENGINE_FOLDER,path) {return "what the engine makes on each machine",0,true}
    for v in VERSION_CONTROL {
        if glob(v,name) {return "the folder of another version control",0,true}
    }
    for l in LITTER {
        if glob(l,name) {return "operating-system litter",0,true}
    }
    for c in ig.checkouts {
        if c!="" && glob(c,path) {return "the checkout of a plugin from git, which git versions",0,true}
    }
    if glob(IGNORE_FILE,path) {return}
    for &r in ig.rules {
        if (folder || !r.folder) && glob(r.pattern,r.rooted?path:name) {return r.pattern,r.line,true}
    }
    return
}

// The same of any path: each folder on its way is asked first.
ignore_path :: proc(ig:^Ignore,path:string,folder:=false) -> (rule:string,line:int,hit:bool) {
    for i in 0..<len(path) {
        if path[i]!='/' {continue}
        if rule,line,hit=ignore_entry(ig,path[:i],true);hit {return}
    }
    return ignore_entry(ig,path,folder)
}

// Whether a structural rule leaves path out: what is not a project's own in
// any workspace, whatever its list says.
structural :: proc(path:string) -> bool {
    _,_,hit:=ignore_path(&Ignore{},path)
    return hit
}

// Adds to ig the patterns of the lines of text that read, which point into
// it. line: the first that does not, with why; 0 when every one reads.
ignore_parse :: proc(ig:^Ignore,text:string) -> (line:int,why:string) {
    if len(text)>IGNORE_BYTES_MAX {return 1,TOO_LARGE}
    rest:=text
    for n:=1;rest!="";n+=1 {
        row:=rest
        rest=""
        if end:=strings.index_byte(row,'\n');end>=0 {row,rest=row[:end],row[end+1:]}
        row=strings.trim(row," \t\r")
        if row=="" || row[0]=='#' {continue}
        r,refused:=rule_parse(row)
        r.line=n
        if refused=="" && len(ig.rules)>=IGNORE_RULES_MAX {refused=fmt.tprintf("more than %d patterns",IGNORE_RULES_MAX)}
        if refused=="" {
            if _,e:=append(&ig.rules,r);e!=nil {refused="memory ran out"}
        }
        if refused!="" && line==0 {line,why=n,refused}
    }
    return
}

@(private)
rule_parse :: proc(row:string) -> (r:Ignore_Rule,refused:string) {
    if len(row)>PATH_MAX {return {},fmt.tprintf("a line of more than %d bytes",PATH_MAX)}
    if !utf8.valid_string(row) {return {},"bytes that are not text"}
    for c in transmute([]u8)row {
        switch c {
        case 0..<0x20,0x7f: return {},"bytes that are not text"
        case '\\': return {},"a backslash: folders are separated by /"
        }
    }
    if row[0]=='!' {return {},"a line that begins with !: the list only excludes, and nothing takes a path back in"}
    if strings.contains(row,"**") {return {},"a **: a name with no slash matches at any depth already"}
    p:=row
    if p[len(p)-1]=='/' {r.folder,p=true,p[:len(p)-1]}
    if p!="" && p[0]=='/' {r.rooted,p=true,p[1:]}
    if strings.trim(p,"*/")=="" {return {},"a pattern of * alone: it would exclude every file"}
    r.rooted||=strings.index_byte(p,'/')>=0
    r.pattern=p
    rest:=p
    for {
        slash:=strings.index_byte(rest,'/')
        part:=slash<0?rest:rest[:slash]
        if part=="" || part=="." || part==".." {return {},"an empty name, a . or a .. between slashes"}
        if slash<0 {break}
        rest=rest[slash+1:]
    }
    return
}

// Adds the list of the folder root, as it is on disk, in the temp allocator;
// none when it has no such file. line and why: as ignore_parse.
ignore_read :: proc(ig:^Ignore,root:string) -> (line:int,why:string) {
    file:=strings.concatenate({root,"/",IGNORE_FILE},context.temp_allocator)
    info,e:=os.lstat(file,context.temp_allocator)
    if e!=nil || info.type!=.Regular {return}
    if info.size>IGNORE_BYTES_MAX {return 1,TOO_LARGE}
    bytes,read:=os.read_entire_file(file,context.temp_allocator)
    if read!=nil {return 1,"the file does not read: give this user access to it"}
    return ignore_parse(ig,string(bytes))
}

// Why the list of the folder root does not read, as a command says it; "" when it does.
ignore_refusal :: proc(root:string) -> string {
    ig:=Ignore{rules=make([dynamic]Ignore_Rule,context.temp_allocator)}
    line,why:=ignore_read(&ig,root)
    if line==0 {return ""}
    return fmt.tprintf("line %d of %s holds %s: change that line, then try again",line,IGNORE_FILE,why)
}

// Adds the lines that read of the list the tree holds at its root, in the
// temp allocator: what a checkout asks of the trees it goes between, which
// must go on whatever they hold.
@(private)
ignore_of_tree :: proc(ig:^Ignore,s:^store.Store,tree:store.Hash) {
    entries:=make([dynamic]Tree_Entry,context.temp_allocator)
    if _,e:=folder_get(s,tree,&entries,nil,context.temp_allocator);e!=.None {return}
    for x in entries {
        if x.name!=IGNORE_FILE || (x.kind!=.File && x.kind!=.Executable) || x.address==empty_address() {continue}
        if bytes,e:=file_bytes(s,x.address,context.temp_allocator,IGNORE_BYTES_MAX);e==.None {ignore_parse(ig,string(bytes))}
    }
}
