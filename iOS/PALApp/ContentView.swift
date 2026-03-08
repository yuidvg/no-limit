//
//  ContentView.swift
//  PALApp
//
//  Created by Eric Bariaux on 27/04/2024.
//

import SwiftData
import SwiftUI
import os

struct ContentView: View {
    private let log = Logger(subsystem: "be.nelcea.PALApp", category: "ContentView")

    @Environment(\.modelContext) var modelContext

    @StateObject var recordingManager = RecordingManager()
    @StateObject var bleManager = BLEManager(deviceRegistry: WearableDeviceRegistry.shared)

    @State var selectedDevice: UserDevice?
    @State var wearable: WearableDevice?

    @State var isShowingSettings = false

    @Query var devices: [UserDevice]
    @State var isSelectingDevice = false

    var body: some View {
        NavigationStack {
            VStack {

                // TODO: have this in a private view
                // TODO: have row more stable, format / icon locations should be identical irrelevant of state, going a bit all over the place

                if let selectedDevice {
                    HStack {
                        Text(selectedDevice.name)
                            .font(.title3)
                            .padding(.trailing, 20)
                        if let wearable {
                            WearableDeviceHeaderView(wearable: wearable)
                        } else {
                            deviceStatusView
                        }
                        if devices.count > 1 {
                            Button() {
                                isSelectingDevice = true
                            } label: {
                                Image(systemName: "chevron.forward")
                            }
                        }
                    }
                } else {
                    Text("No recording device selected")
                    Text("Go to Settings to select one")
                    // TODO: should have link here to go to add device directly
                }
                if selectedDevice != nil, let wearable {
                    RecorderView(bleManager: bleManager, wearable: wearable, recordingManager: recordingManager)
                }
                Spacer()
                RecordingsListView(recordingManager: recordingManager)
            }
            .toolbar {
                #if os(iOS)
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        isShowingSettings.toggle()
                    } label: {
                        Label("Settings", systemImage: "gear")
                    }
                }
                ToolbarItemGroup {
                    Text(String(describing: bleManager.status)) // TODO: remove, only for debug
                }
                #endif
            }
        }
        .padding(10)
        .sheet(isPresented: $isShowingSettings, onDismiss: {
            checkSelectedDeviceFromConfiguration()
        }) {
            SettingsView(bleManager: bleManager, isShowingSettings: $isShowingSettings)
        }
        .sheet(isPresented: $isSelectingDevice) {
            List {
                ForEach(devices) { device in
                    Button() {
                        guard let configuration = try? getOrCreateConfiguration(modelContext: modelContext) else { return }
                        configuration.selectedDevice = device
                        checkSelectedDeviceFromConfiguration()
                        isSelectingDevice = false
                    } label: {
                        HStack {
                            Text(device.name)
                            if device == selectedDevice {
                                Spacer()
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
            .presentationDetents([.medium])
        }
        .onChange(of: bleManager.status) {
            switch bleManager.status {
            case .linked:
                bleManager.connectedDevice.map { device in
                    wearable = device
                    recordingManager.wearable = wearable
                }
            case .disconnected:
                wearable.map { _ in
                    recordingManager.stopRecording(modelContext: modelContext)
                    wearable = nil
                    recordingManager.wearable = nil
                    checkSelectedDeviceFromConfiguration()
                }
            case .on:
                checkSelectedDeviceFromConfiguration()
            default:
                break
            }
        }
        .onAppear() {
            checkSelectedDeviceFromConfiguration()
        }
    }

    @ViewBuilder
    private var deviceStatusView: some View {
        let isConnecting = bleManager.status == .connecting
        ZStack {
            ProgressView()
                .opacity(isConnecting ? 1 : 0)
            Image(systemName: "wifi.slash")
                .opacity(isConnecting ? 0 : 1)
        }
        .padding(.trailing, 30)
        Button() {
            isConnecting
                ? bleManager.stopConnecting()
                : bleManager.reconnect(to: selectedDevice!.deviceIdentifier)
        } label: {
            Image(systemName: isConnecting ? "stop.circle" : "arrow.clockwise")
        }
    }

    private func checkSelectedDeviceFromConfiguration() {
        guard let configuration = try? getOrCreateConfiguration(modelContext: modelContext) else { return }
        guard let newDevice = configuration.selectedDevice else {
            selectedDevice = nil
            disconnect()
            return
        }
        guard newDevice != selectedDevice else { return }
        selectedDevice.map { _ in disconnect() }
        selectDevice(newDevice)
    }

    private func selectDevice(_ newDevice: UserDevice) {
        selectedDevice = newDevice
        bleManager.reconnect(to: newDevice.deviceIdentifier)
    }

    private func disconnect() {
        bleManager.disconnect()
        wearable = nil
    }
}

#Preview {
    ContentView()
}
