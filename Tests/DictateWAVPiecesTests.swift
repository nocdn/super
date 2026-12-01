import Foundation

@main
enum DictateWAVPiecesTests {
    static func main() {
        let sampleRate = 16_000
        // 250 s of "speech" (a loud tone) with a silent second every 30 s.
        var samples = [Int16](repeating: 0, count: 250 * sampleRate)
        for index in samples.indices {
            let second = index / sampleRate
            let silent = second % 30 == 29
            samples[index] = silent ? 0 : Int16(8_000 * sin(Double(index) * 0.2))
        }
        let wav = makeWAV(samples, sampleRate: sampleRate)

        guard let pieces = DictateWAVPieces.split(wav, maximumSeconds: 100) else {
            fail("expected pieces for a 250 s recording")
        }
        var total = 0
        for piece in pieces {
            let count = (piece.count - 44) / 2
            check(count <= 100 * sampleRate, "piece longer than 100 s: \(count)")
            check(piece.prefix(4) == Data("RIFF".utf8), "piece is not a WAV")
            total += count
        }
        check(total == samples.count, "samples lost or duplicated: \(total) vs \(samples.count)")
        // Each cut lands in a silent second.
        var offset = 0
        for piece in pieces.dropLast() {
            offset += (piece.count - 44) / 2
            check((offset / sampleRate) % 30 == 29, "cut at \(Double(offset) / Double(sampleRate)) s is not in a pause")
        }
        check(DictateWAVPieces.split(makeWAV(Array(samples.prefix(90 * sampleRate)), sampleRate: sampleRate), maximumSeconds: 100) == nil,
              "a recording under the limit should not be split")
        check(DictateWAVPieces.split(Data("not a wav".utf8), maximumSeconds: 100) == nil, "garbage should not split")
        print("DictateWAVPiecesTests passed; pieces=\(pieces.count)")
    }

    static func check(_ condition: Bool, _ message: String) {
        if !condition { fail(message) }
    }

    static func fail(_ message: String) -> Never {
        print("FAIL: \(message)")
        exit(1)
    }

    static func makeWAV(_ samples: [Int16], sampleRate: Int) -> Data {
        var data = Data()
        func append<Value: FixedWidthInteger>(_ value: Value) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: Array("RIFF".utf8))
        append(UInt32(36 + samples.count * 2))
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(sampleRate)); append(UInt32(sampleRate * 2))
        append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8))
        append(UInt32(samples.count * 2))
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }
}
