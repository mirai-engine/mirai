#+build !darwin
package platform

// Only macOS says it; Linux and Windows lower the clocks without telling.
thermal_state :: proc() -> Thermal_State {return .Unknown}
