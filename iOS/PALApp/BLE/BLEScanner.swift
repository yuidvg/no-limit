//
//  BLEScanner.swift
//  PALApp
//
//  Created by Eric Bariaux on 04/07/2024.
//

import CoreBluetooth
import Foundation


struct DiscoveredDevice: Identifiable, Hashable {
    var name: String
    let deviceIdentifier: UUID
    let deviceType: UserDeviceType

    var id: UUID { deviceIdentifier }
}

@Observable
class BLEScanner : NSObject {
    init(deviceRegistry: WearableDeviceRegistry) {
        self.deviceRegistry = deviceRegistry
        super.init()
        manager = CBCentralManager(delegate: self, queue: nil)
    }
    
    var status: BLEStatus = .off
    
    private var deviceRegistry: WearableDeviceRegistry

    private var manager: CBCentralManager!

    private var peripheral: CBPeripheral?

    var discoveredPeripheralsMap: [UUID: CBPeripheral] = [:]
    
    var discoveredDevicesMap: [UUID: DiscoveredDevice] = [:]
    var discoveredDevices: [DiscoveredDevice] {
        discoveredDevicesMap.values.sorted { $0.name < $1.name }
    }
    
    func stopScanning() {
        manager.stopScan()
        status = .off
    }
}

extension BLEScanner : CBCentralManagerDelegate {
    
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let _ = central.state == .poweredOn ? manager.scanForPeripherals(withServices: deviceRegistry.scanServices) : ()
        status = central.state == .poweredOn ? .scanning : .off
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String : Any], rssi RSSI: NSNumber) {
        let advertisedName = advertisementData[CBAdvertisementDataLocalNameKey] as? String

        // TODO: handle duplicate didDiscover with updated name
        let serviceUUIDs = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []

        let matchedDevice = serviceUUIDs
            .compactMap { deviceRegistry.deviceTypeForService(uuid: $0) }
            .first

        guard let matchedDevice, discoveredPeripheralsMap[peripheral.identifier] == nil else { return }

        discoveredPeripheralsMap[peripheral.identifier] = peripheral
        discoveredDevicesMap[peripheral.identifier] = DiscoveredDevice(
            name: peripheral.name ?? advertisedName ?? peripheral.identifier.uuidString,
            deviceIdentifier: peripheral.identifier,
            deviceType: .wearable(matchedDevice.deviceConfiguration.reference)
        )
    }

}
