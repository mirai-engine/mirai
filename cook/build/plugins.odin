package build

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "mirai:cook/workspace"
import "mirai:project"
import "mirai:std/base"

// The code a project runs besides the engine is built into libraries of its
// own against the declarations of the engine, the way the engine's libraries
// are (declare.odin): one per part of each active plugin, of the engine or of
// the project, and one for each of the project's game/ and editor/, in
// <project>/.mirai/plugins/lib, with their stages and declarations under
// plugins/<mode>/, one set per optimization so that going from one to the
// other builds nothing. The library of the project compiles only the
// generated world against those declarations, so a change inside the
// procedures of the game compiles the game alone and links the world again.
// A part is compiled again when its sources, the declarations it compiles
// against (the engine's and those of the parts it depends on), the compiler
// or the flags change. The game that ships compiles every plugin from its
// sources.

Plugin_Library :: struct {
	name:    string,   // of the plugin; game or editor for those folders of the project
	part:    project.Plugin_Part,
	project: bool,     // of the project, in the collection project; otherwise of an engine plugin, in plugins
	root:    string,   // what its packages are relative to: <engine>/plugins, or the project
	path:    string,   // the folder of the part, relative to root and to its collection: animation/runtime, game
	packages:[]string, // its packages, same: the part and every folder under it with sources (physics/runtime/sim)
	needs:   []string, // the packages of the engine plugins it compiles against
	project_needs:[]string, // and those of the project
	family:  string,   // plugin-<plugin>-<part>-<mode>, project-<...>-<mode>: what every build of the part shares
	file:    string,   // the name of the library without its prefix and suffix: its family and its hash (plugin_library_name)
	library: string,   // what it builds
	linked:  string,   // what links against it: the library, or its import library on Windows
	stage:   string,   // the copy it is built from, beside the declarations so their relative paths stand
	stamp:   string,
}

@(private)
PLUGIN_ENTRY :: "__plugin"

// The runtime of Odin keeps the cleaners of thread-local memory in an array
// of eight that is a weak symbol: the dynamic loader makes one of it for
// every library of the process, and each library with core:os takes a slot
// when it loads. The libraries of plugins and of the project keep their own,
// so that any number of them load (and the project reloads).
@(private)
LIBRARY_OWN_RUNTIME :: "-Wl,-Bsymbolic" when ODIN_OS==.Linux else "-Wl,-unexported_symbol,*thread_local_cleaners" when ODIN_OS==.Darwin else ""

// The folder of the optimization the libraries of a project are built with.
plugins_mode :: proc(p:^project.Project,dev:bool) -> string {
	names:=[project.Optimization]string{.Minimal="minimal",.None="none",.Size="size",.Speed="speed",.Aggressive="aggressive"}
	return dev?"minimal":names[p.manifest.build.optimization]
}

// <project>/.mirai/plugins/<mode>: the stages, the declarations and the stamps of an optimization.
plugins_folder :: proc(root,mode:string,allocator:=context.allocator) -> string {
	return project.path(project.folder_path(root,.Generated,context.temp_allocator),"plugins",mode,allocator=allocator)
}

// The libraries of every optimization, which the library of the project finds there
// (host.project_library_load on Windows; the rpath elsewhere).
plugins_libraries_folder :: proc(root:string,allocator:=context.allocator) -> string {
	return project.path(project.folder_path(root,.Generated,context.temp_allocator),project.PLUGIN_LIBRARIES,allocator=allocator)
}

// The collection "plugins" of the libraries of a project: the declarations of the engine plugins.
plugins_decl :: proc(root,mode:string,allocator:=context.allocator) -> string {
	return project.path(plugins_folder(root,mode,context.temp_allocator),"decl",allocator=allocator)
}

// The collection "project" of the library of a project: the declarations of its own code.
project_decl :: proc(root,mode:string,allocator:=context.allocator) -> string {
	return project.path(plugins_folder(root,mode,context.temp_allocator),"decl-project",allocator=allocator)
}

