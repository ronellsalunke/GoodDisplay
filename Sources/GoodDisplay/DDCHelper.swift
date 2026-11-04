import Foundation

/// Runs DDC operations through the bundled helper process.
///
/// `IOAVService` I2C calls can block for a long time (or indefinitely) after a
/// display is reconfigured or reconnected. Running each call in a separate
/// process lets us kill a stuck call instead of wedging every later brightness
/// write in the app.
enum DDCHelper {
    private static let helperURL: URL? = {
        let url = Bundle.main.bundleURL
            .appendingPathComponent("Contents")
            .appendingPathComponent("Helpers")
            .appendingPathComponent("GoodDisplayDDC")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }()

    static func read(location: String) -> (value: Double, max: UInt16)? {
        guard let output = run(["read", location], timeout: 2.5) else { return nil }
        let parts = output.split(separator: " ")
        guard parts.count >= 2,
              let value = Double(parts[0]),
              let max = UInt16(parts[1])
        else { return nil }
        return (value, max)
    }

    static func write(location: String, value: Double, max: UInt16) -> Bool {
        let arguments = ["write", location, String(format: "%.5f", value), String(max)]
        return run(arguments, timeout: 2.5) != nil
    }

    private static func run(_ arguments: [String], timeout: TimeInterval) -> String? {
        guard let helperURL else { return nil }

        let process = Process()
        process.executableURL = helperURL
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            AppLog.write("DDC helper failed to launch: \(error.localizedDescription)")
            return nil
        }

        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning, Date() < deadline {
            usleep(10_000)
        }

        if process.isRunning {
            process.terminate()
            usleep(100_000)
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
            AppLog.write("DDC helper timed out after \(timeout)s; killed")
            return nil
        }

        guard process.terminationStatus == 0 else { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
