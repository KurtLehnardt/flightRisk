import XCTest
@testable import FlightRisk

final class MissionSettingsTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUp() {
        suite = "mission-settings-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    func testTheAppFliesFromThePhoneUntilAGroundStationIsSaved() {
        XCTAssertTrue(UserDefaultsMissionSettings(defaults: defaults).phoneMode)
        defaults.set("ws://192.168.1.20:5555", forKey: GroundConnectionSettings.addressKey)
        XCTAssertFalse(UserDefaultsMissionSettings(defaults: defaults).phoneMode)
    }

    func testTheUsersModeWinsOverTheGroundAddressAndSurvivesARestart() {
        defaults.set("ws://192.168.1.20:5555", forKey: GroundConnectionSettings.addressKey)
        UserDefaultsMissionSettings(defaults: defaults).phoneMode = true
        XCTAssertTrue(UserDefaultsMissionSettings(defaults: defaults).phoneMode)
        UserDefaultsMissionSettings(defaults: defaults).phoneMode = false
        XCTAssertFalse(UserDefaultsMissionSettings(defaults: defaults).phoneMode)
    }

    func testNeverShowThisAgainIsKept() {
        XCTAssertFalse(UserDefaultsMissionSettings(defaults: defaults).capWarningHidden)
        UserDefaultsMissionSettings(defaults: defaults).capWarningHidden = true
        XCTAssertTrue(UserDefaultsMissionSettings(defaults: defaults).capWarningHidden)
    }

    func testTheCapItselfIsNeverStored() {
        let keys = Set(defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("flightrisk_mission") })
        XCTAssertTrue(keys.isEmpty)
        UserDefaultsMissionSettings(defaults: defaults).capWarningHidden = true
        UserDefaultsMissionSettings(defaults: defaults).phoneMode = true
        let stored = Set(defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("flightrisk_mission") })
        XCTAssertEqual(stored, [UserDefaultsMissionSettings.capWarningHiddenKey, UserDefaultsMissionSettings.phoneModeKey])
    }
}
