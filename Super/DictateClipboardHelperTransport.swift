import AppKit
import Darwin
import Foundation

nonisolated enum DictateClipboardWireLimit {
    static let messageBytes = 48 * 1_024 * 1_024
}

nonisolated struct DictateClipboardHelperRequest: Codable, Sendable, Equatable {
    enum Operation: String, Codable, Equatable, Sendable {
        case capture
        case restore
    }

    let operation: Operation
    let pasteboardName: String
    let expectedChangeCount: Int
    let snapshot: DictateClipboardSnapshot?
    let restoreNonce: String?

    static func capture(
        pasteboardName: String,
        expectedChangeCount: Int
    ) -> Self {
        Self(
            operation: .capture,
            pasteboardName: pasteboardName,
            expectedChangeCount: expectedChangeCount,
            snapshot: nil,
            restoreNonce: nil
        )
    }

    static func restore(
        _ snapshot: DictateClipboardSnapshot,
        pasteboardName: String,
        expectedChangeCount: Int,
        restoreNonce: String = UUID().uuidString
    ) -> Self {
        Self(
            operation: .restore,
            pasteboardName: pasteboardName,
            expectedChangeCount: expectedChangeCount,
            snapshot: snapshot,
            restoreNonce: restoreNonce
        )
    }
}

nonisolated enum DictateClipboardHelperFailure: String, Codable, Sendable {
    case clipboardChanged
    case clipboardTooLarge
    case clipboardReadFailed
    case clipboardRestoreFailed
    case cancelled
    case invalidRequest
    case unauthorized

    var error: Error {
        switch self {
        case .clipboardChanged:
            DictateTextInserterError.clipboardChangedDuringCapture
        case .clipboardTooLarge:
            DictateTextInserterError.clipboardTooLarge
        case .clipboardReadFailed:
            DictateTextInserterError.clipboardReadFailed
        case .clipboardRestoreFailed:
            DictateTextInserterError.clipboardRestoreFailed
        case .cancelled:
            CancellationError()
        case .invalidRequest:
            DictateTextInserterError.clipboardHelperPreMutationFailed
        case .unauthorized:
            DictateTextInserterError.clipboardHelperUnauthorized
        }
    }

    static func encode(_ error: Error) -> Self {
        if error is CancellationError {
            return .cancelled
        }
        guard let error = error as? DictateTextInserterError else {
            return .invalidRequest
        }
        switch error {
        case .clipboardChangedDuringCapture:
            return .clipboardChanged
        case .clipboardTooLarge, .clipboardHelperMessageTooLarge:
            return .clipboardTooLarge
        case .clipboardReadFailed:
            return .clipboardReadFailed
        case .clipboardRestoreFailed, .clipboardRecoveryFailed:
            return .clipboardRestoreFailed
        case .clipboardHelperUnauthorized:
            return .unauthorized
        default:
            return .invalidRequest
        }
    }
}

nonisolated struct DictateClipboardHelperResponse: Codable, Sendable, Equatable {
    let snapshot: DictateClipboardSnapshot?
    let restoreResult: DictateClipboardRestoreResult?
    let failure: DictateClipboardHelperFailure?

    static func captured(_ snapshot: DictateClipboardSnapshot) -> Self {
        Self(snapshot: snapshot, restoreResult: nil, failure: nil)
    }

    static func restored(_ result: DictateClipboardRestoreResult) -> Self {
        Self(snapshot: nil, restoreResult: result, failure: nil)
    }

    static func failed(_ failure: DictateClipboardHelperFailure) -> Self {
        Self(snapshot: nil, restoreResult: nil, failure: failure)
    }
}

nonisolated protocol DictateClipboardHelperCoding: Sendable {
    var maximumRequestBytes: Int { get }
    var maximumResponseBytes: Int { get }
    func encode(_ request: DictateClipboardHelperRequest) throws -> Data
    func decodeRequest(_ data: Data) throws -> DictateClipboardHelperRequest
    func encode(_ response: DictateClipboardHelperResponse) throws -> Data
    func decodeResponse(_ data: Data) throws -> DictateClipboardHelperResponse
}

