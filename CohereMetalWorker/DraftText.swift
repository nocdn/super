import Foundation

/// Letter-level view of the vocabulary, for lining a drafted transcript up with what the decoder has actually written.
final class DraftText {
    private let vocab: Detokenizer
    private var folded: [[UInt8]] = [], byPiece: [[UInt8]: Int32] = [:]

    init(_ vocab: Detokenizer) {
        self.vocab = vocab
        for id in 0..<vocab.count {
            let piece = vocab.piece(id)
            folded.append(Self.lowercased(piece.filter { $0 != 0x20 }))
            if !vocab.isSpecial(id) { byPiece[piece] = Int32(id) }
        }
    }

    /// What is left of `draft` once `done` has been written: the cheapest letter-level alignment of `done` to a prefix of
    /// the draft. Skipping draft letters is cheaper than inventing them, and swapping punctuation marks is cheaper still.
    func align(_ done: [Int32], _ draft: [Int32]) -> [Int32] {
        guard let last = done.last, !draft.isEmpty else { return draft }
        let a = done.suffix(40).flatMap { Self.lowercased(vocab.piece(Int($0))) }
        var b: [UInt8] = [], owner: [Int] = []
        for (i, token) in draft.enumerated() {
            let letters = Self.lowercased(vocab.piece(Int(token)))
            b += letters; owner += Array(repeating: i, count: letters.count)
            if b.count > a.count * 2 + 60 { break }
        }
        guard !b.isEmpty else { return draft }
        let skip = b.map { Self.isPunctuation($0) ? Float(0.3) : 0.5 }
        var row = [Float](repeating: 0, count: b.count + 1)
        for j in b.indices { row[j + 1] = row[j] + skip[j] }
        for c in a {
            let punctuation = Self.isPunctuation(c), add: Float = punctuation ? 0.3 : 1
            var diagonal = row[0]
            row[0] += add
            for j in b.indices {
                let swap: Float = b[j] == c ? 0 : punctuation && Self.isPunctuation(b[j]) ? 0.2 : 1.3
                let cost = min(diagonal + swap, row[j + 1] + add, row[j] + skip[j])
                diagonal = row[j + 1]; row[j + 1] = cost
            }
        }
        var j = 0
        for k in row.indices where row[k] < row[j] - 1e-4 { j = k }
        // Never resume inside an unrelated word: unless the draft word so far is exactly the word being written, continue
        // from whichever of its ends lines up better.
        if j > 0, j < b.count, b[j] != 0x20, !Self.isPunctuation(b[j]), !Self.isPunctuation(b[j - 1]) {
            var start = j - 1, end = j
            while start > 0, b[start] != 0x20 { start -= 1 }
            while end < b.count, b[end] != 0x20, !Self.isPunctuation(b[end]) { end += 1 }
            let written = a[(a.lastIndex(of: 0x20) ?? a.startIndex)...]
            if !b[start..<j].elementsEqual(written) { j = row[start] <= row[end] ? start : end }
        }
        guard j < b.count else { return Array(draft.dropFirst(owner[b.count - 1] + 1)) }
        var i = owner[j], out: [Int32] = []
        if j > 0, owner[j - 1] == i {  // the split fell inside a draft token
            var end = j
            while end < b.count, owner[end] == i { end += 1 }
            out = split(Array(b[j..<end])); i += 1
        }
        out += draft[i...]
        if isPunctuation(last), let word = out.first {
            out[0] = isStop(last) ? capitalized(word) : i > 0 && isStop(draft[i - 1]) ? lowercased(word) : word
        }
        return out
    }

    /// `token` belongs before draft token `next` rather than in place of it.
    func isMissing(_ token: Int32, before next: Int32) -> Bool {
        isPunctuation(token) ? !isPunctuation(next) : !startsWord(token) && startsWord(next)
    }

    func following(_ previous: Int32, _ word: Int32) -> Int32 { isStop(previous) ? capitalized(word) : word }

    private func startsWord(_ t: Int32) -> Bool { vocab.piece(Int(t)).first == 0x20 }
    private func isPunctuation(_ t: Int32) -> Bool { let b = folded[Int(t)]; return !b.isEmpty && b.allSatisfy(Self.isPunctuation) }
    private func isStop(_ t: Int32) -> Bool { let b = folded[Int(t)]; return b == [0x2E] || b == [0x3F] || b == [0x21] }

    private func recased(_ t: Int32, _ change: (UInt8) -> UInt8) -> Int32 {
        var piece = vocab.piece(Int(t))
        guard piece.count > 1, piece[0] == 0x20 else { return t }
        piece[1] = change(piece[1])
        return byPiece[piece] ?? t
    }
    private func capitalized(_ t: Int32) -> Int32 { recased(t) { (0x61...0x7A).contains($0) ? $0 - 32 : $0 } }
    private func lowercased(_ t: Int32) -> Int32 { vocab.piece(Int(t)) == [0x20, 0x49] ? t : recased(t) { (0x41...0x5A).contains($0) ? $0 + 32 : $0 } }

    /// Longest-match pieces for letters inside a word.
    private func split(_ letters: [UInt8]) -> [Int32] {
        var out: [Int32] = [], i = 0
        while i < letters.count {
            var j = letters.count
            while j > i, byPiece[Array(letters[i..<j])] == nil { j -= 1 }
            guard j > i, let id = byPiece[Array(letters[i..<j])] else { return out }
            out.append(id); i = j
        }
        return out
    }

    private static func lowercased(_ bytes: [UInt8]) -> [UInt8] { bytes.map { (0x41...0x5A).contains($0) ? $0 + 32 : $0 } }
    private static func isPunctuation(_ c: UInt8) -> Bool { c < 0x80 && ispunct(Int32(c)) != 0 }
}
