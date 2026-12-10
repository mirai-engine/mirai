package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "core:time/datetime"
import "core:time/timezone"
import ka "mirai:cook/kai"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:project"
import "mirai:std/base"
import "mirai:store"

KAI_USAGE :: "kai init [--reset] | kai status [--ignored] | kai diff [change] [path...] [--stat] | kai log [-n N] [--ops] | kai log --moves [bookmark] [-n N] | kai commit [-m text] [path...] [--offline] | kai commit --amend [change] -m text | kai commit --split <change> <path...> [-m text] | kai switch <change...> [-m text] | kai restore <change> [path...] | kai undo [N] [--to operation] | kai redo [N] | kai resolve [file] [--ours|--theirs|--pick field...|--mark] | kai resolve --all --ours|--theirs | kai bookmark [<name> [change]] [--delete name] | kai sandbox start|reset|stop | kai workspace add|remove <folder> | kai workspace only <path...>|--all|--drop-unused | kai workspace prune [--project P] [--store S]"
KAI_TEAM_USAGE :: "kai publish [bookmark] [-m text] [--org O [--access public|org|listed]] [--retry] | kai publish [bookmark] --revert <change> | kai pull [bookmark|person@device] | kai pull <org> <repository> [folder] [--only path,...] | kai lock [path...] [--force] | kai lock --release [path...] [--force] | kai mount [list] | kai mount add <path> <repository> [bookmark|person@device] | kai mount remove <path> | kai private <path> [--role R] [--members m1,m2] | kai public <path> | kai join <invite> | kai org new <name> [--server host:port#key] [--operator hex] | kai org list | kai org show <org> | kai org me [<name> <device>] | kai org member <org> <member> --role none|reader|writer|admin | kai org member <org> <member> --remove | kai org repo <org> add public|org|listed | kai org repo <org> access <repository> public|org|listed [--least R] | kai org repo <org> access <repository> <member> --role R | kai org repo <org> access <repository> <member> --remove | kai org repo <org> hold <repository> <path> [--least R] [<member>...] | kai org repo <org> hold <repository> <path> --remove | kai org repo <org> remove <repository> [--force] | kai org repo <org> obliterate <repository> <path> [--change <id>] [--including-tip] --confirm <repository> | kai org audit <org> [-n N] | kai org invite <org> [--role R] [--name person] | kai org invite <org> --drop <id> | kai org token <org> [new [--scope read,cache-read,cache-write] [--label text] [--days N] | drop <id>] | kai org cache <org> stats | kai org cache <org> policy writers|tokens-only | kai org cache <org> purge [--since <days>] | kai org web [<org|server>] | kai serve [options] [--store S]"

@(private="file")
Kai_Flag :: enum u8 {Reset,Stat,Ops,Moves,Amend,Offline,Ours,Theirs,Mark,All,Retry,Release,Force,Remove,Ignored,Including_Tip,Drop_Unused}

@(private="file")
KAI_FLAGS :: [Kai_Flag]string{.Reset="--reset",.Stat="--stat",.Ops="--ops",.Moves="--moves",.Amend="--amend",.Offline="--offline",.Ours="--ours",.Theirs="--theirs",.Mark="--mark",.All="--all",.Retry="--retry",.Release="--release",.Force="--force",.Remove="--remove",.Ignored="--ignored",.Including_Tip="--including-tip",.Drop_Unused="--drop-unused"}

// What the verbs of mirai kai take, besides --store and their positionals.
@(private="file")
Kai_Args :: struct {
    folder,message,change,org,role,least,access,server,operator,name,scope,label,to,drop,revert,confirm,members:string,
    limit,days,since:int,
    flags:bit_set[Kai_Flag],
    picks:[dynamic]string, // --pick, once per field
    only:[dynamic]string,  // --only, apart by commas or once each
    positionals:[dynamic]string,
}

// The options each verb takes; those of KAI_FLAGS take no value.
@(private="file")
KAI_OPTIONS :: [?][2]string{
    {"init","--project --reset"},{"status","--project --ignored"},{"diff","--project --stat"},{"log","--project -n --ops --moves"},
    {"commit","--project -m --amend --split --offline"},{"switch","--project -m"},{"restore","--project"},
    {"undo","--project --to"},{"redo","--project"},{"resolve","--project --ours --theirs --pick --mark --all"},
    {"bookmark","--project --delete"},{"sandbox","--project"},{"workspace","--project --all --drop-unused"},
    {"publish","--project -m --org --access --retry --revert"},{"pull","--project --only"},{"lock","--project --release --force"},{"mount","--project"},{"private","--project --role --members"},{"public","--project"},{"join",""},
    {"org me",""},{"org new","--server --operator"},{"org list",""},{"org show",""},{"org member","--role --remove"},
    {"org repo","--project --least --role --remove --force --change --including-tip --confirm"},{"org audit","-n"},{"org invite","--role --name --drop"},{"org token","--scope --label --days"},{"org cache","--since"},
}

// What a token holds when --scope and --days do not say.
TOKEN_SCOPE :: "read,cache-read"
TOKEN_DAYS :: 30

@(private="file")
kai_usage :: proc() -> int {
    command_usage("kai",os.stderr)
    return 2
}

@(private="file")
kai_args :: proc(verb:string,args:[]string,a:^Kai_Args) -> int {
    a^={folder=".",limit=20}
    a.positionals=make([dynamic]string,context.temp_allocator)
    a.picks=make([dynamic]string,context.temp_allocator)
    a.only=make([dynamic]string,context.temp_allocator)
    // An org's sub-verb comes first: each takes options of its own.
    command:=strings.concatenate({"kai ",verb},context.temp_allocator)
    if verb=="org" && len(args)>0 && positional(args[0]) {command=strings.concatenate({command," ",args[0]},context.temp_allocator)}
    allowed:=""
    known:=false
    for o in KAI_OPTIONS {
        if o[0]==command[len("kai "):] {allowed,known=o[1],true}
    }
    if !known {return kai_usage()}
    flags:=KAI_FLAGS
    next: for i:=0;i<len(args);i+=1 {
        arg:=args[i]
        if positional(arg) {
            append(&a.positionals,arg)
            continue
        }
        name:=arg
        if cut:=strings.index_byte(arg,'=');cut>0 {name=arg[:cut]}
        takes:=false
        for word in strings.fields(allowed,context.temp_allocator) {takes||=word==name}
        if !takes {return argument_unknown(command,arg)}
        for text,flag in flags {
            if name!=text {continue}
            if arg!=name {
                fmt.eprintfln("mirai %s: %s takes no value: give it alone",command,name)
                return 2
            }
            a.flags+={flag}
            continue next
        }
        value,_,ok:=option_value(args,&i,name)
        if !ok || value=="" {
            fmt.eprintfln("mirai %s: %s needs a value",command,name)
            return 2
        }
        switch name {
        case "--project": a.folder=value
        case "-m": a.message=value
        case "--split","--change": a.change=value
        case "--confirm": a.confirm=value
        case "--to": a.to=value
        case "--revert": a.revert=value
        case "--pick": append(&a.picks,value)
        case "--only":
            for path in strings.split(value,",",context.temp_allocator) {
                if path!="" {append(&a.only,path)}
            }
        case "--delete","--drop": a.drop=value
        case "-n":
            parsed:bool
            if a.limit,parsed=strconv.parse_int(value);!parsed || a.limit<1 {
                fmt.eprintfln("mirai %s: -n takes a number from 1",command)
                return 2
            }
        case "--days":
            parsed:bool
            if a.days,parsed=strconv.parse_int(value);!parsed || a.days<1 || a.days>authority.TOKEN_SECONDS_MAX/(24*3600) {
                fmt.eprintfln("mirai %s: --days takes a number from 1 to %d",command,authority.TOKEN_SECONDS_MAX/(24*3600))
                return 2
            }
        case "--org": a.org=value
        case "--role": a.role=value
        case "--least": a.least=value
        case "--access": a.access=value
        case "--server": a.server=value
        case "--operator": a.operator=value
        case "--name": a.name=value
        case "--scope": a.scope=value
        case "--label": a.label=value
        case "--since":
            parsed:bool
            if a.since,parsed=strconv.parse_int(value);!parsed || a.since<1 || a.since>36500 {
                fmt.eprintfln("mirai %s: --since takes a number of days from 1",command)
                return 2
            }
        case "--members": a.members=value
        }
    }
    return 0
}

