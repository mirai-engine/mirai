package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "mirai:cook/image"
import vcs "mirai:kai"
import "mirai:project"
import "mirai:editor/api"
import "mirai:std/serial"

CAPTURE_USAGE :: "capture [project|--project PATH] [--strict] [--of Scene|Game] [--out x.png] [--camera NAME | --scene S [--camera-entity NAME | --position x,y,z --target x,y,z] [--fov F]] [--size WxH] [--preset Low|Medium|High|Ultra] [--frames N] [--view MODE] [--reference ref.png] [--threshold SSIM] [--repeat] [--hdr] [--release]\n       --of Game captures active Play through its camera with the HUD and game UI. Scene (default) uses the editor viewport.\n       capture [project|--project PATH] --plan [--strict] [--preset Low|Medium|High|Ultra] [--views a,b] [--references DIR] [--write] [--repeat] [--release]"

// mirai capture: one image of the world of a project as the editor draws it,
// through the game camera or a scene camera or pose, with the validation
// errors and the console of the editor, and the statistics of the image
// against a reference when there is one. --camera takes a view of
// CAPTURE_PLAN_FILE by its name: its scene, its camera, and the size and the
// frames of the plan unless given. It uses the session of the project
// (mirai session), or opens one for the capture and closes it. Exit 1 with
// validation errors or when the image does not reach --threshold (SSIM).
// A Scene capture starts the clock of the window at zero, so a scene loaded and
// captured again draws the same frames. --repeat loads the scene again and
// captures the same view as the first, and says how much the two differ: what
// is left is what two renderers do not share (the order in which the GI picks
// its probes), and a comparison with the image can trust what is above it.
// --hdr also writes the image before the tonemap, linear and unclipped, as an
// OpenEXR beside the PNG, for mirai image diff --metric flip.

// Two captures of the same view that differ more than this do not render alike:
// a threshold above their SSIM compares noise.
REPEAT_SSIM :: 0.999

// The views of CAPTURE_PLAN_FILE are the named cameras of the project, which
// captures, mirai bench flight and the people who look at a scene share.
// --plan: the views of CAPTURE_PLAN_FILE of the project, each captured from
// its scene loaded anew, with the validation errors it brought, against its
// reference in --references (bin/references of the project) by the SSIM of
// its threshold. --write makes the references of this build; --repeat
// captures each again from its scene loaded anew, and a threshold above what
// the two give is a problem. Exit 1 with validation errors, a view under its
// threshold or one without a reference.
CAPTURE_PLAN_FILE :: "captures.mirai"

Capture_Plan :: struct {
    size:[2]int,
    frames:int,
    views:[]Capture_View,
    profile:bool,
}

Capture_View :: struct {
    name,scene,of:string,
    steps:[]serial.Json,
    profile:bool,
    position,target:[]f64, // none: the camera the scene opens with
    fov:f64,
    threshold:f64,         // SSIM against the reference under which the view fails: under what two captures of it give
}

graphics_preset_valid :: proc(preset:string) -> bool {
    return preset=="Low" || preset=="Medium" || preset=="High" || preset=="Ultra"
}

// Whether label, a preset as the editor reports it, is of that preset: an explicit
// resolution follows its name, as in "Medium (Native)" (graphics_quality_label).
graphics_preset_is :: proc(label,preset:string) -> bool {
    name,_,_:=strings.partition(label," (")
    return strings.equal_fold(name,preset)
}

Capture_Request :: struct {
    path,of:string,
    width,height,frames:int,
    seconds:f64,
    preset:string `mirai:"optional"`,
    hdr:bool `mirai:"optional"`,
}

capture_request :: proc(of,path:string,width,height,frames:int,preset:="",hdr:=false) -> Capture_Request {
    return {path,of,width,height,frames,-1 if of=="Game" else 0,preset,hdr}
}

