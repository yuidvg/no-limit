//
//  CaptureCoordinator.swift (file: RecordingManager.swift — rename pending)
//
//  Single owner of all recording state and I/O.
//  Subscribes to audioCapturePublisher (pure function), owns the buffer,
//  writes to Recording, persists to SwiftData.
//
//  No shared mutable state with the capture stream.
//  Buffer, Recording, and file I/O all live here.
//

import Combine
import Foundation
import os
import SwiftData

@MainActor
class CaptureCoordinator: ObservableObject, RecordingObservationProviding {
    private let log = Logger(subsystem: "com.pluralreality.omi", category: "Capture")

    var wearable: WearableDevice?
    private var friend: Friend? { wearable as? Friend }

    // MARK: - Published state (single owner — no drift possible)

    @Published var currentRecording: Recording?
    @Published private(set) var observation: RecordingObservationSession?
    @Published private(set) var isCapturing = false
    @Published private(set) var bufferedFrameCount = 0

    var isSessionActive: Bool { observation != nil }
    var activeSessionID: UUID? { observation?.sessionID }
    var activeRecordingObservation: RecordingObservationSession? { observation }

    // MARK: - Capture state (all owned here, not in a separate class)

    private var opusBuffer: [Data] = []
    private var captureGateOpen = true
    private var captureSubscription: AnyCancellable?
    private var isOpusCapture = false

    // MARK: - Callbacks & refs

    weak var bleManager: BLEManager?
    var onStreamSegmentSaved: ((String, TimeInterval) -> Void)?
    private var observationObserver: AnyCancellable?
    private var codecObserver: AnyCancellable?
    private var interruptionObserver: AnyCancellable?

    // MARK: - BLE Connect / Disconnect

