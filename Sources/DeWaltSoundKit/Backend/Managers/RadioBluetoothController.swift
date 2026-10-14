//
//  RadioBluetoothController.swift
//  dewalt-sound-kit
//
//  Created by Damian Van de Kauter on 13/10/2026.
//

@preconcurrency import CoreBluetooth
import Foundation
import Observation
import OSLog

@MainActor
@Observable
public final class RadioBluetoothController {

    public static let europeanServiceUUID = "86439DEE-ABF5-4C9C-B9B0-777B6EA404DF"
    public static let toughSystemServiceUUID = "86439DEC-ABF5-4C9C-B9B0-777B6EA404DF"
    public static let commandCharacteristicUUID = "8643DE46-ABF5-4C9C-B9B0-777B6EA404DF"
    public static let stateCharacteristicUUID = "864363B8-ABF5-4C9C-B9B0-777B6EA404DF"

    public private(set) var bluetoothAvailability: BluetoothAvailability = .unknown
    public private(set) var connectionState: RadioConnectionState = .disconnected
    public private(set) var discoveredRadios: [DiscoveredRadio] = []
    public private(set) var connectedRadio: DiscoveredRadio?
    public private(set) var lastKnownRadio: DiscoveredRadio?
    public private(set) var radioState = RadioState()
    /// False means retained values are a last-known snapshot rather than confirmed live state.
    public private(set) var radioStateIsLive = false
    /// The most recent problem that was not thrown from a method call, such as a dropped link
    /// or a malformed packet.
    public private(set) var lastError: String?

    private let logger = Logger(subsystem: "com.novem.DeWaltSound", category: "Bluetooth")
    private let codeStore = AuthorizationCodeStore()
    private let knownRadioStore = KnownRadioStore()
    private let supportedServiceUUIDs = [
        CBUUID(string: RadioBluetoothController.europeanServiceUUID),
        CBUUID(string: RadioBluetoothController.toughSystemServiceUUID),
    ]
    private let commandUUID = CBUUID(string: RadioBluetoothController.commandCharacteristicUUID)
    private let stateUUID = CBUUID(string: RadioBluetoothController.stateCharacteristicUUID)

    private let delegateProxy: DelegateProxy
    private let centralManager: CBCentralManager

    @ObservationIgnored private var peripherals: [UUID: CBPeripheral] = [:]
    @ObservationIgnored private var activePeripheral: CBPeripheral?
    @ObservationIgnored private var commandCharacteristic: CBCharacteristic?
    @ObservationIgnored private var packetReassembler = PacketReassembler()
    @ObservationIgnored private var preserveFailureOnDisconnect = false
    @ObservationIgnored private var authorizationHandshake = AuthorizationHandshake()
    @ObservationIgnored private var authorizationTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var authorizationAttempt = 0
    @ObservationIgnored private var isAutomaticScan = false
    @ObservationIgnored private var automaticReconnectTarget: UUID?
    @ObservationIgnored private var automaticScanTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var radioStateRadioID: UUID?

    /// Bumped whenever the connection is torn down, so a suspended flow can tell it has been superseded.
    @ObservationIgnored private var connectionGeneration = 0
    /// The connect/discovery step awaiting its delegate callback. These steps are strictly sequential.
    @ObservationIgnored private var pendingCallback: PendingCallback?
    @ObservationIgnored private var pendingReply: CheckedContinuation<ConnectivityReply, any Error>?
    @ObservationIgnored private var disconnectWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var writeQueue: [QueuedWrite] = []
    @ObservationIgnored private var currentWrite: QueuedWrite?

    public init() {
        let delegateProxy = DelegateProxy()
        self.delegateProxy = delegateProxy
        centralManager = CBCentralManager(delegate: delegateProxy, queue: .main)
        delegateProxy.controller = self
    }

    public var hasConfiguredRadio: Bool {
        knownRadioStore.radioID() != nil
    }

    public func startScanning() throws {
        guard centralManager.state == .poweredOn else {
            throw RadioBluetoothError.bluetoothUnavailable(bluetoothAvailability)
        }
        guard activePeripheral == nil else { return }

        cancelAutomaticScan()
        startScan()
    }

    public func stopScanning() {
        cancelAutomaticScan()
        centralManager.stopScan()
        if connectionState == .scanning {
            connectionState = .disconnected
        }
        logger.info("Stopped BLE scan")
    }

    public func clearLastError() {
        lastError = nil
    }

