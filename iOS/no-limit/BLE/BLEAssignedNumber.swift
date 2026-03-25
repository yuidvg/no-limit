//
//  BLEAssignedNumber.swift
//  PALApp
//
//  Created by Eric Bariaux on 23/05/2024.
//

import Foundation
import CoreBluetooth

enum BatteryService {
    public static var serviceUUID: CBUUID { CBUUID(string: "0x180F") }
    
    public static var batteryLevelCharacteristicUUID: CBUUID { CBUUID(string: "0x2A19") }
    public static var batteryLevelStatusCharacteristicUUID: CBUUID { CBUUID(string: "0x2BED") }
}
