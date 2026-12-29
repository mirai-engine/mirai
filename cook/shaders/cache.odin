package shaders

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"
import "core:unicode/utf8"
import "mirai:cook/cache"
import "mirai:cook/workspace"
import "mirai:render/abi"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:store"

// What a generation read of the file system, each path once: the bytes of a
// source with the line endings of the repository, the paths an include was
// looked for at and not found, and the files of the folders it listed. It is
// everything the generation was made from: stamp.odin keeps it, and a later
// generation that finds all of it as it was has nothing to do.
Sources :: struct {
    lock:     sync.Mutex,
    allocator:runtime.Allocator,
    files:    map[string]Source_File,
    listings: map[string]Listing,
}

Source_File :: struct {
    data: []u8,
    hash: string, // of data; "" for a path that is not a file
    compilation_hash:string, // authoring metadata does not change code or reflected layout
    macros:Extension_Features, // the macros of extensions.slang its text names
    declarations:[]Declaration, // of the text the compilation hash is of (declarations.odin)
    found:bool,
}

Listing :: struct {
    directory:string,
    recursive:bool,
    files:    []string, // sorted
    hash:     string,   // of their names; "" for a folder that does not exist
}

sources_init :: proc(s:^Sources,allocator:runtime.Allocator) {
    s.allocator=allocator
    s.files=make(map[string]Source_File,allocator)
    s.listings=make(map[string]Listing,allocator)
}

@(private)
sources_file :: proc(s:^Sources,path:string) -> Source_File {
    sync.guard(&s.lock)
    if file,known:=s.files[path];known {return file}
    file:Source_File
    file.data,file.found=source_bytes(path,s.allocator)
    if file.found {file=source_record(path,file.data,s.allocator)}
    s.files[strings.clone(path,s.allocator)]=file
    return file
}

@(private)
source_record :: proc(path:string,data:[]u8,allocator:runtime.Allocator) -> (file:Source_File) {
    file.data,file.found=data,true
    file.hash=sha_of(data,allocator)
    code:=compilation_source_bytes(path,data,context.temp_allocator)
    file.compilation_hash=sha_of(code,allocator)
    file.macros=extension_macros(string(data))
    if !strings.has_suffix(path,".slang-module") && utf8.valid_string(string(code)) {
        file.declarations=declarations_of(string(code),allocator)
    }
    return
}

// A use selects stages. It changes neither their source nor the reflected layout.
// Keep newlines for __LINE__; unfamiliar raw strings and continued physical
// lines retain the full source rather than risk interpreting their contents.
@(private)
compilation_source_bytes :: proc(path:string,data:[]u8,allocator:=context.allocator) -> []u8 {
    text:=string(data)
    if strings.has_suffix(path,".slang-module") || !utf8.valid_string(text) || strings.contains(text,"R\"") || strings.contains(text,"\\\n") {return data}
    State :: enum {Code,Block,String,Character}
    state:=State.Code
    out:=make([dynamic]u8,0,len(data),allocator)
    start,i:=0,0
    for i<len(data) {
        if i==start && state==.Code {
            end:=i
            for end<len(data) && data[end]!='\n' {end+=1}
            line:=string(data[i:end])
            _,_,annotation:=parameter_metadata(line)
            if strings.has_prefix(line,"//!") {
                words:=strings.fields(line,context.temp_allocator)
                annotation||=len(words)>=3 && words[0]=="//!" && words[1]=="use"
            }
            if annotation {
                i=end
                if i<len(data) {append(&out,'\n');i+=1}
                start=i
                continue
            }
        }
        c:=data[i]
        switch state {
        case .Code:
            if c=='/' && i+1<len(data) && data[i+1]=='/' {
                for i<len(data) && data[i]!='\n' {append(&out,data[i]);i+=1}
                continue
            }
            if c=='/' && i+1<len(data) && data[i+1]=='*' {state=.Block;append(&out,c);i+=1;c=data[i]}
            else if c=='"' {state=.String}
            else if c=='\'' {state=.Character}
        case .Block:
            if c=='*' && i+1<len(data) && data[i+1]=='/' {state=.Code;append(&out,c);i+=1;c=data[i]}
        case .String,.Character:
            if c=='\\' && i+1<len(data) {append(&out,c);i+=1;c=data[i]}
            else if (state==.String && c=='"') || (state==.Character && c=='\'') {state=.Code}
        }
        append(&out,c)
        i+=1
        if c=='\n' {start=i}
    }
    return out[:]
}

