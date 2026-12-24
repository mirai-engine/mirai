package water

import "core:math"
import "core:testing"
import "mirai:core"
import "mirai:std/base"
import phys "plugins:physics/runtime"

@(test)
a_bubble_rings_where_minnaert_measured_it :: proc(t:^testing.T) {
    // Minnaert 1933, table I (p. 241): the volume (cm3) and pitch (Hz) of twelve bubbles in water, and their
    // mean log N + 1/3 log V = 2.734 +- 0.003. His formula sits 2 % under that mean; one bubble of his is half a
    // tone off his line (p. 241), the others within a fifth of a tone.
    Row :: struct {volume,hz:f32}
    rows := [?]Row{
        {0.0211,1940},{0.0211,1880},{0.0211,1960},{0.0254,1805},{0.0322,1710},{0.0265,1805},
        {0.0601,1370},{0.0519,1540},{0.0644,1350},{0.0547,1410},{0.1105,1150},{0.0958,1210},
    }
    for row in rows {
        radius:=math.cbrt(3*row.volume*1e-6/(4*math.PI))
        f:=bubble_frequency(radius,BUBBLE_DENSITY,BUBBLE_PRESSURE)
        testing.expectf(t,abs(f/row.hz-1)<0.08,"%v cm3: %v Hz against his %v",row.volume,f,row.hz)
    }
    radius:=f32(math.cbrt(3*1e-6/(4*math.PI))) // of a bubble of 1 cm3
    mean:=math.log10(bubble_frequency(radius,BUBBLE_DENSITY,BUBBLE_PRESSURE))
    testing.expectf(t,abs(mean-2.734)<0.011,"log N + 1/3 log V = %v against his 2.734",mean)
    // f r of water at one atmosphere: the 3.29 m/s plugins/water/sounds/bubbles.py writes the bank at.
    testing.expect(t,abs(bubble_frequency(0.001,BUBBLE_DENSITY,BUBBLE_PRESSURE)*0.001-3.29)<0.005)
    testing.expect(t,bubble_frequency(0,BUBBLE_DENSITY,BUBBLE_PRESSURE)==0 && bubble_frequency(0.001,0,BUBBLE_PRESSURE)==0)
}

@(test)
a_bubble_rings_lower_in_a_heavier_liquid_and_higher_deeper :: proc(t:^testing.T) {
    testing.expect(t,abs(bubble_pitch(BUBBLE_DENSITY,0,BUBBLE_PRESSURE)-1)<1e-6,"the bank as written")
    // The pitch is the ratio of Minnaert's frequencies at the same radius.
    cases := [?][3]f32{{13534,0,101325},{1261,0,101325},{998.2,10,101325},{998.2,0,70000}}
    for c in cases {
        want:=bubble_frequency(0.003,c[0],c[2]+c[0]*STANDARD_GRAVITY*c[1])/bubble_frequency(0.003,BUBBLE_DENSITY,BUBBLE_PRESSURE)
        got:=bubble_pitch(c[0],c[1],c[2])
        testing.expectf(t,abs(got/want-1)<1e-5,"%v: %v against %v",c,got,want)
    }
    testing.expect(t,abs(bubble_pitch(13534,0,101325)-0.2716)<0.001,"mercury, about two octaves down")
    testing.expect(t,abs(bubble_pitch(998.2,10,101325)-1.402)<0.002,"10 m down: twice the pressure")
    testing.expect(t,bubble_pitch(0,0,101325)==0,"none out of a liquid")
}

