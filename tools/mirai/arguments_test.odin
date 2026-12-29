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
        {{"release","publish","--help"},0},
        {{"release","play","--drop-targets"},2},
        {{"release","list","--allow-duplicate-name"},2},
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
        {{"kai","team","--help"},0},
        {{"kai","frob"},2},
        {{"kai","status","--role","x"},2},
        {{"kai","status","x"},2},
        {{"kai","log","-n","0"},2},
        {{"kai","log","--pushed","--ops"},2},
        {{"kai","log","a.txt","b.txt"},2},
        {{"kai","log","a.txt","--ops"},2},
        {{"kai","log","--json=1"},2},
        {{"kai","switch","main","--json"},2},
        {{"kai","branch","--protect"},2},
        {{"kai","branch","a","--protect","--unprotect"},2},
        {{"kai","branch","a","--protect","--remove"},2},
        {{"kai","branch","a","--remote","--protect","--force"},2},
        {{"kai","log","--backups","x"},2},
        {{"kai","log","--backups","--ops"},2},
        {{"kai","push","--wip","x"},2},
        {{"kai","push","--wip","--retry"},2},
        {{"kai","pull","--wip","a@b","c@d"},2},
        {{"kai","watch","x"},2},
        {{"kai","watch","--once=1"},2},
        {{"kai","log","--backups","--once"},2},
        {{"kai","artifacts","make"},2},
        {{"kai","artifacts","record","@-","a.zip"},2},
        {{"kai","artifacts","drop","@-"},2},
        {{"kai","artifacts","list","--keep","1"},2},
        {{"kai","artifacts","record","@-","a.zip","--platform","linux","--keep-days","65536"},2},
        {{"kai","team","stats"},2},
        {{"kai","clean","--cache-max","-1"},2},
        {{"kai","clean","--cache-max","10G"},2},
        {{"kai","clone","studio","game","--token"},2},
        {{"kai","team","token","studio","--read-only"},2},
        {{"kai","team","token","studio","new","--read-only","--scope","read"},2},
        {{"kai","commit","--amend","@"},2},
        {{"kai","commit","--split","@"},2},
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
        {{"kai","branch","a","b"},2},
        {{"kai","branch","a","--delete","b"},2},
        {{"kai","branch","--in","x"},2},
        {{"kai","branch","a","--remove","--force"},2},
        {{"kai","branch","a","--in","x","--close"},2},
        {{"kai","only"},2},
        {{"kai","only","a","--all"},2},
        {{"kai","clean","x"},2},
        {{"kai","push","--access","public"},2},
        {{"kai","push","a","b"},2},
        {{"kai","pull","a","b","c","d"},2},
        {{"kai","lock","--force"},2},
        {{"kai","lock","a","--steal"},2},
        {{"kai","team","repo","studio","protect","game"},2},
        {{"kai","team","repo","studio","protect","game","art","--role","admin"},2},
        {{"kai","team","repo","studio","protect","game","art","bo","--remove"},2},
        {{"kai","team","repo","studio","protect","game","art","--least","boss"},2},
        {{"kai","org","new","x"},2},
        {{"kai","bookmark"},2},
        {{"kai","join"},2},
        {{"kai","team","unknown"},2},
        {{"kai","whoami","ana"},2},
        {{"kai","team","new","x","--port","1"},2},
        {{"kai","team","member","studio","bob"},2},
        {{"kai","team","member","studio","bob","--role","boss"},2},
        {{"kai","team","member","studio","bob","--role","admin","--remove"},2},
        {{"kai","team","repo","studio","add","everyone"},2},
        {{"kai","team","repo","studio","drop","game"},2},
        {{"kai","team","repo","studio","add","listed","--role","writer"},2},
        {{"kai","team","repo","studio","access","game"},2},
        {{"kai","team","repo","studio","access","game","listed","--role","writer"},2},
        {{"kai","team","repo","studio","access","game","team","--least","boss"},2},
        {{"kai","team","repo","studio","access","game","bob"},2},
        {{"kai","team","repo","studio","access","game","team","--force"},2},
        {{"kai","team","repo","studio","remove","game","--force"},2},
        {{"kai","team","repo","studio","access","game","bob","--role","none","--remove"},2},
        {{"kai","team","repo","studio","access","game","bob","--least","writer"},2},
        {{"kai","push","--team","studio","--access","everyone"},2},
        {{"kai","team","invite","studio","--role","boss"},2},
        {{"kai","team","invite","studio","--mine"},2},
        {{"kai","team","invite","studio","--drop","ab","--role","writer"},2},
        {{"kai","team","token","studio","make"},2},
        {{"kai","team","token","studio","drop"},2},
        {{"kai","team","token","studio","new","--scope","write"},2},
        {{"kai","team","token","studio","new","--days","0"},2},
        {{"kai","team","token","studio","--scope","read"},2},
        {{"kai","team","token","studio","drop","abcd","--days","3"},2},
        {{"kai","team","new","x","--role","admin"},2},
        {{"kai","team","list","--server","host:1#k"},2},
        {{"kai","team","show","studio","--drop","abcd"},2},
        {{"kai","team","member","studio","bob","--role","admin","--name","x"},2},
        {{"kai","team","--role","admin","member","studio","bob"},2},
        {{"kai","diff","--stat=1"},2},
        {{"kai","resolve","a","--ours=yes"},2},
        {{"kai","lock","--release=a.txt"},2},
    }
    // A case that is taken by mistake finds a store of its own, never this machine's.
    folder:=base.test_folder(t,"arguments")
    if folder=="" {return}
    // The tool lets a command's allocations go with its process.
    context.allocator=context.temp_allocator
    defer free_all(context.temp_allocator)
    for c in cases {
        args:=c.args
        if args[0]=="kai" {
            given:=make([dynamic]string)
            append(&given,..args)
            append(&given,"--store",strings.concatenate({folder,"/store"}))
            args=given[:]
        }
        testing.expectf(t,command_run("",args)==c.code,"mirai %v: exit code other than %d",c.args,c.code)
    }
    testing.expect(t,!os.exists(strings.concatenate({folder,"/store"})),"no refused or help command opens a store")
    for name in ([]string{"--help","-h","--nope","-x","x","y"}) {
        testing.expectf(t,!os.exists(name),"a refused or help command left %s behind",name)
        os.remove_all(name)
    }
}

