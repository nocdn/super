import AppKit
import Carbon
import Combine
import SwiftUI

/// Agent Quota Usage: a gauge in the menu bar whose popover shows how much of
/// the Codex, Claude Code, and Antigravity rate limits is left. Refreshes every
/// two minutes in the background and again whenever the popover opens, as long
/// as each service's own rate limit allows it.
@MainActor
final class AgentQuotaUsageController: NSObject, ObservableObject, NSPopoverDelegate {
    static let shared = AgentQuotaUsageController()

    struct ProviderState: Equatable {
        var usage: AgentQuotaUsage?
        var updatedAt: Date?
        var error: AgentQuotaError?
        /// Set while the service has rate-limited us; no requests go out before it.
        var retryAt: Date?
    }

    @Published private(set) var states: [AgentQuotaProvider: ProviderState] = [:]
    @Published private(set) var isRefreshing = false
    /// Drives the refresh button's spinner: a refresh someone can see, or a
    /// stand-in spin for a press that had to be queued behind the rate limits.
    @Published private(set) var isSpinning = false
    @Published private(set) var lastUpdated: Date?
    @Published private(set) var isRenewingClaudeLogin = false
    /// The last background renewal of an expired login did not work.
    @Published private(set) var claudeLoginRenewalFailed = false

    private static let refreshInterval: TimeInterval = 2 * 60
    /// Tabler's gauge, a template vector in Assets.xcassets.
    private static let iconName = "AgentQuotaMenuBarIcon"
    private static let iconSize = NSSize(width: 17, height: 17)
    /// Used when a 429 does not say how long to wait.
    private static let defaultRateLimitBackoff: TimeInterval = 60
    /// One background renewal per expiry, not a loop when it cannot help.
    private static let loginRenewalCooldown: TimeInterval = 10 * 60

    private var isEnabled = false
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var previousApplication: NSRunningApplication?
    private var refreshTimer: Timer?
    private var refreshTask: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?
    private var rateLimitRetryTimer: Timer?
    private var queuedRefreshTimer: Timer?
    private var outsideClickMonitor: Any?
    private var appSwitchObserver: NSObjectProtocol?
    private let popoverKeys = AgentQuotaPopoverKeys()
    private var refreshIsVisible = false
    private var refreshStartedAt: Date?
    private var lastRefreshDuration: TimeInterval = 0.6
    private var standInSpinActive = false
    private var lastLoginRenewalAttempt: Date?
    private var refreshAfterLoginRenewal = false

    private override init() {
        super.init()
        popoverKeys.onKey = { [weak self] key in
            switch key {
            case .escape: self?.popover?.performClose(nil)
            case .refresh: self?.refreshFromButton()
            }
        }
    }

    func setEnabled(_ enabled: Bool) {
        guard isEnabled != enabled else { return }
        isEnabled = enabled
        if enabled {
            installStatusItem()
            startRefreshing()
            SuperLog.info("agent quota usage enabled")
        } else {
            stopRefreshing()
            popover?.close()
            removeStatusItem()
            SuperLog.info("agent quota usage disabled")
        }
    }

    /// Opens the popover with a fresh fetch, or closes it if it is open.
    func togglePopover() {
        guard isEnabled else { return }
        if let popover, popover.isShown {
            popover.performClose(nil)
        } else {
            showPopover()
        }
    }

    /// Anthropic's usage endpoint only allows a few calls in a short burst,
    /// and Antigravity queries through the `agy` CLI, so opening the popover
    /// repeatedly reuses numbers that are still fresh.
    private static func minimumRequestInterval(for provider: AgentQuotaProvider) -> TimeInterval {
        switch provider {
        case .codex: return 15
        case .claudeCode: return 60
        case .antigravity: return 60
        }
    }

    /// When a provider may be asked again: after a rate limit lifts, or once
    /// a good fetch is older than its quiet period. `nil` means now.
    private func nextRequestDate(for provider: AgentQuotaProvider) -> Date? {
        guard let state = states[provider] else { return nil }
        if let retryAt = state.retryAt {
            return retryAt
        }
        // Only a good fetch earns the quiet period; a failed one may retry.
        guard state.error == nil, let updatedAt = state.updatedAt else { return nil }
        return updatedAt.addingTimeInterval(Self.minimumRequestInterval(for: provider))
    }