@(private)
listing_read :: proc(directory:string,recursive:bool,allocator:runtime.Allocator) -> (listing:Listing) {
    listing.directory,listing.recursive=strings.clone(directory,allocator),recursive
    found:=make([dynamic]string,allocator)
    collect :: proc(directory:string,recursive:bool,found:^[dynamic]string) {
        entries,err:=base.source_list(directory,context.temp_allocator)
        if err!=nil {return}
        for entry in entries {
            path:=path_join(directory,entry.name,allocator=found.allocator)
            if entry.kind==.Folder {
                if recursive {collect(path,recursive,found)}
            } else {
                append(found,path)
            }
        }
    }
    if !base.is_folder(directory) {return}
    collect(directory,recursive,&found)
    slice.sort_by(found[:],path_less)
    hash:Sha256
    sha_begin(&hash)
    zero:=[1]u8{0}
    for path in found {
        relative,_:=path_relative(path,directory)
        sha_text(&hash,relative)
        sha_bytes(&hash,zero[:])
    }
    listing.files,listing.hash=found[:],sha_hex(&hash,allocator)
    return
}

@(private)
sources_listing :: proc(s:^Sources,directory:string,recursive:bool) -> Listing {
    sync.guard(&s.lock)
    key:=strings.concatenate({directory,"|r" if recursive else "|"},context.temp_allocator)
    if listing,known:=s.listings[key];known {return listing}
    listing:=listing_read(directory,recursive,s.allocator)
    s.listings[strings.clone(key,s.allocator)]=listing
    return listing
}

// Every file below a directory, sorted. A missing directory has none.
@(private)
sources_below :: proc(s:^Sources,directory:string) -> []string {return sources_listing(s,directory,true).files}

// The files of a directory itself whose name ends in suffix, sorted.
@(private)
sources_in :: proc(s:^Sources,directory,suffix:string,allocator:=context.allocator) -> []string {
    found:=make([dynamic]string,allocator)
    for path in sources_listing(s,directory,false).files {
        if strings.has_suffix(path,suffix) {append(&found,path)}
    }
    return found[:]
}

// A folder a source is named after, so a name does not depend on where the
// checkout is: "engine/shaders/cull.comp.slang".
Base :: struct {label,path:string}

@(private)
stable_name :: proc(path:string,bases:[]Base,allocator:=context.allocator) -> string {
    for base in bases {
        if relative,inside:=path_relative(path,base.path);inside {return strings.concatenate({base.label,"/",relative},allocator)}
    }
    // Dependencies outside the project and the engine still invalidate the cache.
    return strings.clone(path,allocator)
}

@(private)
is_space :: proc(c:u8) -> bool {return c==' ' || c=='\t' || c=='\r' || c=='\v' || c=='\f'}
@(private)
is_word :: proc(c:u8) -> bool {return c=='_' || (c>='0' && c<='9') || (c>='a' && c<='z') || (c>='A' && c<='Z') || c>=0x80}

@(private)
skip_spaces :: proc(text:string) -> string {
    rest:=text
    for len(rest)>0 && is_space(rest[0]) {rest=rest[1:]}
    return rest
}

// The rest of the line of a `# include` directive, or false.
@(private)
include_directive :: proc(line:string) -> (rest:string,ok:bool) {
    text:=skip_spaces(line)
    if !strings.has_prefix(text,"#") {return}
    text=skip_spaces(text[1:])
    if !strings.has_prefix(text,"include") {return}
    text=text[len("include"):]
    if len(text)==0 || !is_space(text[0]) {return}
    text=skip_spaces(text)
    return text,len(text)>0
}

// The file a directive names between quotes or angle brackets, or false for
// one that names it through a macro.
@(private)
include_target :: proc(directive:string) -> (name:string,ok:bool) {
    if len(directive)<3 || (directive[0]!='"' && directive[0]!='<') {return}
    end:=strings.index_any(directive[1:],"\">")
    if end<=0 {return}
    return directive[1:][:end],true
}

// The module of an `import a.b;`, `export import a.b;` or `__exported import a.b;` line, or false.
@(private)
import_module :: proc(line:string) -> (name:string,ok:bool) {
    text:=skip_spaces(line)
    if strings.has_prefix(text,"__exported") && len(text)>10 && is_space(text[10]) {text=skip_spaces(text[10:])}
    else if strings.has_prefix(text,"export") && len(text)>6 && is_space(text[6]) {text=skip_spaces(text[6:])}
    if !strings.has_prefix(text,"import") || len(text)<=6 || !is_space(text[6]) {return}
    text=skip_spaces(text[6:])
    end:=0
    for end<len(text) && (is_word(text[end]) || text[end]=='.') {end+=1}
    if end==0 {return}
    rest:=skip_spaces(text[end:])
    if !strings.has_prefix(rest,";") {return}
    return text[:end],true
}

