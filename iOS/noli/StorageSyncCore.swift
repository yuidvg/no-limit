//
//  StorageSyncCore.swift
//  noli
//
//  Pure core for the Omi multi-file storage sync protocol (firmware 3.0.17–3.0.19).
//  No I/O — command builders, wire parsers, and per-file transfer reducer.
//
//  Wire protocol (storage characteristic 30295781, write + notify):
//    LIST  [0x10 ...]            → notify [count:1][ts:u32 BE][size:u32 BE]…  (MTU-clamped window)
//    READ  [0x11][index][off:BE] → notify [file_ts:u32 BE][block bytes ≤440]… then [100]
//    Status bytes: 0=ack 6=invalid 7=not found 8=index range 9=not ready 100=done
//  Files are named by their creation epoch (hex); the firmware auto-deletes a
//  file after a fully-streamed transfer, except the active recording file.
//

import Foundation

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

// MARK: - Commands (phone → device)

enum StorageCommand {
    static let listFiles: UInt8 = 0x10
    static let readFile: UInt8 = 0x11
    static let deleteFile: UInt8 = 0x12
    static let stop: UInt8 = 0x03
    static let heartbeat: UInt8 = 0x32

    /// All commands share the 6-byte layout [cmd][fileIndex][offset:u32 BE];
    /// the firmware ignores trailing bytes for commands that need fewer.
    static func build(command: UInt8, fileIndex: UInt8 = 0, offset: UInt32 = 0) -> Data {
        Data([
            command, fileIndex,
            UInt8((offset >> 24) & 0xFF), UInt8((offset >> 16) & 0xFF),
            UInt8((offset >> 8) & 0xFF), UInt8(offset & 0xFF)
        ])
    }
}

// MARK: - Status bytes (device → phone, 1-byte notifications)

enum StorageStatusCode: UInt8, Equatable, Sendable {
    case ack = 0
    case invalidCommand = 6
    case fileNotFound = 7
    case fileIndexOutOfRange = 8
    case storageNotReady = 9   // flash busy (3.0.19+) — transient, retry
    case transferDone = 100
}

// MARK: - File list

struct StorageFileEntry: Equatable, Sendable {
    /// File creation Unix epoch (hex filename). 0 = TMP file created before RTC sync.
    let timestamp: UInt32
    let sizeBytes: UInt32
}

enum FileListResponse: Equatable, Sendable {
    case empty
    case notReady
    case entries([StorageFileEntry])
}

/// nil = not a list-shaped notification.
/// The count byte means "entries in THIS response" (MTU-clamped, ≤50);
/// never assume it is the total on device — loop LIST→sync→LIST until empty.
func parseFileListNotification(_ data: Data) -> FileListResponse? {
    let bytes = Data(data)  // rebase indices
    return bytes.count == 1
        ? (bytes[0] == StorageStatusCode.ack.rawValue ? .empty
            : bytes[0] == StorageStatusCode.storageNotReady.rawValue ? .notReady
            : nil)
        : bytes.count > 1 && (bytes.count - 1) % 8 == 0
        ? .entries(
            (0..<min(Int(bytes[0]), (bytes.count - 1) / 8)).map { index in
                StorageFileEntry(
                    timestamp: readUInt32BE(bytes, at: 1 + index * 8),
                    sizeBytes: readUInt32BE(bytes, at: 5 + index * 8)
                )
            }
        )
        : nil
}

private func readUInt32BE(_ data: Data, at offset: Int) -> UInt32 {
    UInt32(data[offset]) << 24
        | UInt32(data[offset + 1]) << 16
        | UInt32(data[offset + 2]) << 8
        | UInt32(data[offset + 3])
}

// MARK: - Resume cursor

/// Per-file resume position, persisted across sessions.
/// byteOffset is always block-aligned so TLV parsing restarts at a block
/// boundary; frameOffset is the frame count already materialized before it
/// (drives capture-time arithmetic for resumed files).
struct FileSyncCursor: Equatable, Codable, Sendable {
    let byteOffset: UInt32
    let frameOffset: Int

