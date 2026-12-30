import CoreGraphics
import Foundation
import ImageIO
import os
import Vision

/// Vision's OCR in a fresh copy of the app's own executable, without its UI.
///
/// macOS deletes compiled Vision models when the disk runs low. A process
/// that had already loaded one keeps pointing at the missing files, and every
/// read it tries fails until it's relaunched. A new process rebuilds them. It
/// is the app's executable, not a separate tool, so that macOS sees the same
/// app and rebuilds the same model cache.
public actor TextRecognitionHelper {
    static let shared = TextRecognitionHelper()
    static let argument = "--recognize-text"

    /// Rebuilding the models takes about 30 seconds on a fast Mac.
    private let timeout: TimeInterval
    private var latest: Task<Void, Never>?

    init(timeout: TimeInterval = 180) {
        self.timeout = timeout
    }

    /// Whether a new process might read what this one failed to: anything but
    /// a picture Vision won't read at all, such as one two pixels tall.
    static func canHelp(after error: any Error) -> Bool {
        if error is CancellationError { return false }
        let error = error as NSError
        return !(error.domain == VNErrorDomain && error.code == VNErrorCode.invalidImage.rawValue)
    }

    /// The lines of text in `image`. Runs one helper at a time. Cancelling
    /// stops the wait but not a helper already at work: what it's rebuilding
    /// is what the next read needs.
    func lines(in image: CGImage, mode: TextRecognizer.Mode = .accurate) async throws -> [ScreenTextLine] {
        let previous = latest
        let timeout = timeout
        let isAbandoned = OSAllocatedUnfairLock(initialState: false)
        let (results, continuation) = AsyncThrowingStream<[ScreenTextLine], Error>.makeStream()
        continuation.onTermination = { reason in
            if case .cancelled = reason { isAbandoned.withLock { $0 = true } }
        }
        latest = Task.detached(priority: .userInitiated) {
            await previous?.value
            guard !isAbandoned.withLock({ $0 }) else { return }
            do {
                continuation.yield(try Self.run(image, mode: mode, timeout: timeout))
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        for try await lines in results { return lines }
        throw CancellationError()
    }

    // MARK: - In the app

    private static func run(
        _ image: CGImage,
        mode: TextRecognizer.Mode,
        timeout: TimeInterval
    ) throws -> [ScreenTextLine] {
        guard let executable = Bundle.main.executableURL else { throw HelperError.unavailable }
        // Through a pipe, so the picture never touches the disk.
        let picture = try encoded(image)
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = executable
        process.arguments = [argument, mode.rawValue]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        // A helper that dies early must be an error here, not a SIGPIPE.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()

        let hasTimedOut = OSAllocatedUnfairLock(initialState: false)
        let watchdog = DispatchWorkItem {
            hasTimedOut.withLock { $0 = true }
            process.terminate()
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)
        defer { watchdog.cancel() }

        // The helper replies only once it has the whole picture, so neither
        // side can block the other on a full pipe.
        try? input.fileHandleForWriting.write(contentsOf: picture)
        try? input.fileHandleForWriting.close()
        let data = (try? output.fileHandleForReading.readToEnd()) ?? Data()
        process.waitUntilExit()

        guard !hasTimedOut.withLock({ $0 }) else { throw HelperError.timedOut }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else {
            throw HelperError.stopped(process.terminationStatus)
        }
        guard let lines = reply.lines else { throw HelperError.failed(reply.error ?? "no reason given") }
        return lines
    }

    /// Uncompressed, which is faster than PNG for a pipe between processes.
    private static func encoded(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.tiff" as CFString, 1, nil) else {
            throw HelperError.unreadablePicture
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw HelperError.unreadablePicture }
        return data as Data
    }

    // MARK: - In the helper

    /// Reads a picture from standard input, replies on standard output and
    /// exits, if this process was started as the helper. Call it before
    /// anything else in the app starts.
    public static func runIfRequested() {
        runIfRequested { try AppleTextReader.lines(in: $0, isFast: $1 == .fast) }
    }

    static func runIfRequested(recognize: (CGImage, TextRecognizer.Mode) throws -> [ScreenTextLine]) {
        let arguments = CommandLine.arguments
        guard arguments.count > 1, arguments[1] == argument else { return }
        // The reply has standard output to itself, whatever frameworks print.
        let reply = FileHandle(fileDescriptor: dup(STDOUT_FILENO), closeOnDealloc: true)
        dup2(STDERR_FILENO, STDOUT_FILENO)
        guard arguments.count == 3, let mode = TextRecognizer.Mode(rawValue: arguments[2]) else { exit(EX_USAGE) }
        do {
            guard let data = try FileHandle.standardInput.readToEnd(),
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw HelperError.unreadablePicture
            }
            try send(Reply(lines: recognize(image, mode)), to: reply)
            exit(EXIT_SUCCESS)
        } catch {
            try? send(Reply(error: error.localizedDescription), to: reply)
            exit(EXIT_FAILURE)
        }
    }

    private static func send(_ reply: Reply, to handle: FileHandle) throws {
        try handle.write(contentsOf: JSONEncoder().encode(reply))
    }

    private struct Reply: Codable {
        var lines: [ScreenTextLine]?
        var error: String?
    }

    enum HelperError: LocalizedError, Equatable {
        case unavailable
        case unreadablePicture
        case timedOut
        case stopped(Int32)
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .unavailable: return "The app's executable could not be found."
            case .unreadablePicture: return "The picture could not be passed to the OCR helper."
            case .timedOut: return "The OCR helper took too long."
            case let .stopped(status): return "The OCR helper stopped without a reply (status \(status))."
            case let .failed(reason): return "The OCR helper failed: \(reason)"
            }
        }
    }
}
