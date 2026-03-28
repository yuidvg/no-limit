//
//  RecordingInfoView.swift
//  PALApp
//
//  Created by Eric Bariaux on 19/06/2024.
//

import SwiftData
import SwiftUI

struct RecordingInfoView: View {

    @Bindable var recording: Recording

    @State var editing = false
    @State private var projectionSnapshot: RecordingProjectionSnapshot?

    var body: some View {
        Group {
            if editing {
                Form {
                    TextField("name", text: $recording.name)

                    TextField("comment", text: $recording.comment, axis: .vertical)
                }
            } else {
                VStack {
                    Text(recording.name)
                        .font(.title3)
                    Text("\(recording.timestamp, format: .dateTime)")
                    Text(recording.duration?.formatted() ?? "")
                    if let projectionSnapshot {
                        RecordingProjectionSummaryView(snapshot: projectionSnapshot)
                    }

                    Text(recording.comment)
                        .padding(.top, 20)

                    Spacer()

                    ShareLink(item: recording.shareItem, preview: SharePreview(recording.name))
                        .padding(10)
                }
            }
        }
        .padding(.top, 10)
        .onAppear {
            recording.readInfo()
            projectionSnapshot = recording.loadProjectionSnapshot()
        }
        .toolbar {
            ToolbarItem {
                Button(editing ? "Save" : "Edit") {
                    withAnimation {
                        editing.toggle()
                    }
                }
            }
        }
    }
}

#Preview {
    do {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: Recording.self, configurations: config)
        let example = Recording(filename: "test.wav")
        return RecordingInfoView(recording: example)
            .modelContainer(container)
    } catch {
        fatalError("Failed to create model container.")
    }
}

struct RecordingProjectionSummaryView: View {
    let snapshot: RecordingProjectionSnapshot
    var showsSessionElapsed = true

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            RecordingTimelineView(snapshot: snapshot)
            HStack {
                if showsSessionElapsed {
                    metric(label: "Session", value: formatProjectionDuration(snapshot.session.sessionElapsed))
                }
                metric(
                    label: "Captured",
                    value: formatProjectionDuration(snapshot.export.capturedAudioDuration)
                )
                metric(
                    label: "Lost",
                    value: formatProjectionDuration(snapshot.diagnostics.estimatedLostDuration)
                )
            }
            HStack {
                metric(
                    label: "Export",
                    value: snapshot.export.exportedFileDuration.map(formatProjectionDuration) ?? "Pending"
                )
                metric(label: "Gaps", value: "\(snapshot.diagnostics.packetGapCount)")
                metric(label: "Drops", value: "\(snapshot.diagnostics.disconnectCount)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 10)
    }

    @ViewBuilder
    private func metric(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.callout.monospacedDigit())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct RecordingTimelineView: View {
    let snapshot: RecordingProjectionSnapshot

    var body: some View {
        Group {
            if let timelineRange {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(snapshot.timeline.tracks, id: \.source) { track in
                        trackBar(track: track, range: timelineRange)
                    }
                    HStack {
                        Text("\(timelineRange.startedAt, format: .dateTime.hour().minute().second())")
                        Spacer()
                        Text("\(timelineRange.endedAt, format: .dateTime.hour().minute().second())")
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func trackBar(track: CaptureTrack, range: RecordingTimeRange) -> some View {
        HStack(spacing: 4) {
            Text(trackLabel(track.source))
                .font(.system(size: 8, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 24, alignment: .trailing)
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.secondary.opacity(0.15))
                    ForEach(
                        Array(track.segments.enumerated()),
                        id: \.offset
                    ) { (_, segment) in
                        Capsule()
                            .fill(trackColor(track.source))
                            .frame(
                                width: max(
                                    4,
                                    geometry.size.width * widthFraction(segment: segment, range: range)
                                )
                            )
                            .offset(
                                x: geometry.size.width * offsetFraction(segment: segment, range: range)
                            )
                    }
                }
            }
            .frame(height: 6)
        }
    }

    private var timelineRange: RecordingTimeRange? {
        snapshot.session.sessionStartedAt.map { startedAt in
            let elapsedEnd = startedAt.addingTimeInterval(max(snapshot.session.sessionElapsed, 1))
            let latestCaptureAt = snapshot.timeline.latestCaptureAt ?? startedAt
            let endedAt = snapshot.session.sessionEndedAt
                .map { max($0, max(latestCaptureAt, elapsedEnd)) }
                ?? max(latestCaptureAt, elapsedEnd)
            return RecordingTimeRange(startedAt: startedAt, endedAt: endedAt)
        }
    }

    private func offsetFraction(segment: CapturedSegment, range: RecordingTimeRange) -> CGFloat {
        let total = max(range.duration, 0.001)
        let offset = max(0, segment.startedAt.timeIntervalSince(range.startedAt))
        return min(1, offset / total)
    }

    private func widthFraction(segment: CapturedSegment, range: RecordingTimeRange) -> CGFloat {
        let total = max(range.duration, 0.001)
        let width = min(segment.endedAt, range.endedAt).timeIntervalSince(max(segment.startedAt, range.startedAt))
        return min(1, max(0, width) / total)
    }

    private func trackLabel(_ source: RecordingAudioSource) -> String {
        source == .liveBLE ? "BLE" : "SD"
    }

    private func trackColor(_ source: RecordingAudioSource) -> Color {
        source == .liveBLE ? .blue : .orange
    }
}

private func formatProjectionDuration(_ duration: TimeInterval) -> String {
    Duration.seconds(duration).formatted(
        .time(
            pattern: Duration.TimeFormatStyle.Pattern.minuteSecond(
                padMinuteToLength: 2,
                fractionalSecondsLength: 0
            )
        )
    )
}
