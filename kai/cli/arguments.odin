package cli

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/client"
import "mirai:kai/hub"

USAGE ::
    "kai status [--ignored] | " +
    "kai diff [commit] [path...] [--stat] | " +
    "kai log [path] [-n N] | " +
    "kai log --ops [-n N] | " +
    "kai log --published [branch] [-n N] | " +
    "kai commit [-m text] [path...] [--offline] | " +
    "kai commit --amend [-m text] [--offline] | " +
    "kai commit --amend <commit> -m text [--offline] | " +
    "kai commit --split <commit> <path...> [-m text] [--offline] | " +
    "kai branch [<name> [--in <folder> | --close | --remove | --protect | --unprotect]] | " +
    "kai branch <name>@team --remove [--force] | " +
    "kai branch <name>@team --protect|--unprotect | " +
    "kai switch <branch|commit> | " +
    "kai merge <branch|commit> | " +
    "kai restore <commit> [path...] | " +
    "kai revert <commit> | " +
    "kai drop <commit> [--offline] | " +
    "kai undo [N] [--to operation] | " +
    "kai redo [N] | " +
    "kai resolve [file] [--ours|--theirs|--pick field...|--mark] | " +
    "kai resolve --all --ours|--theirs | " +
    "kai pull [branch|person@device] | " +
    "kai publish [-m text] [--team <team> [--access public|team|listed]] [--retry] | " +
    "kai lock [path...] [--force] | " +
    "kai lock --release [path...] [--force] | " +
    "kai heads [--retire <id>|all] | " +
    "kai wip-push | " +
    "kai wip-pull <person@device> | " +
    "kai watch [--once] | " +
    "kai artifacts [list [commit]] [--platform P] [--label L] | " +
    "kai artifacts record <commit> <file> --platform P [--label L] [--keep N] [--keep-days N] | " +
    "kai artifacts drop <commit> --platform P [--label L] | " +
    "kai status|diff|log|commit|branch|publish|pull|heads|wip-push|wip-pull|watch|artifacts|clean|server-stats ... --json | " +
    "kai <command> ... [--project P] [--store S]"
USAGE_SETUP ::
    "kai init [--reset] | " +
    "kai clone <team> <repository> [folder] [--only path,...] [--token T] | " +
    "kai only <path...>|--all|--drop-unused | " +
    "kai join <invite> | " +
    "kai team me [<name> <device>] | " +
    "kai team new <name> [--server host:port#key] [--operator hex] | " +
    "kai team list | " +
    "kai team show <team>"
USAGE_ADMIN ::
    "kai team member <team> <member> --role none|reader|writer|admin | " +
    "kai team member <team> <member> --remove | " +
    "kai team invite <team> [--role R] [--name person] | " +
    "kai team invite <team> remove <id> | " +
    "kai team repo <team> add public|team|listed | " +
    "kai team repo <team> access <repository> public|team|listed [--least R] [--force] | " +
    "kai team repo <team> access <repository> <member> --role R | " +
    "kai team repo <team> access <repository> <member> --remove | " +
    "kai team repo <team> protect <repository> <path> [--least R] [<member>...] | " +
    "kai team repo <team> protect <repository> <path> --remove | " +
    "kai team repo <team> remove <repository> | " +
    "kai team repo <team> obliterate <repository> <path> [--commit <id>] [--including-tip] --confirm <repository> | " +
    "kai team audit <team> [-n N] | " +
    "kai team token <team> [new [--read-only | --scope read,cache-read,cache-write] [--label text] [--days N] | remove <id>] | " +
    "kai team cache <team> stats | " +
    "kai team cache <team> policy writers|tokens-only | " +
    "kai team cache <team> purge [--since <days>] | " +
    "kai clean [--cache-max <bytes>] | " +
    "kai server-stats <team> | " +
    "kai serve [options] [--store S]"

@(private)
Flag :: enum u8 {Reset,Stat,Ops,Published,Amend,Offline,Ours,Theirs,Mark,All,Retry,Release,Force,Remove,Ignored,Including_Tip,Drop_Unused,Close,Protect,Unprotect,Read_Only,Once,Json}

@(private)
FLAGS :: [Flag]string{.Reset="--reset",.Stat="--stat",.Ops="--ops",.Published="--published",.Amend="--amend",.Offline="--offline",.Ours="--ours",.Theirs="--theirs",.Mark="--mark",.All="--all",.Retry="--retry",.Release="--release",.Force="--force",.Remove="--remove",.Ignored="--ignored",.Including_Tip="--including-tip",.Drop_Unused="--drop-unused",.Close="--close",.Protect="--protect",.Unprotect="--unprotect",.Read_Only="--read-only",.Once="--once",.Json="--json"}