    /// Connects and runs the authorization handshake. Returns once the radio is authorized or
    /// needs a code from the user; `connectionState` tells which.
    ///
    /// Like every command below, this throws `CancellationError` when the connection is
    /// deliberately torn down or replaced while the call is still in progress.
    public func connect(to radioID: UUID) async throws {
        guard let peripheral = peripherals[radioID] else {
            throw RadioBluetoothError.radioUnavailable
        }

        cancelAutomaticScan()
        centralManager.stopScan()
        resetConnectionData(keepingDiscovery: true)
        if radioStateRadioID != radioID {
            radioState = RadioState()
        }
        let session = connectionGeneration
        activePeripheral = peripheral
        connectedRadio = discoveredRadios.first(where: { $0.id == radioID })
        lastKnownRadio = connectedRadio
        peripheral.delegate = delegateProxy
        connectionState = .connecting
        lastError = nil
        logger.info("Connecting to peripheral \(radioID.uuidString, privacy: .public)")

        do {
            try await establishLink(to: peripheral, session: session)
        } catch {
            failConnection(error, session: session)
            throw error
        }

        do {
            if let savedCode = try codeStore.code(for: peripheral.identifier) {
                let packet = try RadioCommandEncoder.registerUserCode(savedCode)
                logger.info("Found saved authorization code for peripheral \(peripheral.identifier.uuidString, privacy: .public)")
                try await authorize(
                    with: savedCode,
                    packet: packet,
                    request: .savedCode,
                    on: peripheral,
                    session: session
                )
            } else {
                logger.info("No saved authorization code for peripheral \(peripheral.identifier.uuidString, privacy: .public)")
                try await requestNewCode(session: session)
            }
        } catch {
            markFailed(error, session: session)
            throw error
        }
    }

    /// Returns once the link has been torn down.
    public func disconnect() async {
        cancelAutomaticScan()
        centralManager.stopScan()
        guard let peripheral = activePeripheral else {
            connectionState = .disconnected
            return
        }
        connectionState = .disconnecting
        logger.info("Disconnecting from peripheral \(peripheral.identifier.uuidString, privacy: .public)")
        await withCheckedContinuation { continuation in
            disconnectWaiters.append(continuation)
            centralManager.cancelPeripheralConnection(peripheral)
        }
    }

    /// Starts the documented new-connection flow. An existing saved code is kept until the
    /// radio accepts a replacement, so a failed attempt does not destroy working credentials.
    public func pairWithNewCode() async throws {
        guard activePeripheral != nil, commandCharacteristic != nil else {
            throw RadioBluetoothError.radioNotReady
        }
        let session = connectionGeneration
        do {
            try await requestNewCode(session: session)
        } catch {
            markFailed(error, session: session)
            throw error
        }
    }

    /// Retries application authorization on an established GATT link. A saved code is sent
    /// directly, as documented by the recovered protocol; without one, the new-code flow starts.
    public func retryAuthorization() async throws {
        guard let peripheral = activePeripheral, commandCharacteristic != nil else {
            throw RadioBluetoothError.radioNotReady
        }
        guard case .failed = connectionState else {
            throw RadioBluetoothError.authorizationAlreadyInProgress
        }

        let session = connectionGeneration
        do {
            if let savedCode = try codeStore.code(for: peripheral.identifier) {
                let packet = try RadioCommandEncoder.registerUserCode(savedCode)
                logger.info("Retrying authorization with saved code for peripheral \(peripheral.identifier.uuidString, privacy: .public)")
                try await authorize(
                    with: savedCode,
                    packet: packet,
                    request: .savedCode,
                    on: peripheral,
                    session: session
                )
            } else {
                try await requestNewCode(session: session)
            }
        } catch {
            markFailed(error, session: session)
            throw error
        }
    }

    /// Returns once the radio has accepted the code. A malformed code is rejected before
    /// anything is sent and leaves the radio waiting for another attempt.
    public func submitAuthorizationCode(_ code: String) async throws {
        guard connectionState == .authorizationCodeRequired, let peripheral = activePeripheral else {
            throw RadioBluetoothError.authorizationCodeNotRequested
        }
        let packet = try RadioCommandEncoder.registerUserCode(code)

        let session = connectionGeneration
        do {
            logger.info("Submitting application authorization packet (code redacted)")
            try await authorize(
                with: code,
                packet: packet,
                request: .enteredCode,
                on: peripheral,
                session: session
            )
        } catch {
            markFailed(error, session: session)
            throw error
        }
    }

