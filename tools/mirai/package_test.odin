package main

import "core:os"
import "core:strings"
import "core:testing"
import "mirai:std/base"

@(test)
game_cache_reports_only_complete_kits :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    root:=base.test_folder(t,"game-kits")
    if root=="" {return}
    name:="linux_x86_64"
    key:="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
    folder:=join(root,key,name)
    marker:=join(root,"linux_x86_64.key")
    testing.expect(t,base.make_directory_all(folder)==nil)
    testing.expect(t,os.write_entire_file(marker,key)==nil)
    testing.expect_value(t,game_kit(root,name),"")
    testing.expect(t,os.write_entire_file(join(folder,".ready"),"old")==nil)
    testing.expect_value(t,game_kit(root,name),"")
    testing.expect(t,os.write_entire_file(join(folder,".ready"),key)==nil)
    testing.expect_value(t,game_kit(root,name),folder)
}

@(test)
macos_app_scaffold_names_the_launcher_and_icon :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    root:=base.test_folder(t,"macos-package")
    if root=="" {return}
    bundle,ok:=package_macos_app_scaffold(root,"1.2.3")
    if !testing.expect(t,ok && bundle==join(root,"Mirai.app")) {return}
    contents:=join(bundle,"Contents")
    testing.expect(t,os.is_dir(join(contents,"MacOS")))
    plist,err:=os.read_entire_file(join(contents,"Info.plist"),context.temp_allocator)
    if !testing.expect(t,err==nil) {return}
    for text in ([5]string{"CFBundleExecutable","Mirai","AppIcon","ar.net.mirai.editor","1.2.3"}) {
        testing.expectf(t,strings.contains(string(plist),text),"missing %s",text)
    }
    icon,ie:=os.read_entire_file(join(contents,"Resources","AppIcon.icns"),context.temp_allocator)
    testing.expect(t,ie==nil && len(icon)>8 && string(icon[:4])=="icns")
}

@(test)
package_slang_preserves_sibling_library_aliases :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    root:=base.test_folder(t,"package-slang")
    src,dst:=join(root,"source"),join(root,"package")
    for dir in ([]string{"bin","lib","LICENSES","third-party-notices"}) {
        testing.expect(t,os.make_directory_all(join(src,dir))==nil)
    }
    exe:="slangc.exe" when ODIN_OS==.Windows else "slangc"
    for name in ([]string{"LICENSE","README.md","LICENSES/terms","third-party-notices/deps",
                          join("bin",exe),"bin/slang-llvm.dll","lib/libslang-llvm.so"}) {
        testing.expect(t,os.write_entire_file(join(src,name),"data")==nil)
    }
    when ODIN_OS==.Windows {
        for dll in ([]string{"slang.dll","slang-compiler.dll","slang-glslang.dll","slang-glsl-module.dll"}) {
            testing.expect(t,os.write_entire_file(join(src,"bin",dll),"library")==nil)
        }
    } else {
        for name in ([]string{"libslang-compiler.1","libslang-glslang-1","libslang-glsl-module-1"}) {
            testing.expect(t,os.write_entire_file(join(src,"lib",name),"library")==nil)
        }
        alias:="libslang.dylib" when ODIN_OS==.Darwin else "libslang.so"
        testing.expect(t,os.symlink("libslang-compiler.1",join(src,"lib",alias))==nil)
    }
    if !testing.expect(t,package_slang(src,dst)) {return}
    for name in ([]string{"LICENSE","LICENSES/terms","third-party-notices/deps",join("bin",exe)}) {
        testing.expect(t,os.is_file(join(dst,name)))
    }
    testing.expect(t,!os.exists(join(dst,"lib/libslang-llvm.so")))
    testing.expect(t,!os.exists(join(dst,"bin/slang-llvm.dll")))
    when ODIN_OS!=.Windows {
        link:=join(dst,"lib",alias)
        name,e:=os.read_link(link,context.temp_allocator)
        testing.expect(t,e==nil && name=="libslang-compiler.1" && os.is_file(link))
    }
}
