#+build darwin
package platform

import NS "core:sys/darwin/Foundation"

// NSProcessInfo.thermalState: cheap, an Objective-C message.
thermal_state :: proc() -> Thermal_State {
    NS.scoped_autoreleasepool()
    info:=NS.ProcessInfo_processInfo()
    if info==nil {return .Unknown}
    switch NS.ProcessInfo_thermalState(info) {
    case .Nominal:  return .Nominal
    case .Fair:     return .Fair
    case .Serious:  return .Serious
    case .Critical: return .Critical
    }
    return .Unknown
}
