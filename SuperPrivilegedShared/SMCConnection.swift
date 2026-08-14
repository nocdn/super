import Darwin
import Foundation
import IOKit

/// IOKit interface to AppleSMC.
///
/// Layout matches the AppleSMC `IOConnectCallStructMethod` parameter block used
/// by Macs Fan Control’s helper and open-source Apple Silicon controllers
/// (ThermalForge / macos-smc-fan). Reads work unprivileged; writes require root.
public final class SMCConnection: @unchecked Sendable {
    private enum Command: UInt8 {
        case readBytes = 5
        case writeBytes = 6
        case readKeyInfo = 9
    }

    private static let handleIndex: UInt32 = 2

    private struct Param {
        struct Version {
            var major: UInt8 = 0
            var minor: UInt8 = 0
            var build: UInt8 = 0
            var reserved: UInt8 = 0
            var release: UInt16 = 0
        }

        struct PLimitData {
            var version: UInt16 = 0
            var length: UInt16 = 0
            var cpuPLimit: UInt32 = 0
            var gpuPLimit: UInt32 = 0
            var memPLimit: UInt32 = 0
        }

        struct KeyInfo {
            var dataSize: UInt32 = 0
            var dataType: UInt32 = 0
            var dataAttributes: UInt8 = 0
        }

        typealias Bytes = (
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8
        )

        var key: UInt32 = 0
        var vers = Version()
        var pLimitData = PLimitData()
        var keyInfo = KeyInfo()
        var padding: UInt16 = 0
        var result: UInt8 = 0
        var status: UInt8 = 0
        var data8: UInt8 = 0
        var data32: UInt32 = 0
        var bytes: Bytes = (
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
        )
    }

    private let connection: io_connect_t

    public init?() {
        var iterator: io_iterator_t = 0
        defer { IOObjectRelease(iterator) }

        guard IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("AppleSMC"),
            &iterator
        ) == kIOReturnSuccess else {
            return nil
        }

        let service = IOIteratorNext(iterator)
        guard service != 0 else {
            return nil
        }
        defer { IOObjectRelease(service) }

        var conn: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, 0, &conn) == kIOReturnSuccess else {
            return nil
        }
        connection = conn
    }

    deinit {
        IOServiceClose(connection)
    }

    public func keyExists(_ key: String) -> Bool {
        getKeyInfo(key) != nil
    }

    public func getKeyInfo(_ key: String) -> (size: UInt32, type: String)? {
        var input = Param()
        var output = Param()
        input.key = Self.fourCharCode(key)
        input.data8 = Command.readKeyInfo.rawValue
        guard call(&input, &output) == kIOReturnSuccess, output.keyInfo.dataSize > 0 else {
            return nil
        }
        return (output.keyInfo.dataSize, Self.fourCharString(output.keyInfo.dataType))
    }

    public func readKey(_ key: String) -> (success: Bool, bytes: [UInt8], size: UInt32) {
        var input = Param()
        var output = Param()
        input.key = Self.fourCharCode(key)
        input.data8 = Command.readKeyInfo.rawValue
        guard call(&input, &output) == kIOReturnSuccess else {
            return (false, [], 0)
        }

        let dataSize = output.keyInfo.dataSize
        guard dataSize > 0 else {
            return (false, [], 0)
        }

        input.keyInfo.dataSize = dataSize
        input.data8 = Command.readBytes.rawValue
        var value = Param()
        guard call(&input, &value) == kIOReturnSuccess else {
            return (false, [], 0)
        }

        let bytes = withUnsafeBytes(of: value.bytes) { Array($0.prefix(Int(dataSize))) }
        return (true, bytes, dataSize)
    }

    public func writeKey(_ key: String, bytes: [UInt8]) -> Bool {
        var input = Param()
        var info = Param()
        input.key = Self.fourCharCode(key)
        input.data8 = Command.readKeyInfo.rawValue
        guard call(&input, &info) == kIOReturnSuccess, info.keyInfo.dataSize > 0 else {
            return false
        }

        input.data8 = Command.writeBytes.rawValue
        input.keyInfo = info.keyInfo
        input.bytes = Self.bytesTuple(bytes)
        var output = Param()
        guard call(&input, &output) == kIOReturnSuccess else {
            return false
        }
        return output.result == 0
    }

    public func readUInt8(_ key: String) -> UInt8? {
        let result = readKey(key)
        guard result.success, !result.bytes.isEmpty else {
            return nil
        }
        return result.bytes[0]
    }

    public func readFloat(_ key: String) -> Float? {
        let result = readKey(key)
        guard result.success, result.size == 4, result.bytes.count >= 4 else {
            return nil
        }
        var value: Float = 0
        memcpy(&value, result.bytes, 4)
        return value
    }

    public func writeUInt8(_ key: String, _ value: UInt8) -> Bool {
        writeKey(key, bytes: [value])
    }

    public func writeFloat(_ key: String, _ value: Float) -> Bool {
        var v = value
        let bytes = withUnsafeBytes(of: &v) { Array($0) }
        return writeKey(key, bytes: bytes)
    }

    private func call(_ input: inout Param, _ output: inout Param) -> kern_return_t {
        precondition(MemoryLayout<Param>.stride == 80, "AppleSMC param block must be 80 bytes")
        var outputSize = MemoryLayout<Param>.stride
        return IOConnectCallStructMethod(
            connection,
            Self.handleIndex,
            &input,
            MemoryLayout<Param>.stride,
            &output,
            &outputSize
        )
    }

    private static func fourCharCode(_ key: String) -> UInt32 {
        key.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    private static func fourCharString(_ code: UInt32) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF),
        ]
        return String(bytes: bytes, encoding: .ascii) ?? "????"
    }

    private static func bytesTuple(_ array: [UInt8]) -> Param.Bytes {
        var padded = array
        if padded.count < 32 {
            padded.append(contentsOf: Array(repeating: UInt8(0), count: 32 - padded.count))
        }
        if padded.count > 32 {
            padded = Array(padded.prefix(32))
        }
        return (
            padded[0], padded[1], padded[2], padded[3],
            padded[4], padded[5], padded[6], padded[7],
            padded[8], padded[9], padded[10], padded[11],
            padded[12], padded[13], padded[14], padded[15],
            padded[16], padded[17], padded[18], padded[19],
            padded[20], padded[21], padded[22], padded[23],
            padded[24], padded[25], padded[26], padded[27],
            padded[28], padded[29], padded[30], padded[31]
        )
    }
}
