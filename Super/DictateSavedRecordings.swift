import AppKit
import Combine
import Foundation
import Network
import SharedUI
import SwiftUI
import UserNotifications

/// Every dictation's 16 kHz WAV, written the moment the user lets go and
/// before anything is sent. Pasted ones are kept with their text for a
/// week; failed ones stay until deleted, and network-type failures are
/// retried in the background.
nonisolated struct DictateSavedRecording: Codable, Identifiable, Equatable, Sendable {
    enum Status: String, Codable, Sendable {
        /// Saved at key-up; the dictation is still being transcribed. Left
        /// over at launch (Super quit or crashed mid-dictation) it is retried.
        case transcribing
        /// Transient failure (network, timeout, 5xx); retried automatically.
        case pending
        /// Failed for a reason a retry alone will not fix; retried on request.
        case failed
        case transcribed
    }

    let id: UUID
    /// "2026-12-01 22.28.41 1A2B3C4D", shared by the .wav, .json and .txt.
    let baseName: String
    let date: Date
    let durationSeconds: Double
    let provider: String
    var status: Status
    var lastError: String
    var attempts: Int
    var transcript: String?
    var transcribedAt: Date?
}

/// Owns the saved-recording folder (`DictateAudioRecovery.dataDirectory()`),
/// the background retry loop, and the "recovered" notification.
final class DictateSavedRecordings: ObservableObject {
    static let shared = DictateSavedRecordings()

    /// Transcribes a saved WAV with the current Dictate settings. Set by
    /// `DictateController`, which owns the provider dispatch and cleanup.
    var transcriber: (@Sendable (DictatePreparedAudio) async throws -> String)?
    /// Whether an error is worth retrying automatically.
    var isTransient: (@Sendable (Error) -> Bool)?
    /// False while a dictation is in progress; automatic retries wait.
    var canRetryNow: (() -> Bool)?

    @Published private(set) var recordings: [DictateSavedRecording] = []
    @Published private(set) var retryingID: UUID?
    /// Whether macOS reports a usable network path; Dictate warms its offline
    /// fallback at key-down when it doesn't.
    private(set) var isOnline = true

    private static let categoryIdentifier = "superDictateRecordingRecovered"
    private static let copyActionIdentifier = "copyTranscript"
    private static let recordingIDKey = "recordingID"
    private static let retryDelays: [Double] = [15, 30, 60, 120, 300, 600]
    /// Transcribed recordings are pruned after this; untranscribed ones never are.
    private static let transcribedRetention: TimeInterval = 7 * 24 * 60 * 60

    private let pathMonitor = NWPathMonitor()
    private var retryLoop: Task<Void, Never>?
    private var isRetrying = false
    private var notificationAuthorizationRequested = false

