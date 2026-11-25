//
//  StorageSyncManager+Internals.swift
//  noli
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
        isOpusCodec = codecType.isOpus
        return newCodec
    }

    func writeStorage(_ data: Data) {
        bleManager?.writeValue(data: data, forCharacteristic: Friend.storageDataCharacteristicUUID)
    }

    // MARK: - Session subscription (single stream, phase-routed)

    func makeSessionSubscription(bleManager: BLEManager) -> AnyCancellable {
        bleManager.valueChanges
            .filter { (uuid, _) in uuid == Friend.storageDataCharacteristicUUID }
            .map { (_, data) in data }
            .sink(
                receiveCompletion: { [weak self] _ in
                    self?.log.info("[SDSync] Stream completed")
                },
                receiveValue: { [weak self] data in
                    self?.handlePacket(data)
                }
            )
    }

    func handlePacket(_ data: Data) {
        lastActivityAt = Date()
        guard currentTarget != nil else {
            // List phase: only a response to an in-flight LIST is meaningful —
            // this also drops the [0] ack of the session-opening STOP.
            guard awaitingListResponse, let response = parseFileListNotification(data) else { return }
            handleListResponse(response)
            return
        }
        latestAccumulator = reduceTransferPacket(latestAccumulator, data)
        executeEffects(latestAccumulator)
        publishProgress(latestAccumulator)
    }

    // MARK: - Effect dispatch

    func executeEffects(_ acc: TransferAccumulator) {
        acc.effects.forEach { effect in
            switch effect {
            case .flush(let frames):
                appendToJournal(frames)
            case .materializeSegment:
                materializeSegment()
            case .sendHeartbeat:
                writeStorage(StorageCommand.build(command: StorageCommand.heartbeat))
            case .fileComplete:
                completeCurrentFile()
            case .retryTransfer:
                retryCurrentTransfer()
            case .refreshList:
                log.warning("[SDSync] File vanished on device — re-enumerating")
                currentTarget = nil
                writeListRequest()
            case .terminal(let newState):
                tearDown()
                state = newState
            }
        }
    }

    // MARK: - Journal append (event persistence)

    func appendToJournal(_ frames: [Data]) {
        let validFrames = frames.filter { !$0.isEmpty }
        let skipped = frames.count - validFrames.count
        if skipped > 0 {
            log.warning("[SDSync] Skipped \(skipped)/\(frames.count) empty frames")
        }
        guard !validFrames.isEmpty else { return }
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
            let fileEpoch: Date? = currentTarget.flatMap { target in
                target.entry.timestamp > 0
                    ? Date(timeIntervalSince1970: TimeInterval(target.entry.timestamp))
                    : nil
            }
            let metadata = computeSDSegmentMetadata(
                fileCaptureStart: fileEpoch,
                estimatedCaptureStart: estimatedCaptureStart,
                cumulativeFrameOffset: (currentTarget?.startFrameOffset ?? 0) + framesMaterialized,
                segmentFrameCount: frames.count,
                fileExtension: isOpusCodec ? "opus" : "wav"
            )

            let duration = isOpusCodec
                ? materializeOggFile(at: metadata.fileURL, frames: frames, sampleRate: UInt32(codec.sampleRate))
                : materializeWavFile(at: metadata.fileURL, frames: frames, codec: codec)
                    .map { Double($0) / codec.sampleRate }

            guard let duration else {
                log.error("[SDSync] Materialization failed")
                return
            }

            framesMaterialized += frames.count
            onSegmentCompleted?(metadata.filename, duration)
            try frameJournal?.clear()
            persistCursorAfterMaterialize()
            let captureTime = metadata.captureStart.formatted(.iso8601)
            log.info("[SDSync] Materialized → \(metadata.filename) capture=\(captureTime)")
        } catch {
            log.error("[SDSync] Materialize error: \(error.localizedDescription)")
        }
    }

    /// Journal content always corresponds to fully-parsed 440-byte blocks,
    /// so the block-aligned offset is safe to resume TLV parsing from.
    private func persistCursorAfterMaterialize() {
        guard let target = currentTarget, target.entry.timestamp > 0 else { return }
        let blocks = transferBaseBlocks + latestAccumulator.completedBlocks
        cursors[target.entry.timestamp] = FileSyncCursor(
            byteOffset: min(target.startOffset + UInt32(blocks * storageBlockSize), target.entry.sizeBytes),
            frameOffset: target.startFrameOffset + framesMaterialized
        )
        saveCursors()
    }

    // MARK: - File completion

    func completeCurrentFile() {
        materializeSegment()

        if let target = currentTarget, target.entry.timestamp > 0 {
            cursors[target.entry.timestamp] = FileSyncCursor(
                byteOffset: target.entry.sizeBytes,
                frameOffset: target.startFrameOffset + framesMaterialized
            )
            saveCursors()
        }

        let received = transferBaseAudioBytes + latestAccumulator.audioBytesReceived
        let frames = transferBaseFrames + latestAccumulator.frameCount
        let elapsed = Date().timeIntervalSince(syncStartedAt)
        let rate = elapsed > 0 ? Double(received) / elapsed / 1024.0 : 0
        log.info("[SDSync] File done: \(frames)f \(received)B \(String(format: "%.1f", rate))KB/s")

        // Firmware auto-deletes the fully-synced file (except the active
        // recording file) — re-enumerate instead of tracking indices.
        currentTarget = nil
        latestAccumulator = .empty
        writeListRequest()
    }

    // MARK: - Mid-transfer retry (STORAGE_NOT_READY / stall)

    func retryCurrentTransfer() {
        guard let target = currentTarget else { return }
        transferRetriesRemaining -= 1

        guard transferRetriesRemaining > 0 else {
            log.error("[SDSync] Transfer retries exhausted — skipping file this session")
            appendToJournal(latestAccumulator.pendingFrames)
            materializeSegment()
            excludedTimestamps.insert(target.entry.timestamp)
            currentTarget = nil
            latestAccumulator = .empty
            // STOP any half-open transfer; the delayed LIST outlives the ack.
            writeStorage(StorageCommand.build(command: StorageCommand.stop))
            let generation = sessionGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self, self.sessionGeneration == generation, self.currentTarget == nil else { return }
                self.writeListRequest()
            }
            return
        }

        // Flush parsed-but-unflushed frames so the on-disk journal matches the
        // block-aligned resume offset, then restart the reducer from empty.
        appendToJournal(latestAccumulator.pendingFrames)
        transferBaseBlocks += latestAccumulator.completedBlocks
        transferBaseFrames += latestAccumulator.frameCount
        transferBaseAudioBytes += latestAccumulator.audioBytesReceived
        latestAccumulator = .empty

        let resumeOffset = target.startOffset + UInt32(transferBaseBlocks * storageBlockSize)
        log.info("[SDSync] Retrying READ from offset \(resumeOffset) (retries left: \(self.transferRetriesRemaining))")
        let generation = sessionGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.sessionGeneration == generation, self.currentTarget == target else { return }
            self.writeStorage(StorageCommand.build(
                command: StorageCommand.readFile,
                fileIndex: UInt8(clamping: target.fileIndex),
                offset: resumeOffset
            ))
            self.lastActivityAt = Date()
        }
    }

    // MARK: - Progress

    func publishProgress(_ acc: TransferAccumulator) {
        guard let target = currentTarget else { return }
        let received = transferBaseAudioBytes + acc.audioBytesReceived
        progress = StorageSyncProgress(
            totalBytes: target.entry.sizeBytes - target.startOffset,
            receivedBytes: received,
            frameCount: transferBaseFrames + acc.frameCount,
            startedAt: syncStartedAt
        )
        if received > 0, received % (440 * 2273) < 440 {
            let pct = String(format: "%.1f%%", progress.fractionComplete * 100)
            log.info("[SDSync] Progress: \(received)B \(self.progress.frameCount)f \(pct)")
        }
    }

    // MARK: - Cursor persistence

    private static let cursorsKey = "com.pluralreality.omi.sdSyncCursors"

    static func loadCursors() -> [UInt32: FileSyncCursor] {
        UserDefaults.standard.data(forKey: cursorsKey)
            .flatMap { try? JSONDecoder().decode([String: FileSyncCursor].self, from: $0) }
            .map { decoded in
                Dictionary(uniqueKeysWithValues: decoded.compactMap { key, value in
                    UInt32(key).map { ($0, value) }
                })
            }
            ?? [:]
    }

    func saveCursors() {
        // Cap the map — files auto-delete after sync, but cursors for files
        // beyond the current LIST window are kept and pruned by recency.
        let newest200 = { (map: [UInt32: FileSyncCursor]) in
            Dictionary(uniqueKeysWithValues: map.sorted { $0.key > $1.key }.prefix(200).map { ($0.key, $0.value) })
        }
        let capped = cursors.count <= 200 ? cursors : newest200(cursors)
        cursors = capped
        let encodable = Dictionary(uniqueKeysWithValues: capped.map { (String($0.key), $0.value) })
        (try? JSONEncoder().encode(encodable)).map {
            UserDefaults.standard.set($0, forKey: Self.cursorsKey)
        }
    }

    // MARK: - Teardown

    func flushAndTearDown() {
        materializeSegment()
        tearDown()
    }

    func tearDown() {
        sessionGeneration += 1
        watchdogTimer?.invalidate()
        watchdogTimer = nil
        subscription?.cancel()
        subscription = nil
        codecObserver?.cancel()
        codecObserver = nil
        awaitingListResponse = false
        friend?.disableStorageDataNotify()
        frameJournal = nil
        codec = nil
        isOpusCodec = false
        currentTarget = nil
        latestAccumulator = .empty
        transferBaseBlocks = 0
        transferBaseFrames = 0
        transferBaseAudioBytes = 0
        framesMaterialized = 0
        excludedTimestamps = []
        // disconnectedAt is intentionally preserved — used by the next session
    }
}
