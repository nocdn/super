@preconcurrency import Foundation
import Combine
import CryptoKit
#if canImport(PhononCoreML)
import CoreML
import PhononCoreML
#endif

/// Phonon 2.5 English by Fermion Research, derived from NVIDIA Parakeet v3,
/// in Phonon 2's optimized Core ML graph (palettized Neural Engine encoder,
/// static 3–35 s functions). CC-BY-4.0 weights are downloaded separately with
/// their NOTICE and licences.
nonisolated enum DictatePhononModel {
    static let revision = "948fac942444637c2549e40246844cea49b6ad1c"
    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("bartoszbak.org.Super/Phonon-2.5-English-CoreML", isDirectory: true)
    }
    /// Phonon 2's bundle, removed once Phonon 2.5 is in place.
    static var legacyDirectory: URL {
        directory.deletingLastPathComponent().appendingPathComponent("Phonon-2-CoreML", isDirectory: true)
    }

    // Pinned to the SHA256SUMS for the revision above.
    static let files: [(path: String, sha256: String)] = [
        ("manifest.json", "9c00b1f0b8f057324def830f337d27510dd4ffb8cf2fae86f56f690f02577242"),
        ("decoder.bin", "a1b92232ab6c40c5b3dd3621236fdff5d44b936e51b3d4050b039e2bdb79bd62"),
        ("Phonon-2.5.mlpackage/Manifest.json", "6ebc9309aea0e16bda9c7558521fef6307fac0afba9a5b4959fea45ed7cd0429"),
        ("Phonon-2.5.mlpackage/Data/com.apple.CoreML/model.mlmodel", "6e61f4e06a7a7136ab80658fa654bd86425258c06da9a1bb58648503fc4157ba"),
        ("Phonon-2.5.mlpackage/Data/com.apple.CoreML/weights/weight.bin", "71f69ad6f1a77781ff024c52755482a0aa7eb4bf63df50f34568f1affe75be57"),
        ("NOTICE", "7d68c45cee1f555ad7b35c37a79aefc3257828203b032183d540a91b552c6fe9"),
        ("LICENSE-WEIGHTS-CC-BY-4.0.txt", "9ba9550ad48438d0836ddab3da480b3b69ffa0aac7b7878b5a0039e7ab429411"),
        ("LICENSE-CODE-Apache-2.0.txt", "cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30"),
    ]

    static var isInstalled: Bool {
        files.allSatisfy { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0.path).path) }
    }

    static func download(progress: @escaping @Sendable (String) -> Void) async throws {
        for (index, file) in files.enumerated() {
            try Task.checkCancellation()
            progress("Downloading Phonon 2.5 (\(index + 1)/\(files.count))…")
            let target = directory.appendingPathComponent(file.path)
            if let data = try? Data(contentsOf: target, options: .mappedIfSafe), digest(data) == file.sha256 {
                continue
            }
            let url = URL(string: "https://huggingface.co/Kayetic/Phonon-2.5-English-CoreML/resolve/\(revision)/\(file.path)")!
            var request = URLRequest(url: url)
            request.timeoutInterval = 600
            let (temporary, response) = try await URLSession.shared.download(for: request)
            defer { try? FileManager.default.removeItem(at: temporary) }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw DictatePhononError.downloadFailed
            }
            let data = try Data(contentsOf: temporary, options: .mappedIfSafe)
            guard digest(data) == file.sha256 else { throw DictatePhononError.checksumMismatch }
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: target, options: .atomic)
        }
        try? FileManager.default.removeItem(at: legacyDirectory)
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

nonisolated enum DictatePhononError: LocalizedError {
    case needsDownload, runtimeUnavailable, downloadFailed, checksumMismatch

    var errorDescription: String? {
        switch self {
        case .needsDownload: return "Download Phonon 2.5 in Dictate settings first."
        case .runtimeUnavailable: return "Phonon 2.5 requires the native Core ML runtime and an Apple silicon Mac."
        case .downloadFailed: return "Phonon 2.5 could not be downloaded. Try again in Dictate settings."
        case .checksumMismatch: return "The Phonon 2.5 download failed its integrity check. Try again."
        }
    }
}