nonisolated struct DictateClipboardJSONCodec: DictateClipboardHelperCoding {
    let maximumRequestBytes: Int
    let maximumResponseBytes: Int

    init(
        maximumRequestBytes: Int = DictateClipboardWireLimit.messageBytes,
        maximumResponseBytes: Int = DictateClipboardWireLimit.messageBytes
    ) {
        self.maximumRequestBytes = max(1, maximumRequestBytes)
        self.maximumResponseBytes = max(1, maximumResponseBytes)
    }

    func encode(_ request: DictateClipboardHelperRequest) throws -> Data {
        try validateEstimatedWireSize(
            snapshot: request.snapshot,
            additionalBytes: request.pasteboardName.utf8.count
                + (request.restoreNonce?.utf8.count ?? 0),
            maximumBytes: maximumRequestBytes
        )
        return try encode(request, maximumBytes: maximumRequestBytes)
    }

    func decodeRequest(_ data: Data) throws -> DictateClipboardHelperRequest {
        try decode(
            DictateClipboardHelperRequest.self,
            from: data,
            maximumBytes: maximumRequestBytes
        )
    }

    func encode(_ response: DictateClipboardHelperResponse) throws -> Data {
        try validateEstimatedWireSize(
            snapshot: response.snapshot,
            additionalBytes: 0,
            maximumBytes: maximumResponseBytes
        )
        return try encode(response, maximumBytes: maximumResponseBytes)
    }

    func decodeResponse(_ data: Data) throws -> DictateClipboardHelperResponse {
        try decode(
            DictateClipboardHelperResponse.self,
            from: data,
            maximumBytes: maximumResponseBytes
        )
    }

    private func encode<Value: Encodable>(
        _ value: Value,
        maximumBytes: Int
    ) throws -> Data {
        let data: Data
        do {
            data = try JSONEncoder().encode(value)
        } catch {
            throw DictateTextInserterError.clipboardHelperProtocolFailed
        }
        guard data.count <= maximumBytes else {
            throw DictateTextInserterError.clipboardHelperMessageTooLarge
        }
        return data
    }

    private func decode<Value: Decodable>(
        _ type: Value.Type,
        from data: Data,
        maximumBytes: Int
    ) throws -> Value {
        guard !data.isEmpty, data.count <= maximumBytes else {
            throw DictateTextInserterError.clipboardHelperMessageTooLarge
        }
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw DictateTextInserterError.clipboardHelperProtocolFailed
        }
    }

    private func validateEstimatedWireSize(
        snapshot: DictateClipboardSnapshot?,
        additionalBytes: Int,
        maximumBytes: Int
    ) throws {
        var estimatedBytes = 256
        try add(additionalBytes, to: &estimatedBytes, maximumBytes: maximumBytes)
        guard let snapshot else { return }
        guard snapshot.items.count <= DictateClipboardSnapshotLimit.itemCount else {
            throw DictateTextInserterError.clipboardTooLarge
        }

        var flavorCount = 0
        var dataBytes = 0
        for item in snapshot.items {
            guard item.flavors.count <= DictateClipboardSnapshotLimit.flavorCount - flavorCount else {
                throw DictateTextInserterError.clipboardTooLarge
            }
            flavorCount += item.flavors.count
            try add(32, to: &estimatedBytes, maximumBytes: maximumBytes)
            for flavor in item.flavors {
                guard flavor.typeName.utf8.count <= DictateClipboardSnapshotLimit.typeNameBytes,
                      flavor.data.count <= DictateClipboardSnapshotLimit.flavorBytes,
                      flavor.data.count <= DictateClipboardSnapshotLimit.totalBytes - dataBytes else {
                    throw DictateTextInserterError.clipboardTooLarge
                }
                dataBytes += flavor.data.count
                try add(
                    flavor.typeName.utf8.count + 96,
                    to: &estimatedBytes,
                    maximumBytes: maximumBytes
                )
                let base64Bytes = ((flavor.data.count + 2) / 3) * 4
                try add(
                    base64Bytes,
                    to: &estimatedBytes,
                    maximumBytes: maximumBytes
                )
            }
        }
    }

    private func add(
        _ bytes: Int,
        to total: inout Int,
        maximumBytes: Int
    ) throws {
        guard bytes >= 0, total <= maximumBytes, bytes <= maximumBytes - total else {
            throw DictateTextInserterError.clipboardHelperMessageTooLarge
        }
        total += bytes
    }
}

