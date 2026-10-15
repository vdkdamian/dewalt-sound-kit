#if canImport(CoreBluetooth)
@preconcurrency import CoreBluetooth
import Foundation

@MainActor
final class CoreBluetoothTransport: NSObject, BluetoothTransport {
    let events: AsyncStream<BluetoothTransportEvent>

    private let eventContinuation: AsyncStream<BluetoothTransportEvent>.Continuation
    private var centralManager: CBCentralManager!
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var activePeripheral: CBPeripheral?
    private var commandCharacteristic: CBCharacteristic?
    private var stateCharacteristic: CBCharacteristic?
    private var supportedServices: [CBUUID] = []
    private var commandUUID: CBUUID?
    private var stateUUID: CBUUID?
    private var pendingOperation: PendingOperation?
    private var operationTimeoutTask: Task<Void, Never>?
    private var disconnectContinuation: CheckedContinuation<Void, Never>?

    override init() {
        var continuation: AsyncStream<BluetoothTransportEvent>.Continuation!
        events = AsyncStream(bufferingPolicy: .bufferingNewest(64)) {
            continuation = $0
        }
        eventContinuation = continuation
        super.init()
        centralManager = CBCentralManager(delegate: self, queue: .main)
    }

    deinit {
        eventContinuation.finish()
        operationTimeoutTask?.cancel()
    }

    func startScanning(serviceUUIDs: [String]) async throws {
        guard centralManager.state == .poweredOn else {
            throw BluetoothTransportError.unavailable("Bluetooth is not powered on.")
        }
        supportedServices = serviceUUIDs.map(CBUUID.init(string:))
        centralManager.scanForPeripherals(
            withServices: supportedServices,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
    }

    func stopScanning() async {
        centralManager.stopScan()
    }

    func connect(
        to deviceID: UUID,
        serviceUUIDs: [String],
        commandCharacteristicUUID: String,
        stateCharacteristicUUID: String
    ) async throws {
        guard pendingOperation == nil else { throw BluetoothTransportError.operationInProgress }
        guard let peripheral = peripherals[deviceID] else { throw BluetoothTransportError.deviceNotFound }

        supportedServices = serviceUUIDs.map(CBUUID.init(string:))
        commandUUID = CBUUID(string: commandCharacteristicUUID)
        stateUUID = CBUUID(string: stateCharacteristicUUID)
        activePeripheral = peripheral
        peripheral.delegate = self

        do {
            try await awaitOperation("connecting") {
                centralManager.connect(peripheral)
            }

            eventContinuation.yield(.connectionPhase(.discoveringServices))
            try await awaitOperation("discovering services") {
                peripheral.discoverServices(supportedServices)
            }
            guard let service = peripheral.services?.first(where: { supportedServices.contains($0.uuid) }) else {
                throw BluetoothTransportError.missingService
            }

            eventContinuation.yield(.connectionPhase(.discoveringCharacteristics))
            try await awaitOperation("discovering characteristics") {
                peripheral.discoverCharacteristics(
                    [CBUUID(string: commandCharacteristicUUID), CBUUID(string: stateCharacteristicUUID)],
                    for: service
                )
            }
            let characteristics = service.characteristics ?? []
            guard let command = characteristics.first(where: { $0.uuid == commandUUID }),
                  command.properties.contains(.write)
            else { throw BluetoothTransportError.missingCommandCharacteristic }
            guard let state = characteristics.first(where: { $0.uuid == stateUUID }),
                  state.properties.contains(.indicate) || state.properties.contains(.notify)
            else { throw BluetoothTransportError.missingStateCharacteristic }
            commandCharacteristic = command
            self.stateCharacteristic = state

            eventContinuation.yield(.connectionPhase(.enablingIndications))
            try await awaitOperation("enabling state indications") {
                peripheral.setNotifyValue(true, for: state)
            }
            guard state.isNotifying else { throw BluetoothTransportError.notificationsUnavailable }
        } catch {
            cancelPendingOperation(with: error)
            centralManager.cancelPeripheralConnection(peripheral)
            throw error
        }
    }

    func disconnect() async {
        cancelPendingOperation(with: CancellationError())
        guard let peripheral = activePeripheral else {
            clearConnection()
            return
        }
        if let stateCharacteristic, stateCharacteristic.isNotifying {
            peripheral.setNotifyValue(false, for: stateCharacteristic)
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                disconnectContinuation?.resume()
                disconnectContinuation = continuation
                centralManager.cancelPeripheralConnection(peripheral)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.disconnectContinuation?.resume()
                self?.disconnectContinuation = nil
            }
        }
    }

