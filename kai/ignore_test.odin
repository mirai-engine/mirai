package kai

import "core:fmt"
import "core:strings"
import "core:testing"

@(private="file")
list_of :: proc(text:string) -> (ig:Ignore,line:int,why:string) {
    ig.rules=make([dynamic]Ignore_Rule,context.temp_allocator)
    line,why=ignore_parse(&ig,text)
    return
}

// The grammar of the list: a name at any depth, a path from the root, a
// folder alone and * within one name, with the structural rules under it.
@(test)
a_list_matches_names_paths_folders_and_stars :: proc(t:^testing.T) {
    Case :: struct {list,path:string,folder,hit:bool}
    cases:=[?]Case{
        // A name with no slash: a file or a folder of that name, at any depth, with what it holds.
        {".env",".env",false,true},
        {".env","server/.env",false,true},
        {".env","server/.env/keys.txt",false,true},
        {".env",".environment",false,false},
        {".env","a.env",false,false},
        {".ENV","Server/.Env",false,true},
        // A slash at the end: a folder alone.
        {"build/","build",true,true},
        {"build/","tools/build/out.bin",false,true},
        {"build/","build",false,false},
        {"build/","docs/build",false,false},
        // A slash before the end: a path from the root.
        {"/todo.txt","todo.txt",false,true},
        {"/todo.txt","docs/todo.txt",false,false},
        {"tools/cache","tools/cache/a/b",false,true},
        {"tools/cache","x/tools/cache",false,false},
        {"tools/cache/","tools/cache",false,false},
        {"/tools/","tools",true,true},
        // A star: any run of characters within one name, none included.
        {"*.pem","keys/server.pem",false,true},
        {"*.pem","keys/server.pem.txt",false,false},
        {".env.*",".env.local",false,true},
        {".env.*",".env",false,false},
        {"*.blend1","art/tree.blend1",false,true},
        {"a*b*c","axxbyyc",false,true},
        {"a*b*c","abc",false,true},
        {"a*b*c","axxbyy",false,false},
        {"assets/*.tmp","assets/a.tmp",false,true},
        {"assets/*.tmp","assets/sub/a.tmp",false,false},
        {"assets/*/raw","assets/hero/raw/a.psd",false,true},
        {"assets/*/raw","assets/hero/skin/raw",false,false},
        {"*.*","Makefile",false,false},
        // Lines that say nothing, and spaces at the ends of one.
        {"# .env\n\n  \t\r\n",".env",false,false},
        {"  node_modules/ \r\n","web/node_modules/x.js",false,true},
        // A byte order mark before the first line says nothing.
        {"\xef\xbb\xbf.env\n",".env",false,true},
        // The list itself is never left out; what no workspace versions always is.
        {".*",".kaiignore",false,false},
        {".*","sub/.kaiignore",false,true},
        {"",".mirai/gen/world.odin",false,true},
        {"",".MIRAI",true,true},
        {"","game/.mirai",true,false},
        {"","plugins/terrain/.git/HEAD",false,true},
        {"","a/.JJ",true,true},
        {"","assets/.gitignore",false,false},
        {"","art/Thumbs.db",false,true},
        {"","desktop.ini",false,true},
        {"","assets/a.scene",false,false},
        {"","",false,true},
        {"","/a",false,true},
    }
    for c in cases {
        ig,line,why:=list_of(c.list)
        testing.expectf(t,line==0,"%q reads: line %d holds %s",c.list,line,why)
        _,_,hit:=ignore_path(&ig,c.path,c.folder)
        testing.expectf(t,hit==c.hit,"%q over %q: %v",c.list,c.path,hit)
    }
    ig,_,_:=list_of("a.txt\n\n# two\n/b/\n")
    rule,line,hit:=ignore_path(&ig,"b/c.txt")
    testing.expect(t,hit && line==4 && rule=="/b/","a hit names its line and its pattern as written")
    testing.expect(t,structural(".git/HEAD") && !structural(".env") && !structural("plugins/unreal/plugin.mirai"))
}

