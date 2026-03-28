//
//  FileLogger.swift
//  noli
//
//  Append-only file logger for background debugging.
//  Writes to Documents/debug.log alongside os.Logger.
//  Readable via Files app or Xcode device file transfer.
//

import Foundation

/// Thread-safe, append-only file logger. @MainActor for Swift 6 compliance.
@MainActor
final class FileLogger {
    static let shared = FileLogger()

    private let url: URL = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("debug.log")
    }()

    private var lastHeartbeat = Date.distantPast

    private init() {}

    func log(_ message: String, category: String = "App") {
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let line = "[\(timestamp)] [\(category)] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }

        if FileManager.default.fileExists(atPath: url.path) {
            appendToFile(data)
        } else {
            FileManager.default.createFile(atPath: url.path, contents: data)
        }
    }

    /// Throttled heartbeat — writes at most once per interval.
    func heartbeat(_ message: String, category: String, interval: TimeInterval = 300) {
        let now = Date()
        guard now.timeIntervalSince(lastHeartbeat) > interval else { return }
        lastHeartbeat = now
        log(message, category: category)
    }

    /// Clear log file.
    func clear() {
        try? FileManager.default.removeItem(at: url)
    }

    private func appendToFile(_ data: Data) {
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
    }
}