/// Serial, dedicated worker: Core ML compilation and synchronous inference
/// never block the main actor. Model release uses the same queue as inference.
nonisolated final class DictatePhononWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "bartoszbak.org.Super.phonon", qos: .userInitiated)
    #if canImport(PhononCoreML)
    private var transcriber: Transcriber?
    #endif

    func prepare(progress: @escaping @Sendable (String) -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                do {
                    #if canImport(PhononCoreML) && arch(arm64)
                    if transcriber == nil {
                        var options = Transcriber.Options()
                        options.computeUnits = .cpuAndNeuralEngine
                        // Upstream 1.1.2 adds two mel frames of headroom when
                        // selecting an encoder. Keep the 35 s boundary inside
                        // that bound; longer inputs use pause-cut windows.
                        options.singleShotMaxSeconds = 34.95
                        options.progress = { phase, _ in
                            progress(phase == "compiling"
                                ? "Preparing Phonon 2.5 for this Mac (first run only)…"
                                : "Preparing Phonon 2.5: \(phase)…")
                        }
                        let loaded = try Transcriber(bundle: DictatePhononModel.directory, options: options)
                        try loaded.preloadAllFunctions()
                        // Warm each window once; short dictations use the smallest
                        // encoder, long recordings use pipelined pause-cut windows.
                        for seconds in loaded.functionSeconds {
                            let noise = (0..<(Int(seconds * 16_000) - 800)).map {
                                Float(sin(Double($0) * 0.31)) * 0.001
                            }
                            _ = try loaded.transcribe(noise)
                        }
                        transcriber = loaded
                    }
                    continuation.resume()
                    #else
                    throw DictatePhononError.runtimeUnavailable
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
        try Task.checkCancellation()
        let text: String = try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                do {
                    #if canImport(PhononCoreML) && arch(arm64)
                    guard let transcriber else { throw DictatePhononError.runtimeUnavailable }
                    let url = FileManager.default.temporaryDirectory.appendingPathComponent("super-phonon-\(UUID().uuidString).wav")
                    defer { try? FileManager.default.removeItem(at: url) }
                    try wavData.write(to: url, options: .atomic)
                    let start = ContinuousClock.now
                    let result = try transcriber.transcribe(url: url)
                    let milliseconds = (ContinuousClock.now - start) / .milliseconds(1)
                    let audioSeconds = result.audioSeconds
                    Task { @MainActor in
                        SuperLog.info("Dictate Phonon 2.5 finished; milliseconds=\(Int(milliseconds)); audioSeconds=\(audioSeconds)")
                    }
                    continuation.resume(returning: result.text.trimmingCharacters(in: .whitespacesAndNewlines))
                    #else
                    throw DictatePhononError.runtimeUnavailable
                    #endif
                } catch { continuation.resume(throwing: error) }
            }
        }
        try Task.checkCancellation()
        return text
    }

    func unload() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                #if canImport(PhononCoreML)
                transcriber = nil
                #endif
                continuation.resume()
            }
        }
    }
}

@MainActor
final class DictatePhonon: ObservableObject {
    static let shared = DictatePhonon()
    @Published private(set) var statusText = DictatePhononModel.isInstalled ? "Not loaded" : "Download needed (424 MB)"
    @Published private(set) var isPreparing = false
    @Published private(set) var isReady = false
    /// Replaced after a stall: its queue may be wedged by a call that never
    /// returns, and only a fresh worker (which reloads the model) can serve
    /// the next dictation.
    private var worker = DictatePhononWorker()
    private var startup: Task<Void, Error>?
    private let idleUnloadDelay: Duration
    private lazy var residency = DictateLocalModelResidency(idleDelay: idleUnloadDelay) { [weak self] reason in
        guard let self else { return }
        isReady = false
        statusText = reason == .idle ? "Not loaded · idle" : "Not loaded"
        let worker = worker
        do {
            try await DictateWorkerDeadline.run(Self.name, limit: Self.unloadLimit) { await worker.unload() }
            SuperLog.info("Dictate Phonon 2.5 unloaded after \(reason.rawValue)")
        } catch {
            replaceWorker(after: error, in: worker)
        }
    }

    private static let name = "Phonon 2.5"
    /// The first load compiles the model for this Mac, which can take minutes.
    private static let loadLimit: Duration = .seconds(600)
    private static let unloadLimit: Duration = .seconds(15)

    private func replaceWorker(after error: any Error, in stalled: DictatePhononWorker) {
        guard error is DictateWorkerStalled, stalled === worker else { return }
        worker = DictatePhononWorker()
        isReady = false
        statusText = "Not loaded"
        residency.didUnload()
        SuperLog.error("Dictate Phonon 2.5 stopped responding; replaced its worker, and the next dictation reloads the model")
    }

    init(idleUnloadDelay: Duration = .seconds(60)) {
        self.idleUnloadDelay = idleUnloadDelay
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
        guard !isPreparing else { return }
        isPreparing = true
        Task {
            do {
                try await DictatePhononModel.download { [self] text in
                    Task { @MainActor in if isPreparing && !isReady { statusText = text } }
                }
                isPreparing = false
                try await ensureReady()
            } catch {
                isPreparing = false
                statusText = error.localizedDescription
            }
        }
    }

    func ensureReady() async throws {
        residency.beginOperation()
        defer { residency.endOperation() }
        await residency.waitForUnload()
        if isReady { return }
        if let startup { return try await startup.value }
        guard DictatePhononModel.isInstalled else { throw DictatePhononError.needsDownload }
        isPreparing = true
        statusText = "Loading Phonon 2.5 on the Neural Engine…"
        let worker = worker
        let task = Task {
            try await DictateWorkerDeadline.run(Self.name, limit: Self.loadLimit) {
                try await worker.prepare { [self] text in
                    Task { @MainActor in if isPreparing && !isReady { statusText = text } }
                }
            }
        }
        startup = task
        defer { startup = nil; isPreparing = false }
        do {
            try await task.value
            isReady = true
            statusText = "Ready · Neural Engine"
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
