//
//  WearableDeviceRegistry.swift
//  PALApp
//
//  Created by Eric Bariaux on 03/07/2024.
//

import CoreBluetooth
import Foundation

// TODO: unit tests

class WearableDeviceRegistry {
    static let shared = WearableDeviceRegistry()
    
    private init() { }
    
    private var wearableRegistry: [WearableDevice.Type] = []
    private(set) var scanServices: [CBUUID] = []

    func registerDevice(wearable: WearableDevice.Type) {
        guard !scanServices.contains(wearable.deviceConfiguration.scanServiceUUID) else { return }
        wearableRegistry.append(wearable)
        scanServices.append(wearable.deviceConfiguration.scanServiceUUID)
    }

    func deviceTypeForService(uuid serviceUUID: CBUUID) -> WearableDevice.Type? {
        wearableRegistry.first { $0.deviceConfiguration.scanServiceUUID == serviceUUID }
    }

    func deviceTypeForReference(_ reference: WearableDevice.DeviceReference) -> WearableDevice.Type? {
        wearableRegistry.first { $0.deviceConfiguration.reference == reference }
    }
    
}
