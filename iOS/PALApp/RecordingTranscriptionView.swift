//
//  RecordingTranscriptionView.swift
//  PALApp
//
//  Created by Eric Bariaux on 18/06/2024.
//

import SwiftData
import SwiftUI
import Speech

@MainActor
struct RecordingTranscriptionView: View {

    var recording: Recording

    // Locale.current.identifier = en_BE
    // Locale.current.language.minimalIdentifier = en-BE
    @State var recognizerLocale = Locale.current.language.minimalIdentifier
    @State var transcribing = false
    @State var transcribedText = ""

    @State var task: SFSpeechRecognitionTask?

    let preferredLocales: [LocaleInfo] = Locale.preferredLanguages.compactMap { locale in
        Locale.current.localizedString(forIdentifier: locale).map { LocaleInfo(identifier: locale, name: $0) }
    }

    var body: some View {
        VStack {
            Picker("Select language for recognition", selection: $recognizerLocale) {
                ForEach(preferredLocales) {
                    Text($0.name)
                        .tag($0.identifier)
                }
            }
            // TODO: way to select from Locale.availableIdentifiers

            HStack {
                Spacer()
                Button(transcribing ? "Stop" : "Start") {
                    transcribing ? stopTranscribing() : transcribe()
                }
                Spacer()
                if transcribing {
                    ProgressView()
                }
                Spacer()
            }

            Text(transcribedText)
                .padding(10)

            Spacer()
        }
        .padding(.top, 10)
    }

    func transcribe() {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: recognizerLocale)) else { return }

        Task { await SFSpeechRecognizer.hasAuthorizationToRecognize() }

        // TODO: proper interaction with the user when on-device recognition is unsupported
        guard recognizer.supportsOnDeviceRecognition else { return }
        transcribing = true

        recognizer.defaultTaskHint = .dictation

        let request = SFSpeechURLRecognitionRequest(url: recording.fileURL)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false

        task = recognizer.recognitionTask(with: request) { result, error in
            guard error == nil, let result else { return }
            guard result.isFinal else { return }
            Task { @MainActor in
                transcribedText = result.bestTranscription.formattedString
                transcribing = false
            }
        }
    }

    func stopTranscribing() {
        task?.cancel()
        task = nil
        transcribing = false
    }
}

extension SFSpeechRecognizer {
    static func hasAuthorizationToRecognize() async -> Bool {
        await withCheckedContinuation { continuation in
            requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
    }
}

struct LocaleInfo: Identifiable {
    let identifier: String
    let name: String

    var id: String { identifier }
}

#Preview {
    do {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: Recording.self, configurations: config)
        let example = Recording(filename: "test.wav")
        return RecordingTranscriptionView(recording: example)
            .modelContainer(container)
    } catch {
        fatalError("Failed to create model container.")
    }
}
