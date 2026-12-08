import CryptoKit
import Foundation
import Metal

/// The Metal device, the compiled kernels, and a cache of pipelines backed by an on-disk binary archive.
public final class GPU {
    public let device: MTLDevice
    public let queue: MTLCommandQueue
    let library: MTLLibrary
    private var pipelines: [String: MTLComputePipelineState] = [:]
    private var archive: MTLBinaryArchive?
    private let archiveURL: URL?
    private var archiveDirty = false

    public init(kernels: URL) throws {
        // The kernels use Metal 4's tensor ops (MetalPerformancePrimitives).
        guard #available(macOS 26, *) else { throw EngineError.needsMacOS26 }
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw EngineError.noGPU
        }
        self.device = device
        self.queue = queue

        // Prefer a build-time precompiled Kernels.metallib next to Kernels.metal (~0.2 ms vs ~1 s source compile).
        let siblingMetallib = kernels.deletingPathExtension().appendingPathExtension("metallib")
        let loadedURL: URL
        if kernels.pathExtension == "metallib" {
            library = try device.makeLibrary(URL: kernels)
            loadedURL = kernels
        } else if FileManager.default.fileExists(atPath: siblingMetallib.path),
                  let precompiled = try? device.makeLibrary(URL: siblingMetallib) {
            library = precompiled
            loadedURL = siblingMetallib
        } else {
            let options = MTLCompileOptions()
            options.languageVersion = .version4_0
            options.mathMode = .fast
            library = try device.makeLibrary(source: String(contentsOf: kernels, encoding: .utf8), options: options)
            loadedURL = kernels
        }

        // Cache compiled GPU machine code per (shader hash, GPU name, OS version) so reloads skip shader compilation.
        let url = Self.binaryArchiveURL(for: loadedURL, device: device)
        archiveURL = url
        if let url {
            let desc = MTLBinaryArchiveDescriptor()
            if FileManager.default.fileExists(atPath: url.path) {
                desc.url = url
            }
            if let existing = try? device.makeBinaryArchive(descriptor: desc) {
                archive = existing
            } else {
                // Corrupt or incompatible cache from an older OS/driver — start fresh.
                try? FileManager.default.removeItem(at: url)
                let fresh = MTLBinaryArchiveDescriptor()
                archive = try? device.makeBinaryArchive(descriptor: fresh)
            }
        }
    }

    /// A pipeline for `name`, specialised by integer and boolean function constants (index -> value).
    func pipeline(_ name: String, ints: [Int: Int32] = [:], bools: [Int: Bool] = [:]) throws -> MTLComputePipelineState {
        let intKey = ints.sorted { $0.key < $1.key }.map { "|i\($0.key)=\($0.value)" }.joined()
        let boolKey = bools.sorted { $0.key < $1.key }.map { "|b\($0.key)=\($0.value)" }.joined()
        let key = name + intKey + boolKey
        if let cached = pipelines[key] { return cached }
        let constants = MTLFunctionConstantValues()
        for (index, value) in ints {
            var v = value
            constants.setConstantValue(&v, type: .int, index: index)
        }
        for (index, value) in bools {
            var v = value
            constants.setConstantValue(&v, type: .bool, index: index)
        }
        let function = try library.makeFunction(name: name, constantValues: constants)
        let desc = MTLComputePipelineDescriptor()
        desc.computeFunction = function
        if let archive {
            desc.binaryArchives = [archive]
            if let cached = try? device.makeComputePipelineState(descriptor: desc, options: [.failOnBinaryArchiveMiss], reflection: nil) {
                pipelines[key] = cached
                return cached
            }
        }
        let state = try device.makeComputePipelineState(descriptor: desc, options: [], reflection: nil)
        if let archive {
            do {
                try archive.addComputePipelineFunctions(descriptor: desc)
                archiveDirty = true
            } catch {
                // Non-fatal: pipeline still works without archive persistence.
            }
        }
        pipelines[key] = state
        return state
    }

    /// Serialises any newly compiled compute pipelines to disk for instant subsequent worker launches.
    func persistBinaryArchive() {
        guard archiveDirty, let archive, let archiveURL else { return }
        archiveDirty = false
        let dir = archiveURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(archiveURL.lastPathComponent + ".tmp.\(ProcessInfo.processInfo.processIdentifier)")
        do {
            try archive.serialize(to: tmp)
            if FileManager.default.fileExists(atPath: archiveURL.path) {
                _ = try? FileManager.default.replaceItemAt(archiveURL, withItemAt: tmp)
            } else {
                try FileManager.default.moveItem(at: tmp, to: archiveURL)
            }
        } catch {
            try? FileManager.default.removeItem(at: tmp)
        }
    }

    private static func binaryArchiveURL(for libraryURL: URL, device: MTLDevice) -> URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
              let data = try? Data(contentsOf: libraryURL) else { return nil }
        var hasher = SHA256()
        hasher.update(data: data)
        hasher.update(data: Data(device.name.utf8))
        hasher.update(data: Data(ProcessInfo.processInfo.operatingSystemVersionString.utf8))
        let digest = hasher.finalize().prefix(12).map { String(format: "%02x", $0) }.joined()
        return caches
            .appendingPathComponent("bartoszbak.org.Super/CohereMetal", isDirectory: true)
            .appendingPathComponent("pipelines-\(digest).metallib")
    }
}

public enum EngineError: LocalizedError {
    case noGPU, needsMacOS26, allocation, missingModel(String), badModel(String)

    public var errorDescription: String? {
        switch self {
        case .noGPU: "No Metal GPU"
        case .needsMacOS26: "Cohere on Metal needs macOS 26 or later"
        case .allocation: "Metal could not allocate inference resources."
        case let .missingModel(path): "No exported model at \(path) (run tools/export.py)"
        case let .badModel(why): "Exported model is not usable: \(why)"
        }
    }
}