    static let zero = FileSyncCursor(byteOffset: 0, frameOffset: 0)
}

struct SyncTarget: Equatable, Sendable {
    /// Index into the device's cached list — the LIST response mirrors its order.
    let fileIndex: Int
    let entry: StorageFileEntry
    let startOffset: UInt32
    let startFrameOffset: Int
}

/// Oldest file with unsynced bytes, keeping its original response index.
/// TMP files (ts=0) are never cursored — they share the 0 key and are
/// renamed by the firmware once time syncs.
func nextSyncTarget(
    entries: [StorageFileEntry],
    cursors: [UInt32: FileSyncCursor],
    excluding excludedTimestamps: Set<UInt32> = []
) -> SyncTarget? {
    entries.enumerated()
        .map { index, entry in
            let cursor = entry.timestamp > 0 ? (cursors[entry.timestamp] ?? .zero) : .zero
            return SyncTarget(
                fileIndex: index, entry: entry,
                startOffset: cursor.byteOffset, startFrameOffset: cursor.frameOffset
            )
        }
        .filter { $0.startOffset < $0.entry.sizeBytes && !excludedTimestamps.contains($0.entry.timestamp) }
        .min { ($0.entry.timestamp, $0.fileIndex) < ($1.entry.timestamp, $1.fileIndex) }
}

// MARK: - Storage block TLV

/// SD block size — the firmware packs [size:1][opus frame] records into fixed
/// 440-byte blocks (transport.c MAX_WRITE_SIZE). Records never straddle block
/// boundaries: a size byte whose record would cross the end is a dangling
/// prefix re-emitted at the next block start, dropped here by the bounds guard.
let storageBlockSize = 440

func parseStorageBlock(_ block: Data) -> [Data] {
    let bytes = Data(block)
    func frames(from offset: Int) -> [Data] {
        guard offset < bytes.count - 1 else { return [] }
        let size = Int(bytes[offset])
        guard size != 0 else { return frames(from: offset + 1) }
        let frameEnd = offset + 1 + size
        guard frameEnd <= bytes.count else { return [] }
        return [bytes.subdata(in: (offset + 1)..<frameEnd)] + frames(from: frameEnd)
    }
    return frames(from: 0)
}

// MARK: - Transfer reducer (pure — driven by scan over notifications)

enum SyncEffect: Equatable, Sendable {
    case flush([Data])
    case materializeSegment
    case sendHeartbeat
    case fileComplete
    case retryTransfer          // storage busy — re-issue READ from the cursor
    case refreshList            // file vanished / index shifted — re-enumerate
    case terminal(StorageSyncState)
}

private let heartbeatBlockInterval = 80
private let flushThreshold = 500
private let segmentFrameLimit = 15_000  // 5 minutes @ 20ms/frame

struct TransferAccumulator: Equatable, Sendable {
    /// File epoch echoed in every data notification header (BE).
    let headerTimestamp: UInt32?
    /// Bytes of the current, incomplete 440-byte block.
    let pendingBlockBytes: Data
    let completedBlocks: Int
    let audioBytesReceived: UInt32
    let frameCount: Int
    let heartbeatCounter: Int
    let pendingFrames: [Data]
    let effects: [SyncEffect]

    static let empty = TransferAccumulator(
        headerTimestamp: nil,
        pendingBlockBytes: Data(),
        completedBlocks: 0,
        audioBytesReceived: 0,
        frameCount: 0,
        heartbeatCounter: 0,
        pendingFrames: [],
        effects: []
    )
}