enum DictateClipboardHelperRunner {
    nonisolated static let argument = "--super-dictate-clipboard-helper-v1"
    nonisolated static let restoreAcknowledgement: UInt8 = 0x41
    nonisolated private static let restoreReadyPrefix = "SUPER-DICTATE-RESTORE-READY:"
    nonisolated private static let captureArgument = "capture"
    nonisolated private static let restoreArgument = "restore"

    nonisolated static var shouldRun: Bool {
        helperOperation != nil
    }

    nonisolated static func arguments(
        for operation: DictateClipboardHelperRequest.Operation
    ) -> [String] {
        [
            argument,
            operation == .capture ? captureArgument : restoreArgument,
        ]
    }

    nonisolated private static var helperOperation:
        DictateClipboardHelperRequest.Operation?
    {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard arguments.count == 2, arguments[0] == argument else { return nil }
        switch arguments[1] {
        case captureArgument: return .capture
        case restoreArgument: return .restore
        default: return nil
        }
    }

    @MainActor
    static func runFromStandardInput() -> Int {
        guard let operation = helperOperation else { return 64 }
        let codec = DictateClipboardJSONCodec()
        return run(
            parentPID: getppid(),
            expectedOperation: operation,
            verifier: DictateClipboardCodeSignatureParentVerifier(),
            codec: codec,
            readInput: {
                try readBoundedStandardInput(
                    maximumBytes: codec.maximumRequestBytes
                )
            },
            authorizeRestoreMutation: authorizeRestoreMutation,
            writeOutput: { data in
                try FileHandle.standardOutput.write(contentsOf: data)
            }
        )
    }

    @MainActor
    static func run(
        parentPID: pid_t,
        expectedOperation: DictateClipboardHelperRequest.Operation?,
        verifier: any DictateClipboardHelperParentVerifying,
        codec: any DictateClipboardHelperCoding,
        readInput: () throws -> Data,
        authorizeRestoreMutation: (String) throws -> Void = { _ in },
        writeOutput: (Data) throws -> Void
    ) -> Int {
        var childAlarmIsActive = false
        if let expectedOperation {
            let alarmSeconds = DictateClipboardHelperLifecyclePolicy.childAlarmSeconds(
                for: expectedOperation
            )
            if alarmSeconds > 0 {
                alarm(alarmSeconds)
                childAlarmIsActive = true
            }
        }
        defer {
            if childAlarmIsActive {
                alarm(0)
            }
        }

        do {
            try verifier.verify(parentPID: parentPID)
        } catch {
            return write(
                response: .failed(.unauthorized),
                codec: codec,
                writeOutput: writeOutput
            )
        }

        let response: DictateClipboardHelperResponse
        do {
            let input = try readInput()
            let request = try codec.decodeRequest(input)
            guard !request.pasteboardName.isEmpty,
                  request.pasteboardName.utf8.count <= DictateClipboardSnapshotLimit.typeNameBytes,
                  expectedOperation == nil || request.operation == expectedOperation else {
                throw DictateTextInserterError.clipboardHelperProtocolFailed
            }
            let manager = DictateInProcessPasteboardManager(
                pasteboardName: request.pasteboardName
            )
            switch request.operation {
            case .capture:
                guard request.snapshot == nil,
                      request.restoreNonce == nil else {
                    throw DictateTextInserterError.clipboardHelperProtocolFailed
                }
                response = .captured(
                    try manager.capture(
                        expectedChangeCount: request.expectedChangeCount
                    )
                )
            case .restore:
                guard let snapshot = request.snapshot,
                      let restoreNonce = request.restoreNonce,
                      !restoreNonce.isEmpty,
                      restoreNonce.utf8.count <= 128 else {
                    throw DictateTextInserterError.clipboardHelperProtocolFailed
                }
                response = .restored(
                    try manager.restore(
                        snapshot,
                        ifCurrentChangeCount: request.expectedChangeCount,
                        willMutate: {
                            try authorizeRestoreMutation(restoreNonce)
                            if childAlarmIsActive {
                                alarm(0)
                                childAlarmIsActive = false
                            }
                        }
                    )
                )
            }
        } catch {
            response = .failed(DictateClipboardHelperFailure.encode(error))
        }

        return write(response: response, codec: codec, writeOutput: writeOutput)
    }

