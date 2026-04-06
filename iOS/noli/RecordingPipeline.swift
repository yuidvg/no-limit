//
//  RecordingPipeline.swift
//  PALApp
//
//  Combine stream pipeline for recording audio from BLE.
//
//  Architecture: The recording lifecycle is not a state machine.
//  It is a data flow pipeline gated by BLE connectivity.
//
//    valueChanges
//      |> filter(audioUUID)
//      |> map(parseHeader)
//      |> scan(reassembleFrame)     — emits completed frames
//      |> collect(batchSize)        — batches for I/O efficiency
//      |> sink(flushToWAV)
//
//  "Recording" = pipeline subscription exists.
//  "Suspended" = gate closed (no data flows, subscription alive).
//  "Idle" = no subscription.
//

import Combine
import CoreBluetooth
import Foundation
import os

// MARK: - Pipe Operator

precedencegroup PipeForward {
    associativity: left
    higherThan: AssignmentPrecedence
}
infix operator |>: PipeForward
func |> <A, B>(lhs: A, rhs: (A) -> B) -> B { rhs(lhs) }

// MARK: - Pure Data Types

/// Parsed BLE audio packet header — value type, no mutation.
struct ParsedPacketHeader: Sendable {
    let packetNumber: UInt16
    let index: UInt8
    let payload: Data
}

/// Accumulator for `scan`: carries the in-progress frame across ticks.
/// `emitted` is the frame completed on *this* tick (at most one), or nil.
struct FrameAccumulator: Sendable {
    let counter: PacketCounter
    let inProgress: AudioPacket?
    let emitted: AudioPacket?
    let packetGap: PacketGapObservation?

    static let empty = FrameAccumulator(counter: PacketCounter(), inProgress: nil, emitted: nil, packetGap: nil)
}

struct PacketGapObservation: Sendable {
    let expected: UInt16
    let actual: UInt16
}

// MARK: - Pure Transform Functions

/// Parse raw BLE data into a typed header. Returns nil for malformed packets.
private func parsePacketHeader(_ data: Data) -> ParsedPacketHeader? {
    guard data.count >= 3 else { return nil }
    let packetNumber = data.withUnsafeBytes { $0.load(as: UInt16.self) }
    let index = data.advanced(by: 2).withUnsafeBytes { $0.load(as: UInt8.self) }
    return ParsedPacketHeader(
        packetNumber: UInt16(littleEndian: packetNumber),
        index: UInt8(littleEndian: index),
        payload: data.advanced(by: 3)
    )
}

/// Fold function for `scan`: accumulate fragments, emit completed frames.
///
/// index == 0 → previous inProgress frame is complete (emit it), start new frame.
/// index > 0 → append payload to inProgress frame, emit nothing.
///
/// Pure: (Accumulator, Header) → Accumulator
private func accumulateFrame(_ acc: FrameAccumulator, _ header: ParsedPacketHeader) -> FrameAccumulator {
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
            emitted: acc.inProgress,   // previous frame is now complete
            packetGap: packetGap
          )
        : FrameAccumulator(
            counter: nextCounter,
            inProgress: acc.inProgress |> { frame in
                var nextFrame = frame
                nextFrame?.append(data: header.payload)
                return nextFrame
            },
            emitted: nil,              // no frame completed this tick
            packetGap: packetGap
        )
}

// MARK: - Recording Pipeline

/// The pipeline — constructed on recording start, cancelled on stop.
/// Not a stateful object. It is a subscription handle + gate.
///
/// Opus codecs: frames are buffered in memory. File materialization is
/// deferred to tearDown — no file is created if zero packets arrive.
/// Non-Opus codecs (PCM/MuLaw): decode and write to WAV incrementally.
final class RecordingPipeline: ObservableObject {
    private let log = Logger(subsystem: "com.pluralreality.omi", category: "RecordingPipeline")

    /// Gate: when false, audio packets are dropped (BLE disconnected).
    /// The pipeline subscription stays alive — only the data flow pauses.
    let connected = CurrentValueSubject<Bool, Never>(true)

    /// Published for SwiftUI observation.
    @Published private(set) var isRecording = false

    private var subscription: AnyCancellable?
    private let recording: Recording
    private let codec: Codec
    private let isOpus: Bool

    /// Opus lazy-materialization buffer — raw Opus frame data accumulated in memory.
    /// Only non-nil for Opus codecs; non-Opus writes incrementally via Recording.append.
    private var opusFrameBuffer: [Data]?

    private static let batchSize = 100

