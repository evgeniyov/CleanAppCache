import Foundation

/// Data folder names an app uses that its `Info.plist` does not mention.
///
/// An Electron app keeps its data in `Application Support/<name>`, where the
/// name comes from the `package.json` packed inside `app.asar`, and its updater
/// names a folder in `Caches` from `app-update.yml`. Kimi, for example, writes
/// to `kimi-desktop`. Bundles are untrusted input: every size read from one is
/// bounded, and anything malformed yields no name.
enum DeclaredAppNames {
    /// Native apps whose folder name appears nowhere in the bundle.
    private static let foldersByBundleID: [String: [String]] = [
        "com.tdesktop.telegram": ["Telegram Desktop"]
    ]

    private static let headerLimit = 32 << 20
    private static let textLimit = 1 << 20

    /// Top-level folder names, lowercased. `@scope/name` is a nested path, so it
    /// yields `@scope`; every app that declares the scope yields it, which lets
    /// the caller see that the folder is shared.
    static func read(from bundle: URL, bundleID: String?) -> Set<String> {
        var names = bundleID.flatMap { foldersByBundleID[$0.lowercased()] } ?? []
        let resources = bundle.appendingPathComponent("Contents/Resources")
        names += packageNames(inArchive: resources.appendingPathComponent("app.asar"))
        if let name = updaterFolder(resources.appendingPathComponent("app-update.yml")) { names.append(name) }
        return Set(names.filter(isFolderName).map { $0.lowercased() })
    }

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cache: [String: (file: FileSnapshot, names: [String])] = [:]

    /// An index runs to megabytes, and the uninstaller asks every installed app
    /// again before each folder it moves, so an unchanged archive is read once.
    private static func packageNames(inArchive url: URL) -> [String] {
        guard let file = FileSnapshot(at: url), file.isRegularFile else { return [] }
        if let known = cacheLock.withLock({ cache[url.path] }), known.file == file { return known.names }
        let package = packageJSON(inArchive: url, size: Int(file.size))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        let names = [package?["productName"], package?["name"]].compactMap { $0 as? String }
            .compactMap(topLevelFolder)
        if file.matches(url) { cacheLock.withLock { cache[url.path] = (file, names) } }
        return names
    }

    private static func topLevelFolder(_ name: String) -> String? {
        guard name.contains("/") else { return name }
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].hasPrefix("@"), parts[0].count > 1, !parts[1].isEmpty else { return nil }
        return String(parts[0])
    }

    private static func isFolderName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 255 && !name.hasPrefix(".") && !name.contains("/")
            && !name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    private static func updaterFolder(_ url: URL) -> String? {
        guard let file = FileSnapshot(at: url), file.isRegularFile, file.size <= textLimit,
              let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let key = "updaterCacheDirName:"
        guard let line = text.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix(key) }) else { return nil }
        let value = line.dropFirst(key.count).trimmingCharacters(in: .whitespaces)
        for quote in ["'", "\""] where value.count >= 2 && value.hasPrefix(quote) && value.hasSuffix(quote) {
            return String(value.dropFirst().dropLast())
        }
        return value
    }

    /// An asar archive opens with four little-endian `UInt32`s: 4, the header
    /// size, the header's payload size and the length of the JSON index that
    /// follows. File offsets in the index count from the end of the header.
    private static func packageJSON(inArchive url: URL, size fileSize: Int) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        func read(_ count: Int) -> Data? {
            guard let data = try? handle.read(upToCount: count), data.count == count else { return nil }
            return data
        }
        guard let prefix = read(16).map([UInt8].init) else { return nil }
        let fields = stride(from: 0, to: 16, by: 4).map { start in
            (0..<4).reduce(0) { $0 | Int(prefix[start + $1]) << (8 * $1) }
        }
        let (headerSize, indexSize) = (fields[1], fields[3])
        let base = 8 + headerSize
        guard fields[0] == 4, headerSize <= headerLimit, indexSize > 0, indexSize <= headerSize - 8,
              base <= fileSize, let index = read(indexSize),
              let root = (try? JSONSerialization.jsonObject(with: index)) as? [String: Any],
              let entry = (root["files"] as? [String: Any])?["package.json"] as? [String: Any],
              let size = entry["size"] as? Int, size > 0, size <= textLimit,
              let offset = (entry["offset"] as? String).flatMap({ Int($0) }), offset >= 0,
              offset <= fileSize - base - size,
              (try? handle.seek(toOffset: UInt64(base + offset))) != nil else { return nil }
        return read(size)
    }
}
