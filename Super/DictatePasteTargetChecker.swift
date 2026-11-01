import AppKit
import ApplicationServices
import Darwin
import Foundation

nonisolated enum DictatePasteAcceptance: Equatable, Sendable {
    case accepted
    case rejected
    case unknown
}

nonisolated enum DictatePasteTargetDecision {
    private static let textEntryRoles: Set<String> = [
        "AXTextField",
        "AXTextArea",
        "AXComboBox",
    ]
    private static let textEntrySubroles: Set<String> = [
        "AXSearchField",
        "AXSecureTextField",
    ]

    static func textIsTerminalOutput(bundleID: String?, role: String?) -> Bool {
        // Ghostty's terminal surface exposes cached screen/scrollback text,
        // not the editable input owned by the program running in the terminal.
        // Its native search fields should still use ordinary verification.
        bundleID == "com.mitchellh.ghostty" && role == "AXTextArea"
    }

    static func isViable(
        accessibilityTrusted: Bool,
        role: String?,
        subrole: String?,
        selectedTextIsSettable: Bool,
        valueIsSettable: Bool
    ) -> Bool {
        guard accessibilityTrusted else { return false }
        return selectedTextIsSettable
            || valueIsSettable
            || role.map({ textEntryRoles.contains($0) }) == true
            || subrole.map({ textEntrySubroles.contains($0) }) == true
    }
}

nonisolated enum DictatePasteEvidenceDecision {
    static func acceptance(
        targetMatches: Bool,
        pastedText: String,
        previousValue: String?,
        currentValue: String?,
        previousSelectedRange: CFRange?,
        currentSelectedRange: CFRange?,
        textIsTerminalOutput: Bool = false
    ) -> DictatePasteAcceptance {
        guard targetMatches else { return .unknown }

        let validPreviousRange = previousSelectedRange.flatMap { range -> CFRange? in
            guard range.location >= 0, range.length >= 0 else { return nil }
            if let previousValue {
                let valueLength = (previousValue as NSString).length
                guard range.location <= valueLength,
                      range.length <= valueLength - range.location else {
                    return nil
                }
            }
            return range
        }
        let expectedCursorLocation = validPreviousRange.flatMap { range -> Int? in
            let (location, overflow) = range.location.addingReportingOverflow(
                (pastedText as NSString).length
            )
            return overflow ? nil : location
        }
        let cursorMatches = expectedCursorLocation.map { expectedLocation in
            currentSelectedRange?.location == expectedLocation
                && currentSelectedRange?.length == 0
        } == true

        if let previousValue,
           let currentValue,
           let range = validPreviousRange {
            let expectedValue = (previousValue as NSString).replacingCharacters(
                in: NSRange(location: range.location, length: range.length),
                with: pastedText
            )
            if currentValue == expectedValue,
               expectedValue != previousValue || cursorMatches {
                return .accepted
            }
        } else if cursorMatches {
            return .accepted
        }

        // An unchanged terminal snapshot doesn't establish that a paste
        // failed: Ghostty can keep returning cached output after input lands.
        // Let the existing sustained, same-target unknown path resolve it.
        guard !textIsTerminalOutput else { return .unknown }

        if let previousValue, let currentValue, currentValue == previousValue {
            if let previousSelectedRange, let currentSelectedRange {
                return rangesEqual(previousSelectedRange, currentSelectedRange)
                    ? .rejected
                    : .unknown
            }
            return .rejected
        }
        if previousValue == nil,
           currentValue == nil,
           let previousSelectedRange,
           let currentSelectedRange,
           rangesEqual(previousSelectedRange, currentSelectedRange) {
            return .rejected
        }
        return .unknown
    }

    private static func rangesEqual(_ lhs: CFRange, _ rhs: CFRange) -> Bool {
        lhs.location == rhs.location && lhs.length == rhs.length
    }
}

nonisolated struct DictateUnverifiedAcceptanceTracker: Equatable, Sendable {
    static let defaultThreshold = 4

    private let threshold: Int
    private var consecutiveMatches = 0

    init(threshold: Int = defaultThreshold) {
        self.threshold = max(1, threshold)
    }

    /// Notes one verification attempt. Returns true once `threshold`
    /// consecutive attempts are inconclusive for the still-focused target:
    /// the post succeeded and the element never contradicted the paste, so
    /// the paste almost certainly landed and the accessibility tree simply
    /// never confirms it (Electron/Chromium renderers). Any decisive verdict
    /// or focus change restarts the count, preserving the slow honest path
    /// for real failures.
    mutating func note(
        acceptance: DictatePasteAcceptance,
        targetMatches: Bool
    ) -> Bool {
        guard acceptance == .unknown, targetMatches else {
            consecutiveMatches = 0
            return false
        }
        consecutiveMatches += 1
        return consecutiveMatches >= threshold
    }

    mutating func reset() {
        consecutiveMatches = 0
    }
}

