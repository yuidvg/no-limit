//
//  Stopwatch.swift
//  PALApp
//
//  Created by Eric Bariaux on 09/05/2024.
//

import Foundation

@MainActor
class Stopwatch: ObservableObject {

    private var startTime: Date?
    private var timer: Timer?

    let refreshInterval: TimeInterval = 0.01

    @Published var time: TimeInterval = 0.0
    var formattedTime: String {
        Duration(timeInterval: time).formatted(.time(pattern: .minuteSecond(padMinuteToLength: 2, fractionalSecondsLength: 2)))
    }

    func start() {
        timer?.invalidate()
        startTime = Date()
        timer = Timer.scheduledTimer(withTimeInterval: refreshInterval, repeats: true, block: { [self] _ in
            Task { @MainActor in
                self.time = startTime.map { Date().timeIntervalSince($0) } ?? 0.0
            }
        })
    }

    func stop() {
        timer?.invalidate()
        startTime = nil
    }
}

extension Duration {
    init(timeInterval: TimeInterval) {
        let usecondsDuration = timeInterval.truncatingRemainder(dividingBy: 1) * 1_000_000
        self.init(timeval(tv_sec: Int(timeInterval), tv_usec:Int32(usecondsDuration)))
    }
}
