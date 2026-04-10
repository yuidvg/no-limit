//
//  Friend.swift
//  PALApp
//
//  Created by Eric Bariaux on 27/04/2024.
//

import Foundation
import CoreBluetooth
@preconcurrency import Combine
import AVFoundation
import os

/// Atomic representation of SD card storage state.
/// nil = not yet read. No separate boolean — hasUnsyncedData is derived.
struct StorageInfo: Equatable, Sendable {
    let totalBytes: UInt32
    let offset: UInt32
    let timerStart: UInt32?

    var unsyncedBytes: UInt32 { totalBytes > offset ? totalBytes - offset : 0 }
    var hasUnsyncedData: Bool { totalBytes > offset }
}

class Friend: WearableDevice, BatteryInformation {
    let log = Logger(subsystem: "com.pluralreality.omi", category: "Friend")

    // MARK: - Audio Service UUIDs
    static var audioServiceUUID: CBUUID { CBUUID(string: "19B10000-E8F2-537E-4F6C-D104768A1214") }
    static var audioCharacteristicUUID: CBUUID { CBUUID(string: "19B10001-E8F2-537E-4F6C-D104768A1214") }
    private static var audioCodecCharacteristicUUID: CBUUID { CBUUID(string: "19B10002-E8F2-537E-4F6C-D104768A1214") }

    // MARK: - Storage Service UUIDs (SD card sync)
    static var storageServiceUUID: CBUUID { CBUUID(string: "30295780-4301-EABD-2904-2849ADFEAE43") }
    static var storageDataCharacteristicUUID: CBUUID { CBUUID(string: "30295781-4301-EABD-2904-2849ADFEAE43") }
    static var storageReadControlCharacteristicUUID: CBUUID { CBUUID(string: "30295782-4301-EABD-2904-2849ADFEAE43") }

    private var cancellable: Cancellable?

    @Published var batteryLevel: UInt8 = 0

    // MARK: - Storage state (SD card)
    // Single atomic value — nil means "not yet read".
    // No separate `storageAvailable` boolean that can be out of sync.
    @Published private(set) var storageInfo: StorageInfo?

    @Published private(set) var codec: FriendCodec? {
        didSet {
            status = .ready
        }
    }

    required init(bleManager: BLEManager, name: String) {
        super.init(bleManager: bleManager, name: name)
        cancellable = bleManager.valueChanges.sink(receiveCompletion: { _ in
        }, receiveValue: { [weak self] value in
            let (uuid, data) = value

            switch uuid {
            case BatteryService.batteryLevelCharacteristicUUID:
                self?.batteryCharacteristicUpdated(data: data)
            case Friend.audioCharacteristicUUID:
                self?.audioCharacteristicUpdated(data: data)
            case Friend.audioCodecCharacteristicUUID:
                self?.audioCodecCharacteristicUpdated(data: data)
            case Friend.storageReadControlCharacteristicUUID:
                self?.storageInfoUpdated(data: data)
            case Friend.storageDataCharacteristicUUID:
                // Storage data flows through valueChanges → StorageSyncManager. No logging here.
                break
            default:
                let text = String(data: data, encoding: .utf8) ?? data.map { String(format: "%02x", $0) }.joined()
                self?.log.info("BLE char \(uuid): \(text)")
            }
        })
    }

    deinit {
        self.log.debug("Friend deinit")
        cancellable?.cancel()
    }

    private func batteryCharacteristicUpdated(data: Data) {
        batteryLevel = UInt8(littleEndian: data.withUnsafeBytes { $0.load(as: UInt8.self) })
        log.info("Received battery level \(self.batteryLevel)")
    }

    private func audioCharacteristicUpdated(data: Data) {
        // Audio packets flow through BLEManager.valueChanges → RecordingPipeline.
        // Friend is now a pure BLE configuration layer; no recording logic here.
        log.debug("Received audio packet of size \(data.count)")
    }

    private func audioCodecCharacteristicUpdated(data: Data) {
        let codecType = UInt8(littleEndian: data.withUnsafeBytes { $0.load(as: UInt8.self) })
        codec = FriendCodec(rawValue: codecType)
        log.info("Codec type \(codecType)")
    }

    private func storageInfoUpdated(data: Data) {
        // Response: [totalBytes:u32le][syncedOffset:u32le][?timerStart:u32le]
        guard data.count >= 8 else {
            log.warning("[StorageInfo] Response too short: \(data.count) bytes")
            return
        }
        let total: UInt32 = data.withUnsafeBytes { $0.load(fromByteOffset: 0, as: UInt32.self) }
        let syncedOffset: UInt32 = data.withUnsafeBytes { $0.load(fromByteOffset: 4, as: UInt32.self) }
        let timerStart: UInt32? = data.count >= 12
            ? data.withUnsafeBytes { $0.load(fromByteOffset: 8, as: UInt32.self) }
            : nil
        let info = StorageInfo(totalBytes: total, offset: syncedOffset, timerStart: timerStart)
        storageInfo = info
        let timerDesc = timerStart.map { String($0) } ?? "nil"
        let unsync = info.unsyncedBytes
        log.info("[StorageInfo] \(total)/\(syncedOffset) unsync=\(unsync) timer=\(timerDesc) len=\(data.count)")
    }

    override class var deviceConfiguration: WearableDeviceConfiguration {
        return WearableDeviceConfiguration(
            reference: "Friend",
            scanServiceUUID: audioServiceUUID,
            serviceUUIDs: [
                audioServiceUUID,
                storageServiceUUID,
                BatteryService.serviceUUID
            ],
            notifyCharacteristicsUUIDs: [BatteryService.batteryLevelCharacteristicUUID])
    }

    func enableAudioNotify() {
        bleManager.setNotify(enabled: true, forCharacteristics: Friend.audioCharacteristicUUID)
    }

    func disableAudioNotify() {
        bleManager.setNotify(enabled: false, forCharacteristics: Friend.audioCharacteristicUUID)
    }

    // MARK: - Storage control

    func enableStorageDataNotify() {
        bleManager.setNotify(enabled: true, forCharacteristics: Friend.storageDataCharacteristicUUID)
    }

    func disableStorageDataNotify() {
        bleManager.setNotify(enabled: false, forCharacteristics: Friend.storageDataCharacteristicUUID)
    }

    func readStorageInfo() {
        bleManager.readValue(forCharacteristic: Friend.storageReadControlCharacteristicUUID)
    }

    enum FriendCodec: UInt8 {
        case pcm16 = 0, pcm8
        case µLaw16 = 10, µLaw8
        case opus16 = 20, opus8

        var isOpus: Bool { self == .opus16 || self == .opus8 }
        var fileExtension: String { isOpus ? "opus" : "wav" }
        var sampleRate: Double {
            switch self {
            case .pcm8, .µLaw8, .opus8: 8000.0
            case .pcm16, .µLaw16, .opus16: 16000.0
            }
        }

        var codec: Codec {
            get throws {
                switch self {
                case .pcm8:
                    return PcmCodec(sampleRate: 8000.0)
                case .µLaw8:
                    return MuLawCodec(sampleRate: 8000.0)
                case .pcm16:
                    return PcmCodec(sampleRate: 16000.0)
                case .µLaw16:
                    return MuLawCodec(sampleRate: 16000.0)
                case .opus16:
                    return try OpusCodec(sampleRate: 16000.0)
                case .opus8:
                    return try OpusCodec(sampleRate: 8000.0)
                }
            }
        }
    }
}
