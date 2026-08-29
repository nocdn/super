//
//  SettingsView.swift
//  Ecosystem MCP
//

import AppKit
import SharedUI
import SwiftUI

private enum SettingsLayout {
    static let windowWidth: CGFloat = 520
    static let windowHeight: CGFloat = 540
    static let horizontalPadding: CGFloat = 24
    static let contentWidth = windowWidth - (horizontalPadding * 2)
}

struct SettingsView: View {
    @State private var selectedTab = 0

    var body: some View {
        ScrollView {
            Group {
                switch selectedTab {
                case 0:
                    CalendarSettingsView()
                case 1:
                    RemindersSettingsView()
                case 2:
                    NotesSettingsView()
                case 3:
                    GeneralSettingsView()
                default:
                    EmptyView()
                }
            }
            .frame(
                minWidth: SettingsLayout.contentWidth,
                maxWidth: .infinity,
                alignment: .topLeading
            )
            .padding(SettingsLayout.horizontalPadding)
        }
        .frame(
            width: SettingsLayout.windowWidth,
            height: SettingsLayout.windowHeight,
            alignment: .top
        )
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Tab", selection: $selectedTab) {
                    Text("Calendar").tag(0)
                    Text("Reminders").tag(1)
                    Text("Notes").tag(2)
                    Text("General").tag(3)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
        }
        .settingsAvoidsInitialTextFieldFocus()
    }
}

private struct CalendarSettingsView: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var permissions = PermissionService.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SwitchSettingRow(
                isOn: $settings.calendarToolsEnabled,
                title: "Calendar tools",
                subtitle: "Makes Calendar read and write tools available to connected MCP clients."
            )

            PermissionSettingRow(
                title: "Calendar access",
                subtitle: "Full access is required to search, create, update, and delete events.",
                status: permissions.calendarStatus,
                requestAction: permissions.requestCalendarAccess,
                settingsAction: permissions.openCalendarPrivacySettings
            )

            SwitchSettingRow(
                isOn: $settings.calendarWriteEnabled,
                title: "Allow changes",
                subtitle: "Allows clients to create and update calendar events."
            )
            .disabled(!settings.calendarToolsEnabled)

            SwitchSettingRow(
                isOn: $settings.calendarDeleteEnabled,
                title: "Allow deleting events",
                subtitle: "Allows clients to permanently remove calendar events."
            )
            .disabled(!settings.calendarToolsEnabled || !settings.calendarWriteEnabled)

            SettingsMenuRow(
                title: "Default search window",
                subtitle: "Limits broad event searches unless a client requests an explicit date range.",
                selection: $settings.calendarLookAhead,
                menuWidth: 120
            ) {
                ForEach(CalendarLookAhead.allCases) { range in
                    Text(range.displayName).tag(range)
                }
            }
            .disabled(!settings.calendarToolsEnabled)
        }
        .frame(
            minWidth: SettingsLayout.contentWidth,
            maxWidth: .infinity,
            alignment: .leading
        )
        .onAppear {
            permissions.refresh()
        }
    }
}

private struct RemindersSettingsView: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var permissions = PermissionService.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SwitchSettingRow(
                isOn: $settings.reminderToolsEnabled,
                title: "Reminders tools",
                subtitle: "Makes Reminders read and write tools available to connected MCP clients."
            )

            PermissionSettingRow(
                title: "Reminders access",
                subtitle: "Full access is required to search, create, update, complete, and delete reminders.",
                status: permissions.remindersStatus,
                requestAction: permissions.requestRemindersAccess,
                settingsAction: permissions.openRemindersPrivacySettings
            )

            SwitchSettingRow(
                isOn: $settings.reminderWriteEnabled,
                title: "Allow changes",
                subtitle: "Allows clients to create, edit, and complete reminders."
            )
            .disabled(!settings.reminderToolsEnabled)

            SwitchSettingRow(
                isOn: $settings.reminderDeleteEnabled,
                title: "Allow deleting reminders",
                subtitle: "Allows clients to permanently remove reminders."
            )
            .disabled(!settings.reminderToolsEnabled || !settings.reminderWriteEnabled)

            SwitchSettingRow(
                isOn: $settings.includeCompletedReminders,
                title: "Include completed by default",
                subtitle: "Includes completed reminders when a client does not specify a completion filter."
            )
            .disabled(!settings.reminderToolsEnabled)
        }
        .frame(
            minWidth: SettingsLayout.contentWidth,
            maxWidth: .infinity,
            alignment: .leading
        )
        .onAppear {
            permissions.refresh()
        }
    }
}

