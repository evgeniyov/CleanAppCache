import XCTest
@testable import CleanAppCacheLib

final class PossibleUninstallFilesTests: XCTestCase {
    private struct Fixture {
        let root: URL
        var applications: URL { root.appendingPathComponent("Applications") }
        var library: URL { root.appendingPathComponent("Library") }
        var bundle: URL { applications.appendingPathComponent("Horizon.app") }
        var trash: URL { root.appendingPathComponent("Scratch Trash") }
        let bundleID = "dev.cleanappcache.fixture.horizon"

        func folder(_ name: String, in category: String = "Application Support") throws -> URL {
            let url = library.appendingPathComponent(category).appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try Data("fixture data".utf8).write(to: url.appendingPathComponent("fixture"))
            return url
        }

        func scan() async throws -> InstalledApp {
            let apps = await AppManager.shared.findInstalledApps(in: [applications],
                                                                 ownershipRoots: [applications], library: library)
            let path = bundle.resolvingSymlinksInPath().path
            return try XCTUnwrap(apps.first { $0.url.resolvingSymlinksInPath().path == path },
                                 "Scanned bundles: \(apps.map(\.path))")
        }

        func uninstall(_ app: InstalledApp, selected: Set<UUID>, running: Bool = false) async throws
            -> AppManager.UninstallResult {
            let results = await AppManager.shared.uninstall(
                [app], adminPrompt: "unused", selectedPossibleFiles: selected,
                applicationRoots: [applications],
                trashMover: { url in
                    XCTAssertFalse(FileManager.default.fileExists(atPath: self.bundle.path))
                    let destination = self.trash.appendingPathComponent(url.lastPathComponent)
                    try FileManager.default.moveItem(at: url, to: destination)
                    return destination
                },
                bundleIsRunning: { _ in running })
            return try XCTUnwrap(results.first)
        }
    }

    private func fixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fixture = Fixture(root: root)
        try FileManager.default.createDirectory(at: fixture.trash, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        try writeTestApplication(fixture.bundle, id: fixture.bundleID, name: "Horizon",
                                 executable: "horizon-launcher", displayName: "Horizon Launcher")
        return fixture
    }

    func testScanMatchesWholeNamesAndKeepsAssociatedFilesSeparate() async throws {
        let f = try fixture()
        let name = try f.folder("hOrIzOn")
        let executable = try f.folder("horizon-launcher")
        let associated = try f.folder(f.bundleID)
        _ = try f.folder("horizon-launcher-tools")
        _ = try f.folder("my-horizon")
        _ = try f.folder("Horizon Launcher", in: "Preferences")
        let logs = try f.folder("Horizon", in: "Logs")
        let caches = f.library.appendingPathComponent("Caches")
        try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: caches.appendingPathComponent("Horizon"),
                                                   withDestinationURL: name)
        _ = try f.folder("Horizon Launcher")
        try writeTestApplication(f.applications.appendingPathComponent("Other.app"),
                                 executable: "Horizon Launcher")

