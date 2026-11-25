//
//  StorageSyncManager.swift
//  noli
//
//  Effect handler for the multi-file storage sync protocol (fw 3.0.17–3.0.19).
//  Session flow: time sync → LIST → per-file READ (oldest first, resume via
//  cursor) → firmware auto-deletes after {100} → re-LIST until nothing is left.
//
//  The pure core (StorageSyncCore) owns all parsing and per-file reduction;
//  this class owns BLE I/O, the frame journal, timers, and cursor persistence.
//

import AVFoundation
import Combine
import CoreBluetooth
import Foundation
import os

@MainActor
final class StorageSyncManager: ObservableObject {
    let log = Logger(subsystem: "com.pluralreality.omi", category: "StorageSync")

    @Published var state: StorageSyncState = .idle
    @Published var progress = StorageSyncProgress.zero
    /// Files with unsynced bytes discovered in the last LIST window.
    @Published private(set) var pendingFileCount = 0

    // MARK: - Transport / codec

    var subscription: AnyCancellable?
    var codecObserver: AnyCancellable?
    weak var bleManager: BLEManager?
    weak var friend: Friend?
    weak var observationProvider: (any RecordingObservationProviding)?
    var codec: Codec?
    var isOpusCodec = false

    // MARK: - Per-file transfer state

    var currentTarget: SyncTarget?
    var latestAccumulator = TransferAccumulator.empty
    /// Counters accumulated before the last mid-file retry (the reducer
    /// restarts from .empty on each re-issued READ).
    var transferBaseBlocks = 0
    var transferBaseFrames = 0
    var transferBaseAudioBytes: UInt32 = 0
    /// Frames turned into Recording files for the current target this session.
    var framesMaterialized = 0
    var frameJournal: FrameJournal?

    // MARK: - Session state

    var cursors: [UInt32: FileSyncCursor] = StorageSyncManager.loadCursors()
    var excludedTimestamps: Set<UInt32> = []
    /// Incremented on every session begin/teardown — delayed closures capture
    /// it so a stale timer from session N can never act on session N+1.
    var sessionGeneration = 0
    var awaitingListResponse = false
    var listRetriesRemaining = 0
    var transferRetriesRemaining = 0
    var sessionHadWork = false
    var syncStartedAt = Date()
    var disconnectedAt: Date?
    var estimatedCaptureStart = Date()
    var lastActivityAt = Date()
    var watchdogTimer: Timer?

    /// TMP-file fallback rate: one 440B block ≈ 5 Opus frames @ 20ms → ~4.4 KB/s.
    static let estimatedStorageBytesPerSecond: Double = 4400.0
    static let listRetryCount = 3
    static let transferRetryCount = 5

    /// Called with (filename, duration) of each materialized segment.
    var onSegmentCompleted: ((String, TimeInterval) -> Void)?

    // MARK: - Connect / disconnect

    func handleReconnect(friend: Friend, bleManager: BLEManager) {
        self.friend = friend
        self.bleManager = bleManager

        // RTC first, before any storage operation: unsynced devices record
        // into TMP files that are deleted at every boot; this write also
        // triggers the firmware's TMP → real-timestamp rename.
        friend.syncTime()

        codecObserver?.cancel()
        if state == .syncing {
            flushAndTearDown()
            state = .idle
            log.info("[SDSync] Cleared stale sync")
        }

        codecObserver = friend.$codec
            .compactMap { $0 }
            .first()
            .sink { [weak self] codecType in
                guard let self, let bleManager = self.bleManager else { return }
                self.beginSession(codecType: codecType, bleManager: bleManager)
            }
    }

    func handleDisconnect() {
        codecObserver?.cancel()
        codecObserver = nil
        disconnectedAt = Date()
        guard state == .syncing else { return }
        appendToJournal(latestAccumulator.pendingFrames)
        flushAndTearDown()
        state = .idle
        log.info("[SDSync] Disconnected mid-sync — cursor persisted")
    }

    func stopSync() {
        guard state == .syncing else { return }
        writeStorage(StorageCommand.build(command: StorageCommand.stop))
        appendToJournal(latestAccumulator.pendingFrames)
        flushAndTearDown()
        state = .idle
        log.info("[SDSync] Stopped manually")
    }

    // MARK: - Session