    public func requestCurrentState() async throws {
        guard connectionState == .authorized else {
            throw RadioBluetoothError.notAuthorized
        }
        try await send(RadioCommandEncoder.statusRequest())
    }

    public func setVolume(_ volume: Int) async throws {
        guard connectionState == .authorized else {
            throw RadioBluetoothError.notAuthorized
        }
        guard let confirmed = radioState.audioParameters else {
            throw RadioBluetoothError.audioParametersUnavailable
        }
        guard (0...31).contains(volume) else {
            throw RadioProtocolError.valueOutOfRange("volume")
        }

        let packet = try RadioCommandEncoder.audioParameters(
            volume: UInt8(volume),
            treble: confirmed.treble,
            middle: confirmed.middle,
            bass: confirmed.bass
        )
        try await send(packet)
    }

    public func setSource(_ source: RadioSource) async throws {
        try requireAuthorization()
        try await send(RadioCommandEncoder.selectSource(
            source,
            language: radioState.status?.language ?? 1
        ))
    }

    public func setEqualizer(bass: Int, middle: Int, treble: Int) async throws {
        try requireAuthorization()
        guard let confirmed = radioState.audioParameters else {
            throw RadioBluetoothError.audioParametersUnavailable
        }
        guard (0...8).contains(bass), (0...8).contains(middle), (0...8).contains(treble) else {
            throw RadioProtocolError.valueOutOfRange("equalizer")
        }
        try await send(RadioCommandEncoder.audioParameters(
            volume: confirmed.volume,
            treble: UInt8(treble),
            middle: UInt8(middle),
            bass: UInt8(bass)
        ))
    }

    public func applyEqualizerPreset(_ preset: EqualizerPreset) async throws {
        try requireAuthorization()
        try await send(RadioCommandEncoder.equalizerPreset(preset))
    }

    public func tuneFM(to frequencyHundredthsMHz: Int) async throws {
        try requireAuthorization()
        try await send(RadioCommandEncoder.tuneFM(frequencyHundredthsMHz))
    }

    public func scanFM(upward: Bool) async throws {
        try requireAuthorization()
        try await send(RadioCommandEncoder.scanFM(upward: upward))
    }

    public func scanDAB() async throws {
        try requireAuthorization()
        try await send(RadioCommandEncoder.scanDAB())
    }

    public func requestDABStationList() async throws {
        try requireAuthorization()
        try await send(RadioCommandEncoder.requestDABStationList())
    }

    public func selectDABStation(index: UInt8) async throws {
        try requireAuthorization()
        try await send(RadioCommandEncoder.selectDABStation(index: index))
    }

    public func selectFavorite(_ favorite: RadioFavorite) async throws {
        try requireAuthorization()
        switch favorite {
        case let .fm(station):
            if radioState.status?.source != .fm {
                try await setSource(.fm)
            }
            try await send(RadioCommandEncoder.selectFMPreset(station.preset))
        case let .dab(station):
            if radioState.status?.source != .dab {
                try await setSource(.dab)
            }
            try await send(RadioCommandEncoder.selectDABPreset(station.preset))
        }
    }

    public func storeCurrentFMFavorite() async throws {
        try requireAuthorization()
        guard let station = radioState.currentFMStation else {
            throw RadioBluetoothError.radioNotReady
        }
        if radioState.fmPresets.contains(where: {
            (($0.preset == station.preset) && station.preset > 0) ||
            $0.frequencyHundredthsMHz == station.frequencyHundredthsMHz
        }) {
            return
        }
        guard let slot = firstAvailablePreset(in: radioState.fmPresets.map(\.preset)) else {
            throw RadioProtocolError.valueOutOfRange("FM presets are full")
        }
        try await send(RadioCommandEncoder.storeFMPreset(
            slot,
            frequencyHundredthsMHz: station.frequencyHundredthsMHz,
            name: station.name
        ))
    }

    public func toggleCurrentDABFavorite() async throws {
        try requireAuthorization()
        guard let station = radioState.currentDABStation else {
            throw RadioBluetoothError.radioNotReady
        }
        if let existing = radioState.dabPresets.first(where: {
            (($0.preset == station.preset) && station.preset > 0) || $0.stationIndex == station.stationIndex
        }) {
            try await send(RadioCommandEncoder.clearDABPreset(existing.preset))
            return
        }
        guard let slot = firstAvailablePreset(in: radioState.dabPresets.map(\.preset)) else {
            throw RadioProtocolError.valueOutOfRange("DAB presets are full")
        }
        try await send(RadioCommandEncoder.storeDABPreset(slot, stationIndex: station.stationIndex))
    }

