package editor

import "core:encoding/base64"
import "core:fmt"
import "core:time"
import "mirai:project"
import gpu "mirai:render"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "mirai:cook/import/sources"
import "mirai:cook/textures"
import "mirai:editor/acp"
import "mirai:host"
import "mirai:platform"
import "mirai:std/base"
import "mirai:ui"

// The reference images of a message: images the user attaches to the next
// message to show what they want, dropped on the chat or chosen with the
// button of the composer. When the message is sent each one is written to
// the folder of its turn as reference-<n>.jpg, no larger than
// AI_REFERENCE_SIDE, and goes to the agent with the message itself, after
// its text.

// Whether a file is an image a message can take.
ai_reference_image :: proc(path:string) -> bool {
    extension:=strings.to_lower(filepath.ext(path),context.temp_allocator)
    for known in sources.IMAGE_EXTENSIONS {if known==extension {return true}}
    return false
}

// Attaches an image to the next message.
ai_reference_add :: proc(s:^Session,path:string) {
    m:=s.ai
    if m==nil {return}
    if m.external.operation==.Send {notify(s,"Wait for the message to send");return}
    if !ai_reference_image(path) {notify(s,"A reference is an image: PNG, JPEG, TGA, BMP, GIF or PSD");return}
    if !os.is_file(path) {notify(s,"The image could not be found");return}
    for i in 0..<m.reference_count {if base.text_get(m.references[i][:])==path {return}}
    if m.reference_count>=AI_REFERENCES {notify(s,fmt.tprintf("A message takes at most %d reference images",AI_REFERENCES));return}
    if len(path)>=AI_PATH_BYTES {notify(s,"The path of the image is too long");return}
    base.text_set(m.references[m.reference_count][:],path)
    m.reference_count+=1
    m.focus=true
}

@(private)
ai_reference_remove :: proc(m:^Ai,index:int) {
    if index<0 || index>=m.reference_count {return}
    copy(m.references[index:m.reference_count-1],m.references[index+1:m.reference_count])
    m.reference_count-=1
}

// The dialog that asks for an image to attach.
@(private)
ai_reference_ask :: proc(s:^Session) {
    images:=strings.builder_make(context.temp_allocator)
    extensions:=sources.IMAGE_EXTENSIONS
    filters:=[?]platform.Dialog_Filter{{"Images",dialog_patterns(extensions[:],&images)}}
    if !platform.dialog_show(s.app.platform,{kind=.Open_File,tag=DIALOG_AI_REFERENCE,filters=filters[:]}) {notify(s,"A file dialog is already open")}
}

@(private)
ai_reference_label :: proc(path:string,index:int) -> string {
    name:=filepath.base(path)
    if filepath.base(filepath.dir(path))=="references" {
        if strings.has_prefix(name,"viewport-") {return fmt.tprintf("Viewport %d",index+1)}
        if strings.has_prefix(name,"paste-") {return fmt.tprintf("Clipboard %d",index+1)}
    }
    return name
}

// The reference images of the next message as chips; taking one out detaches it.
@(private)
ai_references_build :: proc(s:^Session,count:int) {
    m:=s.ai;ctx:=s.gui.ctx
    remove:=-1
    for i in 0..<count {
        path:=base.text_get(m.references[i][:])
        label:=ai_reference_label(path,i)
        if ui.box(ctx,ai_chip(ctx)) {
            ui.icon(ctx,.Texture,ui.tone(ctx,"text_muted"),12)
            ai_reference_preview(s,ui.id(ctx,"preview",i+1),path,label)
            ai_chip_pin(s,ui.id(ctx,"pin_reference",i+1),AI_PIN_IMAGE,path,label)
            if ui.button(ctx,ui.id(ctx,"remove_reference",i+1),{icon=.Cross,icon_color=ui.tone(ctx,"text_muted"),icon_size=10,padding=-1,variant="ghost",width=12,height=12}).clicked {remove=i}
        }
    }
    ai_reference_remove(m,remove)
    if m.preview.ready {
        size:=m.preview.size
        w:=min(f32(size.x),max(ctx.size.x-32,1))
        if ui.popup(ctx,ui.id(ctx,"image_preview"),{side=.Above,width=w+16,padding=8}) {
            asset_image_show(s,&m.preview,ui.fixed(w*f32(size.y)/f32(size.x)))
        }
    }
}

