//
//  HotkeyLogger.swift
//  testing-chat
//
//  App-wide runtime diagnostics for agents and local debugging.
//  Hotkey/AX events, composer attachments, HEIC→JPEG conversion, chat send,
//  agent/tool/network latency (`perf.*` lines), and related UI state all write here.
//
//  Log file: /tmp/super-quick-chat.log
//
//  Timing convention: prefer `perf.<area>.<event> ... ms=<Int>` so stages can
//  be grepped and compared end-to-end when optimizing response latency.
//

import Foundation
import OSLog

enum HotkeyLogger {
    private static let logger = Logger(
        subsystem: "bartoszbak.org.Super",
        category: "runtime"
    )
    private static let logURL: URL = {
        #if DEBUG
        let path = ProcessInfo.processInfo.environment["SUPER_QUICK_CHAT_TEST_LOG"]
            ?? "/tmp/super-quick-chat.log"
        #else
        let path = "/tmp/super-quick-chat.log"
        #endif
        let url = URL(fileURLWithPath: path)
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        return url
    }()
    private static let queue = DispatchQueue(label: "bartoszbak.org.Super.quick-chat-log")
    private static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    static func log(_ message: String, file: String = #fileID, line: Int = #line) {
        let timestamp = isoFormatter.string(from: Date())
        let lineText = "[\(timestamp)] \(file):\(line) \(message)\n"
        logger.log("\(message, privacy: .public)")
        NSLog("%@", "[Super Quick Chat] \(message)")
        queue.async {
            guard let data = lineText.data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: logURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: logURL, options: .atomic)
            }
        }
    }

    /// Whole milliseconds since `start` (clamped at 0).
    static func ms(since start: Date) -> Int {
        ms(since: start, until: Date())
    }

    /// Whole milliseconds from `start` until `end` (clamped at 0).
    static func ms(since start: Date, until end: Date) -> Int {
        max(0, Int((end.timeIntervalSince(start) * 1000.0).rounded()))
    }

    static var path: String { logURL.path }
}
