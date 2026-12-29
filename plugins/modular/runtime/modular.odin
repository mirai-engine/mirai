package modular

import "core:math/linalg"
import "mirai:core"
import volume "mirai:engine/volume"
import mm "mirai:std/math"
import phys "plugins:physics/runtime"

// Structures built of modules that join at their ports: the rooms of a base,
// the sections of a station, the parts of a machine. A Module is the root of
// one; a Port, on an entity under it, is where it joins another, facing out
// of it along its forward (-Z). Two free ports of the same kind mate: join
// places the module of the first so that the two meet face to face and links
// them, separate unlinks them and moves nothing. The link is the mate of each
// port, a component: saved, replicated and read as any other.
//
// An Enclosure is the air of a module, on the entity of a dry box under it (a
// physics Fluid of density 0 in a Box volume). Modules joined through ports
// that are not sealed share their air: they are one hull. A port neither
// joined nor sealed is open, and under a fluid it lets it in: the fluid rises
// in the enclosures of its hull up to the highest such port, as the air over
// it has no way out (an open hatch in the floor floods nothing, one in the
// ceiling everything), and falls where it stands over that height. How much
// of each dry box has flooded is the fill of its Fluid, so the physics, the
// water and a save follow it. What breaks a hull, what pumps it out and what
// a module costs are the game's.

// What tells ports that mate from those that do not: the game declares the
// values (PORT_HATCH :: modular.Port_Kind(1)) and data names them.
@(names="PORT_")
Port_Kind :: distinct u8

@(component,replicated,description="The root of a part of a structure built of modules: the entity a join places, and what its ports and enclosures under it belong to.")
Module :: struct {}

@(component,replicated,description="Where the Module over it joins another, facing out of it along its forward (-Z): two free ports of the same kind mate (modular.join). Joined or sealed it is closed; open under a fluid it floods the enclosures of its hull.")
Port :: struct {
    kind:Port_Kind,                         // ports of the same kind mate
    sealed:bool,                            // closed: a joined one parts the air of its two modules, a free one lets nothing in
    mate:core.Entity `mirai:"readonly"`,    // the port it is joined to; none: free. Only join and separate write it
}

@(component,replicated,shared,description="The air of the Module over it, on a dry volume (a Fluid of density 0 in a Volume of shape Box, Outline, Sphere, Capsule or Cylinder): it floods through the open ports of its hull that are under a fluid, and drains while none is.")
Enclosure :: struct {
    flood:f32 `mirai:"min=0,unit=m/s"`,     // how fast the fluid rises in it through an open port
    drain:f32 `mirai:"min=0,unit=m/s"`,     // how fast it falls where it stands over what its ports let in; 0: it stays
    breach:core.Entity `mirai:"transient,readonly"`, // the highest open port of its hull under a fluid; none: watertight
}

ENCLOSURE_DEFAULT :: Enclosure{flood=0.25}

PORT_PROBE :: f32(0.25) // m out of a port along its forward, where the fluid that would come in through it is read
PORT_LINK_DISTANCE :: f32(0.02) // m within which extra free ports on a joined module auto-link face to face
PORT_LINK_COS :: f32(0.99)      // cosine tolerance for opposite forwards and aligned ups on auto-link

Modular_Op :: enum u8 {Join,Separate,Seal,Link}

// Joins a port to another, links two aligned ports without moving, separates one from its mate, or seals/unseals it.
Modular_Request :: struct {op:Modular_Op,port,onto:core.Entity,sealed:bool}

@(storage,queue)
Modular_Requests :: struct {queue:core.Queue(Modular_Request)}

// Places the module of port so that port meets onto face to face, and links
// them (plus any other free ports of the placed module that land face to face).
// A join that cannot be is a problem of port that says why
// (modular.port, modular.kind, modular.joined, modular.same, modular.place).
join :: proc(requests:^Modular_Requests,port,onto:core.Entity) {
    if requests!=nil {core.offer(&requests.queue,Modular_Request{op=.Join,port=port,onto=onto})}
}

// Links two free ports of the same kind on different modules without moving either
// (for closing loops or multi-port junctions).
link :: proc(requests:^Modular_Requests,port,onto:core.Entity) {
    if requests!=nil {core.offer(&requests.queue,Modular_Request{op=.Link,port=port,onto=onto})}
}

