//
//  RecordingProjection.swift
//  PALApp
//

import Foundation

struct RecordingInterruptionRange: Equatable, Sendable {
    let startedAt: RecordingEventTime
    let endedAt: RecordingEventTime?
    let reason: RecordingInterruptionReason

    var timelineRange: RecordingTimeRange? {
        endedAt.map { RecordingTimeRange(startedAt: startedAt.wallClock, endedAt: $0.wallClock) }
    }
}

struct CapturedSegment: Equatable, Sendable {
    let startedAt: Date
    let endedAt: Date
    let sources: [RecordingAudioSource]

    var duration: TimeInterval {
        max(0, endedAt.timeIntervalSince(startedAt))
    }
}

struct RecordingSessionProjection: Equatable, Sendable {
    let sessionStartedAt: Date?
    let sessionEndedAt: Date?
    let sessionElapsed: TimeInterval
    let interruptionRanges: [RecordingInterruptionRange]
    let activeInterruption: RecordingInterruptionRange?
}

struct CaptureTimelineProjection: Equatable, Sendable {
    let capturedSegments: [CapturedSegment]
    let coverageRatio: Double
    let latestCaptureAt: Date?
}

struct DiagnosticsProjection: Equatable, Sendable {
    let packetGapCount: Int
    let disconnectCount: Int
    let interruptionReasons: [RecordingInterruptionReason]
    let estimatedLostDuration: TimeInterval
}

struct ExportProjection: Equatable, Sendable {
    let capturedAudioDuration: TimeInterval
    let exportedFileDuration: TimeInterval?
    let deltaBetweenSessionAndExport: TimeInterval?
    let sampleCount: Int?
}

struct RecordingProjectionSnapshot: Equatable, Sendable {
    let session: RecordingSessionProjection
    let timeline: CaptureTimelineProjection
    let diagnostics: DiagnosticsProjection
    let export: ExportProjection
}

struct RecordingProjectionState: Equatable, Sendable {
    let sessionStartedAt: RecordingEventTime?
    let sessionEndedAt: RecordingEventTime?
    let interruptionRanges: [RecordingInterruptionRange]
    let activeInterruption: RecordingInterruptionRange?
    let capturedSegments: [CapturedSegment]
    let latestCaptureAt: Date?
    let capturedAudioDuration: TimeInterval
    let packetGapCount: Int
    let disconnectCount: Int
    let interruptionReasons: [RecordingInterruptionReason]
    let exportedFileDuration: TimeInterval?
    let exportedSampleCount: Int?

    static let empty = RecordingProjectionState(
        sessionStartedAt: nil,
        sessionEndedAt: nil,
        interruptionRanges: [],
        activeInterruption: nil,
        capturedSegments: [],
        latestCaptureAt: nil,
        capturedAudioDuration: 0,
        packetGapCount: 0,
        disconnectCount: 0,
        interruptionReasons: [],
        exportedFileDuration: nil,
        exportedSampleCount: nil
    )

    func snapshot(at currentTime: RecordingEventTime) -> RecordingProjectionSnapshot {
        let sessionElapsed = max(
            0,
            sessionStartedAt.map { startedAt in
                let endUptime = sessionEndedAt?.uptime ?? currentTime.uptime
                return endUptime - startedAt.uptime
            } ?? 0
        )
        let coverageRatio = sessionElapsed > 0
            ? min(1, capturedAudioDuration / sessionElapsed)
            : 0
        let deltaBetweenSessionAndExport = exportedFileDuration.map { $0 - capturedAudioDuration }
        let estimatedLostDuration = max(0, sessionElapsed - capturedAudioDuration)

        return RecordingProjectionSnapshot(
            session: RecordingSessionProjection(
                sessionStartedAt: sessionStartedAt?.wallClock,
                sessionEndedAt: sessionEndedAt?.wallClock,
                sessionElapsed: sessionElapsed,
                interruptionRanges: interruptionRanges,
                activeInterruption: activeInterruption
            ),
            timeline: CaptureTimelineProjection(
                capturedSegments: capturedSegments,
                coverageRatio: coverageRatio,
                latestCaptureAt: latestCaptureAt
            ),
            diagnostics: DiagnosticsProjection(
                packetGapCount: packetGapCount,
                disconnectCount: disconnectCount,
                interruptionReasons: interruptionReasons,
                estimatedLostDuration: estimatedLostDuration
            ),
            export: ExportProjection(
                capturedAudioDuration: capturedAudioDuration,
                exportedFileDuration: exportedFileDuration,
                deltaBetweenSessionAndExport: deltaBetweenSessionAndExport,
                sampleCount: exportedSampleCount
            )
        )
    }
}

private let capturedSegmentMergeGapThreshold: TimeInterval = 1

