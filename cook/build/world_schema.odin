package build

import "core:fmt"
import "core:math"
import "core:mem"
import "core:mem/virtual"
import "core:odin/ast"
import "core:odin/tokenizer"
import "core:strconv"
import "core:strings"
import "mirai:asset"
import "mirai:cook/workspace"
import "mirai:core"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/serial"

WORLD_SCHEMA_FILE :: core.WORLD_SCHEMA_FILE

// Reuse the generator's package cache, omitting broken implementation files
// only for offline authoring. Never feed a partial component to the layout writer.
world_schema_generate :: proc(p:^project.Project) -> (data:[]u8,problem:string) {
    if p==nil || p.root=="" {return nil,"missing project root"}
    context.allocator=context.temp_allocator
    parsed:=parsed_make()
    for lib in plugin_libraries(p,true,parsed=&parsed) {
        for path in lib.packages {
            folder:=project.path(lib.root,path)
            errors:=make([dynamic]string)
            name,files,_:=sources_read(folder,&errors,parsed=&parsed)
            n:=0
            for file in files {
                if file.syntax_error_count==0 {
                    if file.pkg_name!=name && len(errors)>0 {return nil,errors[0]}
                    files[n]=file
                    n+=1
                    continue
                }
                if why:=schema_syntax_problem(file);why!="" {return nil,why}
            }
            if n==len(files) {continue}
            parsed.packages[{slashes(folder,context.allocator),false}]={name=name,files=files[:n],ok=true}
        }
    }
    out:=world_generate(p,parsed=&parsed,schema=true)
    if len(out.errors)>0 {return nil,strings.join(out.errors,"\n")}
    return out.schema,""
}

// Failed parses can lack the declaration node itself. Look for the attribute
// in the tokens, ignoring mentions in comments and string literals.
@(private="file")
schema_syntax_problem :: proc(file:^ast.File) -> string {
    t:tokenizer.Tokenizer
    tokenizer.init(&t,file.src,file.fullpath,nil)
    attribute:=false
    for {
        token:=tokenizer.scan(&t)
        if token.kind==.EOF {return ""}
        switch token.text {
        case "@": attribute=true
        case ")": attribute=false
        case "component":
            if attribute {
                return fmt.tprintf("%s(%d:%d): syntax error in component declaration file",
                                   file.fullpath,token.pos.line,token.pos.column)
            }
        }
    }
}

@(private="file")
Schema_Source :: struct {
    g:^Generator,
    schema:serial.Schema,
    packages:map[string]^Package,
    types:map[string]serial.Type_Index,
    defines:[]string,
    failed:bool,
    local:struct {file:^ast.File,name:string,expr:^ast.Expr},
}

@(private="file")
schema_source :: proc(g:^Generator) -> Schema_Source {
    b:=Schema_Source{g=g,defines=g.defines,packages=make(map[string]^Package),types=make(map[string]serial.Type_Index)}
    for pkg in g.packages {b.packages[pkg.path]=pkg}
    serial.schema_init(&b.schema)
    return b
}

// Resolve code columns in the declaring package, including names contributed
// by the active plugins and game. Only the imported types survive each table
// in a batch. Import in column order so the serialized schema is deterministic.
record_column_types :: proc(p:^project.Project,folder:string,columns:[]asset.Records_Column,
                            dst:^serial.Schema) -> (types:[]serial.Type_Index,problem:string) {
    out:=context.temp_allocator
    arena:virtual.Arena
    if virtual.arena_init_growing(&arena)!=nil {return nil,"out of memory reading record types"}
    defer virtual.arena_destroy(&arena)
    defer if problem!="" {problem=strings.clone(problem,out)}
    context.temp_allocator=virtual.arena_allocator(&arena)
    context.allocator=context.temp_allocator
    path:string
    for owner in records_owners(p) {
        if owner.prefix==folder {path=owner.path;break}
    }
    if path=="" {return nil,fmt.tprintf("no active package for records in %s",folder)}
    g:=generator_read(p)
    names_settle(&g)
    if len(g.errors)>0 {return nil,strings.join(g.errors[:],"\n")}
    b:=schema_source(&g)
    indexes,err:=make([]serial.Type_Index,len(columns),out)
    if err!=nil {return nil,"out of memory reading record columns"}
    for &column,i in columns {
        indexes[i]=serial.TYPE_NONE
        if column.kind!=.Type {continue}
        name:=serial.text_field(column.type[:])
        index:=source_named(&b,fmt.tprintf("%s.%s",path,name),0)
        if index==serial.TYPE_NONE {return nil,fmt.tprintf("cannot resolve record column type %s in %s",name,path)}
        indexes[i]=index
    }
    if b.failed || !source_names(&b) || serial.schema_validate(&b.schema)!=.None {
        return nil,"cannot generate record column layouts"
    }
    hashes:=make([dynamic]u64)
    link:serial.Schema_Import
    serial.schema_import_init(&link,dst,&hashes,&b.schema)
    for &index in indexes {
        if index==serial.TYPE_NONE {continue}
        index=serial.schema_import(&link,index)
        if index==serial.TYPE_NONE {return nil,"out of memory importing record column types"}
    }
    return indexes,""
}