    public func removeDABFavorite(_ station: DABStation) async throws {
        try requireAuthorization()
        try await send(RadioCommandEncoder.clearDABPreset(station.preset))
    }

    private func requireAuthorization() throws {
        guard connectionState == .authorized else {
            throw RadioBluetoothError.notAuthorized
        }
    }

    /// The recovered application exposes twelve radio-side preset positions.
    private func firstAvailablePreset(in used: [UInt8]) -> UInt8? {
        (UInt8(1)...UInt8(12)).first { !used.contains($0) }
    }

    // MARK: - Connection flow

    private func establishLink(to peripheral: CBPeripheral, session: Int) async throws {
        try await awaitCallback("Connection failed", session: session) {
            centralManager.connect(peripheral)
        }
        logger.info("Connected to \(peripheral.identifier.uuidString, privacy: .public)")

        connectionState = .discoveringServices
        try await awaitCallback("Service discovery failed", session: session) {
            peripheral.discoverServices(supportedServiceUUIDs)
        }
        guard let service = peripheral.services?.first(where: { supportedServiceUUIDs.contains($0.uuid) }) else {
            throw RadioBluetoothError.connectionFailed("No supported DEWALT service was found.")
        }
        logger.info("Discovered supported service \(service.uuid.uuidString, privacy: .public)")

        connectionState = .discoveringCharacteristics
        try await awaitCallback("Characteristic discovery failed", session: session) {
            peripheral.discoverCharacteristics([commandUUID, stateUUID], for: service)
        }
        let characteristics = service.characteristics ?? []
        guard let command = characteristics.first(where: { $0.uuid == commandUUID }),
              command.properties.contains(.write)
        else {
            throw RadioBluetoothError.connectionFailed("The documented write-with-response characteristic is unavailable.")
        }
        guard let state = characteristics.first(where: { $0.uuid == stateUUID }),
              state.properties.contains(.indicate)
        else {
            throw RadioBluetoothError.connectionFailed("The documented indication characteristic is unavailable.")
        }
        commandCharacteristic = command
        logger.info("Discovered command and state characteristics")

        connectionState = .enablingIndications
        try await awaitCallback("Could not enable radio indications", session: session) {
            peripheral.setNotifyValue(true, for: state)
        }
        guard state.isNotifying else {
            throw RadioBluetoothError.connectionFailed("The radio did not enable state indications.")
        }
        logger.info("State indications enabled")
    }

    private func requestNewCode(session: Int) async throws {
        connectionState = .awaitingPairingAcknowledgement
        logger.info("Authorization initiated with NEW_CONNECTION_REQUEST")
        _ = try await awaitAcknowledgement(
            of: RadioCommandEncoder.newConnectionRequest(),
            request: .newConnection,
            session: session
        )
        connectionState = .authorizationCodeRequired
        logger.info("Radio acknowledged new-connection request")
    }

    private func authorize(
        with code: String,
        packet: Data,
        request: AuthorizationHandshake.Request,
        on peripheral: CBPeripheral,
        session: Int
    ) async throws {
        connectionState = .authorizing
        let source = request == .savedCode ? "saved PIN" : "entered PIN"
        logger.info("Authorization initiated using \(source, privacy: .public)")
        _ = try await awaitAcknowledgement(
            of: packet,
            request: request,
            containsCredential: true,
            session: session
        )
        try codeStore.save(code, for: peripheral.identifier)
        knownRadioStore.save(peripheral.identifier)
        radioStateRadioID = peripheral.identifier
        logger.info("Authorization code persisted for peripheral \(peripheral.identifier.uuidString, privacy: .public)")
        logger.info("Remembered peripheral for automatic reconnection")
        connectionState = .authorized
        logger.info("Application authorization completed")
        try await write(RadioCommandEncoder.statusRequest())
    }