    /// The refresh button and R key. Refreshes for real when the rate limits
    /// allow it. Otherwise it spins for as long as a real refresh takes, then
    /// quietly refreshes in the background as soon as a provider may be
    /// asked again, so a press always feels like it worked.
    func refreshFromButton() {
        guard isEnabled, !isSpinning else { return }
        if refreshTask == nil {
            refresh(reason: "button", renewsExpiredLogin: true)
            if refreshTask != nil { return }
            queueQuietRefresh()
        }
        // Throttled, or only a quiet background refresh is running.
        standInSpinActive = true
        updateSpinner()
        let duration = min(max(lastRefreshDuration, 0.3), 1.5)
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            guard let self else { return }
            self.standInSpinActive = false
            self.lastUpdated = Date()
            self.updateSpinner()
        }
    }

    private func queueQuietRefresh() {
        guard queuedRefreshTimer == nil else { return }
        let earliest = AgentQuotaProvider.allCases.compactMap { nextRequestDate(for: $0) }.min() ?? Date()
        let timer = Timer(fire: max(earliest, Date()), interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.queuedRefreshTimer = nil
                self?.refresh(reason: "queued button", visible: false)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        queuedRefreshTimer = timer
        SuperLog.info("agent quota refresh queued; firesAt=\(timer.fireDate)")
    }

    private func updateSpinner() {
        let spinning = standInSpinActive || (refreshTask != nil && refreshIsVisible)
        if isSpinning != spinning {
            isSpinning = spinning
        }
    }

    /// `renewsExpiredLogin` skips the renewal cooldown: someone pressed
    /// refresh, so an expired Claude Code login is renewed right away.
    func refresh(reason: String, visible: Bool = true, renewsExpiredLogin: Bool = false) {
        guard isEnabled, refreshTask == nil else { return }
        let now = Date()
        let due = AgentQuotaProvider.allCases.filter { provider in
            nextRequestDate(for: provider).map { $0 <= now } ?? true
        }
        guard !due.isEmpty else {
            SuperLog.info("agent quota refresh skipped; reason=\(reason); every provider is fresh or rate-limited")
            return
        }
        // A real refresh covers any button press still waiting.
        queuedRefreshTimer?.invalidate()
        queuedRefreshTimer = nil
        isRefreshing = true
        refreshIsVisible = visible
        refreshStartedAt = Date()
        SuperLog.info("agent quota refresh started; reason=\(reason); providers=\(due.map(\.rawValue).joined(separator: ","))")
        refreshTask = Task { [weak self] in
            await withTaskGroup(of: (AgentQuotaProvider, Result<AgentQuotaUsage, AgentQuotaError>).self) { group in
                for provider in due {
                    group.addTask {
                        do {
                            return (provider, .success(try await AgentQuotaUsageClient.fetch(provider)))
                        } catch let error as AgentQuotaError {
                            return (provider, .failure(error))
                        } catch {
                            return (provider, .failure(.network))
                        }
                    }
                }
                for await (provider, result) in group where !Task.isCancelled {
                    self?.apply(result, for: provider, renewsExpiredLogin: renewsExpiredLogin)
                }
            }
            guard !Task.isCancelled else { return }
            self?.finishRefresh()
        }
        updateSpinner()
    }

    private func apply(
        _ result: Result<AgentQuotaUsage, AgentQuotaError>,
        for provider: AgentQuotaProvider,
        renewsExpiredLogin: Bool
    ) {
        var state = states[provider] ?? ProviderState()
        switch result {
        case .success(let usage):
            state = ProviderState(usage: usage, updatedAt: Date())
            if provider == .claudeCode {
                claudeLoginRenewalFailed = false
            }
        case .failure(let error):
            // Keep the last good numbers on a transient failure, but drop them
            // once the login or CLI is gone so stale quota is not shown as current.
            if error == .notLoggedIn || error == .loginExpired || error == .notInstalled {
                state.usage = nil
                state.updatedAt = nil
            }
            state.error = error
            state.retryAt = nil
            if case .rateLimited(let retryAfter) = error {
                // Asking again during the cooldown only extends it, so hold
                // off until the service says it is fine, then retry once.
                let retryAt = Date().addingTimeInterval((retryAfter ?? Self.defaultRateLimitBackoff) + 1)
                state.retryAt = retryAt
                scheduleRateLimitRetry(at: retryAt)
            }
            SuperLog.warning("agent quota fetch failed; provider=\(provider.rawValue); error=\(error)")
            if provider == .claudeCode, error == .loginExpired {
                renewClaudeLoginIfNeeded(force: renewsExpiredLogin)
            }
        }
        states[provider] = state
    }

    private func scheduleRateLimitRetry(at date: Date) {
        if let existing = rateLimitRetryTimer, existing.isValid, existing.fireDate >= date {
            return
        }
        rateLimitRetryTimer?.invalidate()
        let timer = Timer(fire: date, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.rateLimitRetryTimer = nil
                self?.refresh(reason: "rate-limit retry")
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        rateLimitRetryTimer = timer
    }

    private func finishRefresh() {
        refreshTask = nil
        isRefreshing = false
        if let refreshStartedAt {
            lastRefreshDuration = Date().timeIntervalSince(refreshStartedAt)
        }
        refreshStartedAt = nil
        updateSpinner()
        lastUpdated = Date()
        updateToolTip()
        SuperLog.info("agent quota refresh finished; \(statusItem?.button?.toolTip ?? "no status item")")
        if refreshAfterLoginRenewal {
            refreshAfterLoginRenewal = false
            refresh(reason: "login renewed")
        }
    }

    /// Claude Code's login lasts a few hours and is only renewed when Claude
    /// Code runs, so run it once in the background and ask again. `force`
    /// skips the cooldown for a refresh someone asked for.
    private func renewClaudeLoginIfNeeded(force: Bool = false) {
        guard !isRenewingClaudeLogin else { return }
        if !force, let lastLoginRenewalAttempt,
           Date().timeIntervalSince(lastLoginRenewalAttempt) < Self.loginRenewalCooldown {
            return
        }
        lastLoginRenewalAttempt = Date()
        isRenewingClaudeLogin = true
        SuperLog.info("agent quota renewing Claude Code login; forced=\(force)")
        Task { [weak self] in
            let failure = await AgentQuotaUsageClient.renewClaudeLogin()
            guard let self else { return }
            self.isRenewingClaudeLogin = false
            self.claudeLoginRenewalFailed = failure != nil
            if let failure {
                SuperLog.warning("agent quota Claude Code login renewal failed; \(failure)")
            } else {
                SuperLog.info("agent quota Claude Code login renewal finished")
            }
            guard failure == nil, self.isEnabled else { return }
            if self.refreshTask == nil {
                self.refresh(reason: "login renewed")
            } else {
                self.refreshAfterLoginRenewal = true
            }
        }
    }

    // MARK: Background refresh

    private func startRefreshing() {
        refresh(reason: "enabled")
        let timer = Timer(timeInterval: Self.refreshInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refresh(reason: "timer")
            }
        }
        timer.tolerance = 10
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refresh(reason: "wake")
            }
        }
    }

    private func stopRefreshing() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        rateLimitRetryTimer?.invalidate()
        rateLimitRetryTimer = nil
        queuedRefreshTimer?.invalidate()
        queuedRefreshTimer = nil
        standInSpinActive = false
        refreshAfterLoginRenewal = false
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        refreshTask?.cancel()
        refreshTask = nil
        isRefreshing = false
        updateSpinner()
    }

    // MARK: Status item

    private func installStatusItem() {
        guard statusItem == nil else { return }
        // A touch narrower than a square item so the gauge sits snugly.
        let item = NSStatusBar.system.statusItem(withLength: NSStatusBar.system.thickness - 2)
        guard let button = item.button else {
            NSStatusBar.system.removeStatusItem(item)
            SuperLog.error("agent quota status item has no button")
            return
        }
        let image = NSImage(named: Self.iconName)?.copy() as? NSImage
        image?.size = Self.iconSize
        image?.isTemplate = true
        image?.accessibilityDescription = "Agent Quota Usage"
        button.image = image
        // Shares the feature-item identifier so Super's own popovers keep
        // anchoring to the main menu bar icon.
        button.identifier = FeatureStatusItems.buttonIdentifier
        button.target = self
        button.action = #selector(statusItemClicked(_:))
        button.sendAction(on: [.leftMouseUp])
        statusItem = item
        updateToolTip()
    }

    private func removeStatusItem() {
        guard let statusItem else { return }
        NSStatusBar.system.removeStatusItem(statusItem)
        self.statusItem = nil
    }

    @objc private func statusItemClicked(_ sender: Any?) {
        togglePopover()
    }

    private func updateToolTip() {
        let parts = AgentQuotaProvider.allCases.compactMap { provider -> String? in
            guard let usage = states[provider]?.usage else { return nil }
            let windows = [
                usage.fiveHour.map { "5hr \($0.remainingPercent)%" },
                usage.weekly.map { "weekly \($0.remainingPercent)%" },
            ].compactMap { $0 }
            return ([provider.shortTitle] + windows).joined(separator: " ")
        }
        let toolTip = parts.isEmpty ? "Agent Quota Usage" : parts.joined(separator: " · ")
        statusItem?.button?.toolTip = toolTip
        statusItem?.button?.setAccessibilityLabel(toolTip)
    }

    // MARK: Popover

    private func showPopover() {
        guard let button = statusItem?.button else {
            SuperLog.warning("agent quota popover skipped; status item button not found")
            return
        }
        refresh(reason: "popover")

        let host = NSHostingController(rootView: AgentQuotaUsageView(controller: self))
        // Sized by hand. Letting SwiftUI animate the popover window to a new
        // height (an error line appearing mid-refresh) overflowed the stack
        // inside the popover's glass rendering and crashed Super.
        host.sizingOptions = []

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        popover.contentViewController = host
        popover.contentSize = NSSize(width: AgentQuotaUsageView.width, height: max(host.view.fittingSize.height, 1))
        self.popover = popover

        // The popover takes keyboard focus while the current app stays
        // frontmost. Remember it in case Super is later activated explicitly.
        let frontmost = NSWorkspace.shared.frontmostApplication
        previousApplication = frontmost == NSRunningApplication.current ? nil : frontmost
        MenuBarPopoverPresenter.show(popover, from: button)
        button.highlight(true)
        installDismissalHandlers()
    }

    /// Close on outside clicks or app switches, and hold Escape and R as
    /// hotkeys for the lifetime of the popover.
    private func installDismissalHandlers() {
        removeDismissalHandlers()
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.popover?.performClose(nil)
            }
        }
        appSwitchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                guard let self, let app, app != NSRunningApplication.current,
                      app != self.previousApplication else { return }
                self.popover?.performClose(nil)
            }
        }
        popoverKeys.register()
    }

    private func removeDismissalHandlers() {
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
        if let appSwitchObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(appSwitchObserver)
            self.appSwitchObserver = nil
        }
        popoverKeys.unregister()
    }

    /// Follows the content's height outside SwiftUI's update pass and without
    /// animating the popover window.
    fileprivate func popoverContentHeightChanged(_ height: CGFloat) {
        guard height.isFinite, height > 0 else { return }
        DispatchQueue.main.async { [weak self] in
            guard let popover = self?.popover, popover.isShown else { return }
            let size = NSSize(width: AgentQuotaUsageView.width, height: height.rounded(.up))
            guard popover.contentSize != size else { return }
            popover.animates = false
            popover.contentSize = size
            popover.animates = true
        }
    }

    func popoverDidClose(_ notification: Notification) {
        guard popover === notification.object as? NSPopover else { return }
        popover = nil
        statusItem?.button?.highlight(false)
        removeDismissalHandlers()
        // Hand focus back to whatever the user was in, unless they already
        // moved to another app.
        if NSWorkspace.shared.frontmostApplication == NSRunningApplication.current,
           let previousApplication, !previousApplication.isTerminated {
            NSApp.yieldActivation(to: previousApplication)
            previousApplication.activate()
        }
        previousApplication = nil
    }
}