// Unlinks a port from its mate; nothing moves.
separate :: proc(requests:^Modular_Requests,port:core.Entity) {
    if requests!=nil {core.offer(&requests.queue,Modular_Request{op=.Separate,port=port})}
}

// Opens or closes a port (a hatch or bulkhead).
seal :: proc(requests:^Modular_Requests,port:core.Entity,sealed:bool) {
    if requests!=nil {core.offer(&requests.queue,Modular_Request{op=.Seal,port=port,sealed=sealed})}
}

// The hulls of the world, made again when its modules, its ports or its hierarchy change.
@(storage,life="transient")
Modular_State :: struct {
    seen:[3]core.Seen,        // ports, modules and parents used to build the hulls
    hull:[dynamic]i32,        // by row of Module: the row of the module that names its hull
    level:[dynamic]f32,       // by row of Module, of the one that names a hull: the height the fluid reaches in it in this tick
    breach:[dynamic]core.Entity, // by row of Module, of the one that names a hull: the port that lets it in
    port_module:[dynamic]i32, // by row of Port: the row of its Module; -1: under none
}

// The Module an entity is or hangs from; none: it is under none.
module_of :: proc(modules:^core.Table(Module,$A),parents:^core.Table(core.Parent,$B),e:core.Entity) -> core.Entity {
    at:=e
    for _ in 0..=core.HIERARCHY_DEPTH {
        if at==core.NONE || core.has(modules,at) {return at}
        parent,has_parent:=core.get(parents,at)
        at=has_parent?parent.entity:core.NONE
    }
    return core.NONE
}

// Where a module goes for its port to meet another face to face: at the same
// place, their forwards opposite and their ups alike. For what shows a join
// before asking for it.
join_pose :: proc "contextless" (module,port,onto:mm.Transform) -> (position:[3]f32,rotation:mm.Quat) {
    turn:=onto.rotation*mm.quat_axis_angle({0,1,0},mm.PI)*mm.quat_inverse(port.rotation)
    return onto.position+mm.quat_rotate(turn,module.position-port.position),turn*module.rotation
}

// Whether a port is symmetrically joined to one that still is there.
@(private)
joined :: proc "contextless" (ports:^core.Table(Port,$A),e:core.Entity,port:Port) -> bool {
    if port.mate==core.NONE {return false}
    mate,exists:=core.get(ports,port.mate)
    return exists && mate.mate==e
}

// Whether any port under module is already joined to another module.
@(private)
module_joined :: proc(ports:^core.Table(Port,$A),modules:^core.Table(Module,.Read),parents:^core.Table(core.Parent,.Read),module:core.Entity) -> bool {
    for row in 0..<core.count(ports) {
        e:=core.entity_at(ports,row)
        if joined(ports,e,core.at(ports,row)) && module_of(modules,parents,e)==module {return true}
    }
    return false
}

// Links any other free ports under module that now sit face to face with free
// ports of the same kind on other modules, closing loops on join.
@(private)
auto_link_module_ports :: proc(
    ports:^core.Table(Port),modules:^core.Table(Module,.Read),
    transforms:^core.Table(core.Transform),parents:^core.Table(core.Parent,.Read),module:core.Entity,
) {
    for row in 0..<core.count(ports) {
        e:=core.entity_at(ports,row)
        p:=core.at(ports,row)
        if joined(ports,e,p) || module_of(modules,parents,e)!=module {continue}
        w_a,ok_a:=core.world_of(transforms,parents,e)
        if !ok_a {continue}
        fwd_a,up_a:=mm.quat_forward(w_a.rotation),mm.quat_rotate(w_a.rotation,{0,1,0})
        for other_row in 0..<core.count(ports) {
            if other_row==row {continue}
            o:=core.entity_at(ports,other_row)
            q:=core.at(ports,other_row)
            if q.kind!=p.kind || joined(ports,o,q) {continue}
            other_mod:=module_of(modules,parents,o)
            if other_mod==core.NONE || other_mod==module {continue}
            w_b,ok_b:=core.world_of(transforms,parents,o)
            if !ok_b || linalg.length(w_a.position-w_b.position)>PORT_LINK_DISTANCE {continue}
            fwd_b,up_b:=mm.quat_forward(w_b.rotation),mm.quat_rotate(w_b.rotation,{0,1,0})
            if linalg.dot(fwd_a,fwd_b)>-PORT_LINK_COS || linalg.dot(up_a,up_b)<PORT_LINK_COS {continue}
            core.edit(ports,e).mate=o
            core.edit(ports,o).mate=e
            break
        }
    }
}

