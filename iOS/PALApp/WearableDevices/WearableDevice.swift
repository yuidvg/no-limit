//
//  WearableDevice.swift
//  PALApp
//
//  Created by Eric Bariaux on 27/04/2024.
//

import Foundation
import CoreBluetooth

class WearableDevice: ObservableObject {

    typealias DeviceReference = String

    let name: String
    let bleManager: BLEManager
    let id = UUID()
    @Published var status = WearableDeviceStatus.error(message: "Not initialized")

    required init(bleManager: BLEManager, name: String) {
        self.bleManager = bleManager
        self.name = name
    }
    
    class var deviceConfiguration: WearableDeviceConfiguration {
        return WearableDeviceConfiguration(reference: "Abstract", scanServiceUUID: CBUUID(), notifyCharacteristicsUUIDs: [])
    }

}

struct WearableDeviceConfiguration {
    /// Name of the device itself (not the individual instance)
    let reference: WearableDevice.DeviceReference

    /// UUID of service that identifies the device when scanning for BLE peripherals
    let scanServiceUUID: CBUUID

    /// UUID of characterstics for which it wants a notification (from the start)
    let notifyCharacteristicsUUIDs: [CBUUID]
}

enum WearableDeviceStatus {
    case ready
    case error(message: String)
}

protocol BatteryInformation {
    
    var batteryLevel: UInt8 { get }

}

protocol AudioRecordingDevice {

    var isRecording: Bool { get }
    
    func start(recording: Recording)

    func stopRecording()

}

struct AudioPacket {
    let packetNumber: UInt16
    let packetData: Data

    init(packetNumber: UInt16, packetData: Data = Data()) {
        self.packetNumber = packetNumber
        self.packetData = packetData
    }

    func appending(data: Data) -> AudioPacket {
        AudioPacket(packetNumber: packetNumber, packetData: packetData + data)
    }
}