/// Counts inconclusive tripwire polls for an app the verification memory
/// flagged as unverifiable. Fires on the Nth consecutive inconclusive poll
/// — whatever made it inconclusive (stale tree, transiently empty focus) —
/// because only a decisive verdict (.accepted evidence or .rejected) may
/// interrupt the count. Pure so the cadence is unit-testable; the checker
/// owns one and resets it per run.
nonisolated struct DictateSkipPollCounter: Sendable {
    let limit: Int
    private(set) var count = 0

    init(limit: Int = DictateAppVerificationMemory.shortPollLimit) {
        self.limit = max(1, limit)
    }

    mutating func note() -> Bool {
        count += 1
        return count >= limit
    }

    mutating func reset() {
        count = 0
    }
}

nonisolated enum DictatePasteVerificationOutcome: Equatable, Sendable {
    case acceptedConclusive
    case acceptedUnverified
    case fallbackUnknown
    case fallbackRejected
}

/// Remembers which applications never confirm a paste through their
/// accessibility tree (Electron/Chromium renderers), so repeat dictations
/// into them skip the doomed full poll loop. A short tripwire check plus a
/// periodic full re-probe keep a genuine failure detectable: any decisive
/// verdict, or a re-probe that finally confirms, returns the app to full
/// verification.
nonisolated struct DictateAppVerificationMemory: Equatable, Sendable {
    static let skipAfterStreak = 3
    static let reprobeEveryRuns = 20
    static let shortPollLimit = 2
    /// Consecutive conclusive accepts needed to graduate an app back to
    /// full verification. One lucky confirmation among dozens of
    /// inconclusive runs is noise, not a behavior change.
    static let conclusiveToGraduate = 2

    var streaks: [String: Int] = [:]
    var runs: [String: Int] = [:]
    var consecutiveConclusive: [String: Int] = [:]

    /// True when this run should use the short tripwire check instead of
    /// the full poll loop. Counts the run; every `reprobeEveryRuns`-th run
    /// for a skipped app does full verification to detect behavior change.
    mutating func plan(for bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        let count = runs[bundleID, default: 0] + 1
        runs[bundleID] = count
        guard (streaks[bundleID] ?? 0) >= Self.skipAfterStreak else {
            return false
        }
        return count % Self.reprobeEveryRuns != 0
    }

    mutating func note(bundleID: String?, outcome: DictatePasteVerificationOutcome) {
        guard let bundleID else { return }
        switch outcome {
        case .acceptedConclusive:
            let count = consecutiveConclusive[bundleID, default: 0] + 1
            consecutiveConclusive[bundleID] = count
            if count >= Self.conclusiveToGraduate {
                streaks[bundleID] = 0
                consecutiveConclusive[bundleID] = 0
            }
        case .fallbackRejected:
            // Credible failure signal: restore full scrutiny now.
            streaks[bundleID] = 0
            consecutiveConclusive[bundleID] = 0
        case .acceptedUnverified, .fallbackUnknown:
            // Inconclusive: the tree never confirmed nor contradicted.
            // (A genuine failure reads .rejected — value provably unchanged
            // — so it resets instead of counting here.)
            streaks[bundleID, default: 0] += 1
            consecutiveConclusive[bundleID] = 0
        }
    }
}

/// Gates the accessibility opt-in so the enable call plus its 50ms tree
/// settle runs once per frontmost app per minute instead of twice per
/// dictation (once during the network wait, once after it).
nonisolated struct DictateAccessibilityWarmGate: Sendable {
    static let freshness: Duration = .seconds(60)

    private var warmedPID: pid_t?
    private var warmedAt: ContinuousClock.Instant?

    mutating func shouldWarm(
        pid: pid_t,
        now: ContinuousClock.Instant = ContinuousClock().now
    ) -> Bool {
        guard let warmedPID, let warmedAt,
              warmedPID == pid,
              now - warmedAt < Self.freshness else {
            return true
        }
        return false
    }

    mutating func noteWarmed(
        pid: pid_t,
        at: ContinuousClock.Instant = ContinuousClock().now
    ) {
        warmedPID = pid
        warmedAt = at
    }

    mutating func reset() {
        warmedPID = nil
        warmedAt = nil
    }
}

