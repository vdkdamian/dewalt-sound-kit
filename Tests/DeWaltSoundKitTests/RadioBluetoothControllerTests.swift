import Foundation
import XCTest
@testable import DeWaltSoundKit

@MainActor
final class RadioBluetoothControllerTests: XCTestCase {
    func testUnavailableAdapterRejectsScanning() async {
        let harness = makeHarness()
        harness.transport.emit(.availability(.poweredOff))
        await waitUntil { harness.controller.bluetoothAvailability == .poweredOff }

        XCTAssertThrowsError(try harness.controller.startScanning()) { error in
            XCTAssertEqual(error as? RadioBluetoothError, .bluetoothUnavailable(.poweredOff))
        }
    }

    func testUnknownRadioCannotConnect() async {
        let harness = makeHarness()
        harness.transport.emit(.availability(.poweredOn))
        await waitUntil { harness.controller.bluetoothAvailability == .poweredOn }

        do {
            try await harness.controller.connect(to: UUID())
            XCTFail("Expected an unavailable-radio error")
        } catch {
            XCTAssertEqual(error as? RadioBluetoothError, .radioUnavailable)
        }
    }

    func testGATTConnectionFailureBecomesFailedState() async throws {
        let harness = makeHarness()
        let radioID = UUID()
        harness.transport.connectError = BluetoothTransportError.missingStateCharacteristic
        await discover(radioID, in: harness)

        do {
            try await harness.controller.connect(to: radioID)
            XCTFail("Expected connection failure")
        } catch {
            guard case .connectionFailed = error as? RadioBluetoothError else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        guard case .failed = harness.controller.connectionState else {
            return XCTFail("Expected failed state")
        }
        XCTAssertEqual(harness.transport.disconnectCount, 1)
    }

    func testConnectionTimeoutIsPropagated() async {
        let harness = makeHarness()
        let radioID = UUID()
        harness.transport.connectError = BluetoothTransportError.timedOut("connecting")
        await discover(radioID, in: harness)

        await XCTAssertThrowsErrorAsync(try await harness.controller.connect(to: radioID))
        guard case let .failed(message) = harness.controller.connectionState else {
            return XCTFail("Expected failed state")
        }
        XCTAssertTrue(message.contains("timed out"))
    }

    func testAuthorizationAndUnexpectedDisconnectStartReconnectScan() async throws {
        let harness = makeHarness()
        let radioID = UUID()
        await discover(radioID, in: harness)
        try await authorize(radioID, in: harness)
        XCTAssertEqual(harness.controller.connectionState, .authorized)

        let scansBeforeDrop = harness.transport.startScanCount
        harness.transport.emit(.disconnected(deviceID: radioID, reason: "link loss"))
        await waitUntil { harness.transport.startScanCount > scansBeforeDrop }

        XCTAssertEqual(harness.controller.connectionState, .scanning)
        XCTAssertTrue(harness.controller.lastError?.contains("link loss") == true)
    }

    func testIntentionalDisconnectDoesNotReconnect() async throws {
        let harness = makeHarness()
        let radioID = UUID()
        await discover(radioID, in: harness)
        try await authorize(radioID, in: harness)
        let scansBeforeDisconnect = harness.transport.startScanCount

        await harness.controller.disconnect()
        try await Task.sleep(for: .milliseconds(40))

        XCTAssertEqual(harness.controller.connectionState, .disconnected)
        XCTAssertEqual(harness.transport.startScanCount, scansBeforeDisconnect)
    }

    func testPowerCommandUsesDedicatedProtocolCommand() async throws {
        let harness = makeHarness()
        let radioID = UUID()
        await discover(radioID, in: harness)
        try await authorize(radioID, in: harness)

        try await harness.controller.setPower(false)
        try await harness.controller.setPower(true)

        XCTAssertEqual(harness.transport.writes.filter { $0.first == 0x66 }, [Data([0x66, 0]), Data([0x66, 1])])
    }

    func testAsksForPowerWhileConnectedAndForgetsItOnReconnect() async throws {
        let harness = makeHarness()
        let radioID = UUID()
        func questions() -> Int { harness.transport.writes.count { $0 == Data([0x68]) } }
        await discover(radioID, in: harness)
        XCTAssertNil(harness.controller.radioStateDate)
        try await authorize(radioID, in: harness)
        await waitUntil { questions() >= 3 }

        harness.transport.emit(.notification(Data([0x68, 1])))
        await waitUntil { harness.controller.radioState.isPoweredOn == true }
        let date = try XCTUnwrap(harness.controller.radioStateDate)

        harness.transport.emit(.disconnected(deviceID: radioID, reason: "link loss"))
        await waitUntil { harness.controller.connectionState != .authorized }
        XCTAssertFalse(harness.controller.radioStateIsLive)
        XCTAssertEqual(harness.controller.radioStateDate, date)
        let asked = questions()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(questions(), asked)

        // The code is saved now, so one acknowledgement is enough.
        let writes = harness.transport.writes.count
        harness.transport.emit(.discovered(BluetoothTransportDevice(id: radioID, name: "Test Radio", rssi: -42)))
        await waitUntil { harness.transport.writes.count > writes }
        harness.transport.emit(.notification(Data([0x61, 0x01])))
        await waitUntil { harness.controller.connectionState == .authorized }
        XCTAssertNil(harness.controller.radioState.isPoweredOn)
    }

    func testMalformedNotificationDoesNotPublishUserFacingError() async throws {
        let harness = makeHarness()
        let radioID = UUID()
        await discover(radioID, in: harness)
        try await authorize(radioID, in: harness)

        harness.transport.emit(.notification(Data([0x02, 4, 1, 2, 3, 4, 5])))
        try await Task.sleep(for: .milliseconds(20))

        XCTAssertNil(harness.controller.lastError)
        XCTAssertEqual(harness.controller.connectionState, .authorized)
    }

    func testRequestReconnectResumesPolicyAfterIntentionalDisconnect() async throws {
        let harness = makeHarness()
        let radioID = UUID()
        await discover(radioID, in: harness)
        try await authorize(radioID, in: harness)
        await harness.controller.disconnect()
        let scansBeforeReconnect = harness.transport.startScanCount

        harness.controller.requestReconnect()
        await waitUntil { harness.transport.startScanCount > scansBeforeReconnect }

        XCTAssertEqual(harness.controller.connectionState, .scanning)
        XCTAssertEqual(harness.controller.configuredRadioID, radioID)
    }

    func testPreviouslyAuthorizedRadioDoesNotScanBeforeReconnectIsEnabled() async {
        let radioID = UUID()
        let harness = makeHarness(configuredRadioID: radioID, autoReconnect: false)
        await discover(radioID, in: harness)
        XCTAssertEqual(harness.controller.connectionState, .disconnected)
        XCTAssertEqual(harness.transport.startScanCount, 0)

        harness.controller.requestReconnect()
        await waitUntil { harness.transport.startScanCount > 0 }
        XCTAssertEqual(harness.controller.connectionState, .scanning)
    }

    func testReleasePreventsConnectionWhileScanCleanupIsSuspended() async {
        let harness = makeHarness()
        let radioID = UUID()
        await discover(radioID, in: harness)
        let (entered, enteredSignal) = AsyncStream<Void>.makeStream()
        let (resume, resumeSignal) = AsyncStream<Void>.makeStream()
        harness.transport.nextScanStop = {
            enteredSignal.finish()
            for await _ in resume {}
        }

        let connect = Task { try await harness.controller.connect(to: radioID) }
        for await _ in entered {}
        await harness.controller.disconnect()
        resumeSignal.finish()

        do {
            try await connect.value
            XCTFail("Expected the interrupted connection to be cancelled")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(harness.transport.connectCount, 0)
        XCTAssertEqual(harness.controller.connectionState, .disconnected)
    }

    func testControllerEventsPublishStateChanges() async {
        let harness = makeHarness()
        let stream = harness.controller.events()
        var iterator = stream.makeAsyncIterator()

        harness.transport.emit(.availability(.poweredOn))

        guard case let .bluetoothAvailabilityChanged(value) = await iterator.next() else {
            return XCTFail("Expected a Bluetooth availability event")
        }
        XCTAssertEqual(value, .poweredOn)
    }

    func testDisconnectCancelsPendingConnection() async {
        let harness = makeHarness()
        let radioID = UUID()
        harness.transport.suspendConnect = true
        await discover(radioID, in: harness)

        let connection = Task { try await harness.controller.connect(to: radioID) }
        await waitUntil { harness.transport.hasPendingConnection }
        await harness.controller.disconnect()

        do {
            try await connection.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(harness.controller.connectionState, .disconnected)
    }

    func testSilentRadioGetsTheSavedPINAgainWithoutReportingAFailure() async throws {
        let harness = makeHarness()
        let radioID = UUID()
        await discover(radioID, in: harness)
        try await reconnectWithoutReply(radioID, in: harness)
        let pin = try RadioCommandEncoder.registerUserCode("1234")
        let writes = harness.transport.writes.count

        await waitUntil { harness.transport.writes.count > writes }
        XCTAssertEqual(harness.transport.writes.last, pin)
        XCTAssertEqual(harness.controller.connectionState, .authorizing)
        XCTAssertNil(harness.controller.lastError)

        harness.transport.emit(.notification(Data([0x61, 0x01])))
        await waitUntil { harness.controller.connectionState == .authorized }
        XCTAssertEqual(harness.transport.disconnectCount, 0)
    }

    func testRadioThatStaysSilentIsReconnected() async throws {
        let harness = makeHarness()
        let radioID = UUID()
        await discover(radioID, in: harness)
        try await reconnectWithoutReply(radioID, in: harness)
        let scans = harness.transport.startScanCount

        await waitUntil { harness.transport.startScanCount > scans }
        XCTAssertEqual(harness.transport.disconnectCount, 1)
        XCTAssertTrue(harness.controller.lastError?.contains("timed out") == true)
    }

    func testRejectedPINIsReportedAndNotRepeated() async throws {
        let harness = makeHarness()
        let radioID = UUID()
        await discover(radioID, in: harness)
        try await reconnectWithoutReply(radioID, in: harness)
        let before = harness.transport.writes.count
        await waitUntil { harness.transport.writes.count > before }

        harness.transport.emit(.notification(Data([0x61, 0x00])))
        await waitUntil {
            if case .failed = harness.controller.connectionState { true } else { false }
        }
        let writes = harness.transport.writes.count
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(harness.transport.writes.count, writes)
        XCTAssertEqual(harness.transport.disconnectCount, 0)
    }

    func testDisconnectStopsRepeatingThePIN() async throws {
        let harness = makeHarness()
        let radioID = UUID()
        await discover(radioID, in: harness)
        try await reconnectWithoutReply(radioID, in: harness)

        await harness.controller.disconnect()
        let writes = harness.transport.writes.count
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(harness.transport.writes.count, writes)
        XCTAssertEqual(harness.controller.connectionState, .disconnected)
    }

    /// Pairs once, loses the link and lets the automatic connection send the saved PIN unanswered.
    private func reconnectWithoutReply(_ radioID: UUID, in harness: Harness) async throws {
        try await authorize(radioID, in: harness)
        let writes = harness.transport.writes.count
        let scans = harness.transport.startScanCount
        harness.transport.emit(.disconnected(deviceID: radioID, reason: nil))
        await waitUntil { harness.transport.startScanCount > scans }
        await discover(radioID, in: harness)
        await waitUntil { harness.transport.writes.count > writes }
    }

    private func makeHarness(configuredRadioID: UUID? = nil, autoReconnect: Bool = true) -> Harness {
        let transport = MockBluetoothTransport()
        let store = TestAuthorizationCodeStore()
        let suite = "RadioBluetoothControllerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let knownRadioStore = KnownRadioStore(defaults: defaults)
        if let configuredRadioID { knownRadioStore.save(configuredRadioID) }
        let controller = RadioBluetoothController(
            transport: transport,
            codeStore: store,
            knownRadioStore: knownRadioStore,
            reconnectPolicy: ReconnectPolicy(
                delays: [.zero, .milliseconds(10)],
                scanDuration: .milliseconds(50),
                authorizationTimeout: .milliseconds(60),
                authorizationRetryDelays: [.milliseconds(20), .milliseconds(20)]
            ),
            powerPollInterval: .milliseconds(10),
            autoReconnect: autoReconnect
        )
        return Harness(controller: controller, transport: transport)
    }

    private func discover(_ radioID: UUID, in harness: Harness) async {
        harness.transport.emit(.availability(.poweredOn))
        harness.transport.emit(.discovered(BluetoothTransportDevice(
            id: radioID,
            name: "Test Radio",
            rssi: -42
        )))
        await waitUntil {
            harness.controller.bluetoothAvailability == .poweredOn
                && harness.controller.discoveredRadios.contains(where: { $0.id == radioID })
        }
    }

    private func authorize(_ radioID: UUID, in harness: Harness) async throws {
        let connect = Task { try await harness.controller.connect(to: radioID) }
        await waitUntil { harness.transport.writes.count >= 1 }
        harness.transport.emit(.notification(Data([0x61, 0x01])))
        try await connect.value
        XCTAssertEqual(harness.controller.connectionState, .authorizationCodeRequired)

        let submit = Task { try await harness.controller.submitAuthorizationCode("1234") }
        await waitUntil { harness.transport.writes.count >= 2 }
        harness.transport.emit(.notification(Data([0x61, 0x01])))
        try await submit.value
        await waitUntil { harness.transport.writes.count >= 3 }
    }

    private func waitUntil(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @escaping @MainActor () -> Bool
    ) async {
        for _ in 0..<100 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Condition was not met before timeout", file: file, line: line)
    }

    private func XCTAssertThrowsErrorAsync(
        _ expression: @autoclosure () async throws -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            try await expression()
            XCTFail("Expected an error", file: file, line: line)
        } catch {}
    }

    private struct Harness {
        let controller: RadioBluetoothController
        let transport: MockBluetoothTransport
    }
}

@MainActor
private final class MockBluetoothTransport: BluetoothTransport {
    let events: AsyncStream<BluetoothTransportEvent>
    private let continuation: AsyncStream<BluetoothTransportEvent>.Continuation

    var connectError: (any Error)?
    var suspendConnect = false
    var nextScanStop: (@MainActor () async -> Void)?
    private(set) var connectCount = 0
    private(set) var startScanCount = 0
    private(set) var stopScanCount = 0
    private(set) var disconnectCount = 0
    private(set) var writes: [Data] = []
    private var connectContinuation: CheckedContinuation<Void, any Error>?

    var hasPendingConnection: Bool { connectContinuation != nil }

    init() {
        var continuation: AsyncStream<BluetoothTransportEvent>.Continuation!
        events = AsyncStream(bufferingPolicy: .bufferingNewest(32)) { continuation = $0 }
        self.continuation = continuation
    }

    func emit(_ event: BluetoothTransportEvent) {
        continuation.yield(event)
    }

    func startScanning(serviceUUIDs: [String]) async throws { startScanCount += 1 }
    func stopScanning() async {
        stopScanCount += 1
        let next = nextScanStop
        nextScanStop = nil
        await next?()
    }

    func connect(
        to deviceID: UUID,
        serviceUUIDs: [String],
        commandCharacteristicUUID: String,
        stateCharacteristicUUID: String
    ) async throws {
        connectCount += 1
        if let connectError { throw connectError }
        if suspendConnect {
            try await withCheckedThrowingContinuation { connectContinuation = $0 }
        }
    }

    func disconnect() async {
        disconnectCount += 1
        connectContinuation?.resume(throwing: CancellationError())
        connectContinuation = nil
    }

    func write(_ data: Data, withResponse: Bool) async throws {
        writes.append(data)
    }
}

private final class TestAuthorizationCodeStore: AuthorizationCodeStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UUID: String] = [:]

    func code(for peripheralID: UUID) throws -> String? {
        lock.withLock { values[peripheralID] }
    }

    func save(_ code: String, for peripheralID: UUID) throws {
        lock.withLock { values[peripheralID] = code }
    }

    func removeCode(for peripheralID: UUID) throws {
        _ = lock.withLock { values.removeValue(forKey: peripheralID) }
    }
}
