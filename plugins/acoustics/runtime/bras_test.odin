package acoustics

import "core:log"
import "core:slice"
import "core:testing"
import mixer "mirai:audio"

// The seminar room of RWTH Aachen, scene CR2 of the Benchmark for Room Acoustical Simulation (Aspöck et al. 2020),
// as Dijkman, Hoekstra & Hornikx (2025) simplified it for their comparison of open-source simulation tools: 192
// triangles, the fitted absorption and the estimated scattering of BRAS, its two dodecahedron positions and five
// microphones. The rays of the plugin read its reverberation (T30), early decay (EDT) and clarity (C80) as
// ISO 3382-1 measures them, and they are held to what BRAS measured there, the mean of its ten positions in each
// octave from 125 Hz to 4 kHz.

// https://matualeman.ar/en/posts/fluid-gallery-for-mirai/
// https://doi.org/10.14279/depositonce-6726.3 - CC BY-SA 4.0
@(private="file") BRAS_CR2 :: #load("testdata/bras_cr2.txt",string)
@(private="file") BRAS_OCTAVES :: [6]f64{125,250,500,1000,2000,4000}

@(private="file")
Bras_Material :: enum {Plaster,Concrete,Windows,Floor,Ceiling}
@(private="file")
BRAS_NAMES :: [Bras_Material]string{.Plaster="plaster",.Concrete="concrete",.Windows="windows",.Floor="floor",.Ceiling="ceiling"}

// The fitted estimates of BRAS (3_surface_descriptions, _csv/fitted_estimates/mat_CR2_*.csv), its absorption fitted
// to the measured reverberation by Eyring's formula: the mean of the three thirds of each octave.
@(private="file")
BRAS_ABSORPTION :: [Bras_Material][6]f32{
    .Plaster  = {0.0393,0.0437,0.0407,0.0443,0.0477,0.0367},
    .Concrete = {0.0917,0.0687,0.0543,0.0580,0.0587,0.0440},
    .Windows  = {0.1877,0.0863,0.0457,0.0603,0.1050,0.0580},
    .Floor    = {0.0790,0.0813,0.0697,0.0653,0.0623,0.0433},
    .Ceiling  = {0.0857,0.0937,0.0523,0.0480,0.0470,0.0640},
}
// Estimated from the depth of each surface, 0.5 d/(c/f) held to 0.05 to 0.99 (Documentation.pdf, eq. 3).
@(private="file")
BRAS_SCATTERING :: [Bras_Material][6]f32{
    .Plaster  = {0.05,0.05,0.0507,0.0663,0.0943,0.1323},
    .Concrete = {0.05,0.05,0.05,0.0603,0.0853,0.1210},
    .Windows  = {0.05,0.05,0.05,0.05,0.0547,0.0763},
    .Floor    = {0.05,0.05,0.05,0.0507,0.0663,0.0940},
    .Ceiling  = {0.074,0.1053,0.1487,0.21,0.2973,0.419},
}

// LS1 and LS2, MP1 to MP5, in the frame of the simplified model (S_and_R.txt): those of BRAS moved by
// (3.036, 4.255, 0) m. The dodecahedron's middle driver.
@(private="file") BRAS_SOURCES :: [2][3]f32{{3.967,1.708,1.023},{3.155,7.135,1.023}}
@(private="file") BRAS_RECEIVERS :: [5][3]f32{{2.043,5.681,1.23},{3.475,4.108,1.23},{4.397,3.652,1.23},{1.926,3.999,1.23},{2.038,2.846,1.23}}
// 19.5 C and 41.7 % (Documentation.pdf, CR2).
@(private="file") BRAS_AIR :: mixer.Air{292.65,41.7,101325}

// The ten dodecahedron RIRs of BRAS (1_scene_descriptions-CR2, RIRs/wav/CR2_RIR_LS*_MP*_Dodecahedron.wav) read by
// ISO 3382-1: third-order Butterworth octaves, the noise of their last tenth taken off and the decay cut where it
// comes within 5 dB of it, T30 from -5 to -35 dB, EDT from 0 to -10 dB, C80 from the arrival 20 dB below the peak.
// The mean of the ten positions, then their standard deviation.
@(private="file")
Bras_Measured :: struct {t30,edt,c80:[6]f64}
@(private="file")
BRAS_MEASURED :: [2]Bras_Measured{
    {t30={1.403,1.796,2.012,1.941,1.757,1.549},edt={1.362,1.483,1.950,1.906,1.724,1.552},c80={1.314,0.830,-1.209,-0.840,-0.109,0.209}},
    {t30={0.135,0.162,0.040,0.041,0.014,0.010},edt={0.201,0.103,0.100,0.063,0.039,0.027},c80={1.750,1.283,0.645,0.525,0.623,0.392}},
}