// What a list may not hold is refused by its line, and the lines that read
// beside it still hold: a negation, a **, a backslash, bytes that are not
// text, a line or a list past its bound, and a pattern that would leave out
// every file. A line of many stars over a long name ends.
@(test)
hostile_lists_are_refused_by_line :: proc(t:^testing.T) {
    long:=strings.repeat("a",PATH_MAX+1,context.temp_allocator)
    cases:=[?]string{
        "!keep.txt","**/x","a/**","a\\b","a\x00b","a\tb","\xff\xfe","caf\xc3",long,
        "*","**","/","//","*/","/*","/*/","*/*","***",
        "a//b","/a/./b","../x","a/..","./a",
    }
    for bad in cases {
        ig,line,why:=list_of(fmt.tprintf(".env\n%s\nvendor/\n",bad))
        testing.expectf(t,line==2 && why!="" && len(ig.rules)==2,"%q is refused at its line: %d %q, %d rules",bad[:min(len(bad),16)],line,why,len(ig.rules))
        _,_,every:=ignore_path(&ig,"assets/a.scene")
        _,_,env:=ignore_path(&ig,"x/.env")
        testing.expectf(t,!every && env,"%q leaves the other lines as they are",bad[:min(len(bad),16)])
    }
    // A bound of the whole list is said of the list, not of a line.
    huge:=strings.repeat("a.txt\n",IGNORE_BYTES_MAX/6+1,context.temp_allocator)
    ig,line,why:=list_of(huge)
    testing.expect(t,line==0 && len(ig.rules)==0,"a list past its bytes holds no rule")
    testing.expect_value(t,ignore_said(line,why),"the list .kaiignore is larger than 64 KiB: shorten it")
    many:=strings.repeat("a\n",IGNORE_RULES_MAX+2,context.temp_allocator)
    ig,line,why=list_of(many)
    testing.expect_value(t,ignore_said(line,why),"the list .kaiignore holds more than 1024 patterns: shorten it")
    ig,line,why=list_of(".env\n!keep\n")
    testing.expect_value(t,ignore_said(line,why),"line 2 of .kaiignore holds a line that begins with !: the list only excludes, and nothing takes a path back in: change that line")
    // The list of a tree has no bound of a snapshot: every pattern of its sides holds.
    tree:=Ignore{rules=make([dynamic]Ignore_Rule,context.temp_allocator)}
    line,why=ignore_parse(&tree,many,false)
    testing.expect(t,line==0 && len(tree.rules)==IGNORE_RULES_MAX+2,"a tree's list takes every pattern")

    stars:=strings.repeat("*a",PATH_MAX/2-1,context.temp_allocator)
    name:=strings.repeat("a",NAME_BYTES_MAX,context.temp_allocator)
    ig,line,_=list_of(strings.concatenate({stars,"b\n"},context.temp_allocator))
    testing.expect_value(t,line,0)
    _,_,hit:=ignore_path(&ig,name)
    testing.expect(t,!hit,"many stars that match nothing end")
}

// Lines alone match what a list names that is no list of a workspace (the
// names of secrets): no structural rule answers for them.
@(test)
lines_alone_ask_no_structural_rule :: proc(t:^testing.T) {
    ig,_,_:=list_of("*.key\n")
    Case :: struct {path:string,hit:bool}
    cases:=[?]Case{{"art/.DS_Store",false},{"Thumbs.db",false},{".mirai/x",false},{"a/.git/HEAD",false},{".git/deploy.key",true},{".kaiignore",false},{"a/b.key",true}}
    for c in cases {
        _,_,hit:=ignore_path(&ig,c.path,lines_alone=true)
        testing.expectf(t,hit==c.hit,"%s: %v",c.path,hit)
    }
}
