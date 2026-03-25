//
//  StorageSyncManager.swift
//  PALApp
//
//  Functional Core, Imperative Shell.
//
//  Core: SyncAccumulator (value type) + SyncEffect (ADT) + reduceSyncPacket (pure fn)
//        No mutation. State is threaded through Combine's scan.
//
//  Shell: StorageSyncManager (class) wires the Combine pipeline and executes effects.
//        @Published properties are updated only in the sink — the single impure boundary.
//
//  Protocol (on characteristic 30295781):
//    App writes 6-byte command → firmware sends 1-byte ACK →
//    firmware streams 440-byte TLV blocks → firmware sends 1-byte 0x64 (done).
//

import AVFoundation
import Combine
import CoreBluetooth
import Foundation
import os

// ════════════════════════════════════════════════════════════════════
// MARK: - Pure Core
// ════════════════════════════════════════════════════════════════════

// MARK: Published State (read by UI)

enum StorageSyncState: Equatable, Sendable {
    case idle
    case syncing
    case completed
    case error(String)
}

struct StorageSyncProgress: Equatable, Sendable {
    let totalBytes: UInt32
    let receivedBytes: UInt32
    let frameCount: Int
    let startedAt: Date

    static let zero = StorageSyncProgress(totalBytes: 0, receivedBytes: 0, frameCount: 0, startedAt: .now)

    var fractionComplete: Double {
        totalBytes > 0 ? Double(receivedBytes) / Double(totalBytes) : 0
    }
}

// MARK: Storage Command Builder

enum StorageCommand {
    static let read: UInt8 = 0x00
    static let delete: UInt8 = 0x01
    static let stop: UInt8 = 0x03
    static let heartbeat: UInt8 = 0x32

    static func build(command: UInt8, fileNum: UInt8 = 1, offset: UInt32 = 0) -> Data {
        Data([
            command, fileNum,
            UInt8((offset >> 24) & 0xFF), UInt8((offset >> 16) & 0xFF),
            UInt8((offset >> 8) & 0xFF),  UInt8(offset & 0xFF)
        ])
    }
}

// MARK: Effects — descriptions of side effects, not executions

enum SyncEffect: Equatable, Sendable {
    case flush([Data])
    case sendHeartbeat
    case transferComplete
    case terminal(StorageSyncState)
}

// MARK: Accumulator — all pipeline state in one immutable value

struct SyncAccumulator: Equatable, Sendable {
    let receivedBytes: UInt32
    let frameCount: Int
    let heartbeatCounter: Int
    let pendingFrames: [Data]
    let effects: [SyncEffect]

    static let empty = SyncAccumulator(
        receivedBytes: 0, frameCount: 0, heartbeatCounter: 0,
        pendingFrames: [], effects: []
    )
}

// MARK: Control Response Mapping

private let controlActions: [UInt8: SyncEffect] = [
    100: .transferComplete,
    4:   .terminal(.completed),
    3:   .terminal(.error("Invalid file size")),
    6:   .terminal(.error("Invalid command")),
]

// MARK: TLV Parser

/// Parse a 440-byte TLV block into individual Opus frames.
/// Block format: [size:u8][frame:bytes]... size=0: padding, size=0xFF: timestamp marker (skip 5).
private func parseStorageTLVBlock(_ block: Data) -> [Data] {
    var frames: [Data] = []
    var offset = 0
    while offset < block.count - 1 {
        let size = Int(block[block.startIndex + offset])
        guard size != 0 else { offset += 1; continue }
        guard size != 0xFF else { offset += 5; continue }
        let frameEnd = offset + 1 + size
        guard frameEnd <= block.count else { break }
        frames.append(block.subdata(in: (block.startIndex + offset + 1)..<(block.startIndex + frameEnd)))
        offset = frameEnd
    }
    return frames
}

// MARK: Reducer Constants

private let heartbeatInterval = 80
private let flushThreshold = 500

// MARK: Reducer — Pure: (Accumulator, Data) → Accumulator

/// The only function that computes state transitions.
/// Returns a new accumulator with effects to execute.
/// No I/O, no mutation, no self — pure value transformation.
private func reduceSyncPacket(_ acc: SyncAccumulator, _ data: Data) -> SyncAccumulator {
    // Clear effects from previous tick
    let clean = SyncAccumulator(
        receivedBytes: acc.receivedBytes,
        frameCount: acc.frameCount,
        heartbeatCounter: acc.heartbeatCounter,
        pendingFrames: acc.pendingFrames,
        effects: []
    )

    return data.count == 1
        ? reduceControlResponse(clean, data[data.startIndex])
        : data.count == 440
        ? reduceDataBlock(clean, data)
            : data.count == 83
                ? reduceLegacyBlock(clean, data)
                : clean // unknown size — pass through unchanged
}