// Writes the reference images of the next message to the folder of the
// task, each made smaller, keeping its proportion, until it fits a square of
// AI_REFERENCE_SIDE; a job compresses each one as a JPEG. Returns how many it
// started; one it cannot read is left out and said.
@(private)
ai_references_write :: proc(s:^Session,m:^Ai,task:^Ai_Task) -> int {
    written:=0
    for i in 0..<m.reference_count {
        path:=base.text_get(m.references[i][:])
        data,read:=os.read_entire_file(path,context.temp_allocator)
        if read!=nil {notify(s,fmt.tprintf("%s could not be read",filepath.base(path)));continue}
        image,error:=textures.image_decode(data,context.temp_allocator)
        if error!=.None {notify(s,fmt.tprintf("%s is not an image the editor reads",filepath.base(path)));continue}
        width,height:=ai_fit_size(image.width,image.height,AI_REFERENCE_SIDE)
        owned:=make([]u8,width*height*4,s.app.allocator)
        ai_fit_pixels(image.pixels,image.width,image.height,owned,width,height)
        write:=&task.reference_writes[written]
        host.app_png_write_wait(s.app,write)
        written+=1
        host.app_png_write_start(s.app,write,ai_task_path(s,task,ai_reference_file(written)),owned,width,height,AI_REFERENCE_QUALITY)
    }
    return written
}

// The size of an image of width by height made smaller, keeping its
// proportion, until it fits a square of side; never larger than it was.
ai_fit_size :: proc "contextless" (width,height,side:int) -> (w,h:int) {
    longest:=max(width,height)
    if longest<=side {return width,height}
    return max(width*side/longest,1),max(height*side/longest,1)
}

// An image of four bytes per pixel made smaller into out, of width by height:
// each pixel of out is the mean of the pixels of the image it covers.
ai_fit_pixels :: proc "contextless" (pixels:[]u8,source_width,source_height:int,out:[]u8,width,height:int) {
    for y in 0..<height {
        y0:=y*source_height/height
        y1:=max((y+1)*source_height/height,y0+1)
        for x in 0..<width {
            x0:=x*source_width/width
            x1:=max((x+1)*source_width/width,x0+1)
            sum:[4]int
            for sy in y0..<y1 {
                for sx in x0..<x1 {
                    at:=(sy*source_width+sx)*4
                    for c in 0..<4 {sum[c]+=int(pixels[at+c])}
                }
            }
            count:=(y1-y0)*(x1-x0)
            for c in 0..<4 {out[(y*width+x)*4+c]=u8((sum[c]+count/2)/count)}
        }
    }
}

// The file of the index-th reference image of a turn, from 1.
@(private)
ai_reference_file :: proc(index:int) -> string {return fmt.tprintf("reference-%d.jpg",index)}

// The reference images of a turn as blocks of its prompt, after its text:
// each one waits for its write. False with what failed when one cannot go.
@(private)
ai_references_content :: proc(s:^Session,task:^Ai_Task,content:^[dynamic]acp.Content) -> (problem:string,ok:bool) {
    for i in 0..<task.references {
        if error:=host.app_png_write_wait(s.app,&task.reference_writes[i]);error!=nil && !os.is_file(ai_task_path(s,task,ai_reference_file(i+1))) {return fmt.tprintf("A reference image could not be written: %s",os.error_string(error)),false}
        data,error:=os.read_entire_file(ai_task_path(s,task,ai_reference_file(i+1)),context.temp_allocator)
        if error!=nil {return "A reference image could not be read",false}
        encoded,encode_error:=base64.encode(data,allocator=context.temp_allocator)
        if encode_error!=.None {return "A reference image could not be encoded",false}
        append(content,acp.Content{kind=.Image,data=encoded,mime_type="image/jpeg"})
    }
    return "",true
}