// Whether what each verb and sub-verb was given fits it, checked before
// anything is opened: 2 and the usage when it does not.
@(private="file")
kai_refuse :: proc(verb:string,a:^Kai_Args) -> int {
    n:=len(a.positionals)
    sub:=n>0?a.positionals[0]:""
    f:=a.flags
    sides:=card(f&{.Ours,.Theirs})
    fits:bool
    switch verb {
    case "init","status": fits=n==0
    case "log": fits=.Moves in f?n<=1 && .Ops not_in f:n==0
    case "diff": fits=true
    case "undo","redo":
        steps,number:=strconv.parse_int(sub)
        fits=n==0 || (n==1 && number && steps>=1 && a.to=="")
    case "commit":
        switch {
        case .Amend in f: fits=n<=1 && a.message!="" && a.change=="" && .Offline not_in f
        case a.change!="": fits=n>=1 && .Offline not_in f
        case: fits=true
        }
    case "switch","restore": fits=n>=1
    case "resolve":
        ways:=sides+int(.Mark in f)+int(len(a.picks)>0)
        if .All in f {fits=n==0 && sides==1 && ways==1} else {fits=n<=1 && ways<=1 && (n==1 || ways==0)}
    case "bookmark": fits=a.drop!=""?n==0:n<=2
    case "sandbox": fits=n==1 && (sub=="start" || sub=="reset" || sub=="stop")
    case "workspace":
        plain:=f&{.All,.Drop_Unused}=={}
        fits=plain && ((n==2 && (sub=="add" || sub=="remove")) || (n==1 && sub=="prune"))
        if sub=="only" {fits=n>1?plain:card(f&{.All,.Drop_Unused})==1}
    case "publish":
        _,known:=ka.access_of(a.access)
        fits=n<=1 && (a.access=="" || (known && a.org!="")) && (a.revert=="" || (a.message=="" && a.org=="" && .Retry not_in f))
    case "pull": fits=n<=3 && (len(a.only)==0 || n>=2)
    case "lock": fits=.Release in f || n>0 || .Force not_in f
    case "private":
        _,known:=ka.role_of(a.role)
        fits=n==1 && (a.role=="" || known)
    case "public": fits=n==1
    case "mount": fits=n==0 || (sub=="list" && n==1) || (sub=="add" && (n==3 || n==4)) || (sub=="remove" && n==2)
    case "join": fits=n==1
    case "org":
        action:=n>2?a.positionals[2]:""
        switch sub {
        case "list": fits=n==1
        case "new","show","audit": fits=n==2
        case "me": fits=n==1 || n==3
        case "member":
            _,known:=ka.role_of(a.role)
            fits=n==3 && (.Remove in f)!=known && (a.role=="" || known)
        case "repo":
            // An access word says who the repository is for; a member takes a role in it, or gives it up.
            _,word:=ka.access_of(a.positionals[n-1])
            _,role:=ka.role_of(a.role)
            _,least:=ka.role_of(a.least)
            plain:=a.role=="" && a.least=="" && .Remove not_in f && (action=="remove" || .Force not_in f)
            switch action {
            case "remove": fits=n==4 && plain
            case "add": fits=n==4 && word && plain
            case "access": fits=n==5 && (word?a.role=="" && .Remove not_in f && (a.least=="" || least):a.least=="" && (.Remove in f)!=role && (a.role=="" || role))
            case "hold": fits=n>=5 && a.role=="" && (.Remove in f?n==5 && a.least=="":a.least=="" || least)
            case "obliterate": fits=n==5 && plain && a.confirm!=""
            }
            if action!="obliterate" && (a.change!="" || a.confirm!="" || .Including_Tip in f) {fits=false}
        case "invite":
            _,known:=ka.role_of(a.role!=""?a.role:"writer")
            fits=n==2 && known && (a.drop=="" || (a.role=="" && a.name==""))
        case "token":
            _,known:=ka.scopes_of(strings.split(a.scope!=""?a.scope:TOKEN_SCOPE,",",context.temp_allocator))
            fits=(n==3 && action=="new" && known) || ((n==2 || (n==4 && action=="drop")) && a.scope=="" && a.label=="" && a.days==0)
        case "cache":
            switch action {
            case "stats": fits=n==3 && a.since==0
            case "policy": fits=n==4 && a.since==0 && (a.positionals[3]=="writers" || a.positionals[3]=="tokens-only")
            case "purge": fits=n==3
            }
        }
    }
    if !fits {return kai_usage()}
    return 0
}

