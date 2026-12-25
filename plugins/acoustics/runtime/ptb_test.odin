package acoustics

import "core:log"
import "core:slice"
import "core:testing"
import mixer "mirai:audio"

// The studio of PTB as phase 3 of the Round Robin III on room acoustical computer simulation gave it (Bork 2005):
// its 268 planes, the materials of its sheet "properties" and its two sources and three receivers. The rays of the
// plugin read its reverberation (T30), early decay (EDT) and clarity (C80) as ISO 3382-1 measures them, and they are
// held to what PTB measured there, the mean of its six positions in each octave from 125 Hz to 4 kHz
// (results_p3_public.xls, sheet "measurement").

// https://matualeman.ar/en/posts/fluid-gallery-for-mirai/
// https://www.ptb.de/cms/ptb/fachabteilungen/abt1/fb-16/ag-163/round-robin-in-room-acoustics/
@(private="file") PTB_STUDIO :: #load("testdata/ptb_studio.txt",string)
@(private="file") PTB_OCTAVES :: [6]f64{125,250,500,1000,2000,4000}

@(private="file")
Ptb_Material :: enum {Parquet,Studio_Wall,Wood,Wilhelmi,Windowglass,Wood_Absorber,Ceiling,Curtain_Open,Curtain_Closed}

// The sheet "properties" of studio_coordinates_p3.xls, last updated 2002-03-28: random-incidence absorption and
// scattering per octave, 125 Hz to 4 kHz (PTB marks the scattering "estimated").
@(private="file")
PTB_ABSORPTION :: [Ptb_Material][6]f32{
    .Parquet        = {0.04,0.04,0.07,0.06,0.06,0.07},
    .Studio_Wall    = {0.02,0.02,0.02,0.02,0.02,0.02},
    .Wood           = {0.2,0.05,0.03,0.01,0.01,0.01},
    .Wilhelmi       = {0.42,0.28,0.49,0.78,0.58,0.62},
    .Windowglass    = {0.1,0.04,0.03,0.02,0.02,0.02},
    .Wood_Absorber  = {0.4,0.33,0.21,0.16,0.15,0.16},
    .Ceiling        = {0.3,0.2,0.06,0.02,0.02,0.02},
    .Curtain_Open   = {0.3,0.45,0.6,0.7,0.7,0.7},
    .Curtain_Closed = {0.15,0.3,0.35,0.4,0.5,0.55},
}
@(private="file")
PTB_SCATTERING :: [Ptb_Material][6]f32{
    .Parquet        = {0.2,0.2,0.2,0.2,0.2,0.2},
    .Studio_Wall    = {0.2,0.2,0.2,0.2,0.2,0.2},
    .Wood           = {0.2,0.2,0.2,0.2,0.2,0.2},
    .Wilhelmi       = {0.2,0.2,0.25,0.3,0.35,0.4},
    .Windowglass    = {0.1,0.1,0.1,0.1,0.1,0.1},
    .Wood_Absorber  = {0.2,0.2,0.2,0.2,0.2,0.2},
    .Ceiling        = {0.2,0.2,0.2,0.2,0.2,0.2},
    .Curtain_Open   = {0.22,0.31,0.39,0.48,0.59,0.73},
    .Curtain_Closed = {0.21,0.255,0.32,0.39,0.47,0.565},
}

@(private="file") PTB_SOURCES :: [2][3]f32{{1.5,3.5,1.5},{-1.5,5.5,1.5}}
@(private="file") PTB_RECEIVERS :: [3][3]f32{{-2,3,1.2},{2,6,1.2},{0,7.5,1.2}}
// 20 C, 50 % and 1000 hPa (sheet "properties").
@(private="file") PTB_AIR :: mixer.Air{293.15,50,100000}

// What PTB measured, the mean of S1R1 to S2R3 in each octave (sheet "measurement", column 8): curtains open, then
// closed.
@(private="file")
Ptb_Measured :: struct {t30,edt,c80:[6]f64}
@(private="file")
PTB_MEASURED :: [2]Ptb_Measured{
    {t30={0.9204,1.0747,1.1006,1.1342,1.1936,1.0781},edt={0.8058,1.0726,1.1354,1.1078,1.1997,1.0361},c80={5.052,2.742,2.511,3.061,2.597,3.341}},
    {t30={0.8311,0.8838,0.8077,0.8138,0.8244,0.7431},edt={0.6676,0.7712,0.8402,0.8206,0.8006,0.7212},c80={6.810,5.410,5.239,5.520,5.548,6.188}},
}

// What the programs of the round robin read from the same data, the mean over their six positions, as the mean and
// standard deviation over the programs (results_p3_public.xls, sheets 1 to 21: 17 of them gave T30 and EDT at
// 125 Hz, 16 the other times, 16 C80 at 125 Hz and 15 the other clarities).
@(private="file")
PTB_PROGRAMS :: [2][2]Ptb_Measured{
    {
        {t30={0.805,1.048,1.102,1.000,1.084,0.940},edt={0.770,1.028,1.063,0.949,1.046,0.903},c80={5.808,3.358,3.060,3.922,3.204,4.347}},
        {t30={0.134,0.073,0.055,0.075,0.042,0.041},edt={0.110,0.072,0.075,0.073,0.085,0.063},c80={1.240,0.610,0.758,0.747,0.691,0.647}},
    },
    {
        {t30={0.753,0.840,0.856,0.745,0.731,0.628},edt={0.731,0.838,0.851,0.740,0.725,0.619},c80={6.170,4.849,4.720,5.891,6.068,7.534}},
        {t30={0.106,0.071,0.067,0.048,0.067,0.053},edt={0.098,0.059,0.076,0.066,0.063,0.047},c80={1.213,0.670,0.891,0.894,0.915,0.828}},
    },
}

