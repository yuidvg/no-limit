//
//  DeviceStatusHeader.swift
//  noli
//
//  Device name + connection status row. Layout-stable across all states.
//

import SwiftUI

// MARK: - Device header (stable layout across all connection states)

struct DeviceStatusHeader: View {
    let device: UserDevice
    let wearable: WearableDevice?
    @ObservedObject var bleManager: BLEManager
    let showDevicePicker: Bool
    let onPickDevice: () -> Void

    var body: some View {
        HStack {
            Text(device.name)
                .font(.title3)
                .padding(.trailing, 20)
            connectionContent
            if showDevicePicker {
                Button(action: onPickDevice) {
                    Image(systemName: "chevron.forward")
                }
            }
        }
    }

    @ViewBuilder
    private var connectionContent: some View {
        switch (wearable, bleManager.status) {
        case let (.some(device), _):
            WearableDeviceHeaderView(wearable: device)
        case (nil, .connecting):
            connectingIndicator
        default:
            disconnectedIndicator
        }
    }

    private var connectingIndicator: some View {
        HStack(spacing: 8) {
            ProgressView()
            let attempts = bleManager.reconnectAttempts
            Text(attempts > 0 ? "Connecting (\(attempts))..." : "Connecting...")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button {
                bleManager.stopConnecting()
            } label: {
                Image(systemName: "xmark.circle")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var disconnectedIndicator: some View {
        HStack(spacing: 8) {
            Image(systemName: "wifi.slash")
                .foregroundStyle(.secondary)
            Button {
                bleManager.reconnect(to: device.deviceIdentifier)
            } label: {
                Image(systemName: "arrow.clockwise")
            }
        }
    }
}

// MARK: - Toolbar connection indicator (replaces debug status text)

struct ConnectionIndicator: View {
    let status: BLEStatus

    var body: some View {
        Image(systemName: iconName)
            .foregroundStyle(iconColor)
            .font(.caption)
    }

    private var iconName: String {
        switch status {
        case .off: "antenna.radiowaves.left.and.right.slash"
        case .active: "antenna.radiowaves.left.and.right"
        case .scanning: "antenna.radiowaves.left.and.right"
        case .connecting: "dots.and.line.vertical.and.cursorarrow.rectangle"
        case .connected: "link"
        case .linked: "link.circle.fill"
        }
    }

    private var iconColor: Color {
        switch status {
        case .off: .secondary
        case .active, .scanning: .orange
        case .connecting: .blue
        case .connected: .yellow
        case .linked: .green
        }
    }
}