// The libraries the library of the project links, in the order they build:
// those of the engine plugins, then those of the project, each with its
// runtime parts as the plugins are ordered (dependencies first) and then its
// editor parts; game/ after the runtime parts of the project and editor/ last.
plugin_libraries :: proc(p:^project.Project,dev:bool,allocator:=context.allocator,parsed:^Parsed=nil) -> []Plugin_Library {
	if p.engine_root=="" {return nil}
	list:=make([dynamic]Plugin_Library,allocator)
	parts,folders:=project.PART_NAMES,project.FOLDER_NAMES
	mode:=plugins_mode(p,dev)
	folder:=plugins_folder(p.root,mode,context.temp_allocator)
	add :: proc(list:^[dynamic]Plugin_Library,lib:Plugin_Library,packages:[]string,id,mode,folder:string,allocator:=context.allocator) {
		lib:=lib
		if len(packages)==0 {return}
		lib.packages=packages
		lib.family=fmt.aprintf("%s%s-%s",lib.project?"":"plugin-",id,mode,allocator=allocator)
		lib.stage=project.path(folder,fmt.tprintf("stage-%s",id),allocator=allocator)
		lib.stamp=project.path(folder,fmt.tprintf("%s.stamp",id),allocator=allocator)
		append(list,lib)
	}
	listed:=Parts_Listed{packages=make(map[Part_Key][]string,context.temp_allocator),visited=make(map[int]bool,context.temp_allocator),allocator=allocator}
	for origin in ([2]project.Origin{.Engine,.Project}) {
		for part in ([2]project.Plugin_Part{.Runtime,.Editor}) {
			for index in p.active {
				plugin:=&p.plugins[index]
				if plugin.origin!=origin || part not_in plugin.manifest.parts {continue}
				name:=strings.clone(base.text_get(plugin.manifest.name[:]),allocator)
				root,path:=part_path(p,plugin,part,allocator)
				needs,project_needs:=make([dynamic]string,allocator),make([dynamic]string,allocator)
				clear(&listed.visited)
				plugin_needs(p,index,part,&needs,&project_needs,&listed,allocator)
				id:=fmt.tprintf("%s%s-%s",origin==.Project?"project-":"",name,parts[part])
				add(&list,{name=name,part=part,project=origin==.Project,root=root,path=path,needs=needs[:],project_needs=project_needs[:]},part_packages_listed(p,index,part,&listed),id,mode,folder,allocator)
			}
			if origin==.Engine {continue}
			top:=folders[.Game if part==.Runtime else .Editor]
			packages:=make([dynamic]string,allocator)
			part_packages(p.root,top,&packages,allocator)
			if len(packages)==0 {continue}
			// Only the project's editor can import game/, through any of its packages.
			needs,project_needs:=make([dynamic]string,allocator),make([dynamic]string,allocator)
			for before in list {
				if before.part==.Editor && part==.Runtime {continue}
				if before.project && before.path==folders[.Game] && !editor_imports_game(p.root,packages[:],parsed) {continue}
				append(before.project?&project_needs:&needs,..before.packages)
			}
			add(&list,{name=top,part=part,project=true,root=p.root,path=top,needs=needs[:],project_needs=project_needs[:]},packages[:],fmt.tprintf("project-%s",top),mode,folder,allocator)
		}
	}
	return list[:]
}

// A blank import also links a package. Keep the dependency if the parse failed.
@(private="file")
editor_imports_game :: proc(root:string,packages:[]string,parsed:^Parsed) -> bool {
	a:=context.temp_allocator
	errors:=make([dynamic]string,a)
	for path in packages {
		_,files,ok:=sources_read(project.path(root,path,allocator=a),&errors,a,parsed=parsed)
		if !ok {return true}
		for file in files {
			for imp in file.imports {
				literal:=strings.trim(imp.fullpath,"\"`")
				if !strings.has_prefix(literal,"project:") {continue}
				folder,error:=os.clean_path(literal[len("project:"):],a)
				if error!=nil {return true}
				if slash:=strings.index_any(folder,"/\\");slash>=0 {folder=folder[:slash]}
				if project.path_same(folder,project.FOLDER_NAMES[.Game]) {return true}
			}
		}
	}
	return false
}

// Where the packages of a part of a plugin are: the folder they are relative
// to, and the folder of the part relative to it, as its collection names it.
@(private="file")
part_path :: proc(p:^project.Project,plugin:^project.Plugin,part:project.Plugin_Part,allocator:=context.allocator) -> (root,path:string) {
	parts:=project.PART_NAMES
	root=p.root if plugin.origin==.Project else project.path(p.engine_root,"plugins",allocator=allocator)
	return root,fmt.aprintf("%s/%s",plugin.folder[len(root)+1:],parts[part],allocator=allocator)
}

