//
//  AuthorizationHandshake.swift
//  dewalt-sound-kit
//

/// The small, transport-independent part of the application authorization handshake.
/// CoreBluetooth timing and writes remain in `RadioBluetoothController`.
struct AuthorizationHandshake: Sendable {

    enum Request: Equatable, Sendable {
        case newConnection
        case savedCode
        case enteredCode
    }

    enum Completion: Equatable, Sendable {
        case codeRequired
        case authorized
    }

    enum Phase: Equatable, Sendable {
        case idle
        case waiting(Request)
        case codeRequired
        case authorized
        case failed
    }

    private(set) var phase: Phase = .idle

    mutating func begin(_ request: Request) throws {
        guard case .waiting = phase else {
            phase = .waiting(request)
            return
        }
        throw RadioBluetoothError.authorizationAlreadyInProgress
    }

    mutating func receive(
        _ status: ConnectivityStatus?,
        rawValue: UInt8
    ) throws -> Completion {
        guard case let .waiting(request) = phase else {
            throw RadioBluetoothError.authorizationAlreadyInProgress
        }
        guard status == .ack else {
            phase = .failed
            throw RadioBluetoothError.authorizationRejected(status, rawValue: rawValue)
        }

        switch request {
        case .newConnection:
            phase = .codeRequired
            return .codeRequired
        case .savedCode, .enteredCode:
            phase = .authorized
            return .authorized
        }
    }

    mutating func fail() {
        phase = .failed
    }

    mutating func timeout() -> RadioBluetoothError {
        phase = .failed
        return .authorizationTimedOut
    }

    mutating func reset() {
        phase = .idle
    }
}