nonisolated enum DictateAXElementResolver {
    private static let messagingTimeout: Float = 0.25

    /// Chromium wrappers do not all expose the same activation attribute.
    /// Some accept the setter without implementing its getter. Unsupported
    /// attributes simply fail; an unreadable status must not skip activation.
    static func enableApplicationAccessibility(
        for processID: pid_t,
        readEnabled: (AXUIElement, CFString) -> Bool? = { application, attribute in
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(
                application, attribute, &value
            ) == .success else { return nil }
            return value as? Bool
        },
        isSettable: (AXUIElement, CFString) -> Bool = { application, attribute in
            isAttributeSettable(attribute, on: application)
        },
        enable: (AXUIElement, CFString) -> AXError = { application, attribute in
            AXUIElementSetAttributeValue(
                application, attribute, kCFBooleanTrue
            )
        }
    ) -> String? {
        guard processID > 0 else { return nil }
        let application = AXUIElementCreateApplication(processID)
        guard AXUIElementSetMessagingTimeout(application, messagingTimeout) == .success else { return nil }
        for name in ["AXManualAccessibility", "AXEnhancedUserInterface"] {
            let attribute = name as CFString
            let current = readEnabled(application, attribute)
            if current == true { return nil }
            guard current == false || isSettable(application, attribute) else { continue }
            let status = enable(application, attribute)
            // Some bridges change the value but report notImplemented.
            if status == .success || readEnabled(application, attribute) == true {
                return name
            }
            guard status == .attributeUnsupported || status == .notImplemented else { return nil }
        }
        return nil
    }

    static func isAttributeSettable(_ attribute: CFString, on element: AXUIElement) -> Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, attribute, &settable) == .success && settable.boolValue
    }

    static func hasFocusedTextEntry() -> Bool {
        guard let focused = focusedElement() else { return false }
        let attributes = DictateAXTextAttributes.read(from: focused, includingRole: true)
        if DictatePasteTargetDecision.isViable(
            accessibilityTrusted: true, role: attributes.role, subrole: attributes.subrole,
            selectedTextIsSettable: false, valueIsSettable: false
        ) { return true }
        return isAttributeSettable(kAXSelectedTextAttribute as CFString, on: focused)
            || isAttributeSettable(kAXValueAttribute as CFString, on: focused)
    }

    static func checkedElement(from value: CFTypeRef?) -> AXUIElement? {
        guard let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        return unsafeBitCast(value, to: AXUIElement.self)
    }

    static func focusedElement(
        systemFocus: () -> AXUIElement? = {
            focusedElement(in: AXUIElementCreateSystemWide())
        },
        frontmostFocus: () -> AXUIElement? = {
            guard let application = NSWorkspace.shared.frontmostApplication,
                  application.processIdentifier > 0 else { return nil }
            return focusedElement(in: AXUIElementCreateApplication(application.processIdentifier))
        }
    ) -> AXUIElement? {
        // Nonactivating panels can own keyboard focus without becoming frontmost.
        systemFocus() ?? frontmostFocus()
    }

    private static func focusedElement(in root: AXUIElement) -> AXUIElement? {
        guard AXUIElementSetMessagingTimeout(
            root,
            messagingTimeout
        ) == .success else {
            return nil
        }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            root,
            kAXFocusedUIElementAttribute as CFString,
            &value
        ) == .success,
            let focused = checkedElement(from: value),
            applyBoundedTimeout(to: focused)
        else {
            return nil
        }
        return focused
    }

    private static func applyBoundedTimeout(to focused: AXUIElement) -> Bool {
        return AXUIElementSetMessagingTimeout(focused, messagingTimeout) == .success
    }
}

@MainActor
protocol DictatePasteTargetChecking: AnyObject {
    func prepareAccessibility() async
    func prepareForPaste() -> Bool
    func verifyPaste(of text: String) -> DictatePasteAcceptance
    func reset()
    /// Short poll limit for apps the memory flags as unverifiable; nil
    /// keeps the inserter's full limit.
    var verificationAttemptLimitOverride: Int? { get }
    /// Shorter settle between tripwire polls; nil keeps the default.
    var verificationSettleDelayOverride: Duration? { get }
    /// False when the latest .accepted came from a short-circuit rather
    /// than observed evidence.
    var lastAcceptanceWasConclusive: Bool { get }
    func noteRunVerdict(_ verdict: DictatePasteVerificationOutcome)
    /// Called when the short tripwire ends on .rejected. Switches this run
    /// to full verification and returns true, so a renderer that is just
    /// slow to update its accessibility tree gets the full settle window
    /// before the transcript falls back to the clipboard.
    func escalateRejectedShortVerification() -> Bool
}

