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

enum BLEStatus: Equatable {
    case off
    case active
    case scanning   // BLEScanner only
    case connecting
    case connected
    case linked
}

class BLEManager: NSObject, ObservableObject {
    let log = Logger(subsystem: "com.pluralreality.omi", category: "BLE")

    private static let restoreIdentifier = "com.pluralreality.omi.central"

    /// Background-aware connect options — notify on all state transitions.
    private nonisolated(unsafe) static let connectOptions: [String: Any] = [
        CBConnectPeripheralOptionNotifyOnDisconnectionKey: true,
        CBConnectPeripheralOptionNotifyOnConnectionKey: true,
        CBConnectPeripheralOptionNotifyOnNotificationKey: true
    ]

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

    // MARK: - Facts (independent, each written by exactly one concern)

    @Published private(set) var radioOn = false
    @Published private(set) var targetPeripheral: CBPeripheral?
    @Published private(set) var peripheralConnected = false
    @Published private(set) var characteristicsReady = false
    @Published private(set) var connectedDevice: WearableDevice?

    // MARK: - Derived state (pure function of facts, no assignment)

    var status: BLEStatus {
        guard radioOn else { return .off }
        guard targetPeripheral != nil else { return .active }
        guard peripheralConnected else { return .connecting }
        return characteristicsReady && connectedDevice != nil ? .linked : .connected
    }

    // MARK: - Events (one-shot notifications, not persistent state)

    let disconnected = PassthroughSubject<Void, Never>()

    // MARK: - Registries

    var servicesRegistry: [CBUUID: CBService] = [:]
    var characteristicsRegistry: [CBUUID: CBCharacteristic] = [:]

    let valueChanges = PassthroughSubject<(CBUUID, Data), Error>()

    private let deviceRegistry: WearableDeviceRegistry

    private var manager: CBCentralManager!
    private var peripheral: CBPeripheral?
    /// Number of services still awaiting characteristic discovery.
    /// `.linked` fires only when this reaches 0 — guaranteeing all
    /// characteristics are registered and ready for read/write/notify.
    private var pendingServiceDiscovery: Int = 0

    private var uuidToConnect: UUID?
    private var peripheralToConnect: CBPeripheral?

    func reconnect(to peripheralUUID: UUID) {
        uuidToConnect = peripheralUUID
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
        targetPeripheral = nil
        peripheralConnected = false
        characteristicsReady = false
        connectedDevice = nil
    }

    func setNotify(enabled: Bool, forCharacteristics characteristicId: CBUUID) {
        guard let peripheral, let characteristic = characteristicsRegistry[characteristicId] else { return }
        peripheral.setNotifyValue(enabled, for: characteristic)
    }

    func writeValue(
        data: Data,
        forCharacteristic characteristicId: CBUUID,
        type: CBCharacteristicWriteType = .withResponse
    ) {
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

    /// Force connection to a peripheral irrelevant of the power state of the manager,
    /// will result in error if not powered on
    private func forceConnect() {
        guard let uuid = uuidToConnect else { return }
        guard let retrieved = manager.retrievePeripherals(withIdentifiers: [uuid]).first else {
            log.warning("No peripheral found for UUID \(uuid)")
            uuidToConnect = nil
            return
        }
        peripheralToConnect = retrieved
        targetPeripheral = retrieved
        peripheralConnected = false
        characteristicsReady = false
        log.info("Connecting to \(retrieved.identifier)")
        manager.connect(
            retrieved,
            options: Self.connectOptions
        )
        // connect does not timeout, need to explicitly cancel it
        uuidToConnect = nil
    }
}

extension BLEManager: CBCentralManagerDelegate {

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        log.info("Central manager state: \(String(describing: central.state.rawValue))")
        radioOn = (central.state == .poweredOn)

        guard central.state == .poweredOn, uuidToConnect != nil else { return }
        forceConnect()
    }

    // MARK: - State Restoration

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        log.info("willRestoreState called")

        // Recover peripherals that were connected or pending connection
        let restoredPeripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        log.info("Restored \(restoredPeripherals.count) peripheral(s)")

        restoredPeripherals.first.map { restored in
            restored.delegate = self
            peripheral = restored
            targetPeripheral = restored

            // Peripheral may still be connected — re-discover services to rebuild registries
            guard restored.state == .connected else {
                log.info("Restored peripheral not connected, reconnecting")
                peripheralConnected = false
                central.connect(
                    restored,
                    options: Self.connectOptions
                )
                return
            }
            peripheralConnected = true
            restored.discoverServices(nil)
        }
    }

    // MARK: - Connection lifecycle

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheralConnected = true
        characteristicsReady = false
        self.peripheral = peripheral
        targetPeripheral = peripheral
        log.info("Did connect to peripheral: \(peripheral.identifier)")
        MainActor.assumeIsolated { FileLogger.shared.log("BLE connected", category: "BLE") }
        peripheral.delegate = self
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: (any Error)?) {
        log.error("Failed to connect: \(error?.localizedDescription ?? "unknown")")
        // Retry — CoreBluetooth connect() doesn't timeout, but didFailToConnect
        // can fire on transient errors. Immediately re-attempt.
        // No fact changes needed — targetPeripheral is set, peripheralConnected is false
        // → derived status remains .connecting
        central.connect(peripheral, options: Self.connectOptions)
    }

    func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        timestamp: CFAbsoluteTime,
        isReconnecting: Bool,
        error: (any Error)?
    ) {
        log.info("Did disconnect \(peripheral.identifier), isReconnecting: \(isReconnecting)")
        error.map { log.info("Disconnect error: \($0.localizedDescription)") }
        let reason = error?.localizedDescription ?? "clean"
        MainActor.assumeIsolated { FileLogger.shared.log("BLE disconnected: \(reason)", category: "BLE") }

        // Preserve connectedDevice across disconnects — the session layer outlives transport.
        // targetPeripheral is preserved — we want to reconnect to the same device.
        characteristicsRegistry.removeAll()
        servicesRegistry.removeAll()
        pendingServiceDiscovery = 0
        self.peripheral = nil
        peripheralConnected = false
        characteristicsReady = false
        disconnected.send()

        // Auto-reconnect: CoreBluetooth's connect() waits indefinitely for the
        // peripheral to appear. No exponential backoff needed — the OS handles it.
        // Derived status is .connecting (targetPeripheral set, peripheralConnected false).
        log.info("Auto-reconnecting to \(peripheral.identifier)")
        central.connect(peripheral, options: Self.connectOptions)
    }
}

extension BLEManager: CBPeripheralDelegate {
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

        characteristics.forEach { char in
            characteristicsRegistry[char.uuid] = char
            log.debug("Discovered characteristic \(char)")

            guard let connectedDevice else { return }
            let shouldNotify = type(of: connectedDevice)
                .deviceConfiguration
                .notifyCharacteristicsUUIDs
                .contains(char.uuid)

            guard shouldNotify else {
                peripheral.readValue(for: char)
                return
            }
            log.debug("Asking for notifications")
            peripheral.setNotifyValue(true, for: char)
            peripheral.readValue(for: char)
        }

        // .linked fires only when ALL services have reported their characteristics.
        // This guarantees characteristicsRegistry is complete — downstream code
        // can safely call setNotify/writeValue/readValue for any characteristic.
        pendingServiceDiscovery -= 1
        guard pendingServiceDiscovery <= 0, connectedDevice != nil else { return }
        log.info("All characteristics discovered, setting linked")
        characteristicsReady = true
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: (any Error)?
    ) {
        characteristic.value.map { valueChanges.send((characteristic.uuid, $0)) }
    }
}
