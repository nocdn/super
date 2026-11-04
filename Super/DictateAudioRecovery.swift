import Foundation

/// Permanent native-rate backups of dictations that reached the recording
/// limit. Keep these even after successful transcription or cancellation.
nonisolated enum DictateAudioRecovery {
    static func dataDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "bartoszbak.org.Super", isDirectory: true)
            .appendingPathComponent("DictationRecovery", isDirectory: true)
    }

    /// Call off MainActor, before preparing/consuming the sealed capture.
    /// Deliberately ignores task cancellation: cancelling transcription must
    /// not cancel the backup. Never deletes audio, including a partial write.
    @discardableResult
    static func save(
        _ capture: DictateAudioAccumulator.SealedCapture,
        id: UUID = UUID(),
        directory: URL = dataDirectory()
    ) throws -> URL {
        let original = try capture.retainOriginalAudio()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let target = directory.appendingPathComponent("\(id.uuidString).wav")
        let pending = directory.appendingPathComponent("\(id.uuidString)-pending.wav")
        try original.writeWAV(to: pending)
        let handle = try FileHandle(forWritingTo: pending)
        defer { try? handle.close() }
        try handle.synchronize()
        try FileManager.default.moveItem(at: pending, to: target)
        return target
    }
}