extension DictatePasteTargetChecking {
    func prepareAccessibility() async {}
    func escalateRejectedShortVerification() -> Bool { false }
    var verificationAttemptLimitOverride: Int? { nil }
    var verificationSettleDelayOverride: Duration? { nil }
    var lastAcceptanceWasConclusive: Bool { true }
    func noteRunVerdict(_ verdict: DictatePasteVerificationOutcome) {}
}

/// A single accessibility round trip reads a consistent text/cursor pair.
/// Missing attributes remain nil; one unsupported field must not discard the rest.
nonisolated struct DictateAXTextAttributes {
    let value: String?
    let selectedRange: CFRange?
    let role: String?
    let subrole: String?

    init(values: [Any]) {
        let text = values.first as? String
        value = text.flatMap { $0.count <= 1_000_000 ? $0 : nil }
        selectedRange = values.count > 1 ? Self.range(from: values[1]) : nil
        role = values.count > 2 ? values[2] as? String : nil
        subrole = values.count > 3 ? values[3] as? String : nil
    }

    static func read(from element: AXUIElement, includingRole: Bool) -> Self {
        var attributes = [kAXValueAttribute, kAXSelectedTextRangeAttribute]
        if includingRole { attributes += [kAXRoleAttribute, kAXSubroleAttribute] }
        var result: CFArray?
        let status = AXUIElementCopyMultipleAttributeValues(
            element, attributes as CFArray, [], &result
        )
        if status == .success, let values = result as? [Any] {
            return Self(values: values)
        }
        // Some accessibility bridges implement only individual reads. Keep
        // that compatibility path, but don't multiply a messaging timeout.
        guard status == .notImplemented else { return Self(values: []) }
        return Self(values: attributes.map { attribute -> Any in
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
                  let value else { return NSNull() }
            return value
        })
    }

    private static func range(from value: Any) -> CFRange? {
        guard CFGetTypeID(value as CFTypeRef) == AXValueGetTypeID() else { return nil }
        let axValue = unsafeBitCast(value as CFTypeRef, to: AXValue.self)
        guard AXValueGetType(axValue) == .cfRange else { return nil }
        var range = CFRange(location: 0, length: 0)
        return AXValueGetValue(axValue, .cfRange, &range) ? range : nil
    }
}

@MainActor
final class DictateAccessibilityPasteTargetChecker: DictatePasteTargetChecking {
    private struct Observation {
        let element: AXUIElement
        let value: String?
        let selectedRange: CFRange?
        let textIsTerminalOutput: Bool
    }

    private var observation: Observation?
    private var unverifiedTracker = DictateUnverifiedAcceptanceTracker()
    private var memory: DictateAppVerificationMemory
    private var warmGate = DictateAccessibilityWarmGate()
    private var inFlightWarmup: (id: UUID, processID: pid_t, task: Task<Void, Never>)?
    private var currentBundleID: String?
    private var skippingVerification = false
    private var skipPollCounter = DictateSkipPollCounter()
    private var shortCircuitFired = false
    private let userDefaults: UserDefaults
    private let log: (String) -> Void

    init(
        log: @escaping (String) -> Void = { _ in },
        userDefaults: UserDefaults = .standard
    ) {
        self.log = log
        self.userDefaults = userDefaults
        self.memory = Self.loadMemory(from: userDefaults)
    }

    var verificationAttemptLimitOverride: Int? {
        skippingVerification ? DictateAppVerificationMemory.shortPollLimit : nil
    }

    var verificationSettleDelayOverride: Duration? {
        skippingVerification ? .milliseconds(15) : nil
    }

    var lastAcceptanceWasConclusive: Bool {
        !shortCircuitFired
    }

    func noteRunVerdict(_ verdict: DictatePasteVerificationOutcome) {
        memory.note(bundleID: currentBundleID, outcome: verdict)
        Self.saveMemory(memory, to: userDefaults)
    }