// mirai kai: the version control of a project with no editor, through
// cook/kai as the editor does, and the orgs it shares it with on their
// servers. A change is named by @ (the working copy), @- (its parent), a
// bookmark, a shared bookmark, a person@device head or a prefix of its id.
cmd_kai :: proc(_:string,args:[]string) -> int {
    if len(args)==0 {return kai_usage()}
    verb:=args[0]
    store_root,rest,store_ok:=store_take(args[1:])
    if !store_ok {fmt.eprintln("mirai kai: --store needs the folder of a store");return 2}
    if verb=="serve" {return kai_serve(store_root,rest)}
    if verb=="org" && len(rest)>0 && rest[0]=="web" {return kai_web(store_root,rest[1:])}
    a:Kai_Args
    if code:=kai_args(verb,rest,&a);code!=0 {return code}
    if code:=kai_refuse(verb,&a);code!=0 {return code}
    if store_root=="" {store_root=store.default_root(context.temp_allocator)}
    s,store_error:=store.open(store_root)
    if store_error!=.None {fmt.eprintfln("mirai kai: the store at %s does not open (%v): give another with --store",store_root,store_error);return 1}
    defer store.close(&s)
    t:remote.Team
    if e:=remote.team_open(&t,&s);e!=.None {return kai_why(verb,&t)}
    defer remote.team_close(&t)
    positionals:=a.positionals[:]
    switch verb {
    case "org": return kai_org(&t,&a)
    case "join":
        org,e:=remote.team_join(&t,positionals[0])
        if e!=.None {return kai_why(verb,&t)}
        o,_,_:=remote.team_org(&t,org)
        role,_:=authority.org_role(&o,t.identity.key)
        fmt.printfln("This machine is in org %s as %s: mirai kai pull %s <repository> takes a repository of it.",o.name,ka.role_text(role),o.name)
        return 0
    case "pull": if len(positionals)>=2 {return kai_clone(&t,positionals,a.only[:])}
    case "sandbox": return kai_sandbox(verb,&s,&a)
    case "workspace":
        if positionals[0]=="prune" {return kai_prune(&s)}
        if positionals[0]!="only" {return kai_sandbox(verb,&s,&a)}
    }
    root:=project.path_absolute(a.folder,context.temp_allocator)
    if !project_folder(root) && !ka.project_exists(root) {
        fmt.eprintfln("mirai kai: %s has no %s: give the folder of a project with --project",root,project.PROJECT_FILE)
        return 2
    }
    p:=new(ka.Project,context.temp_allocator)
    if verb=="init" {
        if ka.project_exists(root) {
            if e:=ka.project_open(p,root,&s);e!=.Other_Store || .Reset not_in a.flags {
                ka.project_close(p)
                fmt.eprintfln("mirai kai init: %s",e==.None?fmt.tprintf("%s is a workspace already",root):ka.open_why(root,e))
                return 1
            }
            if !ka.project_forget(root) {fmt.eprintfln("mirai kai init: the workspace of the other store at %s could not be removed",root);return 1}
        }
        if e:=ka.project_create(p,root,&s);e!=.None {
            at:=vcs.Workspace{root=root}
            return kai_failed("init",e,&at)
        }
        defer ka.project_close(p)
        fmt.printfln("%s is a Kai workspace: its files are change %s.",root,ka.change_text(working_change(p).id))
        return 0
    }
    if e:=ka.project_open(p,root,&s);e!=.None {
        fmt.eprintfln("mirai kai %s: %s",verb,ka.open_why(root,e))
        return 1
    }
    defer ka.project_close(p)
    switch verb {
    case "publish","pull","lock","mount","private","public","switch","restore","workspace": return kai_server(verb,p,&t,&a)
    case "diff": return kai_diff(p,&t,&a)
    case "resolve": return kai_resolve(p,&a)
    case "log": return kai_log(p,&t,&a)
    }
    w:=&p.workspace
    switch verb {
    case "status":
        ignored:=make([dynamic]vcs.Ignored,context.temp_allocator)
        st:vcs.Status
        e:vcs.Error
        if .Ignored in a.flags {e=vcs.workspace_ignored(w,&ignored)} else {st,e=vcs.workspace_status(w,context.temp_allocator)}
        if e!=.None {
            fmt.eprintfln("mirai kai status: %s",vcs.workspace_why(w,e))
            return 1
        }
        if .Ignored in a.flags {
            for x in ignored {
                fmt.printfln("  %s  %s",x.path,x.line>0?fmt.tprintf("%s line %d: %s",vcs.IGNORE_FILE,x.line,x.rule):x.rule)
            }
            return 0
        }
        c:=working_change(p)
        fmt.printfln("Working copy %s %s",ka.change_text(c.id),description_line(c.description))
        rows:=make([dynamic]ka.Changed,context.temp_allocator)
        if e:=ka.changes(w,st.revision,&rows);e!=.None {return kai_failed(verb,e,w)}
        changed_print(rows[:],"  ")
        if len(rows)==0 {fmt.println("  no changes")}
        if st.conflicts>0 {fmt.printfln("%s: mirai kai resolve lists and settles what is in conflict",conflicts_text(int(st.conflicts)))}
        SYNCS :: [ka.Workspace_Sync]string{
            .Unlinked="In no org: mirai kai publish --org <org> shares it.",.Unpublished="Nobody published main yet: mirai kai publish does.",.Synced="On main.",
            .Ahead="Ahead of main: mirai kai publish shares it.",.Behind="Behind main: mirai kai pull takes it.",.Diverged="Main moved and this has work of its own: mirai kai pull takes main, then publish.",
        }
        syncs:=SYNCS
        fmt.println(syncs[ka.project_sync_state(&s,&t,root).sync])
    case "commit":
        if .Amend in a.flags {
            target,ok:=change_find(p,&t,verb,len(positionals)==1?positionals[0]:"@")
            if !ok {return 1}
            revision,e:=ka.amend(p,&t,target,a.message)
            if e!=.None {return kai_why(verb,&t,e,w)}
            c,_:=vcs.change_get(w.repo.s,revision,context.temp_allocator)
            fmt.printfln("%s %s",ka.change_text(c.id),description_line(c.description))
            return 0
        }
        if a.change!="" {return kai_split(w,a.change,a.message,positionals)}
        revision,e:=ka.commit(p,&t,a.message,positionals,nil)
        if e!=.None {return kai_why(verb,&t,e,w)}
        c,_:=vcs.change_get(w.repo.s,revision,context.temp_allocator)
        fmt.println(ka.commit_text(p,&t,ka.change_text(c.id)))
        // The commit stands whatever the server does: it goes up now when it answers.
        if l,pending,any:=ka.backup_pending(w.repo.s,&t,w.root);any && .Offline not_in a.flags {
            x:Transfer
            transfer_start(&x,"backing up")
            published,be:=ka.backup(w.repo.s,&t,l,pending,&x.progress,within=ka.BACKUP_WAIT)
            transfer_stop(&x)
            #partial switch be {
            case .None: fmt.println(ka.backup_text(published))
            case .Invalid_Argument: fmt.printfln("Not backed up: %s.",t.why)
            case:
                fmt.printfln("Not backed up yet: %s. It goes up with the next commit or publish.",t.why)
            }
        }
    case "undo","redo":
        steps:=1
        if len(positionals)==1 {steps,_=strconv.parse_int(positionals[0])}
        done:ka.Undone
        e:vcs.Error
        if verb=="redo" {done,e=ka.redo(w,steps,nil)} else {done,e=ka.undo(w,&t,steps,a.to,nil)}
        if e!=.None {
            fmt.eprintfln("mirai kai %s: %s",verb,ka.undo_why(w,e,verb=="redo"))
            return 1
        }
        word:=verb=="redo"?"Redid":"Undid"
        if done.steps==1 {fmt.printfln("%s: %s.",word,done.last)} else {fmt.printfln("%s %d operations, down to: %s.",word,done.steps,done.last)}
        if done.published {fmt.println("A change this took back is published: the org's server still holds it, and mirai kai pull brings it again.")}
    case "bookmark":
        if a.drop!="" || len(positionals)>0 {
            name:=a.drop!=""?a.drop:positionals[0]
            target:vcs.Revision
            if a.drop!="" {
                if vcs.view_bookmark(&w.repo.view,name)==nil {fmt.eprintfln("mirai kai bookmark: the workspace has no bookmark %q: mirai kai bookmark lists them",name);return 1}
            } else {
                if !vcs.bookmark_name_valid(name) {fmt.eprintfln("mirai kai bookmark: %q is no bookmark name: letters, digits, - _ . and / of at most %d bytes",name,vcs.BOOKMARK_NAME_MAX);return 2}
                if _,e:=ka.snapshot(w);e!=.None {return kai_failed(verb,e,w)}
                ok:bool
                if target,ok=change_find(p,&t,verb,len(positionals)==2?positionals[1]:"@");!ok {return 1}
            }
            if e:=vcs.bookmark_set(&w.repo,name,target);e!=.None {return kai_failed(verb,e,w)}
        }
        for &b in w.repo.view.bookmarks {
            if value,resolved:=vcs.terms_resolved(&b.terms);resolved {
                c,_:=vcs.change_get(w.repo.s,value,context.temp_allocator)
                fmt.printfln("%s %s",b.name,ka.change_text(c.id))
            } else {
                fmt.printfln("%s (in conflict: %d sides)",b.name,len(b.terms.adds))
            }
        }
        list:=make([dynamic]ka.Shared_Bookmark,context.temp_allocator)
        if ka.bookmarks_shared(p,&t,&list)!=.None {return 0}
        for b in list {
            id:="(not here yet: mirai kai pull brings it)"
            if c,e:=vcs.change_get(w.repo.s,b.target,context.temp_allocator);e==.None && b.here {id=ka.change_text(c.id)}
            fmt.printfln("%s %s (%s)",b.name,id,b.by=={}?"shared":"backed up")
        }
    }
    return 0
}

// The change text names: false, with why said, when it names none.
@(private="file")
change_find :: proc(p:^ka.Project,t:^remote.Team,verb,text:string) -> (revision:vcs.Revision,ok:bool) {
    e:vcs.Error
    if revision,e=ka.revision_resolve(p,t,text);e!=.None {
        fmt.eprintfln("mirai kai %s: %s",verb,t.why)
        return
    }
    return revision,true
}

@(private="file")
changed_print :: proc(rows:[]ka.Changed,indent:string) {
    for x in rows {
        if x.mark=='R' {fmt.printfln("%sR %s -> %s",indent,x.from,x.path)} else {fmt.printfln("%s%c %s",indent,x.mark,x.path)}
    }
}