// MARK: - Popover content

private struct AgentQuotaUsageView: View {
    static let width: CGFloat = 280
    static let padding: CGFloat = 14

    @ObservedObject var controller: AgentQuotaUsageController

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(AgentQuotaProvider.allCases) { provider in
                AgentQuotaProviderSection(
                    provider: provider,
                    state: controller.states[provider],
                    isRefreshing: controller.isRefreshing,
                    isRenewingLogin: provider == .claudeCode && controller.isRenewingClaudeLogin,
                    loginRenewalFailed: provider == .claudeCode && controller.claudeLoginRenewalFailed
                )
            }

            Divider()

            HStack(spacing: 6) {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    Text(updatedText(now: context.date))
                        .font(.system(size: NSFont.smallSystemFontSize))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    controller.refreshFromButton()
                } label: {
                    if controller.isSpinning {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.7)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .medium))
                    }
                }
                .buttonStyle(AgentQuotaCornerButtonStyle())
                .disabled(controller.isSpinning)
                .help("Refresh now (R)")
            }
            // Tuck the refresh tile into the popover's bottom-right corner.
            .padding(.trailing, AgentQuotaCornerButtonStyle.trailingInset - Self.padding)
            .padding(.bottom, AgentQuotaCornerButtonStyle.bottomInset - Self.padding)
            // The tile is taller than the text; pull the row up so the text
            // sits as close under the divider as the sections sit above it.
            .padding(.top, -(AgentQuotaCornerButtonStyle.size - NSFont.smallSystemFontSize) / 2)
        }
        .padding(Self.padding)
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            controller.popoverContentHeightChanged(height)
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func updatedText(now: Date) -> String {
        guard let lastUpdated = controller.lastUpdated else {
            return controller.isRefreshing ? "Checking…" : "Not checked yet"
        }
        if now.timeIntervalSince(lastUpdated) < 60 {
            return "Updated just now"
        }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return "Updated \(formatter.localizedString(for: lastUpdated, relativeTo: now))"
    }
}

