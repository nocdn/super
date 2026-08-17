import Darwin
import Foundation

public struct SMCFanSnapshot: Sendable {
    public let index: Int
    public let actualRPM: Float
    public let targetRPM: Float
    public let minRPM: Float
    public let maxRPM: Float
    public let dutyCycle: Float?
    public let mode: UInt8

    public var isAtSafeMaximum: Bool {
        guard maxRPM > 0, mode == 1 else {
            return false
        }
        if abs(targetRPM - maxRPM) < 5 {
            return true
        }
        // M5 may ignore F{n}Tg and honor duty cycle instead (0...1).
        if let dutyCycle, dutyCycle >= 0.98 {
            return true
        }
        return false
    }
}

public struct SMCFanStatus: Sendable {
    public let fans: [SMCFanSnapshot]

    public init(fans: [SMCFanSnapshot]) {
        self.fans = fans
    }

    public var isAutomatic: Bool {
        // 0 = auto command, 3 = system/thermalmonitord.
        fans.allSatisfy { $0.mode == 0 || $0.mode == 3 }
    }

    public var isAtSafeMaximum: Bool {
        fans.allSatisfy(\.isAtSafeMaximum)
    }

    public var logDescription: String {
        let parts = fans.map { fan in
            var line = "fan\(fan.index) actual=\(Int(fan.actualRPM)) target=\(Int(fan.targetRPM)) min=\(Int(fan.minRPM)) max=\(Int(fan.maxRPM)) mode=\(fan.mode)"
            if let duty = fan.dutyCycle {
                line += " duty=\(String(format: "%.3f", duty))"
            }
            return line
        }
        return parts.joined(separator: "; ")
    }
}

/// Direct SMC fan operations. Writes must run as root.
public struct SMCFanHardware: Sendable {
    public static let modeWriteTimeout: TimeInterval = 10
    public static let maxFanCount = 8

    private static let countKey = "FNum"
    private static let forceTestKey = "Ftst"
    private static let modeUpper = "F%dMd"
    private static let modeLower = "F%dmd"
    private static let actual = "F%dAc"
    private static let target = "F%dTg"
    private static let minimum = "F%dMn"
    private static let maximum = "F%dMx"
    private static let dutyCycle = "F%dDc"

    private let smc: SMCConnection
    private let hasForceTest: Bool

    public init() throws {
        guard let connection = SMCConnection() else {
            throw MaxFanSpeedError.smcUnavailable
        }
        smc = connection
        hasForceTest = connection.keyExists(Self.forceTestKey)
    }

    public func status() throws -> SMCFanStatus {
        let count = try fanCount()
        let fans = try (0..<count).map { try fanSnapshot($0) }
        return SMCFanStatus(fans: fans)
    }

    public func applySafeMaximum() throws {
        guard geteuid() == 0 else {
            throw MaxFanSpeedError.notRoot
        }

        do {
            let count = try fanCount()
            try unlockFans(count: count)
            Thread.sleep(forTimeInterval: 0.25)

            for index in 0..<count {
                try writeSafeMaximum(for: index)
            }

            let after = try status()
            guard after.isAtSafeMaximum else {
                throw MaxFanSpeedError.stateMismatch(expected: "safe-maximum", actual: after.logDescription)
            }
        } catch {
            // A partial manual-mode transition is less safe than returning to firmware control.
            try? restoreAutomatic()
            throw error
        }
    }

    public func restoreAutomatic() throws {
        guard geteuid() == 0 else {
            throw MaxFanSpeedError.notRoot
        }

        let count = try fanCount()
        var firstWriteFailure: String?
        for index in 0..<count {
            let modeKey = modeKey(for: index)
            if !smc.writeUInt8(modeKey, 0), firstWriteFailure == nil {
                firstWriteFailure = modeKey
            }
        }
        if hasForceTest {
            if !smc.writeUInt8(Self.forceTestKey, 0), firstWriteFailure == nil {
                firstWriteFailure = Self.forceTestKey
            }
        }

        // thermalmonitord releases mode 1 asynchronously after Ftst is cleared.
        let deadline = ProcessInfo.processInfo.systemUptime + Self.modeWriteTimeout
        var lastStatus: SMCFanStatus?
        while ProcessInfo.processInfo.systemUptime < deadline {
            if let current = try? status() {
                lastStatus = current
                if current.isAutomatic {
                    return
                }
            }
            Thread.sleep(forTimeInterval: 0.1)
        }

        if let lastStatus {
            throw MaxFanSpeedError.stateMismatch(expected: "automatic", actual: lastStatus.logDescription)
        }
        if let firstWriteFailure {
            throw MaxFanSpeedError.writeFailed(firstWriteFailure)
        }
        throw MaxFanSpeedError.readFailed("fan status")
    }

    private func fanCount() throws -> Int {
        guard let count = smc.readUInt8(Self.countKey).map(Int.init),
              count > 0, count <= Self.maxFanCount else {
            throw MaxFanSpeedError.noFans
        }
        return count
    }