@(test)
a_splash_rings_its_bubbles_one_a_tick_and_a_moving_body_bubbles :: proc(t:^testing.T) {
    wet:Water_Wet
    births:core.Births
    defer delete(births.log.items)
    dt:=f32(1.0/60)
    above:=phys.Fluid_Body{entity=core.Entity(5),center={0,0.6,0},velocity={0,-5,0},volume=0,whole=0.125,surface=0,reach=0.4}
    heard:Liquid_Sounds
    bodies_step(&wet,{above},{},&births,dt,&heard)
    testing.expect(t,heard.count==0,"nothing rings before it is in")
    falling:=above
    falling.center.y,falling.volume=0.1,0.04
    rung:=0
    loud:f32
    for tick in 0..<SPLASH_RING_MOST+4 {
        heard={}
        bodies_step(&wet,{falling},{},&births,dt,&heard)
        for s in heard.sounds[:heard.count] {
            if s.kind!=.Splash {continue}
            rung+=1
            loud=s.volume
            testing.expect(t,s.by==falling.entity && s.at.y<falling.surface && abs(s.depth-SPLASH_BUBBLE_DEPTH)<1e-6)
        }
        falling.velocity.y=-0.2 // it slowed in the water
    }
    testing.expectf(t,rung>=1 && rung<=SPLASH_RING_MOST,"%v bubbles",rung)
    testing.expect(t,abs(loud-5/SPLASH_LOUD)<1e-5,"as loud as fast as it fell in")
    v,many:=splash_ring(20,1000)
    testing.expect(t,v==1 && many==SPLASH_RING_MOST,"at most")
    _,few:=splash_ring(2,4)
    testing.expect(t,few==1,"at least one")

    // A body moving under the surface rings one bubble each time it leaves bubbles.
    wet={}
    swimming:=phys.Fluid_Body{entity=core.Entity(9),center={0,-1,0},velocity={1.5,0,0},volume=0.08,whole=0.08,surface=0,reach=0.5}
    bubbling:=0
    for _ in 0..<BUBBLE_PAUSE*3 {
        heard={}
        bodies_step(&wet,{swimming},{},&births,dt,&heard)
        for s in heard.sounds[:heard.count] {
            if s.kind==.Bubbling {
                bubbling+=1
                testing.expect(t,s.depth>=BUBBLE_DEPTH && abs(s.volume-1.5/BUBBLING_LOUD)<1e-5)
            }
        }
    }
    testing.expectf(t,bubbling==3,"%v bubblings in three pauses",bubbling)
}

// Liquid that lands back in a volume of fluid rings a bubble of the splash set once a cubic centimetre of it lands
// in a tick, as loud as fast as it landed; the air a pour takes in rings whatever its volume.
@(test)
liquid_that_lands_in_a_vessel_rings_a_splash :: proc(t:^testing.T) {
    testing.expect_value(t,landing_ring({}),0)
    testing.expect_value(t,landing_ring({volume=0.5*LANDING_BUBBLE,speed=2}),0)
    testing.expect_value(t,landing_ring({volume=LANDING_BUBBLE,speed=SPLASH_LOUD/2}),0.5)
    testing.expect_value(t,landing_ring({volume=1,speed=2*SPLASH_LOUD}),1)
    testing.expect_value(t,landing_ring({volume=f32(0h7fc00000),speed=1}),0)
    testing.expect_value(t,landing_ring({volume=1e-9,speed=SPLASH_LOUD/2,kind=.Air}),0.5)
    testing.expect_value(t,landing_ring({volume=0,speed=SPLASH_LOUD,kind=.Air}),0)
    // A pour's bubbles of half a millimetre ring twice as high as the bank's millimetre; liquid at the bank's.
    testing.expect_value(t,landing_pitch({volume=1e-9,kind=.Air,radius=0.5e-3}),2)
    testing.expect_value(t,landing_pitch({volume=1,radius=0.5e-3}),1)
    testing.expect_value(t,landing_pitch({volume=1e-9,kind=.Air}),1)
    testing.expect_value(t,landing_pitch({volume=1e-9,kind=.Air,radius=0.5e-3},.Bank),1)
    // A pocket of 5 mm against a wall rings a fifth as high as the bank's millimetre, at least half as loud; an
    // impact as liquid that lands. The wall's settings pick which ring.
    pocket:=phys.Fluid_Landing{volume=2.6e-7,speed=1,kind=.Pocket,radius=5e-3}
    testing.expectf(t,abs(landing_pitch(pocket,.Sized,.Pocket)-0.2)<1e-6,"%v",landing_pitch(pocket,.Sized,.Pocket))
    // Without its section, d and h the Topliss form rings it as the hemisphere; with them, at its free mode, 208.7 Hz
    // of table 2's pocket against the bank's 1 mm bubble.
    testing.expect_value(t,landing_pitch(pocket),landing_pitch(pocket,.Sized,.Pocket))
    modes:=pocket
    modes.pocket={0.008,0.031,0.040}
    bank:=bubble_frequency(POUR_BANK_HINZE,BUBBLE_DENSITY,BUBBLE_PRESSURE)
    testing.expectf(t,abs(landing_pitch(modes)-pocket_frequency(0.008,0.031,0.040,BUBBLE_DENSITY,BUBBLE_PRESSURE)/bank)<1e-6,"%v",landing_pitch(modes))
    testing.expect(t,landing_heard(pocket,.Sized,.Topliss))
    testing.expect_value(t,landing_ring(pocket),0.5)
    testing.expect_value(t,landing_ring({volume=LANDING_BUBBLE,speed=SPLASH_LOUD/2,kind=.Impact}),0.5)
    testing.expect(t,landing_heard(pocket,.Sized,.Pocket) && !landing_heard(pocket,.Sized,.Impact))
    testing.expect(t,landing_heard({kind=.Impact},.Sized,.Impact) && !landing_heard({kind=.Impact},.Sized,.Silent))
    testing.expect(t,!landing_heard({kind=.Air},.Silent,.Pocket) && landing_heard({kind=.Liquid},.Silent,.Silent))
}

