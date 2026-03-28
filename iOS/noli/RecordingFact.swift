//
//  RecordingFact.swift
//  PALApp
//

import Foundation

struct RecordingEventTime: Codable, Equatable, Sendable {
    let wallClock: Date
    let uptime: TimeInterval

    static func now(
        at wallClock: Date = .now,
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> RecordingEventTime {
        RecordingEventTime(wallClock: wallClock, uptime: uptime)
    }
}

struct RecordingTimeRange: Codable, Equatable, Sendable {
    let startedAt: Date
    let endedAt: Date

    var duration: TimeInterval {
        max(0, endedAt.timeIntervalSince(startedAt))
    }
}

enum RecordingAudioSource: String, Codable, Sendable {
    case liveBLE
    case sdSync
}

enum RecordingCaptureClockEstimationBasis: String, Codable, Sendable {
    case liveReceiveTime
    case storageTransferCompletion
    case disconnectTimestamp
    case storageBytesEstimate
}

enum RecordingCaptureClock: Equatable, Sendable {
    case device(Date)
    case received(Date)
    case estimated(Date, basis: RecordingCaptureClockEstimationBasis)
}

extension RecordingCaptureClock: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind
        case timestamp
        case basis
    }

    private enum Kind: String, Codable {
        case device
        case received
        case estimated
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)

        switch self {
        case .device(let timestamp):
            try container.encode(Kind.device, forKey: .kind)
            try container.encode(timestamp, forKey: .timestamp)
        case .received(let timestamp):
            try container.encode(Kind.received, forKey: .kind)
            try container.encode(timestamp, forKey: .timestamp)
        case .estimated(let timestamp, let basis):
            try container.encode(Kind.estimated, forKey: .kind)
            try container.encode(timestamp, forKey: .timestamp)
            try container.encode(basis, forKey: .basis)
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(Kind.self, forKey: .kind)
        let timestamp = try container.decode(Date.self, forKey: .timestamp)

        self = switch kind {
        case .device:
            .device(timestamp)
        case .received:
            .received(timestamp)
        case .estimated:
            .estimated(
                timestamp,
                basis: try container.decode(
                    RecordingCaptureClockEstimationBasis.self,
                    forKey: .basis
                )
            )
        }
    }
}

enum RecordingInterruptionReason: String, Codable, Sendable {
    case bleDisconnected
    case manualStop
    case sdSyncDisconnected
    case audioInterruption
}

enum RecordingFact: Equatable, Sendable {
    case sessionStarted(sessionID: UUID, eventTime: RecordingEventTime)
    case sessionEnded(sessionID: UUID, eventTime: RecordingEventTime)
    case chunkCaptured(
        sessionID: UUID,
        source: RecordingAudioSource,
        captureRange: RecordingTimeRange,
        captureClock: RecordingCaptureClock,
        byteCount: Int,
        sampleCount: Int
    )
    case interruptionStarted(
        sessionID: UUID,
        eventTime: RecordingEventTime,
        reason: RecordingInterruptionReason
    )
    case interruptionEnded(sessionID: UUID, eventTime: RecordingEventTime)
    case packetGapObserved(
        sessionID: UUID,
        eventTime: RecordingEventTime,
        expected: UInt16,
        actual: UInt16
    )
    case exportFinalized(
        sessionID: UUID,
        eventTime: RecordingEventTime,
        fileDuration: TimeInterval,
        sampleCount: Int
    )
}

extension RecordingFact {
    var sessionID: UUID {
        switch self {
        case .sessionStarted(let sessionID, _),
             .sessionEnded(let sessionID, _),
             .chunkCaptured(let sessionID, _, _, _, _, _),
             .interruptionStarted(let sessionID, _, _),
             .interruptionEnded(let sessionID, _),
             .packetGapObserved(let sessionID, _, _, _),
             .exportFinalized(let sessionID, _, _, _):
            sessionID
        }
    }
}

extension RecordingFact: Codable {
    private enum CodingKeys: String, CodingKey {
        case type
        case sessionID
        case eventTime
        case source
        case captureRange
        case captureClock
        case byteCount
        case sampleCount
        case reason
        case expected
        case actual
        case fileDuration
    }

    private enum Kind: String, Codable {
        case sessionStarted
        case sessionEnded
        case chunkCaptured
        case interruptionStarted
        case interruptionEnded
        case packetGapObserved
        case exportFinalized
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)

