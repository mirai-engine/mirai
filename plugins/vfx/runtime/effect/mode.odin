package effect

import "core:math/linalg"

Particle_Mode :: enum u8 {Stateless,Stateful}

Particle_Stateful_Reason :: enum u8 {
    None, Collision, Medium, Attractor, World_Forces, Ribbon, Sub_Emitter, Program, Surface_Shape,
    Channel_Listener, Distance_Emission, World_Space_Moving, Depth_Sort, Particle_Lights,
    Vortex, Orbit_Acceleration, Lit_Shadows, Multi_Mesh, Birth_Windows,
}

particle_mode_names :: proc "contextless" (mode:Particle_Mode,reason:Particle_Stateful_Reason) -> (string,string) {
    names:=[Particle_Stateful_Reason]string{
        .None="",.Collision="collision",.Medium="medium",.Attractor="attractor",
        .World_Forces="world_forces",.Ribbon="ribbon",.Sub_Emitter="sub_emitter",
        .Program="program",.Surface_Shape="surface_shape",.Channel_Listener="channel_listener",
        .Distance_Emission="distance_emission",.World_Space_Moving="world_space_moving",
        .Depth_Sort="depth_sort",.Particle_Lights="particle_lights",
        .Vortex="vortex",.Orbit_Acceleration="orbit_acceleration",.Lit_Shadows="lit_shadows",
        .Multi_Mesh="multi_mesh",.Birth_Windows="birth_windows",
    }
    return mode==.Stateless?"stateless":"stateful",names[reason]
}

particle_layer_static_mode :: proc "contextless" (info:^Particle_Info) -> (Particle_Mode,Particle_Stateful_Reason) {
    switch {
    case info.collision!=.None: return .Stateful,.Collision
    case info.medium!=.Any: return .Stateful,.Medium
    case info.attractor_strength!=0: return .Stateful,.Attractor
    case info.vortex_strength!=0 || info.vortex_pull!=0: return .Stateful,.Vortex
    case info.render==.Ribbon: return .Stateful,.Ribbon
    case info.trigger!=.None && info.sub_particle!={}: return .Stateful,.Sub_Emitter
    case info.program[0]!=0: return .Stateful,.Program
    case info.shape==.Surface: return .Stateful,.Surface_Shape
    case info.rate_over_distance>0: return .Stateful,.Distance_Emission
    case particle_sorted(info): return .Stateful,.Depth_Sort
    case info.render==.Light || info.light.intensity>0:
        return .Stateful,.Particle_Lights
    case info.lit && info.render!=.Mesh: return .Stateful,.Lit_Shadows
    }
    if info.render==.Mesh {
        count:=0
        for mesh in info.meshes {if mesh!={} {count+=1}}
        if count>1 {return .Stateful,.Multi_Mesh}
    }
    return .Stateless,.None
}

// Whether the particles of a layer are drawn back to front. What adds,
// multiplies or shifts gives the same in any order, and so does one color over
// itself: Auto sorts the others where they overlap. That of a Mesh depends on
// its material (vfx.emitter_desc).
particle_sorted :: proc "contextless" (m:^Particle_Info) -> bool {
    switch m.render {
    case .Ribbon,.Light: return false // a ribbon is laid along its path
    case .Mesh: return m.sort==.On
    case .Beam: return m.blend==.Alpha && m.sort==.On
    case .Billboard,.Velocity,.Horizontal:
    }
    if m.blend!=.Alpha || m.sort!=.Auto {return m.blend==.Alpha && m.sort==.On}
    varies:=m.lit || m.material!={} || m.program[0]!=0 || m.colors[0].rgb!=m.colors[1].rgb
    gradient:=&m.color_over_life
    for color in gradient.colors[:particle_key_count(gradient.times[:])] {varies||=color.rgb!=gradient.colors[0].rgb}
    return varies && particle_overlaps(m)
}

// Whether the living particles of a layer cover a share of where they are,
// seen from its narrowest side: rain, snow and motes hardly meet.
particle_overlaps :: proc "contextless" (m:^Particle_Info) -> bool {
    LEAST :: 0.25
    scale:=particle_scale(m)
    keys:=&m.size_over_life
    curve:f32
    count:=particle_key_count(keys.times[:])
    for value in keys.values[:count] {curve+=value/f32(count)}
    side:=(m.size.x+m.size.y)/2*curve
    spread:=(abs(m.speed.x)+abs(m.speed.y)+2*abs(m.radial_speed))/2*(m.lifetime.x+m.lifetime.y)/4+abs(m.noise)+side/2
    half:[3]f32
    switch m.shape {
    case .Point,.Surface:
    case .Sphere,.Hemisphere: half=m.shape_size.x
    case .Cone,.Circle: half={m.shape_size.x,0,m.shape_size.x}
    case .Cylinder: half={m.shape_size.x,m.shape_size.y,m.shape_size.x}
    case .Box: half=linalg.abs(m.shape_size)
    case .Line: half.x=m.shape_size.x
    }
    half+=spread
    narrow:=4*min(half.x*half.y,half.y*half.z,half.x*half.z)
    return particle_alive(m)*side*side*scale.x*scale.y>LEAST*narrow
}
