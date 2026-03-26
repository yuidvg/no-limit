//
//  NoliApp.swift
//  noli
//
//  Created by Eric Bariaux on 27/04/2024.
//

import SwiftData
import SwiftUI

@main
struct NoliApp: App {

    init() {
        WearableDeviceRegistry.shared.registerDevice(wearable: Friend.self)
        WearableDeviceRegistry.shared.registerDevice(wearable: PAL.self)

        // Layer 1: Keep app alive in background via silent audio playback
        AudioSessionManager.shared.activate()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .modelContainer(for: [Configuration.self, Recording.self, UserDevice.self])
        #if os(macOS)
        Settings {
            SettingsView(
                bleManager: BLEManager(deviceRegistry: WearableDeviceRegistry.shared),
                isShowingSettings: .constant(true)
            )
        }
        .modelContainer(for: [Configuration.self, Recording.self, UserDevice.self])
        #endif
    }
}