// What the commands take, besides --store and their positionals.
@(private)
Args :: struct {
    host:client.Host, // of the program these commands run in (Setup)
    folder,message,commit,team,role,least,access,server,operator,name,scope,label,to,within,confirm,token,platform,retire:string,
    limit,days,since,keep,keep_days:int,
    cache_max:i64,
    flags:bit_set[Flag],
    picks:[dynamic]string, // --pick, once per field
    only:[dynamic]string,  // --only, apart by commas or once each
    positionals:[dynamic]string,
}

// The options each verb takes; those of FLAGS take no value.
@(private)
OPTIONS :: [?][2]string{
    {"init","--project --reset"},{"status","--project --ignored --json"},{"diff","--project --stat --json"},{"log","--project -n --ops --published --json"},
    {"commit","--project -m --amend --split --offline --json"},{"switch","--project"},{"merge","--project"},{"revert","--project"},{"drop","--project --offline"},{"restore","--project"},
    {"undo","--project --to"},{"redo","--project"},{"resolve","--project --ours --theirs --pick --mark --all"},
    {"branch","--project --in --close --remove --force --protect --unprotect --json"},{"only","--project --all --drop-unused"},
    {"clean","--cache-max --json"},{"publish","--project -m --team --access --retry --json"},{"clone","--only --token"},{"pull","--project --json"},{"lock","--project --release --force"},{"join",""},
    {"heads","--project --retire --json"},{"wip-push","--project --json"},{"wip-pull","--project --json"},{"watch","--project --once --json"},{"artifacts","--project --platform --label --keep --keep-days --json"},{"server-stats","--json"},
    {"team me",""},{"team new","--server --operator"},{"team list",""},{"team show",""},
    {"team member","--role --remove"},
    {"team repo","--project --least --role --remove --force --commit --including-tip --confirm"},{"team audit","-n"},{"team invite","--role --name"},{"team token","--scope --read-only --label --days"},{"team cache","--since"},
}

// What a token holds when --scope and --days do not say.
TOKEN_SCOPE :: "read,cache-read"
TOKEN_DAYS :: 30

// Prints the forms of verb, one a line; those of every command when it is none.
usage :: proc(out:^os.File,verb:="") {
    if verb=="serve" {
        fmt.fprintfln(out,"Usage: %s",hub.SERVE_USAGE)
        return
    }
    of_verb:=0
    for only in ([?]bool{true,false}) {
        first:=true
        for forms in ([?]string{USAGE,USAGE_SETUP,USAGE_ADMIN}) {
            rest:=forms
            for form in strings.split_iterator(&rest," | kai ") {
                text:=strings.trim_prefix(form,"kai ")
                if only && (verb=="" || !strings.has_prefix(text,verb) || (len(text)>len(verb) && text[len(verb)]!=' ')) {continue}
                fmt.fprintfln(out,"%s %s %s",first?"Usage:":"      ",vcs.PROGRAM,text)
                first=false
                of_verb+=1
            }
        }
        if of_verb>0 {return}
    }
}

@(private)
help_asked :: proc(args:[]string) -> bool {
    for arg in args {
        if arg=="--" {return false}
        if arg=="--help" || arg=="-h" {return true}
    }
    return false
}

@(private)
usage_refuse :: proc() -> int {
    usage(os.stderr)
    return 2
}

// Whether an argument is given by position: one that starts with '-' is an
// option its command knows or an error, never a name or a path.
positional :: proc(arg:string) -> bool {return !strings.has_prefix(arg,"-")}

// The value after args[index^], advancing the index past it; false at their end.
option_next :: proc(args:[]string,index:^int) -> (value:string,ok:bool) {
    if index^+1>=len(args) {return "",false}
    index^+=1
    return args[index^],true
}

// The value of `--name value` or `--name=value` at args[index^]; advances the index past it.
option_value :: proc(args:[]string,index:^int,name:string) -> (value:string,matched,ok:bool) {
    argument:=args[index^]
    if argument==name {
        value,ok=option_next(args,index)
        return value,true,ok
    }
    if strings.has_prefix(argument,name) && len(argument)>len(name) && argument[len(name)]=='=' {return argument[len(name)+1:],true,true}
    return "",false,false
}

