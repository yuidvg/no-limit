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

/// Device storage statistics (read of 30295782, fw 3.0.17+).
/// [total_used:u32][file_count:u32][free:u32][status_flags:u32], little-endian.
/// Display only — the file list (CMD_LIST_FILES) is the sync source of truth.
struct StorageStats: Equatable, Sendable {
    let usedBytes: UInt32
    let fileCount: UInt32
    let freeBytes: UInt32
    let statusFlags: UInt32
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
    static var storageStatsCharacteristicUUID: CBUUID { CBUUID(string: "30295782-4301-EABD-2904-2849ADFEAE43") }

    // MARK: - Time Sync Service UUIDs (fw 3.0.17+)
    // Without a time sync after connect, offline recordings land in TMP files
    // with no timestamp and are deleted at every device boot.
    static var timeSyncServiceUUID: CBUUID { CBUUID(string: "19B10030-E8F2-537E-4F6C-D104768A1214") }
    static var timeSyncWriteCharacteristicUUID: CBUUID { CBUUID(string: "19B10031-E8F2-537E-4F6C-D104768A1214") }

    private var cancellable: Cancellable?

    @Published var batteryLevel: UInt8 = 0

    // MARK: - Storage state (SD card)
    // Single atomic value — nil means "not yet read".
    @Published private(set) var storageStats: StorageStats?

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
            case Friend.storageStatsCharacteristicUUID:
                self?.storageStatsUpdated(data: data)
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

    private func storageStatsUpdated(data: Data) {
        guard data.count >= 8 else {
            log.warning("[StorageStats] Response too short: \(data.count) bytes")
            return
        }
        let readUInt32LE = { (offset: Int) -> UInt32 in
            data.count >= offset + 4
                ? data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
                : 0
        }
        let stats = StorageStats(
            usedBytes: readUInt32LE(0),
            fileCount: readUInt32LE(4),
            freeBytes: readUInt32LE(8),
            statusFlags: readUInt32LE(12)
        )
        storageStats = stats
        log.info("[StorageStats] used=\(stats.usedBytes)B files=\(stats.fileCount) flags=\(stats.statusFlags)")
    }

    override class var deviceConfiguration: WearableDeviceConfiguration {
        return WearableDeviceConfiguration(
            reference: "Friend",
            scanServiceUUID: audioServiceUUID,
            serviceUUIDs: [
                audioServiceUUID,
                storageServiceUUID,
                timeSyncServiceUUID,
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

    func readStorageStats() {
        bleManager.readValue(forCharacteristic: Friend.storageStatsCharacteristicUUID)
    }

    // MARK: - Time sync

    /// Write the current UTC epoch (u32 LE seconds) to the device RTC.
    /// Must happen on every connect, before any storage operation: the
    /// firmware renames TMP recordings to real timestamps on receipt.
    func syncTime(now: Date = .now) {
        let epoch = UInt32(now.timeIntervalSince1970).littleEndian
        let payload = withUnsafeBytes(of: epoch) { Data($0) }
        bleManager.writeValue(data: payload, forCharacteristic: Friend.timeSyncWriteCharacteristicUUID)
        log.info("[TimeSync] Sent epoch \(UInt32(now.timeIntervalSince1970))")
    }

    enum FriendCodec: UInt8 {
        case pcm16 = 0, pcm8
        case µLaw16 = 10, µLaw8
        case opus16 = 20
        /// fw 3.0.x CODEC_ID 21: Opus, 320-sample (20ms) frames @ 16kHz
        case opusFS320 = 21

        var isOpus: Bool { self == .opus16 || self == .opusFS320 }
        var fileExtension: String { isOpus ? "opus" : "wav" }
        var sampleRate: Double {
            switch self {
            case .pcm8, .µLaw8: 8000.0
            case .pcm16, .µLaw16, .opus16, .opusFS320: 16000.0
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
                case .opus16, .opusFS320:
                    return try OpusCodec(sampleRate: 16000.0)
                }
            }
        }
    }
}
