//
//  Recording.swift
//  PALApp
//
//  Created by Eric Bariaux on 29/04/2024.
//

import Foundation
import AVFoundation
import CoreTransferable
import SwiftData

/// App documents directory — single source of truth for recording file storage.
func documentsDirectory() -> URL {
    FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
}

/// ISO 8601 compact timestamp with timezone for recording filenames.
/// Format: `20260406T170419+0900`
func recordingTimestamp(_ date: Date = Date()) -> String {
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyyMMdd'T'HHmmssxx"
    formatter.locale = Locale(identifier: "en_US_POSIX")
    return formatter.string(from: date)
}

@Model
class Recording: Identifiable {

    var id = UUID()
    var filename: String
    var name: String
    var comment = ""
    var timestamp: Date
    var storedDuration: Double?

    // Projection summary cache — SSOT is the .facts.jsonl journal.
    // These are populated at stopRecording for list display without replay.
    var storedSessionElapsed: Double?
    var storedCapturedAudioDuration: Double?
    var storedCoverageRatio: Double?
    var storedPacketGapCount: Int?
    var storedDisconnectCount: Int?
    var storedSegmentCount: Int?

    var duration: Duration? {
        get {
            if let seconds = storedDuration {
                return Duration.seconds(seconds)
            } else {
                return nil
            }
        }
        set {
            if let newDuration = newValue {
                storedDuration = newDuration.inSeconds
            } else {
                storedDuration = nil
            }
        }
    }

    @Transient var fileURL: URL {
        documentsDirectory().appendingPathComponent(filename)
    }

    @Transient var factsJournalURL: URL {
        fileURL.recordingFactsJournalURL()
    }

    @Transient private var audioFormat: AVAudioFormat?
    @Transient private var codec: Codec?
    @Transient private var recordingFile: AVAudioFile?
    @Transient private var oggWriter: OggOpusWriter?
    @Transient private var writtenSampleCount = 0
    @Transient private var sampleRate: Double = 0

    init(filename: String) {
        self.filename = filename
        self.name = filename
        self.timestamp = Self.extractStartDate(filename: filename)
    }

    /// Source type derived from filename convention.
    /// New format: `…-stream.opus`, `…-sd.opus`
    /// Legacy: `Recording_…` = stream, `SDSync_…` = sd
    var sourceType: String {
        filename.contains("-stream.") ? "stream"
            : filename.contains("-sd.") ? "sd"
            : filename.hasPrefix("Recording_") ? "stream"
            : filename.hasPrefix("SDSync_") ? "sd"
            : "unknown"
    }

    private static func extractStartDate(filename: String) -> Date {
        // New format: "20260406T170419+0900-stream.opus" or "…-sd.opus"
        // Timestamp is everything before the first '-'.
        let newFormatter = DateFormatter()
        newFormatter.dateFormat = "yyyyMMdd'T'HHmmssxx"
        newFormatter.locale = Locale(identifier: "en_US_POSIX")

        let stem = filename.deletingSuffix(".wav").deletingSuffix(".opus")
        let newTimestamp = stem.split(separator: "-", maxSplits: 1).first.map(String.init) ?? ""
        if let date = newFormatter.date(from: newTimestamp) { return date }

        // Legacy format: "Recording_20260406_170419.wav" or "SDSync_20260406_170419.wav"
        let legacyStem = stem
            .deletingPrefix("Recording_")
            .deletingPrefix("SDSync_")
        let legacyFormatter = DateFormatter()
        legacyFormatter.dateFormat = "yyyyMMdd_HHmmss"
        return legacyFormatter.date(from: legacyStem) ?? Date()
    }

    func readInfo() {
        // AVAudioFile can read WAV but not Ogg. For Ogg, duration comes from storedDuration.
        guard filename.hasSuffix(".wav") else { return }
        (try? AVAudioFile(forReading: fileURL)).map { file in
            duration = Duration.seconds(Double(file.length) / file.fileFormat.sampleRate)
        }
    }

