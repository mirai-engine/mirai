package editor

import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"
import "mirai:asset"
import "mirai:core"
import "mirai:editor/history"
import erender "mirai:engine/render"
import "mirai:host"
import "mirai:std/base"
import "mirai:editor/kit"
import "mirai:ui"

// The families of the kinds the filters of the browser take, in the order of
// their strip and of Sort by type.
Content_Category :: enum u8 {Prefab,Mesh,Material,Scene,Texture,Animation,Sound,Ui,Plugin}
Content_Categories :: bit_set[Content_Category;u16]
CONTENT_CATEGORY_LABELS :: [Content_Category]string{.Prefab="Prefab",.Mesh="Model",.Material="Material",.Scene="Scene",.Texture="Texture",.Animation="Animation",.Sound="Sound",.Ui="UI",.Plugin="Plugins"}
// The kind whose glyph and color a filter carries; the Plugins filter has its own.
CONTENT_CATEGORY_KINDS :: [Content_Category]asset.Fourcc{.Prefab=asset.KIND_PREFAB,.Mesh=asset.KIND_MESH,.Material=asset.KIND_MATERIAL,.Scene=asset.KIND_SCENE,.Texture=asset.KIND_TEXTURE,.Animation=asset.KIND_ANIMATION,.Sound=asset.KIND_SOUND,.Ui=asset.KIND_UI,.Plugin=0}
CONTENT_PLUGIN_COLOR :: ui.Color{214,107,255,255} // of every kind of a plugin
PREFAB_ASSET_COLOR :: ui.Color{63,126,255,255}
FOLDER_COLOR :: ui.Color{198,181,154,255}

CONTENT_ROW :: f32(28)          // a row of the list
CONTENT_ROW_GAP :: f32(2)       // under it
CONTENT_CONTROL :: f32(28)      // the row of the search
CONTENT_STRIP_ROW :: f32(24)    // the row of the filters
CONTENT_STRIP_BUTTON :: f32(23) // the width of a filter: all of them fit in the narrowest panel
CONTENT_PANEL_GAP :: f32(6)     // between the rows of the browser
CONTENT_BACK_ROW :: f32(24)     // the back arrow and the breadcrumb
CONTENT_HEADER :: f32(26)       // the name of a group of Create
CONTENT_SUBHEADER :: f32(20)    // the name of a section
CONTENT_INSET :: f32(4)         // the line of Create and a group of cards from the edge
CONTENT_INDENT :: f32(14)       // of a clip or a part under the row that holds it
CONTENT_GAP :: f32(5)           // between two cards, across and down
CONTENT_SCROLLBAR :: f32(6)     // kept free at the right of the cards and the folders
CONTENT_LABEL :: f32(22)        // the footer of a card
CONTENT_LABEL_INSET :: f32(5)   // of its name
CONTENT_GRID_BOTTOM :: f32(8)   // under the last row of a grid or of the folders
CONTENT_REVIEW_BADGE :: f32(9)  // side of the mark of an asset that waits for review
CONTENT_BAR :: f32(2)           // the line of the color of a type
CONTENT_RING_WIDTH :: f32(1.5)  // the ring of the keyboard
CONTENT_FRAME :: ui.Color{34,37,45,255}      // under a thumbnail
CONTENT_FRAME_EDGE :: ui.Color{46,49,59,255} // its border
CONTENT_COLUMNS_MIN :: 2
CONTENT_COLUMNS_MAX :: 4
CONTENT_LEVELS :: CONTENT_COLUMNS_MAX-CONTENT_COLUMNS_MIN+1 // the grids; the list is the step under them
CONTENT_LEVEL_LABELS :: [CONTENT_LEVELS+1]string{"List","Compact","Medium","Large"}
CONTENT_PREVIEW_LARGE :: f32(192) // the side of the preview beside a row of the list
CONTENT_WIDTH :: f32(304)       // of the browser in its panel by default
CONTENT_RECENT :: 12
CONTENT_FAVORITES :: 64
CONTENT_HISTORY :: 64           // places Back goes through
CONTENT_CHIP :: f32(25)         // a folder over the cards
CONTENT_CHIP_GAP :: f32(4)
CONTENT_CHIP_INSET :: f32(7)
CONTENT_CHIP_ICON :: f32(14)
CONTENT_FOLDER_ROWS :: 3        // rows of folder chips shown before "+N more"
CONTENT_SPRING :: 0.4           // s an asset is held over a folder before it enters it
CONTENT_COVER_NAME :: "cover" // a texture of this name is the cover of its folder, not an asset of the browser
STAR_COLOR :: ui.Color{243,196,90,255}

// What tells the same asset apart on the sections of its relations.
CONTENT_USES_GROUP :: u64(1)
CONTENT_USERS_GROUP :: u64(2)

// The color of each type of asset: the border and the
// line under its thumbnail, its filter and its fields in Details.
asset_color :: proc "contextless" (kind:asset.Fourcc) -> ui.Color {
    switch kind {
    case asset.KIND_MESH:          return {0,255,255,255}   // Static Mesh
    case asset.KIND_SKELETON:      return {105,181,205,255} // Skeleton
    case asset.KIND_MATERIAL:      return {64,192,64,255}   // Material
    case asset.KIND_TEXTURE:       return {192,64,64,255}   // Texture
    case asset.KIND_ANIMATION:     return {80,123,72,255}   // Animation Sequence
    case asset.KIND_PREFAB:        return PREFAB_ASSET_COLOR
    case asset.KIND_SCENE:         return {255,156,0,255}   // Level
    case asset.KIND_SOUND:         return {97,85,212,255}   // Sound Wave
    case asset.KIND_SOUND_SET:     return {120,105,230,255} // Sound Cue
    case asset.KIND_UI:            return {44,89,180,255}   // Widget Blueprint
    case asset.KIND_FONT:          return {176,120,80,255}  // Font
    case asset.KIND_STRINGS:       return {148,129,224,255} // String Table
    case asset.KIND_PROMPTS:       return {220,96,140,255}
    case asset.KIND_RECORDS:       return {130,170,100,255} // Data Table
    }
    return {128,131,143,255}
}

// The color of a kind of the engine or of a plugin.
asset_kind_color :: proc(s:^Session,kind:asset.Fourcc) -> ui.Color {
    if asset_plugin_kind(s,kind)!=nil {return CONTENT_PLUGIN_COLOR}
    return asset_color(kind)
}

// The color of an asset of the registry: that of its type, that of a
// Skeletal Mesh for a mesh on a skeleton, and its own for a prefab.
asset_file_color :: proc(s:^Session,file:^asset.Registry_File) -> ui.Color {
    if file.kind==asset.KIND_MESH && asset.registry_skeleton(&s.app.assets.registry,file)!={} {return {241,163,241,255}}
    return asset_kind_color(s,file.kind)
}

// The family of an asset of the registry, as the filters of the browser take it.
content_file_category :: proc "contextless" (file:^asset.Registry_File) -> Content_Category {
    category,_:=content_category(file.kind)
    return category
}

// The icon of a kind of the engine or of a plugin, with its color: that of
// any kind for a plugin's that names none.
asset_icon :: proc(s:^Session,kind:asset.Fourcc) -> (icon:ui.Icon,color:ui.Color) {
    color=asset_kind_color(s,kind)
    if declared:=asset_plugin_kind(s,kind);declared!=nil {return declared.icon if declared.icon!=.None else asset_engine_icon(0),color}
    return asset_engine_icon(kind),color
}

// The icon of a kind of the engine.
asset_engine_icon :: proc "contextless" (kind:asset.Fourcc) -> ui.Icon {
    switch kind {
    case asset.KIND_MESH:          return .Mesh
    case asset.KIND_MATERIAL:      return .Sphere
    case asset.KIND_TEXTURE:       return .Texture
    case asset.KIND_PREFAB:        return .Prefab
    case asset.KIND_SCENE:         return .Scene
    case asset.KIND_ANIMATION:     return .Rotate
    case asset.KIND_SOUND,asset.KIND_SOUND_SET: return .Sound
    case asset.KIND_SKELETON:      return .Axis
    case asset.KIND_UI:            return .Layers
    case asset.KIND_FONT:          return .Edit
    case asset.KIND_STRINGS:       return .Split
    case asset.KIND_PROMPTS:       return .Target
    case asset.KIND_RECORDS:       return .Rows
    }
    return .Cube
}

// The type of an asset as a tooltip says it, of the engine or of a plugin.
asset_kind_label :: proc(s:^Session,kind:asset.Fourcc) -> string {
    if declared:=asset_plugin_kind(s,kind);declared!=nil {return declared.label}
    return asset_type_label(kind)
}

asset_type_label :: proc(kind:asset.Fourcc) -> string {
    switch kind {
    case asset.KIND_MESH:          return "Mesh"
    case asset.KIND_MATERIAL:      return "Material"
    case asset.KIND_TEXTURE:       return "Texture"
    case asset.KIND_PREFAB:        return "Prefab"
    case asset.KIND_SCENE:         return "Scene"
    case asset.KIND_ANIMATION:     return "Animation"
    case asset.KIND_SKELETON:      return "Skeleton"
    case asset.KIND_SOUND:         return "Sound"
    case asset.KIND_SOUND_SET:     return "Sound set"
    case asset.KIND_UI:            return "UI"
    case asset.KIND_FONT:          return "Font"
    case asset.KIND_STRINGS:       return "Texts"
    case asset.KIND_PROMPTS:       return "Prompts"
    case asset.KIND_RECORDS:       return "Records"
    }
    return "Asset"
}

// The family of a kind; engine is false for a kind of a plugin.
content_category :: proc "contextless" (kind:asset.Fourcc) -> (category:Content_Category,engine:bool) {
    switch kind {
    case asset.KIND_MESH,asset.KIND_SKELETON: return .Mesh,true
    case asset.KIND_MATERIAL: return .Material,true
    case asset.KIND_TEXTURE:  return .Texture,true
    case asset.KIND_ANIMATION:return .Animation,true
    case asset.KIND_PREFAB:   return .Prefab,true
    case asset.KIND_SCENE:    return .Scene,true
    case asset.KIND_SOUND,asset.KIND_SOUND_SET: return .Sound,true
    case asset.KIND_UI,asset.KIND_FONT,asset.KIND_STRINGS,asset.KIND_PROMPTS: return .Ui,true
    }
    return .Plugin,false
}

Content_Mode :: enum u8 {Grid,List}
Content_Sort :: enum u8 {Name,Recent,Type}
CONTENT_SORT_LABELS :: [Content_Sort]string{.Name="Name (A–Z)",.Recent="Recent first",.Type="Type"}

// How the content browser shows the assets, as the editor keeps it between
// sessions (preferences.odin).
Content_View :: struct {
    mode:Content_Mode, // the size decides it: past the most columns the grid is the list
    columns:int,       // of the grid
    show_parts:bool,   // the parts of imports show in their folders too (content_part)
    folder_only:bool,  // only what is right in the folder shown, not in those below
    sort:Content_Sort,
}

CONTENT_VIEW_DEFAULT :: Content_View{columns=CONTENT_COLUMNS_MAX,sort=.Type}
CONTENT_DEFAULT_EXCLUDE :: Content_Categories{.Texture,.Animation,.Sound,.Ui,.Plugin}
CONTENT_FILTERS_DEFAULT :: Content_Filters{exclude=CONTENT_DEFAULT_EXCLUDE}

// What a user marks in the browser of a project, kept in its .mirai folder
// (preferences.odin), by id: a file that moves keeps its marks.
Content_Marks :: struct {
    recent:[CONTENT_RECENT]base.Asset_Id,      // the last used first; a zero ends them
    favorites:[CONTENT_FAVORITES]base.Asset_Id,
}

// Where the browser is: a folder of the assets, "" for the root.
Content_At :: struct {
    length:int,
    folder:[API_PATH_BYTES]u8,
}

// Which assets show; all of them while nothing is on.
Content_Filters :: struct {
    include,exclude:Content_Categories, // no include: every family
    starred:bool,        // only the favorites
    in_scene:bool,       // only what the open scene uses
    unused:bool,         // only what nothing references
}

// Where the browser of a project was left, as the file of its marks keeps it
// (preferences.odin): written from Content and read back into it. The search
// is not kept: it is what is being looked for now.
Content_Navigation :: struct {
    place:[API_PATH_BYTES]u8 `mirai:"text"`, // Content.place
    at:[API_PATH_BYTES]u8 `mirai:"text"`,    // Content.at
    using filters:Content_Filters,
}

// A clip of a library: an .anim and the name of one of its clips in Content.clip_text.
Content_Clip :: struct {
    library:base.Asset_Id,
    start,length:u32,
}

// A part of an import (owner) as Registry.files has it (file), sorted by owner.
@(private)
Content_Part :: struct {
    owner:base.Asset_Id,
    file:i32,
}

// A card of the grid or a row of the list.
@(private)
Content_Card :: struct {
    file:i32,     // of Registry.files
    clip:i32,     // of Content.clips +1: a clip of the library of file; 0: the file itself
    name:string,  // inside a path of the registry or Content.clip_text: valid until either changes
    holds:bool,   // an .anim with clips or the owner of parts: an arrow shows them (open)
    open:bool,
    part:bool,    // shown after its owner
}

// A folder over the cards: with a chain of folders that hold only the next
// one, the last of them.
@(private)
Content_Folder :: struct {
    path:string,  // under the assets, inside a path of the registry
    from:int,     // where what its chip says starts in path: after the folder shown
    count:int,    // assets in it and below that the filters take, or hidden folders on a +N more chip
    cover:i32,    // in Registry.files +1; 0: none
    width:f32,
    expand:i8,    // 0: folder, +1: "+N more", -1: "Less"
}

@(private)
Content_Line_Kind :: enum u8 {Folders,Label,Cards,Create}

// A line of the browser, of a height of Content.heights.
@(private)
Content_Line :: struct {
    kind:Content_Line_Kind,
    group:u64,       // of cards: what tells them from those of a folder (content_card_key), or 0
    name:string,     // of a label
    first,count:i32, // Cards: of Content.cards; Folders: of Content.folders
    after:f32,       // the room under it
}

// A file of the registry, or a folder of it (index -1, its path with the slash at its end).
@(private)
Content_Entry :: struct {
    path:string,
    index:i32,
    taken:bool, // the filters and the search take the file
}

// What the lines of the browser build from, besides the Content they go into.
@(private)
Content_Build :: struct {
    registry:^asset.Registry,
    plugins:^Providers,
    filter:string,
    columns:int,
}

@(storage)
Content :: struct {
    filter:[64]u8,
    filter_length:int,
    using filters:Content_Filters,
    selection_only:bool,           // only what the selection of the viewport uses
    view:Content_View,
    marks:Content_Marks,
    selected:base.Asset_Id,        // the last clicked
    selected_clip:i32,             // of selected, as Content_Card.clip
    picked:[dynamic]base.Asset_Id, // selected too, with Ctrl or Shift
    scroll:f32,
    at:Content_At,                 // the folder shown
    history:[dynamic]Content_At,   // where Back goes, the last first out
    trail:[dynamic]base.Asset_Id,  // the assets the relations go through; empty: the folder shown
    lines:[dynamic]Content_Line,
    heights:[dynamic]f32,
    cards:[dynamic]Content_Card,
    folders:[dynamic]Content_Folder,
    folders_expanded:bool,         // all folder chips show instead of capping at CONTENT_FOLDER_ROWS
    key:[9]u64,
    revision:u64,
    referenced:[dynamic]base.Asset_Id, // sorted: what an asset depends on
    registry_key:[3]u64,
    parts:[dynamic]Content_Part,   // of the registry, read with what is referenced
    variants:[dynamic]Content_Part, // of the prefabs of the registry: a prefab whose base is the owner
    clips:[dynamic]Content_Clip,   // of the libraries of the registry
    clip_text:[dynamic]u8,
    clips_key:[3]u64,              // of the registry they were read from
    scene_used:[dynamic]u32,       // sorted, of Registry.files: what the open scene references, transitively
    scene_key:[4]u64,
    selection_used:[dynamic]u32,   // sorted, of Registry.files: what the selection uses and what that uses
    selection_key:[4]u64,
    unfolded:[dynamic]base.Asset_Id, // libraries whose clips show and owners whose parts show
    focus_search:bool,             // the search takes the keyboard on the next frame
    card_focus:ui.Id,              // the card that had the keyboard when the browser was last built
    focus_asset:base.Asset_Id,     // the asset of card_focus; zero for a clip of a library
    reveal:base.Asset_Id,          // shown, selected and focused on the next frame
    menu_lockable:bool,
    menu:base.Asset_Id,            // the asset whose card opened the menu
    clipboard:[dynamic]base.Asset_Id, // what Copy or Cut took for Paste
    clipboard_cut:bool,            // Paste moves them instead of copying them
    jump:[API_PATH_BYTES]u8,       // the folder the menu of the breadcrumb goes from
    jump_length:int,
    jump_above:bool,               // the menu lists jump and the folders above it, not those in it
    spring:ui.Id,                  // the folder an asset is held over
    spring_since:f64,              // Context.time it came over it
    sprung:bool,                   // the asset carried entered a folder: let go over the cards, it moves there
    place:[API_PATH_BYTES]u8,      // the folder of what was clicked last: where the + of Create makes
    place_length:int,
    create_into:[API_PATH_BYTES]u8, // the folder the menu of Create makes in
    create_into_length:int,
    create_on_folder:bool,         // the menu of Create opened on the folder create_into: it also renames, copies and moves it
    creating:bool,                 // a line names what Create makes in create_folder
    create_kind:asset.Fourcc,
    create_folder:[API_PATH_BYTES]u8,
    create_folder_length:int,
    create_name:[ASSET_CREATE_NAME]u8,
    create_name_length:int,
    create_edit:bool,              // the name takes the keyboard on the next frame
    created:base.Asset_Id,         // made by Create: selected and opened once the registry has it
    rename:[API_PATH_BYTES]u8,     // the asset or folder the line renames instead of making one; empty: it makes one
    rename_length:int,
    renaming:base.Asset_Id,        // of the asset it renames; zero for a folder
    restore:bool,                  // the registry changed or the navigation was read: checked against the registry when the browser is built
}

