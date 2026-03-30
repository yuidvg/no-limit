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
    var recordingFile: AVAudioFile?
    var oggWriter: OggOpusWriter?
    var isOpusCodec = false
    var characteristicUUID: CBUUID?
    weak var bleManager: BLEManager?
    weak var observationProvider: (any RecordingObservationProviding)?
    var activeObservation: RecordingObservationSession?
    var usesStandaloneObservation = false
    var writtenSampleCount = 0
    var totalBytes: UInt32 = 0
    var startOffset: UInt32 = 0
    var syncStartedAt = Date()
    var disconnectedAt: Date?
    var cumulativeAudioDuration: TimeInterval = 0

    /// Estimated capture start for the current SD sync.
    /// Uses disconnect timestamp when available (precise),
    /// falls back to byte-based estimation.
    var estimatedCaptureStart: Date? {
        guard totalBytes > startOffset else { return nil }
        let unsyncedBytes = totalBytes - startOffset
        return disconnectedAt
            ?? syncStartedAt.addingTimeInterval(
                -Double(unsyncedBytes) / Self.estimatedBytesPerSecond
            )
    }

    // Calibrated from observed sync data:
    // 1,557,600 bytes ≈ 195 sec → ~7,988 bytes/sec
    static let estimatedBytesPerSecond: Double = 7988.0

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
        self.writtenSampleCount = 0
        self.cumulativeAudioDuration = 0

        self.isOpusCodec = codecType.isOpus

        guard
            let newCodec = makeCodec(codecType),
            let output = makeOutputFile(codec: newCodec, isOpus: codecType.isOpus)
        else { return }

        attachObservation(fileURL: output.url)
        beginTransfer(bleManager: bleManager, characteristicUUID: characteristicUUID, offset: offset)
        scheduleTimeoutGuard()

        progress = StorageSyncProgress(
            totalBytes: totalBytes > offset ? totalBytes - offset : 0,
            receivedBytes: 0,
            frameCount: 0,
            startedAt: syncStartedAt
        )

        let unsyncedBytes = totalBytes > offset ? totalBytes - offset : 0
        let captureDesc = estimatedCaptureStart.map { "\($0)" } ?? "unknown"
        let basis = disconnectedAt != nil ? "disconnect" : "bytes"
        log.info(
            "[SDSync] Started: total=\(totalBytes) off=\(offset) unsync=\(unsyncedBytes)"
        )
        log.info("[SDSync] estCapture=\(captureDesc) basis=\(basis)")
        log.info("[SDSync] Output file: \(output.url.path)")
    }

    func stopSync() {
        guard state == .syncing, let characteristicUUID else { return }
        bleManager?.writeValue(
            data: StorageCommand.build(command: StorageCommand.stop),
            forCharacteristic: characteristicUUID
        )
        appendStandaloneInterruptionFact(reason: .manualStop)
        appendStandaloneSessionEndedFact()
        flushAndTearDown()
        state = .idle
        log.info("[SDSync] Stopped manually")
    }

    func handleDisconnect() {
        storageObserver?.cancel()
        storageObserver = nil
        disconnectedAt = Date()
        guard state == .syncing else { return }
        appendStandaloneInterruptionFact(reason: .sdSyncDisconnected)
        appendStandaloneSessionEndedFact()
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
