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
import os

@MainActor
final class AudioSessionManager {
    static let shared = AudioSessionManager()

    private let log = Logger(subsystem: "com.pluralreality.omi", category: "AudioSession")
    private var audioEngine: AVAudioEngine?
    private var silentPlayer: AVAudioPlayerNode?

    private init() {}

    /// Configure AVAudioSession for background operation and start silent playback.
    /// Call this once at app launch (or when BLE connection is established).
    func activate() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            log.info("AVAudioSession activated with .playback category")
        } catch {
            log.error("Failed to configure AVAudioSession: \(error.localizedDescription)")
            return
        }
        startSilentPlayback()
    }

    func deactivate() {
        audioEngine?.stop()
        audioEngine = nil
        silentPlayer = nil

        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            log.info("AVAudioSession deactivated")
        } catch {
            log.error("Failed to deactivate AVAudioSession: \(error.localizedDescription)")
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
}
