import CoreGraphics
import Foundation
import simd

/// Where text is, and in what order to read it.
enum ScreenTextLayout {
    /// A line of text, or part of one: a rectangle, perhaps turned.
    struct Region {
        var center: SIMD2<Float>
        /// Along the text and down it, unit length.
        var along: SIMD2<Float>, down: SIMD2<Float>
        var size: SIMD2<Float>

        var bounds: CGRect {
            let half = abs(along) * size.x / 2 + abs(down) * size.y / 2
            return CGRect(
                x: CGFloat(center.x - half.x), y: CGFloat(center.y - half.y),
                width: CGFloat(half.x * 2), height: CGFloat(half.y * 2)
            )
        }
    }

    // MARK: - Finding regions

    /// PP-OCR's thresholds: what counts as text in the map, and how sure the
    /// map must be of a whole region.
    private static let threshold: UInt8 = 51, regionThreshold: Float = 0.45 * 255
    /// The map marks the middle of the text. How far a region reaches past it,
    /// as a multiple of its area over its outline.
    private static let growth: Float = 2
    /// A row of pixels belongs to a line's height if this much of its longest
    /// row does.
    private static let core: Float = 0.3

    /// The regions of text in `map`, in its own pixels.
    static func regions(in map: UnsafePointer<UInt8>, width: Int, height: Int) -> [Region] {
        struct Run { var start: Int32, end: Int32, row: Int32, parent: Int32, sum: Int32 }
        var runs: [Run] = []
        runs.reserveCapacity(4096)
        func root(_ index: Int) -> Int {
            var i = index
            while runs[i].parent != Int32(i) {
                runs[i].parent = runs[Int(runs[i].parent)].parent
                i = Int(runs[i].parent)
            }
            return i
        }
        // Joins each row's runs with those they touch in the row above.
        var above = 0 ..< 0
        for row in 0 ..< height {
            let line = map + row * width
            let first = runs.count
            var x = 0, candidate = above.lowerBound
            while x < width {
                // Most of a screen is blank: skip eight pixels at a time.
                while x + 8 <= width, UnsafeRawPointer(line + x).loadUnaligned(as: UInt64.self) & 0xC0C0_C0C0_C0C0_C0C0 == 0,
                      isBlank(line + x) { x += 8 }
                while x < width, line[x] <= threshold { x += 1 }
                guard x < width else { break }
                let start = x
                var sum: Int32 = 0
                while x < width, line[x] > threshold {
                    sum += Int32(line[x])
                    x += 1
                }
                let index = runs.count
                runs.append(Run(start: Int32(start), end: Int32(x), row: Int32(row), parent: Int32(index), sum: sum))
                while candidate < above.upperBound, Int(runs[candidate].end) < start { candidate += 1 }
                var other = candidate
                while other < above.upperBound, Int(runs[other].start) <= x {
                    let a = root(index), b = root(other)
                    if a != b { runs[max(a, b)].parent = Int32(min(a, b)) }
                    other += 1
                }
            }
            above = first ..< runs.count
        }
        var members: [Int: [Int]] = [:]
        for index in runs.indices { members[root(index), default: []].append(index) }

        return members.values.compactMap { part in
            var low = SIMD2<Float>(repeating: .infinity), high = -low
            var area: Float = 0, total: Float = 0
            for run in part.lazy.map({ runs[$0] }) {
                low = min(low, SIMD2(Float(run.start), Float(run.row)))
                high = max(high, SIMD2(Float(run.end), Float(run.row + 1)))
                area += Float(run.end - run.start)
                total += Float(run.sum)
            }
            guard area >= 8, total / area >= regionThreshold else { return nil }
            let size = high - low
            // How tall the line is where most of it lies. A superscript or an
            // accent reaches further, but mustn't squeeze the rest.
            var coverage = [Float](repeating: 0, count: Int(size.y))
            for run in part.lazy.map({ runs[$0] }) { coverage[Int(run.row) - Int(low.y)] += Float(run.end - run.start) }
            let most = coverage.max()!
            let top = coverage.firstIndex { $0 >= most * core }!, bottom = coverage.lastIndex { $0 >= most * core }! + 1
            var region = Region(
                center: SIMD2((low.x + high.x) / 2, low.y + Float(top + bottom) / 2), along: SIMD2(1, 0), down: SIMD2(0, 1),
                size: SIMD2(size.x, Float(bottom - top))
            )
            // Level text fills its box. If this doesn't, it may be at an angle.
            if area < size.x * size.y * 0.7, min(size.x, size.y) > 6 {
                let corners = part.flatMap { index -> [SIMD2<Float>] in
                    let run = runs[index]
                    let (a, b, y) = (Float(run.start), Float(run.end), Float(run.row))
                    return [SIMD2(a, y), SIMD2(b, y), SIMD2(a, y + 1), SIMD2(b, y + 1)]
                }
                if let turned = tightest(around: corners), turned.size.x * turned.size.y < size.x * size.y * 0.75,
                   abs(turned.along.y) > 0.035 { region = turned }
            }
            let grown = region.size.x * region.size.y / (2 * (region.size.x + region.size.y))
            region.size += 2 * growth * grown
            return region
        }
    }

