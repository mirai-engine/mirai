package editor

import "core:mem"
import "core:testing"
import "core:os"
import "mirai:asset"
import "mirai:editor/history"
import "mirai:host"
import gpu "mirai:render"
import "mirai:cook/textures"
import "mirai:std/base"

@(test)
the_view_of_a_scene_is_kept_at_each_size_and_shown_where_it_already_is :: proc(t:^testing.T) {
    root:=base.test_folder(t,"scene-thumbs")
    if root=="" {return}
    folder:=textures.thumbnail_folder_of(root)
    if folder=="" {return}
    p:Thumbnails
    defer {delete(p.pixels);delete(p.image);textures.thumbnail_file_destroy(&p.file)}
    id:=base.Asset_Id{0x7363,1}
    s:=new(Session)
    defer free(s)
    s.project_root,s.thumbnails,s.frame=root,&p,10
    thumbnail_scene_opened(s,id)
    testing.expect(t,p.opened==id)
    p.opened={}
    // A view in columns of red and blue, one pixel each: every cell averages them.
    pixels:=make([]u8,THUMBNAIL_CAPTURE_SIDE*THUMBNAIL_CAPTURE_SIDE*4,context.temp_allocator)
    for i in 0..<THUMBNAIL_CAPTURE_SIDE*THUMBNAIL_CAPTURE_SIDE {
        pixels[i*4+(0 if i%2==0 else 2)]=200
        pixels[i*4+3]=0
    }
    // The large cell of the scene is on screen, without an image yet.
    key:=thumbnail_scene_key(id)
    large:=thumbnail_key(mem.ptr_to_bytes(&key))
    p.cells[THUMBNAIL_SMALL_CELLS+3]={key=large,absent=textures.THUMBNAIL_CAPTURED}
    thumbnail_scene_store(&p,folder,id,pixels)

    thumbnail_scene_opened(s,id)
    testing.expect(t,p.opened=={},"keep a valid scene capture")
    cell:=p.cells[THUMBNAIL_SMALL_CELLS+3]
    testing.expect(t,cell.ready && cell.stored==textures.THUMBNAIL_CAPTURED && cell.absent==0)
    testing.expect(t,p.dirty)
    sides:=THUMBNAIL_SIDES
    for side in sides {
        image:[dynamic]u8
        defer delete(image)
        if !testing.expect(t,textures.thumbnail_load(folder,id,side,textures.THUMBNAIL_CAPTURED,&p.file,&image)) {continue}
        testing.expect_value(t,len(image),side*side*4)
        testing.expect_value(t,[4]u8{image[0],image[1],image[2],image[3]},[4]u8{100,0,100,255})
        testing.expect(t,!textures.thumbnail_load(folder,id,side,textures.THUMBNAIL_CAPTURED+1,&p.file,&image))
    }
    // Reopening an editor reads per-scene files, independent of its derived asset store.
    p.cells={}
    edits:history.Edits
    assets:host.Assets
    assets.renderer=(^gpu.Renderer)(uintptr(16))
    assets.registry.by_id=make(map[base.Asset_Id]u32,context.temp_allocator)
    assets.registry.files=make([dynamic]asset.Registry_File,2,context.temp_allocator)
    assets.registry.by_id[id]=0
    assets.registry.by_id[{1,2}]=1
    app:=host.App{assets=&assets}
    s.app,s.edits=&app,&edits
    testing.expect(t,preview_scene(s,id,40).kind==host.UI_QUAD_THUMBNAIL)
    testing.expect(t,preview_scene(s,{1,2},40).kind==.Solid)
    for side in sides {
        path:=textures.thumbnail_file(folder,id,side)
        data,err:=os.read_entire_file(path,context.temp_allocator)
        if !testing.expect(t,err==nil && len(data)>textures.THUMBNAIL_FILE_HEADER) {return}
        data[textures.THUMBNAIL_FILE_HEADER]=0xff
        testing.expect(t,os.write_entire_file(path,data)==nil)
        thumbnail_scene_opened(s,id)
        testing.expect(t,(p.opened==id)==(side==textures.THUMBNAIL_LARGE),
                       "recapture only when both sizes are unreadable")
    }
}