    nonisolated private static func write(
        response: DictateClipboardHelperResponse,
        codec: any DictateClipboardHelperCoding,
        writeOutput: (Data) throws -> Void
    ) -> Int {
        do {
            try writeOutput(codec.encode(response))
            return 0
        } catch {
            return 70
        }
    }

    nonisolated private static func readBoundedStandardInput(
        maximumBytes: Int
    ) throws -> Data {
        let header = try readExactly(8)
        let byteCount = header.reduce(UInt64(0)) { partial, byte in
            (partial << 8) | UInt64(byte)
        }
        guard byteCount <= UInt64(maximumBytes),
              byteCount <= UInt64(Int.max) else {
            throw DictateTextInserterError.clipboardHelperMessageTooLarge
        }
        return try readExactly(Int(byteCount))
    }

    nonisolated static func restoreReadyMessage(nonce: String) -> Data {
        Data("\(restoreReadyPrefix)\(nonce)\n".utf8)
    }

    nonisolated private static func authorizeRestoreMutation(
        restoreNonce: String
    ) throws {
        guard DictateClipboardPOSIXWriter.write(
            restoreReadyMessage(nonce: restoreNonce),
            to: STDERR_FILENO
        ) else {
            throw DictateTextInserterError.clipboardHelperProtocolFailed
        }
        let acknowledgement = try readExactly(1)
        guard acknowledgement.first == restoreAcknowledgement else {
            throw DictateTextInserterError.clipboardHelperProtocolFailed
        }
    }

    nonisolated private static func readExactly(_ byteCount: Int) throws -> Data {
        var input = Data()
        input.reserveCapacity(byteCount)
        while input.count < byteCount {
            let chunk = try FileHandle.standardInput.read(
                upToCount: min(64 * 1_024, byteCount - input.count)
            ) ?? Data()
            guard !chunk.isEmpty else {
                throw DictateTextInserterError.clipboardHelperProtocolFailed
            }
            input.append(chunk)
        }
        return input
    }
}

nonisolated struct DictateClipboardRestoreReadyParser: Sendable {
    private let expectedMessage: Data
    private var buffered = Data()

    init(restoreNonce: String) {
        expectedMessage = DictateClipboardHelperRunner.restoreReadyMessage(
            nonce: restoreNonce
        )
    }

    mutating func consume(_ chunk: Data) -> Bool {
        buffered.append(chunk)
        if buffered.range(of: expectedMessage) != nil {
            buffered.removeAll(keepingCapacity: false)
            return true
        }

        let retainedByteCount = max(0, expectedMessage.count - 1)
        if buffered.count > retainedByteCount {
            buffered = Data(buffered.suffix(retainedByteCount))
        }
        return false
    }
}

nonisolated struct DictateClipboardHelperTransportResponse: Sendable {
    let data: Data
    let restoreMutationWasAuthorized: Bool
}

nonisolated protocol DictateClipboardHelperTransporting: Sendable {
    func invoke(
        input: Data,
        operation: DictateClipboardHelperRequest.Operation,
        restoreNonce: String?
    ) async throws -> DictateClipboardHelperTransportResponse
}

private actor DictateClipboardRequestMutex {
    private var isLocked = false
    private var waiterOrder: [UUID] = []
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]

    func acquire() async throws {
        try Task.checkCancellation()
        if !isLocked {
            isLocked = true
            return
        }

        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiterOrder.append(id)
                waiters[id] = continuation
            }
        } onCancel: {
            Task.detached { [self] in
                await cancelWaiter(id)
            }
        }
        if Task.isCancelled {
            release()
            throw CancellationError()
        }
    }

    func release() {
        while !waiterOrder.isEmpty {
            let id = waiterOrder.removeFirst()
            guard let continuation = waiters.removeValue(forKey: id) else {
                continue
            }
            continuation.resume()
            return
        }
        isLocked = false
    }

    private func cancelWaiter(_ id: UUID) {
        guard let continuation = waiters.removeValue(forKey: id) else { return }
        waiterOrder.removeAll { $0 == id }
        continuation.resume(throwing: CancellationError())
    }
}