    private func fanSnapshot(_ index: Int) throws -> SMCFanSnapshot {
        guard let maxRPM = smc.readFloat(Self.key(Self.maximum, fan: index)) else {
            throw MaxFanSpeedError.readFailed(Self.key(Self.maximum, fan: index))
        }
        return SMCFanSnapshot(
            index: index,
            actualRPM: smc.readFloat(Self.key(Self.actual, fan: index)) ?? 0,
            targetRPM: smc.readFloat(Self.key(Self.target, fan: index)) ?? 0,
            minRPM: smc.readFloat(Self.key(Self.minimum, fan: index)) ?? 0,
            maxRPM: maxRPM,
            dutyCycle: smc.readFloat(Self.key(Self.dutyCycle, fan: index)),
            mode: try readMode(index)
        )
    }

    private func writeSafeMaximum(for index: Int) throws {
        let fan = try fanSnapshot(index)
        guard fan.maxRPM > 0 else {
            throw MaxFanSpeedError.missingSafeMaximum(fan: index)
        }
        guard fan.maxRPM >= fan.minRPM else {
            throw MaxFanSpeedError.invalidLimits(fan: index, min: fan.minRPM, max: fan.maxRPM)
        }

        let maxKey = Self.key(Self.maximum, fan: index)
        let targetKey = Self.key(Self.target, fan: index)
        let dutyKey = Self.key(Self.dutyCycle, fan: index)
        let maxBytes = smc.readKey(maxKey)

        var accepted = false
        for _ in 0..<30 {
            if maxBytes.success {
                _ = smc.writeKey(targetKey, bytes: maxBytes.bytes)
            } else {
                _ = smc.writeFloat(targetKey, fan.maxRPM)
            }
            if smc.keyExists(dutyKey) {
                _ = smc.writeFloat(dutyKey, 1.0)
            }
            Thread.sleep(forTimeInterval: 0.08)
            if try fanSnapshot(index).isAtSafeMaximum {
                accepted = true
                break
            }
        }

        if !accepted {
            throw MaxFanSpeedError.stateMismatch(
                expected: "safe-maximum",
                actual: (try? fanSnapshot(index)).map {
                    "fan\($0.index) target=\(Int($0.targetRPM)) max=\(Int($0.maxRPM)) duty=\($0.dutyCycle.map { String(format: "%.3f", $0) } ?? "none") mode=\($0.mode)"
                } ?? "unread"
            )
        }
    }

    private func modeKey(for index: Int) -> String {
        let lower = Self.key(Self.modeLower, fan: index)
        if smc.keyExists(lower) {
            return lower
        }
        return Self.key(Self.modeUpper, fan: index)
    }

    private func readMode(_ index: Int) throws -> UInt8 {
        let key = modeKey(for: index)
        guard let mode = smc.readUInt8(key) else {
            throw MaxFanSpeedError.readFailed(key)
        }
        return mode
    }

    private func unlockFans(count: Int) throws {
        let modeKeys = (0..<count).map(modeKey(for:))
        // Macs Fan Control writes each per-fan mode before publishing the global
        // manual-mode flag. Retry the modes afterward for Macs that yield late.
        for modeKey in modeKeys {
            _ = smc.writeUInt8(modeKey, 1)
        }
        if hasForceTest {
            guard smc.writeUInt8(Self.forceTestKey, 1) else {
                throw MaxFanSpeedError.writeFailed(Self.forceTestKey)
            }
            Thread.sleep(forTimeInterval: 0.5)
        }

        let deadline = ProcessInfo.processInfo.systemUptime + Self.modeWriteTimeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            var allManual = true
            for modeKey in modeKeys where smc.readUInt8(modeKey) != 1 {
                allManual = false
                _ = smc.writeUInt8(modeKey, 1)
            }
            if allManual {
                return
            }
            Thread.sleep(forTimeInterval: 0.1)
        }

        for modeKey in modeKeys {
            if smc.readUInt8(modeKey) != 1 {
                throw MaxFanSpeedError.writeFailed(modeKey)
            }
        }
    }

    private static func key(_ template: String, fan: Int) -> String {
        String(format: template, fan)
    }
}

public enum MaxFanSpeedError: LocalizedError, Sendable {
    case smcUnavailable
    case noFans
    case notRoot
    case missingSafeMaximum(fan: Int)
    case invalidLimits(fan: Int, min: Float, max: Float)
    case readFailed(String)
    case writeFailed(String)
    case stateMismatch(expected: String, actual: String)
    case busy

    public var errorDescription: String? {
        switch self {
        case .smcUnavailable:
            return "Could not open AppleSMC."
        case .noFans:
            return "This Mac did not report any fans."
        case .notRoot:
            return "Fan speed writes require administrator access."
        case .missingSafeMaximum(let fan):
            return "Fan \(fan) has no SMC maximum RPM."
        case .invalidLimits(let fan, let min, let max):
            return "Fan \(fan) has invalid SMC limits (min \(Int(min)), max \(Int(max)))."
        case .readFailed(let key):
            return "Could not read SMC key \(key)."
        case .writeFailed(let key):
            return "Could not write SMC key \(key)."
        case .stateMismatch(let expected, let actual):
            return "Fan state mismatch after change (expected \(expected); \(actual))."
        case .busy:
            return "A fan speed change is already in progress."
        }
    }
}
