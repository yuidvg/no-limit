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
    var deviceIdentifier: UUID
    var deviceType: UserDeviceType

    var id: UUID {
        deviceIdentifier
    }
}

@Observable
class BLEScanner: NSObject {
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

extension BLEScanner: CBCentralManagerDelegate {

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            manager.scanForPeripherals(withServices: deviceRegistry.scanServices)
            status = .scanning
        } else {
            status = .off
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {

        print(
            "Discovered \(peripheral.identifier)"
            + " - \(String(describing: peripheral.name))"
        )
        print("Adv data: \(advertisementData)")
        let advertisedName =
            advertisementData[CBAdvertisementDataLocalNameKey] as? String
        // REVIEW: CBAdvertisementDataLocalNameKey may not work / may not be required.
        // didDiscover can fire twice: first without a name, then with one.
        // We should update the list when the name arrives later.

        if let servicesId =
            advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [Any] {
            for serviceId in servicesId {
                if let serviceId = serviceId as? CBUUID {
                    if let deviceType = deviceRegistry
                        .deviceTypeForService(uuid: serviceId) {
                        if discoveredPeripheralsMap[peripheral.identifier] == nil {
                            discoveredPeripheralsMap[peripheral.identifier] = peripheral
                            let name = peripheral.name
                                ?? advertisedName
                                ?? peripheral.identifier.uuidString
                            let reference = deviceType
                                .deviceConfiguration.reference
                            discoveredDevicesMap[peripheral.identifier] =
                                DiscoveredDevice(
                                    name: name,
                                    deviceIdentifier: peripheral.identifier,
                                    deviceType: .wearable(reference)
                                )
                        }
                    }
                }
            }
        }
    }
}
