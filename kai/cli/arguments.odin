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
    "kai proposal [list] [--open|--merged|--closed|--all] [--json] | " +
    "kai proposal show <#> [--json] | " +
    "kai proposal new -m <title> [--body <text>] [--target <branch>] [--submit] [--json] | " +
    "kai proposal submit <#> [-m <title>] [--solution <id>] [--json] | " +
    "kai proposal checkout <#>/<sol> | " +
    "kai proposal comment <#> -m <text> [--solution <id>] [--file <path> --line <N>] [--json] | " +
    "kai proposal review <#>/<sol> --approve|--request-changes|--comment [-m <text>] [--json] | " +
    "kai proposal merge <#>/<sol> [--json] | " +
    "kai proposal close <#> [--solution <id>] [--json] | " +
    "kai private [list | add <pattern> | remove <pattern>] [--project P] [--json] | " +
    "kai diff [commit] [path...] [--stat] | " +
    "kai log [path] [-n N] [--ops | --pushed | --backups] [--json] | " +
    "kai commit [-m text] [path...] [--offline] | " +
    "kai commit --amend [-m text] [--offline] | " +
    "kai commit --amend <commit> -m text [--offline] | " +
    "kai commit --split <commit> <path...> [-m text] [--offline] | " +
    "kai branch [<name> [--cow | --in <folder> | --close | --remove | --protect | --unprotect]] | " +
    "kai branch <name> --remote --remove [--force] | " +
    "kai branch <name> --remote --protect|--unprotect | " +
    "kai switch <branch|commit> | " +
    "kai merge <branch|commit> | " +
    "kai restore <commit> [path...] | " +
    "kai revert <commit> | " +
    "kai drop <commit> [--offline] | " +
    "kai undo [N] [--to operation] | " +
    "kai redo [N] | " +
    "kai resolve [file] [--ours|--theirs|--pick field...|--mark] | " +
    "kai resolve --all --ours|--theirs | " +
    "kai pull [branch|device] [--wip [device]] [--json] | " +
    "kai push [-m text] [--wip] [--public] [--team <team>] [--retry] [--json] | " +
    "kai lock [path...] [--release] [--force] | " +
    "kai access [public | private | transfer <team|personal>] [--json] | " +
    "kai members [list | add <@handle> [--role reader|writer|admin] | remove <@handle>] [--json] | " +
    "kai members [invite [--role reader|writer|admin] [--days N] [--uses N] [--label text] | invites | revoke <id>] [--json] | " +
    "kai watch [--once] | " +
    "kai artifacts [list [commit]] [--platform P] [--label L] | " +
    "kai artifacts record <commit> <file> --platform P [--label L] [--keep N] [--keep-days N] | " +
    "kai artifacts drop <commit> --platform P [--label L] | " +
    "kai status|diff|log|commit|branch|push|pull|watch|artifacts|clean ... --json | " +
    "kai <command> ... [--project P] [--store S]"
USAGE_SETUP ::
    "kai init [--reset] | " +
    "kai clone [<owner>/]<repo> [folder] [--only path,...] [--token T] | " +
    "kai only <path...>|--all|--drop-unused | " +
    "kai login --handle H [--name person] [--device machine] [--operator hex] [--server host:port#key] | " +
    "kai login [--web [--json]] [--device machine] [--server host:port#key] | " +
    "kai pair [--device machine] [--server host:port#key] | " +
    "kai approve <code> | " +
    "kai join <code|url> [--server host:port#key] [--handle H] [--name person] [--device machine] | " +
    "kai whoami [<name> <device>] | " +
    "kai team new <handle> [name] | " +
    "kai team list | " +
    "kai team show <team>"
USAGE_ADMIN ::
    "kai team member <team> <@user> --role reader|writer|admin | " +
    "kai team member <team> <@user> --remove | " +
    "kai team invite <team> [--role R] [--days N] [--uses N] [--label text] | " +
    "kai team invite <team> remove <id> | " +
    "kai team repo <team> protect <repository> <path> [--least R] [<member>...] | " +
    "kai team repo <team> protect <repository> <path> --remove | " +
    "kai team repo <team> remove <repository> | " +
    "kai team repo <team> obliterate <repository> <path> [--commit <id>] [--including-tip] --confirm <repository> | " +
    "kai team audit <team> [-n N] | " +
    "kai team token <team> [new [--read-only | --scope read,cache-read,cache-write] [--label text] [--days N] | remove <id>] | " +
    "kai team cache <team> stats | " +
    "kai team cache <team> policy writers|tokens-only | " +
    "kai team cache <team> purge [--since <days>] | " +
    "kai clean [--cache-max <bytes>] [--remote [id|all]] | " +
    "kai team stats <team> | " +
    "kai serve [options] [--store S]"

