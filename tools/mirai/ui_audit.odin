package main

import "core:fmt"
import "core:strings"
import "mirai:cook/workspace"

UI_AUDIT_USAGE :: "audit [project] [--sizes WxH,WxH,...] [--json]"

// The author program takes a format and width/height pairs. Normalize the
// project here so the same library checks apply as for ui check.
ui_audit_args :: proc(args:[]string) -> (command:[]string,ok:bool) {
    out:=make([dynamic]string,context.temp_allocator)
    append(&out,"audit","text")
    folder,sizes:="",""
    for i:=0;i<len(args);i+=1 {
        switch arg:=args[i];arg {
        case "--json":
            if out[1]=="json" {return}
            out[1]="json"
        case "--release": append(&out,arg)
        case "--sizes":
            i+=1
            if sizes!="" || i>=len(args) || args[i]=="" {return}
            sizes=args[i]
        case:
            if arg=="--project" {i+=1}
            if folder!="" || i>=len(args) || args[i]=="" || !positional(args[i]) {return}
            folder=args[i]
        }
    }
    if folder!="" {append(&out,"--project",folder)}
    if sizes=="" {
        for size in workspace.UI_AUDIT_SIZES {append(&out,fmt.tprint(size.x),fmt.tprint(size.y))}
        return out[:],true
    }
    for text in strings.split(sizes,",",context.temp_allocator) {
        size,valid:=render_size_parse(text)
        if !valid || size.x<=0 || size.y<=0 || size.x>65535 || size.y>65535 {return}
        append(&out,fmt.tprint(size.x),fmt.tprint(size.y))
    }
    return out[:],true
}

cmd_ui_audit :: proc(root:string,args:[]string) -> int {
    command,ok:=ui_audit_args(args)
    if !ok {fmt.eprintfln("Usage: mirai ui %s",UI_AUDIT_USAGE);return 2}
    return author_run(root,"ui",UI_USAGE,command)
}