CONTENT_DEFAULT :: Content{filters=CONTENT_FILTERS_DEFAULT,view=CONTENT_VIEW_DEFAULT}

// The columns a view asks for, whatever the file of the preferences says.
@(private)
content_columns :: proc "contextless" (view:Content_View) -> int {return clamp(view.columns,CONTENT_COLUMNS_MIN,CONTENT_COLUMNS_MAX)}

// The step of the zoom of a view: 0 the list, then one for each count of
// columns from the most to the fewest.
@(private)
content_level :: proc "contextless" (view:Content_View) -> int {
    if view.mode==.List {return 0}
    return CONTENT_COLUMNS_MAX-content_columns(view)+1
}

@(private)
content_level_set :: proc "contextless" (view:^Content_View,level:int) {
    if level<=0 {
        view.mode=.List
        return
    }
    view.mode,view.columns=.Grid,clamp(CONTENT_COLUMNS_MAX-level+1,CONTENT_COLUMNS_MIN,CONTENT_COLUMNS_MAX)
}

// notches of Ctrl+wheel: each one a step of content_level, up to fewer and
// larger cells; the list is the smallest.
content_zoom :: proc(view:^Content_View,notches:f32) {
    if notches==0 {return}
    steps:=int(math.round(notches))
    if steps==0 {steps=1 if notches>0 else -1}
    content_level_set(view,clamp(content_level(view^)+steps,0,CONTENT_LEVELS))
}

// The columns of the cells in a width and the side of each.
@(private)
content_cells :: proc(view:Content_View,width:f32) -> (columns:int,cell:f32) {
    room:=max(width,1)
    if view.mode==.List {return 1,room}
    columns=content_columns(view)
    cell=max((room-f32(columns-1)*CONTENT_GAP)/f32(columns),1)
    return
}

// The height of a card: its square picture, the line of its type and its footer.
@(private)
content_card_height :: proc(view:Content_View,cell:f32) -> f32 {
    return CONTENT_ROW if view.mode==.List else cell+CONTENT_BAR+CONTENT_LABEL
}

// The room under a row of cards.
@(private)
content_row_after :: proc(view:Content_View,last:bool) -> f32 {
    if view.mode==.List {return CONTENT_ROW_GAP}
    return CONTENT_GRID_BOTTOM if last else CONTENT_GAP
}

@(private)
content_line_height :: proc(view:Content_View,line:Content_Line,width:f32) -> f32 {
    switch line.kind {
    case .Folders: return CONTENT_CHIP+line.after
    case .Label:   return CONTENT_SUBHEADER+line.after
    case .Create:  return CONTENT_ROW+line.after
    case .Cards:
        _,cell:=content_cells(view,width)
        return content_card_height(view,cell)+line.after
    }
    return 0
}

// Whether an asset is selected: the last clicked, or one Ctrl or Shift added.
content_selected :: proc(c:^Content,id:base.Asset_Id) -> bool {
    return id!={} && (c.selected==id || slice.contains(c.picked[:],id))
}

content_selected_count :: proc(c:^Content) -> int {return len(c.picked)+(1 if c.selected!={} else 0)}

// A click on an asset selects it alone; with add (Ctrl or Shift) it joins
// the selection, or leaves it if it was there.
@(private)
content_select :: proc(c:^Content,id:base.Asset_Id,add:bool) {
    if !add {
        clear(&c.picked)
        c.selected,c.selected_clip=id,0
        return
    }
    if c.selected==id && c.selected_clip==0 {
        c.selected={}
        if len(c.picked)>0 {c.selected=pop(&c.picked)}
        return
    }
    if at,found:=slice.linear_search(c.picked[:],id);found {
        ordered_remove(&c.picked,at)
        return
    }
    if c.selected!={} && c.selected_clip==0 {append(&c.picked,c.selected)}
    c.selected,c.selected_clip=id,0
}

@(private)
content_select_clear :: proc(c:^Content) {
    clear(&c.picked)
    c.selected,c.selected_clip={},0
}

// An asset left the registry: it leaves the selection.
content_unselect :: proc(c:^Content,id:base.Asset_Id) {
    if at,found:=slice.linear_search(c.picked[:],id);found {ordered_remove(&c.picked,at)}
    if c.selected!=id {return}
    c.selected,c.selected_clip={},0
    if len(c.picked)>0 {c.selected=pop(&c.picked)}
}

// An asset was used: placed, opened or assigned. Recent shows it first.
content_used :: proc(s:^Session,id:base.Asset_Id) {
    if s.content==nil || id=={} {return}
    m:=&s.content.marks
    at:=len(m.recent)-1
    for other,i in m.recent {
        if other==id || other=={} {at=i;break}
    }
    copy(m.recent[1:at+1],m.recent[:at])
    m.recent[0]=id
    s.content.revision+=1
}

content_favorite :: proc(m:^Content_Marks,id:base.Asset_Id) -> bool {
    if id=={} {return false}
    _,found:=slice.linear_search(m.favorites[:],id)
    return found
}

// Stars an asset or takes its star away; the list keeps its order and has no
// holes.
content_favorite_toggle :: proc(c:^Content,id:base.Asset_Id) {
    m:=&c.marks
    c.revision+=1
    if at,found:=slice.linear_search(m.favorites[:],id);found {
        copy(m.favorites[at:],m.favorites[at+1:])
        m.favorites[len(m.favorites)-1]={}
        return
    }
    for &slot in m.favorites {
        if slot=={} {slot=id;return}
    }
}

@(private)
content_has_prefix_fold :: proc(text,prefix:string) -> bool {
    return len(prefix)<=len(text) && strings.equal_fold(text[:len(prefix)],prefix)
}

// How well a token of the search names a file; -1 when it does not. Whatever
// starts its name comes first, then a word of its name, a part of it, its
// folder, and last the name of one of its clips.
@(private)
content_token_score :: proc(c:^Content,file:^asset.Registry_File,name,token:string) -> int {
    if content_has_prefix_fold(name,token) {return 4}
    for i in 0..<len(name) {
        if name[i]=='_' && content_has_prefix_fold(name[i+1:],token) {return 3}
    }
    if base.contains_fold(name,token) {return 2}
    if base.contains_fold(content_folder_of(file.path),token) {return 1}
    if content_clip_matches(c,file.id,token) {return 1}
    return -1
}

// What a search scores a file: -1 unless every token names it.
@(private)
content_score :: proc(c:^Content,file:^asset.Registry_File,filter:string) -> int {
    name:=asset_name(file.path)
    total:=0
    rest:=filter
    for token in strings.fields_iterator(&rest) {
        score:=content_token_score(c,file,name,token)
        if score<0 {return -1}
        total+=score
    }
    return total
}

// Whether a token of a search is in the name of a clip.
@(private)
content_clip_found :: proc(name,filter:string) -> bool {
    rest:=filter
    for token in strings.fields_iterator(&rest) {
        if base.contains_fold(name,token) {return true}
    }
    return false
}

// Whether the filters of kinds take a file. An explicit include wins over
// exclude; search, Favorites, selection and relations bypass exclude so no
// asset disappears when asked for directly.
@(private)
content_file_taken :: proc(c:^Content,file:^asset.Registry_File,bypass_exclude:=false) -> bool {
    category:=content_file_category(file)
    if c.include!={} {return category in c.include}
    return bypass_exclude || category not_in c.exclude
}

// Whether a file is the cover of its folder.
@(private)
content_cover :: proc(file:^asset.Registry_File) -> bool {
    return file.kind==asset.KIND_TEXTURE && asset_name(file.path)==CONTENT_COVER_NAME
}

// The cover of the folder of prefix (its path with the slash at its end), as
// Content_Folder.cover.
@(private)
content_cover_of :: proc(registry:^asset.Registry,prefix:string) -> i32 {
    file,found:=asset.registry_find_path(registry,fmt.tprintf("%s%s.tex",prefix,CONTENT_COVER_NAME))
    if !found || !content_cover(file) {return 0}
    return content_file_index(registry,file)+1
}

// Whether a file is a part of an import: its header names an owner
// (asset.Header.owner), which the importer gives only to what is surely of
// that model alone, and the owner is in the registry. The browser shows a part
// after its owner and hides it from its folder.
@(private)
content_part :: proc(registry:^asset.Registry,file:^asset.Registry_File) -> bool {
    if file.state!=.Asset || file.owner=={} || file.owner==file.id {return false}
    owner,found:=asset.registry_find(registry,file.owner)
    return found && owner.state==.Asset
}

// What the registry has, read again when it changes: what some asset depends
// on and the parts of each owner.
@(private)
content_registry_read :: proc(c:^Content,registry:^asset.Registry,types:^asset.Types=nil) {
    key:=[3]u64{u64(uintptr(raw_data(registry.files))),registry.revision,u64(len(registry.files))}
    if key==c.registry_key {return}
    c.registry_key=key
    clear(&c.referenced)
    clear(&c.parts)
    clear(&c.variants)
    for &file,at in registry.files {
        append(&c.referenced,..asset.registry_dependencies(registry,&file))
        if file.kind!=asset.KIND_SKELETON && content_part(registry,&file) {append(&c.parts,Content_Part{file.owner,i32(at)})}
        if base_id:=content_variant_base(registry,types,&file);base_id!={} {append(&c.variants,Content_Part{base_id,i32(at)})}
    }
    slice.sort_by(c.referenced[:],proc(a,b:base.Asset_Id) -> bool {return a[0]<b[0] || a[0]==b[0] && a[1]<b[1]})
    // The parts of an owner keep the order of their paths.
    by_owner :: proc(a,b:Content_Part) -> bool {return a.owner[0]<b.owner[0] || a.owner[0]==b.owner[0] && (a.owner[1]<b.owner[1] || a.owner[1]==b.owner[1] && a.file<b.file)}
    slice.sort_by(c.parts[:],by_owner)
    slice.sort_by(c.variants[:],by_owner)
    c.restore=true
    c.revision+=1
}

// What the open scene references, read again when the registry or the scene
// changes.
@(private)
content_scene_read :: proc(c:^Content,registry:^asset.Registry,scene:base.Asset_Id) {
    key:=[4]u64{u64(uintptr(raw_data(registry.files))),registry.revision,u64(scene[0]),u64(scene[1])}
    if key==c.scene_key {return}
    c.scene_key=key
    asset.registry_closure(registry,scene,&c.scene_used)
    c.revision+=1
}

// The assets the selection of the viewport holds and what they use, in the
// files of the registry.
@(private)
content_selection_set :: proc(c:^Content,registry:^asset.Registry,ids:[]base.Asset_Id) {
    clear(&c.selection_used)
    closure:=make([dynamic]u32,context.temp_allocator)
    for id in ids {
        at,known:=registry.by_id[id]
        if !known {continue}
        append(&c.selection_used,at)
        asset.registry_closure(registry,id,&closure)
        append(&c.selection_used,..closure[:])
    }
    slice.sort(c.selection_used[:])
    resize(&c.selection_used,len(slice.unique(c.selection_used[:])))
    c.revision+=1
}

// What the selection of the viewport uses, read again when it, the registry or
// the document changes, and only while its toggle is on.
@(private)
content_selection_read :: proc(s:^Session,c:^Content,w:core.World_Ref,registry:^asset.Registry) {
    if !c.selection_only || s.selection==nil {return}
    key:=[4]u64{u64(uintptr(raw_data(registry.files))),registry.revision,s.selection.serial,history.edits_state(s.edits) if s.edits!=nil else 0}
    if key==c.selection_key {return}
    c.selection_key=key
    ids:=make([dynamic]base.Asset_Id,context.temp_allocator)
    if w.info!=nil {
        for e in s.selection.entities {
            host.entity_asset_ids(w,e,&ids)
            if link,found:=prefab_link_of(w,e);found {append(&ids,link.asset)}
        }
    }
    content_selection_set(c,registry,ids[:])
}

// The parts of an owner, in the order of their paths.
@(private)
content_parts_of :: proc(c:^Content,owner:base.Asset_Id) -> []Content_Part {return content_owned(c.parts[:],owner)}

@(private)
content_owned :: proc(list:[]Content_Part,owner:base.Asset_Id) -> []Content_Part {
    first,_:=slice.binary_search_by(list,owner,proc(part:Content_Part,owner:base.Asset_Id) -> slice.Ordering {
        a:=part.owner
        if a[0]<owner[0] || a[0]==owner[0] && a[1]<owner[1] {return .Less}
        return .Greater
    })
    last:=first
    for last<len(list) && list[last].owner==owner {last+=1}
    return list[first:last]
}

// The base of a prefab that is a variant; zero for any other file. Only a
// prefab that needs another is read, once per change of the registry.
@(private)
content_variant_base :: proc(registry:^asset.Registry,types:^asset.Types,file:^asset.Registry_File) -> base.Asset_Id {
    if types==nil || !asset.registry_prefab(file) {return {}}
    nests:=false
    for id in asset.registry_dependencies(registry,file) {
        if dependency,found:=asset.registry_find(registry,id);found && asset.registry_prefab(dependency) {nests=true;break}
    }
    if !nests {return {}}
    raw,read_err:=asset.registry_read(registry,file.path,context.temp_allocator)
    if read_err!=.None {return {}}
    scene:asset.Scene
    if asset.scene_read(&scene,types,raw,context.temp_allocator)!=.None {return {}}
    base_id,_:=asset.prefab_variant_base(&scene)
    return base_id
}

// Whether an asset is used by another. Levels can be opened directly.
@(private)
content_referenced :: proc(c:^Content,file:^asset.Registry_File) -> bool {
    if file.kind==asset.KIND_SCENE {return true}
    _,found:=slice.binary_search_by(c.referenced[:],file.id,proc(a,b:base.Asset_Id) -> slice.Ordering {
        if a==b {return .Equal}
        return .Less if a[0]<b[0] || a[0]==b[0] && a[1]<b[1] else .Greater
    })
    return found
}

@(private)
content_clip_name :: proc(c:^Content,clip:int) -> string {
    at:=c.clips[clip]
    return string(c.clip_text[at.start:][:at.length])
}