nonisolated struct DictateClipboardProcessTransport: DictateClipboardHelperTransporting {
    let executableURL: URL?
    let maximumOutputBytes: Int
    let timeout: TimeInterval

    init(
        executableURL: URL? = Bundle.main.executableURL,
        maximumOutputBytes: Int,
        timeout: TimeInterval = 5
    ) {
        self.executableURL = executableURL
        self.maximumOutputBytes = maximumOutputBytes
        self.timeout = max(0.1, timeout)
    }

    func invoke(
        input: Data,
        operation: DictateClipboardHelperRequest.Operation,
        restoreNonce: String?
    ) async throws -> DictateClipboardHelperTransportResponse {
        guard let executableURL else {
            throw DictateTextInserterError.clipboardHelperUnavailable
        }
        let invocation = DictateClipboardChildInvocation(
            executableURL: executableURL,
            input: input,
            maximumOutputBytes: maximumOutputBytes,
            timeout: timeout,
            operation: operation,
            restoreNonce: restoreNonce
        )
        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) {
                try invocation.run()
            }.value
        } onCancel: {
            invocation.cancel()
        }
    }
}

actor DictatePasteboardSnapshotWorker: DictateClipboardSnapshotWorking {
    private let pasteboardName: String
    private let codec: any DictateClipboardHelperCoding
    private let transport: any DictateClipboardHelperTransporting
    private let requestMutex = DictateClipboardRequestMutex()

    init(
        pasteboardName: String,
        executableURL: URL? = Bundle.main.executableURL,
        codec: any DictateClipboardHelperCoding = DictateClipboardJSONCodec(),
        timeout: TimeInterval = 5
    ) {
        self.pasteboardName = pasteboardName
        self.codec = codec
        transport = DictateClipboardProcessTransport(
            executableURL: executableURL,
            maximumOutputBytes: codec.maximumResponseBytes,
            timeout: timeout
        )
    }

    init(
        pasteboardName: String,
        codec: any DictateClipboardHelperCoding,
        transport: any DictateClipboardHelperTransporting
    ) {
        self.pasteboardName = pasteboardName
        self.codec = codec
        self.transport = transport
    }

    func capture(expectedChangeCount: Int) async throws -> DictateClipboardSnapshot {
        let response = try await request(
            .capture(
                pasteboardName: pasteboardName,
                expectedChangeCount: expectedChangeCount
            )
        )
        if let failure = response.failure {
            throw failure.error
        }
        guard let snapshot = response.snapshot,
              response.restoreResult == nil else {
            throw DictateTextInserterError.clipboardHelperProtocolFailed
        }
        return snapshot
    }

    func restore(
        _ snapshot: DictateClipboardSnapshot,
        ifCurrentChangeCount expectedChangeCount: Int
    ) async throws -> DictateClipboardRestoreResult {
        let response = try await request(
            .restore(
                snapshot,
                pasteboardName: pasteboardName,
                expectedChangeCount: expectedChangeCount
            )
        )
        if let failure = response.failure {
            throw failure.error
        }
        guard let result = response.restoreResult,
              response.snapshot == nil else {
            throw DictateTextInserterError.clipboardHelperProtocolFailed
        }
        return result
    }

    private func request(
        _ request: DictateClipboardHelperRequest
    ) async throws -> DictateClipboardHelperResponse {
        try await requestMutex.acquire()
        do {
            let input = try codec.encode(request)
            let transportResponse = try await transport.invoke(
                input: input,
                operation: request.operation,
                restoreNonce: request.restoreNonce
            )
            let response = try codec.decodeResponse(transportResponse.data)
            if request.operation == .restore,
               response.failure != nil,
               !transportResponse.restoreMutationWasAuthorized {
                throw DictateTextInserterError.clipboardHelperPreMutationFailed
            }
            await requestMutex.release()
            return response
        } catch {
            await requestMutex.release()
            throw error
        }
    }
}

