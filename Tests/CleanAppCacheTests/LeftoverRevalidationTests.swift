import XCTest
@testable import CleanAppCacheLib

final class LeftoverRevalidationTests: XCTestCase {
    private var root: URL!
    private let empty = AppManager.InstalledInventory(bundleIDs: [], names: [], vendors: [])

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("LeftoverRevalidation-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func group(_ key: String = "com.cacfixture.removed", uncertain: Bool = false) throws -> LeftoverGroup {
        let url = root.appendingPathComponent(key + ".plist")
        try Data("old preferences".utf8).write(to: url)
        let file = LeftoverFile(url: url, locationKey: "leftovers.loc.prefs", size: 15)
        return LeftoverGroup(id: key, displayName: "Fixture", files: [file], totalBytes: 15, uncertain: uncertain)
    }

    private func validator(
        _ group: LeftoverGroup, inventory: AppManager.InstalledInventory? = nil,
        installed: Set<String> = []
    ) -> @Sendable (URL) -> Bool {
        LeftoversManager.removalValidator(for: [group], inventory: inventory ?? empty,
            installationIsCurrent: { true }, applicationExists: { installed.contains($0) })
    }

    func testUnchangedLeftoverMovesThroughValidatedTrashBoundary() throws {
        let chosen = try group()
        let file = try XCTUnwrap(chosen.files.first)
        let destination = root.appendingPathComponent("scratch-trash")
        let result = TrashService.trash([file.url], validationObstacle: .changedSinceScan,
            validation: validator(chosen), mover: { url in
                try FileManager.default.moveItem(at: url, to: destination)
                return destination
            })
        XCTAssertEqual(result.trashed.map(\.original), [file.url])
        XCTAssertTrue(result.failed.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
        XCTAssertEqual(try Data(contentsOf: destination), Data("old preferences".utf8))
    }

    func testReplacedFileWithIdenticalBytesIsKept() throws {
        let chosen = try group()
        let url = chosen.files[0].url
        try FileManager.default.moveItem(at: url, to: root.appendingPathComponent("held-original"))
        try Data("old preferences".utf8).write(to: url)
        let result = TrashService.trash([url], validationObstacle: .changedSinceScan,
            validation: validator(chosen), mover: { _ in
                XCTFail("A replacement is not the scanned leftover")
                return url
            })
        XCTAssertEqual(result.failed, [url])
        XCTAssertEqual(result.obstacles[url], .changedSinceScan)
        XCTAssertTrue(result.trashed.isEmpty)
        XCTAssertEqual(try Data(contentsOf: url), Data("old preferences".utf8))
    }

    func testModifiedFileAndMissingIdentityAreKept() throws {
        let chosen = try group()
        let url = chosen.files[0].url
        try Data("new preferences from an updater".utf8).write(to: url)
        XCTAssertFalse(validator(chosen)(url))

        var file = LeftoverFile(url: url, locationKey: "leftovers.loc.prefs", size: 31)
        file.removalIdentity = nil
        let noIdentity = LeftoverGroup(id: chosen.id, displayName: "Fixture", files: [file], totalBytes: 31)
        XCTAssertFalse(validator(noIdentity)(url))
        XCTAssertFalse(validator(chosen)(root.appendingPathComponent("unselected")))
    }

    func testRedirectedParentIsKeptEvenWhenItReachesTheSameObject() throws {
        let library = root.appendingPathComponent("Library")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let url = library.appendingPathComponent("com.cacfixture.removed")
        try Data("data".utf8).write(to: url)
        let file = LeftoverFile(url: url, locationKey: "leftovers.loc.caches", size: 4)
        let chosen = LeftoverGroup(id: "com.cacfixture.removed", displayName: "Fixture", files: [file], totalBytes: 4)
        let held = root.appendingPathComponent("HeldLibrary")
        try FileManager.default.moveItem(at: library, to: held)
        try FileManager.default.createSymbolicLink(at: library, withDestinationURL: held)
        XCTAssertFalse(validator(chosen)(url))
    }

    func testReinstalledExactPrefixAndNameOwnersAreKept() throws {
        let chosen = try group("com.cacfixture.removed.helper")
        let url = chosen.files[0].url
        for id in [chosen.id, "com.cacfixture.removed"] {
            let inventory = AppManager.InstalledInventory(bundleIDs: [id], names: [], vendors: [])
            XCTAssertFalse(validator(chosen, inventory: inventory)(url))
            XCTAssertFalse(validator(chosen, installed: [id])(url), "LaunchServices also sees external apps")
        }
        XCTAssertFalse(validator(chosen, inventory: .init(bundleIDs: [], names: [chosen.id], vendors: []))(url))
        XCTAssertTrue(validator(chosen, inventory: .init(bundleIDs: ["com.cacfixture.removedx"], names: [], vendors: []))(url))
    }

    func testNewVendorRequiresReviewButAlreadyUncertainSelectionStillWorks() throws {
        let chosen = try group()
        let inventory = AppManager.InstalledInventory(bundleIDs: ["com.cacfixture.other"], names: [], vendors: ["cacfixture"])
        XCTAssertFalse(validator(chosen, inventory: inventory)(chosen.files[0].url))
        let reviewed = LeftoverGroup(id: chosen.id, displayName: chosen.displayName, files: chosen.files,
                                     totalBytes: chosen.totalBytes, uncertain: true)
        XCTAssertTrue(validator(reviewed, inventory: inventory)(chosen.files[0].url))
        XCTAssertFalse(validator(reviewed, inventory: .init(bundleIDs: [chosen.id], names: [], vendors: []))(chosen.files[0].url))
    }

    func testInstallationDuringBatchKeepsLaterLeftover() throws {
        let first = try group("com.cacfixture.first")
        let later = try group("com.cacfixture.later")
        let applications = root.appendingPathComponent("Applications")
        try FileManager.default.createDirectory(at: applications, withIntermediateDirectories: true)
        let baseline = try XCTUnwrap(OrphanScanner.installationState(roots: [applications], runningBundleIDs: []))
        let generation = try XCTUnwrap(OrphanScanner.InstallationGeneration(state: baseline))
        let validation = LeftoversManager.removalValidator(for: [first, later], inventory: empty,
            installationIsCurrent: { generation.isCurrent() },
            applicationExists: { _ in false })
        let result = TrashService.trash([first.files[0].url, later.files[0].url],
            validationObstacle: .changedSinceScan, validation: validation, mover: { url in
                XCTAssertEqual(url, first.files[0].url)
                let contents = applications.appendingPathComponent("Restored.app/Contents")
                try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
                try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": later.id], format: .xml, options: 0)
                    .write(to: contents.appendingPathComponent("Info.plist"))
                let destination = self.root.appendingPathComponent("scratch-trash")
                try FileManager.default.moveItem(at: url, to: destination)
                return destination
            })
        XCTAssertEqual(result.trashed.map(\.original), [first.files[0].url])
        XCTAssertEqual(result.failed, [later.files[0].url])
        XCTAssertEqual(result.obstacles[later.files[0].url], .changedSinceScan)
        XCTAssertTrue(FileManager.default.fileExists(atPath: later.files[0].url.path))
    }

    func testUnreadableOrMissingInstallationBaselineFailsClosed() throws {
        let chosen = try group()
        let missing = LeftoversManager.removalValidator(for: [chosen], inventory: empty,
            installationIsCurrent: { false }, applicationExists: { _ in false })
        XCTAssertFalse(missing(chosen.files[0].url))
    }

    func testRefreshedLeftoverRevalidatesAfterTrashAndRestore() throws {
        let fm = FileManager.default
        let bin = root.appendingPathComponent("trash")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)

        let chosen = try group()
        let file = try XCTUnwrap(chosen.files.first)
        let dirURL = root.appendingPathComponent("com.cacfixture.removed")
        try fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
        try Data("cache".utf8).write(to: dirURL.appendingPathComponent("entry"))
        let dirFile = LeftoverFile(url: dirURL, locationKey: "leftovers.loc.caches", size: 5)

        for item in [file, dirFile] {
            let trashed = bin.appendingPathComponent(item.url.lastPathComponent)
            try fm.moveItem(at: item.url, to: trashed)
            try fm.moveItem(at: trashed, to: item.url)
            let refreshed = try XCTUnwrap(item.refreshedAfterRestore())
            let refreshedGroup = LeftoverGroup(id: chosen.id, displayName: chosen.displayName,
                                               files: [refreshed], totalBytes: refreshed.size)
            XCTAssertTrue(validator(refreshedGroup)(item.url))
        }

        // A file edited after restore must be rejected rather than refreshed.
        let editedTrash = bin.appendingPathComponent("edited.plist")
        try fm.moveItem(at: file.url, to: editedTrash)
        try fm.moveItem(at: editedTrash, to: file.url)
        try Data("changed after restore".utf8).write(to: file.url)
        XCTAssertNil(file.refreshedAfterRestore())
    }

