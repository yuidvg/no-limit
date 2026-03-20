//
//  StorageSyncView.swift
//  PALApp
//
//  SD card sync UI — storage info display and sync controls.
//

import SwiftUI

/// Observes Friend's @Published storageAvailable to gate visibility.
/// ContentView holds Friend as @State (reference-only, no property observation)
/// — this intermediary provides the @ObservedObject bridge.
struct StorageSyncSection: View {
    @ObservedObject var friend: Friend
    @ObservedObject var syncManager: StorageSyncManager
    let bleManager: BLEManager

    var body: some View {
        if friend.storageAvailable {
            StorageSyncView(friend: friend, syncManager: syncManager, bleManager: bleManager)
        }
    }
}

struct StorageSyncView: View {
    @ObservedObject var friend: Friend
    @ObservedObject var syncManager: StorageSyncManager
    let bleManager: BLEManager

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Image(systemName: "sdcard")
                Text("\(formatBytes(unsyncedBytes)) unsynced")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            syncControls
        }
        .padding(.vertical, 8)
    }

    private var unsyncedBytes: UInt32 {
        friend.storageTotalBytes > friend.storageOffset
            ? friend.storageTotalBytes - friend.storageOffset : 0
    }

    @ViewBuilder
    private var syncControls: some View {
        switch syncManager.state {
        case .syncing:
            syncingView
        case .completed:
            completedView
        default:
            startButton
        }
    }

    private var startButton: some View {
        Button {
            guard let codec = friend.codec else { return }
            syncManager.startSync(
                bleManager: bleManager,
                characteristicUUID: Friend.storageDataCharacteristicUUID,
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
}

// MARK: - Pure formatting

private let formatBytes: (UInt32) -> String = { bytes in
    bytes >= 1_048_576
        ? String(format: "%.1f MB", Double(bytes) / 1_048_576.0)
        : bytes >= 1024
            ? String(format: "%.0f KB", Double(bytes) / 1024.0)
            : "\(bytes) B"
}
