package kai

import "core:os"
import "core:testing"
import "mirai:std/base"

@(test)
private_lines_decide_from_last_to_first :: proc(t:^testing.T) {
    rules:=private_parse("\xef\xbb\xbf # keys\r\n  .env \t\n.env.*\n\n secrets/** \n!.env.example\ncache/\n**/key?.pem\n/a/**/b/*.txt\n")
    testing.expect_value(t,rules.error,Error.None)
    Case :: struct {path:string,dir,hit:bool}
    cases:=[?]Case{
        {".env",false,true},{"app/.ENV",false,true},{"app/.env.local",false,true},
        {".env.example",false,false},{"web/.env.example",false,false},{"keys",false,false},
        {"secrets",true,false},{"secrets/key",false,true},{"secrets/a/b/key",false,true},
        {"app/secrets/key",false,false},{"cache",false,false},{"cache",true,true},
        {"app/cache/data",false,true},{"key1.pem",false,true},{"x/y/keyé.pem",false,true},
        {"key12.pem",false,false},{"a/b/file.txt",false,true},{"a/x/b/y/b/doc.txt",false,true},
        {"a/b/x/doc.txt",false,false},{".git/config",false,false},
    }
    for c in cases {
        testing.expectf(t,private_match(&rules,c.path,c.dir)==c.hit,"%q, folder %v",c.path,c.dir)
    }
    for pattern in ([?]string{".*","*","**",PRIVATE_FILE}) {
        all:=private_parse(pattern)
        testing.expect(t,!private_match(&all,PRIVATE_FILE) && private_match(&all,"sub/"+PRIVATE_FILE))
    }
    again:=private_parse("*\n!public/\npublic/key")
    testing.expect(t,!private_match(&again,"public/a") && private_match(&again,"public/key"))
}

@(private="file")
private_contents :: proc(root:string) -> string {
    bytes,e:=os.read_entire_file(path_join(root,PRIVATE_FILE),context.temp_allocator)
    if e!=nil {return "<missing>"}
    return string(bytes)
}

@(test)
private_edits_keep_other_lines_byte_for_byte :: proc(t:^testing.T) {
    root:=base.test_folder(t,"kai-private");if root=="" {return}
    rules,ok:=private_load(root)
    testing.expect(t,ok && !private_match(&rules,".env"))
    removed,e:=private_remove(root,".env")
    testing.expect(t,!removed && e==.None && private_contents(root)=="<missing>")
    added,err:=private_add(root," .env ")
    testing.expect(t,added && err==.None && private_contents(root)==".env\n")
    added,err=private_add(root,".env")
    testing.expect(t,!added && err==.None && private_contents(root)==".env\n")
    before:="\xef\xbb\xbf  .env\r\n# keep\r\n\r\n .env.* \r\n!.env.example"
    testing.expect(t,os.write_entire_file(path_join(root,PRIVATE_FILE),transmute([]u8)before)==nil)
    removed,e=private_remove(root,".env")
    testing.expect(t,removed && e==.None)
    after :: "\xef\xbb\xbf# keep\r\n\r\n .env.* \r\n!.env.example"
    testing.expect_value(t,private_contents(root),after)
    added,err=private_add(root,"secrets/**")
    testing.expect(t,added && err==.None)
    testing.expect_value(t,private_contents(root),after+"\r\nsecrets/**\r\n")
    patterns,pe:=private_patterns(root)
    testing.expect(t,pe==.None && len(patterns)==3 && patterns[0]==".env.*" && patterns[1]=="!.env.example" && patterns[2]=="secrets/**")
    loaded,valid:=private_load(root,context.allocator)
    defer delete(loaded.rules)
    defer delete(loaded.source,context.allocator)
    testing.expect(t,valid && private_match(&loaded,"secrets/x") && !private_match(&loaded,".env.example"))
    for bad in ([?]string{""," # comment","!","a\nb","../key","a\\b","a//b"}) {
        added,err=private_add(root,bad)
        testing.expectf(t,!added && err==.Invalid_Argument,"%q is refused",bad)
    }
    testing.expect_value(t,private_contents(root),after+"\r\nsecrets/**\r\n")
    bad_list:="a/../b\n"
    testing.expect(t,os.write_entire_file(path_join(root,PRIVATE_FILE),transmute([]u8)bad_list)==nil)
    _,ok=private_load(root)
    testing.expect(t,!ok)
    added,err=private_add(root,"key")
    testing.expect(t,!added && err==.Invalid_Argument && private_contents(root)==bad_list)
}

@(test)
private_split_preserves_both_orders_and_the_source :: proc(t:^testing.T) {
    rules:=private_parse(".*\nsecrets/**\n!.env.example")
    files:=[?]File{{path="z"},{path="secrets/key",size=7},{path=PRIVATE_FILE},{path=".env"},{path=".env.example"}}
    original:=files
    visible,hidden,e:=private_split_files(&rules,files[:])
    if !testing.expect_value(t,e,Error.None) {return}
    testing.expect(t,len(visible)==3 && visible[0]==files[0] && visible[1]==files[2] && visible[2]==files[4])
    testing.expect(t,len(hidden)==2 && hidden[0]==files[1] && hidden[1]==files[3])
    if len(hidden)>0 {hidden[0].size=0}
    testing.expect(t,files==original)
}