        switch self {
        case .sessionStarted(let sessionID, let eventTime):
            try container.encode(Kind.sessionStarted, forKey: .type)
            try container.encode(sessionID, forKey: .sessionID)
            try container.encode(eventTime, forKey: .eventTime)
        case .sessionEnded(let sessionID, let eventTime):
            try container.encode(Kind.sessionEnded, forKey: .type)
            try container.encode(sessionID, forKey: .sessionID)
            try container.encode(eventTime, forKey: .eventTime)
        case .chunkCaptured(
            let sessionID,
            let source,
            let captureRange,
            let captureClock,
            let byteCount,
            let sampleCount
        ):
            try container.encode(Kind.chunkCaptured, forKey: .type)
            try container.encode(sessionID, forKey: .sessionID)
            try container.encode(source, forKey: .source)
            try container.encode(captureRange, forKey: .captureRange)
            try container.encode(captureClock, forKey: .captureClock)
            try container.encode(byteCount, forKey: .byteCount)
            try container.encode(sampleCount, forKey: .sampleCount)
        case .interruptionStarted(let sessionID, let eventTime, let reason):
            try container.encode(Kind.interruptionStarted, forKey: .type)
            try container.encode(sessionID, forKey: .sessionID)
            try container.encode(eventTime, forKey: .eventTime)
            try container.encode(reason, forKey: .reason)
        case .interruptionEnded(let sessionID, let eventTime):
            try container.encode(Kind.interruptionEnded, forKey: .type)
            try container.encode(sessionID, forKey: .sessionID)
            try container.encode(eventTime, forKey: .eventTime)
        case .packetGapObserved(let sessionID, let eventTime, let expected, let actual):
            try container.encode(Kind.packetGapObserved, forKey: .type)
            try container.encode(sessionID, forKey: .sessionID)
            try container.encode(eventTime, forKey: .eventTime)
            try container.encode(expected, forKey: .expected)
            try container.encode(actual, forKey: .actual)
        case .exportFinalized(let sessionID, let eventTime, let fileDuration, let sampleCount):
            try container.encode(Kind.exportFinalized, forKey: .type)
            try container.encode(sessionID, forKey: .sessionID)
            try container.encode(eventTime, forKey: .eventTime)
            try container.encode(fileDuration, forKey: .fileDuration)
            try container.encode(sampleCount, forKey: .sampleCount)
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(Kind.self, forKey: .type)
        let sessionID = try container.decode(UUID.self, forKey: .sessionID)

        self = switch type {
        case .sessionStarted:
            .sessionStarted(
                sessionID: sessionID,
                eventTime: try container.decode(RecordingEventTime.self, forKey: .eventTime)
            )
        case .sessionEnded:
            .sessionEnded(
                sessionID: sessionID,
                eventTime: try container.decode(RecordingEventTime.self, forKey: .eventTime)
            )
        case .chunkCaptured:
            .chunkCaptured(
                sessionID: sessionID,
                source: try container.decode(RecordingAudioSource.self, forKey: .source),
                captureRange: try container.decode(RecordingTimeRange.self, forKey: .captureRange),
                captureClock: try container.decode(RecordingCaptureClock.self, forKey: .captureClock),
                byteCount: try container.decode(Int.self, forKey: .byteCount),
                sampleCount: try container.decode(Int.self, forKey: .sampleCount)
            )
        case .interruptionStarted:
            .interruptionStarted(
                sessionID: sessionID,
                eventTime: try container.decode(RecordingEventTime.self, forKey: .eventTime),
                reason: try container.decode(RecordingInterruptionReason.self, forKey: .reason)
            )
        case .interruptionEnded:
            .interruptionEnded(
                sessionID: sessionID,
                eventTime: try container.decode(RecordingEventTime.self, forKey: .eventTime)
            )
        case .packetGapObserved:
            .packetGapObserved(
                sessionID: sessionID,
                eventTime: try container.decode(RecordingEventTime.self, forKey: .eventTime),
                expected: try container.decode(UInt16.self, forKey: .expected),
                actual: try container.decode(UInt16.self, forKey: .actual)
            )
        case .exportFinalized:
            .exportFinalized(
                sessionID: sessionID,
                eventTime: try container.decode(RecordingEventTime.self, forKey: .eventTime),
                fileDuration: try container.decode(TimeInterval.self, forKey: .fileDuration),
                sampleCount: try container.decode(Int.self, forKey: .sampleCount)
            )
        }
    }
}

struct RecordingChunkMetrics: Equatable, Sendable {
    let byteCount: Int
    let sampleCount: Int
    let sampleRate: Double

    var duration: TimeInterval {
        sampleRate > 0 ? Double(sampleCount) / sampleRate : 0
    }
}

struct RecordingExportSummary: Equatable, Sendable {
    let fileDuration: TimeInterval
    let sampleCount: Int
}