// mirai kai log: the visible changes as a graph, newest first, each with who
// wrote it and when in this machine's time; with --ops the operations, which
// undo --to takes.
@(private="file")
kai_log :: proc(p:^ka.Project,t:^remote.Team,a:^Kai_Args) -> int {
    w:=&p.workspace
    if _,e:=ka.snapshot(w);e!=.None {return kai_failed("log",e,w)}
    region,_:=timezone.region_load("local",context.temp_allocator)
    if .Moves in a.flags {
        list:=make([dynamic]ka.Move_View,context.temp_allocator)
        if l,linked:=remote.team_link_of(t,w.repo.id);linked {org_fresh(t,l.org,true)}
        if ka.moves(p,t,len(a.positionals)==1?a.positionals[0]:"",&list)!=.None {return kai_why("log",t)}
        words:=[authority.Move_Why]string{.Publish="published",.Create="made",.Revert="reverted",.Obliterate="obliterated"}
        for m in list[:min(len(list),a.limit)] {
            fmt.printfln("%s %s %s by %s %s%s %s",m.bookmark,m.change,words[m.why],m.by,ka.when_text(m.at,region),m.from!=""?fmt.tprintf(" (was %s)",m.from):"",m.description)
        }
        if len(list)==0 {fmt.println("no moves: nobody published yet")}
        return 0
    }
    if .Ops in a.flags {
        rows:=make([dynamic]vcs.Op_Row,context.temp_allocator)
        if e:=vcs.op_log(&w.repo,a.limit,&rows,context.temp_allocator);e!=.None {return kai_failed("log",e)}
        for row,i in rows {
            address:=row.address
            fmt.printfln("%s %s %s %s%s",i==0?"@":"o",ka.hex(address[:ka.CHANGE_TEXT/2]),ka.when_text(row.op.time,region),row.op.description,row.undone?" (undone: mirai kai redo does it again)":"")
        }
        return 0
    }
    rows:=make([dynamic]ka.Log_Row,context.temp_allocator)
    if e:=ka.log(w,t,a.limit,&rows);e!=.None {return kai_failed("log",e,w)}
    columns:=make([dynamic]vcs.Revision,context.temp_allocator)
    for row in rows {
        at,waited:=slice.linear_search(columns[:],row.revision)
        if !waited {
            at=len(columns)
            append(&columns,row.revision)
        }
        for _,k in columns {fmt.print(k==at?(row.working?"@ ":"o "):"| ")}
        fmt.printf("%s %s %s",ka.change_text(row.change.id),row.author,ka.when_text(row.change.written,region))
        for b in row.bookmarks {fmt.printf(" [%s]",b)}
        if row.conflicts>0 {fmt.printf(" (%d in conflict)",row.conflicts)}
        if len(row.change.coauthors)>0 {fmt.printf(" +%d authors",len(row.change.coauthors))}
        fmt.printfln(" %s",description_line(row.change.description))
        // The column goes on to the first parent; another parent takes one beside it, and a parent a column waits for already joins it.
        edge:=""
        ordered_remove(&columns,at)
        added:=0
        for parent in row.parents {
            if slice.contains(columns[:],parent) {
                if added==0 {edge="|/"}
                continue
            }
            inject_at(&columns,at+added,parent)
            added+=1
            if added>1 {edge="|\\"}
        }
        if edge!="" {
            for _ in 0..<at {fmt.print("| ")}
            fmt.println(edge)
        }
    }
    return 0
}

// mirai kai resolve: the conflicts of the working copy and, of an asset, its
// fields; a file takes a side whole, theirs field by field, or is settled as
// it was edited.
@(private="file")
kai_resolve :: proc(p:^ka.Project,a:^Kai_Args) -> int {
    ask:=ka.Resolve{theirs=a.picks[:],mark=.Mark in a.flags,all=.All in a.flags}
    if .Ours in a.flags {ask.whole=.Ours}
    if .Theirs in a.flags {ask.whole=.Theirs}
    if len(a.positionals)==1 {ask.file=lock_path(p,a.positionals[0])}
    list:=make([dynamic]ka.Conflict_View,context.temp_allocator)
    why:string
    resolved,e:=ka.resolve(&p.workspace,p.driver.types,ask,&list,&why)
    left:=len(list)==0?"no file is in conflict now":conflicts_text(len(list))
    switch {
    case e!=.None: return kai_said("kai resolve",e,why)
    case ask.all: fmt.printfln("%d files resolved as %s; %s.",resolved,ask.whole==.Ours?"ours":"theirs",left)
    case resolved>0: fmt.printfln("%s is resolved; %s.",ask.file,left)
    case len(list)==0: fmt.println("No conflicts in the working copy.")
    }
    if resolved>0 || ask.all {return 0}
    for c in list {
        fmt.printfln("%s%s",c.path,c.asset?fmt.tprintf(" (asset, %d fields)",len(c.fields)):" (resolves whole: --ours, --theirs, or edit it and --mark)")
        for f in c.fields {
            switch f.kind {
            case .Value: fmt.printfln("  %s\n    ours:   %s\n    theirs: %s",f.path,f.ours,f.theirs)
            case .Removed: fmt.printfln("  %s %s\n    ours %s it, theirs %s it",f.path,f.name,f.ours_has?"keeps":"removed",f.theirs_has?"keeps":"removed")
            case .Table: fmt.printfln("  %s\n    both changed the table %s, which takes one side whole",f.path,f.table)
            }
        }
    }
    return 0
}

