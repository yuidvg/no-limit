//
//  RecordingManager.swift
//  PALApp
//
//  Created by Eric Bariaux on 29/04/2024.
//

import Combine
import Foundation
import SwiftData

class RecordingManager: ObservableObject {

    var wearable: WearableDevice?
    private var friend: Friend? { wearable as? Friend }

    /// The active recording pipeline — nil when not recording.
    /// Pipeline existence IS the recording state. No separate `isRecording` flag.
    @Published var pipeline: RecordingPipeline?

    /// Observe pipeline.isRecording for SwiftUI bindings.
    var isRecording: Bool { pipeline?.isRecording ?? false }

    var currentRecording: Recording?

    /// BLEManager reference — needed to wire pipeline to valueChanges.
    weak var bleManager: BLEManager?

    private var pipelineObserver: AnyCancellable?

    static func getDocumentsDirectory() -> URL {
        let paths = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
        return paths[0]
    }

    func createRecording() -> Recording {
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyyMMdd_HHmmss"
        let timestamp = dateFormatter.string(from: Date())
        return Recording(filename: "Recording_\(timestamp).wav")
    }

    private func add(modelContext: ModelContext, recording: Recording) {
        modelContext.insert(recording)
    }

    func listRecordings(modelContext: ModelContext) {
        let fm = FileManager.default
        do {
            print("From DB")
            let descriptor = FetchDescriptor<Recording>()
            let recordings = try modelContext.fetch(descriptor)
            recordings.forEach { print("Recording \($0.id): \($0.filename)") }
            print("From FS")
            let files = try fm.contentsOfDirectory(atPath: Self.getDocumentsDirectory().path())
            files.forEach { print(Self.getDocumentsDirectory().appendingPathComponent($0)) }
        } catch {
            print(error.localizedDescription)
        }
    }

    func syncDatabase(modelContext: ModelContext) {
        let fm = FileManager.default
        do {
            let files = try fm.contentsOfDirectory(atPath: Self.getDocumentsDirectory().path())
            try files.forEach { filename in
                let descriptor = FetchDescriptor<Recording>(
                    predicate: #Predicate { $0.filename == filename }
                )
                let recordings = try modelContext.fetch(descriptor)
                guard recordings.isEmpty else { return }
                print("Missing DB entry \(filename)")
                let recording = Recording(filename: filename)
                recording.readInfo()
                modelContext.insert(recording)
            }
        } catch {
            print(error.localizedDescription)
        }
    }

    func removeRecording(modelContext: ModelContext, recording: Recording) {
        do {
            modelContext.delete(recording)
            try FileManager.default.removeItem(at: recording.fileURL)
        } catch {
            print(error.localizedDescription)
        }
    }

    // MARK: - Pipeline Lifecycle

    func startRecording() {
        guard let friend, let codecType = friend.codec, let bleManager else { return }
        let recording = createRecording()
        currentRecording = recording

        guard let newPipeline = RecordingPipeline(
            source: bleManager.valueChanges,
            audioUUID: Friend.audioCharacteristicUUID,
            recording: recording,
            codecType: codecType
        ) else {
            currentRecording = nil
            return
        }

        pipeline = newPipeline
        friend.enableAudioNotify()

        // Forward pipeline's isRecording changes to trigger @Published objectWillChange
        pipelineObserver = newPipeline.$isRecording
            .sink { [weak self] _ in self?.objectWillChange.send() }
    }

    func stopRecording(modelContext: ModelContext) {
        friend?.disableAudioNotify()
        pipeline?.end()
        pipeline = nil
        pipelineObserver = nil
        currentRecording.map { add(modelContext: modelContext, recording: $0) }
        currentRecording = nil
    }

    /// BLE disconnected — close the gate, pipeline stays alive
    func handleDisconnect() {
        pipeline?.suspend()
    }

    /// BLE reconnected — open the gate, re-enable audio notify
    func handleReconnect(device: WearableDevice) {
        guard let friend = device as? Friend else { return }
        guard pipeline != nil else { return }
        pipeline?.resume()
        friend.enableAudioNotify()
    }
}
