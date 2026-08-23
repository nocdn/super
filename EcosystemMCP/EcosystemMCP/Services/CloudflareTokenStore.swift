//
//  CloudflareTokenStore.swift
//  Ecosystem MCP
//

import Foundation

nonisolated enum CloudflareTokenStore {
    private static let directoryName = "bartoszbak.org.EcosystemMCP"
    private static let fileName = "cloudflare-tunnel-token"

    static var tokenFileURL: URL? {
        guard let applicationSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            return nil
        }
        return applicationSupport
            .appendingPathComponent(directoryName, isDirectory: true)
            .appendingPathComponent(fileName, isDirectory: false)
    }

    static func hasToken() -> Bool {
        guard let url = tokenFileURL else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    static func save(_ rawToken: String) throws {
        let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            throw CocoaError(.fileWriteUnknown, userInfo: [
                NSLocalizedDescriptionKey: "Tunnel token cannot be empty.",
            ])
        }
        guard let url = tokenFileURL else {
            throw CocoaError(.fileNoSuchFile, userInfo: [
                NSLocalizedDescriptionKey: "Application Support is unavailable.",
            ])
        }

        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        try Data((token + "\n").utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: url.path
        )
    }

    static func remove() throws {
        guard let url = tokenFileURL else { return }
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }
}
