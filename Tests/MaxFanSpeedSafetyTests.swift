import Foundation
import IOKit

@main
private enum MaxFanSpeedSafetyTests {
    static func main() throws {
        firmwareFailuresCannotBecomeSuccessfulReads()
        malformedSMCValuesAreRejected()
        try maximumUsesEachFansLimitAndMeasuredRPM()
        try lowerSpeedUsesEachFansSafeRange()
        try maximumAndLowerSpeedSwitchInBothDirections()
        try lowerSpeedRetainsHigherAutomaticDemand()
        try lowerSpeedSwitchRetainsAutomaticDemand()
        try lowerSpeedSwitchHonorsSafetyCancellation()
        lowerSpeedRejectsThermalPressureAndStoppedFans()
        invalidPreflightDoesNotWriteToAnyFan()
        try partialFailureRestoresBothFans()
        directModeRejectionNeverEnablesDiagnosticOverride()
        maximumCannotBeProvedByDutyOrTargetAlone()
        try automaticRequiresDiagnosticReleaseAndRetriesWrites()
        try restorationSurvivesFailedTelemetryAndDiscovery()
        failedRollbackIsReported()
        writesRequirePrivilege()
        leasesExpireIndependentlyAndCannotRearmAfterRelease()
        print("18 fan safety tests passed (fake hardware only)")
    }

    private static func firmwareFailuresCannotBecomeSuccessfulReads() {
        let firmware = TestFirmware()
        let smc = firmware.connection()
        firmware.infoError = 0x85
        expect(smc.getKeyInfo("F0Md") == nil, "firmware metadata rejection must fail")
        expect(smc.keyPresence("Ftst") == nil, "an unreadable key is not an absent key")
        firmware.infoError = 0x84
        expect(smc.keyPresence("Ftst") == false, "only not-found means absent")
        firmware.infoError = 0
        firmware.readError = 0x85
        expect(smc.readUInt8("F0Md") == nil, "failed reads must not decode zero/automatic")
        firmware.readError = 0
        firmware.writeError = 0x86
        expect(!smc.writeUInt8("F0Md", 0), "IOKit success does not imply a successful SMC write")
    }

    private static func malformedSMCValuesAreRejected() {
        let firmware = TestFirmware()
        let smc = firmware.connection()
        firmware.size = 33
        expect(smc.getKeyInfo("F0Mx") == nil, "oversized payload must be rejected")
        firmware.size = 1
        firmware.replySize = 79
        expect(smc.readUInt8("F0Md") == nil, "truncated response must be rejected")
        firmware.replySize = 80
        expect(!smc.writeKey("F0Md", bytes: [0, 0]), "write size must exactly match metadata")
        expect(firmware.writeCount == 0, "invalid payload must not reach SMC")
        expect(smc.getKeyInfo("F0Md-extra") == nil, "keys must be exactly four ASCII bytes")
        firmware.size = 4
        firmware.type = "ui32"
        expect(smc.readFloat("F0Mx") == nil, "four bytes alone do not establish a Float")
        firmware.type = "flt "
        firmware.value = withUnsafeBytes(of: Float.nan) { Array($0) }
        expect(smc.readFloat("F0Mx") == nil, "NaN must not reach RPM checks or logs")
        expect(!smc.writeFloat("F0Tg", .infinity), "non-finite writes must fail")
    }

    private static func maximumUsesEachFansLimitAndMeasuredRPM() throws {
        for modeSuffix in ["Md", "md"] {
            let smc = TestFanSMC(modeSuffix: modeSuffix)
            smc.writeDelay = 0.25
            smc.setByte("Ftst", 0)
            let hardware = smc.hardware()
            try hardware.applySafeMaximum()
            try expect(try hardware.status().isAtSafeMaximum, "both fans must reach their own maximum")
            expect(smc.uptime >= smc.spinUpDelay, "success must wait for physical spin-up")
            expect(smc.writes.map(\.key) == ["F0\(modeSuffix)", "F0Tg", "F1\(modeSuffix)", "F1Tg"],
                   "only mode and RPM target writes are allowed")
            let expected: [Float] = modeSuffix == "Md" ? [5349, 5777] : [7826, 7826]
            expect(smc.readFloat("F0Tg") == expected[0] && smc.readFloat("F1Tg") == expected[1],
                   "asymmetric fan maxima must not be interchanged")
            try hardware.restoreAutomatic()
            smc.advance(1)
            try expect(try hardware.isAutomatic(), "automatic control must be confirmed")
            expect(!smc.writes.contains { $0.key.hasSuffix("Dc") || $0.key.hasSuffix("Mn") || $0.key.hasSuffix("Mx") },
                   "duty and firmware limits must never be written")
        }
    }

