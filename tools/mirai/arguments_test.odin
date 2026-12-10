package main

import "core:os"
import "core:strings"
import "core:testing"
import "mirai:std/base"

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
        {{"kai","publish","--access","public"},2},
        {{"kai","publish","a","b"},2},
        {{"kai","pull","a","b","c","d"},2},
        {{"kai","lock","--force"},2},
        {{"kai","lock","a","--steal"},2},
        {{"kai","org","repo","studio","hold","game"},2},
        {{"kai","org","repo","studio","hold","game","art","--role","admin"},2},
        {{"kai","org","repo","studio","hold","game","art","bo","--remove"},2},
        {{"kai","org","repo","studio","hold","game","art","--least","boss"},2},
        {{"kai","join"},2},
        {{"kai","org"},2},
        {{"kai","org","me","ana"},2},
        {{"kai","org","new","x","--port","1"},2},
        {{"kai","org","member","studio","bob"},2},
        {{"kai","org","member","studio","bob","--role","boss"},2},
        {{"kai","org","member","studio","bob","--role","admin","--remove"},2},
        {{"kai","org","repo","studio","add","everyone"},2},
        {{"kai","org","repo","studio","drop","game"},2},
        {{"kai","org","repo","studio","add","listed","--role","writer"},2},
        {{"kai","org","repo","studio","access","game"},2},
        {{"kai","org","repo","studio","access","game","listed","--role","writer"},2},
        {{"kai","org","repo","studio","access","game","org","--least","boss"},2},
        {{"kai","org","repo","studio","access","game","bob"},2},
        {{"kai","org","repo","studio","access","game","bob","--role","none","--remove"},2},
        {{"kai","org","repo","studio","access","game","bob","--least","writer"},2},
        {{"kai","publish","--org","studio","--access","everyone"},2},
        {{"kai","org","invite","studio","--role","boss"},2},
        {{"kai","org","invite","studio","--mine"},2},
        {{"kai","org","invite","studio","--drop","ab","--role","writer"},2},
        {{"kai","org","token","studio","make"},2},
        {{"kai","org","token","studio","drop"},2},
        {{"kai","org","token","studio","new","--scope","write"},2},
        {{"kai","org","token","studio","new","--days","0"},2},
        {{"kai","org","token","studio","--scope","read"},2},
        {{"kai","org","token","studio","drop","abcd","--days","3"},2},
        {{"kai","org","new","x","--role","admin"},2},
        {{"kai","org","list","--server","host:1#k"},2},
        {{"kai","org","show","studio","--drop","abcd"},2},
        {{"kai","org","member","studio","bob","--role","admin","--name","x"},2},
        {{"kai","org","--role","admin","member","studio","bob"},2},
        {{"kai","diff","--stat=1"},2},
        {{"kai","resolve","a","--ours=yes"},2},
        {{"kai","lock","--release=a.txt"},2},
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

// mirai kai on a workspace of a store of its own: what names no change, no
// file and no conflict is an error that changes nothing, and a resolve of a
// file alone lists it and leaves it in conflict.
@(test)
mirai_kai_refuses_what_names_nothing_and_lists_before_it_resolves :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-cli")
    if folder=="" {return}
    context.allocator=context.temp_allocator
    defer free_all(context.temp_allocator)
    root:=strings.concatenate({folder,"/game"})
    store_root:=strings.concatenate({folder,"/store"})
    file:=strings.concatenate({root,"/a.txt"})
    os.make_directory_all(root)
    testing.expect(t,os.write_entire_file(strings.concatenate({root,"/project.mirai"}),transmute([]u8)string("{\"name\": \"Cli\"}\n"))==nil)
    // text: what a.txt holds before the command; code: what the command exits with.
    Step :: struct {text:string,args:[]string,code:int}
    steps:=[]Step{
        {"base\n",{"init"},0},
        {"",{"commit","-m","base"},0},
        {"",{"bookmark","base","@-"},0},
        {"",{"diff","nope"},1},
        {"",{"diff","@-","nope.txt"},1},
        {"",{"diff","a.txt","--stat"},0},
        {"",{"undo","--to","zzzz"},1},
        {"ours, edited\n",{"restore","@-","nope.txt"},1},
        {"",{"restore","@-","../a.txt"},1},
        {"",{"commit","-m","ours"},0},
        {"",{"bookmark","ours","@-"},0},
        {"",{"switch","base"},0},
        {"theirs\n",{"commit","-m","theirs"},0},
        {"",{"bookmark","theirs","@-"},0},
        {"",{"switch","ours","theirs"},0},
        {"",{"resolve"},0},
        {"",{"resolve","a.txt"},0},
        {"",{"resolve","a.txt","--pick","line"},1},
        {"",{"resolve","b.txt","--ours"},1},
        {"",{"resolve","a.txt","--ours"},0},
        {"",{"resolve","a.txt","--ours"},1},
        {"",{"bookmark","ours","--remove"},0},
        {"",{"bookmark","ours","--remove"},1},
    }
    for step,i in steps {
        if step.text!="" {testing.expect(t,os.write_entire_file(file,transmute([]u8)step.text)==nil)}
        args:=make([dynamic]string)
        append(&args,"kai")
        append(&args,..step.args)
        append(&args,"--project",root,"--store",store_root)
        testing.expectf(t,command_run("",args[:])==step.code,"step %d, mirai kai %v: exit code other than %d",i,step.args,step.code)
    }
    bytes,_:=os.read_entire_file(file,context.temp_allocator)
    testing.expect_value(t,string(bytes),"ours, edited\n")
}