func reduceTransferPacket(_ acc: TransferAccumulator, _ data: Data) -> TransferAccumulator {
    let clean = TransferAccumulator(
        headerTimestamp: acc.headerTimestamp,
        pendingBlockBytes: acc.pendingBlockBytes,
        completedBlocks: acc.completedBlocks,
        audioBytesReceived: acc.audioBytesReceived,
        frameCount: acc.frameCount,
        heartbeatCounter: acc.heartbeatCounter,
        pendingFrames: acc.pendingFrames,
        effects: []
    )
    return data.count == 1
        ? reduceStatus(clean, Data(data)[0])
        : data.count >= 5
        ? reduceDataChunk(clean, Data(data))
        : clean
}

private func reduceStatus(_ acc: TransferAccumulator, _ code: UInt8) -> TransferAccumulator {
    let effects: [SyncEffect] = {
        switch StorageStatusCode(rawValue: code) {
        case .transferDone:
            let tailFrames = acc.pendingBlockBytes.isEmpty ? [] : parseStorageBlock(acc.pendingBlockBytes)
            let remaining = acc.pendingFrames + tailFrames
            return (remaining.isEmpty ? [] : [.flush(remaining)]) + [.fileComplete]
        case .storageNotReady:
            return [.retryTransfer]
        case .fileNotFound, .fileIndexOutOfRange:
            return [.refreshList]
        case .invalidCommand:
            return [.terminal(.error("Firmware rejected command — protocol mismatch"))]
        case .ack, nil:
            return []
        }
    }()

    let isDone = StorageStatusCode(rawValue: code) == .transferDone
    let tailFrameCount = isDone && !acc.pendingBlockBytes.isEmpty
        ? parseStorageBlock(acc.pendingBlockBytes).count
        : 0

    return TransferAccumulator(
        headerTimestamp: acc.headerTimestamp,
        pendingBlockBytes: isDone ? Data() : acc.pendingBlockBytes,
        completedBlocks: acc.completedBlocks,
        audioBytesReceived: acc.audioBytesReceived,
        frameCount: acc.frameCount + tailFrameCount,
        heartbeatCounter: acc.heartbeatCounter,
        pendingFrames: isDone ? [] : acc.pendingFrames,
        effects: effects
    )
}

/// Data notification: [file_ts:u32 BE][raw file bytes]. Chunk length is
/// MTU-negotiated (≤440 audio bytes) and NOT block-aligned — bytes are
/// re-assembled into 440-byte blocks before TLV parsing.
private func reduceDataChunk(_ acc: TransferAccumulator, _ data: Data) -> TransferAccumulator {
    let headerTimestamp = readUInt32BE(data, at: 0)
    let payload = data.subdata(in: 4..<data.count)

    let buffer = acc.pendingBlockBytes + payload
    let completeCount = buffer.count / storageBlockSize
    let newFrames = (0..<completeCount).flatMap { blockIndex in
        parseStorageBlock(buffer.subdata(in: (blockIndex * storageBlockSize)..<((blockIndex + 1) * storageBlockSize)))
    }
    let remainder = buffer.suffix(buffer.count % storageBlockSize)

    let newPending = acc.pendingFrames + newFrames
    let newFrameCount = acc.frameCount + newFrames.count
    let newHeartbeat = acc.heartbeatCounter + completeCount

    let crossedBoundary = (acc.frameCount / segmentFrameLimit) != (newFrameCount / segmentFrameLimit)
    let shouldFlush = crossedBoundary || newPending.count >= flushThreshold
    let shouldHeartbeat = newHeartbeat >= heartbeatBlockInterval

    return TransferAccumulator(
        headerTimestamp: headerTimestamp,
        pendingBlockBytes: Data(remainder),
        completedBlocks: acc.completedBlocks + completeCount,
        audioBytesReceived: acc.audioBytesReceived + UInt32(payload.count),
        frameCount: newFrameCount,
        heartbeatCounter: shouldHeartbeat ? 0 : newHeartbeat,
        pendingFrames: shouldFlush ? [] : newPending,
        effects: (shouldFlush ? [.flush(newPending)] : [])
            + (crossedBoundary ? [.materializeSegment] : [])
            + (shouldHeartbeat ? [.sendHeartbeat] : [])
    )
}