    private static func lowerSpeedUsesEachFansSafeRange() throws {
        let smc = TestFanSMC()
        let hardware = smc.hardware()
        try hardware.applySafeLowerSpeed()
        let firstExpected = Float(1350) + Float(5349 - 1350) * SMCFanProfile.lowerRangeFraction
        let secondExpected = Float(1458) + Float(5777 - 1458) * SMCFanProfile.lowerRangeFraction
        expect(abs((smc.readFloat("F0Tg") ?? 0) - firstExpected) < 1,
               "lower mode must use fan 0's validated range")
        expect(abs((smc.readFloat("F1Tg") ?? 0) - secondExpected) < 1,
               "lower mode must use fan 1's validated range")
        try expect(try hardware.status().isAtSafeTarget(.lower),
                   "both fans must physically reach the lower target")
        expect(!smc.writes.contains { $0.key.hasSuffix("Dc") || $0.key.hasSuffix("Mn") || $0.key.hasSuffix("Mx") },
               "lower mode must only write manual mode and target RPM")
        try hardware.restoreAutomatic()

        let alreadyHot = TestFanSMC()
        alreadyHot.setFloat("F0Ac", 4500)
        alreadyHot.setFloat("F0Tg", 4400)
        alreadyHot.setFloat("F1Ac", 4700)
        alreadyHot.setFloat("F1Tg", 4600)
        try alreadyHot.hardware().applySafeLowerSpeed()
        expect(alreadyHot.readFloat("F0Tg") == 4400 && alreadyHot.readFloat("F1Tg") == 4600,
               "lower mode must retain each fan's higher automatic cooling target")

        let thermalChange = TestFanSMC()
        thermalChange.onPause = { smc in
            if smc.uptime >= 0.1 { smc.lowerModeMayContinue = false }
        }
        expectFailure {
            try thermalChange.hardware().applySafeLowerSpeed {
                thermalChange.lowerModeMayContinue
            }
        }
        expect((try? thermalChange.hardware().isAutomatic()) == true,
               "thermal-state changes during spin-up must restore automatic control")
    }

    private static func lowerSpeedRejectsThermalPressureAndStoppedFans() {
        expect(LowerFanThermalSafetyPolicy.allowsManualLowerSpeed(.nominal),
               "nominal thermal state may use lower manual fans")
        expect(!LowerFanThermalSafetyPolicy.allowsManualLowerSpeed(.fair),
               "fair thermal pressure must return control to macOS")
        expect(!LowerFanThermalSafetyPolicy.allowsManualLowerSpeed(.serious),
               "serious thermal pressure must return control to macOS")
        expect(!LowerFanThermalSafetyPolicy.allowsManualLowerSpeed(.critical),
               "critical thermal pressure must return control to macOS")

        let stopped = TestFanSMC()
        stopped.followsTarget = false
        stopped.setFloat("F0Mn", 0)
        stopped.setFloat("F0Mx", 100)
        stopped.setFloat("F1Mn", 0)
        stopped.setFloat("F1Mx", 100)
        expectFailure { try stopped.hardware().applySafeLowerSpeed() }
        expect((try? stopped.hardware().isAutomatic()) == true,
               "a stopped lower-speed fan must be released to automatic control")
    }

