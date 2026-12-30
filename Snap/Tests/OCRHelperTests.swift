import CoreGraphics
import Foundation
import SharedUI
import Vision

// Shims for what the recogniser needs from the rest of Snap.
nonisolated enum OCRRecognitionMode: String, Sendable {
    case accurate, fast, llm
}

nonisolated enum SnapLog {
    enum Category { case capture }
    static func warning(_ category: Category, _ message: String) {}
    static func notice(_ category: Category, _ message: String) {}
}

/// Runs itself as the helper, with a recogniser that acts by picture width.
@main
private enum OCRHelperTests {
    private nonisolated enum Width {
        static let fails = 11
        static let dies = 12
        static let hangs = 13
        static let isSlow = 14
    }

    private nonisolated static let slowSeconds = 2.0

    static func main() async throws {
        if CommandLine.arguments == [CommandLine.arguments[0], TextRecognitionHelper.argument, "fast"] {
            _exit(3) // Gone before it has read the picture.
        }
        TextRecognitionHelper.runIfRequested { image, mode in
            switch image.width {
            case Width.fails: throw Failure.expected
            case Width.dies: kill(getpid(), SIGKILL)
            case Width.hangs: sleep(60)
            case Width.isSlow: Thread.sleep(forTimeInterval: slowSeconds)
            default: break
            }
            print("a framework's own output")
            fflush(stdout)
            return ["\(image.width)×\(image.height)", mode, "\(red(of: image))"]
        }

        // Independent of each other, so at the same time.
        async let transport: Void = pictureAndTextCrossThePipe()
        async let failures: Void = helperFailuresAreReported()
        async let timeout: Void = hungHelperTimesOut()
        async let cancellation: Void = cancelledReadLeavesTheHelperWorking()
        _ = try await (transport, failures, timeout, cancellation)

        try await workingReadStaysInProcess()
        try await lostModelFallsBackToTheHelper()
        try await slowReadSaysItIsPreparing()
        await unreadablePictureIsNotRetried()
        await cancelledReadSaysNothing()
        print("OCR helper tests passed")
    }

    // MARK: - The helper process

    private static func pictureAndTextCrossThePipe() async throws {
        let helper = TextRecognitionHelper()
        for (width, height) in [(3, 3), (280, 94), (3024, 1964)] {
            let lines = try await helper.lines(in: picture(width, height))
            expect(lines == ["\(width)×\(height)", "accurate", "200"], "picture or reply changed: \(lines)")
        }
    }

    private static func helperFailuresAreReported() async throws {
        let helper = TextRecognitionHelper()
        let failed = await error { try await helper.lines(in: picture(Width.fails, 9)) }
        expect(failed == .failed("expected failure"), "a failure must carry its reason: \(String(describing: failed))")
        let died = await error { try await helper.lines(in: picture(Width.dies, 9)) }
        expect(died == .stopped(SIGKILL), "a killed helper must be an error: \(String(describing: died))")
        // Far more than a pipe holds, to a helper that has already gone.
        let gone = await error { try await helper.lines(in: picture(3024, 1964), mode: "fast") }
        expect(gone == .stopped(3), "a helper gone early must be an error: \(String(describing: gone))")
        let lines = try await helper.lines(in: picture(20, 9))
        expect(lines.first == "20×9", "the helper must work again after failures")
    }

    private static func hungHelperTimesOut() async throws {
        let helper = TextRecognitionHelper(timeout: 1)
        let hung = await error { try await helper.lines(in: picture(Width.hangs, 9)) }
        expect(hung == .timedOut, "a hung helper must time out: \(String(describing: hung))")
    }

    private static func cancelledReadLeavesTheHelperWorking() async throws {
        let helper = TextRecognitionHelper()
        let clock = ContinuousClock()
        let start = clock.now
        let first = Task { try await helper.lines(in: picture(Width.isSlow, 9)) }
        try await Task.sleep(for: .seconds(0.5))
        // Queued behind the first and given up on, so it never starts.
        let second = Task { try await helper.lines(in: picture(Width.isSlow, 9)) }
        try await Task.sleep(for: .seconds(0.1))
        first.cancel()
        second.cancel()
        for task in [first, second] {
            let result = await task.result
            expect(throws: CancellationError.self, result, "a cancelled read must end as cancelled")
        }
        expect(clock.now - start < .seconds(slowSeconds - 0.4), "cancelling must not wait for the helper")
        _ = try await helper.lines(in: picture(20, 9))
        let elapsed = clock.now - start
        expect(elapsed >= .seconds(slowSeconds), "the next read must wait for the helper at work: \(elapsed)")
        expect(elapsed < .seconds(slowSeconds * 2), "an abandoned read must not run: \(elapsed)")
    }

    // MARK: - Falling back to it

