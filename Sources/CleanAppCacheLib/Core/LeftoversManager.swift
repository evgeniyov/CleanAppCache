import Foundation
import AppKit

// MARK: - Leftover models

public struct LeftoverFile: Identifiable, Sendable {
    public let id = UUID()
    public let url: URL
    public let locationKey: String   // localization key for the location label
    public let size: UInt64
    var removalIdentity: RemovalIdentity?

    init(url: URL, locationKey: String, size: UInt64, removalIdentity: RemovalIdentity? = nil) {
        self.url = url; self.locationKey = locationKey; self.size = size
        self.removalIdentity = removalIdentity ?? RemovalIdentity(at: url)
    }

    func refreshedAfterRestore() -> Self? {
        guard let refreshed = removalIdentity?.refreshedAfterRestore(at: url) else { return nil }
        return LeftoverFile(url: url, locationKey: locationKey, size: size, removalIdentity: refreshed)
    }

    public var formattedSize: String {
        Fmt.bytes(Int64(size))
    }
}

/// All leftover files attributed to one (no-longer-installed) app bundle id.
public struct LeftoverGroup: Identifiable, Sendable {
    public let id: String            // the bundle id key
    public let displayName: String
    public let files: [LeftoverFile]
    public let totalBytes: UInt64
    /// The id's vendor still has an app installed, so these may be that
    /// app's shared components rather than remains. Listed for the user to
    /// judge, never selected in bulk.
    public let uncertain: Bool
    /// A large, long-untouched folder with a plain name. Nothing says which app
    /// made it, and it may hold game saves. Always `uncertain` as well.
    public let ownerUnknown: Bool

    public init(id: String, displayName: String, files: [LeftoverFile],
                totalBytes: UInt64, uncertain: Bool = false, ownerUnknown: Bool = false) {
        self.id = id
        self.displayName = displayName
        self.files = files
        self.totalBytes = totalBytes
        self.uncertain = uncertain || ownerUnknown
        self.ownerUnknown = ownerUnknown
    }

    public var formattedSize: String {
        Fmt.bytes(Int64(totalBytes))
    }
}

// MARK: - Leftovers manager