// mirai kai on a folder that is no Mirai project, with a store of its own: what names no commit, no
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
    os.make_directory(strings.concatenate({root,"/sub"}))
    // text: what a.txt holds before the command; code: what the command exits with.
    Step :: struct {text:string,args:[]string,code:int}
    steps:=[]Step{
        {"base\n",{"init"},0},
        {"",{"commit","-m","base"},0},
        {"",{"branch","base"},0},
        {"",{"branch","base"},1},
        {"",{"diff","nope"},1},
        {"",{"diff","@-","nope.txt"},1},
        {"",{"diff","a.txt","--stat"},0},
        {"",{"undo","--to","zzzz"},1},
        {"ours, edited\n",{"restore","@-","nope.txt"},1},
        {"",{"restore","@-","../a.txt"},1},
        {"",{"commit","-m","ours"},0},
        {"",{"switch","main"},0},
        {"",{"switch","nope"},1},
        {"",{"branch","theirs"},0},
        {"theirs\n",{"commit","-m","theirs"},0},
        {"",{"switch","base"},0},
        {"",{"merge","theirs"},0},
        {"",{"resolve"},0},
        {"",{"resolve","a.txt"},0},
        {"",{"resolve","a.txt","--pick","line"},1},
        {"",{"resolve","b.txt","--ours"},1},
        {"",{"resolve","a.txt","--ours"},0},
        {"",{"resolve","a.txt","--ours"},1},
        {"",{"branch","theirs","--remove"},0},
        {"",{"branch","theirs","--remove"},1},
        {"",{"branch","base","--remove"},1},
        {"",{"branch","main","--remove"},1},
        {"",{"revert","nope"},1},
        {"",{"revert"},2},
        {"",{"commit"},0},
        {"",{"revert","@-"},1},
        {"ours, again\n",{"commit","-m","again"},0},
        {"",{"revert","@-"},0},
        {"",{"drop","@-"},0},
        {"",{"drop","@"},1},
        {"",{"undo"},0},
        {"",{"commit","--amend"},1},
        {"",{"commit","--amend","@-"},2},
        {"",{"commit","--amend","@-","-m","said better"},0},
        {"",{"only","a.txt"},0},
        {"",{"only","--all"},0},
        {"",{"branch"},0},
        {"",{"status"},0},
        {"",{"log","a.txt"},0},
        {"",{"log","nope.txt"},1},
        {"",{"branch","base","--protect"},0},
        {"",{"branch","nope","--protect"},1},
        {"",{"branch","--unprotect","base"},0},
        {"",{"branch","base","--remote","--protect"},1},
        {"",{"log","--backups"},1},
        {"",{"artifacts"},1},
        {"",{"status","--json"},0},
        {"",{"status","--ignored","--json"},0},
        {"",{"log","--json"},0},
        {"",{"log","--ops","--json"},0},
        {"",{"diff","@-","--json"},0},
        {"",{"branch","--json"},0},
        {"",{"commit","-m","as json","--json"},0},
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
    testing.expect(t,command_run("",{"kai","clean","--store",store_root})==0,"clean is of the store, in no project")
    testing.expect(t,command_run("",{"kai","clean","--cache-max","0","--json","--store",store_root})==0)
    for verb in ([]string{"init","status"}) {
        testing.expectf(t,command_run("",{"kai",verb,"--project",strings.concatenate({root,"/sub"}),"--store",store_root})==2,"%s inside a workspace names the one over it",verb)
    }
    nested:=strings.concatenate({root,"/sub/nested"})
    testing.expect(t,command_run("",{"new",nested,"--store",store_root})==2 && !os.exists(nested),"new inside a workspace makes nothing")
}

@(test)
project_option_occupies_the_project_position :: proc(t:^testing.T) {
    Case :: struct {name:string,args:[]string,want:string}
    for c in ([]Case{
        {"capture",{"--plan","--project","demo"},"demo --plan"},
        {"play",{"test","walk","--project","demo"},"test demo walk"},
        {"session",{"start","--project","demo","--copy"},"start demo --copy"},
        {"build",{"game","--release","--no-cook","--project","demo"},"game demo --release --no-cook"},
        {"content",{"demo","--","--project","arg"},"demo -- --project arg"},
        {"rpc",{"--project","demo","play.start"},"--project demo play.start"},
        {"edit",{"--project","--release"},""},
    }) {
        args,ok:=project_position(c.name,c.args)
        testing.expect_value(t,ok,c.want!="")
        if ok {testing.expect_value(t,strings.join(args," ",context.temp_allocator),c.want)}
    }
}
