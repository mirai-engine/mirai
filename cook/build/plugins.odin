package build

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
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
// generated world against those declarations. A library is named by what is
// compiled against it and its exports call through tables (Declare_Desc.slots),
// so a change inside the procedures of the game compiles the game alone,
// nothing links again, and a program that runs the library takes the new one
// in place (host.plugin_libraries_take).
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
	build:   u64,      // what its objects are compiled from (plugin_library_hashes), which the library exports (project.LIBRARY_BUILD)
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

// A library is named by a hash of what is compiled against it
// (plugin_name_hash): a program that loaded one loads beside it the one built
// after it whose declarations are others, as the editor does when a build
// changes what a plugin declares, and takes in place the one with the same
// name (host.plugin_libraries_take).
plugin_library_name :: proc(root:string,lib:^Plugin_Library,hash:u64,allocator:=context.allocator) {
	libraries:=plugins_libraries_folder(root,context.temp_allocator)
	lib.file=fmt.aprintf("%s-%08x",lib.family,u32(hash~(hash>>32)),allocator=allocator)
	lib.library=project.path(libraries,project.library_file(lib.file,context.temp_allocator),allocator=allocator)
	lib.linked=project.path(libraries,plugin_stub_file(lib.file,context.temp_allocator),allocator=allocator)
}

// Names lib as the library at path, which a stamp of it names; false when that
// is not a library of its family.
@(private)
plugin_library_named :: proc(root:string,lib:^Plugin_Library,path:string,allocator:=context.allocator) -> bool {
	file:=strings.trim_suffix(strings.trim_prefix(os.base(path),project.LIBRARY_PREFIX),project.LIBRARY_SUFFIX)
	if len(file)!=len(lib.family)+9 || !strings.has_prefix(file,lib.family) || file[len(lib.family)]!='-' {return false}
	hash,parsed:=strconv.parse_u64_of_base(file[len(lib.family)+1:],16)
	if !parsed {return false}
	plugin_library_name(root,lib,hash,allocator)
	return true
}

// The hash a library is named by: named (plugin_library_hashes) and what its
// packages declare, so that a change inside its procedures keeps the name and
// nothing that links against it links again. A library that keeps what a
// newer build of it would not have (a C library, a variable) is never taken
// in place: it is named by everything it is built from, hash, and loads
// beside the one before.
@(private)
plugin_name_hash :: proc(named,hash:u64,changed:Declare_Changed) -> u64 {
	return hash if changed.pinned!="" else base.hash_combine(named,changed.declared)
}

// Declares a library (plugin_library_prepare) and names it by what it
// declares: under the name it had when that stands, else again under the new one.
@(private)
plugin_library_declare :: proc(root:string,lib:^Plugin_Library,defines:[]string,named,hash:u64,parsed:^Parsed=nil,allocator:=context.allocator) -> []string {
	errors,changed:=plugin_library_prepare(lib,defines,parsed)
	if len(errors)>0 {return errors}
	file:=lib.file
	plugin_library_name(root,lib,plugin_name_hash(named,hash,changed),allocator)
	if lib.file==file {return nil}
	errors,_=plugin_library_prepare(lib,defines,parsed)
	return errors
}

// Only after the editor list is published can its previous libraries and
// stubs go. A library still in use on Windows stays until a later build.
@(private)
plugins_retire :: proc(root,mode:string,libraries:[]Plugin_Library) {
	temp:=context.temp_allocator
	entries,error:=os.read_all_directory_by_path(plugins_libraries_folder(root,temp),temp)
	if error!=nil {return}
	kept:=make(map[string]bool,len(libraries),temp)
	for &lib in libraries {kept[lib.file]=true}
	suffix:=strings.concatenate({"-",mode,"-"},temp)
	stub:=strings.trim_prefix(plugin_stub_file("",temp),project.LIBRARY_PREFIX)
	for entry in entries {
		if entry.type==.Directory || !strings.has_prefix(entry.name,project.LIBRARY_PREFIX) {continue}
		name:=entry.name[len(project.LIBRARY_PREFIX):]
		if !strings.has_prefix(name,"plugin-") && !strings.has_prefix(name,"project-") {continue}
		dot:=strings.index_byte(name,'.')
		if dot<9 || name[:dot] in kept {continue}
		if !strings.has_suffix(name[:dot-8],suffix) || !link_hex(transmute([]u8)name[dot-8:dot]) {continue}
		ext:=name[dot:]
		if ext==project.LIBRARY_SUFFIX || ext==stub || ODIN_OS==.Windows && ext==".pdb" {
			_=os.remove(entry.fullpath)
		}
	}
}