    /// Starts a CoreBluetooth operation and suspends until its delegate callback arrives.
    private func awaitCallback(
        _ failurePrefix: String,
        session: Int,
        _ start: () -> Void
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            pendingCallback?.continuation.resume(throwing: CancellationError())
            pendingCallback = PendingCallback(failurePrefix: failurePrefix, continuation: continuation)
            start()
        }
        try ensureCurrent(session)
    }

    private func resumeCallback(with error: (any Error)?) {
        guard let pending = pendingCallback else { return }
        pendingCallback = nil
        if let error {
            pending.continuation.resume(throwing: RadioBluetoothError.connectionFailed(
                "\(pending.failurePrefix): \(error.localizedDescription)"
            ))
        } else {
            pending.continuation.resume()
        }
    }

    // MARK: - Commands

    /// Writes a packet and suspends until the radio answers with an acknowledging connectivity status.
    private func awaitAcknowledgement(
        of packet: Data,
        request: AuthorizationHandshake.Request,
        containsCredential: Bool = false,
        session: Int
    ) async throws -> AuthorizationHandshake.Completion {
        try authorizationHandshake.begin(request)
        authorizationAttempt += 1
        let attempt = authorizationAttempt
        let timeout = Duration.seconds(10)

        // The waiter is installed before the write so that a fast indication cannot be missed.
        do {
            let reply = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ConnectivityReply, any Error>) in
                pendingReply = continuation
                authorizationTimeoutTask = Task { [weak self] in
                    do {
                        try await Task.sleep(for: timeout)
                    } catch {
                        return
                    }
                    self?.authorizationTimedOut(attempt: attempt)
                }
                enqueue(QueuedWrite(data: packet, containsCredential: containsCredential) { [weak self] result in
                    if case let .failure(error) = result {
                        self?.resumeReply(with: .failure(error))
                    }
                })
            }
            try ensureCurrent(session)
            return try authorizationHandshake.receive(reply.status, rawValue: reply.rawValue)
        } catch {
            if session == connectionGeneration {
                authorizationHandshake.fail()
            }
            throw error
        }
    }

    private func resumeReply(with result: Result<ConnectivityReply, any Error>) {
        let reply = pendingReply
        pendingReply = nil
        authorizationTimeoutTask?.cancel()
        authorizationTimeoutTask = nil
        reply?.resume(with: result)
    }

    private func authorizationTimedOut(attempt: Int) {
        guard attempt == authorizationAttempt, pendingReply != nil else { return }
        let error = authorizationHandshake.timeout()
        logger.error("Authorization timed out waiting for CONNECTIVITY_ACK")
        resumeReply(with: .failure(error))
        finishWrites(failingWith: error)
    }

    /// Writes a packet and suspends until the GATT write has completed.
    private func write(_ packet: Data) async throws {
        try await withCheckedThrowingContinuation { continuation in
            enqueue(QueuedWrite(data: packet, containsCredential: false) { continuation.resume(with: $0) })
        }
    }

    private func send(_ packet: Data) async throws {
        let session = connectionGeneration
        do {
            try await write(packet)
        } catch {
            markFailed(error, session: session)
            throw error
        }
    }

    private func enqueue(_ write: QueuedWrite) {
        writeQueue.append(write)
        writeNextIfPossible()
    }

    private func writeNextIfPossible() {
        guard currentWrite == nil,
              !writeQueue.isEmpty,
              let peripheral = activePeripheral,
              let characteristic = commandCharacteristic
        else { return }

        let next = writeQueue.removeFirst()
        let maximumLength = peripheral.maximumWriteValueLength(for: .withResponse)
        guard next.data.count <= maximumLength else {
            currentWrite = next
            finishWrites(failingWith: RadioBluetoothError.commandTooLarge(limit: maximumLength))
            return
        }

        currentWrite = next
        if next.containsCredential {
            logger.debug("TX credential packet: command 0x63, \(next.data.count, privacy: .public) bytes (payload redacted)")
        } else {
            logger.debug("TX \(next.data.hexadecimalString, privacy: .public)")
        }
        peripheral.writeValue(next.data, for: characteristic, type: .withResponse)
    }

    /// Fails the in-flight write and everything queued behind it.
    private func finishWrites(failingWith error: any Error) {
        let writes = [currentWrite].compactMap { $0 } + writeQueue
        currentWrite = nil
        writeQueue.removeAll()
        for write in writes {
            write.completion(.failure(error))
        }
    }

    // MARK: - Responses

    private func handle(_ response: RadioResponse) {
        if connectionState == .authorized {
            radioStateIsLive = true
        }
        switch response {
        case let .audioParameters(parameters):
            radioState.audioParameters = parameters

        case let .fmNowPlaying(station):
            radioState.currentFMStation = station

        case let .fmPreset(station):
            updateFMPreset(station)

        case let .dabNowPlaying(station):
            radioState.currentDABStation = station

        case let .dabPreset(station):
            updateDABPreset(station)

        case let .dabStation(station):
            updateDABStation(station)

        case let .equalizerPreset(preset, _):
            radioState.equalizerPreset = preset

        case let .status(status):
            radioState.status = status

        case let .information(payload):
            // RadioState exposes only the two byte-pair identifiers confirmed in the Android client.
            radioState.rawInformation = payload

        case .albumArt:
            // The payload meaning is unverified. Keep it out of user-facing radio state.
            break

        case let .power(isOn):
            radioState.isPoweredOn = isOn

        case let .connectivity(status, rawValue):
            guard pendingReply != nil else {
                logger.info("Received unsolicited connectivity status \(rawValue, privacy: .public)")
                return
            }
            logger.info("Authorization response received: CONNECTIVITY_ACK status \(rawValue, privacy: .public)")
            resumeReply(with: .success((status, rawValue)))

        case .unknown:
            break
        }
    }

    private func updateFMPreset(_ station: FMStation) {
        radioState.fmPresets.removeAll { $0.preset == station.preset }
        guard station.preset > 0, station.frequencyHundredthsMHz > 0 else { return }
        radioState.fmPresets.append(station)
        radioState.fmPresets.sort { $0.preset < $1.preset }
    }

    private func updateDABPreset(_ station: DABStation) {
        radioState.dabPresets.removeAll { $0.preset == station.preset }
        guard station.preset > 0, station.stationIndex != 255 else { return }
        radioState.dabPresets.append(station)
        radioState.dabPresets.sort { $0.preset < $1.preset }
    }

    private func updateDABStation(_ station: DABStation) {
        radioState.dabStations.removeAll { $0.stationIndex == station.stationIndex }
        radioState.dabStations.append(station)
        radioState.dabStations.sort {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    // MARK: - State

    private func startScan() {
        lastError = nil
        connectionState = .scanning
        logger.info("Starting scan for supported DEWALT services")
        centralManager.scanForPeripherals(
            withServices: supportedServiceUUIDs,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
    }

    /// Starts one bounded launch-time scan. A remembered identifier is preferred. If that
    /// preference is unavailable, a discovered radio with an existing Keychain code is also
    /// eligible, allowing the preference to be restored without another manual selection.
    private func startAutomaticScan() {
        guard centralManager.state == .poweredOn,
              activePeripheral == nil,
              connectionState == .disconnected
        else { return }

        isAutomaticScan = true
        automaticReconnectTarget = knownRadioStore.radioID()
        if let automaticReconnectTarget {
            logger.info("Automatically scanning for remembered peripheral \(automaticReconnectTarget.uuidString, privacy: .public)")
        } else {
            logger.info("Automatically scanning for compatible DEWALT radios")
        }
        startScan()

        automaticScanTimeoutTask?.cancel()
        automaticScanTimeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(15))
            } catch {
                return
            }
            self?.automaticScanTimedOut()
        }
    }

    private func automaticScanTimedOut() {
        guard isAutomaticScan else { return }
        let wasLookingForRememberedRadio = automaticReconnectTarget != nil
        cancelAutomaticScan()
        centralManager.stopScan()
        if connectionState == .scanning {
            connectionState = .disconnected
        }

        if wasLookingForRememberedRadio {
            reportError(
                "The previously authorized radio was not found automatically. Tap Scan for radios to try again.",
                transitionToFailure: false
            )
        } else {
            logger.info("Automatic radio scan ended without a saved radio nearby")
        }
    }

    private func cancelAutomaticScan() {
        isAutomaticScan = false
        automaticReconnectTarget = nil
        automaticScanTimeoutTask?.cancel()
        automaticScanTimeoutTask = nil
    }

    private func shouldAutomaticallyConnect(to peripheral: CBPeripheral) -> Bool {
        guard isAutomaticScan else { return false }
        if let automaticReconnectTarget {
            return peripheral.identifier == automaticReconnectTarget
        }

        do {
            return try codeStore.code(for: peripheral.identifier) != nil
        } catch {
            reportError(
                "Could not read the saved authorization information: \(error.localizedDescription)",
                transitionToFailure: false
            )
            return false
        }
    }

    private func automaticallyConnect(to peripheral: CBPeripheral) {
        logger.info("Automatically selected peripheral \(peripheral.identifier.uuidString, privacy: .public)")
        cancelAutomaticScan()
        centralManager.stopScan()

        Task { [weak self] in
            guard let self else { return }
            do {
                try await connect(to: peripheral.identifier)
            } catch is CancellationError {
                // The user disconnected or Bluetooth became unavailable during the attempt.
            } catch {
                reportError("Automatic reconnection failed: \(error.localizedDescription)", transitionToFailure: false)
            }
        }
    }

    /// - Parameter reason: Thrown from every call still suspended on the connection that is going away.
    private func resetConnectionData(keepingDiscovery: Bool, reason: any Error = CancellationError()) {
        cancelAutomaticScan()
        connectionGeneration += 1
        commandCharacteristic = nil
        activePeripheral = nil
        connectedRadio = nil
        packetReassembler.reset()
        authorizationTimeoutTask?.cancel()
        authorizationTimeoutTask = nil
        authorizationHandshake.reset()
        radioStateIsLive = false
        if !keepingDiscovery {
            discoveredRadios = []
            peripherals = [:]
        }

        pendingCallback?.continuation.resume(throwing: reason)
        pendingCallback = nil
        resumeReply(with: .failure(reason))
        finishWrites(failingWith: reason)
        let waiters = disconnectWaiters
        disconnectWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func ensureCurrent(_ session: Int) throws {
        guard session == connectionGeneration else { throw CancellationError() }
    }

    /// Reflects an error that is being thrown to the caller in `connectionState`.
    ///
    /// Errors from a torn-down or superseded connection are skipped: whatever replaced it owns the state.
    @discardableResult
    private func markFailed(_ error: any Error, session: Int) -> Bool {
        guard session == connectionGeneration, !(error is CancellationError) else { return false }
        let message = error.localizedDescription
        connectionState = .failed(message)
        logger.error("\(message, privacy: .public)")
        return true
    }

    /// Marks the connection failed and drops the link, keeping the failure visible once it has closed.
    private func failConnection(_ error: any Error, session: Int) {
        guard markFailed(error, session: session) else { return }
        preserveFailureOnDisconnect = true
        if let activePeripheral {
            centralManager.cancelPeripheralConnection(activePeripheral)
        }
    }

    /// Records a problem that no caller is waiting on.
    private func reportError(_ message: String, transitionToFailure: Bool = true) {
        lastError = message
        if transitionToFailure {
            connectionState = .failed(message)
        }
        logger.error("\(message, privacy: .public)")
    }

    private typealias ConnectivityReply = (status: ConnectivityStatus?, rawValue: UInt8)

    private struct QueuedWrite {
        let data: Data
        let containsCredential: Bool
        let completion: (Result<Void, any Error>) -> Void
    }

    private struct PendingCallback {
        let failurePrefix: String
        let continuation: CheckedContinuation<Void, any Error>
    }
}

