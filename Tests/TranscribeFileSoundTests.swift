import Foundation

/// Reads the files Scripts/test-transcribe-file-sound.sh makes: a 1 kHz tone
/// for two seconds, in each container, and beside a 3 kHz one.
@main
private enum TranscribeFileSoundTests {
    static func main() async throws {
        let folder = URL(fileURLWithPath: CommandLine.arguments[1])
        func samples(_ name: String) async throws -> [Float] {
            try await TranscribeFileSound.samples(of: folder.appendingPathComponent(name))
        }

        for name in ["mp4", "mov", "m4v", "3gp", "mpg", "m2ts", "mkv", "webm", "avi", "wmv", "flv", "wav", "mp3"] {
            let tone = try await samples("tone.\(name)")
            let seconds = Double(tone.count) / 16_000
            expect(abs(seconds - 2) < 0.15, "\(name) must keep its length, not \(seconds) s")
            expect(level(of: 1_000, in: tone) > 0.05, "\(name) must keep its sound")
        }

        let mixed = try await samples("two-tracks.mov")
        expect(level(of: 1_000, in: mixed) > 0.02 && level(of: 3_000, in: mixed) > 0.02, "every sound track counts")

        await expectFailure("No sound found") { try await samples("silent.mp4") }
        await expectFailure("No sound found") { try await samples("silent.mkv") }
        await expectFailure("MKV needs FFmpeg") {
            try await TranscribeFileSound.samples(of: folder.appendingPathComponent("tone.mkv"), ffmpegURL: nil)
        }
        print("Transcribe file sound tests passed")
    }

    /// How much of `frequency` is in the samples (Goertzel).
    private static func level(of frequency: Double, in samples: [Float]) -> Double {
        let coefficient = 2 * cos(2 * .pi * frequency / 16_000)
        var previous = 0.0, beforeThat = 0.0
        for sample in samples {
            (previous, beforeThat) = (Double(sample) + coefficient * previous - beforeThat, previous)
        }
        let power = previous * previous + beforeThat * beforeThat - coefficient * previous * beforeThat
        return power.squareRoot() / Double(samples.count)
    }

    private static func expectFailure(_ summary: String, _ body: () async throws -> [Float]) async {
        do {
            _ = try await body()
            fatalError("must fail: \(summary)")
        } catch {
            let actual = (error as? TranscribeFileSound.Failure)?.summary
            expect(actual == summary, "expected \(summary), got \(actual ?? error.localizedDescription)")
        }
    }

    private static func expect(_ condition: Bool, _ message: String) {
        guard condition else { fatalError(message) }
    }
}
