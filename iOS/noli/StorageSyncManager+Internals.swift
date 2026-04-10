//
//  StorageSyncManager+Internals.swift
//  PALApp
//

import AVFoundation
import Combine
import CoreBluetooth
import Foundation

extension StorageSyncManager {
    func makeCodec(_ codecType: Friend.FriendCodec) -> Codec? {
        guard let newCodec = try? codecType.codec else {
            log.error("[SDSync] Failed to create codec")
            state = .error("Codec initialization failed")
            return nil
        }
        codec = newCodec
        return newCodec
    }

    func makeSubscription(
        bleManager: BLEManager,
        characteristicUUID: CBUUID
    ) -> AnyCancellable {
        bleManager.valueChanges
            .filter { [characteristicUUID] (uuid, _) in uuid == characteristicUUID }
            .map { (_, data) in data }
            .scan(SyncAccumulator.empty, reduceSyncPacket)
            .sink(
                receiveCompletion: { [weak self] _ in
                    self?.log.info("[SDSync] Stream completed")
                },
                receiveValue: { [weak self] acc in
                    self?.executeEffects(acc)
                    self?.publishProgress(acc)
                }
            )
    }

    func beginTransfer(
        bleManager: BLEManager,
        characteristicUUID: CBUUID,
        offset: UInt32
    ) {
        subscription = makeSubscription(bleManager: bleManager, characteristicUUID: characteristicUUID)
        bleManager.setNotify(enabled: true, forCharacteristics: characteristicUUID)
        bleManager.writeValue(
            data: StorageCommand.build(command: StorageCommand.read, offset: offset),
            forCharacteristic: characteristicUUID
        )
        state = .syncing
    }

    func scheduleTimeoutGuard() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, self.state == .syncing, self.progress.receivedBytes == 0 else { return }
            self.log.error("[SDSync] Timeout: no data received within 10 seconds")
            self.tearDown()
            self.state = .error("Timeout: no data received")
        }
    }

    // MARK: - Effect dispatch

    func executeEffects(_ acc: SyncAccumulator) {
        // Propagate marker from pure reducer to manager state
        acc.latestMarker.map { marker in
            if latestMarker?.epoch != marker.epoch {
                log.info("[SDSync] Timestamp marker: \(marker.date.formatted(.iso8601)) at frame \(marker.frameIndex)")
            }
            latestMarker = marker
        }

        acc.effects.forEach { effect in
            switch effect {
            case .flush(let frames):
                appendToJournal(frames)
            case .materializeSegment:
                materializeSegment()
            case .sendHeartbeat:
                sendDelayedHeartbeat(acc: acc)
            case .transferComplete:
                completeTransfer(acc: acc)
            case .terminal(let newState):
                tearDown()
                state = newState
            }
        }
    }

    // MARK: - Journal append (event persistence)

    private func appendToJournal(_ frames: [Data]) {
        let validFrames = frames.filter { !$0.isEmpty }
        let skipped = frames.count - validFrames.count
        if skipped > 0 {
            log.warning("[SDSync] Skipped \(skipped)/\(frames.count) empty frames")
        }
        do {
            try frameJournal?.append(validFrames)
        } catch {
            log.error("[SDSync] Journal append error: \(error.localizedDescription)")
        }
    }

    // MARK: - Segment materialization (journal → projection)

    func materializeSegment() {
        guard let journal = frameJournal, journal.frameCount > 0,
              let codec else { return }
        do {
            let frames = try journal.readAll()
            let ext = isOpusCodec ? "opus" : "wav"
            let metadata = computeSDSegmentMetadata(
                marker: latestMarker,
                estimatedCaptureStart: estimatedCaptureStart,
                cumulativeFrameOffset: cumulativeFramesProcessed,
                segmentFrameCount: frames.count,
                fileExtension: ext
            )

            let duration = isOpusCodec
                ? materializeOggFile(at: metadata.fileURL, frames: frames, sampleRate: UInt32(codec.sampleRate))
                : materializeWavFile(at: metadata.fileURL, frames: frames, codec: codec)
                    .map { Double($0) / codec.sampleRate }

            guard let duration else {
                log.error("[SDSync] Materialization failed")
                return
            }

            cumulativeFramesProcessed += frames.count
            onSegmentCompleted?(metadata.filename, duration)
            try frameJournal?.clear()
            let captureTime = metadata.captureStart.formatted(.iso8601)
            log.info("[SDSync] Materialized → \(metadata.filename) capture=\(captureTime)")
        } catch {
            log.error("[SDSync] Materialize error: \(error.localizedDescription)")
        }
    }

    // MARK: - Heartbeat

    private func sendDelayedHeartbeat(acc: SyncAccumulator) {
        log.debug("[SDSync] Heartbeat at \(acc.receivedBytes)B \(acc.frameCount)f (200ms delay)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.characteristicUUID.map { uuid in
                self?.bleManager?.writeValue(
                    data: StorageCommand.build(command: StorageCommand.heartbeat),
                    forCharacteristic: uuid
                )
            }
        }
    }

    // MARK: - Transfer complete

    private func completeTransfer(acc: SyncAccumulator) {
        let elapsed = Date().timeIntervalSince(syncStartedAt)
        let rate = elapsed > 0 ? Double(acc.receivedBytes) / elapsed / 1024.0 : 0
        let elapsedStr = String(format: "%.1f", elapsed)
        let rateStr = String(format: "%.1f", rate)
        log.info("[SDSync] Done: \(acc.frameCount)f \(acc.receivedBytes)B \(elapsedStr)s \(rateStr)KB/s")
        materializeSegment()
        characteristicUUID.map { uuid in
            bleManager?.writeValue(
                data: StorageCommand.build(command: StorageCommand.delete),
                forCharacteristic: uuid
            )
        }
        tearDown()
        state = .completed
    }

    // MARK: - Progress

    func publishProgress(_ acc: SyncAccumulator) {
        let unsyncedTotal = totalBytes > startOffset ? totalBytes - startOffset : 0
        progress = StorageSyncProgress(
            totalBytes: unsyncedTotal, receivedBytes: acc.receivedBytes,
            frameCount: acc.frameCount, startedAt: syncStartedAt
        )
        if acc.receivedBytes > 0, acc.receivedBytes % (440 * 2273) < 440 {
            let pct = String(format: "%.1f%%", progress.fractionComplete * 100)
            log.info("[SDSync] Progress: \(acc.receivedBytes)B \(acc.frameCount)f \(pct)")
        }
    }

    // MARK: - Teardown

    func flushAndTearDown() {
        materializeSegment()
        tearDown()
    }

    func tearDown() {
        subscription?.cancel()
        subscription = nil
        storageObserver?.cancel()
        storageObserver = nil
        characteristicUUID.map { bleManager?.setNotify(enabled: false, forCharacteristics: $0) }
        frameJournal = nil
        latestMarker = nil
        codec = nil
        isOpusCodec = false
        characteristicUUID = nil
        activeObservation = nil
        usesStandaloneObservation = false
        // disconnectedAt is intentionally preserved — used by next sync
    }
}
