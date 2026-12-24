import XCTest
@testable import CleanAppCacheLib

/// Every launchd call goes to a recorder and every plist lives in a temporary
/// folder, so nothing here reads or changes the real launchd state.
final class UninstallBackgroundJobTests: XCTestCase {
    private final class Recorder: @unchecked Sendable {
        var calls: [String] = []
        var failVerbs: Set<String> = []
        var overrides: [String: Bool]? = [:]
        func run(_ args: [String]) -> String? {
            if args[0] == "enable" || args[0] == "disable" { calls.append(args.joined(separator: " ")) }
            return failVerbs.contains(args[0]) ? nil : ""
        }
    }

    private var root: URL!
    private var app: InstalledApp!
    private let launchd = Recorder()
    private let label = "com.cacfixture.jobs.agent"
    private var inside: String { app.url.path + "/Contents/MacOS/fixture" }
    private var off: String { "disable gui/\(getuid())/\(label)" }
    private var on: String { "enable gui/\(getuid())/\(label)" }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("uninstall-jobs-\(UUID().uuidString)")
        for folder in ["Agents", "Daemons"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder),
                                                    withIntermediateDirectories: true)
        }
        let bundle = root.appendingPathComponent("Jobs.app")
        try writeTestApplication(bundle, id: "com.cacfixture.jobs")
        app = InstalledApp(url: bundle, name: "Jobs", bundleIdentifier: "com.cacfixture.jobs", version: nil,
                           size: 0, associatedFiles: [], installDate: nil)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    private func plist(_ label: String, program: String, folder: String = "Agents",
                       disabled: Bool = false) throws -> URL {
        let url = root.appendingPathComponent(folder).appendingPathComponent(label + ".plist")
        let content: [String: Any] = ["Label": label, "ProgramArguments": [program, "run"],
                                      "KeepAlive": true, "Disabled": disabled]
        try PropertyListSerialization.data(fromPropertyList: content, format: .xml, options: 0).write(to: url)
        return url
    }

    private var jobs: BundleJobs {
        let launchd = launchd
        return BundleJobs(
            directories: [(root.appendingPathComponent("Agents"), .userAgent),
                          (root.appendingPathComponent("Daemons"), .daemon)],
            overrides: { _ in launchd.overrides },
            setEnabled: { await StartupManager.shared.setEnabled($0, for: $1, launchctl: launchd.run) })
    }

    private func check() async throws -> AppManager.UninstallCheck {
        let checks = await AppManager.shared.check([app], jobs: jobs)
        return try XCTUnwrap(checks.first)
    }

    private func uninstall(_ agents: [StartupItem],
                           running: @escaping @Sendable (URL) -> Bool? = { _ in false }) async throws
        -> AppManager.UninstallResult {
        let results = await AppManager.shared.uninstall([app], adminPrompt: "unused", confirmedAgents: agents,
                                                        jobs: jobs, applicationRoots: [root], bundleIsRunning: running)
        return try XCTUnwrap(results.first)
    }

    func testAgentIsTurnedOffBeforeTheBundleIsRemoved() async throws {
        let url = try plist(label, program: inside)
        let agents = try await check().agentsToTurnOff
        XCTAssertEqual(agents.map(\.label), [label])

        let (launchd, off) = (launchd, off)
        let result = try await uninstall(agents) { _ in launchd.calls != [off] }

        XCTAssertTrue(result.bundleRemoved)
        XCTAssertEqual(launchd.calls, [off], "an agent of a removed app is not turned back on")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    func testAgentIsRestoredWhenTheBundleStays() async throws {
        try plist(label, program: inside)
        let agents = try await check().agentsToTurnOff

        let running = try await uninstall(agents) { _ in true }
        XCTAssertTrue(running.stillRunning)
        XCTAssertTrue(running.runningInBackground)
        XCTAssertTrue(running.agentsLeftOff.isEmpty)
        XCTAssertEqual(launchd.calls, [off, on])

        launchd.calls = []
        let unverified = try await uninstall(agents) { _ in nil }
        XCTAssertFalse(unverified.bundleRemoved)
        XCTAssertFalse(unverified.runningInBackground)
        XCTAssertEqual(launchd.calls, [off, on])

        launchd.failVerbs = ["enable"]
        let left = try await uninstall(agents) { _ in true }
        XCTAssertEqual(left.agentsLeftOff.map(\.label), [label])
    }

    func testAgentThatCannotBeTurnedOffIsNotTurnedOn() async throws {
        try plist(label, program: inside)
        let agents = try await check().agentsToTurnOff
        launchd.failVerbs = ["disable"]
        let result = try await uninstall(agents) { _ in true }
        XCTAssertTrue(result.stillRunning)
        XCTAssertEqual(launchd.calls, [off])
    }

    func testDisabledAgentIsLeftAlone() async throws {
        try plist(label, program: inside)
        try plist("com.cacfixture.jobs.off", program: inside, disabled: true)
        let confirmed = try await check().agentsToTurnOff
        XCTAssertEqual(confirmed.map(\.label), [label])

        launchd.overrides = [label: false]
        let atCheck = try await check()
        XCTAssertEqual(atCheck.backgroundJobs.count, 2)
        XCTAssertTrue(atCheck.agentsToTurnOff.isEmpty)
        // Turned off by the user between the confirmation and the uninstall.
        _ = try await uninstall(confirmed) { _ in true }
        XCTAssertEqual(launchd.calls, [])

        launchd.overrides = nil
        _ = try await uninstall(confirmed) { _ in true }
        XCTAssertEqual(launchd.calls, [], "an unknown state could not be restored")
    }

    func testPlistOutsideTheBundleOrChangedAfterTheCheckIsUntouched() async throws {
        try plist("com.cacfixture.outside", program: "/usr/bin/true")
        try plist("com.cacfixture.sibling", program: app.url.path + "le/Contents/MacOS/fixture")
        try plist(label, program: inside)
        let agents = try await check().agentsToTurnOff
        XCTAssertEqual(agents.map(\.label), [label])

        try plist(label, program: "/usr/bin/true")
        _ = try await uninstall(agents) { _ in true }
        try plist(label, program: app.url.path + "/Contents/MacOS/other")
        _ = try await uninstall(agents) { _ in true }
        // Registered after the confirmation, so the user never saw it.
        _ = try await uninstall([]) { _ in true }
        XCTAssertEqual(launchd.calls, [])
    }

    func testProgramThroughASymlinkIsInsideTheBundle() async throws {
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: app.url)
        try plist(label, program: link.path + "/Contents/MacOS/fixture")
        let agents = try await check().agentsToTurnOff
        XCTAssertEqual(agents.map(\.label), [label])
    }

    func testDaemonIsOnlyReported() async throws {
        let daemon = "com.cacfixture.jobs.daemon"
        let url = try plist(daemon, program: inside, folder: "Daemons")
        try plist(label, program: inside)
        let check = try await check()
        XCTAssertEqual(check.daemons.map(\.label), [daemon])
        XCTAssertEqual(check.agentsToTurnOff.map(\.label), [label])

        let message = await MainActor.run {
            AppsViewModel().confirmationMessage(
                for: .init(origin: .list, checks: [check], selectedPossibleFiles: []))
        }
        XCTAssertTrue(message.contains(daemon))
        XCTAssertTrue(message.contains(label))

        let result = try await uninstall(check.backgroundJobs)
        XCTAssertTrue(result.bundleRemoved)
        XCTAssertEqual(launchd.calls, [off])
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }
}
