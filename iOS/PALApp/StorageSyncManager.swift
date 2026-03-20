//
//  StorageSyncManager.swift
//  PALApp
//
//  SD card sync: pull stored audio from Omi's SD card over BLE.
//
//  Protocol (on characteristic 30295781):
//    App writes 6-byte command → firmware sends 1-byte ACK →
//    firmware streams 440-byte TLV blocks → firmware sends 1-byte 0x64 (done).
//
//  TLV block format (440 bytes):
//    [size:u8][opus_frame:bytes]...  repeated
//    size == 0x00: padding (skip)
//    size == 0xFF: timestamp marker, skip 5 bytes
//

import AVFoundation
import Combine
import CoreBluetooth
import Foundation
import os

// MARK: - Sync State

enum StorageSyncState: Equatable {
    case idle
    case syncing
    case completed
    case error(String)
}

struct StorageSyncProgress: Equatable {
    let totalBytes: UInt32
    let receivedBytes: UInt32
    let frameCount: Int
    let startedAt: Date

    static let zero = StorageSyncProgress(totalBytes: 0, receivedBytes: 0, frameCount: 0, startedAt: .now)

    var fractionComplete: Double {
        totalBytes > 0 ? Double(receivedBytes) / Double(totalBytes) : 0
    }
}

// MARK: - Storage Command Builder (Pure)

enum StorageCommand {
    static let read: UInt8 = 0x00
    static let delete: UInt8 = 0x01
    static let stop: UInt8 = 0x03
    static let heartbeat: UInt8 = 0x32

    /// Build a 6-byte command packet.
    /// Offset is encoded big-endian per Omi protocol.
    static func build(command: UInt8, fileNum: UInt8 = 1, offset: UInt32 = 0) -> Data {
        Data([
            command,
            fileNum,
            UInt8((offset >> 24) & 0xFF),
            UInt8((offset >> 16) & 0xFF),
            UInt8((offset >> 8) & 0xFF),
            UInt8(offset & 0xFF)
        ])
    }
}

// MARK: - TLV Parser (Pure)

/// Parse a 440-byte TLV block into individual Opus frames.
let parseStorageTLVBlock: (Data) -> [Data] = { block in
    var frames: [Data] = []
    var offset = 0
    while offset < block.count - 1 {
        let size = Int(block[block.startIndex + offset])
        guard size != 0 else { offset += 1; continue }
        // 0xFF = timestamp marker: 1 byte marker + 4 bytes epoch LE
        guard size != 0xFF else { offset += 5; continue }
        let frameStart = offset + 1
        let frameEnd = frameStart + size
        guard frameEnd <= block.count else { break }
        frames.append(block.subdata(in: (block.startIndex + frameStart)..<(block.startIndex + frameEnd)))
        offset = frameEnd
    }
    return frames
}

// MARK: - Control Response (Algebraic Data Type)

enum ControlAction {
    case ack
    case transferComplete
    case deleteSucceeded
    case terminal(StorageSyncState)
    case unknown(UInt8)
}

private let controlActions: [UInt8: ControlAction] = [
    0:   .ack,
    100: .transferComplete,
    200: .deleteSucceeded,
    4:   .terminal(.completed),
    3:   .terminal(.error("Invalid file size")),
    6:   .terminal(.error("Invalid command")),
]

// MARK: - Storage Sync Manager

final class StorageSyncManager: ObservableObject {
    private let log = Logger(subsystem: "com.pluralreality.omi", category: "StorageSync")

    @Published private(set) var state: StorageSyncState = .idle
    @Published private(set) var progress = StorageSyncProgress.zero

    private var subscription: AnyCancellable?
    private var codec: Codec?
    private var recordingFile: AVAudioFile?
    private var outputFileURL: URL?
    private var characteristicUUID: CBUUID?

    // Counters — reset per sync session
    private var receivedBytes: UInt32 = 0
    private var frameCount: Int = 0
    private var totalBytes: UInt32 = 0
    private var startOffset: UInt32 = 0
    private var syncStartedAt = Date()
    private var heartbeatCounter: Int = 0
    private var pendingFrames: [Data] = []

    private weak var bleManager: BLEManager?
    private var storageObserver: AnyCancellable?

    // Firmware expects heartbeat within 100 blocks; send at 80 for safety margin.
    private static let heartbeatInterval = 80
    // Flush to disk every N accumulated frames
    private static let flushThreshold = 500

    // MARK: - Public API

