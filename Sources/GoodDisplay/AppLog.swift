import Foundation

/// Small file logger. The app has no terminal attached, so write diagnostics
/// to ~/Library/Logs/GoodDisplay.log.
enum AppLog {
    static let fileURL: URL = {
        let directory = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("GoodDisplay.log")
    }()

    private static let queue = DispatchQueue(label: "com.ronell.gooddisplay.log")
    private static let formatter = ISO8601DateFormatter()

    static func write(_ message: String) {
        queue.async {
            let line = "\(formatter.string(from: Date())) \(message)\n"
            guard let data = line.data(using: .utf8) else { return }

            if let size = try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber,
               size.intValue > 512_000 {
                try? FileManager.default.removeItem(at: fileURL)
            }

            if let handle = try? FileHandle(forWritingTo: fileURL) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            } else {
                try? data.write(to: fileURL)
            }
        }
    }
}
