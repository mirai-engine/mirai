package render

import "core:testing"
import gpu "mirai:render"

// The grid of the media of a view follows the fog setting of its preset and
// the pixels the view draws the scene at: a cell every so many of them, as
// many rows as keep cells square, within the bounds of the grid whatever the
// view and the quality asked for; a view without pixels has none.
@(test)
media_grids_follow_the_fog_setting_and_the_render_resolution_within_their_bounds :: proc(t:^testing.T) {
    fogs:=GRAPHICS_FOG_CELLS
    Case :: struct {size:[2]u32, quality:Media_Quality, cells:[4]u32}
    cases:=[?]Case{
        // Each setting at 1440 x 900 drawn whole, under its megabytes.
        {{1440,900},fogs[.Low],{90,56,64,16}},
        {{1440,900},fogs[.Medium],{90,56,64,16}},
        {{1440,900},fogs[.High],{120,75,64,32}},
        {{1440,900},fogs[.Ultra],{180,113,96,32}},
        // Medium at its render scale (67 %) of 1440 x 900: fewer pixels, fewer cells.
        {{965,603},fogs[.Medium],{61,38,64,16}},
        // A portrait view, and one under a cell.
        {{900,1440},fogs[.High],{75,120,64,32}},
        {{4,4},fogs[.High],{1,1,64,32}},
        // Past the cap of a side and the megabytes the cells grow; a hostile strip keeps a row.
        {{8192,4608},fogs[.Ultra],{249,140,96,32}},
        {{100000,4},fogs[.High],{511,1,64,32}},
        // A quality out of its bounds is brought to them, MEDIA_MEGABYTES_MIN among them.
        {{1440,900},{},{103,64,gpu.MEDIA_SLICES_MIN,gpu.MEDIA_FAR_SLICES_MIN}},
        {{1440,900},{pixels=1000,slices=1000,far_slices=1000,megabytes=1000},{23,14,gpu.MEDIA_SLICES_MAX,gpu.MEDIA_FAR_SLICES_MAX}},
    }
    for c in cases {
        grid:=media_grid(c.size.x,c.size.y,c.quality)
        testing.expectf(t,grid.cells==c.cells && grid.valid==0 && grid.distance==MEDIA_DISTANCE,"%v at %v: %v",c.quality,c.size,grid.cells)
        testing.expect(t,grid.cells.x<=gpu.MEDIA_SIDE_MAX && grid.cells.y<=gpu.MEDIA_SIDE_MAX)
        testing.expect(t,media_grid_bytes(grid)<=u64(clamp(c.quality.megabytes,gpu.MEDIA_MEGABYTES_MIN,gpu.MEDIA_MEGABYTES_MAX))<<20)
    }
    testing.expect_value(t,media_grid(0,900,fogs[.High]),Media_Grid{})
    testing.expect_value(t,media_grid(1440,0,fogs[.High]),Media_Grid{})
    // Memory: Medium at its scale of 1440 x 900 takes under a seventh of
    // what the 160 x 100 x (64 + 32) cells every view had took (45 MB);
    // the largest grid stays within MEDIA_MEGABYTES_MAX.
    old:=u64(160*100)*(96*gpu.MEDIA_CELL_BYTES)+u64(160*100*64)*gpu.MEDIA_NEAR_CELL_BYTES
    testing.expect_value(t,old,u64(45_056_000))
    medium:=media_grid_bytes(media_grid(965,603,fogs[.Medium]))
    testing.expectf(t,medium*7<old,"Medium at 67 %%: %d bytes",medium)
    most:=media_grid_bytes(media_grid(1<<20,1<<20,{pixels=gpu.MEDIA_PIXELS_MIN,slices=gpu.MEDIA_SLICES_MAX,far_slices=gpu.MEDIA_FAR_SLICES_MAX,megabytes=max(u32)}))
    testing.expectf(t,most<=gpu.MEDIA_MEGABYTES_MAX<<20,"%d bytes",most)
}

// Each preset at its render scale of 1080p, 1440p and 4K, and at Native 4K:
// the cells, slices and megabytes of the fog, never past the megabytes of its
// setting (Ultra 128, High 64, Medium 32, Low 16); at 4K the cells grow.
@(test)
the_fog_of_each_preset_fits_its_megabytes_at_every_display :: proc(t:^testing.T) {
    presets,fogs:=GRAPHICS_PRESETS,GRAPHICS_FOG_CELLS
    Case :: struct {display:[2]u32, native:bool, preset:Graphics_Quality, cells:[4]u32, megabytes:f32}
    cases:=[?]Case{
        {{1920,1080},false,.Low,{60,34,64,16},4.7},
        {{1920,1080},false,.Medium,{81,46,64,16},8.6},
        {{1920,1080},false,.High,{133,75,64,32},26.8},
        {{1920,1080},false,.Ultra,{240,135,96,32},118.7},
        {{2560,1440},false,.Low,{80,45,64,16},8.3},
        {{2560,1440},false,.Medium,{108,61,64,16},15.3},
        {{2560,1440},false,.High,{177,100,64,32},47.5},
        {{2560,1440},false,.Ultra,{233,131,96,32},111.8},
        {{3840,2160},false,.Low,{107,60,64,16},14.9},
        {{3840,2160},false,.Medium,{152,86,64,16},30.3},
        {{3840,2160},false,.High,{200,112,64,32},60.2},
        {{3840,2160},false,.Ultra,{240,135,96,32},118.7},
        {{3840,2160},true,.Low,{110,62,64,16},15.8},
        {{3840,2160},true,.Medium,{154,87,64,16},31.1},
        {{3840,2160},true,.High,{203,114,64,32},62.1},
    }
    for c in cases {
        p:=presets[c.preset]
        size:=gpu.views_render_size(gpu.RESOLUTION_NATIVE if c.native else 0,c.display,1,f32(p.render_scale)/100)
        quality:=fogs[p.volumetric_fog]
        grid:=media_grid(size.x,size.y,quality)
        megabytes:=f32(media_grid_bytes(grid))/(1<<20)
        testing.expectf(t,grid.cells==c.cells && abs(megabytes-c.megabytes)<0.05,"%v of %v (%v): %v, %.1f MB",c.preset,c.display,size,grid.cells,megabytes)
        testing.expectf(t,u64(megabytes*(1<<20))<=u64(quality.megabytes)<<20,"%v of %v: %.1f MB",c.preset,c.display,megabytes)
    }
}
