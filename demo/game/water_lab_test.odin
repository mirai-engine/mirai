package game

import "core:testing"
import phys "plugins:physics/runtime"

// The lab takes each spectrum at its own scale: to Phillips the default A of its patch, from it the sea of the
// wind (1); between two seas of the wind A stays; an index out of the enum is held to it.
@(test)
the_water_lab_takes_each_spectrum_at_its_scale :: proc(t:^testing.T) {
    sea:=phys.FLUID_WAVES_DEFAULT
    sea.spectrum,sea.amplitude=.JONSWAP,1
    water_lab_spectrum(&sea,f64(phys.Wave_Spectrum.Phillips))
    testing.expect_value(t,sea.spectrum,phys.Wave_Spectrum.Phillips)
    testing.expect_value(t,sea.amplitude,phys.FLUID_WAVES_DEFAULT.amplitude)
    water_lab_spectrum(&sea,f64(phys.Wave_Spectrum.Donelan))
    testing.expect_value(t,sea.amplitude,f32(1))
    sea.amplitude=0.5
    water_lab_spectrum(&sea,f64(phys.Wave_Spectrum.TMA))
    testing.expect_value(t,sea.amplitude,f32(0.5))
    water_lab_spectrum(&sea,99)
    testing.expect_value(t,sea.spectrum,phys.Wave_Spectrum.Donelan)
    water_lab_spectrum(&sea,-3)
    testing.expect_value(t,sea.spectrum,phys.Wave_Spectrum.Phillips)
}
