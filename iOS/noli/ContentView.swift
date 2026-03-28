//
//  ContentView.swift
//  PALApp
//
//  Created by Eric Bariaux on 27/04/2024.
//

import os
import SwiftData
import SwiftUI

private let log = Logger(subsystem: "com.pluralreality.omi", category: "App")

struct ContentView: View {
    @Environment(\.modelContext) var modelContext
    @Environment(\.scenePhase) var scenePhase

    @StateObject var recordingManager = RecordingManager()
    @StateObject var storageSyncManager = StorageSyncManager()
    @StateObject var bleManager = BLEManager(deviceRegistry: WearableDeviceRegistry.shared)

    @State var selectedDevice: UserDevice?
    @State var wearable: WearableDevice?

    @State var isShowingSettings = false

    @Query var devices: [UserDevice]
    @State var isSelectingDevice = false

    var body: some View {
        NavigationStack {
            VStack {

                // NOTE: have this in a private view
                // NOTE: have row more stable, format / icon locations should be
                // identical irrelevant of state, going a bit all over the place

                if selectedDevice != nil {
                    HStack {
                        Text(selectedDevice!.name)
                            .font(.title3)
                            .padding(.trailing, 20)
                        if let wearable {
                            WearableDeviceHeaderView(wearable: wearable)
                        } else {
                            if bleManager.status == .connecting {
                                ProgressView()
                                    .padding(.trailing, 30)
                                Button {
                                    bleManager.stopConnecting()
                                } label: {
                                    Image(systemName: "stop.circle")
                                }
                            } else {
                                ZStack {
                                    ProgressView().hidden()
                                    Image(systemName: "wifi.slash")
                                }
                                .padding(.trailing, 30)
                                Button {
                                    bleManager.reconnect(to: selectedDevice!.deviceIdentifier)
                                } label: {
                                    Image(systemName: "arrow.clockwise")
                                }
                            }
                        }
                        if devices.count > 1 {
                            Button {
                                isSelectingDevice = true
                            } label: {
                                Image(systemName: "chevron.forward")
                            }
                        }
                    }
                } else {
                    Text("No recording device selected")
                    Text("Go to Settings to select one")
                    // NOTE: should have link here to go to add device directly
                }
                if selectedDevice != nil, wearable != nil {
                    CaptureStatusView(recordingManager: recordingManager)
                }
                // SD Card Sync UI
                if let friend = wearable as? Friend {
                    StorageSyncSection(
                        friend: friend,
                        syncManager: storageSyncManager,
                        bleManager: bleManager
                    )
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
                    Text(String(describing: bleManager.status)) // NOTE: remove, only for debug
                }
                #endif
            }
        }
        .padding(10)
        .sheet(isPresented: $isShowingSettings, onDismiss: {
            checkSelectedDeviceFromConfiguration()
        }, content: {
            SettingsView(bleManager: bleManager, isShowingSettings: $isShowingSettings)
        })
        .sheet(isPresented: $isSelectingDevice) {
            List {
                ForEach(devices) { device in
                    Button {
                        do {
                            let configuration = try getOrCreateConfiguration(modelContext: modelContext)
                            configuration.selectedDevice = device
                            checkSelectedDeviceFromConfiguration()
                        } catch {
                            print(error.localizedDescription)
                        }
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
                    recordingManager.handleReconnect(device: device)
                    (device as? Friend).map { friend in
                        storageSyncManager.handleReconnect(friend: friend, bleManager: bleManager)
                    }
                }
            case .active:
                checkSelectedDeviceFromConfiguration()
            default:
                break
            }
        }
        .onReceive(bleManager.disconnected) {
            recordingManager.handleDisconnect(modelContext: modelContext)
            storageSyncManager.handleDisconnect()
        }
        .onChange(of: scenePhase) {
            log.info("[App] scenePhase → \(String(describing: scenePhase))")
            FileLogger.shared.log("scenePhase → \(scenePhase)", category: "App")
        }
        .onAppear {
            recordingManager.bleManager = bleManager
            recordingManager.ensureSession()
            recordingManager.observeAudioInterruptions(AudioSessionManager.shared)
            storageSyncManager.observationProvider = recordingManager
            checkSelectedDeviceFromConfiguration()
        }
    }

    private func checkSelectedDeviceFromConfiguration() {
        do {
            let configuration = try getOrCreateConfiguration(modelContext: modelContext)
            if let newDevice = configuration.selectedDevice {
                if let oldDevice = selectedDevice {
                    if newDevice != oldDevice {
                        disconnect()
                        selectDevice(newDevice)
                    }
                } else {
                    selectDevice(newDevice)
                }
            } else {
                selectedDevice = nil
                disconnect()
            }
        } catch {
            print(error.localizedDescription)
        }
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
