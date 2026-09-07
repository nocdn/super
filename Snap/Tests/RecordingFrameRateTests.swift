import Foundation

@main
private enum RecordingFrameRateTests {
    static func main() {
        expect(
            RecordingFrameRate.allCases.map(\.rawValue),
            equals: [15, 24, 30, 60, 120]
        )
        expect(RecordingFrameRate.defaultValue, equals: .fps60)
        expect(RecordingFrameRate.fps120.displayName, equals: "120 FPS")
        expect(RecordingFrameRate(rawValue: 120), equals: .fps120)
        expect(GIFFrameRatePolicy.framesPerSecond(for: 24), equals: 24)
        expect(GIFFrameRatePolicy.framesPerSecond(for: 60), equals: 50)
        expect(GIFFrameRatePolicy.framesPerSecond(for: 120), equals: 50)
        print("Recording frame rate tests passed")
    }

    private static func expect<T: Equatable>(
        _ actual: T,
        equals expected: T,
        file: StaticString = #file,
        line: UInt = #line
    ) {
        guard actual == expected else {
            fatalError("Expected \(expected), got \(actual)", file: file, line: line)
        }
    }
}