@(step="fixed",server)
modular_join :: proc(
    requests:^Modular_Requests,ports:^core.Table(Port),modules:^core.Table(Module,.Read),
    placer:core.Placer,problems:^core.Problems,
) {
    core.queue_serve(&requests.queue,core.QUEUE_FIRST_ROOM,problems,"modular.requests","modular requests","the modular request capacity")
    for asked in core.take(&requests.queue) {
        port:=core.edit(ports,asked.port)
        if port==nil {
            core.report(problems,asked.port,"modular.port","a modular request was asked of an entity without a Port; ask it of the entity that has the Port")
            continue
        }
        switch asked.op {
        case .Seal:
            port.sealed=asked.sealed
            continue
        case .Separate:
            if mate:=core.edit(ports,port.mate);mate!=nil && mate.mate==asked.port {mate.mate=core.NONE}
            port.mate=core.NONE
            continue
        case .Join,.Link:
        }
        onto:=core.edit(ports,asked.onto)
        module:=module_of(modules,placer.parents,asked.port)
        onto_module:=module_of(modules,placer.parents,asked.onto)
        switch {
        case onto==nil:
            core.report(problems,asked.port,"modular.port","it was asked to join %v, which has no Port; join it to the entity that has the Port",asked.onto)
        case module==core.NONE:
            core.report(problems,asked.port,"modular.port","its Port is under no Module, so a join has nothing to place; add a Module to the root of its part")
        case onto_module==core.NONE:
            core.report(problems,asked.onto,"modular.port","its Port is under no Module; add a Module to the root of its part")
        case module==onto_module:
            core.report(problems,asked.port,"modular.same","it was asked to join %v, a port of its own Module; join it to a port of another",asked.onto)
        case port.kind!=onto.kind:
            core.report(problems,asked.port,"modular.kind","its Port of kind %d does not mate %v, of kind %d; join ports of the same kind",port.kind,asked.onto,onto.kind)
        case joined(ports,asked.port,port^) || joined(ports,asked.onto,onto^):
            core.report(problems,joined(ports,asked.port,port^)?asked.port:asked.onto,"modular.joined","its Port is joined to %v already; separate it first (modular.separate)",joined(ports,asked.port,port^)?port.mate:onto.mate)
        case asked.op==.Join && module_joined(ports,modules,placer.parents,module):
            core.report(problems,asked.port,"modular.joined","its Module %v is already joined at another port; join the free Module onto this one, link them (modular.link), or separate it first",module)
        case asked.op==.Link:
            port.mate,onto.mate=asked.onto,asked.port
        case:
            at,_:=core.world_of(placer.transforms,placer.parents,module)
            here,_:=core.world_of(placer.transforms,placer.parents,asked.port)
            there,_:=core.world_of(placer.transforms,placer.parents,asked.onto)
            position,rotation:=join_pose(at,here,there)
            if !core.place(placer,module,position,rotation,at_rest=true) {
                core.report(problems,asked.port,"modular.place","its Module %v could not be placed where the join puts it; give it a Transform its parents can hold there",module)
                continue
            }
            port.mate,onto.mate=asked.onto,asked.port
            auto_link_module_ports(ports,modules,placer.transforms,placer.parents,module)
        }
    }
}

// The hulls: modules joined through ports that are not sealed are one.
@(private)
hulls_make :: proc(state:^Modular_State,ports:^core.Table(Port,$A),modules:^core.Table(Module,.Read),parents:^core.Table(core.Parent,.Read)) -> bool {
    count:=core.count(modules)
    if resize(&state.hull,count)!=nil || resize(&state.level,count)!=nil || resize(&state.breach,count)!=nil || resize(&state.port_module,core.count(ports))!=nil {return false}
    for &hull,row in state.hull {hull=i32(row)}
    for row in 0..<core.count(ports) {
        state.port_module[row]=i32(core.row_of(modules,module_of(modules,parents,core.entity_at(ports,row))))
    }
    root :: proc "contextless" (hull:[]i32,at:i32) -> i32 {
        at:=at
        for hull[at]!=at {
            hull[at]=hull[hull[at]]
            at=hull[at]
        }
        return at
    }
    for row in 0..<core.count(ports) {
        e:=core.entity_at(ports,row)
        port:=core.at(ports,row)
        mate:=core.row_of(ports,port.mate)
        if mate<0 || port.sealed || core.at(ports,mate).sealed || core.at(ports,mate).mate!=e {continue}
        a,b:=state.port_module[row],state.port_module[mate]
        if a<0 || b<0 {continue}
        state.hull[root(state.hull[:],a)]=root(state.hull[:],b)
    }
    for row in 0..<count {state.hull[row]=root(state.hull[:],i32(row))}
    return true
}

