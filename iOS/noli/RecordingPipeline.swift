//
//  AudioCapture.swift (file: RecordingPipeline.swift — rename pending)
//
//  Pure functions for BLE audio capture.
//  No classes, no mutable state. Just function composition.
//
//    audioCapturePublisher(source, audioUUID, isGateOpen)
//      = source
//        |> filter(audioUUID)
//        |> filter(gate)
//        |> compactMap(parsePacketHeader)
//        |> scan(accumulateFrame)
//        |> compactMap(\.emitted)
//        |> collect(batchSize)
//

import Combine
import CoreBluetooth
import Foundation

// MARK: - Pipe Operator

precedencegroup PipeForward {
    associativity: left
    higherThan: AssignmentPrecedence
}
infix operator |>: PipeForward
func |> <A, B>(lhs: A, rhs: (A) -> B) -> B { rhs(lhs) }

// MARK: - Pure Data Types

struct ParsedPacketHeader: Sendable {
    let packetNumber: UInt16
    let index: UInt8
    let payload: Data
}

struct FrameAccumulator: Sendable {
    let counter: PacketCounter
    let inProgress: AudioPacket?
    let emitted: AudioPacket?
    let packetGap: PacketGapObservation?

    static let empty = FrameAccumulator(
        counter: PacketCounter(), inProgress: nil, emitted: nil, packetGap: nil
    )
}

struct PacketGapObservation: Sendable {
    let expected: UInt16
    let actual: UInt16
}

// MARK: - Pure Transform Functions

func parsePacketHeader(_ data: Data) -> ParsedPacketHeader? {
    guard data.count >= 3 else { return nil }
    let packetNumber = data.withUnsafeBytes { $0.load(as: UInt16.self) }
    let index = data.advanced(by: 2).withUnsafeBytes { $0.load(as: UInt8.self) }
    return ParsedPacketHeader(
        packetNumber: UInt16(littleEndian: packetNumber),
        index: UInt8(littleEndian: index),
        payload: data.advanced(by: 3)
    )
}

func accumulateFrame(_ acc: FrameAccumulator, _ header: ParsedPacketHeader) -> FrameAccumulator {
    var nextCounter = acc.counter
    let packetGap: PacketGapObservation? = {
        do {
            try nextCounter.checkPacketNumber(header.packetNumber)
            return nil
        } catch let PacketCounterError.invalidSequenceNumber(expected, actual) {
            return PacketGapObservation(expected: expected, actual: actual)
        } catch {
            return nil
        }
    }()

    let newPacket = { () -> AudioPacket in
        var packet = AudioPacket(packetNumber: header.packetNumber)
        packet.append(data: header.payload)
        return packet
    }

    return header.index == 0
        ? FrameAccumulator(
            counter: nextCounter,
            inProgress: newPacket(),
            emitted: acc.inProgress,
            packetGap: packetGap
          )
        : FrameAccumulator(
            counter: nextCounter,
            inProgress: acc.inProgress |> { frame in
                var nextFrame = frame
                nextFrame?.append(data: header.payload)
                return nextFrame
            },
            emitted: nil,
            packetGap: packetGap
        )
}

// MARK: - Publisher Factory (the only public API)

/// Pure function: BLE source → batched audio frame publisher.
/// No classes, no mutable state. Caller owns all downstream state.
func audioCapturePublisher(
    source: PassthroughSubject<(CBUUID, Data), Error>,
    audioUUID: CBUUID,
    isGateOpen: @escaping () -> Bool,
    onPacketGap: ((PacketGapObservation) -> Void)? = nil,
    batchSize: Int = 100
) -> AnyPublisher<[AudioPacket], Never> {
    source
        .filter { (uuid, _) in uuid == audioUUID }
        .map { (_, data) in data }
        .filter { _ in isGateOpen() }
        .compactMap(parsePacketHeader)
        .scan(FrameAccumulator.empty, accumulateFrame)
        .handleEvents(receiveOutput: { acc in
            acc.packetGap.map { onPacketGap?($0) }
        })
        .compactMap(\.emitted)
        .collect(batchSize)
        .catch { _ in Empty<[AudioPacket], Never>() }
        .eraseToAnyPublisher()
}

/// 5 minutes of 20ms Opus frames
let captureSegmentFrameLimit = 15_000