// Generation reads source alone. Resolve named declarations once and
// decline layouts that need evaluating code rather than guessing offsets.
@(private)
world_schema_bytes :: proc(g:^Generator) -> []u8 {
    for pkg in g.packages {
        for file in pkg.files {
            if file.syntax_error_count==0 {continue}
            if why:=schema_syntax_problem(file);why!="" {append(&g.errors,why);return nil}
        }
    }
    b:=schema_source(g)
    roots,no_roots:=make([]core.World_Schema_Entry,len(g.types))
    if no_roots!=nil {return nil}
    for t,n in g.types {
        i:=source_named(&b,t.key,0)
        if i!=serial.TYPE_NONE && t.was!="" {b.schema.types[i].was=strings.clone(t.was)}
        roots[n]={library=t.pkg.name,name=t.name,type=i,place=t.place,storage=t.kind==.Storage,derived=t.derived}
        if !roots[n].storage && !t.derived && t.place==.World && i!=serial.TYPE_NONE {
            roots[n].default_unavailable=!source_default(&b,t,i)
        }
    }
    if b.failed || len(b.schema.types)>=int(serial.TYPE_NONE) || !source_names(&b) ||
       serial.schema_validate(&b.schema)!=.None {return nil}
    w:serial.Writer
    serial.writer_init(&w)
    p:=project.Project{root=g.root,engine_root=g.engine_root}
    if base.is_file(project.path(g.root,project.PROJECT_FILE,allocator=context.temp_allocator)) {
        error:project.Error
        p,error=project.open(g.root,g.engine_root,context.temp_allocator)
        if error.code!=.None {return nil}
    }
    sources,ok:=workspace.schema_fingerprint(&p)
    if !ok {return nil}
    core.world_schema_write(&w,&b.schema,roots,sources)
    if w.overflow>0 {return nil}
    return serial.writer_take(&w)
}

@(private="file")
named_number :: proc(b:^Schema_Source,value:Named_Value) -> (int,bool) {
    if value.action!=nil {return value.number,true}
    file,expr,found:=type_decl(value.pkg,value.ident)
    if !found {return 0,false}
    if casted,ok:=expr.derived.(^ast.Call_Expr);ok && len(casted.args)==1 {
        expr=casted.args[0]
    }
    return source_integer(b,value.pkg,file,expr,0)
}

// Offline consumers use receiver ids before the compiler checks the generated world.
@(private)
signal_ids_check :: proc(g:^Generator) {
    signal:=g.named_types["mirai:engine/scene.Signal_Component"]
    if signal==nil {return}
    b:=schema_source(g)
    ids:=make(map[int]^Named_Value)
    for &value in g.named_values {
        if value.type!=signal {continue}
        n,ok:=named_number(&b,value)
        if !ok {
            append(&g.errors,fmt.aprintf("%s: use an integer constant for the Signal_Component ID of %s",value.where_,value.ident))
        } else if other:=ids[n];other!=nil {
            append(&g.errors,fmt.aprintf("%s: %s and %s (%s) both use Signal_Component(%d). Choose a unique receiver ID",value.where_,value.ident,other.ident,other.where_,n))
        } else {ids[n]=&value}
    }
}

// Names of distinct integers are declared separately, sometimes in a
// different library. Masks use the same choices as their value type.
@(private="file")
source_names :: proc(b:^Schema_Source) -> bool {
    s:=&b.schema
    for named in b.g.named_type_list {
        i:=b.types[named.key] or_else serial.TYPE_NONE
        if i==serial.TYPE_NONE {continue}
        source:=named
        if named.bits_of!="" {source=b.g.named_types[named.bits_of]}
        first:=len(s.choices)
        for value in b.g.named_values {
            if value.type!=source {continue}
            n,ok:=named_number(b,value)
            if !ok {continue}
            if _,err:=append(&s.choices,serial.Choice{value.name,i64(n)});err!=nil {return false}
        }
        if first==len(s.choices) {continue}
        t:=&s.types[i]
        t.named,t.by_name=named.bits_of==""?.Values:.Bits,source.actions
        t.first,t.count=u32(first),u32(len(s.choices)-first)
    }
    return true
}

@(private="file")
source_decl :: proc(b:^Schema_Source,key:string) -> (pkg:^Package,file:^ast.File,value:^ast.Expr) {
    dot:=strings.last_index_byte(key,'.')
    if dot<0 {return}
    path:=key[:dot]
    if path not_in b.packages && strings.has_prefix(path,"mirai:") {
        extra:=new(Package)
        extra.path,extra.folder=path,project.path(b.g.engine_root,path[len("mirai:"):])
        if package_sources(b.g,extra,false) {b.packages[path]=extra}
    }
    pkg=b.packages[path]
    if pkg!=nil {file,value,_=type_decl(pkg,key[dot+1:])}
    return
}

