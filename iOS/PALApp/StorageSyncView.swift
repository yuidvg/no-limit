//
//  StorageSyncView.swift
//  PALApp
//
//  Debug UI for SD card sync — shows storage info and start/stop controls.
//

import SwiftUI

/// Wrapper that observes Friend via @ObservedObject so storageAvailable
/// changes trigger re-render. ContentView holds Friend as @State (reference),
/// which doesn't observe property changes — this intermediary solves that.
struct StorageSyncSection: View {
    @ObservedObject var friend: Friend
    @ObservedObject var syncManager: StorageSyncManager
    let bleManager: BLEManager

    var body: some View {
        friend.storageAvailable
            ? AnyView(StorageSyncView(friend: friend, syncManager: syncManager, bleManager: bleManager))
            : AnyView(EmptyView())
    }
}

struct StorageSyncView: View {
    @ObservedObject var friend: Friend
    @ObservedObject var syncManager: StorageSyncManager
    let bleManager: BLEManager

    var body: some View {
        VStack(spacing: 8) {
            // Storage info
            HStack {
                Image(systemName: "sdcard")
                let unsyncedBytes = friend.storageTotalBytes > friend.storageOffset
                    ? friend.storageTotalBytes - friend.storageOffset : 0
                Text("\(formatBytes(unsyncedBytes)) unsynced")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            // Sync controls
            syncManager.state == .syncing
                ? AnyView(syncingView)
                : syncManager.state == .completed
                    ? AnyView(completedView)
                    : AnyView(startButton)
        }
        .padding(.vertical, 8)
    }

    private var startButton: some View {
        Button {
            guard let codec = friend.codec else { return }
            syncManager.startSync(
                bleManager: bleManager,
                totalBytes: friend.storageTotalBytes,
                offset: friend.storageOffset,
                codecType: codec
            )
        } label: {
            Label("Sync SD Card", systemImage: "arrow.down.circle")
        }
        .buttonStyle(.borderedProminent)
        .tint(.orange)
    }

    private var syncingView: some View {
        VStack(spacing: 4) {
            ProgressView(value: syncManager.progress.fractionComplete)
            HStack {
                Text("\(formatBytes(syncManager.progress.receivedBytes)) / \(formatBytes(syncManager.progress.totalBytes))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(syncManager.progress.frameCount) frames")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Button("Stop Sync") {
                syncManager.stopSync()
            }
            .font(.caption)
            .tint(.red)
        }
    }

    private var completedView: some View {
        HStack {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
            Text("Sync complete: \(syncManager.progress.frameCount) frames")
                .font(.caption)
        }
    }

    private func formatBytes(_ bytes: UInt32) -> String {
        bytes >= 1_048_576
            ? String(format: "%.1f MB", Double(bytes) / 1_048_576.0)
            : bytes >= 1024
                ? String(format: "%.0f KB", Double(bytes) / 1024.0)
                : "\(bytes) B"
    }
}
