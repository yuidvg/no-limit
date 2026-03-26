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

    @Query(sort: \Recording.timestamp) var recordings: [Recording]
    @Environment(\.modelContext) var modelContext

    var body: some View {
        List {
            ForEach(recordings) { recording in
                NavigationLink(value: recording) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(recording.name)
                        RecordingListSubtitle(recording: recording)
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
    RecordingsListView(recordingManager: RecordingManager())
}
