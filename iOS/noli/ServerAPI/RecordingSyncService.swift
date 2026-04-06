//
//  RecordingSyncService.swift
//  noli
//
//  Dropbox-like syncer: periodically scans SwiftData for unsynced recordings
//  and PUTs them to the server. Fully decoupled from RecordingManager.
//
//  Convergence semantics: every closed local Recording SHALL exist on the server.
//  PUT /api/recordings/{id} is idempotent — safe to retry across restarts.
//
//  Source of truth for "is synced" is the server.
//  Local syncedIDs (UserDefaults) is a cache to avoid redundant PUTs.
//

import Foundation
import os
import SwiftData

/// Sendable snapshot of Recording metadata needed for sync.
/// Extracted from the SwiftData model on the main actor before entering async.
/// Does NOT hold file data — body is read lazily per-upload to avoid memory pressure.
private struct RecordingSnapshot: Sendable {
    let id: UUID
    let filename: String
    let fileURL: URL
    let timestamp: Date
    let duration: Double
}

@MainActor
final class RecordingSyncService: ObservableObject {
    private let log = Logger(subsystem: "com.pluralreality.omi", category: "RecordingSync")

    @Published private(set) var isSyncing = false
    @Published private(set) var syncingID: UUID?

    /// Check sync status for a recording.
    func syncStatus(for recording: Recording) -> SyncStatus {
        recording.storedDuration == nil ? .recording
            : syncingID == recording.id ? .syncing
            : syncedIDs.contains(recording.id) ? .synced
            : .unsynced
    }

    enum SyncStatus {
        case recording, unsynced, syncing, synced
    }

    /// Server base URL — nil means no server configured, recordings accumulate locally.
    /// Setting this triggers an immediate tick.
    var serverBaseURL: URL? {
        didSet { tick() }
    }

    /// ModelContainer for background SwiftData queries.
    /// Set from ContentView.onAppear.
    var modelContainer: ModelContainer? {
        didSet { tick() }
    }

    private var syncedIDs: Set<UUID>
    private var timer: Timer?
    private var isActive = true

    static let syncInterval: TimeInterval = 10
    private static let syncedIDsKey = "com.pluralreality.omi.syncedRecordingIDs"
    private static let sessionIDKey = "com.pluralreality.omi.activeSessionID"

    // MARK: - Lifecycle

    init() {
        self.syncedIDs = Self.loadSyncedIDs()
    }

    /// Resume syncing — call when returning to foreground.
    func resume() {
        isActive = true
        scheduleTimer()
    }

    /// Pause syncing — call when entering background.
    func pause() {
        isActive = false
        cancelTimer()
    }

    // MARK: - Timer