// Reads the names of the clips of every library again when the files of the
// registry changed; what is loaded does not change them.
@(private)
content_clips_read :: proc(c:^Content,a:^host.Assets) {
    key:=[3]u64{u64(uintptr(raw_data(a.registry.files))),a.registry.revision,u64(len(a.registry.files))}
    if key==c.clips_key {return}
    c.clips_key=key
    clear(&c.clips)
    clear(&c.clip_text)
    for &file in a.registry.files {
        if file.state!=.Asset || file.kind!=asset.KIND_ANIMATION {continue}
        data:asset.Asset
        if host.assets_file(a,file.id,asset.KIND_ANIMATION,&data)!=.None {continue}
        if view,error:=asset.animation_view(&data,&a.types);error==.None {
            for &clip in view.clips {
                name:=base.text_get(clip.name[:])
                append(&c.clips,Content_Clip{file.id,u32(len(c.clip_text)),u32(len(name))})
                append(&c.clip_text,..transmute([]u8)name)
            }
        }
        asset.asset_close(&data)
    }
    c.revision+=1
}

// Shows or hides the clips of a library or the parts of an owner.
@(private)
content_unfold :: proc(c:^Content,id:base.Asset_Id) {
    if at,found:=slice.linear_search(c.unfolded[:],id);found {unordered_remove(&c.unfolded,at)} else {append(&c.unfolded,id)}
    c.revision+=1
}

// Whether a search finds a library by one of its clips.
@(private)
content_clip_matches :: proc(c:^Content,library:base.Asset_Id,filter:string) -> bool {
    if filter=="" {return false}
    for clip,k in c.clips {
        if clip.library==library && base.contains_fold(content_clip_name(c,k),filter) {return true}
    }
    return false
}

// Whether the browser lists a file at all, whatever the filters say.
@(private)
content_listed :: proc(b:^Content_Build,file:^asset.Registry_File) -> bool {
    if file.state!=.Asset || file.kind==asset.KIND_SKELETON || !asset.registry_listed(file) || content_cover(file) {return false}
    _,engine:=content_category(file.kind)
    return engine || asset_declared(b.plugins,file.kind)!=nil || asset_document_declared(b.plugins,file.kind)
}

// Whether the search and the filters take a file. A part of an import shows
// in its folder only while a search finds it, Show parts of imports is on, a
// filter names assets one by one (the favorites, what the scene or the
// selection uses) or the filters of kinds leave its owner out; marked: what
// the relations of an asset name, which show it always. What a scene makes of
// itself shows with the Plugins filter or a search.
@(private)
content_taken :: proc(c:^Content,b:^Content_Build,file:^asset.Registry_File,marked:bool=false) -> bool {
    searching:=b.filter!=""
    bypass:=searching || marked || c.starred || c.selection_only
    if !content_file_taken(c,file,bypass) || c.unused && content_referenced(c,file) {return false}
    if declared:=asset_declared(b.plugins,file.kind);declared!=nil && declared.scene_data && !searching && .Plugin not_in c.include {return false}
    index:=u32(content_file_index(b.registry,file))
    uses :: proc(used:[]u32,index:u32) -> bool {
        _,found:=slice.binary_search(used,index)
        return found
    }
    if c.selection_only && !uses(c.selection_used[:],index) || c.in_scene && !uses(c.scene_used[:],index) || c.starred && !content_favorite(&c.marks,file.id) {return false}
    if searching {return content_score(c,file,b.filter)>=0}
    if marked || c.selection_only || c.in_scene || c.starred || c.view.show_parts || !content_part(b.registry,file) {return true}
    owner,_:=asset.registry_find(b.registry,file.owner)
    return !content_file_taken(c,owner,false)
}

@(private)
content_file_index :: proc(registry:^asset.Registry,file:^asset.Registry_File) -> i32 {
    return i32((uintptr(file)-uintptr(raw_data(registry.files)))/size_of(asset.Registry_File))
}

// Whether a filter leaves assets out.
@(private)
content_filtering :: proc(c:^Content) -> bool {return c.filters!={} || c.selection_only}

// The cards of files, each library followed by its clips while it is open or
// a search finds them, and each owner by its parts while it is open.
@(private)
content_cards_add :: proc(c:^Content,b:^Content_Build,files:[]i32) {
    registry:=b.registry
    for index in files {
        file:=&registry.files[index]
        at:=len(c.cards)
        append(&c.cards,Content_Card{file=index,name=asset_name(file.path)})
        open:=slice.contains(c.unfolded[:],file.id)
        // A prefab opens to its variants; the parts of its import show in their folders.
        parts:=content_owned(c.variants[:],file.id) if asset.registry_prefab(file) else content_parts_of(c,file.id)
        if len(parts)>0 {
            c.cards[at].holds,c.cards[at].open=true,open
            if open {
                for part in parts {append(&c.cards,Content_Card{file=part.file,name=asset_name(registry.files[part.file].path),part=true})}
            }
        }
        if file.kind!=asset.KIND_ANIMATION {continue}
        for clip,k in c.clips {
            if clip.library!=file.id {continue}
            c.cards[at].holds,c.cards[at].open=true,open
            clip_name:=content_clip_name(c,k)
            if b.filter!="" ? !content_clip_found(clip_name,b.filter) : !open {continue}
            append(&c.cards,Content_Card{file=index,clip=i32(k+1),name=clip_name})
        }
    }
}

// The cards from first on, in rows of the columns.
@(private)
content_rows_add :: proc(c:^Content,first,columns:int,group:u64=0) {
    end:=len(c.cards)
    for at:=first;at<end;at+=columns {
        append(&c.lines,Content_Line{kind=.Cards,group=group,first=i32(at),count=i32(min(columns,end-at)),after=content_row_after(c.view,at+columns>=end)})
    }
}

// The entries from prefix on (a folder with the slash at its end, or "" for
// the root): a folder is a run of them, sorted by path.
@(private)
content_under :: proc(entries:[]Content_Entry,prefix:string) -> []Content_Entry {
    if prefix=="" {return entries}
    first:=0
    for first<len(entries) && !strings.has_prefix(entries[first].path,prefix) {first+=1}
    last:=first
    for last<len(entries) && strings.has_prefix(entries[last].path,prefix) {last+=1}
    return entries[first:last]
}

@(private)
Content_Child :: struct {path:string,entries:[]Content_Entry}

// The folders right under prefix, each with the entries under it, and whether
// a file is there too.
@(private)
content_children :: proc(entries:[]Content_Entry,prefix:string) -> (found:[]Content_Child,files:bool) {
    children:=make([dynamic]Content_Child,context.temp_allocator)
    for i:=0;i<len(entries); {
        slash:=strings.index_byte(entries[i].path[len(prefix):],'/')
        if slash<0 {
            files||=entries[i].index>=0
            i+=1
            continue
        }
        folder:=entries[i].path[:len(prefix)+slash+1]
        j:=i+1
        for j<len(entries) && strings.has_prefix(entries[j].path,folder) {j+=1}
        append(&children,Content_Child{path=folder[:len(folder)-1],entries=entries[i:j]})
        i=j
    }
    return children[:],files
}

// What the chip of a folder says: its path from the folder shown.
@(private)
content_folder_label :: proc(folder:Content_Folder) -> string {
    label,_:=strings.replace_all(folder.path[folder.from:],"/"," / ",context.temp_allocator)
    return label
}

// The folders right under prefix as chips that fill the width: those that
// hold what the filters take and, when no narrowing filter is on, truly empty
// folders too. Capped at CONTENT_FOLDER_ROWS rows with a "+N more" chip until
// expanded.
@(private)
content_folders_add :: proc(c:^Content,b:^Content_Build,entries:[]Content_Entry,prefix:string,width:f32,font:^ui.Font,size:f32) {
    chips:=make([dynamic]Content_Folder,context.temp_allocator)
    narrowed:=c.include!={} || c.starred || c.in_scene || c.unused || c.selection_only
    children,_:=content_children(entries,prefix)
    for child in children {
        count,total:=0,0
        folder:=false
        for entry in child.entries {
            if entry.index>=0 {total+=1}
            if entry.taken {count+=1}
            folder||=entry.index<0
        }
        if count==0 && (narrowed || !folder || total>0) {continue}
        last:=child
        for {
            inner,files:=content_children(last.entries,fmt.tprintf("%s/",last.path))
            if files || len(inner)!=1 {break}
            last=inner[0]
        }
        chip:=Content_Folder{path=last.path,from=len(prefix),count=count,cover=content_cover_of(b.registry,fmt.tprintf("%s/",last.path))}
        chip.width=2*CONTENT_CHIP_INSET+CONTENT_CHIP_ICON+2*CONTENT_CHIP_GAP
        if font!=nil {chip.width+=ui.text_width(font,content_folder_label(chip),size)+ui.text_width(font,fmt.tprint(count),size)+2}
        chip.width=min(chip.width,width)
        append(&chips,chip)
    }
    if len(chips)==0 {return}
    chip_width :: proc(font:^ui.Font,label:string,size,width:f32) -> f32 {
        w:=2*CONTENT_CHIP_INSET+4
        if font!=nil {w+=ui.text_width(font,label,size)}
        return min(w,width)
    }
    rows:=0
    for first:=0;first<len(chips); {
        used:=chips[first].width
        end:=first+1
        for end<len(chips) && used+CONTENT_CHIP_GAP+chips[end].width<=width {
            used+=CONTENT_CHIP_GAP+chips[end].width
            end+=1
        }
        rows+=1
        first=end
    }
    overflow:=rows>CONTENT_FOLDER_ROWS
    if overflow && c.folders_expanded {
        append(&chips,Content_Folder{width=chip_width(font,"Less",size,width),expand=-1})
    }
    row:=0
    for first:=0;first<len(chips); {
        used:=chips[first].width
        end:=first+1
        for end<len(chips) && used+CONTENT_CHIP_GAP+chips[end].width<=width {
            used+=CONTENT_CHIP_GAP+chips[end].width
            end+=1
        }
        row+=1
        capped:=overflow && !c.folders_expanded && row==CONTENT_FOLDER_ROWS && end<len(chips)
        start:=len(c.folders)
        if capped {
            more:=Content_Folder{count=len(chips)-end,expand=1}
            more.width=chip_width(font,fmt.tprintf("+%d more",more.count),size,width)
            for end>first && used+CONTENT_CHIP_GAP+more.width>width {
                end-=1
                used-=chips[end].width+(CONTENT_CHIP_GAP if end>first else 0)
                more.count=len(chips)-end
                more.width=chip_width(font,fmt.tprintf("+%d more",more.count),size,width)
            }
            for chip in chips[first:end] {append(&c.folders,chip)}
            append(&c.folders,more)
            used=more.width if end==first else used+CONTENT_CHIP_GAP+more.width
            count:=len(c.folders)-start
            for &chip in c.folders[start:] {chip.width+=(width-used)/f32(count)}
            append(&c.lines,Content_Line{kind=.Folders,first=i32(start),count=i32(count),after=CONTENT_GRID_BOTTOM})
            break
        }
        for chip in chips[first:end] {append(&c.folders,chip)}
        count:=len(c.folders)-start
        for &chip in c.folders[start:] {chip.width+=(width-used)/f32(count)}
        append(&c.lines,Content_Line{kind=.Folders,first=i32(start),count=i32(count),after=CONTENT_CHIP_GAP if end<len(chips) else CONTENT_GRID_BOTTOM})
        first=end
    }
}

// Whether a name goes before another, without minding upper and lower case.
@(private)
content_name_before :: proc(a,b:string) -> bool {
    lower :: proc(c:u8) -> u8 {return c+32 if c>='A' && c<='Z' else c}
    for i in 0..<min(len(a),len(b)) {
        if x,y:=lower(a[i]),lower(b[i]);x!=y {return x<y}
    }
    return len(a)<len(b)
}

// A file among others in the order they show: its rank first, then its name.
@(private)
Content_Ranked :: struct {file:i32,rank:int,name:string}

// The cards of files in the order of their rank.
@(private)
content_ranked_add :: proc(c:^Content,b:^Content_Build,ranked:[]Content_Ranked,group:u64=0) {
    slice.sort_by(ranked,proc(x,y:Content_Ranked) -> bool {
        if x.rank!=y.rank {return x.rank<y.rank}
        if content_name_before(x.name,y.name) {return true}
        return !content_name_before(y.name,x.name) && x.file<y.file
    })
    files:=make([]i32,len(ranked),context.temp_allocator)
    for item,i in ranked {files[i]=item.file}
    first:=len(c.cards)
    content_cards_add(c,b,files)
    content_rows_add(c,first,b.columns,group)
}

// The cards of files in the order of Sort.
@(private)
content_files_add :: proc(c:^Content,b:^Content_Build,files:[]i32,group:u64=0) {
    ranked:=make([]Content_Ranked,len(files),context.temp_allocator)
    for index,i in files {
        file:=&b.registry.files[index]
        ranked[i]={file=index,name=asset_name(file.path)}
        switch c.view.sort {
        case .Name:
        case .Type:   ranked[i].rank=int(content_file_category(file))
        case .Recent:
            at,found:=slice.linear_search(c.marks.recent[:],file.id)
            ranked[i].rank=at if found else CONTENT_RECENT
        }
    }
    content_ranked_add(c,b,ranked,group)
}

// What the last asset of the trail uses and what uses it; files that left the
// registry take their place in the trail with them.
@(private)
content_relations_add :: proc(c:^Content,b:^Content_Build) {
    registry:=b.registry
    for len(c.trail)>0 {
        if _,found:=asset.registry_find(registry,c.trail[len(c.trail)-1]);found {break}
        pop(&c.trail)
        c.revision+=1
    }
    if len(c.trail)==0 {return}
    file,_:=asset.registry_find(registry,c.trail[len(c.trail)-1])
    taken :: proc(c:^Content,b:^Content_Build,file:^asset.Registry_File) -> bool {return content_listed(b,file) && content_taken(c,b,file,marked=true)}
    uses:=make([dynamic]i32,context.temp_allocator)
    for dependency in asset.registry_dependencies(registry,file) {
        if found,known:=asset.registry_find(registry,dependency);known && taken(c,b,found) {append(&uses,content_file_index(registry,found))}
    }
    users:=make([dynamic]i32,context.temp_allocator)
    for at in asset.registry_dependents(registry,file.id) {
        if int(at)<len(registry.files) && taken(c,b,&registry.files[at]) {append(&users,i32(at))}
    }
    section :: proc(c:^Content,b:^Content_Build,name:string,group:u64,files:[]i32) {
        if len(files)==0 {return}
        append(&c.lines,Content_Line{kind=.Label,name=name})
        slice.sort(files)
        content_files_add(c,b,slice.unique(files),group)
    }
    section(c,b,"Uses",CONTENT_USES_GROUP,uses[:])
    section(c,b,"Used by",CONTENT_USERS_GROUP,users[:])
}

// The lines of the browser in a width for where it is: the folders right in
// it and the assets, of it and below or, with folder_only, right in it. A
// search lists what it finds there and below, best first, without folders.
// Built again only when the registry, the filters, the marks or the place
// change. font and size: of the names of the folders.
@(private)
content_lines :: proc(c:^Content,registry:^asset.Registry,width:f32,plugins:^Providers,font:^ui.Font=nil,size:f32=0) -> []Content_Line {
    filter:=strings.trim_space(string(c.filter[:c.filter_length]))
    v:=c.view
    kinds:=u64(transmute(u16)c.include)|u64(transmute(u16)c.exclude)<<16
    flags:=u64(c.starred)<<32|u64(c.in_scene)<<33|u64(c.unused)<<34|u64(c.selection_only)<<35|u64(v.show_parts)<<36|u64(v.folder_only)<<37|u64(v.sort)<<38|u64(c.folders_expanded)<<40
    key:=[9]u64{u64(uintptr(raw_data(registry.files))),u64(len(registry.files)),registry.revision,base.hash64(transmute([]u8)filter),kinds|flags,c.revision,u64(content_level(v)),u64(transmute(u32)width),u64(plugins.library)}
    if key==c.key {return c.lines[:]}
    c.key=key
    clear(&c.lines)
    clear(&c.cards)
    clear(&c.heights)
    clear(&c.folders)
    columns,_:=content_cells(v,width)
    build:=Content_Build{registry,plugins,filter,columns}
    b:=&build
    if c.creating {append(&c.lines,Content_Line{kind=.Create,after=CONTENT_ROW_GAP})}
    if len(c.trail)>0 {
        content_relations_add(c,b)
    } else {
        // The registry keeps its files sorted by path: a folder is a run of them.
        entries:=make([dynamic]Content_Entry,context.temp_allocator)
        for &file,index in registry.files {
            if content_listed(b,&file) {append(&entries,Content_Entry{file.path,i32(index),content_taken(c,b,&file)})}
        }
        for folder in registry.folders {
            if folder[0]!='.' && !content_mounted(registry,folder) {append(&entries,Content_Entry{path=folder,index=-1})}
        }
        if len(registry.folders)>0 {slice.sort_by(entries[:],proc(a,b:Content_Entry) -> bool {return a.path<b.path})}
        prefix:=fmt.tprintf("%s/",content_at(c)) if c.at.length>0 else ""
        under:=content_under(entries[:],prefix)
        if filter!="" {
            hits:=make([dynamic]Content_Ranked,context.temp_allocator)
            for entry in under {
                if !entry.taken {continue}
                file:=&registry.files[entry.index]
                append(&hits,Content_Ranked{entry.index,-content_score(c,file,filter),asset_name(file.path)})
            }
            content_ranked_add(c,b,hits[:])
        } else {
            content_folders_add(c,b,under,prefix,width,font,size)
            files:=make([dynamic]i32,context.temp_allocator)
            for entry in under {
                if entry.taken && (!v.folder_only || strings.index_byte(entry.path[len(prefix):],'/')<0) {append(&files,entry.index)}
            }
            content_files_add(c,b,files[:])
        }
    }
    for line in c.lines {append(&c.heights,content_line_height(v,line,width))}
    return c.lines[:]
}

