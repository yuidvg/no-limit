//
//  ChunkUploadService.swift
//  noli
//
//  Uploads 60-second .opus chunk files to the transcription server.
//  Sequential uploads, exponential backoff retry, persistence across restarts.
//

import Foundation
import os

/// Metadata for a pending chunk upload, persisted as JSON.
struct PendingChunk: Codable, Sendable {
    let sessionID: UUID
    let index: Int
    let startDate: Date
    let endDate: Date
    let filePath: String
    let frameCount: Int
    let duration: TimeInterval
    let sampleRate: UInt32

    var fileURL: URL { URL(fileURLWithPath: filePath) }
    var fileExists: Bool { FileManager.default.fileExists(atPath: filePath) }
}

@MainActor
final class ChunkUploadService: ObservableObject {
    private let log = Logger(subsystem: "com.pluralreality.omi", category: "ChunkUpload")

    @Published private(set) var uploadedCount = 0
    @Published private(set) var pendingCount = 0
    @Published private(set) var isUploading = false

    private var queue: [PendingChunk] = []
    private var currentRetry = 0
    private var isActive = true

    /// Server base URL — nil means no server configured, chunks accumulate on disk.
    var serverBaseURL: URL?

    static let maxRetries = 3

    private static let manifestURL: URL =
        ChunkAssembler.chunkDirectory.appendingPathComponent("pending.json")

    // MARK: - Lifecycle

    init() {
        recoverPendingChunks()
    }

    /// Enqueue a chunk for upload. Called by ChunkAssembler.onChunkReady.
    func enqueue(_ chunk: ChunkFile, sampleRate: UInt32) {
        let pending = PendingChunk(
            sessionID: chunk.sessionID,
            index: chunk.index,
            startDate: chunk.startDate,
            endDate: chunk.endDate,
            filePath: chunk.fileURL.path,
            frameCount: chunk.frameCount,
            duration: chunk.duration,
            sampleRate: sampleRate
        )
        queue.append(pending)
        pendingCount = queue.count
        persistManifest()

        log.info("[Upload] enqueued chunk \(chunk.index) (pending: \(self.queue.count))")
        FileLogger.shared.log("enqueued chunk \(chunk.index) (pending: \(self.queue.count))", category: "Upload")
        uploadNext()
    }

    /// Resume uploading — call when returning to foreground.
    func drainQueue() {
        isActive = true
        uploadNext()
    }

    /// Pause uploading — call when entering background.
    func pause() {
        isActive = false
    }

    // MARK: - Upload

    private func uploadNext() {
        guard isActive, !isUploading, let chunk = queue.first else { return }

        guard let baseURL = serverBaseURL else {
            log.info("[Upload] no server configured, \(self.queue.count) chunks waiting")
            return
        }

        guard chunk.fileExists else {
            log.warning("[Upload] chunk file missing, skipping: \(chunk.filePath)")
            dequeueFirst()
            uploadNext()
            return
        }

        isUploading = true
        currentRetry = 0
        attemptUpload(chunk: chunk, baseURL: baseURL)
    }

    private func attemptUpload(chunk: PendingChunk, baseURL: URL) {
        let url = baseURL.appendingPathComponent("api/chunks")

        guard let body = try? Data(contentsOf: chunk.fileURL) else {
            log.error("[Upload] failed to read chunk file: \(chunk.filePath)")
            handleUploadFailure(chunk: chunk, baseURL: baseURL)
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("audio/ogg", forHTTPHeaderField: "Content-Type")
        request.setValue(chunk.sessionID.uuidString, forHTTPHeaderField: "X-Session-ID")
        request.setValue(String(chunk.index), forHTTPHeaderField: "X-Chunk-Index")
        request.setValue(Self.iso8601(chunk.startDate), forHTTPHeaderField: "X-Chunk-Start")
        request.setValue(Self.iso8601(chunk.endDate), forHTTPHeaderField: "X-Chunk-End")
        request.setValue(String(chunk.sampleRate), forHTTPHeaderField: "X-Sample-Rate")
        request.httpBody = body

        let retry = currentRetry
        log.info("[Upload] uploading chunk \(chunk.index) (attempt \(retry + 1))")

        URLSession.shared.dataTask(with: request) { [weak self] _, response, error in
            let resp = response
            let err = error
            Task { @MainActor in
                self?.handleResponse(chunk: chunk, baseURL: baseURL, response: resp, error: err)
            }
        }.resume()
    }

    private func handleResponse(
        chunk: PendingChunk, baseURL: URL,
        response: URLResponse?, error: Error?
    ) {
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0

        guard error == nil, (200..<300).contains(statusCode) else {
            let reason = error?.localizedDescription ?? "HTTP \(statusCode)"
            log.warning("[Upload] chunk \(chunk.index) failed: \(reason)")
            handleUploadFailure(chunk: chunk, baseURL: baseURL)
            return
        }

        log.info("[Upload] chunk \(chunk.index) uploaded successfully")
        FileLogger.shared.log("chunk \(chunk.index) uploaded", category: "Upload")

        // Delete the uploaded file
        try? FileManager.default.removeItem(at: chunk.fileURL)

        isUploading = false
        uploadedCount += 1
        dequeueFirst()
        uploadNext()
    }

    private func handleUploadFailure(chunk: PendingChunk, baseURL: URL) {
        currentRetry += 1
        guard currentRetry <= Self.maxRetries else {
            log.error("[Upload] chunk \(chunk.index) failed after \(Self.maxRetries) retries, parking")
            FileLogger.shared.log("chunk \(chunk.index) parked after \(Self.maxRetries) retries", category: "Upload")
            isUploading = false
            // Move failed chunk to end of queue
            dequeueFirst()
            queue.append(chunk)
            pendingCount = queue.count
            persistManifest()
            return
        }

        let delay = pow(2.0, Double(currentRetry))
        log.info("[Upload] retrying chunk \(chunk.index) in \(delay)s (attempt \(self.currentRetry + 1))")

        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.attemptUpload(chunk: chunk, baseURL: baseURL)
        }
    }

    private func dequeueFirst() {
        guard !queue.isEmpty else { return }
        queue.removeFirst()
        pendingCount = queue.count
        persistManifest()
    }

    // MARK: - Persistence

    private func persistManifest() {
        try? FileManager.default.createDirectory(
            at: ChunkAssembler.chunkDirectory, withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        (try? encoder.encode(queue))
            .map { try? $0.write(to: Self.manifestURL) }
    }

    private func recoverPendingChunks() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let recovered = (try? Data(contentsOf: Self.manifestURL))
            .flatMap { try? decoder.decode([PendingChunk].self, from: $0) }
            ?? []

        // Keep only chunks whose files still exist
        queue = recovered.filter(\.fileExists)
        pendingCount = queue.count

        guard !queue.isEmpty else { return }
        log.info("[Upload] recovered \(self.queue.count) pending chunks")
        FileLogger.shared.log("recovered \(self.queue.count) pending chunks", category: "Upload")
    }

    // MARK: - Helpers

    private static let formatter: ISO8601DateFormatter = {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fmt
    }()

    private static func iso8601(_ date: Date) -> String {
        formatter.string(from: date)
    }
}