nonisolated private final class DictateClipboardPipeDrain: @unchecked Sendable {
    private let handle: FileHandle
    private let maximumBytes: Int
    private let onChunk: (@Sendable (Data) -> Void)?
    private let condition = NSCondition()
    private var output = Data()
    private var exceededLimit = false
    private var readFailed = false
    private var finished = false

    init(
        handle: FileHandle,
        maximumBytes: Int,
        onChunk: (@Sendable (Data) -> Void)? = nil
    ) {
        self.handle = handle
        self.maximumBytes = max(1, maximumBytes)
        self.onChunk = onChunk
    }

    func start() {
        Thread { [self] in drain() }.start()
    }

    func result() throws -> Data {
        condition.lock()
        while !finished {
            condition.wait()
        }
        let output = output
        let exceededLimit = exceededLimit
        let readFailed = readFailed
        condition.unlock()

        guard !exceededLimit else {
            throw DictateTextInserterError.clipboardHelperMessageTooLarge
        }
        guard !readFailed else {
            throw DictateTextInserterError.clipboardHelperFailed
        }
        return output
    }

    private func drain() {
        var localOutput = Data()
        var localExceededLimit = false
        var localReadFailed = false
        let bufferSize = 64 * 1_024
        let buffer = UnsafeMutableRawPointer.allocate(
            byteCount: bufferSize,
            alignment: MemoryLayout<UInt8>.alignment
        )
        defer {
            buffer.deallocate()
            try? handle.close()
        }
        while true {
            let byteCount = Darwin.read(handle.fileDescriptor, buffer, bufferSize)
            if byteCount > 0 {
                let chunk = Data(bytes: buffer, count: byteCount)
                onChunk?(chunk)
                if chunk.count <= maximumBytes - min(localOutput.count, maximumBytes) {
                    if !localExceededLimit {
                        localOutput.append(chunk)
                    }
                } else {
                    localExceededLimit = true
                }
                continue
            }
            if byteCount == 0 {
                break
            }
            if errno == EINTR {
                continue
            }
            localReadFailed = true
            break
        }

        condition.lock()
        output = localOutput
        exceededLimit = localExceededLimit
        readFailed = localReadFailed
        finished = true
        condition.broadcast()
        condition.unlock()
    }
}

nonisolated enum DictateClipboardPipeWriteOutcome: Equatable, Sendable {
    case sent
    case requestWriteFailed
    case acknowledgementWriteFailed
    case cancelled

    var isConfirmedPreMutationFailure: Bool {
        self == .requestWriteFailed || self == .acknowledgementWriteFailed
    }
}

nonisolated final class DictateClipboardPipeWriter: @unchecked Sendable {
    private let handle: FileHandle
    private let input: Data
    private let operation: DictateClipboardHelperRequest.Operation
    private let condition = NSCondition()
    private var mayMutate = false
    private var isCancelled = false
    private var outcome = DictateClipboardPipeWriteOutcome.cancelled
    private var finished = false

    init(
        handle: FileHandle,
        input: Data,
        operation: DictateClipboardHelperRequest.Operation
    ) {
        self.handle = handle
        self.input = input
        self.operation = operation
    }

    func start() {
        Thread { [self] in write() }.start()
    }

    func result() -> DictateClipboardPipeWriteOutcome {
        condition.lock()
        while !finished {
            condition.wait()
        }
        let outcome = outcome
        condition.unlock()
        return outcome
    }

    func allowRestoreMutation() {
        condition.lock()
        mayMutate = true
        condition.broadcast()
        condition.unlock()
    }

    func cancel() {
        condition.lock()
        isCancelled = true
        condition.broadcast()
        condition.unlock()
    }

    private func write() {
        let descriptor = handle.fileDescriptor
        defer { try? handle.close() }

        var bigEndianByteCount = UInt64(input.count).bigEndian
        let wroteHeader = withUnsafeBytes(of: &bigEndianByteCount) {
            DictateClipboardPOSIXWriter.write($0, to: descriptor)
        }
        guard wroteHeader,
              DictateClipboardPOSIXWriter.write(input, to: descriptor) else {
            finish(outcome: .requestWriteFailed)
            return
        }

        if operation == .restore {
            condition.lock()
            while !mayMutate && !isCancelled {
                condition.wait()
            }
            let shouldAcknowledge = mayMutate && !isCancelled
            condition.unlock()
            guard shouldAcknowledge else {
                finish(outcome: .cancelled)
                return
            }
            guard DictateClipboardPOSIXWriter.write(
                    byte: DictateClipboardHelperRunner.restoreAcknowledgement,
                    to: descriptor
                  ) else {
                finish(outcome: .acknowledgementWriteFailed)
                return
            }
        }

        finish(outcome: .sent)
    }

    private func finish(outcome: DictateClipboardPipeWriteOutcome) {
        condition.lock()
        self.outcome = outcome
        finished = true
        condition.broadcast()
        condition.unlock()
    }
}