    private static func maximumAndLowerSpeedSwitchInBothDirections() throws {
        for suffix in ["Md", "md"] {
            let smc = TestFanSMC(modeSuffix: suffix)
            let hardware = smc.hardware()
            try hardware.applySafeMaximum()
            let switchStarted = smc.uptime
            let writesBeforeSwitch = smc.writes.count
            smc.onPause = { smc in
                // Automatic cooling takes time to replace the old maximum
                // target and coast down. Never lower a still-manual target.
                for index in 0..<2 where smc.readUInt8("F\(index)\(suffix)") == 0 {
                    if smc.uptime - switchStarted >= 1.2 {
                        smc.setFloat("F\(index)Ac", 0)
                        smc.setFloat("F\(index)Tg", 0)
                    }
                }
            }
            try hardware.switchFromMaximumToLowerSpeed()
            expect(smc.uptime - switchStarted >= 1.2,
                   "the switch must wait for automatic demand and actual RPM to settle")
            let switchWrites = Array(smc.writes.dropFirst(writesBeforeSwitch))
            expect(switchWrites.prefix(2).map(\.key) == ["F0\(suffix)", "F1\(suffix)"]
                   && switchWrites.prefix(2).allSatisfy { $0.bytes == [0] },
                   "both fans must be released before applying the new lower profile")
            let status = try hardware.status()
            for fan in status.fans {
                expect(abs(fan.targetRPM - fan.targetRPM(for: .lower)) < 1,
                       "switching must command the lower floor rather than retain maximum RPM")
            }
            expect(status.isAtSafeTarget(.lower), "lower speed must physically be reached")
            try hardware.applySafeMaximum()
            try expect(try hardware.status().isAtSafeMaximum,
                       "switching back to maximum must work directly from lower mode")
        }
    }

    private static func lowerSpeedRetainsHigherAutomaticDemand() throws {
        let smc = TestFanSMC(modeSuffix: "md")
        // Exact readings from the reported failure on the M5 Pro. A nominal
        // thermal state can still have automatic demand above the lower floor.
        smc.setByte("F0md", 0)
        smc.setByte("F1md", 0)
        smc.setFloat("F0Ac", 4555)
        smc.setFloat("F0Tg", 4545)
        smc.setFloat("F1Ac", 4905)
        smc.setFloat("F1Tg", 4908)
        let hardware = smc.hardware()
        try hardware.applySafeLowerSpeed()
        expect(smc.readFloat("F0Tg") == 4545 && smc.readFloat("F1Tg") == 4908,
               "enabling lower mode must preserve the higher per-fan cooling demand")
        try expect(try hardware.status().isAtSafeTarget(.lower),
                   "the reported readings must enable lower mode without a mismatch error")

        let invalid = TestFanSMC()
        invalid.setFloat("F0Tg", 6000)
        expectFailure { try invalid.hardware().applySafeLowerSpeed() }
        expect(invalid.writes.isEmpty, "out-of-range targets must still be rejected before writing")
    }

    private static func lowerSpeedSwitchRetainsAutomaticDemand() throws {
        for demandFraction: Float in [0, 0.7, 1] {
            let smc = TestFanSMC()
            let hardware = smc.hardware()
            try hardware.applySafeMaximum()
            let writesBeforeSwitch = smc.writes.count
            let switchStarted = smc.uptime
            smc.onPause = { smc in
                for index in 0..<2 where smc.readUInt8("F\(index)Md") == 0 {
                    let maximum = smc.readFloat("F\(index)Mx")!
                    smc.setFloat("F\(index)Ac", demandFraction == 1 ? 0 : maximum)
                    smc.setFloat("F\(index)Tg", maximum * demandFraction)
                }
            }
            try hardware.switchFromMaximumToLowerSpeed()
            let status = try hardware.status()
            expect(status.isAtSafeTarget(.lower), "a valid mode switch must not fail on higher demand or coasting RPM")
            for fan in status.fans {
                let expected = max(fan.targetRPM(for: .lower), fan.maxRPM * demandFraction)
                expect(abs(fan.targetRPM - expected) < 1,
                       "keep genuine cooling demand, but do not pin lower mode to transient maximum RPM")
            }
            expect(smc.writes.dropFirst(writesBeforeSwitch).contains { $0.bytes == [1] },
                   "the selected lower profile must actually be applied")
            expect(smc.uptime - switchStarted < SMCFanHardware.spinUpTimeout,
                   "a maximum cooling request must not cause the old 15-second timeout")
        }
    }