    // MARK: Plain-name folders

    /// `name/inner/data`, with every date moved back by `days`.
    private func plainFolder(_ name: String, days: Double = 120) throws -> URL {
        let folder = root.appendingPathComponent("Support").appendingPathComponent(name)
        let inner = folder.appendingPathComponent("inner")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        let data = inner.appendingPathComponent("data")
        try Data(repeating: 1, count: 20_000).write(to: data)
        for url in [data, inner, folder] { try age(url, days: days) }
        return folder
    }

    private func age(_ url: URL, days: Double) throws {
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-days * 86_400)],
                                              ofItemAtPath: url.path)
    }

    private func unowned(_ inventory: AppManager.InstalledInventory? = nil, minimumBytes: UInt64 = 10_000,
                         entryLimit: Int = 100) -> [LeftoverGroup] {
        LeftoversManager.unownedFolders(in: root.appendingPathComponent("Support"), inventory: inventory ?? empty,
                                        minimumBytes: minimumBytes, entryLimit: entryLimit)
    }

    func testOldPlainFolderIsListedAsUnknownOwner() throws {
        _ = try plainFolder("Moonbase Games")
        let groups = unowned()
        XCTAssertEqual(groups.map(\.id), ["Moonbase Games"])
        XCTAssertTrue(groups.allSatisfy { $0.ownerUnknown && $0.uncertain })
        XCTAssertTrue(unowned(minimumBytes: 50_000_000).isEmpty)
        XCTAssertTrue(unowned(entryLimit: 1).isEmpty, "a folder too large to walk is not known to be untouched")
    }

    func testRecentContentHidesAFolderWithAnOldDate() throws {
        let folder = try plainFolder("Moonbase")
        try age(folder.appendingPathComponent("inner/data"), days: 5)
        XCTAssertTrue(unowned().isEmpty)
    }

    func testSystemAndInstalledOwnersHidePlainFolders() throws {
        for name in ["MobileSync", "AddressBook", "com.apple thing", "CleanAppCache-Audit", ".hidden"] {
            XCTAssertFalse(LeftoversManager.isUnownedPlainName(name, inventory: empty), name)
        }
        let inventory = AppManager.InstalledInventory(
            bundleIDs: [], names: ["prism launcher", "kimi-desktop", "ab"], vendors: ["blackmagic-design", "brave"])
        for name in ["PrismLauncher", "kimi-desktop", "Blackmagic Design", "BraveSoftware", "Prism", "AB"] {
            XCTAssertFalse(LeftoversManager.isUnownedPlainName(name, inventory: inventory), name)
        }
        for name in ["Comet", "CD Projekt Red", "Abacus"] {
            XCTAssertTrue(LeftoversManager.isUnownedPlainName(name, inventory: inventory), name)
        }
    }

    func testPlainFolderRemovalRechecksOwnerAgeAndSize() throws {
        let folder = try plainFolder("Moonbase")
        let group = try XCTUnwrap(unowned().first)
        let url = group.files[0].url
        func allowed(_ inventory: AppManager.InstalledInventory? = nil, minimumBytes: UInt64 = 10_000) -> Bool {
            LeftoversManager.removalValidator(for: [group], inventory: inventory ?? empty, installationIsCurrent: { true },
                applicationExists: { _ in false }, unownedMinimumBytes: minimumBytes)(url)
        }
        XCTAssertTrue(allowed())
        XCTAssertFalse(allowed(minimumBytes: 50_000_000))
        XCTAssertFalse(allowed(.init(bundleIDs: [], names: ["moonbase"], vendors: [])))
        try age(folder.appendingPathComponent("inner/data"), days: 0)
        XCTAssertFalse(allowed())
    }

    func testAnAppOnlySpotlightKnowsHidesItsFolder() throws {
        _ = try plainFolder("Moonbase")
        let group = try XCTUnwrap(unowned().first)
        // The folder matches the app's CFBundleName, not its file name.
        func inventory(appIn folder: String) throws -> AppManager.InstalledInventory {
            let bundle = root.appendingPathComponent(folder).appendingPathComponent("Launcher.app")
            try writeTestApplication(bundle, id: "com.cacfixture.launcher", name: "Moonbase")
            return empty.adding(names: SpotlightApps.names(of: [bundle]))
        }
        func removable(_ inventory: AppManager.InstalledInventory) -> Bool {
            LeftoversManager.removalValidator(for: [group], inventory: inventory, installationIsCurrent: { true },
                applicationExists: { _ in false }, unownedMinimumBytes: 10_000)(group.files[0].url)
        }

        let documents = try inventory(appIn: "Documents")
        XCTAssertTrue(unowned(documents).isEmpty)
        XCTAssertFalse(removable(documents))

        let trash = try inventory(appIn: ".Trash")
        XCTAssertEqual(unowned(trash).map(\.id), ["Moonbase"])
        XCTAssertTrue(removable(trash))

        let unavailable = empty.adding(names: SpotlightApps.names(of: []))
        XCTAssertEqual(unowned(unavailable).map(\.id), ["Moonbase"])
        XCTAssertTrue(removable(unavailable))
    }

    func testAFacelessHelperInLibraryDoesNotOwnItsAppsFolder() throws {
        func names(in folder: String, flag: Any?) throws -> Set<String> {
            let bundle = root.appendingPathComponent(folder).appendingPathComponent("MoonbaseUpdater.app")
            try writeTestApplication(bundle, id: "com.cacfixture.updater", name: "Moonbase")
            if let flag {
                let plist = bundle.appendingPathComponent("Contents/Info.plist")
                let info = try XCTUnwrap(NSMutableDictionary(contentsOf: plist))
                info["LSUIElement"] = flag
                try info.write(to: plist)
            }
            defer { try? FileManager.default.removeItem(at: bundle) }
            return SpotlightApps.names(of: [bundle], home: root)
        }
        let updaters = "Library/Application Support/Vendor"
        XCTAssertEqual(try names(in: updaters, flag: true), [])
        XCTAssertEqual(try names(in: updaters, flag: "1"), [])
        XCTAssertTrue(try names(in: updaters, flag: nil).contains("moonbase"))
        XCTAssertTrue(try names(in: updaters, flag: false).contains("moonbase"))
        XCTAssertTrue(try names(in: "Documents", flag: true).contains("moonbase"))
    }
}