// MARK: - CoreBluetooth events

extension RadioBluetoothController {

    fileprivate func centralManagerDidUpdateState(_ state: CBManagerState) {
        bluetoothAvailability = switch state {
        case .unknown: .unknown
        case .resetting: .resetting
        case .unsupported: .unsupported
        case .unauthorized: .unauthorized
        case .poweredOff: .poweredOff
        case .poweredOn: .poweredOn
        @unknown default: .unknown
        }
        logger.info("Bluetooth state changed: \(self.bluetoothAvailability.description, privacy: .public)")

        if state != .poweredOn {
            cancelAutomaticScan()
            centralManager.stopScan()
            if activePeripheral != nil {
                resetConnectionData(
                    keepingDiscovery: true,
                    reason: RadioBluetoothError.bluetoothUnavailable(bluetoothAvailability)
                )
            }
            connectionState = .disconnected
        } else {
            startAutomaticScan()
        }
    }

    fileprivate func didDiscover(_ peripheral: CBPeripheral, advertisedName: String?, rssi: Int) {
        let name = peripheral.name ?? advertisedName ?? "Unnamed DEWALT Sound"
        let radio = DiscoveredRadio(id: peripheral.identifier, name: name, rssi: rssi)
        peripherals[peripheral.identifier] = peripheral
        if let index = discoveredRadios.firstIndex(where: { $0.id == radio.id }) {
            discoveredRadios[index] = radio
        } else {
            discoveredRadios.append(radio)
            discoveredRadios.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
        logger.info("Discovered \(name, privacy: .public) (\(peripheral.identifier.uuidString, privacy: .public)), RSSI \(rssi, privacy: .public)")

        if shouldAutomaticallyConnect(to: peripheral) {
            automaticallyConnect(to: peripheral)
        }
    }

    fileprivate func didConnect() {
        resumeCallback(with: nil)
    }

    fileprivate func didFailToConnect(error: (any Error)?) {
        let message = error?.localizedDescription ?? "The radio did not accept the connection."
        let failure = RadioBluetoothError.connectionFailed("Connection failed: \(message)")
        // The pending `connect(to:)` throws this, so it is not repeated in `lastError`.
        resetConnectionData(keepingDiscovery: true, reason: failure)
        connectionState = .failed(failure.localizedDescription)
        logger.error("\(failure.localizedDescription, privacy: .public)")
    }

    fileprivate func didDisconnect(_ peripheral: CBPeripheral, error: (any Error)?) {
        logger.info("Disconnected from \(peripheral.identifier.uuidString, privacy: .public)")
        let wasRequested = connectionState == .disconnecting
        let shouldKeepFailure = preserveFailureOnDisconnect
        preserveFailureOnDisconnect = false
        guard let error, !shouldKeepFailure else {
            resetConnectionData(keepingDiscovery: true)
            if !shouldKeepFailure {
                connectionState = .disconnected
                if !wasRequested {
                    startAutomaticScan()
                }
            }
            return
        }
        let failure = RadioBluetoothError.disconnected(error.localizedDescription)
        resetConnectionData(keepingDiscovery: true, reason: failure)
        connectionState = .disconnected
        logger.error("\(failure.localizedDescription, privacy: .public)")
        startAutomaticScan()
    }

    fileprivate func didDiscoverServices(error: (any Error)?) {
        resumeCallback(with: error)
    }

    fileprivate func didDiscoverCharacteristics(error: (any Error)?) {
        resumeCallback(with: error)
    }

    fileprivate func didUpdateNotificationState(for characteristic: CBCharacteristic, error: (any Error)?) {
        guard characteristic.uuid == stateUUID else { return }
        resumeCallback(with: error)
    }

    fileprivate func didUpdateValue(for characteristic: CBCharacteristic, error: (any Error)?) {
        guard characteristic.uuid == stateUUID else { return }
        if let error {
            reportError("State update failed: \(error.localizedDescription)", transitionToFailure: false)
            return
        }
        guard let fragment = characteristic.value else {
            reportError("Received an empty state update.", transitionToFailure: false)
            return
        }
        logger.debug("RX \(fragment.hexadecimalString, privacy: .public)")

        do {
            guard let packet = try packetReassembler.consume(fragment) else { return }
            handle(try RadioResponseDecoder.decode(packet))
        } catch {
            reportError("Ignored malformed radio packet: \(error.localizedDescription)", transitionToFailure: false)
        }
    }

    fileprivate func didWriteValue(for characteristic: CBCharacteristic, error: (any Error)?) {
        guard characteristic.uuid == commandUUID, let write = currentWrite else { return }
        if let error {
            finishWrites(failingWith: RadioBluetoothError.writeFailed(error.localizedDescription))
            return
        }
        currentWrite = nil
        logger.debug("GATT write completed; awaiting any application-level response")
        write.completion(.success(()))
        writeNextIfPossible()
    }
}

/// Keeps the Objective-C delegate surface out of the controller's public API.
///
/// CoreBluetooth invokes these delegates on the main queue supplied at manager creation, and the
/// controller handles each event synchronously so that events and continuations stay in order.
@MainActor
private final class DelegateProxy: NSObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {

    weak var controller: RadioBluetoothController?

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        controller?.centralManagerDidUpdateState(central.state)
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        controller?.didDiscover(
            peripheral,
            advertisedName: advertisementData[CBAdvertisementDataLocalNameKey] as? String,
            rssi: RSSI.intValue
        )
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        controller?.didConnect()
    }

    func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: (any Error)?
    ) {
        controller?.didFailToConnect(error: error)
    }

    func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: (any Error)?
    ) {
        controller?.didDisconnect(peripheral, error: error)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) {
        controller?.didDiscoverServices(error: error)
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: (any Error)?
    ) {
        controller?.didDiscoverCharacteristics(error: error)
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: (any Error)?
    ) {
        controller?.didUpdateNotificationState(for: characteristic, error: error)
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: (any Error)?
    ) {
        controller?.didUpdateValue(for: characteristic, error: error)
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: (any Error)?
    ) {
        controller?.didWriteValue(for: characteristic, error: error)
    }
}