    private static func isBlank(_ pixels: UnsafePointer<UInt8>) -> Bool {
        for i in 0 ..< 8 where pixels[i] > threshold { return false }
        return true
    }

    /// The smallest rectangle around `points`, its longer side along the text.
    static func tightest(around points: [SIMD2<Float>]) -> Region? {
        let sorted = points.sorted { ($0.x, $0.y) < ($1.x, $1.y) }
        guard sorted.count > 2 else { return nil }
        func half(_ points: some Sequence<SIMD2<Float>>) -> [SIMD2<Float>] {
            var hull: [SIMD2<Float>] = []
            for p in points {
                while hull.count > 1 {
                    let a = hull[hull.count - 1] - hull[hull.count - 2], b = p - hull[hull.count - 2]
                    if a.x * b.y - a.y * b.x > 0 { break }
                    hull.removeLast()
                }
                hull.append(p)
            }
            return Array(hull.dropLast())
        }
        let hull = half(sorted) + half(sorted.reversed())
        guard hull.count > 2 else { return nil }
        var best: Region?
        for i in hull.indices {
            let edge = hull[(i + 1) % hull.count] - hull[i]
            guard length(edge) > 0.5 else { continue }
            let along = normalize(edge), down = SIMD2(-along.y, along.x)
            var low = SIMD2<Float>(repeating: .infinity), high = -low
            for p in hull {
                let q = SIMD2(dot(p, along), dot(p, down))
                low = min(low, q)
                high = max(high, q)
            }
            let size = high - low
            if let best, best.size.x * best.size.y <= size.x * size.y { continue }
            let middle = (low + high) / 2
            best = Region(center: along * middle.x + down * middle.y, along: along, down: down, size: size)
        }
        guard var region = best else { return nil }
        if region.size.y > region.size.x {
            (region.along, region.down) = (region.down, -region.along)
            region.size = SIMD2(region.size.y, region.size.x)
        }
        // Text runs to the right, or down if it's upright.
        if region.along.x < -0.01 || (abs(region.along.x) <= 0.01 && region.along.y < 0) {
            region.along = -region.along
            region.down = -region.down
        }
        return region
    }

    // MARK: - Reading order

