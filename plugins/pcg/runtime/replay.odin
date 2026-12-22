package pcg

import "base:runtime"
import "mirai:core"

// Intent, interaction and promotion read the preceding cut. Collision reads
// the cut published by pcg_update. Worker scratch never belongs to either.
@(private)
Placement_History :: struct {
    ticks:[dynamic]Placement_Tick,
    active:^Placement_Tick,
    current,reading:^Placements,
}

@(private)
Placement_Tick :: struct {
    using stamp:core.Publication,
    before,after:^Placements,
}

@(private)
Placements :: struct {
    graphs:[dynamic]Generated_Graph,
    users:int,
    allocator:runtime.Allocator,
}

@(private)
placements_drop :: proc(held:^^Placements) {
    p:=held^
    if p==nil {return}
    held^=nil
    p.users-=1
    if p.users>0 {return}
    for &graph in p.graphs {graph_cells_free(&graph)}
    delete(p.graphs)
    free(p,p.allocator)
}

@(private)
placements_hold :: proc(g:^Pcg_Generated,problems:^core.Problems) -> ^Placements {
    if g.history.current==nil {
        p,err:=new(Placements,g.allocator)
        if err==nil {
            p.allocator,p.users=g.allocator,1
            context.allocator=g.allocator
            if core.value_copy(&p.graphs,&g.graphs,type_info_of([dynamic]Generated_Graph)) {
                g.history.current=p
            } else {placements_drop(&p)}
        }
        if g.history.current==nil {
            core.report(problems,core.NONE,"pcg.memory","out of memory retaining placements for replay")
            return nil
        }
    }
    g.history.current.users+=1
    return g.history.current
}

@(private)
placement_clear :: proc(g:^Pcg_Generated,p:^Placement_Tick) {
    placements_drop(&p.before)
    placements_drop(&p.after)
}

@(private)
placement_history_free :: proc(g:^Pcg_Generated) {
    for &p in g.history.ticks {placement_clear(g,&p)}
    delete(g.history.ticks)
    placements_drop(&g.history.current)
    g.history={}
}

@(step="fixed",stage="input",loops="game")
pcg_tick_begin :: proc(g:^Pcg_Generated,time:core.Time,window:core.Prediction_Window,
                       allocator:runtime.Allocator,problems:^core.Problems) {
    if g==nil {return}
    g.history.reading=nil
    if window.slots==0 {return}
    context.allocator=allocator
    g.allocator=allocator
    p:=core.publication_slot(window,time,&g.history.ticks,g,placement_clear,placement_history_free)
    g.history.active=p
    if p==nil {
        core.report(problems,core.NONE,"pcg.history","placement inputs unavailable for tick %d",time.tick)
        return
    }
    if time.resimulating {g.history.reading=p.before}
    else {p.before=placements_hold(g,problems)}
}