@(private="file")
source_member_expr :: proc(b:^Schema_Source,pkg:^Package,file:^ast.File,expr:^ast.Expr,depth:int) ->
    (from:^Package,at:^ast.File,value:^ast.Expr,found,is_zero:bool) {
    if expr==nil || depth>serial.SCHEMA_MAX_DEPTH {return}
    sel,is_sel:=expr.derived.(^ast.Selector_Expr)
    if !is_sel {return}
    owner:=sel.expr
    if file==b.local.file && ident_name(owner)==b.local.name {owner=b.local.expr}
    owner_pkg,owner_file,owner_val:=source_decl(b,type_key(b.g,file,pkg,owner))
    if owner_val==nil {
        owner_zero:bool
        owner_pkg,owner_file,owner_val,found,owner_zero=source_member_expr(b,pkg,file,sel.expr,depth+1)
        if !found {return}
        if owner_zero {return owner_pkg,owner_file,nil,true,true}
    }
    for steps:=0;owner_val!=nil && steps<=serial.SCHEMA_MAX_DEPTH;steps+=1 {
        if p,paren:=owner_val.derived.(^ast.Paren_Expr);paren {owner_val=p.expr;continue}
        if _,is_id:=owner_val.derived.(^ast.Ident);is_id {
            owner_pkg,owner_file,owner_val=source_decl(b,type_key(b.g,owner_file,owner_pkg,owner_val))
            continue
        }
        if _,is_s:=owner_val.derived.(^ast.Selector_Expr);is_s {
            next_pkg,next_file,next_val:=source_decl(b,type_key(b.g,owner_file,owner_pkg,owner_val))
            if next_val!=nil {owner_pkg,owner_file,owner_val=next_pkg,next_file,next_val;continue}
        }
        break
    }
    if owner_val==nil {return}
    lit,is_lit:=owner_val.derived.(^ast.Comp_Lit)
    if !is_lit {return}
    field_name:=sel.field.name
    keyed:=false
    for elem in lit.elems {
        if pair,named:=elem.derived.(^ast.Field_Value);named {
            keyed=true
            if ident_name(pair.field)==field_name {return owner_pkg,owner_file,pair.value,true,false}
        }
    }
    struct_idx:=source_type(b,owner_pkg,owner_file,lit.type,depth+1)
    if struct_idx==serial.TYPE_NONE || b.schema.types[struct_idx].kind!=.Struct {return}
    fields:=serial.schema_fields(&b.schema,struct_idx)
    for field,i in fields {
        if field.name!=field_name {continue}
        if !keyed && i<len(lit.elems) {return owner_pkg,owner_file,lit.elems[i],true,false}
        return owner_pkg,owner_file,nil,true,true
    }
    return
}

@(private="file")
source_len :: proc(b:^Schema_Source,pkg:^Package,file:^ast.File,expr:^ast.Expr,depth:int) -> (count:int,ok:bool) {
    if expr==nil || depth>serial.SCHEMA_MAX_DEPTH {return 0,false}
    #partial switch e in expr.derived {
    case ^ast.Paren_Expr:
        return source_len(b,pkg,file,e.expr,depth+1)
    case ^ast.Basic_Lit:
        if e.tok.kind!=.String {return 0,false}
        text:=e.tok.text
        if len(text)>=2 && text[0]=='`' && text[len(text)-1]=='`' {return len(text)-2,true}
        unquoted,_,unquote_err:=strconv.unquote_string(text,context.temp_allocator)
        if unquote_err!=nil {return 0,false}
        return len(unquoted),true
    case ^ast.Enum_Type:
        return len(e.fields),true
    case ^ast.Distinct_Type:
        return source_len(b,pkg,file,e.type,depth+1)
    case ^ast.Array_Type:
        if n,int_ok:=source_integer(b,pkg,file,e.len,depth+1);int_ok {return n,true}
        if e.len!=nil {
            enum_type:=source_type(b,pkg,file,e.len,depth+1)
            if enum_type!=serial.TYPE_NONE && b.schema.types[enum_type].kind==.Enum {
                n:=0
                for choice,i in serial.schema_choices(&b.schema,enum_type) {
                    if choice.value!=i64(i) {return 0,false}
                    n=i+1
                }
                return n,true
            }
        }
    case ^ast.Comp_Lit:
        if e.type==nil {return 0,false}
        if arr,is_arr:=e.type.derived.(^ast.Array_Type);is_arr {
            if arr.len==nil {return 0,false}
            if u,is_u:=arr.len.derived.(^ast.Unary_Expr);is_u && u.op.text=="?" {
                next,highest:=0,0
                for elem in e.elems {
                    if pair,named:=elem.derived.(^ast.Field_Value);named {
                        if rng,is_rng:=pair.field.derived.(^ast.Binary_Expr);is_rng && (rng.op.text=="..<" || rng.op.text=="..=") {
                            hi:=source_integer(b,pkg,file,rng.right,depth+1) or_return
                            next=hi if rng.op.text=="..<" else hi+1
                        } else {
                            idx:=source_integer(b,pkg,file,pair.field,depth+1) or_return
                            if idx<0 {return 0,false}
                            next=idx+1
                        }
                    } else {
                        next+=1
                    }
                    highest=max(highest,next)
                }
                return highest,true
            }
            return source_len(b,pkg,file,e.type,depth+1)
        }
        return source_len(b,pkg,file,e.type,depth+1)
    case ^ast.Ident,^ast.Selector_Expr:
        from,at,v:=source_decl(b,type_key(b.g,file,pkg,expr))
        if v!=nil {return source_len(b,from,at,v,depth+1)}
        m_pkg,m_file,m_val,found,is_zero:=source_member_expr(b,pkg,file,expr,depth+1)
        if found && !is_zero {return source_len(b,m_pkg,m_file,m_val,depth+1)}
    }
    return 0,false
}

