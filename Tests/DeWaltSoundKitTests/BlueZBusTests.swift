#if os(Linux)
import DBUS
import Glibc
import XCTest
@testable import DeWaltSoundKit

final class BlueZBusTests: XCTestCase {
    // Exercise the same system bus policy as the non-root Pi service.
    func testUnprivilegedBusCheckKeepsConnectionUsable() async throws {
        guard getuid() != 0, FileManager.default.fileExists(atPath: "/run/dbus/system_bus_socket") else {
            throw XCTSkip("Requires a system bus and an unprivileged test user")
        }
        try await DBusClient.withSystemBus(auth: .external(userID: String(getuid()))) { bus in
            for _ in 0..<3 {
                try await BlueZBluetoothTransport.checkBus(bus)
            }
        }
    }
}
#endif