// The sources a shader is compiled from: itself and its literal includes and
// imports, recursively, found in the order the compiler searches them.
// Conditional branches are conservative: either branch invalidates its users.
// An include named through a macro brings every file of the search folders,
// rather than risk reusing output whose dependency the scan cannot resolve.
// sources: what the generation has read already; nil reads everything here.
// owners: bindings scan the originals before the generation copies them to
// include/programs/<owner> for Slang.
dependencies :: proc(
    source:string,include_dirs:[]string,allocator:=context.allocator,sources:^Sources=nil,
    owners:[]Extension_Folder=nil,
) -> []string {
    Scan :: struct {
        found:[dynamic]string,
        seen:map[string]bool,
        roots:[]string,
        sources:^Sources,
        owners:[]Extension_Folder,
    }
    // The folder of the including file comes before the search folders.
    resolve :: proc(scan:^Scan,folder,name:string) -> (path:string,ok:bool) {
        candidate:=path_clean(path_join(folder,name,allocator=context.temp_allocator),scan.found.allocator)
        if sources_file(scan.sources,candidate).found {return candidate,true}
        if relative,generated:=path_relative(name,"programs");generated {
            for owner in scan.owners {
                if file,inside:=path_relative(relative,owner.label);inside {
                    candidate=path_clean(path_join(owner.folder,file,allocator=context.temp_allocator),scan.found.allocator)
                    if sources_file(scan.sources,candidate).found {return candidate,true}
                }
            }
        }
        for root in scan.roots {
            candidate=path_clean(path_join(root,name,allocator=context.temp_allocator),scan.found.allocator)
            if sources_file(scan.sources,candidate).found {return candidate,true}
        }
        return "",false
    }
    visit :: proc(scan:^Scan,path:string) {
        if scan.seen[path] {return}
        scan.seen[path]=true
        append(&scan.found,path)
        if strings.has_suffix(path,".slang-module") {return}
        file:=sources_file(scan.sources,path)
        // The search folders of a macro include can hold binary assets too:
        // their bytes are hashed, and Slang rejects the invalid sources it uses.
        if !file.found || !utf8.valid_string(string(file.data)) {return}
        folder:=path_parent(path)
        text:=string(file.data)
        for line in strings.split_lines_iterator(&text) {
            if directive,found:=include_directive(line);found {
                name,literal:=include_target(directive)
                if !literal {
                    for other in sources_below(scan.sources,folder) {visit(scan,other)}
                    for root in scan.roots {for other in sources_below(scan.sources,root) {visit(scan,other)}}
                    continue
                }
                // An inactive conditional may name an optional include that is
                // absent; Slang reports the missing include of an active one.
                if resolved,exists:=resolve(scan,folder,name);exists {visit(scan,resolved)}
            } else if module,found:=import_module(line);found {
                relative,_:=strings.replace_all(module,".","/",context.temp_allocator)
                // The builtin modules of Slang are covered by the compiler version.
                resolved,exists:=resolve(scan,folder,strings.concatenate({relative,".slang"},context.temp_allocator))
                if !exists {resolved,exists=resolve(scan,folder,strings.concatenate({relative,".slang-module"},context.temp_allocator))}
                if exists {visit(scan,resolved)}
            }
        }
    }
    local:Sources
    scan:=Scan{found=make([dynamic]string,allocator),seen=make(map[string]bool,context.temp_allocator),sources=sources,owners=owners}
    if scan.sources==nil {
        sources_init(&local,context.temp_allocator)
        scan.sources=&local
    }
    roots:=make([]string,len(include_dirs),context.temp_allocator)
    for directory,i in include_dirs {roots[i]=path_clean(directory,context.temp_allocator)}
    scan.roots=roots
    visit(&scan,path_clean(source,allocator))
    return scan.found[:]
}

// Identity of what a shader is compiled from: the configuration (compiler,
// flags, generator contract), the name of every dependency and of each the
// declarations the shader reaches (declarations.odin): its own source whole.
// A dependency the scan cannot read in declarations (a binary module) is
// taken whole.
fingerprint :: proc(
    source:string,include_dirs:[]string,bases:[]Base,configuration:[]u8,
    allocator:=context.allocator,sources:^Sources=nil,
) -> string {
    local:Sources
    s:=sources
    if s==nil {
        sources_init(&local,context.temp_allocator)
        s=&local
    }
    root:=path_clean(source,context.temp_allocator)
    paths:=dependencies(root,include_dirs,context.temp_allocator,s)
    names:=make([]string,len(paths),context.temp_allocator)
    for path,i in paths {names[i]=stable_name(path,bases,context.temp_allocator)}
    hash:Sha256
    sha_begin(&hash)
    sha_bytes(&hash,configuration)
    reach_hash(&hash,paths,names,{root},s)
    return sha_hex(&hash,allocator)
}

