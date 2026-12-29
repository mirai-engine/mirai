package cli

import "core:fmt"
import "core:sys/windows"
import "kai:std/subprocess"

@(private)
open_browser :: proc(url:string) {
    buf:[windows.MAX_PATH]u16
    n:=windows.GetSystemDirectoryW(&buf[0],len(buf))
    if n==0 || n>=len(buf) {return}
    dir,e:=windows.utf16_to_utf8_alloc(buf[:n],context.temp_allocator)
    if e!=nil {return}
    exe:=fmt.tprintf(`%s\rundll32.exe`,dir)
    _,_=subprocess.detached({command={exe,"url.dll,FileProtocolHandler",url}})
}
