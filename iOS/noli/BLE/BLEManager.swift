//
//  BLEManager.swift
//  PALApp
//
//  Created by Eric Bariaux on 27/04/2024.
//

import Foundation
@preconcurrency import CoreBluetooth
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
    /// Number of reconnection attempts since last successful `.linked` state.
    /// Reset to 0 when all characteristics are discovered. Exposed for UI (Issue #8).
    @Published private(set) var reconnectAttempts = 0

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

    /// Delay before auto-reconnecting after a timeout disconnect.
    /// Prevents hammering the peripheral's BLE stack during cleanup.
    private static let reconnectDelay: TimeInterval = 1.0

    /// Peripheral awaiting deferred reconnect. Stored as instance state to
    /// avoid capturing non-Sendable types in DispatchQueue closures (Swift 6).
    private var pendingReconnectPeripheral: CBPeripheral?
    private var reconnectTimer: Timer?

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
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        pendingReconnectPeripheral = nil
        manager.cancelPeripheralConnection(peripheral)
        targetPeripheral = nil
        peripheralConnected = false
        characteristicsReady = false
        connectedDevice = nil
        reconnectAttempts = 0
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

    // MARK: - Deferred reconnect (Timer-based to avoid Sendable closure captures)

    private func scheduleReconnect(peripheral: CBPeripheral, delay: TimeInterval) {
        reconnectTimer?.invalidate()
        pendingReconnectPeripheral = peripheral
        guard delay > 0 else {
            executeReconnect()
            return
        }
        reconnectTimer = Timer.scheduledTimer(
            timeInterval: delay, target: self,
            selector: #selector(reconnectTimerFired), userInfo: nil, repeats: false
        )
    }

    @objc private func reconnectTimerFired() {
        executeReconnect()
    }

    private func executeReconnect() {
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        guard let peripheral = pendingReconnectPeripheral,
              targetPeripheral != nil else { return }
        pendingReconnectPeripheral = nil
        log.info("Executing reconnect to \(peripheral.identifier)")
        manager.connect(peripheral, options: Self.connectOptions)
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

        guard central.state == .poweredOn else { return }
        // Deferred restore reconnect (willRestoreState fires before poweredOn)
        pendingReconnectPeripheral != nil ? executeReconnect() : ()
        // Explicit reconnect request
        uuidToConnect != nil ? forceConnect() : ()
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
                log.info("Restored peripheral not connected, deferring to poweredOn")
                peripheralConnected = false
                // Don't call connect() here — radio may not be poweredOn yet.
                // Store in pendingReconnectPeripheral; centralManagerDidUpdateState
                // will call executeReconnect() once the radio is ready.
                pendingReconnectPeripheral = restored
                return
            }
            peripheralConnected = true
            let serviceFilter = connectedDevice
                .map { type(of: $0).deviceConfiguration.serviceUUIDs }
                .flatMap { $0.isEmpty ? nil : $0 }
            restored.discoverServices(serviceFilter)
        }
    }

    // MARK: - Connection lifecycle

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheralConnected = true
        characteristicsReady = false
        self.peripheral = peripheral
        targetPeripheral = peripheral
        let attempt = self.reconnectAttempts
        log.info("Did connect to peripheral: \(peripheral.identifier) (attempt \(attempt))")
        MainActor.assumeIsolated {
            FileLogger.shared.log("BLE connected (attempt \(attempt))", category: "BLE")
        }
        peripheral.delegate = self

        // Filtered discovery: when the device type is already known (reconnect),
        // discover only the services it needs. Avoids heavy GATT traffic from
        // discovering Generic Access, Device Info, DFU, etc. that can trigger
        // connection timeouts on resource-constrained peripherals.
        let serviceFilter = connectedDevice
            .map { type(of: $0).deviceConfiguration.serviceUUIDs }
            .flatMap { $0.isEmpty ? nil : $0 }
        peripheral.discoverServices(serviceFilter)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: (any Error)?) {
        self.reconnectAttempts += 1
        let attempt = self.reconnectAttempts
        let reason = error?.localizedDescription ?? "unknown"
        log.error("Failed to connect (attempt \(attempt)): \(reason)")
        MainActor.assumeIsolated {
            FileLogger.shared.log("BLE failToConnect (attempt \(attempt)): \(reason)", category: "BLE")
        }
        // Retry — CoreBluetooth connect() doesn't timeout, but didFailToConnect
        // can fire on transient errors. Re-attempt after delay.
        scheduleReconnect(peripheral: peripheral, delay: Self.reconnectDelay)
    }

    func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        timestamp: CFAbsoluteTime,
        isReconnecting: Bool,
        error: (any Error)?
    ) {
        reconnectAttempts += 1
        let attempt = reconnectAttempts
        log.info("Did disconnect \(peripheral.identifier), attempt \(attempt), isReconnecting: \(isReconnecting)")
        error.map { log.info("Disconnect error: \($0.localizedDescription)") }
        let reason = error?.localizedDescription ?? "clean"
        MainActor.assumeIsolated {
            FileLogger.shared.log(
                "BLE disconnected: \(reason) (attempt \(attempt))",
                category: "BLE"
            )
        }

        // Preserve connectedDevice across disconnects — the session layer outlives transport.
        // targetPeripheral is preserved — we want to reconnect to the same device.
        characteristicsRegistry.removeAll()
        servicesRegistry.removeAll()
        pendingServiceDiscovery = 0
        self.peripheral = nil
        peripheralConnected = false
        characteristicsReady = false
        disconnected.send()

        // Auto-reconnect with debounce: when the disconnect was a timeout error,
        // delay 1s to let the peripheral's BLE stack clean up. For clean disconnects
        // or out-of-range cases, reconnect immediately — CoreBluetooth's connect()
        // waits indefinitely for the peripheral to appear.
        let isTimeout = reason.contains("timed out")
        let delay = isTimeout ? Self.reconnectDelay : 0
        log.info("Auto-reconnecting to \(peripheral.identifier) in \(delay)s")
        scheduleReconnect(peripheral: peripheral, delay: delay)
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
        let attempts = reconnectAttempts
        reconnectAttempts = 0
        log.info("All characteristics discovered, setting linked (after \(attempts) attempt(s))")
        MainActor.assumeIsolated {
            FileLogger.shared.log(
                "BLE linked (after \(attempts) attempt(s))",
                category: "BLE"
            )
        }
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
