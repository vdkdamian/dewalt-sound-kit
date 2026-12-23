#if os(Linux)
import DBUS
import Foundation

import Glibc

@MainActor
final class BlueZBluetoothTransport: BluetoothTransport {
    let events: AsyncStream<BluetoothTransportEvent>

    private static let destination = "org.bluez"
    private static let objectManagerInterface = "org.freedesktop.DBus.ObjectManager"
    private static let propertiesInterface = "org.freedesktop.DBus.Properties"
    private static let adapterInterface = "org.bluez.Adapter1"
    private static let deviceInterface = "org.bluez.Device1"
    private static let serviceInterface = "org.bluez.GattService1"
    private static let characteristicInterface = "org.bluez.GattCharacteristic1"

    private let eventContinuation: AsyncStream<BluetoothTransportEvent>.Continuation
    private var busTask: Task<Void, Never>?
    private var connection: DBusClient.Connection?
    private var connectionWaiters: [CheckedContinuation<DBusClient.Connection, any Error>] = []
    private var adapterPath: String?
    private var adapterPowered = false
    private var devices: [UUID: BlueZDevice] = [:]
    private var supportedServiceUUIDs = Set<String>()
    private var activeDevice: BlueZDevice?
    private var commandPath: String?
    private var statePath: String?
    private var isConnecting = false
    private var servicesResolvedPath: String?
    private var servicesResolvedContinuation: CheckedContinuation<Void, any Error>?
    private var servicesResolvedTimeoutTask: Task<Void, Never>?

    init() {
        var continuation: AsyncStream<BluetoothTransportEvent>.Continuation!
        events = AsyncStream(bufferingPolicy: .bufferingNewest(64)) {
            continuation = $0
        }
        eventContinuation = continuation
        busTask = Task { [weak self] in
            await self?.runBusLoop()
        }
    }

    deinit {
        busTask?.cancel()
        servicesResolvedTimeoutTask?.cancel()
        eventContinuation.finish()
    }

    func startScanning(serviceUUIDs: [String]) async throws {
        supportedServiceUUIDs = Set(serviceUUIDs.map(Self.normalizeUUID))
        let connection = try await requireConnection()
        guard let adapterPath, adapterPowered else {
            throw BluetoothTransportError.unavailable("No powered-on BlueZ Bluetooth adapter is available.")
        }

        let filter: DBusValue = .dictionary([
            .string("UUIDs"): .variant(DBusVariant(
                signature: "as",
                value: .array(serviceUUIDs.map { .string(Self.normalizeUUID($0)) })
            )),
            .string("Transport"): .variant(DBusVariant(.string("le"))),
            .string("DuplicateData"): .variant(DBusVariant(.boolean(false))),
        ])
        try await call(
            connection,
            path: adapterPath,
            interface: Self.adapterInterface,
            method: "SetDiscoveryFilter",
            body: [filter]
        )
        try await call(
            connection,
            path: adapterPath,
            interface: Self.adapterInterface,
            method: "StartDiscovery"
        )
        try await refreshInventory(using: connection, emitDevices: true)
    }

    func stopScanning() async {
        guard let connection, let adapterPath else { return }
        try? await call(
            connection,
            path: adapterPath,
            interface: Self.adapterInterface,
            method: "StopDiscovery"
        )
    }

