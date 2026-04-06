//
//  RecordingsListView.swift
//  PALApp
//
//  Created by Eric Bariaux on 05/05/2024.
//

import SwiftData
import SwiftUI

struct RecordingsListView: View {
    @ObservedObject var recordingManager: RecordingManager
    @ObservedObject var syncService: RecordingSyncService

    @Query(sort: \Recording.timestamp) var recordings: [Recording]
    @Environment(\.modelContext) var modelContext

    var body: some View {
        List {
            ForEach(recordings) { recording in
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
            .onDelete(perform: removeRecordings)
        }
        .navigationDestination(for: Recording.self) { recording in
            RecordingView(recording: recording)
        }
    }

    func removeRecordings(_ indexSet: IndexSet) {
        for index in indexSet {
            let recording = recordings[index]
            recordingManager.removeRecording(modelContext: modelContext, recording: recording)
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

#Preview {
    RecordingsListView(
        recordingManager: RecordingManager(),
        syncService: RecordingSyncService()
    )
}
