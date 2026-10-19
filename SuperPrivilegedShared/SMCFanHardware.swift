import Darwin
import Foundation

public enum SMCFanProfile: Int, Equatable, Sendable {
    case lower = 1
    case maximum = 2

    public static let lowerRangeFraction: Float = 0.40
}

public enum LowerFanThermalSafetyPolicy {
    public static func allowsManualLowerSpeed(_ thermalState: ProcessInfo.ThermalState) -> Bool {
        thermalState == .nominal
    }
}

public struct SMCFanSnapshot: Sendable {
    public let index: Int
    public let actualRPM: Float
    public let targetRPM: Float
    public let minRPM: Float
    public let maxRPM: Float
    public let dutyCycle: Float?
    public let mode: UInt8

    var hasValidLimits: Bool {
        minRPM.isFinite && maxRPM.isFinite && minRPM >= 0 && maxRPM > 0 && maxRPM >= minRPM
    }

    var hasMaximumTarget: Bool {
        hasValidLimits && mode == 1 && targetRPM.isFinite
            && targetRPM <= maxRPM && maxRPM - targetRPM < 5
    }

    public var isAtSafeMaximum: Bool {
        // Tachometer readings fluctuate around the target. A target or a duty
        // value alone does not prove that the fan actually spun up.
        hasMaximumTarget && actualRPM.isFinite
            && abs(actualRPM - maxRPM) <= maxRPM * 0.05
    }

    func targetRPM(for profile: SMCFanProfile) -> Float {
        switch profile {
        case .lower:
            return minRPM + (maxRPM - minRPM) * SMCFanProfile.lowerRangeFraction
        case .maximum:
            return maxRPM
        }
    }

    func hasTarget(for profile: SMCFanProfile) -> Bool {
        guard hasValidLimits, mode == 1, targetRPM.isFinite else { return false }
        let expected = targetRPM(for: profile)
        switch profile {
        case .lower:
            // Lower mode is a floor, never a cap: retain any higher demand that
            // existed before Super took manual control.
            return targetRPM >= expected - 5 && targetRPM <= maxRPM
        case .maximum:
            return targetRPM >= minRPM && targetRPM <= maxRPM
                && abs(targetRPM - expected) < 5
        }
    }

    func isAtSafeTarget(_ profile: SMCFanProfile) -> Bool {
        if profile == .maximum { return isAtSafeMaximum }
        let expected = targetRPM
        let tolerance = min(max(25, expected * 0.08), expected * 0.5)
        return hasTarget(for: profile) && actualRPM.isFinite
            && actualRPM > 0
            && abs(actualRPM - expected) <= tolerance
    }

    func isAtSafeTarget(_ expected: Float, profile: SMCFanProfile) -> Bool {
        guard hasValidLimits, mode == 1, expected >= minRPM, expected <= maxRPM,
              targetRPM.isFinite, abs(targetRPM - expected) < 5,
              actualRPM.isFinite, actualRPM > 0 else { return false }
        let tolerance = profile == .maximum
            ? maxRPM * 0.05
            : min(max(25, expected * 0.08), expected * 0.5)
        return abs(actualRPM - expected) <= tolerance
    }
}

public struct SMCFanStatus: Sendable {
    public let fans: [SMCFanSnapshot]
    /// nil only when the diagnostic override key is confirmed absent.
    public let forceTest: UInt8?

    public init(fans: [SMCFanSnapshot], forceTest: UInt8? = nil) {
        self.fans = fans
        self.forceTest = forceTest
    }

    public var isAutomatic: Bool {
        // 0 = automatic, 3 = system control. Ftst must also be released.
        !fans.isEmpty && (forceTest == nil || forceTest == 0)
            && fans.allSatisfy { $0.mode == 0 || $0.mode == 3 }
    }

    public var isAtSafeMaximum: Bool {
        !fans.isEmpty && (forceTest == nil || forceTest == 0)
            && fans.allSatisfy(\.isAtSafeMaximum)
    }

    public func isAtSafeTarget(_ profile: SMCFanProfile) -> Bool {
        !fans.isEmpty && (forceTest == nil || forceTest == 0)
            && fans.allSatisfy { $0.isAtSafeTarget(profile) }
    }

