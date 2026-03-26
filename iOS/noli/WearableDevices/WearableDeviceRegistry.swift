//
//  WearableDeviceRegistry.swift
//  PALApp
//
//  Created by Eric Bariaux on 03/07/2024.
//

import CoreBluetooth
import Foundation

// NOTE: unit tests needed

final class WearableDeviceRegistry: @unchecked Sendable {
    static let shared = WearableDeviceRegistry()

    private let lock = NSLock()
    private var wearableRegistry: [WearableDevice.Type] = []
    private var storedScanServices: [CBUUID] = []

    private init() {}

    func registerDevice(wearable: WearableDevice.Type) {
        lock.lock()
        defer { lock.unlock() }
        if !storedScanServices.contains(wearable.deviceConfiguration.scanServiceUUID) {
            wearableRegistry.append(wearable)
            storedScanServices.append(wearable.deviceConfiguration.scanServiceUUID)
        }
        // NOTE: return error if service with same scan UUID already registered
    }

    var scanServices: [CBUUID] {
        lock.lock()
        defer { lock.unlock() }
        return storedScanServices
    }

    func deviceTypeForService(uuid serviceUUID: CBUUID) -> WearableDevice.Type? {
        lock.lock()
        defer { lock.unlock() }
        return wearableRegistry.first(where: { $0.deviceConfiguration.scanServiceUUID == serviceUUID })
    }

    func deviceTypeForReference(_ reference: WearableDevice.DeviceReference) -> WearableDevice.Type? {
        lock.lock()
        defer { lock.unlock() }
        return wearableRegistry.first(where: { $0.deviceConfiguration.reference == reference })
    }
}