    func connect(
        to deviceID: UUID,
        serviceUUIDs: [String],
        commandCharacteristicUUID: String,
        stateCharacteristicUUID: String
    ) async throws {
        guard !isConnecting, activeDevice == nil else {
            throw BluetoothTransportError.operationInProgress
        }
        let connection = try await requireConnection()
        guard adapterPowered else {
            throw BluetoothTransportError.unavailable("The BlueZ Bluetooth adapter is powered off.")
        }
        guard let device = devices[deviceID] else { throw BluetoothTransportError.deviceNotFound }

        isConnecting = true
        activeDevice = device
        supportedServiceUUIDs = Set(serviceUUIDs.map(Self.normalizeUUID))
        defer { isConnecting = false }

        do {
            try await call(
                connection,
                path: device.path,
                interface: Self.deviceInterface,
                method: "Connect",
                timeout: .seconds(15)
            )

            eventContinuation.yield(.connectionPhase(.discoveringServices))
            try await waitForServicesResolved(on: device.path, using: connection)

            eventContinuation.yield(.connectionPhase(.discoveringCharacteristics))
            let managed = try await managedObjects(using: connection)
            guard let servicePath = Self.servicePath(
                in: managed,
                devicePath: device.path,
                acceptedUUIDs: supportedServiceUUIDs
            ) else { throw BluetoothTransportError.missingService }

            guard let commandPath = Self.characteristicPath(
                in: managed,
                servicePath: servicePath,
                uuid: Self.normalizeUUID(commandCharacteristicUUID),
                requiredFlags: ["write"]
            ) else { throw BluetoothTransportError.missingCommandCharacteristic }
            guard let statePath = Self.characteristicPath(
                in: managed,
                servicePath: servicePath,
                uuid: Self.normalizeUUID(stateCharacteristicUUID),
                requiredFlags: ["indicate", "notify"]
            ) else { throw BluetoothTransportError.missingStateCharacteristic }

            self.commandPath = commandPath
            self.statePath = statePath
            eventContinuation.yield(.connectionPhase(.enablingIndications))
            try await call(
                connection,
                path: statePath,
                interface: Self.characteristicInterface,
                method: "StartNotify"
            )
        } catch {
            try? await call(
                connection,
                path: device.path,
                interface: Self.deviceInterface,
                method: "Disconnect"
            )
            clearConnection()
            throw error
        }
    }

    func disconnect() async {
        cancelServicesResolved(with: CancellationError())
        guard let connection, let device = activeDevice else {
            clearConnection()
            return
        }
        if let statePath {
            try? await call(
                connection,
                path: statePath,
                interface: Self.characteristicInterface,
                method: "StopNotify"
            )
        }
        try? await call(
            connection,
            path: device.path,
            interface: Self.deviceInterface,
            method: "Disconnect",
            timeout: .seconds(10)
        )
        clearConnection()
    }

    func write(_ data: Data, withResponse: Bool) async throws {
        guard let connection, let commandPath else { throw BluetoothTransportError.deviceNotFound }
        guard data.count <= 512 else { throw RadioBluetoothError.commandTooLarge(limit: 512) }
        let options: DBusValue = .dictionary([
            .string("type"): .variant(DBusVariant(.string(withResponse ? "request" : "command")))
        ])
        try await call(
            connection,
            path: commandPath,
            interface: Self.characteristicInterface,
            method: "WriteValue",
            body: [.array(data.map(DBusValue.byte)), options]
        )
    }

    // MARK: - D-Bus lifecycle

    private func runBusLoop() async {
        var retryDelay = 1
        while !Task.isCancelled {
            do {
                try await DBusClient.withSystemBus(
                    auth: .external(userID: String(getuid()))
                ) { [weak self] connection in
                    guard let self else { return }
                    try await self.useConnection(connection)
                }
                retryDelay = 1
            } catch is CancellationError {
                break
            } catch {
                connectionDidFail(error)
                do {
                    try await Task.sleep(for: .seconds(retryDelay))
                } catch {
                    break
                }
                retryDelay = min(retryDelay * 2, 30)
            }
        }
    }