// Hashes into hash, by name and in the order of the names, what roots reach
// of each of paths (names: of each path): a root whole, and of the others
// the unnamed declarations, main and each named one a name it takes names, until
// no name is new (declarations.odin). A file the scan cannot read in
// declarations (a binary module) is taken whole.
@(private)
reach_hash :: proc(hash:^Sha256,paths,names:[]string,roots:[]string,s:^Sources) {
    Named :: struct {name,path:string,root:bool,file:Source_File}
    named:=make([]Named,len(paths),context.temp_allocator)
    for path,i in paths {
        root:=false
        for each in roots {root||=each==path}
        named[i]={names[i],path,root,sources_file(s,path)}
    }
    slice.sort_by(named,proc(a,b:Named) -> bool {return a.name<b.name if a.name!=b.name else a.path<b.path})
    zero:=[1]u8{0}
    taken:=make([][]bool,len(named),context.temp_allocator)
    by_name:=make(map[string][dynamic][2]int,context.temp_allocator)
    reached:=make(map[string]bool,context.temp_allocator)
    pending:=make([dynamic]string,context.temp_allocator)
    take :: proc(taken:[][]bool,declaration:Declaration,at:[2]int,reached:^map[string]bool,pending:^[dynamic]string) {
        if taken[at[0]][at[1]] {return}
        taken[at[0]][at[1]]=true
        for name in declaration.names {
            if reached[name] {continue}
            reached[name]=true
            append(pending,name)
        }
    }
    for entry,f in named {
        taken[f]=make([]bool,len(entry.file.declarations),context.temp_allocator)
        for declaration,d in entry.file.declarations {
            if declaration.name=="" || entry.root {continue}
            list:=by_name[declaration.name] or_else make([dynamic][2]int,context.temp_allocator)
            append(&list,[2]int{f,d})
            by_name[declaration.name]=list
        }
    }
    for entry,f in named {
        for declaration,d in entry.file.declarations {
            if declaration.name=="" || entry.root {take(taken,declaration,{f,d},&reached,&pending)}
        }
    }
    // A stage is compiled from main (-entry), which a source it includes may define.
    if !reached["main"] {
        reached["main"]=true
        append(&pending,"main")
    }
    for len(pending)>0 {
        name:=pop(&pending)
        for at in by_name[name] {take(taken,named[at[0]].file.declarations[at[1]],at,&reached,&pending)}
    }
    for entry,f in named {
        sha_text(hash,entry.name)
        sha_bytes(hash,zero[:])
        if entry.file.declarations==nil {
            sha_text(hash,entry.file.compilation_hash)
            sha_bytes(hash,zero[:])
            continue
        }
        for declaration,d in entry.file.declarations {
            if !taken[f][d] {continue}
            sha_text(hash,declaration.hash)
            sha_bytes(hash,zero[:])
        }
    }
}

// What one compiled stage is: an entry of the manifest of a generation and of
// the shared cache.
Stage :: abi.Shader_Stage
Binding :: abi.Shader_Binding
Shader :: abi.Shader_Entry

@(private)
json_text :: proc(value:json.Value) -> string {return value.(json.String) or_else ""}
@(private)
json_int :: proc(value:json.Value) -> (int,bool) {
    #partial switch v in value {
    case json.Integer: return int(v),true
    case json.Float: return int(v),f64(int(v))==v
    }
    return 0,false
}

@(private)
read_json :: proc(path:string,allocator:=context.allocator) -> (json.Object,bool) {
    data,err:=os.read_entire_file(path,allocator)
    if err!=nil {return nil,false}
    value,parse_error:=json.parse(data,parse_integers=true,allocator=allocator)
    object,is_object:=value.(json.Object)
    return object,parse_error==.None && is_object
}

// An entry read from text is a stage: named, with names for its constants.
@(private)
shader_valid :: proc(shader:Shader) -> bool {
    if shader.name=="" || shader.id=="" {return false}
    for constant in shader.constants {
        if constant=="" {return false}
    }
    return true
}