nonisolated private enum DictateClipboardPOSIXWriter {
    static func write(_ data: Data, to descriptor: Int32) -> Bool {
        data.withUnsafeBytes { write($0, to: descriptor) }
    }

    static func write(byte: UInt8, to descriptor: Int32) -> Bool {
        var byte = byte
        return withUnsafeBytes(of: &byte) { write($0, to: descriptor) }
    }

    static func write(
        _ bytes: UnsafeRawBufferPointer,
        to descriptor: Int32
    ) -> Bool {
        guard fcntl(descriptor, F_SETNOSIGPIPE, 1) == 0 else { return false }
        guard !bytes.isEmpty else { return true }
        guard let baseAddress = bytes.baseAddress else { return false }

        var offset = 0
        while offset < bytes.count {
            let result = Darwin.write(
                descriptor,
                baseAddress.advanced(by: offset),
                bytes.count - offset
            )
            if result > 0 {
                offset += result
                continue
            }
            if result < 0, errno == EINTR {
                continue
            }
            return false
        }
        return true
    }
}

nonisolated private final class DictateClipboardChildInvocation: @unchecked Sendable {
    private let executableURL: URL
    private let input: Data
    private let maximumOutputBytes: Int
    private let timeout: TimeInterval
    private let operation: DictateClipboardHelperRequest.Operation
    private let lock = NSLock()
    private var process: Process?
    private var phase = DictateClipboardHelperLifecyclePolicy.Phase.beforeLaunch
    private var inputWriter: DictateClipboardPipeWriter?
    private var shouldTerminate = false
    private var restoreReadyParser: DictateClipboardRestoreReadyParser?
    private var restoreMutationWasAuthorized = false

    init(
        executableURL: URL,
        input: Data,
        maximumOutputBytes: Int,
        timeout: TimeInterval,
        operation: DictateClipboardHelperRequest.Operation,
        restoreNonce: String?
    ) {
        self.executableURL = executableURL
        self.input = input
        self.maximumOutputBytes = maximumOutputBytes
        self.timeout = timeout
        self.operation = operation
        restoreReadyParser = restoreNonce.map(
            DictateClipboardRestoreReadyParser.init(restoreNonce:)
        )
    }

    func cancel() {
        lock.lock()
        let action = DictateClipboardHelperLifecyclePolicy.action(
            operation: operation,
            phase: phase,
            event: .cancellation
        )
        if action == .abortBeforeLaunch || action == .terminate {
            shouldTerminate = true
        }
        let process = process
        let inputWriter = inputWriter
        lock.unlock()
        if action == .terminate {
            inputWriter?.cancel()
        }
        if action == .terminate, process?.isRunning == true {
            process?.terminate()
        }
    }

    func run() throws -> DictateClipboardHelperTransportResponse {
        let child = Process()
        let standardInput = Pipe()
        let standardOutput = Pipe()
        let standardError = Pipe()
        child.executableURL = executableURL
        child.arguments = DictateClipboardHelperRunner.arguments(for: operation)
        child.standardInput = standardInput
        child.standardOutput = standardOutput
        child.standardError = standardError

        try launch(child)
        closeWithoutInterruptingChild(standardInput.fileHandleForReading)
        closeWithoutInterruptingChild(standardOutput.fileHandleForWriting)
        closeWithoutInterruptingChild(standardError.fileHandleForWriting)

        let outputDrain = DictateClipboardPipeDrain(
            handle: standardOutput.fileHandleForReading,
            maximumBytes: maximumOutputBytes
        )
        let errorDrain = DictateClipboardPipeDrain(
            handle: standardError.fileHandleForReading,
            maximumBytes: 64 * 1_024,
            onChunk: { [self] chunk in
                consumeHelperStatus(chunk)
            }
        )
        let inputWriter = DictateClipboardPipeWriter(
            handle: standardInput.fileHandleForWriting,
            input: input,
            operation: operation
        )
        register(inputWriter: inputWriter)
        outputDrain.start()
        errorDrain.start()
        inputWriter.start()

        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var timedOut = false
        var evaluatedTimeout = false
        while child.isRunning && !terminationWasRequested {
            if !evaluatedTimeout,
               ProcessInfo.processInfo.systemUptime >= deadline {
                evaluatedTimeout = true
                if requestTermination(for: .timeout) == .terminate {
                    timedOut = true
                    inputWriter.cancel()
                    stop(child)
                    break
                }
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        if terminationWasRequested {
            stop(child)
        }
        child.waitUntilExit()
        inputWriter.cancel()
        markFinished(child)
        let inputWriteOutcome = inputWriter.result()

        let outputResult: Result<Data, Error>
        do {
            outputResult = .success(try outputDrain.result())
        } catch {
            outputResult = .failure(error)
        }
        let errorDrainSucceeded: Bool
        do {
            _ = try errorDrain.result()
            errorDrainSucceeded = true
        } catch {
            errorDrainSucceeded = false
        }
        let mutationWasAuthorized = didAuthorizeRestoreMutation

        if terminationWasRequested && !timedOut {
            throw CancellationError()
        }
        if timedOut {
            throw DictateTextInserterError.clipboardHelperTimedOut
        }
        if operation == .restore,
           inputWriteOutcome.isConfirmedPreMutationFailure {
            throw DictateTextInserterError.clipboardHelperPreMutationFailed
        }
        if operation == .restore,
           !mutationWasAuthorized,
           (!errorDrainSucceeded || child.terminationStatus != 0) {
            throw DictateTextInserterError.clipboardHelperPreMutationFailed
        }
        if !errorDrainSucceeded || child.terminationStatus != 0 {
            throw DictateTextInserterError.clipboardHelperFailed
        }
        let output = try outputResult.get()
        if operation == .restore,
           !mutationWasAuthorized,
           output.isEmpty {
            throw DictateTextInserterError.clipboardHelperPreMutationFailed
        }
        return DictateClipboardHelperTransportResponse(
            data: output,
            restoreMutationWasAuthorized: mutationWasAuthorized
        )
    }

    private var terminationWasRequested: Bool {
        lock.lock()
        let requested = shouldTerminate
        lock.unlock()
        return requested
    }

    private var didAuthorizeRestoreMutation: Bool {
        lock.lock()
        let authorized = restoreMutationWasAuthorized
        lock.unlock()
        return authorized
    }

    private func launch(_ child: Process) throws {
        lock.lock()
        if shouldTerminate {
            phase = .finished
            lock.unlock()
            throw CancellationError()
        }
        do {
            try child.run()
            process = child
            phase = .preparing
            lock.unlock()
        } catch {
            phase = .finished
            lock.unlock()
            throw DictateTextInserterError.clipboardHelperUnavailable
        }
    }

    private func markFinished(_ child: Process) {
        lock.lock()
        if process === child {
            process = nil
        }
        inputWriter = nil
        phase = .finished
        lock.unlock()
    }

    private func requestTermination(
        for event: DictateClipboardHelperLifecyclePolicy.Event
    ) -> DictateClipboardHelperLifecyclePolicy.Action {
        lock.lock()
        let action = DictateClipboardHelperLifecyclePolicy.action(
            operation: operation,
            phase: phase,
            event: event
        )
        if action == .abortBeforeLaunch || action == .terminate {
            shouldTerminate = true
        }
        lock.unlock()
        return action
    }

    private func register(inputWriter: DictateClipboardPipeWriter) {
        lock.lock()
        self.inputWriter = inputWriter
        let shouldCancel = shouldTerminate
        lock.unlock()
        if shouldCancel {
            inputWriter.cancel()
        }
    }

    private func consumeHelperStatus(_ chunk: Data) {
        lock.lock()
        guard operation == .restore,
              var restoreReadyParser,
              phase == .preparing,
              !shouldTerminate else {
            lock.unlock()
            return
        }
        let isReady = restoreReadyParser.consume(chunk)
        self.restoreReadyParser = restoreReadyParser
        guard isReady else {
            lock.unlock()
            return
        }
        self.restoreReadyParser = nil
        phase = .mutating
        restoreMutationWasAuthorized = true
        let inputWriter = inputWriter
        lock.unlock()
        inputWriter?.allowRestoreMutation()
    }

    private func closeWithoutInterruptingChild(_ handle: FileHandle) {
        do {
            try handle.close()
        } catch {
            // Once launched, a restore child must be allowed to finish.
        }
    }

    private func stop(_ child: Process) {
        if child.isRunning {
            child.terminate()
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.1
        while child.isRunning,
              ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
        if child.isRunning {
            kill(child.processIdentifier, SIGKILL)
        }
    }
}