// Devin 1959's damping of a bubble of 1 mm (eq. 84): a Q of 25 in water at 20 C (van den Doel's bank: 29), 3.6 in
// glycerol, whose viscosity damps it (eq. 83); in solder at 473 K 23 with the air at room temperature and 17 with it
// at the melt's, whose hot air carries the heat away faster (eq. 54), 11 in iron at 1811 K.
@(test)
a_bubble_damps_as_devin_says :: proc(t:^testing.T) {
    W:=WATER_SOUND
    q:=1/bubble_damping(1e-3,W.density,W.sound_speed,W.viscosity,101325,293.15)
    testing.expectf(t,q>24 && q<27,"water: Q %v",q)
    q=1/bubble_damping(1e-3,1261,1920,1.41,101325,293.15)
    testing.expectf(t,q>3.4 && q<3.8,"glycerol: Q %v",q)
    solder:=phys.Fluid_Properties{temperature=473,density=8100,sound_speed=2400,viscosity=2e-3}
    room:=bubble_damping_ratio(solder,101325,.Room)
    hot:=bubble_damping_ratio(solder,101325)
    testing.expectf(t,room>1 && room<1.2 && hot>1.4 && hot<1.6,"solder: %v times water's at room temperature, %v hot",room,hot)
    iron:=phys.Fluid_Properties{temperature=1811,density=7030,sound_speed=3800,viscosity=5.5e-3}
    testing.expectf(t,abs(bubble_damping_ratio(iron,101325)-2.3)<0.15,"iron: %v",bubble_damping_ratio(iron,101325))
    testing.expect_value(t,bubble_damping_ratio(W,101325),1)
    testing.expect_value(t,bubble_damping(0,1000,1500,1e-3,101325,293),0)
    testing.expect_value(t,bubble_damping_ratio({},101325),1)
}

