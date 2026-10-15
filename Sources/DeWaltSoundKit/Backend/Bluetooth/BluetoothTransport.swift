import Foundation

struct BluetoothTransportDevice: Equatable, Sendable {
    let id: UUID
    let name: String
    let rssi: Int
}

enum BluetoothTransportEvent: Sendable {
    case availability(BluetoothAvailability)
    case discovered(BluetoothTransportDevice)
    case connectionPhase(RadioConnectionState)
    case disconnected(deviceID: UUID, reason: String?)
    case notification(Data)
    case failure(String)
}

/// The smallest platform boundary needed by the radio controller.
///
/// Radio authorization, packet handling, state updates and reconnection policy deliberately live
/// above this protocol so CoreBluetooth and BlueZ cannot diverge in radio behavior.
@MainActor
protocol BluetoothTransport: AnyObject {
    var events: AsyncStream<BluetoothTransportEvent> { get }

    func startScanning(serviceUUIDs: [String]) async throws
    func stopScanning() async
    func connect(
        to deviceID: UUID,
        serviceUUIDs: [String],
        commandCharacteristicUUID: String,
        stateCharacteristicUUID: String
    ) async throws
    func disconnect() async
    func write(_ data: Data, withResponse: Bool) async throws
}

enum BluetoothTransportError: Error, LocalizedError, Equatable, Sendable {
    case unavailable(String)
    case deviceNotFound
    case operationInProgress
    case timedOut(String)
    case missingService
    case missingCommandCharacteristic
    case missingStateCharacteristic
    case notificationsUnavailable
    case operationFailed(String)

    var errorDescription: String? {
        switch self {
        case let .unavailable(message): message
        case .deviceNotFound: "The selected radio is no longer available."
        case .operationInProgress: "Another Bluetooth connection operation is already in progress."
        case let .timedOut(operation): "Bluetooth operation timed out: \(operation)."
        case .missingService: "No supported DEWALT service was found."
        case .missingCommandCharacteristic:
            "The documented write-with-response characteristic is unavailable."
        case .missingStateCharacteristic:
            "The documented state characteristic is unavailable."
        case .notificationsUnavailable: "The radio did not enable state indications."
        case let .operationFailed(message): message
        }
    }
}

extension Duration {
    static let bluetoothOperationTimeout: Duration = .seconds(15)
}