// The folder a path of the assets is in; "" for the root.
@(private)
content_folder_of :: proc(path:string) -> string {return path[:max(strings.last_index_byte(path,'/'),0)]}

// The folder shown; "" for the root.
@(private)
content_at :: proc(c:^Content) -> string {return string(c.at.folder[:c.at.length])}

// Comes to where an asset is, if it is not in sight. A part its folder hides
// shows after its owner.
@(private)
content_reveal_open :: proc(c:^Content,registry:^asset.Registry) {
    file,found:=asset.registry_find(registry,c.reveal)
    if !found {
        c.reveal={}
        return
    }
    if content_part(registry,file) && !c.view.show_parts {
        // A prefab opens to its variants, not its parts: they show in their folder.
        if owner,_:=asset.registry_find(registry,file.owner);asset.registry_prefab(owner) {
            c.view.show_parts=true
        } else {
            file=owner
            if !slice.contains(c.unfolded[:],file.id) {append(&c.unfolded,file.id)}
        }
    }
    clear(&c.trail)
    c.revision+=1
    folder:=content_folder_of(file.path)
    if folder!=content_at(c) && (c.view.folder_only || !asset_path_inside(folder,content_at(c))) {content_enter(c,folder)}
}

// Whether a folder of the registry belongs to a plugin, the engine or the
// editor: its files are listed, the folder is not.
@(private)
content_mounted :: proc(registry:^asset.Registry,folder:string) -> bool {
    for mount in registry.mounts {
        if len(folder)>len(mount.prefix) && folder[len(mount.prefix)]=='/' && strings.has_prefix(folder,mount.prefix) {return true}
    }
    return false
}

@(private)
content_place_set :: proc(c:^Content,folder:string) {c.place_length=copy(c.place[:],folder)}

// Enters a folder, with the filters as they are. reset: it forgets where the
// browser was, as the root of the breadcrumb does.
content_enter :: proc(c:^Content,folder:string,reset:=false) {
    next:Content_At
    next.length=copy(next.folder[:],folder)
    if reset {
        clear(&c.history)
    } else if content_at(c)!=folder {
        if len(c.history)>=CONTENT_HISTORY {ordered_remove(&c.history,0)}
        append(&c.history,c.at)
    }
    content_place_set(c,folder)
    clear(&c.trail)
    c.at=next
    c.folders_expanded=false
    c.scroll=0
    c.revision+=1
}

// One step back: along the relations of an asset, then the folders it was
// entered through, and last to the root.
content_back :: proc(c:^Content) {
    c.scroll=0
    c.revision+=1
    if len(c.trail)>0 {
        pop(&c.trail)
        return
    }
    c.at=pop(&c.history) if len(c.history)>0 else {}
    c.folders_expanded=false
    content_place_set(c,content_at(c))
}

// Enters the relations of an asset: what it uses and what uses it.
content_relations_open :: proc(c:^Content,id:base.Asset_Id) {
    if len(c.trail)>0 && c.trail[len(c.trail)-1]==id {return}
    append(&c.trail,id)
    c.scroll=0
    c.revision+=1
}

// What the file of the project keeps of where the browser was left.
content_navigation :: proc(c:^Content) -> (n:Content_Navigation) {
    copy(n.place[:],c.place[:c.place_length])
    copy(n.at[:],content_at(c))
    n.filters=c.filters
    return
}

// Puts the browser where the file of the project says it was left; the
// first build checks it against the registry (content_navigation_restore).
content_navigation_set :: proc(c:^Content,n:^Content_Navigation) {
    content_place_set(c,base.text_get(n.place[:]))
    c.at.length=copy(c.at.folder[:],base.text_get(n.at[:]))
    c.filters=n.filters
    clear(&c.history)
    clear(&c.trail)
    c.restore=true
    c.revision+=1
}

// Whether the registry has a folder: empty, or holding files.
@(private)
content_folder_exists :: proc(registry:^asset.Registry,folder:string) -> bool {
    for path in registry.folders {
        if len(path)==len(folder)+1 && strings.has_prefix(path,folder) {return true}
    }
    for &file in registry.files {
        if len(file.path)>len(folder) && file.path[len(folder)]=='/' && strings.has_prefix(file.path,folder) {return true}
    }
    return false
}

// What was read of the project, or was there before the registry changed, as
// the registry has it now: a folder that is gone gives its place to the
// nearest one above it that is there, or to the root.
@(private)
content_navigation_restore :: proc(c:^Content,registry:^asset.Registry) {
    c.restore=false
    left :: proc(registry:^asset.Registry,folder:string) -> int {
        at:=folder
        for at!="" && !content_folder_exists(registry,at) {at=content_folder_of(at)}
        return len(at)
    }
    c.place_length=left(registry,string(c.place[:c.place_length]))
    c.at.length=left(registry,content_at(c))
    for i:=len(c.history)-1;i>=0;i-=1 {
        past:=&c.history[i]
        if past.length>0 && !content_folder_exists(registry,string(past.folder[:past.length])) {ordered_remove(&c.history,i)}
    }
    c.revision+=1
}

// ---------------------------------------------------------------- Create

@(private)
content_create_id :: proc(g:^Editor_Ui) -> ui.Id {return shell_id(g,"content_create")}

@(private)
content_create_icon :: proc(s:^Session,kind:asset.Fourcc) -> (icon:ui.Icon,color:ui.Color) {
    if kind==ASSET_CREATE_FOLDER {return ui.icon_user(u8(User_Icon.Folder)),ui.tone(s.gui.ctx,"text_muted")}
    return asset_icon(s,kind)
}

// Opens the menu of Create at anchor, to make in folder; on_folder: it was
// opened on that folder, which it also renames, copies and moves.
@(private)
content_create_open :: proc(s:^Session,folder:string,anchor:ui.Rect,on_folder:=false) {
    c:=s.content
    c.create_into_length=copy(c.create_into[:],folder)
    c.create_on_folder=on_folder && folder!=""
    ui.popup_open(s.gui.ctx,content_create_id(s.gui),anchor)
}

// The +: the menu of Create, to make in the folder of what was clicked last.
@(private)
content_create_button :: proc(s:^Session,id:ui.Id,height:f32=22) {
    ctx:=s.gui.ctx
    popup:=content_create_id(s.gui)
    if ui.button(ctx,id,{icon=.Plus,icon_color=ui.tone(ctx,"text_muted"),tip="Create",variant="toggle",width=height,height=height,disabled=s.content==nil || files_registry(s)==nil,active=ui.popup_is_open(ctx,popup)}).clicked && !ui.popup_is_open(ctx,popup) {
        anchor,_:=ui.widget_rect(ctx,id)
        content_create_open(s,string(s.content.place[:s.content.place_length]),anchor)
    }
}

// The entries of Create, one for each kind it makes, into folder.
@(private)
content_create_items :: proc(s:^Session,folder:string) {
    ctx:=s.gui.ctx
    disabled:=asset_create_refusal(s)!=""
    for kind,i in asset_create_kinds(s) {
        // Fonts come from the files dropped in, and texts from the API.
        if kind==asset.KIND_FONT || kind==asset.KIND_STRINGS {continue}
        icon,color:=content_create_icon(s,kind)
        if ui.menu_item(ctx,ui.id(ctx,"create",i+1),asset_create_label(s,kind),{icon=icon,icon_color=color,disabled=disabled}) {content_create_begin(s,kind,folder)}
    }
}

@(private)
content_create_menu :: proc(s:^Session) {
    c:=s.content
    ctx:=s.gui.ctx
    popup:=content_create_id(s.gui)
    if ui.popup(ctx,popup,{min_width=180}) {
        ui.id_push(ctx,popup)
        defer ui.id_pop(ctx)
        folder:=string(c.create_into[:c.create_into_length])
        ui.menu_header(ctx,fmt.tprintf("Create in %s",asset_name(folder) if folder!="" else "Assets"),kit.caption_style(ctx))
        content_create_items(s,folder)
        ui.menu_separator(ctx)
        off:=asset_create_refusal(s)!=""
        if command_choice(s,ui.id(ctx,"paste"),"asset_paste",{disabled=off || len(c.clipboard)==0},shortcut=false) {content_paste(s,folder)}
        if c.create_on_folder {
            if command_choice(s,ui.id(ctx,"rename"),"asset_rename",{disabled=off},shortcut=false) {content_rename_begin(s,{},folder)}
            if command_choice(s,ui.id(ctx,"duplicate"),"asset_duplicate",{disabled=off},shortcut=false) {
                if _,message:=asset_folder_duplicate(s,folder);message!="" {notify(s,message)}
            }
            if ui.submenu(ctx,ui.id(ctx,"move"),"Move to",{icon=ui.icon_user(u8(User_Icon.Folder)),disabled=off}) {content_move_items(s,{},folder)}
        }
    }
}

// The folders of the project an asset, or the folder from, can go to, as
// entries of a menu: the root first.
@(private)
content_move_items :: proc(s:^Session,id:base.Asset_Id,from:string) {
    ctx:=s.gui.ctx
    r:=files_registry(s)
    if r==nil {return}
    here:=content_folder_of(from)
    if id!={} {
        file,found:=asset.registry_find(r,id)
        if !found {return}
        here=content_folder_of(file.path)
    }
    scope:=ui.id(ctx,"destination")
    for i:=-1;i<len(r.folders);i+=1 {
        folder:=""
        if i>=0 {
            path:=r.folders[i]
            if path[0]=='.' || content_mounted(r,path) {continue}
            folder=path[:len(path)-1]
        }
        if ui.menu_item(ctx,ui.id_derive(ctx,scope,folder),folder if folder!="" else "Assets",{icon=ui.icon_user(u8(User_Icon.Folder)),icon_color=ui.tone(ctx,"text_muted"),disabled=folder==here || from!="" && (folder==from || asset_path_inside(folder,from))}) {
            message:string
            if id!={} {_,message=asset_move(s,id,folder,"")} else {_,message=asset_folder_move(s,from,folder,"")}
            if message!="" {notify(s,message)}
            // The names of the folders went with the scan.
            return
        }
    }
}

// An asset dropped on the name of a folder moves there with its parts.
@(private)
content_drop :: proc(s:^Session,folder:string) {
    g:=s.gui
    if g.drag.kind!=.Asset || base.text_get(g.drag.part[:])!="" {return}
    r:=files_registry(s)
    if r==nil {return}
    file,found:=asset.registry_find(r,g.drag.asset_id)
    if !found || content_folder_of(file.path)==folder {return}
    if _,message:=asset_move(s,file.id,folder,"");message!="" {notify(s,message)}
}

// Copies an asset beside itself, and selects the copy.
@(private)
content_duplicate :: proc(s:^Session,id:base.Asset_Id) {
    if _,_,message:=asset_duplicate(s,id);message!="" {notify(s,message)}
}

// Copy, or Cut, takes the asset id for Paste, with the rest of the selection
// when id is in it.
content_clipboard_set :: proc(c:^Content,id:base.Asset_Id,cut:bool) {
    if c==nil || id=={} {return}
    clear(&c.clipboard)
    c.clipboard_cut=cut
    append(&c.clipboard,id)
    if !content_selected(c,id) {return}
    if c.selected!={} && c.selected!=id {append(&c.clipboard,c.selected)}
    for picked in c.picked {
        if !slice.contains(c.clipboard[:],picked) {append(&c.clipboard,picked)}
    }
}

// Paste into folder: copies of what Copy took, with free names, or what Cut
// took moved there with its references, after which it is let go.
content_paste :: proc(s:^Session,folder:string) {
    c:=s.content
    if c==nil || len(c.clipboard)==0 {return}
    r:=files_registry(s)
    if r==nil {return}
    // Each copy or move scans the registry again, whose paths folder may be of.
    into:=strings.clone(folder,context.temp_allocator)
    failed:string
    for id in slice.clone(c.clipboard[:],context.temp_allocator) {
        message:string
        if c.clipboard_cut {
            file,found:=asset.registry_find(r,id)
            if !found || content_folder_of(file.path)==into {continue}
            _,message=asset_move(s,id,into,"")
        } else {
            _,_,message=asset_duplicate(s,id,into,"")
        }
        if message!="" && failed=="" {failed=message}
    }
    if failed!="" {
        notify(s,failed)
    } else if c.clipboard_cut {
        clear(&c.clipboard)
        c.clipboard_cut=false
    }
}

// Paste into the folder of the card that has the keyboard.
content_paste_focused :: proc(s:^Session) {
    r:=files_registry(s)
    if r==nil {return}
    if file,found:=asset.registry_find(r,card_focused(s));found {content_paste(s,content_folder_of(file.path))}
}

// The line of Create names the asset id, or the folder when id is zero, to
// type its new name over the one it has: Enter or a click elsewhere renames
// it, Escape leaves it.
content_rename_begin :: proc(s:^Session,id:base.Asset_Id,folder:="") {
    c:=s.content
    r:=files_registry(s)
    if c==nil || r==nil {return}
    path,kind,name:=folder,ASSET_CREATE_FOLDER,asset_path_base(folder)
    refusal:=asset_create_refusal(s)
    if id!={} {
        file,found:=asset.registry_find(r,id)
        if !found {return}
        path,kind,name=file.path,file.kind,asset_name(file.path)
        if refusal=="" {refusal=asset_move_refusal(s,r,file)}
    }
    if refusal!="" || path=="" {
        if refusal!="" {notify(s,refusal)}
        return
    }
    parent:=content_folder_of(path)
    c.create_name_length=copy(c.create_name[:],name)
    c.create_folder_length=copy(c.create_folder[:],parent)
    c.creating,c.create_kind,c.create_edit=true,kind,true
    c.rename_length,c.renaming=copy(c.rename[:],path),id
    content_filters_clear(c)
    content_place_set(c,parent)
}

// Renames what the line of Create names. A name that cannot be, or is
// taken, keeps the line to type another.
@(private)
content_rename_finish :: proc(s:^Session) {
    c:=s.content
    path:=strings.clone(string(c.rename[:c.rename_length]),context.temp_allocator)
    name:=strings.trim_space(string(c.create_name[:c.create_name_length]))
    message:=asset_name_refusal(name)
    if message=="" {
        if c.renaming!={} {_,message=asset_move(s,c.renaming,content_folder_of(path),name)} else {_,message=asset_folder_move(s,path,content_folder_of(path),name)}
    }
    if message!="" {
        notify(s,message)
        c.create_edit=true
        return
    }
    content_create_end(c)
}

// A line names what Create makes of kind, with a free name to type over:
// Enter or a click elsewhere makes it, Escape leaves it.
content_create_begin :: proc(s:^Session,kind:asset.Fourcc,folder:string) {
    c:=s.content
    r:=files_registry(s)
    if c==nil || r==nil || asset_create_refusal(s)!="" {return}
    extension:=asset_create_extension(s,kind)
    path:=asset_create_path(r,folder,asset_create_default(s,kind),extension)
    c.create_name_length=copy(c.create_name[:],path[len(folder)+(1 if folder!="" else 0):len(path)-len(extension)])
    c.create_folder_length=copy(c.create_folder[:],folder)
    c.creating,c.create_kind,c.create_edit=true,kind,true
    c.rename_length,c.renaming=0,{}
    content_filters_clear(c)
    content_place_set(c,folder)
}