// The code of an entry a generation of these backends has: the rest is not named.
shader_trim :: proc(entry:Shader,backends:Backends) -> Shader {
    trimmed:=entry
    if .Vulkan not_in backends {trimmed.spv,trimmed.spv_hash="",""}
    if .Metal not_in backends {trimmed.msl,trimmed.msl_hash,trimmed.entry="","",""}
    return trimmed
}

// The code of every backend asked for, read from the files an entry names in
// folder: when the entry is of this fingerprint and each file is what its
// hash says. A name is a file of the folder, never a path.
@(private)
artifacts_read :: proc(entry:Shader,wanted_fingerprint,folder:string,backends:Backends) -> (files:[Backend][]u8,ok:bool) {
    if entry.fingerprint!=wanted_fingerprint || entry.fingerprint=="" {return}
    names:=[Backend]string{.Vulkan=entry.spv,.Metal=entry.msl}
    hashes:=[Backend]string{.Vulkan=entry.spv_hash,.Metal=entry.msl_hash}
    for backend in backends {
        name:=names[backend]
        if name=="" || path_name(name)!=name || strings.contains_rune(name,'\\') {return}
        data,err:=os.read_entire_file(path_join(folder,name,allocator=context.temp_allocator),context.temp_allocator)
        if err!=nil || sha_of(data,context.temp_allocator)!=hashes[backend] {return}
        files[backend]=data
    }
    return files,true
}

// Writes the code of every backend asked for into staging, under the names of the stage.
@(private)
artifacts_stage :: proc(files:[Backend][]u8,names:[Backend]string,staging:string,backends:Backends) -> bool {
    for backend in backends {
        if !write_file(path_join(staging,names[backend],allocator=context.temp_allocator),files[backend]) {return false}
    }
    return true
}

// The cache every checkout of a repository shares, in
// workspace.cache_folder(root,CACHE_NAME). An entry is named by the digest of
// what it was made from, so branches, worktrees and projects find the work of
// the others and never replace it:
//
//   reflection/<digest>.json              the Parameters of a program
//   reflection/<digest>.attributes.json   the Attributes of a Vfx program
//   embedded/<digest>.<edit|ship>.spv.lz, .metal.lz
//                                         the code render embeds (embedded_pack)
//   flights/<digest>.lock                 held while a stage of the digest compiles (stage_flight)
//   peaks.txt                             the bytes the last compilation of each stage
//                                         held at its peak, by its name (Peaks,
//                                         charge_of, job_key)
//   compiling                             the compilations that run (ledger_update)
//
// Each file is written whole and renamed into place; anything a reader cannot
// take is a miss, made and stored again. A use touches the entry. The stages
// compiled are in the machine store (STAGES_CACHE).
CACHE_NAME :: "shaders"
@(private)
CACHE_UNUSED_DAYS :: 30
@(private)
CACHE_FLIGHTS :: "flights"
@(private)
CACHE_REFLECTION :: "reflection"
@(private)
CACHE_PEAKS :: "peaks.txt"
@(private)
CACHE_LEDGER :: "compiling"

// What the compilations held at their peak, by key (job_key): what the index
// of the shared cache (CACHE_PEAKS) said when a generation began, and what its
// compilations held since, written back to it once when it ends (peaks_write).
@(private)
Peaks :: struct {
    lock:     sync.Mutex,
    known:    map[string]i64, // read from the index; what compiled since is in noted
    noted:    map[string]i64, // guarded by lock
    typical:  i64,            // peaks_typical of known
    path:     string,         // of the index; "" keeps nothing
    allocator:runtime.Allocator,
}

// One line of the index: "<bytes> <day> <key>", day the one of the Unix epoch
// its compilation ended; an entry not compiled in CACHE_UNUSED_DAYS goes.
@(private)
Peak_Entry :: struct {bytes,day:i64}

// The peaks of the index of the shared cache.
@(private)
peaks_read :: proc(shared:string,allocator:runtime.Allocator) -> (peaks:Peaks) {
    peaks.allocator=allocator
    peaks.path=path_join(shared,CACHE_PEAKS,allocator=allocator)
    peaks.known=make(map[string]i64,allocator)
    peaks.noted=make(map[string]i64,allocator)
    entries:=peaks_index_read(peaks.path,context.temp_allocator)
    reserve(&peaks.known,len(entries))
    for key,entry in entries {peaks.known[strings.clone(key,allocator)]=entry.bytes}
    peaks.typical=peaks_typical(peaks.known)
    return
}