@(private="file")
source_integer :: proc(b:^Schema_Source,pkg:^Package,file:^ast.File,expr:^ast.Expr,depth:int) -> (number:int,ok:bool) {
    if expr==nil || depth>serial.SCHEMA_MAX_DEPTH {return 0,false}
    #partial switch e in expr.derived {
    case ^ast.Basic_Lit:
        if e.tok.kind==.Rune && len(e.tok.text)>=2 {
            r,_,tail,unquote_err:=strconv.unquote_char(e.tok.text[1:len(e.tok.text)-1],'\'')
            if unquote_err==nil && tail=="" {return int(r),true}
            return 0,false
        }
        return strconv.parse_int(e.tok.text)
    case ^ast.Paren_Expr: return source_integer(b,pkg,file,e.expr,depth+1)
    case ^ast.Unary_Expr:
        switch e.op.text {
        case "+": return source_integer(b,pkg,file,e.expr,depth+1)
        case "-": n:=source_integer(b,pkg,file,e.expr,depth+1) or_return;return -n,true
        case "~": n:=source_integer(b,pkg,file,e.expr,depth+1) or_return;return ~n,true
        }
    case ^ast.Call_Expr:
        if directive,config:=e.expr.derived.(^ast.Basic_Directive);config && directive.name=="config" && len(e.args)==2 {
            for define in b.defines {
                name,value,rest:=strings.partition(define,"=")
                if value!="" && name==ident_name(e.args[0]) {return strconv.parse_int(rest)}
            }
            return source_integer(b,pkg,file,e.args[1],depth+1)
        }
        op:=ident_name(e.expr)
        if op=="len" && len(e.args)==1 {return source_len(b,pkg,file,e.args[0],depth+1)}
        if (op=="min" || op=="max") && len(e.args)==2 {
            a:=source_integer(b,pkg,file,e.args[0],depth+1) or_return
            c:=source_integer(b,pkg,file,e.args[1],depth+1) or_return
            return min(a,c) if op=="min" else max(a,c),true
        }
        if len(e.args)==1 {
            cast_t:=source_type(b,pkg,file,e.expr,depth+1)
            if cast_t!=serial.TYPE_NONE && (b.schema.types[cast_t].kind==.Int || b.schema.types[cast_t].kind==.Uint) {
                return source_integer(b,pkg,file,e.args[0],depth+1)
            }
        }
    case ^ast.Binary_Expr:
        a:=source_integer(b,pkg,file,e.left,depth+1) or_return
        c:=source_integer(b,pkg,file,e.right,depth+1) or_return
        switch e.op.text {
        case "+": return a+c,true
        case "-": return a-c,true
        case "*": return a*c,true
        case "/": if c!=0 && !(a==min(int) && c==-1) {return a/c,true}
        case "%": if c!=0 && !(a==min(int) && c==-1) {return a%c,true}
        case "<<": if uint(c)<63 {return a<<uint(c),true}
        case ">>": if uint(c)<63 {return a>>uint(c),true}
        case "|": return a|c,true
        case "&": return a&c,true
        case "~": return a~c,true
        }
    case ^ast.Ident,^ast.Selector_Expr:
        from,at,v:=source_decl(b,type_key(b.g,file,pkg,expr))
        if v!=nil {return source_integer(b,from,at,v,depth+1)}
        m_pkg,m_file,m_val,found,is_zero:=source_member_expr(b,pkg,file,expr,depth+1)
        if found {
            if is_zero {return 0,true}
            return source_integer(b,m_pkg,m_file,m_val,depth+1)
        }
    }
    return 0,false
}

@(private="file")
source_named :: proc(b:^Schema_Source,key:string,depth:int) -> (i:serial.Type_Index) {
    if known,ok:=b.types[key];ok {return known}
    if depth>serial.SCHEMA_MAX_DEPTH {return serial.TYPE_NONE}
    b.types[key]=serial.TYPE_NONE
    defer b.types[key]=i
    if id:=source_builtin(key);id!=nil {
        index,added:=serial.schema_add_type_info(&b.schema,type_info_of(id))
        b.failed||=!added
        return index
    }
    pkg,file,value:=source_decl(b,key)
    if value==nil {return serial.TYPE_NONE}
    return source_type(b,pkg,file,value,depth+1,key[strings.last_index_byte(key,'.')+1:])
}