    /// Start recording. For Opus codecs, writes raw Opus in Ogg container (no decode).
    /// For PCM/MuLaw, decodes to WAV as before.
    func startRecording(usingCodec codec: Codec, isOpus: Bool = false) -> Bool {
        self.codec = codec
        writtenSampleCount = 0
        sampleRate = codec.sampleRate

        guard !isOpus else {
            oggWriter = try? OggOpusWriter(
                url: fileURL,
                sampleRate: UInt32(codec.sampleRate)
            )
            return oggWriter != nil
        }

        let recordingFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: codec.sampleRate,
            channels: 1,
            interleaved: false
        )
        guard let recordingFormat else { return false }
        recordingFile = try? AVAudioFile(
            forWriting: fileURL,
            settings: recordingFormat.settings,
            commonFormat: .pcmFormatInt16,
            interleaved: false
        )
        return recordingFile != nil
    }

    func append(packets: [AudioPacket]) -> RecordingChunkMetrics? {
        // Opus path: write raw frames to Ogg container (no decode)
        if let oggWriter {
            do {
                let frames = packets.map(\.packetData)
                try oggWriter.writeFrames(frames)
                let sampleCount = packets.count * 320  // 20ms × sampleRate/1000
                writtenSampleCount += sampleCount
                duration = Duration.seconds(oggWriter.duration)
                return RecordingChunkMetrics(
                    byteCount: frames.reduce(0) { $0 + $1.count },
                    sampleCount: sampleCount,
                    sampleRate: sampleRate
                )
            } catch {
                print(error.localizedDescription)
                return nil
            }
        }
        // PCM/MuLaw path: decode and write WAV
        guard let recordingFile, let codec else { return nil }
        do {
            var decodedDataBlock = Data()
            for packet in packets {
                try decodedDataBlock.append(codec.decode(data: packet.packetData))
            }
            guard !decodedDataBlock.isEmpty else { return nil }
            let pcmBuffer = try codec.pcmBuffer(decodedData: decodedDataBlock)
            try recordingFile.write(from: pcmBuffer)
            let sampleCount = Int(pcmBuffer.frameLength)
            writtenSampleCount += sampleCount
            duration = Duration.seconds(sampleRate > 0 ? Double(writtenSampleCount) / sampleRate : 0)
            return RecordingChunkMetrics(
                byteCount: packets.reduce(0) { $0 + $1.packetData.count },
                sampleCount: sampleCount,
                sampleRate: codec.sampleRate
            )
        } catch {
            print(error.localizedDescription)
            return nil
        }
    }

    /// Atomically materialize an Opus file from buffered frames.
    /// Returns nil if frames is empty — no file is created.
    /// Replaces the open-at-start / close-at-end pattern for Opus codecs.
    func writeAllFrames(_ frames: [Data], usingCodec codec: Codec) -> RecordingExportSummary? {
        guard !frames.isEmpty else { return nil }
        guard startRecording(usingCodec: codec, isOpus: true) else { return nil }
        do {
            try oggWriter?.writeFrames(frames)
        } catch {
            print(error.localizedDescription)
            return nil
        }
        return closeRecording()
    }

    func closeRecording() -> RecordingExportSummary? {
        // Derive from SSOT: Opus → oggWriter, WAV → writtenSampleCount.
        // No cross-source dependency — impossible for counts to drift.
        let (fileDuration, sampleCount): (Double?, Int) = oggWriter.map { writer in
            let samplesPerFrame = Int(sampleRate * 0.02)
            return (writer.duration, writer.frameCount * samplesPerFrame)
        } ?? (
            sampleRate > 0 ? Double(writtenSampleCount) / sampleRate : nil,
            writtenSampleCount
        )
        let summary = fileDuration.map {
            RecordingExportSummary(fileDuration: $0, sampleCount: sampleCount)
        }
        duration = fileDuration.map { Duration.seconds($0) }
        try? oggWriter?.finalize()
        oggWriter = nil
        recordingFile = nil
        codec = nil
        sampleRate = 0
        writtenSampleCount = 0
        return summary
    }

    func loadProjectionSnapshot() -> RecordingProjectionSnapshot? {
        let facts = RecordingFactJournal(url: factsJournalURL).load()
        return facts.isEmpty ? nil : replayRecordingProjection(facts)
    }

    /// Cache projection summary fields from a snapshot for list display.
    func applyProjectionSummary(_ snapshot: RecordingProjectionSnapshot) {
        storedSessionElapsed = snapshot.session.sessionElapsed
        storedCapturedAudioDuration = snapshot.export.capturedAudioDuration
        storedCoverageRatio = snapshot.timeline.coverageRatio
        storedPacketGapCount = snapshot.diagnostics.packetGapCount
        storedDisconnectCount = snapshot.diagnostics.disconnectCount
        storedSegmentCount = snapshot.timeline.totalSegmentCount
    }

    var hasProjectionSummary: Bool {
        storedSessionElapsed != nil
    }
}

extension Recording: Hashable {
    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

extension Recording: Equatable {
    static func == (lhs: Recording, rhs: Recording) -> Bool {
        lhs.id == rhs.id
    }
}

struct RecordingShareItem: Transferable, Sendable {
    let fileURL: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .wav) { item in
            SentTransferredFile(item.fileURL)
        } importing: { _ in
            RecordingShareItem(fileURL: URL(fileURLWithPath: ""))
        }
    }
}

extension Recording {
    var shareItem: RecordingShareItem {
        RecordingShareItem(fileURL: fileURL)
    }
}

extension String {
    func deletingPrefix(_ prefix: String) -> String {
        guard self.hasPrefix(prefix) else { return self }
        return String(self.dropFirst(prefix.count))
    }

    func deletingSuffix(_ suffix: String) -> String {
        guard self.hasSuffix(suffix) else { return self }
        return String(self.dropLast(suffix.count))
    }
}

extension Duration {
    var inSeconds: Double {
        let components = components
        return Double(components.seconds) + Double(components.attoseconds) * 1e-18
    }
}

struct RecordingDTO: Codable {
    var id: String
    var filename: String
    var name: String
    var comment: String
    var timestamp: Date
}

extension Recording {
    func toDTO() -> RecordingDTO {
        return RecordingDTO(
            id: self.id.uuidString,
            filename: self.filename,
            name: self.name,
            comment: self.comment,
            timestamp: self.timestamp
        )
    }
}