@(private)
peaks_index_read :: proc(path:string,allocator:runtime.Allocator) -> map[string]Peak_Entry {
    entries:=make(map[string]Peak_Entry,allocator)
    data,read_error:=os.read_entire_file(path,allocator)
    if read_error!=nil {return entries}
    text:=string(data)
    for line in strings.split_lines_iterator(&text) {
        first:=strings.index_byte(line,' ')
        if first<0 {continue}
        second:=strings.index_byte(line[first+1:],' ')
        if second<0 {continue}
        second+=first+1
        bytes,bytes_parsed:=strconv.parse_i64(line[:first])
        day,day_parsed:=strconv.parse_i64(line[first+1:second])
        key:=line[second+1:]
        if !bytes_parsed || !day_parsed || bytes<=0 || key=="" {continue}
        entries[key]=Peak_Entry{bytes,day}
    }
    return entries
}

// The peak most compilations stay under: the upper quartile of those known, 0
// with none.
@(private)
peaks_typical :: proc(known:map[string]i64) -> i64 {
    if len(known)==0 {return 0}
    sorted:=make([]i64,len(known),context.temp_allocator)
    i:=0
    for _,peak in known {sorted[i]=peak;i+=1}
    slice.sort(sorted)
    return sorted[(len(sorted)*3)/4]
}

// Keeps the peak of a compilation that succeeded, for peaks_write.
@(private)
peaks_note :: proc(peaks:^Peaks,key:string,bytes:i64) {
    sync.guard(&peaks.lock)
    if peaks.path=="" {return}
    if _,noted:=peaks.noted[key];noted {
        peaks.noted[key]=bytes
        return
    }
    peaks.noted[strings.clone(key,peaks.allocator)]=bytes
}

// Merges what was noted into the index, under its lock, with what the other
// processes wrote to it since it was read, and drops the entries no
// compilation renewed in CACHE_UNUSED_DAYS. A failure only costs charges
// that are estimates the next time.
@(private)
peaks_write :: proc(peaks:^Peaks,now:time.Time) {
    sync.guard(&peaks.lock)
    if peaks.path=="" || len(peaks.noted)==0 {return}
    lock,taken:=workspace.lock_acquire(strings.concatenate({peaks.path,".lock"},context.temp_allocator),fmt.tprintf("pid %d",os.get_pid()),nil)
    if !taken {return}
    defer workspace.lock_release(&lock)
    DAY :: i64(24*60*60)
    today:=time.time_to_unix(now)/DAY
    entries:=peaks_index_read(peaks.path,context.temp_allocator)
    for key,bytes in peaks.noted {entries[key]=Peak_Entry{bytes,today}}
    keys:=make([dynamic]string,0,len(entries),context.temp_allocator)
    for key,entry in entries {
        if today-entry.day>CACHE_UNUSED_DAYS {continue}
        append(&keys,key)
    }
    slice.sort(keys[:])
    text:=strings.builder_make(context.temp_allocator)
    for key in keys {fmt.sbprintf(&text,"%d %d %s\n",entries[key].bytes,entries[key].day,key)}
    if write_file_atomic(peaks.path,text.buf[:]) {clear(&peaks.noted)}
}

// The cache of the machine store that keeps the stages compiled, for every
// checkout and project of the machine (cache.entry_put), and that a team shares
// (Options.cache_source). An entry is the code of one backend, named by the
// digest of what its stage was made from and the backend (CODE_FILES): a backend
// compiles the same alone or with the other, so an entry has the same bytes
// whoever makes it, and one machine's never stands for what it lacks. It holds
// the stage's entry (STAGE_FILE), which names the code by its hash, and the code:
// one that is not what its hash says is a miss. A stage compiled only to be
// reflected has an entry without code (REFLECTED), never taken for code.
STAGES_CACHE :: "shaders"
@(private)
STAGE_FILE :: "stage.json"
@(private)
CODE_FILES :: [Backend]string{.Vulkan="spv",.Metal="metal"}

// The stages a generation took from the cache whose refs are set again when
// it ends, in one commit (cache.entry_used).
@(private)
Stage_Uses :: struct {
    lock:sync.Mutex,
    sets:[dynamic]store.Ref_Set,
}

// Opens the store of root (the machine's when "") that keeps the stages the
// generation compiles; without it, every stage compiles.
@(private)
stages_open :: proc(g:^Generation,root:string,scratch:runtime.Allocator) {
    g.uses.sets=make([dynamic]store.Ref_Set,scratch)
    at:=root if root!="" else store.default_root(context.temp_allocator)
    if at=="" {return}
    opened,error:=store.open(at,runtime.heap_allocator())
    if error==.None {g.store=opened}
    else if error==.Unsupported_Layout {fmt.eprintfln("mirai: shader cache at %s uses an incompatible store layout (%s); compiling without cache",at,store.error_text(error))}
}