// A library is named by what it is built from (plugin_library_hashes): a
// program that loaded one loads the one built after it beside it, as the
// editor does when a build changes a plugin.
plugin_library_name :: proc(root:string,lib:^Plugin_Library,hash:u64,allocator:=context.allocator) {
	libraries:=plugins_libraries_folder(root,context.temp_allocator)
	lib.file=fmt.aprintf("%s-%08x",lib.family,u32(hash~(hash>>32)),allocator=allocator)
	lib.library=project.path(libraries,project.library_file(lib.file,context.temp_allocator),allocator=allocator)
	lib.linked=project.path(libraries,library_import_file(lib.file,context.temp_allocator),allocator=allocator)
}

// Removes the libraries of the family of lib that are not lib: those of
// sources that changed. One a program has loaded stays until a later build.
plugin_library_retire :: proc(root:string,lib:^Plugin_Library) {
	entries,error:=os.read_all_directory_by_path(plugins_libraries_folder(root,context.temp_allocator),context.temp_allocator)
	if error!=nil {return}
	family:=strings.concatenate({project.LIBRARY_PREFIX,lib.family,"-"},context.temp_allocator)
	current:=strings.concatenate({project.LIBRARY_PREFIX,lib.file,"."},context.temp_allocator)
	for entry in entries {
		if !strings.has_prefix(entry.name,family) || strings.has_prefix(entry.name,current) {continue}
		_=os.remove(entry.fullpath)
	}
}

// The packages of a part, relative to the plugins folder: the folder of the
// part and every folder under it with sources besides tests, as the generator
// finds them. They all go into the library of the part.
@(private)
part_packages :: proc(plugins,path:string,packages:^[dynamic]string,allocator:=context.allocator) {
	folder:=project.path(plugins,path,allocator=context.temp_allocator)
	entries,error:=os.read_all_directory_by_path(folder,context.temp_allocator)
	if error!=nil {return}
	slice.sort_by(entries,proc(a,b:os.File_Info) -> bool {return a.name<b.name})
	for entry in entries {
		if entry.type!=.Directory && strings.has_suffix(entry.name,".odin") && !strings.has_suffix(entry.name,"_test.odin") {
			append(packages,strings.clone(path,allocator))
			break
		}
	}
	for entry in entries {
		if entry.type!=.Directory || strings.has_prefix(entry.name,".") || entry.name=="testdata" {continue}
		part_packages(plugins,fmt.tprintf("%s/%s",path,entry.name),packages,allocator)
	}
}

// A part of a plugin: its index in the project's plugins and the part.
@(private="file")
Part_Key :: struct {plugin:int,part:project.Plugin_Part}

// What plugin_libraries has found of the parts of the plugins: the packages of
// each, listed once (part_packages) in allocator, and the plugins the needs of
// one part went through (plugin_needs).
@(private="file")
Parts_Listed :: struct {
	packages:map[Part_Key][]string,
	visited:map[int]bool,
	allocator:runtime.Allocator,
}

@(private="file")
part_packages_listed :: proc(p:^project.Project,index:int,part:project.Plugin_Part,listed:^Parts_Listed) -> []string {
	key:=Part_Key{index,part}
	if found,ok:=listed.packages[key];ok {return found}
	root,path:=part_path(p,&p.plugins[index],part,context.temp_allocator)
	found:=make([dynamic]string,listed.allocator)
	part_packages(root,path,&found,listed.allocator)
	listed.packages[key]=found[:]
	return found[:]
}