    func prepareAccessibility() async {
        guard !Task.isCancelled, AXIsProcessTrusted(),
              let processID = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return }
        // Key-down warms from two places at once; the second caller waits
        // for the first opt-in (and its settle) instead of repeating it.
        if let inFlight = inFlightWarmup, inFlight.processID == processID {
            await inFlight.task.value
            return
        }
        if !warmGate.shouldWarm(pid: processID) {
            // A renderer can drop its tree after navigation/reload while the
            // app's warm-up is still fresh. Missing focus overrides the cache.
            let hasFocus = await Task.detached(priority: .userInitiated) {
                DictateAXElementResolver.hasFocusedTextEntry()
            }.value
            if hasFocus { return }
            log("Dictate accessibility focus unavailable; refreshing application accessibility; processID=\(processID)")
        }
        let id = UUID()
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            await self.enableAccessibility(for: processID)
        }
        inFlightWarmup = (id, processID, task)
        await task.value
        if inFlightWarmup?.id == id { inFlightWarmup = nil }
    }

    private func enableAccessibility(for processID: pid_t) async {
        let activatedAttribute = await Task.detached(priority: .userInitiated) {
            DictateAXElementResolver.enableApplicationAccessibility(for: processID)
        }.value
        warmGate.noteWarmed(pid: processID)
        if let activatedAttribute {
            log("Dictate requested application accessibility; processID=\(processID); attribute=\(activatedAttribute)")
        }
        // Tree construction is asynchronous. Give missing focus a bounded
        // settle window before prepareForPaste decides there is no input.
        // Enhanced accessibility can take longer to build a Chromium tree;
        // this warm-up normally happens while the user is still dictating.
        let budget: Duration = activatedAttribute == "AXEnhancedUserInterface" ? .seconds(2) : .milliseconds(150)
        let deadline = ContinuousClock.now + budget
        while true {
            guard !Task.isCancelled,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == processID else { return }
            let hasFocus = await Task.detached(priority: .userInitiated) {
                DictateAXElementResolver.hasFocusedTextEntry()
            }.value
            if hasFocus { return }
            guard ContinuousClock.now < deadline else {
                log("Dictate accessibility editor is not ready after warm-up; processID=\(processID)")
                return
            }
            do {
                try await Task.sleep(for: .milliseconds(50))
            } catch {
                return
            }
        }
    }

    func prepareForPaste() -> Bool {
        observation = nil
        unverifiedTracker.reset()
        shortCircuitFired = false
        skipPollCounter.reset()
        currentBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        skippingVerification = memory.plan(for: currentBundleID)
        if skippingVerification {
            log("Dictate using short verification for \(currentBundleID ?? "unknown app")")
        }
        let trusted = AXIsProcessTrusted()
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        guard trusted, let focused = focusedElement() else {
            log("Dictate paste target unavailable; trusted=\(trusted); frontmostPID=\(frontmostPID); focusedElement=false")
            return false
        }
        let attributes = DictateAXTextAttributes.read(from: focused, includingRole: true)
        let isTextEntry = DictatePasteTargetDecision.isViable(
            accessibilityTrusted: trusted,
            role: attributes.role,
            subrole: attributes.subrole,
            selectedTextIsSettable: false,
            valueIsSettable: false
        )
        // Recognized text-entry roles already satisfy the existing policy.
        // Only custom elements need the two additional mutability requests.
        let selectedTextIsSettable = isTextEntry ? nil : DictateAXElementResolver.isAttributeSettable(
            kAXSelectedTextAttribute as CFString, on: focused
        )
        let valueIsSettable = isTextEntry ? nil : DictateAXElementResolver.isAttributeSettable(
            kAXValueAttribute as CFString, on: focused
        )
        let viable = DictatePasteTargetDecision.isViable(
            accessibilityTrusted: trusted,
            role: attributes.role,
            subrole: attributes.subrole,
            selectedTextIsSettable: selectedTextIsSettable ?? false,
            valueIsSettable: valueIsSettable ?? false
        )
        var focusedPID: pid_t = 0
        AXUIElementGetPid(focused, &focusedPID)
        let focusedBundleID = NSRunningApplication(processIdentifier: focusedPID)?.bundleIdentifier
        let textIsTerminalOutput = DictatePasteTargetDecision.textIsTerminalOutput(
            bundleID: focusedBundleID,
            role: attributes.role
        )
        log("Dictate paste target checked; frontmostPID=\(frontmostPID); focusedPID=\(focusedPID); bundleID=\(focusedBundleID ?? "none"); role=\(attributes.role ?? "none"); subrole=\(attributes.subrole ?? "none"); selectedTextSettable=\(selectedTextIsSettable.map { String($0) } ?? "not-queried"); valueSettable=\(valueIsSettable.map { String($0) } ?? "not-queried"); textIsTerminalOutput=\(textIsTerminalOutput); viable=\(viable)")
        guard viable else { return false }

        observation = Observation(
            element: focused,
            value: attributes.value,
            selectedRange: attributes.selectedRange,
            textIsTerminalOutput: textIsTerminalOutput
        )
        return true
    }

    func verifyPaste(of text: String) -> DictatePasteAcceptance {
        guard let observation,
              let focused = focusedElement() else {
            unverifiedTracker.reset()
            if skippingVerification {
                return resolveSkipPoll(acceptance: .unknown)
            }
            return .unknown
        }

        let targetMatches = CFEqual(focused, observation.element)
        let attributes = DictateAXTextAttributes.read(from: focused, includingRole: false)
        let acceptance = DictatePasteEvidenceDecision.acceptance(
            targetMatches: targetMatches,
            pastedText: text,
            previousValue: observation.value,
            currentValue: attributes.value,
            previousSelectedRange: observation.selectedRange,
            currentSelectedRange: attributes.selectedRange,
            textIsTerminalOutput: observation.textIsTerminalOutput
        )
        if acceptance == .accepted {
            unverifiedTracker.reset()
            return .accepted
        }
        if skippingVerification {
            return resolveSkipPoll(acceptance: acceptance)
        }
        if unverifiedTracker.note(
            acceptance: acceptance,
            targetMatches: targetMatches
        ) {
            log("Dictate paste accepted without accessibility confirmation")
            unverifiedTracker.reset()
            shortCircuitFired = true
            return .accepted
        }
        return acceptance
    }

    /// Resolves one skip-mode tripwire poll. Evidence .accepted never
    /// reaches here (it returns conclusively above). Otherwise the last
    /// poll decides: a sustained contradiction (.rejected with a full
    /// settle behind it) falls back honestly, while anything else accepts —
    /// including an early .rejected ~15ms after posting, which usually
    /// means the app hasn't processed the paste yet rather than failed it.
    private func resolveSkipPoll(
        acceptance: DictatePasteAcceptance
    ) -> DictatePasteAcceptance {
        let isLastPoll = skipPollCounter.note()
        if acceptance == .rejected, isLastPoll {
            return .rejected
        }
        if isLastPoll {
            log("Dictate paste accepted by short verification")
            shortCircuitFired = true
            return .accepted
        }
        return .unknown
    }

    func escalateRejectedShortVerification() -> Bool {
        guard skippingVerification else { return false }
        skippingVerification = false
        shortCircuitFired = false
        unverifiedTracker.reset()
        skipPollCounter.reset()
        log("Dictate short verification saw no change yet; confirming with full verification")
        return true
    }

    func reset() {
        observation = nil
        unverifiedTracker.reset()
        currentBundleID = nil
        skippingVerification = false
        skipPollCounter.reset()
        shortCircuitFired = false
    }

    private static let streaksKey = "super.dictate.verify-streaks"
    private static let runsKey = "super.dictate.verify-runs"
    private static let conclusiveKey = "super.dictate.verify-conclusive"

    private static func loadMemory(
        from userDefaults: UserDefaults
    ) -> DictateAppVerificationMemory {
        var memory = DictateAppVerificationMemory()
        if let streaks = userDefaults.dictionary(forKey: streaksKey) as? [String: Int] {
            for (key, value) in streaks {
                memory.streaks[key] = value
            }
        }
        if let runs = userDefaults.dictionary(forKey: runsKey) as? [String: Int] {
            for (key, value) in runs {
                memory.runs[key] = value
            }
        }
        if let conclusive = userDefaults.dictionary(forKey: conclusiveKey) as? [String: Int] {
            for (key, value) in conclusive {
                memory.consecutiveConclusive[key] = value
            }
        }
        return memory
    }

    private static func saveMemory(
        _ memory: DictateAppVerificationMemory,
        to userDefaults: UserDefaults
    ) {
        userDefaults.set(memory.streaks, forKey: streaksKey)
        userDefaults.set(memory.runs, forKey: runsKey)
        userDefaults.set(memory.consecutiveConclusive, forKey: conclusiveKey)
    }

    private func focusedElement() -> AXUIElement? {
        DictateAXElementResolver.focusedElement()
    }

}
