//
//  ChunkAssembler.swift
//  noli
//
//  Accumulates audio from the recording pipeline into 60-second chunks.
//  Each chunk is a standalone .opus file with fresh encoder state,
//  suitable for independent decoding by Deepgram or any Ogg/Opus player.
//
//  Raw BLE Opus frames cannot be directly placed into a new Ogg stream
//  because Opus is stateful — the decoder needs prior frames for context.
//  Solution: decode each frame with a persistent decoder (maintains BLE
//  encoder state), then re-encode with a per-chunk encoder (fresh state).
//

import AVFoundation
import Foundation
import Opus
import os

// MARK: - Parsed Opus codec pair (Parse, don't validate)

/// A successfully constructed Opus decoder + encoder pair.
/// Existence of this value proves the sample rate is valid for Opus
/// and both codec instances are ready. ChunkAssembler takes this
/// as a dependency — it never fails to initialize.
struct OpusTranscoder {
    let decoder: Opus.Decoder
    let encoder: Opus.Encoder
    let format: AVAudioFormat

    /// Parse a sample rate into a valid transcoder, or return nil at the boundary.
    static func create(sampleRate: Double) -> OpusTranscoder? {
        AVAudioFormat(opusPCMFormat: .int16, sampleRate: sampleRate, channels: 1)
            .flatMap { format in
                guard let dec = try? Opus.Decoder(format: format),
                      let enc = try? Opus.Encoder(format: format, application: .voip)
                else { return nil }
                return OpusTranscoder(decoder: dec, encoder: enc, format: format)
            }
    }

    /// Create a fresh encoder with the same format (for chunk boundaries).
    func freshEncoder() -> Opus.Encoder? {
        try? Opus.Encoder(format: format, application: .voip)
    }
}

// MARK: - Chunk output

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

// MARK: - ChunkAssembler

/// Accumulates re-encoded Opus frames and flushes them as standalone .opus chunk files.
/// Not @MainActor — called from the BLE pipeline's Combine sink.
final class ChunkAssembler {
    private let log = Logger(subsystem: "com.pluralreality.omi", category: "ChunkAssembler")

    let sessionID: UUID
    let sampleRate: UInt32
    private let transcoder: OpusTranscoder

    /// Per-chunk encoder — reset at each chunk boundary for standalone decode.
    private var encoder: Opus.Encoder

    /// Re-encoded Opus frames (fresh encoder state), ready to write to Ogg.
    private var pendingFrames: [Data] = []
    private var chunkStartDate: Date?
    private var chunkIndex = 0

    /// 60 seconds of audio per chunk.
    static let targetChunkDuration: TimeInterval = 60
    /// Opus: 1 frame = 20ms → 50 frames/second.
    static let framesPerSecond = 50
    /// Total frames per chunk.
    static let targetFrameCount = framesPerSecond * Int(targetChunkDuration)

    /// Max encoded frame size (Opus recommendation).
    private static let maxEncodedFrameSize = 4000

    /// Called when a chunk is ready for upload.
    var onChunkReady: ((ChunkFile) -> Void)?

    /// Takes a parsed OpusTranscoder — construction cannot fail.
    init(sessionID: UUID, sampleRate: UInt32, transcoder: OpusTranscoder) {
        self.sessionID = sessionID
        self.sampleRate = sampleRate
        self.transcoder = transcoder
        self.encoder = transcoder.encoder
    }

    /// Append raw Opus frames from a pipeline batch.
    /// Each frame is decoded (persistent state) then re-encoded (chunk-local state).
    func appendFrames(_ rawFrames: [Data], receivedAt: Date) {
        chunkStartDate = chunkStartDate ?? receivedAt
        pendingFrames.append(contentsOf: rawFrames.compactMap(reEncode))

        guard pendingFrames.count >= Self.targetFrameCount else { return }
        flushChunk(endDate: receivedAt)
    }

    /// Force-flush remaining frames (on disconnect or session end).
    func flushRemaining(endDate: Date) {
        guard !pendingFrames.isEmpty else { return }
        flushChunk(endDate: endDate)
    }

    var pendingFrameCount: Int { pendingFrames.count }

    // MARK: - Re-encode

    private func reEncode(_ rawOpusFrame: Data) -> Data? {
        // 1. Decode: raw Opus (BLE encoder state) → PCM Int16
        guard let pcmData = try? transcoder.decoder.decodeToData(rawOpusFrame) else {
            log.warning("[Chunk] decode failed (\(rawOpusFrame.count) bytes)")
            return nil
        }

        // 2. Wrap PCM in AVAudioPCMBuffer
        let sampleCount = pcmData.count / MemoryLayout<Int16>.size
        guard let pcmBuffer = AVAudioPCMBuffer(
            pcmFormat: transcoder.format,
            frameCapacity: UInt32(sampleCount)
        ) else { return nil }
        pcmBuffer.frameLength = UInt32(sampleCount)

        pcmData.withUnsafeBytes { src in
            guard let srcBase = src.baseAddress,
                  let dst = pcmBuffer.int16ChannelData?[0]
            else { return }
            memcpy(dst, srcBase, pcmData.count)
        }

        // 3. Encode: PCM → fresh Opus frame
        var encoded = Data(count: Self.maxEncodedFrameSize)
        guard let byteCount = try? encoder.encode(pcmBuffer, to: &encoded) else {
            log.warning("[Chunk] encode failed")
            return nil
        }
        return encoded.prefix(byteCount)
    }

    // MARK: - Flush

    private func flushChunk(endDate: Date) {
        let frames = pendingFrames
        let startDate = chunkStartDate ?? endDate
        pendingFrames = []
        chunkStartDate = nil
        let index = chunkIndex
        chunkIndex += 1

        // Fresh encoder for next chunk
        transcoder.freshEncoder().map { encoder = $0 }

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

    static var chunkDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("chunks")
    }
}