// mirai kai publish, pull, lock, switch and restore: what may ask the org's
// server of a workspace.
@(private="file")
kai_server :: proc(verb:string,p:^ka.Project,t:^remote.Team,a:^Kai_Args) -> int {
    w:=&p.workspace
    positionals:=a.positionals[:]
    x:Transfer
    switch verb {
    case "publish":
        if a.revert!="" {
            name:=len(positionals)==1?positionals[0]:vcs.BOOKMARK_DEFAULT
            place,found:=change_find(p,t,verb,a.revert)
            if !found {return 1}
            _,published,e:=ka.revert(p,t,name,place)
            if e!=.None {return kai_why(verb,t)}
            fmt.println(ka.revert_text(name,a.revert,published))
            return 0
        }
        options:=ka.Publish_Options{name=len(positionals)==1?positionals[0]:"",closing=a.message,retry=.Retry in a.flags}
        options.access,_=ka.access_of(a.access)
        if a.org!="" {
            e:vcs.Error
            if options.org,e=ka.org_find(t,a.org);e!=.None {return kai_why(verb,t)}
            options.join=true
        }
        transfer_start(&x,"publishing")
        revision,published,e:=ka.publish(p,t,options,nil,&x.progress)
        transfer_stop(&x)
        if e!=.None {return kai_why(verb,t,e,w)}
        c,_:=vcs.change_get(w.repo.s,revision,context.temp_allocator)
        fmt.println(ka.publish_text(ka.change_text(c.id),options.name!=""?options.name:vcs.BOOKMARK_DEFAULT,published))
    case "pull":
        name:=len(positionals)==1?positionals[0]:vcs.BOOKMARK_DEFAULT
        transfer_start(&x,"pulling")
        pulled,e:=ka.pull(p,t,len(positionals)==1?positionals[0]:"",nil,&x.progress)
        transfer_stop(&x)
        if e!=.None {return kai_why(verb,t,e,w)}
        if pulled.offline {fmt.printfln("The org's server does not answer: this is %s as the last pull brought it.",name)}
        c,_:=vcs.change_get(w.repo.s,pulled.revision,context.temp_allocator)
        switch {
        case pulled.up_to_date: fmt.printfln("The working copy holds %s already.",name)
        case pulled.conflicts>0: fmt.printfln("Working copy %s takes %s; %s: mirai kai resolve lists and settles what is in conflict.",ka.change_text(c.id),name,conflicts_text(int(pulled.conflicts)))
        case: fmt.printfln("Working copy %s takes %s.",ka.change_text(c.id),name)
        }
    case "switch":
        parents:=make([dynamic]vcs.Revision,context.temp_allocator)
        for text in positionals {
            r,ok:=change_find(p,t,verb,text)
            if !ok {return 1}
            append(&parents,r)
        }
        transfer_start(&x,"bringing files")
        revision,e:=ka.switch_to(p,t,parents[:],a.message,nil,&x.progress)
        transfer_stop(&x)
        if e!=.None {return kai_why(verb,t,e,w)}
        c,_:=vcs.change_get(w.repo.s,revision,context.temp_allocator)
        totals,_:=vcs.tree_totals(w.repo.s,c.tree)
        fmt.printf("Working copy %s, a new change on %s",ka.change_text(c.id),len(parents)==1?positionals[0]:fmt.tprintf("the merge of %d changes",len(parents)))
        if totals.conflicts>0 {fmt.printfln("; %s: mirai kai resolve lists and settles what is in conflict.",conflicts_text(int(totals.conflicts)))} else {fmt.println(".")}
    case "restore":
        from,ok:=change_find(p,t,verb,positionals[0])
        if !ok {return 1}
        paths:=make([dynamic]string,context.temp_allocator)
        for text in positionals[1:] {append(&paths,lock_path(p,text))}
        transfer_start(&x,"bringing files")
        e:=ka.files_ensure(p,t,from,&x.progress)
        transfer_stop(&x)
        if e!=.None {return kai_why(verb,t,e,w)}
        changed:=make([dynamic]string,context.temp_allocator)
        refused:string
        if e:=ka.restore(w,from,paths[:],&changed,&refused);e!=.None {return kai_said("kai restore",e,refused,w)}
        fmt.printfln("%d files written as %s has them.",len(changed),positionals[0])
    case "lock":
        paths:=make([dynamic]string,context.temp_allocator)
        for text in positionals {append(&paths,lock_path(p,text))}
        if .Release in a.flags {
            released,e:=ka.unlock(p,t,paths[:],.Force in a.flags)
            if e!=.None {return kai_why(verb,t)}
            fmt.printfln("%d locks released.",released)
            return 0
        }
        for path in paths {
            if _,e:=ka.lock(p,t,path,.Force in a.flags);e!=.None {return kai_why(verb,t)}
            fmt.printfln("You hold %s: nobody else publishes it until your publish of it releases it, or mirai kai lock --release.",path)
        }
        if len(paths)>0 {return 0}
        list:=make([dynamic]ka.Lock_View,context.temp_allocator)
        if ka.locks(p,t,&list)!=.None {return kai_why(verb,t)}
        for l in list {fmt.printfln("%s %s%s%s",l.path,l.rule?"rule: ":"",l.holder,l.mine?" (you)":"")}
        if len(list)==0 {fmt.println("no locks")}
    case "private":
        path:=lock_path(p,positionals[0])
        l,e:=ka.project_of(p,t)
        if e!=.None {return kai_why(verb,t,e,w)}
        members:=make([dynamic]vcs.Key,context.temp_allocator)
        if a.members!="" {
            for text in strings.split(a.members,",",context.temp_allocator) {
                m,me:=ka.member_find(t,l.org,strings.trim_space(text))
                if me!=.None {return kai_why(verb,t)}
                append(&members,m.key)
            }
        }
        least,_:=ka.role_of(a.role)
        repo,pe:=ka.private(p,t,path,least,members[:])
        if pe!=.None {return kai_why(verb,t,pe,w)}
        who:=a.role!=""?fmt.tprintf("the org's %ss and up",a.role):"the org's admins"
        if len(members)>0 {who=fmt.tprintf("%s, and %s",who,a.members)}
        fmt.printfln("%s is repository %s now, which %s read, and you: a commit or a publish sends it with the project.",path,repo.name,who)
    case "public":
        path:=lock_path(p,positionals[0])
        if e:=ka.public(p,t,path);e!=.None {return kai_why(verb,t,e,w)}
        fmt.printfln("%s is the project's own again: whoever reads the project reads it from the next publish.",path)
    case "workspace":
        if .Drop_Unused in a.flags {
            dropped,e:=ka.only_drop(p,t)
            if e!=.None {return kai_why(verb,t,e,w)}
            fmt.printfln("%d files the list leaves out left the disk; their entries stay.",dropped)
            return 0
        }
        paths:=make([dynamic]string,context.temp_allocator)
        for text in positionals[1:] {append(&paths,lock_path(p,text))}
        transfer_start(&x,"bringing files")
        written,e:=ka.only_set(p,t,paths[:],&x.progress)
        transfer_stop(&x)
        if e!=.None {return kai_why(verb,t,e,w)}
        if len(paths)==0 {
            fmt.printfln("The workspace holds every file: %d came to disk.",written)
        } else {
            fmt.printfln("The workspace holds %s and the manifest: %d files came to disk; mirai kai workspace only --drop-unused takes off the rest.",strings.join(paths[:],", ",context.temp_allocator),written)
        }
    case "mount":
        switch len(positionals)>0?positionals[0]:"list" {
        case "add":
            path:=lock_path(p,positionals[1])
            transfer_start(&x,"bringing files")
            revision,e:=ka.mount_add(p,t,path,positionals[2],len(positionals)==4?positionals[3]:"")
            transfer_stop(&x)
            if e!=.None {return kai_why(verb,t,e,w)}
            c,_:=vcs.change_get(w.repo.s,revision,context.temp_allocator)
            fmt.printfln("%s is repository %s now, pinned by working copy %s: a commit pins what you change in it.",path,positionals[2],ka.change_text(c.id))
        case "remove":
            path:=lock_path(p,positionals[1])
            if e:=ka.mount_remove(p,t,path);e!=.None {return kai_why(verb,t,e,w)}
            fmt.printfln("%s mounts nothing now: its files are gone from the working copy.",path)
        case "list":
            list:=make([dynamic]ka.Mount_View,context.temp_allocator)
            if e:=ka.mounts(p,t,&list);e!=.None {return kai_why(verb,t,e,w)}
            for m in list {
                fmt.printfln("%s%s %s at %s%s",m.path,m.file?" (file)":"",m.repo,m.change,m.absent?", absent: this device does not read it or its files did not come":"")
            }
            if len(list)==0 {fmt.println("no mounts")}
        }
    }
    for path in w.left {fmt.printfln("%s was permanently removed by admin: it is left off the disk.",path)}
    return 0
}

// mirai kai diff: what a change did to its files, the working copy's when
// none is named: the lines of a text, the rows and fields of an asset, the
// sizes of anything else; --stat counts them only. The first argument is the
// change when it names one, else a path like the rest: a file or a folder of
// the project, or one the change touched.
@(private="file")
kai_diff :: proc(p:^ka.Project,t:^remote.Team,a:^Kai_Args) -> int {
    w:=&p.workspace
    if _,e:=ka.snapshot(w);e!=.None {return kai_failed("diff",e,w)}
    target:=vcs.repo_working(&w.repo)
    paths:=a.positionals[:]
    if len(paths)>0 {
        if r,e:=ka.revision_resolve(p,t,paths[0]);e==.None {target,paths=r,paths[1:]}
    }
    rows:=make([dynamic]ka.Changed,context.temp_allocator)
    if e:=ka.changes(w,target,&rows);e!=.None {return kai_failed("diff",e,w)}
    picks:=make([]string,len(paths),context.temp_allocator)
    for text,i in paths {
        picks[i]=lock_path(p,text)
        named:=vcs.path_valid(picks[i]) && os.exists(project.path(w.root,picks[i],allocator=context.temp_allocator))
        for x in rows {named||=vcs.path_under(x.path,picks[i])}
        if !named {
            if i>0 || len(paths)<len(a.positionals) {
                fmt.eprintfln("mirai kai diff: %q names no file or folder the project holds or the change touched: give a path from the project's folder",text)
            } else {
                fmt.eprintfln("mirai kai diff: %q names no change, and no file or folder the project holds or the change touched: give @, @-, a bookmark, at least %d digits of a change id, or a path from the project's folder",text,ka.CHANGE_TEXT_MIN)
            }
            return 1
        }
    }
    c,_:=vcs.change_get(w.repo.s,target,context.temp_allocator)
    if .Stat not_in a.flags {
        // The bytes of a change this machine never stood on come first, when its org's server answers.
        ka.files_ensure(p,t,target)
        for parent in c.parents {ka.files_ensure(p,t,parent)}
    }
    marks:=ka.DETAIL_MARKS
    for x in rows {
        picked:=len(picks)==0
        for path in picks {picked||=vcs.path_under(x.path,path)}
        if !picked {continue}
        d:ka.File_Detail
        e:=x.mark=='R'?vcs.Error.Invalid_Argument:ka.file_detail(w,target,x.path,&d)
        counts:=""
        #partial switch e {
        case .None:
            switch d.kind {
            case .Text: counts=fmt.tprintf(" +%d -%d",d.added,d.removed)
            case .Asset: counts=fmt.tprintf(" +%d -%d ~%d",d.added,d.removed,d.changed)
            case .Binary,.Oversized: counts=fmt.tprintf(" %d -> %d bytes",d.before,d.after)
            }
        case .Missing: counts=" (its bytes are on the org's server, which does not answer)"
        }
        if x.mark=='R' {fmt.printfln("R %s -> %s",x.from,x.path)} else {fmt.printfln("%c %s%s",x.mark,x.path,counts)}
        if .Stat in a.flags || e!=.None {continue}
        for row in d.rows {
            if row.kind==.Fold {fmt.printfln("  ... %d lines",row.skipped)} else {fmt.printfln("  %s %s",marks[row.kind],row.text)}
        }
        if d.cut>0 {fmt.printfln("  ... %d more rows",d.cut)}
    }
    return 0
}

// The path of a project's file or folder as Kai names it: relative to the
// project's root, with forward slashes.
@(private="file")
lock_path :: proc(p:^ka.Project,text:string) -> string {
    path,_:=strings.replace_all(text,"\\","/",context.temp_allocator)
    root,_:=strings.replace_all(p.workspace.root,"\\","/",context.temp_allocator)
    if strings.has_prefix(path,root) && len(path)>len(root) && path[len(root)]=='/' {path=path[len(root)+1:]}
    for strings.has_prefix(path,"./") {path=path[2:]}
    return strings.trim_right(path,"/")
}

