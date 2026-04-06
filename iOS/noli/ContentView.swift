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
    @StateObject var recordingSyncService = RecordingSyncService()
    @StateObject var transcriptionService = TranscriptionService()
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

                if let selectedDevice {
                    DeviceStatusHeader(
                        device: selectedDevice,
                        wearable: wearable,
                        bleManager: bleManager,
                        showDevicePicker: devices.count > 1,
                        onPickDevice: { isSelectingDevice = true }
                    )
                } else {
                    Text("No recording device selected")
                    Text("Go to Settings to select one")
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
                // Live transcription timeline
                if recordingManager.isSessionActive {
                    TranscriptionTimelineView(transcriptionService: transcriptionService)
                        .frame(maxHeight: 240)
                }
                Spacer()
                RecordingsListView(recordingManager: recordingManager, syncService: recordingSyncService)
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
                    ConnectionIndicator(status: bleManager.status)
                }
                #endif
            }
        }
        .padding(10)
        .sheet(isPresented: $isShowingSettings, onDismiss: {
            checkSelectedDeviceFromConfiguration()
            configureServerURL()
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
            scenePhase == .active
                ? { recordingSyncService.resume(); transcriptionService.resume() }()
                : scenePhase == .background
                    ? { recordingSyncService.pause(); transcriptionService.pause() }()
                    : ()
        }
        .onAppear {
            recordingManager.bleManager = bleManager
            recordingSyncService.modelContainer = modelContext.container
            recordingManager.ensureSession()
            recordingManager.observeAudioInterruptions(AudioSessionManager.shared)
            storageSyncManager.observationProvider = recordingManager
            configureServerURL()
            checkSelectedDeviceFromConfiguration()
            _ = recordingManager.activeSessionID.map { transcriptionService.startPolling(sessionID: $0) }
        }
        .onChange(of: recordingManager.activeSessionID) { _, newID in
            newID.map { transcriptionService.startPolling(sessionID: $0) }
                ?? transcriptionService.stopPolling()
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

    private func configureServerURL() {
        let serverName = (try? getOrCreateConfiguration(modelContext: modelContext))?.serverName
        let url = serverName.flatMap(URL.init(string:))
        print("[configureServerURL] serverName=\(serverName ?? "nil") url=\(url?.absoluteString ?? "nil")")
        recordingSyncService.serverBaseURL = url
        transcriptionService.serverBaseURL = url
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
