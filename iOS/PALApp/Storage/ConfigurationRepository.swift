//
//  ConfigurationRepository.swift
//  PALApp
//
//  Created by Eric Bariaux on 05/07/2024.
//

import Foundation
import SwiftData

func getOrCreateConfiguration(modelContext: ModelContext) throws -> Configuration {
    var descriptor = FetchDescriptor<Configuration>()
    descriptor.fetchLimit = 1
    let existing = try modelContext.fetch(descriptor).first
    return existing ?? {
        let config = Configuration()
        modelContext.insert(config)
        return config
    }()
}