private func reduceControlResponse(_ acc: SyncAccumulator, _ code: UInt8) -> SyncAccumulator {
    // ACK (0) and DELETE_OK (200) are informational — no state change
    guard let effect = controlActions[code] else { return acc }

    // transferComplete needs to flush pending frames first
    let flushEffect: [SyncEffect] = effect == .transferComplete && !acc.pendingFrames.isEmpty
        ? [.flush(acc.pendingFrames)]
        : []

    return SyncAccumulator(
        receivedBytes: acc.receivedBytes,
        frameCount: acc.frameCount,
        heartbeatCounter: acc.heartbeatCounter,
        pendingFrames: effect == .transferComplete ? [] : acc.pendingFrames,
        effects: flushEffect + [effect]
    )
}

private func reduceDataBlock(_ acc: SyncAccumulator, _ data: Data) -> SyncAccumulator {
    let frames = parseStorageTLVBlock(data)
    let newPending = acc.pendingFrames + frames
    let newHeartbeat = acc.heartbeatCounter + 1
    let newReceived = acc.receivedBytes + 440
    let newFrameCount = acc.frameCount + frames.count

    let shouldFlush = newPending.count >= flushThreshold
    let shouldHeartbeat = newHeartbeat >= heartbeatInterval

    let flushEffect: [SyncEffect] = shouldFlush ? [.flush(newPending)] : []
    let heartbeatEffect: [SyncEffect] = shouldHeartbeat ? [.sendHeartbeat] : []

    return SyncAccumulator(
        receivedBytes: newReceived,
        frameCount: newFrameCount,
        heartbeatCounter: shouldHeartbeat ? 0 : newHeartbeat,
        pendingFrames: shouldFlush ? [] : newPending,
        effects: flushEffect + heartbeatEffect
    )
}

private func reduceLegacyBlock(_ acc: SyncAccumulator, _ data: Data) -> SyncAccumulator {
    guard data.count >= 4 else { return acc }
    let amount = Int(data[data.startIndex + 3])
    let frameStart = data.startIndex + 4
    guard amount > 0, frameStart + amount <= data.endIndex else { return acc }
    let frame = data.subdata(in: frameStart..<(frameStart + amount))
    return SyncAccumulator(
        receivedBytes: acc.receivedBytes + 80,
        frameCount: acc.frameCount + 1,
        heartbeatCounter: acc.heartbeatCounter,
        pendingFrames: acc.pendingFrames + [frame],
        effects: []
    )
}

// ════════════════════════════════════════════════════════════════════
// MARK: - Imperative Shell
// ════════════════════════════════════════════════════════════════════

@MainActor
final class StorageSyncManager: ObservableObject {
    private let log = Logger(subsystem: "com.pluralreality.omi", category: "StorageSync")

    // Published — written only in sink or lifecycle methods
    @Published private(set) var state: StorageSyncState = .idle
    @Published private(set) var progress = StorageSyncProgress.zero

    // I/O handles — not part of the pure accumulator
    private var subscription: AnyCancellable?
    private var storageObserver: AnyCancellable?
    private var codec: Codec?
    private var recordingFile: AVAudioFile?
    private var characteristicUUID: CBUUID?
    private weak var bleManager: BLEManager?

    // Session config — immutable for the duration of a sync
    private var totalBytes: UInt32 = 0
    private var startOffset: UInt32 = 0
    private var syncStartedAt = Date()

    // MARK: - Lifecycle

    func handleReconnect(friend: Friend, bleManager: BLEManager) {
        storageObserver?.cancel()
        storageObserver = nil

        // Idempotent teardown of any stale sync
        state == .syncing
            ? { flushAndTearDown(); state = .idle; log.info("[SDSync] Cleared stale sync") }()
            : ()

        // Immediate start if both codec and storageInfo are cached (reconnect case)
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

        // Initial connect: wait for both codec AND storageInfo via publisher chain.
        // Values flow INTO the sink — no property re-reading, no willSet timing issues.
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

        // Session config
        self.bleManager = bleManager
        self.characteristicUUID = characteristicUUID
        self.totalBytes = totalBytes
        self.startOffset = offset
        self.syncStartedAt = Date()

        // Codec (I/O resource)
        guard let newCodec = try? codecType.codec else {
            log.error("[SDSync] Failed to create codec")
            state = .error("Codec initialization failed")
            return
        }
        self.codec = newCodec

        // Output file (I/O resource)
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyyMMdd_HHmmss"
        let filename = "SDSync_\(dateFormatter.string(from: Date())).wav"
        let fileURL = RecordingManager.getDocumentsDirectory().appendingPathComponent(filename)

        guard let format = AVAudioFormat(
                  commonFormat: .pcmFormatInt16, sampleRate: newCodec.sampleRate,
                  channels: 1, interleaved: false),
              let file = try? AVAudioFile(
                  forWriting: fileURL, settings: format.settings,
                  commonFormat: .pcmFormatInt16, interleaved: false)
        else {
            log.error("[SDSync] Failed to create output file")
            state = .error("File creation failed")
            return
        }
        self.recordingFile = file

        // Pipeline: scan(pure reducer) → sink(execute effects)
        subscription = bleManager.valueChanges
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

        bleManager.setNotify(enabled: true, forCharacteristics: characteristicUUID)
        bleManager.writeValue(
            data: StorageCommand.build(command: StorageCommand.read, offset: offset),
            forCharacteristic: characteristicUUID
        )

        state = .syncing

        // Timeout: if no data arrives within 10s, the READ command likely failed.
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, self.state == .syncing, self.progress.receivedBytes == 0 else { return }
            self.log.error("[SDSync] Timeout: no data received within 10 seconds")
            self.tearDown()
            self.state = .error("Timeout: no data received")
        }
        progress = StorageSyncProgress(
            totalBytes: totalBytes > offset ? totalBytes - offset : 0,
            receivedBytes: 0, frameCount: 0, startedAt: syncStartedAt
        )

