//
//  EcosystemMCPApp.swift
//  Ecosystem MCP
//

import AppKit
import SwiftUI

@main
struct EcosystemMCPApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuBarContent()
        } label: {
            Label {
                Text("Ecosystem MCP")
            } icon: {
                Image(systemName: "point.3.connected.trianglepath.dotted")
            }
        }
        .menuBarExtraStyle(.menu)

        Window("Ecosystem MCP Settings", id: "settings") {
            SettingsView()
        }
        .defaultLaunchBehavior(.suppressed)
        .defaultSize(width: 520, height: 540)
        .windowToolbarStyle(.unified(showsTitle: false))
        .windowResizability(.contentSize)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        _ = AppSettings.shared
        _ = LoginItemService.shared
        PermissionService.shared.refresh()
        CloudflareTunnelService.shared.startOnLaunchIfNeeded()
        MCPServerService.shared.startOnLaunchIfNeeded()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        PermissionService.shared.refresh()
        LoginItemService.shared.refresh()
        CloudflareTunnelService.shared.refreshConfiguration()
    }

    func applicationWillTerminate(_ notification: Notification) {
        CloudflareTunnelService.shared.stop()
        MCPServerService.shared.stop()
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        false
    }
}
