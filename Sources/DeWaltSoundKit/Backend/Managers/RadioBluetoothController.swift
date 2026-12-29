import Foundation
import Observation

@MainActor
@Observable
public final class RadioBluetoothController {
    public static let europeanServiceUUID = "86439DEE-ABF5-4C9C-B9B0-777B6EA404DF"
    public static let toughSystemServiceUUID = "86439DEC-ABF5-4C9C-B9B0-777B6EA404DF"
    public static let commandCharacteristicUUID = "8643DE46-ABF5-4C9C-B9B0-777B6EA404DF"
    public static let stateCharacteristicUUID = "864363B8-ABF5-4C9C-B9B0-777B6EA404DF"

    public private(set) var bluetoothAvailability: BluetoothAvailability = .unknown {
        didSet { publish(.bluetoothAvailabilityChanged(bluetoothAvailability)) }
    }
    public private(set) var connectionState: RadioConnectionState = .disconnected {
        didSet { publish(.connectionStateChanged(connectionState)) }
    }
    public private(set) var discoveredRadios: [DiscoveredRadio] = [] {
        didSet { publish(.discoveredRadiosChanged(discoveredRadios)) }
    }
    public private(set) var connectedRadio: DiscoveredRadio? {
        didSet { publish(.connectedRadioChanged(connectedRadio)) }
    }
    public private(set) var lastKnownRadio: DiscoveredRadio?
    public private(set) var radioState = RadioState() {
        didSet { publish(.radioStateChanged(radioState)) }
    }
    public private(set) var radioStateIsLive = false {
        didSet { publish(.radioStateLivenessChanged(radioStateIsLive)) }
    }
    /// When the radio last sent something. The state can be outdated after this once the link is lost.
    public private(set) var radioStateDate: Date?
    public private(set) var lastError: String? {
        didSet { publish(.errorChanged(lastError)) }
    }

    private let logger = RadioLogger()
    @ObservationIgnored private let transport: any BluetoothTransport
    @ObservationIgnored private let codeStore: any AuthorizationCodeStoring
    @ObservationIgnored private let knownRadioStore: KnownRadioStore
    @ObservationIgnored private let reconnectPolicy: ReconnectPolicy
    @ObservationIgnored private let supportedServiceUUIDs = [
        RadioBluetoothController.europeanServiceUUID,
        RadioBluetoothController.toughSystemServiceUUID,
    ]

    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var scanTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private let powerPollInterval: Duration
    @ObservationIgnored private var powerPollTask: Task<Void, Never>?
    @ObservationIgnored private var activeRadioID: UUID?
    @ObservationIgnored private var linkIsReady = false
    @ObservationIgnored private var packetReassembler = PacketReassembler()
    @ObservationIgnored private var authorizationHandshake = AuthorizationHandshake()
    @ObservationIgnored private var authorizationTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var authorizationRetryTask: Task<Void, Never>?
    @ObservationIgnored private var authorizationAttempt = 0
    @ObservationIgnored private var pendingReply: CheckedContinuation<ConnectivityReply, any Error>?
    @ObservationIgnored private var writeQueue: [QueuedWrite] = []
    @ObservationIgnored private var currentWrite: QueuedWrite?
    @ObservationIgnored private var currentWriteTask: Task<Void, Never>?
    @ObservationIgnored private var connectionGeneration = 0
    @ObservationIgnored private var radioStateRadioID: UUID?
    @ObservationIgnored private var reconnectTarget: UUID?
    @ObservationIgnored private var reconnectAttempt = 0
    @ObservationIgnored private var reconnectSuppressed = false
    @ObservationIgnored private var intentionalDisconnect = false
    @ObservationIgnored private var eventContinuations: [
        UUID: AsyncStream<RadioControllerEvent>.Continuation
    ] = [:]

    public convenience init(autoReconnect: Bool = true) {
        #if canImport(CoreBluetooth)
        self.init(transport: CoreBluetoothTransport(), autoReconnect: autoReconnect)
        #elseif os(Linux)
        self.init(transport: BlueZBluetoothTransport(), autoReconnect: autoReconnect)
        #else
        self.init(transport: UnsupportedBluetoothTransport(), autoReconnect: autoReconnect)
        #endif
    }