private struct NotesSettingsView: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var permissions = PermissionService.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SwitchSettingRow(
                isOn: $settings.notesToolsEnabled,
                title: "Notes tools",
                subtitle: "Makes Apple Notes read and write tools available to connected MCP clients."
            )

            PermissionSettingRow(
                title: "Notes automation",
                subtitle: "Notes is controlled through Apple Events and requires Automation permission.",
                status: permissions.notesStatus,
                requestAction: permissions.requestNotesAccess,
                settingsAction: permissions.openAutomationPrivacySettings
            )

            SwitchSettingRow(
                isOn: $settings.notesWriteEnabled,
                title: "Allow changes",
                subtitle: "Allows clients to create, edit, and move notes."
            )
            .disabled(!settings.notesToolsEnabled)

            SwitchSettingRow(
                isOn: $settings.notesDeleteEnabled,
                title: "Allow deleting notes",
                subtitle: "Allows clients to permanently remove notes."
            )
            .disabled(!settings.notesToolsEnabled || !settings.notesWriteEnabled)

            TextFieldSettingRow(
                title: "Default folder",
                subtitle: "Optional Notes folder to use when a client creates a note without specifying one.",
                placeholder: "None",
                text: $settings.defaultNotesFolder
            )
            .disabled(!settings.notesToolsEnabled)
        }
        .frame(
            minWidth: SettingsLayout.contentWidth,
            maxWidth: .infinity,
            alignment: .leading
        )
        .onAppear {
            permissions.refresh()
        }
    }
}

