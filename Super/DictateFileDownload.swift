import CryptoKit
import Foundation

/// One file download with byte progress, moved to `target` when complete.
/// Shared by the Super Cleanup and Bark downloads.
nonisolated final class DictateFileDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    /// Hex SHA-256 of a file, read in 8 MB chunks.
    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private let target: URL
    private let progress: @Sendable (Int) -> Void
    private var continuation: CheckedContinuation<Int, Error>?
    private var moveError: Error?
    private var reported: Int64 = 0

    private init(target: URL, progress: @escaping @Sendable (Int) -> Void) {
        self.target = target
        self.progress = progress
    }

    /// The HTTP status; the file is at `target` when it is 200.
    static func run(from url: URL, to target: URL, progress: @escaping @Sendable (Int) -> Void) async throws -> Int {
        let download = DictateFileDownload(target: target, progress: progress)
        let session = URLSession(configuration: .default, delegate: download, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: url)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                download.continuation = continuation
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        // About once a megabyte, not once per network chunk.
        guard totalBytesWritten - reported >= 1 << 20 else { return }
        reported = totalBytesWritten
        progress(Int(totalBytesWritten))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The temporary file is deleted when this returns, so move it now.
        do {
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: location, to: target)
        } catch {
            moveError = error
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let continuation = continuation
        self.continuation = nil
        if let error = error ?? moveError {
            continuation?.resume(throwing: error)
        } else {
            continuation?.resume(returning: (task.response as? HTTPURLResponse)?.statusCode ?? 0)
        }
    }
}