cmd_capture :: proc(root:string,args:[]string) -> int {
    mode,args:=build_mode_take(args)
    folder,out,scene,entity,view,reference,named:=".","","","","","",""
    of:="Scene"
    position,target,preset:string
    fov,threshold:f64=0,-1
    width,height,frames:=0,0,64
    repeat,plan,write,frames_given,hdr:=false,false,false,false,false
    views,references:string
    strict:bool
    usage :: proc() -> int {fmt.eprintfln("Usage: mirai %s",CAPTURE_USAGE);return 2}
    for i:=0;i<len(args);i+=1 {
        ok:=true
        switch args[i] {
        case "--preset":
            if preset!="" {return usage()}
            preset,ok=option_next(args,&i)
            ok&&=graphics_preset_valid(preset)
        case "--of":
            of,ok=option_next(args,&i)
            ok&&=of=="Scene" || of=="Game"
        case "--out":           out,ok=option_next(args,&i)
        case "--scene":         scene,ok=option_next(args,&i)
        case "--camera":        named,ok=option_next(args,&i)
        case "--camera-entity": entity,ok=option_next(args,&i)
        case "--position":      position,ok=option_next(args,&i)
        case "--target":        target,ok=option_next(args,&i)
        case "--view":          view,ok=option_next(args,&i)
        case "--reference":     reference,ok=option_next(args,&i)
        case "--fov","--threshold":
            text:string
            text,ok=option_next(args,&i)
            number,valid:=strconv.parse_f64(text)
            ok&&=valid
            if !ok {return usage()}
            if args[i-1]=="--fov" {fov=number} else {threshold=number}
        case "--frames":
            text:string
            text,ok=option_next(args,&i)
            frames,ok=strconv.parse_int(text,10)
            frames_given=true
        case "--size":
            text:string
            text,ok=option_next(args,&i)
            size,valid:=render_size_parse(text)
            width,height,ok=size.x,size.y,ok && valid
        case "--repeat": repeat=true
        case "--strict": strict=true
        case "--hdr": hdr=true
        case "--plan": plan=true
        case "--write": write=true
        case "--views":      views,ok=option_next(args,&i)
        case "--references": references,ok=option_next(args,&i)
        case:
            if !positional(args[i]) || folder!="." {return argument_unknown("capture",args[i])}
            folder=args[i]
        }
        if !ok {return usage()}
    }
    if hdr && (of=="Game" || plan) {fmt.eprintln("mirai capture: --hdr is the image of the scene before its tonemap: leave out --of Game and --plan");return 2}
    if of=="Game" {
        if plan || repeat || write || views!="" || references!="" || scene!="" || named!="" ||
           entity!="" || position!="" || target!="" || fov!=0 || view!="" {
            fmt.eprintln("mirai capture: --of Game uses the running game camera. Leave out scene, camera, view, plan and repeat options.")
            return 2
        }
        if !frames_given {frames=0}
    }
    if plan {
        if out!="" || scene!="" || named!="" || entity!="" || position!="" || reference!="" || view!="" {fmt.eprintln("mirai capture: --plan takes its views from captures.mirai: leave out --out, --scene, the camera, --view and --reference");return 2}
        return capture_plan(root,folder,mode,views,references,write,repeat,preset,strict)
    }
    if named!="" && (scene!="" || entity!="" || position!="" || target!="" || fov>0) {fmt.eprintln("mirai capture: --camera names a view of captures.mirai with its scene and its camera: leave out --scene, --camera-entity, --position, --target and --fov");return 2}
    if (position=="")!=(target=="") {fmt.eprintln("mirai capture: --position and --target go together");return 2}
    if entity!="" && position!="" {fmt.eprintln("mirai capture: --camera-entity or --position/--target, not both");return 2}
    if !os.is_file(project.path(folder,project.PROJECT_FILE,allocator=context.temp_allocator)) {
        fmt.eprintfln("mirai capture: %s is not a project (%s is missing)",folder,project.PROJECT_FILE)
        return 2
    }
    folder=project.path_absolute(folder)
    // A named camera: its scene, its pose, and the framing of the plan.
    named_pose:Camera_Pose
    if named!="" {
        cameras,problem:=capture_views_load(folder)
        found:Capture_View
        if problem=="" {found,problem=capture_view_find(cameras,named)}
        if problem!="" {fmt.eprintfln("mirai capture: %s",problem);return 2}
        if found.of=="Game" {fmt.eprintln("mirai capture: use --plan --views for a Game view");return 2}
        scene=found.scene
        if len(found.position)==3 {named_pose={{found.position[0],found.position[1],found.position[2]},{found.target[0],found.target[1],found.target[2]},found.fov}}
        if width==0 && height==0 {width,height=cameras.plan.size.x,cameras.plan.size.y}
        if !frames_given && cameras.plan.frames>0 {frames=cameras.plan.frames}
    }
    out=out!=""?project.path_absolute(out):project.path(folder,".mirai/captures/capture.png")

    request:=capture_request(of,out,width,height,frames,preset,hdr)
    if of=="Game" {
        file,alive:=session_find(folder)
        if !alive {
            fmt.eprintln("mirai capture: --of Game needs active Play. Start it with mirai rpc --project <project> play.start")
            return 1
        }
        // Play belongs to the caller in the existing editor, including a windowed one.
        connection:=Connection{root=root,near=folder,port=file.port,timeout_ms=600000,
            agent=agent_environment(),client=client_environment()}
        params,encoded:=serial.text_encode(request,.Line,context.temp_allocator,sparse=true)
        if !encoded {fmt.eprintln("mirai capture: cannot encode the request");return 1}
        captured,err,ok:=rpc_call_waiting(connection,"capture",string(params),1)
        if !ok {return rpc_fail(err)}
        return capture_report(file.port,captured,out,frames,reference,threshold,strict)
    }
    file,reused,code:=session_borrow(root,folder,mode,"capture")
    if code!=0 {return code}
    defer if !reused {session_close(folder,file,true)}

    // The document again, for the second capture of --repeat: its file.
    Document :: struct {path:string}
    document:Document
    if scene=="" && repeat {
        if text,ok:=capture_call(file.port,"scene.inspect",struct{limit:int}{1});ok {serial.text_decode(text,&document,context.temp_allocator,skip_unknown=true)}
    }
    reload:=scene if scene!="" else document.path
    if scene!="" {
        if _,ok:=capture_call(file.port,"scene.open",struct{path:string}{scene});!ok {return 1}
    }
    pose:Camera_Pose
    by_entity:=Camera_Entity{entity,fov}
    camera:any
    if entity!="" || fov>0 {camera=by_entity}
    if position!="" {
        p,p_ok:=vector_parse(position)
        t,t_ok:=vector_parse(target)
        if !p_ok || !t_ok {fmt.eprintln("mirai capture: --position and --target are x,y,z");return 2}
        pose={p,t,fov}
        camera=pose
    }
    if named_pose.position!=named_pose.target {
        pose=named_pose
        camera=pose
    }
    if camera!=nil {
        if _,ok:=capture_call(file.port,"camera.set",camera);!ok {return 1}
    } else if repeat && reload!="" {
        // The camera of the viewport, which the scene loaded again would not keep.
        Viewport :: struct {position,target:[3]f64,fov_y:f64}
        viewport:Viewport
        text,ok:=capture_call(file.port,"camera.set",struct{}{})
        if !ok || serial.text_decode(text,&viewport,context.temp_allocator,skip_unknown=true)!="" {return 1}
        pose={viewport.position,viewport.target,viewport.fov_y}
        camera=pose
    }
    // The mode the viewport of a session in use showed comes back after the capture.
    Modes :: struct {current:string}
    shown:=Modes{current="lit"}
    if view!="" {
        if reused {
            if text,ok:=capture_call(file.port,"editor.view_mode.list",struct{}{});ok {serial.text_decode(text,&shown,context.temp_allocator,skip_unknown=true)}
        }
        if _,ok:=capture_call(file.port,"editor.view_mode.set",struct{mode:string}{view});!ok {return 1}
    }
    captured,captured_ok:=capture_call(file.port,"capture",request)
    again:=""
    if captured_ok && repeat {
        again=fmt.tprintf("%s.repeat.png",strings.trim_suffix(out,".png"))
        if reload!="" {
            _,captured_ok=capture_call(file.port,"scene.open",struct{path:string}{reload})
            if captured_ok && camera!=nil {_,captured_ok=capture_call(file.port,"camera.set",camera)}
        } else {
            fmt.eprintln("mirai capture: the document has no file: the second capture goes on from the first, with what the GI gathered since")
        }
        request.path=again
        if captured_ok {
            second,ok:=capture_call(file.port,"capture",request)
            status:struct {settling:bool}
            captured_ok=ok && (!strict || serial.text_decode(second,&status,context.temp_allocator,skip_unknown=true)=="" && !status.settling)
        }
    }
    if view!="" && reused {_,_=capture_call(file.port,"editor.view_mode.set",struct{mode:string}{shown.current})}
    if !captured_ok {return 1}
    return capture_report(file.port,captured,out,frames,reference,threshold,strict,again)
}