    private static func lowerSpeedSwitchHonorsSafetyCancellation() throws {
        let smc = TestFanSMC()
        let hardware = smc.hardware()
        try hardware.applySafeMaximum()
        let writesBeforeSwitch = smc.writes.count
        smc.onPause = { smc in smc.lowerModeMayContinue = false }
        expectFailure {
            try hardware.switchFromMaximumToLowerSpeed { smc.lowerModeMayContinue }
        }
        try expect(try hardware.isAutomatic(), "cancelling a switch must retain automatic cooling")
        expect(!smc.writes.dropFirst(writesBeforeSwitch).contains { $0.bytes == [1] },
               "thermal or sleep cancellation must prevent the new manual mode")
    }

    private static func invalidPreflightDoesNotWriteToAnyFan() {
        for fault in 0..<3 {
            let smc = TestFanSMC()
            switch fault {
            case 0: smc.values.removeValue(forKey: "F1Mx")
            case 1: smc.setFloat("F1Mx", .nan)
            default: smc.values["F1Tg"]?.type = "ui32"
            }
            expectFailure { try smc.hardware().applySafeMaximum() }
            expect(smc.writes.isEmpty, "a bad second fan must be discovered before touching the first")
        }
        expect(!SMCFanStatus(fans: []).isAutomatic && !SMCFanStatus(fans: []).isAtSafeMaximum,
               "an empty status must never count as success")
    }

    private static func partialFailureRestoresBothFans() throws {
        let smc = TestFanSMC()
        smc.writeDelay = 0.25
        smc.failedWrites["F1Tg"] = 1
        expectFailure { try smc.hardware().applySafeMaximum() }
        // Old cached auto readings must not hide manual commands still in flight.
        smc.advance(1)
        try expect(try smc.hardware().isAutomatic(), "a rejected second target must release both fans")
        expect(smc.writes.contains { $0.key == "F0Md" && $0.bytes == [0] }, "first fan must be rolled back")
        expect(smc.writes.contains { $0.key == "F1Md" && $0.bytes == [0] }, "second fan must be rolled back")
    }

    private static func directModeRejectionNeverEnablesDiagnosticOverride() {
        let smc = TestFanSMC()
        smc.setByte("Ftst", 0)
        smc.failedWrites["F0Md"] = 1
        expectFailure { try smc.hardware().applySafeMaximum() }
        expect(!smc.writes.contains { $0.key == "Ftst" }, "do not unlock diagnostic thermal mode")
    }

    private static func maximumCannotBeProvedByDutyOrTargetAlone() {
        let stopped = TestFanSMC()
        stopped.followsTarget = false
        stopped.setFloat("F0Dc", 1)
        stopped.setFloat("F1Dc", 1)
        expectFailure { try stopped.hardware().applySafeMaximum() }
        expect(stopped.uptime >= SMCFanHardware.spinUpTimeout, "stalled fans must exhaust bounded spin-up time")
        expect((try? stopped.hardware().isAutomatic()) == true, "stalled fans must be released")

        let ignored = TestFanSMC(modeSuffix: "md")
        ignored.ignoredWrites.insert("F0Tg")
        ignored.setFloat("F0Dc", 1)
        expectFailure { try ignored.hardware().applySafeMaximum() }
        expect((try? ignored.hardware().isAutomatic()) == true, "100% duty must not mask an ignored RPM target")
    }

    private static func automaticRequiresDiagnosticReleaseAndRetriesWrites() throws {
        let smc = TestFanSMC()
        smc.setByte("F0Md", 1)
        smc.setByte("Ftst", 1)
        smc.failedWrites["F0Md"] = 1
        smc.ignoredWrites.insert("Ftst")
        expectFailure { try smc.hardware().restoreAutomatic() }
        try expect(!(try smc.hardware().isAutomatic()), "auto fan modes do not prove diagnostic release")
        expect(smc.readUInt8("F0Md") == 0, "a transient auto write failure must be retried")
        smc.ignoredWrites.remove("Ftst")
        try smc.hardware().restoreAutomatic()
        try expect(try smc.hardware().isAutomatic(), "confirmed Ftst=0 completes restoration")
    }