    private static func workingReadStaysInProcess() async throws {
        let calls = Calls()
        let recognizer = LocalTextRecognizer(
            slowReadDelay: .seconds(30),
            inProcess: { _, _ in ["in process"] },
            inHelper: { _, _ in await calls.countHelper(); return [] }
        )
        let lines = try await recognizer.lines(in: picture(20, 9), mode: .accurate) { calls.preparing += 1 }
        expect(lines == ["in process"] && calls.helper == 0 && calls.preparing == 0, "a working read needs no helper")
    }

    private static func lostModelFallsBackToTheHelper() async throws {
        let calls = Calls()
        let recognizer = LocalTextRecognizer(
            slowReadDelay: .seconds(30),
            inProcess: { _, _ in throw Failure.expected },
            inHelper: { _, _ in
                await calls.countHelper()
                if await calls.helperFails { throw Failure.expected }
                return ["helper"]
            }
        )
        func read() async throws -> [String] {
            try await recognizer.lines(in: picture(20, 9), mode: .accurate) { calls.preparing += 1 }
        }
        var lines = try await read()
        expect(lines == ["helper"] && calls.preparing == 1, "the first fallback says it is preparing, at once")
        lines = try await read()
        expect(lines == ["helper"] && calls.helper == 2, "later reads still get their text")
        expect(calls.preparing == 1, "with the model rebuilt there is nothing to prepare")

        calls.helperFails = true
        let failed = await Task { try await read() }.result
        expect(throws: Failure.self, failed, "a helper failure must reach the caller")
        calls.helperFails = false
        _ = try await read()
        expect(calls.preparing == 2, "after a helper failure the model may need preparing again")
    }

    private static func slowReadSaysItIsPreparing() async throws {
        let calls = Calls()
        let recognizer = LocalTextRecognizer(
            slowReadDelay: .seconds(0.05),
            inProcess: { _, _ in try await Task.sleep(for: .seconds(0.6)); return ["in process"] },
            inHelper: { _, _ in await calls.countHelper(); return [] }
        )
        let lines = try await recognizer.lines(in: picture(20, 9), mode: .accurate) { calls.preparing += 1 }
        expect(lines == ["in process"] && calls.helper == 0, "a slow read is still the one that counts")
        expect(calls.preparing == 1, "a slow read must say so once")
    }

    private static func unreadablePictureIsNotRetried() async {
        let calls = Calls()
        let recognizer = LocalTextRecognizer(
            slowReadDelay: .seconds(30),
            inProcess: { _, _ in
                throw NSError(domain: VNErrorDomain, code: VNErrorCode.invalidImage.rawValue)
            },
            inHelper: { _, _ in await calls.countHelper(); return [] }
        )
        let result = await Task {
            try await recognizer.lines(in: picture(2, 2), mode: .accurate) { calls.preparing += 1 }
        }.result
        expect(throws: NSError.self, result, "Vision's refusal must reach the caller")
        expect(calls.helper == 0 && calls.preparing == 0, "no process can read a picture that small")
    }

    private static func cancelledReadSaysNothing() async {
        let calls = Calls()
        let recognizer = LocalTextRecognizer(
            slowReadDelay: .seconds(0.2),
            // As Vision does, it carries on when cancelled, then fails.
            inProcess: { _, _ in
                await Task.detached { try? await Task.sleep(for: .seconds(0.6)) }.value
                throw Failure.expected
            },
            inHelper: { _, _ in await calls.countHelper(); return [] }
        )
        let read = Task {
            try await recognizer.lines(in: picture(20, 9), mode: .accurate) { calls.preparing += 1 }
        }
        try? await Task.sleep(for: .seconds(0.05))
        read.cancel()
        expect(throws: CancellationError.self, await read.result, "a cancelled read must end as cancelled")
        expect(calls.helper == 0 && calls.preparing == 0, "a cancelled read must not start or say anything")
    }

    // MARK: - Support

    private final class Calls {
        var helper = 0
        var preparing = 0
        var helperFails = false
        func countHelper() { helper += 1 }
    }

    private nonisolated enum Failure: LocalizedError {
        case expected
        var errorDescription: String? { "expected failure" }
    }

    /// Red is 200 everywhere, so the far side can check its pixels.
    private nonisolated static func picture(_ width: Int, _ height: Int) -> CGImage {
        let context = context(width, height)
        context.setFillColor(CGColor(srgbRed: 200 / 255, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    private nonisolated static func red(of image: CGImage) -> UInt8 {
        let context = context(1, 1)
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return context.data!.load(as: UInt8.self)
    }

    private nonisolated static func context(_ width: Int, _ height: Int) -> CGContext {
        CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
    }

    private static func error(
        _ body: () async throws -> [String]
    ) async -> TextRecognitionHelper.HelperError? {
        do {
            _ = try await body()
            return nil
        } catch {
            return error as? TextRecognitionHelper.HelperError
        }
    }

    private static func expect<E: Error>(throws type: E.Type, _ result: Result<[String], any Error>, _ message: String) {
        guard case let .failure(error) = result, error is E else { fatalError("\(message): \(result)") }
    }

    private static func expect(_ condition: Bool, _ message: String) {
        guard condition else { fatalError(message) }
    }
}
