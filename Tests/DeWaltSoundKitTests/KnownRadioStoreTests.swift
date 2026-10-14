import Foundation
import XCTest
@testable import DeWaltSoundKit

final class KnownRadioStoreTests: XCTestCase {

    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "KnownRadioStoreTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testNoRememberedRadioReturnsNil() {
        XCTAssertNil(KnownRadioStore(defaults: defaults).radioID())
    }

    func testSavedRadioCanBeRecoveredOnNextLaunch() {
        let radioID = UUID()

        KnownRadioStore(defaults: defaults).save(radioID)

        XCTAssertEqual(KnownRadioStore(defaults: defaults).radioID(), radioID)
    }

    func testMalformedStoredIdentifierIsIgnored() {
        defaults.set("not-a-uuid", forKey: "com.novem.DeWaltSound.lastAuthorizedPeripheral")

        XCTAssertNil(KnownRadioStore(defaults: defaults).radioID())
    }
}