        let app = try await f.scan()
        XCTAssertEqual(Set(app.possibleFiles.map { $0.url.resolvingSymlinksInPath().path }),
                       Set([name, executable, logs].map { $0.resolvingSymlinksInPath().path }))
        XCTAssertTrue(app.possibleFiles.allSatisfy { $0.size > 0 && $0.removalIdentity?.matches($0.url) == true })
        XCTAssertEqual(app.associatedFiles.map { $0.url.resolvingSymlinksInPath().path },
                       [associated.resolvingSymlinksInPath().path])
        XCTAssertEqual(app.totalSize, app.size + app.associatedFiles[0].size)
    }

    func testAppWithoutIdentifierKeepsExactNameInAssociatedFiles() async throws {
        let f = try fixture()
        try writeTestApplication(f.bundle, id: nil, name: "Horizon", executable: "horizon-launcher")
        let named = try f.folder("Horizon")
        _ = try f.folder("horizon-launcher")
        let app = try await f.scan()
        XCTAssertEqual(app.associatedFiles.map { $0.url.resolvingSymlinksInPath().path },
                       [named.resolvingSymlinksInPath().path])
        XCTAssertTrue(app.possibleFiles.isEmpty)
    }

    func testAnotherCopySuppressesPossibleFiles() async throws {
        let f = try fixture()
        _ = try f.folder("Horizon")
        try writeTestApplication(f.applications.appendingPathComponent("Other.app"), id: f.bundleID)
        let app = try await f.scan()
        XCTAssertTrue(app.possibleFiles.isEmpty)
        XCTAssertNotNil(app.sharedDataWith)
    }

    func testSelectedFolderMovesOnlyAfterBundleRemovalAndUnselectedStays() async throws {
        let f = try fixture()
        let selected = try f.folder("horizon-launcher")
        let unselected = try f.folder("Horizon")
        let permanent = try f.folder(f.bundleID)
        let app = try await f.scan()
        let candidate = try XCTUnwrap(app.possibleFiles.first { $0.name == selected.lastPathComponent })

        let result = try await f.uninstall(app, selected: [candidate.id])
        XCTAssertTrue(result.bundleRemoved)
        XCTAssertEqual(result.associatedRemoved, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: permanent.path))
        XCTAssertEqual(result.possibleTrash?.trashed.map(\.original), [candidate.url])
        XCTAssertGreaterThan(result.possibleTrash?.freedBytes ?? 0, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: selected.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unselected.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.trash.appendingPathComponent(candidate.name).path))
    }

    func testBundleThatStaysKeepsSelectedFolderAndAssociatedFiles() async throws {
        let f = try fixture()
        let selected = try f.folder("horizon-launcher")
        let permanent = try f.folder(f.bundleID)
        let app = try await f.scan()
        let result = try await f.uninstall(app, selected: Set(app.possibleFiles.map(\.id)), running: true)
        XCTAssertTrue(result.stillRunning)
        XCTAssertFalse(result.bundleRemoved)
        XCTAssertNil(result.possibleTrash)
        for url in [f.bundle, permanent, selected] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        }
    }

    func testUninstallKeepsReplacedFolderAndFolderWithNewOwner() async throws {
        let f = try fixture()
        let replaced = try f.folder("horizon-launcher")
        let claimed = try f.folder("Horizon")
        let app = try await f.scan()
        XCTAssertEqual(app.possibleFiles.count, 2)
        try FileManager.default.moveItem(at: replaced, to: f.root.appendingPathComponent("Original"))
        _ = try f.folder("horizon-launcher")
        try writeTestApplication(f.applications.appendingPathComponent("Other.app"), executable: "Horizon")

        let result = try await f.uninstall(app, selected: Set(app.possibleFiles.map(\.id)))
        XCTAssertTrue(result.bundleRemoved)
        XCTAssertEqual(result.possibleTrash?.count, 0)
        for url in [replaced, claimed] {
            let candidate = try XCTUnwrap(app.possibleFiles.first { $0.name == url.lastPathComponent })
            XCTAssertEqual(result.possibleTrash?.obstacles[candidate.url], .changedSinceScan)
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        }
    }

    func testAssociatedFileThatStaysDoesNotStrandSelectedFolder() async throws {
        let f = try fixture()
        let selected = try f.folder("horizon-launcher")
        let permanent = try f.folder(f.bundleID)
        let app = try await f.scan()
        try FileManager.default.moveItem(at: permanent, to: f.root.appendingPathComponent("Original"))
        _ = try f.folder(f.bundleID)

        let result = try await f.uninstall(app, selected: Set(app.possibleFiles.map(\.id)))
        XCTAssertTrue(result.bundleRemoved)
        XCTAssertEqual(result.associatedFailed.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: permanent.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: selected.path))
        XCTAssertEqual(result.possibleTrash?.count, 1)
    }

    // MARK: Declared folder names

    private func asar(package: String, declaredSize: Int? = nil, offset: String = "0", headerSize: UInt32? = nil) throws -> Data {
        let index = try JSONSerialization.data(withJSONObject: [
            "files": ["package.json": ["size": declaredSize ?? package.utf8.count, "offset": offset] as [String: Any]]])
        var data = Data()
        let fields: [UInt32] = [4, headerSize ?? UInt32(index.count + 8), UInt32(index.count + 4), UInt32(index.count)]
        for value in fields {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        return data + index + Data(package.utf8)
    }

    private func declare(_ bundle: URL, asar: Data? = nil, updater: String? = nil) throws {
        let resources = bundle.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try asar?.write(to: resources.appendingPathComponent("app.asar"))
        try updater?.write(to: resources.appendingPathComponent("app-update.yml"), atomically: true, encoding: .utf8)
    }

    func testDeclaredElectronNamesBecomePossibleFiles() async throws {
        let f = try fixture()
        try declare(f.bundle, asar: asar(package: #"{"name":"@acme/desk","productName":"Skyline"}"#),
                    updater: "provider: generic\nupdaterCacheDirName: '@acmedesk-updater'\n")
        let expected = [try f.folder("Skyline"), try f.folder("@acme"), try f.folder("@acmedesk-updater", in: "Caches")]
        _ = try f.folder("desk")
        let app = try await f.scan()
        XCTAssertEqual(Set(app.possibleFiles.map(\.name)), Set(expected.map(\.lastPathComponent)))
        XCTAssertTrue(app.associatedFiles.isEmpty)
    }

    func testNamesAnotherAppDeclaresAreExcluded() async throws {
        let f = try fixture()
        try declare(f.bundle, asar: asar(package: #"{"name":"@acme/desk","productName":"Skyline"}"#))
        let other = f.applications.appendingPathComponent("Other.app")
        try writeTestApplication(other, id: "dev.cleanappcache.fixture.other")
        try declare(other, asar: asar(package: #"{"name":"@acme/notes","productName":"skyline"}"#))
        _ = try f.folder("Skyline")
        _ = try f.folder("@acme")
        let app = try await f.scan()
        XCTAssertTrue(app.possibleFiles.isEmpty)
    }

    func testMalformedDeclarationsYieldNoNames() throws {
        let f = try fixture()
        let package = #"{"name":"skyline"}"#
        try declare(f.bundle, asar: asar(package: package))
        XCTAssertEqual(DeclaredAppNames.read(from: f.bundle, bundleID: nil), ["skyline"])
        let broken: [Data] = [
            Data(), Data(repeating: 0xFF, count: 64),
            try asar(package: package).prefix(40),
            try asar(package: package, declaredSize: 4_000),
            try asar(package: package, declaredSize: -1),
            try asar(package: package, offset: "-5"),
            try asar(package: package, offset: "9223372036854775807"),
            try asar(package: package, headerSize: 0),
            try asar(package: package, headerSize: .max),
            try asar(package: "[1,2]"),
            try asar(package: #"{"name":"../Google","productName":"a/b/c"}"#),
            try asar(package: #"{"name":"..","productName":""}"#)
        ]
        for (index, data) in broken.enumerated() {
            try declare(f.bundle, asar: data, updater: "updaterCacheDirName: ../x\n")
            XCTAssertEqual(DeclaredAppNames.read(from: f.bundle, bundleID: nil), [], "case \(index)")
        }
    }

    func testTelegramFolderComesFromTheBundleIDTable() throws {
        let f = try fixture()
        XCTAssertEqual(DeclaredAppNames.read(from: f.bundle, bundleID: "com.tdesktop.Telegram"), ["telegram desktop"])
    }
}
