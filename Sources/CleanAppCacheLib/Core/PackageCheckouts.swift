import Foundation

/// The package clones SwiftPM and Xcode keep inside one build folder.
///
/// `PathGuard` refuses every tree that contains `.git`. These clones are
/// downloaded again by the next build, so the build folder that owns them may
/// go with them. The match is anchored to the folder being deleted: a `.git`
/// anywhere else in the same tree is still refused.
struct PackageCheckouts {
    /// SwiftPM tags its own `.build` as a cache and keeps a lock file in it,
    /// the same two marks that identify a uv cache.
    let isTaggedBuildFolder: Bool
    private let rootDepth: Int
    /// Components from the root down to one clone; nil matches any name.
    private let pattern: [String?]

    /// `root` must be the physical path, so no link decides what it matches.
    init?(root: URL) {
        rootDepth = root.pathComponents.count
        if Self.isPackageBuildFolder(root) {
            pattern = ["checkouts", nil]
            isTaggedBuildFolder = Self.isTaggedBuildFolder(root)
        } else if root.lastPathComponent == "DerivedData" {
            pattern = [nil, "SourcePackages", "checkouts", nil]
            isTaggedBuildFolder = false
        } else if root.deletingLastPathComponent().lastPathComponent == "DerivedData" {
            pattern = ["SourcePackages", "checkouts", nil]
            isTaggedBuildFolder = false
        } else {
            return nil
        }
    }

    enum Metadata { case root, inside }

    /// Whether `url` is a clone's own `.git` folder or something inside it.
    /// A `.git` file or link points at metadata kept elsewhere and never matches.
    func metadata(at url: URL, isDirectory: Bool) -> Metadata? {
        let relative = url.pathComponents.dropFirst(rootDepth)
        guard relative.count > pattern.count,
              zip(relative, pattern).allSatisfy({ $1 == nil || $0 == $1 }),
              relative[relative.startIndex + pattern.count] == ".git" else { return nil }
        if relative.count > pattern.count + 1 { return .inside }
        return isDirectory ? .root : nil
    }

    private static func isPackageBuildFolder(_ url: URL) -> Bool {
        url.lastPathComponent == ".build" && FileSnapshot(
            at: url.deletingLastPathComponent().appendingPathComponent("Package.swift"))?.isRegularFile == true
    }

    static func isTaggedBuildFolder(_ url: URL) -> Bool {
        let tag = url.appendingPathComponent("CACHEDIR.TAG")
        guard isPackageBuildFolder(url), FileSnapshot(at: tag)?.isRegularFile == true,
              let handle = try? FileHandle(forReadingFrom: tag) else { return false }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 512) else { return false }
        return String(decoding: data, as: UTF8.self).contains("(Swift Package Manager)")
    }

    // MARK: - Local changes

    /// True when the clone holds work of the user's, or when that cannot be
    /// ruled out.
    ///
    /// Reads git's own files instead of running git: `git status` obeys the
    /// clone's configuration, which can name programs to run. A file counts as
    /// changed when its size or date differs from the index, so an edit that
    /// restores both is not noticed.
    static func hasLocalChanges(in checkout: URL) -> Bool {
        let git = checkout.appendingPathComponent(".git")
        for name in ["refs/stash", "logs/refs/stash", "worktrees", "modules"]
        where !RemovalCheck.isMissing(git.appendingPathComponent(name)) { return true }
        // A build tool only clones and checks out. Any other entry is a
        // commit, merge or reset made by hand.
        guard let log = try? String(contentsOf: git.appendingPathComponent("logs/HEAD"), encoding: .utf8) else { return true }
        for line in log.split(separator: "\n") {
            guard let tab = line.firstIndex(of: "\t") else { return true }
            let action = line[line.index(after: tab)...]
            guard action.hasPrefix("clone:") || action.hasPrefix("checkout:") else { return true }
        }
        guard let data = try? Data(contentsOf: git.appendingPathComponent("index")),
              let tracked = unchangedFiles(index: [UInt8](data), in: checkout),
              let entries = FileManager.default.enumerator(atPath: checkout.path) else { return true }
        for case let path as String in entries {
            if path == ".git" { entries.skipDescendants(); continue }
            if tracked.contains(path) || (path as NSString).lastPathComponent == ".DS_Store" { continue }
            guard let entry = FileSnapshot(at: checkout.appendingPathComponent(path)),
                  entry.mode & S_IFMT == S_IFDIR else { return true }
        }
        return false
    }

    /// The paths in a version 2 or 3 index, or nil when a file differs from
    /// its entry, a change is staged or the index has another format.
    private static func unchangedFiles(index: [UInt8], in checkout: URL) -> Set<String>? {
        func number(_ offset: Int) -> UInt32 {
            index[offset..<offset + 4].reduce(0) { $0 << 8 | UInt32($1) }
        }
        guard index.count > 12, index.starts(with: Array("DIRC".utf8)), [2, 3].contains(number(4)) else { return nil }
        var paths: Set<String> = []
        var offset = 12
        for _ in 0..<number(8) {
            guard offset + 64 < index.count else { return nil }
            let flags = UInt16(index[offset + 60]) << 8 | UInt16(index[offset + 61])
            guard flags & 0x3000 == 0 else { return nil }
            let start = offset + 62 + (flags & 0x4000 != 0 ? 2 : 0)
            guard let end = index[start...].firstIndex(of: 0) else { return nil }
            let path = String(decoding: index[start..<end], as: UTF8.self)
            let isSubmodule = number(offset + 24) & 0o170000 == 0o160000
            // An unused submodule is an empty folder. The files of a used one
            // are missing from this index and count as changes.
            if !isSubmodule {
                guard let file = FileSnapshot(at: checkout.appendingPathComponent(path)),
                      number(offset + 36) == UInt32(truncatingIfNeeded: file.size),
                      number(offset + 8) == UInt32(truncatingIfNeeded: file.modifiedSeconds),
                      [0, UInt32(truncatingIfNeeded: file.modifiedNanoseconds)].contains(number(offset + 12))
                else { return nil }
                paths.insert(path)
            }
            offset += (end - offset + 8) / 8 * 8
        }
        // Staging a change marks the root of the cached tree invalid ("-1").
        while offset + 8 <= index.count - 20 {
            let length = Int(number(offset + 4))
            guard length <= index.count - offset - 8 else { return nil }
            if index[offset..<offset + 4].elementsEqual("TREE".utf8) {
                return length > 1 && index[offset + 8] == 0 && index[offset + 9] != UInt8(ascii: "-") ? paths : nil
            }
            offset += 8 + length
        }
        return nil
    }
}
