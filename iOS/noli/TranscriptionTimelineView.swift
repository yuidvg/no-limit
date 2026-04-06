//
//  TranscriptionTimelineView.swift
//  noli
//
//  Day-grouped transcription timeline.
//  Shows today by default; tap a date header to navigate.
//

import SwiftUI

struct TranscriptionTimelineView: View {
    @ObservedObject var transcriptionService: TranscriptionService

    @State private var selectedDate: Date = .now

    var body: some View {
        let segments = transcriptionService.segments
        let todaySegments = segments.filter { Calendar.current.isDate($0.startTs, inSameDayAs: selectedDate) }
        let availableDates = Set(segments.map { Calendar.current.startOfDay(for: $0.startTs) })
            .sorted(by: >)

        VStack(spacing: 0) {
            // Date picker strip
            if !availableDates.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(availableDates, id: \.self) { date in
                            DateChip(
                                date: date,
                                isSelected: Calendar.current.isDate(date, inSameDayAs: selectedDate),
                                onTap: { selectedDate = date }
                            )
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
                Divider()
            }

            // Segments for selected date
            if todaySegments.isEmpty {
                emptyState
            } else {
                segmentList(todaySegments)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            if transcriptionService.isPolling {
                ProgressView().padding(.bottom, 4)
            }
            Text("No transcripts for this day")
                .font(.subheadline)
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

// MARK: - Date Chip

private struct DateChip: View {
    let date: Date
    let isSelected: Bool
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            Text(formatDateChip(date))
                .font(.caption.weight(isSelected ? .bold : .regular))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(isSelected ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.08))
                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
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
                Text(formatTime(segment.startTs))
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

private let timeFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateFormat = "HH:mm:ss"
    return formatter
}()

private func formatTime(_ date: Date) -> String {
    timeFormatter.string(from: date)
}

private let dateChipFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateFormat = "M/d (EEE)"
    formatter.locale = Locale(identifier: "ja_JP")
    return formatter
}()

private func formatDateChip(_ date: Date) -> String {
    Calendar.current.isDateInToday(date) ? "Today"
        : Calendar.current.isDateInYesterday(date) ? "Yesterday"
        : dateChipFormatter.string(from: date)
}