    /// Construct and immediately activate the pipeline.
    init?(
        source: PassthroughSubject<(CBUUID, Data), Error>,
        audioUUID: CBUUID,
        recording: Recording,
        codecType: Friend.FriendCodec,
        onChunkCaptured: ((RecordingChunkMetrics, Date) -> Void)? = nil,
        onPacketGapObserved: ((PacketGapObservation, Date) -> Void)? = nil
    ) {
        self.recording = recording
        self.isOpus = codecType.isOpus

        guard let codec = try? codecType.codec else {
            log.error("Failed to initialize codec")
            return nil
        }
        self.codec = codec

        // Effect boundary — bifurcate on codec type.
        // Opus: defer file creation (lazy materialization). Buffer in memory.
        // Non-Opus: open file immediately for incremental WAV writes.
        guard isOpus || recording.startRecording(usingCodec: codec, isOpus: false) else {
            log.error("Failed to open recording file for non-Opus codec")
            return nil
        }
        opusFrameBuffer = isOpus ? [] : nil

        isRecording = true

        // Build the pipeline — pure transforms composed via Combine operators.
        subscription = source
            // 1. Filter: only audio characteristic
            .filter { (uuid, _) in uuid == audioUUID }
            // 2. Extract data
            .map { (_, data) in data }
            // 3. Gate: drop packets while disconnected.
            //    Read connected.value directly — no combineLatest needed,
            //    avoiding the Error/Never failure type mismatch.
            .filter { [connected] _ in connected.value }
            // 4. Parse header (drop malformed)
            .compactMap(parsePacketHeader)
            // 5. Reassemble: scan emits accumulator per tick
            .scan(FrameAccumulator.empty, accumulateFrame)
            .handleEvents(receiveOutput: { acc in
                acc.packetGap.map { onPacketGapObserved?($0, Date()) }
            })
            // 6. Extract the single completed frame (if any)
            .compactMap(\.emitted)
            // 7. Batch for I/O efficiency
            .collect(Self.batchSize)
            // 8. Sink: buffer (Opus) or write (non-Opus)
            .sink(
                receiveCompletion: { [weak self] completion in
                    guard let self else { return }
                    switch completion {
                    case .finished:
                        self.log.info("Pipeline completed normally")
                    case .failure(let error):
                        self.log.error("Pipeline error: \(error.localizedDescription)")
                    }
                    _ = self.tearDown()
                },
                receiveValue: { [weak self] frames in
                    guard let self else { return }
                    let now = Date()
                    if self.isOpus {
                        self.bufferOpusFrames(frames, onChunkCaptured: onChunkCaptured, at: now)
                    } else {
                        self.writeIncrementally(frames, onChunkCaptured: onChunkCaptured, at: now)
                    }
                }
            )

        let opusMode = isOpus
        log.info("Recording pipeline activated (opus=\(opusMode))")
    }

    // MARK: - Sink Strategies

    /// Opus path: accumulate raw frames in memory, emit chunk metrics without touching disk.
    private func bufferOpusFrames(
        _ packets: [AudioPacket],
        onChunkCaptured: ((RecordingChunkMetrics, Date) -> Void)?,
        at now: Date
    ) {
        let frames = packets.map(\.packetData)
        opusFrameBuffer?.append(contentsOf: frames)
        let sampleCount = packets.count * 320  // 20ms × sampleRate/1000
        let metrics = RecordingChunkMetrics(
            byteCount: frames.reduce(0) { $0 + $1.count },
            sampleCount: sampleCount,
            sampleRate: codec.sampleRate
        )
        onChunkCaptured?(metrics, now)
    }

    /// Non-Opus path: decode and write to WAV file incrementally.
    private func writeIncrementally(
        _ frames: [AudioPacket],
        onChunkCaptured: ((RecordingChunkMetrics, Date) -> Void)?,
        at now: Date
    ) {
        _ = recording
            .append(packets: frames)
            .map { onChunkCaptured?($0, now) }
    }

    /// Suspend: close the gate. Pipeline stays alive, buffer stays intact.
    func suspend() {
        connected.send(false)
        log.info("Pipeline suspended (gate closed)")
    }

    /// Resume: open the gate and allow the next sequence gap.
    func resume() {
        connected.send(true)
        log.info("Pipeline resumed (gate opened)")
    }

    /// End: cancel subscription, materialize file (Opus) or close file (non-Opus).
    func end() -> RecordingExportSummary? {
        tearDown()
    }

    private func tearDown() -> RecordingExportSummary? {
        guard isRecording else {
            subscription?.cancel()
            subscription = nil
            return nil
        }

        let summary: RecordingExportSummary? = isOpus
            ? opusFrameBuffer.flatMap { recording.writeAllFrames($0, usingCodec: codec) }
            : recording.closeRecording()

        opusFrameBuffer = nil
        subscription?.cancel()
        subscription = nil
        isRecording = false
        let opusMode = isOpus
        let didMaterialize = summary != nil
        log.info("Pipeline torn down (opus=\(opusMode), materialized=\(didMaterialize))")
        return summary
    }

    deinit {
        subscription?.cancel()
    }
}