@(private="file")
source_type :: proc(b:^Schema_Source,pkg:^Package,file:^ast.File,expr:^ast.Expr,depth:int,
                    name:="") -> serial.Type_Index {
    if expr==nil || depth>serial.SCHEMA_MAX_DEPTH {return serial.TYPE_NONE}
    s:=&b.schema
    t:=serial.Type{name=name,align=1,elem=serial.TYPE_NONE}
    fields:=make([dynamic]serial.Field)
    choices:=make([dynamic]serial.Choice)
    #partial switch e in expr.derived {
    case ^ast.Ident:
        if id:=source_builtin(e.name);id!=nil {
            index,added:=serial.schema_add_type_info(s,type_info_of(id))
            b.failed||=!added
            return index
        }
        return source_named(b,type_key(b.g,file,pkg,expr),depth)
    case ^ast.Selector_Expr: return source_named(b,type_key(b.g,file,pkg,expr),depth)
    case ^ast.Paren_Expr: return source_type(b,pkg,file,e.expr,depth+1,name)
    case ^ast.Call_Expr:
        if type_key(b.g,file,pkg,e.expr)!="mirai:core.Record" {return serial.TYPE_NONE}
        return source_named(b,"mirai:core.Record",depth)
    case ^ast.Distinct_Type:
        base_type:=source_type(b,pkg,file,e.type,depth+1)
        if base_type==serial.TYPE_NONE {return serial.TYPE_NONE}
        t=s.types[base_type]
        if t.kind!=.Int && t.kind!=.Uint && t.kind!=.Float && t.kind!=.Array {return serial.TYPE_NONE}
        t.name,t.id=name,nil
    case ^ast.Struct_Type:
        if e.align!=nil || e.min_field_align!=nil || e.max_field_align!=nil || e.is_raw_union {return serial.TYPE_NONE}
        t.kind=.Struct
        if e.fields!=nil {
            for f in e.fields.list {
                child:=source_type(b,pkg,file,f.type,depth+1)
                if child==serial.TYPE_NONE {return serial.TYPE_NONE}
                tag,invalid:=serial.field_tag(strings.trim(f.tag.text,"`"))
                if invalid!="" || .Inline in tag.hints {return serial.TYPE_NONE}
                field_type:=s.types[child]
                alignment:=e.is_packed?1:int(field_type.align)
                t.align=max(t.align,u32(alignment))
                for n in f.names {
                    field:=tag
                    if field.name=="" {field.name=ident_name(n)}
                    field.type,field.offset=child,u32(mem.align_forward_int(int(t.size),alignment))
                    if field_type.id==quaternion128 {field.flags+={.Rotation}}
                    append(&fields,field)
                    t.size=field.offset+field_type.size
                    if t.size>serial.SCHEMA_MAX_SIZE {return serial.TYPE_NONE}
                }
            }
        }
        t.size=u32(mem.align_forward_int(int(t.size),int(t.align)))
    case ^ast.Array_Type:
        count,ok:=source_integer(b,pkg,file,e.len,0)
        if !ok && e.len!=nil {
            enum_type:=source_type(b,pkg,file,e.len,depth+1)
            if enum_type==serial.TYPE_NONE || s.types[enum_type].kind!=.Enum {return serial.TYPE_NONE}
            for choice,i in serial.schema_choices(s,enum_type) {
                if choice.value!=i64(i) {return serial.TYPE_NONE}
                count=i+1
            }
        }
        if count<=0 || count>serial.SCHEMA_MAX_SIZE {return serial.TYPE_NONE}
        t.kind,t.count=.Array,u32(count)
        t.elem=source_type(b,pkg,file,e.elem,depth+1)
        if t.elem==serial.TYPE_NONE {return serial.TYPE_NONE}
        elem:=s.types[t.elem]
        if elem.size==0 || u64(count)*u64(elem.size)>serial.SCHEMA_MAX_SIZE {return serial.TYPE_NONE}
        t.size,t.align=elem.size*t.count,elem.align
    case ^ast.Matrix_Type:
        rows,_:=source_integer(b,pkg,file,e.row_count,0)
        cols,_:=source_integer(b,pkg,file,e.column_count,0)
        if rows!=4 || cols!=4 || ident_name(e.elem)!="f32" {return serial.TYPE_NONE}
        i,added:=serial.schema_add(s,matrix[4,4]f32)
        b.failed||=!added
        return i
    case ^ast.Enum_Type:
        t.kind,t.size=.Enum,size_of(int)
        if e.base_type!=nil {
            base_type:=source_type(b,pkg,file,e.base_type,depth+1)
            if base_type==serial.TYPE_NONE {return serial.TYPE_NONE}
            t.size=s.types[base_type].size
        }
        t.align=t.size
        next:=0
        for member in e.fields {
            field:=member
            if pair,explicit:=member.derived.(^ast.Field_Value);explicit {
                ok:bool
                next,ok=source_integer(b,pkg,file,pair.value,0)
                if !ok {return serial.TYPE_NONE}
                field=pair.field
            }
            append(&choices,serial.Choice{ident_name(field),i64(next)})
            next+=1
        }
    case ^ast.Bit_Set_Type:
        t.kind,t.size=.Bit_Set,1
        if rng,ranged:=e.elem.derived.(^ast.Binary_Expr);ranged {
            if rng.op.text!="..=" && rng.op.text!="..<" {return serial.TYPE_NONE}
            lo,first:=source_integer(b,pkg,file,rng.left,depth+1)
            hi,last:=source_integer(b,pkg,file,rng.right,depth+1)
            if !first || !last || hi<lo {return serial.TYPE_NONE}
            width:=uint(hi)-uint(lo)
            if rng.op.text=="..=" {
                if width>=128 {return serial.TYPE_NONE}
                width+=1
            }
            if width==0 || width>128 {return serial.TYPE_NONE}
            for width>uint(8*t.size) {t.size*=2}
        } else {
            elem:=source_type(b,pkg,file,e.elem,depth+1)
            if elem==serial.TYPE_NONE || s.types[elem].kind!=.Enum {return serial.TYPE_NONE}
            values:=serial.schema_choices(s,elem)
            lower:=max(i64)
            for c in values {lower=min(lower,c.value)}
            for c in values {
                bit:=c.value-lower
                if bit<0 || bit>=128 {return serial.TYPE_NONE}
                for bit>=i64(8*t.size) {t.size*=2}
                append(&choices,serial.Choice{c.name,bit})
            }
        }
        if e.underlying!=nil {
            integer:=source_type(b,pkg,file,e.underlying,depth+1)
            if integer==serial.TYPE_NONE || s.types[integer].size<t.size {return serial.TYPE_NONE}
            t.size=s.types[integer].size
        }
        t.align=t.size
    case: return serial.TYPE_NONE
    }
    i,ok:=serial.schema_type_add(s,t,fields[:],choices[:])
    b.failed||=!ok
    return i
}