@(private)
content_create_end :: proc(c:^Content) {
    c.creating,c.create_edit=false,false
    c.rename_length,c.renaming=0,{}
    c.revision+=1
}

// Makes what the line of Create names. A name that cannot be, or is taken,
// keeps the line to type another.
@(private)
content_create_finish :: proc(s:^Session) {
    c:=s.content
    r:=files_registry(s)
    if r==nil {content_create_end(c);return}
    if c.rename_length>0 {content_rename_finish(s);return}
    kind:=c.create_kind
    folder:=string(c.create_folder[:c.create_folder_length])
    extension:=asset_create_extension(s,kind)
    name:=strings.trim_space(string(c.create_name[:c.create_name_length]))
    if extension!="" && strings.has_suffix(name,extension) {name=name[:len(name)-len(extension)]}
    if refused:=asset_name_refusal(name);refused!="" {
        notify(s,refused)
        c.create_edit=true
        return
    }
    path:=asset_create_join(folder,name,extension)
    if asset_path_taken(r,path) {
        notify(s,fmt.tprintf("%s already exists: give another name",path))
        c.create_edit=true
        return
    }
    id:base.Asset_Id
    if kind!=ASSET_CREATE_FOLDER {id=asset_id_new(s)}
    content_create_end(c)
    if problem:=asset_create(s,kind,path,id);problem!="" {
        notify(s,problem)
        return
    }
    if kind==ASSET_CREATE_FOLDER {
        content_place_set(c,path)
        return
    }
    c.created=id
}

// The line of Create: the icon of its kind and the field of its name. Returns
// whether to make or rename what it names, once the lines are built: that
// changes the registry their names are in.
@(private)
content_create_line :: proc(s:^Session) -> (finish:bool) {
    c:=s.content
    ctx:=s.gui.ctx
    field:=ui.id(ctx,"content_create_name")
    icon,color:=content_create_icon(s,c.create_kind)
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(CONTENT_ROW),padding={CONTENT_INSET,2,CONTENT_INSET,2},gap=7,align_y=.Center}) {
        ui.icon(ctx,icon,color,14)
        if c.create_edit {
            ui.edit_request(ctx,field)
            c.create_edit=false
        }
        r:=ui.text_field(ctx,field,c.create_name[:],&c.create_name_length,{height=CONTENT_ROW-4})
        switch {
        case r.cancelled: content_create_end(c)
        case r.committed || !r.editing && !r.began && ctx.edit.id!=field: finish=true
        }
    }
    return
}

// What Create made comes into sight once the registry has it: selected, with
// the keyboard, and open in its document when its kind has one. What its
// plugin was asked for and did not write is told.
@(private)
content_created :: proc(s:^Session,registry:^asset.Registry) {
    c:=s.content
    file,found:=asset.registry_find(registry,c.created)
    if !found {
        notify(s,"The new asset could not be made")
        c.created={}
        return
    }
    c.created={}
    c.selected,c.selected_clip,c.reveal=file.id,0,file.id
    content_used(s,file.id)
    switch {
    case asset.scene_kind(file.kind): if s.mode==.Edit {file_open_path(s,file.path)}
    case asset_document_opens(s,file.kind): asset_document_open(s,file.id)
    }
}

@(private)
content_settings_popup :: proc(g:^Editor_Ui) -> ui.Id {return shell_id(g,"content_settings")}

// The gear of the panel, lit while its menu is open; content_view: also while
// a filter only its menu shows is on.
@(private)
content_settings_button :: proc(s:^Session,id:ui.Id,height:f32=22,content_view:=false) {
    ctx:=s.gui.ctx
    popup:=content_settings_popup(s.gui)
    open:=ui.popup_is_open(ctx,popup)
    filtering:=content_view && s.content!=nil && (s.content.unused || s.content.selection_only)
    if ui.button(ctx,id,{icon=ui.icon_user(u8(User_Icon.Gear)),icon_color=ui.tone(ctx,"text_muted"),tip="Settings",variant="toggle",width=height,height=height,disabled=s.content==nil,active=open || filtering}).clicked && !open {
        anchor,_:=ui.widget_rect(ctx,id)
        ui.popup_open(ctx,popup,anchor)
    }
}

// The size of the cards of the browser and of Create: a slider between its two
// ends, and each step by its name.
@(private)
content_size_build :: proc(s:^Session) {
    c:=s.content
    ctx:=s.gui.ctx
    level:=content_level(c.view)
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,padding={0,0,6,0},align_y=.Center}) {
        ui.menu_header(ctx,"Thumbnail size",kit.caption_style(ctx))
        ui.label(ctx,"Cmd+wheel" when ODIN_OS==.Darwin else "Ctrl+wheel",ui.metric(ctx,"font_caption"),ui.tone(ctx,"text_faint"))
    }
    ends:=[2]ui.Icon{ui.icon_user(u8(User_Icon.List)),.Grid}
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(ui.metric(ctx,"row")),padding={6,0,6,0},gap=8,align_y=.Center}) {
        ui.icon(ctx,ends[0],ui.tone(ctx,"text_muted"),14)
        value:=f64(level)
        if ui.slider(ctx,ui.id(ctx,"size"),&value,{max=CONTENT_LEVELS,step=1,integer=true,key_step=1}).changed {content_level_set(&c.view,int(value))}
        ui.icon(ctx,ends[1],ui.tone(ctx,"text_muted"),14)
    }
    if ui.box(ctx,{width=ui.GROW,height=ui.FIT,padding={2,0,2,2},gap=2}) {
        labels:=CONTENT_LEVEL_LABELS
        for label,i in labels {
            if ui.button(ctx,ui.id(ctx,"level",i+1),{label=label,variant="toggle",active=level==i,width=-1,height=22,size=ui.metric(ctx,"font_caption"),padding=2,center=true}).clicked {content_level_set(&c.view,i)}
        }
    }
    if content_level(c.view)!=level {c.scroll=0}
}

// The menu of the gear. content_view: Content Browser is shown, not Editor.
@(private)
content_settings_build :: proc(s:^Session,content_view:bool) {
    c:=s.content
    if c==nil {return}
    ctx:=s.gui.ctx
    popup:=content_settings_popup(s.gui)
    if ui.popup(ctx,popup,{width=260}) {
        ui.id_push(ctx,popup)
        content_size_build(s)
        ui.menu_separator(ctx)
        if content_view {
            toggle :: proc(c:^Content,ctx:^ui.Context,name,label:string,icon:ui.Icon,value:^bool) {
                if !ui.menu_item(ctx,ui.id(ctx,name),label,{icon=icon,checked=value^,toggle=true}) {return}
                value^=!value^
                c.scroll=0
            }
            toggle(c,ctx,"selection","Used by viewport selection",.Target,&c.selection_only)
            toggle(c,ctx,"unused","Only unused assets",.Filter,&c.unused)
            toggle(c,ctx,"parts","Show parts of imports",.Layers,&c.view.show_parts)
            ui.menu_separator(ctx)
        }
        if ui.menu_item(ctx,ui.id(ctx,"reload"),"Refresh assets",{icon=.Refresh,disabled=s.app.assets==nil}) {
            if asset.registry_scan(&s.app.assets.registry)!=.None {notify(s,"The asset folder could not be read")}
        }
        command_menu_item(s,ui.id(ctx,"import"),"import","Import")
        ui.id_pop(ctx)
    }
}

@(private)
content_sort_popup :: proc(g:^Editor_Ui) -> ui.Id {return shell_id(g,"content_sort")}

@(private)
content_sort_button :: proc(s:^Session,id:ui.Id,height:f32=22) {
    c:=s.content
    ctx:=s.gui.ctx
    popup:=content_sort_popup(s.gui)
    open:=ui.popup_is_open(ctx,popup)
    labels:=CONTENT_SORT_LABELS
    tip:=fmt.tprintf("Sort: %s",labels[c.view.sort]) if c!=nil else "Sort"
    if ui.button(ctx,id,{icon=ui.icon_user(u8(User_Icon.Sort)),icon_color=ui.tone(ctx,"text_muted"),tip=tip,variant="toggle",width=height,height=height,disabled=c==nil,active=open}).clicked && !open {
        anchor,_:=ui.widget_rect(ctx,id)
        ui.popup_open(ctx,popup,anchor)
    }
}

@(private)
content_sort_menu :: proc(s:^Session) {
    c:=s.content
    ctx:=s.gui.ctx
    popup:=content_sort_popup(s.gui)
    if ui.popup(ctx,popup,{min_width=170}) {
        ui.menu_header(ctx,"Sort",kit.caption_style(ctx))
        labels:=CONTENT_SORT_LABELS
        icons:=[Content_Sort]ui.Icon{.Name=.Text,.Recent=.History,.Type=.Layers}
        for sort in Content_Sort {
            if ui.menu_item(ctx,ui.id_derive(ctx,popup,"sort",int(sort)+1),labels[sort],{icon=icons[sort],checked=c.view.sort==sort}) {
                c.view.sort=sort
                c.scroll=0
            }
        }
    }
}

@(private)
// points: the side it is shown at. clip: of an animation, from 1; 0: the asset.
content_preview :: proc(s:^Session,file:^asset.Registry_File,points:f32,clip:u32=0) -> (icon:ui.Icon,color:ui.Color,quad:ui.Quad) {
    icon,color=asset_icon(s,file.kind)
    a:=s.app.assets
    if a.renderer==nil {return}
    switch file.kind {
    case asset.KIND_MATERIAL:  quad=preview_material(s,file.id,points)
    case asset.KIND_MESH:      quad=preview_geometry(s,.None,file.id,points)
    case asset.KIND_TEXTURE:   quad=preview_texture(s,file.id,points)
    case asset.KIND_PREFAB:    quad=preview_document(s,file.id,points)
    case asset.KIND_SCENE:     quad=preview_scene(s,file.id,points)
    case:                      quad=preview_provided(s,file,clip,points)
    }
    if quad.kind!=.Solid {icon=.None}
    return
}

// A row of a list of a panel that names an asset, as the list of the browser
// shows one: the line of the color of its type, its thumbnail and its label.
// What follows the label goes before asset_list_row_end; what a click on it
// does is the caller's.
asset_list_row_begin :: proc(s:^Session,id:ui.Id,value:base.Asset_Id,kind:asset.Fourcc,label:string,selected:bool) -> (it:ui.Interaction) {
    ctx:=s.gui.ctx
    it=ui.interact(ctx,id,{.Focusable})
    file:^asset.Registry_File
    if value!={} && s.app!=nil && s.app.assets!=nil {file,_=asset.registry_find(&s.app.assets.registry,value)}
    color:=file!=nil?asset_file_color(s,file):asset_kind_color(s,kind)
    asset_row_begin(ctx,id,color,selected,it.hot,content_keyboard(ctx,it))
    if file!=nil {
        asset_thumbnail(s,file,20,bar=false)
    } else {
        icon,_:=asset_icon(s,kind)
        asset_frame(ctx,20,{},CONTENT_FRAME_EDGE,{},icon,color,kind)
    }
    asset_row_label(ctx,label,selected)
    return
}
asset_list_row_end :: proc(s:^Session) {ui.box_end(s.gui.ctx,{})}

// The box of a row of a list of assets: the fill of a selected row of the
// editor while it is selected, the field under the pointer, and the ring of
// the keyboard, the only light one, while the keys moved to it.
@(private)
asset_row_box :: proc(ctx:^ui.Context,id:ui.Id,selected,hot,keyboard:bool) -> ui.Box {
    fill:=ui.tone(ctx,"accent_soft") if selected else (ui.tone(ctx,"field") if hot else {})
    return {id=id,width=ui.GROW,height=ui.fixed(CONTENT_ROW),padding={0,0,4,0},gap=7,align_y=.Center,fill=fill,stroke=ui.tone(ctx,"text") if keyboard else {},stroke_width=CONTENT_RING_WIDTH,corners={0,3,3,0}}
}

// Opens a row of a list of assets with the line of the color of its type at
// its left; held: it shows under the row that holds it.
@(private)
asset_row_begin :: proc(ctx:^ui.Context,id:ui.Id,color:ui.Color,selected,hot,keyboard:bool,held:=false) {
    ui.box_begin(ctx,asset_row_box(ctx,id,selected,hot,keyboard))
    if ui.box(ctx,{width=ui.fixed(CONTENT_BAR),height=ui.GROW,fill=color}) {}
    if held {ui.spacer(ctx,CONTENT_INDENT-7,1)}
}

@(private)
asset_row_label :: proc(ctx:^ui.Context,label:string,selected:bool) {
    ui.label(ctx,label,ui.metric(ctx,"font"),ui.tone(ctx,"text" if selected else "text_body"),0,font=ui.FONT_MEDIUM if selected else 0,fade=true)
}

// Whether the keys moved to a card or a row: it shows the ring of the
// keyboard, apart from its selection.
@(private)
content_keyboard :: proc(ctx:^ui.Context,it:ui.Interaction) -> bool {return it.focused && ctx.focus_ring}

@(private)
asset_cards_view :: proc(s:^Session) -> Content_View {
    return s.content.view if s.content!=nil else CONTENT_VIEW_DEFAULT
}

// What a card shows of an asset or of what Create makes.
@(private)
Asset_Card :: struct {
    name:string,
    color:ui.Color,       // of its type
    kind:asset.Fourcc,
    quad:ui.Quad,         // its preview, or else its icon
    icon:ui.Icon,
    icon_color:ui.Color,
    hot,selected,keyboard:bool,
    mark:ui.Color,        // its border when something else than the pointer or the selection marks it
}

// The box of a card: neutral, with a border that only the selection, the
// pointer, the keyboard or a mark change; selected, it fills with the accent.
@(private)
asset_card_box :: proc(ctx:^ui.Context,id:ui.Id,cell:f32,card:Asset_Card) -> ui.Box {
    stroke:=ui.tone(ctx,"divider")
    switch {
    case card.keyboard:   stroke=ui.tone(ctx,"text")
    case card.mark!={}:   stroke=card.mark
    case card.selected:   stroke=ui.tone(ctx,"accent")
    case card.hot:        stroke=ui.tone(ctx,"well_stroke_hover")
    }
    fill:=ui.tone(ctx,"accent") if card.selected else ui.tone(ctx,"raised" if card.hot else "card")
    return {id=id,width=ui.fixed(cell),height=ui.fixed(cell+CONTENT_BAR+CONTENT_LABEL),direction=.Column,padding=ui.padding_all(1),fill=fill,stroke=stroke,stroke_width=1,radius=4}
}

// Opens a card of side cell: its picture, the line of the color of its type
// and its name in the footer. What goes over it floats from it until
// asset_card_end.
@(private)
asset_card_begin :: proc(ctx:^ui.Context,id:ui.Id,cell:f32,card:Asset_Card) {
    ui.box_begin(ctx,asset_card_box(ctx,id,cell,card))
    side:=cell-2
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(side),align_x=.Center,align_y=.Center,fill=ui.tone(ctx,"well"),corners={3,3,0,0}}) {
        asset_picture(ctx,{side,side},card.quad,card.icon,card.icon_color,card.kind)
    }
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(CONTENT_BAR),fill=card.color}) {}
    if ui.box(ctx,{width=ui.GROW,height=ui.GROW,padding={CONTENT_LABEL_INSET,0,CONTENT_LABEL_INSET,0},align_y=.Center}) {
        ui.text(ctx,card.name,content_name_style(ctx,card.selected),ui.GROW,ui.GROW)
    }
}
@(private)
asset_card_end :: proc(ctx:^ui.Context) {ui.box_end(ctx,{})}

@(private)
content_name_style :: proc(ctx:^ui.Context,selected:bool) -> ui.Text_Style {
    return {size=ui.metric(ctx,"font_caption"),font=ui.FONT_MEDIUM if selected else ui.FONT_REGULAR,align_y=.Center,ellipsis=true,color=ui.tone(ctx,"on_accent" if selected else "text_body")}
}

// Whether the footer of a card cuts its name, which the tooltip then says: it
// measures the weight the card shows.
@(private)
content_name_cut :: proc(ctx:^ui.Context,name:string,cell:f32,selected:bool) -> bool {
    style:=content_name_style(ctx,selected)
    return ui.text_width(&ctx.font,name,style.size,int(style.font))>cell-2-2*CONTENT_LABEL_INSET
}