// Takes --store <folder> out of args: the store a command works with,
// absolute; "": the machine's. ok is false when it names no folder.
store_take :: proc(args:[]string) -> (store_root:string,rest:[]string,ok:bool) {
    list:=make([dynamic]string)
    for i:=0;i<len(args);i+=1 {
        if args[i]!="--store" {append(&list,args[i]);continue}
        if i+1>=len(args) || args[i+1]=="" || !positional(args[i+1]) {return "",nil,false}
        i+=1
        store_root=strings.clone(client.path_absolute(args[i]))
    }
    return store_root,list[:],true
}

// Refuses an argument command does not take, with the usage: 2, the exit code of misuse.
@(private)
argument_unknown :: proc(command,arg:string) -> int {
    fmt.eprintfln("%s %s: '%s' is not an option of %s; a name or path that starts with '-' goes as ./%s",vcs.PROGRAM,command,arg,command,arg)
    return usage_refuse()
}

@(private)
args_read :: proc(verb:string,args:[]string,a:^Args) -> int {
    a^={folder=".",limit=20,cache_max=client.CACHE_MAX}
    a.positionals=make([dynamic]string,context.temp_allocator)
    a.picks=make([dynamic]string,context.temp_allocator)
    a.only=make([dynamic]string,context.temp_allocator)
    // A team's sub-verb comes first: each takes options of its own.
    command:=verb
    if verb=="team" && len(args)>0 && positional(args[0]) {command=strings.concatenate({command," ",args[0]},context.temp_allocator)}
    allowed:=""
    known:=false
    for o in OPTIONS {
        if o[0]==command {allowed,known=o[1],true}
    }
    if !known {return usage_refuse()}
    flags:=FLAGS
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
                fmt.eprintfln(vcs.PROGRAM+" %s: %s takes no value: give it alone",command,name)
                return 2
            }
            a.flags+={flag}
            continue next
        }
        value,_,ok:=option_value(args,&i,name)
        if !ok || value=="" {
            fmt.eprintfln(vcs.PROGRAM+" %s: %s needs a value",command,name)
            return 2
        }
        switch name {
        case "--project": a.folder=value
        case "-m": a.message=value
        case "--split","--commit": a.commit=value
        case "--confirm": a.confirm=value
        case "--to": a.to=value
        case "--in": a.within=value
        case "--pick": append(&a.picks,value)
        case "--only":
            for path in strings.split(value,",",context.temp_allocator) {
                if path!="" {append(&a.only,path)}
            }
        case "-n":
            parsed:bool
            if a.limit,parsed=strconv.parse_int(value);!parsed || a.limit<1 {
                fmt.eprintfln(vcs.PROGRAM+" %s: -n takes a number from 1",command)
                return 2
            }
        case "--days":
            parsed:bool
            if a.days,parsed=strconv.parse_int(value);!parsed || a.days<1 || a.days>authority.TOKEN_SECONDS_MAX/(24*3600) {
                fmt.eprintfln(vcs.PROGRAM+" %s: --days takes a number from 1 to %d",command,authority.TOKEN_SECONDS_MAX/(24*3600))
                return 2
            }
        case "--team": a.team=value
        case "--role": a.role=value
        case "--least": a.least=value
        case "--access": a.access=value
        case "--server": a.server=value
        case "--operator": a.operator=value
        case "--name": a.name=value
        case "--scope": a.scope=value
        case "--label": a.label=value
        case "--token": a.token=value
        case "--platform": a.platform=value
        case "--retire": a.retire=value
        case "--cache-max":
            parsed:bool
            if a.cache_max,parsed=strconv.parse_i64(value);!parsed || a.cache_max<0 {
                fmt.eprintfln(vcs.PROGRAM+" %s: --cache-max takes a number of bytes from 0",command)
                return 2
            }
        case "--keep","--keep-days":
            count,parsed:=strconv.parse_int(value)
            if !parsed || count<1 || count>int(max(u16)) {
                fmt.eprintfln(vcs.PROGRAM+" %s: %s takes a number from 1 to %d",command,name,max(u16))
                return 2
            }
            if name=="--keep" {a.keep=count} else {a.keep_days=count}
        case "--since":
            parsed:bool
            if a.since,parsed=strconv.parse_int(value);!parsed || a.since<1 || a.since>36500 {
                fmt.eprintfln(vcs.PROGRAM+" %s: --since takes a number of days from 1",command)
                return 2
            }
        }
    }
    return 0
}