@(private)
Capture_Entry :: struct {level,text:string}
@(private)
Capture_Diagnostics :: struct {
    validation:struct {errors,loader_errors:int,messages:[]string},
    console:struct {entries:[]Capture_Entry,counts:struct {Error:int}},
    problems:[]struct {world:string,entries:[]serial.Json,evicted:int},
}

@(private)
capture_diagnostics :: proc(port:int) -> (d:Capture_Diagnostics,ok:bool) {
    text,read:=capture_call(port,"engine.diagnostics",struct{min_level:string,limit:int}{"Warning",20})
    if !read {return}
    if problem:=serial.text_decode(text,&d,context.temp_allocator,skip_unknown=true);problem!="" {
        fmt.eprintfln("mirai capture: cannot read diagnostics: %s",problem)
        return
    }
    return d,true
}

@(private)
capture_strict :: proc(d:Capture_Diagnostics,settling:bool) -> bool {
    problems:=0
    for w in d.problems {if w.world=="play" {problems+=len(w.entries)+w.evicted}}
    if !settling && d.validation.loader_errors==0 && d.console.counts.Error==0 && problems==0 {return true}
    fmt.eprintfln("mirai capture: settling %v, loader errors %d, console errors %d, play problems %d",
        settling,d.validation.loader_errors,d.console.counts.Error,problems)
    return false
}