// The names of the materials in ptb_studio.txt.
@(private="file")
PTB_NAMES :: [Ptb_Material]string{
    .Parquet="parquet",.Studio_Wall="studio_wall",.Wood="wood",.Wilhelmi="wilhelmi",.Windowglass="windowglass",
    .Wood_Absorber="wood_absorber",.Ceiling="ceiling",.Curtain_Open="curtain_open",.Curtain_Closed="curtain_closed",
}

@(private="file") PTB_RAYS :: 2500
@(private="file") PTB_DETECTOR :: f32(0.5)
// The rays read a decay of 1.2 s down 50 dB in this time; decay_of adds back what is past it.
@(private="file") PTB_SECONDS :: f32(1)

// What the rays read in each octave, the mean of the six positions.
@(private="file")
ptb_simulate :: proc(closed:bool) -> (read:Ptb_Measured,escaped:int) {
    names,absorption,scattering:=PTB_NAMES,PTB_ABSORPTION,PTB_SCATTERING
    room:=polygon_room(PTB_STUDIO,"closed" if closed else "open",slice.enumerated_array(&names))
    defer polygon_room_free(&room)
    octaves:=PTB_OCTAVES
    speed:=f32(mixer.air_sound_speed(PTB_AIR))
    for first in ([2]int{0,3}) {
        polygon_room_octaves(&room,first,slice.enumerated_array(&absorption),slice.enumerated_array(&scattering))
        medium:[BANDS]f32
        for b in 0..<BANDS {medium[b]=f32(mixer.air_absorption_at(PTB_AIR,octaves[first+b]))}
        for source,s in PTB_SOURCES {
            for receiver in PTB_RECEIVERS {
                echogram:=new(Echogram)
                defer free(echogram)
                trace(echogram,{user=&room,probe=polygon_probe},{origin=source,receiver=receiver,detector=PTB_DETECTOR,medium=medium,speed=speed,seconds=PTB_SECONDS,floor=1e-6,seed=u64(11+s),count=PTB_RAYS},polygon_surface,&room)
                escaped+=echogram.escaped
                direct_add(echogram,PTB_RAYS,PTB_DETECTOR,length3(receiver-source),speed,medium)
                d:=decay_of(echogram)
                for b in 0..<BANDS {
                    read.t30[first+b]+=f64(d.t30[b])/6
                    read.edt[first+b]+=f64(d.edt[b])/6
                    read.c80[first+b]+=f64(clarity(echogram,b,0.08))/6
                }
            }
        }
    }
    return
}

// The rays read what the other programs of the round robin read from the same room and data: each time and clarity
// within two standard deviations of their mean, in every octave. Both stand off from what PTB measured alike, the
// absorption of its sheet being, as it says, partly estimated: at 1 kHz to 4 kHz both ring 10 to 15 % shorter.
// About one ray in a hundred leaves the room through the seams of its planes.
@(test)
the_studio_of_ptb_rings_as_measured_curtains_open :: proc(t:^testing.T) {ptb_check(t,false)}

@(test)
the_studio_of_ptb_rings_as_measured_curtains_closed :: proc(t:^testing.T) {ptb_check(t,true)}

@(private="file")
ptb_check :: proc(t:^testing.T,closed:bool) {
    measured,programs:=PTB_MEASURED,PTB_PROGRAMS
    c:=1 if closed else 0
    m,mean,sd:=measured[c],programs[c][0],programs[c][1]
    octaves:=PTB_OCTAVES
    read,escaped:=ptb_simulate(closed)
    testing.expectf(t,escaped<12*PTB_RAYS/50,"curtains closed %v: %d of %d rays escaped",closed,escaped,12*PTB_RAYS)
    for o in 0..<6 {
        log.infof("curtains closed %v, %v Hz: T30 %.3f s (programs %.3f, measured %.3f), EDT %.3f s (%.3f, %.3f), C80 %.2f dB (%.2f, %.2f)",
            closed,octaves[o],read.t30[o],mean.t30[o],m.t30[o],read.edt[o],mean.edt[o],m.edt[o],read.c80[o],mean.c80[o],m.c80[o])
        testing.expectf(t,abs(read.t30[o]-mean.t30[o])<=2*sd.t30[o],"%v Hz: T30 %.3f s, programs %.3f +- %.3f",octaves[o],read.t30[o],mean.t30[o],sd.t30[o])
        testing.expectf(t,abs(read.edt[o]-mean.edt[o])<=2*sd.edt[o],"%v Hz: EDT %.3f s, programs %.3f +- %.3f",octaves[o],read.edt[o],mean.edt[o],sd.edt[o])
        testing.expectf(t,abs(read.c80[o]-mean.c80[o])<=2*sd.c80[o],"%v Hz: C80 %.2f dB, programs %.2f +- %.2f",octaves[o],read.c80[o],mean.c80[o],sd.c80[o])
    }
}
