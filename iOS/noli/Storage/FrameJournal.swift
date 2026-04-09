//
//  FrameJournal.swift
//  noli
//
//  Append-only event store for raw codec frames.
//  Frames are the SSOT (events). Ogg/WAV files are projections.
//
//  Binary format: [u16 BE length][frame bytes] repeated.
//  Designed for sequential append + bulk read + truncate.
//

import Foundation

struct FrameJournal {
    let url: URL
    private(set) var frameCount: Int = 0

    init(url: URL) {
        self.url = url
        // Create file if absent; existing file left intact (crash recovery)
        FileManager.default.createFile(atPath: url.path, contents: nil, attributes: nil)
    }

    // MARK: - Append (event persistence)

    mutating func append(_ frames: [Data]) throws {
        let handle = try FileHandle(forWritingTo: url)
        handle.seekToEndOfFile()
        frames.forEach { frame in
            var len = UInt16(frame.count).bigEndian
            handle.write(Data(bytes: &len, count: 2))
            handle.write(frame)
        }
        try handle.close()
        frameCount += frames.count
    }

    // MARK: - Read all (for projection)

    func readAll() throws -> [Data] {
        let raw = try Data(contentsOf: url)
        return parseFrames(raw)
    }

    // MARK: - Clear (consumed events)

    mutating func clear() throws {
        try Data().write(to: url, options: .atomic)
        frameCount = 0
    }

    // MARK: - Recovery (derive frameCount from file)

    mutating func recoverFrameCount() {
        frameCount = (try? Data(contentsOf: url)).map { parseFrames($0).count } ?? 0
    }
}

// MARK: - Pure parser

private func parseFrames(_ data: Data) -> [Data] {
    var frames: [Data] = []
    var offset = data.startIndex
    while offset + 2 <= data.endIndex {
        // Manual byte read — Data slices are not alignment-safe for load(as:)
        let len = Int(data[offset]) << 8 | Int(data[offset + 1])
        offset += 2
        guard offset + len <= data.endIndex else { break }
        frames.append(data[offset..<offset + len])
        offset += len
    }
    return frames
}