@(private="file")
capture_report :: proc(port:int,captured,out:string,frames:int,reference:string,threshold:f64,strict:bool,again:="") -> int {
    diagnostics,read:=capture_diagnostics(port)
    if !read {return 1}
    Size :: struct {width,height:int,textures_pending,instances_drawn,instances_culled,instances_occluded:int,settling:bool,settling_reason,preset,exr:string `mirai:"optional"`}
    size:Size
    if serial.text_decode(captured,&size,context.temp_allocator,skip_unknown=true)!="" {return 1}
    if size.settling {
        advice:="automatic wait reached its limit" if frames==0 else "pass --frames 0 to wait"
        fmt.eprintfln("mirai capture: still settling (%s), %s",size.settling_reason,advice)
    }

    Repeat :: struct {png:string,ssim,max_error:f64}
    Report :: struct {
        png:string,
        exr:string `mirai:"optional"`, // with --hdr: the image before the tonemap
        width,height:int,
        textures_pending,instances_drawn,instances_culled,instances_occluded:int `mirai:"optional"`, // when it counted them
        settling:bool `mirai:"optional"`,
        preset,settling_reason:string `mirai:"optional"`,
        validation_errors,loader_errors:int,
        validation_messages:[]string,
        console:[]Capture_Entry,
        stats:image.Image_Stats,
        reference:string `mirai:"optional"`,
        diff:image.Image_Diff `mirai:"optional"`,
        repeat:Repeat `mirai:"optional"`,
    }
    report:=Report{png=out,exr=size.exr,width=size.width,height=size.height,textures_pending=size.textures_pending,instances_drawn=size.instances_drawn,instances_culled=size.instances_culled,instances_occluded=size.instances_occluded,settling=size.settling,preset=size.preset,settling_reason=size.settling_reason,validation_errors=diagnostics.validation.errors,loader_errors=diagnostics.validation.loader_errors,validation_messages=diagnostics.validation.messages,console=diagnostics.console.entries,reference=reference}
    picture,load_error:=image.image_load(out)
    if load_error!=nil {fmt.eprintfln("mirai capture: could not read %s: %s",out,image.error_message(load_error));return 1}
    report.stats,_=image.image_stats(picture,{})
    passed:=!strict || capture_strict(diagnostics,size.settling)
    if reference!="" {
        wanted,wanted_error:=image.image_load(reference)
        if wanted_error!=nil {fmt.eprintfln("mirai capture: could not read %s: %s",reference,image.error_message(wanted_error));return 2}
        diff,diff_error:=image.image_diff(picture,wanted,{})
        if diff_error!=nil {fmt.eprintfln("mirai capture: %s against %s: %s",out,reference,image.error_message(diff_error));return 2}
        report.diff=diff
        if threshold>=0 && diff.ssim<threshold {passed=false}
    }
    if again!="" {
        second,second_error:=image.image_load(again)
        if second_error!=nil {fmt.eprintfln("mirai capture: could not read %s: %s",again,image.error_message(second_error));return 1}
        diff,diff_error:=image.image_diff(picture,second,{})
        if diff_error!=nil {fmt.eprintfln("mirai capture: %s against %s: %s",out,again,image.error_message(diff_error));return 1}
        report.repeat=Repeat{again,diff.ssim,diff.max_error}
        if diff.ssim<REPEAT_SSIM {
            fmt.eprintfln("mirai capture: two captures of the same view differ (SSIM %.4f, max error %.0f/255): a threshold above %.4f compares noise",diff.ssim,diff.max_error,diff.ssim)
        }
    }
    text,_:=serial.text_encode(report,.Line,context.temp_allocator,sparse=true)
    fmt.println(serial.json_compact_in_place(text))
    return report.validation_errors>0 || !passed?1:0
}

