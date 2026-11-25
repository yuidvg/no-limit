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

    @StateObject var coordinator = CaptureCoordinator()
    @StateObject var storageSyncManager = StorageSyncManager()
    @StateObject var recordingSyncService = RecordingSyncService()
    @StateObject var transcriptionService = TranscriptionService()
    @StateObject var bleManager = BLEManager(deviceRegistry: WearableDeviceRegistry.shared)

    @State var selectedDevice: UserDevice?
    @State var wearable: WearableDevice?

    @Query var devices: [UserDevice]
    @State var isSelectingDevice = false

    var body: some View {
        TabView {
            // MARK: - Status Tab
            NavigationStack {
                StatusTab(
                    selectedDevice: selectedDevice,
                    wearable: wearable,
                    bleManager: bleManager,
                    coordinator: coordinator,
                    storageSyncManager: storageSyncManager,
                    devices: devices,
                    onPickDevice: { isSelectingDevice = true }
                )
                .navigationTitle("Status")
            }
            .tabItem { Label("Status", systemImage: "antenna.radiowaves.left.and.right") }

            // MARK: - Recordings Tab
            NavigationStack {
                RecordingsListView(
                    coordinator: coordinator,
                    syncService: recordingSyncService
                )
                .navigationTitle("Recordings")
            }
            .tabItem { Label("Recordings", systemImage: "list.bullet") }

            // MARK: - Transcription Tab
            NavigationStack {
                TranscriptionTimelineView(transcriptionService: transcriptionService)
                    .navigationTitle("Transcription")
            }
            .tabItem { Label("Transcription", systemImage: "text.quote") }

            // MARK: - Settings Tab
            NavigationStack {
                SettingsTab(
                    bleManager: bleManager,
                    coordinator: coordinator,
                    onServerURLChanged: { configureServerURL() }
                )
                .navigationTitle("Settings")
            }
            .tabItem { Label("Settings", systemImage: "gear") }
        }
        .sheet(isPresented: $isSelectingDevice) {
            DevicePickerSheet(
                devices: devices,
                selectedDevice: selectedDevice,
                modelContext: modelContext,
                onSelect: { device in
                    (try? getOrCreateConfiguration(modelContext: modelContext))
                        .map { $0.selectedDevice = device }
                    checkSelectedDeviceFromConfiguration()
                    isSelectingDevice = false
                }
            )
        }
        .onChange(of: bleManager.status) {
            switch bleManager.status {
            case .linked:
                bleManager.connectedDevice.map { device in
                    wearable = device
                    coordinator.handleReconnect(device: device)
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
            coordinator.handleDisconnect(modelContext: modelContext)
            storageSyncManager.handleDisconnect()
        }
        .onReceive(Timer.publish(every: RecordingSyncService.syncInterval, on: .main, in: .common).autoconnect()) { _ in
            recordingSyncService.tick()
        }
        .onChange(of: scenePhase) {
            log.info("[App] scenePhase → \(String(describing: scenePhase))")
            FileLogger.shared.log("scenePhase → \(scenePhase)", category: "App")
            if scenePhase == .active {
                transcriptionService.resume()
            } else if scenePhase == .background {
                transcriptionService.pause()
            }
        }
        .onAppear {
            coordinator.bleManager = bleManager
            recordingSyncService.modelContainer = modelContext.container
            coordinator.ensureSession()
            coordinator.observeAudioInterruptions(AudioSessionManager.shared)
            storageSyncManager.observationProvider = coordinator
            let ctx = modelContext
            let sync = recordingSyncService
            let insertRecording: (String, TimeInterval) -> Void = { filename, duration in
                let recording = Recording(filename: filename)
                recording.storedDuration = duration
                ctx.insert(recording)
                sync.tick()
            }
            storageSyncManager.onSegmentCompleted = insertRecording
            coordinator.onStreamSegmentSaved = insertRecording
            configureServerURL()
            checkSelectedDeviceFromConfiguration()
            _ = coordinator.activeSessionID.map { transcriptionService.startPolling(sessionID: $0) }
        }
        .onChange(of: coordinator.activeSessionID) { _, newID in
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

// MARK: - Status Tab

private struct StatusTab: View {
    let selectedDevice: UserDevice?
    let wearable: WearableDevice?
    @ObservedObject var bleManager: BLEManager
    @ObservedObject var coordinator: CaptureCoordinator
    @ObservedObject var storageSyncManager: StorageSyncManager
    let devices: [UserDevice]
    let onPickDevice: () -> Void

    var body: some View {
        VStack {
            if let selectedDevice {
                DeviceStatusHeader(
                    device: selectedDevice,
                    wearable: wearable,
                    bleManager: bleManager,
                    showDevicePicker: devices.count > 1,
                    onPickDevice: onPickDevice
                )
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("No device selected")
                        .font(.headline)
                    Text("Go to Settings to add a device")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 40)
            }
            if selectedDevice != nil, wearable != nil {
                CaptureStatusView(coordinator: coordinator)
            }
            if let friend = wearable as? Friend {
                StorageSyncSection(
                    friend: friend,
                    syncManager: storageSyncManager,
                    bleManager: bleManager
                )
            }
            Spacer()
            HStack {
                ConnectionIndicator(status: bleManager.status)
                Spacer()
            }
            .padding(.horizontal)
        }
        .padding(10)
    }
}

// MARK: - Settings Tab

private struct SettingsTab: View {
    @ObservedObject var bleManager: BLEManager
    @ObservedObject var coordinator: CaptureCoordinator
    let onServerURLChanged: () -> Void

    @State private var settingScreens: [SettingScreen] = []
    @State private var selectedDevice: UserDevice?
    @State private var editedDevice: UserDevice?
    @State private var serverName = ""

    @Environment(\.modelContext) var modelContext
    @Query var devices: [UserDevice]

    var body: some View {
        List {
            Section("Wearable devices") {
                ForEach(devices) { device in
                    HStack {
                        Text(device.name)
                        Spacer()
                        Button {
                            editedDevice = device
                            settingScreens = [.editDevice]
                        } label: {
                            Image(systemName: "info")
                        }
                    }
                }
                .onDelete(perform: deleteDevice)
                Button("Add", action: addDevice)
            }

            Section("Server") {
                TextField("Server URL", text: $serverName)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .onChange(of: serverName) {
                        (try? getOrCreateConfiguration(modelContext: modelContext))
                            .map { $0.serverName = serverName }
                        onServerURLChanged()
                    }
            }

            Section("Database") {
                Button("Sync DB") {
                    coordinator.syncDatabase(modelContext: modelContext)
                }
                Button("List recordings") {
                    coordinator.listRecordings(modelContext: modelContext)
                }
            }
        }
        .navigationDestination(for: SettingScreen.self) { screen in
            switch screen {
            case .addDevice:
                WearableDeviceSelectionView(selectedDevice: $selectedDevice)
            case .editDevice:
                EditUserDeviceView(userDevice: $editedDevice)
            }
        }
        .onChange(of: selectedDevice) {
            selectedDevice.map { device in
                modelContext.insert(device)
                self.selectedDevice = nil
                (try? getOrCreateConfiguration(modelContext: modelContext)).map { config in
                    config.selectedDevice = config.selectedDevice ?? device
                }
            }
        }
        .task {
            let name = (try? getOrCreateConfiguration(modelContext: modelContext))?.serverName
            serverName = name ?? ""
        }
    }

    enum SettingScreen: Hashable {
        case addDevice
        case editDevice
    }

    private func addDevice() {
        settingScreens = [.addDevice]
    }

    private func deleteDevice(_ indexSet: IndexSet) {
        indexSet.forEach { index in
            let device = devices[index]
            modelContext.delete(device)
            (try? getOrCreateConfiguration(modelContext: modelContext)).map { config in
                if config.selectedDevice == device {
                    bleManager.disconnect()
                    config.selectedDevice = devices.first { $0 != device }
                }
            }
        }
    }
}

// MARK: - Device Picker Sheet

private struct DevicePickerSheet: View {
    let devices: [UserDevice]
    let selectedDevice: UserDevice?
    let modelContext: ModelContext
    let onSelect: (UserDevice) -> Void

    var body: some View {
        List {
            ForEach(devices) { device in
                Button {
                    onSelect(device)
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
}

#Preview {
    ContentView()
}
