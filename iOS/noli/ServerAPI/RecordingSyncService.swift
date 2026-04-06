//
//  RecordingSyncService.swift
//  noli
//
//  Syncs Recording segments to the server via idempotent PUT.
//  Convergence semantics: every local Recording SHALL exist on the server.
//  PUT /api/recordings/{id} is idempotent — safe to retry across restarts.
//

import Foundation
import os

/// Metadata for a pending recording sync, persisted as JSON.
struct PendingRecording: Codable, Sendable {
    let recordingID: UUID
    let sessionID: UUID
    let filename: String
    let startDate: Date
    let duration: TimeInterval
    let filePath: String
    let sampleRate: UInt32

    var fileURL: URL { URL(fileURLWithPath: filePath) }
    var fileExists: Bool { FileManager.default.fileExists(atPath: filePath) }
    var endDate: Date { startDate.addingTimeInterval(duration) }
}

@MainActor
final class RecordingSyncService: ObservableObject {
    private let log = Logger(subsystem: "com.pluralreality.omi", category: "RecordingSync")

    @Published private(set) var syncedCount = 0
    @Published private(set) var pendingCount = 0
    @Published private(set) var isSyncing = false

    private var queue: [PendingRecording] = []
    private var currentRetry = 0
    private var isActive = true

    /// Server base URL — nil means no server configured, recordings accumulate locally.
    /// Setting this drains the queue if recordings are waiting.
    var serverBaseURL: URL? {
        didSet { syncNext() }
    }

    static let maxRetries = 3

    private static let manifestDirectory: URL =
        FileManager.default.temporaryDirectory.appendingPathComponent("recording-sync")

    private static let manifestURL: URL =
        manifestDirectory.appendingPathComponent("pending.json")

    // MARK: - Lifecycle

    init() {
        recoverPendingRecordings()
    }

    /// Enqueue a recording for sync. Called from RecordingManager.closeSegment().
    func sync(_ recording: Recording, sessionID: UUID, sampleRate: UInt32) {
        let duration = recording.storedDuration ?? 0
        guard duration > 0 else { return }

        let pending = PendingRecording(
            recordingID: recording.id,
            sessionID: sessionID,
            filename: recording.filename,
            startDate: recording.timestamp,
            duration: duration,
            filePath: recording.fileURL.path,
            sampleRate: sampleRate
        )
        queue.append(pending)
        pendingCount = queue.count
        persistManifest()

        let name = recording.filename
        let count = self.queue.count
        log.info("[Sync] enqueued \(name) (pending: \(count))")
        FileLogger.shared.log("enqueued \(name) (pending: \(count))", category: "Sync")
        syncNext()
    }

    /// Resume syncing — call when returning to foreground.
    func drainQueue() {
        isActive = true
        syncNext()
    }

    /// Pause syncing — call when entering background.
    func pause() {
        isActive = false
    }

    // MARK: - Sync

    private func syncNext() {
        guard isActive, !isSyncing, let recording = queue.first else { return }

        guard let baseURL = serverBaseURL else {
            log.info("[Sync] no server configured, \(self.queue.count) recordings waiting")
            return
        }

        guard recording.fileExists else {
            log.warning("[Sync] recording file missing, skipping: \(recording.filePath)")
            dequeueFirst()
            syncNext()
            return
        }

        isSyncing = true
        currentRetry = 0
        attemptSync(recording: recording, baseURL: baseURL)
    }

    private func attemptSync(recording: PendingRecording, baseURL: URL) {
        let url = baseURL.appendingPathComponent("api/recordings/\(recording.recordingID.uuidString)")

        guard let body = try? Data(contentsOf: recording.fileURL) else {
            log.error("[Sync] failed to read recording file: \(recording.filePath)")
            handleSyncFailure(recording: recording, baseURL: baseURL)
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("audio/ogg", forHTTPHeaderField: "Content-Type")
        request.setValue(recording.sessionID.uuidString, forHTTPHeaderField: "X-Session-ID")
        request.setValue(recording.filename, forHTTPHeaderField: "X-Filename")
        request.setValue(Self.iso8601(recording.startDate), forHTTPHeaderField: "X-Start-Ts")
        request.setValue(Self.iso8601(recording.endDate), forHTTPHeaderField: "X-End-Ts")
        request.setValue(String(recording.duration), forHTTPHeaderField: "X-Duration")
        request.setValue(String(recording.sampleRate), forHTTPHeaderField: "X-Sample-Rate")
        request.httpBody = body

        let retry = currentRetry
        log.info("[Sync] syncing recording \(recording.filename) (attempt \(retry + 1))")

        URLSession.shared.dataTask(with: request) { [weak self] _, response, error in
            let resp = response
            let err = error
            Task { @MainActor in
                self?.handleResponse(recording: recording, baseURL: baseURL, response: resp, error: err)
            }
        }.resume()
    }

    private func handleResponse(
        recording: PendingRecording, baseURL: URL,
        response: URLResponse?, error: Error?
    ) {
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0

        guard error == nil, (200..<300).contains(statusCode) else {
            let reason = error?.localizedDescription ?? "HTTP \(statusCode)"
            log.warning("[Sync] recording \(recording.filename) failed: \(reason)")
            handleSyncFailure(recording: recording, baseURL: baseURL)
            return
        }

        log.info("[Sync] recording \(recording.filename) synced successfully")
        FileLogger.shared.log("recording \(recording.filename) synced", category: "Sync")

        // DO NOT delete the file — it is the user's recording, not a temp chunk.

        isSyncing = false
        syncedCount += 1
        dequeueFirst()
        syncNext()
    }

    private func handleSyncFailure(recording: PendingRecording, baseURL: URL) {
        currentRetry += 1
        guard currentRetry <= Self.maxRetries else {
            let name = recording.filename
            log.error("[Sync] \(name) failed after \(Self.maxRetries) retries, parking")
            FileLogger.shared.log("\(name) parked after \(Self.maxRetries) retries", category: "Sync")
            isSyncing = false
            // Move failed recording to end of queue
            dequeueFirst()
            queue.append(recording)
            pendingCount = queue.count
            persistManifest()
            return
        }

        let delay = pow(2.0, Double(currentRetry))
        log.info("[Sync] retrying recording \(recording.filename) in \(delay)s (attempt \(self.currentRetry + 1))")

        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.attemptSync(recording: recording, baseURL: baseURL)
        }
    }

    private func dequeueFirst() {
        guard !queue.isEmpty else { return }
        queue.removeFirst()
        pendingCount = queue.count
        persistManifest()
    }

    // MARK: - Persistence

    private func persistManifest() {
        try? FileManager.default.createDirectory(
            at: Self.manifestDirectory, withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        (try? encoder.encode(queue))
            .map { try? $0.write(to: Self.manifestURL) }
    }

    private func recoverPendingRecordings() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let recovered = (try? Data(contentsOf: Self.manifestURL))
            .flatMap { try? decoder.decode([PendingRecording].self, from: $0) }
            ?? []

        // Keep only recordings whose files still exist
        queue = recovered.filter(\.fileExists)
        pendingCount = queue.count

        guard !queue.isEmpty else { return }
        log.info("[Sync] recovered \(self.queue.count) pending recordings")
        FileLogger.shared.log("recovered \(self.queue.count) pending recordings", category: "Sync")
    }

    // MARK: - Helpers

    private static let formatter: ISO8601DateFormatter = {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fmt
    }()

    private static func iso8601(_ date: Date) -> String {
        formatter.string(from: date)
    }
}
