@preconcurrency import Foundation

nonisolated enum DictateGraniteSetup {
    static func install(
        script: URL,
        directory: URL,
        progress: @escaping @MainActor @Sendable (String) -> Void
    ) async throws {
        let (stages, continuation) = AsyncThrowingStream<String, Error>.makeStream()
        DispatchQueue.global(qos: .utility).async {
            do {
                let process = Process(), pipe = Pipe()
                process.executableURL = URL(fileURLWithPath: "/bin/bash")
                process.arguments = [script.path, directory.path]
                process.standardOutput = pipe
                process.standardError = pipe
                try process.run()
                var pending = Data(), tail = Data()
                let handle = pipe.fileHandleForReading
                // read(upToCount:) waits to fill its buffer on macOS. Consume
                // whatever is available so short stage updates arrive at once.
                while true {
                    let data = handle.availableData
                    if data.isEmpty { break }
                    tail.append(data)
                    if tail.count > 8_192 { tail = tail.suffix(8_192) }
                    pending.append(data)
                    while let end = pending.firstIndex(of: 0x0a) {
                        let line = pending.prefix(upTo: end)
                        pending.removeSubrange(...end)
                        if let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                           let stage = json["stage"] as? String {
                            continuation.yield(stage)
                        }
                    }
                    if pending.count > 65_536 { pending.removeAll() }
                }
                // Output closed, so the script is ending; never wait forever.
                if !process.waitForExit(timeout: .seconds(60)) { process.terminate() }
                guard process.exitStatusIfKnown == 0 else {
                    throw DictateGraniteError.unavailable(
                        String(decoding: tail, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    )
                }
                continuation.finish()
            } catch { continuation.finish(throwing: error) }
        }
        // Deliver stages on the main actor in order, including the last stage
        // before the caller switches to loading the model.
        for try await stage in stages { await progress(stage) }
    }
}
