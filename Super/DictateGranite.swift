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
    static func install(progress: @escaping @Sendable (String) -> Void) async throws {
        let script = resources.appendingPathComponent("bootstrap.sh")
        guard FileManager.default.fileExists(atPath: script.path) else { throw DictateGraniteError.needsSetup }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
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
                    while let data = try handle.read(upToCount: 16_384), !data.isEmpty {
                        tail.append(data)
                        if tail.count > 8_192 { tail = tail.suffix(8_192) }
                        pending.append(data)
                        while let end = pending.firstIndex(of: 0x0a) {
                            let line = pending.prefix(upTo: end)
                            pending.removeSubrange(...end)
                            if let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                               let stage = json["stage"] as? String { progress(stage) }
                        }
                        if pending.count > 65_536 { pending.removeAll() }
                    }
                    process.waitUntilExit()
                    guard process.terminationStatus == 0 else {
                        throw DictateGraniteError.unavailable(
                            String(decoding: tail, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                        )
                    }
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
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
    private var idleTask: Task<Void, Never>?
    private var recordings: Set<UUID> = []
    private var operations = 0

    func refresh() { isInstalled = DictateGraniteFiles.isInstalled }
    func install() {
        guard setupTask == nil else { return }
        isInstalling = true
        setupTask = Task { [weak self] in
            defer { self?.setupTask = nil; self?.isInstalling = false }
            do {
                let owner = self
                try await DictateGraniteFiles.install { stage in
                    Task { @MainActor in owner?.statusText = stage }
                }
                self?.refresh()
                try await self?.ensureReady()
            } catch { self?.statusText = error.localizedDescription }
        }
    }
    func ensureReady() async throws {
        beginOperation()
        defer { endOperation() }
        if isReady, await worker.isReady() { return }
        if let startup { return try await startup.value }
        guard DictateGraniteFiles.isInstalled else { throw DictateGraniteError.needsSetup }
        isReady = false; statusText = "Loading and warming…"
        let task = Task { [worker] in try await worker.prepare() }
        startup = task
        defer { startup = nil }
        do {
            try await task.value
            isReady = true; statusText = "Ready · GPU"
        } catch {
            statusText = error.localizedDescription
            throw error
        }
    }
    func beginRecording(id: UUID) { recordings.insert(id); idleTask?.cancel() }
    func endRecording(id: UUID) { recordings.remove(id); scheduleUnload() }
    func stop() {
        idleTask?.cancel()
        startup?.cancel()
        isReady = false
        statusText = "Not loaded"
        Task { [worker] in await worker.stop() }
    }
    func makeStream(dictionary: [String] = []) -> DictateGraniteStream {
        beginOperation()
        return DictateGraniteStream(worker: worker, keywords: dictionary) { [self] in
            Task { @MainActor in self.endOperation() }
        }
    }
    func transcribe(wavData: Data, dictionary: [String] = []) async throws -> String {
        let pcm = try DictateGraniteStream.floatPCM(fromWAV: wavData)
        try await ensureReady()
        let stream = makeStream(dictionary: dictionary)
        stream.appendPCM(pcm)
        return try await stream.finish()
    }
    private func beginOperation() { operations += 1; idleTask?.cancel() }
    private func endOperation() { operations -= 1; scheduleUnload() }
    private func scheduleUnload() {
        idleTask?.cancel()
        guard isReady, operations == 0, recordings.isEmpty else { return }
        idleTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(120)) } catch { return }
            guard let self, !Task.isCancelled, operations == 0, recordings.isEmpty else { return }
            isReady = false; statusText = "Not loaded · idle"
            await worker.stop()
        }
    }
}
