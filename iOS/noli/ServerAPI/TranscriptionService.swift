//
//  TranscriptionService.swift
//  noli
//
//  Polls GET /api/transcripts?session_id=...&after=... every 5 seconds.
//  Incremental: uses latest segment's start_ts as cursor.
//  Pauses when scene goes to background, resumes on foreground.
//
//  Callback-based networking (no async/await). Timer-driven polling.
//

import Foundation
import os

// MARK: - Date decoding (outside @MainActor to avoid Sendable isolation)

nonisolated(unsafe) private let iso8601Fractional: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter
}()

private let transcriptDecoder: JSONDecoder = {
    let jsonDecoder = JSONDecoder()
    jsonDecoder.dateDecodingStrategy = .custom { coder in
        let container = try coder.singleValueContainer()
        let str = try container.decode(String.self)
        guard let date = iso8601Fractional.date(from: str)
                ?? ISO8601DateFormatter().date(from: str)
        else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid date: \(str)"
            )
        }
        return date
    }
    return jsonDecoder
}()

// MARK: - TranscriptionService

@MainActor
final class TranscriptionService: ObservableObject {
    private let log = Logger(subsystem: "com.pluralreality.omi", category: "Transcription")

    @Published private(set) var segments: [TranscriptSegment] = []
    @Published private(set) var isPolling = false

    var serverBaseURL: URL?

    private var sessionID: UUID?
    private var cursor: Date?
    private var timer: Timer?
    private var isActive = false

    private static let pollInterval: TimeInterval = 5

    // MARK: - Lifecycle

    func startPolling(sessionID: UUID) {
        self.sessionID = sessionID
        self.cursor = nil
        self.segments = []
        self.isActive = true
        scheduleTimer()
        log.info("[Transcription] polling started for session \(sessionID)")
    }

    func stopPolling() {
        isActive = false
        cancelTimer()
        sessionID = nil
        log.info("[Transcription] polling stopped")
    }

    func resume() {
        guard sessionID != nil else { return }
        isActive = true
        scheduleTimer()
    }

    func pause() {
        isActive = false
        cancelTimer()
    }

    // MARK: - Timer

    private func scheduleTimer() {
        cancelTimer()
        poll()
        timer = Timer.scheduledTimer(
            withTimeInterval: Self.pollInterval,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
    }

    private func cancelTimer() {
        timer?.invalidate()
        timer = nil
        isPolling = false
    }

    // MARK: - Network

    private func poll() {
        guard isActive,
              let baseURL = serverBaseURL,
              let sessionID
        else { return }

        isPolling = true

        var components = URLComponents(
            url: baseURL.appendingPathComponent("api/transcripts"),
            resolvingAgainstBaseURL: false
        )
        let queryItems = [URLQueryItem(name: "session_id", value: sessionID.uuidString)]
        let afterItem = cursor.map { [URLQueryItem(name: "after", value: iso8601Fractional.string(from: $0))] } ?? []
        components?.queryItems = queryItems + afterItem

        guard let url = components?.url else {
            log.warning("[Transcription] failed to construct URL")
            return
        }

        URLSession.shared.dataTask(with: URLRequest(url: url)) { [weak self] data, response, error in
            Task { @MainActor in
                self?.handleResponse(data: data, response: response, error: error)
            }
        }.resume()
    }

    private func handleResponse(data: Data?, response: URLResponse?, error: Error?) {
        isPolling = false

        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0

        guard error == nil, (200..<300).contains(statusCode), let data else {
            let reason = error?.localizedDescription ?? "HTTP \(statusCode)"
            log.warning("[Transcription] poll failed: \(reason)")
            return
        }

        guard let decoded = try? transcriptDecoder.decode(TranscriptsResponse.self, from: data) else {
            log.warning("[Transcription] failed to decode response")
            return
        }

        guard !decoded.transcripts.isEmpty else { return }

        let existingIDs = Set(segments.map { $0.id })
        let newSegments = decoded.transcripts.filter { !existingIDs.contains($0.id) }

        guard !newSegments.isEmpty else { return }

        let merged = mergeAdjacentSegments(
            (segments + newSegments).sorted(by: { $0.startTs < $1.startTs })
        )
        segments = merged
        cursor = merged.last?.startTs

        log.info("[Transcription] received \(newSegments.count) new segments (total: \(self.segments.count))")
    }
}