private struct GeneralSettingsView: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var loginItemService = LoginItemService.shared
    @ObservedObject private var tunnelService = CloudflareTunnelService.shared
    @ObservedObject private var mcpServer = MCPServerService.shared
    @State private var tunnelToken = ""
    @State private var tunnelTokenError: String?
    @State private var clientTokenNotice: String?

    private var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { loginItemService.isEnabled },
            set: { loginItemService.setEnabled($0) }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SwitchSettingRow(
                isOn: launchAtLoginBinding,
                title: "Launch at login",
                subtitle: "Starts Ecosystem MCP automatically when you sign in to this Mac."
            )

            if loginItemService.requiresApproval {
                HStack {
                    SettingLabel(
                        title: "Login item approval required",
                        subtitle: "macOS requires approval before Ecosystem MCP can launch automatically."
                    )
                    Spacer()
                    Button("Open Login Items…") {
                        loginItemService.openLoginItemsSettings()
                    }
                }
            }

            if let errorMessage = loginItemService.lastErrorMessage {
                HStack(alignment: .top) {
                    SettingLabel(
                        title: "Launch at login error",
                        subtitle: errorMessage
                    )
                    Spacer()
                    Button("Open Login Items…") {
                        loginItemService.openLoginItemsSettings()
                    }
                }
            }

            SwitchSettingRow(
                isOn: $settings.startServerOnLaunch,
                title: "Start MCP server on launch",
                subtitle: "Starts the MCP listener whenever Ecosystem MCP is running."
            )

            HStack {
                SettingLabel(
                    title: "MCP server",
                    subtitle: mcpServer.lastMessage ?? mcpServer.localEndpoint
                )
                Spacer()
                Text(mcpServer.status.displayName)
                    .foregroundStyle(mcpServer.status == .running ? .settingsStatusGranted : .secondary)
                if mcpServer.status.isRunning {
                    Button("Stop") {
                        mcpServer.stop()
                    }
                } else {
                    Button("Start") {
                        mcpServer.start()
                    }
                }
            }

            SettingsMenuRow(
                title: "Network access",
                subtitle: networkAccessSubtitle,
                selection: $settings.serverNetworkAccess,
                menuWidth: 140
            ) {
                ForEach(ServerNetworkAccess.allCases) { access in
                    Text(access.displayName).tag(access)
                }
            }
            .disabled(settings.cloudflareTunnelEnabled)

            IntegerSettingRow(
                title: "Server port",
                subtitle: "Port used by the local Streamable HTTP MCP endpoint.",
                value: $settings.serverPort
            )

            SwitchSettingRow(
                isOn: $settings.requireAuthentication,
                title: "Require authentication",
                subtitle: authenticationSubtitle
            )
            .disabled(settings.cloudflareTunnelEnabled)

            MCPClientTokenRow(notice: $clientTokenNotice)

            SwitchSettingRow(
                isOn: $settings.auditToolCalls,
                title: "Audit tool calls",
                subtitle: "Records tool name, client, result, and timing without logging private payload contents."
            )

            HStack(spacing: 10) {
                Text("Cloudflare Tunnel")
                    .font(.headline)
                    .fontWeight(.medium)

                Rectangle()
                    .fill(Color(nsColor: .separatorColor))
                    .frame(height: 1)
            }

            SwitchSettingRow(
                isOn: $settings.cloudflareTunnelEnabled,
                title: "Use Cloudflare Tunnel",
                subtitle: "Publishes the localhost MCP server through a named Cloudflare Tunnel without opening an inbound port."
            )

            CloudflareTunnelStatusRow(service: tunnelService)
                .disabled(!settings.cloudflareTunnelEnabled)

            CloudflareTokenSettingRow(
                token: $tunnelToken,
                errorMessage: tunnelTokenError,
                service: tunnelService,
                saveAction: saveTunnelToken,
                removeAction: removeTunnelToken
            )
            .disabled(!settings.cloudflareTunnelEnabled)

            TextFieldSettingRow(
                title: "Public hostname",
                subtitle: "The Cloudflare hostname routed to this app, for example mcp.example.com.",
                placeholder: "mcp.example.com",
                text: $settings.cloudflarePublicHostname
            )
            .disabled(!settings.cloudflareTunnelEnabled)

            CloudflareRouteSettingRow(
                localOrigin: localOrigin,
                publicEndpoint: publicEndpoint,
                openDashboardAction: tunnelService.openCloudflareDashboard
            )
            .disabled(!settings.cloudflareTunnelEnabled)

            SwitchSettingRow(
                isOn: $settings.startCloudflareTunnelOnLaunch,
                title: "Start tunnel on launch",
                subtitle: "Starts cloudflared automatically when Ecosystem MCP starts and a tunnel token is configured."
            )
            .disabled(!settings.cloudflareTunnelEnabled)

            SwitchSettingRow(
                isOn: $settings.restartCloudflareTunnelOnFailure,
                title: "Restart tunnel after failure",
                subtitle: "Restarts cloudflared after an unexpected exit while Ecosystem MCP remains running."
            )
            .disabled(!settings.cloudflareTunnelEnabled)
        }
        .frame(
            minWidth: SettingsLayout.contentWidth,
            maxWidth: .infinity,
            alignment: .leading
        )
        .onAppear {
            loginItemService.refresh()
            tunnelService.refreshConfiguration()
        }
        .onChange(of: settings.cloudflareTunnelEnabled) { _, _ in
            tunnelService.settingsDidChange()
        }
        .onChange(of: settings.startCloudflareTunnelOnLaunch) { _, _ in
            tunnelService.settingsDidChange()
        }
        .onChange(of: settings.serverPort) { _, _ in
            mcpServer.restartIfNeeded()
        }
        .onChange(of: settings.serverNetworkAccess) { _, _ in
            mcpServer.restartIfNeeded()
        }
    }

    private var localOrigin: String {
        "http://localhost:\(settings.serverPort)"
    }

    private var publicEndpoint: String? {
        guard !settings.cloudflarePublicHostname.isEmpty else { return nil }
        return "https://\(settings.cloudflarePublicHostname)/mcp"
    }

    private var networkAccessSubtitle: String {
        if settings.cloudflareTunnelEnabled {
            return "Cloudflare Tunnel keeps the MCP listener on localhost; cloudflared makes the outbound connection."
        }

        switch settings.serverNetworkAccess {
        case .localhost:
            return "Binds only to this Mac."
        case .allInterfaces:
            return "Binds to every network interface. Only use this on a network you explicitly trust."
        }
    }

    private var authenticationSubtitle: String {
        if settings.cloudflareTunnelEnabled {
            return "Required while the MCP endpoint is published through Cloudflare."
        }
        return "Rejects MCP requests that do not present valid client credentials."
    }

    private func saveTunnelToken() {
        tunnelTokenError = nil
        do {
            try tunnelService.saveToken(tunnelToken)
            tunnelToken = ""
            if settings.cloudflareTunnelEnabled {
                tunnelService.start()
            }
        } catch {
            tunnelTokenError = error.localizedDescription
        }
    }

    private func removeTunnelToken() {
        tunnelTokenError = nil
        do {
            try tunnelService.removeToken()
            tunnelToken = ""
        } catch {
            tunnelTokenError = error.localizedDescription
        }
    }
}

private struct MCPClientTokenRow: View {
    @Binding var notice: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SettingLabel(
                    title: "Client token",
                    subtitle: "Bearer token for MCP clients. Stored privately in Application Support."
                )
                Spacer()
                Button("Copy") {
                    copyToken()
                }
                Button("Regenerate") {
                    regenerateToken()
                }
            }

            if let notice {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    private func copyToken() {
        do {
            let token = try MCPAuthTokenStore.loadOrCreate()
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(token, forType: .string)
            notice = "Copied to the clipboard."
        } catch {
            notice = error.localizedDescription
        }
    }

    private func regenerateToken() {
        do {
            let token = try MCPAuthTokenStore.regenerate()
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(token, forType: .string)
            notice = "Generated a new token and copied it."
            MCPServerService.shared.restartIfNeeded()
        } catch {
            notice = error.localizedDescription
        }
    }
}

private struct CloudflareTunnelStatusRow: View {
    @ObservedObject var service: CloudflareTunnelService

