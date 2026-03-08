//
//  PacketCounter.swift
//  PALApp
//
//  Created by Eric Bariaux on 11/07/2024.
//

import Foundation

struct PacketCounter {
    private var lastPacketNumber: UInt16?
    
    mutating func checkPacketNumber(_ packetNumber: UInt16) throws {
        let expected = lastPacketNumber.map { $0 == UInt16.max ? 0 : $0 + 1 }
        guard expected == nil || expected == packetNumber else {
            throw PacketCounterError.invalidSequenceNumber
        }
        lastPacketNumber = packetNumber
    }
    
    mutating func reset() {
        lastPacketNumber = nil
    }
}

enum PacketCounterError: Error {
    case invalidSequenceNumber
}
