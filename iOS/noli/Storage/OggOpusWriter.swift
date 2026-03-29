//
//  OggOpusWriter.swift
//  noli
//
//  Minimal Ogg/Opus container writer.
//  Wraps raw Opus frames into a standard .ogg file playable by VLC/ffmpeg/browsers.
//  Spec: RFC 7845 (Ogg Encapsulation for Opus)
//

import Foundation

final class OggOpusWriter {
    private let handle: FileHandle
    private let sampleRate: UInt32
    private let channels: UInt8
    private var serialNumber: UInt32
    private var pageSequence: UInt32 = 0
    private var granulePosition: Int64 = 0

    /// Opus always operates at 48kHz internally, regardless of input sample rate.
    private static let internalRate: Int64 = 48000
    /// 20ms frame at 48kHz = 960 samples
    private static let samplesPerFrame: Int64 = 960
    /// Pre-skip: 3840 samples (80ms) is the Opus default encoder delay at 48kHz.
    private static let preSkip: UInt16 = 3840
    /// Max frames per Ogg page — ~1 second of audio
    private static let framesPerPage = 50

    init(url: URL, sampleRate: UInt32, channels: UInt8 = 1) throws {
        self.sampleRate = sampleRate
        self.channels = channels
        self.serialNumber = UInt32.random(in: 0...UInt32.max)

        FileManager.default.createFile(atPath: url.path, contents: nil)
        self.handle = try FileHandle(forWritingTo: url)

        try writeHeaderPages()
    }

    /// Write raw Opus frames. Batches into Ogg pages automatically.
    func writeFrames(_ frames: [Data]) throws {
        var remaining = frames[...]
        while !remaining.isEmpty {
            let batch = Array(remaining.prefix(Self.framesPerPage))
            remaining = remaining.dropFirst(batch.count)

            granulePosition += Int64(batch.count) * Self.samplesPerFrame
            let page = buildPage(
                packets: batch,
                granule: granulePosition,
                headerType: 0
            )
            handle.write(page)
        }
    }

    /// Finalize the stream. Writes an empty last page with the end-of-stream flag.
    func finalize() throws {
        // Write a final page with EOS flag if we had any audio
        guard granulePosition > 0 else {
            try handle.close()
            return
        }
        // The last audio page already has the correct granule.
        // We just need to mark EOS. Re-emit an empty page with EOS flag.
        let page = buildPage(packets: [], granule: granulePosition, headerType: 0x04)
        handle.write(page)
        try handle.close()
    }

    /// Duration in seconds based on granule position.
    var duration: TimeInterval {
        Double(granulePosition) / Double(Self.internalRate)
    }

    /// Total frames written (each frame = 20ms).
    var frameCount: Int {
        Int(granulePosition / Self.samplesPerFrame)
    }

    // MARK: - Private

    private func writeHeaderPages() throws {
        // Page 0: OpusHead
        let opusHead = buildOpusHead()
        let headPage = buildPage(
            packets: [opusHead],
            granule: 0,
            headerType: 0x02  // beginning of stream
        )
        handle.write(headPage)

        // Page 1: OpusTags
        let opusTags = buildOpusTags()
        let tagsPage = buildPage(
            packets: [opusTags],
            granule: 0,
            headerType: 0x00
        )
        handle.write(tagsPage)
    }

    /// RFC 7845 §5.1 — OpusHead packet
    private func buildOpusHead() -> Data {
        var data = Data()
        data.append(contentsOf: "OpusHead".utf8)       // 8 bytes: magic
        data.append(1)                                   // 1 byte: version
        data.append(channels)                            // 1 byte: channel count
        data.appendLE(Self.preSkip)                      // 2 bytes: pre-skip
        data.appendLE(sampleRate)                        // 4 bytes: input sample rate
        data.appendLE(Int16(0))                          // 2 bytes: output gain
        data.append(0)                                   // 1 byte: channel mapping family
        return data // 19 bytes total
    }