// What a part may import: the runtime of its own plugin from its editor, and
// the parts of the active plugins it depends on, with theirs, each with all
// its packages: those of engine plugins in needs, those of the project's in project_needs.
// A plugin the dependencies reach twice adds nothing the second time.
@(private="file")
plugin_needs :: proc(p:^project.Project,index:int,part:project.Plugin_Part,needs,project_needs:^[dynamic]string,listed:^Parts_Listed,allocator:=context.allocator) {
	if listed.visited[index] {return}
	listed.visited[index]=true
	plugin:=&p.plugins[index]
	add :: proc(p:^project.Project,index:int,part:project.Plugin_Part,needs,project_needs:^[dynamic]string,listed:^Parts_Listed,allocator:=context.allocator) {
		list:=project_needs if p.plugins[index].origin==.Project else needs
		for package_path in part_packages_listed(p,index,part,listed) {
			if !slice.contains(list[:],package_path) {append(list,strings.clone(package_path,allocator))}
		}
	}
	if part==.Editor && .Runtime in plugin.manifest.parts {add(p,index,.Runtime,needs,project_needs,listed,allocator)}
	for &dependency in plugin.manifest.dependencies {
		wanted:=base.text_get(dependency[:])
		if wanted=="" {continue}
		for at in p.active {
			other:=&p.plugins[at]
			if base.text_get(other.manifest.name[:])!=wanted {continue}
			if .Runtime in other.manifest.parts {add(p,at,.Runtime,needs,project_needs,listed,allocator)}
			if part==.Editor && .Editor in other.manifest.parts {add(p,at,.Editor,needs,project_needs,listed,allocator)}
			plugin_needs(p,at,part,needs,project_needs,listed,allocator)
		}
	}
}

// The flags of a plugin library besides its collections and its output: the
// optimization and the defines of the project's libraries.
@(private)
plugin_flags :: proc(p:^project.Project,dev:bool,allocator:=context.allocator) -> []string {
	flags:=make([dynamic]string,allocator)
	append(&flags,"-build-mode:dll",fmt.aprintf("-custom-attribute:%s",CUSTOM_ATTRIBUTES,allocator=allocator))
	library_optimization_append(&flags,p,dev)
	for define in manifest_defines(&p.manifest,context.temp_allocator) {append(&flags,fmt.aprintf("-define:%s",define,allocator=allocator))}
	platform_flags(p.engine_root,&flags,false,allocator)
	environment_flags(&flags,allocator)
	return flags[:]
}

// The folder of the stage of a library, the stages and declarations of its
// optimization, and the declarations of its own collection there.
@(private="file")
plugin_folder_of :: proc(lib:^Plugin_Library) -> (folder,decl:string) {
	folder=lib.stage[:strings.last_index_byte(lib.stage,'/')]
	return folder,project.path(folder,"decl-project" if lib.project else "decl",allocator=context.temp_allocator)
}

@(private="file")
plugin_collection :: proc(lib:^Plugin_Library) -> string {return "project" if lib.project else "plugins"}

// What a library is built from: its sources, the declarations its parsed
// sources name of the engine and of the plugins it compiles against (by the
// hashes of the index, each of a declaration and of what it reaches:
// declared.odin), the compiler and the flags. A change of a declaration builds
// again the parts that name it or something that reaches it, and nothing
// else. The mode of the engine counts: its libraries, which the part links
// against, are others in each. Nothing of it names the project: with the same
// flags, every project of an engine shares its libraries through the cache,
// and those a package of the engine brings. compile is what its objects are
// compiled from; hash adds the names of the plugin libraries it links
// against, which its link names, and names the library (plugin_library_name):
// one whose hash moves and whose compile does not is linked again
// (relink.odin). libraries: those of the project, named up to index.
@(private)
plugin_library_hashes :: proc(p:^project.Project,libraries:[]Plugin_Library,index:int,compiler:string,flags:[]string,engine:Engine_Paths,declared:Declared,parsed:^Parsed=nil) -> (hash,compile:u64) {
	lib:=&libraries[index]
	collection:=plugin_collection(lib)
	skip:=make([]string,len(lib.packages),context.temp_allocator)
	for path,at in lib.packages {skip[at]=fmt.tprintf("%s:%s",collection,path)}
	names:=make(map[string]bool,context.temp_allocator)
	for path in lib.packages {
		errors:=make([dynamic]string,context.temp_allocator)
		_,files,_:=sources_read(project.path(lib.root,path,allocator=context.temp_allocator),&errors,context.temp_allocator,parsed=parsed)
		declared_named(files,skip,&names)
	}
	sources:=make([dynamic]string,context.temp_allocator)
	texts:=make(map[string][]byte,context.temp_allocator)
	append(&sources,..engine_sources(lib.root,lib.packages,texts=&texts))
	// Without the hashes of what it names, every build of the engine builds it again.
	if !os.is_file(engine.declared) {append(&sources,engine.stamp)}
	hashed:=make([dynamic]string,context.temp_allocator)
	append(&hashed,..flags)
	append(&hashed,fmt.tprintf("<declare %d>",DECLARE_VERSION),fmt.tprintf("<declarations %v %x>",engine.mode,declared_key(declared,names)))
	compile,_=fingerprint(p.engine_root,compiler,hashed[:],sources[:],project_folder=p.root,texts=texts)
	when ODIN_OS==.Windows {compile=base.hash_combine(compile,CACHE_PDB_VERSION)}
	hash=compile
	// In the order of their names: a project lists its plugins in its own.
	linked:=make([dynamic]string,context.temp_allocator)
	for &other in libraries[:index] {
		needs:=lib.project_needs if other.project else lib.needs
		for path in other.packages {
			if !slice.contains(needs,path) {continue}
			append(&linked,other.file)
			break
		}
	}
	slice.sort(linked[:])
	for file in linked {hash=base.hash_combine(hash,base.name_hash(file))}
	return
}