// Sets again the refs of the stages the generation took, in one commit, and
// closes the store.
@(private)
stages_close :: proc(g:^Generation) {
    if g.store.state==nil {return}
    if len(g.uses.sets)>0 {_=store.refs_set(&g.store,g.uses.sets[:])}
    store.close(&g.store)
}

// The refs of the entries of a digest a generation of these backends takes, in buffer.
@(private)
stage_refs :: proc(digest:string,backends:Backends,buffer:^[len(Backend)]string) -> []string {
    if reflected_only(backends) {
        buffer[0]=strings.concatenate({digest,REFLECTED},context.temp_allocator)
        return buffer[:1]
    }
    n:=0
    for backend in backends {
        buffer[n]=stage_ref(digest,backend)
        n+=1
    }
    return buffer[:n]
}

@(private)
stage_ref :: proc(digest:string,backend:Backend) -> string {
    names:=CODE_FILES
    return strings.concatenate({digest,".",names[backend]},context.temp_allocator)
}

// The entry of a digest in the cache with the code of every backend asked
// for, each what its hash says; false otherwise. used: they were read. source
// is asked for those that are not here.
@(private)
cache_stage_read :: proc(s:^store.Store,digest:string,backends:Backends,allocator:=context.allocator,used:^Stage_Uses=nil,source:=cache.Source{}) -> (entry:Shader,files:[Backend][]u8,ok:bool) {
    buffer:[len(Backend)]string
    opened:[len(Backend)]cache.Entry
    defer for &e in opened {cache.entry_close(&e)}
    refs:=stage_refs(digest,backends,&buffer)
    names:=CODE_FILES
    for ref,i in refs {
        opened[i]=cache.entry_open(s,STAGES_CACHE,ref,context.temp_allocator,source) or_return
        text:=cache.entry_read(&opened[i],STAGE_FILE,context.temp_allocator) or_return
        one:Shader
        if serial.text_decode(string(text),&one,allocator)!="" || !shader_valid(one) || one.fingerprint!=digest {return}
        if i==0 {entry=one}
        if reflected_only(backends) {break}
        for backend in backends {
            if ref!=stage_ref(digest,backend) {continue}
            files[backend]=cache.entry_read(&opened[i],names[backend],context.temp_allocator) or_return
            if sha_of(files[backend],context.temp_allocator)!=(one.spv_hash if backend==.Vulkan else one.msl_hash) {return}
            switch backend {
            case .Vulkan: entry.spv,entry.spv_hash=one.spv,one.spv_hash
            case .Metal: entry.msl,entry.msl_hash,entry.entry=one.msl,one.msl_hash,one.entry
            }
        }
    }
    if used!=nil {
        sync.guard(&used.lock)
        for &e in opened[:len(refs)] {cache.entry_used(&e,&used.sets)}
    }
    return entry,files,true
}

// Stores a stage in the cache, an entry for each backend, set at now, which
// source is told of. A failure only costs a later compilation.
@(private)
cache_stage_write :: proc(s:^store.Store,shader:Shader,files:[Backend][]u8,backends:Backends,now:Maybe(time.Time)=nil,source:=cache.Source{}) -> bool {
    if s==nil || shader.fingerprint=="" {return false}
    write :: proc(s:^store.Store,ref:string,shader:Shader,code:[]cache.Entry_File,now:Maybe(time.Time),source:cache.Source) -> bool {
        // What it is bound against is of the generation, not of its sources.
        entry:=shader
        entry.abi=""
        text:=serial.text_encode(entry,.Pretty,context.temp_allocator) or_return
        parts:=[2]cache.Entry_File{{STAGE_FILE,text},{}}
        copy(parts[1:],code)
        return cache.entry_put(s,STAGES_CACHE,ref,parts[:1+len(code)],now,source)
    }
    if reflected_only(backends) {
        return write(s,strings.concatenate({shader.fingerprint,REFLECTED},context.temp_allocator),shader_trim(shader,{}),nil,now,source)
    }
    names:=CODE_FILES
    ok:=true
    for backend in backends {
        entry:=shader_trim(shader,{backend})
        if backend==.Vulkan {entry.spv=names[backend]} else {entry.msl=names[backend]}
        ok&=write(s,stage_ref(shader.fingerprint,backend),entry,{{names[backend],files[backend]}},now,source)
    }
    return ok
}

// Stages asked of the team in one request.
@(private)
STAGES_ASK :: 256

