package main

import "core:fmt"
import "core:os"
import img "mirai:cook/image"
import "mirai:project"
import "mirai:std/subprocess"

// Writes the metadata, PkgInfo and official AppIcon.icns of Mirai.app under
// out/Mirai.app. Separated from building/signing the Mach-O launcher so bundle
// layout and icon encoding are tested on every OS.
@(private)
package_macos_app_scaffold :: proc(out,version:string) -> (bundle:string,ok:bool) {
    context.allocator=context.temp_allocator
    bundle=join(out,"Mirai.app")
    contents:=join(bundle,"Contents")
    macos_dir:=join(contents,"MacOS")
    resources:=join(contents,"Resources")
    if os.make_directory_all(macos_dir)!=nil || os.make_directory_all(resources)!=nil {
        fmt.eprintfln("mirai package: could not create %s",bundle)
        return "",false
    }
    plist:=package_macos_info_plist(version,context.temp_allocator)
    if os.write_entire_file(join(contents,"Info.plist"),plist)!=nil {
        fmt.eprintfln("mirai package: could not write %s/Contents/Info.plist",bundle)
        return "",false
    }
    if os.write_entire_file(join(contents,"PkgInfo"),"APPL????")!=nil {
        fmt.eprintfln("mirai package: could not write %s/Contents/PkgInfo",bundle)
        return "",false
    }
    icns,icns_ok:=img.mark_icns(context.temp_allocator)
    if !icns_ok || os.write_entire_file(join(resources,"AppIcon.icns"),icns)!=nil {
        fmt.eprintfln("mirai package: could not write %s/Contents/Resources/AppIcon.icns",bundle)
        return "",false
    }
    return bundle,true
}

@(private)
package_macos_info_plist :: proc(version:string,allocator:=context.temp_allocator) -> string {
    return fmt.aprintf(
`<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleDisplayName</key>
	<string>Mirai</string>
	<key>CFBundleExecutable</key>
	<string>Mirai</string>
	<key>CFBundleIconFile</key>
	<string>AppIcon</string>
	<key>CFBundleIdentifier</key>
	<string>ar.net.mirai.editor</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>Mirai</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>%s</string>
	<key>CFBundleVersion</key>
	<string>%s</string>
	<key>LSApplicationCategoryType</key>
	<string>public.app-category.developer-tools</string>
	<key>LSMinimumSystemVersion</key>
	<string>13.0</string>
	<key>NSHighResolutionCapable</key>
	<true/>
</dict>
</plist>
`,version,version,allocator=allocator)
}

// Builds Mirai.app inside a macOS engine package: native arm64 Mach-O launcher,
// official AppIcon.icns, Info.plist, PkgInfo and ad-hoc codesign so macOS
// LaunchServices and Spotlight recognize it as a launchable Application.
@(private)
package_macos_app :: proc(root,out:string) -> bool {
    bundle,ok:=package_macos_app_scaffold(out,project.ENGINE_VERSION)
    if !ok {return false}
    sources:=join(root,"bin",fmt.aprintf(".package-app-%d.sources.json",os.get_pid()))
    defer os.remove(sources)
    executable:=join(bundle,"Contents","MacOS","Mirai")
    command:=tool_command(root,"tools/mirai/macos_launcher","-o:speed",executable,sources)
    if code:=run_compiler(root,command[:],"mirai package engine (Mirai.app)");code!=0 {return false}
    state,_,said,err:=subprocess.exec({command={"codesign","--force","--deep","--sign","-",bundle}},context.temp_allocator)
    if err!=nil || state.exit_code!=0 {
        fmt.eprintfln("mirai package: codesign failed for %s: %s",bundle,string(said))
        return false
    }
    return true
}