    public var logDescription: String {
        let parts = fans.map { fan in
            var line = "fan\(fan.index) actual=\(String(format: "%.0f", fan.actualRPM)) target=\(String(format: "%.0f", fan.targetRPM)) min=\(String(format: "%.0f", fan.minRPM)) max=\(String(format: "%.0f", fan.maxRPM)) mode=\(fan.mode)"
            if let duty = fan.dutyCycle {
                line += " duty=\(String(format: "%.3f", duty))"
            }
            return line
        }
        return (parts + ["Ftst=\(forceTest.map(String.init) ?? "absent")"]).joined(separator: "; ")
    }
}

/// Direct RPM control for hardware that accepts per-fan manual mode.
/// Never writes fan limits, duty cycle, or enables the diagnostic thermal override.
public struct SMCFanHardware: Sendable {
    public static let modeWriteTimeout: TimeInterval = 10
    public static let spinUpTimeout: TimeInterval = 15
    private static let targetConfirmationTimeout: TimeInterval = 2
    private static let automaticConfirmationInterval: TimeInterval = 0.5
    public static let maxFanCount = 8

    private static let countKey = "FNum"
    private static let forceTestKey = "Ftst"

    private let smc: any SMCKeyAccess
    private let now: @Sendable () -> TimeInterval
    private let pause: @Sendable (TimeInterval) -> Void
    private let isPrivileged: @Sendable () -> Bool

    public init() throws {
        guard let connection = SMCConnection() else {
            throw MaxFanSpeedError.smcUnavailable
        }
        self.init(smc: connection)
    }

