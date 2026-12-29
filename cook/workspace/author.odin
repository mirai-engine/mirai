package workspace

import "core:io"
import "core:os"
import "core:strings"
import "mirai:project"
import "mirai:std/serial"

// Each working copy owns its edits, independent of the checkout's shared build locks.
writer_path :: proc(root:string) -> string {
    return project.path(root,".mirai","writer.lock",allocator=context.temp_allocator)
}

// The sizes of the screen mirai ui audit and mirai ui check lay the interfaces out at.
UI_AUDIT_SIZES :: [3][2]int{{1280,720},{1440,900},{1920,1080}}

// Both the CLI dispatcher and the offline author use the same command classes.
author_writes :: proc(kind,verb:string) -> bool {
    switch kind {
    case "scene","ui": return verb=="write" || verb=="patch"
    case "records": return verb=="create" || verb=="write" || verb=="patch"
    case "texts": return verb=="set" || verb=="import"
    }
    return false
}

author_runtime :: proc(kind,verb:string) -> bool {
    return verb=="check" && (kind=="scene" || kind=="ui" || kind=="records") || kind=="ui" && (verb=="paths" || verb=="audit")
}

// Repeating asset/document pairs or text triples uses a single project and lock.
author_stride :: proc(verb:string) -> int {
    switch verb {
    case "read","import": return 1
    case "write","patch": return 2
    case "set": return 3
    }
    return 0
}

// The caller keeps the original arguments for the offline writer.
author_options_take :: proc(kind:string,args:[]string) -> (revision:string,dry_run:bool,rest:[]string,ok:bool) {
    trimmed,error:=make([]string,len(args),context.temp_allocator)
    if error!=nil {return}
    n:=0
    for at:=0;at<len(args);at+=1 {
        flag:=args[at]
        switch flag {
        case "--dry-run":
            if kind!="scene" || args[0]!="patch" || dry_run {return}
            dry_run=true
        case "--file","--revision":
            at+=1
            if at>=len(args) || args[at]=="" || strings.has_prefix(args[at],"-") || !author_writes(kind,args[0]) {return}
            if flag=="--revision" {
                if kind!="scene" || revision!="" {return}
                revision=args[at]
                continue
            }
            if author_stride(args[0])!=2 || n%2!=0 {return}
            // An explicit file may itself start with '[' or '{'.
            trimmed[n]=project.path_absolute(args[at],context.temp_allocator)
            if trimmed[n]=="" {return}
            n+=1
        case:
            trimmed[n]=flag
            n+=1
        }
    }
    rest=trimmed[:n]
    return revision,dry_run,rest,true
}

// Documents are objects. Some patch formats also accept arrays.
author_document_read :: proc(source:string,input:io.Reader={}) -> ([]u8,bool) {
    text:=strings.trim_space(source)
    if len(text)>0 && (text[0]=='{' || text[0]=='[') {return transmute([]u8)source,true}
    if source!="-" {
        data,err:=os.read_entire_file(source,context.temp_allocator)
        return data,err==nil
    }
    reader:=input if input.procedure!=nil else os.to_reader(os.stdin)
    data:=make([dynamic]u8,context.temp_allocator)
    chunk:[4096]u8
    for {
        n,err:=io.read(reader,chunk[:])
        if n>0 {
            if _,mem_err:=append(&data,..chunk[:n]);mem_err!=nil {return nil,false}
        }
        if err==.EOF || err==.None && n==0 {break}
        if err!=.None {return nil,false}
    }
    return data[:],true
}

author_text_put :: proc(file,text:string) -> bool {
    forward,_:=strings.replace_all(file,"\\","/",context.temp_allocator)
    if slash:=strings.last_index_byte(forward,'/');slash>0 {os.make_directory_all(forward[:slash])}
    pretty:=serial.json_pretty(text,context.temp_allocator)
    if pretty=="" {return false}
    line:=strings.concatenate({pretty,"\n"},context.temp_allocator)
    return serial.file_write_atomic(forward,transmute([]u8)line)==.None
}
