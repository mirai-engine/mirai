package main

import "core:os"
import "core:testing"

// --help prints the usage and does nothing else; an argument that starts with
// '-' and is no option of the command is misuse, never a name or a path.
@(test)
every_command_refuses_unknown_options_and_answers_help :: proc(t:^testing.T) {
    Case :: struct {args:[]string,code:int}
    cases:=[]Case{
        {{"new","--help"},0},
        {{"new","x","-h"},0},
        {{"worktree","new","x","--help"},0},
        {{"asset","unpack","a.mesh","--help"},0},
        {{"check","tools/mirai","--help"},0},
        {{"new","--","--help"},2},
        {{"new","--nope","x"},2},
        {{"new","-x"},2},
        {{"new","x","y"},2},
        {{"build","tools","--nope"},2},
        {{"build","engine","--nope"},2},
        {{"build","editor","-x"},2},
        {{"generate","-x"},2},
        {{"doctor","--nope"},2},
        {{"docs","-x"},2},
        {{"deps","--nope"},2},
        {{"locks","-x"},2},
        {{"measure","--nope"},2},
        {{"content","-x"},2},
        {{"worktree","new","-x"},2},
        {{"worktree","new","x","--nope"},2},
        {{"plugin","add","--nope"},2},
        {{"agent","install","-x"},2},
        {{"setup","rg","-x"},2},
        {{"setup","slang","--nope"},2},
        {{"shaders","--nope"},2},
        {{"shaders","check","-x"},2},
        {{"capture","-x"},2},
        {{"record","-x"},2},
        {{"play","test","-x"},2},
        {{"play","audit","-x"},2},
        {{"play","audit","--ticks","x"},2},
        {{"play","audit","a","b"},2},
        {{"render","compare","-x","b.json"},2},
        {{"bench","compare","-x"},2},
        {{"image","diff","a.png","-x"},2},
        {{"asset","unpack","a.mesh","--nope"},2},
        {{"asset","ls","-x"},2},
        {{"asset","dump","-x"},2},
        {{"mcp","--nope"},2},
        {{"texts","export","-x"},2},
        {{"kai","org","--help"},0},
        {{"kai","frob"},2},
        {{"kai","status","--role","x"},2},
        {{"kai","status","x"},2},
        {{"kai","log","-n","0"},2},
        {{"kai","commit","--amend"},2},
        {{"kai","commit","--split","@"},2},
        {{"kai","commit","--amend","-m","x","--offline"},2},
        {{"kai","switch"},2},
        {{"kai","restore"},2},
        {{"kai","undo","0"},2},
        {{"kai","undo","2","--to","abcd"},2},
        {{"kai","redo","x"},2},
        {{"kai","redo","--to","abcd"},2},
        {{"kai","resolve","--ours"},2},
        {{"kai","resolve","a","--ours","--theirs"},2},
        {{"kai","resolve","a","--mark","--ours"},2},
        {{"kai","resolve","--all"},2},
        {{"kai","resolve","a","--all","--ours"},2},
        {{"kai","bookmark","a","b","c"},2},
        {{"kai","bookmark","a","--delete","b"},2},
        {{"kai","sandbox"},2},
        {{"kai","sandbox","begin"},2},
        {{"kai","workspace","add"},2},
        {{"kai","workspace","drop","x"},2},
        {{"kai","workspace","prune","x"},2},
        {{"kai","publish","--public"},2},
        {{"kai","publish","a","b"},2},
        {{"kai","pull","a","b","c","d"},2},
        {{"kai","lock","a","--force"},2},
        {{"kai","lock","--steal"},2},
        {{"kai","lock","--release","--steal"},2},
        {{"kai","join"},2},
        {{"kai","org"},2},
        {{"kai","org","me","ana"},2},
        {{"kai","org","new","x","--port","1"},2},
        {{"kai","org","member","studio","bob"},2},
        {{"kai","org","member","studio","bob","--role","boss"},2},
        {{"kai","org","member","studio","bob","--role","admin","--remove"},2},
        {{"kai","org","repo","studio","add","everyone"},2},
        {{"kai","org","repo","studio","drop","game"},2},
        {{"kai","org","invite","studio","--role","boss"},2},
        {{"kai","org","invite","studio","--mine"},2},
        {{"kai","org","invite","studio","--drop","ab","--role","writer"},2},
        {{"kai","org","token","studio","make"},2},
        {{"kai","org","token","studio","drop"},2},
        {{"kai","org","token","studio","new","--scope","write"},2},
        {{"kai","org","token","studio","new","--days","0"},2},
    }
    // The tool lets a command's allocations go with its process.
    context.allocator=context.temp_allocator
    defer free_all(context.temp_allocator)
    for c in cases {
        testing.expectf(t,command_run("",c.args)==c.code,"mirai %v: exit code other than %d",c.args,c.code)
    }
    for name in ([]string{"--help","-h","--nope","-x","x","y"}) {
        testing.expectf(t,!os.exists(name),"a refused or help command left %s behind",name)
        os.remove_all(name)
    }
}