    func write(_ data: Data, withResponse: Bool) async throws {
        guard pendingOperation == nil else { throw BluetoothTransportError.operationInProgress }
        guard let peripheral = activePeripheral, let characteristic = commandCharacteristic else {
            throw BluetoothTransportError.deviceNotFound
        }
        let type: CBCharacteristicWriteType = withResponse ? .withResponse : .withoutResponse
        let maximumLength = peripheral.maximumWriteValueLength(for: type)
        guard data.count <= maximumLength else {
            throw RadioBluetoothError.commandTooLarge(limit: maximumLength)
        }
        if withResponse {
            try await awaitOperation("writing command") {
                peripheral.writeValue(data, for: characteristic, type: type)
            }
        } else {
            peripheral.writeValue(data, for: characteristic, type: type)
        }
    }

    private func awaitOperation(_ name: String, start: () -> Void) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pendingOperation = PendingOperation(name: name, continuation: continuation)
                operationTimeoutTask?.cancel()
                operationTimeoutTask = Task { [weak self] in
                    do {
                        try await Task.sleep(for: .bluetoothOperationTimeout)
                    } catch {
                        return
                    }
                    self?.cancelPendingOperation(with: BluetoothTransportError.timedOut(name))
                }
                start()
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelPendingOperation(with: CancellationError())
            }
        }
    }

    private func completePendingOperation(error: (any Error)?) {
        guard let operation = pendingOperation else { return }
        pendingOperation = nil
        operationTimeoutTask?.cancel()
        operationTimeoutTask = nil
        if let error {
            operation.continuation.resume(throwing: BluetoothTransportError.operationFailed(
                "Bluetooth \(operation.name) failed: \(error.localizedDescription)"
            ))
        } else {
            operation.continuation.resume()
        }
    }

    private func cancelPendingOperation(with error: any Error) {
        guard let operation = pendingOperation else { return }
        pendingOperation = nil
        operationTimeoutTask?.cancel()
        operationTimeoutTask = nil
        operation.continuation.resume(throwing: error)
    }

    private func clearConnection() {
        activePeripheral = nil
        commandCharacteristic = nil
        stateCharacteristic = nil
        disconnectContinuation?.resume()
        disconnectContinuation = nil
    }

    private struct PendingOperation {
        let name: String
        let continuation: CheckedContinuation<Void, any Error>
    }
}

extension CoreBluetoothTransport: @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let availability: BluetoothAvailability = switch central.state {
        case .unknown: .unknown
        case .resetting: .resetting
        case .unsupported: .unsupported
        case .unauthorized: .unauthorized
        case .poweredOff: .poweredOff
        case .poweredOn: .poweredOn
        @unknown default: .unknown
        }
        eventContinuation.yield(.availability(availability))
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        peripherals[peripheral.identifier] = peripheral
        eventContinuation.yield(.discovered(BluetoothTransportDevice(
            id: peripheral.identifier,
            name: peripheral.name ?? advertisementData[CBAdvertisementDataLocalNameKey] as? String
                ?? "Unnamed DEWALT Sound",
            rssi: RSSI.intValue
        )))
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        completePendingOperation(error: nil)
    }

    func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: (any Error)?
    ) {
        completePendingOperation(error: error ?? BluetoothTransportError.operationFailed(
            "The radio did not accept the connection."
        ))
        clearConnection()
    }

    func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: (any Error)?
    ) {
        cancelPendingOperation(with: error ?? CancellationError())
        clearConnection()
        eventContinuation.yield(.disconnected(
            deviceID: peripheral.identifier,
            reason: error?.localizedDescription
        ))
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) {
        completePendingOperation(error: error)
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: (any Error)?
    ) {
        completePendingOperation(error: error)
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: (any Error)?
    ) {
        guard characteristic.uuid == stateUUID else { return }
        completePendingOperation(error: error)
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: (any Error)?
    ) {
        guard characteristic.uuid == stateUUID else { return }
        if let error {
            eventContinuation.yield(.failure("State update failed: \(error.localizedDescription)"))
        } else if let value = characteristic.value {
            eventContinuation.yield(.notification(value))
        } else {
            eventContinuation.yield(.failure("Received an empty state update."))
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: (any Error)?
    ) {
        guard characteristic.uuid == commandUUID else { return }
        completePendingOperation(error: error)
    }
}
#endif
