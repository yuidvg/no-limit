//
//  RecordingSyncService.swift
//  noli
//
//  Convergence syncer: every closed local Recording SHALL exist on the server.
//  PUT /api/recordings/{id} is idempotent — safe to retry.
//
//  Architecture: find ONE unsynced → PUT → on completion → find next.
//  No batching, no queue, no pendingTick. Timer + nudge as triggers.
//

import Foundation
import os
import SwiftData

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

    @Published private(set) var syncingID: UUID?

    enum SyncStatus {
        case recording, unsynced, syncing, synced
    }

    func syncStatus(for recording: Recording) -> SyncStatus {
        recording.storedDuration == nil ? .recording
            : syncingID == recording.id ? .syncing
            : syncedIDs.contains(recording.id) ? .synced
            : .unsynced
    }

    var serverBaseURL: URL? { didSet { tick() } }
    var modelContainer: ModelContainer? { didSet { tick() } }

    private var syncedIDs: Set<UUID>
    private var inFlight = false

    static let syncInterval: TimeInterval = 10
    private static let syncedIDsKey = "com.pluralreality.omi.syncedRecordingIDs"
    private static let sessionIDKey = "com.pluralreality.omi.activeSessionID"

    init() {
        self.syncedIDs = Self.loadSyncedIDs()
    }

    // MARK: - Tick: find one unsynced, PUT it, repeat

    func tick() {
        guard !inFlight,
              let baseURL = serverBaseURL,
              let container = modelContainer
        else { return }

        let context = ModelContext(container)
        guard let recordings = try? context.fetch(FetchDescriptor<Recording>()) else { return }

        guard let next = recordings.first(where: {
            $0.storedDuration != nil && !syncedIDs.contains($0.id)
        }) else { return }

        let snapshot = RecordingSnapshot(
            id: next.id, filename: next.filename, fileURL: next.fileURL,
            timestamp: next.timestamp, duration: next.storedDuration ?? 0
        )

        inFlight = true
        syncingID = snapshot.id
        putRecording(snapshot: snapshot, baseURL: baseURL)
    }

    // MARK: - PUT one recording

    private func putRecording(snapshot: RecordingSnapshot, baseURL: URL) {
        guard let body = try? Data(contentsOf: snapshot.fileURL) else {
            log.warning("[Sync] cannot read \(snapshot.filename), skipping")
            completeAndContinue(recordingID: nil)
            return
        }

        let url = baseURL.appendingPathComponent("api/recordings/\(snapshot.id)")
        let endDate = snapshot.timestamp.addingTimeInterval(snapshot.duration)

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.timeoutInterval = 30
        request.setValue("audio/ogg", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.currentSessionID().uuidString, forHTTPHeaderField: "X-Session-ID")
        request.setValue(snapshot.filename, forHTTPHeaderField: "X-Filename")
        request.setValue(Self.iso8601(snapshot.timestamp), forHTTPHeaderField: "X-Start-Ts")
        request.setValue(Self.iso8601(endDate), forHTTPHeaderField: "X-End-Ts")
        request.setValue(String(snapshot.duration), forHTTPHeaderField: "X-Duration")
        request.setValue("16000", forHTTPHeaderField: "X-Sample-Rate")
        request.httpBody = body

        let recordingID = snapshot.id
        let filename = snapshot.filename
        log.info("[Sync] PUT \(filename) (\(body.count) bytes)")

        URLSession.shared.dataTask(with: request) { [weak self] _, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            Task { @MainActor in
                guard error == nil, (200..<300).contains(status) else {
                    let reason = error?.localizedDescription ?? "HTTP \(status)"
                    self?.log.warning("[Sync] \(filename) failed: \(reason)")
                    self?.completeAndContinue(recordingID: nil)
                    return
                }
                self?.log.info("[Sync] \(filename) synced")
                self?.completeAndContinue(recordingID: recordingID)
            }
        }.resume()
    }

    private func completeAndContinue(recordingID: UUID?) {
        recordingID.map { syncedIDs.insert($0); Self.persistSyncedIDs(syncedIDs) }
        inFlight = false
        syncingID = nil
        tick()  // find next unsynced
    }

    // MARK: - Helpers

    private static func currentSessionID() -> UUID {
        UserDefaults.standard.string(forKey: sessionIDKey)
            .flatMap(UUID.init(uuidString:)) ?? UUID()
    }

    private static func loadSyncedIDs() -> Set<UUID> {
        Set((UserDefaults.standard.stringArray(forKey: syncedIDsKey) ?? []).compactMap(UUID.init(uuidString:)))
    }

    private static func persistSyncedIDs(_ ids: Set<UUID>) {
        UserDefaults.standard.set(ids.map(\.uuidString), forKey: syncedIDsKey)
    }

    private static let formatter: ISO8601DateFormatter = {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fmt
    }()

    private static func iso8601(_ date: Date) -> String { formatter.string(from: date) }
}
