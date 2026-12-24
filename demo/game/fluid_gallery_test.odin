package game

import "core:testing"
import "mirai:std/base"
import phys "plugins:physics/runtime"

// A label says the medium, its temperature in degrees Celsius and its properties in the units a reader
// expects; a gas has no surface tension to say, and a state outside its data says so. What a medium takes of the top
// band of the mixer is said on a line of its own, in dB a meter, where a room hears it: 6.3 Np/m of CO2 is 54.7 dB/m, the 6.5e-6 Np/m of
// fresh water nothing.
@(test)
a_station_tells_the_properties_of_its_fluid :: proc(t:^testing.T) {
    water:=phys.Fluid_Properties{temperature=293.15,density=998.21,viscosity=1.0016e-3,surface_tension=0.07275,sound_speed=1482.4,sound_absorption={4e-9,1.6e-7,6.5e-6}}
    title,detail:=fluid_station_text("water",water)
    testing.expect_value(t,base.text_get(title[:]),"Water, 20.0 C")
    testing.expect_value(t,base.text_get(detail[:]),"rho 998.2 kg/m3  mu 1 mPa s  sigma 72.8 mN/m  c 1482 m/s")
    gas:=phys.Fluid_Properties{temperature=293.15,density=6.07,viscosity=1.52e-5,sound_speed=136,flags={.Gas}}
    title,detail=fluid_station_text("sulfur_hexafluoride",gas)
    testing.expect_value(t,base.text_get(title[:]),"Sulfur hexafluoride, 20.0 C")
    testing.expect_value(t,base.text_get(detail[:]),"rho 6.07 kg/m3  mu 0.0152 mPa s  c 136 m/s\nvoice formants x0.40")
    co2:=phys.Fluid_Properties{temperature=293.15,density=1.839,viscosity=1.47e-5,sound_speed=268.1,sound_absorption={0.004,0.16,6.3},flags={.Gas}}
    _,detail=fluid_station_text("carbon_dioxide",co2)
    testing.expect_value(t,base.text_get(detail[:]),"rho 1.839 kg/m3  mu 0.0147 mPa s  c 268.1 m/s\n16 kHz loses 54.7 dB/m  voice formants x0.78")
    glycerol_heard:=phys.Fluid_Properties{temperature=293.15,density=1264,viscosity=1.415,sound_speed=1923,sound_absorption={0,0,0.00115}}
    _,detail=fluid_station_text("glycerol",glycerol_heard)
    testing.expect_value(t,base.text_get(detail[:]),"rho 1264 kg/m3  mu 1415 mPa s  c 1923 m/s")
    mercury:=phys.Fluid_Properties{temperature=293.15,density=13546,viscosity=1.556e-3,surface_tension=0.476,sound_speed=1418}
    _,detail=fluid_station_text("mercury",mercury)
    testing.expect_value(t,base.text_get(detail[:]),"rho 13546 kg/m3  mu 1.56 mPa s  sigma 476 mN/m  c 1418 m/s")
    glycerol:=phys.Fluid_Properties{temperature=293.15,density=1264,viscosity=1.415,surface_tension=0.0597}
    title,detail=fluid_station_text("Glycerol",glycerol)
    testing.expect_value(t,base.text_get(title[:]),"Glycerol, 20.0 C")
    testing.expect_value(t,base.text_get(detail[:]),"rho 1264 kg/m3  mu 1415 mPa s  sigma 59.7 mN/m")
    hot:=phys.Fluid_Properties{temperature=1900,density=6952,viscosity=4.9e-3,flags={.Melt,.Out_Of_Range}}
    title,detail=fluid_station_text("iron",hot)
    testing.expect_value(t,base.text_get(title[:]),"Iron, 1626.8 C, outside its data")
    testing.expect_value(t,base.text_get(detail[:]),"rho 6952 kg/m3  mu 4.9 mPa s")
}

// A room label says how long its room rings for in two decimals, or that it is still measuring.
@(test)
a_room_tells_how_long_it_rings :: proc(t:^testing.T) {
    title,detail:=room_station_text("Concrete room",{4.123,2.5,1.017})
    testing.expect_value(t,base.text_get(title[:]),"Concrete room")
    testing.expect_value(t,base.text_get(detail[:]),"rings 4.12 s at 400 Hz, 1.02 s at 16 kHz")
    _,detail=room_station_text("Soft room",{0.4,0,0})
    testing.expect_value(t,base.text_get(detail[:]),"measuring how long it rings...")
}

