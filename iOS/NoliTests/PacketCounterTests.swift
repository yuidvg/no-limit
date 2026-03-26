//
//  PacketCounterTests.swift
//  NoliTests
//
//  Created by Eric Bariaux on 11/07/2024.
//

import XCTest
@testable import Noli

final class PacketCounterTests: XCTestCase {

    func testValidOrder() throws {
        var counter = PacketCounter()
        try counter.checkPacketNumber(10)
        try counter.checkPacketNumber(11)
    }

    func testOverflow() throws {
        var counter = PacketCounter()
        try counter.checkPacketNumber(UInt16.max)
        try counter.checkPacketNumber(0)
    }

    func testMissingPacket() throws {
        var counter = PacketCounter()
        try counter.checkPacketNumber(10)
        do {
            try counter.checkPacketNumber(12)
            XCTFail("Should have thrown an error for the missing packet")
        } catch let PacketCounterError.invalidSequenceNumber(expected, actual) {
            XCTAssertEqual(expected, 11)
            XCTAssertEqual(actual, 12)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testReset() throws {
        var counter = PacketCounter()
        try counter.checkPacketNumber(10)
        counter.reset()
        try counter.checkPacketNumber(20)
    }

}