/// A square tile for the popover's bottom-right corner. Its outer corner
/// follows the popover's own curve; the other three are tighter.
private struct AgentQuotaCornerButtonStyle: ButtonStyle {
    static let size: CGFloat = 26
    /// Gaps between the tile and the popover's right and bottom edges.
    static let trailingInset: CGFloat = 9
    static let bottomInset: CGFloat = 6
    /// Rounder than the other three so it echoes the popover's own corner.
    static let outerRadius: CGFloat = 13
    static let innerRadius: CGFloat = 5

    func makeBody(configuration: Configuration) -> some View {
        AgentQuotaCornerButton(configuration: configuration)
    }
}

private struct AgentQuotaCornerButton: View {
    let configuration: ButtonStyle.Configuration
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    var body: some View {
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: AgentQuotaCornerButtonStyle.innerRadius,
            bottomLeadingRadius: AgentQuotaCornerButtonStyle.innerRadius,
            bottomTrailingRadius: AgentQuotaCornerButtonStyle.outerRadius,
            topTrailingRadius: AgentQuotaCornerButtonStyle.innerRadius,
            style: .continuous
        )
        let held = configuration.isPressed && isEnabled
        let opacity = held ? 0.14 : (isHovered && isEnabled ? 0.1 : 0)
        configuration.label
            .foregroundStyle(.secondary)
            .frame(width: AgentQuotaCornerButtonStyle.size, height: AgentQuotaCornerButtonStyle.size)
            .background(Color.primary.opacity(opacity), in: shape)
            .contentShape(shape)
            .animation(.easeOut(duration: 0.12), value: isHovered)
            .animation(.easeOut(duration: 0.06), value: held)
            .onHover { isHovered = $0 }
    }
}

