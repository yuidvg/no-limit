//
//  AudioSessionManager.swift
//  PALApp
//
//  Background audio session maintenance via silent audio playback.
//  Apple DTS has confirmed this technique is acceptable for BLE data collection apps.
//
//  Layer 1 of the 3-layer reliability architecture:
//  Keeps the app alive indefinitely in the background by maintaining
//  an active AVAudioSession with the "audio" background mode.
//

import AVFoundation
import Combine
import os

/// Audio session interruption as a pure value — no side effects.
enum AudioInterruptionEvent: Sendable {
    case began
    case ended(shouldResume: Bool)
}

@MainActor
final class AudioSessionManager: ObservableObject {
    static let shared = AudioSessionManager()

    private let log = Logger(subsystem: "com.pluralreality.omi", category: "AudioSession")
    private var audioEngine: AVAudioEngine?
    private var silentPlayer: AVAudioPlayerNode?
    private var interruptionObserver: AnyCancellable?

    /// Capability signal — true when audio session is active and uninterrupted.
    @Published private(set) var isActive = false

    /// Interruption events as a stream for downstream consumers.
    let interruptions = PassthroughSubject<AudioInterruptionEvent, Never>()

    private init() {}

    /// Configure AVAudioSession for background operation and start silent playback.
    /// Call this once at app launch (or when BLE connection is established).
    func activate() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            isActive = true
            log.info("AVAudioSession activated with .playback category")
        } catch {
            log.error("Failed to configure AVAudioSession: \(error.localizedDescription)")
            return
        }
        startSilentPlayback()
        observeInterruptions()
    }

    func deactivate() {
        interruptionObserver?.cancel()
        interruptionObserver = nil
        audioEngine?.stop()
        audioEngine = nil
        silentPlayer = nil
        isActive = false

        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            log.info("AVAudioSession deactivated")
        } catch {
            log.error("Failed to deactivate AVAudioSession: \(error.localizedDescription)")
        }
    }

    // MARK: - Interruption observation

    private func observeInterruptions() {
        interruptionObserver = NotificationCenter.default
            .publisher(for: AVAudioSession.interruptionNotification)
            .compactMap { [weak self] notification -> AudioInterruptionEvent? in
                self?.parseInterruption(notification)
            }
            .sink { [weak self] event in
                guard let self else { return }
                switch event {
                case .began:
                    self.isActive = false
                    self.log.info("[AudioSession] Interruption began")
                    FileLogger.shared.log("Interruption began", category: "Audio")
                case .ended(let shouldResume):
                    self.isActive = true
                    self.log.info("[AudioSession] Interruption ended, shouldResume=\(shouldResume)")
                    FileLogger.shared.log("Interruption ended, resume=\(shouldResume)", category: "Audio")
                    shouldResume ? self.resumeSilentPlayback() : ()
                }
                self.interruptions.send(event)
            }
    }

    private nonisolated func parseInterruption(
        _ notification: Notification
    ) -> AudioInterruptionEvent? {
        guard let typeValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue)
        else { return nil }

        switch type {
        case .began:
            return .began
        case .ended:
            let optionsValue = notification.userInfo?[
                AVAudioSessionInterruptionOptionKey
            ] as? UInt ?? 0
            let shouldResume = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
                .contains(.shouldResume)
            return .ended(shouldResume: shouldResume)
        @unknown default:
            return nil
        }
    }

    // MARK: - Silent audio loop

    /// Plays inaudible audio to keep the app process alive in the background.
    /// AVAudioEngine generates zero-amplitude samples — no actual sound file needed.
    private func startSilentPlayback() {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)

        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
        engine.connect(player, to: engine.mainMixerNode, format: format)

        // 1-second silent buffer, scheduled to loop forever
        let frameCount: AVAudioFrameCount = 44100
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            log.error("Failed to create silent PCM buffer")
            return
        }
        buffer.frameLength = frameCount
        // Buffer is zero-initialized by default — silence

        do {
            try engine.start()
            player.play()
            player.scheduleBuffer(buffer, at: nil, options: .loops)
            log.info("Silent audio playback started")
        } catch {
            log.error("Failed to start audio engine: \(error.localizedDescription)")
        }

        audioEngine = engine
        silentPlayer = player
    }

    private func resumeSilentPlayback() {
        guard let engine = audioEngine else {
            startSilentPlayback()
            return
        }
        guard !engine.isRunning else { return }
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            try engine.start()
            log.info("Silent audio playback resumed after interruption")
        } catch {
            log.error("Failed to resume audio engine: \(error.localizedDescription)")
        }
    }
}
