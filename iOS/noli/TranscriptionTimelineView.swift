//
//  TranscriptionTimelineView.swift
//  noli
//
//  Scrolling timeline of transcription segments from the server.
//  Auto-scrolls to the latest segment when new ones arrive.
//

import SwiftUI

struct TranscriptionTimelineView: View {
    @ObservedObject var transcriptionService: TranscriptionService

    var body: some View {
        let segments = transcriptionService.segments

        ZStack {
            if segments.isEmpty {
                emptyState
            } else {
                segmentList(segments)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            if transcriptionService.isPolling {
                ProgressView().padding(.bottom, 4)
            }
            Text("Waiting for transcription...")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func segmentList(_ segments: [TranscriptSegment]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(segments) { segment in
                        SegmentRow(segment: segment)
                            .id(segment.id)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .onChange(of: segments.last?.id) { _, newID in
                _ = newID.map { id in
                    withAnimation(.easeOut(duration: 0.3)) {
                        proxy.scrollTo(id, anchor: .bottom)
                    }
                }
            }
        }
    }
}

// MARK: - Segment Row

private struct SegmentRow: View {
    let segment: TranscriptSegment

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                segment.speaker.map { speaker in
                    Text(speakerLabel(speaker))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.blue)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.blue.opacity(0.1))
                        .clipShape(Capsule())
                }
                Text(formatTimestamp(segment.startTs))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                confidenceDot(segment.confidence)
            }
            Text(segment.text)
                .font(.body)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 4)
    }

    private func confidenceDot(_ confidence: Double) -> some View {
        Circle()
            .fill(
                confidence >= 0.8 ? Color.green :
                confidence >= 0.5 ? Color.orange :
                Color.red
            )
            .frame(width: 6, height: 6)
    }
}

// MARK: - Formatting Helpers

private func speakerLabel(_ raw: String) -> String {
    raw.hasPrefix("SPEAKER_")
        ? Int(raw.dropFirst(8)).map { "Speaker \($0 + 1)" } ?? raw
        : raw
}

private let timestampFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return formatter
}()

private func formatTimestamp(_ date: Date) -> String {
    timestampFormatter.string(from: date)
}
