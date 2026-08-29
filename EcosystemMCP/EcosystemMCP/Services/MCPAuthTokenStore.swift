//
//  MCPAuthTokenStore.swift
//  Ecosystem MCP
//

import Foundation
import Security

nonisolated enum MCPAuthTokenStore {
    private static let directoryName = "bartoszbak.org.EcosystemMCP"
    private static let fileName = "mcp-client-token"

    static var tokenFileURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent(directoryName, isDirectory: true)
            .appendingPathComponent(fileName, isDirectory: false)
    }

    static func hasToken() -> Bool {
        guard let url = tokenFileURL else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    static func load() -> String? {
        guard let url = tokenFileURL,
              let data = try? Data(contentsOf: url),
              let token = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty
        else {
            return nil
        }
        return token
    }

    @discardableResult
    static func loadOrCreate() throws -> String {
        if let existing = load() {
            return existing
        }
        return try regenerate()
    }

    @discardableResult
    static func regenerate() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            throw CocoaError(.fileWriteUnknown, userInfo: [
                NSLocalizedDescriptionKey: "Could not generate a client token.",
            ])
        }
        let token = Data(bytes)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        try save(token)
        return token
    }

    static func save(_ token: String) throws {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw CocoaError(.fileWriteUnknown, userInfo: [
                NSLocalizedDescriptionKey: "Client token cannot be empty.",
            ])
        }
        guard let url = tokenFileURL else {
            throw CocoaError(.fileNoSuchFile, userInfo: [
                NSLocalizedDescriptionKey: "Application Support is unavailable.",
            ])
        }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try Data((trimmed + "\n").utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: url.path
        )
    }

    static func matches(_ candidate: String) -> Bool {
        guard let expected = load() else { return false }
        return timingSafeEqual(expected, candidate)
    }

    private static func timingSafeEqual(_ left: String, _ right: String) -> Bool {
        let leftBytes = Array(left.utf8)
        let rightBytes = Array(right.utf8)
        guard leftBytes.count == rightBytes.count else { return false }
        var difference: UInt8 = 0
        for index in leftBytes.indices {
            difference |= leftBytes[index] ^ rightBytes[index]
        }
        return difference == 0
    }
}
