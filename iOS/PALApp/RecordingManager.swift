//
//  RecordingManager.swift
//  PALApp
//
//  Created by Eric Bariaux on 29/04/2024.
//

import Foundation
import SwiftData
import os

// TODO: with SwiftData, what's now the role of RecordingManager

class RecordingManager: ObservableObject {
    private let log = Logger(subsystem: "be.nelcea.PALApp", category: "RecordingManager")

    var wearable: WearableDevice?
    var device: AudioRecordingDevice? {
        wearable as? AudioRecordingDevice
    }

    var currentRecording: Recording?

    static func getDocumentsDirectory() -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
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
        do {
            let descriptor = FetchDescriptor<Recording>()
            let recordings = try modelContext.fetch(descriptor)
            recordings.forEach { log.debug("Recording \($0.id): \($0.filename)") }

            let files = try FileManager.default.contentsOfDirectory(atPath: Self.getDocumentsDirectory().path())
            files.forEach { log.debug("\(Self.getDocumentsDirectory().appendingPathComponent($0))") }
        } catch {
            log.error("\(error.localizedDescription)")
        }
    }

    func syncDatabase(modelContext: ModelContext) {
        do {
            let files = try FileManager.default.contentsOfDirectory(atPath: Self.getDocumentsDirectory().path())
            try files.forEach { filename in
                let descriptor = FetchDescriptor<Recording>(
                    predicate: #Predicate { $0.filename == filename }
                )
                let recordings = try modelContext.fetch(descriptor)
                guard recordings.isEmpty else { return }
                let recording = Recording(filename: filename)
                recording.readInfo()
                modelContext.insert(recording)
            }
        } catch {
            log.error("\(error.localizedDescription)")
        }
    }

    func removeRecording(modelContext: ModelContext, recording: Recording) {
        do {
            modelContext.delete(recording)
            try FileManager.default.removeItem(at: recording.fileURL)
        } catch {
            log.error("\(error.localizedDescription)")
        }
    }

    func startRecording() {
        guard let device else { return }
        currentRecording = createRecording()
        device.start(recording: currentRecording!)
    }

    // TODO: we're adding in DB only when we stop but file got created ealier
    // how do we manage potential discrepency

    func stopRecording(modelContext: ModelContext) {
        guard let device else { return }
        device.stopRecording()
        guard let r = currentRecording else { return }
        add(modelContext: modelContext, recording: r)
        currentRecording = nil
    }
}
