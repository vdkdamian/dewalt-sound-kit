import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// End-to-end encryption between a paired phone and the server. A relay carries the messages, but
/// has no key to read, change or invent them.
public enum RemoteAccess {
    /// Messages older or newer than this are refused.
    public static let tolerance: TimeInterval = 60
    public static let maximumRequestSize = 8 * 1024
    static let deviceSize = 16

    public enum Failure: Error { case invalidMessage }

    public struct Request: Codable, Sendable, Equatable {
        public let id: UUID
        public let time: Date
        public let path: String
        /// A request without a body only reads.
        public let body: Data?

        public init(id: UUID = UUID(), time: Date = Date(), path: String, body: Data? = nil) {
            self.id = id
            self.time = time
            self.path = path
            self.body = body
        }
    }

    public struct Response: Codable, Sendable, Equatable {
        public let status: Int
        public let body: Data

        public init(status: Int, body: Data) {
            self.status = status
            self.body = body
        }
    }

    /// One side of the pairing. Use it once and send the public key over the trusted home network.
    public struct Pairing: Sendable {
        private let key = Curve25519.KeyAgreement.PrivateKey()
        public var publicKey: Data { key.publicKey.rawRepresentation }

        public init() {}

        public func key(with other: Data, room: String, device: UUID) throws -> Key {
            let secret = try key.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: other))
            let master = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(room.utf8),
                                                        sharedInfo: device.data, outputByteCount: 32)
            return Key(rawRepresentation: master.withUnsafeBytes { Data($0) }, device: device)
        }
    }

    /// The shared secret of one paired phone. Each direction has its own key.
    public struct Key: Sendable {
        public let rawRepresentation: Data
        public let device: UUID
        private let requests: SymmetricKey
        private let responses: SymmetricKey

        public init(rawRepresentation: Data, device: UUID) {
            self.rawRepresentation = rawRepresentation
            self.device = device
            func derive(_ purpose: String) -> SymmetricKey {
                HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: rawRepresentation),
                                       info: Data("dewalt-sound remote v1 \(purpose)".utf8), outputByteCount: 32)
            }
            requests = derive("request")
            responses = derive("response")
        }

        /// The message starts with the readable device identifier, so the server can find the key.
        public func seal(_ request: Request) throws -> Data {
            let box = try ChaChaPoly.seal(JSONEncoder().encode(request), using: requests, authenticating: device.data)
            return device.data + box.combined
        }

        public func openRequest(_ message: Data) throws -> Request {
            guard RemoteAccess.device(of: message) == device else { throw Failure.invalidMessage }
            let box = try ChaChaPoly.SealedBox(combined: Data(message.dropFirst(deviceSize)))
            return try JSONDecoder().decode(Request.self, from: ChaChaPoly.open(box, using: requests, authenticating: device.data))
        }

        /// The answer is tied to its request, so a relay cannot swap answers.
        public func seal(_ response: Response, to request: UUID) throws -> Data {
            try ChaChaPoly.seal(JSONEncoder().encode(response), using: responses, authenticating: request.data).combined
        }

        public func openResponse(_ message: Data, to request: UUID) throws -> Response {
            let box = try ChaChaPoly.SealedBox(combined: message)
            return try JSONDecoder().decode(Response.self, from: ChaChaPoly.open(box, using: responses, authenticating: request.data))
        }
    }

    public static func device(of message: Data) -> UUID? {
        guard message.count > deviceSize else { return nil }
        return message.prefix(deviceSize).withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }

    /// A relay must use HTTPS. Its address has no path of its own.
    public static func relay(_ input: String) -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var parts = URLComponents(string: text.contains("://") ? text : "https://" + text),
              parts.scheme == "https", let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, ["", "/"].contains(parts.path) else { return nil }
        parts.path = ""
        return parts.url
    }
}

/// What the phone keeps after pairing. Store it in the Keychain.
public struct RemotePairing: Codable, Sendable, Equatable {
    public let relay: URL
    public let room: String
    public let device: UUID
    public let key: Data

    public init(relay: URL, room: String, device: UUID, key: Data) {
        self.relay = relay
        self.room = room
        self.device = device
        self.key = key
    }
}

/// The body and answers of the pairing routes, which only exist on the home network.
public struct RemotePairingRequest: Codable, Sendable {
    public let relay: URL
    public let name: String
    public let publicKey: Data

    public init(relay: URL, name: String, publicKey: Data) {
        self.relay = relay
        self.name = name
        self.publicKey = publicKey
    }
}

public struct RemotePairingResponse: Codable, Sendable {
    public let room: String
    public let device: UUID
    public let publicKey: Data

    public init(room: String, device: UUID, publicKey: Data) {
        self.room = room
        self.device = device
        self.publicKey = publicKey
    }
}

public struct RemoteStatus: Codable, Sendable, Equatable {
    public struct Device: Codable, Sendable, Equatable, Identifiable {
        public let id: UUID
        public let name: String
        public let created: Date

        public init(id: UUID, name: String, created: Date) {
            self.id = id
            self.name = name
            self.created = created
        }
    }
    /// The server currently has a connection to the relay.
    public let connected: Bool
    public let devices: [Device]

    public init(connected: Bool, devices: [Device]) {
        self.connected = connected
        self.devices = devices
    }
}

private extension UUID {
    var data: Data { withUnsafeBytes(of: uuid) { Data($0) } }
}
