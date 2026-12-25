package acoustics

import "core:testing"

// The materials of the table are those of the PTB database of absorption coefficients, from which Vorländer 2008
// took his Annex (abstab_wf.xls, sheet "selection table", 2595 rows): each one is the row named here, octave by
// octave from 125 Hz to 4 kHz, and to 8 kHz where the row has it. Hard_Average and Wood have no 8 kHz there; their
// 8 kHz is Vorländer's.
@(test)
the_materials_are_those_of_the_ptb_database :: proc(t:^testing.T) {
    Row :: struct {
        material:Surface_Material,
        number:int,       // of the row in the database
        octaves:[7]f32,   // 125 Hz to 8 kHz
        top:int,          // the octaves the row has
    }
    rows:=[?]Row{
        {.Hard_Average,616,{0.02,0.02,0.03,0.03,0.04,0.05,0},6},     // Dalenbäck, the data set of CATT
        {.Rough_Concrete,29,{0.02,0.03,0.03,0.03,0.04,0.07,0.07},7},  // Odeon, index 100
        {.Smooth_Concrete,30,{0.01,0.01,0.02,0.02,0.02,0.05,0.05},7}, // Odeon, index 101
        {.Glass,207,{0.08,0.04,0.03,0.03,0.02,0.02,0.02},7},          // Odeon, index 600
        {.Wood,355,{0.18,0.12,0.10,0.09,0.08,0.07,0},6},              // Heckl and Müller 1994
        {.Carpet,158,{0.08,0.08,0.30,0.60,0.75,0.80,0.80},7},         // Odeon, index 508
        {.Cotton_Curtains,159,{0.30,0.45,0.65,0.56,0.59,0.71,0.71},7},// Odeon, index 1105
        {.Rockwool,725,{0.22,0.65,0.92,0.90,0.88,0.88,0.88},7},       // RAMSETE
    }
    table:=SURFACE_OCTAVES
    for row in rows {
        for o in 0..<row.top {
            testing.expectf(t,table[row.material][o]==row.octaves[o],"%v, octave %d: %v, row %d of the database %v",row.material,o,table[row.material][o],row.number,row.octaves[o])
        }
    }
}
