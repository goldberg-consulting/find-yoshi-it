import XCTest
@testable import FindAnythingApp

final class NetworkShareRecoveryTests: XCTestCase {
    @MainActor
    func test_home_wifi_gate_and_wired_or_redacted_ssid_fallback() {
        XCTAssertTrue(NetworkShareRecovery.permitsRecovery(usesWiFi: true, ssid: "HomeWiFi", homeSSID: "HomeWiFi"))
        XCTAssertFalse(NetworkShareRecovery.permitsRecovery(usesWiFi: true, ssid: "Coffee Shop", homeSSID: "HomeWiFi"))
        XCTAssertTrue(NetworkShareRecovery.permitsRecovery(usesWiFi: false, ssid: nil, homeSSID: "HomeWiFi"))
        XCTAssertTrue(NetworkShareRecovery.permitsRecovery(usesWiFi: true, ssid: nil, homeSSID: "HomeWiFi"))
        XCTAssertFalse(NetworkShareRecovery.permitsRecovery(usesWiFi: true, ssid: "Coffee Shop", homeSSID: ""))
        XCTAssertTrue(NetworkShareRecovery.permitsRecovery(usesWiFi: true, ssid: nil, homeSSID: ""))
        XCTAssertTrue(NetworkShareRecovery.permitsRecovery(usesWiFi: false, ssid: nil, homeSSID: ""))
    }
}
