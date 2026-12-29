package main

import "core:fmt"
import "core:os"
import "core:strings"
import "mirai:kai/cli"

// The rule every command follows: --help or -h prints its usage and does
// nothing else, and an argument that starts with '-' is an option it knows or
// an error, never a value given by position. What follows a -- belongs to
// another program, as do the flags check and test pass to the compiler.

// Runs the command args[0] with the rest, or prints its usage when asked.
command_run :: proc(root:string,args:[]string) -> int {
    for command in COMMANDS {
        if command.name!=args[0] {continue}
        if help_asked(args[1:]) {
            command_usage(args[0],os.stdout)
            return 0
        }
        rest,ok:=project_position(command.name,args[1:])
        if !ok {fmt.eprintfln("mirai %s: give --project once with a folder",command.name);return 2}
        return command.run(root,rest)
    }
    fmt.eprintfln("mirai: unknown command '%s'",args[0])
    usage()
    return 2
}

help_asked :: proc(args:[]string) -> bool {
    for arg in args {
        if arg=="--" {return false}
        if arg=="--help" || arg=="-h" {return true}
    }
    return false
}

// The forms of a command, one a line; those of each of its entries apart.
command_usage :: proc(name:string,out:^os.File) {
    apart:=strings.concatenate({" | ",name," "},context.temp_allocator)
    line:=strings.concatenate({"\n       mirai ",name," "},context.temp_allocator)
    first:=true
    for command in COMMANDS {
        if command.name!=name {continue}
        forms,_:=strings.replace_all(command.usage,apart,line,context.temp_allocator)
        fmt.fprintfln(out,"%s mirai %s",first?"Usage:":"\n      ",forms)
        first=false
    }
}

positional :: cli.positional
option_next :: cli.option_next
option_value :: cli.option_value
store_take :: cli.store_take

// Refuses an argument command does not take, with its usage: 2, the exit code of misuse.
argument_unknown :: proc(command,arg:string) -> int {
    argument_refuse(command,arg)
    name:=command
    if space:=strings.index_byte(command,' ');space>=0 {name=command[:space]}
    command_usage(name,os.stderr)
    return 2
}

// What argument_unknown says, without the usage.
argument_refuse :: proc(command,arg:string) {
    if positional(arg) {
        fmt.eprintfln("mirai %s: '%s' is one argument too many",command,arg)
    } else {
        fmt.eprintfln("mirai %s: '%s' is not an option of %s; a name or path that starts with '-' goes as ./%s",command,arg,command,arg)
    }
}

// argument_unknown of the first argument that is not positional; 0 when all are.
positionals_only :: proc(command:string,args:[]string) -> int {
    for arg in args {
        if !positional(arg) {return argument_unknown(command,arg)}
    }
    return 0
}

// Commands whose project is positional keep a single parser. The project
// precedes their other positionals, after a verb when they have one.
@(private)
project_position :: proc(command:string,args:[]string) -> ([]string,bool) {
    verb:=0
    switch command {
    case "check","generate","doctor","edit","migrate","capture","record","content","play":
    case "build","bench","session","render": verb=1
    case: return args,true
    }
    at:=-1
    for i:=0;i<len(args);i+=1 {
        if args[i]=="--" {break}
        if args[i]!="--project" {continue}
        if at>=0 || i+1==len(args) || !positional(args[i+1]) || args[i+1]=="" {return nil,false}
        at=i
        i+=1
    }
    if at<0 {return args,true}
    rest:=make([dynamic]string,0,len(args)-1,context.temp_allocator)
    append(&rest,..args[:at])
    append(&rest,..args[at+2:])
    if command=="play" && len(rest)>0 && (rest[0]=="test" || rest[0]=="audit") {verb=1}
    if verb>len(rest) {return nil,false}
    inject_at(&rest,verb,args[at+1])
    return rest[:],true
}
