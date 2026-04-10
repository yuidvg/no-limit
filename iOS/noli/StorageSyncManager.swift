//
//  StorageSyncManager.swift
//  PALApp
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

    var subscription: AnyCancellable?
    var storageObserver: AnyCancellable?
    var codec: Codec?
    var isOpusCodec = false
    var characteristicUUID: CBUUID?
    weak var bleManager: BLEManager?
    weak var observationProvider: (any RecordingObservationProviding)?
    var activeObservation: RecordingObservationSession?
    var usesStandaloneObservation = false
    var frameJournal: FrameJournal?
    var totalBytes: UInt32 = 0
    var startOffset: UInt32 = 0
    var syncStartedAt = Date()
    var disconnectedAt: Date?
    var estimatedCaptureStart = Date()
    var cumulativeFramesProcessed = 0
    var latestMarker: TimestampMarker?

    // Calibrated: 1,557,600 bytes ≈ 195 sec → ~7,988 bytes/sec
    static let estimatedBytesPerSecond: Double = 7988.0

    /// Called with (filename, duration) of each materialized segment.
    var onSegmentCompleted: ((String, TimeInterval) -> Void)?

    func handleReconnect(friend: Friend, bleManager: BLEManager) {
        storageObserver?.cancel()
        storageObserver = nil

        if state == .syncing {
            flushAndTearDown()
            state = .idle
            log.info("[SDSync] Cleared stale sync")
        }

        if let info = friend.storageInfo, info.hasUnsyncedData, let codec = friend.codec {
            startSync(
                bleManager: bleManager,
                characteristicUUID: Friend.storageDataCharacteristicUUID,
                totalBytes: info.totalBytes,
                offset: info.offset,
                codecType: codec
            )
            return
        }

        storageObserver = Publishers.CombineLatest(friend.$codec, friend.$storageInfo)
            .compactMap { (codec, info) -> (Friend.FriendCodec, StorageInfo)? in
                guard let codec, let info, info.hasUnsyncedData else { return nil }
                return (codec, info)
            }
            .first()
            .sink { [weak self] (codec, info) in
                self?.startSync(
                    bleManager: bleManager,
                    characteristicUUID: Friend.storageDataCharacteristicUUID,
                    totalBytes: info.totalBytes,
                    offset: info.offset,
                    codecType: codec
                )
            }

        log.info("[SDSync] Waiting for storage info before auto-sync")
    }

    func startSync(
        bleManager: BLEManager,
        characteristicUUID: CBUUID,
        totalBytes: UInt32,
        offset: UInt32,
        codecType: Friend.FriendCodec
    ) {
        guard state != .syncing else {
            log.warning("[SDSync] Already syncing, ignoring startSync")
            return
        }

        self.bleManager = bleManager
        self.characteristicUUID = characteristicUUID
        self.totalBytes = totalBytes
        self.startOffset = offset
        self.syncStartedAt = Date()
        self.isOpusCodec = codecType.isOpus
        self.cumulativeFramesProcessed = 0

        // Estimate when recording started: now - (unsynced audio duration)
        let unsyncedBytes = totalBytes > offset ? totalBytes - offset : 0
        let estimatedDuration = Double(unsyncedBytes) / Self.estimatedBytesPerSecond
        self.estimatedCaptureStart = disconnectedAt
            ?? syncStartedAt.addingTimeInterval(-estimatedDuration)

        guard makeCodec(codecType) != nil else { return }

        let journalURL = documentsDirectory()
            .appendingPathComponent("sd-sync-journal.bin")
        frameJournal = FrameJournal(url: journalURL)

        beginTransfer(bleManager: bleManager, characteristicUUID: characteristicUUID, offset: offset)
        scheduleTimeoutGuard()

        progress = StorageSyncProgress(
            totalBytes: unsyncedBytes,
            receivedBytes: 0,
            frameCount: 0,
            startedAt: syncStartedAt
        )

        let captureStr = estimatedCaptureStart.formatted(.iso8601)
        log.info("[SDSync] Started: unsync=\(unsyncedBytes) estCapture=\(captureStr)")
        log.info("[SDSync] Journal: \(journalURL.lastPathComponent)")
    }

    func stopSync() {
        guard state == .syncing, let characteristicUUID else { return }
        bleManager?.writeValue(
            data: StorageCommand.build(command: StorageCommand.stop),
            forCharacteristic: characteristicUUID
        )
        flushAndTearDown()
        state = .idle
        log.info("[SDSync] Stopped manually")
    }

    func handleDisconnect() {
        storageObserver?.cancel()
        storageObserver = nil
        disconnectedAt = Date()
        guard state == .syncing else { return }
        flushAndTearDown()
        state = .idle
        let disconnectTime = disconnectedAt ?? Date()
        log.info("[SDSync] Disconnected at \(disconnectTime)")
    }

    func deleteStorage(friend: Friend, bleManager: BLEManager) {
        bleManager.writeValue(
            data: StorageCommand.build(command: StorageCommand.delete),
            forCharacteristic: Friend.storageDataCharacteristicUUID
        )
        log.info("[SDSync] DELETE command sent")
        // Re-read storage info after a brief delay for firmware to process
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            friend.readStorageInfo()
        }
    }
}