// Floods and drains the enclosures: after the joins of the tick, before the
// physics reads the Fluid rows.
@(step="fixed",stage="simulate",before="physics_prepare",server)
modular_flood :: proc(
    state:^Modular_State,enclosures:^core.Table(Enclosure),fluids:^core.Table(phys.Fluid),ports:^core.Table(Port,.Read),modules:^core.Table(Module,.Read),
    volumes:^core.Table(volume.Volume,.Read),transforms:^core.Table(core.Transform,.Read),parents:^core.Table(core.Parent,.Read),physics:core.Ref(phys.Physics_State),time:core.Time,problems:^core.Problems,
) {
    if core.count(enclosures)==0 {return}
    seen:=state.seen
    changed:=core.touched(ports,&seen[0]) | core.touched(modules,&seen[1]) | core.touched(parents,&seen[2])
    if changed || len(state.hull)!=core.count(modules) || len(state.port_module)!=core.count(ports) {
        if !hulls_make(state,ports,modules,parents) {
            core.report(problems,core.NONE,"modular.memory","no memory for the hulls of %d modules and %d ports, so no enclosure floods or drains in this tick",core.count(modules),core.count(ports))
            return
        }
        state.seen=seen
    }
    for &level in state.level {level=min(f32)}
    for &breach in state.breach {breach=core.NONE}
    for row in 0..<core.count(ports) {
        e:=core.entity_at(ports,row)
        port:=core.at(ports,row)
        module:=state.port_module[row]
        if module<0 || port.sealed || joined(ports,e,port) {continue}
        world,_:=core.world_of(transforms,parents,e)
        sample,_,found:=phys.fluid_at(physics,world.position+PORT_PROBE*mm.quat_forward(world.rotation))
        if !found || sample.density<=0 {continue}
        hull:=state.hull[module]
        level:=min(world.position.y,sample.height)
        if level>state.level[hull] {state.level[hull],state.breach[hull]=level,e}
    }
    for row in 0..<core.count(enclosures) {
        e:=core.entity_at(enclosures,row)
        module:=core.row_of(modules,module_of(modules,parents,e))
        fluid,dry:=core.get(fluids,e)
        region,has_region:=core.get(volumes,e)
        // The air of its volume when dry, as the physics makes it: from its floor to its top, a box or an
        // outline upright, a round one as its entity turns it.
        world,_:=core.world_of(transforms,parents,e)
        half:f32
        #partial switch region.shape {
        case .Box,.Outline:
            half=region.extents.y*abs(world.scale.y)
        case .Sphere,.Capsule,.Cylinder:
            box:=volume.bounds(region,world)
            half=0.5*(box.max.y-box.min.y)
        }
        if module<0 || !dry || fluid.density>0 || !has_region || !(half>0) {
            core.report(problems,e,"modular.enclosure","its Enclosure floods nothing: it goes on the entity of a dry volume (a Fluid of density 0 in a Volume of shape Box, Outline, Sphere, Capsule or Cylinder) under a Module; add them")
            continue
        }
        hull:=state.hull[module]
        if core.at(enclosures,row).breach!=state.breach[hull] {core.edit_at(enclosures,row).breach=state.breach[hull]}
        enclosure:=core.at(enclosures,row)
        floor,height:=world.position.y-half,2*half
        target:=clamp((state.level[hull]-floor)/height,0,1)
        speed:=max(target>fluid.fill?enclosure.flood:enclosure.drain,0)
        fill:=target>fluid.fill?min(fluid.fill+speed*time.dt/height,target):max(fluid.fill-speed*time.dt/height,target)
        if fill!=fluid.fill {core.edit(fluids,e).fill=fill}
    }
}
