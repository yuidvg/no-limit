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

    func makeOutputFile(codec: Codec, isOpus: Bool) -> (url: URL, file: AVAudioFile?)? {
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyyMMdd_HHmmss"
        let ext = isOpus ? "opus" : "wav"
        // Use estimated capture start for filename (when available),
        // falling back to transfer time.
        let captureDate = estimatedCaptureStart ?? Date()
        let filename = "SDSync_\(dateFormatter.string(from: captureDate)).\(ext)"
        let fileURL = RecordingManager.getDocumentsDirectory().appendingPathComponent(filename)

        // Opus: write raw frames to Ogg container (no decode needed)
        guard !isOpus else {
            guard let writer = try? OggOpusWriter(
                url: fileURL,
                sampleRate: UInt32(codec.sampleRate)
            ) else {
                log.error("[SDSync] Failed to create Ogg output file")
                state = .error("File creation failed")
                return nil
            }
            oggWriter = writer
            return (fileURL, nil)
        }

        // PCM/MuLaw: decode to WAV
        guard
            let format = AVAudioFormat(
                commonFormat: .pcmFormatInt16,
                sampleRate: codec.sampleRate,
                channels: 1,
                interleaved: false
            ),
            let file = try? AVAudioFile(
                forWriting: fileURL,
                settings: format.settings,
                commonFormat: .pcmFormatInt16,
                interleaved: false
            )
        else {
            log.error("[SDSync] Failed to create WAV output file")
            state = .error("File creation failed")
            return nil
        }

        recordingFile = file
        return (fileURL, file)
    }

    func attachObservation(fileURL: URL) {
        let sharedObservation = observationProvider?.activeRecordingObservation
        let observation = sharedObservation
            ?? RecordingObservationSession(journalURL: fileURL.recordingFactsJournalURL())
        activeObservation = observation
        usesStandaloneObservation = sharedObservation == nil

        if usesStandaloneObservation {
            observation.append(
                .sessionStarted(
                    sessionID: observation.sessionID,
                    eventTime: .now(at: syncStartedAt)
                )
            )
        }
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
            self.appendStandaloneSessionEndedFact()
            self.tearDown()
            self.state = .error("Timeout: no data received")
        }
    }

    func executeEffects(_ acc: SyncAccumulator) {
        acc.effects.forEach { effect in
            switch effect {
            case .flush(let frames):
                flushFramesToDisk(frames).map { metrics in
                    appendChunkCapturedFact(metrics, at: Date())
                }
            case .sendHeartbeat:
                // Throttle: delay heartbeat to yield BLE bandwidth to live audio.
                // Firmware pauses at 100 packets without heartbeat, so this
                // creates a burst-pause cycle that prevents supervision timeout.
                let bytes = acc.receivedBytes
                let frames = acc.frameCount
                log.debug("[SDSync] Heartbeat at \(bytes) bytes, \(frames) frames (delayed 200ms)")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                    self?.characteristicUUID.map { uuid in
                        self?.bleManager?.writeValue(
                            data: StorageCommand.build(command: StorageCommand.heartbeat),
                            forCharacteristic: uuid
                        )
                    }
                }
            case .transferComplete:
                let elapsed = Date().timeIntervalSince(syncStartedAt)
                let rate = elapsed > 0 ? Double(acc.receivedBytes) / elapsed / 1024.0 : 0
                let audioDur = cumulativeAudioDuration
                let calibBps = audioDur > 0 ? Double(totalBytes - startOffset) / audioDur : 0
                log.info(
                    """
                    [SDSync] Done: \(acc.frameCount) frames, \(acc.receivedBytes) bytes \
                    in \(String(format: "%.1f", elapsed))s \
                    (\(String(format: "%.1f", rate)) KB/s)
                    """
                )
                log.info(
                    "[SDSync] Audio=\(String(format: "%.1f", audioDur))s calibBps=\(String(format: "%.0f", calibBps))"
                )
                characteristicUUID.map { uuid in
                    bleManager?.writeValue(
                        data: StorageCommand.build(command: StorageCommand.delete),
                        forCharacteristic: uuid
                    )
                    log.info("[SDSync] DELETE sent after successful transfer")
                }
                appendStandaloneSessionEndedFact()
                appendStandaloneExportFact()
                tearDown()
                state = .completed
            case .terminal(let newState):
                appendStandaloneSessionEndedFact()
                tearDown()
                state = newState
            }
        }
    }

    func flushFramesToDisk(_ frames: [Data]) -> RecordingChunkMetrics? {
        guard let codec, !frames.isEmpty else { return nil }

        // Opus path: write raw frames to Ogg container (no decode)
        if let oggWriter, isOpusCodec {
            let validFrames = frames.filter { !$0.isEmpty }
            let skipped = frames.count - validFrames.count
            if skipped > 0 {
                log.warning("[SDSync] Skipped \(skipped)/\(frames.count) empty frames")
            }
            do {
                try oggWriter.writeFrames(validFrames)
                let sampleCount = validFrames.count * Int(codec.sampleRate / 1000 * 20)
                writtenSampleCount += sampleCount
                return RecordingChunkMetrics(
                    byteCount: validFrames.reduce(0) { $0 + $1.count },
                    sampleCount: sampleCount,
                    sampleRate: codec.sampleRate
                )
            } catch {
                log.error("[SDSync] Ogg write error: \(error.localizedDescription)")
                return nil
            }
        }

        // PCM/MuLaw path: decode and write WAV
        guard let recordingFile else { return nil }
        let decoded = frames.compactMap { try? codec.decode(data: $0) }
        let skipped = frames.count - decoded.count
        if skipped > 0 {
            log.warning("[SDSync] Skipped \(skipped)/\(frames.count) bad frames")
        }

        let decodedData = decoded.reduce(into: Data()) { $0.append($1) }
        guard !decodedData.isEmpty else { return nil }

        do {
            let pcmBuffer = try codec.pcmBuffer(decodedData: decodedData)
            try recordingFile.write(from: pcmBuffer)
            let sampleCount = Int(pcmBuffer.frameLength)
            writtenSampleCount += sampleCount
            return RecordingChunkMetrics(
                byteCount: frames.reduce(0) { $0 + $1.count },
                sampleCount: sampleCount,
                sampleRate: codec.sampleRate
            )
        } catch {
            log.error("[SDSync] Write error: \(error.localizedDescription)")
            return nil
        }
    }

    func appendChunkCapturedFact(_ metrics: RecordingChunkMetrics, at endTime: Date) {
        activeObservation.map { observation in
            let captureStart = estimatedCaptureStart
                .map { $0.addingTimeInterval(cumulativeAudioDuration) }
                ?? Date(timeInterval: -metrics.duration, since: endTime)
            let captureEnd = captureStart.addingTimeInterval(metrics.duration)
            cumulativeAudioDuration += metrics.duration

            let basis: RecordingCaptureClockEstimationBasis = disconnectedAt != nil
                ? .disconnectTimestamp
                : estimatedCaptureStart != nil
                    ? .storageBytesEstimate
                    : .storageTransferCompletion

            observation.append(
                .chunkCaptured(
                    sessionID: observation.sessionID,
                    source: .sdSync,
                    captureRange: RecordingTimeRange(
                        startedAt: captureStart,
                        endedAt: captureEnd
                    ),
                    captureClock: .estimated(captureStart, basis: basis),
                    byteCount: metrics.byteCount,
                    sampleCount: metrics.sampleCount
                )
            )
        }
    }

    func appendStandaloneInterruptionFact(reason: RecordingInterruptionReason) {
        guard usesStandaloneObservation, let observation = activeObservation else { return }
        observation.append(
            .interruptionStarted(
                sessionID: observation.sessionID,
                eventTime: .now(),
                reason: reason
            )
        )
    }

    func appendStandaloneSessionEndedFact() {
        guard usesStandaloneObservation, let observation = activeObservation else { return }
        observation.append(
            .sessionEnded(
                sessionID: observation.sessionID,
                eventTime: .now()
            )
        )
    }

    func appendStandaloneExportFact() {
        guard
            usesStandaloneObservation,
            let observation = activeObservation,
            let codec
        else { return }

        let fileDuration = oggWriter.map(\.duration)
            ?? (codec.sampleRate > 0 ? Double(writtenSampleCount) / codec.sampleRate : 0)
        observation.append(
            .exportFinalized(
                sessionID: observation.sessionID,
                eventTime: .now(),
                fileDuration: fileDuration,
                sampleCount: writtenSampleCount
            )
        )
    }

    func publishProgress(_ acc: SyncAccumulator) {
        let unsyncedTotal = totalBytes > startOffset ? totalBytes - startOffset : 0
        let newProgress = StorageSyncProgress(
            totalBytes: unsyncedTotal,
            receivedBytes: acc.receivedBytes,
            frameCount: acc.frameCount,
            startedAt: syncStartedAt
        )
        progress = newProgress

        if acc.receivedBytes > 0, acc.receivedBytes % (440 * 2273) < 440 {
            log.info(
                """
                [SDSync] Progress: \(acc.receivedBytes) bytes, \(acc.frameCount) frames, \
                \(String(format: "%.1f%%", newProgress.fractionComplete * 100))
                """
            )
        }
    }

    func flushAndTearDown() {
        tearDown()
    }

    func tearDown() {
        subscription?.cancel()
        subscription = nil
        storageObserver?.cancel()
        storageObserver = nil
        characteristicUUID.map { bleManager?.setNotify(enabled: false, forCharacteristics: $0) }
        try? oggWriter?.finalize()
        oggWriter = nil
        recordingFile = nil
        codec = nil
        isOpusCodec = false
        characteristicUUID = nil
        activeObservation = nil
        usesStandaloneObservation = false
        writtenSampleCount = 0
        cumulativeAudioDuration = 0
        // disconnectedAt is intentionally preserved — used by next sync
    }
}
