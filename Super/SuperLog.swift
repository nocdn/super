import Foundation

enum SuperLog {
    static var logDirectoryURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Super")
    }

    static var logFileURL: URL {
        logDirectoryURL.appendingPathComponent("Super.log")
    }

    static func info(_ message: String) {
        write(level: "INFO", message: message)
    }

    static func warning(_ message: String) {
        write(level: "WARN", message: message)
    }

    static func error(_ message: String) {
        write(level: "ERROR", message: message)
    }

    static func error(_ message: String, error: Error) {
        write(level: "ERROR", message: "\(message): \(error.localizedDescription)")
    }

    static func latestLogFileURL() -> URL {
        let fileManager = FileManager.default
        let directoryURL = logDirectoryURL
        let fileURLs = (try? fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        )) ?? []

        return fileURLs
            .filter { url in
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
                return values?.isRegularFile == true
            }
            .max { lhs, rhs in
                let lhsDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let rhsDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return lhsDate < rhsDate
            } ?? logFileURL
    }

    static func clearAllLogs() throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(
            at: logDirectoryURL,
            withIntermediateDirectories: true
        )

        let fileURLs = try fileManager.contentsOfDirectory(
            at: logDirectoryURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )

        for fileURL in fileURLs {
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey])
            guard values?.isRegularFile == true else {
                continue
            }

            try fileManager.removeItem(at: fileURL)
        }

        fileManager.createFile(atPath: logFileURL.path, contents: nil)
    }

    private static var isBundledSuperProcess: Bool {
        Bundle.main.bundleIdentifier?.hasPrefix("bartoszbak.org.Super") == true
    }

    private static func write(level: String, message: String) {
        if isBundledSuperProcess {
            let line = "\(Self.timestamp()) [\(level)] \(message)"
            NSLog("Super %@", line)
            appendToFile(line + "\n")
            return
        }

        // Unbundled test runners and smoke checks link SuperLog; label them
        // and keep production Super.log clean unless explicitly opted in.
        let line = "\(Self.timestamp()) [SELF-CHECK] [\(level)] \(message)"
        NSLog("Super %@", line)
        if ProcessInfo.processInfo.environment["SUPER_LOG_SELF_CHECK"] == "1" {
            appendToFile(line + "\n")
        }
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