@(private="file") BRAS_RAYS :: 2500
@(private="file") BRAS_DETECTOR :: f32(0.5)
// The rays read a decay of 2 s down 45 dB in this time; decay_of adds back what is past it.
@(private="file") BRAS_SECONDS :: f32(1.5)

@(private="file")
bras_simulate :: proc() -> (read:Bras_Measured,escaped:int) {
    names,absorption,scattering:=BRAS_NAMES,BRAS_ABSORPTION,BRAS_SCATTERING
    room:=polygon_room(BRAS_CR2,"",slice.enumerated_array(&names))
    defer polygon_room_free(&room)
    octaves:=BRAS_OCTAVES
    speed:=f32(mixer.air_sound_speed(BRAS_AIR))
    for first in ([2]int{0,3}) {
        polygon_room_octaves(&room,first,slice.enumerated_array(&absorption),slice.enumerated_array(&scattering))
        medium:[BANDS]f32
        for b in 0..<BANDS {medium[b]=f32(mixer.air_absorption_at(BRAS_AIR,octaves[first+b]))}
        for source,s in BRAS_SOURCES {
            for receiver in BRAS_RECEIVERS {
                echogram:=new(Echogram)
                defer free(echogram)
                trace(echogram,{user=&room,probe=polygon_probe},{origin=source,receiver=receiver,detector=BRAS_DETECTOR,medium=medium,speed=speed,seconds=BRAS_SECONDS,floor=1e-6,seed=u64(21+s),count=BRAS_RAYS},polygon_surface,&room)
                escaped+=echogram.escaped
                direct_add(echogram,BRAS_RAYS,BRAS_DETECTOR,length3(receiver-source),speed,medium)
                d:=decay_of(echogram)
                for b in 0..<BANDS {
                    read.t30[first+b]+=f64(d.t30[b])/10
                    read.edt[first+b]+=f64(d.edt[b])/10
                    read.c80[first+b]+=f64(clarity(echogram,b,0.08))/10
                }
            }
        }
    }
    return
}

// The share the times may stand off from those measured: four just noticeable differences of ISO 3382-1 (5 %).
@(private="file") BRAS_TIMES :: 0.2

// The rays read each time within four just noticeable differences of what BRAS measured and each clarity within two
// standard deviations of its ten positions, in every octave. They ring 4 to 16 % long and read the clarity up to
// 1 dB low: the simplified model has 4 % less surface than the one BRAS fitted its absorption to by Eyring, and
// below 1 kHz, where BRAS holds the scattering at its floor of 0.05, the field is far from diffuse and rings 12 to
// 20 % past Eyring; from 1 kHz up the rays come within 4 % of Eyring for the same surfaces.
@(test)
the_seminar_room_of_bras_rings_as_measured :: proc(t:^testing.T) {
    measured:=BRAS_MEASURED
    m,sd:=measured[0],measured[1]
    octaves:=BRAS_OCTAVES
    read,escaped:=bras_simulate()
    testing.expectf(t,escaped<20*BRAS_RAYS/50,"%d of %d rays escaped",escaped,20*BRAS_RAYS)
    for o in 0..<6 {
        log.infof("%v Hz: T30 %.3f s (measured %.3f +- %.3f), EDT %.3f s (%.3f +- %.3f), C80 %.2f dB (%.2f +- %.2f)",
            octaves[o],read.t30[o],m.t30[o],sd.t30[o],read.edt[o],m.edt[o],sd.edt[o],read.c80[o],m.c80[o],sd.c80[o])
        testing.expectf(t,abs(read.t30[o]/m.t30[o]-1)<=BRAS_TIMES,"%v Hz: T30 %.3f s, measured %.3f",octaves[o],read.t30[o],m.t30[o])
        testing.expectf(t,abs(read.edt[o]/m.edt[o]-1)<=BRAS_TIMES,"%v Hz: EDT %.3f s, measured %.3f",octaves[o],read.edt[o],m.edt[o])
        testing.expectf(t,abs(read.c80[o]-m.c80[o])<=2*sd.c80[o],"%v Hz: C80 %.2f dB, measured %.2f +- %.2f",octaves[o],read.c80[o],m.c80[o],sd.c80[o])
    }
}
