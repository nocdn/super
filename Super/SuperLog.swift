import Foundation

enum SuperLog {
    private static var logFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Super/Super.log")
    }

    static func info(_ message: String) {
        write(level: "INFO", message: message)
    }

    static func error(_ message: String) {
        write(level: "ERROR", message: message)
    }

    static func error(_ message: String, error: Error) {
        write(level: "ERROR", message: "\(message): \(error.localizedDescription)")
    }

    private static func write(level: String, message: String) {
        let line = "\(Self.timestamp()) [\(level)] \(message)"

        NSLog("Super %@", line)
        appendToFile(line + "\n")
    }

    private static func appendToFile(_ text: String) {
        let fileURL = logFileURL
        let directoryURL = fileURL.deletingLastPathComponent()
        let data = Data(text.utf8)

        do {
            try FileManager.default.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true
            )

            if !FileManager.default.fileExists(atPath: fileURL.path) {
                FileManager.default.createFile(atPath: fileURL.path, contents: nil)
            }

            let handle = try FileHandle(forWritingTo: fileURL)
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
            try handle.close()
        } catch {
            NSLog("Super could not append to log file: %@", error.localizedDescription)
        }
    }

    private static func timestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        return formatter.string(from: Date())
    }
}
