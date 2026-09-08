//
//  MenuBarContent.swift
//  Ecosystem MCP
//

import AppKit
import SwiftUI

struct MenuBarContent: View {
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
                SettingsWindowController.shared.present()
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
