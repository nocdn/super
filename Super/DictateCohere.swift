@preconcurrency import Foundation
import Combine
import Metal

nonisolated enum DictateCohereModel: String, CaseIterable, Sendable {
    case nano = "cohere-transcribe-2.0-nano"
    case full = "cohere-transcribe-2.0"

    var title: String { self == .nano ? "Cohere Transcribe 2 Nano" : "Cohere Transcribe 2 2B" }
    var downloadSize: String {
        switch DictateCohereFiles.package(self) {
        case .standard: self == .nano ? "886 MB" : "4.27 GB"
        case .compact: "1.13 GB"
        }
    }
}

/// What the worker runs: the full-precision export, or the 4-bit package with a drafter for the M2 family, and M5 and later.
nonisolated enum DictateCoherePackage: Sendable {
    case standard, compact
}

nonisolated enum DictateCohereFiles {
    struct File: Decodable, Sendable {
        let name: String
        let bytes: Int
        let sha256: String
    }

    struct Download: Decodable, Sendable {
        let url: URL
        let bytes: Int
        let sha256: String
    }

    struct Manifest: Decodable, Sendable {
        let version: Int
        let files: [File]
        let downloads: [String: [Download]]
    }

    static var assets: URL? { Bundle.main.resourceURL?.appendingPathComponent("CohereMetalAssets") }

    static let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("bartoszbak.org.Super/CohereMetal", isDirectory: true)

    static func directory(_ model: DictateCohereModel) -> URL { directory(model, package(model)) }

    private static func directory(_ model: DictateCohereModel, _ package: DictateCoherePackage) -> URL {
        root.appendingPathComponent(resource(model, package) + "-v1", isDirectory: true)
    }

    /// Matches FastEngine.isSupported in the worker.
    private static let runsCompact: Bool = {
        guard #available(macOS 27, *), let gpu = MTLCreateSystemDefaultDevice() else { return false }
        return gpu.supportsFamily(.apple10) || (gpu.supportsFamily(.apple8) && !gpu.supportsFamily(.apple9))
    }()

    /// The package a download gets: the compact one where the GPU can run it.
    private static func offered(_ model: DictateCohereModel) -> DictateCoherePackage {
        guard model == .full, runsCompact, let compact = try? manifest(model, .compact), !compact.downloads.isEmpty else { return .standard }
        return .compact
    }

    /// The package this Mac uses: the compact one, unless only the standard one is there already.
    static func package(_ model: DictateCohereModel) -> DictateCoherePackage {
        if model == .full, runsCompact, isInstalled(model, .compact) { return .compact }
        return isInstalled(model, .standard) ? .standard : offered(model)
    }

    /// Whether the standard package is in use on a Mac that could run the faster compact one.
    static func hasUpgrade(_ model: DictateCohereModel) -> Bool {
        isInstalled(model, .standard) && package(model) == .standard && offered(model) == .compact
    }

    static func supported() -> Bool {
        #if arch(arm64)
        if #available(macOS 26, *) { return Bundle.main.url(forAuxiliaryExecutable: "SuperCohere") != nil }
        #endif
        return false
    }

    /// Bundled manifests, read once: every dictation asks whether its model is installed.
    private static let manifests: [String: Manifest] = {
        var found: [String: Manifest] = [:]
        for model in DictateCohereModel.allCases {
            for package in [DictateCoherePackage.standard, .compact] {
                let name = resource(model, package)
                guard let url = assets?.appendingPathComponent(name + ".json"), let data = try? Data(contentsOf: url) else { continue }
                found[name] = try? JSONDecoder().decode(Manifest.self, from: data)
            }
        }
        return found
    }()

    private static func resource(_ model: DictateCohereModel, _ package: DictateCoherePackage) -> String {
        model.rawValue + (package == .compact ? "-compact" : "")
    }

    private static func manifest(_ model: DictateCohereModel, _ package: DictateCoherePackage) throws -> Manifest {
        guard let manifest = manifests[resource(model, package)] else { throw DictateCohereError.unavailable }
        guard manifest.version == 1, Set(manifest.files.map(\.name)) == ["weights.bin", "index.json", "vocab.json"],
              manifest.files.count == 3 else { throw DictateCohereError.badDownload("invalid model manifest") }
        return manifest
    }

    private static func matchesSize(_ file: File, in directory: URL) -> Bool {
        let url = directory.appendingPathComponent(file.name)
        return (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) == file.bytes
    }

    static func isInstalled(_ model: DictateCohereModel) -> Bool { isInstalled(model, package(model)) }

    private static func isInstalled(_ model: DictateCohereModel, _ package: DictateCoherePackage) -> Bool {
        guard let manifest = try? manifest(model, package) else { return false }
        let location = directory(model, package)
        return FileManager.default.fileExists(atPath: location.appendingPathComponent("verified-v1").path)
            && manifest.files.allSatisfy { matchesSize($0, in: location) }
    }

    static func install(_ model: DictateCohereModel, progress: @escaping @Sendable (String) -> Void) async throws {
        guard supported() else { throw DictateCohereError.unavailable }
        let package = offered(model)
        let manifest = try manifest(model, package)
        let manager = FileManager.default
        let target = directory(model, package)
        let staging = root.appendingPathComponent(target.lastPathComponent + "-download", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        let total = manifest.files.reduce(0) { $0 + $1.bytes }
        var completed = 0
        for file in manifest.files {
            try Task.checkCancellation()
            let destination = staging.appendingPathComponent(file.name)
            if !matchesSize(file, in: staging) || (try? DictateFileDownload.sha256(of: destination)) != file.sha256 {
                guard let parts = manifest.downloads[file.name], !parts.isEmpty, parts.reduce(0, { $0 + $1.bytes }) == file.bytes else {
                    throw DictateCohereError.badDownload("missing download for \(file.name)")
                }
                var bytesBeforePart = completed
                var partURLs = [URL]()
                for (index, part) in parts.enumerated() {
                    let partURL = staging.appendingPathComponent("\(file.name).part\(index)")
                    if (try? DictateFileDownload.sha256(of: partURL)) != part.sha256 {
                        let base = bytesBeforePart
                        progress("Downloading \(base * 100 / total)%")
                        let status = try await DictateFileDownload.run(from: part.url, to: partURL) { bytes in
                            progress("Downloading \(min(100, (base + bytes) * 100 / total))%")
                        }
                        guard status == 200, try DictateFileDownload.sha256(of: partURL) == part.sha256 else {
                            throw DictateCohereError.badDownload("download integrity check failed for \(file.name), part \(index + 1) (HTTP \(status))")
                        }
                    }
                    bytesBeforePart += part.bytes
                    partURLs.append(partURL)
                    try Task.checkCancellation()
                }
                progress("Verifying model…")
                try assemble(partURLs, to: destination)
                guard matchesSize(file, in: staging), try DictateFileDownload.sha256(of: destination) == file.sha256 else {
                    throw DictateCohereError.badDownload("assembled \(file.name) failed its integrity check")
                }
                for partURL in partURLs { try manager.removeItem(at: partURL) }
            }
            completed += file.bytes
        }
        try Task.checkCancellation()
        try Data().write(to: staging.appendingPathComponent("verified-v1"), options: .atomic)
        if manager.fileExists(atPath: target.path) {
            _ = try manager.replaceItemAt(target, withItemAt: staging)
        } else {
            try manager.moveItem(at: staging, to: target)
        }
        // The compact package replaces the standard one. A worker still using it keeps its open files until it stops.
        if package == .compact { try? manager.removeItem(at: directory(model, .standard)) }
    }

    private static func assemble(_ parts: [URL], to destination: URL) throws {
        let partial = destination.appendingPathExtension("assembling")
        let manager = FileManager.default
        if manager.fileExists(atPath: partial.path) { try manager.removeItem(at: partial) }
        if parts.count == 1 {
            // Clone on APFS to retain a verified part until the destination is committed.
            try manager.copyItem(at: parts[0], to: partial)
        } else {
            guard manager.createFile(atPath: partial.path, contents: nil) else {
                throw DictateCohereError.badDownload("could not allocate space for the model")
            }
            let output = try FileHandle(forWritingTo: partial)
            defer { try? output.close() }
            for part in parts {
                let input = try FileHandle(forReadingFrom: part)
                defer { try? input.close() }
                while let chunk = try input.read(upToCount: 8 << 20), !chunk.isEmpty {
                    try Task.checkCancellation()
                    try output.write(contentsOf: chunk)
                }
            }
            try output.synchronize()
        }
        if manager.fileExists(atPath: destination.path) { try manager.removeItem(at: destination) }
        try manager.moveItem(at: partial, to: destination)
    }
}

@MainActor
final class DictateCohere: ObservableObject {
    static let nano = DictateCohere(model: .nano)
    static let full = DictateCohere(model: .full)
    /// Replaced after a stall: the old one is killed and abandoned, since
    /// its serial queue may be wedged, and the next call starts afresh.
    private static var worker = DictateCohereProcess()

    private static func replaceWorker(after error: any Error, in stalled: DictateCohereProcess) {
        guard error is DictateWorkerStalled, stalled === worker else { return }
        stalled.abandon()
        worker = DictateCohereProcess()
        for backend in [nano, full] {
            backend.residency.didUnload()
            if backend.isInstalled { backend.statusText = "Not loaded" }
        }
        SuperLog.error("Dictate Cohere worker stopped responding; replaced it, and the next dictation reloads the model")
    }

    static func backend(_ model: DictateCohereModel) -> DictateCohere { model == .nano ? nano : full }

    let model: DictateCohereModel
    @Published private(set) var isInstalled: Bool
    @Published private(set) var statusText: String
    @Published private(set) var isInstalling = false
    /// The faster package for this Mac is ready to download in place of the installed one.
    @Published private(set) var hasUpgrade: Bool
    private var downloadTask: Task<Void, Never>?
    private lazy var residency = DictateLocalModelResidency(idleDelay: .seconds(120)) { [weak self] reason in
        guard let self else { return }
        statusText = reason == .idle ? "Not loaded · idle" : "Not loaded"
        await Self.worker.stop(model, reason: reason.rawValue)
    }

    private init(model: DictateCohereModel) {
        self.model = model
        let installed = DictateCohereFiles.isInstalled(model)
        isInstalled = installed
        hasUpgrade = DictateCohereFiles.hasUpgrade(model)
        statusText = installed ? "Not loaded" : "Not downloaded"
    }

    func install() {
        guard downloadTask == nil else { return }
        isInstalling = true
        statusText = "Preparing download…"
        let model = model
        let upgrading = isInstalled
        var downloading = true
        downloadTask = Task { [weak self] in
            guard let self else { return }
            defer { isInstalling = false; downloadTask = nil }
            let started = ContinuousClock.now
            do {
                try await DictateCohereFiles.install(model) { state in
                    Task { @MainActor in
                        guard downloading else { return }
                        self.statusText = state
                    }
                }
                downloading = false
                isInstalled = true
                hasUpgrade = DictateCohereFiles.hasUpgrade(model)
                if upgrading { await unloadForUpgrade() }
                SuperLog.info("Dictate Cohere model installed; model=\(model.rawValue); upgrade=\(upgrading); elapsed=\(started.duration(to: .now))")
                await prepareIfInstalled()
            } catch {
                downloading = false
                statusText = error.localizedDescription
                SuperLog.warning("Dictate Cohere installation failed; model=\(model.rawValue); error=\(error.localizedDescription)")
            }
        }
    }

    /// The worker keeps running the package it started with, so it has to stop before the new one is used.
    private func unloadForUpgrade() async {
        residency.didUnload()
        await Self.worker.stop(model, reason: "model upgraded")
    }

    func prepareIfInstalled() async {
        guard !Task.isCancelled else { return }
        isInstalled = DictateCohereFiles.isInstalled(model)
        guard isInstalled else { return }
        residency.beginOperation()
        defer { residency.endOperation() }
        await residency.waitForUnload()
        let worker = Self.worker
        do {
            try await worker.prepare(model)
            residency.didLoad()
            statusText = "Ready · Metal"
        } catch is CancellationError {
            if await worker.isReady(model) { residency.didLoad() }
        } catch {
            statusText = error.localizedDescription
            Self.replaceWorker(after: error, in: worker)
        }
    }

    func setSelected(_ selected: Bool) { residency.setSelected(selected) }
    func beginRecording(id: UUID) { residency.beginRecording(id: id) }
    func endRecording(id: UUID) { residency.endRecording(id: id) }

    static func stop() async {
        for backend in [nano, full] {
            backend.residency.didUnload()
            if backend.isInstalled { backend.statusText = "Not loaded" }
        }
        // Kill first so termination never queues behind an in-flight request.
        worker.killImmediately()
        await worker.stop(reason: "app termination")
    }

    func warm() async throws -> Bool {
        let worker = Self.worker
        do {
            return try await worker.warm(model)
        } catch {
            Self.replaceWorker(after: error, in: worker)
            throw error
        }
    }

    func transcribe(wavData: Data, recordingID: UUID?, phase: String = "final") async throws -> String {
        try await transcribe(recordingID: recordingID) { worker in
            try await worker.transcribe(self.model, wav: wavData, recordingID: recordingID, phase: phase)
        }
    }

    func transcribe(pcmData: Data, recordingID: UUID?, phase: String) async throws -> String {
        try await transcribe(recordingID: recordingID) { worker in
            try await worker.transcribe(self.model, pcm: pcmData, recordingID: recordingID, phase: phase)
        }
    }

    private func transcribe(recordingID: UUID?, operation: @escaping (DictateCohereProcess) async throws -> String) async throws -> String {
        guard DictateCohereFiles.isInstalled(model) else {
            throw DictateCohereError.needsDownload(model.title)
        }
        residency.beginOperation()
        defer { residency.endOperation() }
        await residency.waitForUnload()
        let worker = Self.worker
        do {
            let result = try await operation(worker)
            residency.didLoad()
            statusText = "Ready · Metal"
            return result
        } catch is CancellationError {
            if await worker.isReady(model) { residency.didLoad() }
            throw CancellationError()
        } catch {
            if error is DictateWorkerStalled {
                Self.replaceWorker(after: error, in: worker)
            } else if await worker.isReady(model) {
                residency.didLoad()
            } else {
                residency.didUnload()
            }
            statusText = error.localizedDescription
            throw error
        }
    }
}
