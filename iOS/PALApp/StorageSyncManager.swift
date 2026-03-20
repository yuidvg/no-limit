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

// MARK: - Storage Sync Manager

final class StorageSyncManager: ObservableObject {
    private let log = Logger(subsystem: "com.pluralreality.omi", category: "StorageSync")

    @Published private(set) var state: StorageSyncState = .idle
    @Published private(set) var progress = StorageSyncProgress.zero

    private var subscription: AnyCancellable?
    private var codec: Codec?
    private var recordingFile: AVAudioFile?
    private var outputFileURL: URL?

    // Counters — reset per sync session
    private var receivedBytes: UInt32 = 0
    private var frameCount: Int = 0
    private var totalBytes: UInt32 = 0
    private var startOffset: UInt32 = 0
    private var syncStartedAt = Date()
    private var heartbeatCounter: Int = 0
    private var pendingFrames: [Data] = []

    private weak var bleManager: BLEManager?

    // Firmware expects heartbeat within 100 blocks; send at 80 for safety margin.
    private static let heartbeatInterval = 80
    // Flush to disk every N accumulated frames
    private static let flushThreshold = 500

    // MARK: - Public API

    func startSync(
        bleManager: BLEManager,
        totalBytes: UInt32,
        offset: UInt32,
        codecType: Friend.FriendCodec
    ) {
        guard state != .syncing else {
            log.warning("[SDSync] Already syncing, ignoring startSync")
            return
        }

        self.bleManager = bleManager
        self.totalBytes = totalBytes
        self.startOffset = offset
        self.receivedBytes = 0
        self.frameCount = 0
        self.heartbeatCounter = 0
        self.pendingFrames = []
        self.syncStartedAt = Date()

        // Initialize codec
        guard let newCodec = try? codecType.codec else {
            log.error("[SDSync] Failed to create codec")
            state = .error("Codec initialization failed")
            return
        }
        self.codec = newCodec

        // Create output WAV file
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

        // Subscribe to storage data notifications BEFORE sending command
        subscription = bleManager.valueChanges
            .filter { (uuid, _) in uuid == Friend.storageDataCharacteristicUUID }
            .map { (_, data) in data }
            .sink(
                receiveCompletion: { [weak self] _ in
                    self?.log.info("[SDSync] valueChanges stream completed")
                },
                receiveValue: { [weak self] data in
                    self?.handleStorageData(data)
                }
            )

        // Enable notifications on storage data characteristic
        bleManager.setNotify(enabled: true, forCharacteristics: Friend.storageDataCharacteristicUUID)

        // Send READ command: [0x00, fileNum=1, offset big-endian]
        let command = StorageCommand.build(command: StorageCommand.read, offset: offset)
        bleManager.writeValue(
            data: command,
            forCharacteristic: Friend.storageDataCharacteristicUUID
        )

        state = .syncing
        updateProgress()

        let unsyncedBytes = totalBytes > offset ? totalBytes - offset : 0
        log.info("[SDSync] Started: totalBytes=\(totalBytes) offset=\(offset) unsynced=\(unsyncedBytes)")
        log.info("[SDSync] Output file: \(fileURL.path)")
    }

    func stopSync() {
        guard state == .syncing else { return }

        // STOP command tells firmware to save current offset to flash
        bleManager?.writeValue(
            data: StorageCommand.build(command: StorageCommand.stop),
            forCharacteristic: Friend.storageDataCharacteristicUUID
        )

        flushPendingFrames()
        tearDown()
        state = .idle
        log.info("[SDSync] Stopped manually at \(self.receivedBytes) bytes, \(self.frameCount) frames")
    }

    func handleDisconnect() {
        guard state == .syncing else { return }
        flushPendingFrames()
        tearDown()
        state = .idle
        log.info("[SDSync] Disconnected at \(self.receivedBytes) bytes, \(self.frameCount) frames")
    }

    func deleteStorage() {
        bleManager?.writeValue(
            data: StorageCommand.build(command: StorageCommand.delete),
            forCharacteristic: Friend.storageDataCharacteristicUUID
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
        let action: () -> Void =
            code == 0   ? { self.log.info("[SDSync] ACK received") } :
            code == 100 ? {
                self.log.info("[SDSync] Transfer complete marker received")
                self.flushPendingFrames()
                let elapsed = Date().timeIntervalSince(self.syncStartedAt)
                let rate = elapsed > 0 ? Double(self.receivedBytes) / elapsed / 1024.0 : 0
                self.log.info("[SDSync] Done: \(self.frameCount) frames, \(self.receivedBytes) bytes in \(String(format: "%.1f", elapsed))s (\(String(format: "%.1f", rate)) KB/s)")
                self.tearDown()
                self.state = .completed
            } :
            code == 200 ? { self.log.info("[SDSync] DELETE succeeded") } :
            code == 4   ? {
                self.log.info("[SDSync] File empty, nothing to sync")
                self.tearDown()
                self.state = .completed
            } :
            code == 3   ? {
                self.log.error("[SDSync] Error: invalid file size/offset")
                self.tearDown()
                self.state = .error("Invalid file size")
            } :
            code == 6   ? {
                self.log.error("[SDSync] Error: invalid command")
                self.tearDown()
                self.state = .error("Invalid command")
            } :
            { self.log.warning("[SDSync] Unknown control code: \(code)") }
        action()
    }

    private func handleDataBlock(_ data: Data) {
        let frames = parseStorageTLVBlock(data)
        pendingFrames.append(contentsOf: frames)
        frameCount += frames.count
        receivedBytes += 440
        heartbeatCounter += 1

        // Flush to disk periodically
        pendingFrames.count >= Self.flushThreshold
            ? flushPendingFrames()
            : ()

        // Heartbeat: keep firmware's checkpoint counter alive
        heartbeatCounter >= Self.heartbeatInterval
            ? {
                bleManager?.writeValue(
                    data: StorageCommand.build(command: StorageCommand.heartbeat),
                    forCharacteristic: Friend.storageDataCharacteristicUUID
                )
                heartbeatCounter = 0
                log.debug("[SDSync] Heartbeat at \(self.receivedBytes) bytes, \(self.frameCount) frames")
              }()
            : ()

        // Log progress every ~1MB (≈2273 blocks × 440)
        receivedBytes % (440 * 2273) < 440
            ? log.info("[SDSync] Progress: \(self.receivedBytes) bytes, \(self.frameCount) frames, \(String(format: "%.1f%%", self.progress.fractionComplete * 100))")
            : ()

        updateProgress()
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

        // Decode each frame individually — skip bad ones instead of losing the whole batch
        var decodedData = Data()
        var skipped = 0
        pendingFrames.forEach { frame in
            guard let decoded = try? codec.decode(data: frame) else {
                skipped += 1
                return
            }
            decodedData.append(decoded)
        }

        skipped > 0
            ? log.warning("[SDSync] Skipped \(skipped)/\(self.pendingFrames.count) bad frames")
            : ()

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
        progress = StorageSyncProgress(
            totalBytes: unsyncedTotal,
            receivedBytes: receivedBytes,
            frameCount: frameCount,
            startedAt: syncStartedAt
        )
    }

    private func tearDown() {
        subscription?.cancel()
        subscription = nil
        bleManager?.setNotify(enabled: false, forCharacteristics: Friend.storageDataCharacteristicUUID)
        recordingFile = nil
        codec = nil
    }

    deinit {
        subscription?.cancel()
    }
}
