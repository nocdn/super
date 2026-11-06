import Foundation

/// Learns where on the wheel each app belongs, so that its position can become muscle memory even
/// as other apps open and close.
///
/// Each app keeps a running average of the directions it was in when it was chosen. Choosing an
/// app often, from the same place, gives it a strong claim on that direction. The wheel is then
/// laid out by finding the assignment of apps to wedges that upsets those claims the least.
nonisolated struct AppWheelPlacementMemory: Codable, Equatable, Sendable {
    /// An app's history. Angles are in radians, clockwise from 12 o'clock.
    private struct Record: Codable, Equatable {
        /// The sum of the unit vectors for each time the app was chosen, faded by age.
        var x = 0.0
        var y = 0.0
        var lastChosen: Date?
        var lastShownAngle: Double?
    }

    /// How much of an app's history survives each new choice. This is about the last 30 choices,
    /// so a deliberate change of habit is learned without one stray choice undoing anything.
    private static let retainedPerChoice = 0.97
    /// Apps that are no longer used gradually give up their claim to a spot.
    private static let halfLifeInDays = 30.0
    /// Keeps an app that has never been chosen roughly where it was last seen, but yields to any
    /// app that has been chosen.
    private static let lastShownStrength = 0.25
    /// Only separates otherwise equal layouts, which falls back on launch order.
    private static let launchOrderWeight = 0.001
    private static let maxRecords = 256

    private var records: [String: Record] = [:]

    var isEmpty: Bool { records.isEmpty }

    /// The order to lay out `keys` in: each element is the index in `keys` of the app for that
    /// wedge, starting at 12 o'clock and going clockwise. `keys` should be in a stable order, such
    /// as launch order, which decides between apps with no history.
    func arrangement(of keys: [String], at now: Date) -> [Int] {
        let count = keys.count
        guard count > 1 else { return Array(keys.indices) }

        let claims = keys.map { claim(for: $0, at: now) }
        let costs = (0..<count).map { app in
            (0..<count).map { wedge -> Double in
                let wedgeAngle = Self.angle(ofWedge: wedge, count: count)
                let launchDistance = Self.angularDistance(wedgeAngle, Self.angle(ofWedge: app, count: count))
                var cost = Self.launchOrderWeight * launchDistance * launchDistance
                if let claim = claims[app] {
                    let distance = Self.angularDistance(wedgeAngle, claim.angle)
                    cost += claim.strength * distance * distance
                }
                return cost
            }
        }

        let wedgeForApp = Self.cheapestAssignment(costs: costs)
        var appForWedge = Array(repeating: 0, count: count)
        for (app, wedge) in wedgeForApp.enumerated() {
            appForWedge[wedge] = app
        }
        return appForWedge
    }

    mutating func recordChoice(of key: String, wedge: Int, count: Int, at now: Date) {
        var record = records[key] ?? Record()
        let fade = Self.fade(of: record, at: now) * Self.retainedPerChoice
        let angle = Self.angle(ofWedge: wedge, count: count)
        record.x = record.x * fade + sin(angle)
        record.y = record.y * fade + cos(angle)
        record.lastChosen = now
        records[key] = record
    }

    /// `keys` are in wedge order.
    mutating func recordShown(_ keys: [String]) {
        for (wedge, key) in keys.enumerated() {
            records[key, default: Record()].lastShownAngle = Self.angle(ofWedge: wedge, count: keys.count)
        }
        if records.count > Self.maxRecords {
            let oldestFirst = records.sorted { ($0.value.lastChosen ?? .distantPast) < ($1.value.lastChosen ?? .distantPast) }
            for (key, _) in oldestFirst.prefix(records.count - Self.maxRecords) {
                records[key] = nil
            }
        }
    }

    /// Where an app wants to be and how strongly. The vector's length grows with how often the app
    /// was chosen and how consistently from one place, so scattered use makes for a weak claim.
    private func claim(for key: String, at now: Date) -> (angle: Double, strength: Double)? {
        guard let record = records[key] else { return nil }
        let fade = Self.fade(of: record, at: now)
        var x = record.x * fade
        var y = record.y * fade
        if let lastShownAngle = record.lastShownAngle {
            x += Self.lastShownStrength * sin(lastShownAngle)
            y += Self.lastShownStrength * cos(lastShownAngle)
        }
        let length = hypot(x, y)
        guard length > 0.0001 else { return nil }
        // The logarithm stops a heavily used app from trampling everything else for a tiny gain.
        return (atan2(x, y), log1p(length))
    }

    private static func fade(of record: Record, at now: Date) -> Double {
        guard let lastChosen = record.lastChosen else { return 1 }
        let days = max(0, now.timeIntervalSince(lastChosen)) / 86_400
        return pow(0.5, days / halfLifeInDays)
    }

    private static func angle(ofWedge wedge: Int, count: Int) -> Double {
        2 * .pi * Double(wedge) / Double(count)
    }

    private static func angularDistance(_ first: Double, _ second: Double) -> Double {
        let difference = abs(first - second).truncatingRemainder(dividingBy: 2 * .pi)
        return min(difference, 2 * .pi - difference)
    }

    /// The Hungarian algorithm: the cheapest way to give each row its own column, for a square
    /// matrix. Returns each row's column.
    private static func cheapestAssignment(costs: [[Double]]) -> [Int] {
        let size = costs.count
        var rowPotential = Array(repeating: 0.0, count: size + 1)
        var columnPotential = Array(repeating: 0.0, count: size + 1)
        // 1-based, with column 0 as a sentinel for the row currently being placed.
        var rowInColumn = Array(repeating: 0, count: size + 1)
        var previousColumn = Array(repeating: 0, count: size + 1)

        for row in 1...size {
            rowInColumn[0] = row
            var column = 0
            var slack = Array(repeating: Double.infinity, count: size + 1)
            var visited = Array(repeating: false, count: size + 1)

            repeat {
                visited[column] = true
                let currentRow = rowInColumn[column]
                var delta = Double.infinity
                var nextColumn = 0
                for candidate in 1...size where !visited[candidate] {
                    let reduced = costs[currentRow - 1][candidate - 1] - rowPotential[currentRow] - columnPotential[candidate]
                    if reduced < slack[candidate] {
                        slack[candidate] = reduced
                        previousColumn[candidate] = column
                    }
                    if slack[candidate] < delta {
                        delta = slack[candidate]
                        nextColumn = candidate
                    }
                }
                for candidate in 0...size {
                    if visited[candidate] {
                        rowPotential[rowInColumn[candidate]] += delta
                        columnPotential[candidate] -= delta
                    } else {
                        slack[candidate] -= delta
                    }
                }
                column = nextColumn
            } while rowInColumn[column] != 0

            repeat {
                let previous = previousColumn[column]
                rowInColumn[column] = rowInColumn[previous]
                column = previous
            } while column != 0
        }

        var columnForRow = Array(repeating: 0, count: size)
        for column in 1...size {
            columnForRow[rowInColumn[column] - 1] = column - 1
        }
        return columnForRow
    }
}