// What a push or a pull moves: a line that redraws while it runs when stdout
// is a terminal, and a summary when it ends having moved something.
@(private="file")
Transfer :: struct {
    progress:remote.Progress,
    what:string,
    started:time.Tick,
    stop:sync.Sema,
    live:^thread.Thread,
}

TRANSFER_EVERY :: 250*time.Millisecond

@(private="file")
transfer_start :: proc(x:^Transfer,what:string) {
    x.what,x.started=what,time.tick_now()
    if !os.is_tty(os.stdout) {return}
    x.live=thread.create_and_start_with_poly_data(x,proc(x:^Transfer) {
        defer vcs.thread_end()
        for !sync.sema_wait_with_timeout(&x.stop,TRANSFER_EVERY) {
            chunks,bytes,total:=sync.atomic_load(&x.progress.chunks),sync.atomic_load(&x.progress.bytes),sync.atomic_load(&x.progress.total)
            seconds:=time.duration_seconds(time.tick_since(x.started))
            fmt.printf("\r%s: %.1f MB, %d/%d chunks, %.1f MB/s   ",x.what,f64(bytes)/MB,chunks,total,f64(bytes)/MB/max(seconds,1e-3))
        }
    })
}

@(private="file")
MB :: f64(1<<20)

@(private="file")
transfer_stop :: proc(x:^Transfer) {
    if x.live!=nil {
        sync.sema_post(&x.stop)
        thread.join(x.live)
        thread.destroy(x.live)
        fmt.print("\r",strings.repeat(" ",72,context.temp_allocator),"\r",sep="")
    }
    seconds:=time.duration_seconds(time.tick_since(x.started))
    bytes:=sync.atomic_load(&x.progress.bytes)
    if bytes==0 {return}
    fmt.printfln("moved %.1f MB in %.2f s (%.1f MB/s), %d chunks",f64(bytes)/MB,seconds,f64(bytes)/MB/max(seconds,1e-3),sync.atomic_load(&x.progress.chunks))
}

// mirai kai sandbox start|reset|stop and workspace add|remove: a project's
// working copy taken back in place, and sibling workspaces of its repository.
@(private="file")
kai_sandbox :: proc(verb:string,s:^store.Store,a:^Kai_Args) -> int {
    root:=project.path_absolute(a.folder,context.temp_allocator)
    sub:=a.positionals[0]
    command:=fmt.tprintf("kai %s %s",verb,sub)
    why:string
    if verb=="workspace" {
        folder:=project.path_absolute(a.positionals[1],context.temp_allocator)
        if sub=="remove" {
            kept,e:=ka.project_workspace_remove(folder,s,&why)
            if e!=.None {return kai_said(command,e,why)}
            if kept=={} {
                fmt.printfln("%s is no workspace any more; it had no edit. Its files stay: delete the folder when done.",folder)
            } else {
                c,_:=vcs.change_get(s,kept,context.temp_allocator)
                fmt.printfln("%s is no workspace any more; its edits stay in change %s. Its files stay: delete the folder when done.",folder,ka.change_text(c.id))
            }
            return 0
        }
        p:=new(ka.Project,context.temp_allocator)
        if e:=ka.project_workspace_add(p,folder,s,root,&why);e!=.None {return kai_said(command,e,why)}
        defer ka.project_close(p)
        c,_:=vcs.change_get(s,vcs.repo_working(&p.workspace.repo),context.temp_allocator)
        fmt.printfln("%s is another workspace of %s's repository, on change %s: its files were cloned where the file system clones. mirai kai workspace remove %s takes it out.",folder,root,ka.change_text(c.id),folder)
        return 0
    }
    switch sub {
    case "start":
        if e:=ka.sandbox_enter(root,s,&why);e!=.None {return kai_said(command,e,why)}
        fmt.printfln("%s is in a sandbox: mirai kai sandbox reset takes it back to now, stop does and ends it.",root)
    case "reset","stop":
        changed,e:=ka.sandbox_leave(root,s,sub=="reset",&why)
        if e!=.None {return kai_said(command,e,why)}
        fmt.printfln("%s is back where its sandbox began: %d files written again%s.",root,len(changed),sub=="reset"?"; the sandbox goes on":"")
    }
    return 0
}

@(private="file")
kai_said :: proc(command:string,e:vcs.Error,why:string,w:^vcs.Workspace=nil) -> int {
    fmt.eprintfln("mirai %s: %s",command,why!=""?why:vcs.workspace_why(w,e))
    return 1
}