// Whether what each verb and sub-verb was given fits it, checked before
// anything is opened: 2 and the usage when it does not.
@(private)
args_refuse :: proc(verb:string,a:^Args) -> int {
    n:=len(a.positionals)
    sub:=n>0?a.positionals[0]:""
    f:=a.flags
    sides:=card(f&{.Ours,.Theirs})
    fits:bool
    switch verb {
    case "init","status","clean","heads","wip-push","watch": fits=n==0
    case "server-stats": fits=n==1
    case "artifacts":
        kept:=a.keep!=0 || a.keep_days!=0
        switch sub {
        case "": fits=!kept
        case "list": fits=n<=2 && !kept
        case "record": fits=n==3 && a.platform!=""
        case "drop": fits=n==2 && a.platform!="" && !kept
        }
    case "log": fits=.Ops in f?n==0 && .Published not_in f:n<=1
    case "diff": fits=true
    case "undo","redo":
        steps,number:=strconv.parse_int(sub)
        fits=n==0 || (n==1 && number && steps>=1 && a.to=="")
    case "commit":
        switch {
        case .Amend in f: fits=(n==0 || (n==1 && a.message!="")) && a.commit==""
        case a.commit!="": fits=n>=1
        case: fits=true
        }
    case "restore": fits=n>=1
    case "resolve":
        ways:=sides+int(.Mark in f)+int(len(a.picks)>0)
        if .All in f {fits=n==0 && sides==1 && ways==1} else {fits=n<=1 && ways<=1 && (n==1 || ways==0)}
    case "branch":
        fits=n<=1 && card(f&{.Remove,.Close,.Protect,.Unprotect})+int(a.within!="")<=n
        if .Force in f {fits&&=.Remove in f && strings.has_suffix(sub,client.TEAM_SUFFIX)}
    case "only": fits=n>0?f&{.All,.Drop_Unused}=={}:card(f&{.All,.Drop_Unused})==1
    case "publish":
        _,known:=client.access_of(a.access)
        fits=n==0 && (a.access=="" || (known && a.team!=""))
    case "clone": fits=n==2 || n==3
    case "pull": fits=n<=1
    case "lock": fits=.Release in f || n>0 || .Force not_in f
    case "join","switch","merge","revert","drop","wip-pull": fits=n==1
    case "team":
        action:=n>2?a.positionals[2]:""
        switch sub {
        case "list": fits=n==1
        case "new","show","audit": fits=n==2
        case "me": fits=n==1 || n==3
        case "member":
            _,known:=client.role_of(a.role)
            fits=n==3 && (.Remove in f)!=known && (a.role=="" || known)
        case "repo":
            // An access word says who the repository is for; a member takes a role in it, or gives it up.
            _,word:=client.access_of(a.positionals[n-1])
            _,role:=client.role_of(a.role)
            _,least:=client.role_of(a.least)
            plain:=a.role=="" && a.least=="" && .Remove not_in f
            switch action {
            case "remove": fits=n==4 && plain
            case "add": fits=n==4 && word && plain
            case "access": fits=n==5 && (word?a.role=="" && .Remove not_in f && (a.least=="" || least):a.least=="" && (.Remove in f)!=role && (a.role=="" || role))
            case "protect": fits=n>=5 && a.role=="" && (.Remove in f?n==5 && a.least=="":a.least=="" || least)
            case "obliterate": fits=n==5 && plain && a.confirm!=""
            }
            if .Force in f && !(action=="access" && word && a.positionals[n-1]=="public") {fits=false}
            if action!="obliterate" && (a.commit!="" || a.confirm!="" || .Including_Tip in f) {fits=false}
        case "invite":
            _,known:=client.role_of(a.role!=""?a.role:"writer")
            fits=(n==2 && known) || (n==4 && action=="remove" && a.role=="" && a.name=="")
        case "token":
            _,known:=client.scopes_of(strings.split(a.scope!=""?a.scope:TOKEN_SCOPE,",",context.temp_allocator))
            fits=(n==3 && action=="new" && known && (.Read_Only not_in f || a.scope=="")) || ((n==2 || (n==4 && action=="remove")) && .Read_Only not_in f && a.scope=="" && a.label=="" && a.days==0)
        case "cache":
            switch action {
            case "stats": fits=n==3 && a.since==0
            case "policy": fits=n==4 && a.since==0 && (a.positionals[3]=="writers" || a.positionals[3]=="tokens-only")
            case "purge": fits=n==3
            }
        }
    }
    if !fits {return usage_refuse()}
    return 0
}