private struct AgentQuotaProviderSection: View {
    let provider: AgentQuotaProvider
    let state: AgentQuotaUsageController.ProviderState?
    let isRefreshing: Bool
    let isRenewingLogin: Bool
    let loginRenewalFailed: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(provider.iconName)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: provider.iconSize, height: provider.iconSize)
                    .frame(width: 16, height: 16)
                    .accessibilityHidden(true)
                Text(provider.title)
                    .font(.system(size: NSFont.systemFontSize, weight: .semibold))
            }

            if let usage = state?.usage {
                if let fiveHour = usage.fiveHour {
                    AgentQuotaWindowRow(title: "5-hour", window: fiveHour)
                }
                if let weekly = usage.weekly {
                    AgentQuotaWindowRow(title: "Weekly", window: weekly)
                }
            }

            if let error = state?.error {
                Label(errorText(error), systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: NSFont.smallSystemFontSize))
                    .foregroundStyle(state?.usage == nil && !isRenewingLogin ? Color(nsColor: .systemRed) : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if state == nil {
                Text(isRefreshing ? "Loading…" : "No data yet")
                    .font(.system(size: NSFont.smallSystemFontSize))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private extension AgentQuotaProviderSection {
    /// The error, plus when the shown numbers are from and when it retries.
    func errorText(_ error: AgentQuotaError) -> String {
        if error == .loginExpired, isRenewingLogin {
            return "Login expired. Renewing it…"
        }
        if error == .loginExpired, provider == .claudeCode, loginRenewalFailed {
            return "Login expired and couldn’t be renewed. Press refresh to try again, or send a message in Claude Code."
        }
        var parts = [error.message(for: provider)]
        if let retryAt = state?.retryAt, retryAt > Date() {
            parts.append("Retrying at \(retryAt.formatted(date: .omitted, time: .shortened)).")
        }
        if state?.usage != nil, let updatedAt = state?.updatedAt {
            parts.append("Showing numbers from \(updatedAt.formatted(date: .omitted, time: .shortened)).")
        }
        return parts.joined(separator: " ")
    }
}

private extension AgentQuotaProvider {
    /// Provider icons in Assets.xcassets.
    var iconName: String {
        switch self {
        case .codex: return "CodexIcon"
        case .claudeCode: return "ClaudeCodeIcon"
        case .antigravity: return "AntigravityIcon"
        }
    }

    /// Claude's and Google's marks fill their whole canvas while the Codex
    /// cloud has a margin, so they draw smaller to look the same size.
    var iconSize: CGFloat {
        switch self {
        case .codex: return 16
        case .claudeCode: return 13
        case .antigravity: return 13
        }
    }
}

private struct AgentQuotaWindowRow: View {
    let title: String
    let window: AgentQuotaWindow
    @State private var isHovered = false

    private static let rowFontSize = NSFont.systemFontSize
    /// Half a point under the title so the heavier weight reads the same size.
    private static let percentFontSize: CGFloat = 12.5

    private var tint: Color {
        switch window.remainingPercent {
        case ..<15: return Color(nsColor: .systemRed)
        case ..<40: return Color(nsColor: .systemOrange)
        default: return Color(nsColor: .systemGreen)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(.system(size: Self.rowFontSize))
                Spacer()
                Text("\(window.remainingPercent)% left")
                    .font(.system(size: Self.percentFontSize, weight: .medium))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .animation(.snappy(duration: 0.2), value: window.remainingPercent)
            }

            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    Capsule()
                        .fill(tint)
                        .frame(width: proxy.size.width * CGFloat(window.remainingPercent) / 100)
                        .animation(.easeOut(duration: 0.25), value: window.remainingPercent)
                }
            }
            .frame(height: 5)

            if let resetsAt = window.resetsAt {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    Text(
                        isHovered
                            ? Self.exactResetText(resetsAt, now: context.date)
                            : Self.resetText(resetsAt, now: context.date)
                    )
                    .font(.system(size: NSFont.smallSystemFontSize))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    // Swap straight to the exact time and back, no cross-fade.
                    .transaction { $0.animation = nil }
                }
            }
        }
        // Hovering anywhere on the title, bar or reset line shows the exact time.
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
    }

    /// "Resets in 2h 14m" within a day, otherwise "Resets in 6 days".
    static func resetText(_ date: Date, now: Date) -> String {
        let seconds = date.timeIntervalSince(now)
        guard seconds > 0 else { return "Resets now" }
        let minutes = Int(seconds / 60)
        if minutes < 1 { return "Resets in under a minute" }
        if minutes < 24 * 60 {
            let hours = minutes / 60
            let remainder = minutes % 60
            if hours == 0 { return "Resets in \(remainder)m" }
            return remainder == 0 ? "Resets in \(hours)h" : "Resets in \(hours)h \(remainder)m"
        }
        let days = minutes / (24 * 60)
        return days == 1 ? "Resets in 1 day" : "Resets in \(days) days"
    }

    /// "Resets today at 20:39", "Resets tomorrow at 06:59" or
    /// "Resets Tuesday 20 Oct at 10:16".
    static func exactResetText(_ date: Date, now: Date) -> String {
        let calendar = Calendar.current
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(date, inSameDayAs: now) {
            return "Resets today at \(time)"
        }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
           calendar.isDate(date, inSameDayAs: tomorrow) {
            return "Resets tomorrow at \(time)"
        }
        let day = date.formatted(.dateTime.weekday(.wide).day().month(.abbreviated))
        return "Resets \(day) at \(time)"
    }
}

