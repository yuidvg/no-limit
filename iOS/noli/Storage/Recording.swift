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

@Model
class Recording: Identifiable {

    var id = UUID()
    var filename: String
    var name: String
    var comment = ""
    var timestamp: Date
    var duration_: Double?

    // Projection summary cache — SSOT is the .facts.jsonl journal.
    // These are populated at stopRecording for list display without replay.
    var sessionElapsed_: Double?
    var capturedAudioDuration_: Double?
    var coverageRatio_: Double?
    var packetGapCount_: Int?
    var disconnectCount_: Int?
    var segmentCount_: Int?

    var duration: Duration? {
        get {
            if let seconds = duration_ {
                return Duration.seconds(seconds)
            } else {
                return nil
            }
        }
        set {
            if let d = newValue {
                duration_ = d.inSeconds
            } else {
                duration_ = nil
            }
        }
    }

    @Transient var fileURL: URL {
        RecordingManager.getDocumentsDirectory().appendingPathComponent(filename)
    }

    @Transient var factsJournalURL: URL {
        fileURL.recordingFactsJournalURL()
    }

    @Transient private var audioFormat: AVAudioFormat?
    @Transient private var codec: Codec?
    @Transient private var recordingFile: AVAudioFile?
    @Transient private var writtenSampleCount = 0
    @Transient private var sampleRate: Double = 0

    init(filename: String) {
        self.filename = filename
        self.name = filename
        self.timestamp = Self.extractStartDate(filename: filename)
    }

    private static func extractStartDate(filename: String) -> Date {
        let timestampString = filename.deletingPrefix("Recording_").deletingSuffix(".wav")
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyyMMdd_HHmmss"
        return dateFormatter.date(from: timestampString) ?? Date()
    }

    func readInfo() {
        if let file = try? AVAudioFile(forReading: fileURL) {
            duration = Duration.seconds(Double(file.length) / file.fileFormat.sampleRate)
        }
    }

    func startRecording(usingCodec codec: Codec) -> Bool {
        self.codec = codec
        writtenSampleCount = 0
        sampleRate = codec.sampleRate
        audioFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: codec.sampleRate, channels: 1, interleaved: false)

        let recordingFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: codec.sampleRate, channels: 1, interleaved: false)
        guard let recordingFormat else { return false }
        recordingFile = try? AVAudioFile(forWriting: fileURL, settings: recordingFormat.settings, commonFormat: .pcmFormatInt16, interleaved: false)
        return recordingFile != nil
    }

    func append(packets: [AudioPacket]) -> RecordingChunkMetrics? {
        if let recordingFile, let codec {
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
            }
        }
        return nil
    }

    func closeRecording() -> RecordingExportSummary? {
        let summary = sampleRate > 0
            ? RecordingExportSummary(
                fileDuration: Double(writtenSampleCount) / sampleRate,
                sampleCount: writtenSampleCount
            )
            : nil
        duration = summary.map { Duration.seconds($0.fileDuration) }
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
        sessionElapsed_ = snapshot.session.sessionElapsed
        capturedAudioDuration_ = snapshot.export.capturedAudioDuration
        coverageRatio_ = snapshot.timeline.coverageRatio
        packetGapCount_ = snapshot.diagnostics.packetGapCount
        disconnectCount_ = snapshot.diagnostics.disconnectCount
        segmentCount_ = snapshot.timeline.capturedSegments.count
    }

    var hasProjectionSummary: Bool {
        sessionElapsed_ != nil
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
        let v = components
        return Double(v.seconds) + Double(v.attoseconds) * 1e-18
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
        return RecordingDTO(id: self.id.uuidString, filename: self.filename, name: self.name, comment: self.comment, timestamp: self.timestamp)
    }
}