    /// Injected SMC and clock keep regression tests away from real fans and root.
    init(
        smc: any SMCKeyAccess,
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        pause: @escaping @Sendable (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
        isPrivileged: @escaping @Sendable () -> Bool = { geteuid() == 0 }
    ) {
        self.smc = smc
        self.now = now
        self.pause = pause
        self.isPrivileged = isPrivileged
    }

    public func status() throws -> SMCFanStatus {
        let count = try fanCount()
        let fans = try (0..<count).map { try fanSnapshot($0) }
        return SMCFanStatus(fans: fans, forceTest: try readForceTest())
    }

    /// Recovery depends only on control keys, even if RPM telemetry has failed.
    public func isAutomatic() throws -> Bool {
        let count = try fanCount()
        let forceTest = try readForceTest()
        guard forceTest == nil || forceTest == 0 else { return false }
        for index in 0..<count {
            let mode = try readMode(index)
            guard mode == 0 || mode == 3 else { return false }
        }
        return true
    }

    public func applySafeMaximum(
        shouldContinue: @escaping @Sendable () -> Bool = { true }
    ) throws {
        try applySafeTarget(.maximum, shouldContinue: shouldContinue)
    }

    public func applySafeLowerSpeed(
        shouldContinue: @escaping @Sendable () -> Bool = { true }
    ) throws {
        try applySafeTarget(.lower, shouldContinue: shouldContinue)
    }

    /// Release Super's maximum target before checking fresh automatic demand.
    /// Allow automatic targets to replace the old maximum before sampling demand.
    /// Physical RPM can still be coasting down; it is not a new cooling request.
    public func switchFromMaximumToLowerSpeed(
        shouldContinue: @escaping @Sendable () -> Bool = { true }
    ) throws {
        try restoreAutomatic()
        let deadline = now() + Self.targetConfirmationTimeout
        while true {
            guard shouldContinue() else {
                throw MaxFanSpeedError.stateMismatch(
                    expected: "continued safe lower fan speed",
                    actual: "safety check rejected the profile switch"
                )
            }
            let automatic = try status()
            guard automatic.isAutomatic else {
                throw MaxFanSpeedError.stateMismatch(
                    expected: "automatic control before lower-speed preflight",
                    actual: automatic.logDescription
                )
            }
            // A still-maximum target may be cached from the manual override,
            // or macOS may genuinely need maximum cooling. Give it a bounded
            // propagation window, then retain that demand rather than fail.
            if automatic.fans.allSatisfy({ $0.targetRPM < $0.maxRPM - 5 }) || now() >= deadline {
                try applySafeLowerSpeed(shouldContinue: shouldContinue)
                return
            }
            pause(0.1)
        }
    }

    private func applySafeTarget(
        _ profile: SMCFanProfile,
        shouldContinue: @escaping @Sendable () -> Bool = { true }
    ) throws {
        guard isPrivileged() else {
            throw MaxFanSpeedError.notRoot
        }

        // Validate EVERY fan before taking any fan out of automatic control.
        // Capture the validated maximum once; do not copy a second unchecked read.
        let before = try status()
        guard before.forceTest == nil || before.forceTest == 0 else {
            throw MaxFanSpeedError.stateMismatch(
                expected: "diagnostic thermal override disabled", actual: before.logDescription
            )
        }
        let modeKeys = try before.fans.map { try modeKey(for: $0.index) }
        let requestedTargets = try before.fans.map { fan -> Float in
            let floor = fan.targetRPM(for: profile)
            if profile == .lower {
                guard shouldContinue() else {
                    throw MaxFanSpeedError.stateMismatch(
                        expected: "nominal thermal state",
                        actual: "thermal safety check rejected lower fan speed"
                    )
                }
                guard fan.actualRPM <= fan.maxRPM,
                      fan.targetRPM <= fan.maxRPM else {
                    throw MaxFanSpeedError.stateMismatch(
                        expected: "fan readings within firmware limits",
                        actual: before.logDescription
                    )
                }
                // Lower is a floor, never a cap on existing cooling demand.
                // Actual RPM can lag a target reduction, especially after max
                // mode; preserve the requested target, not that transient RPM.
                return max(floor, fan.targetRPM)
            }
            return floor
        }

        do {
            for ((fan, modeKey), requestedTarget) in zip(
                zip(before.fans, modeKeys),
                requestedTargets
            ) {
                guard shouldContinue() else {
                    throw MaxFanSpeedError.stateMismatch(
                        expected: "continued safe manual fan control",
                        actual: "safety check requested automatic control"
                    )
                }
                // Set the target immediately after manual mode, with no delay
                // waiting for other fans. Hardware requiring Ftst=1 is refused.
                guard smc.writeUInt8(modeKey, 1) else {
                    throw MaxFanSpeedError.writeFailed(modeKey)
                }
                let targetKey = "F\(fan.index)Tg"
                guard smc.writeFloat(targetKey, requestedTarget) else {
                    throw MaxFanSpeedError.writeFailed(targetKey)
                }
            }

            let deadline = now() + Self.spinUpTimeout
            let targetDeadline = now() + Self.targetConfirmationTimeout
            var after = try status()
            while true {
                guard shouldContinue() else {
                    throw MaxFanSpeedError.stateMismatch(
                        expected: "continued safe manual fan control",
                        actual: "safety check requested automatic control"
                    )
                }
                guard after.fans.count == before.fans.count,
                      after.forceTest == nil || after.forceTest == 0 else {
                    throw MaxFanSpeedError.stateMismatch(expected: "unchanged fan configuration", actual: after.logDescription)
                }
                if zip(after.fans, requestedTargets).allSatisfy({ fan, target in
                    fan.isAtSafeTarget(target, profile: profile)
                }) { return }
                // AppleSMC can acknowledge writes while returning the old modes
                // and targets briefly. Allow bounded propagation before failing.
                if !zip(after.fans, requestedTargets).allSatisfy({ fan, target in
                    fan.mode == 1 && fan.targetRPM.isFinite && abs(fan.targetRPM - target) < 5
                }), now() >= targetDeadline {
                    throw MaxFanSpeedError.stateMismatch(expected: "\(profile) RPM target", actual: after.logDescription)
                }
                guard now() < deadline else { break }
                pause(0.1)
                after = try status()
            }
            throw MaxFanSpeedError.stateMismatch(expected: "\(profile) fan RPM", actual: after.logDescription)
        } catch {
            do {
                try restoreAutomatic()
            } catch let restoreError {
                throw MaxFanSpeedError.restoreFailed(
                    change: error.localizedDescription, restore: restoreError.localizedDescription
                )
            }
            throw error
        }
    }

    public func restoreAutomatic() throws {
        guard isPrivileged() else {
            throw MaxFanSpeedError.notRoot
        }

        let deadline = now() + Self.modeWriteTimeout
        var acknowledgedModes = Set<String>()
        var automaticSince: TimeInterval?
        repeat {
            // If FNum is temporarily unreadable, still release every discoverable
            // fan and Ftst. Do not let one failed sensor strand the other fan.
            let count = (try? fanCount()) ?? Self.maxFanCount
            for index in 0..<count {
                guard let key = try? modeKey(for: index) else { continue }
                let mode = smc.readUInt8(key)
                // Always issue an off command, even if cached readback still
                // says auto after a just-acknowledged manual-mode write.
                if !acknowledgedModes.contains(key) || (mode != 0 && mode != 3) {
                    if smc.writeUInt8(key, 0) {
                        acknowledgedModes.insert(key)
                    } else {
                        acknowledgedModes.remove(key)
                    }
                }
            }
            // Release a diagnostic flag left by an older version, even when
            // fan discovery failed. An unsuccessful probe is not "absent".
            if smc.keyPresence(Self.forceTestKey) != false,
               smc.readUInt8(Self.forceTestKey) != 0 {
                _ = smc.writeUInt8(Self.forceTestKey, 0)
            }
            let controlKeys = try? (0..<fanCount()).map { try modeKey(for: $0) }
            if let controlKeys, controlKeys.allSatisfy(acknowledgedModes.contains),
               (try? isAutomatic()) == true {
                if let automaticSince, now() - automaticSince >= Self.automaticConfirmationInterval {
                    return
                }
                if automaticSince == nil { automaticSince = now() }
            } else {
                automaticSince = nil
            }
            pause(0.1)
        } while now() < deadline

        throw MaxFanSpeedError.stateMismatch(
            expected: "automatic control with diagnostic override released",
            actual: (try? status().logDescription) ?? "control keys could not be confirmed"
        )
    }

    private func fanCount() throws -> Int {
        guard let count = smc.readUInt8(Self.countKey).map(Int.init) else {
            throw MaxFanSpeedError.readFailed(Self.countKey)
        }
        guard count > 0, count <= Self.maxFanCount else {
            throw MaxFanSpeedError.noFans
        }
        return count
    }

    private func fanSnapshot(_ index: Int) throws -> SMCFanSnapshot {
        func rpm(_ suffix: String) throws -> Float {
            let key = "F\(index)\(suffix)"
            guard let value = smc.readFloat(key), value >= 0 else {
                throw MaxFanSpeedError.readFailed(key)
            }
            return value
        }
        let fan = SMCFanSnapshot(
            index: index,
            actualRPM: try rpm("Ac"),
            targetRPM: try rpm("Tg"),
            minRPM: try rpm("Mn"),
            maxRPM: try rpm("Mx"),
            dutyCycle: smc.readFloat("F\(index)Dc"),
            mode: try readMode(index)
        )
        guard fan.maxRPM > 0 else {
            throw MaxFanSpeedError.missingSafeMaximum(fan: index)
        }
        guard fan.hasValidLimits else {
            throw MaxFanSpeedError.invalidLimits(fan: index, min: fan.minRPM, max: fan.maxRPM)
        }
        return fan
    }

    private func modeKey(for index: Int) throws -> String {
        for key in ["F\(index)md", "F\(index)Md"] {
            guard let exists = smc.keyPresence(key) else {
                throw MaxFanSpeedError.readFailed(key)
            }
            if exists {
                guard let info = smc.getKeyInfo(key), info.type == "ui8 ", info.size == 1 else {
                    throw MaxFanSpeedError.readFailed(key)
                }
                return key
            }
        }
        throw MaxFanSpeedError.readFailed("F\(index)Md/F\(index)md")
    }

    private func readMode(_ index: Int) throws -> UInt8 {
        let key = try modeKey(for: index)
        guard let mode = smc.readUInt8(key), [0, 1, 3].contains(mode) else {
            throw MaxFanSpeedError.readFailed(key)
        }
        return mode
    }

    private func readForceTest() throws -> UInt8? {
        guard let exists = smc.keyPresence(Self.forceTestKey) else {
            throw MaxFanSpeedError.readFailed(Self.forceTestKey)
        }
        guard exists else { return nil }
        guard let value = smc.readUInt8(Self.forceTestKey) else {
            throw MaxFanSpeedError.readFailed(Self.forceTestKey)
        }
        return value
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
    case restoreFailed(change: String, restore: String)
    case busy

    public var errorDescription: String? {
        switch self {
        case .smcUnavailable:
            return "Could not open AppleSMC."
        case .noFans:
            return "This Mac did not report a supported number of fans."
        case .notRoot:
            return "Fan speed writes require administrator access."
        case .missingSafeMaximum(let fan):
            return "Fan \(fan) has no SMC maximum RPM."
        case .invalidLimits(let fan, let min, let max):
            return "Fan \(fan) has invalid SMC limits (min \(min), max \(max))."
        case .readFailed(let key):
            return "Could not read a supported value from SMC key \(key)."
        case .writeFailed(let key):
            return "This Mac did not accept the fan control write to \(key)."
        case .stateMismatch(let expected, let actual):
            return "Fan state mismatch after change (expected \(expected); \(actual))."
        case .restoreFailed(let change, let restore):
            return "\(change) Automatic fan control could not be confirmed: \(restore) Super’s helper will keep retrying."
        case .busy:
            return "A fan speed change is already in progress."
        }
    }
}