// The packages of a part, relative to the plugins folder: the folder of the
// part and every folder under it with sources besides tests, as the generator
// finds them. They all go into the library of the part.
@(private)
part_packages :: proc(plugins,path:string,packages:^[dynamic]string,allocator:=context.allocator) {
	folder:=project.path(plugins,path,allocator=context.temp_allocator)
	entries,error:=base.source_list(folder,context.temp_allocator)
	if error!=nil {return}
	slice.sort_by(entries,proc(a,b:base.Folder_Entry) -> bool {return a.name<b.name})
	for entry in entries {
		if entry.kind==.File && strings.has_suffix(entry.name,".odin") && !strings.has_suffix(entry.name,"_test.odin") {
			append(packages,strings.clone(path,allocator))
			break
		}
	}
	for entry in entries {
		if entry.kind!=.Folder || entry.name=="testdata" {continue}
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
	path_flags(&flags,{p.engine_root,p.root},allocator)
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

// The collection of a library, which the link names of its exports start with.
@(private)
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
// against, which its link names: one whose hash moves and whose compile does
// not is linked again (relink.odin). named: all of it but its own sources,
// which with what it declares names the library (plugin_name_hash).
// libraries: those of the project, named up to index.
@(private)
plugin_library_hashes :: proc(f:^Fingerprints,libraries:[]Plugin_Library,index:int,flags:[]string,engine:Engine_Paths,declared:Declared,parsed:^Parsed=nil) -> (hash,compile,named:u64) {
	lib:=&libraries[index]
	collection:=plugin_collection(lib)
	skip:=make([]string,len(lib.packages),context.temp_allocator)
	for path,at in lib.packages {skip[at]=fmt.tprintf("%s:%s",collection,path)}
	// Unchanged listings of its folders give what its sources name without reading them.
	now:=time.to_unix_nanoseconds(time.now())
	key:=program_identity()
	settled:=true
	for path in lib.packages {
		listing,listed:=folder_listing(project.path(lib.root,path,allocator=context.temp_allocator),now)
		key=base.hash_combine(key,listing)
		settled&&=listed
	}
	sources:=make([dynamic]string,context.temp_allocator)
	texts:=make(map[string][]byte,context.temp_allocator)
	names,loaded,known:=library_names_take(lib,key)
	if known {
		append(&sources,..engine_sources(lib.root,lib.packages,listed_only=true))
		for file in loaded {
			if !slice.contains(sources[:],file) {append(&sources,file)}
		}
	} else {
		names=make(map[string]bool,context.temp_allocator)
		for path in lib.packages {
			errors:=make([dynamic]string,context.temp_allocator)
			_,files,_:=sources_read(project.path(lib.root,path,allocator=context.temp_allocator),&errors,context.temp_allocator,parsed=parsed)
			declared_named(files,skip,&names)
		}
		append(&sources,..engine_sources(lib.root,lib.packages,texts=&texts))
		listed:=engine_sources(lib.root,lib.packages,listed_only=true)
		extra:=make([dynamic]string,context.temp_allocator)
		for file in sources {
			if !slice.contains(listed,file) {append(&extra,file)}
		}
		if f.update_cache && settled {library_names_keep(lib,key,names,extra[:])}
	}
	// Without the hashes of what it names, every build of the engine builds it again.
	if !base.is_file(engine.declared) {append(&sources,engine.stamp)}
	hashed:=make([dynamic]string,context.temp_allocator)
	append(&hashed,..flags)
	append(&hashed,fmt.tprintf("<declare %d>",DECLARE_VERSION),fmt.tprintf("<declarations %v %x>",engine.mode,declared_key(declared,names)))
	compile,_=fingerprint_of(f,hashed[:],sources[:],texts=texts)
	when ODIN_OS==.Windows {compile=base.hash_combine(compile,CACHE_PDB_VERSION)}
	// As the fingerprint reads them: the same in every checkout, so the cache gives each the same file.
	for text in hashed {
		if strings.has_prefix(text,"-thread-count:") {continue}
		named=base.hash_combine(named,base.name_hash(root_relative(text,f.engine.root,f.game.root)))
	}
	// In the order of their names: a project lists its plugins in its own.
	linked:=make([dynamic]^Plugin_Library,context.temp_allocator)
	for &other in libraries[:index] {
		needs:=lib.project_needs if other.project else lib.needs
		for path in other.packages {
			if !slice.contains(needs,path) {continue}
			append(&linked,&other)
			break
		}
	}
	slice.sort_by(linked[:],proc(a,b:^Plugin_Library) -> bool {return a.family<b.family})
	// The objects and their saved command can follow a rename within each
	// family. A different set of families needs the compiler's new command.
	families:=base.name_hash(lib.family)
	for other in linked {families=base.hash_combine(families,base.name_hash(other.family))}
	compile=base.hash_combine(compile,families)
	named=base.hash_combine(named,families)
	hash=compile
	for other in linked {
		hash=base.hash_combine(hash,base.name_hash(other.file))
		named=base.hash_combine(named,base.name_hash(other.file))
	}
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
// others are their declarations. Its exports call through tables
// (Declare_Desc.slots) and it says which build it is (project.LIBRARY_BUILD),
// so that a program that runs it takes one built again in place. The errors
// say what keeps a source from being declared; changed, what it declares.
@(private)
plugin_library_prepare :: proc(lib:^Plugin_Library,defines:[]string,parsed:^Parsed=nil) -> (errors:[]string,changed:Declare_Changed) {
	_,decl:=plugin_folder_of(lib)
	errors,changed=declare({root=lib.root,packages=lib.packages,binary=plugin_collection(lib),library=lib.linked,stage=lib.stage,decl=decl,staged=STAGE_COLLECTION,names=true,slots=true,definition=plugin_definition(lib),defines=defines,parsed=parsed})
	if len(errors)>0 {return}
	entry_write(lib.stage,PLUGIN_ENTRY,entry_imports(STAGE_COLLECTION,lib.packages)[:])
	build:=fmt.tprintf("package %s\n\n@(export,link_name=%q) __mirai_build :: proc \"contextless\" () -> u64 {{return 0x%x}}\n",PLUGIN_ENTRY,project.LIBRARY_BUILD,lib.build)
	if _,error:=write_changed(project.path(lib.stage,PLUGIN_ENTRY,"build.odin",allocator=context.temp_allocator),build);error!=nil {
		errors=make([]string,1)
		errors[0]=fmt.aprintf("%s: the build of the library could not be written",lib.stage)
	}
	return
}

// The module definition its stub is made from (plugin_stubs_make), one per
// family: what it names changes with every build.
@(private)
plugin_definition :: proc(lib:^Plugin_Library) -> string {
	return project.path(lib.stage,fmt.tprintf("%s.def",lib.family),allocator=context.temp_allocator)
}

// The compiler's command for a library, which writes it to staged.
@(private)
plugin_command :: proc(lib:^Plugin_Library,compiler,engine_root,engine_decl,staged:string,flags:[]string,allocator:=context.allocator) -> []string {
	command:=make([dynamic]string,allocator)
	append(&command,compiler,"build",project.path(lib.stage,PLUGIN_ENTRY,allocator=allocator))
	folder,_:=plugin_folder_of(lib)
	collections:=engine_collection_flags(engine_decl,allocator)
	append(&command,..collections[:])
	append(&command,fmt.aprintf("-collection:%s=%s",STAGE_COLLECTION,lib.stage,allocator=allocator))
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

// The published library list also records which parts the last successful build loaded.
@(private)
plugins_list :: proc(libraries:[]Plugin_Library) -> string {
	b:=strings.builder_make(context.temp_allocator)
	for &lib in libraries {
		fmt.sbprintf(&b,"%s %x %s",lib.file,lib.build,plugin_collection(&lib))
		for path in lib.packages {fmt.sbprintf(&b," %s",path)}
		strings.write_byte(&b,'\n')
	}
	return strings.to_string(b)
}

// Whether every plugin library of the project stands as its stamp says,
// and the published list names it. A library whose declarations would change after
// one it depends on is built again counts as standing until then.
plugins_current :: proc(p:^project.Project,compiler:string,dev:bool,engine:Engine_Mode,parsed:^Parsed=nil,update_cache:=false) -> bool {
	libraries:=plugin_libraries(p,dev,context.temp_allocator,parsed)
	flags:=plugin_flags(p,dev,context.temp_allocator)
	paths:=project_engine(p,engine,context.temp_allocator)
	declared:=declared_read(paths.declared,context.temp_allocator)
	fingerprints:=fingerprints_open(p.engine_root,p.root,compiler,update_cache)
	defer fingerprints_close(&fingerprints)
	for &lib,i in libraries {
		saved,built,stamped:=stamp_read(lib.stamp)
		if !stamped || !plugin_library_named(p.root,&lib,built,context.temp_allocator) {return false}
		hash:u64
		hash,lib.build,_=plugin_library_hashes(&fingerprints,libraries,i,flags,paths,declared,parsed)
		if !base.is_file(lib.library) || !base.is_file(lib.linked) || saved!=hash {return false}
		plugin_library_declared(&lib,&declared)
	}
	file:=project.library_plugins_file(target_output(p,.Editor,"",context.temp_allocator),context.temp_allocator)
	data,error:=os.read_entire_file(file,context.temp_allocator)
	return error==nil && string(data)==plugins_list(libraries)
}

// The cache of the machine store that keeps plugin libraries
// (cache.entry_put), for every checkout of the machine.
@(private)
PLUGIN_CACHE :: "plugins"

// The entry of a plugin library in the cache, by what it is built from
// (plugin_library_hashes): built once, by whichever checkout gets there
// first. Its stage, its declarations and the declarations it compiles
// against are written by every checkout, from the same sources.
@(private)
plugin_cache_entry :: proc(lib:^Plugin_Library,hash:u64) -> string {
	return strings.to_lower(fmt.tprintf("%x-%s",hash,lib.family),context.temp_allocator)
}

// Keeps a library just built in the cache; what links against it on Windows
// is made from its declarations (import_libraries_make).
@(private)
plugin_cache_store :: proc(job:^Job,lib:^Plugin_Library,hash:u64) {
	binary_cache_put(job_store(job),PLUGIN_CACHE,plugin_cache_entry(lib,hash),lib.library)
}

// Publishes the library of an entry. False when the cache has none or
// it cannot be published.
@(private)
plugin_cache_take :: proc(job:^Job,lib:^Plugin_Library,hash:u64) -> bool {
	return binary_cache_publish(job_store(job),PLUGIN_CACHE,plugin_cache_entry(lib,hash),lib.library)
}
