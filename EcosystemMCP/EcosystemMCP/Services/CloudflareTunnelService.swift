//
//  CloudflareTunnelService.swift
//  Ecosystem MCP
//

import AppKit
import Combine
import Foundation

nonisolated enum CloudflareTunnelStatus: Equatable, Sendable {
    case disabled
    case notConfigured
    case cloudflaredMissing
    case stopped
    case starting
    case running
    case connected
    case failed(String)

    var displayName: String {
        switch self {
        case .disabled: return "Off"
        case .notConfigured: return "Needs token"
        case .cloudflaredMissing: return "cloudflared missing"
        case .stopped: return "Stopped"
        case .starting: return "Starting…"
        case .running: return "Running"
        case .connected: return "Connected"
        case .failed: return "Error"
        }
    }

    var isHealthy: Bool {
        switch self {
        case .running, .connected:
            return true
        default:
            return false
        }
    }
}

@MainActor
final class CloudflareTunnelService: ObservableObject {
    static let shared = CloudflareTunnelService()

    @Published private(set) var status: CloudflareTunnelStatus = .stopped
    @Published private(set) var cloudflaredPath: String?
    @Published private(set) var hasToken = false
    @Published private(set) var lastMessage: String?

    private var process: Process?
    private var restartTask: Task<Void, Never>?
    private var shouldMaintainTunnel = false

    private init() {
        refreshConfiguration()
    }

    func refreshConfiguration() {
        cloudflaredPath = Self.findCloudflared()
        hasToken = CloudflareTokenStore.hasToken()

        guard AppSettings.shared.cloudflareTunnelEnabled else {
            if process?.isRunning != true {
                status = .disabled
            }
            return
        }

        guard cloudflaredPath != nil else {
            status = .cloudflaredMissing
            return
        }

        guard hasToken else {
            status = .notConfigured
            return
        }

        if process?.isRunning == true {
            if status == .starting || status == .stopped || status == .notConfigured {
                status = .running
            }
        } else if status.isHealthy || status == .starting {
            status = .stopped
        } else if case .failed = status {
            // Preserve the failure until another explicit start/refresh changes it.
        } else {
            status = .stopped
        }
    }

    func startOnLaunchIfNeeded() {
        refreshConfiguration()
        guard AppSettings.shared.cloudflareTunnelEnabled,
              AppSettings.shared.startCloudflareTunnelOnLaunch else {
            return
        }
        start()
    }

    func start() {
        guard process?.isRunning != true else { return }

        restartTask?.cancel()
        restartTask = nil
        shouldMaintainTunnel = true
        refreshConfiguration()

        guard AppSettings.shared.cloudflareTunnelEnabled else {
            status = .disabled
            return
        }
        guard let executablePath = cloudflaredPath else {
            status = .cloudflaredMissing
            return
        }
        guard hasToken, let tokenFileURL = CloudflareTokenStore.tokenFileURL else {
            status = .notConfigured
            return
        }

        lastMessage = nil
        status = .starting

        let process = Process()
        let outputPipe = Pipe()
        let errorPipe = Pipe()

        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = [
            "tunnel",
            "--no-autoupdate",
            "--loglevel",
            "info",
            "run",
            "--token-file",
            tokenFileURL.path,
        ]
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        outputPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            let text = String(decoding: data, as: UTF8.self)
            Task { @MainActor [weak self] in
                self?.consumeLog(text)
            }
        }

        errorPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            let text = String(decoding: data, as: UTF8.self)
            Task { @MainActor [weak self] in
                self?.consumeLog(text)
            }
        }

        process.terminationHandler = { [weak self] terminatedProcess in
            outputPipe.fileHandleForReading.readabilityHandler = nil
            errorPipe.fileHandleForReading.readabilityHandler = nil
            let code = terminatedProcess.terminationStatus
            Task { @MainActor [weak self] in
                self?.processDidTerminate(terminatedProcess, exitCode: code)
            }
        }

        do {
            try process.run()
            self.process = process
            status = .running
        } catch {
            outputPipe.fileHandleForReading.readabilityHandler = nil
            errorPipe.fileHandleForReading.readabilityHandler = nil
            self.process = nil
            shouldMaintainTunnel = false
            status = .failed(error.localizedDescription)
            lastMessage = error.localizedDescription
        }
    }

    func stop() {
        shouldMaintainTunnel = false
        restartTask?.cancel()
        restartTask = nil

        guard let process, process.isRunning else {
            self.process = nil
            refreshConfiguration()
            if AppSettings.shared.cloudflareTunnelEnabled && hasToken && cloudflaredPath != nil {
                status = .stopped
            }
            return
        }

        self.process = nil
        process.terminate()
        status = .stopped
    }

    func saveToken(_ rawToken: String) throws {
        let token = Self.extractToken(from: rawToken)
        let wasRunning = process?.isRunning == true
        if wasRunning {
            stop()
        }
        try CloudflareTokenStore.save(token)
        refreshConfiguration()
        if AppSettings.shared.cloudflareTunnelEnabled && wasRunning {
            scheduleStart(after: .milliseconds(350))
        }
    }

    func removeToken() throws {
        stop()
        try CloudflareTokenStore.remove()
        refreshConfiguration()
    }

    func settingsDidChange() {
        if !AppSettings.shared.cloudflareTunnelEnabled {
            stop()
            status = .disabled
            return
        }

        refreshConfiguration()
        if AppSettings.shared.startCloudflareTunnelOnLaunch,
           hasToken,
           cloudflaredPath != nil,
           process?.isRunning != true {
            start()
        }
    }

    func openCloudflareDashboard() {
        guard let url = URL(string: "https://dash.cloudflare.com/") else { return }
        NSWorkspace.shared.open(url)
    }

    func openCloudflaredInstallGuide() {
        guard let url = URL(string: "https://developers.cloudflare.com/tunnel/downloads/") else { return }
        NSWorkspace.shared.open(url)
    }

    private func consumeLog(_ text: String) {
        let lines = text
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .filter { !$0.isEmpty }

        guard let latest = lines.last else { return }
        lastMessage = Self.cleanedLogLine(latest)

        if lines.contains(where: { $0.localizedCaseInsensitiveContains("Registered tunnel connection") }) {
            status = .connected
        } else if lines.contains(where: { $0.localizedCaseInsensitiveContains("Starting tunnel") }),
                  status == .starting {
            status = .running
        }
    }

    private func processDidTerminate(_ terminatedProcess: Process, exitCode: Int32) {
        guard process === terminatedProcess else {
            return
        }
        process = nil

        if shouldMaintainTunnel,
           AppSettings.shared.cloudflareTunnelEnabled,
           AppSettings.shared.restartCloudflareTunnelOnFailure {
            status = .failed("cloudflared exited with status \(exitCode).")
            lastMessage = "cloudflared exited with status \(exitCode); restarting shortly."
            scheduleStart(after: .seconds(3))
            return
        }

        shouldMaintainTunnel = false
        refreshConfiguration()
        if AppSettings.shared.cloudflareTunnelEnabled && hasToken && cloudflaredPath != nil {
            status = .stopped
        }
    }

    private func scheduleStart(after delay: Duration) {
        restartTask?.cancel()
        restartTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.start()
        }
    }

    private static func findCloudflared() -> String? {
        let candidates = [
            "/opt/homebrew/bin/cloudflared",
            "/usr/local/bin/cloudflared",
            "/usr/bin/cloudflared",
        ]

        return candidates.first(where: {
            FileManager.default.isExecutableFile(atPath: $0)
        })
    }

    private static func extractToken(from rawValue: String) -> String {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let components = trimmed.split(whereSeparator: { $0.isWhitespace })
        if let token = components.first(where: { $0.hasPrefix("eyJ") }) {
            return String(token).trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
        }
        return trimmed
    }

    private static func cleanedLogLine(_ line: String) -> String {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count <= 220 {
            return trimmed
        }
        return String(trimmed.prefix(217)) + "…"
    }
}
