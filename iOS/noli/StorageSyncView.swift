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
        StorageSyncView(
            friend: friend,
            storageInfo: friend.storageInfo ?? StorageInfo(totalBytes: 0, offset: 0, timerStart: nil),
            syncManager: syncManager,
            bleManager: bleManager
        )
    }
}

struct StorageSyncView: View {
    @ObservedObject var friend: Friend
    let storageInfo: StorageInfo
    @ObservedObject var syncManager: StorageSyncManager
    let bleManager: BLEManager

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "sdcard")
                    .foregroundStyle(.secondary)
                Text(formatBytes(storageInfo.totalBytes))
                    .font(.caption.monospacedDigit())
                if storageInfo.hasUnsyncedData {
                    Text("(\(formatBytes(storageInfo.unsyncedBytes)) unsynced)")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                } else {
                    Text("(all synced)")
                        .font(.caption2)
                        .foregroundStyle(.green)
                }
            }
            syncControls
        }
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var syncControls: some View {
        switch syncManager.state {
        case .syncing:
            syncingView
        case .completed:
            completedView
        default:
            if storageInfo.hasUnsyncedData {
                startButton
            } else {
                allSyncedView
            }
        }
    }

    private var allSyncedView: some View {
        VStack(spacing: 6) {
            if storageInfo.totalBytes > 0 {
                deleteButton
            }
        }
    }

    private var startButton: some View {
        Button {
            guard let codec = friend.codec else { return }
            syncManager.startSync(
                bleManager: bleManager,
                characteristicUUID: Friend.storageDataCharacteristicUUID,
                totalBytes: storageInfo.totalBytes,
                offset: storageInfo.offset,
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
                Text([
                    formatBytes(syncManager.progress.receivedBytes),
                    formatBytes(syncManager.progress.totalBytes)
                ].joined(separator: " / "))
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
        VStack(spacing: 6) {
            HStack {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text("Sync complete: \(syncManager.progress.frameCount) frames")
                    .font(.caption)
            }
            deleteButton
        }
    }

    private var deleteButton: some View {
        Button(role: .destructive) {
            syncManager.deleteStorage(friend: friend, bleManager: bleManager)
        } label: {
            Label("Clear SD Card", systemImage: "trash")
                .font(.caption)
        }
        .buttonStyle(.bordered)
    }
}

// MARK: - Pure formatting

private func formatBytes(_ bytes: UInt32) -> String {
    bytes >= 1_048_576
        ? String(format: "%.1f MB", Double(bytes) / 1_048_576.0)
        : bytes >= 1024
            ? String(format: "%.0f KB", Double(bytes) / 1024.0)
            : "\(bytes) B"
}
