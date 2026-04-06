//
//  TranscriptSegment.swift
//  noli
//
//  Codable value type matching GET /api/transcripts response.
//  Immutable struct — no mutation, no methods beyond decoding.
//

import Foundation

struct TranscriptSegment: Codable, Identifiable, Sendable, Equatable {
    let id: UUID
    let recordingId: UUID
    let sessionId: UUID
    let speaker: String?
    let text: String
    let startTs: Date
    let endTs: Date
    let confidence: Double

    private enum CodingKeys: String, CodingKey {
        case id
        case recordingId = "recording_id"
        case sessionId = "session_id"
        case speaker
        case text
        case startTs = "start_ts"
        case endTs = "end_ts"
        case confidence
    }
}

struct TranscriptsResponse: Codable, Sendable {
    let transcripts: [TranscriptSegment]
    let hasMore: Bool
}

// MARK: - Read-side projection: merge word-level segments into utterances

/// Merge consecutive segments with the same speaker and small time gap.
/// Pure function: sorted input → merged output. Works on both legacy
/// word-level data and new utterance-level data (no-op if already merged).
func mergeAdjacentSegments(
    _ segments: [TranscriptSegment],
    maxGap: TimeInterval = 10.0
) -> [TranscriptSegment] {
    segments.reduce(into: [TranscriptSegment]()) { result, segment in
        guard let last = result.last,
              last.speaker == segment.speaker,
              last.recordingId == segment.recordingId,
              segment.startTs.timeIntervalSince(last.endTs) < maxGap
        else {
            result.append(segment)
            return
        }
        // Merge: extend last segment with this one's text and endTs
        result[result.count - 1] = TranscriptSegment(
            id: last.id,
            recordingId: last.recordingId,
            sessionId: last.sessionId,
            speaker: last.speaker,
            text: last.text + segment.text,
            startTs: last.startTs,
            endTs: segment.endTs,
            confidence: min(last.confidence, segment.confidence)
        )
    }
}
