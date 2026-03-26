//
//  RecordingManager.swift
//  PALApp
//
//  Created by Eric Bariaux on 29/04/2024.
//

import Combine
import Foundation
import SwiftData

@MainActor
class RecordingManager: ObservableObject, RecordingObservationProviding {

    var wearable: WearableDevice?
    private var friend: Friend? { wearable as? Friend }

    /// The active recording pipeline — nil when not recording.
    /// Pipeline existence IS the recording state. No separate `isRecording` flag.
    @Published var pipeline: RecordingPipeline?
    @Published private(set) var observation: RecordingObservationSession?

    /// Observe pipeline.isRecording for SwiftUI bindings.
    var isRecording: Bool { pipeline?.isRecording ?? false }
    var activeSessionID: UUID? { isRecording ? observation?.sessionID : nil }
    var activeRecordingObservation: RecordingObservationSession? { isRecording ? observation : nil }

    var currentRecording: Recording?

    /// BLEManager reference — needed to wire pipeline to valueChanges.
    weak var bleManager: BLEManager?

    private var pipelineObserver: AnyCancellable?
    private var observationObserver: AnyCancellable?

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

    // MARK: - Pipeline Lifecycle

    func startRecording() {
        guard let friend, let codecType = friend.codec, let bleManager else { return }
        let recording = createRecording()
        let observation = RecordingObservationSession(journalURL: recording.fileURL.recordingFactsJournalURL())
        let sessionID = observation.sessionID
        currentRecording = recording

        guard let newPipeline = RecordingPipeline(
            source: bleManager.valueChanges,
            audioUUID: Friend.audioCharacteristicUUID,
            recording: recording,
            codecType: codecType,
            onChunkCaptured: { [weak observation] metrics, receivedAt in
                let captureRange = RecordingTimeRange(
                    startedAt: Date(timeInterval: -metrics.duration, since: receivedAt),
                    endedAt: receivedAt
                )
                observation?.append(
                    .chunkCaptured(
                        sessionID: sessionID,
                        source: .liveBLE,
                        captureRange: captureRange,
                        captureClock: .received(receivedAt),
                        byteCount: metrics.byteCount,
                        sampleCount: metrics.sampleCount
                    )
                )
            },
            onPacketGapObserved: { [weak observation] gap, observedAt in
                observation?.append(
                    .packetGapObserved(
                        sessionID: sessionID,
                        eventTime: .now(at: observedAt),
                        expected: gap.expected,
                        actual: gap.actual
                    )
                )
            }
        ) else {
            currentRecording = nil
            return
        }

        self.observation = observation
        observationObserver = observation.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
        pipeline = newPipeline
        observation.append(.sessionStarted(sessionID: sessionID, eventTime: .now()))
        friend.enableAudioNotify()

        // Forward pipeline's isRecording changes to trigger @Published objectWillChange
        pipelineObserver = newPipeline.$isRecording
            .sink { [weak self] (_: Bool) in self?.objectWillChange.send() }
    }

    func stopRecording(modelContext: ModelContext) {
        friend?.disableAudioNotify()
        let sessionID = observation?.sessionID
        sessionID.map { observation?.append(.sessionEnded(sessionID: $0, eventTime: .now())) }
        let exportSummary = pipeline.flatMap { $0.end() }
        pipeline = nil
        pipelineObserver = nil
        observationObserver = nil
        if let sessionID, let exportSummary {
            observation?.append(
                .exportFinalized(
                    sessionID: sessionID,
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

    /// BLE disconnected — close the gate, pipeline stays alive
    func handleDisconnect() {
        if let sessionID = activeSessionID, observation?.latestSnapshot.session.activeInterruption == nil {
            observation?.append(
                .interruptionStarted(
                    sessionID: sessionID,
                    eventTime: .now(),
                    reason: .bleDisconnected
                )
            )
        }
        pipeline?.suspend()
    }

    /// BLE reconnected — open the gate, re-enable audio notify
    func handleReconnect(device: WearableDevice) {
        guard let friend = device as? Friend else { return }
        guard pipeline != nil else { return }
        if let sessionID = activeSessionID, observation?.latestSnapshot.session.activeInterruption != nil {
            observation?.append(.interruptionEnded(sessionID: sessionID, eventTime: .now()))
        }
        pipeline?.resume()
        friend.enableAudioNotify()
    }

    func sessionSnapshot(at date: Date) -> RecordingProjectionSnapshot? {
        observation?.snapshot(at: date)
    }

    func sessionElapsed(at date: Date) -> TimeInterval {
        sessionSnapshot(at: date)?.session.sessionElapsed ?? 0
    }
}
