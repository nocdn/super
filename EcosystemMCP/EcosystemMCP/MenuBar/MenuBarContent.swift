//
//  MenuBarContent.swift
//  Ecosystem MCP
//

import AppKit
import SwiftUI

struct MenuBarContent: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var permissions = PermissionService.shared
    @ObservedObject private var tunnelService = CloudflareTunnelService.shared
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var mcpServer = MCPServerService.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Calendar: \(permissions.calendarStatus.displayName)")
            Text("Reminders: \(permissions.remindersStatus.displayName)")
            Text("Notes: \(permissions.notesStatus.displayName)")

            Divider()

            Text("MCP: \(mcpServer.status.displayName)")
            if mcpServer.status.isRunning {
                Button("Stop MCP Server") {
                    mcpServer.stop()
                }
            } else {
                Button("Start MCP Server") {
                    mcpServer.start()
                }
            }
            Button("Copy MCP URL") {
                mcpServer.copyEndpointToPasteboard()
            }

            Divider()

            Text("Cloudflare: \(tunnelService.status.displayName)")

            if settings.cloudflareTunnelEnabled {
                if isTunnelRunning {
                    Button("Stop Cloudflare Tunnel") {
                        tunnelService.stop()
                    }
                } else {
                    Button("Start Cloudflare Tunnel") {
                        tunnelService.start()
                    }
                    .disabled(!tunnelService.hasToken)
                }
            }

            Divider()

            Button("Refresh Status") {
                permissions.refresh()
                tunnelService.refreshConfiguration()
            }

            Button("Settings…") {
                openWindow(id: "settings")
                SettingsWindowPresenter.bringToFront()
            }
            .keyboardShortcut(",", modifiers: .command)

            Divider()

            Button("Quit Ecosystem MCP") {
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q", modifiers: .command)
        }
    }

    private var isTunnelRunning: Bool {
        switch tunnelService.status {
        case .starting, .running, .connected:
            return true
        default:
            return false
        }
    }
}

@MainActor
private enum SettingsWindowPresenter {
    private static let windowTitle = "Ecosystem MCP Settings"
    private static let maximumAttempts = 10

    static func bringToFront(attempt: Int = 0) {
        if let window = NSApp.windows.first(where: { $0.title == windowTitle }) {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }

        guard attempt < maximumAttempts else {
            NSLog("Ecosystem MCP: settings window was not created in time")
            return
        }

        DispatchQueue.main.async {
            bringToFront(attempt: attempt + 1)
        }
    }
}
