//
//  RecordingFactJournal.swift
//  PALApp
//

import Foundation
import os

private struct RecordingFactEnvelope: Codable, Equatable, Sendable {
    let version: Int
    let fact: RecordingFact
}

struct RecordingFactJournal {
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    let url: URL

    init(url: URL) {
        self.url = url

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        self.encoder = encoder

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder
    }

    func append(_ fact: RecordingFact) throws {
        let payload = try encoder.encode(RecordingFactEnvelope(version: 1, fact: fact)) + Data([0x0A])
        let fileManager = FileManager.default

        if !fileManager.fileExists(atPath: url.path) {
            _ = fileManager.createFile(atPath: url.path, contents: nil)
        }

        let handle = try FileHandle(forWritingTo: url)
        defer {
            try? handle.close()
        }
        try handle.seekToEnd()
        try handle.write(contentsOf: payload)
    }

    func load() -> [RecordingFact] {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return [] }

        return data
            .split(separator: 0x0A)
            .compactMap { line in
                try? decoder.decode(RecordingFactEnvelope.self, from: Data(line)).fact
            }
    }
}

extension URL {
    func recordingFactsJournalURL() -> URL {
        let stem = deletingPathExtension().lastPathComponent
        return deletingLastPathComponent().appendingPathComponent("\(stem).facts.jsonl")
    }
}

@MainActor
protocol RecordingObservationProviding: AnyObject {
    var activeRecordingObservation: RecordingObservationSession? { get }
}

@MainActor
final class RecordingObservationSession: ObservableObject {
    private let log = Logger(subsystem: "com.pluralreality.omi", category: "RecordingFacts")
    private let journal: RecordingFactJournal
    private var projectionState: RecordingProjectionState

    let sessionID: UUID
    let journalURL: URL

    @Published private(set) var latestSnapshot: RecordingProjectionSnapshot

    init(sessionID: UUID = UUID(), journalURL: URL) {
        self.sessionID = sessionID
        self.journalURL = journalURL
        self.journal = RecordingFactJournal(url: journalURL)

        let facts = journal.load().filter { $0.sessionID == sessionID }
        let projectionState = facts.reduce(RecordingProjectionState.empty, reduceSessionFact)
        self.projectionState = projectionState
        self.latestSnapshot = projectionState.snapshot(at: .now())
    }

    func append(_ fact: RecordingFact) {
        guard fact.sessionID == sessionID else {
            log.warning("Ignoring fact for mismatched session \(fact.sessionID.uuidString, privacy: .public)")
            return
        }

        do {
            try journal.append(fact)
        } catch {
            log.error("Failed to append fact: \(error.localizedDescription, privacy: .public)")
        }

        projectionState = reduceSessionFact(projectionState, fact)
        latestSnapshot = projectionState.snapshot(at: .now())
    }

    func snapshot(at date: Date) -> RecordingProjectionSnapshot {
        projectionState.snapshot(at: .now(at: date))
    }
}
