//
//  MCPServerService.swift
//  Ecosystem MCP
//

import AppKit
import Combine
import Foundation
import Network

nonisolated enum MCPHandlerRuntime {
    static let handler = MCPProtocolHandler()
}

nonisolated enum MCPServerStatus: Equatable, Sendable {
    case stopped
    case starting
    case running
    case failed(String)

    var displayName: String {
        switch self {
        case .stopped: return "Stopped"
        case .starting: return "Starting…"
        case .running: return "Running"
        case .failed: return "Error"
        }
    }

    var isRunning: Bool {
        self == .running || self == .starting
    }
}

@MainActor
final class MCPServerService: ObservableObject {
    static let shared = MCPServerService()

    @Published private(set) var status: MCPServerStatus = .stopped
    @Published private(set) var lastMessage: String?
    @Published private(set) var boundPort: Int?

    private let httpServer = MCPHTTPServer()
    private var settingsCancellables = Set<AnyCancellable>()
    private var shouldRun = false

    var localEndpoint: String {
        let port = boundPort ?? AppSettings.shared.serverPort
        return "http://127.0.0.1:\(port)/mcp"
    }

    var publicEndpoint: String? {
        let hostname = AppSettings.shared.cloudflarePublicHostname
        guard !hostname.isEmpty else { return nil }
        return "https://\(hostname)/mcp"
    }

    private init() {
        httpServer.onRequest = { request in
            await MCPServerService.shared.handleHTTP(request)
        }

        AppSettings.shared.$serverPort
            .dropFirst()
            .sink { [weak self] _ in self?.restartIfNeeded() }
            .store(in: &settingsCancellables)
        AppSettings.shared.$serverNetworkAccess
            .dropFirst()
            .sink { [weak self] _ in self?.restartIfNeeded() }
            .store(in: &settingsCancellables)
        AppSettings.shared.$startServerOnLaunch
            .dropFirst()
            .sink { [weak self] enabled in
                if enabled {
                    self?.start()
                } else if self?.shouldRun == true {
                    self?.stop()
                }
            }
            .store(in: &settingsCancellables)
    }

    func startOnLaunchIfNeeded() {
        guard AppSettings.shared.startServerOnLaunch else { return }
        start()
    }

    func start() {
        shouldRun = true
        do {
            _ = try MCPAuthTokenStore.loadOrCreate()
        } catch {
            status = .failed(error.localizedDescription)
            lastMessage = error.localizedDescription
            return
        }

        httpServer.stop()
        status = .starting
        lastMessage = nil
        boundPort = nil

        let port = UInt16(AppSettings.shared.serverPort)
        let loopbackOnly = AppSettings.shared.serverNetworkAccess == .localhost
            || AppSettings.shared.cloudflareTunnelEnabled
        do {
            try httpServer.start(port: port, loopbackOnly: loopbackOnly)
            boundPort = AppSettings.shared.serverPort
            status = .running
            lastMessage = loopbackOnly
                ? "Listening on 127.0.0.1:\(AppSettings.shared.serverPort)/mcp"
                : "Listening on port \(AppSettings.shared.serverPort)/mcp"
        } catch {
            status = .failed(error.localizedDescription)
            lastMessage = error.localizedDescription
        }
    }

    func stop() {
        shouldRun = false
        httpServer.stop()
        boundPort = nil
        status = .stopped
        lastMessage = nil
    }

    func noteListenerFailure(_ message: String) {
        httpServer.stop()
        boundPort = nil
        status = .failed(message)
        lastMessage = message
    }

    func restartIfNeeded() {
        guard shouldRun || status.isRunning else { return }
        start()
    }