private func updateProjectionState(
    _ state: RecordingProjectionState,
    sessionStartedAt: RecordingEventTime? = nil,
    sessionEndedAt: RecordingEventTime? = nil,
    interruptionRanges: [RecordingInterruptionRange]? = nil,
    activeInterruption: RecordingInterruptionRange? = nil,
    capturedSegments: [CapturedSegment]? = nil,
    latestCaptureAt: Date? = nil,
    capturedAudioDuration: TimeInterval? = nil,
    packetGapCount: Int? = nil,
    disconnectCount: Int? = nil,
    interruptionReasons: [RecordingInterruptionReason]? = nil,
    exportedFileDuration: TimeInterval? = nil,
    exportedSampleCount: Int? = nil
) -> RecordingProjectionState {
    RecordingProjectionState(
        sessionStartedAt: sessionStartedAt ?? state.sessionStartedAt,
        sessionEndedAt: sessionEndedAt ?? state.sessionEndedAt,
        interruptionRanges: interruptionRanges ?? state.interruptionRanges,
        activeInterruption: activeInterruption,
        capturedSegments: capturedSegments ?? state.capturedSegments,
        latestCaptureAt: latestCaptureAt ?? state.latestCaptureAt,
        capturedAudioDuration: capturedAudioDuration ?? state.capturedAudioDuration,
        packetGapCount: packetGapCount ?? state.packetGapCount,
        disconnectCount: disconnectCount ?? state.disconnectCount,
        interruptionReasons: interruptionReasons ?? state.interruptionReasons,
        exportedFileDuration: exportedFileDuration ?? state.exportedFileDuration,
        exportedSampleCount: exportedSampleCount ?? state.exportedSampleCount
    )
}

func reduceSessionFact(
    _ state: RecordingProjectionState,
    _ fact: RecordingFact
) -> RecordingProjectionState {
    switch fact {
    case .sessionStarted(_, let eventTime):
        return updateProjectionState(state, sessionStartedAt: eventTime)
    case .sessionEnded(_, let eventTime):
        return updateProjectionState(state, sessionEndedAt: eventTime)
    case .chunkCaptured(_, let source, let captureRange, _, _, _):
        return reduceCapturedChunk(state, captureRange: captureRange, source: source)
    case .interruptionStarted(_, let eventTime, let reason):
        return updateProjectionState(
            state,
            activeInterruption: RecordingInterruptionRange(
                startedAt: eventTime,
                endedAt: nil,
                reason: reason
            ),
            disconnectCount: reason == .bleDisconnected
                ? state.disconnectCount + 1
                : state.disconnectCount,
            interruptionReasons: state.interruptionReasons + [reason]
        )
    case .interruptionEnded(_, let eventTime):
        return reduceInterruptionEnded(state, eventTime: eventTime)
    case .packetGapObserved:
        return updateProjectionState(state, packetGapCount: state.packetGapCount + 1)
    case .exportFinalized(_, _, let fileDuration, let sampleCount):
        return updateProjectionState(
            state,
            exportedFileDuration: fileDuration,
            exportedSampleCount: sampleCount
        )
    }
}

private func reduceCapturedChunk(
    _ state: RecordingProjectionState,
    captureRange: RecordingTimeRange,
    source: RecordingAudioSource
) -> RecordingProjectionState {
    updateProjectionState(
        state,
        capturedSegments: mergeCapturedSegments(
            state.capturedSegments,
            captureRange: captureRange,
            source: source
        ),
        latestCaptureAt: captureRange.endedAt,
        capturedAudioDuration: state.capturedAudioDuration + captureRange.duration
    )
}

private func reduceInterruptionEnded(
    _ state: RecordingProjectionState,
    eventTime: RecordingEventTime
) -> RecordingProjectionState {
    let completedRange = state.activeInterruption.map {
        RecordingInterruptionRange(
            startedAt: $0.startedAt,
            endedAt: eventTime,
            reason: $0.reason
        )
    }

    return updateProjectionState(
        state,
        interruptionRanges: completedRange.map { state.interruptionRanges + [$0] } ?? state.interruptionRanges,
        activeInterruption: nil
    )
}

private func mergeCapturedSegments(
    _ segments: [CapturedSegment],
    captureRange: RecordingTimeRange,
    source: RecordingAudioSource
) -> [CapturedSegment] {
    guard let lastSegment = segments.last else {
        return [CapturedSegment(startedAt: captureRange.startedAt, endedAt: captureRange.endedAt, sources: [source])]
    }

    let gap = captureRange.startedAt.timeIntervalSince(lastSegment.endedAt)
    guard gap <= capturedSegmentMergeGapThreshold else {
        return segments + [
            CapturedSegment(startedAt: captureRange.startedAt, endedAt: captureRange.endedAt, sources: [source])
        ]
    }

    let mergedSegment = CapturedSegment(
        startedAt: min(lastSegment.startedAt, captureRange.startedAt),
        endedAt: max(lastSegment.endedAt, captureRange.endedAt),
        sources: appendUniqueSource(lastSegment.sources, source: source)
    )

    return Array(segments.dropLast()) + [mergedSegment]
}

private func appendUniqueSource(
    _ sources: [RecordingAudioSource],
    source: RecordingAudioSource
) -> [RecordingAudioSource] {
    sources.contains(source) ? sources : sources + [source]
}

func replayRecordingProjection(
    _ facts: [RecordingFact],
    at currentTime: RecordingEventTime = .now()
) -> RecordingProjectionSnapshot {
    facts
        .reduce(RecordingProjectionState.empty, reduceSessionFact)
        .snapshot(at: currentTime)
}