// MARK: - Popover keys

/// Escape and R (or ⌘R) as Carbon hotkeys while the popover is open, for both
/// menu bar and keyboard opening.
private final class AgentQuotaPopoverKeys {
    enum Key: UInt32 {
        case escape = 1
        case refresh = 2
    }

    var onKey: ((Key) -> Void)?

    private static let signature: OSType = "SQPK".utf8.reduce(0) { ($0 << 8) + OSType($1) }
    private var eventHandler: EventHandlerRef?
    private var hotKeys: [EventHotKeyRef] = []

    func register() {
        guard hotKeys.isEmpty else { return }
        installEventHandlerIfNeeded()
        let bindings: [(Key, Int, Int)] = [
            (.escape, kVK_Escape, 0),
            (.refresh, kVK_ANSI_R, 0),
            (.refresh, kVK_ANSI_R, cmdKey),
        ]
        for (key, keyCode, modifiers) in bindings {
            var hotKey: EventHotKeyRef?
            let status = RegisterEventHotKey(
                UInt32(keyCode),
                UInt32(modifiers),
                EventHotKeyID(signature: Self.signature, id: key.rawValue),
                GetApplicationEventTarget(),
                OptionBits(kEventHotKeyNoOptions),
                &hotKey
            )
            if status == noErr, let hotKey {
                hotKeys.append(hotKey)
            } else {
                SuperLog.warning("agent quota popover key unavailable; key=\(key); status=\(status)")
            }
        }
    }

