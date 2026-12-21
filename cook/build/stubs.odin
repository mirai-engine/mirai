package build

import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "mirai:project"

// What links against a plugin library links against a stub of it made from
// its declarations before it compiles, so that every plugin library, and the
// library of the project, compile at once: on Windows the import library
// lld-link makes from the module definition, on macOS a text stub that names
// the library by its install name, on Linux a shared object with its soname
// and its symbols and no code. The stub is beside the library and named after
// it (plugin_stub_file); a program loads the library the stub names.

// A stub to make: the module definition declare wrote, the stub and the library it stands for.
@(private)
Stub_Made :: struct {definition,stub,library:string}

// The file a library named name is linked against.
@(private)
plugin_stub_file :: proc(name:string,allocator:=context.allocator) -> string {
	when ODIN_OS==.Windows {return library_import_file(name,allocator)}
	else {return strings.concatenate({project.LIBRARY_PREFIX,name,".stub",project.LIBRARY_SUFFIX},allocator)}
}

// Makes the stubs of made. Returns the one that could not be made; "" when all were.
@(private)
plugin_stubs_make :: proc(compiler:string,made:[]Stub_Made) -> string {
	when ODIN_OS==.Windows {
		pairs:=make([][2]string,len(made),context.temp_allocator)
		for m,i in made {pairs[i]={m.definition,m.stub}}
		return import_libraries_make(compiler,pairs)
	} else {
		for m in made {
			symbols,read:=definition_exports(m.definition)
			if !read {return m.stub}
			data:=stub_write(os.base(m.library),symbols)
			if _,error:=write_changed(m.stub,string(data));error!=nil {return m.stub}
		}
		return ""
	}
}

// The link names a module definition exports.
@(private)
definition_exports :: proc(path:string) -> (symbols:[]string,ok:bool) {
	data,error:=os.read_entire_file(path,context.temp_allocator)
	if error!=nil {return}
	list:=make([dynamic]string,context.temp_allocator)
	rest:=string(data)
	exports:=false
	for line in strings.split_lines_iterator(&rest) {
		text:=strings.trim_space(line)
		if text=="EXPORTS" {exports=true;continue}
		if !exports || text=="" {continue}
		name,_,unquote_error:=strconv.unquote_string(text,context.temp_allocator)
		if unquote_error!=nil {return}
		append(&list,name)
	}
	return list[:],true
}

