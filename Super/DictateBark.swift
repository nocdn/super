@preconcurrency import Foundation
import Combine
#if canImport(MLX)
import MLX
#endif

/// Underdog Bark 3.0 Pro by Conway Research, derived from NVIDIA Parakeet v3
/// through Moondream parakeet-ultra. The CC-BY-4.0 weights download
/// separately from the publisher's repository, with their NOTICE.
nonisolated enum DictateBarkFiles {
    static let repository = "ConwayResearch/Underdog-Bark-3.0-Pro"
    static let revision = "4b5c51e04aa8d16dda9ecdff71bc29f7360149e4"
    static let downloadDescription = "1.25 GB"

    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("bartoszbak.org.Super/Bark-3.0-Pro", isDirectory: true)
    }

    // Pinned to the revision above.
    static let files: [(path: String, size: Int, sha256: String)] = [
        ("model.safetensors", 1_254_196_636, "6f84b33e63ebd1851e910e8b2fe299d29f5e0efc6f57e84d92d2f79af464e0e5"),
        ("mlx/config.json", 237_042, "86efced0e9b34101990175e6e94f0d34a3ba251bb4f1a86a1e77b9ce77e26eee"),
        ("NOTICE", 611, "6bd6d22b4414b3ac97869dd8a97a813d668216ef66b04148ac858b988f8d063d"),
    ]

    static var isInstalled: Bool {
        files.allSatisfy { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0.path).path) }
    }

    /// Fetches every file into a sibling folder with byte progress, checks
    /// each against its SHA-256, and only then moves the folder into place.
    static func download(
        into directory: URL = directory,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let fileManager = FileManager.default
        let staging = directory.deletingLastPathComponent()
            .appendingPathComponent(directory.lastPathComponent + ".download", isDirectory: true)
        try? fileManager.removeItem(at: staging)
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: staging) }
        let total = files.reduce(0) { $0 + $1.size }
        var finished = 0
        for file in files {
            try Task.checkCancellation()
            let url = URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(file.path)")!
            let target = staging.appendingPathComponent(file.path)
            try fileManager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let done = finished
            let status = try await DictateFileDownload.run(from: url, to: target) { received in
                progress(Double(done + received) / Double(total))
            }
            guard status == 200 else { throw DictateBarkError.downloadFailed(status) }
            guard try DictateFileDownload.sha256(of: target) == file.sha256 else {
                throw DictateBarkError.checksumMismatch(file.path)
            }
            finished += file.size
            progress(Double(finished) / Double(total))
        }
        if fileManager.fileExists(atPath: directory.path) {
            _ = try fileManager.replaceItemAt(directory, withItemAt: staging)
        } else {
            try fileManager.moveItem(at: staging, to: directory)
        }
    }
}

nonisolated enum DictateBarkError: LocalizedError {
    case needsDownload, invalidAudio, runtimeUnavailable
    case downloadFailed(Int)
    case checksumMismatch(String)

    var errorDescription: String? {
        switch self {
        case .needsDownload: return "Download Bark 3.0 Pro in Dictate settings first."
        case .invalidAudio: return "Bark 3.0 Pro needs mono 16 kHz audio."
        case .runtimeUnavailable: return "Bark 3.0 Pro needs the MLX runtime on an Apple silicon Mac."
        case let .downloadFailed(status): return "Hugging Face returned HTTP \(status). Try again."
        case let .checksumMismatch(path): return "\(path) failed its integrity check. Try again."
        }
    }
}

/// Serial, dedicated worker: loading and inference never block the main
/// actor, and the model is only touched from this queue.
nonisolated final class DictateBarkWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "bartoszbak.org.Super.bark", qos: .userInitiated)
    #if canImport(MLX)
    private var model: DictateBarkModel?
    #endif

    func prepare() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                do {
                    #if canImport(MLX)
                    if model == nil {
                        let start = ContinuousClock.now
                        // Keep freed GPU buffers for reuse across dictations, but
                        // bounded (the same limit Super Cleanup sets).
                        Memory.cacheLimit = 256 * 1024 * 1024
                        let loaded = try DictateBarkModel(directory: DictateBarkFiles.directory)
                        // Compiling the GPU kernels takes a few seconds; do it
                        // now, overlapping the recording, not after release.
                        loaded.warmUp()
                        model = loaded
                        let milliseconds = (ContinuousClock.now - start) / .milliseconds(1)
                        Task { @MainActor in SuperLog.info("Dictate Bark 3.0 Pro loaded; milliseconds=\(Int(milliseconds))") }
                    }
                    continuation.resume()
                    #else
                    throw DictateBarkError.runtimeUnavailable
                    #endif
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    func transcribe(wavData: Data) async throws -> String {
        guard !wavData.isEmpty else { throw DictateTranscriptionError.emptyAudio }
        guard wavData.count <= 64 * 1024 * 1024 else {
            throw DictateTranscriptionError.recordingTooLarge(.localParakeet)
        }
        #if canImport(MLX)
        guard let samples = DictateBarkModel.samples(fromWAV: wavData) else { throw DictateBarkError.invalidAudio }
        try Task.checkCancellation()
        let text: String = try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard let model else { return continuation.resume(throwing: DictateBarkError.needsDownload) }
                let start = ContinuousClock.now
                let text = model.transcribe(samples)
                let milliseconds = (ContinuousClock.now - start) / .milliseconds(1)
                let audioSeconds = Double(samples.count) / 16_000
                Task { @MainActor in
                    SuperLog.info("Dictate Bark 3.0 Pro finished; milliseconds=\(Int(milliseconds)); audioSeconds=\(audioSeconds)")
                }
                continuation.resume(returning: text)
            }
        }
        try Task.checkCancellation()
        return text
        #else
        throw DictateBarkError.runtimeUnavailable
        #endif
    }

    func unload() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                #if canImport(MLX)
                model = nil
                // Return the freed weights' buffers to the system, not MLX's cache.
                Memory.clearCache()
                #endif
                continuation.resume()
            }
        }
    }
}