@(private="file")
capture_call :: proc(port:int,method:string,params:any) -> (result:string,ok:bool) {return session_call("capture",port,method,params)}

// Where camera.set puts the camera: a pose, or the eye of an entity.
@(private="file")
Camera_Pose :: struct {position,target:[3]f64,fov:f64 `mirai:"optional"`}
@(private="file")
Camera_Entity :: struct {entity:string `mirai:"optional"`,fov:f64 `mirai:"optional"`}

@(private="file")
vector_parse :: proc(text:string) -> (vector:[3]f64,ok:bool) {
    parts:=strings.split(text,",",context.temp_allocator)
    if len(parts)!=3 {return}
    for part,i in parts {
        number,valid:=strconv.parse_f64(strings.trim_space(part))
        if !valid {return}
        vector[i]=number
    }
    return vector,true
}

// The named cameras of a project: its CAPTURE_PLAN_FILE, where it is.
Capture_Views :: struct {
    path:string,
    plan:Capture_Plan,
}

// The plan of the project at folder; problem says what is wrong with it and how to fix it.
capture_views_load :: proc(folder:string) -> (cameras:Capture_Views,problem:string) {
    cameras.path,_=strings.replace_all(project.path(folder,CAPTURE_PLAN_FILE,allocator=context.temp_allocator),"\\","/")
    data,read_error:=os.read_entire_file(cameras.path,context.allocator)
    if read_error!=nil {return cameras,fmt.tprintf("%s is missing: it holds the named cameras of the project, each with its scene, its camera and the threshold of its reference",cameras.path)}
    problem=capture_views_parse(string(data),&cameras)
    return
}

// The plan in text, checked as capture_views_load does.
capture_views_parse :: proc(text:string,cameras:^Capture_Views) -> (problem:string) {
    if decoded:=serial.text_decode(text,&cameras.plan);decoded!="" {return fmt.tprintf("%s: %s: it is JSON with size, frames and views",cameras.path,decoded)}
    for &v,i in cameras.plan.views {
        if v.of=="" {v.of="Scene"}
        if v.of!="Scene" && v.of!="Game" || v.of=="Scene" && len(v.steps)>0 ||
           v.of=="Game" && (len(v.position)>0 || v.fov!=0) {
            return fmt.tprintf("%s: view %d needs Scene with a camera or Game with play.step parameters",cameras.path,i+1)
        }
        for step,j in v.steps {
            if _,ok:=api.json_members(string(step));!ok {
                return fmt.tprintf("%s: view %d step %d needs a play.step object",cameras.path,i+1,j+1)
            }
        }
        if !vcs.part_valid(v.name) || !vcs.path_valid(v.scene) || len(v.position)!=len(v.target) || len(v.position)!=0 && len(v.position)!=3 || !(v.threshold>0 && v.threshold<=1) {
            return fmt.tprintf("%s: view %d: each view has a name, a scene, a threshold above 0 up to 1, and position and target of three numbers each, or neither",cameras.path,i+1)
        }
        for w in cameras.plan.views[:i] {
            if w.name==v.name {return fmt.tprintf("%s: two views are named '%s': a name picks one camera",cameras.path,v.name)}
        }
    }
    return ""
}

