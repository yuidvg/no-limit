//
//  StorageSyncView.swift
//  noli
//
//  SD card sync status — modeless, auto-sync on connect.
//  No manual trigger needed. Shows progress when syncing.
//

import SwiftUI

struct StorageSyncSection: View {
    @ObservedObject var friend: Friend
    @ObservedObject var syncManager: StorageSyncManager
    let bleManager: BLEManager

    var body: some View {
        StorageSyncView(
            storageInfo: friend.storageInfo ?? StorageInfo(totalBytes: 0, offset: 0, timerStart: nil),
            syncManager: syncManager
        )
    }
}

struct StorageSyncView: View {
    let storageInfo: StorageInfo
    @ObservedObject var syncManager: StorageSyncManager

    var body: some View {
        VStack(spacing: 6) {
            storageStatus
            syncStatus
        }
        .padding(.vertical, 4)
    }

    private var storageStatus: some View {
        HStack(spacing: 6) {
            Image(systemName: "sdcard")
                .foregroundStyle(.secondary)
                .font(.caption)
            Text(formatBytes(storageInfo.totalBytes))
                .font(.caption.monospacedDigit())
            if storageInfo.hasUnsyncedData {
                Text("(\(formatBytes(storageInfo.unsyncedBytes)) unsynced)")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            } else {
                Text("(synced)")
                    .font(.caption2)
                    .foregroundStyle(.green)
            }
        }
    }

    @ViewBuilder
    private var syncStatus: some View {
        switch syncManager.state {
        case .syncing:
            VStack(spacing: 4) {
                ProgressView(value: syncManager.progress.fractionComplete)
                HStack {
                    let recv = formatBytes(syncManager.progress.receivedBytes)
                    let total = formatBytes(syncManager.progress.totalBytes)
                    Text("\(recv) / \(total)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(syncManager.progress.frameCount) frames")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        case .completed:
            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.caption)
                Text("Synced \(syncManager.progress.frameCount) frames")
                    .font(.caption2)
            }
        default:
            EmptyView()
        }
    }
}

private func formatBytes(_ bytes: UInt32) -> String {
    bytes >= 1_048_576
        ? String(format: "%.1f MB", Double(bytes) / 1_048_576.0)
        : bytes >= 1024
            ? String(format: "%.0f KB", Double(bytes) / 1024.0)
            : "\(bytes) B"
}
