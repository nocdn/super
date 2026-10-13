@preconcurrency import Foundation
import Combine
import CryptoKit
#if canImport(PhononCoreML)
import CoreML
import PhononCoreML
#endif

/// Phonon-2 by Fermion Research, derived from NVIDIA Parakeet v3.
/// CC-BY-4.0 weights are downloaded separately with their NOTICE and licence.
nonisolated enum DictatePhononModel {
    static let revision = "1143812fd4236522232a8c33e3115f0577e3cd7d"
    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("bartoszbak.org.Super/Phonon-2-CoreML", isDirectory: true)
    }

    // Pinned to the publisher's SHA256SUMS for the revision above.
    static let files: [(path: String, sha256: String)] = [
        ("manifest.json", "ab3fb5dfd3fc07b1d8a24379d04418f458d0443ba6359d3a5ab2f098a7d64089"),
        ("decoder.bin", "36fa7202dda85c603af60d930ab88d7e9f0d2a619490aff46f5384db924cfa70"),
        ("Phonon-2.mlpackage/Manifest.json", "6ebc9309aea0e16bda9c7558521fef6307fac0afba9a5b4959fea45ed7cd0429"),
        ("Phonon-2.mlpackage/Data/com.apple.CoreML/model.mlmodel", "4f6790ec94fe4429b10397c013563d0a51119953ff6d3da466bbcb23a25dee2a"),
        ("Phonon-2.mlpackage/Data/com.apple.CoreML/weights/weight.bin", "93aa991318a00ed492fdbb724e7bca4e6a69c6cf671ab4f14a14ef6101e7648b"),
        ("NOTICE", "b468a23a1ce2c5181ea4050432bb68713a6468ce2e452927228d24f3d56226be"),
        ("LICENSE-WEIGHTS-CC-BY-4.0.txt", "9ba9550ad48438d0836ddab3da480b3b69ffa0aac7b7878b5a0039e7ab429411"),
        ("LICENSE-CODE-Apache-2.0.txt", "cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30"),
    ]

    static var isInstalled: Bool {
        files.allSatisfy { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0.path).path) }
    }

    static func download(progress: @escaping @Sendable (String) -> Void) async throws {
        for (index, file) in files.enumerated() {
            try Task.checkCancellation()
            progress("Downloading Phonon 2 (\(index + 1)/\(files.count))…")
            let target = directory.appendingPathComponent(file.path)
            if let data = try? Data(contentsOf: target, options: .mappedIfSafe), digest(data) == file.sha256 {
                continue
            }
            let url = URL(string: "https://huggingface.co/FermionResearch/Phonon-2-CoreML/resolve/\(revision)/\(file.path)")!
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
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

nonisolated enum DictatePhononError: LocalizedError {
    case needsDownload, runtimeUnavailable, downloadFailed, checksumMismatch

    var errorDescription: String? {
        switch self {
        case .needsDownload: return "Download Phonon 2 in Dictate settings first."
        case .runtimeUnavailable: return "Phonon 2 requires the native Core ML runtime and an Apple silicon Mac."
        case .downloadFailed: return "Phonon 2 could not be downloaded. Try again in Dictate settings."
        case .checksumMismatch: return "The Phonon 2 download failed its integrity check. Try again."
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
                                ? "Preparing Phonon 2 for this Mac (first run only)…"
                                : "Preparing Phonon 2: \(phase)…")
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
                        SuperLog.info("Dictate Phonon 2 finished; milliseconds=\(Int(milliseconds)); audioSeconds=\(audioSeconds)")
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
    @Published private(set) var statusText = DictatePhononModel.isInstalled ? "Not loaded" : "Download needed (345 MB)"
    @Published private(set) var isPreparing = false
    @Published private(set) var isReady = false
    private let worker = DictatePhononWorker()
    private var startup: Task<Void, Error>?
    private let idleUnloadDelay: Duration
    private var idleUnloadTask: Task<Void, Never>?
    private var recordingIDs: Set<UUID> = []
    private var activeOperations = 0

    init(idleUnloadDelay: Duration = .seconds(60)) {
        self.idleUnloadDelay = idleUnloadDelay
    }

    func beginRecording(id: UUID) {
        recordingIDs.insert(id)
        cancelIdleUnload()
    }

    func endRecording(id: UUID) {
        guard recordingIDs.remove(id) != nil else { return }
        scheduleIdleUnload()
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
        beginOperation()
        defer { endOperation() }
        if isReady { return }
        if let startup { return try await startup.value }
        guard DictatePhononModel.isInstalled else { throw DictatePhononError.needsDownload }
        isPreparing = true
        statusText = "Loading Phonon 2 on the Neural Engine…"
        let task = Task { [worker] in
            try await worker.prepare { [self] text in
                Task { @MainActor in if isPreparing && !isReady { statusText = text } }
            }
        }
        startup = task
        defer { startup = nil; isPreparing = false }
        do {
            try await task.value
            isReady = true
            statusText = "Ready · Neural Engine"
        } catch {
            statusText = error.localizedDescription
            throw error
        }
    }

    func transcribe(wavData: Data) async throws -> String {
        beginOperation()
        defer { endOperation() }
        try await ensureReady()
        return try await worker.transcribe(wavData: wavData)
    }

    private func beginOperation() {
        activeOperations += 1
        cancelIdleUnload()
    }

    private func endOperation() {
        activeOperations -= 1
        scheduleIdleUnload()
    }

    private func cancelIdleUnload() {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
    }

    private func scheduleIdleUnload() {
        cancelIdleUnload()
        guard isReady, activeOperations == 0, recordingIDs.isEmpty else { return }
        idleUnloadTask = Task { [weak self, idleUnloadDelay] in
            do {
                try await Task.sleep(for: idleUnloadDelay)
            } catch { return }
            guard let self, !Task.isCancelled,
                  isReady, activeOperations == 0, recordingIDs.isEmpty else { return }
            idleUnloadTask = nil
            isReady = false
            statusText = "Not loaded · idle"
            await worker.unload()
            SuperLog.info("Dictate Phonon 2 unloaded after the idle timeout")
        }
    }
}