    func beginSession(codecType: Friend.FriendCodec, bleManager: BLEManager) {
        guard state != .syncing else {
            log.warning("[SDSync] Already syncing, ignoring beginSession")
            return
        }
        guard makeCodec(codecType) != nil else { return }

        state = .syncing
        sessionGeneration += 1
        sessionHadWork = false
        syncStartedAt = Date()
        listRetriesRemaining = Self.listRetryCount
        excludedTimestamps = []

        subscription = makeSessionSubscription(bleManager: bleManager)
        friend?.enableStorageDataNotify()
        startWatchdog()

        // STOP any stale transfer, then LIST after the ack has passed —
        // the [0] ack byte is indistinguishable from an empty-list response,
        // so the list request must not be in flight when it arrives.
        writeStorage(StorageCommand.build(command: StorageCommand.stop))
        let generation = sessionGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, self.sessionGeneration == generation, self.currentTarget == nil else { return }
            self.writeListRequest()
        }
        log.info("[SDSync] Session started")
    }

    func writeListRequest() {
        awaitingListResponse = true
        lastActivityAt = Date()
        writeStorage(StorageCommand.build(command: StorageCommand.listFiles))
        log.info("[SDSync] LIST requested (retries left: \(self.listRetriesRemaining))")
    }

    func retryListAfterDelay(_ delay: TimeInterval) {
        awaitingListResponse = false
        listRetriesRemaining -= 1
        guard listRetriesRemaining > 0 else {
            tearDown()
            state = .error("File list unavailable")
            return
        }
        let generation = sessionGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.sessionGeneration == generation, self.currentTarget == nil else { return }
            self.writeListRequest()
        }
    }

    func handleListResponse(_ response: FileListResponse) {
        awaitingListResponse = false
        switch response {
        case .notReady:
            log.info("[SDSync] Storage not ready — retrying LIST")
            retryListAfterDelay(0.7)
        case .empty:
            cursors = [:]
            saveCursors()
            finishSession()
        case .entries(let entries):
            handleFileEntries(entries)
        }
    }

    private func handleFileEntries(_ entries: [StorageFileEntry]) {
        let unsyncedCount = entries.filter { entry in
            let cursor = entry.timestamp > 0 ? (cursors[entry.timestamp] ?? .zero) : .zero
            return cursor.byteOffset < entry.sizeBytes
        }.count
        pendingFileCount = unsyncedCount
        log.info("[SDSync] LIST: \(entries.count) files in window, \(unsyncedCount) unsynced")

        guard let target = nextSyncTarget(
            entries: entries, cursors: cursors, excluding: excludedTimestamps
        ) else {
            finishSession()
            return
        }
        listRetriesRemaining = Self.listRetryCount
        startFileTransfer(target)
    }

    func finishSession() {
        let completed = sessionHadWork
        tearDown()
        pendingFileCount = 0
        state = completed ? .completed : .idle
        log.info("[SDSync] Session finished (hadWork: \(completed))")
    }

    // MARK: - Per-file transfer

    func startFileTransfer(_ target: SyncTarget) {
        currentTarget = target
        sessionHadWork = true
        latestAccumulator = .empty
        transferBaseBlocks = 0
        transferBaseFrames = 0
        transferBaseAudioBytes = 0
        framesMaterialized = 0
        transferRetriesRemaining = Self.transferRetryCount

        // Fresh journal: the cursor only advances on materialization, so any
        // leftover frames from a crashed session will be re-received anyway.
        var journal = FrameJournal(url: documentsDirectory().appendingPathComponent("sd-sync-journal.bin"))
        try? journal.clear()
        frameJournal = journal

        let unsyncedBytes = target.entry.sizeBytes - target.startOffset
        estimatedCaptureStart = disconnectedAt
            ?? Date().addingTimeInterval(-Double(unsyncedBytes) / Self.estimatedStorageBytesPerSecond)

        progress = StorageSyncProgress(
            totalBytes: unsyncedBytes, receivedBytes: 0, frameCount: 0, startedAt: syncStartedAt
        )

        writeStorage(StorageCommand.build(
            command: StorageCommand.readFile,
            fileIndex: UInt8(clamping: target.fileIndex),
            offset: target.startOffset
        ))
        lastActivityAt = Date()

        let epochDesc = target.entry.timestamp > 0
            ? Date(timeIntervalSince1970: TimeInterval(target.entry.timestamp)).formatted(.iso8601)
            : "TMP"
        let size = target.entry.sizeBytes
        log.info("[SDSync] READ file[\(target.fileIndex)] \(epochDesc) offset=\(target.startOffset) size=\(size)")
    }

    // MARK: - Watchdog (list timeout + mid-transfer stall)

    func startWatchdog() {
        watchdogTimer?.invalidate()
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.watchdogTick() }
        }
    }

    private func watchdogTick() {
        guard state == .syncing else { return }
        let stalledFor = Date().timeIntervalSince(lastActivityAt)
        if currentTarget == nil {
            guard awaitingListResponse, stalledFor > 3 else { return }
            log.warning("[SDSync] LIST response timeout")
            retryListAfterDelay(0)
        } else if stalledFor > 10 {
            log.warning("[SDSync] Transfer stalled for \(Int(stalledFor))s")
            retryCurrentTransfer()
        }
    }
}