    private static func restorationSurvivesFailedTelemetryAndDiscovery() throws {
        let smc = TestFanSMC()
        smc.setByte("F0Md", 1)
        smc.setByte("F1Md", 1)
        smc.setByte("Ftst", 1)
        smc.unreadable = ["FNum", "F0Mx", "F1Ac"]
        smc.onPause = { $0.unreadable.remove("FNum") }
        try smc.hardware().restoreAutomatic()
        try expect(try smc.hardware().isAutomatic(), "recovery must not require RPM telemetry")
        expect(smc.writes.prefix(3).map(\.key) == ["F0Md", "F1Md", "Ftst"],
               "release discoverable controls before FNum becomes readable again")
        smc.unknownPresence.insert("Ftst")
        expectFailure { _ = try smc.hardware().isAutomatic() }
    }

    private static func failedRollbackIsReported() {
        let smc = TestFanSMC()
        smc.failedWrites["F1Tg"] = 1
        smc.rejectAutomatic.insert("F0Md")
        do {
            try smc.hardware().applySafeMaximum()
            fatalError("expected rollback failure")
        } catch MaxFanSpeedError.restoreFailed {
            expect(smc.readUInt8("F1Md") == 0, "a stuck first fan must not prevent restoring the second")
        } catch {
            fatalError("rollback failure was hidden: \(error)")
        }
    }

    private static func writesRequirePrivilege() {
        let smc = TestFanSMC()
        let hardware = SMCFanHardware(smc: smc, isPrivileged: { false })
        expectFailure { try hardware.applySafeMaximum() }
        expectFailure { try hardware.restoreAutomatic() }
        expect(smc.writes.isEmpty, "unprivileged callers cannot change fan state")
    }

    private static func leasesExpireIndependentlyAndCannotRearmAfterRelease() {
        var fans = PrivilegedHoldLease()
        var sleep = PrivilegedHoldLease()
        fans.acquire(at: 0)
        sleep.acquire(at: 0)
        fans.heartbeat(requested: false, at: 5)
        sleep.heartbeat(requested: true, at: 5)
        expect(!fans.isHeld && fans.needsRestore && sleep.isHeld, "No Sleep activity must not retain a released fan hold")
        fans.heartbeat(requested: true, at: 6)
        fans.resumeAfterSleep(at: 7)
        expect(!fans.isHeld && fans.needsRestore, "late heartbeats or wake must not cancel pending recovery")
        fans.didRestore()
        fans.acquire(at: 10)
        fans.expire(at: 25, timeout: 15)
        expect(!fans.isHeld && fans.needsRestore, "a dead app must lose its fan lease")
        fans.acquire(at: 30)
        fans.didRestore() // The sleep handler restores hardware but preserves intent.
        expect(fans.isHeld, "sleep-time automatic restoration must preserve a live requested hold")
        fans.resumeAfterSleep(at: 1000)
        fans.expire(at: 1014, timeout: 15)
        expect(fans.isHeld, "a live hold has a bounded wake grace period")
        fans.expire(at: 1015, timeout: 15)
        expect(fans.needsRestore, "wake grace must also expire without the app")
    }

    private static func expect(_ value: @autoclosure () throws -> Bool, _ message: String) rethrows {
        if try !value() { fatalError(message) }
    }

    private static func expectFailure(_ work: () throws -> Void) {
        do { try work() } catch { return }
        fatalError("expected the operation to fail")
    }
}

/// Scripted wire responses exercise the real decoder, without IOServiceOpen.
private final class TestFirmware: @unchecked Sendable {
    var infoError: UInt8 = 0
    var readError: UInt8 = 0
    var writeError: UInt8 = 0
    var size: UInt32 = 1
    var type = "ui8 "
    var value: [UInt8] = [0]
    var replySize = 80
    var writeCount = 0

    func connection() -> SMCConnection {
        SMCConnection { input, output, outputSize in
            outputSize = self.replySize
            output.keyInfo.dataSize = self.size
            output.keyInfo.dataType = self.type.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
            switch input.data8 {
            case 9: output.result = self.infoError
            case 5:
                output.result = self.readError
                withUnsafeMutableBytes(of: &output.bytes) { $0.copyBytes(from: self.value) }
            case 6:
                self.writeCount += 1
                output.result = self.writeError
            default: fatalError("unexpected SMC command")
            }
            return kIOReturnSuccess
        }
    }
}

