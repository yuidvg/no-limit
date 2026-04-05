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
    let chunkId: UUID
    let sessionId: UUID
    let speaker: String?
    let text: String
    let startTs: Date
    let endTs: Date
    let confidence: Double

    private enum CodingKeys: String, CodingKey {
        case id
        case chunkId = "chunk_id"
        case sessionId = "session_id"
        case speaker
        case text
        case startTs = "start_ts"
        case endTs = "end_ts"
        case confidence
    }
}

struct TranscriptsResponse: Codable, Sendable {
    let segments: [TranscriptSegment]
    let hasMore: Bool
}
