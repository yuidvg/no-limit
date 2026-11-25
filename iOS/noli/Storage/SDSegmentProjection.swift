//
//  SDSegmentProjection.swift
//  noli
//
//  Pure functions for SD sync segment materialization.
//  No I/O, no side effects — testable in isolation.
//
//  Architecture:
//    FrameJournal (events) → computeSDSegmentMetadata (pure) → writeOgg (effect)
//

import AVFoundation
import Foundation

/// Metadata for a materialized SD segment. Pure value — no I/O.
struct SDSegmentMetadata: Equatable {
    let captureStart: Date
    let duration: TimeInterval
    let filename: String

    var fileURL: URL {
        documentsDirectory().appendingPathComponent(filename)
    }
}

/// Omi variant: 320 samples @ 16kHz = 20ms per Opus frame
let opusFrameDuration: TimeInterval = 0.02

/// Pure: compute segment metadata.
///
/// - fileCaptureStart: device file creation epoch (hex filename via LIST);
///   nil for TMP files recorded before the RTC was synced
/// - estimatedCaptureStart: fallback when the device epoch is unknown
/// - cumulativeFrameOffset: frames materialized before this segment,
///   including frames from previous sessions (resume cursor)
func computeSDSegmentMetadata(
    fileCaptureStart: Date?,
    estimatedCaptureStart: Date,
    cumulativeFrameOffset: Int,
    segmentFrameCount: Int,
    frameDuration: TimeInterval = opusFrameDuration,
    fileExtension: String = "opus"
) -> SDSegmentMetadata {
    let segmentStart = (fileCaptureStart ?? estimatedCaptureStart)
        .addingTimeInterval(Double(cumulativeFrameOffset) * frameDuration)

    let duration = Double(segmentFrameCount) * frameDuration
    return SDSegmentMetadata(
        captureStart: segmentStart,
        duration: duration,
        filename: "\(recordingTimestamp(segmentStart))-sd.\(fileExtension)"
    )
}

// MARK: - Projection effects (Ogg / WAV materialization)

/// Materialize raw Opus frames into an Ogg/Opus file.
/// Returns the duration on success.
func materializeOggFile(at url: URL, frames: [Data], sampleRate: UInt32) -> TimeInterval? {
    guard !frames.isEmpty else { return nil }
    guard let writer = try? OggOpusWriter(url: url, sampleRate: sampleRate) else { return nil }
    do {
        try writer.writeFrames(frames)
        let duration = writer.duration
        try writer.finalize()
        return duration
    } catch {
        try? writer.finalize()
        return nil
    }
}

/// Materialize raw codec frames into a WAV file via decoding.
/// Returns the sample count on success.
func materializeWavFile(at url: URL, frames: [Data], codec: Codec) -> Int? {
    guard !frames.isEmpty else { return nil }
    let format = AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: codec.sampleRate,
        channels: 1, interleaved: false
    )
    guard let format else { return nil }
    guard let file = try? AVAudioFile(
        forWriting: url, settings: format.settings,
        commonFormat: .pcmFormatInt16, interleaved: false
    ) else { return nil }

    let decoded = frames.compactMap { try? codec.decode(data: $0) }
    let decodedData = decoded.reduce(into: Data()) { $0.append($1) }
    guard !decodedData.isEmpty,
          let pcmBuffer = try? codec.pcmBuffer(decodedData: decodedData)
    else { return nil }

    guard (try? file.write(from: pcmBuffer)) != nil else { return nil }
    return Int(pcmBuffer.frameLength)
}
