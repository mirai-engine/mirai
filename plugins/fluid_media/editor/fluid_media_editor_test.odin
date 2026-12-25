package fluid_media_editor

import "core:strings"
import "core:testing"
import media "plugins:fluid_media/runtime"

// A substance tells its phase and range, its properties at its state and its source; out of the range of its
// models it says so, and the inspector shows that line in the tone of danger.
@(test)
a_substance_tells_its_properties_and_its_range :: proc(t:^testing.T) {
    water:=media.Fluid_Medium{phase=.Liquid,valid={273.16,370},density_model=.Constant,density={0=998.2},viscosity_model=.Constant,viscosity={0=1.0016e-3},surface_tension_model=.Constant,surface_tension={0=0.0728},sound_model=.Constant,sound={0=1482},refractive_index={1.331,1.334,1.338}}
    copy(water.source[:],"IAPWS")
    lines,count,out:=substance_lines(water,{temperature=293.15,pressure=101325})
    testing.expect_value(t,count,4)
    testing.expect(t,!out)
    testing.expectf(t,strings.contains(lines[1],"rho 998.2 kg/m3") && strings.contains(lines[1],"nu 1.003 mm2/s"),"%s",lines[1])
    // sqrt(0.0728 / (998.2 * 9.80665)) = 2.73 mm.
    testing.expectf(t,strings.contains(lines[2],"capillary length 2.73 mm") && strings.contains(lines[2],"n 1.3340"),"%s",lines[2])
    testing.expect_value(t,lines[3],"IAPWS")
    lines,count,out=substance_lines(water,{temperature=400,pressure=101325})
    testing.expectf(t,out && strings.contains(lines[0],"out of range"),"%s",lines[0])
}
