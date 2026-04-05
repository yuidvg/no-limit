//
//  RecordingManager.swift
//  PALApp
//
//  Created by Eric Bariaux on 29/04/2024.
//

import Combine
import Foundation
import os
import SwiftData

@MainActor
class RecordingManager: ObservableObject, RecordingObservationProviding {
    private let log = Logger(subsystem: "com.pluralreality.omi", category: "RecordingManager")

    var wearable: WearableDevice?
    private var friend: Friend? { wearable as? Friend }

    /// The active recording pipeline — nil when not recording.
    /// Pipeline existence IS the recording state. No separate `isRecording` flag.
    @Published var pipeline: RecordingPipeline?
    @Published private(set) var observation: RecordingObservationSession?

    /// Session is active when observation exists (independent of pipeline).
    var isSessionActive: Bool { observation != nil }
    var activeSessionID: UUID? { observation?.sessionID }
    /// SD sync uses this to share the live session's observation.
    /// Returns observation regardless of pipeline state — observation is a
    /// function of connection, not of codec/pipeline availability.
    var activeRecordingObservation: RecordingObservationSession? { observation }

    var currentRecording: Recording?

    /// BLEManager reference — needed to wire pipeline to valueChanges.
    weak var bleManager: BLEManager?

    /// Upload service — receives completed chunks for server upload.
    weak var chunkUploadService: ChunkUploadService?

    /// Segment index for chunk upload ordering within a session.
    private var segmentIndex = 0

    private var pipelineObserver: AnyCancellable?
    private var observationObserver: AnyCancellable?
    private var codecObserver: AnyCancellable?
    private var interruptionObserver: AnyCancellable?

    nonisolated static func getDocumentsDirectory() -> URL {
        let paths = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
        return paths[0]
    }

    func createRecording(codecType: Friend.FriendCodec) -> Recording {
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyyMMdd_HHmmss"
        let timestamp = dateFormatter.string(from: Date())
        return Recording(filename: "Recording_\(timestamp).\(codecType.fileExtension)")
    }

    private func add(modelContext: ModelContext, recording: Recording) {
        modelContext.insert(recording)
    }

    func listRecordings(modelContext: ModelContext) {
        let fileManager = FileManager.default
        do {
            print("From DB")
            let descriptor = FetchDescriptor<Recording>()
            let recordings = try modelContext.fetch(descriptor)
            recordings.forEach { print("Recording \($0.id): \($0.filename)") }
            print("From FS")
            let files = try fileManager.contentsOfDirectory(atPath: Self.getDocumentsDirectory().path())
            files.forEach { print(Self.getDocumentsDirectory().appendingPathComponent($0)) }
        } catch {
            print(error.localizedDescription)
        }
    }

    func syncDatabase(modelContext: ModelContext) {
        let fileManager = FileManager.default
        do {
            let files = try fileManager.contentsOfDirectory(atPath: Self.getDocumentsDirectory().path())
            let knownFilenames = Set(try modelContext.fetch(FetchDescriptor<Recording>()).map(\.filename))
            files.forEach { filename in
                guard !knownFilenames.contains(filename) else { return }
                print("Missing DB entry \(filename)")
                let recording = Recording(filename: filename)
                recording.readInfo()
                recording.loadProjectionSnapshot().map { recording.applyProjectionSummary($0) }
                modelContext.insert(recording)
            }
        } catch {
            print(error.localizedDescription)
        }
    }

    func removeRecording(modelContext: ModelContext, recording: Recording) {
        do {
            modelContext.delete(recording)
            try FileManager.default.removeItem(at: recording.fileURL)
        } catch {
            print(error.localizedDescription)
        }
    }

    // MARK: - Session & Pipeline Lifecycle
    //
    // ONE persistent session — survives across BLE connections.
    // Disconnects are interruptions, not session boundaries.
    // Each connection period creates a new WAV segment; all share the session journal.