// Adds to the index the declarations of a library, as its declarations folder has them.
@(private)
plugin_library_declared :: proc(lib:^Plugin_Library,declared:^Declared) -> bool {
	_,decl:=plugin_folder_of(lib)
	return declared_add(declared,plugin_collection(lib),decl,lib.packages)
}

// Where a library keeps the record of its last compile (Link_Record).
@(private)
plugin_link_file :: proc(lib:^Plugin_Library) -> string {
	return strings.concatenate({lib.stamp[:len(lib.stamp)-len(".stamp")],".link"},context.temp_allocator)
}

// Writes the stage and the declarations of a library, with what each declares
// and names (DECLARED_NAMES), and its module definition on Windows, which
// names it by the file it is published as. The stage is compiled as
// STAGE_COLLECTION, through which its packages import each other, while the
// others are their declarations. The errors say what keeps a source from being declared.
@(private)
plugin_library_prepare :: proc(lib:^Plugin_Library,defines:[]string,parsed:^Parsed=nil) -> []string {
	_,decl:=plugin_folder_of(lib)
	errors,_:=declare({root=lib.root,packages=lib.packages,binary=plugin_collection(lib),library=lib.linked,stage=lib.stage,decl=decl,staged=STAGE_COLLECTION,names=true,definition=plugin_definition(lib),defines=defines,parsed=parsed})
	if len(errors)>0 {return errors}
	entry_write(lib.stage,PLUGIN_ENTRY,entry_imports(STAGE_COLLECTION,lib.packages)[:])
	return nil
}

// The module definition its import library is made from (import_libraries_make).
@(private)
plugin_definition :: proc(lib:^Plugin_Library) -> string {
	return project.path(lib.stage,fmt.tprintf("%s.def",lib.file),allocator=context.temp_allocator)
}

// The compiler's command for a library, which writes it to staged.
@(private)
plugin_command :: proc(lib:^Plugin_Library,compiler,engine_root,engine_decl,staged:string,flags:[]string,allocator:=context.allocator) -> []string {
	command:=make([dynamic]string,allocator)
	append(&command,compiler,"build",project.path(lib.stage,PLUGIN_ENTRY,allocator=allocator))
	folder,_:=plugin_folder_of(lib)
	append(&command,fmt.aprintf("-collection:mirai=%s",engine_decl,allocator=allocator),fmt.aprintf("-collection:%s=%s",STAGE_COLLECTION,lib.stage,allocator=allocator))
	append(&command,fmt.aprintf("-collection:plugins=%s",project.path(folder,"decl",allocator=context.temp_allocator),allocator=allocator))
	// The code of the project sees its own plugins and game/ through their declarations.
	if lib.project {append(&command,fmt.aprintf("-collection:project=%s",project.path(folder,"decl-project",allocator=context.temp_allocator),allocator=allocator))}
	append(&command,fmt.aprintf("-out:%s",staged,allocator=allocator))
	append(&command,..flags)
	append(&command,"-json-errors")
	file:=project.library_file(lib.file,context.temp_allocator)
	// The library of the project finds them in their folder, and they find each other there.
	when ODIN_OS==.Linux {linker_flags_append(&command,fmt.tprintf("-Wl,-soname,%s -Wl,-rpath,$ORIGIN %s",file,LIBRARY_OWN_RUNTIME),allocator)}
	else when ODIN_OS==.Darwin {linker_flags_append(&command,fmt.tprintf("-Wl,-install_name,@rpath/%s -Wl,-rpath,@loader_path %s",file,LIBRARY_OWN_RUNTIME),allocator)}
	else when ODIN_OS==.Windows {
		linker_flags_append(&command,"/NOIMPLIB",allocator)
		append(&command,fmt.aprintf("-pdb-name:%s",plugin_staged_pdb(staged,lib.library),allocator=allocator))
	}
	return command[:]
}

