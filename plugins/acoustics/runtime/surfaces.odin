package acoustics

import "core:math"
import mixer "mirai:audio"

BANDS :: mixer.BANDS

// The octave bands of the tables of materials, Hz: 125 to 8000.
OCTAVES :: [7]f32{125,250,500,1000,2000,4000,8000}

// What a surface does to a sound that reflects off it, random-incidence: the share of the energy of each band of
// the mixer it absorbs (ISO 354) and the share it scatters away from the specular direction (ISO 17497-1).
Surface :: struct {
    absorption:[BANDS]f32,
    scattering:f32,
}

// Materials of Vorländer 2008, Auralization, Annex (from the PTB database of Bork 2005): random-incidence
// absorption coefficients per octave, 125 Hz to 8 kHz. Each is a row of that database (surfaces_test.odin) but
// for 8 kHz, which it lacks for Hard_Average and Wood. Rockwool takes the database's 0.65 at 250 Hz, where
// Vorländer prints 0.6: its rows of 50 mm at 40, 70, 80 and 110 kg/m3 rise 0.59, 0.64, 0.65, 0.66 there.
Surface_Material :: enum u8 {
    Hard_Average,     // walls, hard surfaces average (brick walls, plaster, hard floors), p. 304
    Rough_Concrete,   // p. 304
    Smooth_Concrete,  // smooth unpainted concrete, p. 304
    Glass,            // single pane of glass, 3 mm, p. 305
    Wood,             // wood, 1.6 cm thick, on 4 cm wooden planks, p. 305
    Carpet,           // 9 mm tufted pile carpet on felt underlay, p. 306
    Cotton_Curtains,  // cotton curtains (0.5 kg/m2) draped to 3/4 area, about 130 mm from the wall, p. 306
    Rockwool,         // rockwool 50 mm thick, 80 kg/m3, p. 308 (row 725 of the database)
    Custom,           // the absorption and scattering an Acoustic_Surface gives itself
}

SURFACE_OCTAVES :: [Surface_Material][7]f32{
    .Hard_Average    = {0.02,0.02,0.03,0.03,0.04,0.05,0.05},
    .Rough_Concrete  = {0.02,0.03,0.03,0.03,0.04,0.07,0.07},
    .Smooth_Concrete = {0.01,0.01,0.02,0.02,0.02,0.05,0.05},
    .Glass           = {0.08,0.04,0.03,0.03,0.02,0.02,0.02},
    .Wood            = {0.18,0.12,0.10,0.09,0.08,0.07,0.07},
    .Carpet          = {0.08,0.08,0.30,0.60,0.75,0.80,0.80},
    .Cotton_Curtains = {0.30,0.45,0.65,0.56,0.59,0.71,0.71},
    .Rockwool        = {0.22,0.65,0.92,0.90,0.88,0.88,0.88},
    .Custom          = {},
}

// The scattering of a flat surface: below a structural length of an eighth of a wavelength it is "generally smaller
// than 0.05" (Vorländer 2008, Annex, p. 311); taken at that bound for every material of the table.
SCATTERING_FLAT :: f32(0.05)

// A body without an Acoustic_Surface reflects as the average of hard walls.
SURFACE_DEFAULT :: Surface_Material.Hard_Average

// What a surface takes of each band of the mixer: its octave values interpolated in log frequency at BAND_MIDDLES
// (400 Hz between 250 and 500, 2.53 kHz between 2 and 4 kHz); above 8 kHz the 8 kHz octave holds, the tables having
// none higher.
surface_bands :: proc "contextless" (octaves:[7]f32) -> (bands:[BANDS]f32) {
    centers:=OCTAVES
    for f,i in mixer.BAND_MIDDLES {
        bands[i]=octaves[len(octaves)-1]
        if f<=centers[0] {bands[i]=octaves[0];continue}
        for k in 0..<len(centers)-1 {
            if f>centers[k+1] {continue}
            share:=math.log2(f/centers[k])/math.log2(centers[k+1]/centers[k])
            bands[i]=octaves[k]+(octaves[k+1]-octaves[k])*share
            break
        }
    }
    return
}

// The surface of a material of the table.
surface_of_material :: proc "contextless" (material:Surface_Material) -> Surface {
    table:=SURFACE_OCTAVES
    m:=material if material<=max(Surface_Material) && material!=.Custom else SURFACE_DEFAULT
    return {surface_bands(table[m]),SCATTERING_FLAT}
}

@(component,description="What the surface of this body does to the sound that reflects off it: how much of each band it absorbs and how much it scatters, as a material of Vorländer's tables or as its own.")
Acoustic_Surface :: struct {
    material:Surface_Material,
    absorption:[BANDS]f32 `mirai:"min=0,max=1"`, // of each band, with Custom
    scattering:f32 `mirai:"min=0,max=1"`,        // with Custom
}

ACOUSTIC_SURFACE_DEFAULT :: Acoustic_Surface{material=SURFACE_DEFAULT}

// What an Acoustic_Surface does, its values clamped to 0..1 (a value that is no number is 1: all taken).
acoustic_surface :: proc "contextless" (a:Acoustic_Surface) -> Surface {
    if a.material!=.Custom {return surface_of_material(a.material)}
    s:Surface
    for &x,i in s.absorption {x=clamp(a.absorption[i],0,1) if a.absorption[i]==a.absorption[i] else 1}
    s.scattering=clamp(a.scattering,0,1) if a.scattering==a.scattering else 1
    return s
}