// The thumbnail of an asset of a row or a field: its preview over a dark
// square with a faint border and, with bar, the line of the color of its type
// under it. clip: a clip of an animation, from 1.
@(private)
asset_thumbnail :: proc(s:^Session,file:^asset.Registry_File,side:f32,hot:bool=false,clip:u32=0,bar:=true) {
    ctx:=s.gui.ctx
    color:=asset_file_color(s,file)
    icon,icon_color,quad:=content_clip_preview(s,file,side,clip)
    asset_frame(ctx,side,color if bar else {},ui.tone(ctx,"border") if hot else CONTENT_FRAME_EDGE,quad,icon,icon_color,file.kind)
}

// content_preview with the color its card gives the icon: a clip shows Play
// until its preview is there.
@(private)
content_clip_preview :: proc(s:^Session,file:^asset.Registry_File,points:f32,clip:u32) -> (icon:ui.Icon,color:ui.Color,quad:ui.Quad) {
    icon,_,quad=content_preview(s,file,points,clip)
    if clip>0 && quad.kind==.Solid {icon=.Play}
    return icon,ui.tone(s.gui.ctx,"accent") if clip>0 else asset_file_color(s,file),quad
}

// The clip a card of a clip is in its animation, from 1; 0 for the card of a file.
@(private)
content_clip_index :: proc(c:^Content,card:Content_Card) -> u32 {
    if card.clip<=0 || int(card.clip)>len(c.clips) {return 0}
    at:=int(card.clip)-1
    library:=c.clips[at].library
    first:=at
    for first>0 && c.clips[first-1].library==library {first-=1}
    return u32(at-first+1)
}

// A preview or an icon in the middle of a room: textures and scenes fill it.
@(private)
asset_picture :: proc(ctx:^ui.Context,room:[2]f32,quad:ui.Quad,icon:ui.Icon,icon_color:ui.Color,kind:asset.Fourcc) {
    side:=max(room.x,room.y)
    if quad.kind!=.Solid {
        inner:=side*(1 if kind==asset.KIND_TEXTURE || asset.scene_kind(kind) else 0.78 if kind==asset.KIND_MATERIAL else 0.86)
        ui.image(ctx,{quad=quad,tint=ui.WHITE,width=ui.fixed(min(inner,room.x)),height=ui.fixed(min(inner,room.y))})
    } else if icon!=.None {ui.icon(ctx,icon,icon_color,side*0.42)}
}

// A square of side points with the border of stroke, a preview or an icon in
// the middle and, unless it is transparent, the line of color along its
// bottom. The line is part of the layout, not a float, so a list that clips
// the square clips it too.
@(private)
asset_frame :: proc(ctx:^ui.Context,side:f32,color,stroke:ui.Color,quad:ui.Quad,icon:ui.Icon,icon_color:ui.Color,kind:asset.Fourcc) {
    bar:=CONTENT_BAR if color!={} else 0
    if ui.box(ctx,{width=ui.fixed(side),height=ui.fixed(side),direction=.Column,padding={1,1,1,1},fill=CONTENT_FRAME,stroke=stroke,stroke_width=1,radius=4 if side>24 else 3}) {
        if ui.box(ctx,{width=ui.GROW,height=ui.GROW,align_x=.Center,align_y=.Center}) {asset_picture(ctx,{side-2,side-2-bar},quad,icon,icon_color,kind)}
        if bar>0 {if ui.box(ctx,{width=ui.GROW,height=ui.fixed(bar),fill=color}) {}}
    }
}

// The star that marks an asset as a favorite.
@(private)
content_star :: proc(s:^Session,id:ui.Id,asset_id:base.Asset_Id,favorite:bool,float:ui.Float={}) {
    ctx:=s.gui.ctx
    side:=f32(18)
    if ui.box(ctx,{width=ui.FIT,height=ui.FIT,float=float,fill={20,22,27,217} if float.to!=.None else {},radius=3}) {
        if ui.button(ctx,id,{icon=ui.icon_user(u8(User_Icon.Star_Filled if favorite else User_Icon.Star)),icon_color=STAR_COLOR if favorite else ui.tone(ctx,"text_muted"),variant="ghost",width=side,height=side,icon_size=side*0.66,padding=-1,center=true}).clicked {
            content_favorite_toggle(s.content,asset_id)
        }
    }
}

// The arrow of a library or an owner that shows or hides its clips or parts.
@(private)
content_expander :: proc(s:^Session,card:Content_Card,key:u64,float:ui.Float) {
    ctx:=s.gui.ctx
    if ui.box(ctx,{width=ui.FIT,height=ui.FIT,float=float,fill={20,22,27,217} if float.to!=.None else {},radius=3}) {
        if ui.button(ctx,ui.id(ctx,"content_unfold",int(key)),{icon=.Chevron_Down if card.open else .Chevron_Right,icon_color=ui.tone(ctx,"text_muted"),variant="ghost",width=16,height=22,icon_size=12}).clicked {
            content_unfold(s.content,s.app.assets.registry.files[card.file].id)
        }
    }
}

// What tells a card from the others: its path, its clip, whether it shows after
// its owner and the section it is in, where an asset of a folder also is.
@(private)
content_card_key :: proc(path:string,card:Content_Card,group:u64) -> u64 {
    key:=base.hash64(transmute([]u8)path)~u64(card.clip)
    if card.part {key~=0xc2b2ae3d27d4eb4f}
    if group!=0 {key~=group*0x9e3779b97f4a7c15}
    return key
}

// Whether placement carries an asset.
@(private)
content_armed :: proc(s:^Session,id:base.Asset_Id) -> bool {
    g:=s.gui
    return g.placement.active && g.placement.kind==.Asset && g.placement.asset_id==id
}

@(private)
content_card_selected :: proc(s:^Session,file:^asset.Registry_File,clip:i32) -> bool {
    c:=s.content
    g:=s.gui
    if clip!=0 {return c.selected==file.id && c.selected_clip==clip}
    return c.selected==file.id && c.selected_clip==0 || slice.contains(c.picked[:],file.id) || g.drag.kind==.Asset && g.drag.asset_id==file.id || content_armed(s,file.id)
}

// What the pointer on an asset says of it: its type, the owner of a part, the
// agent whose change waits for review and who has it locked.
@(private)
content_item_tip :: proc(s:^Session,card:Content_Card,file:^asset.Registry_File) -> string {
    registry:=&s.app.assets.registry
    if card.clip>0 {return "Clip"}
    tip:=asset_kind_label(s,file.kind)
    if content_part(registry,file) {
        owner,_:=asset.registry_find(registry,file.owner)
        tip=fmt.tprintf("%s, in %s",tip,asset_name(owner.path))
    }
    if agent:=ai_asset_mark(s,file.path);agent!=nil {tip=fmt.tprintf("%s · %s",tip,ai_chat_title(base.text_get(agent.title[:])))}
    if holder:=kai_asset_holder(s,file.path);holder!="" {tip=fmt.tprintf("%s · Locked by %s",tip,holder)}
    return tip
}

// The mark of an asset a unit changed and that waits for review, in the color of its agent.
@(private)
content_review_badge :: proc(ctx:^ui.Context,agent:^Ai_Task,float:ui.Float) {
    if ui.box(ctx,{width=ui.fixed(CONTENT_REVIEW_BADGE),height=ui.fixed(CONTENT_REVIEW_BADGE),fill=ai_agent_color(agent),stroke=CONTENT_FRAME,stroke_width=1,radius=CONTENT_REVIEW_BADGE*0.5,float=float}) {}
}

// A card of the grid or a row of the list, with its star and the arrow of a
// library. whole: its line is all in sight; the buttons that float over a card
// stay out of one the edge of the list cuts, as floats are not clipped. first:
// the first result of a search, which Enter takes.
@(private)
content_item :: proc(s:^Session,card:Content_Card,group:u64,cell:f32,whole,first:bool) -> (it:ui.Interaction,id:ui.Id) {
    c:=s.content
    ctx:=s.gui.ctx
    file:=&s.app.assets.registry.files[card.file]
    key:=content_card_key(file.path,card,group)
    id=ui.id(ctx,"content_entry",int(key))
    it=ui.interact(ctx,id,{.Focusable})
    selected:=content_card_selected(s,file,card.clip)
    star:=ui.id(ctx,"content_star",int(key))
    favorite:=card.clip==0 && content_favorite(&c.marks,file.id)
    starred:=card.clip==0 && (favorite || it.hot || ctx.hot==star)
    reviewed:=ai_asset_mark(s,file.path) if card.clip==0 else nil
    clip:=content_clip_index(c,card)
    if c.view.mode==.List {
        asset_row_begin(ctx,id,asset_file_color(s,file),selected,it.hot,content_keyboard(ctx,it),held=card.part || card.clip>0)
        asset_thumbnail(s,file,20,clip=clip,bar=false)
        asset_row_label(ctx,card.name,selected)
        if card.holds {content_expander(s,card,key,{})}
        if reviewed!=nil {content_review_badge(ctx,reviewed,{})}
        if starred {content_star(s,star,file.id,favorite)}
        if card.clip==0 {kai_asset_badge(s,file.path)}
        asset_list_row_end(s)
        // What the tooltip of a card says goes in the preview beside the row.
        return
    }
    look:=Asset_Card{name=card.name,color=asset_file_color(s,file),kind=file.kind,hot=it.hot,selected=selected,keyboard=content_keyboard(ctx,it)}
    look.icon,look.icon_color,look.quad=content_clip_preview(s,file,cell,clip)
    if first && !selected {look.mark=ui.tone(ctx,"text_muted")}
    asset_card_begin(ctx,id,cell,look)
    if whole {
        inset:=f32(3)
        if starred {content_star(s,star,file.id,favorite,{to=.Parent,anchor=.Top_Left,pivot=.Top_Left,offset={inset,inset}})}
        if card.holds {content_expander(s,card,key,{to=.Parent,anchor=.Top_Right,pivot=.Center_Right,offset={-2,cell*0.5}})}
        if card.clip==0 {kai_asset_badge(s,file.path,{to=.Parent,anchor=.Top_Right,pivot=.Top_Right,offset={-inset,inset}})}
        if reviewed!=nil {content_review_badge(ctx,reviewed,{to=.Parent,anchor=.Top_Left,pivot=.Bottom_Left,offset={inset,cell-inset-1}})}
    }
    asset_card_end(ctx)
    if it.hot {ui.tooltip(ctx,fmt.tprintf("%s · %s",card.name if card.clip>0 else file.path,content_item_tip(s,card,file)))}
    return
}

// The chip of a folder: its cover or its glyph, its name and how many assets
// it holds. marked: the folder an asset goes to.
@(private)
content_folder_chip :: proc(s:^Session,folder:Content_Folder,id:ui.Id,marked:bool) -> (it:ui.Interaction) {
    ctx:=s.gui.ctx
    it=ui.interact(ctx,id,{.Focusable})
    if folder.expand!=0 {
        label:=fmt.tprintf("+%d more",folder.count) if folder.expand>0 else "Less"
        if ui.box(ctx,{id=id,width=ui.fixed(folder.width),height=ui.fixed(CONTENT_CHIP),padding={CONTENT_CHIP_INSET,0,CONTENT_CHIP_INSET,0},align_x=.Center,align_y=.Center,fill=ui.tone(ctx,"raised" if it.hot else "field"),stroke=ui.tone(ctx,"border"),stroke_width=1,radius=4}) {
            ui.label(ctx,label,ui.metric(ctx,"font_caption"),ui.tone(ctx,"text" if it.hot else "text_muted"))
        }
        if it.hot {ui.tooltip(ctx,"Show all folders" if folder.expand>0 else "Show fewer folders")}
        return
    }
    fill:=ui.tone(ctx,"accent_soft") if marked else ui.tone(ctx,"raised" if it.hot else "card")
    if ui.box(ctx,{id=id,width=ui.fixed(folder.width),height=ui.fixed(CONTENT_CHIP),padding={CONTENT_CHIP_INSET,0,CONTENT_CHIP_INSET,0},gap=CONTENT_CHIP_GAP,align_y=.Center,fill=fill,stroke=ui.tone(ctx,"accent") if marked else {},stroke_width=1,radius=4}) {
        cover:ui.Quad
        if folder.cover>0 {cover=texture_quad(s,s.app.assets.registry.files[folder.cover-1].id)}
        if cover.kind!=.Solid {
            ui.image(ctx,{quad=cover,tint=ui.WHITE,width=ui.fixed(CONTENT_CHIP_ICON),height=ui.fixed(CONTENT_CHIP_ICON)})
        } else {ui.icon(ctx,ui.icon_user(u8(User_Icon.Folder)),FOLDER_COLOR,CONTENT_CHIP_ICON)}
        size:=ui.metric(ctx,"font_caption")
        ui.label(ctx,content_folder_label(folder),size,ui.tone(ctx,"text"),0,fade=true)
        ui.label(ctx,fmt.tprint(folder.count),size,ui.tone(ctx,"text_faint"))
    }
    if it.hot {ui.tooltip(ctx,folder.path)}
    return
}

// What the lines of a frame ask for, done once they are built: their names
// are in the registry the scan that moves or makes files replaces.
@(private)
Content_Actions :: struct {
    enter,reset:bool,        // go to folder; reset: forgetting where it was
    folder:string,
    back:bool,
    cut:int,                 // the trail keeps this many assets; 0: as it is
    finish:bool,             // make what the line of Create names
    dropped:bool,            // the asset carried goes to drop
    drop:string,
    over:ui.Id,              // the folder the asset carried is over, and its path
    over_folder:string,
    open:string,             // a scene or prefab to open
}

// Whether a folder shows as the one an asset goes to: the one Create makes
// in, or the one a card carried is over.
@(private)
content_folder_marked :: proc(s:^Session,id:ui.Id,folder:string) -> bool {
    g:=s.gui
    ctx:=g.ctx
    if ui.popup_is_open(ctx,content_create_id(g)) && string(s.content.create_into[:s.content.create_into_length])==folder {return true}
    rect,built:=ui.widget_rect(ctx,id)
    return built && g.drag.kind==.Asset && drag_over(g,rect)
}

// What a chip or a name of the breadcrumb does: a click enters its folder, the
// right button opens Create in it and a card let go on it moves there.
@(private)
content_folder_take :: proc(s:^Session,act:^Content_Actions,id:ui.Id,it:ui.Interaction,folder:string,reset:=false) {
    g:=s.gui
    ctx:=g.ctx
    if it.clicked {act.enter,act.reset,act.folder=true,reset,folder}
    if rect,built:=ui.widget_rect(ctx,id);built && g.drag.kind==.Asset {
        if drag_dropped(g,rect) {act.dropped,act.drop=true,strings.clone(folder,context.temp_allocator)}
        if folder!=content_at(s.content) && drag_over(g,rect) {act.over,act.over_folder=id,folder}
    }
    if it.right {
        content_place_set(s.content,folder)
        content_create_open(s,folder,{ctx.pointer.x,ctx.pointer.y,0,0},true)
    }
}

// An asset held over a folder enters it, to reach those inside; from then on
// it can also be let go over the cards of area, which moves it to the folder
// shown.
@(private)
content_spring :: proc(s:^Session,act:^Content_Actions,area:ui.Id) {
    c:=s.content
    g:=s.gui
    ctx:=g.ctx
    if g.drag.kind!=.Asset {
        c.spring,c.sprung=0,false
        return
    }
    if act.over!=c.spring {c.spring,c.spring_since=act.over,ctx.time}
    if c.spring!=0 {
        due:=c.spring_since+CONTENT_SPRING
        if ctx.time<due {
            ui.redraw_at(ctx,due)
        } else {
            act.enter,act.folder,c.spring,c.sprung=true,act.over_folder,0,true
        }
    }
    if rect,built:=ui.widget_rect(ctx,area);built && c.sprung && !act.dropped && drag_dropped(g,rect) {
        act.dropped,act.drop=true,strings.clone(content_at(c),context.temp_allocator)
    }
}

@(private)
content_category_color :: proc "contextless" (category:Content_Category) -> ui.Color {
    kinds:=CONTENT_CATEGORY_KINDS
    return CONTENT_PLUGIN_COLOR if category==.Plugin else asset_color(kinds[category])
}

// The glyph of a filter: that of the cards of its kind.
@(private)
content_category_icon :: proc "contextless" (category:Content_Category) -> ui.Icon {
    if category==.Plugin {return ui.icon_user(u8(User_Icon.Plugin))}
    kinds:=CONTENT_CATEGORY_KINDS
    return asset_engine_icon(kinds[category])
}