@(private)
ai_reference_path :: proc(s:^Session,name:string) -> string {
    folder:=project.folder_path(s.project_root,.Generated,context.temp_allocator)
    dir:=fmt.tprintf("%s/%s/references",folder,AI_FOLDER)
    if os.make_directory_all(dir)!=nil {return ""}
    return fmt.tprintf("%s/%s-%d.png",dir,name,time.to_unix_nanoseconds(time.now()))
}

@(private)
ai_reference_paste :: proc(s:^Session) -> bool {
    if s.app==nil {return false}
    png:=platform.clipboard_png(s.app.platform)
    if len(png)==0 {return false}
    if s.ai.reference_count>=AI_REFERENCES {notify(s,"Too many images");return true}
    path:=ai_reference_path(s,"paste")
    if path=="" || os.write_entire_file(path,png)!=nil {notify(s,"Could not save clipboard image");return true}
    ai_reference_add(s,path)
    return true
}

// Capture the last presented viewport between frames. The draft keeps that file
// even when the camera or scene changes before the message is sent.
@(private)
ai_reference_capture :: proc(s:^Session) {
    m:=s.ai
    m.capture_next=false
    if m.reference_count>=AI_REFERENCES {notify(s,"Too many images");return}
    window:=s.viewport.window
    region:=free_region(s.gui,window)
    pixels,width,height,ok:=host.app_capture_pixels(s.app,context.temp_allocator)
    if !ok {notify(s,"Could not capture the viewport");return}
    x,y,w,h,inside:=ai_crop_rect(region,window,width,height)
    if !inside {notify(s,"Open the viewport to capture it");return}
    path:=ai_reference_path(s,"viewport")
    if path=="" {notify(s,"Could not create the screenshot folder");return}
    cut,err:=make([]u8,w*h*4,s.app.allocator)
    if err!=nil {notify(s,"Not enough memory for a screenshot");return}
    ai_crop_pixels(pixels,width,x,y,w,h,cut)
    write:host.Png_Write
    host.app_png_write_start(s.app,&write,path,cut,w,h)
    if host.app_png_write_wait(s.app,&write)!=nil {notify(s,"Could not save screenshot");return}
    ai_reference_add(s,path)
}

@(private)
ai_reference_preview :: proc(s:^Session,id:ui.Id,path,name:string) {
    ctx:=s.gui.ctx
    popup:=ui.id(ctx,"image_preview")
    look:=ui.sheet_look(ctx,"button","ghost",ui.widget_states(ctx,id))
    look.text.ellipsis=true
    if ui.button(ctx,id,{label=name,height=20,size=ui.metric(ctx,"font_small"),
        padding=-1,look=&look}).clicked {
        data,err:=os.read_entire_file(path,context.temp_allocator)
        if err!=nil {notify(s,"Could not read the image");return}
        img,decode:=textures.image_decode(data,context.temp_allocator)
        if decode!=.None {notify(s,"Could not preview the image");return}
        w,h:=ai_fit_size(img.width,img.height,480)
        pixels:=make([]u8,w*h*4,context.temp_allocator)
        ai_fit_pixels(img.pixels,img.width,img.height,pixels,w,h)
        image:=&s.ai.preview
        ai_preview_free(image)
        image.key,image.name=base.name_hash("ai_reference"),"Chat reference"
        image.size={u32(w),u32(h)}
        asset_image_pixels(s,image,pixels,w,h,1)
        if !image.ready {notify(s,"Could not display the image");return}
        anchor,_:=ui.widget_rect(ctx,id)
        ui.popup_open(ctx,popup,anchor)
    }
}

@(private)
ai_preview_free :: proc(image:^Asset_Image) {
    if image.renderer!=nil && image.texture!=0 {gpu.texture_remove(image.renderer,image.texture)}
    image^={}
}
