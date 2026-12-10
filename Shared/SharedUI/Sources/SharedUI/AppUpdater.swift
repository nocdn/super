import AppKit
import Combine
import Sparkle
import SwiftUI

/// Super's and Snap's in-app updates through Sparkle, each from its own
/// appcast published with the GitHub releases (Docs/releases.md). Only
/// release builds carry a feed (`SUFeedURL`, set by
/// Scripts/build-release.sh), so a local `./run.sh` build never offers to
/// replace itself with a published one and shows no update controls.
@MainActor
public final class AppUpdater: NSObject, ObservableObject {
    public static let shared = AppUpdater()

    /// Whether this build can update itself at all.
    public let isAvailable: Bool
    @Published public private(set) var canCheckForUpdates = false
    @Published public var automaticallyChecksForUpdates = false {
        didSet {
            guard let updater, updater.automaticallyChecksForUpdates != automaticallyChecksForUpdates else { return }
            updater.automaticallyChecksForUpdates = automaticallyChecksForUpdates
        }
    }

    private var controller: SPUStandardUpdaterController?
    private var updater: SPUUpdater? { controller?.updater }
    private var observation: AnyCancellable?

    override private init() {
        let info = Bundle.main.infoDictionary ?? [:]
        let feed = (info["SUFeedURL"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        let key = (info["SUPublicEDKey"] as? String) ?? ""
        isAvailable = feed.hasPrefix("https://") && !key.isEmpty
        super.init()
        guard isAvailable else { return }
        // Starting schedules Sparkle's daily background checks; its window
        // asks before anything is downloaded or installed.
        let controller = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: nil,
            userDriverDelegate: self
        )
        self.controller = controller
        automaticallyChecksForUpdates = controller.updater.automaticallyChecksForUpdates
        observation = controller.updater.publisher(for: \.canCheckForUpdates)
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.canCheckForUpdates = $0 }
    }

    /// Starts the updater at launch so scheduled checks run even before
    /// any update control is shown.
    public func start() {
        _ = isAvailable
    }

    /// "Check for Updates…": brings the menu bar app forward so Sparkle's
    /// window opens in front of whatever the user was doing.
    public func checkForUpdates() {
        guard let controller else { return }
        NSApp.activate()
        controller.checkForUpdates(nil)
    }
}

extension AppUpdater: SPUStandardUserDriverDelegate {
    // Both apps live in the menu bar without a Dock icon, so Sparkle's
    // gentle reminders keep a background check from stealing focus.
    nonisolated public var supportsGentleScheduledUpdateReminders: Bool { true }

    nonisolated public func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool,
        forUpdate update: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        guard handleShowingUpdate else { return }
        Task { @MainActor in NSApp.activate() }
    }
}

/// The "Check for Updates…" menu item; hidden in builds without a feed.
public struct CheckForUpdatesMenuButton: View {
    @ObservedObject private var updater = AppUpdater.shared

    public init() {}

    public var body: some View {
        if updater.isAvailable {
            Button("Check for Updates…") {
                updater.checkForUpdates()
            }
            .disabled(!updater.canCheckForUpdates)
        }
    }
}

/// Settings rows for updates: the automatic-check switch and a manual
/// check. Local development builds say why there is nothing to update.
public struct UpdateSettingsRows: View {
    @ObservedObject private var updater = AppUpdater.shared
    private let appName: String

    public init(appName: String) {
        self.appName = appName
    }

    public var body: some View {
        if updater.isAvailable {
            SwitchSettingRow(
                isOn: $updater.automaticallyChecksForUpdates,
                title: "Check for updates automatically",
                subtitle: "Looks for a new version of \(appName) once a day and asks before installing it."
            )

            HStack {
                SettingLabel(
                    title: "Version \(Self.version)",
                    subtitle: "Updates come from \(appName)'s GitHub releases, signed and notarized."
                )
                Spacer()
                Button("Check for Updates…") {
                    updater.checkForUpdates()
                }
                .disabled(!updater.canCheckForUpdates)
            }
        } else {
            SettingLabel(
                title: "Version \(Self.version)",
                subtitle: "This is a local build, so it doesn't update itself. Published releases do."
            )
        }
    }

    private static var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
    }
}
