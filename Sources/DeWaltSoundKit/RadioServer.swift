#if canImport(Darwin)
import Foundation

public struct ServerSnapshot: Decodable, Sendable {
    public struct Device: Decodable, Sendable {
        let id: UUID
        let name: String
        let rssi: Int?
        public var radio: DiscoveredRadio { .init(id: id, name: name, rssi: rssi ?? -100) }
    }

    private struct Connection: Decodable, Sendable {
        let state, desiredState, bluetoothAvailability: String
        let message: String?
    }
    private struct Equalizer: Decodable, Sendable {
        let bass, middle, treble: UInt8
        let preset: String?
    }
    private struct Details: Decodable, Sendable {
        let source: String?
        let volume, batteryLevel: UInt8?
        let equalizer: Equalizer?
        let isPoweredOn: Bool?
        let modelIdentifier, firmwareVersionIdentifier: String?
        let currentFMStation: FMStation?
        let currentDABStation: DABStation?
        let fmPresets: [FMStation]
        let dabPresets, dabStations: [DABStation]
    }
    private let connection: Connection
    private let state: Details
    public let configuredRadioID: UUID?
    public let connectedRadio: Device?
    public let stateIsLive: Bool
    public var model: String? { state.modelIdentifier }
    public var firmware: String? { state.firmwareVersionIdentifier }
    public var released: Bool { connection.desiredState == "released" }
    public var shouldResume: Bool { configuredRadioID != nil && connection.desiredState != "connected" }
    public var availability: BluetoothAvailability {
        switch connection.bluetoothAvailability {
        case "poweredOn": .poweredOn
        case "poweredOff": .poweredOff
        case "unauthorized": .unauthorized
        case "unsupported": .unsupported
        case "resetting": .resetting
        default: .unknown
        }
    }

    public var connectionState: RadioConnectionState {
        switch connection.state {
        case "connected": .authorized
        case "scanning": .scanning
        case "connecting": .connecting
        case "discoveringServices": .discoveringServices
        case "discoveringCharacteristics": .discoveringCharacteristics
        case "enablingIndications": .enablingIndications
        case "awaitingPairingAcknowledgement": .awaitingPairingAcknowledgement
        case "authorizationCodeRequired": .authorizationCodeRequired
        case "authorizing": .authorizing
        case "disconnecting": .disconnecting
        case "failed": .failed(connection.message ?? "Server Bluetooth connection failed.")
        default: .disconnected
        }
    }

    public var radioState: RadioState {
        let sources: [String: RadioSource] = ["fm": .fm, "dab": .dab, "am": .am,
            "auxiliary": .auxiliary, "bluetooth": .bluetooth, "off": .off]
        let source = state.source.flatMap { sources[$0] }
        let status = state.batteryLevel.map {
            StatusRecord(source: source, rawSource: source?.rawValue ?? 0, submode: 0,
                         batteryLevel: $0, ambiguousStatus: 0, language: 0,
                         dabStationCount: UInt8(clamping: state.dabStations.count))
        }
        let audio = state.volume.flatMap { volume in
            state.equalizer.map { AudioParameters(volume: volume, treble: $0.treble, middle: $0.middle, bass: $0.bass) }
        }
        let presets: [String: EqualizerPreset] = ["indoor": .indoor, "outdoor": .outdoor]
        return RadioState(audioParameters: audio, currentFMStation: state.currentFMStation,
                          fmPresets: state.fmPresets, currentDABStation: state.currentDABStation,
                          dabPresets: state.dabPresets, dabStations: state.dabStations,
                          equalizerPreset: state.equalizer?.preset.flatMap { presets[$0] },
                          status: status, isPoweredOn: state.isPoweredOn)
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// A session is scoped to one explicitly chosen origin. Credentials never follow redirects.
public final class RadioServer: Sendable {
    public struct Failure: LocalizedError {
        public let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
    private struct Reply: Decodable { let radio: ServerSnapshot }
    private struct Problem: Decodable { let reason: String? }
    private let token: String
    private let session: URLSession
    public let origin: URL

    public static func endpoint(_ input: String) throws -> URL {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var parts = URLComponents(string: text.contains("://") ? text : "http://" + text),
              ["http", "https"].contains(parts.scheme), let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              ["", "/"].contains(parts.path), (1...65535).contains(parts.port ?? 8080)
        else { throw Failure("Enter a server name or address such as raspberrypi.local:8080.") }
        parts.path = ""
        if parts.port == nil && parts.scheme == "http" { parts.port = 8080 }
        guard let url = parts.url else { throw Failure("Invalid server address.") }
        return url
    }

    public init(address: String, token: String) throws {
        origin = try Self.endpoint(address)
        self.token = token
        let config = URLSessionConfiguration.ephemeral
        config.allowsCellularAccess = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 20
        session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    private func send(_ path: String, body: Data? = nil) async throws -> Data {
        var request = URLRequest(url: origin.appending(path: path))
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if !token.isEmpty { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else {
            if status == 401 { throw Failure("Check the API token in server settings.") }
            let problem = try? JSONDecoder().decode(Problem.self, from: data)
            throw Failure(problem?.reason ?? "Server returned HTTP \(status).")
        }
        return data
    }

    public func snapshot(validate: Bool = false) async throws -> ServerSnapshot {
        let data = try await send(validate ? "radio/session" : "radio", body: validate ? Data("{}".utf8) : nil)
        return try JSONDecoder().decode(ServerSnapshot.self, from: data)
    }

    public func radios() async throws -> [DiscoveredRadio] {
        try await JSONDecoder().decode([ServerSnapshot.Device].self, from: send("radios")).map(\.radio)
    }

    public func command(_ path: String, _ body: some Encodable & Sendable) async throws -> ServerSnapshot {
        let data = try await send(path, body: JSONEncoder().encode(body))
        return try JSONDecoder().decode(Reply.self, from: data).radio
    }

    public func activity(token: String, remove: Bool) async throws {
        struct Registration: Encodable { let token: String; let remove: Bool }
        _ = try await send("radio/activity", body: JSONEncoder().encode(Registration(token: token, remove: remove)))
    }
}
#endif