public actor LeftoversManager {
    public static let shared = LeftoversManager()
    private init() {}

    private let appManager = AppManager.shared

    /// Locations under ~/Library where app data accumulates. Each entry is keyed
    /// by a bundle id (folder) or a "<bundleid>.<ext>" file.
    private struct Source {
        let url: URL
        let locKey: String
        let stripExtension: Bool   // true for Preferences (*.plist) / savedState
    }

    public func scan() async -> [LeftoverGroup] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let lib = home.appendingPathComponent("Library")
        let sources: [Source] = [
            Source(url: lib.appendingPathComponent("Preferences"), locKey: "leftovers.loc.prefs", stripExtension: true),
            Source(url: lib.appendingPathComponent("Caches"), locKey: "leftovers.loc.caches", stripExtension: false),
            Source(url: lib.appendingPathComponent("Application Support"), locKey: "leftovers.loc.appSupport", stripExtension: false),
            Source(url: lib.appendingPathComponent("Containers"), locKey: "leftovers.loc.containers", stripExtension: false),
            Source(url: lib.appendingPathComponent("Saved Application State"), locKey: "leftovers.loc.savedState", stripExtension: true),
            Source(url: lib.appendingPathComponent("HTTPStorages"), locKey: "leftovers.loc.httpStorages", stripExtension: false),
            Source(url: lib.appendingPathComponent("WebKit"), locKey: "leftovers.loc.webKit", stripExtension: false)
        ]

        // What is installed — app ids, the ids of bundles inside them, app
        // names and vendors — so nothing belonging to an installed app is
        // offered as a leftover. No sizing, no associated-file lookup.
        // Spotlight adds the apps kept outside the application folders.
        let inventory = await appManager.installedInventory().adding(names: SpotlightApps.names())

        let fm = FileManager.default
        var byBundle: [String: [LeftoverFile]] = [:]
        var uncertainKeys: Set<String> = []

        for source in sources {
            guard let contents = try? fm.contentsOfDirectory(at: source.url, includingPropertiesForKeys: nil) else { continue }
            for url in contents {
                var key = url.lastPathComponent
                if source.stripExtension {
                    key = url.deletingPathExtension().lastPathComponent
                    // saved state files end with ".savedState" → strip that too
                    if key.hasSuffix(".savedState") { key = (key as NSString).deletingPathExtension }
                }
                let verdict = classify(key, inventory: inventory)
                guard verdict != .notLeftover else { continue }
                guard let identity = RemovalIdentity(at: url) else { continue }
                let size = (try? fm.allocatedSize(of: url)) ?? 0
                guard identity.matches(url), identity.object.matches(url) else { continue }
                let bundleKey = key.lowercased()
                if verdict == .uncertain { uncertainKeys.insert(bundleKey) }
                byBundle[bundleKey, default: []].append(
                    LeftoverFile(url: url, locationKey: source.locKey, size: size, removalIdentity: identity)
                )
            }
        }

        let unowned = Self.unownedFolders(in: lib.appendingPathComponent("Application Support"), inventory: inventory)
        return (unowned + byBundle.map { bundleKey, files in
            let total = files.reduce(UInt64(0)) { $0 + $1.size }
            return LeftoverGroup(id: bundleKey, displayName: friendlyName(bundleKey),
                                 files: files.sorted { $0.size > $1.size }, totalBytes: total,
                                 uncertain: uncertainKeys.contains(bundleKey))
        })
        .filter { $0.totalBytes > 0 }
        .sorted { $0.totalBytes > $1.totalBytes }
    }

    // MARK: Plain-name folders

    static let unownedMinimumBytes: UInt64 = 50_000_000
    static let unownedIdleTime: TimeInterval = 90 * 24 * 60 * 60
    static let unownedEntryLimit = 100_000

    /// Folders directly in Application Support whose plain name (`Comet`) says
    /// nothing certain about their owner. Each becomes its own group.
    nonisolated static func unownedFolders(
        in directory: URL, inventory: AppManager.InstalledInventory,
        minimumBytes: UInt64 = unownedMinimumBytes, entryLimit: Int = unownedEntryLimit
    ) -> [LeftoverGroup] {
        let contents = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return contents.compactMap { url in
            guard let identity = RemovalIdentity(at: url),
                  let size = unownedFolderSize(url, inventory: inventory, minimumBytes: minimumBytes,
                                               entryLimit: entryLimit),
                  identity.matches(url), identity.object.matches(url) else { return nil }
            let file = LeftoverFile(url: url, locationKey: "leftovers.loc.appSupport", size: size,
                                    removalIdentity: identity)
            return LeftoverGroup(id: url.lastPathComponent, displayName: url.lastPathComponent,
                                 files: [file], totalBytes: size, ownerUnknown: true)
        }
    }

    /// The folder's size when it is large, untouched for 90 days and claimed by
    /// nothing installed; nil otherwise. Removal asks the same question again.
    nonisolated static func unownedFolderSize(
        _ url: URL, inventory: AppManager.InstalledInventory,
        minimumBytes: UInt64 = unownedMinimumBytes, entryLimit: Int = unownedEntryLimit
    ) -> UInt64? {
        guard isUnownedPlainName(url.lastPathComponent, inventory: inventory),
              PathGuard.reject(url) == nil,
              isUntouched(url, since: Date().addingTimeInterval(-unownedIdleTime), entryLimit: entryLimit),
              let size = try? FileManager.default.allocatedSize(of: url), size >= minimumBytes else { return nil }
        return size
    }

    /// Compares letters and digits only, and accepts a shared beginning in
    /// either direction: `BraveSoftware` belongs to vendor `brave`, `Blackmagic
    /// Design` to `blackmagic-design`. Hiding a real leftover costs less than
    /// offering an installed app's data.
    nonisolated static func isUnownedPlainName(_ name: String, inventory: AppManager.InstalledInventory) -> Bool {
        func plain(_ text: String) -> String {
            String(String.UnicodeScalarView(text.lowercased().unicodeScalars.filter {
                CharacterSet.alphanumerics.contains($0)
            }))
        }
        let lower = name.lowercased()
        let folder = plain(name)
        // Two dots make a bundle id, which `classify` judges.
        guard !name.hasPrefix("."), name.filter({ $0 == "." }).count < 2, !folder.isEmpty,
              !lower.hasPrefix("com.apple"), !lower.hasPrefix("apple"), !folder.hasPrefix("cleanappcache"),
              !systemFolders.contains(lower), !inventory.bundleIDs.contains(lower) else { return false }
        return !inventory.names.union(inventory.vendors).contains { owner in
            let owner = plain(owner)
            if owner == folder { return true }
            return (owner.count >= 4 && folder.hasPrefix(owner)) || (folder.count >= 4 && owner.hasPrefix(folder))
        }
    }

    /// Folders macOS and Apple's own apps keep in Application Support under
    /// plain names. MobileSync holds iPhone backups, which System Junk lists.
    private static let systemFolders: Set<String> = [
        "accounts", "addressbook", "animoji", "app store", "assistant", "audio", "automator", "caches",
        "callhistorydb", "callhistorytransactions", "categories", "clouddocs", "cloudkit", "colorsync",
        "compressor", "contactsd", "controlcenter", "coreparsec", "crashreporter", "developer",
        "differentialprivacy", "diskimages", "dock", "dvd player", "facetime", "familycircled",
        "fileprovider", "final cut pro", "gamekit", "garageband", "homeenergyd", "icdd", "icloud",
        "icloudmailagent", "identityservicesd", "ilifemediabrowser", "imovie", "instruments",
        "intelligenceflow", "knowledge", "locationaccessstored", "logic", "mainstage", "mobilesync",
        "motion", "music", "networkserviceproxy", "passkit", "photos", "podcasts", "privatecloudcompute",
        "quick look", "quicktime", "siri", "spotlight", "stickersd", "syncservices", "tipsd",
        "translation", "transparencyd", "videosubscriptionsd", "wallpaper", "xcode"
    ]

    /// Whether nothing inside `folder` changed after `cutoff`. Every entry
    /// counts, because writing into a file leaves its folder's date alone.
    /// A folder too large to walk, or not fully readable, is not "untouched".
    nonisolated static func isUntouched(_ folder: URL, since cutoff: Date, entryLimit: Int) -> Bool {
        let cutoff = Int(cutoff.timeIntervalSince1970)
        guard let root = FileSnapshot(at: folder), root.mode & S_IFMT == S_IFDIR,
              root.modifiedSeconds < cutoff else { return false }
        let failed = CancellationFlag()
        guard let entries = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil,
            errorHandler: { _, _ in failed.cancel(); return false }) else { return false }
        var seen = 0
        for case let entry as URL in entries {
            seen += 1
            guard seen <= entryLimit, let snapshot = FileSnapshot(at: entry),
                  snapshot.modifiedSeconds < cutoff else { return false }
        }
        return !failed.isCancelled
    }

    /// A stale result cannot authorize removing a replacement or a reinstalled app's data.
    func removalValidator(for groups: [LeftoverGroup]) async -> @Sendable (URL) -> Bool {
        var (inventory, installationIsCurrent) = await OrphanScanner.removalInventory()
        if groups.contains(where: \.ownerUnknown) {
            inventory = inventory.adding(names: await SpotlightApps.names())
        }
        return Self.removalValidator(for: groups, inventory: inventory, installationIsCurrent: installationIsCurrent)
    }

    nonisolated static func removalValidator(
        for groups: [LeftoverGroup], inventory: AppManager.InstalledInventory,
        installationIsCurrent: @escaping @Sendable () -> Bool,
        applicationExists: @escaping @Sendable (String) -> Bool = {
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil
        },
        unownedMinimumBytes: UInt64 = unownedMinimumBytes
    ) -> @Sendable (URL) -> Bool {
        let selected = Dictionary(groups.flatMap { group in
            group.files.map { ($0.url, (file: $0, group: group)) }
        }, uniquingKeysWith: { first, _ in first })
        return { url in
            guard let candidate = selected[url], installationIsCurrent(),
                  let identity = candidate.file.removalIdentity,
                  identity.matches(url), identity.object.matches(url) else { return false }
            if candidate.group.ownerUnknown {
                return Self.unownedFolderSize(url, inventory: inventory, minimumBytes: unownedMinimumBytes) != nil
            }
            let verdict = Self.classify(candidate.group.id, inventory: inventory, applicationExists: applicationExists)
            return verdict == .leftover || (verdict == .uncertain && candidate.group.uncertain)
        }
    }

    enum Verdict: Equatable {
        case notLeftover
        case leftover
        /// Not installed, but a sibling from the same vendor is.
        case uncertain
    }

    /// Only an id-shaped name that nothing installed claims is a leftover.
    /// Beyond `isLeftoverBundleKey`, a name equal to an installed app's name
    /// is that app's (`Yandex.Disk.2`), and an id whose vendor still has an
    /// app installed is `uncertain`: vendors share components across their
    /// apps (`com.microsoft.office`, `com.blackmagic-design.DaVinciResolve`
    /// next to `…DaVinciResolveLite`).
    func classify(_ key: String, inventory: AppManager.InstalledInventory) -> Verdict {
        Self.classify(key, inventory: inventory)
    }

    nonisolated static func classify(
        _ key: String, inventory: AppManager.InstalledInventory,
        applicationExists: (String) -> Bool = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil }
    ) -> Verdict {
        let lower = key.lowercased()
        if inventory.names.contains(lower) { return .notLeftover }
        guard isLeftoverBundleKey(key, installedIDs: inventory.bundleIDs, applicationExists: applicationExists) else { return .notLeftover }
        let candidate = lower.hasPrefix("group.") ? String(lower.dropFirst("group.".count)) : lower
        if let vendor = AppManager.vendorToken(of: candidate), inventory.vendors.contains(vendor) {
            return .uncertain
        }
        return .leftover
    }

    /// Conservative test: only flag reverse-DNS bundle-id-style names (≥2 dots,
    /// no spaces) that aren't installed and aren't Apple/system components.
    func isLeftoverBundleKey(_ key: String, installedIDs: Set<String>) -> Bool {
        Self.isLeftoverBundleKey(key, installedIDs: installedIDs)
    }

    nonisolated private static func isLeftoverBundleKey(
        _ key: String, installedIDs: Set<String>, applicationExists: (String) -> Bool = {
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil
        }
    ) -> Bool {
        let lower = key.lowercased()
        // Must look like a bundle id: at least two dots, only id-safe chars.
        let dots = key.filter { $0 == "." }.count
        guard dots >= 2, !key.contains(" ") else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-_")
        guard key.lowercased().unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return false }
        // Exclude system / Apple / known-safe namespaces.
        let systemPrefixes = ["com.apple.", "apple.", "group.com.apple.", "org.swift.",
                              "com.google.gsa", "systemgroup."]
        if systemPrefixes.contains(where: { lower.hasPrefix($0) }) { return false }

        // App Groups are shared containers: "group.com.acme.app" holds data
        // belonging to com.acme.app and its extensions.
        var candidate = lower
        if candidate.hasPrefix("group.") { candidate = String(candidate.dropFirst("group.".count)) }

        // installedIDs only walks /Applications, /System/Applications and
        // ~/Applications. An app run from ~/Downloads, the Desktop or an
        // external volume is invisible to it, and its live — possibly running —
        // settings and caches were offered here as remains of an "uninstalled"
        // app. Ask LaunchServices as the fallback, the same lookup
        // PrivacyManager already relies on. The lookup is the expensive half,
        // so the id set is always consulted first.
        func isInstalled(_ id: String) -> Bool {
            installedIDs.contains(id) || applicationExists(id)
        }

        // Installed → not a leftover.
        if isInstalled(candidate) { return false }

        // An exact match is not enough. Extensions, XPC helpers, widgets and
        // cookie stores are named "<installedID>.<suffix>" and never appear in
        // installedIDs themselves — treating them as orphaned data would offer
        // to delete the working state of an app the user still has installed
        // (e.g. ~/Library/Containers/com.microsoft.Outlook.CalendarExtension).
        // Walk the dotted prefixes and bail as soon as an installed app claims one.
        var prefix = candidate
        while let dot = prefix.lastIndex(of: ".") {
            prefix = String(prefix[prefix.startIndex..<dot])
            guard prefix.contains(".") else { break }   // stop before bare "com"
            if isInstalled(prefix) { return false }
        }
        return true
    }

    private func friendlyName(_ bundleKey: String) -> String {
        // "com.google.chrome" → "Chrome"
        let last = bundleKey.split(separator: ".").last.map(String.init) ?? bundleKey
        guard let first = last.first else { return last }
        return first.uppercased() + String(last.dropFirst())
    }
}
