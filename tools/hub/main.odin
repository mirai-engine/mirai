package main

import "core:fmt"
import "core:os"
import "mirai:kai/hub"
import "mirai:online/service"

// mirai-hub: what `mirai kai serve` runs, with only what a server needs (no
// SDL, GPU, audio or editor code), so it links statically for a small Linux
// server: `mirai build hub --target linux_arm64`.
main :: proc() {
    args:=os.args[1:]
    if len(args)>0 && args[0]=="kai" {args=args[1:]}
    if len(args)==0 || args[0]!="serve" {
        fmt.eprintfln("Usage: mirai-hub serve [flags]: as `mirai kai serve --help` lists them")
        os.exit(2)
    }
    v:service.Service
    os.exit(hub.serve_command(args[1:],"",service.extension(&v),"mirai kai"))
}