@(private="file")
source_builtin :: proc(name:string) -> typeid {
    switch name {
    case "bool": return bool
    case "b8": return b8
    case "b16": return b16
    case "b32": return b32
    case "b64": return b64
    case "i8": return i8
    case "u8": return u8
    case "i16": return i16
    case "u16": return u16
    case "i32": return i32
    case "u32": return u32
    case "i128": return i128
    case "u128": return u128
    case "i64": return i64
    case "u64": return u64
    case "int": return int
    case "uint": return uint
    case "f16": return f16
    case "f32": return f32
    case "f64": return f64
    case "quaternion128": return quaternion128
    case "mirai:std/base.Entity": return base.Entity
    case "mirai:std/base.Entity_Id": return base.Entity_Id
    case "mirai:std/base.Asset_Id": return base.Asset_Id
    }
    return nil
}

// A contextless maker may project fields from a constant through one local
// binding. Never execute code or fold a partial default.
@(private="file")
source_default :: proc(b:^Schema_Source,t:^Type,index:serial.Type_Index) -> bool {
    buffer:[512]u8
    constant,maker,_:=core.default_names(t.name,buffer[:])
    if constant=="" {return false}
    made:=constant not_in t.pkg.names
    if made && maker not_in t.pkg.names {return true}
    file,expr,found:=type_decl(t.pkg,maker if made else constant)
    if !found {return false}
    defer b.local={}
    if made {
        lit,ok:=expr.derived.(^ast.Proc_Lit)
        if !ok || lit.body==nil || lit.type.params!=nil && len(lit.type.params.list)>0 ||
           lit.type.calling_convention!=`"contextless"` {return false}
        block,is_block:=lit.body.derived.(^ast.Block_Stmt)
        if !is_block {return false}
        body:=block.stmts
        if len(body)==2 {
            d,bound:=body[0].derived.(^ast.Value_Decl)
            if !bound || len(d.names)!=1 || len(d.values)!=1 || d.type!=nil {return false}
            name:=ident_name(d.names[0])
            if name=="" || name in t.pkg.names {return false}
            _,_,value:=source_decl(b,type_key(b.g,file,t.pkg,d.values[0]))
            if value==nil {return false}
            if _,literal:=value.derived.(^ast.Comp_Lit);!literal {return false}
            b.local={file,name,d.values[0]}
            body=body[1:]
        }
        if len(body)!=1 {return false}
        result,returned:=body[0].derived.(^ast.Return_Stmt)
        if !returned || len(result.results)!=1 {return false}
        expr=result.results[0]
    }
    size:=int(b.schema.types[index].size)
    value,error:=make([]u8,size,context.temp_allocator)
    if error!=nil {b.failed=true;return false}
    if !source_value(b,t.pkg,file,expr,index,value,0) {return false}
    if !serial.schema_default_set(&b.schema,index,value) {b.failed=true;return false}
    return true
}

