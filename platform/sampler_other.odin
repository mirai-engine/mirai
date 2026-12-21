#+build !windows
#+build !linux, !amd64
#+private
package platform

Sampler_Native :: struct {}

_sampler_start :: proc(s:^Sampler) -> bool {return false}
_sampler_stop :: proc(s:^Sampler) {}
_sampler_function :: proc(address:uintptr) -> (begin,end:uintptr,ok:bool) {return}
Sampler_Symbols_Native :: struct {}

_sampler_module :: proc(address:uintptr,allocator:=context.temp_allocator) -> string {return ""}
_sampler_symbols_open :: proc(s:^Sampler_Symbols) -> bool {return false}
_sampler_symbols_close :: proc(s:^Sampler_Symbols) {}
_sampler_symbol :: proc(s:^Sampler_Symbols,address:uintptr,returned:bool,allocator:=context.temp_allocator) -> (symbol:Sampled_Symbol,ok:bool) {return}
