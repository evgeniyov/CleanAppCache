import XCTest
@testable import CleanAppCacheLib

/// The one case in which a tree containing `.git` may be deleted: package
/// clones inside a build folder, and only while they hold no local work.
final class PackageCheckoutTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!
    private let allowing: Set<PathGuard.Allowance> = [.packageCheckouts]

    override func setUpWithError() throws {
        let scratch = fm.temporaryDirectory.appendingPathComponent("checkouts-\(UUID().uuidString)")
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        let physical = try XCTUnwrap(realpath(scratch.path, nil))
        defer { free(physical) }
        root = URL(fileURLWithPath: String(cString: physical))
        try write("origin/Sources/lib.swift", "let a = 1")
        try write("origin/README.md", "readme")
        try git("init", "-q", root.appendingPathComponent("origin").path)
        try git("-C", root.appendingPathComponent("origin").path, "add", ".")
        try git("-C", root.appendingPathComponent("origin").path, "commit", "-q", "-m", "first")
    }

    override func tearDownWithError() throws {
        try fm.removeItem(at: root)
    }

    @discardableResult
    private func write(_ path: String, _ text: String) throws -> URL {
        let url = root.appendingPathComponent(path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func git(_ arguments: String...) throws {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        task.arguments = ["-c", "user.name=Test", "-c", "user.email=test@example.invalid"] + arguments
        task.environment = ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "HOME": root.path]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try task.run()
        task.waitUntilExit()
        XCTAssertEqual(task.terminationStatus, 0, arguments.joined(separator: " "))
    }

    /// Clones and detaches the way SwiftPM does.
    @discardableResult
    private func clone(_ path: String) throws -> URL {
        let url = root.appendingPathComponent(path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try git("clone", "-q", root.appendingPathComponent("origin").path, url.path)
        try git("-C", url.path, "checkout", "-q", "-f", "--detach", "HEAD")
        return url
    }

    /// A SwiftPM build folder with the cache tag and lock SwiftPM writes.
    private func buildFolder(_ project: String = "App") throws -> URL {
        try write("\(project)/Package.swift", "// manifest")
        try write("\(project)/.build/CACHEDIR.TAG", """
            Signature: 8a477f597d28d172789f06886806bc55
            # This file is a cache directory tag created by (Swift Package Manager).
            """)
        try write("\(project)/.build/.lock", "123")
        try clone("\(project)/.build/checkouts/lib")
        return root.appendingPathComponent("\(project)/.build")
    }

    func testCleanCheckoutPassesOnlyWithTheAllowance() throws {
        let build = try buildFolder()
        XCTAssertNil(PathGuard.rejectTree(build, allowing: allowing))
        XCTAssertNotNil(PathGuard.rejectTree(build))
        XCTAssertEqual(PathGuard.rejectTree(build.appendingPathComponent("checkouts")), .managedCache)
        XCTAssertEqual(PathGuard.reject(build.appendingPathComponent("checkouts/lib/.git"), allowing: allowing),
                       .versionControl)
    }

    func testBuildFolderNeedsASiblingManifest() throws {
        let build = try buildFolder()
        for name in ["CACHEDIR.TAG", ".lock"] { try fm.removeItem(at: build.appendingPathComponent(name)) }
        XCTAssertNil(PathGuard.rejectTree(build, allowing: allowing))
        try fm.removeItem(at: root.appendingPathComponent("App/Package.swift"))
        XCTAssertEqual(PathGuard.rejectTree(build, allowing: allowing), .versionControl)
    }

    func testGitAnywhereElseStillRefusesTheTree() throws {
        for path in [".git", "work/.git", "checkouts/.git", "checkouts/lib/Vendor/.git",
                     "work/.build/checkouts/other/.git"] {
            let project = "P\(UUID().uuidString)"
            let build = try buildFolder(project)
            XCTAssertNil(PathGuard.rejectTree(build, allowing: allowing))
            try fm.createDirectory(at: build.appendingPathComponent(path), withIntermediateDirectories: true)
            XCTAssertNotNil(PathGuard.rejectTree(build, allowing: allowing), path)
        }
    }

    func testDerivedDataAllowsOnlySourcePackageCheckouts() throws {
        let derived = root.appendingPathComponent("DerivedData")
        try clone("DerivedData/App-abc/SourcePackages/checkouts/lib")
        XCTAssertNil(PathGuard.rejectTree(derived, allowing: allowing))
        XCTAssertNil(PathGuard.rejectTree(derived.appendingPathComponent("App-abc"), allowing: allowing))
        XCTAssertEqual(PathGuard.rejectTree(derived), .versionControl)
        let elsewhere = root.appendingPathComponent("Other")
        try clone("Other/App-abc/SourcePackages/checkouts/lib")
        XCTAssertEqual(PathGuard.rejectTree(elsewhere, allowing: allowing), .versionControl)
        try fm.createDirectory(at: derived.appendingPathComponent("App-abc/Build/.git"), withIntermediateDirectories: true)
        XCTAssertEqual(PathGuard.rejectTree(derived, allowing: allowing), .versionControl)
    }

    func testSymlinksDoNotWidenTheAllowance() throws {
        // A linked `.git` is not a clone's own metadata.
        let build = try buildFolder()
        let metadata = build.appendingPathComponent("checkouts/lib/.git")
        let moved = root.appendingPathComponent("moved-metadata")
        try fm.moveItem(at: metadata, to: moved)
        try fm.createSymbolicLink(at: metadata, withDestinationURL: moved)
        XCTAssertEqual(PathGuard.rejectTree(build, allowing: allowing), .versionControl)

        // A repository reached through a link named like a build folder.
        let repository = try clone("Repo")
        try write("Linked/Package.swift", "// manifest")
        let link = root.appendingPathComponent("Linked/.build")
        try fm.createSymbolicLink(at: link, withDestinationURL: repository.appendingPathComponent(".git"))
        XCTAssertEqual(PathGuard.rejectTree(link, allowing: allowing), .versionControl)

        // A linked manifest does not make the folder a package.
        let other = try buildFolder("Other")
        let manifest = root.appendingPathComponent("Other/Package.swift")
        try fm.removeItem(at: manifest)
        try fm.createSymbolicLink(at: manifest, withDestinationURL: root.appendingPathComponent("App/Package.swift"))
        XCTAssertNotNil(PathGuard.rejectTree(other, allowing: allowing))
    }

    func testLinkedCheckoutIsUnlinkedAndItsTargetStays() async throws {
        let build = try buildFolder()
        let mine = try clone("Mine")
        try fm.createSymbolicLink(at: build.appendingPathComponent("checkouts/mine"), withDestinationURL: mine)
        let result = await manager().cleanProjects([project(build, .swiftpm)])
        XCTAssertEqual(result.cleaned.count, 1)
        XCTAssertTrue(fm.fileExists(atPath: mine.appendingPathComponent(".git/HEAD").path))
        XCTAssertTrue(fm.fileExists(atPath: mine.appendingPathComponent("README.md").path))
    }

    func testLocalWorkInACheckoutRefusesTheTree() throws {
        let changes: [(String, (URL) throws -> Void)] = [
            ("edited", { try Data("let a = 2222".utf8).write(to: $0.appendingPathComponent("Sources/lib.swift")) }),
            ("deleted", { try FileManager.default.removeItem(at: $0.appendingPathComponent("README.md")) }),
            ("untracked", { try Data("new".utf8).write(to: $0.appendingPathComponent("Sources/new.swift")) }),
            ("staged", {
                try Data("staged".utf8).write(to: $0.appendingPathComponent("README.md"))
                try self.git("-C", $0.path, "add", ".")
            }),
            ("committed", {
                try Data("committed".utf8).write(to: $0.appendingPathComponent("README.md"))
                try self.git("-C", $0.path, "commit", "-q", "-a", "-m", "mine")
            }),
            ("stashed", {
                try Data("stashed".utf8).write(to: $0.appendingPathComponent("README.md"))
                try self.git("-C", $0.path, "stash", "-q")
            }),
            ("no index", { try FileManager.default.removeItem(at: $0.appendingPathComponent(".git/index")) }),
            ("damaged index", { try Data("DIRC\0\0\0\u{2}\0\0\0\u{9}junk".utf8).write(to: $0.appendingPathComponent(".git/index")) })
        ]
        for (name, change) in changes {
            let checkout = try clone("\(name)/.build/checkouts/lib")
            try write("\(name)/Package.swift", "// manifest")
            let build = root.appendingPathComponent("\(name)/.build")
            XCTAssertNil(PathGuard.rejectTree(build, allowing: allowing), name)
            try change(checkout)
            XCTAssertEqual(PathGuard.rejectTree(build, allowing: allowing), .modifiedCheckout, name)
        }
    }

    // MARK: - Who passes the allowance

    private func manager() -> DevCleanManager {
        DevCleanManager(isInUse: { _ in false }, uvIsInUse: { false },
                        uvCleaner: UvCacheCleaner(home: root.appendingPathComponent("home"), environment: [:],
                                                  discoverExecutable: false))
    }

    private func project(_ url: URL, _ kind: ProjectArtifact.Kind) -> ProjectArtifact {
        ProjectArtifact(url: url, projectName: "p", projectPath: url.deletingLastPathComponent().path,
                        kind: kind, size: 1, projectModified: nil)
    }

    func testDeveloperDeletesABuildFolderWithCheckouts() async throws {
        let build = try buildFolder()
        let result = await manager().cleanProjects([project(build, .swiftpm)])
        XCTAssertEqual(result.failed, 0)
        XCTAssertFalse(fm.fileExists(atPath: build.path))
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent("App/Package.swift").path))
    }

    func testDeveloperKeepsABuildFolderWithEditedCheckout() async throws {
        let build = try buildFolder()
        try write("App/.build/checkouts/lib/README.md", "my change")
        let candidate = manager()
        let result = await candidate.cleanProjects([project(build, .swiftpm)])
        XCTAssertEqual(result.failed, 1)
        let report = await candidate.lastRemovalResult
        XCTAssertEqual(report?.blocked, [build])
        XCTAssertTrue(fm.fileExists(atPath: build.appendingPathComponent("checkouts/lib/README.md").path))
    }

    func testOnlyTheDerivedDataRowPassesTheAllowance() async throws {
        let derived = root.appendingPathComponent("DerivedData")
        try clone("DerivedData/App-abc/SourcePackages/checkouts/lib")
        let other = await manager().clean(items: [DevJunkItem(definitionID: "npm", url: derived, size: 1, safe: true)])
        XCTAssertEqual(other.failed, 1)
        XCTAssertTrue(fm.fileExists(atPath: derived.path))
        let row = await manager().clean(items: [DevJunkItem(definitionID: "derivedData", url: derived, size: 1, safe: true)])
        XCTAssertEqual(row.cleaned.count, 1)
        XCTAssertFalse(fm.fileExists(atPath: derived.path))
    }

    func testSystemJunkMovesDerivedDataWithCheckouts() async throws {
        let trash = root.appendingPathComponent("Trash")
        try fm.createDirectory(at: trash, withIntermediateDirectories: true)
        let mover: (URL) throws -> URL = { url in
            let destination = trash.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: destination)
            return destination
        }
        try clone("DerivedData/App-abc/SourcePackages/checkouts/lib")
        let folder = root.appendingPathComponent("DerivedData/App-abc")
        let wrong = await SystemJunkManager.shared.clean(
            SystemJunkEntry(category: .quickLookCache, urls: [folder], totalSize: 1), mover: mover)
        XCTAssertEqual(wrong.blocked, [folder])
        let result = await SystemJunkManager.shared.clean(
            SystemJunkEntry(category: .xcodeDerivedData, urls: [folder], totalSize: 1), mover: mover)
        XCTAssertEqual(result.trashed.map(\.original), [folder])
    }
}
