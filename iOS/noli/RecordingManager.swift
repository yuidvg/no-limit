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

    private var pipelineObserver: AnyCancellable?
    private var observationObserver: AnyCancellable?
    private var codecObserver: AnyCancellable?
    private var interruptionObserver: AnyCancellable?

    nonisolated static func getDocumentsDirectory() -> URL {
        let paths = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
        return paths[0]
    }

    func createRecording() -> Recording {
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyyMMdd_HHmmss"
        let timestamp = dateFormatter.string(from: Date())
        return Recording(filename: "Recording_\(timestamp).wav")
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
    // Observation (fact journal) is a function of CONNECTION — created immediately.
    // Pipeline (audio stream) is a function of CODEC — created when codec arrives.
    // SD sync can share the observation regardless of pipeline state.

    /// BLE connected — create observation immediately, start pipeline when codec ready
    func handleReconnect(device: WearableDevice) {
        wearable = device
        codecObserver?.cancel()
        guard let friend = device as? Friend else { return }

        // Rapid reconnect — pipeline still alive
        guard pipeline == nil else {
            if let sid = activeSessionID,
               observation?.latestSnapshot.session.activeInterruption != nil {
                observation?.append(.interruptionEnded(sessionID: sid, eventTime: .now()))
            }
            pipeline?.resume()
            friend.enableAudioNotify()
            return
        }

        // Observation exists from the moment of connection.
        let recording = createRecording()
        let obs = RecordingObservationSession(
            journalURL: recording.fileURL.recordingFactsJournalURL()
        )
        observation = obs
        currentRecording = recording
        observationObserver = obs.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
        obs.append(.sessionStarted(sessionID: obs.sessionID, eventTime: .now()))
        log.info("[Rec] session \(obs.sessionID) started")

        // Pipeline waits for codec — .receive(on:) defers past @Published willSet.
        codecObserver = friend.$codec
            .compactMap { $0 }
            .first()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.startPipeline() }
    }

    /// BLE disconnected — finalize session and persist
    func handleDisconnect(modelContext: ModelContext) {
        codecObserver?.cancel()
        codecObserver = nil
        guard observation != nil else { return }
        finalizeSession(modelContext: modelContext)
    }

    // MARK: - Private

    private func startPipeline() {
        guard pipeline == nil,
              let friend, let codecType = friend.codec,
              let bleManager, let obs = observation,
              let recording = currentRecording
        else { return }
        codecObserver?.cancel()
        codecObserver = nil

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
    }

    private func finalizeSession(modelContext: ModelContext) {
        let sid = observation?.sessionID
        sid.map { observation?.append(.sessionEnded(sessionID: $0, eventTime: .now())) }
        let exportSummary = pipeline.flatMap { $0.end() }
        pipeline = nil
        pipelineObserver = nil
        observationObserver = nil
        if let sid, let exportSummary {
            observation?.append(
                .exportFinalized(
                    sessionID: sid,
                    eventTime: .now(),
                    fileDuration: exportSummary.fileDuration,
                    sampleCount: exportSummary.sampleCount
                )
            )
        }
        observation.map { obs in currentRecording?.applyProjectionSummary(obs.latestSnapshot) }
        currentRecording.map { add(modelContext: modelContext, recording: $0) }
        currentRecording = nil
        observation = nil
    }

    private func makeChunkHandler(
        _ obs: RecordingObservationSession
    ) -> (RecordingChunkMetrics, Date) -> Void {
        let sid = obs.sessionID
        return { [weak obs] metrics, receivedAt in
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

    // MARK: - Audio Interruption (capability signal)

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

    // MARK: - Queries

    func sessionSnapshot(at date: Date) -> RecordingProjectionSnapshot? {
        observation?.snapshot(at: date)
    }

    func sessionElapsed(at date: Date) -> TimeInterval {
        sessionSnapshot(at: date)?.session.sessionElapsed ?? 0
    }
}
