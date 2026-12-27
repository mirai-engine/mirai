package kai

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"
import "mirai:std/base"
import "mirai:store"

// What a workspace does not version. Structural rules, in code, hold for
// every workspace: what Kai keeps of a workspace (STATE_FOLDER), the engine's
// folder, the folders of another version control, the checkouts its owner
// names and operating-system litter. The rest is the project's: one list,
// .kaiignore at its root, versioned as any file. A line is a pattern that
// excludes; nothing takes a path back in.
//   name      a file or a folder of that name, at any depth
//   folder/   a folder alone, with what it holds
//   a/b, /a   a path from the root (a slash before its end)
//   *         any run of characters within one name
// A blank line and one that begins with # say nothing. ASCII letters match
// in either case on every system, so every machine versions the same files.
// The list is the entry of the root spelled .kaiignore, byte for byte, on
// every system: a root entry that differs from it in case alone is refused,
// so no system reads a list another does not.

IGNORE_FILE :: ".kaiignore"
IGNORE_BYTES_MAX :: 64<<10 // bytes of a list a snapshot takes
IGNORE_RULES_MAX :: 1024   // patterns of a list a snapshot takes
// Bytes of the list of a tree: a merge of as many lists as a conflict has
// sides passes the bounds of one, and no snapshot is there to refuse it.
@(private) IGNORE_TREE_BYTES_MAX :: CONFLICT_SIDES_MAX*IGNORE_BYTES_MAX
@(private) TOO_LARGE :: "is larger than 64 KiB: shorten it"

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
*.p12
*.pfx
*.jks
*.keystore
id_rsa
id_dsa
id_ecdsa
id_ed25519
credentials.json
.npmrc
.netrc
.idea/
.vscode/
node_modules/
.venv/
__pycache__/
`

@(private) ENGINE_FOLDER :: ".mirai"
@(private) VERSION_CONTROL :: [?]string{".git",".hg",".svn",".jj"}
// *.kai-tmp: a file a checkout cut midway was writing, or took away (files_back).
@(private) LITTER :: [?]string{".DS_Store","Thumbs.db","desktop.ini","._*","*"+TEMP_SUFFIX}
@(private) LITTER_RULE :: "litter of the system or of a switch cut midway"

Ignore_Rule :: struct {
    text:string,    // its line, as the list wrote it
    pattern:string, // text less the slashes at its ends
    line:int,       // of the list, from 1
    rooted:bool,    // a path from the root: it began with a slash or holds one
    folder:bool,    // it ended with a slash: a folder alone
}

// The rules of one walk. The zero value holds the structural ones alone.
Ignore :: struct {
    private_lists:[dynamic]Private_Rules, // disk and checkout rules, evaluated independently
    rules:[dynamic]Ignore_Rule, // their patterns point into the text they were read from
    checkouts:[]string,         // folders from the root that another version control makes; "" is none
}

// What a walk left out: a folder once, with a slash at its end, not what it holds.
Ignored :: struct {
    path:string,
    rule:string, // the line of the list as written, or what a structural rule or skipped_add says
    line:int,    // of the list; 0 for the others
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
// line. The list itself is never left out. lines_alone: the structural rules
// are not asked, as for patterns that are no list of a workspace.
ignore_entry :: proc(ig:^Ignore,path:string,folder:bool,lines_alone:=false) -> (rule:string,line:int,hit:bool) {
    name:=path[strings.last_index_byte(path,'/')+1:]
    if !lines_alone {
        if path=="" {return "",0,true}
        if glob(ENGINE_FOLDER,path) {return "what the engine makes on each machine",0,true}
        if glob(STATE_FOLDER,name) {return "what Kai keeps of a workspace",0,true}
        for v in VERSION_CONTROL {
            if glob(v,name) {return "the folder of another version control",0,true}
        }
        if litter(name) {return LITTER_RULE,0,true}
        for c in ig.checkouts {
            if c!="" && glob(c,path) {return "the checkout of a plugin from git, which git versions",0,true}
        }
        if path==PRIVATE_FILE {return}
        // A later negation can make a child public. Always descend into
        // private folders and ask the lists about the full file path.
        if !folder {
            for &rules in ig.private_lists {
                if private_match(&rules,path) {return PRIVATE_FILE,0,true}
            }
        }
        if path==IGNORE_FILE {return}
    }
    for &r in ig.rules {
        if (folder || !r.folder) && glob(r.pattern,r.rooted?path:name) {return r.text,r.line,true}
    }
    return
}

@(private)
litter :: proc(name:string) -> bool {
    for l in LITTER {
        if glob(l,name) {return true}
    }
    return false
}

// The same of any path: each folder on its way is asked first.
ignore_path :: proc(ig:^Ignore,path:string,folder:=false,lines_alone:=false) -> (rule:string,line:int,hit:bool) {
    for i in 0..<len(path) {
        if path[i]!='/' {continue}
        if rule,line,hit=ignore_entry(ig,path[:i],true,lines_alone);hit {return}
    }
    return ignore_entry(ig,path,folder,lines_alone)
}

// Whether a structural rule leaves path out: what is not a project's own in
// any workspace, whatever its list says.
structural :: proc(path:string) -> bool {
    _,_,hit:=ignore_path(&Ignore{},path)
    return hit
}

// Adds to ig the patterns of the lines of text that read, which point into
// it; a byte order mark before the first says nothing. why: "" when the
// whole list reads, else what the first line that does not holds, with its
// line, or what is wrong with the list as a whole, with line 0
// (ignore_said). bounded: the bounds of a list a snapshot takes hold.
ignore_parse :: proc(ig:^Ignore,text:string,bounded:=true) -> (line:int,why:string) {
    if bounded && len(text)>IGNORE_BYTES_MAX {return 0,TOO_LARGE}
    rest:=strings.trim_prefix(text,"\xef\xbb\xbf")
    count:=0
    for n:=1;rest!="";n+=1 {
        row:=rest
        rest=""
        if end:=strings.index_byte(row,'\n');end>=0 {row,rest=row[:end],row[end+1:]}
        row=strings.trim(row," \t\r")
        if row=="" || row[0]=='#' {continue}
        r,refused:=rule_parse(row)
        r.line=n
        if refused!="" {
            if why=="" {line,why=n,refused}
            continue
        }
        count+=1
        if bounded && count>IGNORE_RULES_MAX {return 0,fmt.tprintf("holds more than %d patterns: shorten it",IGNORE_RULES_MAX)}
        if _,e:=append(&ig.rules,r);e!=nil {return 0,"does not fit in memory"}
    }
    return
}

// What a command says of a list that does not read (ignore_parse); "" when it does.
ignore_said :: proc(line:int,why:string) -> string {
    switch {
    case why=="": return ""
    case line>0: return fmt.tprintf("line %d of %s holds %s: change that line",line,IGNORE_FILE,why)
    }
    return fmt.tprintf("the list %s %s",IGNORE_FILE,why)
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
    r.text,r.pattern=row,p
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

// Adds the list of the folder root, as it is on disk, in the temp allocator.
// file: its entry of the folder, with no name when the folder has no list.
// line and why: as ignore_parse.
ignore_read :: proc(ig:^Ignore,root:string) -> (file:base.Folder_Entry,line:int,why:string) {
    listed,e:=base.folder_list(root,context.temp_allocator)
    if e!=nil {return {},0,"is not looked for: the folder of the project does not list"}
    for entry in listed {
        switch {
        case entry.name==IGNORE_FILE: file=entry
        case strings.equal_fold(entry.name,IGNORE_FILE):
            return {},0,fmt.tprintf("is spelled %s here: name it %s, in lowercase, so every system reads the same list",entry.name,IGNORE_FILE)
        }
    }
    if file.name=="" {return}
    if file.kind!=.File {return file,0,"is no file: a list is a file of text"}
    if file.size>IGNORE_BYTES_MAX {return file,0,TOO_LARGE}
    bytes,read:=os.read_entire_file(strings.concatenate({root,"/",IGNORE_FILE},context.temp_allocator),context.temp_allocator)
    if read!=nil {return file,0,"does not read: give this user access to it"}
    line,why=ignore_parse(ig,string(bytes))
    return
}

// Why the list of the folder root does not read, as a command says it; "" when it does.
ignore_refusal :: proc(root:string) -> string {
    ig:=Ignore{rules=make([dynamic]Ignore_Rule,context.temp_allocator)}
    _,line,why:=ignore_read(&ig,root)
    return ignore_said(line,why)
}

// Adds the list the tree holds at its root, in the temp allocator: what a
// checkout asks of the trees it goes between. A list in conflict gives the
// lines of every side, so what any of them leaves out stays as it is. A line
// that does not read adds nothing and stops nothing: no snapshot writes one,
// and a checkout that refused it would leave a commit no workspace reaches.
@(private)
ignore_of_tree :: proc(ig:^Ignore,s:^store.Store,tree:store.Hash) -> Error {
    entries:=make([dynamic]Tree_Entry,context.temp_allocator)
    _=folder_get(s,tree,&entries,nil,context.temp_allocator) or_return
    for name in ([2]string{IGNORE_FILE,PRIVATE_FILE}) {
        at,found:=slice.binary_search_by(entries[:],name,proc(x:Tree_Entry,name:string) -> slice.Ordering {return slice.cmp(x.name,name)})
        if found {ignore_tree_entry(ig,s,entries[at]) or_return}
    }
    return .None
}

@(private)
ignore_tree_entry :: proc(ig:^Ignore,s:^store.Store,entry:Tree_Entry) -> Error {
    sides:=terms_make(Term,context.temp_allocator)
    #partial switch entry.kind {
    case .File,.Executable: append(&sides.adds,term_of(entry))
    case .Conflict: conflict_get(s,entry.address,&sides) or_return
    }
    for side in sides.adds {
        if (side.kind!=.File && side.kind!=.Executable) || side.address==empty_address() {continue}
        bytes:=file_bytes(s,side.address,context.temp_allocator,IGNORE_TREE_BYTES_MAX) or_return
        if entry.name==PRIVATE_FILE {
            rules:=private_parse(string(bytes))
            if rules.error!=.None {return rules.error}
            if _,e:=append(&ig.private_lists,rules);e!=nil {return .Out_Of_Memory}
        } else {ignore_parse(ig,string(bytes),false)}
    }
    return .None
}
