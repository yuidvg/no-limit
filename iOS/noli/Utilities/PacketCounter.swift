//
//  PacketCounter.swift
//  PALApp
//
//  Created by Eric Bariaux on 11/07/2024.
//

import Foundation

struct PacketCounter: Sendable {
    private(set) var lastPacketNumber: UInt16?
    private var gapAllowed = false

    mutating func checkPacketNumber(_ packetNumber: UInt16) throws {
        if let lpn = lastPacketNumber {
            let expected = (lpn == UInt16.max) ? 0 : lpn + 1
            guard packetNumber == expected || gapAllowed else {
                lastPacketNumber = packetNumber
                throw PacketCounterError.invalidSequenceNumber(expected: expected, actual: packetNumber)
            }
            gapAllowed = false
        }
        lastPacketNumber = packetNumber
    }

    /// Allow the next packet to have any sequence number without throwing.
    /// Used after BLE reconnection where the device continued its sequence on SD card.
    mutating func allowNextGap() {
        gapAllowed = true
    }

    mutating func reset() {
        lastPacketNumber = nil
        gapAllowed = false
    }
}

enum PacketCounterError: Error, Sendable {
    case invalidSequenceNumber(expected: UInt16, actual: UInt16)
}