// Keep untyped constants at full precision until the field conversion. Integer
// division has different semantics and must not be folded as a float.
@(private="file")
source_number :: proc(b:^Schema_Source,pkg:^Package,file:^ast.File,expr:^ast.Expr,depth:int) ->
    (value:f64,floating,ok:bool) {
    if expr==nil || depth>serial.SCHEMA_MAX_DEPTH {return}
    #partial switch e in expr.derived {
    case ^ast.Basic_Lit:
        value,ok=strconv.parse_f64(e.tok.text)
        floating=e.tok.kind==.Float
    case ^ast.Paren_Expr: return source_number(b,pkg,file,e.expr,depth+1)
    case ^ast.Unary_Expr:
        if e.op.text=="+" {return source_number(b,pkg,file,e.expr,depth+1)}
        if e.op.text!="-" {return}
        value,floating,ok=source_number(b,pkg,file,e.expr,depth+1)
        value = -value
    case ^ast.Call_Expr:
        op:=ident_name(e.expr)
        if op=="len" && len(e.args)==1 {
            n,valid:=source_len(b,pkg,file,e.args[0],depth+1)
            return f64(n),false,valid
        }
        if len(e.args)==1 {
            cast_t:=source_type(b,pkg,file,e.expr,depth+1)
            if cast_t!=serial.TYPE_NONE {
                kind:=b.schema.types[cast_t].kind
                if kind==.Float || kind==.Int || kind==.Uint {
                    value,floating,ok=source_number(b,pkg,file,e.args[0],depth+1)
                    if kind==.Float {floating=true}
                    return
                }
            }
        }
    case ^ast.Binary_Expr:
        a,fa,first:=source_number(b,pkg,file,e.left,depth+1)
        if !first {return}
        c,fc,second:=source_number(b,pkg,file,e.right,depth+1)
        if !second {return}
        switch e.op.text {
        case "+": return a+c,fa || fc,true
        case "-": return a-c,fa || fc,true
        case "*": return a*c,fa || fc,true
        case "/": if (fa || fc) && c!=0 {return a/c,true,true}
        }
    case ^ast.Ident,^ast.Selector_Expr:
        key:=type_key(b.g,file,pkg,expr)
        switch key {
        case "core:math.PI": return math.PI,true,true
        case "core:math.TAU": return math.TAU,true,true
        case "core:math.RAD_PER_DEG": return math.RAD_PER_DEG,true,true
        case "core:math.DEG_PER_RAD": return math.DEG_PER_RAD,true,true
        }
        from,at,v:=source_decl(b,key)
        if v!=nil {return source_number(b,from,at,v,depth+1)}
        m_pkg,m_file,m_val,found,is_zero:=source_member_expr(b,pkg,file,expr,depth+1)
        if found {
            if is_zero {return 0,false,true}
            return source_number(b,m_pkg,m_file,m_val,depth+1)
        }
    }
    return
}