    func unregister() {
        for hotKey in hotKeys {
            UnregisterEventHotKey(hotKey)
        }
        hotKeys.removeAll()
    }

    fileprivate func handle(_ event: EventRef?) -> OSStatus {
        var hotKeyID = EventHotKeyID()
        guard let event,
              GetEventParameter(
                  event,
                  EventParamName(kEventParamDirectObject),
                  EventParamType(typeEventHotKeyID),
                  nil,
                  MemoryLayout<EventHotKeyID>.size,
                  nil,
                  &hotKeyID
              ) == noErr,
              hotKeyID.signature == Self.signature,
              let key = Key(rawValue: hotKeyID.id)
        else {
            return OSStatus(eventNotHandledErr)
        }
        DispatchQueue.main.async { [weak self] in
            self?.onKey?(key)
        }
        return noErr
    }

    private func installEventHandlerIfNeeded() {
        guard eventHandler == nil else { return }
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            agentQuotaPopoverKeyHandler,
            1,
            &eventType,
            Unmanaged.passUnretained(self).toOpaque(),
            &eventHandler
        )
        if status != noErr {
            SuperLog.error("could not install agent quota popover key handler; status=\(status)")
        }
    }
}

private let agentQuotaPopoverKeyHandler: EventHandlerUPP = { _, event, userData in
    guard let userData else { return OSStatus(eventNotHandledErr) }
    return Unmanaged<AgentQuotaPopoverKeys>.fromOpaque(userData).takeUnretainedValue().handle(event)
}