@(private)
Flag :: enum u8 {Reset,Stat,Ops,Pushed,Amend,Offline,Ours,Theirs,Mark,All,Retry,Release,Force,Remove,Ignored,Including_Tip,Drop_Unused,Close,Protect,Unprotect,Read_Only,Once,Json,Cow,Public,Wip,Backups,Remote,Web,Open,Merged,Closed,Submit,Approve,Request_Changes,Comment}

@(private)
FLAGS :: [Flag]string{.Reset="--reset",.Stat="--stat",.Ops="--ops",.Pushed="--pushed",.Amend="--amend",.Offline="--offline",.Ours="--ours",.Theirs="--theirs",.Mark="--mark",.All="--all",.Retry="--retry",.Release="--release",.Force="--force",.Remove="--remove",.Ignored="--ignored",.Including_Tip="--including-tip",.Drop_Unused="--drop-unused",.Close="--close",.Protect="--protect",.Unprotect="--unprotect",.Read_Only="--read-only",.Once="--once",.Json="--json",.Cow="--cow",.Public="--public",.Wip="--wip",.Backups="--backups",.Remote="--remote",.Web="--web",.Open="--open",.Merged="--merged",.Closed="--closed",.Submit="--submit",.Approve="--approve",.Request_Changes="--request-changes",.Comment="--comment"}

// What the commands take, besides --store and their positionals.
@(private)
Args :: struct {
    host:client.Host, // of the program these commands run in (Setup)
    folder,message,commit,team,role,least,handle,device,server,operator,name,scope,label,to,within,confirm,token,platform:string,
    limit,days,uses,since,keep,keep_days:int,
    uses_given:bool,
    cache_max:i64,
    cache_given:bool,
    flags:bit_set[Flag],
    proposal:client.Proposal_Request,
    picks:[dynamic]string, // --pick, once per field
    only:[dynamic]string,  // --only, apart by commas or once each
    positionals:[dynamic]string,
}

