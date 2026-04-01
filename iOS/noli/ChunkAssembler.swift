//
//  ChunkAssembler.swift
//  noli
//
//  Accumulates raw Opus frames from the recording pipeline into
//  60-second chunks. Each chunk is written as a standalone .opus
//  file for upload to the transcription server.
//

import Foundation
import os

/// A standalone .opus chunk file ready for upload.
struct ChunkFile: Sendable {
    let sessionID: UUID
    let index: Int
    let startDate: Date
    let endDate: Date
    let fileURL: URL
    let frameCount: Int
    let duration: TimeInterval
}

/// Accumulates raw Opus frames and flushes them as standalone .opus chunk files.
/// Not @MainActor — called from the BLE pipeline's Combine sink.
final class ChunkAssembler {
    private let log = Logger(subsystem: "com.pluralreality.omi", category: "ChunkAssembler")

    let sessionID: UUID
    let sampleRate: UInt32
    private var pendingFrames: [Data] = []
    private var chunkStartDate: Date?
    private var chunkIndex = 0

    /// 60 seconds of audio per chunk.
    static let targetChunkDuration: TimeInterval = 60
    /// Opus: 1 frame = 20ms → 50 frames/second.
    static let framesPerSecond = 50
    /// Total frames per chunk.
    static let targetFrameCount = framesPerSecond * Int(targetChunkDuration)

    /// Called when a chunk is ready for upload.
    var onChunkReady: ((ChunkFile) -> Void)?

    init(sessionID: UUID, sampleRate: UInt32) {
        self.sessionID = sessionID
        self.sampleRate = sampleRate
    }

    /// Append raw Opus frames from a pipeline batch.
    /// Automatically flushes when target duration is reached.
    func appendFrames(_ frames: [Data], receivedAt: Date) {
        chunkStartDate = chunkStartDate ?? receivedAt
        pendingFrames.append(contentsOf: frames)

        guard pendingFrames.count >= Self.targetFrameCount else { return }
        flushChunk(endDate: receivedAt)
    }

    /// Force-flush remaining frames (on disconnect or session end).
    /// Produces a partial chunk if any frames are pending.
    func flushRemaining(endDate: Date) {
        guard !pendingFrames.isEmpty else { return }
        flushChunk(endDate: endDate)
    }

    /// Number of frames currently buffered.
    var pendingFrameCount: Int { pendingFrames.count }

    // MARK: - Private

    private func flushChunk(endDate: Date) {
        let frames = pendingFrames
        let startDate = chunkStartDate ?? endDate
        pendingFrames = []
        chunkStartDate = nil
        let index = chunkIndex
        chunkIndex += 1

        guard let chunkFile = writeChunkFile(
            index: index, startDate: startDate, endDate: endDate, frames: frames
        ) else {
            log.error("[Chunk] Failed to write chunk \(index)")
            return
        }

        let dur = String(format: "%.1f", chunkFile.duration)
        log.info("[Chunk] Flushed chunk \(index): \(frames.count) frames, \(dur)s")
        MainActor.assumeIsolated {
            FileLogger.shared.log("chunk \(index): \(frames.count) frames, \(dur)s", category: "Chunk")
        }
        onChunkReady?(chunkFile)
    }

    private func writeChunkFile(
        index: Int, startDate: Date, endDate: Date, frames: [Data]
    ) -> ChunkFile? {
        let dir = Self.chunkDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let filename = "chunk_\(sessionID.uuidString)_\(String(format: "%04d", index)).opus"
        let url = dir.appendingPathComponent(filename)

        guard let writer = try? OggOpusWriter(url: url, sampleRate: sampleRate) else { return nil }
        do {
            try writer.writeFrames(frames)
            try writer.finalize()
        } catch {
            log.error("[Chunk] Write error: \(error.localizedDescription)")
            return nil
        }

        return ChunkFile(
            sessionID: sessionID,
            index: index,
            startDate: startDate,
            endDate: endDate,
            fileURL: url,
            frameCount: frames.count,
            duration: writer.duration
        )
    }

    /// Directory for temporary chunk files.
    static var chunkDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("chunks")
    }
}
