package main

import "core:fmt"
import "core:os"
import img "mirai:cook/image"
import "mirai:project"
import "mirai:std/subprocess"

Macos_App_Desc :: struct {
    bundle_name:string, // without .app
    display_name:string,
    executable:string,
    bundle_id:string,
    category:string,
    source:string,
}

@(private) MACOS_EDITOR_APP :: Macos_App_Desc{
    bundle_name="Mirai",display_name="Mirai",executable="Mirai",
    bundle_id="ar.net.mirai.editor",category="public.app-category.developer-tools",
    source="tools/mirai/macos_launcher",
}

@(private) MACOS_PLAY_APP :: Macos_App_Desc{
    bundle_name="Mirai Play",display_name="Mirai Play",executable="Mirai Play",
    bundle_id="ar.net.mirai.play",category="public.app-category.games",
    source="tools/mirai/play_launcher",
}

// Writes the metadata, PkgInfo and official AppIcon.icns of a macOS .app bundle
// under out/<bundle_name>.app. Separated from building/signing the Mach-O launcher
// so bundle layout and icon encoding are tested on every OS.
@(private)
package_macos_app_scaffold :: proc(out,version:string,desc:=MACOS_EDITOR_APP) -> (bundle:string,ok:bool) {
    context.allocator=context.temp_allocator
    bundle=join(out,fmt.tprintf("%s.app",desc.bundle_name))
    contents:=join(bundle,"Contents")
    macos_dir:=join(contents,"MacOS")
    resources:=join(contents,"Resources")
    if os.make_directory_all(macos_dir)!=nil || os.make_directory_all(resources)!=nil {
        fmt.eprintfln("mirai package: could not create %s",bundle)
        return "",false
    }
    plist:=package_macos_info_plist(version,desc,context.temp_allocator)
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
package_macos_info_plist :: proc(version:string,desc:=MACOS_EDITOR_APP,allocator:=context.temp_allocator) -> string {
    return fmt.aprintf(
`<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleDisplayName</key>
	<string>%s</string>
	<key>CFBundleExecutable</key>
	<string>%s</string>
	<key>CFBundleIconFile</key>
	<string>AppIcon</string>
	<key>CFBundleIdentifier</key>
	<string>%s</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>%s</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>%s</string>
	<key>CFBundleVersion</key>
	<string>%s</string>
	<key>LSApplicationCategoryType</key>
	<string>%s</string>
	<key>LSMinimumSystemVersion</key>
	<string>13.0</string>
	<key>NSHighResolutionCapable</key>
	<true/>
</dict>
</plist>
`,desc.display_name,desc.executable,desc.bundle_id,desc.display_name,version,version,desc.category,allocator=allocator)
}

// Builds a native arm64 Mach-O launcher .app inside a macOS package with
// official AppIcon.icns, Info.plist, PkgInfo and ad-hoc codesign so macOS
// LaunchServices and Spotlight recognize it as a launchable Application.
@(private)
package_macos_app :: proc(root,out:string,desc:=MACOS_EDITOR_APP) -> bool {
    bundle,ok:=package_macos_app_scaffold(out,project.ENGINE_VERSION,desc)
    if !ok {return false}
    sources:=join(root,"bin",fmt.aprintf(".package-app-%d.sources.json",os.get_pid()))
    defer os.remove(sources)
    executable:=join(bundle,"Contents","MacOS",desc.executable)
    command:=tool_command(root,desc.source,"-o:speed",executable,sources)
    if code:=run_compiler(root,command[:],fmt.tprintf("mirai package (%s.app)",desc.bundle_name));code!=0 {return false}
    state,_,said,err:=subprocess.exec({command={"codesign","--force","--deep","--sign","-",bundle}},context.temp_allocator)
    if err!=nil || state.exit_code!=0 {
        fmt.eprintfln("mirai package: codesign failed for %s: %s",bundle,string(said))
        return false
    }
    return true
}
