//
//  StorageSyncCore.swift
//  PALApp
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

enum StorageCommand {
    static let read: UInt8 = 0x00
    static let delete: UInt8 = 0x01
    static let stop: UInt8 = 0x03
    static let heartbeat: UInt8 = 0x32

    static func build(command: UInt8, fileNum: UInt8 = 1, offset: UInt32 = 0) -> Data {
        Data([
            command, fileNum,
            UInt8((offset >> 24) & 0xFF), UInt8((offset >> 16) & 0xFF),
            UInt8((offset >> 8) & 0xFF), UInt8(offset & 0xFF)
        ])
    }
}

enum SyncEffect: Equatable, Sendable {
    case flush([Data])
    case materializeSegment
    case sendHeartbeat
    case transferComplete
    case terminal(StorageSyncState)
}

/// Firmware 3.0.16+ embeds 0xFF markers with Unix epoch in the SD data stream.
/// Each marker indicates the exact capture time at a given frame position.
struct TimestampMarker: Equatable, Sendable {
    let frameIndex: Int
    let epoch: UInt32

    var date: Date { Date(timeIntervalSince1970: TimeInterval(epoch)) }
}

struct SyncAccumulator: Equatable, Sendable {
    let receivedBytes: UInt32
    let frameCount: Int
    let heartbeatCounter: Int
    let pendingFrames: [Data]
    let latestMarker: TimestampMarker?
    let effects: [SyncEffect]

    static let empty = SyncAccumulator(
        receivedBytes: 0,
        frameCount: 0,
        heartbeatCounter: 0,
        pendingFrames: [],
        latestMarker: nil,
        effects: []
    )
}

private let controlActions: [UInt8: SyncEffect] = [
    100: .transferComplete,
    4: .terminal(.completed),
    3: .terminal(.error("Invalid file size")),
    6: .terminal(.error("Invalid command"))
]

private let heartbeatInterval = 80
private let flushThreshold = 500
private let segmentFrameLimit = 15_000  // 5 minutes @ 20ms/frame

/// Parse result from a 440-byte TLV block.
struct TLVParseResult {
    let frames: [Data]
    let markerEpoch: UInt32?  // non-nil if a 0xFF timestamp marker was found
}

private func parseStorageTLVBlock(_ block: Data) -> TLVParseResult {
    var frames: [Data] = []
    var markerEpoch: UInt32?
    var offset = 0
    while offset < block.count - 1 {
        let size = Int(block[block.startIndex + offset])
        guard size != 0 else { offset += 1; continue }
        // 0xFF = timestamp marker: 4 bytes little-endian Unix epoch
        if size == 0xFF, offset + 5 <= block.count {
            let base = block.startIndex + offset + 1
            let epoch = UInt32(block[base])
                | (UInt32(block[base + 1]) << 8)
                | (UInt32(block[base + 2]) << 16)
                | (UInt32(block[base + 3]) << 24)
            if epoch > 0 { markerEpoch = epoch }
            offset += 5
            continue
        }
        let frameEnd = offset + 1 + size
        guard frameEnd <= block.count else { break }
        frames.append(block.subdata(in: (block.startIndex + offset + 1)..<(block.startIndex + frameEnd)))
        offset = frameEnd
    }
    return TLVParseResult(frames: frames, markerEpoch: markerEpoch)
}

private func reduceControlResponse(_ acc: SyncAccumulator, _ code: UInt8) -> SyncAccumulator {
    guard let effect = controlActions[code] else { return acc }

    let flushEffect: [SyncEffect] = effect == .transferComplete && !acc.pendingFrames.isEmpty
        ? [.flush(acc.pendingFrames)]
        : []

    return SyncAccumulator(
        receivedBytes: acc.receivedBytes,
        frameCount: acc.frameCount,
        heartbeatCounter: acc.heartbeatCounter,
        pendingFrames: effect == .transferComplete ? [] : acc.pendingFrames,
        latestMarker: acc.latestMarker,
        effects: flushEffect + [effect]
    )
}

private func reduceDataBlock(_ acc: SyncAccumulator, _ data: Data) -> SyncAccumulator {
    let parsed = parseStorageTLVBlock(data)
    let newPending = acc.pendingFrames + parsed.frames
    let newHeartbeat = acc.heartbeatCounter + 1
    let newReceived = acc.receivedBytes + 440
    let newFrameCount = acc.frameCount + parsed.frames.count

    // Update marker if one was found in this block
    let newMarker = parsed.markerEpoch.map {
        TimestampMarker(frameIndex: newFrameCount - parsed.frames.count, epoch: $0)
    } ?? acc.latestMarker

    let crossedBoundary = (acc.frameCount / segmentFrameLimit) != (newFrameCount / segmentFrameLimit)
    let shouldFlush = crossedBoundary || newPending.count >= flushThreshold
    let shouldHeartbeat = newHeartbeat >= heartbeatInterval

    let flushEffect: [SyncEffect] = shouldFlush ? [.flush(newPending)] : []
    let rotateEffect: [SyncEffect] = crossedBoundary ? [.materializeSegment] : []
    let heartbeatEffect: [SyncEffect] = shouldHeartbeat ? [.sendHeartbeat] : []

    return SyncAccumulator(
        receivedBytes: newReceived,
        frameCount: newFrameCount,
        heartbeatCounter: shouldHeartbeat ? 0 : newHeartbeat,
        pendingFrames: shouldFlush ? [] : newPending,
        latestMarker: newMarker,
        effects: flushEffect + rotateEffect + heartbeatEffect
    )
}

private func reduceLegacyBlock(_ acc: SyncAccumulator, _ data: Data) -> SyncAccumulator {
    guard data.count >= 4 else { return acc }
    let amount = Int(data[data.startIndex + 3])
    let frameStart = data.startIndex + 4
    guard amount > 0, frameStart + amount <= data.endIndex else { return acc }

    return SyncAccumulator(
        receivedBytes: acc.receivedBytes + 80,
        frameCount: acc.frameCount + 1,
        heartbeatCounter: acc.heartbeatCounter,
        pendingFrames: acc.pendingFrames + [data.subdata(in: frameStart..<(frameStart + amount))],
        latestMarker: acc.latestMarker,
        effects: []
    )
}

func reduceSyncPacket(_ acc: SyncAccumulator, _ data: Data) -> SyncAccumulator {
    let clean = SyncAccumulator(
        receivedBytes: acc.receivedBytes,
        frameCount: acc.frameCount,
        heartbeatCounter: acc.heartbeatCounter,
        pendingFrames: acc.pendingFrames,
        latestMarker: acc.latestMarker,
        effects: []
    )

    return data.count == 1
        ? reduceControlResponse(clean, data[data.startIndex])
        : data.count == 440
        ? reduceDataBlock(clean, data)
        : data.count == 83
        ? reduceLegacyBlock(clean, data)
        : clean
}