@(private)
plugin_staged_pdb :: proc(staged,published:string) -> string {
	return project.path(os.dir(staged),os.base(binary_pdb(published)),allocator=context.temp_allocator)
}

// Whether every plugin library of the project stands as its stamp says,
// without writing anything: a library whose declarations would change after
// one it depends on is built again counts as standing until then.
plugins_current :: proc(p:^project.Project,compiler:string,dev:bool,engine:Engine_Mode,parsed:^Parsed=nil) -> bool {
	libraries:=plugin_libraries(p,dev,context.temp_allocator,parsed)
	if len(libraries)==0 {return true}
	flags:=plugin_flags(p,dev,context.temp_allocator)
	paths:=project_engine(p,engine,context.temp_allocator)
	declared:=declared_read(paths.declared,context.temp_allocator)
	for &lib,i in libraries {
		saved,_,stamped:=stamp_read(lib.stamp)
		hash,_:=plugin_library_hashes(p,libraries,i,compiler,flags,paths,declared,parsed)
		plugin_library_name(p.root,&lib,hash,context.temp_allocator)
		if !stamped || !os.is_file(lib.library) || saved!=hash {return false}
		plugin_library_declared(&lib,&declared)
	}
	return true
}

// How many plugin libraries the shared cache keeps, the last used first: those
// of a few builds of every part and optimization of the branches being worked on.
@(private)
PLUGIN_CACHE_ENTRIES :: 256

// A plugin library in the cache every checkout of the repository shares, by
// what it is built from (plugin_library_hashes): built once, by whichever
// checkout gets there first. Its stage, its declarations and the
// declarations it compiles against are written by every checkout, from the
// same sources.
@(private)
plugin_cache_entry :: proc(engine_root:string,lib:^Plugin_Library,hash:u64) -> string {
	return project.path(workspace.cache_folder(engine_root,"plugins",context.temp_allocator),fmt.tprintf("%x-%s",hash,lib.family),allocator=context.temp_allocator)
}

// Keeps a library just built in the cache; what links against it on Windows
// is made from its declarations (import_libraries_make).
@(private)
plugin_cache_store :: proc(engine_root:string,lib:^Plugin_Library,hash:u64) {
	entry:=plugin_cache_entry(engine_root,lib,hash)
	staging,fresh:=cache_entry_begin(entry)
	if !fresh {return}
	if !cache_binary_copy(project.path(staging,os.base(lib.library),allocator=context.temp_allocator),lib.library) {
		_=os.remove_all(staging)
		return
	}
	// The job trims the cache once it ends (plugin_cache_trim).
	cache_entry_commit(entry,staging)
}

// Keeps the PLUGIN_CACHE_ENTRIES libraries of the shared cache used last.
@(private)
plugin_cache_trim :: proc(engine_root:string) {
	cache_trim(workspace.cache_folder(engine_root,"plugins",context.temp_allocator),PLUGIN_CACHE_ENTRIES)
}

// Publishes the library of an entry. False when the cache has none or
// it cannot be copied.
@(private)
plugin_cache_take :: proc(engine_root:string,lib:^Plugin_Library,hash:u64) -> bool {
	entry:=plugin_cache_entry(engine_root,lib,hash)
	if !cache_entry_complete(entry) {return false}
	name:=project.library_file(lib.file,context.temp_allocator)
	from:=project.path(entry,name,allocator=context.temp_allocator)
	if !cached_binary_publish(lib.library,from) {return false}
	cache_entry_used(entry)
	return true
}
