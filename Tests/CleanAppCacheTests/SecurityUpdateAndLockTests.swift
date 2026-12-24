import XCTest
@testable import CleanAppCacheLib

final class SecurityUpdateAndLockTests: XCTestCase {
    private let on = "Automatic checking for updates is turned on"
    private let off = "Automatic checking for updates is turned off"

    private func updates(_ schedule: String?, _ values: [String: Any]?) throws -> SecurityCheck {
        let data = try values.map { try PropertyListSerialization.data(fromPropertyList: $0, format: .xml, options: 0) }
        return SecurityAuditManager.updatesCheck(schedule: schedule, propertyList: data)
    }

    private func lock(_ status: String?, ask: String? = nil) -> SecurityCheck {
        SecurityAuditManager.screenLockCheck(lockStatus: status, askForPassword: ask)
    }

    func testDisabledSecurityInstallsAreAFinding() throws {
        for key in ["CriticalUpdateInstall", "ConfigDataInstall"] {
            let check = try updates(on, [key: false])
            XCTAssertEqual(check.status, .warn, key)
            XCTAssertEqual(check.detailKey, "sec.updates.securityOff")
            XCTAssertNotNil(check.fixHintKey)
        }
        XCTAssertEqual(try updates(off, ["CriticalUpdateInstall": false]).detailKey, "sec.updates.off")
    }

    func testMissingOrUnexpectedKeysAreNotReadAsOff() throws {
        XCTAssertEqual(try updates(on, [:]).detailKey, "sec.updates.on")
        XCTAssertEqual(try updates(on, nil).status, .pass)
        XCTAssertEqual(try updates(on, ["CriticalUpdateInstall": "no", "ConfigDataInstall": 2]).status, .pass)
        XCTAssertEqual(try updates(nil, nil).status, .unknown)
        XCTAssertEqual(try updates(nil, ["AutomaticCheckEnabled": true]).status, .pass)
        XCTAssertEqual(try updates(nil, ["AutomaticCheckEnabled": false]).status, .warn)
    }

    func testManualMacOSInstallIsStatedWithoutAPenalty() throws {
        let check = try updates(on, ["AutomaticallyInstallMacOSUpdates": false, "CriticalUpdateInstall": true])
        XCTAssertEqual(check.status, .pass)
        XCTAssertEqual(check.detailKey, "sec.updates.manual.on")
    }

    func testScreenLockDelay() {
        let prefix = "2026-12-24 13:17:11.818 sysadminctl[82288:3656574] screenLock "
        XCTAssertEqual(lock(prefix + "delay is immediate").detailKey, "sec.screenlock.on")
        XCTAssertNil(lock(prefix + "delay is immediate").detailDelay)
        XCTAssertEqual(lock(prefix + "delay is 0 seconds").detailKey, "sec.screenlock.on")

        let short = lock(prefix + "delay is 300 seconds")
        XCTAssertEqual(short.status, .pass)
        XCTAssertEqual(short.detailDelay, 300)

        let long = lock(prefix + "delay is 14400 seconds")
        XCTAssertEqual(long.status, .warn)
        XCTAssertEqual(long.detailDelay, 14400)
        XCTAssertNotNil(long.fixHintKey)

        XCTAssertEqual(lock(prefix + "is off").status, .warn)
        XCTAssertEqual(lock(prefix + "is off").detailKey, "sec.screenlock.off")
        XCTAssertEqual(lock(prefix + "delay is unavailable").status, .unknown)
        XCTAssertEqual(lock(nil).status, .unknown)
        XCTAssertEqual(lock(nil, ask: "1").status, .pass)
        XCTAssertEqual(lock(nil, ask: "0").status, .warn)
    }

    @MainActor
    func testEveryDetailKeyHasText() {
        for key in ["sec.updates.securityOff", "sec.updates.manual.on", "sec.screenlock.delay.on"] {
            XCTAssertNotNil(Localizer.shared.opt(key), key)
        }
    }
}
