import Foundation

@main
private enum DictateBottomWaveformTests {
    static func main() {
        silenceRestsAsFadedDots()
        voiceRaisesCenteredBars()
        print("Dictate bottom waveform tests passed")
    }

    private static func silenceRestsAsFadedDots() {
        let state = DictateBottomWaveformShaper.shape(levels: [], barCount: 22, height: 28)
        precondition(state.bars.count == 22)
        precondition(state.bars.allSatisfy { $0.height == DictateBottomWaveformShaper.minimumHeight })
        let opacities = state.bars.map(\.opacity)
        precondition(Array(opacities.prefix(4)) == [0.25, 0.5, 0.75, 1])
        precondition(Array(opacities.suffix(4)) == [1, 0.75, 0.5, 0.25])
    }

    private static func voiceRaisesCenteredBars() {
        let sampleRate = 48_000.0
        guard let analyzer = DictateSpectrumAnalyzer(sampleRate: sampleRate) else {
            fatalError("Expected a spectrum analyzer for 48 kHz")
        }
        // A 150 Hz voice-like tone with 20 decaying harmonics.
        let samples = (0..<analyzer.fftSize).map { index -> Float in
            let time = Double(index) / sampleRate
            return Float((1...20).reduce(0.0) { sum, harmonic in
                sum + 0.05 / Double(harmonic) * sin(2 * .pi * 150 * Double(harmonic) * time)
            })
        }
        let levels = analyzer.levels(from: samples, barCount: 22)
        precondition(levels.count == 22 && levels.allSatisfy { (0...1).contains($0) })

        let bars = DictateBottomWaveformShaper.shape(levels: levels, barCount: 22, height: 28).bars
        let tallest = bars.indices.max { bars[$0].height < bars[$1].height } ?? 0
        precondition(bars[tallest].height > 8, "Expected voice to raise the bars")
        precondition((7...14).contains(tallest), "Expected the peak near the center, got \(tallest)")
        precondition(bars.first?.height == 2 && bars.last?.height == 2)
    }
}