    func copyEndpointToPasteboard() {
        let value = publicEndpoint ?? localEndpoint
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    nonisolated func handleHTTP(_ request: MCPHTTPRequest) async -> MCPHTTPResponse {
        let snapshot = await MainActor.run { HTTPSettingsSnapshot.current() }

        if let origin = request.headers["origin"],
           !MCPHTTPPolicy.isAllowedOrigin(origin, publicHostname: snapshot.publicHostname) {
            return MCPHTTPResponse.text(403, "Forbidden origin\n")
        }

        if request.method == "OPTIONS" {
            return MCPHTTPPolicy.cors(
                MCPHTTPResponse(statusCode: 204, headers: ["Allow": "GET, POST, DELETE, OPTIONS"], body: Data()),
                origin: request.headers["origin"],
                publicHostname: snapshot.publicHostname
            )
        }

        switch (request.method, request.path) {
        case ("GET", "/"):
            return MCPHTTPPolicy.cors(
                MCPHTTPPolicy.rootResponse(snapshot: snapshot),
                origin: request.headers["origin"],
                publicHostname: snapshot.publicHostname
            )
        case ("GET", "/mcp"):
            return MCPHTTPPolicy.cors(
                MCPHTTPResponse.text(
                    405,
                    "Use POST JSON-RPC on /mcp.\n",
                    headers: ["Allow": "POST, DELETE, OPTIONS"]
                ),
                origin: request.headers["origin"],
                publicHostname: snapshot.publicHostname
            )
        case ("GET", "/health"):
            return MCPHTTPPolicy.cors(
                MCPHTTPResponse.text(200, "ok\n"),
                origin: request.headers["origin"],
                publicHostname: snapshot.publicHostname
            )
        case ("DELETE", "/mcp"):
            return MCPHTTPPolicy.cors(
                MCPHTTPResponse(statusCode: 204, headers: [:], body: Data()),
                origin: request.headers["origin"],
                publicHostname: snapshot.publicHostname
            )
        case ("POST", "/mcp"):
            break
        default:
            return MCPHTTPPolicy.cors(
                MCPHTTPResponse.text(404, "Not Found\n"),
                origin: request.headers["origin"],
                publicHostname: snapshot.publicHostname
            )
        }

        if snapshot.requireAuthentication {
            guard let token = MCPHTTPPolicy.bearerToken(from: request), MCPAuthTokenStore.matches(token) else {
                return MCPHTTPPolicy.cors(
                    MCPHTTPResponse.text(
                        401,
                        "Unauthorized\n",
                        headers: ["WWW-Authenticate": "Bearer realm=\"Ecosystem MCP\""]
                    ),
                    origin: request.headers["origin"],
                    publicHostname: snapshot.publicHostname
                )
            }
        }

        let handlerRequest = MCPHandlerRequest(
            body: request.body,
            clientName: request.headers["user-agent"] ?? request.remoteHost,
            protocolVersionHeader: request.headers["mcp-protocol-version"]
        )
        let result = await MCPHandlerRuntime.handler.handle(handlerRequest, settings: snapshot.session)
        return MCPHTTPPolicy.cors(
            MCPHTTPResponse(statusCode: result.statusCode, headers: result.headers, body: result.body),
            origin: request.headers["origin"],
            publicHostname: snapshot.publicHostname
        )
    }
}

nonisolated enum MCPHTTPPolicy {
    static func rootResponse(snapshot: HTTPSettingsSnapshot) -> MCPHTTPResponse {
        let authLine = snapshot.requireAuthentication
            ? "Authorization: Bearer <token from Ecosystem MCP Settings>"
            : "Authentication is off for this listener."
        let body = """
            Ecosystem MCP
            Calendar and Reminders tools over Streamable HTTP JSON-RPC.
            POST \(snapshot.localEndpoint)
            Health: GET /health

            \(authLine)
            """
        return MCPHTTPResponse.text(200, body)
    }

    static func bearerToken(from request: MCPHTTPRequest) -> String? {
        guard let header = request.headers["authorization"] else { return nil }
        let prefix = "Bearer "
        guard header.prefix(prefix.count).caseInsensitiveCompare(prefix) == .orderedSame else {
            return nil
        }
        let token = header.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    static func cors(
        _ response: MCPHTTPResponse,
        origin: String?,
        publicHostname: String
    ) -> MCPHTTPResponse {
        var headers = response.headers
        if let origin, isAllowedOrigin(origin, publicHostname: publicHostname) {
            headers["Access-Control-Allow-Origin"] = origin
            headers["Access-Control-Allow-Headers"] = "Authorization, Content-Type, MCP-Protocol-Version, Mcp-Session-Id"
            headers["Access-Control-Allow-Methods"] = "GET, POST, DELETE, OPTIONS"
            headers["Vary"] = "Origin"
        }
        return MCPHTTPResponse(statusCode: response.statusCode, headers: headers, body: response.body)
    }

    static func isAllowedOrigin(_ origin: String, publicHostname: String) -> Bool {
        guard let url = URL(string: origin), let host = url.host?.lowercased() else {
            return false
        }
        if host == "localhost" || host == "127.0.0.1" || host == "::1" {
            return true
        }
        if !publicHostname.isEmpty, host == publicHostname.lowercased() {
            return true
        }
        return false
    }
}

struct HTTPSettingsSnapshot: Sendable {
    var session: MCPSessionSettings
    var requireAuthentication: Bool
    var publicHostname: String
    var localEndpoint: String

    @MainActor
    static func current() -> HTTPSettingsSnapshot {
        let settings = AppSettings.shared
        let port = MCPServerService.shared.boundPort ?? settings.serverPort
        return HTTPSettingsSnapshot(
            session: MCPSessionSettings(
                calendarToolsEnabled: settings.calendarToolsEnabled,
                calendarWriteEnabled: settings.calendarWriteEnabled,
                calendarDeleteEnabled: settings.calendarDeleteEnabled,
                calendarLookAheadDays: settings.calendarLookAhead.rawValue,
                reminderToolsEnabled: settings.reminderToolsEnabled,
                reminderWriteEnabled: settings.reminderWriteEnabled,
                reminderDeleteEnabled: settings.reminderDeleteEnabled,
                includeCompletedReminders: settings.includeCompletedReminders,
                auditToolCalls: settings.auditToolCalls
            ),
            requireAuthentication: settings.requireAuthentication || settings.cloudflareTunnelEnabled,
            publicHostname: settings.cloudflarePublicHostname,
            localEndpoint: "http://127.0.0.1:\(port)/mcp"
        )
    }
}