    private func scheduleTimer() {
        cancelTimer()
        tick()
        timer = Timer.scheduledTimer(
            withTimeInterval: Self.syncInterval,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private func cancelTimer() {
        timer?.invalidate()
        timer = nil
    }

    // MARK: - Tick (scan & sync)

    private func tick() {
        guard isActive, !isSyncing,
              let baseURL = serverBaseURL,
              let container = modelContainer
        else { return }

        let context = ModelContext(container)
        let descriptor = FetchDescriptor<Recording>()
        guard let allRecordings = try? context.fetch(descriptor) else {
            log.warning("[Sync] failed to fetch recordings from SwiftData")
            return
        }

        // Unsynced = closed (storedDuration != nil) AND not in syncedIDs cache
        let unsynced = allRecordings.filter { recording in
            recording.storedDuration != nil && !syncedIDs.contains(recording.id)
        }

        guard !unsynced.isEmpty else { return }

        // Extract Sendable metadata only — file body is read lazily per-upload
        let snapshots: [RecordingSnapshot] = unsynced.map { rec in
            RecordingSnapshot(
                id: rec.id,
                filename: rec.filename,
                fileURL: rec.fileURL,
                timestamp: rec.timestamp,
                duration: rec.storedDuration ?? 0
            )
        }

        isSyncing = true
        log.info("[Sync] found \(snapshots.count) unsynced recordings")
        FileLogger.shared.log("found \(snapshots.count) unsynced", category: "Sync")
        syncSequentially(snapshots: snapshots, baseURL: baseURL, index: 0)
    }

    /// Walk through snapshots one at a time (callback chain).
    private func syncSequentially(snapshots: [RecordingSnapshot], baseURL: URL, index: Int) {
        guard index < snapshots.count else {
            isSyncing = false
            syncingID = nil
            return
        }

        syncOne(snapshot: snapshots[index], baseURL: baseURL) { [weak self] in
            Task { @MainActor in
                self?.syncSequentially(snapshots: snapshots, baseURL: baseURL, index: index + 1)
            }
        }
    }

    // MARK: - Single recording sync

    private func syncOne(snapshot: RecordingSnapshot, baseURL: URL, completion: @escaping @Sendable () -> Void) {
        syncingID = snapshot.id

        // Read file body lazily — one recording at a time, not all at once
        guard let body = try? Data(contentsOf: snapshot.fileURL) else {
            log.warning("[Sync] cannot read file for \(snapshot.filename), skipping")
            completion()
            return
        }

        let url = baseURL.appendingPathComponent("api/recordings/\(snapshot.id.uuidString)")
        let sessionID = Self.currentSessionID()
        let endDate = snapshot.timestamp.addingTimeInterval(snapshot.duration)

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("audio/ogg", forHTTPHeaderField: "Content-Type")
        request.setValue(sessionID.uuidString, forHTTPHeaderField: "X-Session-ID")
        request.setValue(snapshot.filename, forHTTPHeaderField: "X-Filename")
        request.setValue(Self.iso8601(snapshot.timestamp), forHTTPHeaderField: "X-Start-Ts")
        request.setValue(Self.iso8601(endDate), forHTTPHeaderField: "X-End-Ts")
        request.setValue(String(snapshot.duration), forHTTPHeaderField: "X-Duration")
        request.setValue("16000", forHTTPHeaderField: "X-Sample-Rate")
        request.httpBody = body

        let recordingID = snapshot.id
        let filename = snapshot.filename
        log.info("[Sync] PUT \(filename)")

        URLSession.shared.dataTask(with: request) { [weak self] _, response, error in
            let resp = response
            let err = error
            Task { @MainActor in
                self?.handleResponse(
                    recordingID: recordingID,
                    filename: filename,
                    response: resp,
                    error: err,
                    completion: completion
                )
            }
        }.resume()
    }

    private func handleResponse(
        recordingID: UUID,
        filename: String,
        response: URLResponse?,
        error: Error?,
        completion: @escaping @Sendable () -> Void
    ) {
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0

        guard error == nil, (200..<300).contains(statusCode) else {
            let reason = error?.localizedDescription ?? "HTTP \(statusCode)"
            log.warning("[Sync] \(filename) failed: \(reason), will retry next cycle")
            FileLogger.shared.log("\(filename) failed: \(reason)", category: "Sync")
            completion()
            return
        }

        log.info("[Sync] \(filename) synced")
        FileLogger.shared.log("\(filename) synced", category: "Sync")

        syncedIDs.insert(recordingID)
        Self.persistSyncedIDs(syncedIDs)
        completion()
    }

    // MARK: - Session ID

    /// Read the persistent session ID from UserDefaults (shared with RecordingManager).
    private static func currentSessionID() -> UUID {
        UserDefaults.standard.string(forKey: sessionIDKey)
            .flatMap(UUID.init(uuidString:))
            ?? UUID()
    }

    // MARK: - SyncedIDs persistence

    private static func loadSyncedIDs() -> Set<UUID> {
        let strings = UserDefaults.standard.stringArray(forKey: syncedIDsKey) ?? []
        return Set(strings.compactMap(UUID.init(uuidString:)))
    }

    private static func persistSyncedIDs(_ ids: Set<UUID>) {
        let strings = ids.map(\.uuidString)
        UserDefaults.standard.set(strings, forKey: syncedIDsKey)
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