    /// Parts of one line, split at a wide space, put back together.
    static func joined(_ parts: [ScreenTextLine]) -> [ScreenTextLine] {
        var lines: [[ScreenTextLine]] = []
        for part in parts.sorted(by: { $0.bounds.minX < $1.bounds.minX }) {
            let fits = lines.indices.filter { index in
                let last = lines[index].last!.bounds, next = part.bounds
                let (low, high) = (min(last.height, next.height), max(last.height, next.height))
                let shared = min(last.maxY, next.maxY) - max(last.minY, next.minY)
                let space = next.minX - last.maxX
                return high < low * 1.8 && shared > low * 0.6 && space < high * 2 && space > -high
            }
            let nearest = fits.max { lines[$0].last!.bounds.maxX < lines[$1].last!.bounds.maxX }
            if let nearest { lines[nearest].append(part) } else { lines.append([part]) }
        }
        return lines.map { parts in
            guard parts.count > 1 else { return parts[0] }
            let letters = parts.reduce(0) { $0 + $1.text.count }
            return ScreenTextLine(
                text: parts.map(\.text).joined(separator: " "),
                confidence: parts.reduce(0) { $0 + $1.confidence * Float($1.text.count) } / Float(max(letters, 1)),
                bounds: parts.dropFirst().reduce(parts[0].bounds) { $0.union($1.bounds) }
            )
        }
    }

    /// Columns are read one after another, rows of a table across.
    static func ordered(_ lines: [ScreenTextLine]) -> [ScreenTextLine] {
        guard lines.count > 1 else { return lines }
        let heights = lines.map(\.bounds.height).sorted()
        let height = heights[heights.count / 2]

        let columns = split(lines, by: { ($0.minX, $0.maxX) }, space: height * 1.2)
        if columns.count > 1 {
            if isTable(columns, height: height) { return rows(lines) }
            return columns.flatMap(ordered)
        }
        // Something spans the columns, such as a title: read what's on either
        // side of the widest space across first.
        let bands = split(lines, by: { ($0.minY, $0.maxY) }, space: 0)
        guard bands.count > 1 else { return rows(lines) }
        let spaces = (1 ..< bands.count).map { index in
            bands[index].map(\.bounds.minY).min()! - bands[index - 1].map(\.bounds.maxY).max()!
        }
        let widest = spaces.indices.max { spaces[$0] < spaces[$1] }! + 1
        return ordered(bands[..<widest].flatMap(\.self)) + ordered(bands[widest...].flatMap(\.self))
    }

    /// Groups of lines with at least `space` between them along one axis.
    private static func split(
        _ lines: [ScreenTextLine], by range: (CGRect) -> (CGFloat, CGFloat), space: CGFloat
    ) -> [[ScreenTextLine]] {
        var groups: [[ScreenTextLine]] = [], end = -CGFloat.infinity
        for line in lines.sorted(by: { range($0.bounds).0 < range($1.bounds).0 }) {
            let (from, to) = range(line.bounds)
            if groups.isEmpty || from - end > space { groups.append([line]) } else { groups[groups.count - 1].append(line) }
            end = max(end, to)
        }
        return groups
    }

    /// Whether columns belong together row by row: most entries sit level with
    /// one in the next column, and they're labels and values, not prose.
    private static func isTable(_ columns: [[ScreenTextLine]], height: CGFloat) -> Bool {
        zip(columns, columns.dropFirst()).allSatisfy { left, right in
            let (few, many) = left.count <= right.count ? (left, right) : (right, left)
            let level = few.count { line in many.contains { abs($0.bounds.midY - line.bounds.midY) < height * 0.35 } }
            let letters = min(left.map(\.text.count).reduce(0, +) / left.count, right.map(\.text.count).reduce(0, +) / right.count)
            return Double(level) >= Double(few.count) * 0.7 && letters < 30
        }
    }

    private static func rows(_ lines: [ScreenTextLine]) -> [ScreenTextLine] {
        var rows: [[ScreenTextLine]] = []
        for line in lines.sorted(by: { $0.bounds.midY < $1.bounds.midY }) {
            if let first = rows.last?.first, abs(line.bounds.midY - first.bounds.midY) < min(line.bounds.height, first.bounds.height) * 0.4 {
                rows[rows.count - 1].append(line)
            } else {
                rows.append([line])
            }
        }
        return rows.flatMap { $0.sorted { $0.bounds.minX < $1.bounds.minX } }
    }
}
