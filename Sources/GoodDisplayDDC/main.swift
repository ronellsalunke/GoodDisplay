import DDCCore
import Foundation

// Runs a single DDC operation in a separate process so a blocked I2C call
// can be killed without wedging the app's display controller.
//
// Usage:
//   GoodDisplayDDC read <location>
//       Prints "<value> <maxValue>".
//   GoodDisplayDDC write <location> <value> [maxValue]
//       Writes without an extra read, to keep DDC traffic low.

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

let arguments = CommandLine.arguments
guard arguments.count >= 3 else { fail("usage: GoodDisplayDDC read|write <location> [value] [max]") }

let command = arguments[1]
let location = arguments[2]
let services = DDCDiscovery.externalServices()

// Prefer the exact framebuffer the app asked for. Fall back to the only
// external service when the registry path changed after a reconnect.
let service: DDCService?
if let exact = services[location] {
    service = exact
} else if services.count == 1 {
    service = services.values.first
} else {
    service = nil
}

guard let service else { fail("no DDC service for \(location)") }

switch command {
case "read":
    guard let result = service.readBrightnessWithMax() else { fail("read failed") }
    print(String(format: "%.5f %u", result.value, result.max))

case "write":
    guard arguments.count >= 4, let value = Double(arguments[3]) else { fail("invalid value") }
    if arguments.count >= 5, let maximum = UInt16(arguments[4]), maximum > 0 {
        service.setMaximumValue(maximum)
    }
    guard service.writeBrightness(value) else { fail("write failed") }

default:
    fail("unknown command \(command)")
}
