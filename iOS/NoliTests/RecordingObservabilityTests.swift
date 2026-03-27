//
//  RecordingObservabilityTests.swift
//  NoliTests
//

import XCTest
@testable import Noli

final class RecordingObservabilityTests: XCTestCase {

    func testSessionElapsedUsesMonotonicTime() {
        let sessionID = UUID()
        let facts: [RecordingFact] = [
            .sessionStarted(
                sessionID: sessionID,
                eventTime: RecordingEventTime(
                    wallClock: Date(timeIntervalSince1970: 1_000),
                    uptime: 10
                )
            )
        ]

        let snapshot = replayRecordingProjection(
            facts,
            at: RecordingEventTime(
                wallClock: Date(timeIntervalSince1970: 1_100),
                uptime: 55
            )
        )

        XCTAssertEqual(snapshot.session.sessionElapsed, 45, accuracy: 0.001)
    }

    func testCapturedSegmentsMergeShortGap() {
        let sessionID = UUID()
        let base = Date(timeIntervalSince1970: 1_000)
        let facts: [RecordingFact] = [
            .chunkCaptured(
                sessionID: sessionID,
                source: .liveBLE,
                captureRange: RecordingTimeRange(
                    startedAt: base,
                    endedAt: base.addingTimeInterval(2)
                ),
                captureClock: .received(base.addingTimeInterval(2)),
                byteCount: 100,
                sampleCount: 16_000
            ),
            .chunkCaptured(
                sessionID: sessionID,
                source: .sdSync,
                captureRange: RecordingTimeRange(
                    startedAt: base.addingTimeInterval(2.5),
                    endedAt: base.addingTimeInterval(4)
                ),
                captureClock: .estimated(
                    base.addingTimeInterval(4),
                    basis: .storageTransferCompletion
                ),
                byteCount: 120,
                sampleCount: 12_000
            )
        ]

        let snapshot = replayRecordingProjection(facts)

        XCTAssertEqual(snapshot.timeline.capturedSegments.count, 1)
        XCTAssertEqual(snapshot.timeline.capturedSegments[0].startedAt, base)
        XCTAssertEqual(snapshot.timeline.capturedSegments[0].endedAt, base.addingTimeInterval(4))
        XCTAssertEqual(snapshot.timeline.capturedSegments[0].sources, [.liveBLE, .sdSync])
    }

    func testEstimatedLostDurationSeparatesSessionFromCapturedAudio() {
        let sessionID = UUID()
        let base = Date(timeIntervalSince1970: 1_000)
        let facts: [RecordingFact] = [
            .sessionStarted(
                sessionID: sessionID,
                eventTime: RecordingEventTime(wallClock: base, uptime: 10)
            ),
            .chunkCaptured(
                sessionID: sessionID,
                source: .liveBLE,
                captureRange: RecordingTimeRange(
                    startedAt: base,
                    endedAt: base.addingTimeInterval(3)
                ),
                captureClock: .received(base.addingTimeInterval(3)),
                byteCount: 100,
                sampleCount: 24_000
            ),
            .sessionEnded(
                sessionID: sessionID,
                eventTime: RecordingEventTime(
                    wallClock: base.addingTimeInterval(10),
                    uptime: 20
                )
            ),
            .exportFinalized(
                sessionID: sessionID,
                eventTime: RecordingEventTime(
                    wallClock: base.addingTimeInterval(11),
                    uptime: 21
                ),
                fileDuration: 3,
                sampleCount: 24_000
            )
        ]

        let snapshot = replayRecordingProjection(facts)

        XCTAssertEqual(snapshot.session.sessionElapsed, 10, accuracy: 0.001)
        XCTAssertEqual(snapshot.export.capturedAudioDuration, 3, accuracy: 0.001)
        XCTAssertEqual(snapshot.export.exportedFileDuration ?? 0, 3, accuracy: 0.001)
        XCTAssertEqual(snapshot.diagnostics.estimatedLostDuration, 7, accuracy: 0.001)
    }

    func testFactJournalRoundTripsAndReplaysProjection() throws {
        let directoryURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let journalURL = directoryURL.appendingPathComponent("recording.facts.jsonl")

        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: directoryURL)
        }

        let journal = RecordingFactJournal(url: journalURL)
        try makeJournalFacts().forEach(journal.append)

        let snapshot = replayRecordingProjection(journal.load())

        XCTAssertEqual(snapshot.session.sessionElapsed, 8, accuracy: 0.001)
        XCTAssertEqual(snapshot.export.capturedAudioDuration, 5, accuracy: 0.001)
        XCTAssertEqual(snapshot.diagnostics.packetGapCount, 1)
        XCTAssertEqual(snapshot.timeline.capturedSegments.count, 1)
    }
}

private func makeJournalFacts() -> [RecordingFact] {
    let sessionID = UUID()
    let base = Date(timeIntervalSince1970: 2_000)

    return [
        .sessionStarted(
            sessionID: sessionID,
            eventTime: RecordingEventTime(wallClock: base, uptime: 30)
        ),
        .chunkCaptured(
            sessionID: sessionID,
            source: .liveBLE,
            captureRange: RecordingTimeRange(
                startedAt: base,
                endedAt: base.addingTimeInterval(5)
            ),
            captureClock: .received(base.addingTimeInterval(5)),
            byteCount: 320,
            sampleCount: 40_000
        ),
        .packetGapObserved(
            sessionID: sessionID,
            eventTime: RecordingEventTime(
                wallClock: base.addingTimeInterval(6),
                uptime: 36
            ),
            expected: 42,
            actual: 45
        ),
        .sessionEnded(
            sessionID: sessionID,
            eventTime: RecordingEventTime(
                wallClock: base.addingTimeInterval(8),
                uptime: 38
            )
        ),
        .exportFinalized(
            sessionID: sessionID,
            eventTime: RecordingEventTime(
                wallClock: base.addingTimeInterval(9),
                uptime: 39
            ),
            fileDuration: 5,
            sampleCount: 40_000
        )
    ]
}