    private init() {
        let copy = UNNotificationAction(
            identifier: Self.copyActionIdentifier,
            title: "Copy Text",
            options: []
        )
        let category = UNNotificationCategory(
            identifier: Self.categoryIdentifier,
            actions: [copy],
            intentIdentifiers: [],
            options: []
        )
        SuperNotificationCenterRouter.shared.register(category: category) { [weak self] response in
            guard let self,
                  let raw = response.notification.request.content.userInfo[Self.recordingIDKey] as? String,
                  let id = UUID(uuidString: raw) else { return false }
            switch response.actionIdentifier {
            case Self.copyActionIdentifier, UNNotificationDefaultActionIdentifier:
                copyTranscript(id)
                return true
            default:
                return false
            }
        }
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor in
                guard let self else { return }
                self.isOnline = online
                if online { self.networkBecameAvailable() }
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "bartoszbak.org.Super.dictate-saved-recordings-path"))
    }

    /// Loads what earlier runs left behind and resumes their retries.
    func start() {
        reload()
    }

    var directory: URL { DictateAudioRecovery.dataDirectory() }

    nonisolated static func audioURL(_ recording: DictateSavedRecording) -> URL {
        DictateAudioRecovery.dataDirectory().appendingPathComponent("\(recording.baseName).wav")
    }

    nonisolated private static func metadataURL(_ recording: DictateSavedRecording) -> URL {
        DictateAudioRecovery.dataDirectory().appendingPathComponent("\(recording.baseName).json")
    }

    nonisolated private static func transcriptURL(_ recording: DictateSavedRecording) -> URL {
        DictateAudioRecovery.dataDirectory().appendingPathComponent("\(recording.baseName).txt")
    }

    // MARK: - Saving (off the main actor)

    /// Writes the WAV and its metadata, fsyncing the audio before the
    /// metadata appears so a listed recording always has its audio.
    nonisolated static func write(
        wav: Data,
        id: UUID,
        durationSeconds: Double,
        provider: String,
        status: DictateSavedRecording.Status = .transcribing,
        error: String = ""
    ) throws -> DictateSavedRecording {
        let directory = DictateAudioRecovery.dataDirectory()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let date = Date()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let recording = DictateSavedRecording(
            id: id,
            baseName: "\(formatter.string(from: date)) \(id.uuidString.prefix(8))",
            date: date,
            durationSeconds: durationSeconds,
            provider: provider,
            status: status,
            lastError: error,
            attempts: 0,
            transcript: nil,
            transcribedAt: nil
        )
        let target = audioURL(recording)
        let pending = directory.appendingPathComponent(".\(recording.baseName)-pending.wav")
        try wav.write(to: pending)
        let handle = try FileHandle(forWritingTo: pending)
        try handle.synchronize()
        try handle.close()
        try FileManager.default.moveItem(at: pending, to: target)
        try writeMetadata(recording)
        return recording
    }

    /// Every file write and delete after the initial save happens here, in
    /// order, so none of it runs on the main thread during dictation.
    nonisolated private static let io = DispatchQueue(
        label: "bartoszbak.org.Super.dictate-saved-recordings-io",
        qos: .utility
    )

    nonisolated private static func writeMetadata(_ recording: DictateSavedRecording) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(recording).write(to: metadataURL(recording), options: .atomic)
    }

    // MARK: - State

    func insert(_ recording: DictateSavedRecording) {
        recordings.removeAll { $0.id == recording.id }
        recordings.insert(recording, at: 0)
        pruneExpired()
        recordings.sort { $0.date > $1.date }
        scheduleRetries()
    }

    /// The dictation was pasted (or copied); its text is kept beside the audio.
    func markTranscribed(_ id: UUID, text: String) {
        update(id) {
            $0.status = .transcribed
            $0.transcript = text
            $0.transcribedAt = Date()
            $0.lastError = ""
        }
        if let recording = recordings.first(where: { $0.id == id }) {
            Self.writeTranscript(text, for: recording)
        }
    }

    /// A network-type failure: the background loop retries it.
    func markPending(_ id: UUID, error: String) {
        update(id) { $0.status = .pending; $0.lastError = error }
        scheduleRetries()
    }

    /// Failed for a reason a retry alone will not fix; kept, retried on request.
    func markFailed(_ id: UUID, error: String) {
        update(id) { $0.status = .failed; $0.lastError = error }
    }

    /// Removes a saved recording (a blank tap, or one the user deleted).
    func discard(_ id: UUID) {
        guard let recording = recordings.first(where: { $0.id == id }) else { return }
        recordings.removeAll { $0.id == id }
        Self.io.async { Self.removeFiles(recording) }
    }

    func delete(_ id: UUID) {
        SuperLog.info("Dictate saved recording deleted; id=\(id.uuidString)")
        discard(id)
    }

    func copyTranscript(_ id: UUID) {
        guard let text = recordings.first(where: { $0.id == id })?.transcript else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func reveal(_ id: UUID? = nil) {
        if let id, let recording = recordings.first(where: { $0.id == id }) {
            NSWorkspace.shared.activateFileViewerSelecting([Self.audioURL(recording)])
        } else {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            NSWorkspace.shared.open(directory)
        }
    }

    /// Retries one recording now, whatever its status.
    func retry(_ id: UUID) {
        Task { await retry(ids: [id], automatic: false) }
    }

    /// Reads the folder off the main thread, then resumes retries.
    func reload() {
        let directory = directory
        Self.io.async {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let files = (try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil
            )) ?? []
            var loaded: [DictateSavedRecording] = []
            for file in files where file.pathExtension == "json" {
                guard let data = try? Data(contentsOf: file),
                      let recording = try? decoder.decode(DictateSavedRecording.self, from: data) else { continue }
                guard FileManager.default.fileExists(atPath: Self.audioURL(recording).path) else { continue }
                loaded.append(recording)
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Keep anything saved while the folder was being read.
                let known = Set(recordings.map(\.id))
                recordings += loaded.filter { !known.contains($0.id) }
                pruneExpired()
                recordings.sort { $0.date > $1.date }
                // Super quit or crashed while these were being transcribed.
                for recording in loaded where recording.status == .transcribing {
                    markPending(recording.id, error: "Super quit before this dictation was transcribed.")
                }
                scheduleRetries()
            }
        }
    }

    private func pruneExpired() {
        let now = Date()
        let expired = recordings.filter {
            $0.status == .transcribed
                && now.timeIntervalSince($0.transcribedAt ?? $0.date) > Self.transcribedRetention
        }
        guard !expired.isEmpty else { return }
        recordings.removeAll { recording in expired.contains { $0.id == recording.id } }
        Self.io.async { expired.forEach(Self.removeFiles) }
    }

    private func update(_ id: UUID, _ change: (inout DictateSavedRecording) -> Void) {
        guard let index = recordings.firstIndex(where: { $0.id == id }) else { return }
        change(&recordings[index])
        let recording = recordings[index]
        Self.io.async {
            do {
                try Self.writeMetadata(recording)
            } catch {
                let message = error.localizedDescription
                Task { @MainActor in
                    SuperLog.error("Dictate saved recording metadata write failed; error=\(message)")
                }
            }
        }
    }

    nonisolated private static func writeTranscript(_ text: String, for recording: DictateSavedRecording) {
        io.async {
            try? text.write(to: transcriptURL(recording), atomically: true, encoding: .utf8)
        }
    }

    nonisolated private static func removeFiles(_ recording: DictateSavedRecording) {
        for url in [audioURL(recording), metadataURL(recording), transcriptURL(recording)] {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - Retrying

    private var hasPending: Bool {
        recordings.contains { $0.status == .pending }
    }

    private func networkBecameAvailable() {
        guard hasPending else { return }
        SuperLog.info("Dictate saved recordings: network available; retrying now")
        retryLoop?.cancel()
        retryLoop = nil
        Task {
            await retry(ids: recordings.filter { $0.status == .pending }.map(\.id), automatic: true)
            scheduleRetries()
        }
    }

    private func scheduleRetries() {
        guard hasPending, retryLoop == nil else { return }
        retryLoop = Task { [weak self] in
            var attempt = 0
            while !Task.isCancelled {
                let delay = Self.retryDelays[min(attempt, Self.retryDelays.count - 1)]
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self else { return }
                let pending = recordings.filter { $0.status == .pending }.map(\.id)
                guard !pending.isEmpty else { break }
                await retry(ids: pending, automatic: true)
                attempt += 1
            }
            self?.retryLoop = nil
        }
    }

    private func retry(ids: [UUID], automatic: Bool) async {
        guard !isRetrying, let transcriber else { return }
        if automatic, canRetryNow?() == false { return }
        isRetrying = true
        defer { isRetrying = false; retryingID = nil }
        recordingLoop: for id in ids {
            guard let recording = recordings.first(where: { $0.id == id }),
                  recording.status != .transcribed || !automatic else { continue }
            retryingID = id
            let url = Self.audioURL(recording)
            let duration = recording.durationSeconds
            let result: Result<String, Error> = await Task.detached(priority: .utility) {
                do {
                    let data = try Data(contentsOf: url)
                    let audio = DictatePreparedAudio(data: data, processedDuration: duration, originalDuration: duration)
                    let text = try await transcriber(audio)
                    return .success(text.trimmingCharacters(in: .whitespacesAndNewlines))
                } catch {
                    return .failure(error)
                }
            }.value
            switch result {
            case let .success(text) where !text.isEmpty:
                update(id) {
                    $0.status = .transcribed
                    $0.transcript = text
                    $0.transcribedAt = Date()
                    $0.attempts += 1
                    $0.lastError = ""
                }
                if let recording = recordings.first(where: { $0.id == id }) {
                    Self.writeTranscript(text, for: recording)
                    notifyRecovered(recording)
                }
                SuperLog.info("Dictate saved recording transcribed; id=\(id.uuidString); chars=\(text.count); automatic=\(automatic)")
            case .success:
                update(id) { $0.status = .failed; $0.lastError = "The transcript came back empty."; $0.attempts += 1 }
                SuperLog.warning("Dictate saved recording retry returned an empty transcript; id=\(id.uuidString)")
            case let .failure(error):
                let transient = isTransient?(error) ?? false
                update(id) {
                    $0.status = transient ? .pending : .failed
                    $0.lastError = error.localizedDescription
                    $0.attempts += 1
                }
                SuperLog.warning("Dictate saved recording retry failed; id=\(id.uuidString); transient=\(transient); error=\(error.localizedDescription)")
                // Offline: the rest would fail the same way.
                if transient { break recordingLoop }
            }
        }
    }

    private func notifyRecovered(_ recording: DictateSavedRecording) {
        guard let text = recording.transcript else { return }
        let center = UNUserNotificationCenter.current()
        let post = {
            let content = UNMutableNotificationContent()
            content.title = "Dictation recovered"
            content.subtitle = "Click to copy the text"
            content.body = String(text.prefix(240))
            content.sound = .default
            content.categoryIdentifier = Self.categoryIdentifier
            content.userInfo = [Self.recordingIDKey: recording.id.uuidString]
            center.add(UNNotificationRequest(
                identifier: "superDictateRecovered-\(recording.id.uuidString)",
                content: content,
                trigger: nil
            ))
        }
        guard !notificationAuthorizationRequested else { post(); return }
        notificationAuthorizationRequested = true
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            if granted { post() }
        }
    }
}