// Takes off the search and every filter: what leaves an asset out of sight.
@(private)
content_filters_clear :: proc(c:^Content) {
    c.filter_length,c.filters,c.selection_only=0,{},false
    c.scroll=0
    c.revision+=1
}

// A choice of what the browser shows, lit while it is on.
@(private)
content_toggle :: proc(c:^Content,ctx:^ui.Context,name,tip:string,icon:ui.Icon,color:ui.Color,active:bool) -> bool {
    if !ui.button(ctx,ui.id(ctx,name),{icon=icon,icon_size=14,icon_color=color,tip=tip,variant="toggle",active=active,width=CONTENT_STRIP_BUTTON,height=CONTENT_STRIP_ROW}).clicked {return false}
    c.scroll=0
    return true
}

// The filters: a click on a family adds it to those that show, the right
// button or Alt+click leaves it out; then what the scene uses and the
// favorites.
@(private)
content_filter_row :: proc(s:^Session) {
    c:=s.content
    ctx:=s.gui.ctx
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(CONTENT_STRIP_ROW),gap=1,align_y=.Center}) {
        labels:=CONTENT_CATEGORY_LABELS
        for category in Content_Category {
            on,out:=category in c.include,category in c.exclude
            color:=content_category_color(category)
            if out {color=ui.color_alpha(ui.tone(ctx,"text_faint"),166)} else if c.include!={} && !on {color=ui.color_alpha(color,107)}
            tip:=fmt.tprintf("Excluded: %s (right-click to restore)" if out else "%s · Click: include · Right-click: exclude",labels[category])
            it:ui.Interaction
            if ui.box(ctx,{width=ui.fixed(CONTENT_STRIP_BUTTON),height=ui.fixed(CONTENT_STRIP_ROW),fill=ui.tone(ctx,"card") if out else {},stroke=ui.tone(ctx,"border") if out else {},stroke_width=1,radius=ui.metric(ctx,"radius_control")}) {
                it=ui.button(ctx,ui.id(ctx,"content_category",int(category)+1),{icon=content_category_icon(category),icon_size=14,icon_color=color,tip=tip,variant="toggle",active=on,width=CONTENT_STRIP_BUTTON,height=CONTENT_STRIP_ROW})
                if out {
                    if ui.box(ctx,{width=ui.FIT,height=ui.FIT,float={to=.Parent,anchor=.Center,pivot=.Center}}) {ui.icon(ctx,ui.icon_user(u8(User_Icon.Slash)),ui.tone(ctx,"text_faint"),16)}
                }
            }
            switch {
            case it.right || it.clicked && .Alt in ctx.input.modifiers: c.include-={category};c.exclude~={category}
            case it.clicked: c.exclude-={category};c.include~={category}
            case: continue
            }
            c.scroll=0
        }
        if ui.box(ctx,{width=ui.fixed(7),height=ui.fixed(14),padding={3,0,3,0}}) {
            if ui.box(ctx,{width=ui.GROW,height=ui.GROW,fill=ui.tone(ctx,"border")}) {}
        }
        if content_toggle(c,ctx,"content_in_scene","In scene — Assets used in the open scene",.Eye,ui.tone(ctx,"text_muted"),c.in_scene) {c.in_scene=!c.in_scene}
        if content_toggle(c,ctx,"content_starred","Favorites — Starred assets",ui.icon_user(u8(User_Icon.Star_Filled if c.starred else User_Icon.Star)),STAR_COLOR,c.starred) {c.starred=!c.starred}
    }
}

@(private)
content_jump_popup :: proc(g:^Editor_Ui) -> ui.Id {return shell_id(g,"content_jump")}

// A name of the breadcrumb.
@(private)
content_crumb :: proc(ctx:^ui.Context,id:ui.Id,name:string,last,marked:bool) -> (it:ui.Interaction) {
    it=ui.interact(ctx,id,{.Focusable})
    if ui.box(ctx,{id=id,width=ui.GROW if last else ui.FIT,height=ui.GROW,padding={2,0,2,0},align_y=.Center,fill=ui.tone(ctx,"accent_soft") if marked else {},radius=3}) {
        ui.label(ctx,name,ui.metric(ctx,"font_small"),ui.tone(ctx,"text") if last || it.hot else ui.tone(ctx,"text_muted"),0 if last else -1,fade=last)
    }
    return
}

// The row of where the browser is, also at the root so that the cards keep
// their place, and at its right end whether the folders below show too.
@(private)
content_place_row :: proc(s:^Session,act:^Content_Actions) {
    c:=s.content
    ctx:=s.gui.ctx
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(CONTENT_BACK_ROW),gap=4,align_y=.Center}) {
        content_crumbs_build(s,act)
        below:=!c.view.folder_only
        tip:="All below — Show assets from all subfolders too (click for this folder only)" if below else "This folder only — Click to show assets from all subfolders too"
        if content_toggle(c,ctx,"content_below",tip,ui.icon_user(u8(User_Icon.Tree if below else User_Icon.Folder)),ui.tone(ctx,"text_muted"),below) {c.view.folder_only=below}
    }
}

// The back arrow and the breadcrumb: Assets and the folders on the way down,
// or the assets the relations went through; at the root, Assets alone. A slash lists the folders beside
// the one after it; of a long way only the last two names show, and the dots
// list the rest.
@(private)
content_crumbs_build :: proc(s:^Session,act:^Content_Actions) {
    c:=s.content
    ctx:=s.gui.ctx
    // The menu lists the folders in folder, or folder and those above it.
    jump :: proc(s:^Session,id:ui.Id,folder:string,above:bool) {
        c:=s.content
        ctx:=s.gui.ctx
        popup:=content_jump_popup(s.gui)
        open:=ui.popup_is_open(ctx,popup) && c.jump_above==above && string(c.jump[:c.jump_length])==folder
        button:=ui.Button{tip="Folders above" if above else "Jump to a folder beside",variant="toggle",active=open,width=18 if above else 13,height=20,padding=-1,center=true}
        if above {button.icon,button.icon_size=ui.icon_user(u8(User_Icon.More)),12} else {button.label,button.size="/",ui.metric(ctx,"font_small")}
        if ui.button(ctx,id,button).clicked && !open {
            c.jump_length,c.jump_above=copy(c.jump[:],folder),above
            anchor,_:=ui.widget_rect(ctx,id)
            ui.popup_open(ctx,popup,anchor)
        }
    }
    if ui.box(ctx,{width=ui.GROW,height=ui.GROW,align_y=.Center,clip_x=true}) {
        root:=ui.id(ctx,"content_crumb",0)
        folder:=content_at(c)
        if folder=="" && len(c.trail)==0 {
            content_folder_take(s,act,root,content_crumb(ctx,root,"Assets",true,content_folder_marked(s,root,"")),"",reset=true)
            return
        }
        if ui.button(ctx,ui.id(ctx,"content_back"),{icon=ui.icon_user(u8(User_Icon.Back)),icon_color=ui.tone(ctx,"text"),icon_size=13,tip="Back",variant="ghost",width=CONTENT_BACK_ROW,height=CONTENT_BACK_ROW}).clicked {act.back=true}
        if len(c.trail)>0 {
            for id,i in c.trail {
                file,found:=asset.registry_find(&s.app.assets.registry,id)
                if i>0 {ui.label(ctx,"/",ui.metric(ctx,"font_small"),ui.tone(ctx,"text_faint"))}
                if content_crumb(ctx,ui.id(ctx,"content_trail",i+1),asset_name(file.path) if found else "?",i==len(c.trail)-1,false).clicked {act.cut=i+1}
            }
            return
        }
        content_folder_take(s,act,root,content_crumb(ctx,root,"Assets",false,content_folder_marked(s,root,"")),"",reset=true)
        depth:=strings.count(folder,"/")+1
        start:=0
        for index in 1..=depth {
            end:=strings.index_byte(folder[start:],'/')
            end=start+end if end>=0 else len(folder)
            path,name:=folder[:end],folder[start:end]
            start=end+1
            above:=depth>3 && index==depth-2
            if depth<=3 || index>=depth-1 || above {jump(s,ui.id(ctx,"content_jump",index),path if above else content_folder_of(path),above)}
            if depth>3 && index<depth-1 {continue}
            id:=ui.id(ctx,"content_crumb",index)
            last:=index==depth
            it:=content_crumb(ctx,id,name,last,!last && content_folder_marked(s,id,path))
            if !last {content_folder_take(s,act,id,it,path)}
        }
    }
}

// The folders right in a folder of the assets, by path.
@(private)
content_subfolders :: proc(registry:^asset.Registry,folder:string) -> []string {
    found:=make([dynamic]string,context.temp_allocator)
    add :: proc(found:^[dynamic]string,path,folder:string) {
        if !asset_path_inside(path,folder) {return}
        first:=len(folder)+1 if folder!="" else 0
        slash:=strings.index_byte(path[first:],'/')
        if slash<=0 {return}
        child:=path[:first+slash]
        if len(found)==0 || found[len(found)-1]!=child {append(found,child)}
    }
    for &file in registry.files {
        if file.state==.Asset && asset.registry_listed(&file) {add(&found,file.path,folder)}
    }
    for path in registry.folders {
        if path[0]!='.' && !content_mounted(registry,path) {add(&found,path,folder)}
    }
    slice.sort(found[:])
    return slice.unique(found[:])
}

// The menu of a slash or of the dots of the breadcrumb.
@(private)
content_jump_menu :: proc(s:^Session,act:^Content_Actions) {
    c:=s.content
    ctx:=s.gui.ctx
    popup:=content_jump_popup(s.gui)
    if ui.popup(ctx,popup,{min_width=150}) {
        item :: proc(s:^Session,act:^Content_Actions,popup:ui.Id,path:string) {
            ctx:=s.gui.ctx
            at:=content_at(s.content)
            if ui.menu_item(ctx,ui.id_derive(ctx,popup,path),asset_path_base(path),{icon=ui.icon_user(u8(User_Icon.Folder)),icon_color=FOLDER_COLOR,checked=at==path || asset_path_inside(at,path)}) {act.enter,act.reset,act.folder=true,false,path}
        }
        folder:=string(c.jump[:c.jump_length])
        if c.jump_above {
            for path:=folder;path!="";path=content_folder_of(path) {item(s,act,popup,path)}
        } else {
            for path in content_subfolders(&s.app.assets.registry,folder) {item(s,act,popup,path)}
        }
    }
}

// Placement carries an asset from now on, as a click on its card does, or
// lets go of it.
@(private)
content_arm :: proc(s:^Session,file:^asset.Registry_File,name:string) {
    g:=s.gui
    d:=Drag{kind=.Asset,asset_id=file.id,asset_kind=file.kind}
    d.label_length=copy(d.label[:],name)
    if s.mode==.Play || !placement_subject(d) || play_viewed(s) || watching(s) || scene_covered(s) {return}
    tool_leave(s)
    g.placement={active=!(g.placement.active && placement_same(g.placement.subject,d)),subject=d}
}

@(private)
content_asset_action :: proc(s:^Session,w:core.World_Ref,card:Content_Card,it:ui.Interaction) -> string {
    c:=s.content
    g:=s.gui
    file:=&s.app.assets.registry.files[card.file]
    if .Alt in g.ctx.input.modifiers && !it.right {
        if it.clicked {content_relations_open(c,file.id)}
        return ""
    }
    if card.clip>0 {
        // A clip of a library: it opens in the document of the library, and
        // what it is let go on plays it (asset_drop_take).
        if it.pressed {
            d:=Drag{kind=.Asset,asset_id=file.id,asset_kind=file.kind}
            base.text_set(d.part[:],card.name)
            drag_begin(g,d,card.name)
        }
        if it.clicked {
            clear(&c.picked)
            c.selected,c.selected_clip=file.id,card.clip
        }
        if it.double && s.mode!=.Play && asset_document_opens(s,file.kind) {
            g.drag,g.placement={},{}
            content_used(s,file.id)
            asset_document_open(s,file.id,card.name)
        }
        return ""
    }
    // Ctrl or Shift adds to the selection or takes from it, and does nothing else.
    if .Primary in g.ctx.input.modifiers || .Shift in g.ctx.input.modifiers {
        if it.clicked {
            content_place_set(c,content_folder_of(file.path))
            content_select(c,file.id,true)
        }
        return ""
    }
    if it.pressed {drag_begin(g,{kind=.Asset,asset_id=file.id,asset_kind=file.kind},card.name)}
    if it.clicked || it.right {content_place_set(c,content_folder_of(file.path))}
    if it.clicked {content_select(c,file.id,false)}
    if it.right {
        if !content_selected(c,file.id) {content_select(c,file.id,false)}
        c.menu=file.id
        c.menu_lockable=kai_asset_lockable(s,file.path)
        ui.popup_open(g.ctx,content_menu_id(g),{g.ctx.pointer.x,g.ctx.pointer.y,0,0})
    }
    // While an asset document covers the scene, a click does nothing to it.
    scene:=!scene_covered(s)
    switch {
    case it.double && s.mode!=.Play && !asset.scene_kind(file.kind) && asset_document_opens(s,file.kind):
        g.drag,g.placement={},{}
        content_used(s,file.id)
        asset_document_open(s,file.id)
    case file.kind==asset.KIND_MATERIAL && it.clicked && s.mode!=.Play && scene:
        if meshes:=selected_meshes(s,w);len(meshes)>0 {
            content_used(s,file.id)
            material_assign(s,w,meshes[:],file.id)
        }
    case it.clicked && s.mode!=.Play && scene && asset_kind_click(s,w,file):
    case asset.scene_kind(file.kind) && it.double && s.mode==.Edit:
        g.drag,g.placement={},{}
        content_used(s,file.id)
        return file.path
    }
    return ""
}

// The selected entities that show a mesh, which a material is assigned to.
@(private)
selected_meshes :: proc(s:^Session,w:core.World_Ref) -> []core.Entity {
    meshes:=make([dynamic]core.Entity,context.temp_allocator)
    for e in s.selection.entities {
        if entity_has(w,e,erender.Mesh_Renderer) {append(&meshes,e)}
    }
    return meshes[:]
}

@(private)
content_menu_id :: proc(g:^Editor_Ui) -> ui.Id {return shell_id(g,"content_menu")}