    init(
        transport: any BluetoothTransport,
        codeStore: any AuthorizationCodeStoring = AuthorizationCodeStore(),
        knownRadioStore: KnownRadioStore = KnownRadioStore(),
        reconnectPolicy: ReconnectPolicy = .production,
        powerPollInterval: Duration = .seconds(30),
        autoReconnect: Bool = true
    ) {
        self.powerPollInterval = powerPollInterval
        self.transport = transport
        self.codeStore = codeStore
        self.knownRadioStore = knownRadioStore
        self.reconnectPolicy = reconnectPolicy
        self.reconnectSuppressed = !autoReconnect
        observeTransportEvents()
    }

    deinit {
        eventTask?.cancel()
        scanTask?.cancel()
        scanTimeoutTask?.cancel()
        reconnectTask?.cancel()
        powerPollTask?.cancel()
        authorizationTimeoutTask?.cancel()
        authorizationRetryTask?.cancel()
        currentWriteTask?.cancel()
    }

    public var hasConfiguredRadio: Bool { knownRadioStore.radioID() != nil }
    public var configuredRadioID: UUID? { knownRadioStore.radioID() }

    /// A bounded stream of controller state changes. Each subscriber has an independent buffer,
    /// so a slow observer cannot block Bluetooth processing or grow memory without bound.
    public func events() -> AsyncStream<RadioControllerEvent> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(64)) { continuation in
            eventContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in self?.eventContinuations[id] = nil }
            }
        }
    }

    public func startScanning() throws {
        guard bluetoothAvailability == .poweredOn else {
            throw RadioBluetoothError.bluetoothUnavailable(bluetoothAvailability)
        }
        guard activeRadioID == nil, !isConnectionInProgress else { return }
        cancelAutomaticReconnect()
        startScan(automatic: false)
    }

    public func stopScanning() {
        cancelAutomaticReconnect()
        stopScan()
    }

    public func clearLastError() { lastError = nil }

    public func connect(to radioID: UUID) async throws {
        guard activeRadioID == nil, !isConnectionInProgress, !intentionalDisconnect else {
            throw RadioBluetoothError.connectionFailed("A radio operation is already in progress.")
        }
        reconnectSuppressed = false
        cancelAutomaticReconnect()
        try await connect(to: radioID, automatically: false)
    }

    public func disconnect() async {
        reconnectSuppressed = true
        guard !intentionalDisconnect else { return }
        intentionalDisconnect = true
        defer { intentionalDisconnect = false }
        cancelAutomaticReconnect()
        cancelScanTasks()
        let hadConnection = activeRadioID != nil
        connectionState = .disconnecting
        resetConnectionData(keepingDiscovery: true)
        // Cancel a pending physical connect before waiting for scan cleanup.
        if hadConnection { await transport.disconnect() }
        await transport.stopScanning()
        connectionState = .disconnected
        logger.info("Disconnected from the radio")
    }

    /// Re-enables the controller's built-in reconnect policy after an intentional disconnect.
    /// The previously authorized radio identifier is restored by `KnownRadioStore`.
    public func requestReconnect() {
        guard !intentionalDisconnect else { return }
        reconnectSuppressed = false
        startAutomaticReconnect()
    }

    public func pairWithNewCode() async throws {
        guard activeRadioID != nil, linkIsReady else { throw RadioBluetoothError.radioNotReady }
        guard pendingReply == nil else { throw RadioBluetoothError.authorizationAlreadyInProgress }
        cancelAuthorizationRetry()
        let session = connectionGeneration
        do {
            try await requestNewCode(session: session)
        } catch {
            markFailed(error, session: session)
            throw error
        }
    }

    public func retryAuthorization() async throws {
        guard let radioID = activeRadioID, linkIsReady else {
            throw RadioBluetoothError.radioNotReady
        }
        guard case .failed = connectionState else {
            throw RadioBluetoothError.authorizationAlreadyInProgress
        }

        cancelAuthorizationRetry()
        let session = connectionGeneration
        do {
            if let savedCode = try codeStore.code(for: radioID) {
                try await authorize(
                    with: savedCode,
                    packet: try RadioCommandEncoder.registerUserCode(savedCode),
                    request: .savedCode,
                    radioID: radioID,
                    session: session
                )
            } else {
                try await requestNewCode(session: session)
            }
        } catch {
            markFailed(error, session: session)
            startAuthorizationRetry(after: error, radioID: radioID, session: session)
            throw error
        }
    }

    public func submitAuthorizationCode(_ code: String) async throws {
        guard connectionState == .authorizationCodeRequired, let radioID = activeRadioID else {
            throw RadioBluetoothError.authorizationCodeNotRequested
        }
        let packet = try RadioCommandEncoder.registerUserCode(code)
        let session = connectionGeneration
        do {
            try await authorize(
                with: code,
                packet: packet,
                request: .enteredCode,
                radioID: radioID,
                session: session
            )
        } catch {
            markFailed(error, session: session)
            throw error
        }
    }

    public func requestCurrentState() async throws {
        try requireAuthorization()
        try await send(RadioCommandEncoder.statusRequest())
    }

    public func setVolume(_ volume: Int) async throws {
        try requireAuthorization()
        guard let confirmed = radioState.audioParameters else {
            throw RadioBluetoothError.audioParametersUnavailable
        }
        guard (0...31).contains(volume) else {
            throw RadioProtocolError.valueOutOfRange("volume")
        }
        try await send(RadioCommandEncoder.audioParameters(
            volume: UInt8(volume), treble: confirmed.treble,
            middle: confirmed.middle, bass: confirmed.bass
        ))
    }

    public func setSource(_ source: RadioSource) async throws {
        try requireAuthorization()
        try await send(RadioCommandEncoder.selectSource(
            source, language: radioState.status?.language ?? 1
        ))
    }

    public func setPower(_ isOn: Bool) async throws {
        try requireAuthorization()
        try await send(RadioCommandEncoder.setPower(isOn))
        // Ask soon whether it worked, in case the radio does not report the change itself.
        pollPower(after: min(.seconds(1), powerPollInterval))
    }

    public func requestPowerStatus() async throws {
        try requireAuthorization()
        try await send(RadioCommandEncoder.powerStatusRequest())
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
            volume: confirmed.volume, treble: UInt8(treble),
            middle: UInt8(middle), bass: UInt8(bass)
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
            if radioState.status?.source != .fm { try await setSource(.fm) }
            try await send(RadioCommandEncoder.selectFMPreset(station.preset))
        case let .dab(station):
            if radioState.status?.source != .dab { try await setSource(.dab) }
            try await send(RadioCommandEncoder.selectDABPreset(station.preset))
        }
    }

    public func storeCurrentFMFavorite() async throws {
        try requireAuthorization()
        guard let station = radioState.currentFMStation else {
            throw RadioBluetoothError.radioNotReady
        }
        if radioState.fmPresets.contains(where: {
            (($0.preset == station.preset) && station.preset > 0)
                || $0.frequencyHundredthsMHz == station.frequencyHundredthsMHz
        }) { return }
        guard let slot = firstAvailablePreset(in: radioState.fmPresets.map(\.preset)) else {
            throw RadioProtocolError.valueOutOfRange("FM presets are full")
        }
        try await send(RadioCommandEncoder.storeFMPreset(
            slot, frequencyHundredthsMHz: station.frequencyHundredthsMHz, name: station.name
        ))
    }

    public func toggleCurrentDABFavorite() async throws {
        try requireAuthorization()
        guard let station = radioState.currentDABStation else {
            throw RadioBluetoothError.radioNotReady
        }
        if let existing = radioState.dabPresets.first(where: {
            (($0.preset == station.preset) && station.preset > 0)
                || $0.stationIndex == station.stationIndex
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

    private var isConnectionInProgress: Bool {
        switch connectionState {
        case .connecting, .discoveringServices, .discoveringCharacteristics, .enablingIndications,
             .awaitingPairingAcknowledgement, .authorizing, .disconnecting:
            true
        default:
            false
        }
    }

    private func connect(to radioID: UUID, automatically: Bool) async throws {
        guard discoveredRadios.contains(where: { $0.id == radioID }) else {
            throw RadioBluetoothError.radioUnavailable
        }
        guard activeRadioID == nil, !isConnectionInProgress, !intentionalDisconnect else {
            throw RadioBluetoothError.connectionFailed("A connection attempt is already in progress.")
        }

        try Task.checkCancellation()
        cancelScanTasks()
        resetConnectionData(keepingDiscovery: true)
        if radioStateRadioID != radioID {
            radioState = RadioState()
            radioStateDate = nil
        }
        let session = connectionGeneration
        activeRadioID = radioID
        connectedRadio = discoveredRadios.first(where: { $0.id == radioID })
        lastKnownRadio = connectedRadio
        connectionState = .connecting
        lastError = nil
        logger.info("Connecting to radio \(radioID.uuidString)")

        do {
            await transport.stopScanning()
            try ensureCurrent(session)
            try Task.checkCancellation()
            try await transport.connect(
                to: radioID,
                serviceUUIDs: supportedServiceUUIDs,
                commandCharacteristicUUID: Self.commandCharacteristicUUID,
                stateCharacteristicUUID: Self.stateCharacteristicUUID
            )
            try ensureCurrent(session)
            linkIsReady = true
        } catch {
            guard session == connectionGeneration else { throw CancellationError() }
            let message = error.localizedDescription
            await transport.disconnect()
            guard session == connectionGeneration else { throw CancellationError() }
            resetConnectionData(keepingDiscovery: true, reason: error)
            connectionState = .failed(message)
            if automatically {
                reportError("Automatic reconnection failed: \(message)", transitionToFailure: false)
                startAutomaticReconnect()
            }
            throw RadioBluetoothError.connectionFailed(message)
        }

        do {
            if let savedCode = try codeStore.code(for: radioID) {
                try await authorize(
                    with: savedCode,
                    packet: try RadioCommandEncoder.registerUserCode(savedCode),
                    request: .savedCode,
                    radioID: radioID,
                    session: session
                )
            } else {
                try await requestNewCode(session: session)
            }
        } catch {
            let retrying = startAuthorizationRetry(after: error, radioID: radioID, session: session)
            // Nobody is waiting for an automatic connection, so report it only when retrying fails too.
            if retrying, automatically {
                logger.error("\(error.localizedDescription) Trying the saved PIN again.")
                connectionState = .authorizing
            } else {
                markFailed(error, session: session)
            }
            throw error
        }
    }

    /// The radio sometimes stays silent after the saved PIN is sent, while the link stays up.
    /// Without a retry the controller would wait on that link until somebody intervenes.
    @discardableResult
    private func startAuthorizationRetry(
        after error: any Error, radioID: UUID, session: Int
    ) -> Bool {
        guard session == connectionGeneration, Self.canRetryAuthorization(after: error),
              let savedCode = try? codeStore.code(for: radioID),
              let packet = try? RadioCommandEncoder.registerUserCode(savedCode)
        else { return false }

        let delays = reconnectPolicy.authorizationRetryDelays
        authorizationRetryTask?.cancel()
        authorizationRetryTask = Task { [weak self] in
            var lastFailure = error
            for delay in delays {
                do { try await Task.sleep(for: delay) } catch { return }
                guard let self, !Task.isCancelled, session == self.connectionGeneration else { return }
                do {
                    try await self.authorize(
                        with: savedCode, packet: packet, request: .savedCode,
                        radioID: radioID, session: session
                    )
                    return
                } catch {
                    guard !Task.isCancelled, session == self.connectionGeneration else { return }
                    guard Self.canRetryAuthorization(after: error) else {
                        self.markFailed(error, session: session)
                        return
                    }
                    lastFailure = error
                }
            }
            await self?.restartLink(after: lastFailure, session: session)
        }
        return true
    }

    /// A PIN that the radio rejects needs the user. Silence or a failed write does not.
    private static func canRetryAuthorization(after error: any Error) -> Bool {
        switch error as? RadioBluetoothError {
        case .authorizationTimedOut, .writeFailed: true
        default: false
        }
    }

    private func cancelAuthorizationRetry() {
        authorizationRetryTask?.cancel()
        authorizationRetryTask = nil
    }

    private func restartLink(after error: any Error, session: Int) async {
        guard session == connectionGeneration else { return }
        reportError(error.localizedDescription, transitionToFailure: false)
        await transport.disconnect()
        guard session == connectionGeneration else { return }
        resetConnectionData(keepingDiscovery: true, reason: error)
        connectionState = .disconnected
        startAutomaticReconnect()
    }

    private func requestNewCode(session: Int) async throws {
        connectionState = .awaitingPairingAcknowledgement
        _ = try await awaitAcknowledgement(
            of: RadioCommandEncoder.newConnectionRequest(), request: .newConnection, session: session
        )
        connectionState = .authorizationCodeRequired
    }

    private func authorize(
        with code: String,
        packet: Data,
        request: AuthorizationHandshake.Request,
        radioID: UUID,
        session: Int
    ) async throws {
        connectionState = .authorizing
        _ = try await awaitAcknowledgement(
            of: packet, request: request, containsCredential: true, session: session
        )
        try codeStore.save(code, for: radioID)
        knownRadioStore.save(radioID)
        radioStateRadioID = radioID
        // The radio may have been switched while it was out of reach.
        radioState.isPoweredOn = nil
        connectionState = .authorized
        reconnectAttempt = 0
        try await write(RadioCommandEncoder.statusRequest())
        pollPower(after: .zero)
    }

    /// The radio is not known to report every change of its power, so ask for it as long as the link is up.
    private func pollPower(after delay: Duration) {
        powerPollTask?.cancel()
        let session = connectionGeneration
        let interval = powerPollInterval
        powerPollTask = Task { [weak self] in
            var delay = delay
            while !Task.isCancelled {
                do { try await Task.sleep(for: delay) } catch { return }
                guard let self, self.connectionGeneration == session, self.connectionState == .authorized else { return }
                // Not written with `send`: a question in the background may not end a working connection.
                self.enqueue(QueuedWrite(data: RadioCommandEncoder.powerStatusRequest(), containsCredential: false)) { _ in }
                delay = interval
            }
        }
    }

    private func awaitAcknowledgement(
        of packet: Data,
        request: AuthorizationHandshake.Request,
        containsCredential: Bool = false,
        session: Int
    ) async throws -> AuthorizationHandshake.Completion {
        try authorizationHandshake.begin(request)
        authorizationAttempt += 1
        let attempt = authorizationAttempt
        do {
            let reply = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation {
                    (continuation: CheckedContinuation<ConnectivityReply, any Error>) in
                    pendingReply?.resume(throwing: CancellationError())
                    pendingReply = continuation
                    authorizationTimeoutTask = Task { [weak self, timeout = reconnectPolicy.authorizationTimeout] in
                        do { try await Task.sleep(for: timeout) } catch { return }
                        self?.authorizationTimedOut(attempt: attempt)
                    }
                    enqueue(QueuedWrite(data: packet, containsCredential: containsCredential)) {
                        [weak self] result in
                        if case let .failure(error) = result {
                            self?.resumeReply(with: .failure(error))
                        }
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.resumeReply(with: .failure(CancellationError()))
                }
            }
            try ensureCurrent(session)
            return try authorizationHandshake.receive(reply.status, rawValue: reply.rawValue)
        } catch {
            if session == connectionGeneration { authorizationHandshake.fail() }
            throw error
        }
    }

    private func authorizationTimedOut(attempt: Int) {
        guard attempt == authorizationAttempt, pendingReply != nil else { return }
        let error = authorizationHandshake.timeout()
        resumeReply(with: .failure(error))
        finishWrites(failingWith: error)
    }

    private func resumeReply(with result: Result<ConnectivityReply, any Error>) {
        let continuation = pendingReply
        pendingReply = nil
        authorizationTimeoutTask?.cancel()
        authorizationTimeoutTask = nil
        continuation?.resume(with: result)
    }

    private func write(_ packet: Data) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                enqueue(QueuedWrite(data: packet, containsCredential: false)) {
                    continuation.resume(with: $0)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.finishWrites(failingWith: CancellationError())
            }
        }
    }

    private func send(_ packet: Data) async throws {
        let session = connectionGeneration
        do {
            try await write(packet)
            try ensureCurrent(session)
        } catch {
            markFailed(error, session: session)
            throw error
        }
    }

    private func enqueue(_ write: QueuedWrite, completion: @escaping WriteCompletion) {
        var write = write
        write.completion = completion
        writeQueue.append(write)
        writeNextIfPossible()
    }

    private func writeNextIfPossible() {
        guard currentWrite == nil, !writeQueue.isEmpty, linkIsReady else { return }
        let next = writeQueue.removeFirst()
        currentWrite = next
        logger.debug(next.containsCredential
            ? "TX credential packet: command 0x63, \(next.data.count) bytes (payload redacted)"
            : "TX \(next.data.hexadecimalString)")
        currentWriteTask = Task { [weak self, transport] in
            let result: Result<Void, any Error>
            do {
                try await transport.write(next.data, withResponse: true)
                result = .success(())
            } catch {
                result = .failure(error)
            }
            self?.completeWrite(id: next.id, result: result)
        }
    }

    private func completeWrite(id: UUID, result: Result<Void, any Error>) {
        guard let currentWrite, currentWrite.id == id else { return }
        self.currentWrite = nil
        currentWriteTask = nil
        if case .success = result {
            currentWrite.completion?(.success(()))
            writeNextIfPossible()
        } else if case let .failure(error) = result {
            let failure = RadioBluetoothError.writeFailed(error.localizedDescription)
            currentWrite.completion?(.failure(failure))
            finishWrites(failingWith: failure)
        }
    }

    private func finishWrites(failingWith error: any Error) {
        let writes = [currentWrite].compactMap { $0 } + writeQueue
        currentWrite = nil
        writeQueue.removeAll(keepingCapacity: true)
        currentWriteTask?.cancel()
        currentWriteTask = nil
        for write in writes { write.completion?(.failure(error)) }
    }

    private func observeTransportEvents() {
        let events = transport.events
        eventTask = Task { [weak self] in
            for await event in events {
                guard !Task.isCancelled else { break }
                self?.handle(event)
            }
        }
    }

    private func handle(_ event: BluetoothTransportEvent) {
        switch event {
        case let .availability(value): handleAvailability(value)
        case let .discovered(value): handleDiscovery(value)
        case let .connectionPhase(value):
            if activeRadioID != nil { connectionState = value }
        case let .disconnected(deviceID, reason):
            handleDisconnection(deviceID: deviceID, reason: reason)
        case let .notification(value): handleNotification(value)
        case let .failure(message): reportError(message, transitionToFailure: false)
        }
    }

    private func handleAvailability(_ availability: BluetoothAvailability) {
        bluetoothAvailability = availability
        logger.info("Bluetooth state changed: \(availability.description)")
        if availability == .poweredOn {
            startAutomaticReconnect()
            return
        }
        cancelAutomaticReconnect()
        stopScan()
        if activeRadioID != nil {
            resetConnectionData(
                keepingDiscovery: true,
                reason: RadioBluetoothError.bluetoothUnavailable(availability)
            )
            Task { [transport] in await transport.disconnect() }
        }
        connectionState = .disconnected
    }

    private func handleDiscovery(_ device: BluetoothTransportDevice) {
        let radio = DiscoveredRadio(id: device.id, name: device.name, rssi: device.rssi)
        if let index = discoveredRadios.firstIndex(where: { $0.id == device.id }) {
            discoveredRadios[index] = radio
        } else {
            discoveredRadios.append(radio)
        }
        discoveredRadios.sort {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }

        guard reconnectTask != nil, reconnectTarget == device.id, activeRadioID == nil else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
        scanTimeoutTask?.cancel()
        scanTimeoutTask = nil
        let generation = connectionGeneration
        Task { [weak self] in
            guard let self, self.connectionGeneration == generation, !self.reconnectSuppressed,
                  self.reconnectTarget == device.id, self.bluetoothAvailability == .poweredOn
            else { return }
            do {
                try await self.connect(to: device.id, automatically: true)
            } catch is CancellationError {
                return
            } catch {
                self.startAutomaticReconnect()
            }
        }
    }

    private func handleDisconnection(deviceID: UUID, reason: String?) {
        guard activeRadioID == deviceID else { return }
        let requested = intentionalDisconnect || connectionState == .disconnecting
        let failure = reason.map(RadioBluetoothError.disconnected)
        resetConnectionData(keepingDiscovery: true, reason: failure ?? CancellationError())
        connectionState = .disconnected
        if let failure {
            lastError = failure.localizedDescription
            logger.error(failure.localizedDescription)
        }
        if !requested { startAutomaticReconnect() }
    }

    private func handleNotification(_ fragment: Data) {
        logger.debug("RX \(fragment.hexadecimalString)")
        do {
            guard let packet = try packetReassembler.consume(fragment) else { return }
            handle(try RadioResponseDecoder.decode(packet))
        } catch {
            // A single malformed record should not turn a successful authorization into a
            // user-facing "Radio unavailable" alert. Keep it in diagnostics and continue
            // processing subsequent state records.
            logger.error("Ignored malformed radio packet: \(error.localizedDescription)")
        }
    }

    private func handle(_ response: RadioResponse) {
        if connectionState == .authorized {
            radioStateIsLive = true
            radioStateDate = Date()
        }
        switch response {
        case let .audioParameters(value): radioState.audioParameters = value
        case let .fmNowPlaying(value): radioState.currentFMStation = value
        case let .fmPreset(value): updateFMPreset(value)
        case let .dabNowPlaying(value): radioState.currentDABStation = value
        case let .dabPreset(value): updateDABPreset(value)
        case let .dabStation(value): updateDABStation(value)
        case let .equalizerPreset(value, _): radioState.equalizerPreset = value
        case let .status(value): radioState.status = value
        case let .information(value): radioState.rawInformation = value
        case .albumArt: break
        case let .power(value): radioState.isPoweredOn = value
        case let .connectivity(status, rawValue):
            guard pendingReply != nil else { return }
            resumeReply(with: .success((status, rawValue)))
        case .unknown: break
        }
    }

    private func startScan(automatic: Bool) {
        scanTask?.cancel()
        if !automatic { lastError = nil }
        connectionState = .scanning
        scanTask = Task { [weak self, transport, supportedServiceUUIDs] in
            do {
                try await transport.startScanning(serviceUUIDs: supportedServiceUUIDs)
            } catch is CancellationError {
                return
            } catch {
                guard let self else { return }
                self.reportError("Could not start Bluetooth discovery: \(error.localizedDescription)")
                if automatic { self.scheduleReconnectAfterFailure() }
            }
        }
        guard !automatic else { return }
        scanTimeoutTask?.cancel()
        scanTimeoutTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            guard let self, self.connectionState == .scanning else { return }
            self.stopScan()
            self.reportError(
                "No compatible DEWALT radio was found before discovery timed out.",
                transitionToFailure: false
            )
        }
    }

    private func stopScan() {
        cancelScanTasks()
        Task { [transport] in await transport.stopScanning() }
        if connectionState == .scanning { connectionState = .disconnected }
    }

    private func cancelScanTasks() {
        scanTask?.cancel()
        scanTask = nil
        scanTimeoutTask?.cancel()
        scanTimeoutTask = nil
    }

    private func startAutomaticReconnect() {
        guard !reconnectSuppressed,
              !intentionalDisconnect,
              reconnectTask == nil,
              bluetoothAvailability == .poweredOn,
              activeRadioID == nil,
              let target = knownRadioStore.radioID()
        else { return }

        reconnectTarget = target
        let delay = reconnectPolicy.delay(forAttempt: reconnectAttempt)
        reconnectTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self,
                  self.bluetoothAvailability == .poweredOn,
                  self.activeRadioID == nil,
                  !self.reconnectSuppressed
            else { return }
            self.reconnectAttempt += 1
            self.startScan(automatic: true)
            do { try await Task.sleep(for: self.reconnectPolicy.scanDuration) } catch { return }
            guard self.activeRadioID == nil else { return }
            await self.transport.stopScanning()
            guard !Task.isCancelled else { return }
            if self.connectionState == .scanning { self.connectionState = .disconnected }
            self.reconnectTask = nil
            self.startAutomaticReconnect()
        }
    }

    private func scheduleReconnectAfterFailure() {
        reconnectTask?.cancel()
        reconnectTask = nil
        if connectionState == .scanning { connectionState = .disconnected }
        startAutomaticReconnect()
    }

    private func cancelAutomaticReconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectTarget = nil
        reconnectAttempt = 0
    }

    private func resetConnectionData(
        keepingDiscovery: Bool,
        reason: any Error = CancellationError()
    ) {
        connectionGeneration += 1
        activeRadioID = nil
        connectedRadio = nil
        linkIsReady = false
        packetReassembler.reset()
        authorizationTimeoutTask?.cancel()
        authorizationTimeoutTask = nil
        cancelAuthorizationRetry()
        authorizationHandshake.reset()
        powerPollTask?.cancel()
        powerPollTask = nil
        radioStateIsLive = false
        if !keepingDiscovery { discoveredRadios = [] }
        resumeReply(with: .failure(reason))
        finishWrites(failingWith: reason)
    }

    private func ensureCurrent(_ session: Int) throws {
        guard session == connectionGeneration else { throw CancellationError() }
    }

    @discardableResult
    private func markFailed(_ error: any Error, session: Int) -> Bool {
        guard session == connectionGeneration, !(error is CancellationError) else { return false }
        connectionState = .failed(error.localizedDescription)
        logger.error(error.localizedDescription)
        return true
    }

    private func reportError(_ message: String, transitionToFailure: Bool = true) {
        lastError = message
        if transitionToFailure { connectionState = .failed(message) }
        logger.error(message)
    }

    private func publish(_ event: RadioControllerEvent) {
        for continuation in eventContinuations.values {
            continuation.yield(event)
        }
    }

    private func requireAuthorization() throws {
        guard connectionState == .authorized else { throw RadioBluetoothError.notAuthorized }
    }

    private func firstAvailablePreset(in used: [UInt8]) -> UInt8? {
        (UInt8(1)...UInt8(12)).first { !used.contains($0) }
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

    private typealias ConnectivityReply = (status: ConnectivityStatus?, rawValue: UInt8)
    private typealias WriteCompletion = (Result<Void, any Error>) -> Void

    private struct QueuedWrite {
        let id = UUID()
        let data: Data
        let containsCredential: Bool
        var completion: WriteCompletion?

        init(data: Data, containsCredential: Bool) {
            self.data = data
            self.containsCredential = containsCredential
        }
    }
}

