//
//  RecordingsListView.swift
//  PALApp
//
//  Created by Eric Bariaux on 05/05/2024.
//

import SwiftData
import SwiftUI

struct RecordingsListView: View {
    @ObservedObject var coordinator: CaptureCoordinator
    @ObservedObject var syncService: RecordingSyncService

    @Query(sort: \Recording.timestamp, order: .reverse) var recordings: [Recording]
    @Environment(\.modelContext) var modelContext

    private var groupedByDay: [(date: Date, recordings: [Recording])] {
        Dictionary(grouping: recordings) { Calendar.current.startOfDay(for: $0.timestamp) }
            .sorted { $0.key > $1.key }
            .map { (date: $0.key, recordings: $0.value) }
    }

    var body: some View {
        List {
            // Live recording — not yet in SwiftData
            coordinator.currentRecording.map { recording in
                Section(header: Text("Recording")) {
                    HStack(spacing: 8) {
                        SyncStatusIcon(status: .recording)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(recording.name)
                            LiveRecordingSubtitle(bufferedFrameCount: coordinator.bufferedFrameCount)
                        }
                    }
                }
            }

            ForEach(groupedByDay, id: \.date) { group in
                Section(header: Text(formatSectionDate(group.date))) {
                    ForEach(group.recordings) { recording in
                        NavigationLink(value: recording) {
                            HStack(spacing: 8) {
                                SyncStatusIcon(status: syncService.syncStatus(for: recording))
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(recording.name)
                                    RecordingListSubtitle(recording: recording)
                                }
                            }
                        }
                    }
                    .onDelete { offsets in
                        removeRecordings(from: group.recordings, at: offsets)
                    }
                }
            }
        }
        .navigationDestination(for: Recording.self) { recording in
            RecordingView(recording: recording)
        }
    }

    private func removeRecordings(from groupRecordings: [Recording], at offsets: IndexSet) {
        offsets.forEach { index in
            coordinator.removeRecording(modelContext: modelContext, recording: groupRecordings[index])
        }
    }
}

// MARK: - Live Recording Subtitle (countdown to auto-save)

private struct LiveRecordingSubtitle: View {
    let bufferedFrameCount: Int

    private var remainingSeconds: Int {
        max(0, Int(300 - Double(bufferedFrameCount) * 0.02))
    }

    var body: some View {
        HStack(spacing: 4) {
            ProgressView().controlSize(.mini)
            let mins = remainingSeconds / 60
            let secs = remainingSeconds % 60
            Text(String(format: "Save in %d:%02d", mins, secs))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Sync Status Icon (Dropbox style)

private struct SyncStatusIcon: View {
    let status: RecordingSyncService.SyncStatus

    var body: some View {
        Group {
            switch status {
            case .synced:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            case .syncing:
                ProgressView()
                    .controlSize(.mini)
            case .unsynced:
                Image(systemName: "arrow.triangle.2.circlepath")
                    .foregroundStyle(.orange)
            case .recording:
                Image(systemName: "record.circle")
                    .foregroundStyle(.red)
            }
        }
        .frame(width: 20)
    }
}

private struct RecordingListSubtitle: View {
    let recording: Recording

    var body: some View {
        HStack(spacing: 8) {
            Text(recording.duration?.formatted() ?? "")
            coverageLabel
            gapLabel
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var coverageLabel: some View {
        let ratio = recording.storedCoverageRatio ?? -1
        ratio >= 0
            ? Text("\(Int(ratio * 100))%")
                .foregroundStyle(ratio > 0.9 ? .green : ratio > 0.5 ? .orange : .red)
            : nil
    }

    @ViewBuilder
    private var gapLabel: some View {
        let count = recording.storedPacketGapCount ?? 0
        count > 0
            ? Text("\(count) gaps").foregroundStyle(.secondary)
            : nil
    }
}

// MARK: - Date Formatting

private let sectionDateFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateFormat = "M/d (EEE)"
    formatter.locale = Locale(identifier: "ja_JP")
    return formatter
}()

private func formatSectionDate(_ date: Date) -> String {
    Calendar.current.isDateInToday(date) ? "Today"
        : Calendar.current.isDateInYesterday(date) ? "Yesterday"
        : sectionDateFormatter.string(from: date)
}

#Preview {
    RecordingsListView(
        coordinator: CaptureCoordinator(),
        syncService: RecordingSyncService()
    )
}