// The view of cameras named name; problem names those there are.
capture_view_find :: proc(cameras:Capture_Views,name:string) -> (view:Capture_View,problem:string) {
    names:=make([]string,len(cameras.plan.views),context.temp_allocator)
    for v,i in cameras.plan.views {
        if v.name==name {return v,""}
        names[i]=v.name
    }
    return {},fmt.tprintf("%s has no view '%s'; its views are %s",cameras.path,name,strings.join(names,", ",context.temp_allocator))
}

// The device counts validation errors cumulatively. One interval covers both shots of a view.
@(private)
capture_plan_check :: proc(before,after:int,repeat:bool,ssim,threshold:f64,failure:image.Error) -> (errors:int,problem:string) {
    errors=after-before
    if !repeat {return}
    if failure!=nil {
        problem=fmt.aprintf("repeat comparison failed (%s)",image.error_message(failure))
    } else if !(ssim>=threshold) {
        problem=fmt.aprintf("repeat SSIM %.4f is below the threshold %.4f",ssim,threshold)
    }
    return
}

// The views of the plan of a project, each against its reference (--plan).
@(private="file")
capture_plan :: proc(root,folder:string,mode:Build_Mode,views,references:string,write,repeat:bool,preset:string,strict:bool) -> int {
    if !os.is_file(project.path(folder,project.PROJECT_FILE,allocator=context.temp_allocator)) {
        fmt.eprintfln("mirai capture: %s is not a project (%s is missing)",folder,project.PROJECT_FILE)
        return 2
    }
    folder:=project.path_absolute(folder)
    cameras,problem:=capture_views_load(folder)
    if problem!="" {fmt.eprintfln("mirai capture: %s",problem);return 2}
    plan:=cameras.plan
    if views!="" {
        kept:=make([dynamic]Capture_View)
        for name in strings.split(views,",",context.temp_allocator) {
            v,missing:=capture_view_find(cameras,name)
            if missing!="" {fmt.eprintfln("mirai capture: %s",missing);return 2}
            append(&kept,v)
        }
        plan.views=kept[:]
    }
    references:=references
    if references=="" {references=project.path(folder,"bin/references",allocator=context.temp_allocator)}
    references=project.path_absolute(references)
    if os.make_directory_all(references)!=nil {fmt.eprintfln("mirai capture: %s could not be made",references);return 1}

    file,reused,code:=session_borrow(root,folder,mode,"capture")
    if code!=0 {return code}
    defer if !reused {session_close(folder,file,true)}
    // What the renderer counted of a capture.
    Counted :: struct {
        frame_ms,gpu_ms:f64,
        textures_pending,instances_drawn:int,
        settling:bool,
        preset,settling_reason:string `mirai:"optional"`,
    }
    // A capture of the view from its scene loaded anew, the clock at zero.
    shoot :: proc(port:int,plan:Capture_Plan,v:Capture_View,out,preset:string,strict:bool,counted:^Counted) -> (success:bool) {
        if _,ok:=capture_call(port,"scene.open",struct{path:string}{v.scene});!ok {return false}
        if v.of=="Game" {
            if _,ok:=capture_call(port,"play.start",struct{}{});!ok {return false}
        }
        defer if v.of=="Game" {
            if _,ok:=capture_call(port,"play.stop",struct{}{});!ok {success=false}
        }
        for step in v.steps {
            if _,ok:=capture_call(port,"play.step",step);!ok {return false}
        }
        if len(v.position)==3 {
            pose:=Camera_Pose{{v.position[0],v.position[1],v.position[2]},{v.target[0],v.target[1],v.target[2]},v.fov}
            if _,ok:=capture_call(port,"camera.set",pose);!ok {return false}
        }
        text,ok:=capture_call(port,"capture",capture_request(v.of,out,plan.size.x,plan.size.y,max(plan.frames,1) if v.of=="Scene" else 0,preset))
        if !ok || serial.text_decode(text,counted,context.temp_allocator,skip_unknown=true)!="" {return false}
        if strict {
            d,read:=capture_diagnostics(port)
            if !read || !capture_strict(d,counted.settling) {return false}
        }
        if v.profile || plan.profile {
            status,read:=capture_call(port,"engine.status",struct{}{})
            times:struct {app_ms,gpu_ms:f64}
            if !read || serial.text_decode(status,&times,context.temp_allocator,skip_unknown=true)!="" {return false}
            counted.frame_ms,counted.gpu_ms=times.app_ms,times.gpu_ms
        }
        return true
    }
    Result :: struct {
        name,png,reference:string,
        frame_ms,gpu_ms:f64 `mirai:"optional"`,
        validation_errors:int,
        validation_messages:[]string,
        ssim,max_error,threshold,repeat_ssim:f64,
        textures_pending,instances_drawn:int `mirai:"optional"`,
        settling:bool `mirai:"optional"`,
        preset,settling_reason:string `mirai:"optional"`,
        written,passed:bool,
        problem:string,
    }
    results:=make([dynamic]Result)
    failed:=false
    initial,valid:=capture_diagnostics(file.port)
    before:=initial.validation.errors
    if !valid {return 1}
    for v in plan.views {
        r:=Result{name=v.name,threshold=v.threshold}
        r.png,_=strings.replace_all(join(references,fmt.tprintf("%s.capture.png",v.name)),"\\","/")
        r.reference,_=strings.replace_all(join(references,fmt.tprintf("%s.png",v.name)),"\\","/")
        counted:Counted
        if !shoot(file.port,plan,v,r.png,preset,strict,&counted) {return 1}
        r.frame_ms,r.gpu_ms=counted.frame_ms,counted.gpu_ms
        r.textures_pending,r.instances_drawn=counted.textures_pending,counted.instances_drawn
        r.preset,r.settling,r.settling_reason=counted.preset,counted.settling,counted.settling_reason
        picture,load_error:=image.image_load(r.png)
        if load_error!=nil {fmt.eprintfln("mirai capture: could not read %s: %s",r.png,image.error_message(load_error));return 1}
        repeat_error:image.Error
        if repeat {
            again:=fmt.tprintf("%s.repeat.png",strings.trim_suffix(r.png,".png"))
            if !shoot(file.port,plan,v,again,preset,strict,&counted) {return 1}
            second:image.Image
            second,repeat_error=image.image_load(again)
            if repeat_error==nil {
                diff,diff_error:=image.image_diff(picture,second,{})
                r.repeat_ssim,repeat_error=diff.ssim,diff_error
            }
        }
        d,read:=capture_diagnostics(file.port)
        errors,messages:=d.validation.errors,d.validation.messages
        if !read {return 1}
        r.validation_errors,r.problem=capture_plan_check(before,errors,repeat,r.repeat_ssim,v.threshold,repeat_error)
        before,r.validation_messages=errors,messages
        switch {
        case write:
            bytes,_:=os.read_entire_file(r.png,context.temp_allocator)
            r.written=len(bytes)>0 && os.write_entire_file(r.reference,bytes)==nil
            r.passed=r.written && r.validation_errors==0 && r.problem==""
        case !os.is_file(r.reference):
            r.problem="it has no reference: make one with --write from a build whose image is good"
        case:
            wanted,wanted_error:=image.image_load(r.reference)
            if wanted_error!=nil {r.problem=fmt.aprintf("could not read %s: %s",r.reference,image.error_message(wanted_error));break}
            diff,diff_error:=image.image_diff(picture,wanted,{})
            if diff_error!=nil {r.problem=fmt.aprintf("against %s: %s",r.reference,image.error_message(diff_error));break}
            r.ssim,r.max_error=diff.ssim,diff.max_error
            r.passed=diff.ssim>=v.threshold && r.validation_errors==0 && r.problem==""
        }
        extra:=""
        if repeat && repeat_error==nil {extra=fmt.tprintf(", repeat %.4f",r.repeat_ssim)}
        if r.problem!="" {extra=fmt.tprintf("%s: %s",extra,r.problem)}
        against:=fmt.tprintf("SSIM %.4f (threshold %.4f)",r.ssim,v.threshold)
        if write {against=fmt.tprintf("reference written (threshold %.4f)",v.threshold)}
        fmt.eprintfln("mirai capture: %s: %s, %d validation errors, %s%s",v.name,r.passed?"passed":"FAILED",r.validation_errors,against,extra)
        failed||=!r.passed
        append(&results,r)
    }
    text,_:=serial.text_encode(results[:],.Line,context.temp_allocator,sparse=true)
    fmt.println(serial.json_compact_in_place(text))
    return failed?1:0
}