when ODIN_OS==.Darwin {
	// A text stub of the linker: the install name the library is built with
	// (plugin_command) and the symbols, each with the underscore of Mach-O.
	@(private)
	stub_write :: proc(file:string,symbols:[]string) -> []u8 {
		target:="arm64-macos" when ODIN_ARCH==.arm64 else "x86_64-macos"
		b:=strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&b,"--- !tapi-tbd\ntbd-version: 4\ntargets: [ %s ]\ninstall-name: '@rpath/%s'\n",target,file)
		if len(symbols)>0 {
			fmt.sbprintf(&b,"exports:\n  - targets: [ %s ]\n    symbols: [ ",target)
			for symbol,i in symbols {
				quoted,_:=strings.replace_all(symbol,"'","''",context.temp_allocator)
				fmt.sbprintf(&b,"%s'_%s'",i>0?", ":"",quoted)
			}
			strings.write_string(&b," ]\n")
		}
		strings.write_string(&b,"...\n")
		return b.buf[:]
	}
} else when ODIN_OS==.Linux {
	// A shared object of ELF64 with what a linker reads of one: its soname in
	// .dynamic and its symbols in .dynsym, every one a global function in an
	// empty .text. Everything sits in one segment at address 0, so an offset
	// is also an address.
	@(private)
	stub_write :: proc(file:string,symbols:[]string) -> []u8 {
		EHDR,PHDR,SHDR,SYM,DYN :: 64,56,64,24,16
		align :: proc(n,to:int) -> int {return (n+to-1)/to*to}
		dynstr:=make([dynamic]u8,context.temp_allocator)
		append(&dynstr,0)
		soname:=len(dynstr)
		append(&dynstr,..transmute([]u8)file)
		append(&dynstr,0)
		names:=make([]int,len(symbols),context.temp_allocator)
		for symbol,i in symbols {
			names[i]=len(dynstr)
			append(&dynstr,..transmute([]u8)symbol)
			append(&dynstr,0)
		}
		section_names:="\x00.dynsym\x00.dynstr\x00.text\x00.dynamic\x00.shstrtab\x00"
		dynsym_at:=align(EHDR+2*PHDR,8)
		dynstr_at:=dynsym_at+(len(symbols)+1)*SYM
		text_at:=align(dynstr_at+len(dynstr),16)
		TEXT :: 16
		dynamic_at:=align(text_at+TEXT,8)
		dynamic_count:=6
		shstrtab_at:=dynamic_at+dynamic_count*DYN
		shdr_at:=align(shstrtab_at+len(section_names),8)
		total:=shdr_at+6*SHDR
		out:=make([]u8,total,context.temp_allocator)
		u16_at :: proc(out:[]u8,at:int,v:int) {endian.unchecked_put_u16le(out[at:],u16(v))}
		u32_at :: proc(out:[]u8,at:int,v:int) {endian.unchecked_put_u32le(out[at:],u32(v))}
		u64_at :: proc(out:[]u8,at:int,v:int) {endian.unchecked_put_u64le(out[at:],u64(v))}
		// The header: 64-bit, little endian, a shared object of this machine.
		copy(out[0:],[]u8{0x7f,'E','L','F',2,1,1,0})
		u16_at(out,16,3)
		u16_at(out,18,183 when ODIN_ARCH==.arm64 else 62)
		u32_at(out,20,1)
		u64_at(out,32,EHDR)
		u64_at(out,40,shdr_at)
		u16_at(out,52,EHDR)
		u16_at(out,54,PHDR)
		u16_at(out,56,2)
		u16_at(out,58,SHDR)
		u16_at(out,60,6)
		u16_at(out,62,5)
		// PT_LOAD of the whole file, readable and executable; PT_DYNAMIC.
		phdr :: proc(out:[]u8,at,type,flags,offset,size,alignment:int) {
			u32_at(out,at,type)
			u32_at(out,at+4,flags)
			u64_at(out,at+8,offset)
			u64_at(out,at+16,offset)
			u64_at(out,at+24,offset)
			u64_at(out,at+32,size)
			u64_at(out,at+40,size)
			u64_at(out,at+48,alignment)
		}
		phdr(out,EHDR,1,5,0,total,0x1000)
		phdr(out,EHDR+PHDR,2,6,dynamic_at,dynamic_count*DYN,8)
		// The symbols after the null one: global functions in .text (section 3).
		for i in 0..<len(symbols) {
			at:=dynsym_at+(i+1)*SYM
			u32_at(out,at,names[i])
			out[at+4]=0x12
			u16_at(out,at+6,3)
			u64_at(out,at+8,text_at)
		}
		copy(out[dynstr_at:],dynstr[:])
		dyn :: proc(out:[]u8,at,tag,value:int) {u64_at(out,at,tag);u64_at(out,at+8,value)}
		dyn(out,dynamic_at,14,soname)
		dyn(out,dynamic_at+DYN,5,dynstr_at)
		dyn(out,dynamic_at+2*DYN,6,dynsym_at)
		dyn(out,dynamic_at+3*DYN,10,len(dynstr))
		dyn(out,dynamic_at+4*DYN,11,SYM)
		dyn(out,dynamic_at+5*DYN,0,0)
		copy(out[shstrtab_at:],section_names)
		// The sections: null, .dynsym, .dynstr, .text, .dynamic, .shstrtab; an allocated one has its offset as address.
		shdr :: proc(out:[]u8,index,name,type,flags,offset,size,link,info,alignment,entry:int) {
			at:=index*SHDR
			u32_at(out,at,name)
			u32_at(out,at+4,type)
			u64_at(out,at+8,flags)
			u64_at(out,at+16,offset if flags&2!=0 else 0)
			u64_at(out,at+24,offset)
			u64_at(out,at+32,size)
			u32_at(out,at+40,link)
			u32_at(out,at+44,info)
			u64_at(out,at+48,alignment)
			u64_at(out,at+56,entry)
		}
		headers:=out[shdr_at:]
		shdr(headers,1,1,11,2,dynsym_at,(len(symbols)+1)*SYM,2,1,8,SYM)
		shdr(headers,2,9,3,2,dynstr_at,len(dynstr),0,0,1,0)
		shdr(headers,3,17,1,6,text_at,TEXT,0,0,16,0)
		shdr(headers,4,23,6,3,dynamic_at,dynamic_count*DYN,2,0,8,DYN)
		shdr(headers,5,32,3,0,shstrtab_at,len(section_names),0,0,1,0)
		return out
	}
}