struct ReconnectPolicy: Sendable {
    let delays: [Duration]
    let scanDuration: Duration
    var authorizationTimeout: Duration = .seconds(10)
    /// The pauses before the saved PIN is sent again on the same link.
    var authorizationRetryDelays: [Duration] = [.seconds(2), .seconds(5), .seconds(10)]

    static let production = ReconnectPolicy(
        delays: [.zero, .seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(30)],
        scanDuration: .seconds(15)
    )

    func delay(forAttempt attempt: Int) -> Duration {
        delays[min(attempt, delays.count - 1)]
    }
}

#if !canImport(CoreBluetooth) && !os(Linux)
@MainActor
private final class UnsupportedBluetoothTransport: BluetoothTransport {
    let events = AsyncStream<BluetoothTransportEvent> { continuation in
        continuation.yield(.availability(.unsupported))
        continuation.finish()
    }

    func startScanning(serviceUUIDs: [String]) async throws {
        throw BluetoothTransportError.unavailable("Bluetooth LE is unavailable on this platform.")
    }
    func stopScanning() async {}
    func connect(
        to deviceID: UUID,
        serviceUUIDs: [String],
        commandCharacteristicUUID: String,
        stateCharacteristicUUID: String
    ) async throws {
        throw BluetoothTransportError.unavailable("Bluetooth LE is unavailable on this platform.")
    }
    func disconnect() async {}
    func write(_ data: Data, withResponse: Bool) async throws {
        throw BluetoothTransportError.unavailable("Bluetooth LE is unavailable on this platform.")
    }
}
#endif
