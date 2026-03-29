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

    var name: String
    var bleManager: BLEManager
    var id = UUID()
    @Published var status = WearableDeviceStatus.error(message: "Not initialized")

    required init(bleManager: BLEManager, name: String) {
        self.bleManager = bleManager
        self.name = name
    }

    class var deviceConfiguration: WearableDeviceConfiguration {
        return WearableDeviceConfiguration(
            reference: "Abstract",
            scanServiceUUID: CBUUID(),
            serviceUUIDs: [],
            notifyCharacteristicsUUIDs: []
        )
    }

}

struct WearableDeviceConfiguration {
    /// Name of the device itself (not the individual instance)
    let reference: WearableDevice.DeviceReference

    /// UUID of service that identifies the device when scanning for BLE peripherals
    let scanServiceUUID: CBUUID

    /// All service UUIDs the device requires — used for filtered discovery on reconnect.
    /// Filtered discovery avoids the heavy GATT traffic of discovering every service
    /// (Generic Access, Device Info, DFU, etc.) which can trigger connection timeouts.
    let serviceUUIDs: [CBUUID]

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

struct AudioPacket: Sendable {
    var packetData = Data()
    let packetNumber: UInt16

    mutating func append(data: Data) {
        packetData.append(data)
    }
}