    /// RFC 7845 §5.2 — OpusTags packet (minimal)
    private func buildOpusTags() -> Data {
        var data = Data()
        data.append(contentsOf: "OpusTags".utf8)         // 8 bytes: magic
        let vendor = "noli"
        data.appendLE(UInt32(vendor.utf8.count))         // 4 bytes: vendor length
        data.append(contentsOf: vendor.utf8)             // N bytes: vendor string
        data.appendLE(UInt32(0))                         // 4 bytes: user comment count
        return data
    }

    /// Build a single Ogg page containing the given packets.
    private func buildPage(packets: [Data], granule: Int64, headerType: UInt8) -> Data {
        // Segment table: each packet maps to ceil(size/255) segments
        let segmentTable = packets.flatMap { packet -> [UInt8] in
            segmentsForPacket(packet.count)
        }

        var page = Data()
        page.append(contentsOf: "OggS".utf8)             // 4: capture pattern
        page.append(0)                                    // 1: stream structure version
        page.append(headerType)                           // 1: header type flag
        page.appendLE(granule)                            // 8: granule position
        page.appendLE(serialNumber)                       // 4: serial number
        page.appendLE(pageSequence)                       // 4: page sequence number
        page.appendLE(UInt32(0))                          // 4: CRC (placeholder)
        page.append(UInt8(segmentTable.count))            // 1: number of segments
        page.append(contentsOf: segmentTable)             // N: segment table
        packets.forEach { page.append($0) }              // packet data

        // CRC-32 over the entire page (with CRC field zeroed)
        let crc = oggCRC32(page)
        let crcOffset = 22
        page[crcOffset + 0] = UInt8(crc & 0xFF)
        page[crcOffset + 1] = UInt8((crc >> 8) & 0xFF)
        page[crcOffset + 2] = UInt8((crc >> 16) & 0xFF)
        page[crcOffset + 3] = UInt8((crc >> 24) & 0xFF)

        pageSequence += 1
        return page
    }

    /// Ogg segment table encoding: 255, 255, ..., remainder.
    /// A packet of exactly N*255 bytes ends with an extra 0-length segment.
    private func segmentsForPacket(_ size: Int) -> [UInt8] {
        guard size > 0 else { return [0] }
        let fullSegments = size / 255
        let remainder = size % 255
        var result = [UInt8](repeating: 255, count: fullSegments)
        // Always append the remainder (even if 0) to terminate the packet
        result.append(UInt8(remainder))
        return result
    }
}

// MARK: - Ogg CRC-32

/// Ogg uses CRC-32 with polynomial 0x04C11DB7 (no bit reversal).
/// This is NOT the same as zlib CRC-32.
private let oggCRCTable: [UInt32] = {
    (0..<256).map { index -> UInt32 in
        var crc = UInt32(index) << 24
        for _ in 0..<8 {
            crc = (crc & 0x80000000) != 0
                ? (crc << 1) ^ 0x04C11DB7
                : crc << 1
        }
        return crc
    }
}()

private func oggCRC32(_ data: Data) -> UInt32 {
    data.reduce(UInt32(0)) { crc, byte in
        let index = Int((crc >> 24) ^ UInt32(byte)) & 0xFF
        return (crc << 8) ^ oggCRCTable[index]
    }
}

// MARK: - Data helpers for little-endian encoding

private extension Data {
    mutating func appendLE(_ value: UInt16) {
        var val = value.littleEndian
        Swift.withUnsafeBytes(of: &val) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: UInt32) {
        var val = value.littleEndian
        Swift.withUnsafeBytes(of: &val) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: Int16) {
        var val = value.littleEndian
        Swift.withUnsafeBytes(of: &val) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: Int64) {
        var val = value.littleEndian
        Swift.withUnsafeBytes(of: &val) { append(contentsOf: $0) }
    }
}
