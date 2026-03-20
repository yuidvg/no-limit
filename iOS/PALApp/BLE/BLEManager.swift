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
    let log = Logger(subsystem: "com.pluralreality.omi", category: "BLE")

    private static let restoreIdentifier = "com.pluralreality.omi.central"

    init(deviceRegistry: WearableDeviceRegistry) {
        self.deviceRegistry = deviceRegistry
        super.init()
        manager = CBCentralManager(
            delegate: self,
            queue: nil,
            options: [
                CBCentralManagerOptionRestoreIdentifierKey: Self.restoreIdentifier
            ]
        )
    }

    @Published var status: BLEStatus = .off

    var servicesRegistry: [CBUUID: CBService] = [:]
    var characteristicsRegistry: [CBUUID: CBCharacteristic] = [:]

    let valueChanges = PassthroughSubject<(CBUUID, Data), Error>()

    var connectedDevice: WearableDevice?

    private let deviceRegistry: WearableDeviceRegistry

    private var manager: CBCentralManager!
    private var peripheral: CBPeripheral?
    /// Number of services still awaiting characteristic discovery.
    /// `.linked` fires only when this reaches 0 — guaranteeing all
    /// characteristics are registered and ready for read/write/notify.
    private var pendingServiceDiscovery: Int = 0

    private var uuidToConnect: UUID?
    private var peripheralToConnect: CBPeripheral?

    func reconnect(to: UUID) {
        uuidToConnect = to
        guard manager.state == .poweredOn else { return }
        forceConnect()
    }

    func stopConnecting() {
        guard let peripheralToConnect else { return }
        manager.cancelPeripheralConnection(peripheralToConnect)
    }

    func disconnect() {
        guard let peripheral else { return }
        manager.cancelPeripheralConnection(peripheral)
    }

    func setNotify(enabled: Bool, forCharacteristics characteristicId: CBUUID) {
        guard let peripheral, let characteristic = characteristicsRegistry[characteristicId] else { return }
        peripheral.setNotifyValue(enabled, for: characteristic)
    }

    func writeValue(data: Data, forCharacteristic characteristicId: CBUUID, type: CBCharacteristicWriteType = .withResponse) {
        guard let peripheral, let characteristic = characteristicsRegistry[characteristicId] else {
            log.warning("writeValue failed: peripheral or characteristic \(characteristicId) not available")
            return
        }
        peripheral.writeValue(data, for: characteristic, type: type)
    }

    func readValue(forCharacteristic characteristicId: CBUUID) {
        guard let peripheral, let characteristic = characteristicsRegistry[characteristicId] else {
            log.warning("readValue failed: peripheral or characteristic \(characteristicId) not available")
            return
        }
        peripheral.readValue(for: characteristic)
    }

    /// Force connection to a peripheral irrelevant of the power state of the manager, will result in error if not powered on
    private func forceConnect() {
        guard let uuid = uuidToConnect else { return }
        guard let p = manager.retrievePeripherals(withIdentifiers: [uuid]).first else {
            log.warning("No peripheral found for UUID \(uuid)")
            uuidToConnect = nil
            return
        }
        peripheralToConnect = p
        status = .connecting
        log.info("Connecting to \(p.identifier)")
        manager.connect(p, options: [CBConnectPeripheralOptionNotifyOnDisconnectionKey: true])
        // connect does not timeout, need to explicitly cancel it
        uuidToConnect = nil
    }
}

extension BLEManager : CBCentralManagerDelegate {

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        log.info("Central manager state: \(String(describing: central.state.rawValue))")
        status = (central.state == .poweredOn ? .on : .off)

        guard central.state == .poweredOn, uuidToConnect != nil else { return }
        forceConnect()
    }

    // MARK: - State Restoration

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String : Any]) {
        log.info("willRestoreState called")

        // Recover peripherals that were connected or pending connection
        let restoredPeripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        log.info("Restored \(restoredPeripherals.count) peripheral(s)")

        restoredPeripherals.first.map { p in
            p.delegate = self
            peripheral = p

            // Peripheral may still be connected — re-discover services to rebuild registries
            p.state == .connected
                ? { status = .connected; p.discoverServices(nil) }()
                : {
                    log.info("Restored peripheral not connected, reconnecting")
                    status = .connecting
                    central.connect(p, options: [CBConnectPeripheralOptionNotifyOnDisconnectionKey: true])
                  }()
        }
    }

    // MARK: - Connection lifecycle

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        status = .connected
        self.peripheral = peripheral
        log.info("Did connect to peripheral: \(peripheral.identifier)")
        peripheral.delegate = self
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: (any Error)?) {
        log.error("Failed to connect: \(error?.localizedDescription ?? "unknown")")
        // Retry — CoreBluetooth connect() doesn't timeout, but didFailToConnect
        // can fire on transient errors. Immediately re-attempt.
        status = .connecting
        central.connect(peripheral, options: [CBConnectPeripheralOptionNotifyOnDisconnectionKey: true])
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, timestamp: CFAbsoluteTime, isReconnecting: Bool, error: (any Error)?) {
        log.info("Did disconnect \(peripheral.identifier), isReconnecting: \(isReconnecting)")
        error.map { log.info("Disconnect error: \($0.localizedDescription)") }

        // Preserve connectedDevice across disconnects — the session layer outlives transport.
        characteristicsRegistry.removeAll()
        servicesRegistry.removeAll()
        pendingServiceDiscovery = 0
        self.peripheral = nil
        status = .disconnected

        // Auto-reconnect: CoreBluetooth's connect() waits indefinitely for the
        // peripheral to appear. No exponential backoff needed — the OS handles it.
        // Stay .disconnected — SwiftUI must see this transition to fire handleDisconnect().
        // Status will advance to .connected → .linked via didConnect → didDiscoverCharacteristics.
        log.info("Auto-reconnecting to \(peripheral.identifier)")
        central.connect(peripheral, options: [CBConnectPeripheralOptionNotifyOnDisconnectionKey: true])
    }
}

extension BLEManager : CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) {
        guard let services = peripheral.services else { return }

        // Identify device type — but do NOT set .linked yet.
        // .linked fires only after ALL characteristics are discovered.
        services.forEach { service in
            deviceRegistry.deviceTypeForService(uuid: service.uuid).map { deviceType in
                connectedDevice = connectedDevice
                    ?? deviceType.init(bleManager: self, name: peripheral.name ?? peripheral.identifier.uuidString)
            }
        }

        // Start characteristic discovery for every service.
        // pendingServiceDiscovery counts down in didDiscoverCharacteristicsFor.
        pendingServiceDiscovery = services.count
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

            guard let connectedDevice else { return }
            let shouldNotify = type(of: connectedDevice).deviceConfiguration.notifyCharacteristicsUUIDs.contains(c.uuid)

            shouldNotify
                ? { log.debug("Asking for notifications"); peripheral.setNotifyValue(true, for: c); peripheral.readValue(for: c) }()
                : peripheral.readValue(for: c)
        }

        // .linked fires only when ALL services have reported their characteristics.
        // This guarantees characteristicsRegistry is complete — downstream code
        // can safely call setNotify/writeValue/readValue for any characteristic.
        pendingServiceDiscovery -= 1
        guard pendingServiceDiscovery <= 0, connectedDevice != nil else { return }
        log.info("All characteristics discovered, setting linked")
        status = .linked
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: (any Error)?) {
        characteristic.value.map { valueChanges.send((characteristic.uuid, $0)) }
    }
}
