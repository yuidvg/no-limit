//
//  RecorderView.swift → CaptureStatusView
//  noli
//
//  Always-on capture status — no manual start/stop.
//  Recording lifecycle is driven by BLE connection state.
//

import SwiftUI

struct CaptureStatusView: View {
    @ObservedObject var recordingManager: RecordingManager

    var body: some View {
        if recordingManager.isSessionActive {
            VStack(spacing: 12) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(.red)
                        .frame(width: 10, height: 10)
                    TimelineView(.periodic(from: .now, by: 0.1)) { context in
                        Text(formatElapsedTime(recordingManager.sessionElapsed(at: context.date)))
                            .font(Font.largeTitle.monospacedDigit())
                    }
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