// A liquid rings the bank nearest in damping: water and mercury water's, a hot melt the hot one, glycerol the
// viscous; a bank the settings do not name gives way to the hot or water's.
@(test)
a_liquid_rings_the_bank_nearest_its_damping :: proc(t:^testing.T) {
    rings :: proc(t:^testing.T,settings:Water_Settings,kind:Liquid_Sound_Kind,damping:f32,want:base.Asset_Id,want_bank:f32,loc:=#caller_location) {
        sound,bank:=bubble_sound(settings,kind,damping)
        testing.expect_value(t,sound,want,loc=loc)
        testing.expect_value(t,bank,want_bank,loc=loc)
    }
    water_set,bubbling_set,viscous_set,viscous_bubbling_set:=base.Asset_Id{1,0},base.Asset_Id{2,0},base.Asset_Id{3,0},base.Asset_Id{4,0}
    hot_set,hot_bubbling_set:=base.Asset_Id{5,0},base.Asset_Id{6,0}
    settings:=Water_Settings{splash_sound=water_set,bubbling_sound=bubbling_set}
    rings(t,settings,.Splash,7,water_set,1) // no other banks: water's
    settings.viscous_splash_sound,settings.viscous_bubbling_sound=viscous_set,viscous_bubbling_set
    rings(t,settings,.Splash,1.5,water_set,1) // no hot bank: water's
    settings.hot_splash_sound,settings.hot_bubbling_sound=hot_set,hot_bubbling_set
    rings(t,settings,.Splash,1,water_set,1)    // water
    rings(t,settings,.Splash,1.25,water_set,1) // mercury
    rings(t,settings,.Splash,1.5,hot_set,BUBBLES_HOT_DAMPING)    // solder at 473 K
    rings(t,settings,.Bubbling,2.3,hot_bubbling_set,BUBBLES_HOT_DAMPING) // iron at 1811 K
    rings(t,settings,.Splash,7,viscous_set,BUBBLES_VISCOUS_DAMPING)  // glycerol at 20 C
    rings(t,settings,.Bubbling,7,viscous_bubbling_set,BUBBLES_VISCOUS_DAMPING)
    rings(t,settings,.Splash,f32(0h7fc00000),water_set,1)
    settings.viscous_splash_sound={}
    rings(t,settings,.Splash,7,hot_set,BUBBLES_HOT_DAMPING) // no viscous bank: the hot one
}

// What is left between a bank and a liquid is a fall: none for water in water's bank, and the liquid's own decay rate
// whatever the bank, so it does not jump where the nearest bank changes.
@(test)
a_bubble_falls_as_its_liquid_damps_it :: proc(t:^testing.T) {
    testing.expect_value(t,bubble_fall(1,1),0)
    testing.expect_value(t,bubble_fall(0,1),0)
    testing.expect_value(t,bubble_fall(1,0),0)
    for bank in ([]f32{1,BUBBLES_HOT_DAMPING,BUBBLES_VISCOUS_DAMPING}) {
        // The bank's sound ends BUBBLE_END down after a time as 1/bank: its rate and the fall's add up to the liquid's.
        for damping in ([]f32{0.8,1.41,1.42,2.3,4.0,4.1,7}) {
            rate:=(BUBBLE_END+bubble_fall(damping,bank))*bank/BUBBLE_END
            testing.expectf(t,abs(rate-damping)<1e-5,"damping %v by the bank of %v: %v",damping,bank,rate)
        }
    }
}

// Topliss, Cooker & Peregrine 1992: their table 2 (p. 1649), a pocket of their data no. 132-3 scaled, at 207, 42, 21,
// 4.2 and 2.1 Hz, and Witte's tank (p. 1646), r 0.0155, d 0.05, h 0.22 m at 83 Hz; the formula gives them within
// 1 %, in water at one atmosphere (their rho 1000, gamma 1.4 against the bank's 998.2 and 1.4029: a 0.2 % shift).
// Deeper under the surface it rings lower, nearer the bed lower still (their figure 7); a pocket as large as its
// depth is outside the model.
@(test)
a_pocket_against_the_wall_rings_at_its_free_mode :: proc(t:^testing.T) {
    cases:=[?]struct{r,d,h,hz:f32}{
        {0.008,0.031,0.040,207},{0.04,0.155,0.2,42},{0.08,0.31,0.4,21},{0.4,1.55,2.0,4.2},{0.8,3.1,4.0,2.1},
        {0.0155,0.05,0.22,83},
    }
    for c in cases {
        f:=pocket_frequency(c.r,c.d,c.h,1000,101325)*f32(math.sqrt(1.4/f64(BUBBLE_GAS_EXPONENT)))
        testing.expectf(t,abs(f/c.hz-1)<0.012,"r %v, d %v, h %v: %v Hz against %v",c.r,c.d,c.h,f,c.hz)
    }
    shallow:=pocket_frequency(0.01,0.05,0.05,1000,101325)
    testing.expect(t,pocket_frequency(0.01,0.05,0.2,1000,101325)<shallow)
    testing.expect(t,pocket_frequency(0.01,0.02,0.08,1000,101325)<shallow)
    testing.expect_value(t,pocket_frequency(0.1,0.05,0.05,1000,101325),0)
    testing.expect_value(t,pocket_frequency(0,0.05,0.05,1000,101325),0)
}