// A shaker slides out as a cosine eases it, holds, slides back and holds, again and again.
@(test)
a_shaker_slides_holds_and_comes_back :: proc(t:^testing.T) {
    s:=Gallery_Shaker{reach=0.02,move=0.3,hold=6}
    expect :: proc(t:^testing.T,s:Gallery_Shaker,at:f64,want:f32,loc:=#caller_location) {
        got:=gallery_shaker_at(s,at)
        testing.expectf(t,abs(got-want)<1e-6,"at %v s: %v, expected %v",at,got,want,loc=loc)
    }
    expect(t,s,0,0)
    expect(t,s,0.15,0.01)
    expect(t,s,0.3,0.02)
    expect(t,s,3,0.02)
    expect(t,s,6.45,0.01)
    expect(t,s,6.6,0)
    expect(t,s,12.6+0.15,0.01) // the next going
    testing.expect_value(t,gallery_shaker_at({reach=1},5),0)
}

// A pour gives its flow, and more by its rise for the first part of each period; without a period, its flow.
@(test)
a_pour_pulses_over_its_flow :: proc(t:^testing.T) {
    p:=Gallery_Pour{flow=5e-5,rise=0.5,every=3,lasts=0.5}
    testing.expect_value(t,gallery_pour_at(p,0),f32(5e-5)*1.5)
    testing.expect_value(t,gallery_pour_at(p,0.49),f32(5e-5)*1.5)
    testing.expect_value(t,gallery_pour_at(p,0.5),f32(5e-5))
    testing.expect_value(t,gallery_pour_at(p,2.9),f32(5e-5))
    testing.expect_value(t,gallery_pour_at(p,3.2),f32(5e-5)*1.5)
    testing.expect_value(t,gallery_pour_at({flow=5e-5,rise=0.5},10),f32(5e-5))
    testing.expect_value(t,gallery_pour_at({flow=-1},0),0)
}

// A roller rolls as a sine of its amplitude and period while on, and stands upright while off.
@(test)
a_roller_rolls_while_on :: proc(t:^testing.T) {
    r:=Gallery_Roller{amplitude=0.1,period=2,on=true}
    expect :: proc(t:^testing.T,r:Gallery_Roller,at:f64,want:f32,loc:=#caller_location) {
        got:=gallery_roll_at(r,at)
        testing.expectf(t,abs(got-want)<1e-6,"at %v s: %v, expected %v",at,got,want,loc=loc)
    }
    expect(t,r,0,0)
    expect(t,r,0.5,0.1)
    expect(t,r,1.5,-0.1)
    expect(t,r,2.5,0.1)
    r.on=false
    expect(t,r,0.5,0)
}

// A sloshing label says, for each liquid, the frequency it rings at and how long it takes to settle (or that it
// never does, undamped), two to a line.
@(test)
a_sloshing_station_tells_each_liquid :: proc(t:^testing.T) {
    title,detail:=slosh_station_text({"water","glycerol","mercury"},{2.381,2.369,2.382},{21.66,0.648,64.2},{.Mechanical,.Mechanical,.Mechanical},{0,0,0})
    testing.expect_value(t,base.text_get(title[:]),"Sloshing: Hz it rings at, s to settle by 1/e")
    testing.expect_value(t,base.text_get(detail[:]),"water 2.38 Hz 21.7 s  glycerol 2.37 Hz 0.648 s\nmercury 2.38 Hz 64.2 s")
    _,detail=slosh_station_text({"water","water","water"},{0.745,0,0},{9.5,0,0},{.Mechanical,.Shallow,.Vof},{0,0,16})
    testing.expect_value(t,base.text_get(detail[:]),"water 0.75 Hz 9.5 s  water as shallow water, 32x32\nwater as a volume of fluid, 16 across")
    _,detail=slosh_station_text({"water"},{2.381},{0},{.Mechanical},{0})
    testing.expect_value(t,base.text_get(detail[:]),"water 2.38 Hz, never settles")
}