// The menu of a card: open the asset, walk its relations, show it in its
// folder, assign a material to the selection, star it, and take what a scene
// open in a tab shows as its thumbnail. Returns the path of a scene or prefab
// to open.
@(private)
content_menu :: proc(s:^Session,w:core.World_Ref) -> (open:string) {
    c:=s.content
    g:=s.gui
    ctx:=g.ctx
    popup:=content_menu_id(g)
    a:=s.app.assets
    file:^asset.Registry_File
    found:=false
    if a!=nil {file,found=asset.registry_find(&a.registry,c.menu)}
    if !found {
        if ui.popup_is_open(ctx,popup) {ui.popup_close(ctx,popup)}
        return
    }
    if ui.popup(ctx,popup,{min_width=200}) {
        ui.id_push(ctx,popup)
        defer ui.id_pop(ctx)
        document:=asset.scene_kind(file.kind)
        opens:=document?s.mode==.Edit && collab_can_open(s):s.mode!=.Play && asset_document_opens(s,file.kind)
        icon,_:=asset_icon(s,file.kind)
        if ui.menu_item(ctx,ui.id(ctx,"open"),"Open",{icon=icon,disabled=!opens}) {
            g.drag,g.placement={},{}
            content_used(s,file.id)
            if document {open=file.path} else {asset_document_open(s,file.id)}
        }
        if ui.menu_item(ctx,ui.id(ctx,"relations"),"Uses / Used by",{icon=.Link,shortcut="Alt+click",shortcut_size=ui.metric(ctx,"font_caption")}) {content_relations_open(c,file.id)}
        if ui.menu_item(ctx,ui.id(ctx,"show_in_folder"),"Show in folder",{icon=ui.icon_user(u8(User_Icon.Folder))}) {
            content_reveal_begin(c,file.id)
            content_enter(c,content_folder_of(file.path))
        }
        if file.kind==asset.KIND_MATERIAL {
            meshes:=selected_meshes(s,w)
            if ui.menu_item(ctx,ui.id(ctx,"apply"),"Apply to selection",{icon=.Sphere,disabled=len(meshes)==0 || s.mode==.Play || watching(s) || scene_covered(s)}) {
                content_used(s,file.id)
                material_assign(s,w,meshes,file.id)
            }
        }
        if file.kind==asset.KIND_SOUND || file.kind==asset.KIND_SOUND_SET {
            heard:=sound_heard(s,file.id)
            if ui.menu_item(ctx,ui.id(ctx,"listen"),"Stop sound" if heard else "Play sound",{icon=heard?.Stop:.Play,disabled=s.app.mixer==nil}) {
                if heard {sound_hear_stop(s)} else {sound_hear(s,file.id)}
            }
        }
        if asset.registry_prefab(file) {
            if ui.menu_item(ctx,ui.id(ctx,"variant"),"Create variant",{icon=.Prefab,disabled=s.mode!=.Edit || watching(s)}) {
                path:=prefab_variant_path(s,file.id)
                _,error:=prefab_variant_create(s,file.id,path)
                notify(s,error==.None?fmt.tprintf("Prefab variant %s created",path):prefab_error_text(error))
                return // writing the file may move the entries of the registry
            }
        }
        if file.kind==asset.KIND_SCENE && scene_tab(s,file.id)>=0 {
            if ui.menu_item(ctx,ui.id(ctx,"thumbnail"),"Update thumbnail",{icon=command_icon(s,"scene_thumbnail"),disabled=s.mode!=.Edit || !scene_thumbnails_kept(s)}) {scene_thumbnail_update(s,file.id)}
        }
        if c.menu_lockable {kai_asset_menu(s,file.path)}
        asset_plugin_menus(s,file)
        if ui.menu_item(ctx,ui.id(ctx,"ask"),"Add to chat",{icon=.Sparkle,disabled=!s.has_project}) {
            asked:=make([dynamic]base.Asset_Id,context.temp_allocator)
            append(&asked,file.id,c.selected)
            append(&asked,..c.picked[:])
            ai_ask(s,asked[:])
        }
        favorite:=content_favorite(&c.marks,file.id)
        if ui.menu_item(ctx,ui.id(ctx,"favorite"),"Remove from favorites" if favorite else "Add to favorites",{icon=ui.icon_user(u8(User_Icon.Star))}) {content_favorite_toggle(c,file.id)}
        // What Create makes, beside it in its folder.
        if ui.submenu(ctx,ui.id(ctx,"new"),"Create",{icon=.Plus}) {content_create_items(s,content_folder_of(file.path))}
        ui.menu_separator(ctx)
        // Duplicating and moving scan the registry again: what follows names the asset by its id.
        id:=file.id
        off:=asset_create_refusal(s)!=""
        if command_choice(s,ui.id(ctx,"rename"),"asset_rename",{disabled=off}) {content_rename_begin(s,id)}
        if command_choice(s,ui.id(ctx,"copy"),"asset_copy") {content_clipboard_set(c,id,false)}
        if command_choice(s,ui.id(ctx,"cut"),"asset_cut",{disabled=off}) {content_clipboard_set(c,id,true)}
        if command_choice(s,ui.id(ctx,"paste"),"asset_paste",{disabled=off || len(c.clipboard)==0}) {content_paste(s,content_folder_of(file.path))}
        if command_choice(s,ui.id(ctx,"duplicate"),"asset_duplicate",{disabled=off}) {content_duplicate(s,id)}
        if ui.submenu(ctx,ui.id(ctx,"move"),"Move to",{icon=ui.icon_user(u8(User_Icon.Folder)),disabled=off}) {content_move_items(s,id,"")}
        if command_choice(s,ui.id(ctx,"delete"),"asset_delete",{danger=true,disabled=off || s.mode!=.Edit}) {asset_delete_ask(s,id)}
    }
    return
}

// The asset whose card has the keyboard, as content_typing tells it; zero for none.
content_focused :: proc(c:^Content,ctx:^ui.Context) -> base.Asset_Id {
    if c==nil || c.card_focus==0 || ctx.focus!=c.card_focus || ctx.edit.id!=0 {return {}}
    if _,built:=ui.widget_rect(ctx,c.card_focus);!built {return {}}
    return c.focus_asset
}

// What is typed while a card of the browser has the keyboard searches: the
// card focused when the browser was built in the last frame still has it.
content_typing :: proc(c:^Content,ctx:^ui.Context) -> bool {
    if c==nil || c.card_focus==0 || ctx.focus!=c.card_focus || ctx.edit.id!=0 || ctx.input.text_count==0 || ctx.input.modifiers-{.Shift}!={} {return false}
    _,built:=ui.widget_rect(ctx,c.card_focus)
    return built
}

// The filters that could hide an asset go, and it is shown on the next frame.
@(private)
content_reveal_begin :: proc(c:^Content,id:base.Asset_Id) {
    c.reveal=id
    content_filters_clear(c)
    clear(&c.picked)
}

// Shows an asset in the browser: Find in Content Browser of a field of Details.
// The filters that could hide it go before the search is shown again.
content_reveal :: proc(s:^Session,id:base.Asset_Id) {
    c:=s.content
    if c==nil || id=={} {return}
    content_reveal_begin(c,id)
    library_select(s,.Content)
}

// The large preview of a row of the list the pointer rests on, beside the
// browser where it fits: its thumbnail and what the tooltip of a card says.
@(private)
content_preview_beside :: proc(s:^Session,card:Content_Card,row,area:ui.Rect) {
    ctx:=s.gui.ctx
    file:=&s.app.assets.registry.files[card.file]
    float:=ui.Float{to=.Surface,anchor=.Top_Right,pivot=.Top_Left,offset={6,0},layer=ui.LAYER_TOOLTIP}
    if ui.box(ctx,{id=ui.id(ctx,"content_preview"),track=true,width=ui.fixed(CONTENT_PREVIEW_LARGE+12),height=ui.FIT,direction=.Column,gap=8,padding=ui.padding_all(6),float=float,from=ui.Rect{area.x,row.y,area.w,row.h},contain=true,fill=ui.tone(ctx,"popup"),stroke=ui.tone(ctx,"border"),stroke_width=1,radius=ui.metric(ctx,"radius_popup")}) {
        asset_thumbnail(s,file,CONTENT_PREVIEW_LARGE,clip=content_clip_index(s.content,card))
        if ui.box(ctx,{width=ui.GROW,height=ui.FIT,direction=.Column,gap=2,padding={4,0,4,2}}) {
            ui.text(ctx,card.name,{size=ui.metric(ctx,"font"),color=ui.tone(ctx,"text"),font=ui.FONT_SEMIBOLD,wrap=.Words},ui.GROW,ui.FIT)
            ui.text(ctx,content_item_tip(s,card,file),{size=ui.metric(ctx,"font_small"),color=ui.tone(ctx,"text_muted"),wrap=.Words},ui.GROW,ui.FIT)
            if folder:=content_folder_of(file.path);folder!="" {ui.text(ctx,folder,{size=ui.metric(ctx,"font_caption"),color=ui.tone(ctx,"text_faint"),wrap=.Words},ui.GROW,ui.FIT)}
        }
    }
}

@(private)
content_build :: proc(s:^Session,w:core.World_Ref,height:f32,width:f32=CONTENT_WIDTH) {
    c:=s.content
    g:=s.gui
    ctx:=g.ctx
    a:=s.app.assets
    filter_id:=ui.id(ctx,"content_filter")
    if content_typing(c,ctx) {
        typed:=string(ctx.input.text[:ctx.input.text_count])
        c.filter_length+=copy(c.filter[c.filter_length:],typed)
        c.scroll=0
        ui.edit_request(ctx,filter_id)
    }
    c.card_focus=0
    if c.focus_search {
        ui.edit_request(ctx,filter_id)
        c.focus_search=false
    }
    act:Content_Actions
    root:=ui.id(ctx,"content_root")
    if ui.box(ctx,{id=root,width=ui.GROW,height=ui.fixed(height),direction=.Column,gap=CONTENT_PANEL_GAP,track=true}) {
        used:=CONTENT_CONTROL+CONTENT_STRIP_ROW+CONTENT_BACK_ROW+2*CONTENT_PANEL_GAP
        // Enter takes the first result of the search.
        take_first:=ctx.edit.id==filter_id && .Enter in ctx.input.keys_pressed
        if search_field(s,filter_id,c.filter[:],&c.filter_length,"Search assets") {
            c.scroll=0
            if c.filter_length>0 && len(c.trail)>0 {
                clear(&c.trail)
                c.revision+=1
            }
        }
        content_filter_row(s)
        content_sort_menu(s)
        if import_working(s) {used+=ui.metric(ctx,"row")+CONTENT_PANEL_GAP}
        if a==nil {
            ui.label(ctx,"No assets folder",ui.metric(ctx,"font_small"),ui.tone(ctx,"text_faint"))
            return
        }
        if !a.indexed && len(a.registry.files)==0 && a.registry.revision==0 {
            _=asset.registry_scan(&a.registry)
        }
        content_clips_read(c,a)
        content_registry_read(c,&a.registry,&a.types)
        if c.restore {content_navigation_restore(c,&a.registry)}
        content_scene_read(c,&a.registry,s.document.id if s.document!=nil else {})
        content_selection_read(s,c,w,&a.registry)
        if c.creating && asset_create_refusal(s)!="" {content_create_end(c)}
        if c.created!={} {content_created(s,&a.registry)}
        if c.reveal!={} {content_reveal_open(c,&a.registry)}
        width:=width-CONTENT_SCROLLBAR
        lines:=content_lines(c,&a.registry,width,providers(s),&ctx.font,ui.metric(ctx,"font_caption"))
        searching:=strings.trim_space(string(c.filter[:c.filter_length]))!="" && len(c.trail)==0
        if take_first && searching && len(c.cards)>0 {content_arm(s,&a.registry.files[c.cards[0].file],c.cards[0].name)}
        content_place_row(s,&act)
        room:=max(height-used-CONTENT_PANEL_GAP,CONTENT_ROW)
        list:=ui.id(ctx,"content_list")
        // Ctrl+wheel resizes the cards and keeps the first one in sight.
        if notches:=ui.zoom(ctx,list);notches!=0 {
            top:f32
            anchor:=Content_Card{file=-1}
            for h,i in c.heights {
                if top+h>c.scroll {
                    if lines[i].kind==.Cards {anchor=c.cards[lines[i].first]}
                    break
                }
                top+=h
            }
            content_zoom(&c.view,notches)
            lines=content_lines(c,&a.registry,width,providers(s),&ctx.font,ui.metric(ctx,"font_caption"))
            c.scroll,top=0,0
            search: for line,i in lines {
                if line.kind==.Cards && anchor.file>=0 {
                    for card in c.cards[line.first:][:line.count] {
                        if card.file==anchor.file && card.clip==anchor.clip {
                            if line.first>0 {c.scroll=top}
                            break search
                        }
                    }
                }
                top+=c.heights[i]
            }
        }
        // The asset to show: in the middle of the list, selected, with the keyboard.
        if c.reveal!={} {
            top:f32
            for line,i in lines {
                if line.kind==.Cards {
                    for card in c.cards[line.first:][:line.count] {
                        if card.clip!=0 || a.registry.files[card.file].id!=c.reveal {continue}
                        c.scroll=max(top-room*0.5+c.heights[i]*0.5,0)
                        content_select(c,c.reveal,false)
                        ui.focus_set(ctx,ui.id(ctx,"content_entry",int(content_card_key(a.registry.files[card.file].path,card,line.group))))
                    }
                }
                top+=c.heights[i]
            }
            c.reveal={}
        }
        // The line of Create is the first: in sight when its name takes the keyboard.
        if c.create_edit {c.scroll=0}
        // Where no card or folder is, a right click opens Create and a click
        // clears the selection.
        area:=ui.id(ctx,"content_area")
        background:=ui.interact(ctx,area)
        if background.right {content_create_open(s,string(c.place[:c.place_length]),{ctx.pointer.x,ctx.pointer.y,0,0})}
        if background.clicked && ctx.input.modifiers&{.Primary,.Shift}=={} {content_select_clear(c)}
        area_rect,placed:=ui.widget_rect(ctx,area)
        landing:=c.sprung && placed && drag_over(g,area_rect)
        ui.box_begin(ctx,{id=area,width=ui.GROW,height=ui.fixed(room),direction=.Column,fill=ui.tone(ctx,"accent_soft") if landing else {},radius=4})
        first,last:=ui.rows_begin(ctx,list,&c.scroll,c.heights[:],ui.GROW,ui.fixed(room))
        top:f32
        for h in c.heights[:first] {top+=h}
        if len(lines)==0 {
            narrowed:=searching || content_filtering(c)
            ui.label(ctx,"No matching assets" if narrowed else "No assets here",ui.metric(ctx,"font_small"),ui.tone(ctx,"text_faint"))
            if narrowed && ui.button(ctx,ui.id(ctx,"content_filters_clear"),{label="Clear filters",variant="field",height=24,size=ui.metric(ctx,"font_small")}).clicked {content_filters_clear(c)}
        }
        hovered:=Content_Card{file=-1}
        hovered_id:ui.Id
        for index in first..<last {
            line:=lines[index]
            whole:=top>=c.scroll-0.5 && top+c.heights[index]<=c.scroll+room+0.5
            top+=c.heights[index]
            switch line.kind {
            case .Folders:
                if ui.box(ctx,{width=ui.fixed(width),height=ui.fixed(c.heights[index]),gap=CONTENT_CHIP_GAP}) {
                    for folder in c.folders[line.first:][:line.count] {
                        if folder.expand!=0 {
                            id:=ui.id(ctx,"content_folders_more",int(folder.expand))
                            if content_folder_chip(s,folder,id,false).clicked {c.folders_expanded=folder.expand>0}
                            continue
                        }
                        id:=ui.id(ctx,"content_folder",int(base.hash64(transmute([]u8)folder.path)))
                        content_folder_take(s,&act,id,content_folder_chip(s,folder,id,content_folder_marked(s,id,folder.path)),folder.path)
                    }
                }
            case .Label:
                if ui.box(ctx,{width=ui.fixed(width),height=ui.fixed(c.heights[index]),padding={2,0,2,0},align_y=.Center}) {
                    ui.label(ctx,line.name,ui.metric(ctx,"font_small"),ui.tone(ctx,"text_muted"),0)
                }
            case .Create:
                if ui.box(ctx,{width=ui.fixed(width),height=ui.fixed(c.heights[index])}) {act.finish|=content_create_line(s)}
            case .Cards:
                _,cell:=content_cells(c.view,width)
                if ui.box(ctx,{width=ui.fixed(width),height=ui.fixed(c.heights[index]),gap=CONTENT_GAP}) {
                    for card,at in c.cards[line.first:][:line.count] {
                        it,id:=content_item(s,card,line.group,cell,whole,searching && line.first==0 && at==0)
                        if it.focused {c.card_focus,c.focus_asset=id,card.clip>0?base.Asset_Id{}:a.registry.files[card.file].id}
                        if path:=content_asset_action(s,w,card,it);path!="" {act.open=path}
                        if it.hot {hovered,hovered_id=card,id}
                    }
                }
            }
        }
        ui.rows_end(ctx,list,&c.scroll,c.heights[:],last)
        // No preview while a menu is open, a button is down or a card is carried.
        if c.view.mode==.List && hovered.file>=0 && placed && ctx.popup.count==0 && ctx.input.down=={} && !(g.drag.kind!=.None && g.drag.moved) {
            if row,built:=ui.widget_rect(ctx,hovered_id);built {content_preview_beside(s,hovered,row,area_rect)}
        }
        ui.box_end(ctx,{id=area})
        if .Back in ctx.input.released {
            if rect,found:=ui.widget_rect(ctx,root);found && ui.rect_contains(rect,ctx.pointer) {act.back=true}
        }
        content_jump_menu(s,&act)
        content_spring(s,&act,area)
        if act.cut>0 {
            resize(&c.trail,act.cut)
            c.scroll=0
            c.revision+=1
        }
        if act.back {content_back(c)}
        if act.enter {content_enter(c,act.folder,act.reset)}
        if act.finish {content_create_finish(s)}
        if act.dropped {content_drop(s,act.drop)}
        if path:=content_menu(s,w);path!="" {act.open=path}
        content_create_menu(s)
        if act.open!="" {file_open_path(s,act.open)}
        host.assets_commit(a)
    }
}
