//
//  Data.swift
//  dewalt-sound-kit
//
//  Created by Damian Van de Kauter on 13/10/2026.
//

import struct Foundation.Data

public extension Data {
    
    var hexadecimalString: String {
        map { String(format: "%02X", $0) }.joined(separator: " ")
    }
}