// mirai kai org: this machine's names and its orgs on their servers (members,
// repositories, invites and tokens), through kai/remote as the editor does.
@(private="file")
kai_org :: proc(t:^remote.Team,a:^Kai_Args) -> int {
    positionals:=a.positionals[:]
    switch positionals[0] {
    case "me":
        if len(positionals)==3 {
            if remote.team_profile_set(t,positionals[1],positionals[2])!=.None {return kai_why("org me",t)}
        }
        if t.name=="" {fmt.println("This machine has no names yet: mirai kai org me <your name> <this machine> gives them.")} else {fmt.printfln("This machine is %s's %s.",t.name,t.device)}
    case "token": return kai_token(t,a)
    case "cache": return kai_cache(t,a)
    case "invite":
        org,oe:=ka.org_find(t,positionals[1])
        if oe!=.None {return kai_why("org invite",t)}
        if a.drop!="" {
            org_fresh(t,org,false)
            _,server,_:=remote.team_org(t,org)
            hash,he:=ka.pending_find(t,org,a.drop,false)
            if he!=.None {return kai_why("org invite",t)}
            se:remote.Session
            if remote.team_connect(t,org,&se)!=.None {return kai_why("org invite",t)}
            defer remote.session_close(&se)
            if e:=remote.invite_drop(&se,org,hash);e!=.None {
                remote.team_said(t,&se,e)
                return kai_why("org invite",t)
            }
            remote.team_org_refresh(t,&se,org,server)
            fmt.println("The invite no longer admits anyone.")
            return 0
        }
        role,_:=ka.role_of(a.role!=""?a.role:"writer")
        text,e:=remote.team_invite(t,org,role,a.name)
        if e!=.None {return kai_why("org invite",t)}
        fmt.println(text)
        fmt.eprintfln("One device joins with it, once, within %d hours: mirai kai join <the text above>.",remote.INVITE_SECONDS/3600)
    case "list":
        for id in remote.team_org_ids(t) {
            v:ka.Org_View
            if ka.org_view(t,id,&v)!=.None {continue}
            hex:[32]u8
            fmt.printfln("%s %s on %s (%s, %d members, %d repositories)",vcs.org_ref_name(id,&hex)[:8],v.name,v.server,v.role,len(v.members),len(v.repos))
        }
    case "new":
        server:=a.server!=""?a.server:vcs.default_server()
        if server=="" {
            fmt.eprintln("mirai kai org new: name the org's server with --server host:port#key, as mirai kai serve prints it, or set MIRAI_KAI_SERVER")
            return 2
        }
        if _,_,valid:=vcs.server_parse(server);!valid {
            fmt.eprintfln("mirai kai org new: %q is no server name: host:port#key, as mirai kai serve prints it",server)
            return 2
        }
        operator:[32]u8
        if a.operator!="" && !vcs.hex_parse(a.operator,operator[:]) {
            fmt.eprintln("mirai kai org new: --operator takes the 64 hex digits mirai kai serve prints after operator:")
            return 2
        }
        id,e:=remote.team_org_create(t,server,positionals[1],operator)
        if e!=.None {return kai_why("org new",t)}
        hex:[32]u8
        fmt.printfln("Org %s (%s) on %s: mirai kai publish --org %s shares a project with it, mirai kai org invite %s brings in a device.",positionals[1],vcs.org_ref_name(id,&hex)[:8],remote.server_host(server),positionals[1],positionals[1])
    case "show":
        id,oe:=ka.org_find(t,positionals[1])
        if oe!=.None {return kai_why("org show",t)}
        org_fresh(t,id,true)
        v:ka.Org_View
        if ka.org_view(t,id,&v)!=.None {return kai_why("org show",t)}
        fmt.printfln("%s on %s; you are %s",v.name,v.server,v.role!=""?v.role:"no member")
        for m in v.members {
            key:=m.key
            fmt.printfln("  %s %s@%s %s%s",ka.hex(key[:4]),m.name,m.device,ka.role_text(m.role),m.you?", this machine":"")
        }
        for r in v.repos {
            main:=r.main
            switch r.main_state {
            case .Unpublished: main="not published"
            case .Coming: main="published (its history is not here yet)"
            case .Here:
            }
            id:=r.id
            least:=r.least!=.None?fmt.tprintf(" from %s",ka.role_text(r.least)):""
            fmt.printfln("  repository %s %s (%s%s; you are %s), main %s%s",ka.hex(id[:4]),r.name,ka.access_text(r.access),least,ka.role_text(r.role),main,r.linked?", a workspace here":"")
            for m in r.roles {fmt.printfln("    %s@%s %s",m.name,m.device,ka.role_text(m.role))}
        }
        for i in v.invites {
            hash:=i.hash
            fmt.printfln("  invite %s %s for %s, %s",ka.hex(hash[:4]),ka.role_text(i.role),i.name!=""?i.name:"anyone",expiry_text(i.expires))
        }
        for x in v.tokens {
            hash:=x.hash
            fmt.printfln("  token %s %s, %s, %s",ka.hex(hash[:4]),x.label!=""?x.label:"(no label)",scopes_text(x.scopes),expiry_text(x.expires))
        }
    case "audit":
        id,oe:=ka.org_find(t,positionals[1])
        if oe!=.None {return kai_why("org audit",t)}
        org_fresh(t,id,false)
        list:=make([dynamic]ka.Audit_View,context.temp_allocator)
        if ka.audit(t,id,a.limit,&list)!=.None {return kai_why("org audit",t)}
        region,_:=timezone.region_load("local",context.temp_allocator)
        for x in list {fmt.printfln("%s %s%s: %s",ka.when_text(x.at,region),x.by,x.repository!=""?fmt.tprintf(" in %s",x.repository):"",x.what)}
    case "repo":
        id,oe:=ka.org_find(t,positionals[1])
        if oe!=.None {return kai_why("org repo",t)}
        if positionals[2]=="add" {
            root:=project.path_absolute(a.folder,context.temp_allocator)
            p:=new(ka.Project,context.temp_allocator)
            if e:=ka.project_open(p,root,t.store);e!=.None {
                fmt.eprintfln("mirai kai org repo: %s",ka.open_why(root,e))
                return 1
            }
            defer ka.project_close(p)
            access,_:=ka.access_of(positionals[3])
            if _,e:=ka.project_join(p,t,id,access);e!=.None {return kai_why("org repo",t)}
            fmt.printfln("%s is a repository of the org (%s): mirai kai publish moves main for it.",ka.project_title(root),positionals[3])
            return 0
        }
        org_fresh(t,id,false)
        repo,re:=ka.repo_find(t,id,positionals[3])
        if re==.None && positionals[2]=="access" {
            change:ka.Access_Change
            if access,word:=ka.access_of(positionals[4]);word {
                change.access=access
                if least,given:=ka.role_of(a.least);given {change.least=least}
                if ka.repo_access_set(t,id,repo.id,change)!=.None {return kai_why("org repo",t)}
                from:=a.least!="" && a.least!="none"?fmt.tprintf(", from its %ss up",a.least):""
                fmt.printfln("%s is for %s%s.",repo.name,access==.Listed?"the members it lists":access==.Public?"the org, and anyone reads it":"the org",from)
                return 0
            }
            m,me:=ka.member_find(t,id,positionals[4])
            if me!=.None {return kai_why("org repo",t)}
            change.member=m.key
            if role,given:=ka.role_of(a.role);given {change.role=role}
            if ka.repo_access_set(t,id,repo.id,change)!=.None {return kai_why("org repo",t)}
            if .Remove in a.flags {
                fmt.printfln("%s@%s is in %s what the org makes it.",m.name,m.device,repo.name)
            } else {
                fmt.printfln("%s@%s is %s in %s.",m.name,m.device,a.role,repo.name)
            }
            return 0
        }
        if re==.None && positionals[2]=="hold" {
            path,_:=strings.replace_all(positionals[4],"\\","/",context.temp_allocator)
            path=strings.trim(path,"/")
            members:=make([dynamic]vcs.Key,context.temp_allocator)
            names:=make([dynamic]string,context.temp_allocator)
            for text in positionals[5:] {
                m,me:=ka.member_find(t,id,text)
                if me!=.None {return kai_why("org repo",t)}
                append(&members,m.key)
                append(&names,fmt.tprintf("%s@%s",m.name,m.device))
            }
            least,_:=ka.role_of(a.least)
            if ka.rule_set(t,id,repo.id,path,least,members[:],.Remove in a.flags)!=.None {return kai_why("org repo",t)}
            if .Remove in a.flags {
                fmt.printfln("%s of %s has no rule now.",path,repo.name)
                return 0
            }
            if least!=.None {inject_at(&names,0,fmt.tprintf("its %ss and up",a.least))}
            fmt.printfln("In %s, %s changes by %s alone, through every publish, until an admin removes the rule (--remove).",repo.name,path,len(names)>0?strings.join(names[:],", ",context.temp_allocator):"nobody")
            return 0
        }
        if re==.None && positionals[2]=="obliterate" {
            if a.confirm!=positionals[3] && a.confirm!=repo.name {
                fmt.eprintfln("mirai kai org repo: --confirm takes the repository's name (%s): what this removes nobody gets back",repo.name)
                return 2
            }
            path,_:=strings.replace_all(positionals[4],"\\","/",context.temp_allocator)
            path=strings.trim(path,"/")
            done,e:=ka.obliterate(t,id,repo.id,path,{a.change,.Including_Tip in a.flags})
            if e!=.None {return kai_why("org repo",t)}
            if done.tip!={} {fmt.printfln("main went forward to a change without %s.",path)}
            if done.objects==0 {
                fmt.printfln("%s was removed from %s for good already.",path,repo.name)
                return 0
            }
            fmt.printfln("%d %s of %s left %s for good: the server dropped %s, and each member's machine drops %s at its next pull.",done.objects,done.objects==1?"version":"versions",path,repo.name,done.objects==1?"it":"them",done.objects==1?"it":"them")
            return 0
        }
        if re!=.None || remote.team_repo_remove(t,id,repo.id,.Force in a.flags)!=.None {return kai_why("org repo",t)}
        fmt.printfln("%s is no repository of the org any more; its workspaces keep their files and history.",positionals[3])
    case "member":
        id,oe:=ka.org_find(t,positionals[1])
        if oe!=.None {return kai_why("org member",t)}
        org_fresh(t,id,false)
        m,me:=ka.member_find(t,id,positionals[2])
        if me!=.None {return kai_why("org member",t)}
        if .Remove in a.flags {
            if remote.team_member_remove(t,id,m.key)!=.None {return kai_why("org member",t)}
            fmt.printfln("%s@%s is no member of the org any more.",m.name,m.device)
            return 0
        }
        m.role,_=ka.role_of(a.role)
        if remote.team_member_set(t,id,m)!=.None {return kai_why("org member",t)}
        fmt.printfln("%s@%s is %s of the org.",m.name,m.device,ka.role_text(m.role))
    }
    return 0
}

@(private="file")
conflicts_text :: proc(n:int) -> string {
    return n==1?"1 file is in conflict":fmt.tprintf("%d files are in conflict",n)
}

