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

struct SyncAccumulator: Equatable, Sendable {
    let receivedBytes: UInt32
    let frameCount: Int
    let heartbeatCounter: Int
    let pendingFrames: [Data]
    let effects: [SyncEffect]

    static let empty = SyncAccumulator(
        receivedBytes: 0,
        frameCount: 0,
        heartbeatCounter: 0,
        pendingFrames: [],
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
        effects: flushEffect + [effect]
    )
}

private func reduceDataBlock(_ acc: SyncAccumulator, _ data: Data) -> SyncAccumulator {
    let frames = parseStorageTLVBlock(data)
    let newPending = acc.pendingFrames + frames
    let newHeartbeat = acc.heartbeatCounter + 1
    let newReceived = acc.receivedBytes + 440
    let newFrameCount = acc.frameCount + frames.count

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
        effects: []
    )
}

func reduceSyncPacket(_ acc: SyncAccumulator, _ data: Data) -> SyncAccumulator {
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
        : clean
}