// The options each verb takes; those of FLAGS take no value.
@(private)
OPTIONS :: [?][2]string{
    {"proposal","--project --json --open --merged --closed --all -m --body --target --submit --solution --file --line --approve --request-changes --comment"},
    {"private","--project --json"},
    {"init","--project --reset"},{"status","--project --ignored --json"},{"diff","--project --stat --json"},{"log","--project -n --ops --pushed --backups --json"},
    {"commit","--project -m --amend --split --offline --json"},{"switch","--project"},{"merge","--project"},{"revert","--project"},{"drop","--project --offline"},{"restore","--project"},
    {"undo","--project --to"},{"redo","--project"},{"resolve","--project --ours --theirs --pick --mark --all"},
    {"branch","--project --cow --in --close --remote --remove --force --protect --unprotect --json"},{"only","--project --all --drop-unused"},
    {"clean","--project --cache-max --remote --json"},{"push","--project -m --team --wip --public --retry --json"},{"clone","--only --token"},{"pull","--project --wip --json"},{"lock","--project --release --force"},
    {"login","--server --operator --web --json --handle --name --device"},{"pair","--server --device"},{"approve",""},{"join","--server --handle --name --device"},{"whoami",""},
    {"access","--project --json"},{"members","--project --role --days --uses --label --json"},
    {"watch","--project --once --json"},{"artifacts","--project --platform --label --keep --keep-days --json"},
    {"team",""},{"team stats","--json"},{"team new",""},{"team list",""},{"team show",""},
    {"team member","--role --remove"},
    {"team repo","--least --remove --commit --including-tip --confirm"},{"team audit","-n"},{"team invite","--role --label --days --uses"},{"team token","--scope --read-only --label --days"},{"team cache","--since"},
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
    list:=make([dynamic]string,context.temp_allocator)
    for i:=0;i<len(args);i+=1 {
        if args[i]!="--store" {append(&list,args[i]);continue}
        if i+1>=len(args) || args[i+1]=="" || !positional(args[i+1]) {return "",nil,false}
        i+=1
        store_root=client.path_absolute(args[i])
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
        case "--body": a.proposal.body=value
        case "--target": a.proposal.target=value
        case "--file": a.proposal.path=value
        case "--solution","--line":
            n,valid:=proposal_number(value)
            if !valid || name=="--solution" && n>authority.PROPOSAL_SOLUTIONS_MAX {return usage_refuse()}
            if name=="--solution" {a.proposal.solution=u16(n)} else {a.proposal.line=n}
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
        case "--handle": a.handle=value
        case "--device": a.device=value
        case "--uses":
            uses,ok:=strconv.parse_int(value)
            if !ok || uses<0 || uses>int(max(u16)) {return usage_refuse()}
            a.uses,a.uses_given=uses,true
        case "--server": a.server=value
        case "--operator": a.operator=value
        case "--name": a.name=value
        case "--scope": a.scope=value
        case "--label": a.label=value
        case "--token": a.token=value
        case "--platform": a.platform=value
        case "--cache-max":
            a.cache_given=true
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
    case "init","status","watch": fits=n==0
    case "proposal": fits=proposal_args(a,sub)
    case "private": fits=n==0 || n==1 && sub=="list" || n==2 && (sub=="add" || sub=="remove")
    case "clean": fits=n==0 || n==1 && .Remote in f
    case "login":
        fits=n==0 && (.Web in f?a.operator=="" && a.handle=="" && a.name=="":.Json not_in f)
    case "pair": fits=n==0
    case "approve":
        _,code:=authority.code_hash(sub,2)
        fits=n==1 && code
    case "whoami": fits=n==0 || n==2
    case "access":
        fits=n==0 || n==1 && (sub=="public" || sub=="private") || n==2 && sub=="transfer"
    case "members":
        invite_options:=a.days>0 || a.uses_given || a.label!=""
        valid_role:=a.role=="" || a.role=="reader" || a.role=="writer" || a.role=="admin"
        switch sub {
        case "","list","invites": fits=n<=1 && a.role=="" && !invite_options
        case "invite": fits=n==1 && valid_role && a.days<=authority.INVITE_SECONDS_MAX/86400
        case "add","remove": fits=n==2 && strings.has_prefix(a.positionals[1],"@") && valid_role && (sub=="add" || a.role=="") && !invite_options
        case "revoke": fits=n==2 && a.role=="" && !invite_options
        }
    case "artifacts":
        kept:=a.keep!=0 || a.keep_days!=0
        switch sub {
        case "": fits=!kept
        case "list": fits=n<=2 && !kept
        case "record": fits=n==3 && a.platform!=""
        case "drop": fits=n==2 && a.platform!="" && !kept
        }
    case "log": fits=card(f&{.Ops,.Pushed,.Backups})<=1 && (n==0 || n==1 && .Ops not_in f && .Backups not_in f)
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
        fits=n<=1 && card(f&{.Cow,.Remove,.Close,.Protect,.Unprotect})+int(a.within!="")<=n
        fits&&=!strings.contains_rune(sub,'@')
        if .Remote in f {fits&&=card(f&{.Remove,.Protect,.Unprotect})==1}
        if .Force in f {fits&&=.Remove in f && .Remote in f}
    case "only": fits=n>0?f&{.All,.Drop_Unused}=={}:card(f&{.All,.Drop_Unused})==1
    case "push": fits=n==0 && (.Wip not_in f || a.message=="" && .Retry not_in f)
    case "clone": fits=n>=1 && n<=3 && (n<3 || !strings.contains(sub,"/"))
    case "pull": fits=n<=1
    case "lock": fits=.Release in f || n>0 || .Force not_in f
    case "join","switch","merge","revert","drop": fits=n==1
    case "team":
        action:=n>2?a.positionals[2]:""
        switch sub {
        case "","list": fits=n<=1
        case "new": fits=n==2 || n==3
        case "show","audit","stats": fits=n==2
        case "member":
            _,known:=client.role_of(a.role)
            fits=n==3 && strings.has_prefix(a.positionals[2],"@") && a.role!="none" && (.Remove in f)!=known && (a.role=="" || known)
        case "repo":
            _,least:=client.role_of(a.least)
            plain:=a.role=="" && a.least=="" && .Remove not_in f
            switch action {
            case "remove": fits=n==4 && plain
            case "protect": fits=n>=5 && a.role=="" && (.Remove in f?n==5 && a.least=="":a.least=="" || least)
            case "obliterate": fits=n==5 && plain && a.confirm!=""
            }
            if action!="obliterate" && (a.commit!="" || a.confirm!="" || .Including_Tip in f) {fits=false}
        case "invite":
            _,known:=client.role_of(a.role!=""?a.role:"writer")
            fits=(n==2 && known && a.role!="none" && a.days<=authority.INVITE_SECONDS_MAX/86400) || (n==4 && action=="remove" && a.role=="" && a.days==0 && !a.uses_given && a.label=="")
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
