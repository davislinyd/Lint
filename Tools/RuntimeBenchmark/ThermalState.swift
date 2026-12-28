import Foundation

let states = [0: "nominal", 1: "fair", 2: "serious", 3: "critical"]
print(states[ProcessInfo.processInfo.thermalState.rawValue] ?? "unknown")
