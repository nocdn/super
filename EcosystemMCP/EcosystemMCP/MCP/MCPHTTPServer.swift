//
//  MCPHTTPServer.swift
//  Ecosystem MCP
//

import Foundation
import Network

nonisolated struct MCPHTTPRequest: Sendable {
    var method: String
    var path: String
    var headers: [String: String]
    var body: Data
    var remoteHost: String
}

nonisolated struct MCPHTTPResponse: Sendable {
    var statusCode: Int
    var headers: [String: String]
    var body: Data

    static func text(_ statusCode: Int, _ body: String, headers: [String: String] = [:]) -> MCPHTTPResponse {
        var merged = headers
        if merged["Content-Type"] == nil {
            merged["Content-Type"] = "text/plain; charset=utf-8"
        }
        return MCPHTTPResponse(statusCode: statusCode, headers: merged, body: Data(body.utf8))
    }
}

nonisolated final class MCPHTTPServer: @unchecked Sendable {
    var onRequest: (@Sendable (MCPHTTPRequest) async -> MCPHTTPResponse)?

    private let queue = DispatchQueue(label: "bartoszbak.org.EcosystemMCP.http")
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]

    func start(port: UInt16, loopbackOnly: Bool) throws {
        stop()

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        if loopbackOnly {
            parameters.requiredInterfaceType = .loopback
        }

        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw CalendarError.invalidInput("Invalid server port.")
        }

        let listener = try NWListener(using: parameters, on: nwPort)
        listener.stateUpdateHandler = { state in
            switch state {
            case .failed(let error):
                NSLog("Ecosystem MCP: HTTP listener failed: %@", error.localizedDescription)
                Task { @MainActor in
                    MCPServerService.shared.noteListenerFailure(error.localizedDescription)
                }
            case .cancelled:
                break
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            connections.values.forEach { $0.cancel() }
            connections.removeAll()
        }
    }

    private func accept(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .failed, .cancelled:
                self.queue.async {
                    self.connections[id] = nil
                }
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveMessage(on: connection, buffer: Data())
    }

    private func receiveMessage(on connection: NWConnection, buffer: Data) {
        do {
            if let parsed = try HTTPMessageParser.parse(buffer) {
                Task {
                    let response = await self.dispatch(parsed.request, remoteHost: self.remoteHost(for: connection))
                    let keepAlive = parsed.keepAlive && response.statusCode < 400
                    self.send(response, on: connection, keepAlive: keepAlive)
                    if keepAlive {
                        self.receiveMessage(on: connection, buffer: parsed.remainder)
                    }
                }
                return
            }
        } catch {
            send(MCPHTTPResponse.text(400, "Bad Request\n"), on: connection, keepAlive: false)
            return
        }

        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let error {
                connection.cancel()
                NSLog("Ecosystem MCP: HTTP receive failed: %@", error.localizedDescription)
                return
            }

            var nextBuffer = buffer
            if let data, !data.isEmpty {
                nextBuffer.append(data)
            }

            if nextBuffer.count > 2 * 1024 * 1024 {
                self.send(Self.tooLarge, on: connection, keepAlive: false)
                return
            }

            if isComplete && nextBuffer.isEmpty {
                connection.cancel()
                return
            }

            self.receiveMessage(on: connection, buffer: nextBuffer)
        }
    }

    private func dispatch(_ request: MCPHTTPRequest, remoteHost: String) async -> MCPHTTPResponse {
        var request = request
        request.remoteHost = remoteHost
        if let onRequest {
            return await onRequest(request)
        }
        return MCPHTTPResponse.text(503, "Server is not ready.\n")
    }

    private func send(_ response: MCPHTTPResponse, on connection: NWConnection, keepAlive: Bool) {
        var headerLines = [
            "HTTP/1.1 \(response.statusCode) \(Self.statusText(response.statusCode))",
        ]
        var headers = response.headers
        headers["Content-Length"] = String(response.body.count)
        headers["Connection"] = keepAlive ? "keep-alive" : "close"
        if headers["Date"] == nil {
            headers["Date"] = Self.httpDate()
        }
        for (name, value) in headers.sorted(by: { $0.key < $1.key }) {
            headerLines.append("\(name): \(value)")
        }
        var data = Data(headerLines.joined(separator: "\r\n").utf8)
        data.append(Data("\r\n\r\n".utf8))
        data.append(response.body)
        connection.send(content: data, completion: .contentProcessed { error in
            if let error {
                NSLog("Ecosystem MCP: HTTP send failed: %@", error.localizedDescription)
            }
            if !keepAlive {
                connection.cancel()
            }
        })
    }

    private func remoteHost(for connection: NWConnection) -> String {
        switch connection.currentPath?.remoteEndpoint {
        case .hostPort(let host, _):
            return "\(host)"
        default:
            return ""
        }
    }

    private static let tooLarge = MCPHTTPResponse.text(413, "Payload Too Large\n")

    private static func statusText(_ code: Int) -> String {
        switch code {
        case 200: return "OK"
        case 202: return "Accepted"
        case 204: return "No Content"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 413: return "Payload Too Large"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        default: return "OK"
        }
    }

    private static func httpDate() -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.string(from: Date())
    }
}

private struct ParsedHTTPMessage: Sendable {
    var request: MCPHTTPRequest
    var remainder: Data
    var keepAlive: Bool
}

nonisolated private enum HTTPMessageParser {
    static func parse(_ buffer: Data) throws -> ParsedHTTPMessage? {
        let separator = Data("\r\n\r\n".utf8)
        guard let range = buffer.range(of: separator) else { return nil }

        let headerData = buffer.subdata(in: buffer.startIndex..<range.lowerBound)
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            throw CalendarError.invalidInput("HTTP headers were not UTF-8.")
        }
        let lines = headerText.split(separator: "\r\n", omittingEmptySubsequences: false).map(String.init)
        guard let requestLine = lines.first else {
            throw CalendarError.invalidInput("Missing request line.")
        }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 2 else {
            throw CalendarError.invalidInput("Malformed request line.")
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            headers[name.lowercased()] = value
        }

        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        if contentLength < 0 || contentLength > 1_048_576 {
            throw CalendarError.invalidInput("Invalid Content-Length.")
        }

        let bodyStart = range.upperBound
        let available = buffer.distance(from: bodyStart, to: buffer.endIndex)
        if available < contentLength {
            return nil
        }
        let bodyEnd = buffer.index(bodyStart, offsetBy: contentLength)
        let path = parts[1].split(separator: "?", maxSplits: 1).first.map(String.init) ?? parts[1]
        let request = MCPHTTPRequest(
            method: parts[0].uppercased(),
            path: path,
            headers: headers,
            body: buffer.subdata(in: bodyStart..<bodyEnd),
            remoteHost: ""
        )
        let httpVersion = parts.count >= 3 ? parts[2] : "HTTP/1.1"
        let connectionHeader = headers["connection"]?.lowercased()
        let keepAlive = httpVersion != "HTTP/1.0" && connectionHeader != "close"
        return ParsedHTTPMessage(
            request: request,
            remainder: Data(buffer[bodyEnd...]),
            keepAlive: keepAlive
        )
    }
}
