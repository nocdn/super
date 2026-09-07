import Darwin
import Foundation
import Security

nonisolated enum DictateClipboardHelperLifecyclePolicy {
    enum Phase: Equatable, Sendable {
        case beforeLaunch
        case preparing
        case mutating
        case finished
    }

    enum Event: Sendable {
        case cancellation
        case timeout
    }

    enum Action: Equatable, Sendable {
        case abortBeforeLaunch
        case terminate
        case continueWaiting
    }

    static func action(
        operation: DictateClipboardHelperRequest.Operation,
        phase: Phase,
        event: Event
    ) -> Action {
        if phase == .beforeLaunch { return .abortBeforeLaunch }
        if phase == .finished { return .continueWaiting }
        switch phase {
        case .preparing:
            return .terminate
        case .mutating:
            return .continueWaiting
        case .beforeLaunch, .finished:
            return .continueWaiting
        }
    }

    static func timeoutIsEligible(
        for operation: DictateClipboardHelperRequest.Operation,
        phase: Phase
    ) -> Bool {
        action(operation: operation, phase: phase, event: .timeout) == .terminate
    }

    static func childAlarmSeconds(
        for operation: DictateClipboardHelperRequest.Operation
    ) -> UInt32 {
        6
    }
}

nonisolated protocol DictateClipboardHelperParentVerifying: Sendable {
    func verify(parentPID: pid_t) throws
}

nonisolated struct DictateClipboardCodeSignatureParentVerifier:
    DictateClipboardHelperParentVerifying
{
    static func validate(parentPID: pid_t) throws {
        guard parentPID > 1 else {
            throw DictateTextInserterError.clipboardHelperUnauthorized
        }
    }

    func verify(parentPID: pid_t) throws {
        try Self.validate(parentPID: parentPID)
        let flags = SecCSFlags(rawValue: 0)

        var childCode: SecCode?
        guard SecCodeCopySelf(flags, &childCode) == errSecSuccess,
              let childCode else {
            throw DictateTextInserterError.clipboardHelperUnauthorized
        }
        var childStaticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(
            childCode,
            flags,
            &childStaticCode
        ) == errSecSuccess, let childStaticCode else {
            throw DictateTextInserterError.clipboardHelperUnauthorized
        }
        var requirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(
            childStaticCode,
            flags,
            &requirement
        ) == errSecSuccess, let requirement else {
            throw DictateTextInserterError.clipboardHelperUnauthorized
        }

        let attributes = [
            kSecGuestAttributePid as String: NSNumber(value: parentPID),
        ] as CFDictionary
        var parentCode: SecCode?
        guard SecCodeCopyGuestWithAttributes(
            nil,
            attributes,
            flags,
            &parentCode
        ) == errSecSuccess, let parentCode,
              SecCodeCheckValidity(parentCode, flags, requirement) == errSecSuccess else {
            throw DictateTextInserterError.clipboardHelperUnauthorized
        }
    }
}