/// Settings → Dictate: every recent dictation's audio, the ones that still
/// need attention first. Hidden while there are none.
struct DictateSavedRecordingsSettings: View {
    @ObservedObject private var store = DictateSavedRecordings.shared

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter
    }()

    var body: some View {
        if !store.recordings.isEmpty {
            HStack {
                SettingLabel(
                    title: "Saved recordings",
                    subtitle: "Every dictation is saved here before it's sent. Pasted ones are kept with their text for 7 days; failed ones stay until you delete them, and network failures retry when you're back online."
                )
                Spacer()
                Button("Show in Finder") { store.reveal() }
            }
            ForEach(sorted.prefix(10)) { recording in
                row(recording)
            }
        }
    }

    /// Failed and waiting recordings first, then newest first.
    private var sorted: [DictateSavedRecording] {
        store.recordings.sorted { lhs, rhs in
            let lhsDone = lhs.status == .transcribed, rhsDone = rhs.status == .transcribed
            return lhsDone != rhsDone ? !lhsDone : lhs.date > rhs.date
        }
    }

    private func row(_ recording: DictateSavedRecording) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(Self.dateFormatter.string(from: recording.date)) · \(Self.duration(recording.durationSeconds)) · \(recording.provider)")
                Text(status(recording))
                    .font(.caption)
                    .foregroundStyle(recording.status == .failed ? Color.red : Color.secondary)
                    .lineLimit(3)
                    .textSelection(.enabled)
            }
            Spacer()
            if recording.status == .transcribed {
                Button("Copy Text") { store.copyTranscript(recording.id) }
            } else if recording.status == .transcribing {
                EmptyView()
            } else {
                Button(store.retryingID == recording.id ? "Retrying…" : "Retry") {
                    store.retry(recording.id)
                }
                .disabled(store.retryingID != nil)
            }
            Button {
                store.reveal(recording.id)
            } label: {
                Image(systemName: "folder")
            }
            .help("Show the audio file in Finder")
            Button {
                store.delete(recording.id)
            } label: {
                Image(systemName: "trash")
            }
            .help("Delete this recording")
        }
    }

    private func status(_ recording: DictateSavedRecording) -> String {
        switch recording.status {
        case .transcribed:
            return recording.transcript ?? ""
        case .transcribing:
            return "Transcribing…"
        case .pending:
            return "Waiting to retry — \(recording.lastError)"
        case .failed:
            return recording.lastError
        }
    }

    private static func duration(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        return total >= 60 ? "\(total / 60)m \(total % 60)s" : "\(total)s"
    }
}
