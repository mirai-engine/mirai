package kai

import "core:strings"
import "core:unicode/utf8"

// An org: the people and machines that share repositories. Who is in one,
// with what role, and what it keeps live on its server (kai/authority); a
// machine knows an org by its id and by what its server said of it last
// (told.odin).

NAME_MAX :: 64 // bytes of the name of an org, a repository, a person or a device

Org_Id :: distinct [16]u8

// None reads nothing: a member the org lists and gives no repository, until
// a repository names it. Reader reads; Writer pushes, publishes bookmarks and
// adds repositories; Admin also changes the members.
Role :: enum u8 {None,Reader,Writer,Admin}

// Whether name is a name of an org, member, device or repository: 1 to
// NAME_MAX bytes of UTF-8 without control characters.
name_valid :: proc(name:string) -> bool {
    if len(name)==0 || len(name)>NAME_MAX || !utf8.valid_string(name) {return false}
    for c in name {
        if c<0x20 || c==0x7f || c>=0x80 && c<0xa0 {return false}
    }
    return true
}

// Whether name is a repository's: a name that is also a folder's on every
// system, where a pull puts it: no separator, colon or wildcard, not . or ..,
// no dot or space last and no name Windows keeps for a device.
repo_name_valid :: proc(name:string) -> bool {
    if !name_valid(name) || name=="." || name==".." {return false}
    for c in transmute([]u8)name {
        switch c {
        case '/','\\',':','*','?','"','<','>','|': return false
        }
    }
    last:=name[len(name)-1]
    if last=='.' || last==' ' {return false}
    stem:=name
    if dot:=strings.index_byte(stem,'.');dot>=0 {stem=stem[:dot]}
    stem=strings.trim_right_space(stem)
    upper:=strings.to_upper(stem,context.temp_allocator)
    switch upper {
    case "CON","PRN","AUX","NUL": return false
    }
    if len(upper)==4 && (strings.has_prefix(upper,"COM") || strings.has_prefix(upper,"LPT")) && upper[3]>='0' && upper[3]<='9' {return false}
    return true
}

// The hex of an org's id, as refs and folders name it.
org_ref_name :: proc(id:Org_Id,buffer:^[32]u8) -> string {
    v:=id
    return hex_text(v[:],buffer[:])
}
