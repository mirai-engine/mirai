package platform

// How hot the system says it runs, as macOS tells its processes: past
// Nominal it lowers the clocks of the CPU and the GPU, so a time measured
// then is not the cost of the work. Unknown: the system does not say.
Thermal_State :: enum u8 {Unknown, Nominal, Fair, Serious, Critical}
