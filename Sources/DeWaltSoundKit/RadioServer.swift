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
    private let lastUpdated: Int?
    /// When the server last heard from the radio. Nil if it never did, or if the server is older than version 1.4.
    public var stateDate: Date? { lastUpdated.map { Date(timeIntervalSince1970: TimeInterval($0)) } }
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

    /// The server works and looks for the radio, but cannot reach it. The radio is off or out of range.
    public var radioIsAway: Bool {
        guard configuredRadioID != nil, !shouldResume, availability == .poweredOn else { return false }
        return switch connectionState {
        case .authorized, .authorizationCodeRequired, .awaitingPairingAcknowledgement, .authorizing, .failed: false
        default: true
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

/// Requests go to one explicitly chosen origin. A paired phone reaches the same server through a relay
/// when that origin does not answer. Credentials never follow redirects.
public final class RadioServer: Sendable {
    public struct Failure: LocalizedError {
        public let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
    private struct Reply: Decodable { let radio: ServerSnapshot }
    private struct Problem: Decodable { let reason: String? }
    private struct Health: Decodable { let status: String }
    private let token: String
    private let session: URLSession
    private let relaySession: URLSession?
    private let routes = RouteSelector()
    /// The address on the home network. It also identifies the server and its token.
    public let origin: URL
    public let remote: RemotePairing?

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

    public init(address: String, token: String, remote: RemotePairing? = nil) throws {
        origin = try Self.endpoint(address)
        self.token = token
        self.remote = remote
        session = Self.session(cellular: false)
        relaySession = remote.map { _ in Self.session(cellular: true) }
    }

    deinit {
        session.invalidateAndCancel()
        relaySession?.invalidateAndCancel()
    }

    private static func session(cellular: Bool) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.allowsCellularAccess = cellular
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        // The relay itself waits twelve seconds for the server.
        config.timeoutIntervalForRequest = cellular ? 15 : 10
        config.timeoutIntervalForResource = 20
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }

    /// The route that answered last, or nil before the first answer or without a pairing.
    public var route: ServerRoute? {
        get async { await routes.current }
    }

    private func send(_ path: String, body: Data? = nil) async throws -> Data {
        guard let remote else { return try checked(await direct(path, body: body)) }
        var retried = false
        while true {
            let route = await routes.select { [self] route in
                await route == .home ? isHome() : (try? relayed("health", via: remote))?.status == 200
            }
            try Task.checkCancellation()
            guard let route else {
                // Asking again tells why the relay route failed, for example a removed pairing.
                _ = try await relayed("health", via: remote)
                throw Failure("The server does not answer. Try again.")
            }
            let response: RemoteAccess.Response
            do {
                response = try await route == .home ? direct(path, body: body) : relayed(path, body: body, via: remote)
            } catch {
                if Task.isCancelled || error is CancellationError { throw error }
                await routes.forget()
                // Only repeat a command that certainly never reached the server.
                let unsent: [URLError.Code] = [.notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost]
                let safe = body == nil || (error as? URLError).map { unsent.contains($0.code) } == true
                guard safe, !retried else { throw error }
                retried = true
                continue
            }
            return try checked(response)
        }
    }

    /// Checked without the token. Another device can have the same local address on a different network.
    private func isHome() async -> Bool {
        guard let response = try? await direct("health", timeout: 5), response.status == 200 else { return false }
        return (try? JSONDecoder().decode(Health.self, from: response.body))?.status == "ok"
    }

    private func direct(_ path: String, body: Data? = nil, timeout: TimeInterval = 10) async throws -> RemoteAccess.Response {
        var request = URLRequest(url: origin.appending(path: path), timeoutInterval: timeout)
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if !token.isEmpty { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        }
        let (data, response) = try await session.data(for: request)
        return .init(status: (response as? HTTPURLResponse)?.statusCode ?? 0, body: data)
    }

    private func relayed(_ path: String, body: Data? = nil, via remote: RemotePairing) async throws -> RemoteAccess.Response {
        guard let relaySession else { throw CancellationError() }
        let key = RemoteAccess.Key(rawRepresentation: remote.key, device: remote.device)
        let message = RemoteAccess.Request(path: path, body: body)
        var request = URLRequest(url: remote.relay.appending(path: "v1/" + remote.room), timeoutInterval: 15)
        request.httpMethod = "POST"
        request.httpBody = try key.seal(message)
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await relaySession.data(for: request)
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200: break
        case 403: throw Failure("The Raspberry Pi refused this device. Pair it again at home, and check that its date and time are correct.")
        case 429: throw Failure("Too many requests. Wait a moment.")
        case 503: throw Failure("The Raspberry Pi is not connected to the internet.")
        case 504: throw Failure("The Raspberry Pi did not answer.")
        default: throw Failure("Remote access is unavailable. Try again later.")
        }
        guard let answer = try? key.openResponse(data, to: message.id) else {
            throw Failure("The answer did not come from your Raspberry Pi.")
        }
        return answer
    }

    private func checked(_ response: RemoteAccess.Response) throws -> Data {
        guard (200...299).contains(response.status) else {
            if response.status == 401 { throw Failure("Check the API token in server settings.") }
            let problem = try? JSONDecoder().decode(Problem.self, from: response.body)
            throw Failure(problem?.reason ?? "Server returned HTTP \(response.status).")
        }
        return response.body
    }

    // MARK: Remote access, managed on the home network only

    private func manage<Answer: Decodable>(_ path: String, _ body: some Encodable) async throws -> Answer {
        let response: RemoteAccess.Response
        do {
            response = try await direct(path, body: JSONEncoder().encode(body))
        } catch is URLError {
            throw Failure("Connect to your home network to manage remote access.")
        }
        if response.status == 404 { throw Failure("Update the Raspberry Pi server to use remote access.") }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Answer.self, from: checked(response))
    }

    public func pair(relay: URL, name: String) async throws -> RemotePairing {
        let pairing = RemoteAccess.Pairing()
        let answer: RemotePairingResponse = try await manage("remote/pair",
            RemotePairingRequest(relay: relay, name: name, publicKey: pairing.publicKey))
        let key = try pairing.key(with: answer.publicKey, room: answer.room, device: answer.device)
        return RemotePairing(relay: relay, room: answer.room, device: answer.device, key: key.rawRepresentation)
    }

    public func remoteStatus() async throws -> RemoteStatus {
        try await manage("remote/status", [String: Int]())
    }

    public func unpair(_ device: UUID) async throws -> RemoteStatus {
        try await manage("remote/unpair", ["device": device])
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