    var body: some View {
        HStack {
            SettingLabel(
                title: "Tunnel status",
                subtitle: statusSubtitle
            )
            Spacer()

            Text(service.status.displayName)
                .foregroundStyle(service.status.isHealthy ? .settingsStatusGranted : .secondary)

            if service.status == .cloudflaredMissing {
                Button("Install Guide…") {
                    service.openCloudflaredInstallGuide()
                }
            } else if isTunnelRunning {
                Button("Stop") {
                    service.stop()
                }
            } else {
                Button("Start") {
                    service.start()
                }
                .disabled(!service.hasToken)
            }
        }
    }

    private var isTunnelRunning: Bool {
        switch service.status {
        case .starting, .running, .connected:
            return true
        default:
            return false
        }
    }

    private var statusSubtitle: String {
        if let message = service.lastMessage, !message.isEmpty {
            return message
        }
        if let path = service.cloudflaredPath {
            return "Using \(path)."
        }
        return "Install cloudflared to connect this Mac to Cloudflare."
    }
}

private struct CloudflareTokenSettingRow: View {
    @Binding var token: String
    let errorMessage: String?
    @ObservedObject var service: CloudflareTunnelService
    let saveAction: () -> Void
    let removeAction: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SettingLabel(
                    title: "Tunnel token",
                    subtitle: tokenSubtitle
                )
                Spacer()

                SecureField(service.hasToken ? "Configured" : "Paste token", text: $token)
                    .frame(width: 150)
                    .settingsResignsFocusOnCommit()

                Button(service.hasToken ? "Replace" : "Save") {
                    saveAction()
                }
                .disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if service.hasToken {
                    Button("Remove") {
                        removeAction()
                    }
                }
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    private var tokenSubtitle: String {
        if service.hasToken {
            return "Configured in a private owner-only token file. Paste a new token to replace it."
        }
        return "Paste the named tunnel token or the full cloudflared command copied from Cloudflare."
    }
}

private struct CloudflareRouteSettingRow: View {
    let localOrigin: String
    let publicEndpoint: String?
    let openDashboardAction: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SettingLabel(
                    title: "Published application route",
                    subtitle: "In Cloudflare, point your public hostname at this local service URL."
                )
                Spacer()
                Button("Dashboard…") {
                    openDashboardAction()
                }
            }

            HStack(spacing: 8) {
                SettingLabel(
                    title: "Service URL",
                    subtitle: localOrigin,
                    subtitleFont: .system(.caption, design: .monospaced)
                )
                Spacer()
                Button("Copy") {
                    copyToPasteboard(localOrigin)
                }
            }

            if let publicEndpoint {
                HStack(spacing: 8) {
                    Text("MCP URL")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(publicEndpoint)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                    Button("Copy") {
                        copyToPasteboard(publicEndpoint)
                    }
                }
            }
        }
    }

    private func copyToPasteboard(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
}

private struct PermissionSettingRow: View {
    let title: String
    let subtitle: String
    let status: EcosystemPermissionStatus
    let requestAction: () -> Void
    let settingsAction: () -> Void

    var body: some View {
        HStack {
            SettingLabel(title: title, subtitle: subtitle)
            Spacer()

            Text(status.displayName)
                .foregroundStyle(status.isFullyAuthorized ? .settingsStatusGranted : .secondary)

            Button(actionTitle) {
                if shouldOpenSettings {
                    settingsAction()
                } else {
                    requestAction()
                }
            }
        }
    }

    private var shouldOpenSettings: Bool {
        switch status {
        case .authorized, .denied, .restricted, .unavailable:
            return true
        case .notDetermined, .writeOnly, .targetNotRunning:
            return false
        }
    }

    private var actionTitle: String {
        switch status {
        case .authorized:
            return "Manage…"
        case .denied, .restricted, .unavailable:
            return "Open Settings…"
        case .notDetermined, .writeOnly, .targetNotRunning:
            return "Request Access…"
        }
    }
}

private struct TextFieldSettingRow: View {
    let title: String
    let subtitle: String
    let placeholder: String
    @Binding var text: String

    var body: some View {
        HStack {
            SettingLabel(title: title, subtitle: subtitle)
            Spacer()
            TextField(placeholder, text: $text)
                .frame(width: 160)
                .settingsResignsFocusOnCommit()
        }
    }
}

private struct IntegerSettingRow: View {
    let title: String
    let subtitle: String
    @Binding var value: Int

    var body: some View {
        HStack {
            SettingLabel(title: title, subtitle: subtitle)
            Spacer()
            TextField(title, value: $value, format: .number.grouping(.never))
                .labelsHidden()
                .frame(width: 80, alignment: .trailing)
                .settingsResignsFocusOnCommit()
        }
    }
}
