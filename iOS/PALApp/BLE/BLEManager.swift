//
//  BLEManager.swift
//  PALApp
//
//  Created by Eric Bariaux on 27/04/2024.
//

import Foundation
import CoreBluetooth
import Combine
import os

enum BLEStatus {
    case off
    case on
    case scanning
    case connecting
    case connected
    case linked
    case disconnected
}

class BLEManager : NSObject, ObservableObject {
    let log = Logger(subsystem: "be.nelcea.PALApp", category: "BLE")

    init(deviceRegistry: WearableDeviceRegistry) {
        self.deviceRegistry = deviceRegistry
    }
    
    @Published var status: BLEStatus = .off
    
    var servicesRegistry: [CBUUID: CBService] = [:]
    var characteristicsRegistry: [CBUUID: CBCharacteristic] = [:]

    let valueChanges = PassthroughSubject<(CBUUID, Data), Error>()
    
    var connectedDevice: WearableDevice?
    
    private var deviceRegistry: WearableDeviceRegistry

    private var manager: CBCentralManager?
    private var peripheral: CBPeripheral?
    
    private var uuidToConnect: UUID?
    private var peripheralToConnect: CBPeripheral?

    func reconnect(to: UUID) {
        manager = manager ?? CBCentralManager(delegate: self, queue: nil)
        uuidToConnect = to
        guard let manager, manager.state == .poweredOn else { return }
        forceConnect()
    }

    func stopConnecting() {
        guard let manager, let peripheralToConnect else { return }
        manager.cancelPeripheralConnection(peripheralToConnect)
    }

    func disconnect() {
        guard let manager, let peripheral else { return }
        manager.cancelPeripheralConnection(peripheral)
    }

    func setNotify(enabled: Bool, forCharacteristics characteristicId: CBUUID) {
        guard let peripheral, let characteristic = characteristicsRegistry[characteristicId] else { return }
        peripheral.setNotifyValue(enabled, for: characteristic)
    }

    private func forceConnect() {
        guard let manager, let uuid = uuidToConnect,
              let p = manager.retrievePeripherals(withIdentifiers: [uuid]).first else { return }
        peripheralToConnect = p
        status = .connecting
        manager.connect(p, options: [CBConnectPeripheralOptionNotifyOnDisconnectionKey: true])
        uuidToConnect = nil
    }
}

extension BLEManager : CBCentralManagerDelegate {

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        status = central.state == .poweredOn ? .on : .off
        let _ = (central.state == .poweredOn && uuidToConnect != nil) ? forceConnect() : ()
    }
    
    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        status = .connected
        self.peripheral = peripheral
        log.info("Did connect to peripheral with identifier: \(peripheral.identifier)")
        peripheral.delegate = self
        peripheral.discoverServices(nil)
    }
    
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, timestamp: CFAbsoluteTime, isReconnecting: Bool, error: (any Error)?) {
        log.info("Did disconnect \(peripheral), isReconnecting \(isReconnecting)")
        error.map { log.info("\($0.localizedDescription)") }
        connectedDevice = nil
        characteristicsRegistry.removeAll()
        servicesRegistry.removeAll()
        self.peripheral = nil
        status = .disconnected
    }

}

extension BLEManager : CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) {
        guard let services = peripheral.services else { return }

        let matchedDeviceType = services.compactMap { deviceRegistry.deviceTypeForService(uuid: $0.uuid) }.first
        matchedDeviceType.map { type in
            connectedDevice = type.init(bleManager: self, name: peripheral.name ?? peripheral.identifier.uuidString)
            status = .linked
        }

        services.forEach { service in
            log.debug("Discovered service \(service)")
            servicesRegistry[service.uuid] = service
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: (any Error)?) {
        guard let characteristics = service.characteristics else { return }

        characteristics.forEach { c in
            characteristicsRegistry[c.uuid] = c
            log.debug("Discovered characteristic \(c)")

            let shouldNotify = connectedDevice.map { type(of: $0).deviceConfiguration.notifyCharacteristicsUUIDs.contains(c.uuid) } ?? false
            let _ = shouldNotify ? peripheral.setNotifyValue(true, for: c) : ()
            peripheral.readValue(for: c)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: (any Error)?) {
        characteristic.value.map { valueChanges.send((characteristic.uuid, $0)) }
    }

}
