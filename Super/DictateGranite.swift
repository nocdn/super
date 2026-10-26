@preconcurrency import Foundation
import Combine

nonisolated enum DictateGraniteFiles {
    struct Manifest: Decodable {
        struct File: Decodable { let path: String; let size: Int }
        let runtimeVersion: Int
        let revision: String
        let requirementsSHA256: String
        let vendorSHA256: String
        let files: [File]
    }
    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("bartoszbak.org.Super/Granite-Speech-5.0-2B", isDirectory: true)
    }
    static var resources: URL {
        Bundle.main.resourceURL!.appendingPathComponent("GraniteRuntime", isDirectory: true)
    }
    static var configuration: DictateGraniteProcess.Configuration {
        .init(
            python: directory.appendingPathComponent("venv/bin/python"),
            script: resources.appendingPathComponent("worker.py"),
            model: directory.appendingPathComponent("model"),
            vendor: directory.appendingPathComponent("vendor")
        )
    }
    static var isInstalled: Bool {
        let manager = FileManager.default
        guard manager.isExecutableFile(atPath: configuration.python.path),
              manager.fileExists(atPath: directory.appendingPathComponent("vendor/mlx_audio/__init__.py").path),
              let data = try? Data(contentsOf: resources.appendingPathComponent("manifest.json")),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              let markerData = try? Data(contentsOf: directory.appendingPathComponent("installed.json")),
              let marker = try? JSONSerialization.jsonObject(with: markerData) as? [String: Any],
              marker["runtimeVersion"] as? Int == manifest.runtimeVersion,
              marker["revision"] as? String == manifest.revision,
              marker["requirementsSHA256"] as? String == manifest.requirementsSHA256,
              marker["vendorSHA256"] as? String == manifest.vendorSHA256 else { return false }
        return manifest.files.allSatisfy { file in
            let path = directory.appendingPathComponent("model").appendingPathComponent(file.path).path
            return (try? manager.attributesOfItem(atPath: path)[.size] as? NSNumber)?.intValue == file.size
        }
    }
    static func install(progress: @escaping @MainActor @Sendable (String) -> Void) async throws {
        let script = resources.appendingPathComponent("bootstrap.sh")
        guard FileManager.default.fileExists(atPath: script.path) else { throw DictateGraniteError.needsSetup }
        try await DictateGraniteSetup.install(script: script, directory: directory, progress: progress)
    }
}

@MainActor
final class DictateGranite: ObservableObject {
    static let shared = DictateGranite()
    @Published private(set) var isInstalled = DictateGraniteFiles.isInstalled
    @Published private(set) var statusText = DictateGraniteFiles.isInstalled ? "Not loaded" : "Not set up"
    @Published private(set) var isInstalling = false
    @Published private(set) var isReady = false
    private let worker = DictateGraniteProcess(configuration: DictateGraniteFiles.configuration)
    private var startup: Task<Void, Error>?
    private var setupTask: Task<Void, Never>?
    private lazy var residency = DictateLocalModelResidency(idleDelay: .seconds(120)) { [weak self, worker] reason in
        self?.isReady = false
        self?.statusText = reason == .idle ? "Not loaded · idle" : "Not loaded"
        await worker.stop()
        SuperLog.info("Dictate Granite Speech 5.0 unloaded after \(reason.rawValue)")
    }

    func refresh() { isInstalled = DictateGraniteFiles.isInstalled }
    func install() {
        guard setupTask == nil else { return }
        isInstalling = true
        statusText = "Preparing"
        setupTask = Task { [weak self] in
            defer { self?.setupTask = nil; self?.isInstalling = false }
            do {
                try await DictateGraniteFiles.install { [weak self] stage in
                    self?.statusText = stage
                }
                self?.refresh()
                try await self?.ensureReady()
            } catch { self?.statusText = error.localizedDescription }
        }
    }
    func ensureReady() async throws {
        residency.beginOperation()
        defer { residency.endOperation() }
        await residency.waitForUnload()
        if isReady, await worker.isReady() { return }
        if let startup { return try await startup.value }
        guard DictateGraniteFiles.isInstalled else { throw DictateGraniteError.needsSetup }
        isReady = false; statusText = "Loading model"
        let task = Task { [worker] in try await worker.prepare() }
        startup = task
        defer { startup = nil }
        do {
            try await task.value
            isReady = true; statusText = "Ready · GPU"
            residency.didLoad()
        } catch {
            statusText = error.localizedDescription
            throw error
        }
    }
    func setSelected(_ selected: Bool) { residency.setSelected(selected) }
    func beginRecording(id: UUID) { residency.beginRecording(id: id) }
    func endRecording(id: UUID) { residency.endRecording(id: id) }
    func stop() {
        residency.didUnload()
        startup?.cancel()
        isReady = false
        statusText = "Not loaded"
        Task { [worker] in await worker.stop() }
    }
    func makeStream(dictionary: [String] = []) -> DictateGraniteStream {
        residency.beginOperation()
        return DictateGraniteStream(worker: worker, keywords: dictionary, prepare: { [self] in
            try await ensureReady()
        }) { [self] in
            Task { @MainActor in self.residency.endOperation() }
        }
    }
    func transcribe(wavData: Data, dictionary: [String] = []) async throws -> String {
        residency.beginOperation()
        defer { residency.endOperation() }
        let pcm = try DictateGraniteStream.floatPCM(fromWAV: wavData)
        try await ensureReady()
        let stream = makeStream(dictionary: dictionary)
        stream.appendPCM(pcm)
        return try await stream.finish()
    }
}
