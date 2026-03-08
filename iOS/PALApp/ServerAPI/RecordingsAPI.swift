//
//  RecordingsAPI.swift
//  PALApp
//
//  Created by Eric Bariaux on 19/07/2024.
//

import Foundation
import os

enum RecordingAPIError: Error {
    case invalidURL(String)
    case unexpectedStatusCode(Int)
}

struct RecordingsAPI {
    let serverName: String
    private let log = Logger(subsystem: "be.nelcea.PALApp", category: "API")
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private func recordingURL(_ recording: Recording, suffix: String = "") throws -> URL {
        guard var components = URLComponents(string: "http://\(serverName)") else {
            throw RecordingAPIError.invalidURL(serverName)
        }
        components.path = "/recordings/\(recording.id)\(suffix)"
        guard let url = components.url else {
            throw RecordingAPIError.invalidURL(serverName)
        }
        return url
    }

    private func checkExistence(url: URL, method: String = "GET") async throws -> Bool {
        var request = URLRequest(url: url)
        request.httpMethod = method
        let (_, response) = try await URLSession.shared.data(for: request)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard [200, 404].contains(statusCode) else {
            throw RecordingAPIError.unexpectedStatusCode(statusCode)
        }
        return statusCode == 200
    }

    func doesRecordingExistOnServer(recording: Recording) async throws -> Bool {
        let url = try recordingURL(recording)
        return try await checkExistence(url: url)
    }

    func pushRecording(recording: Recording) async throws {
        let url = try recordingURL(recording)
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try encoder.encode(recording.toDTO())
        let _ = try await URLSession.shared.data(for: request)
    }

    func doesAudioExistOnServer(recording: Recording) async throws -> Bool {
        let url = try recordingURL(recording, suffix: "/audio")
        return try await checkExistence(url: url, method: "HEAD")
    }

    func pushAudio(recording: Recording) async throws {
        let url = try recordingURL(recording, suffix: "/audio")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("audio/wav", forHTTPHeaderField: "Content-Type")
        request.httpBody = try Data(contentsOf: recording.fileURL)
        let _ = try await URLSession.shared.data(for: request)
    }
}