// Takes into the store the stages of the generation it lacks and the team has,
// asked together in the order they run, so that no job waits on the server: the
// jobs then read the store alone. What a source that checks gives (cache.Verify)
// each job asks for itself.
@(private)
stages_fetch :: proc(g:^Generation) {
    if g.source.fetch==nil || g.source.verify!=nil || g.store.state==nil {return}
    defer g.source.fetch=nil
    buffer:[store.NAME_MAX]u8
    namespace:=cache.folder_namespace(STAGES_CACHE,&buffer)
    asked:=make(map[string]bool,context.temp_allocator)
    names:=make([dynamic]string,0,STAGES_ASK+len(Backend),context.temp_allocator)
    status:[STAGES_ASK+len(Backend)]cache.Fetch_Status
    for at,i in g.order {
        job:=&g.jobs[at]
        if job.digest!="" && !(job.has_prior && job.prior.fingerprint==job.digest) {
            refs:[len(Backend)]string
            for ref in stage_refs(job.digest,job.backends,&refs) {
                if ref in asked {continue}
                asked[ref]=true
                if _,error:=store.ref_get(&g.store,namespace,ref);error!=.None {append(&names,ref)}
            }
        }
        if len(names)==0 || len(names)<STAGES_ASK && i<len(g.order)-1 {continue}
        if runner_cancelled(g.runner) {return}
        status={}
        g.source.fetch(g.source.user,&g.store,namespace,names[:],status[:len(names)])
        // A server that does not answer is asked no more.
        if status[0]==.Failed {return}
        clear(&names)
    }
}

// Marks an entry of the shared cache as used now.
@(private)
cache_touch :: proc(path:string) {
    now:=time.now()
    _=os.change_times(path,now,now)
}

// Time budget for one automatic prune pass so a large cache drains across builds
// instead of stalling a build for minutes. Zero means unbounded.
@(private)
CACHE_PRUNE_BUDGET :: 2*time.Second

// Removes the entries of the shared cache that no generation used in
// CACHE_UNUSED_DAYS, at most once a day: the file `pruned` says when a full
// pass last finished. An entry is the files named by its digest; its last use
// is that of the newest one. When budget elapses mid-pass, `pruned` is not
// updated so the next generation finishes the rest.
@(private)
cache_prune :: proc(shared:string,now:time.Time,budget:=CACHE_PRUNE_BUDGET) -> (completed:bool) {
    DAY :: 24*time.Hour
    marker:=path_join(shared,"pruned",allocator=context.temp_allocator)
    if info,err:=os.stat(marker,context.temp_allocator);err==nil && time.diff(info.modification_time,now)<DAY {return true}
    if os.make_directory_all(shared)!=nil {return false}
    lock,taken,_,_:=workspace.lock_take(path_join(shared,"pruned.lock",allocator=context.temp_allocator),fmt.tprintf("pid %d",os.get_pid()))
    if !taken {return false}
    defer workspace.lock_release(&lock)
    if info,err:=os.stat(marker,context.temp_allocator);err==nil && time.diff(info.modification_time,now)<DAY {return true}
    started:=time.tick_now()
    oldest:=time.time_add(now,-CACHE_UNUSED_DAYS*DAY)
    digest :: proc(name:string) -> string {
        end:=strings.index_byte(name,'.')
        return name[:end] if end>=0 else name
    }
    completed=true
    folders: for folder in ([]string{CACHE_REFLECTION,CACHE_EMBEDDED}) {
        if budget>0 && time.tick_since(started)>=budget {completed=false;break}
        arena:virtual.Arena
        if virtual.arena_init_growing(&arena)!=nil {return false}
        defer virtual.arena_destroy(&arena)
        a:=virtual.arena_allocator(&arena)
        dir:=path_join(shared,folder,allocator=a)
        files,_:=base.folder_list(dir,a)
        if len(files)==0 {continue}
        newest:=make(map[string]time.Time,len(files),a)
        for file in files {
            if file.kind==.Folder {continue}
            key:=digest(file.name)
            modified:=time.unix(0,file.modified)
            if last,seen:=newest[key];!seen || time.diff(last,modified)>0 {newest[key]=modified}
        }
        removed:=0
        for file in files {
            if file.kind==.Folder || time.diff(newest[digest(file.name)],oldest)<=0 {continue}
            if budget>0 && removed>0 && removed%64==0 && time.tick_since(started)>=budget {completed=false;break folders}
            _=os.remove(path_join(dir,file.name,allocator=a))
            removed+=1
        }
    }
    if completed {_=os.write_entire_file(marker,[]u8{})}
    return completed
}