@(private="file")
source_value :: proc(b:^Schema_Source,pkg:^Package,file:^ast.File,expr:^ast.Expr,
                     index:serial.Type_Index,dst:[]u8,depth:int) -> bool {
    if expr==nil || depth>serial.SCHEMA_MAX_DEPTH {return false}
    s:=&b.schema
    t:=s.types[index]
    // Odin gives a scalar to every element of an array.
    if t.kind==.Array && t.id!=quaternion128 {
        #partial switch _ in expr.derived {
        case ^ast.Basic_Lit,^ast.Unary_Expr,^ast.Binary_Expr,^ast.Call_Expr:
            size:=s.types[t.elem].size
            first:=dst[:size]
            if !source_value(b,pkg,file,expr,t.elem,first,depth+1) {return false}
            for k in 1..<t.count {copy(dst[k*size:][:size],first)}
            return true
        }
    }
    #partial switch e in expr.derived {
    case ^ast.Paren_Expr:
        return source_value(b,pkg,file,e.expr,index,dst,depth+1)
    case ^ast.Ident,^ast.Selector_Expr:
        if t.kind==.Float {
            v,_,parsed:=source_number(b,pkg,file,expr,depth)
            return parsed && serial.value_set(s,index,dst,"",v)==.None
        }
        if name:=ident_name(expr);name=="true" || name=="false" {
            return serial.value_set(s,index,dst,"",name=="true")==.None
        }
        if sel,is_sel:=expr.derived.(^ast.Selector_Expr);is_sel && t.kind==.Enum {
            if source_type(b,pkg,file,sel.expr,depth+1)==index {
                return serial.value_set(s,index,dst,"",sel.field.name)==.None
            }
        }
        from,at,v:=source_decl(b,type_key(b.g,file,pkg,expr))
        if v!=nil {return source_value(b,from,at,v,index,dst,depth+1)}
        m_pkg,m_file,m_val,found,is_zero:=source_member_expr(b,pkg,file,expr,depth+1)
        if found {
            if is_zero {mem.zero_slice(dst);return true}
            return source_value(b,m_pkg,m_file,m_val,index,dst,depth+1)
        }
        return false
    case ^ast.Call_Expr:
        op:=ident_name(e.expr)
        if len(e.args)!=1 {return false}
        if op=="len" {
            n,valid:=source_len(b,pkg,file,e.args[0],depth+1)
            if !valid {return false}
            if t.kind==.Float {return serial.value_set(s,index,dst,"",f64(n))==.None}
            return serial.value_set(s,index,dst,"",i64(n))==.None
        }
        if op!="min" && op!="max" {
            if t.kind!=.Uint && t.kind!=.Int && t.kind!=.Float {return false}
            cast_t:=source_type(b,pkg,file,e.expr,depth+1)
            if cast_t==serial.TYPE_NONE {return false}
            cast_kind:=s.types[cast_t].kind
            if cast_kind!=.Uint && cast_kind!=.Int && cast_kind!=.Float {return false}
            return source_value(b,pkg,file,e.args[0],index,dst,depth+1)
        }
        if source_type(b,pkg,file,e.args[0],depth+1)!=index {return false}
        bits:=uint(t.size*8)
        if t.kind==.Uint && bits<=64 {
            return serial.value_set(s,index,dst,"",max(u64)>>(64-bits) if op=="max" else u64(0))==.None
        }
        if t.kind!=.Int || bits>64 {return false}
        bound:=max(i64)>>(64-bits)
        return serial.value_set(s,index,dst,"",bound if op=="max" else ~bound)==.None
    case ^ast.Implicit_Selector_Expr:
        return serial.value_set(s,index,dst,"",e.field.name)==.None
    case ^ast.Index_Expr:
        i,valid:=source_integer(b,pkg,file,e.index,depth+1)
        from,at,v:=source_decl(b,type_key(b.g,file,pkg,e.expr))
        if !valid || v==nil {return false}
        array,literal:=v.derived.(^ast.Comp_Lit)
        if !literal || i<0 || i>=len(array.elems) {return false}
        for elem in array.elems {if _,keyed:=elem.derived.(^ast.Field_Value);keyed {return false}}
        return source_value(b,from,at,array.elems[i],index,dst,depth+1)
    case ^ast.Comp_Lit:
        #partial switch t.kind {
        case .Struct:
            fields:=serial.schema_fields(s,index)
            for elem,n in e.elems {
                value:=elem
                field:^serial.Field
                if pair,named:=elem.derived.(^ast.Field_Value);named {
                    field=serial.schema_field(s,index,base.name_hash(ident_name(pair.field)))
                    if field==nil {return false}
                    value=pair.value
                } else {
                    if n>=len(fields) {return false}
                    field=&fields[n]
                }
                if .Transient in field.flags {continue}
                elem_dst:=dst[field.offset:][:s.types[field.type].size]
                mem.zero_slice(elem_dst)
                if !source_value(b,pkg,file,value,field.type,elem_dst,depth+1) {return false}
            }
            return true
        case .Array:
            elem_size:=s.types[t.elem].size
            next:=0
            for elem in e.elems {
                if pair,named:=elem.derived.(^ast.Field_Value);named {
                    if rng,is_rng:=pair.field.derived.(^ast.Binary_Expr);is_rng && (rng.op.text=="..<" || rng.op.text=="..=") {
                        lo,lo_ok:=source_integer(b,pkg,file,rng.left,depth+1)
                        hi,hi_ok:=source_integer(b,pkg,file,rng.right,depth+1)
                        if !lo_ok || !hi_ok {return false}
                        end:=hi if rng.op.text=="..<" else hi+1
                        if lo<0 || end<lo || end>int(t.count) {return false}
                        if lo<end {
                            first:=dst[u32(lo)*elem_size:][:elem_size]
                            mem.zero_slice(first)
                            if !source_value(b,pkg,file,pair.value,t.elem,first,depth+1) {return false}
                            for k in lo+1..<end {copy(dst[u32(k)*elem_size:][:elem_size],first)}
                        }
                        next=end
                        continue
                    }
                    idx,idx_ok:=source_integer(b,pkg,file,pair.field,depth+1)
                    if !idx_ok || idx<0 || idx>=int(t.count) {return false}
                    slot:=dst[u32(idx)*elem_size:][:elem_size]
                    mem.zero_slice(slot)
                    if !source_value(b,pkg,file,pair.value,t.elem,slot,depth+1) {return false}
                    next=idx+1
                    continue
                }
                if next<0 || next>=int(t.count) {return false}
                slot:=dst[u32(next)*elem_size:][:elem_size]
                mem.zero_slice(slot)
                if !source_value(b,pkg,file,elem,t.elem,slot,depth+1) {return false}
                next+=1
            }
            return true
        case .Bit_Set:
            choices:=serial.schema_choices(s,index)
            bits:[2]u64
            for elem in e.elems {
                name:string
                #partial switch item in elem.derived {
                case ^ast.Implicit_Selector_Expr: name=item.field.name
                case ^ast.Selector_Expr: name=item.field.name
                case: return false
                }
                matched:=false
                for choice in choices {
                    if choice.name!=name {continue}
                    if choice.value<0 || choice.value>=i64(t.size)*8 {return false}
                    bits[choice.value>>6]|=u64(1)<<uint(choice.value&63)
                    matched=true
                    break
                }
                if !matched {return false}
            }
            mem.copy(raw_data(dst),&bits,len(dst))
            return true
        case: return false
        }
    case ^ast.Basic_Lit,^ast.Unary_Expr,^ast.Binary_Expr:
        if t.kind==.Float {
            v,_,parsed:=source_number(b,pkg,file,expr,depth)
            return parsed && serial.value_set(s,index,dst,"",v)==.None
        }
        if t.id==quaternion128 {
            return source_value(b,pkg,file,expr,t.elem,dst[3*size_of(f32):],depth+1)
        }
        v,parsed:=source_integer(b,pkg,file,expr,depth)
        return parsed && serial.value_set(s,index,dst,"",i64(v))==.None
    }
    return false
}