    private func useConnection(_ connection: DBusClient.Connection) async throws {
        self.connection = connection
        let waiters = connectionWaiters
        connectionWaiters.removeAll()
        for waiter in waiters { waiter.resume(returning: connection) }

        let interfacesAdded = await connection.subscribeToSignal(
            interface: Self.objectManagerInterface,
            member: "InterfacesAdded"
        )
        let interfacesRemoved = await connection.subscribeToSignal(
            interface: Self.objectManagerInterface,
            member: "InterfacesRemoved"
        )
        let propertiesChanged = await connection.subscribeToSignal(
            interface: Self.propertiesInterface,
            member: "PropertiesChanged"
        )
        let nameOwnerChanged = await connection.subscribeToSignal(
            interface: "org.freedesktop.DBus",
            member: "NameOwnerChanged"
        )

        try await addMatch(connection, interface: Self.objectManagerInterface, member: "InterfacesAdded")
        try await addMatch(connection, interface: Self.objectManagerInterface, member: "InterfacesRemoved")
        try await addMatch(connection, interface: Self.propertiesInterface, member: "PropertiesChanged")
        try await call(
            connection,
            destination: "org.freedesktop.DBus",
            path: "/org/freedesktop/DBus",
            interface: "org.freedesktop.DBus",
            method: "AddMatch",
            body: [.string(
                "type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='org.bluez'"
            )]
        )
        try await refreshInventory(using: connection, emitDevices: false)

        await withTaskGroup(of: Void.self) { group in
            group.addTask { [weak self] in
                for await message in interfacesAdded {
                    guard !Task.isCancelled else { break }
                    await self?.handleObjectChange(message, connection: connection)
                }
            }
            group.addTask { [weak self] in
                for await message in interfacesRemoved {
                    guard !Task.isCancelled else { break }
                    await self?.handleObjectChange(message, connection: connection)
                }
            }
            group.addTask { [weak self] in
                for await message in propertiesChanged {
                    guard !Task.isCancelled else { break }
                    await self?.handlePropertiesChanged(message)
                }
            }
            group.addTask { [weak self] in
                for await message in nameOwnerChanged {
                    guard !Task.isCancelled else { break }
                    await self?.handleBlueZOwnerChanged(message, connection: connection)
                }
            }
            // Debian's system bus can deny Peer.Ping to an unprivileged service.
            // GetId is a bus operation. Even an error reply proves the socket is alive.
            group.addTask {
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(30)) } catch { return }
                    for attempt in 0..<2 {
                        do {
                            try await Self.checkBus(connection)
                            break
                        } catch {
                            guard attempt == 0, !Task.isCancelled else { return }
                            do { try await Task.sleep(for: .seconds(1)) } catch { return }
                        }
                    }
                }
            }
            _ = await group.next()
            group.cancelAll()
        }
        guard !Task.isCancelled else { throw CancellationError() }
        throw BluetoothTransportError.operationFailed("The BlueZ D-Bus connection ended.")
    }

    nonisolated static func checkBus(_ connection: DBusClient.Connection) async throws {
        let request = DBusRequest.createMethodCall(
            destination: "org.freedesktop.DBus",
            path: "/org/freedesktop/DBus",
            interface: "org.freedesktop.DBus",
            method: "GetId",
            body: []
        )
        guard try await connection.send(request, timeoutNanoseconds: 10_000_000_000) != nil else {
            throw BluetoothTransportError.operationFailed("No reply from the system bus.")
        }
    }

    private func requireConnection() async throws -> DBusClient.Connection {
        if let connection { return connection }
        return try await withCheckedThrowingContinuation { continuation in
            connectionWaiters.append(continuation)
        }
    }

    private func connectionDidFail(_ error: any Error) {
        connection = nil
        adapterPath = nil
        adapterPowered = false
        cancelServicesResolved(with: error)
        if let device = activeDevice {
            eventContinuation.yield(.disconnected(
                deviceID: device.id,
                reason: "Lost the BlueZ D-Bus connection: \(error.localizedDescription)"
            ))
        }
        clearConnection()
        eventContinuation.yield(.availability(.unknown))
        eventContinuation.yield(.failure("BlueZ D-Bus connection failed: \(error.localizedDescription)"))
        let waiters = connectionWaiters
        connectionWaiters.removeAll()
        for waiter in waiters { waiter.resume(throwing: error) }
    }

    // MARK: - BlueZ inventory and signals

    private func refreshInventory(
        using connection: DBusClient.Connection,
        emitDevices: Bool
    ) async throws {
        let managed = try await managedObjects(using: connection)
        let oldPowered = adapterPowered
        adapterPath = Self.adapter(in: managed)?.path
        adapterPowered = Self.adapter(in: managed)?.powered ?? false
        if adapterPath == nil {
            eventContinuation.yield(.availability(.unsupported))
        } else if adapterPowered {
            if !oldPowered { eventContinuation.yield(.availability(.poweredOn)) }
        } else {
            eventContinuation.yield(.availability(.poweredOff))
        }

        let discovered = Self.devices(in: managed, acceptedUUIDs: supportedServiceUUIDs)
        devices = Dictionary(uniqueKeysWithValues: discovered.map { ($0.id, $0) })
        if emitDevices {
            for device in discovered {
                eventContinuation.yield(.discovered(BluetoothTransportDevice(
                    id: device.id,
                    name: device.name,
                    rssi: device.rssi
                )))
            }
        }
    }

    private func handleObjectChange(
        _ message: DBusMessage,
        connection: DBusClient.Connection
    ) async {
        do {
            try await refreshInventory(using: connection, emitDevices: true)
        } catch {
            eventContinuation.yield(.failure("Could not refresh the BlueZ object inventory: \(error.localizedDescription)"))
        }
    }

    private func handlePropertiesChanged(_ message: DBusMessage) {
        guard let path = message.path,
              message.body.count >= 2,
              case let .string(interface) = message.body[0],
              case let .dictionary(changed) = message.body[1]
        else { return }

        if interface == Self.adapterInterface,
           let powered = Self.variantBool(changed, "Powered") {
            adapterPowered = powered
            eventContinuation.yield(.availability(powered ? .poweredOn : .poweredOff))
            if !powered, let device = activeDevice {
                eventContinuation.yield(.disconnected(
                    deviceID: device.id,
                    reason: "The Bluetooth adapter became unavailable."
                ))
                clearConnection()
            }
            return
        }

        if interface == Self.deviceInterface {
            if Self.variantBool(changed, "ServicesResolved") == true,
               servicesResolvedPath == path {
                completeServicesResolved()
            }
            if Self.variantBool(changed, "Connected") == false,
               let device = activeDevice,
               device.path == path {
                clearConnection()
                eventContinuation.yield(.disconnected(deviceID: device.id, reason: nil))
            }
            if changed[.string("UUIDs")] != nil || changed[.string("RSSI")] != nil {
                Task { [weak self] in
                    guard let self, let connection = self.connection else { return }
                    try? await self.refreshInventory(using: connection, emitDevices: true)
                }
            }
            return
        }

        if interface == Self.characteristicInterface,
           path == statePath,
           let value = Self.variantBytes(changed, "Value") {
            eventContinuation.yield(.notification(Data(value)))
        }
    }

    private func handleBlueZOwnerChanged(
        _ message: DBusMessage,
        connection: DBusClient.Connection
    ) async {
        guard message.body.count >= 3,
              case .string("org.bluez") = message.body[0],
              case let .string(newOwner) = message.body[2]
        else { return }

        if newOwner.isEmpty {
            adapterPath = nil
            adapterPowered = false
            cancelServicesResolved(with: BluetoothTransportError.unavailable(
                "The BlueZ service stopped."
            ))
            if let device = activeDevice {
                eventContinuation.yield(.disconnected(
                    deviceID: device.id,
                    reason: "The BlueZ service stopped."
                ))
            }
            clearConnection()
            eventContinuation.yield(.availability(.unsupported))
        } else {
            do {
                try await refreshInventory(using: connection, emitDevices: false)
            } catch {
                eventContinuation.yield(.failure(
                    "BlueZ restarted but its object inventory is not ready: \(error.localizedDescription)"
                ))
            }
        }
    }

    private func waitForServicesResolved(
        on devicePath: String,
        using connection: DBusClient.Connection
    ) async throws {
        let managed = try await managedObjects(using: connection)
        if Self.deviceServicesResolved(in: managed, path: devicePath) { return }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                servicesResolvedPath = devicePath
                servicesResolvedContinuation = continuation
                servicesResolvedTimeoutTask = Task { [weak self] in
                    do {
                        try await Task.sleep(for: .bluetoothOperationTimeout)
                    } catch {
                        return
                    }
                    self?.cancelServicesResolved(with: BluetoothTransportError.timedOut(
                        "resolving GATT services"
                    ))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelServicesResolved(with: CancellationError())
            }
        }
    }

    private func completeServicesResolved() {
        let continuation = servicesResolvedContinuation
        servicesResolvedContinuation = nil
        servicesResolvedPath = nil
        servicesResolvedTimeoutTask?.cancel()
        servicesResolvedTimeoutTask = nil
        continuation?.resume()
    }

    private func cancelServicesResolved(with error: any Error) {
        let continuation = servicesResolvedContinuation
        servicesResolvedContinuation = nil
        servicesResolvedPath = nil
        servicesResolvedTimeoutTask?.cancel()
        servicesResolvedTimeoutTask = nil
        continuation?.resume(throwing: error)
    }

    private func clearConnection() {
        activeDevice = nil
        commandPath = nil
        statePath = nil
    }

    // MARK: - D-Bus calls

    private func addMatch(
        _ connection: DBusClient.Connection,
        interface: String,
        member: String
    ) async throws {
        try await call(
            connection,
            destination: "org.freedesktop.DBus",
            path: "/org/freedesktop/DBus",
            interface: "org.freedesktop.DBus",
            method: "AddMatch",
            body: [.string("type='signal',sender='org.bluez',interface='\(interface)',member='\(member)'")]
        )
    }

    private func managedObjects(using connection: DBusClient.Connection) async throws -> DBusValue {
        let reply = try await send(
            connection,
            path: "/",
            interface: Self.objectManagerInterface,
            method: "GetManagedObjects"
        )
        guard let value = reply.body.first else {
            throw BluetoothTransportError.operationFailed("BlueZ returned no managed objects.")
        }
        return value
    }

    private func call(
        _ connection: DBusClient.Connection,
        destination: String = BlueZBluetoothTransport.destination,
        path: String,
        interface: String,
        method: String,
        body: [DBusValue] = [],
        timeout: Duration = .seconds(10)
    ) async throws {
        _ = try await send(
            connection,
            destination: destination,
            path: path,
            interface: interface,
            method: method,
            body: body,
            timeout: timeout
        )
    }

    private func send(
        _ connection: DBusClient.Connection,
        destination: String = BlueZBluetoothTransport.destination,
        path: String,
        interface: String,
        method: String,
        body: [DBusValue] = [],
        timeout: Duration = .seconds(10)
    ) async throws -> DBusMessage {
        let nanoseconds = UInt64(max(0, timeout.components.seconds)) * 1_000_000_000
        guard let reply = try await connection.send(
            DBusRequest.createMethodCall(
                destination: destination,
                path: path,
                interface: interface,
                method: method,
                body: body
            ),
            timeoutNanoseconds: nanoseconds
        ) else {
            throw BluetoothTransportError.operationFailed("BlueZ returned no reply for \(method).")
        }
        guard reply.messageType == .methodReturn else {
            let detail = reply.body.compactMap { value -> String? in
                if case let .string(text) = value { return text }
                return nil
            }.joined(separator: ": ")
            throw BluetoothTransportError.operationFailed(
                detail.isEmpty ? "BlueZ \(method) failed." : "BlueZ \(method) failed: \(detail)"
            )
        }
        return reply
    }

    // MARK: - BlueZ value decoding

    private struct BlueZDevice: Sendable {
        let id: UUID
        let path: String
        let name: String
        let rssi: Int
    }

    private typealias ManagedObjects = [DBusValue: DBusValue]

    private static func objects(_ value: DBusValue) -> ManagedObjects {
        guard case let .dictionary(objects) = value else { return [:] }
        return objects
    }

    private static func interfaces(
        forPath path: String,
        in managed: DBusValue
    ) -> [DBusValue: DBusValue]? {
        guard let value = objects(managed)[.objectPath(path)],
              case let .dictionary(interfaces) = value
        else { return nil }
        return interfaces
    }

    private static func properties(
        _ interface: String,
        forPath path: String,
        in managed: DBusValue
    ) -> [DBusValue: DBusValue]? {
        guard let value = interfaces(forPath: path, in: managed)?[.string(interface)],
              case let .dictionary(properties) = value
        else { return nil }
        return properties
    }

    private static func adapter(in managed: DBusValue) -> (path: String, powered: Bool)? {
        for (pathValue, interfacesValue) in objects(managed) {
            guard case let .objectPath(path) = pathValue,
                  case let .dictionary(interfaces) = interfacesValue,
                  let propertiesValue = interfaces[.string(adapterInterface)],
                  case let .dictionary(properties) = propertiesValue
            else { continue }
            return (path, variantBool(properties, "Powered") ?? false)
        }
        return nil
    }

    private static func devices(
        in managed: DBusValue,
        acceptedUUIDs: Set<String>
    ) -> [BlueZDevice] {
        objects(managed).compactMap { pathValue, interfacesValue in
            guard case let .objectPath(path) = pathValue,
                  case let .dictionary(interfaces) = interfacesValue,
                  let propertiesValue = interfaces[.string(deviceInterface)],
                  case let .dictionary(properties) = propertiesValue,
                  let address = variantString(properties, "Address")
            else { return nil }
            let advertisedUUIDs = Set(variantStrings(properties, "UUIDs").map(normalizeUUID))
            guard acceptedUUIDs.isEmpty || !advertisedUUIDs.isDisjoint(with: acceptedUUIDs) else {
                return nil
            }
            return BlueZDevice(
                id: stableID(forBluetoothAddress: address),
                path: path,
                name: variantString(properties, "Name")
                    ?? variantString(properties, "Alias")
                    ?? "Unnamed DEWALT Sound",
                rssi: variantInt16(properties, "RSSI").map(Int.init) ?? 0
            )
        }
    }

    private static func servicePath(
        in managed: DBusValue,
        devicePath: String,
        acceptedUUIDs: Set<String>
    ) -> String? {
        for (pathValue, interfacesValue) in objects(managed) {
            guard case let .objectPath(path) = pathValue,
                  case let .dictionary(interfaces) = interfacesValue,
                  let value = interfaces[.string(serviceInterface)],
                  case let .dictionary(properties) = value,
                  let uuid = variantString(properties, "UUID"),
                  let device = variantObjectPath(properties, "Device"),
                  device == devicePath,
                  acceptedUUIDs.contains(normalizeUUID(uuid))
            else { continue }
            return path
        }
        return nil
    }

    private static func characteristicPath(
        in managed: DBusValue,
        servicePath: String,
        uuid: String,
        requiredFlags: Set<String>
    ) -> String? {
        for (pathValue, interfacesValue) in objects(managed) {
            guard case let .objectPath(path) = pathValue,
                  case let .dictionary(interfaces) = interfacesValue,
                  let value = interfaces[.string(characteristicInterface)],
                  case let .dictionary(properties) = value,
                  normalizeUUID(variantString(properties, "UUID") ?? "") == uuid,
                  variantObjectPath(properties, "Service") == servicePath
            else { continue }
            let flags = Set(variantStrings(properties, "Flags"))
            guard !flags.isDisjoint(with: requiredFlags) else { continue }
            return path
        }
        return nil
    }

    private static func deviceServicesResolved(in managed: DBusValue, path: String) -> Bool {
        guard let properties = properties(deviceInterface, forPath: path, in: managed) else {
            return false
        }
        return variantBool(properties, "ServicesResolved") ?? false
    }

    private static func variant(_ properties: [DBusValue: DBusValue], _ key: String) -> DBusValue? {
        guard case let .variant(value) = properties[.string(key)] else { return nil }
        return value.value
    }

    private static func variantString(
        _ properties: [DBusValue: DBusValue],
        _ key: String
    ) -> String? {
        guard case let .string(value) = variant(properties, key) else { return nil }
        return value
    }

    private static func variantObjectPath(
        _ properties: [DBusValue: DBusValue],
        _ key: String
    ) -> String? {
        guard case let .objectPath(value) = variant(properties, key) else { return nil }
        return value
    }

    private static func variantBool(
        _ properties: [DBusValue: DBusValue],
        _ key: String
    ) -> Bool? {
        guard case let .boolean(value) = variant(properties, key) else { return nil }
        return value
    }

    private static func variantInt16(
        _ properties: [DBusValue: DBusValue],
        _ key: String
    ) -> Int16? {
        guard case let .int16(value) = variant(properties, key) else { return nil }
        return value
    }

    private static func variantStrings(
        _ properties: [DBusValue: DBusValue],
        _ key: String
    ) -> [String] {
        guard case let .array(values) = variant(properties, key) else { return [] }
        return values.compactMap {
            guard case let .string(value) = $0 else { return nil }
            return value
        }
    }

    private static func variantBytes(
        _ properties: [DBusValue: DBusValue],
        _ key: String
    ) -> [UInt8]? {
        guard case let .array(values) = variant(properties, key) else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(values.count)
        for value in values {
            guard case let .byte(byte) = value else { return nil }
            bytes.append(byte)
        }
        return bytes
    }

    private static func normalizeUUID(_ value: String) -> String {
        value.lowercased()
    }

    /// BlueZ exposes a stable public/static device address while the public package API uses UUID.
    /// Embedding the 48 address bits preserves a stable identifier without a lookup database.
    private static func stableID(forBluetoothAddress address: String) -> UUID {
        let hex = address.filter(\.isHexDigit).lowercased()
        let suffix = String(hex.suffix(12)).padding(toLength: 12, withPad: "0", startingAt: 0)
        return UUID(uuidString: "00000000-0000-0000-0000-\(suffix)")!
    }
}
#endif