@MainActor
final class DictateBark: ObservableObject {
    static let shared = DictateBark()

    enum Download: Equatable {
        case idle
        case downloading(fraction: Double)
        case failed(String)
    }

    @Published private(set) var download: Download = .idle
    @Published private(set) var isInstalled = DictateBarkFiles.isInstalled
    @Published private(set) var statusText = DictateBarkFiles.isInstalled ? "Not loaded" : "Not downloaded"
    @Published private(set) var isPreparing = false
    @Published private(set) var isReady = false
    /// Replaced after a stall: its queue may be wedged by a call that never
    /// returns, and only a fresh worker (which reloads the model) can serve
    /// the next dictation.
    private var worker = DictateBarkWorker()
    private var startup: Task<Void, Error>?
    private var downloadTask: Task<Void, Never>?
    private let idleUnloadDelay: Duration
    private lazy var residency = DictateLocalModelResidency(idleDelay: idleUnloadDelay) { [weak self] reason in
        guard let self else { return }
        isReady = false
        statusText = reason == .idle ? "Not loaded · idle" : "Not loaded"
        let worker = worker
        do {
            try await DictateWorkerDeadline.run(Self.name, limit: Self.unloadLimit) { await worker.unload() }
            SuperLog.info("Dictate Bark 3.0 Pro unloaded after \(reason.rawValue)")
        } catch {
            replaceWorker(after: error, in: worker)
        }
    }

    private static let name = "Bark 3.0 Pro"
    /// About thirty times the slowest load seen (4 s, compiling kernels).
    private static let loadLimit: Duration = .seconds(120)
    private static let unloadLimit: Duration = .seconds(15)

    private func replaceWorker(after error: any Error, in stalled: DictateBarkWorker) {
        guard error is DictateWorkerStalled, stalled === worker else { return }
        worker = DictateBarkWorker()
        isReady = false
        statusText = "Not loaded"
        residency.didUnload()
        SuperLog.error("Dictate Bark 3.0 Pro stopped responding; replaced its worker, and the next dictation reloads the model")
    }

    /// The model holds about 1.3 GB of GPU memory; it is freed after this
    /// long without dictation and reloads (in about a second, while the
    /// next recording runs) when needed.
    init(idleUnloadDelay: Duration = .seconds(120)) {
        self.idleUnloadDelay = idleUnloadDelay
    }

    var isDownloading: Bool {
        if case .downloading = download { return true }
        return false
    }

    func refresh() {
        isInstalled = DictateBarkFiles.isInstalled
    }

    func beginRecording(id: UUID) {
        residency.beginRecording(id: id)
    }

    func endRecording(id: UUID) {
        residency.endRecording(id: id)
    }

    func setSelected(_ selected: Bool) {
        residency.setSelected(selected)
    }

    func install() {
        guard downloadTask == nil else { return }
        download = .downloading(fraction: 0)
        downloadTask = Task { [weak self] in
            do {
                try await DictateBarkFiles.download { fraction in
                    Task { @MainActor in
                        guard let self, self.isDownloading else { return }
                        self.download = .downloading(fraction: fraction)
                    }
                }
                SuperLog.info("Dictate Bark 3.0 Pro downloaded; revision=\(DictateBarkFiles.revision)")
                self?.download = .idle
                self?.refresh()
                self?.statusText = "Not loaded"
                try? await self?.ensureReady()
            } catch {
                SuperLog.warning("Dictate Bark 3.0 Pro download failed; error=\(error.localizedDescription)")
                self?.download = .failed(error.localizedDescription)
            }
            self?.downloadTask = nil
        }
    }

    func ensureReady() async throws {
        residency.beginOperation()
        defer { residency.endOperation() }
        await residency.waitForUnload()
        if isReady { return }
        if let startup { return try await startup.value }
        guard DictateBarkFiles.isInstalled else { throw DictateBarkError.needsDownload }
        isPreparing = true
        statusText = "Loading…"
        let worker = worker
        let task = Task {
            try await DictateWorkerDeadline.run(Self.name, limit: Self.loadLimit) { try await worker.prepare() }
        }
        startup = task
        defer { startup = nil; isPreparing = false }
        do {
            try await task.value
            isReady = true
            statusText = "Ready · GPU"
            residency.didLoad()
        } catch {
            statusText = error.localizedDescription
            replaceWorker(after: error, in: worker)
            throw error
        }
    }

    func transcribe(wavData: Data) async throws -> String {
        residency.beginOperation()
        defer { residency.endOperation() }
        try await ensureReady()
        let worker = worker
        do {
            return try await DictateWorkerDeadline.run(
                Self.name,
                limit: DictateWorkerDeadline.transcriptionLimit(wavByteCount: wavData.count)
            ) { try await worker.transcribe(wavData: wavData) }
        } catch {
            replaceWorker(after: error, in: worker)
            throw error
        }
    }
}