/// Models two different fan limits and delayed tachometer response. All state is
/// confined to this synchronous test runner; it cannot access the real hardware.
private final class TestFanSMC: SMCKeyAccess, @unchecked Sendable {
    struct Value { var type: String; var bytes: [UInt8] }
    struct Write { let key: String; let bytes: [UInt8] }
    var values: [String: Value] = [:]
    var writes: [Write] = []
    var failedWrites: [String: Int] = [:]
    var ignoredWrites: Set<String> = []
    var rejectAutomatic: Set<String> = []
    var unreadable: Set<String> = []
    var unknownPresence: Set<String> = []
    var followsTarget = true
    var writeDelay: TimeInterval = 0
    private var pendingWrites: [(key: String, bytes: [UInt8], at: TimeInterval)] = []
    var uptime: TimeInterval = 0
    let spinUpDelay: TimeInterval = 0.3
    var onPause: ((TestFanSMC) -> Void)?
    var lowerModeMayContinue = true
    let modeSuffix: String

    init(modeSuffix: String = "Md") {
        self.modeSuffix = modeSuffix
        setByte("FNum", 2)
        for index in 0..<2 {
            setByte("F\(index)\(modeSuffix)", 3)
            setFloat("F\(index)Ac", 0)
            setFloat("F\(index)Tg", 0)
            // Uppercase: locally observed M2 Pro 16-inch. Lowercase: M5 Pro
            // 14-inch key data from github.com/ProducerGuy/ThermalForge/issues/26.
            setFloat("F\(index)Mn", modeSuffix == "md" ? 2317 : (index == 0 ? 1350 : 1458))
            setFloat("F\(index)Mx", modeSuffix == "md" ? 7826 : (index == 0 ? 5349 : 5777))
        }
    }

    func setByte(_ key: String, _ value: UInt8) { values[key] = Value(type: "ui8 ", bytes: [value]) }
    func setFloat(_ key: String, _ value: Float) {
        values[key] = Value(type: "flt ", bytes: withUnsafeBytes(of: value) { Array($0) })
    }
    func keyPresence(_ key: String) -> Bool? { unknownPresence.contains(key) ? nil : values[key] != nil }
    func getKeyInfo(_ key: String) -> (size: UInt32, type: String)? {
        values[key].map { (UInt32($0.bytes.count), $0.type) }
    }
    func readKey(_ key: String) -> (success: Bool, bytes: [UInt8], size: UInt32) {
        guard !unreadable.contains(key), let value = values[key] else { return (false, [], 0) }
        return (true, value.bytes, UInt32(value.bytes.count))
    }
    func writeKey(_ key: String, bytes: [UInt8]) -> Bool {
        writes.append(Write(key: key, bytes: bytes))
        if rejectAutomatic.contains(key) && bytes == [0] { return false }
        if let remaining = failedWrites[key], remaining > 0 {
            failedWrites[key] = remaining - 1
            return false
        }
        guard values[key] != nil else { return false }
        if !ignoredWrites.contains(key) {
            if writeDelay > 0 {
                pendingWrites.append((key, bytes, uptime + writeDelay))
            } else {
                values[key]?.bytes = bytes
            }
        }
        return true
    }
    func advance(_ interval: TimeInterval) {
        uptime += interval
        while let write = pendingWrites.first, write.at <= uptime {
            values[write.key]?.bytes = write.bytes
            pendingWrites.removeFirst()
        }
        onPause?(self)
        if followsTarget && uptime >= spinUpDelay {
            for index in 0..<2 where readUInt8("F\(index)\(modeSuffix)") == 1 {
                setFloat("F\(index)Ac", readFloat("F\(index)Tg") ?? 0)
            }
        }
    }
    func hardware() -> SMCFanHardware {
        SMCFanHardware(smc: self, now: { self.uptime }, pause: { interval in
            self.advance(interval)
        }, isPrivileged: { true })
    }
}
