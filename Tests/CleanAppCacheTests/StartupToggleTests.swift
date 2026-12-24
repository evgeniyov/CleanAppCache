import XCTest
@testable import CleanAppCacheLib

/// Turning a startup agent off writes only a launchd override; the agent's
/// plist is never rewritten. A recording stand-in replaces `launchctl`, so
/// nothing here touches the real launchd override database.
final class StartupToggleTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("startup-toggle-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: root)
    }

    private final class Recorder: @unchecked Sendable {
        var calls: [[String]] = []
        var failVerbs: Set<String> = []
        func run(_ args: [String]) -> String? {
            calls.append(args)
            return failVerbs.contains(args[0]) ? nil : ""
        }
    }

    private func agent(scope: StartupItem.Scope = .userAgent, disabled: Bool? = nil,
                       writePlist: Bool = true) throws -> StartupItem {
        let url = root.appendingPathComponent("com.cacfixture.agent.plist")
        if writePlist {
            var plist: [String: Any] = ["Label": "com.cacfixture.agent",
                                        "ProgramArguments": ["/usr/bin/true"], "RunAtLoad": true]
            if let disabled { plist["Disabled"] = disabled }
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: url)
        }
        return StartupItem(label: "com.cacfixture.agent", program: "/usr/bin/true", plistURL: url,
                           scope: scope, runAtLoad: true, isEnabled: disabled != true)
    }

    private func plist(_ item: StartupItem) throws -> [String: Any] {
        let data = try Data(contentsOf: item.plistURL)
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    func testTurningAUserAgentOffWritesTheOverrideBootsItOutAndLeavesThePlist() async throws {
        let item = try agent()
        let before = try Data(contentsOf: item.plistURL)
        let launchctl = Recorder()

        let ok = await StartupManager.shared.setEnabled(false, for: item, launchctl: launchctl.run)

        XCTAssertTrue(ok)
        XCTAssertEqual(try Data(contentsOf: item.plistURL), before, "the vendor's plist is not rewritten")
        XCTAssertEqual(launchctl.calls, [["disable", "gui/\(getuid())/com.cacfixture.agent"],
                                         ["bootout", "gui/\(getuid())", item.plistURL.path]])
    }

    func testTurningAUserAgentBackOnEnablesTheOverrideAndBootstrapsIt() async throws {
        let item = try agent(disabled: true)
        let launchctl = Recorder()

        let ok = await StartupManager.shared.setEnabled(true, for: item, launchctl: launchctl.run)

        XCTAssertTrue(ok)
        XCTAssertEqual(try plist(item)["Disabled"] as? Bool, true, "the override, not the plist, decides")
        XCTAssertEqual(launchctl.calls.map { $0[0] }, ["enable", "bootstrap"])
    }

    func testFailedOverrideReportsFailureAndLeavesThePlist() async throws {
        let item = try agent()
        let before = try Data(contentsOf: item.plistURL)
        let launchctl = Recorder()
        launchctl.failVerbs = ["disable"]

        let ok = await StartupManager.shared.setEnabled(false, for: item, launchctl: launchctl.run)

        XCTAssertFalse(ok)
        XCTAssertEqual(try Data(contentsOf: item.plistURL), before)
        XCTAssertEqual(launchctl.calls.map { $0[0] }, ["disable"], "a failed override stops before bootout")
    }

    func testFailedBootoutIsNotFatalBecauseTheChangePersistsAcrossLogin() async throws {
        let item = try agent()
        let launchctl = Recorder()
        launchctl.failVerbs = ["bootout"]

        let ok = await StartupManager.shared.setEnabled(false, for: item, launchctl: launchctl.run)

        XCTAssertTrue(ok)
        XCTAssertEqual(launchctl.calls.map { $0[0] }, ["disable", "bootout"])
    }

    func testGlobalAgentPlistStaysUntouched() async throws {
        let item = try agent(scope: .globalAgent)
        let before = try Data(contentsOf: item.plistURL)
        let launchctl = Recorder()

        let ok = await StartupManager.shared.setEnabled(false, for: item, launchctl: launchctl.run)

        XCTAssertTrue(ok)
        XCTAssertEqual(try Data(contentsOf: item.plistURL), before)
        XCTAssertEqual(launchctl.calls.first, ["disable", "gui/\(getuid())/com.cacfixture.agent"])
    }

    func testUnreadablePlistFailsBeforeAnyLaunchctlCall() async throws {
        let item = try agent(writePlist: false)
        let launchctl = Recorder()

        let ok = await StartupManager.shared.setEnabled(false, for: item, launchctl: launchctl.run)

        XCTAssertFalse(ok)
        XCTAssertTrue(launchctl.calls.isEmpty)
    }

    func testLoginItemsAndDaemonsAreNotToggledHere() async throws {
        let launchctl = Recorder()
        for scope in [StartupItem.Scope.loginItem, .daemon] {
            let item = try agent(scope: scope)
            let ok = await StartupManager.shared.setEnabled(false, for: item, launchctl: launchctl.run)
            XCTAssertFalse(ok, "\(scope)")
            XCTAssertEqual(try plist(item)["Disabled"] as? Bool, nil)
        }
        XCTAssertTrue(launchctl.calls.isEmpty)
    }

    // MARK: - What turn-off acts on, and what never reaches root

    @MainActor
    func testActionableKeepsLoginItemsAndEnabledJobsOnly() throws {
        let enabled = try agent(scope: .userAgent)
        let alreadyOff = try agent(scope: .globalAgent, disabled: true)
        let login = StartupItem(label: "Editor", program: "/Applications/Editor.app/x", plistURL: root,
                                scope: .loginItem, runAtLoad: true, isEnabled: false)

        let result = StartupViewModel.actionable([enabled, alreadyOff, login])

        XCTAssertEqual(result.map(\.scope), [.userAgent, .loginItem])
    }

    func testDisableDaemonsRefusesNonDaemonsAndUnsafeLabelsWithoutAskingForAPassword() async throws {
        let userAgent = try agent(scope: .userAgent)
        let hostile = StartupItem(label: "com.example; rm -rf /", program: "/x", plistURL: root,
                                  scope: .daemon, runAtLoad: true, isEnabled: true)

        let result = await StartupManager.shared.disableDaemons([userAgent, hostile], prompt: "unused")

        XCTAssertTrue(result.disabled.isEmpty)
        XCTAssertEqual(result.outcome, .failed, "no dialog may open when nothing qualifies")
    }

    // MARK: - Login items

    func testLoginItemLinesParseNamesAndPathsAndSkipBlanks() {
        let items = StartupManager.parseLoginItems("Editor\t/Applications/Editor.app/\n\t\n\t/Applications/Tool.app\n")

        XCTAssertEqual(items.map(\.label), ["Editor", "Tool.app"])
        XCTAssertEqual(items.map(\.program), ["/Applications/Editor.app/", "/Applications/Tool.app"])
        XCTAssertTrue(items.allSatisfy { $0.scope == .loginItem })
    }

    func testLoginItemRemovalUsesTheSelectedPathAndRequiresAUniqueMatch() async throws {
        let rows = StartupManager.parseLoginItems("Editor\t/one/Editor.app\nEditor\t/two/Editor.app ")
        XCTAssertEqual(rows.count, 2)
        let selected = try XCTUnwrap(rows.last)
        let removed = await StartupManager.removeLoginItem(selected) { _, arguments, _ in
            XCTAssertEqual(arguments, ["/two/Editor.app "])
            return .init(status: 0, stdout: "true", stderr: "", timedOut: false)
        }
        XCTAssertTrue(removed)
        let ambiguous = await StartupManager.removeLoginItem(selected) { _, _, _ in
            .init(status: 0, stdout: "false", stderr: "", timedOut: false)
        }
        XCTAssertFalse(ambiguous)

    }

    @MainActor
    func testLoginItemsOfMissingAppsAreSeparateRowsRemovedByName() async throws {
        let rows = StartupManager.parseLoginItems("Shot.tool\tmissing value\nEditor\t\nTwin\tmissing value\nTwin\t/Applications/Twin.app\nSame\tmissing value\nSame\tmissing value")
        XCTAssertEqual(Set(rows.map(\.id)).count, 6)
        XCTAssertEqual(rows.map(\.isAppMissing), [true, true, true, false, true, true])
        XCTAssertEqual(rows[0].displayName, "Shot.tool")
        XCTAssertFalse(rows[0].runAtLoad, "an item without an app starts nothing")
        XCTAssertEqual(StartupViewModel.actionable(rows).map(\.label), ["Shot.tool", "Editor", "Twin"])
        XCTAssertEqual(StartupViewModel.actionable(rows).last?.program, "/Applications/Twin.app")

        let removed = await StartupManager.removeLoginItem(rows[0]) { script, arguments, _ in
            XCTAssertEqual(script, StartupManager.removeMissingLoginItemScript)
            XCTAssertEqual(arguments, ["Shot.tool"])
            return .init(status: 0, stdout: "true", stderr: "", timedOut: false)
        }
        XCTAssertTrue(removed)
        let refused = await StartupManager.removeLoginItem(rows[2]) { _, _, _ in
            XCTFail("A name shared by two login items must never reach System Events")
            return .init(status: 0, stdout: "true", stderr: "", timedOut: false)
        }
        XCTAssertFalse(refused)
    }

    // MARK: - What starts at login

    func testKeepAliveCountsAsLoginStartAndPlistsWithoutAProgramAreSkipped() async throws {
        func parsed(_ extra: [String: Any], program: Bool = true) async throws -> StartupItem? {
            var plist: [String: Any] = ["Label": "com.cacfixture.job"]
            if program { plist["Program"] = "/usr/bin/true" }
            let url = root.appendingPathComponent("com.cacfixture.job.plist")
            try PropertyListSerialization.data(fromPropertyList: plist.merging(extra) { $1 }, format: .xml, options: 0)
                .write(to: url)
            return await StartupManager.shared.parse(url: url, scope: .userAgent)
        }
        let cases: [([String: Any], Bool)] = [
            ([:], false), (["RunAtLoad": true], true), (["RunAtLoad": false, "KeepAlive": true], true),
            (["KeepAlive": false], false), (["KeepAlive": ["SuccessfulExit": false]], true),
            (["KeepAlive": ["SuccessfulExit": false, "AfterInitialDemand": true]], false),
            (["KeepAlive": ["PathState": ["/x": true]]], false)
        ]
        for (extra, expected) in cases {
            let item = try await parsed(extra)
            XCTAssertEqual(item?.runAtLoad, expected, "\(extra)")
        }
        let empty = try await parsed(["Disabled": true], program: false)
        XCTAssertNil(empty)
        let bundled = try await parsed(["BundleProgram": "Contents/MacOS/x"], program: false)
        XCTAssertNotNil(bundled)
    }

    @MainActor
    func testDisableBatchOwnsTheViewModelBeforeItSuspends() throws {
        let target = try agent(writePlist: false)
        let vm = StartupViewModel()
        vm.turnOff([target])
        XCTAssertTrue(vm.isTurningOff)
        vm.scan()
        XCTAssertFalse(vm.isScanning)
        vm.turnOff([target])
        XCTAssertTrue(vm.isTurningOff)
    }
}
