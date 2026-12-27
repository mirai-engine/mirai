package render

import "core:fmt"
import "core:slice"
import "core:testing"
import "core:time"
import "mirai:core"
import "mirai:std/jobs"

@(test)
bench_moving_instances :: proc(t:^testing.T) {
    if !#config(EXTRACT_BENCH,false) {return}
    pool:jobs.Job_System
    if !testing.expect(t,jobs.system_init(&pool,{threads=3})) {return}
    defer jobs.system_destroy(&pool)
    for count in ([3]int{1000,10_000,50_000}) {
        sync:Render_Sync
        defer render_sync_free(&sync)
        worlds:core.Table(core.World_Transform)
        defer core.table_destroy(&worlds)
        for i in 0..<count {
            e:=core.entity_make(i+1,1)
            core.entity_map_put(&sync.drawn,e,{})
            core.table_append(&worlds,e,{previous={position={f32(i),0,0},rotation=1,scale=1},
                transform={position={f32(i),1,0},rotation=quaternion(x=0,y=0,z=0.6,w=0.8),scale=2}})
        }
        tables:=Sync_Tables{worlds=core.read(&worlds)}
        seen:core.Seen
        samples:[101]f64
        for i in -8..<len(samples) {
            for row in 0..<count {core.edit_at(&worlds,row).transform.position.y+=1}
            start:=time.tick_now()
            for j in 0..<4 {
                sync.round+=1
                instances_moved(&sync,tables,core.changes(&worlds,&seen),
                    {alpha=f32(j)/4},pool=&pool)
            }
            if i>=0 {samples[i]=time.duration_milliseconds(time.tick_since(start))/4}
        }
        testing.expect_value(t,len(sync.moved),count)
        slice.sort(samples[:])
        fmt.printfln("BENCH %d moving instances: %.4f ms/frame (median of 4-frame cycles)",
            count,samples[len(samples)/2])
    }
}
