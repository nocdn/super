import Combine
import Foundation

/// Downloads Super Cleanup's model from Hugging Face into its folder in
/// Application Support. The files are listed from the repo, fetched into a
/// sibling folder with byte progress, checked against their SHA-256 (the
/// LFS object id) and only then moved into place, so a cancelled or failed
/// download never leaves a half model behind.
final class DictateSuperCleanupDownload: ObservableObject {
    static let shared = DictateSuperCleanupDownload()

    /// The public model repo, and the commit this build of Super expects:
    /// pinned, so a newer upload with other prompt sections never reaches
    /// an app that can't build them.
    nonisolated static let repository = "Kayetic/super-cleanup-qwen3.5-2b"
    nonisolated static let revision = "0a697badbc24deff2e3189364a438a12327a55bf"

    enum State: Equatable {
        case idle
        case downloading(fraction: Double)
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var isInstalled = DictateSuperCleanupDownload.modelIsInstalled()

    private var task: Task<Void, Never>?

    nonisolated static func modelIsInstalled() -> Bool {
        FileManager.default.fileExists(
            atPath: DictateSuperCleanup.modelDirectory().appendingPathComponent("config.json").path
        )
    }

    var isDownloading: Bool {
        if case .downloading = state { return true }
        return false
    }

    func refresh() {
        isInstalled = Self.modelIsInstalled()
    }

    func start() {
        guard task == nil else { return }
        state = .downloading(fraction: 0)
        task = Task { [weak self] in
            do {
                try await Self.download { fraction in
                    Task { @MainActor in
                        guard let self, self.isDownloading else { return }
                        self.state = .downloading(fraction: fraction)
                    }
                }
                SuperLog.info("Super Cleanup model downloaded; repository=\(Self.repository); revision=\(Self.revision)")
                self?.state = .idle
                self?.refresh()
                let preferences = DictatePreferences.shared
                if preferences.cleanupModel == .superCleanup {
                    try? await DictateSuperCleanup.shared.ensureReady()
                }
            } catch {
                SuperLog.warning("Super Cleanup model download failed; error=\(error.localizedDescription)")
                self?.state = .failed(error.localizedDescription)
            }
            self?.task = nil
        }
    }

    private struct RepoFile: Decodable {
        struct LFS: Decodable { let oid: String }
        let type: String
        let path: String
        let size: Int
        let lfs: LFS?
    }

    private enum DownloadError: LocalizedError {
        case badResponse(String, Int)
        case checksum(String)

        var errorDescription: String? {
            switch self {
            case let .badResponse(path, status): return "Hugging Face returned HTTP \(status) for \(path)"
            case let .checksum(path): return "\(path) did not match its checksum"
            }
        }
    }

    private nonisolated static func download(progress: @escaping @Sendable (Double) -> Void) async throws {
        let base = URL(string: "https://huggingface.co")!
        let listURL = base.appendingPathComponent("api/models/\(repository)/tree/\(revision)")
        let (listData, listResponse) = try await URLSession.shared.data(from: listURL)
        let listStatus = (listResponse as? HTTPURLResponse)?.statusCode ?? 0
        guard listStatus == 200 else { throw DownloadError.badResponse("the file list", listStatus) }
        let files = try JSONDecoder().decode([RepoFile].self, from: listData).filter { $0.type == "file" && !$0.path.hasPrefix(".") }
        let total = max(1, files.reduce(0) { $0 + $1.size })

        let destination = DictateSuperCleanup.modelDirectory()
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(destination.lastPathComponent + ".download", isDirectory: true)
        let fileManager = FileManager.default
        try? fileManager.removeItem(at: staging)
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: staging) }

        var finished = 0
        for file in files {
            try Task.checkCancellation()
            let url = base.appendingPathComponent("\(repository)/resolve/\(revision)/\(file.path)")
            let target = staging.appendingPathComponent(file.path)
            try fileManager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let done = finished
            let status = try await DictateFileDownload.run(from: url, to: target) { received in
                progress(Double(done + received) / Double(total))
            }
            guard status == 200 else { throw DownloadError.badResponse(file.path, status) }
            if let oid = file.lfs?.oid, try DictateFileDownload.sha256(of: target) != oid {
                throw DownloadError.checksum(file.path)
            }
            finished += file.size
            progress(Double(finished) / Double(total))
        }

        if fileManager.fileExists(atPath: destination.path) {
            _ = try fileManager.replaceItemAt(destination, withItemAt: staging)
        } else {
            try fileManager.moveItem(at: staging, to: destination)
        }
    }
}