    /// Session journal — single append-only file for the entire session.
    private static let sessionJournalURL: URL = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("active-session.facts.jsonl")
    }()

    private static let sessionIDKey = "com.pluralreality.omi.activeSessionID"

    /// Persistent session ID — survives app launches.
    private var persistentSessionID: UUID {
        UserDefaults.standard.string(forKey: Self.sessionIDKey)
            .flatMap(UUID.init(uuidString:))
            ?? {
                let newID = UUID()
                UserDefaults.standard.set(newID.uuidString, forKey: Self.sessionIDKey)
                return newID
            }()
    }

    /// Ensure session observation exists — call on app launch.
    /// Loads from persistent journal if available.
    func ensureSession() {
        guard observation == nil else { return }
        let sid = persistentSessionID
        let obs = RecordingObservationSession(sessionID: sid, journalURL: Self.sessionJournalURL)
        observation = obs
        observationObserver = obs.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }

        let isNew = obs.latestSnapshot.session.sessionStartedAt == nil
        isNew
            ? obs.append(.sessionStarted(sessionID: sid, eventTime: .now()))
            : ()
        let status = isNew ? "created" : "resumed from journal"
        log.info("[Rec] session \(sid) \(status)")
        FileLogger.shared.log("session \(sid) \(status)", category: "Rec")
    }

    /// BLE connected — end interruption, start new WAV segment, start pipeline
    func handleReconnect(device: WearableDevice) {
        wearable = device
        codecObserver?.cancel()
        guard let friend = device as? Friend else { return }

        // Rapid reconnect — pipeline still alive
        guard pipeline == nil else {
            endInterruptionIfNeeded()
            pipeline?.resume()
            friend.enableAudioNotify()
            return
        }

        ensureSession()
        endInterruptionIfNeeded()

        // Pipeline waits for codec — recording created in startPipeline
        // where codec type determines file extension (.ogg vs .wav)
        codecObserver = friend.$codec
            .compactMap { $0 }
            .first()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.startPipeline() }
    }

    /// BLE disconnected — close WAV segment, record interruption, session continues
    func handleDisconnect(modelContext: ModelContext) {
        codecObserver?.cancel()
        codecObserver = nil
        guard observation != nil else { return }

        closeSegment(modelContext: modelContext)

        // Record interruption — session stays alive
        activeSessionID.map { sid in
            observation?.append(
                .interruptionStarted(sessionID: sid, eventTime: .now(), reason: .bleDisconnected)
            )
        }
        log.info("[Rec] BLE disconnected, session continues")
        FileLogger.shared.log("BLE disconnected, session continues", category: "Rec")
    }

    // MARK: - Private

    private func endInterruptionIfNeeded() {
        guard let sid = activeSessionID,
              observation?.latestSnapshot.session.activeInterruption != nil
        else { return }
        observation?.append(.interruptionEnded(sessionID: sid, eventTime: .now()))
    }

    private func startPipeline() {
        guard pipeline == nil,
              let friend, let codecType = friend.codec,
              let bleManager, let obs = observation
        else { return }
        codecObserver?.cancel()
        codecObserver = nil

        // Create recording here — codec type determines file extension
        currentRecording = createRecording(codecType: codecType)
        guard let recording = currentRecording else { return }
        let seg = recording.filename
        log.info("[Rec] new segment: \(seg)")
        FileLogger.shared.log("new segment: \(seg)", category: "Rec")

        guard let newPipeline = RecordingPipeline(
            source: bleManager.valueChanges,
            audioUUID: Friend.audioCharacteristicUUID,
            recording: recording,
            codecType: codecType,
            onChunkCaptured: makeChunkHandler(obs),
            onPacketGapObserved: makeGapHandler(obs)
        ) else { return }

        pipeline = newPipeline
        friend.enableAudioNotify()
        pipelineObserver = newPipeline.$isRecording
            .sink { [weak self] (_: Bool) in self?.objectWillChange.send() }
        log.info("[Rec] pipeline activated")
        FileLogger.shared.log("pipeline activated", category: "Rec")
    }

    /// Close the current WAV segment and save to SwiftData.
    /// Does NOT end the session or clear the observation.
    private func closeSegment(modelContext: ModelContext) {
        let exportSummary = pipeline.flatMap { $0.end() }
        pipeline = nil
        pipelineObserver = nil

        if let sid = activeSessionID, let exportSummary {
            observation?.append(
                .exportFinalized(
                    sessionID: sid,
                    eventTime: .now(),
                    fileDuration: exportSummary.fileDuration,
                    sampleCount: exportSummary.sampleCount
                )
            )
        }

        // Upload the closed recording file as a chunk (no re-encode needed)
        uploadRecordingAsChunk()

        observation.map { obs in
            currentRecording?.applyProjectionSummary(obs.latestSnapshot)
        }
        currentRecording.map { add(modelContext: modelContext, recording: $0) }
        currentRecording = nil
    }

    private func uploadRecordingAsChunk() {
        guard let recording = currentRecording,
              let sid = activeSessionID,
              let duration = recording.storedDuration,
              duration > 0
        else { return }

        let sampleRate = UInt32(friend?.codec?.sampleRate ?? 8000)
        let chunk = ChunkFile(
            sessionID: sid,
            index: segmentIndex,
            startDate: recording.timestamp,
            endDate: recording.timestamp.addingTimeInterval(duration),
            fileURL: recording.fileURL,
            frameCount: Int(duration * 50), // ~50 fps
            duration: duration
        )
        segmentIndex += 1

        log.info("[Rec] uploading segment \(recording.filename) (\(duration)s)")
        chunkUploadService?.enqueue(chunk, sampleRate: sampleRate)
    }

    private func makeChunkHandler(
        _ obs: RecordingObservationSession
    ) -> (RecordingChunkMetrics, Date) -> Void {
        let sid = obs.sessionID
        return { [weak obs] metrics, receivedAt in
            let elapsed = obs?.latestSnapshot.session.sessionElapsed ?? 0
            FileLogger.shared.heartbeat(
                "alive: elapsed=\(Int(elapsed))s",
                category: "Rec"
            )
            obs?.append(
                .chunkCaptured(
                    sessionID: sid,
                    source: .liveBLE,
                    captureRange: RecordingTimeRange(
                        startedAt: Date(timeInterval: -metrics.duration, since: receivedAt),
                        endedAt: receivedAt
                    ),
                    captureClock: .received(receivedAt),
                    byteCount: metrics.byteCount,
                    sampleCount: metrics.sampleCount
                )
            )
        }
    }

    private func makeGapHandler(
        _ obs: RecordingObservationSession
    ) -> (PacketGapObservation, Date) -> Void {
        let sid = obs.sessionID
        return { [weak obs] gap, observedAt in
            obs?.append(
                .packetGapObserved(
                    sessionID: sid,
                    eventTime: .now(at: observedAt),
                    expected: gap.expected,
                    actual: gap.actual
                )
            )
        }
    }

}

// MARK: - Audio Interruption & Queries

extension RecordingManager {
    func observeAudioInterruptions(_ manager: AudioSessionManager) {
        interruptionObserver = manager.interruptions
            .receive(on: DispatchQueue.main)
            .sink { [weak self] event in self?.handleAudioInterruption(event) }
    }

    private func handleAudioInterruption(_ event: AudioInterruptionEvent) {
        guard let sid = activeSessionID else { return }
        switch event {
        case .began:
            pipeline?.suspend()
            observation?.append(
                .interruptionStarted(sessionID: sid, eventTime: .now(), reason: .audioInterruption)
            )
            log.info("[Rec] audio interruption began")
        case .ended(let shouldResume):
            guard shouldResume else { return }
            pipeline?.resume()
            friend?.enableAudioNotify()
            observation?.append(.interruptionEnded(sessionID: sid, eventTime: .now()))
            log.info("[Rec] audio interruption ended, resumed")
        }
    }

    func sessionSnapshot(at date: Date) -> RecordingProjectionSnapshot? {
        observation?.snapshot(at: date)
    }

    func sessionElapsed(at date: Date) -> TimeInterval {
        sessionSnapshot(at: date)?.session.sessionElapsed ?? 0
    }
}
