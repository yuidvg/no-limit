//
//  RecorderView.swift
//  PALApp
//
//  Created by Eric Bariaux on 05/05/2024.
//

import SwiftData
import SwiftUI

struct RecorderView: View {
    @Environment(\.modelContext) var modelContext

    @ObservedObject var wearable: WearableDevice
    @ObservedObject var recordingManager: RecordingManager

    var body: some View {
        switch wearable.status {
        case .ready:
            HStack {
                Button {
                    recordingManager.isRecording
                        ? stopRecording()
                        : startRecording()
                } label: {
                    RecordingButton(isRecording: recordingManager.isRecording)
                }
                if recordingManager.isRecording {
                    VStack(spacing: 12) {
                        TimelineView(.periodic(from: .now, by: 0.1)) { context in
                            Text(formatElapsedTime(recordingManager.sessionElapsed(at: context.date)))
                                .font(Font.largeTitle.monospacedDigit())
                        }
                        if let snapshot = recordingManager.observation?.latestSnapshot {
                            RecordingProjectionSummaryView(
                                snapshot: snapshot,
                                showsSessionElapsed: false
                            )
                        }
                    }
                }
            }
        case .error(let message):
            Text(message)
        }
    }

    private func startRecording() {
        recordingManager.startRecording()
    }

    private func stopRecording() {
        recordingManager.stopRecording(modelContext: modelContext)
    }
}

struct RecordingButton: View {

    var isRecording: Bool

    var body: some View {
        ZStack {
            Color.gray
                .frame(width: 40, height: 40)
                .clipShape(.circle)
            Color.white
                .frame(width: 36, height: 36)
                .clipShape(.circle)
            let size = isRecording ? 20.0 : 32.0
            Color.red
                .frame(width: size, height: size)
                .clipShape(isRecording ? AnyShape(RoundedRectangle(cornerRadius: 5)) : AnyShape(Circle()))
        }
    }

}

 #Preview {
     do {
         let config = ModelConfiguration(isStoredInMemoryOnly: true)
         let container = try ModelContainer(for: Recording.self, configurations: config)
         let example = Recording(filename: "test.wav")
         return RecordingView(recording: example)
             .modelContainer(container)
     } catch {
         fatalError("Failed to create model container.")
     }
 }

private func formatElapsedTime(_ elapsed: TimeInterval) -> String {
    Duration(timeInterval: elapsed).formatted(
        .time(
            pattern: Duration.TimeFormatStyle.Pattern.minuteSecond(
                padMinuteToLength: 2,
                fractionalSecondsLength: 2
            )
        )
    )
}