    /// Called on BLE connect/reconnect.
    /// Precondition: all characteristics are discovered (.linked guarantees this).
    /// Idempotent: tears down stale state before starting fresh.
    func handleReconnect(friend: Friend, bleManager: BLEManager) {
        storageObserver?.cancel()
        storageObserver = nil

        // Any prior sync is stale after reconnect — teardown unconditionally.
        state == .syncing
            ? {
                flushPendingFrames()
                tearDown()
                state = .idle
                log.info("[SDSync] Cleared stale sync for reconnect")
              }()
            : ()

        let tryStart = { [weak self] (f: Friend) -> Bool in
            guard f.storageAvailable, let codec = f.codec else { return false }
            self?.startSync(
                bleManager: bleManager,
                characteristicUUID: Friend.storageDataCharacteristicUUID,
                totalBytes: f.storageTotalBytes,
                offset: f.storageOffset,
                codecType: codec
            )
            return true
        }

        // On reconnect: Friend has cached storageAvailable from previous connection.
        // On initial connect: storageAvailable may still be false (readValue response pending).
        guard !tryStart(friend) else { return }

        // Initial connect only: wait for storage info to arrive via readValue response.
        // No receive(on:) hack needed — .linked guarantees characteristics are ready,
        // so the readValue response will update Friend's @Published properties normally.
        storageObserver = friend.$storageAvailable
            .dropFirst()  // skip current value emission
            .filter { $0 }
            .first()
            .sink { [weak self, weak friend] _ in
                guard let friend else { return }
                let _ = self.map { _ in tryStart(friend) }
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
        self.receivedBytes = 0
        self.frameCount = 0
        self.heartbeatCounter = 0
        self.pendingFrames = []
        self.syncStartedAt = Date()

        guard let newCodec = try? codecType.codec else {
            log.error("[SDSync] Failed to create codec")
            state = .error("Codec initialization failed")
            return
        }
        self.codec = newCodec

        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyyMMdd_HHmmss"
        let filename = "SDSync_\(dateFormatter.string(from: Date())).wav"
        let fileURL = RecordingManager.getDocumentsDirectory().appendingPathComponent(filename)
        self.outputFileURL = fileURL

        guard let format = AVAudioFormat(
                  commonFormat: .pcmFormatInt16,
                  sampleRate: newCodec.sampleRate,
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
            log.error("[SDSync] Failed to create output file at \(fileURL.path)")
            state = .error("File creation failed")
            return
        }
        self.recordingFile = file

        // Subscribe BEFORE sending command
        subscription = bleManager.valueChanges
            .filter { [characteristicUUID] (uuid, _) in uuid == characteristicUUID }
            .map { (_, data) in data }
            .sink(
                receiveCompletion: { [weak self] _ in
                    self?.log.info("[SDSync] valueChanges stream completed")
                },
                receiveValue: { [weak self] data in
                    self?.handleStorageData(data)
                }
            )

        bleManager.setNotify(enabled: true, forCharacteristics: characteristicUUID)

        let command = StorageCommand.build(command: StorageCommand.read, offset: offset)
        bleManager.writeValue(data: command, forCharacteristic: characteristicUUID)

        state = .syncing
        updateProgress()

        let unsyncedBytes = totalBytes > offset ? totalBytes - offset : 0
        log.info("[SDSync] Started: totalBytes=\(totalBytes) offset=\(offset) unsynced=\(unsyncedBytes)")
        log.info("[SDSync] Output file: \(fileURL.path)")
    }

    func stopSync() {
        guard state == .syncing, let characteristicUUID else { return }

        bleManager?.writeValue(
            data: StorageCommand.build(command: StorageCommand.stop),
            forCharacteristic: characteristicUUID
        )

        flushPendingFrames()
        tearDown()
        state = .idle
        log.info("[SDSync] Stopped manually at \(self.receivedBytes) bytes, \(self.frameCount) frames")
    }

    func handleDisconnect() {
        storageObserver?.cancel()
        storageObserver = nil
        guard state == .syncing else { return }
        flushPendingFrames()
        tearDown()
        state = .idle
        log.info("[SDSync] Disconnected at \(self.receivedBytes) bytes, \(self.frameCount) frames")
    }

    func deleteStorage() {
        guard let characteristicUUID else { return }
        bleManager?.writeValue(
            data: StorageCommand.build(command: StorageCommand.delete),
            forCharacteristic: characteristicUUID
        )
        log.info("[SDSync] DELETE command sent")
    }

    // MARK: - Data Dispatch

    private func handleStorageData(_ data: Data) {
        // Dispatch by packet size:
        //   1 byte  → control response (ACK, completion, error)
        //   440     → standard TLV data block
        //   83      → legacy format
        data.count == 1
            ? handleControlResponse(data[data.startIndex])
            : data.count == 440
                ? handleDataBlock(data)
                : data.count == 83
                    ? handleLegacyBlock(data)
                    : log.warning("[SDSync] Unexpected packet size: \(data.count)")
    }

    private func handleControlResponse(_ code: UInt8) {
        let action = controlActions[code] ?? .unknown(code)
        switch action {
        case .ack:
            log.info("[SDSync] ACK received")
        case .deleteSucceeded:
            log.info("[SDSync] DELETE succeeded")
        case .transferComplete:
            flushPendingFrames()
            let elapsed = Date().timeIntervalSince(syncStartedAt)
            let rate = elapsed > 0 ? Double(receivedBytes) / elapsed / 1024.0 : 0
            log.info("[SDSync] Done: \(self.frameCount) frames, \(self.receivedBytes) bytes in \(String(format: "%.1f", elapsed))s (\(String(format: "%.1f", rate)) KB/s)")
            tearDown()
            state = .completed
        case .terminal(let newState):
            tearDown()
            state = newState
        case .unknown(let c):
            log.warning("[SDSync] Unknown control code: \(c)")
        }
    }

    private func handleDataBlock(_ data: Data) {
        let frames = parseStorageTLVBlock(data)
        pendingFrames.append(contentsOf: frames)
        frameCount += frames.count
        receivedBytes += 440
        heartbeatCounter += 1

        flushIfNeeded()
        sendHeartbeatIfNeeded()
        updateProgress()
    }

    private func flushIfNeeded() {
        guard pendingFrames.count >= Self.flushThreshold else { return }
        flushPendingFrames()
    }

    private func sendHeartbeatIfNeeded() {
        guard heartbeatCounter >= Self.heartbeatInterval, let characteristicUUID else { return }
        bleManager?.writeValue(
            data: StorageCommand.build(command: StorageCommand.heartbeat),
            forCharacteristic: characteristicUUID
        )
        heartbeatCounter = 0
        log.debug("[SDSync] Heartbeat at \(self.receivedBytes) bytes, \(self.frameCount) frames")
    }

    private func handleLegacyBlock(_ data: Data) {
        guard data.count >= 4 else { return }
        let amount = Int(data[data.startIndex + 3])
        let frameStart = data.startIndex + 4
        guard amount > 0, frameStart + amount <= data.endIndex else { return }
        pendingFrames.append(data.subdata(in: frameStart..<(frameStart + amount)))
        frameCount += 1
        receivedBytes += 80
        updateProgress()
    }

    // MARK: - File I/O (Effect Boundary)

    private func flushPendingFrames() {
        guard let codec, let recordingFile, !pendingFrames.isEmpty else { return }

        // partitionEithers: compactMap extracts Rights, count diff gives Lefts
        let decoded = pendingFrames.compactMap { try? codec.decode(data: $0) }
        let skipped = pendingFrames.count - decoded.count

        skipped > 0
            ? log.warning("[SDSync] Skipped \(skipped)/\(self.pendingFrames.count) bad frames")
            : ()

        let decodedData = decoded.reduce(into: Data()) { $0.append($1) }

        guard !decodedData.isEmpty else {
            pendingFrames.removeAll(keepingCapacity: true)
            return
        }

        do {
            let pcmBuffer = try codec.pcmBuffer(decodedData: decodedData)
            try recordingFile.write(from: pcmBuffer)
        } catch {
            log.error("[SDSync] Write error: \(error.localizedDescription)")
        }

        pendingFrames.removeAll(keepingCapacity: true)
    }

    private func updateProgress() {
        let unsyncedTotal = totalBytes > startOffset ? totalBytes - startOffset : 0
        let newProgress = StorageSyncProgress(
            totalBytes: unsyncedTotal,
            receivedBytes: receivedBytes,
            frameCount: frameCount,
            startedAt: syncStartedAt
        )
        progress = newProgress

        // Log every ~1MB (2273 blocks × 440 bytes)
        receivedBytes > 0 && receivedBytes % (440 * 2273) < 440
            ? log.info("[SDSync] Progress: \(self.receivedBytes) bytes, \(self.frameCount) frames, \(String(format: "%.1f%%", newProgress.fractionComplete * 100))")
            : ()
    }

    private func tearDown() {
        subscription?.cancel()
        subscription = nil
        characteristicUUID.map { bleManager?.setNotify(enabled: false, forCharacteristics: $0) }
        recordingFile = nil
        codec = nil
        characteristicUUID = nil
    }

    deinit {
        subscription?.cancel()
        storageObserver?.cancel()
    }
}