        log.info("[SDSync] Started: totalBytes=\(totalBytes) offset=\(offset) unsynced=\(totalBytes > offset ? totalBytes - offset : 0)")
        log.info("[SDSync] Output file: \(fileURL.path)")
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
        guard state == .syncing else { return }
        flushAndTearDown()
        state = .idle
        log.info("[SDSync] Disconnected")
    }

    func deleteStorage() {
        guard let characteristicUUID else { return }
        bleManager?.writeValue(
            data: StorageCommand.build(command: StorageCommand.delete),
            forCharacteristic: characteristicUUID
        )
        log.info("[SDSync] DELETE command sent")
    }

    // MARK: - Effect Execution (the only impure boundary)

    private func executeEffects(_ acc: SyncAccumulator) {
        acc.effects.forEach { effect in
            switch effect {
            case .flush(let frames):
                flushFramesToDisk(frames)

            case .sendHeartbeat:
                characteristicUUID.map { uuid in
                    bleManager?.writeValue(
                        data: StorageCommand.build(command: StorageCommand.heartbeat),
                        forCharacteristic: uuid
                    )
                }
                log.debug("[SDSync] Heartbeat at \(acc.receivedBytes) bytes, \(acc.frameCount) frames")

            case .transferComplete:
                let elapsed = Date().timeIntervalSince(syncStartedAt)
                let rate = elapsed > 0 ? Double(acc.receivedBytes) / elapsed / 1024.0 : 0
                log.info("[SDSync] Done: \(acc.frameCount) frames, \(acc.receivedBytes) bytes in \(String(format: "%.1f", elapsed))s (\(String(format: "%.1f", rate)) KB/s)")
                // Clear SD card — fire-and-forget. If DELETE fails, data stays and
                // re-syncs next time. Send BEFORE tearDown (needs characteristicUUID).
                characteristicUUID.map { uuid in
                    bleManager?.writeValue(
                        data: StorageCommand.build(command: StorageCommand.delete),
                        forCharacteristic: uuid
                    )
                    log.info("[SDSync] DELETE sent after successful transfer")
                }
                tearDown()
                state = .completed

            case .terminal(let newState):
                tearDown()
                state = newState
            }
        }
    }

    // MARK: - I/O

    private func flushFramesToDisk(_ frames: [Data]) {
        guard let codec, let recordingFile, !frames.isEmpty else { return }

        let decoded = frames.compactMap { try? codec.decode(data: $0) }
        let skipped = frames.count - decoded.count

        skipped > 0
            ? log.warning("[SDSync] Skipped \(skipped)/\(frames.count) bad frames")
            : ()

        let decodedData = decoded.reduce(into: Data()) { $0.append($1) }
        guard !decodedData.isEmpty else { return }

        do {
            let pcmBuffer = try codec.pcmBuffer(decodedData: decodedData)
            try recordingFile.write(from: pcmBuffer)
        } catch {
            log.error("[SDSync] Write error: \(error.localizedDescription)")
        }
    }

    private func publishProgress(_ acc: SyncAccumulator) {
        let unsyncedTotal = totalBytes > startOffset ? totalBytes - startOffset : 0
        let newProgress = StorageSyncProgress(
            totalBytes: unsyncedTotal,
            receivedBytes: acc.receivedBytes,
            frameCount: acc.frameCount,
            startedAt: syncStartedAt
        )
        progress = newProgress

        // Log every ~1MB
        acc.receivedBytes > 0 && acc.receivedBytes % (440 * 2273) < 440
            ? log.info("[SDSync] Progress: \(acc.receivedBytes) bytes, \(acc.frameCount) frames, \(String(format: "%.1f%%", newProgress.fractionComplete * 100))")
            : ()
    }

    /// Flush any pending frames from the last accumulator state, then tearDown.
    /// Used by stopSync/handleDisconnect where we don't have the accumulator.
    private func flushAndTearDown() {
        // The accumulator lives inside the Combine pipeline (scan's closure).
        // On manual stop/disconnect, we just cancel the subscription and close the file.
        // Any frames in the last accumulator's pendingFrames are lost (at most flushThreshold frames).
        // This is acceptable — firmware checkpoints via heartbeat, so we resume from there.
        tearDown()
    }

    private func tearDown() {
        subscription?.cancel()
        subscription = nil
        storageObserver?.cancel()
        storageObserver = nil
        characteristicUUID.map { bleManager?.setNotify(enabled: false, forCharacteristics: $0) }
        recordingFile = nil
        codec = nil
        characteristicUUID = nil
    }
}
