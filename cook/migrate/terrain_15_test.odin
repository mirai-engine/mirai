package migrate

import "core:testing"
import "mirai:asset"
import "mirai:std/base"
import "mirai:std/serial"

// A Volume of a flat ground at 21.5 cells, its pages coded as version 14 has
// them, takes the distance to that ground every eight samples, to 32 cells
// from it, with the weights just under it. One whose page is damaged, or whose
// runs do not add up, is refused.
@(test)
terrain_15_gives_a_volume_its_coarse_grid_from_its_pages :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    N,H :: 17,81
    Info :: struct {kind:enum u8 {Heightfield,Volume},samples:[3]u32,cell:f32,chunk_cells:u32}
    for damage in 0..<3 {
        types:asset.Types
        asset.types_init(&types)
        doc:asset.Document
        asset.document_init(&doc,TERRAIN_KIND,{1,2})
        doc.kind_version=14
        info:=Info{.Volume,{N,H,N},0.5,20}
        _,e0:=asset.document_put_row(&doc,&types,"terrain",&info)
        testing.expect_value(t,e0,asset.Error.None)
        for grid in 0..<2 {
            runs:=make([dynamic]asset.Block_Record)
            blocks:=make([dynamic]u8)
            // One table of slabs of four pages a side, x first: those past an end hold no page.
            for sz in 0..<1 {for sy in 0..<2 {for sx in 0..<1 {for pz in 0..<4 {for py in 0..<4 {for px in 0..<4 {
                q:=[3]int{sx*4+px,sy*4+py,sz*4+pz}
                if q.x>1 || q.y>5 || q.z>1 {continue}
                extent:=[3]int{min(16,N-q.x*16),min(16,H-q.y*16),min(16,N-q.z*16)}
                values:=make([]f32,extent.x*extent.y*extent.z)
                same:=true
                for &value,i in values {
                    y:=q.y*16+i/extent.x%extent.y
                    value=grid==0?clamp((f32(y)-21.5)*0.5,-2,2):transmute(f32)u32(y>=20?255<<16|1:255<<16)
                    same&&=value==values[0]
                }
                run:=asset.Block_Record{count=1,fill=transmute(u32)values[0]}
                if !same {
                    coded:=make([]u8,serial.PAGE_BYTES_MAX)
                    page:=grid==0?serial.page_code(values,extent,false,coded):serial.page_code((transmute([^]u32)raw_data(values))[:len(values)],extent,false,coded)
                    run.offset,run.size,run.hash=u64(len(blocks)),u64(len(page)),base.hash64(page)
                    append(&blocks,..page)
                }
                append(&runs,run)
            }}}}}}
            if damage==1 && grid==0 {blocks[len(blocks)/2]~=0x55}
            if damage==2 && grid==1 {pop(&runs)}
            names:=grid==0?[2]string{"field_pages","field_blocks"}:{"weight_pages","weight_blocks"}
            _,e1:=asset.document_put(&doc,&types,names[0],runs[:])
            _,e2:=asset.document_put(&doc,&types,names[1],blocks[:])
            testing.expect(t,e1==.None && e2==.None)
        }
        bytes,wrote:=asset.document_bytes(&doc)
        testing.expect_value(t,wrote,asset.Error.None)
        blob,opened:=asset.blob_open(bytes)
        testing.expect_value(t,opened,asset.Error.None)
        moved,error:=terrain_15(&blob)
        testing.expect_value(t,error,damage==0?asset.Error.None:asset.Error.Corrupt)
        if damage>0 {continue}
        file:asset.Asset
        testing.expect_value(t,asset.asset_open(&file,moved),asset.Error.None)
        row,_:=asset.asset_row(&file,&types,"terrain",Info)
        testing.expect(t,file.blob.header.kind_version==15 && row^==Info{.Volume,{N,H,N},0.5,24})
        distances,e3:=asset.asset_rows(&file,&types,"coarse","heights",f32)
        if !testing.expect(t,e3==.None && len(distances)==3*11*3) {return}
        for d,i in distances {
            y:=f32(i/3%11*8)
            testing.expectf(t,abs(d-clamp((y-21.5)*0.5,-16,16))<1e-4,"point %d at %v cells: %v",i,y,d)
        }
    }
}