// mirai kai org token <org> [new|drop]: what lets a build machine or a tool
// read the org or its cache with no device of its own; alone it lists them.
// A token's secret is said once, when it is made.
@(private="file")
kai_token :: proc(t:^remote.Team,a:^Kai_Args) -> int {
    positionals:=a.positionals[1:]
    command:="org token"
    id,oe:=ka.org_find(t,positionals[0])
    if oe!=.None {return kai_why(command,t)}
    switch len(positionals)>1?positionals[1]:"" {
    case "new":
        scopes,_:=ka.scopes_of(strings.split(a.scope!=""?a.scope:TOKEN_SCOPE,",",context.temp_allocator))
        days:=a.days!=0?a.days:TOKEN_DAYS
        _,server,_:=remote.team_org(t,id)
        se:remote.Session
        if remote.team_connect(t,id,&se)!=.None {return kai_why(command,t)}
        defer remote.session_close(&se)
        secret,e:=remote.token_make(&se,id,scopes,a.label,u32(days*24*3600))
        if e!=.None {
            remote.team_said(t,&se,e)
            return kai_why(command,t)
        }
        remote.team_org_refresh(t,&se,id,server)
        fmt.println(remote.invite_text(server,id,secret,remote.TOKEN_MARK))
        fmt.eprintfln("A token of %s for %d days: it is shown this once, so keep it where its user reads it.",scopes_text(scopes),days)
    case "":
        org_fresh(t,id,false)
        v:ka.Org_View
        if ka.org_view(t,id,&v)!=.None {return kai_why(command,t)}
        for x in v.tokens {
            hash:=x.hash
            fmt.printfln("%s %s, %s, %s",ka.hex(hash[:4]),x.label!=""?x.label:"(no label)",scopes_text(x.scopes),expiry_text(x.expires))
        }
        if len(v.tokens)==0 {fmt.println("no tokens")}
    case "drop":
        org_fresh(t,id,false)
        _,server,_:=remote.team_org(t,id)
        hash,he:=ka.pending_find(t,id,positionals[2],true)
        if he!=.None {return kai_why(command,t)}
        se:remote.Session
        if remote.team_connect(t,id,&se)!=.None {return kai_why(command,t)}
        defer remote.session_close(&se)
        if e:=remote.token_drop(&se,id,hash);e!=.None {
            remote.team_said(t,&se,e)
            return kai_why(command,t)
        }
        remote.team_org_refresh(t,&se,id,server)
        fmt.println("The token no longer opens anything.")
    }
    return 0
}

// mirai kai org cache: what the org's cache holds, who writes it and
// forgetting what it was given.
@(private="file")
kai_cache :: proc(t:^remote.Team,a:^Kai_Args) -> int {
    command:="org cache"
    id,oe:=ka.org_find(t,a.positionals[1])
    if oe!=.None {return kai_why(command,t)}
    se:remote.Session
    if remote.team_connect(t,id,&se)!=.None {return kai_why(command,t)}
    defer remote.session_close(&se)
    e:vcs.Error
    switch a.positionals[2] {
    case "stats":
        stats:remote.Cache_Stats
        if stats,e=remote.cache_stats(&se,id);e==.None {
            fmt.printfln("%d outputs, %s",stats.entries,base.bytes_text(i64(stats.bytes)))
        }
    case "policy":
        policy:=a.positionals[3]=="writers"?authority.Cache_Policy.Writers:.Tokens_Only
        if e=remote.cache_policy(&se,id,policy);e==.None {
            fmt.println(policy==.Writers?"The org's writers and the tokens that say so write its cache.":"Only the tokens that say so write the org's cache.")
        }
    case "purge":
        since:i64
        if a.since>0 {since=time.now()._nsec-i64(a.since)*24*i64(time.Hour)}
        removed:int
        if removed,e=remote.cache_purge(&se,id,since);e==.None {fmt.printfln("%d outputs forgotten.",removed)}
    }
    if e!=.None {
        remote.team_said(t,&se,e)
        return kai_why(command,t)
    }
    return 0
}

@(private="file")
scopes_text :: proc(scopes:authority.Scopes) -> string {
    return strings.join(ka.scopes_words(scopes),",",context.temp_allocator)
}

@(private="file")
expiry_text :: proc(expires:i64) -> string {
    if expires==0 {return "never expires"}
    left:=time.duration_hours(time.Duration(expires-time.now()._nsec))
    if left<=0 {return "expired"}
    if left<48 {return fmt.tprintf("%.0f hours left",left)}
    return fmt.tprintf("%.0f days left",left/24)
}

// Reads org from its server, with the refs of its repositories when refs is
// set: what is shown after it is what the server holds now. When the server
// does not answer it says so, and what it said last is shown.
@(private="file")
org_fresh :: proc(t:^remote.Team,id:vcs.Org_Id,refs:bool) {
    _,server,e:=remote.team_org(t,id)
    if e!=.None {return}
    se:remote.Session
    if remote.team_connect(t,id,&se)!=.None {
        fmt.eprintfln("%s; this is what it said last.",t.why)
        return
    }
    defer remote.session_close(&se)
    o,oe:=remote.team_org_refresh(t,&se,id,server)
    if oe!=.None || !refs {return}
    for r in o.repos {remote.team_refs_sync(t,&se,id,r.id)}
}

// mirai kai pull <org> <repository> [folder]: a repository of an org into a
// new workspace on main, in folder or in one of the repository's name here.
@(private="file")
kai_clone :: proc(t:^remote.Team,positionals:[]string,only:[]string) -> int {
    org,oe:=ka.org_find(t,positionals[0])
    if oe!=.None {return kai_why("pull",t)}
    org_fresh(t,org,false)
    repo,re:=ka.repo_find(t,org,positionals[1])
    if re!=.None {return kai_why("pull",t)}
    o,_,_:=remote.team_org(t,org)
    root:=project.path_absolute(len(positionals)==3?positionals[2]:repo.name,context.temp_allocator)
    x:Transfer
    transfer_start(&x,"pulling")
    _,e:=ka.project_clone_folder(t.store,t,root,org,repo.id,nil,&x.progress,only=only)
    transfer_stop(&x)
    if e!=.None {return kai_why("pull",t)}
    fmt.printfln("%s holds %s of %s's repository %s%s.",root,vcs.BOOKMARK_DEFAULT,o.name,positionals[1],len(only)>0?", the files of the paths it was given alone: mirai kai workspace only takes more":"")
    return 0
}

// Splits change by paths: the first keeps them.
@(private="file")
kai_split :: proc(w:^vcs.Workspace,change,message:string,paths:[]string) -> int {
    description:Maybe(string)
    if message!="" {description=message}
    refused:string
    first,second,e:=ka.split(w,change,paths,description,&refused)
    if e==.Invalid_Argument && refused!="" {fmt.eprintfln("mirai kai commit: %s",refused);return 1}
    if e!=.None {return kai_failed("commit",e,w)}
    a,_:=vcs.change_get(w.repo.s,first,context.temp_allocator)
    b,_:=vcs.change_get(w.repo.s,second,context.temp_allocator)
    fmt.printfln("%s %s keeps %d paths; %s holds the rest.",ka.change_text(a.id),description_line(a.description),len(paths),ka.change_text(b.id))
    return 0
}

// Prunes the operation log of every repository of the store and sweeps it.
@(private="file")
kai_prune :: proc(s:^store.Store) -> int {
    result,pe:=ka.prune(s,time.now()._nsec)
    if pe!=.None {return kai_failed("workspace prune",pe)}
    if result.busy {
        fmt.println("Another process writes the store: the sweep runs again later.")
        return 0
    }
    fmt.printfln("Operations older than %d days pruned from every repository of %s; the sweep freed %d bytes. Undo does not go past this prune.",vcs.OP_RETENTION/i64(24*time.Hour),s.root,result.bytes)
    return 0
}

@(private="file")
kai_failed :: proc(verb:string,e:vcs.Error,w:^vcs.Workspace=nil) -> int {
    fmt.eprintfln("mirai kai %s: %s",verb,vcs.workspace_why(w,e))
    return 1
}

@(private="file")
kai_why :: proc(verb:string,t:^remote.Team,e:=vcs.Error.None,w:^vcs.Workspace=nil) -> int {
    fmt.eprintfln("mirai kai %s: %s",verb,t.why!=""?t.why:e!=.None?vcs.workspace_why(w,e):"it failed")
    return 1
}

@(private="file")
project_folder :: proc(root:string) -> bool {
    return os.is_file(project.path(root,project.PROJECT_FILE,allocator=context.temp_allocator))
}

@(private="file")
working_change :: proc(p:^ka.Project) -> vcs.Change {
    c,_:=vcs.change_get(p.workspace.repo.s,vcs.repo_working(&p.workspace.repo),context.temp_allocator)
    return c
}

@(private="file")
description_line :: proc(text:string) -> string {
    if text=="" {return "(no description)"}
    line:=text
    if cut:=strings.index_byte(line,'\n');cut>=0 {line=line[:cut]}
    return line
}