    func handleReconnect(device: WearableDevice) {
        wearable = device
        codecObserver?.cancel()
        guard let friend = device as? Friend else { return }

        // Rapid reconnect — subscription still alive
        guard captureSubscription == nil else {
            endInterruptionIfNeeded()
            captureGateOpen = true
            friend.enableAudioNotify()
            return
        }

        ensureSession()
        endInterruptionIfNeeded()

        codecObserver = friend.$codec
            .compactMap { $0 }
            .first()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.startCapture() }
    }

    func handleDisconnect(modelContext: ModelContext) {
        codecObserver?.cancel()
        codecObserver = nil
        guard observation != nil else { return }

        closeSegment(modelContext: modelContext)

        activeSessionID.map { sid in
            observation?.append(
                .interruptionStarted(sessionID: sid, eventTime: .now(), reason: .bleDisconnected)
            )
        }
        log.info("[Cap] BLE disconnected, session continues")
        FileLogger.shared.log("BLE disconnected", category: "Cap")
    }

    private func endInterruptionIfNeeded() {
        guard let sid = activeSessionID,
              observation?.latestSnapshot.session.activeInterruption != nil
        else { return }
        observation?.append(.interruptionEnded(sessionID: sid, eventTime: .now()))
    }

    // MARK: - Capture Start (subscribe to pure publisher)

    private func startCapture() {
        guard captureSubscription == nil,
              let friend, let codecType = friend.codec,
              let bleManager, let obs = observation
        else { return }
        codecObserver?.cancel()
        codecObserver = nil

        currentRecording = createRecording(codecType: codecType)
        guard let recording = currentRecording else { return }
        isOpusCapture = codecType.isOpus

        // Non-Opus: open file for incremental writes
        guard isOpusCapture || recording.startRecording(
            usingCodec: (try? codecType.codec)!, isOpus: false
        ) else { return }

        opusBuffer = []
        captureGateOpen = true
        isCapturing = true

        log.info("[Cap] segment: \(recording.filename)")
        FileLogger.shared.log("segment: \(recording.filename)", category: "Cap")

        let chunkHandler = makeChunkHandler(obs)
        let gapHandler = makeGapHandler(obs)

        captureSubscription = audioCapturePublisher(
            source: bleManager.valueChanges,
            audioUUID: Friend.audioCharacteristicUUID,
            isGateOpen: { [weak self] in self?.captureGateOpen ?? false },
            onPacketGap: { gap in gapHandler(gap, Date()) }
        )
        .sink { [weak self] packets in
            guard let self else { return }
            let now = Date()
            if self.isOpusCapture {
                self.handleOpusFrames(packets, chunkHandler: chunkHandler, at: now)
            } else {
                self.handleWavPackets(packets, chunkHandler: chunkHandler, at: now)
            }
        }

        friend.enableAudioNotify()
        log.info("[Cap] capture started")
    }

    // MARK: - Frame handling (buffer lives here, not in a class)

    private func handleOpusFrames(
        _ packets: [AudioPacket],
        chunkHandler: (RecordingChunkMetrics, Date) -> Void,
        at now: Date
    ) {
        let frames = packets.map(\.packetData)
        opusBuffer.append(contentsOf: frames)
        bufferedFrameCount = opusBuffer.count

        let metrics = RecordingChunkMetrics(
            byteCount: frames.reduce(0) { $0 + $1.count },
            sampleCount: packets.count * 320,
            sampleRate: 16000
        )
        chunkHandler(metrics, now)

        if opusBuffer.count >= captureSegmentFrameLimit { rotateSegment() }
    }

    private func handleWavPackets(
        _ packets: [AudioPacket],
        chunkHandler: (RecordingChunkMetrics, Date) -> Void,
        at now: Date
    ) {
        currentRecording?.append(packets: packets).map { chunkHandler($0, now) }
    }

    // MARK: - Segment rotation (5-min auto-save)

    private func rotateSegment() {
        let frames = opusBuffer
        opusBuffer = []
        bufferedFrameCount = 0

        guard let recording = currentRecording,
              let codecType = friend?.codec,
              let codec = try? codecType.codec
        else { return }

        let summary = recording.writeAllFrames(frames, usingCodec: codec)
        (summary?.sampleCount ?? 0 > 0)
            ? onStreamSegmentSaved?(recording.filename, summary?.fileDuration ?? 0)
            : ()

        self.currentRecording = createRecording(codecType: codecType)
        log.info("[Cap] rotated → \(self.currentRecording?.filename ?? "?")")
    }

    // MARK: - Close segment (disconnect)

    private func closeSegment(modelContext: ModelContext) {
        captureSubscription?.cancel()
        captureSubscription = nil
        isCapturing = false

        let frames = opusBuffer
        opusBuffer = []
        bufferedFrameCount = 0

        let codecType = friend?.codec
        let exportSummary: RecordingExportSummary? = !frames.isEmpty
            ? currentRecording.flatMap { recording in
                (try? codecType?.codec).flatMap { recording.writeAllFrames(frames, usingCodec: $0) }
            }
            : currentRecording?.closeRecording()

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

        observation.map { obs in currentRecording?.applyProjectionSummary(obs.latestSnapshot) }

        let hasAudio = exportSummary.map { $0.sampleCount > 0 } ?? false
        currentRecording.map { recording in
            hasAudio
                ? add(modelContext: modelContext, recording: recording)
                : {
                    try? FileManager.default.removeItem(at: recording.fileURL)
                    log.info("[Cap] dropped empty segment: \(recording.filename)")
                }()
        }
        currentRecording = nil
    }

    // MARK: - Observation handlers

    private func makeChunkHandler(
        _ obs: RecordingObservationSession
    ) -> (RecordingChunkMetrics, Date) -> Void {
        let sid = obs.sessionID
        return { [weak obs] metrics, receivedAt in
            let elapsed = obs?.latestSnapshot.session.sessionElapsed ?? 0
            FileLogger.shared.heartbeat("alive: elapsed=\(Int(elapsed))s", category: "Cap")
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

// MARK: - Recording CRUD & Session

extension CaptureCoordinator {
    private static let sessionIDKey = "com.pluralreality.omi.activeSessionID"

    var persistentSessionID: UUID {
        UserDefaults.standard.string(forKey: Self.sessionIDKey)
            .flatMap(UUID.init(uuidString:))
            ?? {
                let newID = UUID()
                UserDefaults.standard.set(newID.uuidString, forKey: Self.sessionIDKey)
                return newID
            }()
    }

    func add(modelContext: ModelContext, recording: Recording) {
        modelContext.insert(recording)
    }

    func createRecording(codecType: Friend.FriendCodec) -> Recording {
        Recording(filename: "\(recordingTimestamp())-stream.\(codecType.fileExtension)")
    }

    func listRecordings(modelContext: ModelContext) {
        do {
            let recordings = try modelContext.fetch(FetchDescriptor<Recording>())
            recordings.forEach { print("Recording \($0.id): \($0.filename)") }
            let files = try FileManager.default.contentsOfDirectory(atPath: documentsDirectory().path())
            files.forEach { print(documentsDirectory().appendingPathComponent($0)) }
        } catch { print(error.localizedDescription) }
    }

    func syncDatabase(modelContext: ModelContext) {
        do {
            let files = try FileManager.default.contentsOfDirectory(atPath: documentsDirectory().path())
            let known = Set(try modelContext.fetch(FetchDescriptor<Recording>()).map(\.filename))
            files.filter { !known.contains($0) }.forEach { filename in
                let recording = Recording(filename: filename)
                recording.readInfo()
                recording.loadProjectionSnapshot().map { recording.applyProjectionSummary($0) }
                modelContext.insert(recording)
            }
        } catch { print(error.localizedDescription) }
    }

    func removeRecording(modelContext: ModelContext, recording: Recording) {
        do {
            modelContext.delete(recording)
            try FileManager.default.removeItem(at: recording.fileURL)
        } catch { print(error.localizedDescription) }
    }

    private static var sessionJournalURL: URL {
        documentsDirectory().appendingPathComponent("active-session.facts.jsonl")
    }

    func ensureSession() {
        guard observation == nil else { return }
        let sid = persistentSessionID
        let obs = RecordingObservationSession(sessionID: sid, journalURL: Self.sessionJournalURL)
        observation = obs
        observationObserver = obs.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
        let isNew = obs.latestSnapshot.session.sessionStartedAt == nil
        if isNew { obs.append(.sessionStarted(sessionID: sid, eventTime: .now())) }
        let status = isNew ? "created" : "resumed"
        log.info("[Cap] session \(sid) \(status)")
        FileLogger.shared.log("session \(sid) \(status)", category: "Cap")
    }
}

// MARK: - Audio Interruption & Queries

extension CaptureCoordinator {
    func observeAudioInterruptions(_ manager: AudioSessionManager) {
        interruptionObserver = manager.interruptions
            .receive(on: DispatchQueue.main)
            .sink { [weak self] event in self?.handleAudioInterruption(event) }
    }

    private func handleAudioInterruption(_ event: AudioInterruptionEvent) {
        guard let sid = activeSessionID else { return }
        switch event {
        case .began:
            captureGateOpen = false
            observation?.append(
                .interruptionStarted(sessionID: sid, eventTime: .now(), reason: .audioInterruption)
            )
            log.info("[Cap] audio interruption began")
        case .ended(let shouldResume):
            guard shouldResume else { return }
            captureGateOpen = true
            friend?.enableAudioNotify()
            observation?.append(.interruptionEnded(sessionID: sid, eventTime: .now()))
            log.info("[Cap] audio interruption ended, resumed")
        }
    }

    func sessionSnapshot(at date: Date) -> RecordingProjectionSnapshot? {
        observation?.snapshot(at: date)
    }

    func sessionElapsed(at date: Date) -> TimeInterval {
        sessionSnapshot(at: date)?.session.sessionElapsed ?? 0
    }
}
